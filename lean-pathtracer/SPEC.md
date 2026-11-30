# lean-pathtracer: specification, hypotheses, proofs, complexity, verification

Method: reconstruct the problem from observable semantics, derive the smallest
structure satisfying the contract, treat the implementation as a hypothesis.
(Terminology below follows that program: contract, observational equivalence,
refinement, proof obligations, machine model, gaps.)

## 0. Definitions and assumptions

- **Scene** `S`: flat `FloatArray`, `|S| = count * stride`, `stride = 20`.
  Primitive fields: `[kind, mat, radius, planeD, cx,cy,cz,_, nx,ny,nz,_, r,g,b,_, er,eg,eb,_]`,
  `kind ∈ {0 sphere, 1 plane, 2 disk}`, `mat ∈ {0 diffuse, 1 mirror}`.
- **Camera buffer** `C`: 16 floats `[pos, fwd, right, up, tanHalf, aspect, 0, 0]`.
- **RNG**: PCG hash `pcg : UInt32 → UInt32`, `toUnit : UInt32 → Float` with
  `toUnit x = x * 2⁻³²`. Bit-identical on CPU and GPU by construction (uint32 wraparound).
- **Contract (observable semantics).** For inputs `(S, C, W, H, seed, spp, depth)`,
  the backend must produce the image `I : [0,1]³^(W·H)` equal to the Monte Carlo
  estimate of the depth-capped rendering equation under the project's fixed
  sampling scheme (cosine-weighted hemisphere, one explicit RNG stream per
  `(pixel, sample)`). Two backends are **observationally equivalent** iff they
  produce byte-identical RGBA given the same `(S, C, W, H, seed, spp)` — a
  stronger, checkable proxy for distributional equality.
- **Assumptions (explicit).** (A1) `Float` is opaque IEEE-754 double; no real-number
  reasoning about arithmetic. (A2) FFI (`native.m`, Metal) is trusted, not verified.
  (A3) `spp ≥ 1`, image dims nonzero in practice (no proof objects for this yet).
  (A4) Depth cap `maxDepth = 5` stands in for unbiased infinite-bounce transport.

## 01. State minimization (quotient by observational equivalence)

- States quotiented: per-pixel sample loop state `(j)` ≡ triple `(k, x, y)` with
  `j = ((y−y0)·W + x)·spp + k`; band-local float index `i = 3·p` carried instead
  of recomputed (`renderBand`, `Fast.lean`). **Behavior preserved by construction:**
  the map `(j) ↔ (k,x,y,ywx,i)` is a bijection over the iteration space and the
  RNG stream is a pure function of `(ywx, k)`, so the sequence of `(rng, pixel)`
  pairs is unchanged. **Proof obligation discharged empirically:** old vs new loop
  screenshots are byte-identical (`cmp shot_lean.ppm`, §18 H2).
- Sample accumulation `accumSpec` (List.range + foldl, allocates) quotiented to
  `accumLoop` (tail-recursive counter, C `while`) by the proven rewrite
  `accumSpec_eq_accumLoop` (`Verified.lean`, `@[csimp]`). Behavior preserved **by
  proof** for any `op`, including Float ops.

## 02. Expressiveness limits (what cannot be said here)

- Unrepresentable: unbiasedness / convergence of the estimator (needs measure
  theory, real analysis — no Mathlib by design). Correctness of tone mapping
  against a perceptual standard. Termination of the *uncapped* rendering equation.
- Consequence: the contract is fixed to the **depth-capped, scheme-fixed**
  estimator. Claims of physical correctness beyond scheme-equivalence are
  out of scope — a deliberate abstraction limit, not an implementation bug.

## 03. Representations

- **Operational:** `radiance` — structural recursion on `depth`, threading
  `(img, rng, origin, dir, throughput, radiance)`; compiles to C loops over doubles.
- **Denotational:** depth-capped rendering equation; `pixel` denotes its unbiased
  estimator under cosine-weighted sampling (paper claim; **not** formalized — gap §21).
- **Algebraic:** per-pixel accumulation is a commutative monoid *up to Float
  rounding* (§05); frame accumulation across viewer frames is additive.
- **Transition system:** each bounce is a Markov step `(o,d,T,L) → (o′,d′,T′,L′)`
  with absorbing states (miss, depth 0, `T = 0`).

## 04. Information bounds (minimum state between execution points)

