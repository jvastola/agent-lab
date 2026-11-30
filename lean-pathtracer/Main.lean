import PathTracer.AnalyticBench
import PathTracer.App
import PathTracer.Mesh
import PathTracer.Raster
import PathTracer.Reproject
import PathTracer.Upscale

open PathTracer

def usage : String := "usage:
  pathtracer [view] [W H] [scale] [--frames N] [--scene NAME] [--depth B] [--reproject] [--upscale spatial|temporal]  real-time viewer (--reproject: keep accumulation across camera moves, H46)
  pathtracer bench [W H] [secs] [spp] [bands]  headless benchmark (+ screenshots at spp; Lean bands, default 16)
  pathtracer check [W H SPP] [--no-metal] [--no-nee]  assert Metal, C and Lean agree (tile means, tol 1.5); --no-metal: C vs Lean only
  pathtracer quality [W H]            MSE vs spp, C/Lean x NEE on/off (CSV; equal-quality harness)
  pathtracer shot [scene] [W H SPP T10] [out.ppm]  offline Metal screenshot (T10 = time × 10)
  pathtracer temporal [W H]           viewer schedule replay: deterioration + trail tests (H38)
  pathtracer restir [W H]             uniform NEE vs RIS as light count grows (H35/H36)
  pathtracer perf [W H]               H119: Metal frame time, BVH off vs on, per scene
  pathtracer h121 [W H]               H121: Metal light-grid culling off vs on (port of H39)
  pathtracer reproject [W H]          H46: temporal reprojection vs reset-on-motion, 120-frame camera path
  pathtracer noise [W H]              early-frame noise vs clamp and spp (viewer quality)
  pathtracer h49 [W H]                H49: analytic direct light vs NEE, C backend (directBench)
  pathtracer h39 [W H]                H39: light-grid culling A/B, C backend (lightBench)
  pathtracer render [W H SPP] [out.ppm]  original verified offline renderer
  pathtracer raster [W H] [--cpu]  G-buffer raster vs ray-cast IDs + timings (H47/H48)
  pathtracer upscale [W H] [--rounds R] [--mvneg] [--jxneg] [--jyneg]  H50: MetalFX spatial/temporal upscaling vs native
  pathtracer h52 [W H SPP]  tessellated-vs-analytic sphere convergence (H52, C backend)
  pathtracer demo                     real-time viewer on gallery; N / B cycle the demo scenes (H120)
  pathtracer demo-selftest            every demo scene built + rendered via Metal, image mean > 5 (H120)"

