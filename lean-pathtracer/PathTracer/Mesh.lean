import PathTracer.App

/-!
# Triangle-mesh path, Phase 6 (NEXTGEN.md): C backend first

A mesh is a vertex + index buffer rendered alongside the analytic primitives.
The C backend (`native/mesh.c`) holds one mesh slot and a binned-SAH BVH over
it; closest-hit and shadow-ray traversal test the BVH in addition to the
analytic loop. Metal keeps the analytic path (a Metal port would upload the
same 10-float/node layout and run the same traversal; see `H52.md`).

This file holds what can live in Lean:
* an icosphere tessellation of one showcase ball (`icosSoup`, with a proven
  triangle count),
* the mesh scene variant (`tessShowcase`: showcase minus the green ball),
* the FFI bindings to the C mesh slot,
* a Lean-side BVH validator (`bvhWellFormed`) over the exported node array,
  with proven soundness lemmas, and
* the H52 convergence harness (`h52`).

## Proven vs checked (exact statement)

*Proven* (axiom-free, `#print axioms` in `WORKER_REPORT.md`):
`icosSoup_length` (soup at level `n` has `20 * 4 ^ n` triangles),
`boxSubsetB_true` (the Bool containment test means the Prop statement),
`checkNode_true` / `checkAllFrom_sound` / `checkLinks_sound` (a passing
link check means every internal node's children are in bounds and their
boxes satisfy `boxSubset`), `tilesFrom_cover` / `tilesFrom_unique`
(a passing tiling check means every triangle index is covered by exactly
one leaf: the geometry analogue of `Transport.exactly_once`).

*Checked, not proven*: the numeric float-containment values themselves
(Lean core gives `Float ≤` no transitivity/refl lemmas, and adding them
would be new axioms), the float→index roundtrip in `parseNodes`, and the
C-side facts (BVH build terminates, traversal visits every candidate).
Those run as executable checks inside `h52` and `validate/H52.sh`.
-/


namespace PathTracer.Mesh
open PathTracer FFI

/-- 3D point. -/
abbrev P3 := Float × Float × Float

def vmid (a b : P3) : P3 :=
  ((a.1 + b.1) / 2, (a.2.1 + b.2.1) / 2, (a.2.2 + b.2.2) / 2)

/-- Project `p` onto the sphere. Midpoints of distinct sphere points never hit
the center, so the degenerate divide is unreachable in `icosSoup`. -/
def vnorm (cx cy cz r : Float) (p : P3) : P3 :=
  let dx := p.1 - cx; let dy := p.2.1 - cy; let dz := p.2.2 - cz
  let l := Float.sqrt (dx * dx + dy * dy + dz * dz)
  (cx + r * dx / l, cy + r * dy / l, cz + r * dz / l)

/-- Project an origin-relative template vertex onto the sphere. `icosaVerts`
live around the origin, so (unlike subdivided midpoints handled by `vnorm`)
they must be normalized directly, not relative to the center. -/
def vnorm0 (cx cy cz r : Float) (p : P3) : P3 :=
  let l := Float.sqrt (p.1 * p.1 + p.2.1 * p.2.1 + p.2.2 * p.2.2)
  (cx + r * p.1 / l, cy + r * p.2.1 / l, cz + r * p.2.2 / l)

/-! ## Icosphere tessellation (triangle soup, no shared-vertex bookkeeping) -/

/-- One triangle. -/
abbrev Tri := P3 × P3 × P3

def icosaVerts : List P3 :=
  let t := (1 + Float.sqrt 5) / 2
  [(-1, t, 0), (1, t, 0), (-1, -t, 0), (1, -t, 0),
   (0, -1, t), (0, 1, t), (0, -1, -t), (0, 1, -t),
   (t, 0, -1), (t, 0, 1), (-t, 0, -1), (-t, 0, 1)]

def icosaFaces : List (Nat × Nat × Nat) :=
  [(0,11,5),(0,5,1),(0,1,7),(0,7,10),(0,10,11),
   (1,5,9),(5,11,4),(11,10,2),(10,7,6),(7,1,8),
   (3,9,4),(3,4,2),(3,2,6),(3,6,8),(3,8,9),
   (4,9,5),(2,4,11),(6,2,10),(8,6,7),(9,8,1)]

def lookupVert (vs : List P3) (i : Nat) : P3 := vs[i]?.getD (0, 0, 0)