- Per live path between bounces: origin (3) + dir (3) + throughput (3) +
  radiance (3) + rng (1 word) = 13 scalars. Implementation threads exactly these
  (plus `img`, `i`, `depth`) — no `V3` structs, no pairs allocated in the hot path
  (`closest` returns a scalar index; caller recomputes `t`).
- Redundancy eliminated: camera basis (12 floats) hoisted per band; `seed32`,
  `wf`, `hf` hoisted per band; per-sample state is RNG-derived only.
- Measured redundancy removed: per-sample `Nat` div/mod (`j/spp`, `p%w`, `p/w`,
  `j%spp`) → incremental counters; `3·p` → carried `i`.

## 05. Algebra (laws eliminate computation)

- Pixel samples commute (independent RNG streams) ⇒ embarrassingly parallel over
  pixels/bands: `tasks.map Task.get` is valid *because* bands write disjoint
  `FloatArray` ranges. Law used: disjoint-write commutativity.
- BRDF/pdf cancellation: cosine-weighted sampling makes the `π`-cancellation
  implicit (no explicit divide) — a law applied once at design time, zero runtime cost.
- Caveat (gap): Float addition is not associative; band summation order is fixed
  by `foldl (· ++ ·)` concatenation, so determinism holds but "commutativity" is
  order-relative. Cross-run determinism: yes; algebraic commutativity: no.

## 06. Fixed points

- The infinite-bounce equation's solution is a least fixed point over path space;
  implementation computes the **depth-capped iterate** (ordering: `depth`, finite
  chain of length 5). Continuity/widening unrealized: Russian roulette (unbiased
  stochastic widening) is the textbook next step — **not implemented** (gap).
- Ranking functions discharged in Lean: `radiance` structural on `depth`;
  `renderBand.loop` with `termination_by n − j`; `closest.go` with
  `termination_by s.count − k`; `toneMap`/`zeroFill` similarly. Total: no `partial`.

## 07. Rewriting (optimizations as rules)

| Rule | Status | Termination / confluence |
|---|---|---|
| `accumSpec → accumLoop` (`@[csimp]`) | proven, in compiler | single rule; terminates (counter); N/A confluence |
| div/mod+hoisting in `renderBand` | manual, behavior proved by `cmp` test | loop counter strictly increases, bounded by `n` |
| float-literal hoisting (`inv2pow32`, …) | manual | top-level constants; trivially normal |
| `finish` read-before-write (unique ownership) | manual | — |

Normal form (target): hot path = straight-line Float ops + tail calls + in-place
`set!`, no allocation, no GMP. Not yet fully reached (§16).

## 08. Canonical forms

- **Canonical representative:** the `(seed, pixel, sample) → RNG stream` mapping
  (PCG, uint32 wraparound) is shared bit-identically by Lean, C, Metal. It is the
  canonical form that makes cross-backend byte-equality checkable at all.
- Obstruction: tone mapping differs in precision (double Lean vs float C/GPU,
  `sqrt` rounding), so canonical equality holds pre-tone-map; post-tone-map
  agreement is within ±1 LSB (empirical claim, needs the GPU re-run — gap §18 H4).

## 09. CEGAR (abstraction → refine minimally)

- Coarsest abstraction that still renders: depth-1, diffuse-only, no shadows.
  Spurious behavior vs concrete: light leaks through the mirror ball, missing
  interreflection. Refinement steps actually taken: depth-5, mirror branch,
  cosine-weighted bounce — each the minimal addition removing one spurious class.
- Open loop: no automated counterexample pipeline; refinement is manual.
- **Worked loop (2026-11-29).** Abstraction: the light-counting flag as a 3-state
  transition system (`Transport.lean`). Concrete counterexample: C and Metal kept
  the flag false after diffuse→mirror (spurious in the model, real in the images:
  caustic light counted 0 times). Minimal refinement: one assignment per kernel.
  The counterexample is now a checked theorem (`buggy_drops_light`).

## 10. Weakest assumptions

- Minimal violation breaking the guarantee: sharing the accumulator `FloatArray`
  (refcount > 1) turns every `set!` into a full copy — observed as `memmove`
  dominance. Weakest assumption restoring the guarantee: **unique ownership at
  every `set!` site** (band handoff with refcount 1; `finish` reads-before-writes).
  Fragile point: Lean gives no static uniqueness type — the assumption is
  maintained by code shape + profiling, not checked (§21).

