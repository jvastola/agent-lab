import PathTracer.Verified

/-!
# A small Monte Carlo path tracer

* `trace` recurses structurally on the bounce budget, so Lean checks it is total
  (no `partial`, no `unsafe`).
* Images are `Vector`s indexed by `Fin`, so every pixel access is proven in
  bounds at compile time: no runtime bounds checks, no panics.
* Sample accumulation is written with the spec `accumSpec`; the compiler swaps
  in the proven-equal loop (see `Verified.lean`).
-/

namespace PathTracer

structure V3 where
  x : Float
  y : Float
  z : Float
deriving Inhabited

namespace V3
@[inline] def zero : V3 := ⟨0, 0, 0⟩
instance : Add V3 := ⟨fun a b => ⟨a.x + b.x, a.y + b.y, a.z + b.z⟩⟩
instance : Sub V3 := ⟨fun a b => ⟨a.x - b.x, a.y - b.y, a.z - b.z⟩⟩
instance : Mul V3 := ⟨fun a b => ⟨a.x * b.x, a.y * b.y, a.z * b.z⟩⟩
instance : HMul Float V3 V3 := ⟨fun s a => ⟨s * a.x, s * a.y, s * a.z⟩⟩
@[inline] def dot (a b : V3) : Float := a.x * b.x + a.y * b.y + a.z * b.z
@[inline] def cross (a b : V3) : V3 :=
  ⟨a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x⟩
@[inline] def norm (a : V3) : V3 := (1 / Float.sqrt (dot a a)) * a
end V3

/-- xorshift64 PRNG, state threaded purely. -/
structure Rng where
  s : UInt64

@[inline] def Rng.next (r : Rng) : Float × Rng :=
  let x := r.s
  let x := x ^^^ (x <<< 13)
  let x := x ^^^ (x >>> 7)
  let x := x ^^^ (x <<< 17)
  ((x >>> 11).toFloat / 9007199254740992.0, ⟨x⟩)

inductive Material where
  | diffuse
  | mirror

structure Sphere where
  center : V3
  radius : Float
  color  : V3
  emit   : V3
  mat    : Material

/-- Cornell-style box built from huge spheres, an area light, two balls. -/
def scene : Array Sphere := #[
  ⟨⟨-1e5, 40, 80⟩, 1e5, ⟨0.75, 0.25, 0.25⟩, .zero, .diffuse⟩,        -- left (red)
  ⟨⟨1e5 + 100, 40, 80⟩, 1e5, ⟨0.25, 0.25, 0.75⟩, .zero, .diffuse⟩,   -- right (blue)
  ⟨⟨50, 40, -1e5⟩, 1e5, ⟨0.75, 0.75, 0.75⟩, .zero, .diffuse⟩,        -- back
  ⟨⟨50, 40, 1e5 + 170⟩, 1e5, .zero, .zero, .diffuse⟩,                -- front
  ⟨⟨50, -1e5, 80⟩, 1e5, ⟨0.75, 0.75, 0.75⟩, .zero, .diffuse⟩,        -- floor
  ⟨⟨50, 1e5 + 80, 80⟩, 1e5, ⟨0.75, 0.75, 0.75⟩, .zero, .diffuse⟩,    -- ceiling
  ⟨⟨30, 16, 60⟩, 16, ⟨0.999, 0.999, 0.999⟩, .zero, .mirror⟩,         -- mirror ball
  ⟨⟨72, 14, 95⟩, 14, ⟨0.75, 0.75, 0.75⟩, .zero, .diffuse⟩,           -- matte ball
  ⟨⟨50, 680 - 0.3, 80⟩, 600, .zero, ⟨10, 10, 10⟩, .diffuse⟩           -- ceiling light (cap)
]

@[inline] def Sphere.intersect (s : Sphere) (o d : V3) : Float :=
  let oc := o - s.center
  let b := V3.dot oc d
  let disc := b * b - (V3.dot oc oc - s.radius * s.radius)
  if disc < 0 then 0 else
  let sq := Float.sqrt disc
  let eps := 1e-4
  let t := -b - sq
  if t > eps then t else
  let t := -b + sq
  if t > eps then t else 0

