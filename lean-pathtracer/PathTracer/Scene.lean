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

/-- Field `j` of primitive `k`. Bounds-check free, justified by `idx_lt`.

The index is computed with `USize` (machine-word mul/add, no `Nat` boxing
traffic) and read through the `USize` `GetElem` instance, which compiles to a
raw array load. The proof shows the wrapped index still lands in bounds:
`(k*20+j) % 2^bits \le k*20+j < size`, so no overflow assumption is needed. -/
@[inline] def Scene.get (s : Scene) (k : Fin s.count) (j : Fin stride) : Float :=
  let idx : USize := k.val.toUSize * stride.toUSize + j.val.toUSize
  s.data[idx]'(by
    have h1 := s.idx_lt k j
    have h2 : idx.toNat = (k.val * stride + j.val) % 2 ^ System.Platform.numBits := by
      simp [idx, Nat.toUSize, USize.toNat_add, USize.toNat_mul, stride]
    rw [h2]
    exact Nat.lt_of_le_of_lt (Nat.mod_le _ _) h1)

/-- A row emits light (nonzero emission channel). -/
def isEmitter (r : Vector Float stride) : Bool := r[16] != 0 || r[17] != 0 || r[18] != 0

/-- Lights-first order: every emitter before every non-emitter (stable). NEE samples the
emissive prefix, and after a diffuse bounce BSDF light hits are not counted, so an emitter
outside the prefix would silently vanish from the image. -/
def lightsFirst (rows : List (Vector Float stride)) : List (Vector Float stride) :=
  rows.filter isEmitter ++ rows.filter (fun r => !isEmitter r)

/-- Reordering keeps every primitive (a permutation), so no geometry is lost. -/
theorem lightsFirst_length (rows : List (Vector Float stride)) :
    (lightsFirst rows).length = rows.length := by
  simp only [lightsFirst, List.length_append]
  induction rows with
  | nil => rfl
  | cons r rs ih => cases h : isEmitter r <;> simp [h] <;> omega

/-- Build a scene from per-primitive rows, proving the size invariant once. -/
def Scene.ofRows (rows' : List (Vector Float stride)) : Scene :=
  let rows := lightsFirst rows'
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

/-- A finite flat panel (a non-emissive disk): diffuse, or a mirror with `mirror := true`.
Used for optical elements that need a bounded flat surface (fold mirrors, screens, stand-ins). -/
private def panel (c n : Float × Float × Float) (r : Float) (col : Float × Float × Float)
    (mirror := false) : Vector Float stride :=
  #v[2, if mirror then 1 else 0, r, 0, c.1, c.2.1, c.2.2, 0, n.1, n.2.1, n.2.2, 0,
     col.1, col.2.1, col.2.2, 0, 0, 0, 0, 0]

/-- Cornell-style box: x ∈ [0,100], y ∈ [0,80], z ∈ [0,170]. Lights come first (NEE samples
the emissive prefix; see `Fast.countLights`). -/
def cornell : Scene := Scene.ofRows [
  disk (50, 79.95, 80) (0, -1, 0) 22 (12, 12, 12), -- area light
  plane (1, 0, 0) 0 (0.75, 0.25, 0.25),          -- left, red
  plane (-1, 0, 0) (-100) (0.25, 0.25, 0.75),    -- right, blue
  plane (0, 0, 1) 0 (0.75, 0.75, 0.75),          -- back
  plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),       -- front
  plane (0, 1, 0) 0 (0.75, 0.75, 0.75),          -- floor
  plane (0, -1, 0) (-80) (0.75, 0.75, 0.75),     -- ceiling
  sphere (30, 16, 60) 16 (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true),
  sphere (72, 14, 95) 14 (0.75, 0.75, 0.75) (0, 0, 0)
]