## 11. Hyperproperties (self-composition)

- **Determinism** (2-run self-composition): same `(S,C,W,H,seed,spp)` ⇒
  byte-identical output. Holds for Lean/C (pure functions of inputs; tasks join
  deterministically via ordered `foldl`). Test: H2.
- **Noninterference across bands:** band `b`'s output depends only on rows
  `[b·H/nb, (b+1)·H/nb)` — holds by disjoint indexing (no shared mutable state
  between tasks). Violation shape would be nondeterministicimages across runs.
- **Leakage:** `poll` input snapshot is fixed-size; no secret state. Trivial.
- **Cross-backend agreement** (3-way self-composition across implementations):
  executable as `pathtracer check`. Per-pixel equality is the wrong
  hyperproperty: float32/64 paths diverge at silhouettes. Tile-mean equality is
  the weakest property that still separates bias from noise (H9: 80x margin).

## 12. Termination (ranking functions; divergence characterized)

- Proven: all Lean loops carry measures (`n−j`, `s.count−k`, `n−p`, depth).
- Divergence can only enter via FFI (viewer `repeat` loop is intentionally
  non-terminating; Metal/C are opaque). Characterization: Lean side always
  terminates per frame; non-termination = driver loop or GPU hang, outside the
  verified fragment.

## 13. Compilation (contextual-equivalence obligations per lowering)

- Lowerings: Lean → C (compiler) → machine code; `native.m` via Apple clang;
  `kernel.metal` via Metal JIT at startup.
- Obligations: `@[csimp]` rewrite must preserve contextual equivalence —
  discharged by `accumSpec_eq_accumLoop` proof. Manual loop restructuring has **no**
  compiler-checked obligation; discharged by byte-identity test (H2) — weaker,
  documented. `Scene.get`'s proof (`idx_lt`) is the one place the compiler checks
  away bounds tests: lowering obligation = proof erasure soundness (trusted).

## 14. Incrementality (deltas in → deltas out)

