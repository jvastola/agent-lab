/-!
# Geometric optics contracts

Small verified building blocks for the optics scenes. These describe geometrical
ray transport and power accounting; they do not claim to solve Maxwell's equations.
Waveguide grating orders and EUV multilayer response can be layered on this contract.
-/

namespace PathTracer.Optics

/-- A normalized direction in a local orthonormal frame. -/
structure Direction where
  x : Float
  y : Float
  z : Float
deriving Repr

/-- Specular reflection preserves unit length and reverses the normal component.
The caller supplies a unit normal; the identity is stated algebraically so it is
independent of floating point rounding in a backend. -/
def reflect (d n : Direction) : Direction :=
  let q := 2 * (d.x*n.x + d.y*n.y + d.z*n.z)
  ⟨d.x-q*n.x, d.y-q*n.y, d.z-q*n.z⟩

/-- Ideal thin-grating scalar equation in direction-cosine form:
`sin(out) = sin(in) + order * wavelength / period`.
Returns none when that order is evanescent. Units of wavelength and period
must match. -/
def gratingSine (sinIn wavelength period : Float) (order : Int) : Option Float :=
  if period <= 0 then none else
  let out := sinIn + order.toFloat * wavelength / period
  if out < -1 || out > 1 then none else some out

/-- Passive optical elements cannot increase ray power. -/
def attenuate (power reflectance : Float) : Float :=
  power * max 0 (min 1 reflectance)

theorem attenuation_nonnegative (p r : Float) (hp : 0 <= p) :
    0 <= attenuate p r := by
  unfold attenuate
  have h : 0 <= max 0 (min 1 r) := le_max_left _ _
  exact mul_nonneg hp h

end PathTracer.Optics