/-- Showcase rows (analytic primitives), shared with the mesh variant in `PathTracer.Mesh`
(`tessShowcase` drops the green ball and renders it as a tessellated mesh instead). -/
def showcaseRows (t : Float := 0) : List (Vector Float stride) :=
  let orbit := 0.6 * t
  let bx := 50 + 20 * Float.cos orbit
  let bz := 82 + 20 * Float.sin orbit
  let by_ := 7 + 9 * Float.abs (Float.sin (2.2 * t))
  [
    disk (28, 79.95, 55) (0, -1, 0) 9 (14, 10, 6),     -- warm light
    disk (72, 79.95, 55) (0, -1, 0) 9 (6, 9, 15),      -- cool light
    disk (50, 79.95, 100) (0, -1, 0) 5 (28, 28, 28),   -- small bright white light
    plane (1, 0, 0) 0 (0.75, 0.25, 0.25),              -- left, red
    plane (-1, 0, 0) (-100) (0.25, 0.25, 0.75),        -- right, blue
    plane (0, 0, 1) 0 (0.75, 0.75, 0.75),              -- back
    plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),           -- front
    plane (0, 1, 0) 0 (0.75, 0.75, 0.75),              -- floor
    plane (0, -1, 0) (-80) (0.75, 0.75, 0.75),         -- ceiling
    sphere (25, 13, 45) 13 (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true),
    sphere (76, 10, 42) 10 (0.25, 0.75, 0.3) (0, 0, 0),   -- green
    sphere (88, 9, 90) 9 (0.8, 0.8, 0.8) (0, 0, 0),       -- white
    sphere (12, 6, 88) 6 (0.85, 0.75, 0.2) (0, 0, 0),     -- yellow
    sphere (52, 5, 40) 5 (0.55, 0.3, 0.75) (0, 0, 0),     -- purple
    sphere (bx, by_, bz) 7 (0.9, 0.45, 0.1) (0, 0, 0)     -- orange, moving
  ]

/-- Showcase scene at time `t` (seconds): three colored ceiling lights and six spheres,
one of which (orange) orbits the room and bounces. Same box as `cornell`. -/
def showcase (t : Float := 0) : Scene := Scene.ofRows (showcaseRows t)

/-- Hue `h ∈ [0,1)` to a saturated RGB triple (max channel 1). -/
def hueRGB (h : Float) : Float × Float × Float :=
  let f (n : Float) : Float :=
    let k := (n + h * 6) - 6 * Float.floor ((n + h * 6) / 6)
    let v := 1 - max 0 (min 1 (min (k - 1) (4 - k)))
    0.25 + 0.75 * v
  (f 5, f 3, f 1)

/-- The showcase room and objects under a ceiling grid of `n` small colored disk lights.
Total emitted power is held at roughly the 3-light showcase's, so variants differ only in how
the light is split (the many-lights test for ReSTIR, H36). -/
def manyLights (n : Nat) (t : Float := 0) : Scene :=
  let n := max 1 n
  let cols := min n 8
  let rows := (n + cols - 1) / cols
  let r : Float := 3
  let power : Float := 2400   -- ≈ Σ emit·r² of the showcase lights
  let e := power / (n.toFloat * r * r)
  let lights := (List.range n).map fun i =>
    let col := i % cols
    let row := i / cols
    let x := 12 + 76 * col.toFloat / (max 1 (cols - 1)).toFloat
    let z := 25 + 115 * row.toFloat / (max 1 (rows - 1)).toFloat
    let (cr, cg, cb) := hueRGB (i.toFloat / n.toFloat)
    disk (x, 79.95, z) (0, -1, 0) r (e * cr, e * cg, e * cb)
  let orbit := 0.6 * t
  let bx := 50 + 20 * Float.cos orbit
  let bz := 82 + 20 * Float.sin orbit
  let by_ := 7 + 9 * Float.abs (Float.sin (2.2 * t))
  Scene.ofRows (lights ++ [
    plane (1, 0, 0) 0 (0.75, 0.75, 0.75),
    plane (-1, 0, 0) (-100) (0.75, 0.75, 0.75),
    plane (0, 0, 1) 0 (0.75, 0.75, 0.75),
    plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),
    plane (0, 1, 0) 0 (0.75, 0.75, 0.75),
    plane (0, -1, 0) (-80) (0.75, 0.75, 0.75),
    sphere (25, 13, 45) 13 (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true),
    sphere (76, 10, 42) 10 (0.8, 0.8, 0.8) (0, 0, 0),
    sphere (88, 9, 90) 9 (0.8, 0.8, 0.8) (0, 0, 0),
    sphere (12, 6, 88) 6 (0.8, 0.8, 0.8) (0, 0, 0),
    sphere (52, 5, 40) 5 (0.8, 0.8, 0.8) (0, 0, 0),
    sphere (bx, by_, bz) 7 (0.9, 0.45, 0.1) (0, 0, 0)
  ])

