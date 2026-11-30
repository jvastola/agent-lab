import PathTracer.Scene
import PathTracer.FFI
import PathTracer.Host

namespace PathTracer.App
open PathTracer FFI

/-! ## Rasterized G-buffer vs ray-cast primary (H47/H48)

`raster [W H] [--cpu]`: for each probe scene, run the Metal render-pipeline
G-buffer (walls/lights as quads, spheres as impostor quads with an exact
per-pixel solve) and the compute center-ray-cast baseline over the same scene
and camera, report per-pixel object-ID agreement (H47) and interleaved timings
(H48). With `--cpu` both passes use the C fallback in `native/raster.m`.
-/

/-- Metal shader source for the raster G-buffer. -/
def rasterSrc : IO String := do IO.FS.readFile (← Host.projectFile "native/raster.metal")

/-- Probe scenes: (name, primitive count for the report). -/
def rasterScenes : List String := ["showcase", "lights32", "lights128", "spheres1000"]

/-- Percent (0-100) of pixels with identical object IDs in `a` vs `b`
(4 bytes LE per pixel), plus the differing-pixel count. -/
def idAgreement (a b : ByteArray) : Float × Nat := Id.run do
  let n := a.size / 4
  let mut same := 0
  for i in [0:n] do
    let eq := a[4*i]! == b[4*i]! && a[4*i+1]! == b[4*i+1]! &&
      a[4*i+2]! == b[4*i+2]! && a[4*i+3]! == b[4*i+3]!
    if eq then same := same + 1
  return (100 * same.toFloat / n.toFloat, n - same)

/-- Mean and max absolute difference of ray t on pixels where both hit. -/
def depthAgreement (da db : FloatArray) (ia ib : ByteArray) : Float × Float := Id.run do
  let n := da.size
  let mut se : Float := 0
  let mut worst : Float := 0
  let mut k := 0
  for i in [0:n] do
    let hitA := ia[4*i]! != 0 || ia[4*i+1]! != 0 || ia[4*i+2]! != 0 || ia[4*i+3]! != 0
    let hitB := ib[4*i]! != 0 || ib[4*i+1]! != 0 || ib[4*i+2]! != 0 || ib[4*i+3]! != 0
    if hitA && hitB then
      let d := Float.abs (da[i]! - db[i]!)
      se := se + d
      if d > worst then worst := d
      k := k + 1
  return (if k == 0 then (0, 0) else (se / k.toFloat, worst))

/-- `pathtracer raster [W H] [--cpu]`: ID agreement (H47) + interleaved timings (H48). -/
def raster (w h : Nat) (cpu : Bool) : IO Unit := do
  let backend : UInt32 := if cpu then 1 else 0
  let camBuf := ({} : Camera).toBuffer (w.toFloat / h.toFloat)
  let s0 := sceneNamed "showcase" 0
  if !cpu then
    try
      rasterInit (← rasterSrc) s0.data w.toUInt32 h.toUInt32
    catch _ =>
      IO.println "NO_METAL raster shader compile failed"
      IO.Process.exit 2
    if (← rasterHasMetal) == 0 then
      IO.println "NO_METAL raster G-buffer needs a Metal device"
      IO.Process.exit 2
  else
    rasterInit "" s0.data w.toUInt32 h.toUInt32
  IO.println s!"raster backend={if cpu then "cpu" else "metal"} size={w}x{h}"
  for name in rasterScenes do
    let s := sceneNamed name 0
    rasterSetScene s.data
    -- warm-up (GPU clocks, pipeline state) before timing
    rasterRun backend 0 camBuf
    rasterRun backend 1 camBuf
    -- 5 interleaved timed rounds per mode
    let mut tr : Nat := 0
    let mut tc : Nat := 0
    for _ in [0:5] do
      let t0 ← IO.monoNanosNow
      rasterRun backend 0 camBuf
      tr := tr + (← IO.monoNanosNow) - t0
      let t1 ← IO.monoNanosNow
      rasterRun backend 1 camBuf
      tc := tc + (← IO.monoNanosNow) - t1
    -- fresh runs for the buffers that are compared
    rasterRun backend 0 camBuf
    let ia ← rasterIds 0
    let da ← rasterDepths 0
    rasterRun backend 1 camBuf
    let ib ← rasterIds 1
    let db ← rasterDepths 1
    let (pct, differs) := idAgreement ia ib
    let (dmean, dworst) := depthAgreement da db ia ib
    let r2 (x : Float) := (x * 100).round / 100
    IO.println s!"raster scene={name} prims={s.count} match={r2 pct} differs={differs} total={w * h} depthMean={r2 dmean} depthWorst={r2 dworst}"
    let rms := tr.toFloat / 5 / 1e6
    let cms := tc.toFloat / 5 / 1e6
    let ratio := if cms == 0 then 0 else rms / cms
    IO.println s!"timing scene={name} prims={s.count} raster_ms={r2 rms} ray_ms={r2 cms} ratio={r2 ratio}"

end PathTracer.App
