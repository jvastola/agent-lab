/-!
# Verified optimizations

The renderer is written against simple, obviously-correct *specifications*.
Here we give fast implementations and **prove** they agree with the specs.
`@[csimp]` then tells the compiler to substitute the fast version everywhere
the spec is used, so the proof is what licenses the optimization.
-/

namespace PathTracer

universe u

/-- Spec: fold `op` over `0, 1, …, n-1`. Clear, but allocates a list. -/
def accumSpec {β : Type u} (op : β → Nat → β) (init : β) (n : Nat) : β :=
  (List.range n).foldl op init

/-- Optimized: tail-recursive counter loop, compiles to a C `while`, no allocation. -/
def accumLoop {β : Type u} (op : β → Nat → β) (init : β) (n : Nat) : β :=
  go 0 init
where
  go (i : Nat) (acc : β) : β :=
    if i < n then go (i + 1) (op acc i) else acc
  termination_by n - i

theorem accumLoop.go_eq {β : Type u} (op : β → Nat → β) (n : Nat) :
    ∀ (k i : Nat) (acc : β), n - i = k →
      accumLoop.go op n i acc = (List.range' i k).foldl op acc := by
  intro k
  induction k with
  | zero =>
    intro i acc hk
    rw [accumLoop.go]
    simp [show ¬ i < n by omega]
  | succ k ih =>
    intro i acc hk
    rw [accumLoop.go]
    simp only [show i < n by omega, ↓reduceIte]
    rw [ih (i + 1) (op acc i) (by omega)]
    simp [List.range'_succ]

/-- The optimization is semantics-preserving, for *any* `op` (including Float math). -/
@[csimp] theorem accumSpec_eq_accumLoop : @accumSpec = @accumLoop := by
  funext β op init n
  simp [accumSpec, accumLoop, accumLoop.go_eq op n n 0 init (by omega),
    List.range_eq_range']

end PathTracer