/-- Optics bench in a room. A table holds a laser, a 45° fold mirror, a convex mirror,
stand-ins for a lens and a grating, and a white screen, inside the same 100 × 80 × 170 box as
the other scenes (neutral walls, two soft ceiling lights).

What is physical and what is a stand-in:
- Laser: a small, very bright red disk emitter pointing +x. Its *beam* is not visible: a
  delta-like light reached only through mirrors needs light tracing (H101).
- Fold mirror (flat panel at 45°) and convex mirror (mirror sphere): real specular reflection.
- Lens (pale blue) and grating (gold): **stand-ins** until refraction (H104) and grating
  orders (H106) exist; the lens is diffuse, the grating is a plain mirror. -/
def optics : Scene :=
  let s := 0.70710678
  Scene.ofRows [
    -- lights: two soft ceiling panels for inspection, plus the laser
    disk (50, 79.95, 70) (0, -1, 0) 14 (7, 7, 7),
    disk (50, 79.95, 120) (0, -1, 0) 9 (4, 4, 4.4),
    disk (8, 30, 80) (1, 0, 0) 1.5 (80, 3, 2),                 -- laser aperture, +x
    -- room
    plane (1, 0, 0) 0 (0.55, 0.55, 0.58),                      -- left
    plane (-1, 0, 0) (-100) (0.55, 0.55, 0.58),                -- right
    plane (0, 0, 1) 0 (0.6, 0.6, 0.62),                        -- back
    plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),                   -- front (behind camera)
    plane (0, 1, 0) 0 (0.35, 0.35, 0.37),                      -- floor
    plane (0, -1, 0) (-80) (0.7, 0.7, 0.7),                    -- ceiling
    -- optical table
    panel (50, 22, 70) (0, 1, 0) 44 (0.38, 0.27, 0.18),
    -- beam path: laser → fold mirror (turns +x into −z) → convex mirror
    panel (30, 30, 80) (-s, 0, -s) 5 (0.95, 0.95, 0.95) (mirror := true),   -- 45° fold mirror
    sphere (30, 30, 48) 6 (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true),    -- convex mirror
    -- stand-ins (see doc comment)
    panel (62, 30, 80) (0, 0, 1) 5 (0.6, 0.75, 0.95),                       -- "lens" (no refraction yet)
    panel (66, 30, 48) (-s, 0, s) 6 (0.9, 0.75, 0.25) (mirror := true),     -- "grating" (plain mirror)
    -- screen
    panel (92, 34, 70) (-1, 0, 0) 11 (0.92, 0.92, 0.92)
  ]

/-- Smallest grid dimension with `g^3 >= n` (for `manySpheres`). -/
def gridDim (n : Nat) : Nat :=
  match [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12].find? (fun g => n ≤ g * g * g) with
  | some g => g
  | none => n

/-- Room box with `n` small spheres on a grid (G-buffer scaling scene, H48):
one disk light, the 6 walls, then `n` spheres of radius ~2. -/
def manySpheres (n : Nat) : Scene :=
  let n := max 1 n
  let g := gridDim n
  let r : Float := 2.0
  let balls := (List.range n).map fun i =>
    let ix := i % g
    let iy := (i / g) % g
    let iz := i / (g * g)
    let x := 8 + 84 * ix.toFloat / (max 1 (g - 1)).toFloat
    let y := 8 + 64 * iy.toFloat / (max 1 (g - 1)).toFloat
    let z := 8 + 154 * iz.toFloat / (max 1 (g - 1)).toFloat
    let (cr, cg, cb) := hueRGB (i.toFloat / n.toFloat)
    sphere (x, y, z) r (0.7 * cr + 0.15, 0.7 * cg + 0.15, 0.7 * cb + 0.15) (0, 0, 0)
  Scene.ofRows (disk (50, 79.95, 80) (0, -1, 0) 22 (12, 12, 12) :: [
    plane (1, 0, 0) 0 (0.75, 0.25, 0.25),
    plane (-1, 0, 0) (-100) (0.25, 0.25, 0.75),
    plane (0, 0, 1) 0 (0.75, 0.75, 0.75),
    plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),
    plane (0, 1, 0) 0 (0.75, 0.75, 0.75),
    plane (0, -1, 0) (-80) (0.75, 0.75, 0.75)
  ] ++ balls)

