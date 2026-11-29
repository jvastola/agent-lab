# Next-event estimation (NEE) — design

## Estimator

At every diffuse vertex `x` with normal `n`, throughput `T`:

1. Sample a point `l` uniformly on the disk light (center `lc`, unit normal
   `ln`, radius `R`): `u1,u2 ~ U[0,1]`, `ρ = R√u1`, `θ = 2πu2`,
   `l = lc + ρ(cosθ·bu + sinθ·bv)` with `{bu,bv}` an orthonormal basis of the
   light plane (same axis-trick construction as the BSDF basis).
2. `w = (l−x)/d`, `d = |l−x|`, `cs = n·w`, `cl = ln·(−w)`. If `cs ≤ 0` or
   `cl ≤ 0`, contribute 0.
3. Shadow ray `x + n·offset → w`: occluded iff any hit `t ∈ (0, d − offset)`.
4. Else add `T · emit · cs·cl·R²/d²`. The uniform-point pdf is `1/πR²`, but
   throughput carries albedo, not albedo/π (the cosine-weighted BSDF pdf
   absorbs the diffuse BRDF's `1/π`), so the surviving weight is
   `cs·cl·R²/d² = cs·cl·pir2/(π·d²)`. The first implementation used `πR²`
   (π× too bright: converged mean 219 vs 142) — caught by the
   verified-renderer cross-check (SPEC H8); all three backends divide by π.

Assumptions: exactly ≥0 emitters; the light index is precomputed (`findLight` /
`g_light`: first primitive with nonzero emit; `count`/−1 if none → NEE skipped).
Light normal must be unit (true for the disk; asserted by construction, not checked).

## Keeping it unbiased (no MIS, phase one)

Without a guard, direct lighting is counted twice (NEE shadow ray + BSDF ray
hitting the light). Rule, threaded as a `spec` flag through the path:

- Camera ray starts `spec = true`.
- Mirror vertex: NEE never fires; BSDF light-hits **always** add emit
  (specular paths are unsampleable by NEE); outgoing ray has `spec = true`.
- Diffuse vertex: NEE always fires (unless standing on an emitter); BSDF
  light-hits add emit **iff `spec` is true** (covers only the directly-viewed
  light, which has no NEE vertex); outgoing ray has `spec = false`.

Why nothing is lost: path `A→B→light` (diffuse–diffuse–light) suppressed at
`A`'s BSDF hit is recovered exactly by NEE at `B`, multiplied by the `A→B`
throughput. Paths through a mirror keep emit via the mirror rule. This is the
standard explicit-direct + indirect-only-BSDF split.

## RNG lockstep (all backends bit-compatible)

Per diffuse bounce, hashes are consumed in fixed order (was: `r1,r2` for the
BSDF direction; now plus `b1,b2` for the light UV):

`r1=pcg(rng)`, `r2=pcg(r1)` → BSDF basis; `b1=pcg(r2)`, `b2=pcg(b1)` → light
`(u1=toUnit(b1), u2=toUnit(b2))`; recurse with `rng=b2`. Mirror consumes none
(unchanged). Skipped NEE (on-emitter vertex, no light) still consumes `b1,b2`
so streams never desync between backends.

## Per-backend checklist

- Lean `Fast.radiance`: new params `(light : Nat) (pir2 : Float) (spec : Bool)`;
  `renderBand` precomputes `findLight` + `pir2 = πR²` once. Unboxed floats/bool,
  no allocation added.
- C `c_pixel`: `g_light`/`g_pir2` globals set in `load_scene`; `int spec` local.
- Metal `trace`: `Uni.pad` renamed → `light` (no layout change); `Uni.p0`
  carries `pir2` (set in shared `load_cam`). Host render literals set the 8th
  uint to `g_light`. Kernel mirrors the C logic. Verified on the M1 GPU: the kernel compiles at runtime and passes `check` (H4).

## Acceptance

- `lake build` green; `bench … 320 180 1 S c/lean` screenshots render.
- **`pathtracer check` passes**: every pair of backends agrees on 16x16
  tile means within 1.5 levels at 256 spp, on two cameras (SPEC H4/H9).
  Correction (2026-11-29): the ~14% ">5 LSB" Lean-vs-C disagreement was
  attributed to float32/64 flips, but most of it was a bug. C and Metal never
  reset `spec` after a mirror bounce, so diffuse -> mirror -> light was counted
  zero times. After the fix, Lean-vs-C MSE is 0.12 and the worst tile is 0.08
  levels. Relaxing the criterion to "means within ~2%" is what let the bug
  through. Tile means are the right granularity: they average away noise but
  keep bias.
- The counting rule is now proven: `PathTracer/Transport.lean`
  (`exactly_once`, with the bug as the checked counterexample `buggy_drops_light`).
- H8: `MSE(4spp-NEE, 64spp-ref) < MSE(4spp-old, 64spp-ref)` with clear margin;
  `MSE(64spp-new, 64spp-old) ≈ 0` (no energy lost — mirror reflection intact).

## Cost model

One extra full scene scan (shadow ray) per diffuse bounce ≈ up to 2x isect work
per bounce in the worst case; pays for itself in variance (direct light found
with probability ~1 instead of ~solid-angle fraction).
Measured C throughput with NEE ~4.6 Msamples/s cold (throttled Air: 1.8 hot);
pre/post-NEE same-window A/B still open. Phase two (optional):
MIS between BSDF and NEE, Russian roulette (SPEC §06).