def icosaBase (cx cy cz r : Float) : List Tri :=
  icosaFaces.map fun (i, j, k) =>
    (vnorm0 cx cy cz r (lookupVert icosaVerts i),
     vnorm0 cx cy cz r (lookupVert icosaVerts j),
     vnorm0 cx cy cz r (lookupVert icosaVerts k))

/-- Split one triangle into four, projecting new vertices onto the sphere. -/
def splitTri (cx cy cz r : Float) : Tri → List Tri
  | (a, b, c) =>
    let ab := vnorm cx cy cz r (vmid a b)
    let bc := vnorm cx cy cz r (vmid b c)
    let ca := vnorm cx cy cz r (vmid c a)
    [(a, ab, ca), (b, bc, ab), (c, ca, bc), (ab, bc, ca)]

theorem splitTri_length (cx cy cz r : Float) (t : Tri) :
    (splitTri cx cy cz r t).length = 4 := by
  cases t with
  | mk a bc =>
    cases bc with
    | mk b c => rfl

/-- `n` subdivision levels over a soup. -/
def subdivSoup (cx cy cz r : Float) : Nat → List Tri → List Tri
  | 0, s => s
  | n + 1, s => subdivSoup cx cy cz r n (s.flatMap (splitTri cx cy cz r))

theorem length_flatMap_all4 (s : List Tri) (f : Tri → List Tri)
    (h : ∀ t ∈ s, (f t).length = 4) :
    (s.flatMap f).length = s.length * 4 := by
  induction s with
  | nil => rfl
  | cons t ts ih =>
    have h1 : (f t).length = 4 := h t (by simp)
    have h2 : (ts.flatMap f).length = ts.length * 4 :=
      ih (fun t' ht => h t' (List.mem_cons_of_mem _ ht))
    simp only [List.flatMap_cons, List.length_append, List.length_cons, h1, h2]
    omega

theorem subdivSoup_length (cx cy cz r : Float) (s : List Tri) (n : Nat) :
    (subdivSoup cx cy cz r n s).length = s.length * 4 ^ n := by
  induction n generalizing s with
  | zero => simp [subdivSoup]
  | succ n ih =>
    simp only [subdivSoup]
    rw [ih, length_flatMap_all4 _ _ (fun t _ => splitTri_length _ _ _ _ t)]
    rw [Nat.pow_succ]
    ac_rfl

/-- Icosphere soup at subdivision `level`: exactly `20 * 4 ^ level` triangles. -/
def icosSoup (cx cy cz r : Float) (level : Nat) : List Tri :=
  subdivSoup cx cy cz r level (icosaBase cx cy cz r)

theorem icosSoup_length (cx cy cz r : Float) (level : Nat) :
    (icosSoup cx cy cz r level).length = 20 * 4 ^ level := by
  simp [icosSoup, subdivSoup_length, icosaBase, icosaFaces]

/-- Flatten a soup to C buffers: duplicated vertices, identity indices.
Per-vertex smooth normals are radial `(v - center) / r`: exact for the
icosphere, so shading converges to the analytic sphere (flat facets alone
stall at grazing limbs; see H52). -/
def soupToBuffers (cx cy cz r : Float) (soup : List Tri) :
    FloatArray × FloatArray × FloatArray :=
  let pushP (acc : FloatArray × FloatArray) (p : P3) : FloatArray × FloatArray :=
    let (verts, nrms) := acc
    let dx := p.1 - cx; let dy := p.2.1 - cy; let dz := p.2.2 - cz
    let l := Float.sqrt (dx * dx + dy * dy + dz * dz)
    (verts.push p.1 |>.push p.2.1 |>.push p.2.2,
     nrms.push (dx / l) |>.push (dy / l) |>.push (dz / l))
  let (verts, nrms) := soup.foldl (fun acc (a, b, c) =>
    pushP (pushP (pushP acc a) b) c) (FloatArray.empty, FloatArray.empty)
  let idx := (List.range (3 * soup.length)).foldl
    (fun acc i => acc.push i.toFloat) FloatArray.empty
  (verts, nrms, idx)

/-! ## Mesh scene variant: showcase with the green ball tessellated -/

/-- The replaced primitive: green diffuse ball, center (76,10,42), radius 10. -/
def greenBall : P3 := (76, 10, 42)
def greenR : Float := 10
def greenCol : FloatArray := FloatArray.mk #[0.25, 0.75, 0.3]