/-- Gallery: a warm room with 12 colored ceiling lights plus a skylight, a mirror centerpiece,
a sphere pyramid, a ring of colored spheres, and three moving spheres (≈ 50 primitives, the
size where the GPU's coherent linear scan is fastest). -/
def gallery (t : Float := 0) : Scene :=
  let lights := (List.range 12).map fun i =>
    let row := i / 6
    let col := i % 6
    let (r, g, b) := hueRGB ((i.toFloat * 0.37) - Float.floor (i.toFloat * 0.37))
    disk (15 + 14 * col.toFloat, 79.95, 45 + 60 * row.toFloat) (0, -1, 0) 3 (9 * r, 9 * g, 9 * b)
  -- pyramid: 3×3 base, 2×2 middle, 1 top
  let pyramid :=
    ((List.range 9).map fun i =>
      sphere (18 + 7 * (i % 3).toFloat, 3.5, 40 + 7 * (i / 3).toFloat) 3.5 (0.8, 0.78, 0.72) (0, 0, 0)) ++
    ((List.range 4).map fun i =>
      sphere (21.5 + 7 * (i % 2).toFloat, 9.2, 43.5 + 7 * (i / 2).toFloat) 3.5 (0.75, 0.6, 0.45) (0, 0, 0)) ++
    [sphere (25, 14.9, 47) 3.5 (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true)]
  -- ring of 12 colored spheres around the centerpiece
  let ring := (List.range 12).map fun i =>
    let a := 6.2831853 * i.toFloat / 12
    let (r, g, b) := hueRGB (i.toFloat / 12)
    sphere (60 + 22 * Float.cos a, 3, 80 + 22 * Float.sin a) 3 (0.2 + 0.7 * r, 0.2 + 0.7 * g, 0.2 + 0.7 * b) (0, 0, 0)
  -- three movers: different radii, heights and speeds
  let movers := [
    sphere (60 + 14 * Float.cos (0.9 * t), 6 + 3 * Float.sin (1.7 * t), 80 + 14 * Float.sin (0.9 * t)) 4
      (0.9, 0.3, 0.2) (0, 0, 0),
    sphere (60 + 30 * Float.cos (-0.5 * t + 2), 22 + 6 * Float.sin (0.8 * t), 80 + 30 * Float.sin (-0.5 * t + 2)) 3
      (0.95, 0.95, 0.95) (0, 0, 0) (mirror := true),
    sphere (30 + 8 * Float.sin (1.3 * t), 4 + 10 * Float.abs (Float.sin (2.4 * t)), 115) 4 (0.2, 0.5, 0.95) (0, 0, 0)
  ]
  Scene.ofRows (lights ++ [
    disk (60, 79.95, 80) (0, -1, 0) 10 (4, 4, 4.3),            -- skylight
    plane (1, 0, 0) 0 (0.7, 0.62, 0.52),                        -- warm walls
    plane (-1, 0, 0) (-100) (0.7, 0.62, 0.52),
    plane (0, 0, 1) 0 (0.62, 0.6, 0.58),
    plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),
    plane (0, 1, 0) 0 (0.42, 0.3, 0.2),                         -- wooden floor
    plane (0, -1, 0) (-80) (0.75, 0.75, 0.75),
    sphere (60, 10, 80) 10 (0.97, 0.97, 0.97) (0, 0, 0) (mirror := true)   -- centerpiece
  ] ++ pyramid ++ ring ++ movers)

/-- Spiral: a rotating helix tower of 300 small colored spheres (every 10th a mirror) under a
ring of 8 colored lights (≈ 315 primitives, where the Metal BVH helps; rebuilt each frame). -/
def spiral (t : Float := 0) : Scene :=
  let n := 300
  let balls := (List.range n).map fun i =>
    let f := i.toFloat / n.toFloat
    let a := 0.32 * i.toFloat + 0.35 * t
    let rad := 8 + 26 * f
    let (r, g, b) := hueRGB f
    sphere (50 + rad * Float.cos a, 4 + 58 * f, 85 + rad * Float.sin a) 1.8
      (0.15 + 0.8 * r, 0.15 + 0.8 * g, 0.15 + 0.8 * b) (0, 0, 0) (mirror := i % 10 == 0)
  let lights := (List.range 8).map fun i =>
    let a := 6.2831853 * i.toFloat / 8
    let (r, g, b) := hueRGB (i.toFloat / 8)
    disk (50 + 30 * Float.cos a, 79.95, 85 + 30 * Float.sin a) (0, -1, 0) 4 (7 * r + 1, 7 * g + 1, 7 * b + 1)
  Scene.ofRows (lights ++ [
    disk (50, 79.95, 85) (0, -1, 0) 6 (2, 2, 2.2),               -- dim white fill
    plane (1, 0, 0) 0 (0.5, 0.5, 0.55),
    plane (-1, 0, 0) (-100) (0.5, 0.5, 0.55),
    plane (0, 0, 1) 0 (0.5, 0.5, 0.55),
    plane (0, 0, -1) (-170) (0.1, 0.1, 0.1),
    plane (0, 1, 0) 0 (0.25, 0.25, 0.28),
    plane (0, -1, 0) (-80) (0.6, 0.6, 0.62)
  ] ++ balls)