- Viewer exploits the one case where maintenance beats recompute: static camera
  ⇒ new frame's estimate = old accumulator + `spp` samples (`accum` counter,
  `total = (accum+1)·spp` renormalization in `toneMap`). Camera move ⇒ full
  reset (deltas don't compose through camera motion — correct minimal policy).
- `spp` change mid-run only changes per-frame rate, not correctness.

## 15. Scheduling (fairness · latency · starvation · throughput)

- 64 bands over Lean's worker pool: throughput-optimal for uniform rows; fairness
  across bands is irrelevant (join barrier per frame). Starvation: none (fixed
  task count, no nesting). Latency: one frame = slowest band; Cornell box is
  roughly uniform cost, so static row-striping suffices — adaptive work-stealing
  or cost-aware tiling would be the refinement if variance (mirror ball region)
  dominates. Current coexistence: throughput ✓, bounded latency ✓ (per-frame
  join), fairness n/a.

## 16. Minimal runtime (lower bounds; machine model: M1, 8-wide, shared memory)

- Work lower bound per frame: `Θ(W·H·spp·depth·P)` intersection tests
  (`P = 9` primitives). At 640×360×1×5×9 ≈ 10M isect/frame; C achieves
  5.7 Msamples/s here ⇒ ~50M isect/s.
- Memory-traffic lower bound: 3 floats read+written per pixel per sample in the
  accumulator (86 KB/band/frame at 64 bands) — `finish`'s in-place `set!` attains
  it *iff* unique (§10). Any sharing multiplies traffic by band size per sample.
- Dispatch lower bound: 64 task spawns/frame (amortized, pool threads, not OS
  threads — fixed earlier). Remaining gap Lean-vs-C (~4x): float64-vs-float32
  arithmetic, GC array headers/refcount ops, `Nat` counters. Next measurement:
  re-profile `memmove` now that div/mod is gone.

## 17. Proof cost (at fixed correctness)

- Cost ledger: `Verified.lean` (~48 lines, one induction) buys the accumulator
  rewrite permanently. `Scene.get` (~10 lines: `idx_lt` + omega) buys
  bounds-check freedom on every scene load in every backend call. `termination_by`
  annotations (~6 one-liners) buy totality. Total proof code < 5% of codebase for:
  termination everywhere, memory safety of scene access, zero-cost accumulator.
- Deliberately unpaid: estimator unbiasedness (needs Mathlib/measure theory,
  cost ≫ value for a demo), FFI contracts, GPU kernel.

## 18. Experiments (falsifiable hypotheses; smallest test per family)

| # | Hypothesis | Test (reproducible) | Result |
|---|---|---|---|
| H1 | Eliminating per-sample `Nat` div/mod speeds Lean ≥1.3x on M1 | `bench 320 180 2 0 lean` before/after | CONFIRMED (~1.6x: 0.5→0.8 Msamples/s) |
| H2 | Loop restructuring preserves behavior exactly | `bench 320 180 1 16 lean` both versions; `cmp shot_lean.ppm` | CONFIRMED (byte-identical) |
| H3 | Lean within 2x of C after uniqueness fixes | `bench 640 360 4 0 lean` vs `… c` | OPEN (now ~4x: 1.5 vs 5.7) |
| H4 | All three backends agree on converged image | `pathtracer check` (256 spp, 2 cameras, 16×16 tile means, tol 1.5) | CONFIRMED on M1 GPU: worst tile 0.08 levels; metal-c MSE 0.00, c-lean 0.12 |
| H5 | `bench` usable without Metal device | `bench 320 180 2 0 lean` headless | CONFIRMED (skips Metal w/ note) |
| H6 | Fewer bands (≃ core count) beat 64 | `bench 640 360 3 0 lean NB`, NB ∈ {4,8,16,32,64,128} | WEAK CONFIRM: 8/16/32/128 ≈ 3.0–3.5, 64 ≈ 2.4–2.7 pre-fix; high thermal variance. Default bands 64 → 16 |
| H7 | `foldl ++` concat costs a frame pass | copySlice into one preallocated buffer; `cmp` screenshots | CONFIRMED identical output; 64-band case 2.4 → 3.4 Msamples/s (same-day, confounded by cooling — treat as small-positive/no-harm) |
| H8 | NEE cuts variance ≥10x at fixed spp, unbiased | `bench 320 180 1 4/64 c`; MSE(4spp, 64spp-ref) old vs new; means vs old-256spp and verified `render` | CONFIRMED: MSE 14540 → 292 (~50x); means 143.2 (new64) vs 142.0 (old256); first cut π× too bright (219), caught by verified-renderer cross-check, fixed in all 3 backends |

| H9 | Tile-mean `check` detects missing transport, not just noise | Mutation: delete the post-mirror `spec = 1` in C, rerun `check` | CONFIRMED: worst tile 6.7 vs 0.08 baseline (~80x separation); exactly the C pairs fail, exit 1 |
| H10 | Lean kernel's counting flag is the proven one | `Fast.radiance` calls `Transport.countNextHit` at all 3 sites; `lake build` | CONFIRMED (static) |

Reference-baseline noise noted: the `original` single-threaded timing varies
run to run on this Air (0.2–0.8 Msamples/s); absolute Msamples/s is the stable
comparator, not the ratio.

## 19. Representation independence (largest verifiable change class)

- Contract-preserving (verified by test/proof): loop counter representation
  (`j` vs `(k,x,y)`), index arithmetic (`3·p` vs carried `i`), accumulator
  representation (List-fold vs tail loop — proven), band count `nb`.
- Contract-breaking: RNG stream order/content, sample-to-pixel assignment,
  tone-map curve, depth cap, primitive layout/stride. These are the abstraction
  boundary: change them and screenshots *must* change.

## 20. Impossibility (limits vs this weak implementation)

- Communication: per-frame join forces `Ω(W·H)` RGBA bytes through one consumer
  (`foldl ++`, SDL upload) — presentation bandwidth caps fps regardless of core
  count. Removing it needs Metal-layer presentation (listed, unbuilt).
- Memory: accumulator traffic (§16) lower-bounds Lean at ≥1 array pass/sample;
  beating C needs float32 + unchecked writes, i.e. leaving the verified fragment.
- Complexity: per-sample cost is linear in primitives; sublinear needs an
  acceleration structure (BVH/k-d) — incompatible with the "minimal" brief.

## 21. Proof-carrying architecture (static vs runtime enforcement)

| Property | Static (checked) | Runtime (trusted/tested) |
|---|---|---|
| Termination | `termination_by` / structural, all Lean fns | viewer loop, GPU (by design opaque) |
| Scene memory safety | `Scene.get` + `idx_lt` proof, `ofRows` size invariant | — |
| Accumulator rewrite | `@[csimp]` theorem | — |
| Uniqueness for `set!` | — (no linear types) | code shape + `memmove` profiling |
| FFI contracts (shapes, sizes) | — | manual (`load_scene`, buffer sizes) |
| NEE exactly-once counting | `Transport.exactly_once` (+ counterexample), used by `Fast` | C/Metal mirror it by hand → `check` |
| Cross-backend equality | — | `pathtracer check` (H4/H9), exit code gates CI |
| Estimator unbiasedness | — | out of scope (§02) |

## 22. Prior work (before claiming novelty)

- Rendering equation: Kajiya 1986; path tracing / Monte Carlo: Veach 1997
  (thesis: robust MC methods, the standard reference for estimator design).
- Productionkerenel shape follows PBRT (Pharr et al.): flat primitive buffers,
  PCG-style hashing, cosine-weighted sampling — nothing novel claimed here.
- Novelty *is* claimed only for the narrow combination: a Mathlib-free Lean 4
  path tracer where the accumulator optimization is a `@[csimp]`-checked proof
  and every hot-loop access carries a proof object. No theorem-level novelty.

## 23. Refinement (minimal implementation + refinement argument)

- Minimal implementation: `Fast.radiance` + `renderBand` + `toneMap` + `zeroFill`
  over `(Scene, FloatArray)` — the smallest structure satisfying the contract
  under constraints {total, no Mathlib, in-place accumulation, one RNG stream}.
- Refinement claim: `Fast` refines the contract (§0) — **argument is empirical**,
  not formal: same sampling scheme by code inspection + byte-identity tests
  (H2) + cross-backend screenshots (H4, open). The original `Render.lean`
  (boxed `V3`) is *not* refined by `Fast` in any checked sense — they are two
  independent estimators of the same equation sharing only the scene layout.
  Stating this plainly: the "verified optimizer" story covers `accumSpec→accumLoop`
  and memory-safety/totality; end-to-end pixel-equality rests on testing. That is
  the precise gap.

## Update (benchmark round 2: scheduling + handoff)

- `LeanCpu.frame` now assembles the frame with one preallocated `ByteArray` +
  ordered `copySlice` per band instead of the `foldl ++` chain (byte-identical,
  proven by `cmp`). Default bands 64 → 16.
- Back-to-back same-window measurement (640×360, 3 s): Lean 2.4 vs C 8.9
  Msamples/s ⇒ H3 still OPEN at ~3.7x. Remaining gap is float64-vs-float32
  arithmetic + GC/refcount traffic, per §16 — needs the Phase-C fast lane.

## Gaps (consolidated)

1. No formal Lean↔C/Metal refinement. Now narrowed: the counting rule is proven
   and the Lean kernel uses it; C/Metal conformance is an executable test
   (`check`), not a proof. 2. Uniqueness unchecked
   (§10). 3. Russian roulette absent (§06). 4. Metal presentation path copies
   through SDL (§20). 5. SDK link path still has a static fallback. 6. Reference
   baseline timing noisy (use absolute Msamples/s).

## Update (2026-11-29: counting contract + conformance check)

- Bug found by review: C and Metal never reset `spec` after a mirror bounce, so
  diffuse→mirror→light transport was dropped (biased; Lean was correct). It was
  masked by the relaxed "means within ~2%" criterion. Fixed in both kernels.
- `Transport.lean`: 3-state model of the flag; `exactly_once` proven by `decide`;
  the buggy transition is kept as a checked counterexample.
- `pathtracer check`: H4 confirmed on GPU, H9 mutation-tested.
- Assumption made explicit (§10 family): emitters have zero albedo (`col = 0`), so
  paths terminate at lights; an emissive diffuse surface with albedo > 0 would
  need NEE-from-emitter handling, which the model does not cover.

## Update (2026-11-29, round 3: viewer path, noise, worker merge)

| # | Hypothesis | Test | Result |
|---|---|---|---|
| H3 | Lean within 2x of C | `bench 640 360 3 0 lean` vs `c`, quiet machine, 2 rounds | **CONFIRMED** after merging w1 (allocation-free NEE, USize scene indexing): Lean 3.3–3.6 vs C 6.2–6.4 Msamples/s (~1.8x) |
| H11 | Piping Metal frames to `sdl-host` caps the viewer well below `bench` | `pathtracer view --frames N` (per-stage timing) | **CONFIRMED**: 110 fps; present 5.6 ms of an 9 ms frame. Fix: Metal renders inside `sdl-host` (shared `native/metal_backend.m`), only the camera crosses the pipe → **171 fps** (host: render 3.6 ms + present 1.6 ms) |
| H13 | Equal-quality speedup of NEE | w2 `quality` harness, MSE ≈ k/spp fit | NEE variance −20x per sample at 1.7–1.8x cost per sample ⇒ **~11x** equal-MSE (C), 8–12x (Lean) |
| H27 | The NEE-on vs NEE-off mean gap (2.7 levels) is the depth cap, not an estimator bug | Converged means, C, 8192 spp: on d5 / off d5 / off d6 | **CONFIRMED**: 146.48 / 143.75 / **146.88**. NEE at depth d reaches one bounce further (≈ off at d+1); residual 0.4 = mirror-terminated paths |
| H28 | The fixed depth-5 cap visibly darkens the image vs infinite bounces | Same probe: off d5 → d6 → d7 | **CONFIRMED (trend)**: 143.75 → 146.88 → 148.66, still rising. Russian roulette is needed for *correctness*, not only speed |
| H29 | Early-frame white specks at 1 spp are fireflies | `pathtracer noise`: specks vs clamp level | **REFUTED at 1 spp**: clamp barely helps (0.85% → 0.71%); it is plain variance. Clamp helps from 4 spp (clamp 2: 0.72% → 0.06%), bias −2.0 mean / 6.0 max-tile levels at 1024 spp |
| H30 | More samples per frame beat clamping for early-frame quality | `noise`: rmse vs spp | **CONFIRMED**: rmse 35 / 20 / 14 / 8 at 1 / 4 / 16 / 64 spp. Viewer now adapts spp/frame to ~60 fps (2–4 spp) and clamps at 2 only for the first 256 samples (bias fades ~256/N; still converges) |

- `Transport` now carries the NEE mode: `exactly_once (nee) (v)` is proven for NEE on **and** off,
  and every backend implements `--no-nee` as `countNextHit false .diffuse = true`. `check --no-nee`
  passes on Metal, C and Lean (worst tile 0.43).
- `check --no-metal` (w3) runs where no GPU exists.
- Worker reports: `reports/2026-11-29-w{1,2,3}-*.md`.

## Update (2026-11-29, round 4: showcase scene, multiple lights, animation)

- **Showcase scene** (`Scene.showcase t`, default in the viewer): 3 colored disk lights, 6 spheres,
  one orbiting and bouncing (a Lean function of time). `--scene cornell` keeps the original.
- **Multi-light NEE** in all three backends: lights are the scene's emissive prefix; NEE picks one
  uniformly with a third random number (weight × nLights). `Transport.exactly_once` is unaffected
  (it is per vertex type, not per light).
- **Lights-first by construction**: `Scene.ofRows` reorders emitters to the front
  (`lightsFirst_length` proves no primitive is lost). Found because `cornell` (light at index 6)
  silently ran with NEE off under the new rule, which `check` passed but the MSE (0.40 vs 0.12) exposed.
- **RNG**: all backends now use `toUnit x = (x >> 8) · 2⁻²⁴` (P5/H17): exact in float32, never 1.0.
- **Animation**: the viewer sends the moved scene each frame (`S` message); C and Metal keep a
  rolling 32-sample history (accumulator rescaled) instead of resetting; P pauses.
  Viewer: 87 fps animated showcase vs 88 fps static cornell (2 adaptive spp/frame).
- **GPU watchdog**: a single 2048-spp dispatch at 960×540 left black tiles; `shot` renders in
  64-spp chunks.
- `check` now covers both scenes × 2 cameras × 3 backends: all PASS, worst tile 0.22.
- **H31 (world-space cache) parked**: its premise (static scene) no longer holds with moving
  objects; revisit with a fading cache for indirect light after ReSTIR (direct light).

## Update (2026-11-29, round 5: temporal fixes, many lights, RIS)

| # | Hypothesis | Test | Result |
|---|---|---|---|
| H38 | "Settles, then deteriorates" = the clamp switching off (global count > 256) while animation caps each pixel at 32 samples | `pathtracer temporal` part 1: static showcase, history 32, 2 spp/frame, old vs new clamp schedule | **CONFIRMED**: old schedule rmse 4.84 → 5.8 exactly at frame ~128 (256 samples), specks appear and persist; new `clamp = max 2 (0.05·neff)` holds 4.80, no specks |
| H38b | The motion trail is history from pixels whose visible object changed | `temporal` part 2: 90 animated frames, per-pixel object-ID reset off/on, vs converged frame at the same instant | **CONFIRMED**: worst tile 50.7 → 12.4 levels, rmse 7.33 → 5.17; images show the ghost gone |
| H35 | RIS (M candidates, 1 shadow ray) beats uniform light NEE at equal time | `pathtracer restir`: efficiency 1/(mse·time) | **PARTLY**: 1.5–1.8x at 3 lights, ~2.5x at 32–128 lights (M=8–16). Converged RIS matches the reference (worst tile 0.3–0.56): unbiased |
| H36 | Uniform NEE degrades with light count, RIS much less | same, lights 3/8/32/128 (constant total power) | **PARTLY**: uniform rmse 16 → 22 → 24 → 24; RIS M=8 13 → 19 → 16 → 16 |
| H39 (new) | With many lights, intersection (every ray tests every light disk), not sampling, is the bottleneck | ms/frame vs light count | **SUPPORTED**: 5.7 → 7.4 → 15 → 45 ms/frame for 3 → 128 lights. Next: cull the coplanar ceiling lights with one plane test + grid lookup (a tiny light BVH) |

Caveat: in `restir`, each scene's uniform run follows the expensive reference render (GPU clock
state), so uniform may read a little slow; treat gains as ±20%.

