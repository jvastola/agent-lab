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

def macSDK : String :=
  "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"

/-- Objective-C glue: SDL2 window, Metal host, C reference tracer. Built with Apple clang. -/
target native.o pkg : FilePath := do
  let src ← inputTextFile <| pkg.dir / "native" / "native.m"
  let leanInc := (← getLeanIncludeDir).toString
  let sdk ← getMacSDK
  -- Keep the SDK usable from both `-isysroot` and `-F.../Frameworks` lookups.
  buildO (pkg.buildDir / "native" / "native.o") src
    #["-I", leanInc, "-I/opt/homebrew/include/SDL2", "-D_THREAD_SAFE", "-isysroot", sdk]
    #["-O3", "-fobjc-arc", "-ffast-math", "-mcpu=apple-m1"] "/usr/bin/clang"

@[default_target]
lean_exe pathtracer where
  root := `Main
  moreLinkObjs := #[native.o]
  moreLinkArgs := #["-F", macSDK ++ "/System/Library/Frameworks", "-L", macSDK ++ "/usr/lib",
    "-L/opt/homebrew/lib", "-lSDL2", "-framework", "Metal",
    "-framework", "Foundation", "-framework", "QuartzCore", "-framework", "Cocoa",
    "-framework", "IOKit", "-framework", "CoreVideo", "-lobjc"]
