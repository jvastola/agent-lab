import PathTracer.Formal
import PathTracer.Fast
import PathTracer.FFI
import PathTracer.Host
import PathTracer.Render

namespace PathTracer.App
open PathTracer FFI

/-! ## Pure-Lean CPU backend: row bands rendered as parallel tasks -/

/-- Zero a float array in place (it is uniquely owned inside the task). -/
def zeroFill (a : FloatArray) : FloatArray :=
  let n := a.size
  let rec go (i : Nat) (a : FloatArray) : FloatArray :=
    if i < n then go (i + 1) (a.set! i 0) else a
  termination_by n - i
  go 0 a

def half : Float := 0.5

/-- Tone-map one band's accumulator into RGBA bytes (sqrt gamma, like the GPU). -/
def toneMap (a : FloatArray) (spp : Nat) (out : ByteArray) : ByteArray :=
  let inv := 1 / spp.toFloat
  let byte (c : Float) : UInt8 :=
    let c := c * inv
    let c := if c < 0 then 0 else if c > 1 then 1 else c
    (Float.sqrt c * 255 + half).toUInt8
  let n := a.size / 3
  let rec go (p : Nat) (out : ByteArray) : ByteArray :=
    if p < n then
      go (p + 1) (out.push (byte a[3*p]!) |>.push (byte a[3*p+1]!) |>.push (byte a[3*p+2]!) |>.push 255)
    else out
  termination_by n - p
  go 0 out

structure LeanCpu where
  bands : Array FloatArray

def LeanCpu.new (w h : Nat) (nb : Nat := 16) : LeanCpu :=
  ⟨(Array.range nb).map fun b =>
    let rows := (b + 1) * h / nb - b * h / nb
    FloatArray.mk (Array.replicate (3 * w * rows) 0)⟩

/-- Render one frame into the accumulators; returns the new state and the RGBA image. -/
def LeanCpu.frame (st : LeanCpu) (s : Scene) (cam : FloatArray) (w h accum seed spp : Nat) (useNee : Bool := true) :
    LeanCpu × ByteArray :=
  let nb := st.bands.size
  let total := (accum + 1) * spp
  -- `zipIdx` + `map` hand each band to its task with refcount 1, so the in-place
  -- `set!`s never copy. Tasks run on Lean's worker pool (one thread per core).
  let tasks := st.bands.zipIdx.map fun (band, b) =>
    Task.spawn fun _ =>
      let band := if accum == 0 then zeroFill band else band
      let band := Fast.renderBand s cam w h (b * h / nb) ((b + 1) * h / nb) seed spp band useNee
      (band, toneMap band total (ByteArray.emptyWithCapacity (band.size / 3 * 4)))
  let done := tasks.map Task.get
  -- Single preallocated buffer + ordered copySlice per band: same bytes as the
  -- old `foldl ++` chain, but each band's bytes are copied exactly once with no
  -- intermediate reallocations.
  let total4 := w * h * 4
  let out := ByteArray.emptyWithCapacity total4
  let (_, out) := done.foldl (fun (off, out) r =>
    (off + r.2.size, r.2.copySlice 0 out off r.2.size)) (0, out)
  (⟨done.map (·.1)⟩, out)

/-! ## Backends -/

inductive Backend | metal | c | lean
deriving BEq, Inhabited

def Backend.name : Backend → String
  | .metal => "metal (GPU)" | .c => "C (CPU, 8 threads)" | .lean => "pure Lean (CPU, tasks)"

def kernelSrc : IO String := do IO.FS.readFile (← Host.projectFile "native/kernel.metal")

def maxDepth : UInt32 := 5

/-! ## Real-time viewer -/