New: `Scene.manyLights n` / `--scene lights<N>`; Metal uniforms gained `ris`, `spatial`, `flags`;
viewer: L toggles RIS (default on, M=8), per-pixel ID history reset (default on), `temporal` and
`restir` harnesses. `check` (reference path tracer, RIS off) still passes on both scenes.
Not done yet: ReSTIR spatial reuse (H37) and temporal reservoir reuse.

## Update (2026-11-29, round 6: parallel workers integrated)

| # | Hypothesis | Result (M1 GPU, main tree) |
|---|---|---|
| H58 | LOD DAG cut under monotone error is an exact cover | **CONFIRMED** (Lean proof + checker; abstract numeric interface) |
| H39 | Coplanar light-grid culling (C) | **CONFIRMED**: lights128 6.9–10.1x faster, byte-identical images |
| H49 | Analytic unshadowed direct light (C, opt-in) | **CONFIRMED**: 3.2–3.4x efficiency on showcase, bias 0.22; 1.5–1.6x on lights32 |
| H52 | Tessellated sphere converges to analytic (C meshes + BVH) | **CONFIRMED**: max tile 0.009 at icosphere level 5 |
| H47/H48 | Raster G-buffer matches ray cast / scales better | **INCONCLUSIVE**: implementation non-deterministic (not merged) |
| H42 | ReSTIR spatial reuse (biased variant) | **REFUTED**: 0.83x efficiency, bias 6.19 levels (not merged) |

