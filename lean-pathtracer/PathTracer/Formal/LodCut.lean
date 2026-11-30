/-!
# LOD DAG cut theorem (NEXTGEN.md Phase 8, H58)

A cluster LOD DAG (as built offline by meshoptimizer's `clusterlod`: clusterize,
group clusters, simplify each group, repeat) is modelled abstractly:

* every cluster `c : Nat` has an error `err c : Nat` and an optional parent
  `parent c : Option Nat` (the simplified cluster of its group; roots have none);
* `groupOf` records which simplification group a cluster belongs to
  (clusters simplified together share a parent);
* every surface region is covered by a chain of clusters, finest first,
  consecutive clusters linked by `parent`, ending at a root.

The runtime cut draws cluster `c` iff its error is within the threshold `tau`
while its parent's error exceeds it (roots have no parent, i.e. parent error is
infinity, so a root is drawn iff its own error is within budget):

  selected c  <=>  err c <= tau  /\  (parent c = none \/ tau < err (parent c))

Main result `LodDAG.exact_cover`: if errors are monotone up the DAG along a
region's chain and some cluster on the chain is within budget, then exactly one
cluster on the chain is selected (no gaps, no overlaps). This is the same
*exactly-once* shape as `Transport.exactly_once`, applied to geometry instead
of light paths.

`LodDAG.badDAG_overlap` / `badDAG_not_mono` give the minimized counterexample
when monotonicity fails (in the style of `Transport.buggy_drops_light`): the
offending region is then drawn twice.

Errors are `Nat`: meshoptimizer errors quantize to integers and the cut logic is
purely order-theoretic, so it carries over to rationals unchanged.
-/

namespace PathTracer.Formal.LodCut

/-- Abstract cluster LOD DAG. -/
structure LodDAG where
  err : Nat → Nat
  parent : Nat → Option Nat
  groupOf : Nat → Nat

/-- Cut rule (Prop version): draw `c` iff its error is within budget and its
parent's error exceeds it. A root (`parent c = none`) is drawn iff its own
error is within budget. -/
def LodDAG.selected (G : LodDAG) (tau c : Nat) : Prop :=
  G.err c ≤ tau ∧ match G.parent c with
    | none => True
    | some p => tau < G.err p

/-- Cut rule (decidable version, for the checked validator). -/
def LodDAG.selectedB (G : LodDAG) (tau c : Nat) : Bool :=
  decide (G.err c ≤ tau) && match G.parent c with
    | none => true
    | some p => decide (tau < G.err p)

/-- A region's covering chain, finest first: consecutive clusters linked by
`parent`, ending at a root. -/
def LodDAG.IsChain (G : LodDAG) : List Nat → Prop
  | [] => False
  | [c] => G.parent c = none
  | c :: d :: rest => G.parent c = some d ∧ G.IsChain (d :: rest)

/-- Bool version of the chain check. -/
def LodDAG.isChainB (G : LodDAG) : List Nat → Bool
  | [] => false
  | [c] => decide (G.parent c = none)
  | c :: d :: rest => decide (G.parent c = some d) && G.isChainB (d :: rest)

/-- Errors are monotone up the DAG along the chain. -/
def LodDAG.MonoOn (G : LodDAG) : List Nat → Prop
  | [] => True
  | [_] => True
  | c :: d :: rest => G.err c ≤ G.err d ∧ G.MonoOn (d :: rest)

/-- Bool version of the monotonicity check. -/
def LodDAG.monoOnB (G : LodDAG) : List Nat → Bool
  | [] => true
  | [_] => true
  | c :: d :: rest => decide (G.err c ≤ G.err d) && G.monoOnB (d :: rest)

/-- Number of selected clusters on a chain (occurrences are counted; chains in
the validator have no duplicates). -/
def LodDAG.countSelected (G : LodDAG) (tau : Nat) : List Nat → Nat
  | [] => 0
  | c :: rest =>
    (match G.selectedB tau c with | true => 1 | false => 0) + LodDAG.countSelected G tau rest

/-- The Bool cut matches the Prop cut. -/
theorem LodDAG.selectedB_spec (G : LodDAG) (tau c : Nat) :
    G.selectedB tau c = true ↔ G.selected tau c := by
  unfold selectedB selected
  cases hpar : G.parent c with
  | none => by_cases h : G.err c ≤ tau <;> simp [h]
  | some p => by_cases h1 : G.err c ≤ tau <;> by_cases h2 : tau < G.err p <;> simp [h1, h2]

/-- Bool chain check matches the Prop chain. -/
theorem LodDAG.isChainB_spec (G : LodDAG) : ∀ (L : List Nat),
    G.isChainB L = true ↔ G.IsChain L := by
  intro L
  induction L with
  | nil => simp [isChainB, IsChain]
  | cons c rest ih =>
    cases rest with
    | nil => simp [isChainB, IsChain]
    | cons d rest' =>
      simp only [isChainB, IsChain]
      by_cases h : G.parent c = some d <;> simp [h, ih]

