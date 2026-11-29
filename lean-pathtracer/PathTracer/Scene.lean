/-!
# Scene, camera and RNG shared by every backend

The scene is one flat `FloatArray` (20 floats per primitive). The Lean kernel reads
it directly, and the C and Metal backends receive the same buffer, so all three
render the same thing.

`Scene` carries a proof that its buffer length is `count * stride`. Lookups
are therefore proven in bounds and compile to unchecked loads (see `Scene.get`).
-/

namespace PathTracer

/-- Floats per primitive:
`[kind, mat, radius, planeD, cx,cy,cz,_, nx,ny,nz,_, r,g,b,_, er,eg,eb,_]`.
kind: 0 sphere, 1 plane (n·p = planeD), 2 disk (center, normal, radius).
mat: 0 diffuse, 1 mirror. -/
abbrev stride : Nat := 20

structure Scene where
  data  : FloatArray
  count : Nat
  hsize : data.size = count * stride

theorem Scene.idx_lt (s : Scene) (k : Fin s.count) (j : Fin stride) :
    k.val * stride + j.val < s.data.size := by
  have := k.isLt; have := j.isLt; rw [s.hsize]; simp only [stride] at *; omega

/-- Field `j` of primitive `k`. Bounds-check free, justified by `idx_lt`. -/
@[inline] def Scene.get (s : Scene) (k : Fin s.count) (j : Fin stride) : Float :=
  s.data[k.val * stride + j.val]'(s.idx_lt k j)

/-- Build a scene from per-primitive rows, proving the size invariant once. -/
def Scene.ofRows (rows : List (Vector Float stride)) : Scene :=
  let data := rows.foldl (fun acc r => r.toArray.foldl (·.push ·) acc) FloatArray.empty
  if h : data.size = rows.length * stride then ⟨data, rows.length, h⟩
  else ⟨FloatArray.empty, 0, rfl⟩   -- unreachable; keeps `ofRows` total

private def sphere (c : Float × Float × Float) (r : Float) (col emit : Float × Float × Float)
    (mirror := false) : Vector Float stride :=
  #v[0, if mirror then 1 else 0, r, 0, c.1, c.2.1, c.2.2, 0, 0, 0, 0, 0,
     col.1, col.2.1, col.2.2, 0, emit.1, emit.2.1, emit.2.2, 0]

private def plane (n : Float × Float × Float) (d : Float) (col : Float × Float × Float) :
    Vector Float stride :=
  #v[1, 0, 0, d, 0, 0, 0, 0, n.1, n.2.1, n.2.2, 0, col.1, col.2.1, col.2.2, 0, 0, 0, 0, 0]

private def disk (c n : Float × Float × Float) (r : Float) (emit : Float × Float × Float) :
    Vector Float stride :=
  #v[2, 0, r, 0, c.1, c.2.1, c.2.2, 0, n.1, n.2.1, n.2.2, 0, 0, 0, 0, 0,
     emit.1, emit.2.1, emit.2.2, 0]

/-- Cornell-style box: x ∈ [0,100], y ∈ [0,80], z ∈ [0,170]. -/
def cornell : Scene := Scene.ofRows [
  plane (1, 0, 0) 0 (0.75, 0.25, 0.25),          -- left, red
  plane (-1, 0, 0) (-100) (0.25, 0.25, 0.75),    -- right, blue
  plane (0, 0, 1) 0 (0.75, 0.75, 0.75),          -- back
  plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),       -- front
  plane (0, 1, 0) 0 (0.75, 0.75, 0.75),          -- floor
  plane (0, -1, 0) (-80) (0.75, 0.75, 0.75),     -- ceiling
  disk (50, 79.95, 80) (0, -1, 0) 22 (12, 12, 12), -- area light
  sphere (30, 16, 60) 16 (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true),
  sphere (72, 14, 95) 14 (0.75, 0.75, 0.75) (0, 0, 0)
]

/-! ## Camera -/

structure Camera where
  px : Float := 50
  py : Float := 40
  pz : Float := 160
  yaw : Float := 0       -- radians, 0 looks down -z
  pitch : Float := 0
  tanHalf : Float := 0.6

/-- Flatten to `[pos, forward, right, up, tanHalf, aspect, 0, 0]` (16 floats). -/
def Camera.toBuffer (c : Camera) (aspect : Float) : FloatArray :=
  let fx := Float.cos c.pitch * Float.sin c.yaw
  let fy := Float.sin c.pitch
  let fz := -(Float.cos c.pitch * Float.cos c.yaw)
  -- right = normalize(forward × worldUp)
  let rx := -fz
  let rz := fx
  let rl := Float.sqrt (rx * rx + rz * rz)
  let rx := rx / rl
  let rz := rz / rl
  -- up = right × forward
  let ux := -rz * fy
  let uy := rz * fx - rx * fz
  let uz := rx * fy
  FloatArray.mk #[c.px, c.py, c.pz, fx, fy, fz, rx, 0, rz, ux, uy, uz, c.tanHalf, aspect, 0, 0]

/-! ## RNG: PCG hash, identical bit-for-bit on CPU and GPU (uint32 wraparound). -/

@[inline] def pcg (s : UInt32) : UInt32 :=
  let st := s * 747796405 + 2891336453
  let w := ((st >>> ((st >>> 28) + 4)) ^^^ st) * 277803737
  (w >>> 22) ^^^ w

/-- `2⁻³²`. Float literals are top-level constants so they are computed once:
inside recursive functions Lean would otherwise rebuild them (bignum math) on every call. -/
def inv2pow32 : Float := 1.0 / 4294967296.0

@[inline] def toUnit (x : UInt32) : Float := x.toFloat * inv2pow32

end PathTracer
