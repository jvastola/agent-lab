/-!
# Light-counting contract for next-event estimation (NEE)

With NEE, light reaching a path can be counted two ways:
* **NEE**: at a vertex we connect a shadow ray straight to the light, or
* **BSDF hit**: the next bounce happens to land on the light.

The estimator is unbiased only if every vertex's direct connection to the light is
counted **exactly once**. NEE can only sample through diffuse vertices (a perfect
mirror has a delta BSDF, so a random light point is never along the reflection).
So the BSDF hit must count precisely when the previous vertex could *not* do NEE.

The kernels carry this as the `spec` flag: "count emission on the next hit". This
file states that transition function and proves the exactly-once law. `Fast.lean`
calls `countNextHit` directly, so the proven function is the one that runs. The C and
Metal kernels mirror it by hand and are checked by `pathtracer check` (SPEC §18, H9).
-/

namespace PathTracer.Transport

/-- The kind of vertex a ray leaves from. -/
inductive Vertex | camera | diffuse | mirror
deriving DecidableEq, Repr

/-- Does NEE sample the light from this vertex? `nee` is the renderer mode: with NEE
disabled (`--no-nee`, or a scene without a light) nothing is sampled explicitly. -/
def neeAt (nee : Bool) : Vertex → Bool
  | .diffuse => nee
  | _ => false

/-- Should emission on the *next* BSDF hit be counted? (the kernels' `spec` flag) -/
def countNextHit (nee : Bool) : Vertex → Bool
  | .diffuse => !nee
  | .camera | .mirror => true

/-- Exactly-once: in either mode, from every vertex, the light connection is counted by
exactly one estimator. Checked by `decide` over all modes and vertex kinds. -/
theorem exactly_once (nee : Bool) (v : Vertex) :
    (countNextHit nee v).toNat + (neeAt nee v).toNat = 1 := by
  cases nee <;> cases v <;> decide

/-! ## Minimized counterexample: the bug found in the C and Metal kernels (2026-11-29)

Those kernels left `spec` unchanged at a mirror, so after a diffuse bounce it stayed
false. Here the flag also depends on the previous value. -/

def buggyCountNextHit (prev : Bool) : Vertex → Bool
  | .diffuse => false
  | .camera => true
  | .mirror => prev   -- bug: should be `true`

/-- The smallest violating path, camera → diffuse → mirror → light: the light seen in
the mirror from a diffuse surface is counted **zero** times, which biases the image (the
mirror ball's caustic disappears). -/
theorem buggy_drops_light :
    (buggyCountNextHit (countNextHit true .diffuse) .mirror).toNat + (neeAt true .mirror).toNat = 0 := by
  decide

end PathTracer.Transport
