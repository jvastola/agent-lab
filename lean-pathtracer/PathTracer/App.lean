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
def LeanCpu.frame (st : LeanCpu) (s : Scene) (cam : FloatArray) (w h accum seed spp : Nat) :
    LeanCpu × ByteArray :=
  let nb := st.bands.size
  let total := (accum + 1) * spp
  -- `zipIdx` + `map` hand each band to its task with refcount 1, so the in-place
  -- `set!`s never copy. Tasks run on Lean's worker pool (one thread per core).
  let tasks := st.bands.zipIdx.map fun (band, b) =>
    Task.spawn fun _ =>
      let band := if accum == 0 then zeroFill band else band
      let band := Fast.renderBand s cam w h (b * h / nb) ((b + 1) * h / nb) seed spp band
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

def viewer (w h scale : Nat) : IO Unit := do
  let s := cornell
  -- The window lives in the sdl-host helper (plain C, true main thread);
  -- this process only renders and pipes RGBA frames to it.
  let host ← Host.spawn w h scale "Lean path tracer"
  metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
  cInit s.data w.toUInt32 h.toUInt32
  IO.println "controls: drag mouse / arrows = look, WASD = move, Q/E = down/up, shift = fast"
  IO.println "          1 = Metal, 2 = C, 3 = pure Lean, [ ] = spp per frame, R = reset, Esc = quit"
  let aspect := w.toFloat / h.toFloat
  let mut cam : Camera := {}
  let mut backend := Backend.metal
  let mut spp := 1
  let mut accum := 0
  let mut seed : Nat := 1
  let mut leanSt := LeanCpu.new w h
  let mut last ← IO.monoNanosNow
  let mut statT := last
  let mut statFrames := 0
  let mut inp := Host.zeroInput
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
    spp := if sppD > 0 then min 64 (spp * 2) else if sppD < 0 then max 1 (spp / 2) else spp
    if moved || inp[8]! > 0 || sppD != 0 || newBackend.isSome then accum := 0
    if let some nb := newBackend then backend := nb
    let camBuf := cam.toBuffer aspect
    let img ← match backend with
    | .metal => do metalRender camBuf accum.toUInt32 seed.toUInt32 spp.toUInt32 maxDepth; readRGBA 1
    | .c => do cRender camBuf accum.toUInt32 seed.toUInt32 spp.toUInt32 maxDepth; readRGBA 2
    | .lean => do
      let (st, im) := leanSt.frame s camBuf w h accum seed spp
      leanSt := st
      pure im
    inp ← Host.present host img
    if inp[0]! > 0 then break
    accum := accum + 1
    seed := seed + 1
    statFrames := statFrames + 1
    let el := (now - statT).toFloat / 1e9
    if el > 0.5 then
      let fps := statFrames.toFloat / el
      let ms := fps * (w * h * spp).toFloat / 1e6
      Host.setTitle host s!"{backend.name} | {w}x{h} | {fps.round} fps | {ms.round} Msamples/s | {spp} spp/frame | {accum * spp} spp total"
      statT := now
      statFrames := 0
  Host.quit host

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
    let fps ← timeFrames secs fun i => metalRender camBuf i.toUInt32 (i + 1).toUInt32 1 maxDepth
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
      metalRender camBuf 0 7 screens.toUInt32 maxDepth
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

/-- Fails with exit code 1 when any tile-mean difference exceeds `tol` levels. -/
def check (w h spp : Nat) (tol : Float) : IO UInt32 := do
  let s := cornell
  metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
  cInit s.data w.toUInt32 h.toUInt32
  let mut ok := true
  for (name, cam) in checkCameras do
    let camBuf := cam.toBuffer (w.toFloat / h.toFloat)
    metalRender camBuf 0 7 spp.toUInt32 maxDepth
    let m ← readRGBA 1
    cRender camBuf 0 7 spp.toUInt32 maxDepth
    let c ← readRGBA 2
    let (_, l) := (LeanCpu.new w h).frame s camBuf w h 0 7 spp
    for (pair, a, b) in [("metal-c", m, c), ("c-lean", c, l), ("metal-lean", m, l)] do
      let (mse, tile) := compareRGBA w h a b
      let pass := tile ≤ tol
      ok := ok && pass
      IO.println s!"{if pass then "PASS" else "FAIL"}  {name}  {pair}: mse {(mse*100).round/100}, max tile-mean diff {(tile*100).round/100} (tol {tol})"
  IO.println (if ok then "all backends agree" else "BACKENDS DISAGREE")
  return if ok then 0 else 1

end PathTracer.App
