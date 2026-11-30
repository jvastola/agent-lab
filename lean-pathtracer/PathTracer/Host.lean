/-! SDL host subprocess client.

The window lives in `sdl-host` (a plain C program whose `main` runs on the
true OS main thread, which SDL2/Cocoa requires). Lean spawns it and drives it
over pipes; see `native/sdl_host.c` for the protocol. -/

namespace PathTracer.Host

/-- Read exactly `n` bytes (a single `Handle.read` may return short). -/
def readExactly (h : IO.FS.Handle) (n : Nat) : IO ByteArray := do
  let mut out := ByteArray.emptyWithCapacity n
  while out.size < n do
    let chunk ← h.read ((n - out.size).toUSize)
    if chunk.isEmpty then
      throw (IO.userError "sdl-host closed the pipe")
    out := out ++ chunk
  return out

/-- Write all of `buf` in bounded chunks (pipes take short writes). -/
def writeAll (h : IO.FS.Handle) (buf : ByteArray) : IO Unit := do
  let mut off := 0
  while off < buf.size do
    let step := min 32768 (buf.size - off)
    h.write (buf.extract off (off + step))
    off := off + step

/-- Read one `'\n'`-terminated line. -/
def readLine (h : IO.FS.Handle) : IO String := do
  let mut bs := ByteArray.empty
  while true do
    let c ← readExactly h 1
    if c[0]! == '\n'.toNat.toUInt8 then break
    bs := bs.push c[0]!
  return String.fromUTF8! bs

/-- Parse one host number. The host only ever sends integral values (`%g`). -/
def parseNum (s : String) : Float :=
  let head := (s.splitOn ".").head?.getD s
  match head.toInt? with
  | some i => i.toFloat
  | none => 0

/-- Number of input slots per host status line (see `native/sdl_host.c`: quit, move x3, look x2,
backend, spp delta, reset, fast, pause, RIS toggle, depth delta, scene step). -/
def inputSlots : Nat := 15

/-- The input snapshot, mirroring the host's status line. -/
def zeroInput : FloatArray :=
  FloatArray.mk (Array.replicate inputSlots 0)

def parseInput (line : String) : FloatArray :=
  let nums := (line.splitOn " ").map parseNum
  FloatArray.mk ((Array.range inputSlots).map fun i => nums[i]?.getD 0)

/-- The directory holding this executable (`.lake/build/bin`), found via `IO.appPath`
so the viewer works no matter which directory it is launched from. -/
def binDir : IO System.FilePath := do
  return (← IO.appPath).parent.getD "."

/-- A project file such as `native/kernel.metal`: looked up relative to the project
root (`bin/../../..`), falling back to the current directory. -/
def projectFile (rel : System.FilePath) : IO System.FilePath := do
  let root := (← binDir) / ".." / ".." / ".."
  let p := root / rel
  return if ← p.pathExists then p else rel

structure Session where
  stdin : IO.FS.Handle
  stdout : IO.FS.Handle

