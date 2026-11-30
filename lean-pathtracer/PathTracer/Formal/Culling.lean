import PathTracer.Formal.NumAbs
/-!
# Conservative culling over `NumAbs` (H58 companion)

If a bounding sphere is entirely on the outer side of a plane, every point
inside the sphere is too. The proof is order-theoretic over the shared
`NumAbs` abstraction (holds in Q/R):

* plane side `side n d p = dot n p + d`;
* sphere-outside hypothesis `r <= side c`;
* point-inside hypothesis `dot q q <= r * r` with `q = p - c`;
* unit normal `dot n n = 1` and `0 <= r`.

Via squared Cauchy-Schwarz (`cs`) the cross term is bounded without square
roots (`sq_le`), then the plane-side decomposition (`dotsub` + an explicit
assoc/comm/cancel calc) plus `add_le_add` gives `0 <= side p`.
-/


namespace PathTracer.Formal.Culling

open NumAbs

/-- Plane side: signed distance `dot n p + d` (outer side is `0 <= side`). -/
def side (G : NumAbs) (n : G.T × G.T × G.T) (d : G.T) (p : G.T × G.T × G.T) : G.T :=
  G.add (vdot G.add G.mul n p) d

/-- Abelian-group rearrangement used for the plane-side decomposition.
Stated as its own theorem so the 12-step assoc/comm/cancel calc is checked
once; `side_eq` then follows with one rewrite (`dotsub`). -/
theorem add_rearr (G : NumAbs) (dp dc d : G.T) :
    G.add dp d = G.add (G.add dc d) (G.add dp (G.neg dc)) := by
  calc G.add dp d
      = G.add dp (G.add d G.zero) := by conv => lhs; rw [← G.add_zero d]
    _ = G.add dp (G.add d (G.add dc (G.neg dc))) := by conv => lhs; rw [← G.add_neg_cancel dc]
    _ = G.add dp (G.add (G.add d dc) (G.neg dc)) := by rw [← G.add_assoc d dc (G.neg dc)]
    _ = G.add dp (G.add (G.add dc d) (G.neg dc)) := by rw [G.add_comm d dc]
    _ = G.add dp (G.add dc (G.add d (G.neg dc))) := by rw [G.add_assoc dc d (G.neg dc)]
    _ = G.add (G.add dp dc) (G.add d (G.neg dc)) := by rw [← G.add_assoc dp dc (G.add d (G.neg dc))]
    _ = G.add (G.add dc dp) (G.add d (G.neg dc)) := by rw [G.add_comm dp dc]
    _ = G.add dc (G.add dp (G.add d (G.neg dc))) := by rw [G.add_assoc dc dp (G.add d (G.neg dc))]
    _ = G.add dc (G.add (G.add dp d) (G.neg dc)) := by rw [← G.add_assoc dp d (G.neg dc)]
    _ = G.add dc (G.add (G.add d dp) (G.neg dc)) := by rw [G.add_comm dp d]
    _ = G.add dc (G.add d (G.add dp (G.neg dc))) := by rw [G.add_assoc d dp (G.neg dc)]
    _ = G.add (G.add dc d) (G.add dp (G.neg dc)) := by rw [← G.add_assoc dc d (G.add dp (G.neg dc))]

/-- Plane-side decomposition: `side p = side c + dot n (p - c)`. -/
theorem side_eq (G : NumAbs) (n c p : G.T × G.T × G.T) (d : G.T) :
    side G n d p = G.add (side G n d c) (vdot G.add G.mul n (vsub G.add G.neg p c)) := by
  unfold side
  rw [G.dotsub n p c]
  exact add_rearr G (vdot G.add G.mul n p) (vdot G.add G.mul n c) d

/-- Conservative culling: sphere outside implies every inside point outside. -/
theorem cull (G : NumAbs) (n c p : G.T × G.T × G.T) (d r : G.T)
    (hunit : vdot G.add G.mul n n = G.one)
    (hr : G.le G.zero r)
    (hcenter : G.le r (side G n d c))
    (hinside : G.le
      (vdot G.add G.mul (vsub G.add G.neg p c) (vsub G.add G.neg p c)) (G.mul r r)) :
    G.le G.zero (side G n d p) := by
  let q := vsub G.add G.neg p c
  have hcs := G.cs n q
  have hunit_rw :
      G.mul (vdot G.add G.mul n n) (vdot G.add G.mul q q) =
        vdot G.add G.mul q q := by
    rw [hunit, G.one_mul]
  have hcs2 :
      G.le (G.mul (vdot G.add G.mul n q) (vdot G.add G.mul n q))
        (vdot G.add G.mul q q) := by
    have h := hcs
    rw [hunit_rw] at h
    exact h
  have hsq : G.le (G.mul (vdot G.add G.mul n q) (vdot G.add G.mul n q))
      (G.mul r r) :=
    G.le_trans _ _ _ hcs2 hinside
  have hdot : G.le (G.neg r) (vdot G.add G.mul n q) := G.sq_le _ _ hr hsq
  have hside :
      side G n d p = G.add (side G n d c) (vdot G.add G.mul n q) :=
    side_eq G n c p d
  have h1 : G.le (G.add r (G.neg r)) (G.add (side G n d c) (G.neg r)) :=
    G.add_le_add_right r (side G n d c) (G.neg r) hcenter
  have h2 : G.le (G.add (side G n d c) (G.neg r))
      (G.add (side G n d c) (vdot G.add G.mul n q)) :=
    G.add_le_add_left (G.neg r) (vdot G.add G.mul n q) (side G n d c) hdot
  have h3 : G.le (G.add r (G.neg r))
      (G.add (side G n d c) (vdot G.add G.mul n q)) :=
    G.le_trans _ _ _ h1 h2
  have hzero : G.add r (G.neg r) = G.zero := G.add_neg_cancel r
  rw [hzero, ← hside] at h3
  exact h3

end PathTracer.Formal.Culling