def isGreenBall (r : Vector Float stride) : Bool :=
  let a := r.toArray
  a[0]! == 0 && a[2]! == 10 && a[4]! == 76 && a[5]! == 10 && a[6]! == 42

/-- Showcase rows minus the green ball (rendered as a mesh instead). -/
def tessShowcaseRows (t : Float) : List (Vector Float stride) :=
  (showcaseRows t).filter fun r => !isGreenBall r

def tessShowcase (t : Float) : Scene := Scene.ofRows (tessShowcaseRows t)

/-! ## FFI: the C mesh slot -/

@[extern "pt_mesh_set"] opaque meshSet
  (verts nrm idx col : @& FloatArray) (mirror : UInt32) : IO UInt32
@[extern "pt_mesh_build"] opaque meshBuild : IO Float
@[extern "pt_mesh_clear"] opaque meshClear : IO Unit
@[extern "pt_mesh_stats"] opaque meshStats : IO FloatArray
@[extern "pt_mesh_nodes"] opaque meshNodes : IO FloatArray

/-! ## BVH validator over the exported node array -/

structure BBox where
  lo : P3
  hi : P3
deriving Repr, DecidableEq, Inhabited

/-- Child box within parent box (componentwise). -/
def boxSubset (a b : BBox) : Prop :=
  b.lo.1 ≤ a.lo.1 ∧ b.lo.2.1 ≤ a.lo.2.1 ∧ b.lo.2.2 ≤ a.lo.2.2 ∧
  a.hi.1 ≤ b.hi.1 ∧ a.hi.2.1 ≤ b.hi.2.1 ∧ a.hi.2.2 ≤ b.hi.2.2

def boxSubsetB (a b : BBox) : Bool :=
  decide (b.lo.1 ≤ a.lo.1) && decide (b.lo.2.1 ≤ a.lo.2.1) &&
  decide (b.lo.2.2 ≤ a.lo.2.2) &&
  decide (a.hi.1 ≤ b.hi.1) && decide (a.hi.2.1 ≤ b.hi.2.1) &&
  decide (a.hi.2.2 ≤ b.hi.2.2)

theorem boxSubsetB_true (a b : BBox) : boxSubsetB a b = true ↔ boxSubset a b := by
  simp only [boxSubsetB, boxSubset, decide_eq_true_eq, Bool.and_eq_true, and_assoc]

structure BVHNode where
  box : BBox
  kids : Option (Nat × Nat)
  start : Nat
  count : Nat
deriving Repr, DecidableEq, Inhabited

/-- Exact float→index conversion: truncate and check the roundtrip. -/
def toIdx (x : Float) : Option Nat :=
  let n := x.toUInt32.toNat
  if n.toFloat == x then some n else none

/-- Parse the 10-float/node export; `none` on any malformed entry. -/
def parseNodes (a : FloatArray) : Option (Array BVHNode) := Id.run do
  if a.size % 10 != 0 || a.size == 0 then return none
  let n := a.size / 10
  let mut out : Array BVHNode := Array.emptyWithCapacity n
  for i in [0:n] do
    let g (j : Nat) : Float := a[10 * i + j]!
    let b : BBox := ⟨(g 0, g 1, g 2), (g 3, g 4, g 5)⟩
    let mut kids : Option (Nat × Nat) := none
    unless g 6 == -1 && g 7 == -1 do
      match toIdx (g 6), toIdx (g 7) with
      | some l, some r => kids := some (l, r)
      | _, _ => return none
    let some s := toIdx (g 8) | return none
    let some c := toIdx (g 9) | return none
    out := out.push ⟨b, kids, s, c⟩
  return some out

/-- One-step meaning of the link check at node `i`. -/
def nodeOK (nodes : Array BVHNode) (i : Nat) : Prop :=
  match nodes[i]? with
  | none => False
  | some nd =>
    match nd.kids with
    | none => True
    | some (l, r) =>
      ∃ lc rc : BVHNode, nodes[l]? = some lc ∧ nodes[r]? = some rc ∧
        boxSubset lc.box nd.box ∧ boxSubset rc.box nd.box

def checkNode (nodes : Array BVHNode) (i : Nat) : Bool :=
  match nodes[i]? with
  | none => false
  | some nd =>
    match nd.kids with
    | none => true
    | some (l, r) =>
      match nodes[l]?, nodes[r]? with
      | some lc, some rc => boxSubsetB lc.box nd.box && boxSubsetB rc.box nd.box
      | _, _ => false

