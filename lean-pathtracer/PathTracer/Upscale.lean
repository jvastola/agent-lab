import PathTracer.App

/-! H50: MetalFX upscaling harness (`pathtracer upscale`).

Compares, at equal ray budget, (i) native W×H at N spp, (ii) (W/2)×(H/2) at 4N spp plus
MTLFXSpatialScaler, (iii) the same half-res render with MTLFXTemporalScaler over a scripted
camera pan (depth + motion vectors from the kernel, Halton jitter), each against a converged
native reference. Reports rmse, ms per frame and efficiency 1/(mse·time). -/

namespace PathTracer.App
open PathTracer FFI

/-- Halton sequence value in (0,1) for index `i` (1-based) and base `b`. -/
def halton (i b : Nat) : Float := Id.run do
  let mut f : Float := 1
  let mut r : Float := 0
  let mut n := i
  for _ in [0:24] do
    if n > 0 then
      f := f / b.toFloat
      r := r + f * (n % b).toFloat
      n := n / b
  return r

/-- Mean squared error (8-bit levels², 3 channels) over the rectangle [x0,x1) × [y0,y1). -/
def rectMse (w : Nat) (a b : ByteArray) (x0 y0 x1 y1 : Nat) : Float := Id.run do
  let mut se : Float := 0
  let mut n : Nat := 0
  for y in [y0:y1] do
    for x in [x0:x1] do
      for c in [0:3] do
        let d := (a[4 * (y * w + x) + c]!).toNat.toFloat - (b[4 * (y * w + x) + c]!).toNat.toFloat
        se := se + d * d
        n := n + 1
  return if n == 0 then 0 else se / n.toFloat

/-- Pixel rectangle around a sphere (screen-space bound, 15% margin) for the camera. -/
def sphereRect (cam : Camera) (w h : Nat) (c : Float × Float × Float) (r : Float) : Nat × Nat × Nat × Nat :=
  let b := cam.toBuffer (w.toFloat / h.toFloat)
  let vx := c.1 - b[0]!
  let vy := c.2.1 - b[1]!
  let vz := c.2.2 - b[2]!
  let z := vx * b[3]! + vy * b[4]! + vz * b[5]!
  let x := (vx * b[6]! + vy * b[7]! + vz * b[8]!) / z / (b[13]! * b[12]!)
  let y := (vx * b[9]! + vy * b[10]! + vz * b[11]!) / z / b[12]!
  let px := (x * 0.5 + 0.5) * w.toFloat
  let py := (0.5 - y * 0.5) * h.toFloat
  let rad := r / z / b[12]! * h.toFloat / 2 * 1.15
  let cl (v : Float) (hi : Nat) : Nat := if v < 0 then 0 else if v > hi.toFloat then hi else v.toUInt64.toNat
  (cl (px - rad) w, cl (py - rad) h, cl (px + rad) w, cl (py + rad) h)

def medianF (xs : Array Float) : Float :=
  let s := xs.qsort (· < ·)
  if s.isEmpty then 0 else s[s.size / 2]!

def minF (xs : Array Float) : Float := xs.foldl min (xs.getD 0 0)

def meanF (xs : Array Float) : Float :=
  if xs.isEmpty then 0 else xs.foldl (· + ·) 0 / xs.size.toFloat

/-- Render `spp` samples per pixel in dispatches of at most `chunk` (GPU watchdog). -/
def renderSpp (camBuf : FloatArray) (seed spp chunk : Nat) : IO Unit := do
  let mut done := 0
  let mut i := 0
  while done < spp do
    let n := min chunk (spp - done)
    metalRender camBuf i.toUInt32 (seed + i).toUInt32 n.toUInt32 maxDepth 0
    done := done + n
    i := i + 1

def nowMs : IO Float := do return (← IO.monoNanosNow).toFloat / 1e6

/-- One H50 experiment per scene. Returns (spatialPass, temporalPass) for the acceptance rule. -/
structure Flip where
  mv : Float := 1
  jx : Float := 1
  jy : Float := 1

