/-! H49: ratio-estimator algebra (the C kernel holds the floating-point form).

The C estimator at each diffuse vertex is
  direct = Σ_l analytic_l * (S_l / U_l),
with S_l (shadowed) and U_l (unshadowed) from the same uniform disk samples.
These lemmas pin down the exact-arithmetic behavior of the ratio piece:
it is 1 when nothing is occluded (fully visible regions are deterministic),
0 when the light contributes nothing, and nonnegative for nonnegative inputs.
-/

namespace PathTracer.Analytic

/-- Stochastic shadow ratio: shadowed/unshadowed from the same samples. -/
def shadowRatio (shadowed unshadowed : Rat) : Rat :=
  if unshadowed = 0 then 0 else shadowed / unshadowed

/-- Fully visible: the ratio is exactly 1, so direct = analytic. -/
theorem shadowRatio_self (u : Rat) (h : u ≠ 0) : shadowRatio u u = 1 := by
  unfold shadowRatio
  simp only [h, ↓reduceIte, Rat.div_def]
  exact Rat.mul_inv_cancel u h

/-- No unshadowed light arrives: the ratio is 0. -/
theorem shadowRatio_zero_num (u : Rat) : shadowRatio 0 u = 0 := by
  unfold shadowRatio
  by_cases h : u = 0
  · simp [h]
  · simp only [h, ↓reduceIte, Rat.div_def]
    exact Rat.zero_mul _

/-- Nonnegative in, nonnegative out. -/
theorem shadowRatio_nonneg {s u : Rat} (hs : 0 ≤ s) (hu : 0 ≤ u) :
    0 ≤ shadowRatio s u := by
  unfold shadowRatio
  by_cases h : u = 0
  · simp [h]
  · simp [h, Rat.div_def]
    apply Rat.mul_nonneg hs
    rw [Rat.inv_def]
    have hnum : 0 ≤ u.num := Rat.num_nonneg.mpr hu
    exact Rat.divInt_nonneg (Int.natCast_nonneg _) hnum

end PathTracer.Analytic