theorem checkNode_true (nodes : Array BVHNode) (i : Nat) :
    checkNode nodes i = true ↔ nodeOK nodes i := by
  unfold checkNode nodeOK
  cases _ : nodes[i]? with
  | none => simp_all
  | some nd =>
    cases _ : nd.kids with
    | none => simp_all
    | some pr =>
      obtain ⟨l, r⟩ := pr
      cases _ : nodes[l]? <;> cases _ : nodes[r]? <;> simp_all [boxSubsetB_true]

/-- Every node index below `n` passes the one-step check. -/
def checkAllFrom (nodes : Array BVHNode) : Nat → Bool
  | 0 => true
  | n + 1 => checkNode nodes n && checkAllFrom nodes n

def checkLinks (nodes : Array BVHNode) : Bool := checkAllFrom nodes nodes.size

theorem checkAllFrom_sound (nodes : Array BVHNode) (n : Nat) :
    checkAllFrom nodes n = true → ∀ i, i < n → nodeOK nodes i := by
  induction n with
  | zero =>
    intro _ i hi
    omega
  | succ n ih =>
    intro h i hi
    simp only [checkAllFrom, Bool.and_eq_true] at h
    by_cases heq : i = n
    · rw [heq]; exact (checkNode_true nodes n).mp h.1
    · exact ih h.2 i (by omega)

theorem checkLinks_sound (nodes : Array BVHNode) :
    checkLinks nodes = true → ∀ i, i < nodes.size → nodeOK nodes i := by
  intro h i hi
  exact checkAllFrom_sound nodes nodes.size h i hi

/-- Leaf (start, count) ranges. -/
def leafRanges (nodes : Array BVHNode) : List (Nat × Nat) :=
  nodes.toList.filterMap fun nd =>
    match nd.kids with
    | none => some (nd.start, nd.count)
    | some _ => none

/-- Ranges tile `[pos, nTris)` contiguously, in emission order.
The C builder allocates nodes preorder, so leaves arrive left-to-right with
increasing starts; the validator checks contiguity rather than assuming it. -/
def tilesFrom : List (Nat × Nat) → Nat → Nat → Bool
  | [], pos, nTris => pos == nTris
  | (s, c) :: rest, pos, nTris => s == pos && tilesFrom rest (pos + c) nTris

def rangesTile (rs : List (Nat × Nat)) (nTris : Nat) : Bool :=
  tilesFrom rs 0 nTris

/-- Tiling implies coverage: every index lands in some leaf range. -/
theorem tilesFrom_cover (rs : List (Nat × Nat)) (pos nTris : Nat) :
    tilesFrom rs pos nTris = true →
    ∀ t, pos ≤ t → t < nTris → ∃ s c, (s, c) ∈ rs ∧ s ≤ t ∧ t < s + c := by
  induction rs generalizing pos with
  | nil =>
    intro h t hpos hlt
    simp only [tilesFrom, beq_iff_eq] at h
    omega
  | cons hd tl ih =>
    intro h t hpos hlt
    simp only [tilesFrom, Bool.and_eq_true, beq_iff_eq] at h
    obtain ⟨hhead, htail⟩ := h
    by_cases hmem : t < pos + hd.2
    · refine ⟨hd.1, hd.2, by simp, ?_, ?_⟩
      · rw [hhead]; exact hpos
      · rw [hhead]; exact hmem
    · obtain ⟨s', c', hm, hs, ht⟩ := ih (pos + hd.2) htail t (by omega) hlt
      exact ⟨s', c', by simp [hm], hs, ht⟩

/-- Tiling implies every later range starts at or after `pos`. -/
theorem tilesFrom_lower (rs : List (Nat × Nat)) (pos nTris : Nat) :
    tilesFrom rs pos nTris = true → ∀ (s c), (s, c) ∈ rs → pos ≤ s := by
  induction rs generalizing pos with
  | nil =>
    intro _ s c h
    simp at h
  | cons hd tl ih =>
    intro h s' c' hm
    simp only [tilesFrom, Bool.and_eq_true, beq_iff_eq] at h
    obtain ⟨hhead, htail⟩ := h
    simp only [List.mem_cons] at hm
    rcases hm with hm | hm
    · have e1 : s' = hd.1 := congrArg Prod.fst hm
      omega
    · exact Nat.le_trans (by omega : pos ≤ pos + hd.2) (ih _ htail _ _ hm)