def main (args : List String) : IO Unit := do
  let nums := args.filterMap String.toNat?
  match args.head? with
  | some "bench" =>
    App.bench (nums[0]?.getD 640) (nums[1]?.getD 360) ((nums[2]?.getD 3).toFloat) (nums[3]?.getD 256)
      (args.find? (· ∈ ["metal", "c", "lean"]))
      (nums[4]?.getD 16)
  | some "render" =>
    let w := nums[0]?.getD 320
    let h := nums[1]?.getD 240
    let spp := nums[2]?.getD 64
    let out := (args.find? (·.endsWith ".ppm")).getD "out.ppm"
    let t0 ← IO.monoMsNow
    IO.FS.writeBinFile out (toPPM (render w h spp))
    IO.println s!"wrote {out} ({w}x{h} @ {spp} spp) in {(← IO.monoMsNow) - t0} ms"
  | some "check" =>
    let skipMetal := args.contains "--no-metal"
    let code ← App.check (nums[0]?.getD 320) (nums[1]?.getD 180) (nums[2]?.getD 256) 1.5 skipMetal
      (useNee := !args.contains "--no-nee")
    if code != 0 then IO.Process.exit code.toUInt8
  | some "raster" => App.raster (nums[0]?.getD 640) (nums[1]?.getD 360) (args.contains "--cpu")
  | some "upscale" =>
    let rounds := match args.dropWhile (· != "--rounds") with
      | _ :: n :: _ => n.toNat?.getD 3
      | _ => 3
    let flip : App.Flip := { mv := if args.contains "--mvneg" then -1 else 1,
                             jx := if args.contains "--jxneg" then -1 else 1,
                             jy := if args.contains "--jyneg" then -1 else 1 }
    let nums := (args.takeWhile (· != "--rounds")).filterMap String.toNat?
    let code ← App.upscale (nums[0]?.getD 640) (nums[1]?.getD 360) rounds flip
    if code != 0 then IO.Process.exit code.toUInt8
  | some "h52" =>
    let code ← PathTracer.Mesh.h52 (nums[0]?.getD 320) (nums[1]?.getD 180) (nums[2]?.getD 256)
    if code != 0 then IO.Process.exit code.toUInt8
  | some "quality" => App.quality (nums[0]?.getD 160) (nums[1]?.getD 90)
  | some "shot" =>
    let sceneName := (args.drop 1).head?.getD "showcase"
    let out := (args.find? (·.endsWith ".ppm")).getD "shot.ppm"
    App.shot sceneName ((nums[3]?.getD 0).toFloat / 10) (nums[0]?.getD 960) (nums[1]?.getD 540) (nums[2]?.getD 1024) out
  | some "temporal" => App.temporal (nums[0]?.getD 640) (nums[1]?.getD 360)
  | some "restir" => App.restir (nums[0]?.getD 640) (nums[1]?.getD 360)
  | some "reproject" =>
    let code ← App.reproject (nums[0]?.getD 640) (nums[1]?.getD 360)
    if code != 0 then IO.Process.exit code.toUInt8
  | some "perf" =>
    let code ← App.perf (nums[0]?.getD 640) (nums[1]?.getD 360)
    if code != 0 then IO.Process.exit code.toUInt8
  | some "h121" => do
    let code ← App.h121 (nums[0]?.getD 640) (nums[1]?.getD 360)
    if code != 0 then IO.Process.exit code.toUInt8
  | some "noise" => App.noise (nums[0]?.getD 640) (nums[1]?.getD 360)
  | some "h49" => do
    let code ← AnalyticBench.directBench (nums[0]?.getD 320) (nums[1]?.getD 180)
    if code != 0 then IO.Process.exit code.toUInt8
  | some "h39" => do
    let code ← AnalyticBench.lightBench (nums[0]?.getD 320) (nums[1]?.getD 180)
    if code != 0 then IO.Process.exit code.toUInt8
  | some "demo" =>
    let upscale := match args.dropWhile (· != "--upscale") with
      | _ :: "temporal" :: _ => 2
      | _ :: _ => 1
      | [] => 0
    App.viewer 640 360 2 0 "gallery" (upscale := upscale)
  | some "demo-selftest" => do
    let code ← App.demoSelftest
    if code != 0 then IO.Process.exit code.toUInt8
  | some "help" | some "--help" => IO.println usage
  | _ =>
    -- `--frames N`: scripted run that prints fps and a per-stage breakdown, then quits
    let frames := match args.dropWhile (· != "--frames") with
      | _ :: n :: _ => n.toNat?.getD 0
      | _ => 0
    let nums := (args.takeWhile (· != "--frames")).filterMap String.toNat?
    let sceneName := match args.dropWhile (· != "--scene") with
      | _ :: n :: _ => n
      | _ => "showcase"
    let depth := match args.dropWhile (· != "--depth") with
      | _ :: n :: _ => (max 1 (min 16 (n.toNat?.getD 5))).toUInt32   -- same 1–16 range as the +/- keys
      | _ => 5
    let upscale := match args.dropWhile (· != "--upscale") with
      | _ :: "temporal" :: _ => 2
      | _ :: "spatial" :: _ => 1
      | _ :: _ => 1
      | [] => 0
    App.viewer (nums[0]?.getD 640) (nums[1]?.getD 360) (nums[2]?.getD 2) frames sceneName depth (args.contains "--reproject") upscale
