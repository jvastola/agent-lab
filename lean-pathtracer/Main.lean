import PathTracer.App

open PathTracer

def usage : String := "usage:
  pathtracer [view] [W H] [scale]      real-time viewer (default 640 360, window scale 2)
  pathtracer bench [W H] [secs] [spp] [bands]  headless benchmark (+ screenshots at spp; Lean bands, default 16)
  pathtracer check [W H SPP]           assert Metal, C and Lean agree (tile means, tol 1.5 levels)
  pathtracer render [W H SPP] [out.ppm]  original verified offline renderer"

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
    let code ← App.check (nums[0]?.getD 320) (nums[1]?.getD 180) (nums[2]?.getD 256) 1.5
    if code != 0 then IO.Process.exit code.toUInt8
  | some "help" | some "--help" => IO.println usage
  | _ => App.viewer (nums[0]?.getD 640) (nums[1]?.getD 360) (nums[2]?.getD 2)