/-- Tiling implies uniqueness: no index lands in two leaf ranges. -/
theorem tilesFrom_unique (rs : List (Nat × Nat)) (pos nTris : Nat) :
    tilesFrom rs pos nTris = true →
    ∀ t (s₁ c₁) (s₂ c₂), (s₁, c₁) ∈ rs → (s₂, c₂) ∈ rs →
      s₁ ≤ t → t < s₁ + c₁ → s₂ ≤ t → t < s₂ + c₂ → (s₁, c₁) = (s₂, c₂) := by
  induction rs generalizing pos with
  | nil =>
    intro _ t _ _ _ _ hmem _ _ _ _ _
    simp at hmem
  | cons hd tl ih =>
    intro h t s₁ c₁ s₂ c₂ h₁ h₂ hlo₁ hhi₁ hlo₂ hhi₂
    simp only [tilesFrom, Bool.and_eq_true, beq_iff_eq] at h
    obtain ⟨hhead, htail⟩ := h
    simp only [List.mem_cons] at h₁ h₂
    rcases h₁ with h₁ | h₁ <;> rcases h₂ with h₂ | h₂
    · rw [h₁, h₂]
    · have e1 : s₁ = hd.1 := congrArg Prod.fst h₁
      have g1 : c₁ = hd.2 := congrArg Prod.snd h₁
      have hge := tilesFrom_lower tl (pos + hd.2) nTris htail s₂ c₂ h₂
      have hfalse : False := by omega
      exact False.elim hfalse
    · have e2 : s₂ = hd.1 := congrArg Prod.fst h₂
      have g2 : c₂ = hd.2 := congrArg Prod.snd h₂
      have hge := tilesFrom_lower tl (pos + hd.2) nTris htail s₁ c₁ h₁
      have hfalse : False := by omega
      exact False.elim hfalse
    · exact ih _ htail _ _ _ _ _ h₁ h₂ hlo₁ hhi₁ hlo₂ hhi₂

/-- The full validator: nonempty export, every link sound, leaves tile `[0, nTris)`. -/
def bvhWellFormed (nodes : Array BVHNode) (nTris : Nat) : Bool :=
  !nodes.isEmpty && checkLinks nodes && rangesTile (leafRanges nodes) nTris

/-- A passing validator means exact cover: every triangle in exactly one leaf. -/
theorem bvhWellFormed_cover (nodes : Array BVHNode) (nTris : Nat) :
    bvhWellFormed nodes nTris = true →
    ∀ t, t < nTris →
      ∃ s c, (s, c) ∈ leafRanges nodes ∧ s ≤ t ∧ t < s + c := by
  intro h t ht
  simp only [bvhWellFormed, Bool.and_eq_true] at h
  obtain ⟨⟨-, -⟩, htile⟩ := h
  exact tilesFrom_cover _ 0 nTris htile t (Nat.zero_le _) ht

theorem bvhWellFormed_unique (nodes : Array BVHNode) (nTris : Nat) :
    bvhWellFormed nodes nTris = true →
    ∀ (s₁ c₁) (s₂ c₂), (s₁, c₁) ∈ leafRanges nodes → (s₂, c₂) ∈ leafRanges nodes →
      s₁ ≤ t → t < s₁ + c₁ → s₂ ≤ t → t < s₂ + c₂ → (s₁, c₁) = (s₂, c₂) := by
  intro h s₁ c₁ s₂ c₂ h₁ h₂ hlo₁ hhi₁ hlo₂ hhi₂
  simp only [bvhWellFormed, Bool.and_eq_true] at h
  obtain ⟨⟨-, -⟩, htile⟩ := h
  exact tilesFrom_unique _ 0 nTris htile _ _ _ _ _ h₁ h₂ hlo₁ hhi₁ hlo₂ hhi₂

/-! ## H52 convergence harness: tessellated green ball vs analytic -/

/-- Upload the level-`level` icosphere of the green ball into the C mesh slot
and build its BVH. Returns `(triangle count, build ms)`. -/
def uploadBall (level : Nat) : IO (Nat × Float) := do
  let soup := icosSoup greenBall.1 greenBall.2.1 greenBall.2.2 greenR level
  let (verts, nrms, idx) := soupToBuffers greenBall.1 greenBall.2.1 greenBall.2.2 greenR soup
  let rc ← meshSet verts nrms idx greenCol 0
  if rc != 0 then throw (IO.userError s!"meshSet failed at level {level}")
  let ms ← meshBuild
  return (soup.length, ms)

