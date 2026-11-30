import PathTracer.App

namespace PathTracer.App
open PathTracer FFI

/-- Scripted camera path for H46: a pan (yaw ±0.15 rad, about 2.4 px per frame at 640x360) combined
with a dolly (20 units forward and back) over `n` frames. -/
def reprojectCamera (base : Camera) (f n : Nat) : Camera :=
  let t := f.toFloat / n.toFloat
  { base with yaw := base.yaw + 0.15 * Float.sin (6.2831853 * t)
              pz := base.pz - 20 * (Float.sin (3.1415927 * t)) ^ 2 }

/-- H46 harness: temporal reprojection of the accumulation buffer under camera motion.
120 frames at 2 spp/frame on a pan + dolly path; reset-on-motion (today's viewer) vs reprojection.
Error per sampled frame (every 10th) against a converged reference rendered at that frame's camera
(256 spp in 4-spp chunks, cached across both modes); worst 16x16 tile mean error (ghosting); ms/frame
from interleaved timing passes without readback. Exit code per the H46 acceptance rule. -/
def reproject (w h : Nat) : IO UInt32 := do
  let r2 (x : Float) := (x * 100).round / 100
  let n := 120
  let mut ok := true
  for name in ["showcase", "gallery"] do
    let s := sceneNamed name 0.7
    let base := sceneCamera name
    let aspect := w.toFloat / h.toFloat
    let camAt (f : Nat) := (reprojectCamera base f n).toBuffer aspect
    metalInit (← kernelSrc) s.data w.toUInt32 h.toUInt32
    setHistory 0
    metalSetOptions 8 0 1
    let mut refs : Array ByteArray := #[]
    for k in [0:n/10] do
      let cb := camAt (k * 10)
      for i in [0:64] do
        metalRender cb i.toUInt32 (900000 + k * 1000 + i).toUInt32 4 maxDepth 0
      refs := refs.push (← readRGBA 1)
    let run (reproj : Bool) (read : Bool) : IO (Array (Float × Float) × Array Float) := do
      metalSetOptions 8 0 (if reproj then 2 else 1)
      let mut errs : Array (Float × Float) := #[]
      let mut ms : Array Float := #[]
      for f in [0:n] do
        let cb := camAt f
        let t0 ← IO.monoNanosNow
        metalRender cb (if reproj then f.toUInt32 else 0) (5000 + f).toUInt32 2 maxDepth 2
        ms := ms.push (((← IO.monoNanosNow) - t0).toFloat / 1e6)
        if read && f % 10 == 0 then
          let img ← readRGBA 1
          let (mse, tile) := compareRGBA w h img refs[f / 10]!
          errs := errs.push (mse.sqrt, tile)
      return (errs, ms)
    let (eReset, _) ← run false true
    let (eRe, _) ← run true true
    -- GPU is shared: pool per-frame times over 3 alternating passes, compare 10th percentiles
    let mut msReset : Array Float := #[]
    let mut msRe : Array Float := #[]
    for _ in [0:3] do
      msReset := msReset ++ (← run false false).2
      msRe := msRe ++ (← run true false).2
    let p10 (a : Array Float) : Float := (a.qsort (· < ·))[a.size / 10]!
    let mean (a : Array (Float × Float)) (g : Float × Float → Float) :=
      (a.foldl (fun x p => x + g p) 0) / a.size.toFloat
    let mx (a : Array (Float × Float)) := a.foldl (fun x p => max x p.2) 0
    IO.println s!"{name}: per sampled frame rmse (reset | reproj), worst tile (reset | reproj)"
    for k in [0:eReset.size] do
      IO.println s!"   f{k*10}: {r2 eReset[k]!.1} | {r2 eRe[k]!.1}   tile {r2 eReset[k]!.2} | {r2 eRe[k]!.2}"
    let mR := mean eReset (·.1)
    let mP := mean eRe (·.1)
    let ratio := mR / mP
    let tR := mx eReset
    let tP := mx eRe
    let ovh := p10 msRe - p10 msReset
    let pass := ratio ≥ 1.5 && tP ≤ 1.2 * tR && ovh ≤ 1.0
    ok := ok && pass
    IO.println s!"{if pass then "PASS" else "FAIL"} {name}: mean rmse reset {r2 mR} reproj {r2 mP} ratio {r2 ratio}x (need 1.5) | worst tile reset {r2 tR} reproj {r2 tP} (limit x1.2) | ms/frame p10 reset {r2 (p10 msReset)} reproj {r2 (p10 msRe)} overhead {r2 ovh} (limit 1.0)"
    metalSetOptions 8 0 1
  return if ok then 0 else 1

end PathTracer.App