def updateCamera (c : Camera) (inp : FloatArray) (dt : Float) : Camera × Bool :=
  let speed := (if inp[9]! > 0 then 180 else 60) * dt
  let yaw := c.yaw + inp[4]! * 0.003
  let pitch := c.pitch - inp[5]! * 0.003
  let pitch := if pitch > 1.5 then 1.5 else if pitch < -1.5 then -1.5 else pitch
  let fwd := inp[1]! * speed
  let rt := inp[2]! * speed
  let c' := { c with
    yaw, pitch
    px := c.px + fwd * Float.sin c.yaw + rt * Float.cos c.yaw
    py := c.py + inp[3]! * speed
    pz := c.pz - fwd * Float.cos c.yaw + rt * Float.sin c.yaw }
  let moved := inp[1]! != 0 || inp[2]! != 0 || inp[3]! != 0 || inp[4]! != 0 || inp[5]! != 0
  (c', moved)

/-- Real-time viewer. With `maxFrames > 0` it runs that many frames on a fixed camera, prints fps
with a render / readback / present breakdown, and quits (for measuring the viewer path, H11). -/
def viewer (w h scale : Nat) (maxFrames : Nat := 0) (sceneName : String := "showcase")
    (bounceDepth : UInt32 := maxDepth) (reproject : Bool := false) (upscale : Nat := 0) : IO Unit := do
  -- Demo mode: N / B switch scenes live. Each scene's `demoPreset` sets its RIS candidates,
  -- whether it animates (P pauses) and the history cap. While animating, C and Metal keep a
  -- rolling history instead of resetting every frame; Lean resets.
  let mut curName := sceneName
  let mut preset := demoPreset sceneName
  let mut animated := preset.animated
  let mut s := sceneNamed curName 0
  let mut paused := false
  let mut ris : Nat := preset.ris   -- RIS candidates for direct light (Metal); L toggles 0 / preset
  let mut animT : Float := 0
  -- The window lives in the sdl-host helper (plain C, true main thread);
  -- this process only renders and pipes RGBA frames to it.
  let host ← Host.spawn w h scale "Lean path tracer"
  -- Metal renders inside sdl-host, so its frames never cross the pipe (H11).
  Host.metalInit host (← kernelSrc) s.data
  -- flags: bit 0 = ID history reset, bit 1 = temporal reprojection (H46, `--reproject`; replaces bit 0)
  let optFlags : UInt32 := if reproject then 2 else 1
  Host.setOptions host preset.ris.toUInt32 0 optFlags   -- RIS (preset candidates)
  -- MetalFX upscaling (H50): U cycles off → spatial → temporal; `--upscale` sets the start mode
  let mut upMode ← if upscale > 0 then Host.setUpscale host upscale else pure 0
  if upscale > 0 && upMode == 0 then
    IO.println "note: MetalFX upscaling is not available on this Mac; rendering natively"
  cInit s.data w.toUInt32 h.toUInt32
  IO.println "controls: drag mouse / arrows = look, WASD = move, Q/E = down/up, shift = fast"
  IO.println "          1 = Metal, 2 = C, 3 = pure Lean, [ ] = manual spp per frame, R = reset, Esc = quit"
  IO.println "          Metal picks spp per frame automatically to hold ~60 fps; [ or ] switches to manual"
  IO.println "          P = pause / resume animation, L = toggle RIS light sampling (Metal)"
  IO.println "          N / B = next / previous demo scene (gallery, spiral, showcase, lights32, optics, cornell)"
  let aspect := w.toFloat / h.toFloat
  let mut cam : Camera := sceneCamera sceneName
  let mut backend := Backend.metal
  let mut spp := 1
  let mut liveDepth := bounceDepth
  let mut autoSpp := true    -- Metal: adapt spp/frame to hold ~60 fps (more samples per frame = less early noise)
  let mut samples := 0       -- samples per pixel accumulated since the last reset
  let mut accum := 0
  let mut seed : Nat := 1
  let mut leanSt := LeanCpu.new w h
  let mut last ← IO.monoNanosNow
  let mut statT := last
  let mut statFrames := 0
  let mut inp := Host.zeroInput
  let mut total := 0
  let mut tRender : Nat := 0
  let mut tRead : Nat := 0
  let mut tPresent : Nat := 0
  let tStart ← IO.monoNanosNow
  repeat
    let now ← IO.monoNanosNow
    let dt := (now - last).toFloat / 1e9
    last := now
    let (cam', moved) := updateCamera cam inp dt
    cam := cam'
    let b := inp[6]!
    let newBackend := if b == 1 then some Backend.metal else if b == 2 then some .c
      else if b == 3 then some .lean else none
    let sppD := inp[7]!
    -- N / B: rebuild the scene and send it to Metal (its count may change), restore the
    -- scene's camera and preset, and start accumulation over.
    if inp[14]! > 0 && backend == .metal then
      upMode ← Host.setUpscale host ((upMode + 1) % 3)
      accum := 0
      samples := 0
    let step : Int := inp[13]!.toInt32.toInt
    if step != 0 then
      let n : Int := demoScenes.length
      let idx : Int := Int.ofNat ((demoScenes.findIdx? (· == curName)).getD demoScenes.length)
      curName := demoScenes[((idx + step) % n).toNat]!
      preset := demoPreset curName
      animated := preset.animated
      ris := preset.ris
      cam := sceneCamera curName
      s := sceneNamed curName animT
      if backend == .metal then
        Host.setScene host s.data
        Host.setMovers host FloatArray.empty
      else if backend == .c then cSetScene s.data
      Host.setOptions host ris.toUInt32 0 1
      Host.setTitle host s!"{curName} | {backend.name}"
      accum := 0
      samples := 0
    if inp[12]! != 0 then
      liveDepth := (liveDepth.toInt32 + inp[12]!.toInt32).toUInt32
      liveDepth := max 1 (min 16 liveDepth)
      accum := 0
      samples := 0
    if sppD != 0 then autoSpp := false
    spp := if sppD > 0 then min 64 (spp * 2) else if sppD < 0 then max 1 (spp / 2) else spp
    -- spp changes need no reset: the kernel weights the accumulator by sample count
    if moved && reproject && backend == .metal && inp[8]! == 0 && newBackend.isNone then
      samples := 0   -- H46: the kernel reprojects history, so keep `accum`; only the clamp schedule restarts
    else if moved || inp[8]! > 0 || newBackend.isSome then
      accum := 0
      samples := 0
    if inp[11]! > 0 then
      ris := if ris == 0 then preset.ris else 0
      Host.setOptions host ris.toUInt32 0 optFlags
      accum := 0
      samples := 0
    if inp[10]! > 0 then
      paused := !paused
      accum := 0
      samples := 0
    let animating := animated && !paused   -- timed runs animate too (fixed camera)
    if animating then
      animT := animT + dt
      let prev := s
      s := sceneNamed curName animT
      if backend == .metal then
        Host.setScene host s.data
        Host.setMovers host (movingBounds prev s)
      else if backend == .c then cSetScene s.data
      else
        accum := 0      -- Lean backend: no history cap, restart each frame
        samples := 0
    if !animating && backend == .metal then Host.setMovers host FloatArray.empty
    setHistory (if animating then preset.history else 0)
    if let some nb := newBackend then
      backend := nb
      if nb != .metal then spp := 1   -- CPU backends: manual, start cheap
    -- Progressive firefly clamp: on for the first 256 samples (removes early white specks),
    -- then off, so the leftover bias fades as ~256/samples and a still image converges
    -- to the unbiased result. `pathtracer noise` measured clamp 2: specks at 4 spp
    -- 0.72% -> 0.06%.
    -- (Old schedule: clamp 2 for the first 256 samples, then off. While animating, a pixel
    -- only averages ~32 samples, so once the global count passed 256 each firefly weighed
    -- 1/32 and the settled image filled with specks: the "settles, then deteriorates" bug.)
    -- Now the clamp tracks the samples a pixel actually averages, `neff`: clamp = max(2,
    -- 0.05·neff) bounds any single sample's effect on the pixel at ~5% of full white, and
    -- still grows without bound when static, so the image converges (bias → 0).
    let neff : Float := if animating then min samples.toFloat preset.history else samples.toFloat
    let clampMax : Float := max 2 (0.05 * neff)
    let camBuf := cam.toBuffer aspect
    let t0 ← IO.monoNanosNow
    if backend == .metal then
      -- render + present happen in the host; counted as render time
      inp ← Host.metalFrame host camBuf accum.toUInt32 seed.toUInt32 spp.toUInt32 liveDepth clampMax
        (if animating then preset.history else 0)
    else if backend == .c then
      cRender camBuf accum.toUInt32 seed.toUInt32 spp.toUInt32 liveDepth
    let t1 ← IO.monoNanosNow
    let img? ← match backend with
    | .metal => pure none
    | .c => some <$> readRGBA 2
    | .lean => do
      let (st, im) := leanSt.frame s camBuf w h accum seed spp
      leanSt := st
      pure (some im)
    let t2 ← IO.monoNanosNow
    if let some img := img? then
      inp ← Host.present host img
    let t3 ← IO.monoNanosNow
    tRender := tRender + (t1 - t0)
    tRead := tRead + (t2 - t1)
    tPresent := tPresent + (t3 - t2)
    total := total + 1
    if maxFrames > 0 then
      inp := Host.zeroInput   -- scripted run: fixed camera, ignore input
      if total ≥ maxFrames then break
    if inp[0]! > 0 then break
    accum := accum + 1
    samples := samples + spp
    seed := seed + 1
    -- Adaptive spp (Metal): frame cost is ~linear in spp, so double while a frame takes
    -- < 7 ms (doubling stays under ~16 ms = 60 fps) and halve above 16 ms.
    if autoSpp && backend == .metal then
      let ft := (t1 - t0).toFloat / 1e6
      if ft < 7 && spp < 64 then spp := spp * 2
      else if ft > 16 && spp > 1 then spp := spp / 2
    statFrames := statFrames + 1
    let el := (now - statT).toFloat / 1e9
    if el > 0.5 then
      let fps := statFrames.toFloat / el
      let ms := fps * (w * h * spp).toFloat / 1e6
      Host.setTitle host s!"{curName} | {backend.name} | {w}x{h} | {fps.round} fps | {ms.round} Msamples/s | {spp} spp/frame{if autoSpp && backend == .metal then " (auto)" else ""} | {samples} spp total{if backend == .metal then (if ris > 0 then s!" | RIS {ris}" else " | uniform NEE") else ""}{if backend == .metal then (if upMode == 1 then " | MetalFX spatial (320x180 -> 640x360)" else if upMode == 2 then " | MetalFX temporal (320x180 -> 640x360)" else "") else ""}"
      statT := now
      statFrames := 0
  Host.quit host
  if maxFrames > 0 then
    let secs := ((← IO.monoNanosNow) - tStart).toFloat / 1e9
    let ms (t : Nat) := (t.toFloat / 1e6 / total.toFloat * 100).round / 100
    IO.println s!"viewer {backend.name}: final {spp} spp/frame, {samples} samples, {total} frames, {(total.toFloat / secs * 10).round / 10} fps | per frame: render {ms tRender} ms, readback {ms tRead} ms, present {ms tPresent} ms"

/-! ## Headless benchmark -/

def writePPM (path : String) (w h : Nat) (rgba : ByteArray) : IO Unit := do
  let mut out := s!"P6\n{w} {h}\n255\n".toUTF8
  for i in [0:w*h] do
    out := out.push rgba[4*i]! |>.push rgba[4*i+1]! |>.push rgba[4*i+2]!
  IO.FS.writeBinFile path out

/-- Run `frame` repeatedly for about `secs` seconds; returns frames per second. -/
def timeFrames (secs : Float) (frame : Nat → IO Unit) : IO Float := do
  frame 0  -- warm-up
  let t0 ← IO.monoNanosNow
  let mut n := 1
  repeat
    frame n
    n := n + 1
    if ((← IO.monoNanosNow) - t0).toFloat / 1e9 > secs then break
  let t1 ← IO.monoNanosNow
  return (n - 1).toFloat / ((t1 - t0).toFloat / 1e9)

def bench (w h : Nat) (secs : Float) (screens : Nat) (only : Option String := none)
    (nb : Nat := 16) : IO Unit := do
  let want (b : String) := only.all (· == b)
  let s := cornell
  let camBuf := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  let mut hasMetal := want "metal"
  if hasMetal then
    try
      metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
    catch _ =>
      IO.println "note: no Metal device here; skipping the Metal backend"
      hasMetal := false
  cInit s.data w.toUInt32 h.toUInt32
  let px := (w * h).toFloat
  let report (name : String) (fps spp : Float) : IO Float := do
    let ms := fps * px * spp / 1e6
    IO.println s!"{name.pushn ' ' (24 - name.length)} {(fps * 10).round / 10} fps   {(ms * 10).round / 10} Msamples/s"
    return ms
  IO.println s!"benchmark: {w}x{h}, 1 spp/frame, depth {maxDepth}, ~{secs}s per backend"
  -- Original verified reference renderer (boxed V3, recursive), for the before/after ratio.
  -- Sizes derive from `w` so the render is not hoisted into a compile-time constant.
  let rw := w / 4
  let rh := h / 4
  let t0 ← IO.monoNanosNow
  let bytes := PathTracer.toPPM (PathTracer.render rw rh 4)
  IO.FS.writeBinFile "/dev/null" bytes
  let t1 ← IO.monoNanosNow
  let refMs := (rw * rh * 4).toFloat / ((t1 - t0).toFloat / 1e9) / 1e6
  IO.println s!"{"original (reference)".pushn ' ' 3} {(refMs * 100).round / 100} Msamples/s   ({rw}x{rh}x4, offline)"
  let mut metal : Float := 0
  let mut cms : Float := 0
  let mut lms : Float := 0
  if hasMetal then
    let fps ← timeFrames secs fun i => metalRender camBuf i.toUInt32 (i + 1).toUInt32 1 maxDepth 0
    metal ← report "metal (GPU)" fps 1
  if want "c" then
    let fps ← timeFrames secs fun i => cRender camBuf i.toUInt32 (i + 1).toUInt32 1 maxDepth
    cms ← report "C (CPU)" fps 1
  if want "lean" then
    let leanRef ← IO.mkRef (LeanCpu.new w h nb)
    let fps ← timeFrames secs fun i => do
      let st ← leanRef.modifyGet fun st => (st, ⟨#[]⟩)   -- take ownership: keeps bands unique
      let (st, _) := st.frame s camBuf w h i (i + 1) 1
      leanRef.set st
    lms ← report "pure Lean (CPU)" fps 1
  IO.println s!"speedup vs original: metal {(metal / refMs).round}x, C {(cms / refMs).round}x, Lean {(lms / refMs).round}x"
  if screens > 0 then
    -- converged screenshots from each backend, to check they agree
    if hasMetal then
      metalRender camBuf 0 7 screens.toUInt32 maxDepth 0
      writePPM "shot_metal.ppm" w h (← readRGBA 1)
    cRender camBuf 0 7 screens.toUInt32 maxDepth
    writePPM "shot_c.ppm" w h (← readRGBA 2)
    let (_, img) := (LeanCpu.new w h nb).frame s camBuf w h 0 7 screens
    writePPM "shot_lean.ppm" w h img
    IO.println s!"wrote {(if hasMetal then "shot_metal.ppm " else "")}shot_c.ppm shot_lean.ppm ({screens} spp)"

end PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-! ## Conformance check (SPEC §18 H4/H9): the backends must agree on converged images

Per-pixel equality is too strict, because float32 (C, Metal) and float64 (Lean) paths
diverge at silhouettes. A *bias* shows up as a shifted average over a region, so we
compare 16×16 tile means: noise averages out there, missing transport does not. -/

/-- `(mse, max |tile-mean difference|)` between two RGBA images, in 8-bit levels. -/
def compareRGBA (w h : Nat) (a b : ByteArray) : Float × Float := Id.run do
  let mut se : Float := 0
  for i in [0:w*h] do
    for c in [0:3] do
      let d := (a[4*i+c]!).toNat.toFloat - (b[4*i+c]!).toNat.toFloat
      se := se + d * d
  let mut worst : Float := 0
  for ty in [0:h/16] do
    for tx in [0:w/16] do
      let mut sa : Float := 0
      let mut sb : Float := 0
      for y in [ty*16:ty*16+16] do
        for x in [tx*16:tx*16+16] do
          for c in [0:3] do
            sa := sa + (a[4*(y*w+x)+c]!).toNat.toFloat
            sb := sb + (b[4*(y*w+x)+c]!).toNat.toFloat
      let d := Float.abs (sa - sb) / 768
      if d > worst then worst := d
  return (se / (w * h * 3).toFloat, worst)

/-- Cameras: the default view, plus one aimed at the floor around the mirror ball, where
diffuse → mirror → light transport (the H9 counterexample) concentrates. -/
def checkCameras : List (String × Camera) :=
  [("default", {}), ("mirror-floor", { px := 45, py := 62, pz := 125, yaw := -0.25, pitch := -0.75 })]

/-- Fails with exit code 1 when any tile-mean difference exceeds `tol` levels.
Pass `skipMetal := true` (CLI `--no-metal`) to compare only C vs Lean, so `check` runs
where no GPU is available (CI, sandbox). A failed Metal init also falls back to
C-vs-Lean with a note. -/
def check (w h spp : Nat) (tol : Float) (skipMetal : Bool := false) (useNee : Bool := true) : IO UInt32 := do
  setNoNee (if useNee then 0 else 1)
  setHistory 0
  let mut ok := true
  let mut hasMetal := !skipMetal
  -- both scenes; showcase at t = 0.7 so the moving ball is mid-orbit
  for sceneName in ["cornell", "showcase"] do
    let s := sceneNamed sceneName 0.7
    if hasMetal then
      try
        metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
      catch _ =>
        IO.println "note: no Metal device here; skipping the Metal backend"
        hasMetal := false
    cInit s.data w.toUInt32 h.toUInt32
    for (camName, cam) in checkCameras do
      let name := s!"{sceneName}/{camName}"
      let camBuf := cam.toBuffer (w.toFloat / h.toFloat)
      let mut m : ByteArray := ByteArray.empty
      if hasMetal then
        -- chunks of 8 spp: one long dispatch can trip the macOS GPU watchdog under load
        -- (partially rendered image → false "disagree"); accum index = chunk, distinct seeds
        -- chunk seed 7 + 7919·8c makes sample s of chunk c use the same RNG stream as sample
        -- 8c + s of one big dispatch (kernel seeds sample s with seed + 7919·s), so Metal stays
        -- in RNG lockstep with C and Lean and their noise still cancels in the comparison
        for c in [0:(spp + 7) / 8] do
          metalRender camBuf c.toUInt32 (7 + 7919 * 8 * c).toUInt32 (min 8 (spp - 8 * c)).toUInt32 maxDepth 0
        m := ← readRGBA 1
      cRender camBuf 0 7 spp.toUInt32 maxDepth
      let c ← readRGBA 2
      let (_, l) := (LeanCpu.new w h).frame s camBuf w h 0 7 spp useNee
      let pairs : List (String × ByteArray × ByteArray) :=
        if hasMetal then [("metal-c", m, c), ("c-lean", c, l), ("metal-lean", m, l)]
        else [("c-lean", c, l)]
      for (pair, a, b) in pairs do
        let (mse, tile) := compareRGBA w h a b
        let pass := tile ≤ tol
        ok := ok && pass
        IO.println s!"{if pass then "PASS" else "FAIL"}  {name}  {pair}: mse {(mse*100).round/100}, max tile-mean diff {(tile*100).round/100} (tol {tol})"
  IO.println (if ok then "all backends agree" else "BACKENDS DISAGREE")
  return if ok then 0 else 1

end PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-! ## Noise harness: what early frames look like (viewer quality)

Measures the displayed 8-bit image, the same thing the user sees. "Specks" are pixels
more than 96 levels brighter than the converged reference in any channel: the white
dots in early frames. -/

/-- Fraction of pixels whose brightest channel exceeds the reference by more than 96 levels. -/
def speckFraction (w h : Nat) (img ref : ByteArray) : Float := Id.run do
  let mut n := 0
  for i in [0:w*h] do
    let mut hot := false
    for c in [0:3] do
      if (img[4*i+c]!).toNat > (ref[4*i+c]!).toNat + 96 then hot := true
    if hot then n := n + 1
  return n.toFloat / (w * h).toFloat

/-- Signed mean difference in levels (img − ref): the bias a clamp introduces. -/
def meanDiff (w h : Nat) (img ref : ByteArray) : Float := Id.run do
  let mut d : Float := 0
  for i in [0:w*h] do
    for c in [0:3] do
      d := d + (img[4*i+c]!).toNat.toFloat - (ref[4*i+c]!).toNat.toFloat
  return d / (w * h * 3).toFloat

def noise (w h : Nat) : IO Unit := do
  let s := cornell
  let camBuf := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
  -- converged, unbiased reference: 32 × 256 spp accumulated
  for i in [0:32] do
    metalRender camBuf i.toUInt32 (100000 + i).toUInt32 256 maxDepth 0
  let ref ← readRGBA 1
  let r2 (x : Float) := (x * 100).round / 100
  IO.println s!"noise vs 8192-spp reference, {w}x{h} (rmse in 8-bit levels; specks = pixels >96 levels too bright)"
  IO.println "clamp  spp  rmse    specks%   | bias@1024spp (mean, max tile)"
  for clamp in [0.0, 8.0, 4.0, 2.0, 1.0] do
    metalRender camBuf 0 777 1024 maxDepth clamp
    let hi ← readRGBA 1
    let bias := meanDiff w h hi ref
    let (_, tile) := compareRGBA w h hi ref
    for spp in [1, 4, 16, 64] do
      metalRender camBuf 0 (spp * 31 + 5).toUInt32 spp.toUInt32 maxDepth clamp
      let img ← readRGBA 1
      let (mse, _) := compareRGBA w h img ref
      IO.println s!"{clamp}  {spp}  {r2 mse.sqrt}  {r2 (100 * speckFraction w h img ref)}  | {r2 bias}, {r2 tile}"

end PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-- Equal-quality harness (H13, by codex worker w2): MSE vs a converged C reference for
C and Lean, NEE on/off, spp 1..256, plus pure tracing time. CSV to stdout. -/
def quality (w h : Nat) : IO Unit := do
  let s := cornell
  let camBuf := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  cInit s.data w.toUInt32 h.toUInt32
  setNoNee 0
  IO.println s!"quality: reference C NEE-on {w}x{h} @ 4096 spp ..."
  cRender camBuf 0 7 4096 maxDepth
  let reference ← readRGBA 2
  IO.println "backend,nee,spp,mse,seconds"
  for backend in ["c", "lean"] do
    for nee in [true, false] do
      setNoNee (if nee then 0 else 1)
      for spp in [1, 2, 4, 8, 16, 32, 64, 128, 256] do
        let t0 ← IO.monoNanosNow
        let img ← if backend == "c" then do
            cRender camBuf 0 123 spp.toUInt32 maxDepth
            readRGBA 2
          else pure ((LeanCpu.new w h).frame s camBuf w h 0 123 spp nee).2
        let t1 ← IO.monoNanosNow
        let (mse, _) := compareRGBA w h img reference
        IO.println s!"{backend},{if nee then 1 else 0},{spp},{(mse*1000).round/1000},{((t1 - t0).toFloat / 1e9 * 10000).round / 10000}"
  setNoNee 0

end PathTracer.App

namespace PathTracer.App
open PathTracer FFI
/-- Offline Metal screenshot of a scene at time `t` (default camera). -/
def shot (sceneName : String) (t : Float) (w h spp : Nat) (out : String) : IO Unit := do
  let s := sceneNamed sceneName t
  metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
  setHistory 0
  let camBuf := (sceneCamera sceneName).toBuffer (w.toFloat / h.toFloat)
  -- chunks of 64 spp: one huge dispatch trips the macOS GPU watchdog (partial black tiles)
  let chunks := max 1 (spp / 64)
  for i in [0:chunks] do
    metalRender camBuf i.toUInt32 (1 + i).toUInt32 (min spp 64).toUInt32 maxDepth 0
  writePPM out w h (← readRGBA 1)
  IO.println s!"wrote {out} ({sceneName}, t={t}, {w}x{h}, {spp} spp)"
end PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-- Converged, unbiased Metal reference of `s` (64-spp chunks, no clamp, no history). -/
def metalReference (s : Scene) (camBuf : FloatArray) (spp : Nat) : IO ByteArray := do
  metalSetScene s.data
  setHistory 0
  for i in [0:spp / 64] do
    metalRender camBuf i.toUInt32 (900000 + i).toUInt32 64 maxDepth 0
  readRGBA 1

/-- H38 harness: replays the viewer's frame schedule through Metal.
1. Deterioration: static scene, 32-sample history (as while animating), old clamp schedule
   (2 until 256 samples, then off) vs new (max 2 (0.05·neff)); rmse and specks per checkpoint.
2. Trail: animate the orange ball for 90 frames with the per-pixel object-ID reset off/on;
   rmse of the last frame vs a converged render at the same instant; images saved. -/
def temporal (w h : Nat) : IO Unit := do
  let camBuf := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  let s0 := showcase 0.7
  metalInit (← kernelSrc) s0.data w.toUInt32 h.toUInt32
  let ref ← metalReference s0 camBuf 8192
  let r2 (x : Float) := (x * 100).round / 100
  IO.println "1) static showcase, history 32, 2 spp/frame: rmse / specks% at frame N"
  for (name, oldSched) in [("old clamp schedule", true), ("new clamp schedule", false)] do
    metalSetOptions 0 0 1
    setHistory 32
    let mut samples := 0
    let mut line := s!"   {name}:"
    for f in [0:600] do
      let neff := min samples 32
      let clampMax : Float := if oldSched then (if samples < 256 then 2 else 0) else max 2 (0.05 * neff.toFloat)
      metalRender camBuf f.toUInt32 (5000 + f).toUInt32 2 maxDepth clampMax
      samples := samples + 2
      if f + 1 ∈ [50, 100, 150, 200, 300, 600] then
        let img ← readRGBA 1
        let (mse, _) := compareRGBA w h img ref
        line := line ++ s!"  f{f+1}: {r2 mse.sqrt}/{r2 (100 * speckFraction w h img ref)}"
    IO.println line
  IO.println "2) animated ball, 90 frames at 60 Hz, history 32, new clamp: last frame vs converged"
  let tEnd := 0.7 + 89.0 / 60.0
  let refEnd ← metalReference (showcase tEnd) camBuf 4096
  for (name, flags, deps) in [("no ID reset         ", (0 : UInt32), false), ("ID reset            ", 1, false),
                              ("ID reset + dep. track", 1, true)] do
    metalSetOptions 0 0 flags
    setHistory 32
    let mut prev := showcase 0.7
    for f in [0:90] do
      let cur := showcase (0.7 + f.toFloat / 60)
      metalSetScene cur.data
      metalSetMovers (if deps then movingBounds prev cur else FloatArray.empty)
      prev := cur
      metalRender camBuf f.toUInt32 (7000 + f).toUInt32 2 maxDepth 2
    metalSetMovers FloatArray.empty
    let img ← readRGBA 1
    let (mse, tile) := compareRGBA w h img refEnd
    let file := s!"trail_{flags}{if deps then "d" else ""}.ppm"
    writePPM file w h img
    IO.println s!"   {name}: rmse {r2 mse.sqrt}, worst tile {r2 tile} -> {file}"
  metalSetOptions 0 0 1
  setHistory 0

end PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-- H35/H36 harness: uniform light NEE vs RIS (M candidates) as the light count grows.
Per scene: converged uniform-NEE reference; per mode: rmse of a fresh 4-spp frame, ms per
1-spp frame, efficiency 1/(mse·time) relative to uniform, and converged bias (worst tile). -/
def restir (w h : Nat) : IO Unit := do
  let camBuf := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  let s0 := sceneNamed "showcase" 0.7
  metalInit (← kernelSrc) s0.data w.toUInt32 h.toUInt32
  setHistory 0
  let r2 (x : Float) := (x * 100).round / 100
  IO.println s!"{w}x{h}; rmse at 4 spp vs converged uniform reference; efficiency = 1/(mse·time), uniform = 1"
  for sceneName in ["showcase", "lights8", "lights32", "lights128"] do
    let s := sceneNamed sceneName 0.7
    metalSetOptions 0 0 1
    let ref ← metalReference s camBuf 8192
    let mut base : Float := 0
    for ris in [0, 4, 8, 16] do
      metalSetOptions ris.toUInt32 0 1
      -- time: 20 one-spp frames
      let t0 ← IO.monoNanosNow
      for f in [0:20] do
        metalRender camBuf f.toUInt32 (300 + f).toUInt32 1 maxDepth 0
      let ms := ((← IO.monoNanosNow) - t0).toFloat / 1e6 / 20
      metalRender camBuf 0 4242 4 maxDepth 0
      let (mse, _) := compareRGBA w h (← readRGBA 1) ref
      let eff := 1 / (mse * ms)
      if ris == 0 then base := eff
      -- bias: converge this mode and compare tile means with the reference
      for i in [0:16] do
        metalRender camBuf i.toUInt32 (77000 + i).toUInt32 64 maxDepth 0
      let (_, tile) := compareRGBA w h (← readRGBA 1) ref
      IO.println s!"{sceneName}  {if ris == 0 then "uniform  " else s!"RIS M={ris}"}  rmse {r2 mse.sqrt}  {r2 ms} ms/frame  efficiency {r2 (eff / base)}x  converged worst tile {r2 tile}"
  metalSetOptions 0 0 1

end PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-- H119 harness: Metal frame time with the BVH off (linear scan) vs on, per scene, plus image
equality (64 spp, same seeds). Returns exit code per the H119 acceptance rule. -/
def perf (w h : Nat) : IO UInt32 := do
  let r2 (x : Float) := (x * 100).round / 100
  let mut ok := true
  IO.println s!"H119 perf {w}x{h}: ms per 1-spp frame, linear vs BVH; image diff (64 spp)"
  for name in ["cornell", "showcase", "optics", "lights32", "lights128", "spheres1000"] do
    let s := sceneNamed name 0.7
    let camBuf := (sceneCamera name).toBuffer (w.toFloat / h.toFloat)
    metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
    metalSetOptions 0 0 1
    setHistory 0
    let mut ms : Array Float := #[]
    let mut imgs : Array ByteArray := #[]
    for bvh in [0, 1, 1, 0] do
      metalSetBvh bvh.toUInt32
      for f in [0:3] do metalRender camBuf f.toUInt32 (10 + f).toUInt32 1 maxDepth 0
      let t0 ← IO.monoNanosNow
      for f in [0:20] do metalRender camBuf f.toUInt32 (100 + f).toUInt32 1 maxDepth 0
      ms := ms.push (((← IO.monoNanosNow) - t0).toFloat / 1e6 / 20)
      -- 16 × 4 spp: a single 64-spp dispatch on heavy scenes trips the GPU watchdog and
      -- leaves the image partially rendered (seen as fake "nondeterminism")
      for c in [0:16] do metalRender camBuf c.toUInt32 (4242 + c).toUInt32 4 maxDepth 0
      imgs := imgs.push (← readRGBA 1)
    let (_, tile) := compareRGBA w h imgs[0]! imgs[1]!
    let (_, selfB) := compareRGBA w h imgs[1]! imgs[2]!
    let (_, selfL) := compareRGBA w h imgs[0]! imgs[3]!
    IO.println s!"      determinism: BVH vs BVH worst tile {(selfB*100).round/100}, linear vs linear {(selfL*100).round/100}"
    let speed := ms[0]! / ms[1]!
    let need := if name == "lights128" || name == "spheres1000" then 5.0
      else if name == "cornell" || name == "showcase" then 0.8 else 0.0
    let pass := speed ≥ need && tile ≤ 0.1
    ok := ok && pass
    IO.println s!"{if pass then "PASS" else "FAIL"}  {name} ({s.count} prims): linear {r2 ms[0]!} ms, BVH {r2 ms[1]!} ms, speedup {r2 speed}x (need {need}), worst tile diff {r2 tile}"
  metalSetBvh 1
  return if ok then 0 else 1

/-! ## Demo self-test (H120): every demo scene through the viewer's switch path -/

/-- Builds each `demoScenes` entry as the viewer's N / B switch does (`sceneNamed`, Metal
`metalSetScene`, `sceneCamera`), renders four 4-spp chunks and reads the image back. Exit 0 only
if every scene's image mean (over RGB bytes) is above 5 levels; exit 2 when Metal is unavailable. -/
def demoSelftest : IO UInt32 := do
  let w := 320
  let h := 180
  let kernel ← kernelSrc
  try
    metalInit kernel (sceneNamed "gallery" 0).data w.toUInt32 h.toUInt32
  catch e =>
    IO.println s!"demo-selftest: no Metal device ({e})"
    return 2
  let mut ok := true
  for name in demoScenes do
    metalSetScene (sceneNamed name 0).data
    setHistory 0
    let camBuf := (sceneCamera name).toBuffer (w.toFloat / h.toFloat)
    for i in [0:4] do
      metalRender camBuf i.toUInt32 (1 + i).toUInt32 4 maxDepth 0
    let img ← readRGBA 1
    let mut sum := 0
    for i in [0:w*h] do
      sum := sum + img[4*i]!.toNat + img[4*i+1]!.toNat + img[4*i+2]!.toNat
    let mean := sum.toFloat / (3 * w * h).toFloat
    let pass := mean > 5
    ok := ok && pass
    IO.println s!"demo-selftest {name} mean={(mean * 10).round / 10} {if pass then "ok" else "FAIL"}"
  IO.println s!"demo-selftest {if ok then "PASS" else "FAIL"}"
  return if ok then 0 else 1
/-- H121: Metal light-grid culling (port of H39), grid off vs on in one process. Frame times are
interleaved ABBA rounds of 1-spp frames; the image check renders 64 spp as 16 x 4-spp chunks with
the same seeds for both settings. Prints `H121 RESULT` and returns 0 iff lights128 >= 2.0x,
lights32 >= 1.3x and the worst tile difference <= 0.1. -/
def h121 (w h : Nat) : IO UInt32 := do
  let r2 (x : Float) := (x * 100).round / 100
  let mut pass := true
  let mut line := ""
  for name in ["lights32", "lights128"] do
    let s := sceneNamed name 0.7
    let camBuf := (sceneCamera name).toBuffer (w.toFloat / h.toFloat)
    metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
    metalSetOptions 0 0 1
    setHistory 0
    let mut offs : Array Float := #[]
    let mut ons : Array Float := #[]
    for r in [0:4] do
      let order : List UInt32 := if r % 2 == 0 then [0, 1] else [1, 0]
      for g in order do
        metalSetLightGrid g
        for f in [0:3] do metalRender camBuf f.toUInt32 (10 + f).toUInt32 1 maxDepth 0
        let t0 ← IO.monoNanosNow
        for f in [0:20] do metalRender camBuf f.toUInt32 (100 + f).toUInt32 1 maxDepth 0
        let ms := ((← IO.monoNanosNow) - t0).toFloat / 1e6 / 20
        if g == 0 then offs := offs.push ms else ons := ons.push ms
    let mut imgs : Array ByteArray := #[]
    for g in [0, 1] do
      metalSetLightGrid g.toUInt32
      for c in [0:16] do metalRender camBuf c.toUInt32 (4242 + c).toUInt32 4 maxDepth 0
      imgs := imgs.push (← readRGBA 1)
    let (_, tile) := compareRGBA w h imgs[0]! imgs[1]!
    let mOff := offs.foldl (· + ·) 0 / offs.size.toFloat
    let mOn := ons.foldl (· + ·) 0 / ons.size.toFloat
    let speedup := mOff / mOn
    let need := if name == "lights128" then 2.0 else 1.3
    if speedup < need || tile > 0.1 then pass := false
    IO.println s!"[h121] {name} ({s.count} prims): off {r2 mOff} ms {offs.toList.map r2} on {r2 mOn} ms {ons.toList.map r2} speedup {r2 speedup}x (need {need}) worst tile {r2 tile}"
    line := line ++ s!" {name}={r2 speedup}x tile={r2 tile}"
  metalSetLightGrid 1
  IO.println s!"H121 RESULT{line} threshold=lights128>=2.0,lights32>=1.3,tile<=0.1"
  return if pass then 0 else 1

end PathTracer.App