/-- Spawn the `sdl-host` window helper, which `lake build` puts next to this executable. -/
def spawn (w h scale : Nat) (title : String) : IO Session := do
  let host := (← binDir) / "sdl-host"
  unless (← host.pathExists) do
    throw (IO.userError s!"sdl-host missing at {host}; run `lake build` in lean-pathtracer/")
  let child ← IO.Process.spawn { cmd := host.toString, args := #[toString w, toString h, toString scale, title], stdin := .piped, stdout := .piped, stderr := .inherit }
  return ⟨child.stdin, child.stdout⟩

/-- Present one RGBA frame; the host replies with the next input snapshot. -/
def present (s : Session) (img : ByteArray) : IO FloatArray := do
  let mut msg := ByteArray.emptyWithCapacity (1 + img.size)
  msg := msg.push 'F'.toNat.toUInt8
  msg := msg ++ img
  writeAll s.stdin msg
  s.stdin.flush   -- Lean handles are buffered: without this the frame never leaves and both sides deadlock
  return parseInput (← readLine s.stdout)

/-- Little-endian encoders for the binary messages. -/
def pushU32 (b : ByteArray) (x : UInt32) : ByteArray :=
  b.push x.toUInt8 |>.push (x >>> 8).toUInt8 |>.push (x >>> 16).toUInt8 |>.push (x >>> 24).toUInt8

def pushF32 (b : ByteArray) (x : Float) : ByteArray := pushU32 b x.toFloat32.toBits

/-- Initialize the host's in-process Metal backend (kernel source + scene, once). -/
def metalInit (s : Session) (src : String) (scene : FloatArray) : IO Unit := do
  let bs := src.toUTF8
  let mut msg := pushU32 (ByteArray.empty.push 'I'.toNat.toUInt8) bs.size.toUInt32
  msg := msg ++ bs
  msg := pushU32 msg (scene.size / 20).toUInt32
  for x in scene do
    msg := pushF32 msg x
  writeAll s.stdin msg
  s.stdin.flush
  let reply ← readLine s.stdout
  unless reply == "ok" do
    throw (IO.userError s!"sdl-host Metal init failed: {reply}")

/-- Render one Metal frame inside the host and present it. Only the camera (72 bytes)
crosses the pipe; the host replies with the next input snapshot. -/
def metalFrame (s : Session) (cam : FloatArray) (accum seed spp depth : UInt32) (clampMax : Float := 0)
    (history : Float := 0) : IO FloatArray := do
  let mut msg := ByteArray.empty.push 'M'.toNat.toUInt8
  for i in [0:14] do
    msg := pushF32 msg cam[i]!
  for x in [accum, seed, spp, depth] do
    msg := pushU32 msg x
  msg := pushF32 msg clampMax
  msg := pushF32 msg history
  writeAll s.stdin msg
  s.stdin.flush
  return parseInput (← readLine s.stdout)

/-- Replace the host's Metal scene (animation; no reply). -/
def setScene (s : Session) (scene : FloatArray) : IO Unit := do
  let mut msg := pushU32 (ByteArray.empty.push 'S'.toNat.toUInt8) (scene.size / 20).toUInt32
  for x in scene do
    msg := pushF32 msg x
  writeAll s.stdin msg
  s.stdin.flush

/-- Metal options in the host: RIS candidates, spatial reuse, flags (no reply). -/
def setOptions (s : Session) (ris spatial flags : UInt32) : IO Unit := do
  let msg := pushU32 (pushU32 (pushU32 (ByteArray.empty.push 'O'.toNat.toUInt8) ris) spatial) flags
  writeAll s.stdin msg
  s.stdin.flush

/-- Moving-sphere bounds for dependency tracking (no reply). -/
def setMovers (s : Session) (bounds : FloatArray) : IO Unit := do
  let mut msg := pushU32 (ByteArray.empty.push 'V'.toNat.toUInt8) (bounds.size / 4).toUInt32
  for x in bounds do
    msg := pushF32 msg x
  writeAll s.stdin msg
  s.stdin.flush

/-- MetalFX upscaling in the host (H50): 0 off, 1 spatial, 2 temporal. Returns the mode actually
in effect (0 when this Mac lacks that MetalFX scaler). -/
def setUpscale (s : Session) (mode : Nat) : IO Nat := do
  writeAll s.stdin (pushU32 (ByteArray.empty.push 'U'.toNat.toUInt8) mode.toUInt32)
  s.stdin.flush
  let reply ← readLine s.stdout
  return ((reply.drop 3).trimAscii.toString.toNat?).getD 0

/-- Retitle the window (no reply). -/
def setTitle (s : Session) (t : String) : IO Unit := do
  let bs := t.toUTF8
  let lo := (bs.size &&& 0xFF).toUInt8
  let hi := ((bs.size >>> 8) &&& 0xFF).toUInt8
  let mut msg := ByteArray.emptyWithCapacity (3 + bs.size)
  msg := ((msg.push 'T'.toNat.toUInt8).push lo).push hi
  msg := msg ++ bs
  writeAll s.stdin msg
  s.stdin.flush

/-- Tell the host to exit. -/
def quit (s : Session) : IO Unit := do
  writeAll s.stdin (ByteArray.empty.push 'Q'.toNat.toUInt8)
  s.stdin.flush

end PathTracer.Host
