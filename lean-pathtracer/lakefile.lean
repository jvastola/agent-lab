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

/-- Fallback SDK used only for linking (`lean_exe` config is pure and cannot run
`xcrun`). The compile step above queries `xcrun` at build time, so a move only
matters here; both standard locations are on the search path below. -/
def macSDK : String :=
  "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"

def cltSDK : String := "/Library/Developer/CommandLineTools/SDKs/MacOSX.sdk"


/-- Compile the SDL window helper (plain C, own main thread for SDL2/Cocoa). -/
def compileSdlHost (src out : String) : IO Unit := do
  let args := #["-O2", src, "-o", out, "-I/opt/homebrew/include/SDL2", "-D_THREAD_SAFE", "-L/opt/homebrew/lib", "-lSDL2", "-framework", "Cocoa", "-framework", "IOKit", "-framework", "CoreVideo"]
  let res ← IO.Process.output { cmd := "/usr/bin/clang", args := args }
  if res.exitCode != 0 then
    throw (IO.userError s!"sdl-host build failed:\n{res.stderr}")

/-- Objective-C glue: SDL2 window, Metal host, C reference tracer. Built with Apple clang. -/
target native.o pkg : FilePath := do
  let src ← inputTextFile <| pkg.dir / "native" / "native.m"
  let _hostDep ← inputTextFile <| pkg.dir / "native" / "sdl_host.c"
  let leanInc := (← getLeanIncludeDir).toString
  let sdk ← getMacSDK
  -- SDL window helper: a plain C program whose main() runs on the true OS
  -- main thread (SDL2/Cocoa requires it; Lean code runs on a worker thread).
  -- Rebuilt whenever native.m or sdl_host.c changes.
  let hostOut := pkg.buildDir / "bin" / "sdl-host"
  IO.FS.createDirAll (pkg.buildDir / "bin")
  compileSdlHost (pkg.dir / "native" / "sdl_host.c").toString hostOut.toString
  -- Keep the SDK usable from both `-isysroot` and `-F.../Frameworks` lookups.
  buildO (pkg.buildDir / "native" / "native.o") src
    #["-I", leanInc, "-I/opt/homebrew/include/SDL2", "-D_THREAD_SAFE", "-isysroot", sdk]
    #["-O3", "-fobjc-arc", "-ffast-math", "-mcpu=apple-m1"] "/usr/bin/clang"

@[default_target]
lean_exe pathtracer where
  root := `Main
  moreLinkObjs := #[native.o]
  moreLinkArgs := #["-F", macSDK ++ "/System/Library/Frameworks", "-F", cltSDK ++ "/System/Library/Frameworks",
    "-L", macSDK ++ "/usr/lib", "-L", cltSDK ++ "/usr/lib",
    "-L/opt/homebrew/lib", "-lSDL2", "-framework", "Metal",
    "-framework", "Foundation", "-framework", "QuartzCore", "-framework", "Cocoa",
    "-framework", "IOKit", "-framework", "CoreVideo", "-lobjc"]
