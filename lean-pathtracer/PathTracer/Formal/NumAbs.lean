namespace PathTracer.Formal.NumAbs

def vdot {T : Type} (add mul : T → T → T) (u v : T × T × T) : T :=
  add (add (mul u.1 v.1) (mul u.2.1 v.2.1)) (mul u.2.2 v.2.2)

def vsub {T : Type} (add : T → T → T) (neg : T → T) (p c : T × T × T) : T × T × T :=
  (add p.1 (neg c.1), (add p.2.1 (neg c.2.1), add p.2.2 (neg c.2.2)))

structure NumAbs where
  T : Type
  zero : T
  one : T
  add : T → T → T
  mul : T → T → T
  neg : T → T
  div : T → T → T
  le : T → T → Prop
  le_refl : ∀ a, le a a
  le_trans : ∀ a b c, le a b → le b c → le a c
  le_antisymm : ∀ a b, le a b → le b a → a = b
  add_comm : ∀ a b, add a b = add b a
  add_assoc : ∀ a b c, add (add a b) c = add a (add b c)
  add_zero : ∀ a, add a zero = a
  zero_add : ∀ a, add zero a = a
  add_neg_cancel : ∀ a, add a (neg a) = zero
  neg_add_cancel : ∀ a, add (neg a) a = zero
  one_mul : ∀ a, mul one a = a
  add_le_add_right : ∀ a b c, le a b → le (add a c) (add b c)
  add_le_add_left : ∀ a b c, le a b → le (add c a) (add c b)
  div_add : ∀ a b c, div (add a b) c = add (div a c) (div b c)
  div_zero : ∀ c, div zero c = zero
  div_self : ∀ a, ¬ a = zero → div a a = one
  dotsub : ∀ (n p c : T × T × T),
    vdot add mul n (vsub add neg p c) = add (vdot add mul n p) (neg (vdot add mul n c))
  cs : ∀ (u v : T × T × T),
    le (mul (vdot add mul u v) (vdot add mul u v))
       (mul (vdot add mul u u) (vdot add mul v v))
  sq_le : ∀ (a b : T), le zero b → le (mul a a) (mul b b) → le (neg b) a

end PathTracer.Formal.NumAbs