/-- H52: render the analytic showcase and the tessellated variant (levels 1-5,
NEE off so the inscribed-mesh shadow crescent at the ball limb cannot stall
convergence; see H52.md) on the C backend and compare 16x16 tile means.
Prints one `H52 ...` line per level plus timing and a report-only NEE-on L5
spot check (`H52NEE ...`), and returns 0 iff tile diffs are monotone
non-increasing (within 0.2 noise) and ≤ 1.5 at level 5, with every BVH
well-formed. -/
def h52 (w h spp : Nat) : IO UInt32 := do
  let cam : Camera := {}
  let camBuf := cam.toBuffer (w.toFloat / h.toFloat)
  setHistory 0
  setNoNee 1
  -- Analytic reference (`cInit` clears the mesh slot, so this is mesh-free).
  cInit (showcase 0).data w.toUInt32 h.toUInt32
  cRender camBuf 0 7 spp.toUInt32 5
  let ref ← readRGBA 2
  let mut tiles : Array Float := #[]
  let mut wfAll := true
  for level in [1, 2, 3, 4, 5] do
    -- `cInit` first: it clears the mesh slot, then we upload fresh.
    cInit (tessShowcase 0).data w.toUInt32 h.toUInt32
    let (ntris, bms) ← uploadBall level
    let raw ← meshNodes
    let wf := match parseNodes raw with
      | some arr => bvhWellFormed arr ntris
      | none => false
    if !wf then wfAll := false
    let r0 ← IO.monoMsNow
    cRender camBuf 0 7 spp.toUInt32 5
    let img ← readRGBA 2
    let r1 ← IO.monoMsNow
    let (_, tile) := App.compareRGBA w h ref img
    tiles := tiles.push tile
    let secs := (r1 - r0).toFloat / 1000.0
    let mrps := if secs > 0 then (w.toFloat * h.toFloat * spp.toFloat) / secs / 1e6 else 0
    IO.println s!"H52 level={level} tris={ntris} tile={tile} buildMs={bms} renderMs={r1 - r0} mrays={mrps} wellformed={wf}"
  let mut mono := true
  for i in [0:4] do
    if tiles[i + 1]! > tiles[i]! + 0.2 then mono := false
  let mut tStat : Array Nat := #[]
  let mut tMesh : Array Nat := #[]
  for _ in [0:3] do
    cInit (showcase 0).data w.toUInt32 h.toUInt32
    let t0 ← IO.monoMsNow
    cRender camBuf 0 7 spp.toUInt32 5
    let t1 ← IO.monoMsNow
    cInit (tessShowcase 0).data w.toUInt32 h.toUInt32
    let _ ← uploadBall 5
    let t2 ← IO.monoMsNow
    cRender camBuf 0 7 spp.toUInt32 5
    let t3 ← IO.monoMsNow
    tStat := tStat.push (t1 - t0)
    tMesh := tMesh.push (t3 - t2)
    IO.println s!"H52 timing analyticMs={t1 - t0} meshL5Ms={t3 - t2}"
  -- NEE-on L5 spot check (report-only): the inscribed mesh casts a shadow
  -- crescent the analytic sphere does not, so this stalls near ~2.8 and is
  -- excluded from the gate (see H52.md).
  setNoNee 0
  cInit (showcase 0).data w.toUInt32 h.toUInt32
  cRender camBuf 0 7 spp.toUInt32 5
  let refNee ← readRGBA 2
  cInit (tessShowcase 0).data w.toUInt32 h.toUInt32
  let _ ← uploadBall 5
  cRender camBuf 0 7 spp.toUInt32 5
  let imgNee ← readRGBA 2
  let (_, tileNee) := App.compareRGBA w h refNee imgNee
  IO.println s!"H52NEE level=5 tile={tileNee} note=report-only"
  let pass := mono && tiles[4]! ≤ 1.5 && wfAll
  IO.println s!"H52 RESULT maxTileL5={tiles[4]!} monotone={mono} wellformed={wfAll} analyticMs={tStat} meshL5Ms={tMesh} threshold=mono+0.2,<=1.5"
  return if pass then 0 else 1


end PathTracer.Mesh