def hit (o d : V3) : Option (Float × Sphere) :=
  scene.foldl (init := none) fun best s =>
    let t := s.intersect o d
    if t == 0 then best else
    match best with
    | some (bt, _) => if t < bt then some (t, s) else best
    | none => some (t, s)

/-- Radiance along a ray. Structural recursion on `depth` ⇒ provably terminates. -/
def trace : (depth : Nat) → V3 → V3 → Rng → V3 × Rng
  | 0, _, _, r => (.zero, r)
  | depth + 1, o, d, r =>
    match hit o d with
    | none => (.zero, r)
    | some (t, s) =>
      let p := o + t * d
      let n := V3.norm (p - s.center)
      let nl := if V3.dot n d < 0 then n else (-1 : Float) * n
      match s.mat with
      | .mirror =>
        let refl := d - (2 * V3.dot n d) * n
        let (li, r) := trace depth p refl r
        (s.emit + s.color * li, r)
      | .diffuse =>
        let (u1, r) := r.next
        let (u2, r) := r.next
        let phi := 2 * 3.141592653589793 * u1
        let sq := Float.sqrt u2
        let w := nl
        let a : V3 := if Float.abs w.x > 0.1 then ⟨0, 1, 0⟩ else ⟨1, 0, 0⟩
        let u := V3.norm (V3.cross a w)
        let v := V3.cross w u
        let dir := V3.norm ((Float.cos phi * sq) * u + (Float.sin phi * sq) * v
          + Float.sqrt (1 - u2) * w)
        let (li, r) := trace depth p dir r
        (s.emit + s.color * li, r)

def maxDepth : Nat := 6

/-- Average of `spp` jittered samples for pixel `(x, y)`. -/
def pixel (w h spp x y : Nat) : V3 :=
  -- splitmix64 finalizer so neighbouring pixels get decorrelated streams
  let z : UInt64 := (y * w + x).toUInt64 * 0x9E3779B97F4A7C15 + 0x632BE59BD9B4E019
  let z := (z ^^^ (z >>> 30)) * 0xBF58476D1CE4E5B9
  let z := (z ^^^ (z >>> 27)) * 0x94D049BB133111EB
  let seed := (z ^^^ (z >>> 31)) ||| 1
  let cam : V3 := ⟨50, 40, 165⟩
  let aspect := w.toFloat / h.toFloat
  let tanHalf := 0.6
  let (sum, _) := accumSpec (init := (V3.zero, (⟨seed⟩ : Rng))) (n := spp)
    fun (acc, r) _ =>
      let (jx, r) := r.next
      let (jy, r) := r.next
      let px := ((x.toFloat + jx) / w.toFloat * 2 - 1) * aspect * tanHalf
      let py := (1 - (y.toFloat + jy) / h.toFloat * 2) * tanHalf
      let (c, r) := trace maxDepth cam (V3.norm ⟨px, py, -1⟩) r
      (acc + c, r)
  (1 / spp.toFloat) * sum

@[inline] def toByte (c : Float) : UInt8 :=
  let c := if c < 0 then 0 else if c > 1 then 1 else c
  (Float.pow c (1 / 2.2) * 255 + 0.5).toUInt8

/-- Render rows in parallel. The image type fixes its dimensions. -/
def render (w h spp : Nat) : Vector (Vector V3 w) h :=
  let tasks : Vector (Task (Vector V3 w)) h :=
    Vector.ofFn fun y => Task.spawn fun _ => Vector.ofFn fun x => pixel w h spp x y
  tasks.map Task.get

/-- Binary PPM. `Fin.foldl` indices are in range by construction. -/
def toPPM {w h : Nat} (img : Vector (Vector V3 w) h) : ByteArray :=
  let header := s!"P6\n{w} {h}\n255\n".toUTF8
  Fin.foldl h (fun (bytes : ByteArray) y =>
    Fin.foldl w (fun (bytes : ByteArray) x =>
      let c := img[y][x]
      bytes.push (toByte c.x) |>.push (toByte c.y) |>.push (toByte c.z)) bytes) header

end PathTracer
