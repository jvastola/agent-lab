import Lake
open Lake DSL System

package pathtracer

lean_lib PathTracer

/-- macOS SDK path; queried from `xcrun` so it survives Xcode moves/updates. -/
def getMacSDK : IO String := do
  try
    let out ← IO.Process.output { cmd := "xcrun", args := #["--show-sdk-path"] }
    let p := (out.stdout.splitOn "\n").head?.getD ""
    if p.isEmpty then throw (IO.userError "empty")
    return p
  catch _ =>
    return "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"

/-- SDK used for linking, resolved from `xcrun --show-sdk-path` at configuration time
(`run_io` runs the `IO` above while the lakefile is elaborated). Falls back to the
standard Xcode path when `xcrun` is unavailable, so `lake build` still works on
machines without Xcode; both standard locations stay on the link search path below. -/
def macSDK : String := run_io getMacSDK

def cltSDK : String := "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"


/-- Compile the SDL window helper (plain C, own main thread for SDL2/Cocoa). -/
def compileSdlHost (src metal upscale out : String) : IO Unit := do
  let args := #["-O2", src, metal, upscale, "-fobjc-arc", "-o", out, "-I/opt/homebrew/include/SDL2", "-D_THREAD_SAFE", "-L/opt/homebrew/lib", "-lSDL2", "-framework", "Cocoa", "-framework", "IOKit", "-framework", "CoreVideo", "-framework", "Metal", "-weak_framework", "MetalFX", "-framework", "Foundation"]
  let res ← IO.Process.output { cmd := "/usr/bin/clang", args := args }
  if res.exitCode != 0 then
    throw (IO.userError s!"sdl-host build failed:\n{res.stderr}")

/-- Objective-C glue: SDL2 window, Metal host, C reference tracer. Built with Apple clang. -/
target native.o pkg : FilePath := do
  let src ← inputTextFile <| pkg.dir / "native" / "native.m"
  let _hostDep ← inputTextFile <| pkg.dir / "native" / "sdl_host.c"
  let _metalDep ← inputTextFile <| pkg.dir / "native" / "metal_backend.m"
  let _metalHdr ← inputTextFile <| pkg.dir / "native" / "metal_backend.h"
  let _upSrc ← inputTextFile <| pkg.dir / "native" / "upscale.m"
  let _upHdr ← inputTextFile <| pkg.dir / "native" / "upscale.h"
  let _meshSrc ← inputTextFile <| pkg.dir / "native" / "mesh.c"
  let _meshHdr ← inputTextFile <| pkg.dir / "native" / "mesh.h"
  let _anaHdr ← inputTextFile <| pkg.dir / "native" / "analytic_light.h"
  let leanInc := (← getLeanIncludeDir).toString
  let sdk ← getMacSDK
  -- SDL window helper: a plain C program whose main() runs on the true OS
  -- main thread (SDL2/Cocoa requires it; Lean code runs on a worker thread).
  -- Rebuilt whenever native.m or sdl_host.c changes.
  let hostOut := pkg.buildDir / "bin" / "sdl-host"
  IO.FS.createDirAll (pkg.buildDir / "bin")
  compileSdlHost (pkg.dir / "native" / "sdl_host.c").toString
    (pkg.dir / "native" / "metal_backend.m").toString (pkg.dir / "native" / "upscale.m").toString hostOut.toString
  -- Keep the SDK usable from both `-isysroot` and `-F.../Frameworks` lookups.
  buildO (pkg.buildDir / "native" / "native.o") src
    #["-I", leanInc, "-I/opt/homebrew/include/SDL2", "-D_THREAD_SAFE", "-isysroot", sdk]
    #["-O3", "-fobjc-arc", "-ffast-math", "-mcpu=apple-m1"] "/usr/bin/clang"

/-- The raster G-buffer backend (Metal render + compute, CPU fallback). -/
target raster.o pkg : FilePath := do
  let src ← inputTextFile <| pkg.dir / "native" / "raster.m"
  let _hdr ← inputTextFile <| pkg.dir / "native" / "raster.h"
  let leanInc := (← getLeanIncludeDir).toString
  let sdk ← getMacSDK
  buildO (pkg.buildDir / "native" / "raster.o") src
    #["-I", leanInc, "-isysroot", sdk]
    #["-O3", "-fobjc-arc", "-ffast-math", "-mcpu=apple-m1"] "/usr/bin/clang"

/-- The Metal backend, shared by the Lean FFI (`native.o`) and `sdl-host`. -/
target metal_backend.o pkg : FilePath := do
  let src ← inputTextFile <| pkg.dir / "native" / "metal_backend.m"
  let sdk ← getMacSDK
  buildO (pkg.buildDir / "native" / "metal_backend.o") src
    #["-isysroot", sdk] #["-O3", "-fobjc-arc", "-mcpu=apple-m1"] "/usr/bin/clang"

/-- MetalFX upscaler (H50), opt-in, shared by the Lean FFI and `sdl-host`. -/
target upscale.o pkg : FilePath := do
  let src ← inputTextFile <| pkg.dir / "native" / "upscale.m"
  let _hdr ← inputTextFile <| pkg.dir / "native" / "upscale.h"
  let _mhdr ← inputTextFile <| pkg.dir / "native" / "metal_backend.h"
  let sdk ← getMacSDK
  buildO (pkg.buildDir / "native" / "upscale.o") src
    #["-isysroot", sdk] #["-O3", "-fobjc-arc", "-mcpu=apple-m1"] "/usr/bin/clang"

@[default_target]
lean_exe pathtracer where
  root := `Main
  moreLinkObjs := #[native.o, metal_backend.o, raster.o, upscale.o]
  moreLinkArgs := #["-F", macSDK ++ "/System/Library/Frameworks", "-F", cltSDK ++ "/System/Library/Frameworks",
    "-L", macSDK ++ "/usr/lib", "-L", cltSDK ++ "/usr/lib",
    "-L/opt/homebrew/lib", "-lSDL2", "-framework", "Metal", "-weak_framework", "MetalFX",
    "-framework", "Foundation", "-framework", "QuartzCore", "-framework", "Cocoa",
    "-framework", "IOKit", "-framework", "CoreVideo", "-lobjc"]