Details: `hypotheses/INTEGRATION_REPORT.md`; reports in `reports/2026-11-29-w{A..E}-*.md`.

## Update (2026-11-29, round 7: raster G-buffer fixed and merged)

- **Bug (wA, H47 inconclusive):** C `RCam` was `float[3]` × 4 + 2 floats (56 bytes) while Metal's
  `Cam` is 4 × `float4` (64 bytes): the GPU read every camera vector at a shifted offset and the last
  8 bytes from uninitialized memory, so runs matched ray-cast IDs 100/0/1/100/0/0 %. Fixed with a
  64-byte GPU struct (zero-initialized) and `_Static_assert`s on struct sizes (the P9 failure class:
  one layout declared in several places).
- **H47 CONFIRMED** (main tree, 3/3 runs): raster vs ray-cast object IDs 100.000% identical on
  showcase, lights32, lights128; spheres1000: 2 of 230,400 pixels differ (silhouettes).
- **H48 CONFIRMED** (main tree, 3/3 runs): raster/ray-cast time ratio 0.44–0.64 at 1007 primitives
  (raster faster) vs 0.8–6.1 at 15 (noisy, raster usually slower).
- Framework lesson: GPU validations are now run ≥ 3 times and must pass every time (the original
  H47 script passed on a lucky run).
- One full `check` failed transiently while a viewer ran `--depth 8000` on the same GPU; two
  re-runs passed 12/12. Suspected cause: watchdog on a long single dispatch under contention.