def upscaleScene (name : String) (mirror : Float × Float × Float × Float) (w h rounds : Nat) (flip : Flip) :
    IO (Bool × Bool) := do
  let r2 (x : Float) := (x * 100).round / 100
  let hw := w / 2
  let hh := h / 2
  let s := sceneNamed name 0.7
  let cam0 := sceneCamera name
  let empty : FloatArray := FloatArray.empty
  metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
  metalSetOptions 0 0 1
  setHistory 0
  let (mcx, mcy, mcz, mr) := mirror
  -- converged references: still camera (256 spp) and the pan frames that are evaluated (128 spp)
  let nFrames := 60
  let evalFrames := (List.range 5).map (fun i => 12 + 10 * i)
  let panCam (f : Nat) : Camera := { cam0 with yaw := cam0.yaw - 0.12 + 0.004 * f.toFloat }
  upAux 0 0 0 empty
  let aspect := w.toFloat / h.toFloat
  let camBuf0 := cam0.toBuffer aspect
  renderSpp camBuf0 7001 256 4
  let refStill ← readRGBA 1
  let mut refPan : Array ByteArray := #[]
  for f in evalFrames do
    renderSpp ((panCam f).toBuffer aspect) (9000 + f) 128 4
    refPan := refPan.push (← readRGBA 1)
  IO.println s!"== {name} {w}x{h}: reference 256 spp (still), 128 spp (pan frames {evalFrames.head!}..{evalFrames.getLast!} step 10)"
  let sup ← upSupported
  IO.println s!"MetalFX support: spatial={sup &&& 1 != 0} temporal={sup &&& 2 != 0}"
  let trials := 4
  let (mx0, my0, mx1, my1) := sphereRect cam0 w h (mcx, mcy, mcz) mr
  IO.println s!"mirror sphere rect (still cam): [{mx0},{my0}]-[{mx1},{my1}]"
  -- results[nIdx] per round: (nat mse, nat ms, sp mse, sp ms, tp mse, tp ms, mirror mse nat/sp/tp)
  let ns := [1, 2, 4]
  let mut spOk := 0
  let mut tpOk := 0
  let mut ratiosSp : Array (Array Float) := ns.toArray.map (fun _ => #[])
  let mut ratiosTp : Array (Array Float) := ns.toArray.map (fun _ => #[])
  IO.println "round N | native mse ms | spatial mse ms (eff x) mirror-mse nat/sp | temporal-pan mse ms (eff x) mirror-mse nat/tp   [mse in levels^2]"
  for round in [0:rounds] do
    for (n, ni) in ns.zipIdx do
      -- (i) native N spp, (ii) half-res 4N spp + spatial; `trials` seeds, interleaved
      let mut nMse : Array Float := #[]
      let mut nMs : Array Float := #[]
      let mut nMir : Array Float := #[]
      let mut sMse : Array Float := #[]
      let mut sMs : Array Float := #[]
      let mut sMir : Array Float := #[]
      upResize hw.toUInt32 hh.toUInt32
      upAux 4 0 0 empty
      upCreate 1 hw.toUInt32 hh.toUInt32 w.toUInt32 h.toUInt32
      for t in [0:trials + 1] do
        let seed := 100 + 53 * t + 1000 * round
        -- native
        upResize w.toUInt32 h.toUInt32
        upAux 0 0 0 empty
        let t0 ← nowMs
        renderSpp camBuf0 seed n 4
        let t1 ← nowMs
        let imgN ← readRGBA 1
        -- spatial
        upResize hw.toUInt32 hh.toUInt32
        upAux 4 0 0 empty
        let camH := cam0.toBuffer aspect
        let t2 ← nowMs
        renderSpp camH seed (4 * n) 8
        upRun 0 0 1 1 0
        let t3 ← nowMs
        let imgS ← upRead w.toUInt32 h.toUInt32
        if t > 0 then   -- first trial is warm-up
          nMse := nMse.push (compareRGBA w h imgN refStill).1
          nMs := nMs.push (t1 - t0)
          nMir := nMir.push (rectMse w imgN refStill mx0 my0 mx1 my1)
          sMse := sMse.push (compareRGBA w h imgS refStill).1
          sMs := sMs.push (t3 - t2)
          sMir := sMir.push (rectMse w imgS refStill mx0 my0 mx1 my1)
      let nm := meanF nMse
      let nt := minF nMs
      let sm := meanF sMse
      let st := minF sMs
      let effS := (nm * nt) / (sm * st)
      ratiosSp := ratiosSp.modify ni (·.push effS)
      -- (iii) camera pan: native vs temporal scaler
      -- native pan
      upResize w.toUInt32 h.toUInt32
      upAux 0 0 0 empty
      let mut pnMse : Array Float := #[]
      let mut pnMs : Array Float := #[]
      let mut pnMir : Array Float := #[]
      for f in [0:nFrames] do
        let cb := (panCam f).toBuffer aspect
        let t0 ← nowMs
        renderSpp cb (5000 + f) n 4
        let t1 ← nowMs
        pnMs := pnMs.push (t1 - t0)
        if let some k := evalFrames.findIdx? (· == f) then
          let img ← readRGBA 1
          pnMse := pnMse.push (compareRGBA w h img refPan[k]!).1
          let (a0, b0, a1, b1) := sphereRect (panCam f) w h (mcx, mcy, mcz) mr
          pnMir := pnMir.push (rectMse w img refPan[k]! a0 b0 a1 b1)
      -- temporal pan
      let mut ptMse : Array Float := #[]
      let mut ptMs : Array Float := #[]
      let mut ptMir : Array Float := #[]
      let mut tpErr := ""
      upResize hw.toUInt32 hh.toUInt32
      if sup &&& 2 != 0 then
        upCreate 2 hw.toUInt32 hh.toUInt32 w.toUInt32 h.toUInt32
        for f in [0:nFrames] do
          let cb := (panCam f).toBuffer aspect
          let prev := (panCam (if f == 0 then 0 else f - 1)).toBuffer aspect
          let jx := (halton (f + 1) 2 - 0.5) * flip.jx
          let jy := (halton (f + 1) 3 - 0.5) * flip.jy
          upAux 7 jx jy prev
          let t0 ← nowMs
          renderSpp cb (6000 + f) (4 * n) 8
          upRun jx jy flip.mv flip.mv (if f == 0 then 1 else 0)
          let t1 ← nowMs
          ptMs := ptMs.push (t1 - t0)
          if let some k := evalFrames.findIdx? (· == f) then
            let img ← upRead w.toUInt32 h.toUInt32
            ptMse := ptMse.push (compareRGBA w h img refPan[k]!).1
            let (a0, b0, a1, b1) := sphereRect (panCam f) w h (mcx, mcy, mcz) mr
            ptMir := ptMir.push (rectMse w img refPan[k]! a0 b0 a1 b1)
      else tpErr := "temporal scaler unsupported"
      let pm := meanF pnMse
      let pt := medianF pnMs
      let tm := meanF ptMse
      let tt := medianF ptMs
      let effT := if ptMse.isEmpty then 0 else (pm * pt) / (tm * tt)
      ratiosTp := ratiosTp.modify ni (·.push effT)
      IO.println s!"  r{round} N={n} | {r2 nm} {r2 nt}ms | {r2 sm} {r2 st}ms ({r2 effS}x) mir {r2 (meanF nMir)}/{r2 (meanF sMir)} | pan: native {r2 pm} {r2 pt}ms; temporal {r2 tm} {r2 tt}ms ({r2 effT}x) mir {r2 (meanF pnMir)}/{r2 (meanF ptMir)} {tpErr}"
  upAux 0 0 0 empty
  upResize w.toUInt32 h.toUInt32
  IO.println "summary (median efficiency ratio over rounds):"
  for (n, ni) in ns.zipIdx do
    let es := medianF ratiosSp[ni]!
    let et := medianF ratiosTp[ni]!
    if es ≥ 1.5 then spOk := spOk + 1
    if et ≥ 2.0 then tpOk := tpOk + 1
    IO.println s!"  {name} N={n}: spatial {r2 es}x (need 1.5), temporal {r2 et}x (need 2.0); spatial all rounds {ratiosSp[ni]!.map r2}, temporal {ratiosTp[ni]!.map r2}"
  return (spOk ≥ 2, tpOk ≥ 1)

/-- `pathtracer upscale [W H] [--mvneg] [--jxneg] [--jyneg] [--rounds R]`. Exit 0 = H50 met. -/
def upscale (w h : Nat) (rounds : Nat) (flip : Flip) : IO UInt32 := do
  let sup ← upSupported
  if sup == 0 then
    IO.println "H50 RESULT metalfx=unsupported threshold=spatial>=1.5x,temporal>=2x"
    return 2
  let mut spAll := true
  let mut tpAll := true
  for (name, mir) in [("showcase", ((25.0 : Float), (13.0 : Float), (45.0 : Float), (13.0 : Float))),
                       ("gallery", (25.0, 14.9, 47.0, 3.5))] do
    let (a, b) ← upscaleScene name mir w h rounds flip
    spAll := spAll && a
    tpAll := tpAll && b
  let tp := if sup &&& 2 == 0 then "n/a" else if tpAll then "pass" else "fail"
  IO.println s!"H50 RESULT spatial={if spAll then "pass" else "fail"} temporal={tp} threshold=spatial>=1.5x(2of3 N),temporal>=2.0x(1of3 N),both scenes"
  return if spAll && tpAll then 0 else 1

end PathTracer.App
