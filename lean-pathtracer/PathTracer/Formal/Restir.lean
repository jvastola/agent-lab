import PathTracer.Formal.NumAbs
/-!
# ReSTIR balance-heuristic weights sum to 1 (H58 companion)

Over the shared `NumAbs` abstraction: given per-candidate weights `w`
(e.g. target-pdf values), the normalized 1/M-style combination weights
`w_i / S` with `S = sum w` add up to 1 whenever the total is nonzero.
`wsum_div` (sum of quotients is the quotient of the sum, via `div_add`) plus
`div_self` give `mis_sum_one`. Custom recursions avoid any List-API risk.
-/


namespace PathTracer.Formal.Restir

open NumAbs

/-- Sum of weights. -/
def wsum (G : NumAbs) : List G.T → G.T
  | [] => G.zero
  | x :: xs => G.add x (wsum G xs)

/-- Normalize every weight by the total `s`. -/
def wdiv (G : NumAbs) : List G.T → G.T → List G.T
  | [], _ => []
  | x :: xs, s => G.div x s :: wdiv G xs s

/-- Sum of quotients is the quotient of the sum. -/
theorem wsum_div (G : NumAbs) (w : List G.T) (s : G.T) :
    wsum G (wdiv G w s) = G.div (wsum G w) s := by
  induction w with
  | nil => simp [wsum, wdiv, G.div_zero]
  | cons x xs ih =>
    simp only [wsum, wdiv]
    rw [ih, G.div_add]

/-- Balance-heuristic / 1/M weights sum to 1. -/
theorem mis_sum_one (G : NumAbs) (w : List G.T) (s : G.T)
    (hsum : wsum G w = s) (hne : ¬ s = G.zero) :
    wsum G (wdiv G w s) = G.one := by
  rw [wsum_div, hsum, G.div_self s hne]

end PathTracer.Formal.Restir