/-- Scenes by name (CLI `--scene`): `cornell`, `showcase`, `optics`, `lights<N>` (e.g. `lights32`),
`gallery`, `spiral`, or `spheres<N>` (e.g. `spheres1000`). -/
def sceneNamed (name : String) (t : Float := 0) : Scene :=
  if name == "cornell" then cornell
  else if name == "optics" then optics
  else if name == "gallery" then gallery t
  else if name == "spiral" then spiral t
  else if name.startsWith "lights" then manyLights ((name.drop 6).toNat?.getD 32) t
  else if name.startsWith "spheres" then manySpheres ((name.drop 7).toNat?.getD 1000)
  else showcase t

/-- Scene delta for dependency tracking: the old and new bounds (`cx cy cz r`) of every
sphere whose center or radius changed between `prev` and `cur` (same primitive order). -/
def movingBounds (prev cur : Scene) : FloatArray := Id.run do
  let mut out := FloatArray.empty
  for k in [0:min prev.count cur.count] do
    let pk := prev.data[k * stride]!
    if pk == 0 then
      let changed := [2, 4, 5, 6].any fun j => prev.data[k * stride + j]! != cur.data[k * stride + j]!
      if changed then
        for sc in [prev, cur] do
          out := out.push sc.data[k * stride + 4]! |>.push sc.data[k * stride + 5]!
            |>.push sc.data[k * stride + 6]! |>.push sc.data[k * stride + 2]!
  return out

/-! ## Camera -/

structure Camera where
  px : Float := 50
  py : Float := 40
  pz : Float := 160
  yaw : Float := 0       -- radians, 0 looks down -z
  pitch : Float := 0
  tanHalf : Float := 0.6

/-- Default camera per scene: `optics` looks down onto the bench from above the front of
the room; the others use the standard view. -/
def sceneCamera (name : String) : Camera :=
  if name == "optics" then { px := 50, py := 58, pz := 150, pitch := -0.38 } else {}

/-- Per-scene viewer preset for demo mode (N / B cycle `demoPresets` in order):
`ris` = RIS light candidates on Metal (0 = uniform NEE), `animated` = the scene moves and keeps a
rolling history, `history` = the per-pixel sample cap while animating (samples). -/
structure DemoPreset where
  scene : String
  ris : Nat := 8
  animated : Bool
  history : Float := 32

/-- The demo table: one row per scene, in the order N / B step through them. -/
def demoPresets : List DemoPreset :=
  [ { scene := "gallery", animated := true },
    { scene := "spiral", animated := true },
    { scene := "showcase", animated := true },
    { scene := "lights32", animated := false },
    { scene := "optics", animated := false },
    { scene := "cornell", animated := false } ]

/-- Preset for a scene name; names outside the demo table keep the viewer's old default
(animated, 32-sample history). -/
def demoPreset (name : String) : DemoPreset :=
  (demoPresets.find? (·.scene == name)).getD { scene := name, animated := true }

def demoScenes : List String := demoPresets.map (·.scene)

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

/-- `2⁻²⁴`. Float literals are top-level constants so they are computed once:
inside recursive functions Lean would otherwise rebuild them (bignum math) on every call. -/
def inv2pow24 : Float := 1.0 / 16777216.0

/-- Uniform in [0,1) from the top 24 bits: exact in float32 as well, so every backend
draws identical values and the C/Metal float32 version can never round up to 1.0
(the old `x · 2⁻³²` form did for 128 inputs; RESEARCH.md P5/H17). -/
@[inline] def toUnit (x : UInt32) : Float := (x >>> 8).toFloat * inv2pow24

end PathTracer
