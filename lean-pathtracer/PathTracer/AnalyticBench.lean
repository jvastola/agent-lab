import PathTracer.App
import PathTracer.FFI
import PathTracer.Scene
import PathTracer.Analytic
/-! H49/H39 measurement harnesses (C backend only, no Metal needed).

- `directBench`: H49 analytic direct light vs classic NEE at equal time
  (depth 1 isolates direct light), plus converged-bias (worst tile) check.
- `lightBench`: H39 culled vs unculled C frame time on lights8/32/128 plus
  the culled-vs-plain tile-difference check.
-/


namespace PathTracer.AnalyticBench
open PathTracer FFI

/-- Time one action in milliseconds. -/
def timedMs (act : IO Unit) : IO Float := do
  let t0 ← IO.monoNanosNow
  act
  let t1 ← IO.monoNanosNow
  return (t1 - t0).toFloat / 1e6

def r2 (x : Float) : Float := (x * 100).round / 100

/-- Fresh C render of `spp` samples (accum 0), returning ms and the image. -/
def freshC (s : Scene) (cam : FloatArray) (w h seed spp : Nat) (depth : UInt32) : IO (Float × ByteArray) := do
  cInit s.data w.toUInt32 h.toUInt32
  let ms ← timedMs (cRender cam 0 seed.toUInt32 spp.toUInt32 depth)
  return (ms, ← readRGBA 2)

/-- Converged C reference: `rounds` x `spp`-spp chained accumulations. -/
def convergeC (s : Scene) (cam : FloatArray) (w h : Nat) (depth : UInt32)
    (rounds spp : Nat) (seed0 : Nat) : IO ByteArray := do
  cInit s.data w.toUInt32 h.toUInt32
  for i in [0:rounds] do
    cRender cam i.toUInt32 (seed0 + i).toUInt32 spp.toUInt32 depth
  readRGBA 2

/-- H49: analytic direct light vs NEE at equal time (depth 1 = direct light).
Showcase gates the hypothesis; lights32 is reported. Prints `H49 RESULT` and
returns the exit code. -/
def directBench (w h : Nat) : IO UInt32 := do
  setNoNee 0; setHistory 0; cSetCull 0; cSetAnalytic 0
  let cam := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  let mut pass := true
  let mut line := ""
  for sceneName in ["showcase", "lights32"] do
    IO.eprintln s!"[h49-progress] scene={sceneName} start"
    let s := sceneNamed sceneName 0.7
    cSetAnalytic 0
    let ref ← convergeC s cam w h 1 32 64 1000
    -- per-spp cost of each mode: 4 interleaved 8-spp reps
    let mut tN : Array Float := #[]
    let mut tA : Array Float := #[]
    for r in [0:4] do
      cSetAnalytic 0
      let (a, _) ← freshC s cam w h (5000 + r) 8 1
      cSetAnalytic 1
      let (b, _) ← freshC s cam w h (5000 + r) 8 1
      tN := tN.push (a / 8); tA := tA.push (b / 8)
    let n := (tN[0]! + tN[1]! + tN[2]! + tN[3]!) / 4
    let a := (tA[0]! + tA[1]! + tA[2]! + tA[3]!) / 4
    let budget := n * 8
    let sppA := max 1 (budget / a).round.toUInt32.toNat
    -- 3 interleaved equal-time rounds
    let mut ratios : Array Float := #[]
    for q in [0:3] do
      cSetAnalytic 0
      let (msN, imgN) ← freshC s cam w h (9000 + q) 8 1
      let (mseN, _) := App.compareRGBA w h imgN ref
      cSetAnalytic 1
      let (msA, imgA) ← freshC s cam w h (9000 + q) sppA 1
      let (mseA, _) := App.compareRGBA w h imgA ref
      let eN := 1 / (mseN * msN + 1e-9)
      let eA := 1 / (mseA * msA + 1e-9)
      let ratio := eA / eN
      ratios := ratios.push ratio
      IO.eprintln s!"[h49-progress] {sceneName} round{q} done"
      IO.println s!"[h49] {sceneName} round{q}: NEE mse={r2 mseN} {r2 msN}ms spp=8 | ANA mse={r2 mseA} {r2 msA}ms spp={sppA} | eff-ratio={r2 ratio}"
    let gmean := (ratios[0]! * ratios[1]! * ratios[2]!) ^ (1.0 / 3.0)
    -- converged bias of the analytic mode vs the NEE reference
    cSetAnalytic 1
    let conv ← convergeC s cam w h 1 16 64 77000
    let (_, tile) := App.compareRGBA w h conv ref
    cSetAnalytic 0
    let convN ← convergeC s cam w h 1 16 64 77000
    let (_, tileN) := App.compareRGBA w h convN ref
    IO.eprintln s!"[h49-progress] {sceneName} conv done"
    IO.println s!"[h49] {sceneName}: per-spp NEE={r2 n}ms ANA={r2 a}ms sppA={sppA} gmean-eff={r2 gmean} bias-tile={r2 tile} (nee-self-tile={r2 tileN})"
    if sceneName == "showcase" then
      line := s!"H49 RESULT eff={r2 gmean} bias={r2 tile} threshold=eff>=2.0,bias<=1.5"
      if gmean < 2.0 || tile > 1.5 then pass := false
  cSetAnalytic 0
  IO.println line
  return if pass then 0 else 1

/-- H39: culled vs unculled C frame time on many-light scenes. Prints
`H39 RESULT` and returns the exit code. -/
def lightBench (w h : Nat) : IO UInt32 := do
  setNoNee 0; setHistory 0; cSetAnalytic 0; cSetCull 0
  let cam := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  let mut pass := true
  let mut line := ""
  for sceneName in ["lights8", "lights32", "lights128"] do
    IO.eprintln s!"[h39-progress] scene={sceneName} start"
    let s := sceneNamed sceneName 0.7
    cInit s.data w.toUInt32 h.toUInt32
    -- interleaved 1-spp timing reps, alternating order per round
    let mut offs : Array Float := #[]
    let mut ons : Array Float := #[]
    for r in [0:4] do
      if r % 2 == 0 then
        cSetCull 0
        offs := offs.push (← timedMs (cRender cam 0 (200 + r).toUInt32 1 5))
        cSetCull 1
        ons := ons.push (← timedMs (cRender cam 0 (200 + r).toUInt32 1 5))
      else
        cSetCull 1
        ons := ons.push (← timedMs (cRender cam 0 (200 + r).toUInt32 1 5))
        cSetCull 0
        offs := offs.push (← timedMs (cRender cam 0 (200 + r).toUInt32 1 5))
    let mOff := (offs[0]! + offs[1]! + offs[2]! + offs[3]!) / 4
    let mOn := (ons[0]! + ons[1]! + ons[2]! + ons[3]!) / 4
    let speedup := mOff / mOn
    -- same-seed renders must agree (expected exactly 0)
    cSetCull 0
    let (_, imgOff) ← freshC s cam w h 42 8 5
    cSetCull 1
    let (_, imgOn) ← freshC s cam w h 42 8 5
    let (_, tile) := App.compareRGBA w h imgOff imgOn
    cSetCull 0
    IO.println s!"[h39] {sceneName}: off={r2 mOff}ms {offs} on={r2 mOn}ms {ons} speedup={r2 speedup} tilediff={r2 tile}"
    if sceneName == "lights128" then
      line := s!"H39 RESULT speedup={r2 speedup} tilediff={r2 tile} threshold=speedup>=2.0,tilediff<=0.1"
      if speedup < 2.0 || tile > 0.1 then pass := false
  IO.println line
  return if pass then 0 else 1



end PathTracer.AnalyticBench