/-- Bool monotonicity check matches the Prop version. -/
theorem LodDAG.monoOnB_spec (G : LodDAG) : ∀ (L : List Nat),
    G.monoOnB L = true ↔ G.MonoOn L := by
  intro L
  induction L with
  | nil => simp [monoOnB, MonoOn]
  | cons c rest ih =>
    cases rest with
    | nil => simp [monoOnB, MonoOn]
    | cons d rest' =>
      simp only [monoOnB, MonoOn]
      by_cases h : G.err c ≤ G.err d <;> simp [h, ih]

/-- Monotonicity propagates from the head: the head's error is below every
cluster on the chain. -/
theorem LodDAG.mono_cons_le (G : LodDAG) (d : Nat) (rest : List Nat) (w : Nat)
    (hmono : G.MonoOn (d :: rest)) (hmem : w ∈ d :: rest) :
    G.err d ≤ G.err w := by
  induction rest generalizing d w with
  | nil =>
    cases List.mem_cons.mp hmem with
    | inl h => subst h; exact Nat.le_refl _
    | inr h => cases h
  | cons e rest' ih =>
    have hpair : G.err d ≤ G.err e ∧ G.MonoOn (e :: rest') := hmono
    cases List.mem_cons.mp hmem with
    | inl h => subst h; exact Nat.le_refl _
    | inr h => exact Nat.le_trans hpair.1 (ih e w hpair.2 h)

/-- Exact cover: under monotone errors, exactly one cluster on the chain is
selected (no gaps, no overlaps). Stated without `ExistsUnique` notation so no
extra import is needed: one witness plus uniqueness. -/
theorem LodDAG.exact_cover (G : LodDAG) (tau : Nat) : ∀ (L : List Nat),
    G.IsChain L → G.MonoOn L → (∃ w ∈ L, G.err w ≤ tau) →
    ∃ c, c ∈ L ∧ G.selected tau c ∧ ∀ y, y ∈ L → G.selected tau y → y = c := by
  intro L
  induction L with
  | nil => intro hchain _ _; cases hchain
  | cons c rest ih =>
    intro hchain hmono hex
    cases rest with
    | nil =>
      have hroot : G.parent c = none := hchain
      obtain ⟨w, hmemw, hw⟩ := hex
      cases List.mem_cons.mp hmemw with
      | inl h =>
        have hw' : G.err c ≤ tau := h ▸ hw
        refine ⟨c, List.mem_cons.mpr (Or.inl rfl), ⟨hw', ?_⟩, ?_⟩
        · rw [hroot]; trivial
        · intro y hy hsel
          cases List.mem_cons.mp hy with
          | inl h2 => exact h2
          | inr h2 => cases h2
      | inr h => cases h
    | cons d rest' =>
      have hpair : G.parent c = some d ∧ G.IsChain (d :: rest') := hchain
      have hmono_pair : G.err c ≤ G.err d ∧ G.MonoOn (d :: rest') := hmono
      by_cases hec : G.err c ≤ tau
      · by_cases hpd : tau < G.err d
        · refine ⟨c, List.mem_cons.mpr (Or.inl rfl), ⟨hec, ?_⟩, ?_⟩
          · rw [hpair.1]; exact hpd
          · intro y hy hsely
            cases List.mem_cons.mp hy with
            | inl h => exact h
            | inr h =>
              have hdw : G.err d ≤ G.err y :=
                G.mono_cons_le d rest' y hmono_pair.2 h
              have hy_le : G.err y ≤ tau := hsely.1
              have hcon : False := by omega
              cases hcon
        · have hle : G.err d ≤ tau := by omega
          obtain ⟨w', hwmem, hwsel, huniq⟩ :=
            ih hpair.2 hmono_pair.2
              ⟨d, List.mem_cons.mpr (Or.inl rfl), hle⟩
          refine ⟨w', List.mem_cons.mpr (Or.inr hwmem), hwsel, ?_⟩
          intro y hy hsely
          cases List.mem_cons.mp hy with
          | inl h =>
            have hsely_c : G.selected tau c := h ▸ hsely
            have h2 : tau < G.err d := by
              have hh := hsely_c.2
              rw [hpair.1] at hh
              exact hh
            exact absurd h2 hpd
          | inr h => exact huniq y h hsely
      · obtain ⟨w, hmemw, hw⟩ := hex
        cases List.mem_cons.mp hmemw with
        | inl h =>
          have hw' : G.err c ≤ tau := h ▸ hw
          exact absurd hw' hec
        | inr h =>
          obtain ⟨w', hwmem, hwsel, huniq⟩ :=
            ih hpair.2 hmono_pair.2 ⟨w, h, hw⟩
          refine ⟨w', List.mem_cons.mpr (Or.inr hwmem), hwsel, ?_⟩
          intro y hy hsely
          cases List.mem_cons.mp hy with
          | inl h2 =>
            have hle2 : G.err c ≤ tau := h2 ▸ hsely.1
            exact absurd hle2 hec
          | inr h2 => exact huniq y h2 hsely

/-- Decidable per-chain check: exactly one selected cluster. -/
def LodDAG.checkChain (G : LodDAG) (tau : Nat) (L : List Nat) : Bool :=
  decide (G.countSelected tau L = 1)

/-- Decidable whole-DAG check over all region chains. -/
def checkExactCover (G : LodDAG) (tau : Nat) : List (List Nat) → Bool
  | [] => true
  | L :: rest => G.checkChain tau L && checkExactCover G tau rest

/-- Hand-built 3-level example DAG: clusters 0-3 finest (err 0), clusters 4-5
mid (err 2, 3), cluster 6 root (err 8). Groups {0,1} -> 4, {2,3} -> 5,
{4,5} -> 6. -/
def exampleDAG : LodDAG :=
  { err := fun | 0 | 1 | 2 | 3 => 0 | 4 => 2 | 5 => 3 | 6 => 8 | _ => 0
    parent := fun | 0 | 1 => some 4 | 2 | 3 => some 5 | 4 | 5 => some 6 | _ => none
    groupOf := fun | 0 | 1 => 0 | 2 | 3 => 1 | 4 | 5 => 2 | _ => 3 }

def exampleTau : Nat := 8

def exampleChains : List (List Nat) := [[0, 4, 6], [1, 4, 6], [2, 5, 6], [3, 5, 6]]

/-- Non-monotone mutation: cluster 4's error raised 2 -> 9, above its parent's.
Region chains through cluster 4 are then drawn twice. -/
def mutatedDAG : LodDAG :=
  { exampleDAG with err := fun | 4 => 9 | c => exampleDAG.err c }

/-- The checker accepts the example DAG (at both the root-selecting and the
mid-level-selecting thresholds). -/
theorem example_chains_ok :
    checkExactCover exampleDAG exampleTau exampleChains = true := by decide

theorem example_mid_ok : checkExactCover exampleDAG 4 exampleChains = true := by decide

/-- The checker rejects the non-monotone mutation. -/
theorem mutated_chains_bad :
    checkExactCover mutatedDAG exampleTau exampleChains = false := by decide

/-- The general theorem applies to every region chain of the example DAG. -/
theorem example_exact (L : List Nat) (hL : L ∈ exampleChains) :
    ∃ c, c ∈ L ∧ exampleDAG.selected exampleTau c ∧
      ∀ y, y ∈ L → exampleDAG.selected exampleTau y → y = c := by
  have hL' : L = [0, 4, 6] ∨ L = [1, 4, 6] ∨ L = [2, 5, 6] ∨ L = [3, 5, 6] := by
    simp only [exampleChains, List.mem_cons] at hL
    cases hL with
    | inl h => exact Or.inl h
    | inr h =>
      cases h with
      | inl h => exact Or.inr (Or.inl h)
      | inr h =>
        cases h with
        | inl h => exact Or.inr (Or.inr (Or.inl h))
        | inr h =>
          cases h with
          | inl h => exact Or.inr (Or.inr (Or.inr h))
          | inr h => cases h
  cases hL' with
  | inl h =>
    subst h
    exact LodDAG.exact_cover _ _ _ ((LodDAG.isChainB_spec _ _).mp (by decide))
      ((LodDAG.monoOnB_spec _ _).mp (by decide))
      ⟨6, by decide, by decide⟩
  | inr h =>
    cases h with
    | inl h =>
      subst h
      exact LodDAG.exact_cover _ _ _ ((LodDAG.isChainB_spec _ _).mp (by decide))
        ((LodDAG.monoOnB_spec _ _).mp (by decide))
        ⟨6, by decide, by decide⟩
    | inr h =>
      cases h with
      | inl h =>
        subst h
        exact LodDAG.exact_cover _ _ _ ((LodDAG.isChainB_spec _ _).mp (by decide))
          ((LodDAG.monoOnB_spec _ _).mp (by decide))
          ⟨6, by decide, by decide⟩
      | inr h =>
        subst h
        exact LodDAG.exact_cover _ _ _ ((LodDAG.isChainB_spec _ _).mp (by decide))
          ((LodDAG.monoOnB_spec _ _).mp (by decide))
          ⟨6, by decide, by decide⟩

/-- Minimized non-monotone DAG: errors rise then fall along the chain. -/
def badDAG : LodDAG :=
  { err := fun | 0 => 0 | 1 => 9 | 2 => 8 | _ => 0
    parent := fun | 0 => some 1 | 1 => some 2 | _ => none
    groupOf := fun _ => 0 }

/-- The chain is well-formed, so the double-draw is purely a monotonicity failure. -/
theorem badDAG_chain : badDAG.IsChain [0, 1, 2] :=
  (badDAG.isChainB_spec [0, 1, 2]).mp (by decide)

/-- Minimized counterexample: the region is drawn twice (overlap). -/
theorem badDAG_overlap : badDAG.countSelected 8 [0, 1, 2] = 2 := by decide

/-- ...because errors are not monotone up the DAG. -/
theorem badDAG_not_mono : ¬ badDAG.MonoOn [0, 1, 2] := by
  intro h
  have hb : badDAG.monoOnB [0, 1, 2] = true := (badDAG.monoOnB_spec [0, 1, 2]).mpr h
  have hdec : badDAG.monoOnB [0, 1, 2] = false := by decide
  rw [hdec] at hb
  cases hb

end PathTracer.Formal.LodCut
