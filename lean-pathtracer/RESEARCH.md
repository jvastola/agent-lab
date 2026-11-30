# Research and problem analysis

Compiled 2026-11-29 to feed `ROADMAP.md`. Sections: where the current implementation loses time or
correctness, what recent research and open-source work offers, what the people working closest to this
are doing now, and new falsifiable hypotheses (H15–H26, continuing `SPEC.md` §18 and `ROADMAP.md`).

## 1. Problem analysis (ranked by evidence)

| # | Problem | Evidence | Impact |
|---|---|---|---|
| P1 | C and Metal copy the Lean kernel by hand | The mirror bug: C and Metal never reset `spec` after a mirror bounce, while Lean did. Masked by a relaxed "means within 2%" criterion | Correctness. Any feature change risks silent divergence |
| P2 | Viewer sends every Metal frame through CPU and a pipe | `App.viewer`: `metalRender` → `readRGBA` → `Host.present` writes 0.9 MB/frame to `sdl-host`, in strict lockstep | Viewer fps likely well below `bench` (364 fps) |
| P3 | Pure Lean is ~2.5x slower than C | `bench`: Lean 2.5 vs C 6.2 Msamples/s. Profile: refcount/alloc traffic, a `nee` tuple allocation per diffuse bounce, Nat index math, float64 | H3 open |
| P4 | Ray offsets differ by backend: 1e-3 in Lean, 1e-2 in C/Metal | Kernels | Contact shadows and silhouettes differ, which adds noise to `check` |
| P5 | float32 `toUnit` can return exactly 1.0 | C/Metal compute `(float)x * 2^-32`. For x ≥ 2³² − 128, `(float)x` rounds up to 2³². Checked exhaustively over all 2³² inputs: exactly 128 values give 1.0; the `>> 8` form maxes at 0.99999994 | Breaks the [0,1) contract with probability ~3·10⁻⁸ per draw. Harmless today, but wrong |
| P6 | The shadow ray finds the *closest* hit | NEE loops over every primitive for the minimum `t`. Any occluder closer than the light is enough | Wasted work on every diffuse bounce |
| P7 | No Russian roulette | Every path runs to depth 5 | Wasted work on dim paths |
| P8 | Kernel proofs are not independently rechecked | `lake check` (Lean ≥ 4.35) needs `bubblewrap` (Linux), so it is unavailable on macOS without disabling its sandbox | Trust in the proofs rests on one kernel |
| P9 | Buffer layouts (`Prim`, `Uni`, `Cam`) are declared in 3 places | Codex had to change `pad`→`light` in each by hand | The same failure class as P1 |

## 2. Research findings

### 2.1 Lean toolchain (directly usable)
- **`lake check` / `--paranoid`** (Lean 4.35, Oct 2026): re-exports the project and rechecks it with
  `leanchecker`. `--paranoid` also runs four independent kernels (nanoda, lean4lean, con-leche, con-ron).
  It checks proofs, not compiled Float or GPU behaviour. On macOS it needs `--inadvisably-no-sandbox`
  (see H25).
- **User borrow annotations** (Lean 4.30, LCNF backend): `(x : @& T)` on any function. The new backend
  also ported reset/reuse ("~15% smaller binaries, slight speedups"). `trace.Compiler.inferBorrow` shows
  the compiler's decisions. Candidate for P3 (H16).
- **`Float.Model` / `Float32.Model`** (Lean 4.33): Float is no longer opaque. It wraps a model validated
  against Berkeley TestFloat, and `DecidableEq` compares bit patterns. This is *not* a theorem library:
  "the point is to let a downstream one connect to `Float` so its theorems transport." Compiled code is
  unchanged.
- **Float literals** (Nov 2026, #16215/#16219): literal patterns and equalities are now decided by
  value. This is related to the bignum-literal slowdown we hit (hoisting fixed it here).
- **Packed `Float32Array`**: not in core. The `fgdorais/lean4-scalar-arrays` library adds one (4 bytes per
  element). Relevant to the Phase 3 float32 lane.

### 2.2 Verified floating point (for connecting proofs to `Float.Model`)
- **FloatLib** (arXiv 2609.19352): IEEE binary/decimal and posits, error-bound theorems, and a
  `roundoff` tactic for loops over arrays.
- **Flean**, **lean-ieee754** (binary32/64, compensated summation), **FloatSpec** (a port of Flocq),
  **NumStability**.
- Use here: prove small, real properties of the *actual* kernel arithmetic, e.g. "`toUnit` ∈ [0,1)"
  (P5) or "the cosine sample has unit length within k ulps" (H17).

### 2.3 Verified GPU kernels (relevant to P1/P9)
- **LARK** (arXiv 2611.02028): formalizes a GPU machine model in Lean 4 and checks LLM-generated
  kernels against specifications.
- **Floating-point verification in Lean + VerCors** (arXiv 2610.24548): VerCors checks thread safety,
  Lean checks functional equivalence. Notes that device `expf` has no bit-exact Lean model.
- **TxVerify** (MLC blog, Nov 2026): Lean proofs at the PTX level for 13 Blackwell kernels, with an
  explicit "core vs per-kernel" trust split.
- Takeaway: the field is moving to "one Lean model, many targets". Generating our C and MSL from a small
  Lean kernel IR (ROADMAP Phase 4) matches that direction, and is far smaller than any of these.

### 2.4 Testing Monte Carlo renderers (upgrades `pathtracer check`)
- **Jung, Hanika, Dachsbacher, "Detecting Bias in Monte Carlo Renderers using Welch's t-test"** (JCGT
  2020): tests whether two renderers converge to the same per-pixel or per-region mean, and finds "small
  bias even at low sample counts". Our tile-mean threshold (tol 1.5) is a hand-tuned version of this.
  Replacing it with Welch's test on N independent seeds gives a calibrated false-positive rate (H15).
- Freude et al. 2023: use the distribution of p-values as a bias indicator.

### 2.5 Real-time path tracing (Phases 1, 2 and 5)
- **ReSTIR** / **neural radiance caching** dominate real-time work (NRC + ReSTIR: MRSE down 1–2 orders
  of magnitude). Both target many lights and complex scenes; for one area light and 9 primitives the
  expected gain is small (H23).
- No published Apple-GPU path tracing benchmarks were found. A May 2026 devlog (Pagliaricci) lists
  wavefront, ReSTIR/ReGIR and path guiding on Apple Silicon, but gives no numbers.
- M1 has no hardware ray tracing (that arrived with M3), so Metal acceleration structures would run in
  software here. For 9 analytic primitives, the hand-written loop should win (H20).

### 2.6 Agent workflows
- **CompCert4Lean** (arXiv 2611.21084, Nov 2026): ported CompCert to Lean in six weeks with parallel
  agents. Method: partition by dependency, *audit statements before proving*, then prove in parallel
  against stable interfaces. "Of 1,071 human interactions, 88.8% concerned workflow and coordination."
  Matches our experience: the two-agent conflicts came from coordination, not technical difficulty. This is
  why the workers now run in isolated copies with written briefs (§5).

## 3. Repo review: INedelcu/VulkanRayTracingShaders

A Vulkan `VK_KHR_ray_tracing_pipeline` path tracer in plain HLSL (pushed 2026-11-28). It has diffuse
with a dielectric coat, GGX metal and glass, textures, an environment map and OBJ meshes. What transfers:

| Technique (file) | Applies to | Action |
|---|---|---|
| `kFlagSpecularPath`: "set on camera rays and kept through mirror bounces" (`Common.hlsli`) | P1 | **Independent confirmation** of the mirror fix and `Transport.countNextHit` |
| `OffsetRayOrigin`: integer-ULP offset (Wächter & Binder, *Ray Tracing Gems* 2019) | P4 | Replace the fixed 1e-3 / 1e-2 epsilons in all backends with the same scale-aware offset (H18) |
| `Random`: `(state >> 8) * 2^-24`, exact in float32 and always < 1 | P5 | Use the same in C/Metal; the [0,1) proof becomes easy (H17) |
| Russian roulette from segment 3, survival = max(throughput), divide by survival (`RayGen.hlsl`) | P7 | Exact recipe for ROADMAP H14 |
| Branchless orthonormal basis (Duff et al., JCGT 2017) | P3, all | Replaces our `cross` + `normalize`: one `sqrt` and one division fewer per diffuse bounce (H19) |
| Shadow rays with `ACCEPT_FIRST_HIT_AND_END_SEARCH` | P6 | Stop the NEE occlusion loop at the first hit before the light (H21) |
| Running-average accumulation `lerp(acc, c, 1/(n+1))` | Metal accumulation | Keeps values bounded; optional |
| Khronos PBR Neutral tone mapping | Viewer | Replaces clamp+sqrt, which clips the light (emit 12). Visual only, so keep it out of `check` |
| VNDF GGX sampling (Heitz 2018), Fresnel dielectric, Beer-Lambert (`GGX.hlsli`, `MaterialGlass.hlsl`) | Phase 5 glass and metal | Reference implementations; `Transport` needs `countNextHit .glass = true` (delta BSDF) |
| Shader-reflection binding: the host reads layouts from compiled SPIR-V instead of mirroring them | P9 | Same idea for us: generate `Prim`/`Uni`/`Cam` for C and MSL from one Lean definition |
| `GpuTimer` (GPU timestamps) | Measurement | Use `MTLCommandBuffer.GPUStartTime/GPUEndTime` so `bench` reports GPU time apart from synchronization |

Not adopted, by design: path-space regularization (Kaplanyan & Dachsbacher 2013) and straight-line shadow
rays through glass. Both are *biased*, which conflicts with our unbiasedness contract. They could be added
as opt-in viewer modes, excluded from `check`.

## 4. What the people working closest to this are doing (public activity)

- **kmill** (author of `lean4-raytracer`, the reference Lean ray tracer, last pushed 2024-05): recent
  public work is in `leanprover/elan` (Oct–Nov 2026). There is no active Lean rendering work to build on.
- **Lean core** (merged PRs, Oct–Nov 2026): compiler and runtime performance (hargoniX: linear argument
  passing for high-arity closures #15131, simplified repeated `cases` #15636); Float literal handling
  (nomeata #16215/#16219, leodemoura #15823); kernel and elaborator performance. No public Float unboxing
  or SIMD work yet; the Jan 2026 roadmap talk lists "unboxed types" as a goal.
- **Verified FP and GPU** (2026): FloatLib, LARK, the Lean+VerCors kernel paper and TxVerify are all
  active. This is the community to watch for the Phase 4 kernel-IR idea.
- **Vulkan reference repo** (INedelcu): actively developing the material and sampling features above,
  pushed Nov 28.

## 5. New hypotheses (each with a test and a prediction)

| ID | Hypothesis | Smallest test | Prediction |
|---|---|---|---|
| H15 | Welch's t-test per 16×16 tile over N=8 seeds detects the mirror bug at ≤ 32 spp, at a 1% false-positive rate | Mutation from H9 at 8/16/32/64 spp; also 20 clean runs for the false-positive rate | Detects at 16–32 spp, 8x cheaper than today's 256 spp `check` |
| H16 | `@&` borrow annotations on `Scene`/camera parameters in `Fast` cut refcount ops in the hot loop | Count `lean_inc`/`lean_dec` in `Fast.c` for `radiance`/`closest`, then `bench … lean` A/B | Fewer inc/dec; ≥ 1.1x |
| H17 | With the `>> 8` RNG form, "`toUnit` ∈ [0,1)" is provable via `Float32.Model` | Lean proof attempt (alone, or bridged to FloatLib/Flean) | Provable for the 24-bit form; for the current 32-bit form, finds the counterexample x = 2³² − 1 |
| H18 | A shared integer-ULP ray offset shrinks the Lean-vs-C `check` MSE | `check` before and after | c-lean MSE 0.12 → < 0.05 |
| H19 | The branchless ONB is faster in all backends with an unchanged image | `bench` A/B per backend + `check` | 1.03–1.08x per backend |
| H20 | Metal's software intersection API is slower than the hand-written loop on M1 for 9 primitives | Prototype `MTLAccelerationStructure` path | ≤ 0.7x; record and drop |
| H21 | Early-exit shadow rays speed up NEE | `bench` A/B + `check` | 1.1–1.25x (C/Lean), smaller on Metal |
| H22 | A ≤ 500-line Lean kernel IR can emit our C and MSL kernels that pass `check` | Prototype for intersection + diffuse + NEE only | Feasible; removes P1/P9 by construction |
| H23 | ReSTIR DI gives < 1.2x equal-quality gain here | Split variance into direct vs indirect with the `quality` harness | Indirect dominates once NEE is on, so not worth building |
| H24 | Megakernel beats wavefront on M1 for this scene | Wavefront prototype (ray, hit and shade queues) | Megakernel wins at ≤ 3 materials; revisit after glass/GGX |
| H25 | All four `lake check --paranoid` kernels accept the project | Run on Linux CI with `bubblewrap`, or locally with explicit approval | Pass (no custom axioms; `native_decide` was removed) |
| H26 | Isolated copies + written briefs give zero merge conflicts across parallel workers | The current 3-worker run (§6): count conflicts on merge | 0 conflicts; coordination turns ≪ technical turns |

## 6. Parallel workers dispatched (2026-11-29)

`codex exec -m muse-spark-1.3-contributor -c model_provider="meta" --approve-for-me`, each in its
own git-initialized copy of the project (no shared files):

| Worker | Task | Hypotheses |
|---|---|---|
| w1 | Lean kernel performance: remove the `nee` tuple allocation, USize indexing, interleaved A/B | H3, part of H16 |
| w2 | `pathtracer quality`: an MSE-vs-spp harness, a NEE on/off flag | H13, H23 groundwork |
| w3 | Phase 0: SDK path from `xcrun`, `.gitignore`, README rewrite, `check` without Metal | Phase 0 |

Note: `-p meta` fails on codex-cli 0.172 while `~/.codex/config.toml` still has the legacy
`[profiles.meta]` table, and `-s` cannot be combined with `--approve-for-me`. The explicit `-m`/`-c`
form above works.

### Outcomes (merged 2026-11-29)

- w1: merged. Allocation-free NEE + USize indexing, byte-identical images. Combined with earlier
  fixes, H3 met (Lean ~1.8x of C on a quiet machine; w1 measured +9% under contention).
- w2: ported, not patched (its Metal flag targeted code since moved into `metal_backend.m`).
  NEE on/off is now a proven mode of `Transport`, `quality` harness kept. Its "2.7-level
  unexplained bias" was diagnosed as the depth cap (H27), which surfaced H28.
- w3: merged. README, `.gitignore`, `xcrun` SDK at configure time, `check --no-metal`.
- Coordination (H26): 0 merge conflicts between workers; the conflicts were all between
  workers and the main tree, which kept changing during the run. Next time: freeze or
  partition the main tree too.

## Sources

- Lean 4.33.0 release notes: https://lean-lang.org/doc/reference/latest/releases/v4.33.0/
- Lean 4.30.0 release notes: https://lean-lang.org/doc/reference/latest/releases/v4.30.0/
- L. de Moura, "Lean Now Ships with Verified Kernels" (2026-10-15): https://leodemoura.github.io/blog/2026-10-15-lean-now-ships-with-verified-kernels/
- L. de Moura, "The State of Lean", Lean Together 2026: https://leodemoura.github.io/files/LeanTogether2026.pdf
- fgdorais/lean4-scalar-arrays: https://github.com/fgdorais/lean4-scalar-arrays · lean4-blas: https://github.com/fgdorais/lean4-blas
- FloatLib: https://arxiv.org/abs/2609.19352 · Flean: https://github.com/MinusGix/flean · lean-ieee754: https://github.com/tunnellm/lean-ieee754 · FloatSpec: https://github.com/alok/FloatSpec · NumStability: https://github.com/AlexGeorgantzas/NumStability
- LARK: https://arxiv.org/abs/2611.02028 · Lean+VerCors FP kernels: https://arxiv.org/abs/2610.24548 · TxVerify (MLC): https://blog.mlc.ai/2026/11/24/what-must-we-trust-verifying-production-gpu-kernels-with-a-core-assumption-split · ProofWright: https://arxiv.org/abs/2511.12294
- Jung, Hanika, Dachsbacher, Welch's t-test bias detection (JCGT 2020): https://cg.ivd.kit.edu/welch.php · Freude et al. 2023: https://www.cg.tuwien.ac.at/research/publications/2023/freude-2023-sem/
- Müller et al., Real-time Neural Radiance Caching: https://arxiv.org/abs/2106.12372 · ToF ReSTIR: https://arxiv.org/abs/2605.11536
- Pagliaricci, Metal path tracing devlog (2026-05-14): https://dariopagliaricci.com/posts/2026-05-14-github-devlog-real-time-metal-path-tracing-experiments/
- CompCert4Lean: https://arxiv.org/abs/2611.21084
- kmill/lean4-raytracer: https://github.com/kmill/lean4-raytracer · TOTBWF/lean4-raytrace · alok/TetraGray (Reservoir)
- INedelcu/VulkanRayTracingShaders: https://github.com/INedelcu/VulkanRayTracingShaders
- Lean 4 merged PRs (#15131, #15636, #15823, #16215, #16219): https://github.com/leanprover/lean4/pulls

## 7. Architecture: fewer rays per image (2026-11-29)

Question: instead of independent paths per pixel, can one ray's work populate a region?
Today each pixel traces its own full path every frame: ~230k paths/frame at 640×360, each
5 bounces deep, and every result is used by exactly one pixel for one frame. Every alternative
below decouples *where light is computed* from *where it is displayed*.

| ID | Architecture | How one ray serves many pixels | Fits this scene because | Risk |
|---|---|---|---|---|
| H42 | **ReSTIR spatial + temporal reuse** (direct light) | Each pixel's chosen light sample is resampled against ~5–20 neighbors' and last frame's reservoirs, so 1 shadow ray reflects hundreds of candidates | We already have RIS (H35, 1.5–2.7x); reuse is the multiplier ReSTIR is known for | Needs G-buffer similarity tests and correct (or knowingly biased) MIS weights |
| H41 | **World-space hash-grid radiance cache** (indirect) | Paths stop after 1 bounce and read a cell shared by every pixel that lands nearby; cells are refreshed by the paths themselves | Indirect light is smooth; the dependency tracking just built (H38c) says exactly which cells a moving object invalidates | Cell-size blur; light leaking through thin walls |
| H40 | **Irradiance probes** (DDGI-style grid) | ~500 probes × 64 rays ≈ 32k rays/frame light *all* pixels' indirect light by interpolation | Box room, smooth indirect light, objects move but walls don't | Low-frequency only; needs visibility per probe |
| H43 | **Denoiser** (edge-aware à-trous / SVGF, or Apple's MPSSVGF) | A 1–4 spp image is filtered across neighbors guided by normals, depth, object ID | Cheapest large perceptual win; M1 has MPS SVGF | Blur; caustics and mirror detail suffer |
| H44 | **Neural radiance cache** (tiny MLP trained online) | Network generalizes radiance across space and direction from sparse paths | Best quality per ray in the literature (Müller 2021) | Biggest build; Apple GPU training throughput unknown; do only if H41 falls short |
| H45 | **Adaptive sampling** | Rays go where variance or change is high (generalizes the 4x "boost" behind movers) | Most of the image converges early; noise concentrates at penumbrae and the mirror | Needs a per-pixel variance estimate |
| H46 | **Reprojection with object motion** | Pixels on a moving object fetch their history from where that surface was last frame | Fixes the remaining noise *on* the moving ball (H38c trade-off) | Needs per-object motion vectors; disocclusions still restart |

Predictions to test (equal time, `noise`/`temporal`/`restir` harnesses): H42 cuts direct-light rmse
a further 2–4x; H41 cuts indirect rmse ≥ 3x with < 1 level converged bias away from walls' edges;
H43 cuts rmse 3–5x at 1–4 spp with visible blur only at the mirror; H46 removes most noise on the ball.

Proposed order: **H42 → H41 → H43 → H46**, with H44 only if H41's quality is not enough.

### Measured this round: dependency-tracked invalidation (H38c)

Scene deltas (Lean diffs consecutive frames: `movingBounds`) → per-pixel invalidation in the
kernel when the visible point is near a mover or a mover's old/new position blocks a light cone →
history restart + 4x samples for those pixels only. `temporal` part 2, worst tile vs converged:
no reset 50.7 → ID reset 12.4 → **ID reset + dependency tracking 8.9** levels. Trade-off: the moving
ball's own pixels restart every frame (correct but noisy); H46 is the fix.

## 8. Hybrid raster + ray pipeline: where a "1000x" could come from (theory, 2026-11-29)

### Principle: each stage uses the cheapest *exact* method for its job

| Job | Today | Hybrid choice | Why |
|---|---|---|---|
| Primary visibility (what each pixel sees) | 1 ray/pixel/sample | **Rasterize**: quads for walls and lights, sphere *impostors* (a quad whose fragment shader solves ray–sphere exactly, writes true depth) | Exact for our analytic shapes, and it yields a **G-buffer for free**: position, normal, albedo, object ID, **motion vectors**. Those are what reuse, denoising and reprojection need. |
| Direct light | NEE / RIS, 1 shadow ray per bounce | **Analytic unshadowed + stochastic shadow ratio** (Heitz et al. 2018): integrate the light in closed form (disk lights → exact Lambert irradiance; LTC for glossy), estimate only the *visibility ratio* with ReSTIR samples, denoise the ratio | Noise-free lighting where unoccluded; noise only in penumbrae |
| Shadows | Ray, closest-hit loop | Ray, **any-hit with early exit** (P6) | Raster shadow maps alias and leak on area lights; rays stay exact |
| Mirror | Ray | Ray (from G-buffer) | Rasterization can't do exact reflections |
| Indirect light | 4 more random bounces/pixel | **World-space radiance cache or probes** (H40/H41), dependency-invalidated | Smooth: computed sparsely, reused by all pixels |
| Resolution | Native 640×360 | Render at ½×½, **MetalFX temporal upscaling** (on M1, macOS 13+) | 4x fewer shaded pixels; upscaler uses the motion vectors |
| Time | Restart on motion | **Reprojection** with motion vectors + dependency invalidation | Most samples survive camera *and* object motion |
| Noise | Accumulation only | **Denoiser** (SVGF / MPSSVGF) on the G-buffer | Turns 1-spp signals into usable frames |

### The multiplier budget (to test, not assume)

Rays per pixel per frame: today ≈ 1 primary + 5 bounces + 5 shadow ≈ **10**. Hybrid ≈ 0 primary
(raster) + 1 shadow (ReSTIR) + ~0.25 cache refresh ≈ **1.25** → **~8x fewer rays**.

Then quality per ray, at equal time (each factor its own hypothesis and harness):

| Factor | Mechanism | Plausible gain | Test |
|---|---|---|---|
| F1 | Fewer rays per pixel (above) | 5–8x | ms/frame at equal spp |
| F2 | ReSTIR spatial + temporal reuse | 3–10x (direct) | `restir` + reuse |
| F3 | Analytic direct + shadow ratio | 2–10x where lights are unoccluded | `noise` on direct only |
| F4 | Radiance cache for indirect | 3–10x (indirect) | `quality` split direct/indirect |
| F5 | Upscaling ½×½ | ~4x shading work | rmse vs native at equal time |
| F6 | Reprojection (motion) | 4–16x effective samples while moving | `temporal` with camera motion |
| F7 | Denoiser | 3–5x rmse at 1–4 spp | `noise` |

Naively multiplied this is 10⁴–10⁶x, which is **not** credible. The factors overlap: denoising,
reuse and reprojection all exploit the same spatial and temporal correlation, and several add bias.
The honest claim is that **≥ 1000x equal-quality efficiency vs per-pixel path tracing *during
motion*** is plausible. That's roughly what current real-time path tracers report (1 spp + ReSTIR
+ reconstruction + upscaling), and each factor can be falsified on its own.

### Metric (so "1000x" means something)

Efficiency = 1 / (rmse² × ms per frame) against a converged reference, measured **(a)** on a static
camera after N frames and **(b)** during scripted camera and object motion at 60 fps (the case that
matters). Baseline = today's Metal path tracer with 1 spp/frame and no reuse. Bias is reported
separately (converged tile-mean error), because several stages trade bias for variance.

### Experiments (each falsifiable, smallest first)

| ID | Hypothesis | Smallest test | Prediction |
|---|---|---|---|
| H47 | Rasterized G-buffer (impostor spheres) matches ray-cast primary hits exactly | Compare object ID, depth and normal per pixel against the center-ray cast | ≥ 99.9% identical object IDs; differences only on silhouette pixels |
| H48 | Raster primary pass is cheaper than ray-cast primary *and* scales better with object count | ms for the primary pass at 15, 140 and 1000 primitives | Similar at 15; raster ≫ faster at 1000 (no per-pixel loop over primitives) |
| H49 | Analytic unshadowed disk lighting + stochastic shadow ratio beats NEE/RIS at equal time on direct light | `noise` on direct-only images | ≥ 3x efficiency away from penumbrae |
| H50 | MetalFX temporal upscaling from 320×180 beats native 640×360 at equal time | rmse vs native reference, scripted motion | Win on efficiency, loss on thin features (the mirror reflections) |
| H51 | The full hybrid reaches ≥ 1000x motion-case efficiency vs baseline | Scripted-motion harness, factor ablation (remove one stage at a time) | 300–3000x; ablation shows which factors overlap |

### What Lean contributes here

Not timing proofs, but **contracts between stages**, which is where hybrid pipelines break:
G-buffer layout and index math in bounds (as `Scene.get`); reprojection lookups proven in bounds or
explicitly rejected; ReSTIR combination weights summing to 1 (provable algebra on the weight
formulas); the `Transport` counting rule extended to "analytic direct + stochastic shadow + cache
lookup", so no light path is counted twice or dropped when stages hand off.

## 9. Gap analysis vs state-of-the-art real-time path tracing (2026-11-29)

Source: a SOTA summary the user supplied (RTX 40/50-series games, an NVIDIA reference path
tracer, production renderers). Its specific benchmark numbers were not independently verified here.
Hardware context: M1 7-core GPU ≈ 2.6 TFLOPS with **no hardware ray tracing** (software
traversal), vs ≈ 80 TFLOPS + RT cores on an RTX 4090. Absolute fps are not comparable; the
techniques and efficiency per ray are.

| SOTA technique | What it does | Our status | Next step (hypothesis) |
|---|---|---|---|
| Low spp + neural upscaling (DLSS) | Render 25–50% of pixels, reconstruct | **MetalFX spatial + temporal merged** (H50 partial: mse 1.7–2.4x better at equal spp; timing unconfirmed) | Viewer toggle; quiet-GPU timing run |
| Frame generation | Interpolate extra displayed frames from motion vectors | Not started; the motion vectors it needs now exist (H50 aux outputs) | **H60**: MetalFX frame interpolation (macOS 26) |
| ReSTIR (spatiotemporal reservoirs) | Reuse light samples across pixels/frames | RIS merged (1.5–2.7x). Spatial reuse **refuted twice** here (H42 biased, H123 unbiased but 0.85x): plain RIS already wins with ≤ 128 lights | Revisit only with thousands of lights; temporal reuse (H85) |
| NEE with alias tables (NEE-AT) | Pick lights ∝ power in O(1) | Lights picked **uniformly** | **H125**: power-proportional alias table for NEE and as RIS's source pdf |
| Spatial hash radiance cache (SHaRC) | Cache indirect light in a hash grid, end paths early | Designed (H41), parked for animation; dependency tracking (H38c) now exists to invalidate it | **H126**: hash-grid cache, paths end after 1–2 bounces; fewer rays per pixel |
| Ray reconstruction / denoising | Learned or filtered reconstruction from 1 spp | À-trous denoiser **refuted** (H43: 22-level bias, 80 ms), most likely a bug | **H127**: debug H43 (miss pixels, luminance term), then demodulated-albedo SVGF |
| Fractional pixel tracing | Trace 25–75% of pixels per frame, fill from history | Not started; reprojection (H46) gives the history | **H128**: checkerboard/stochastic subset + H46 reprojection, 2–4x fewer rays |
| Shader Execution Reordering (SER) | Hardware sorts rays by material to cut divergence | No Metal/M1 equivalent | **H129**: software wavefront sort by hit material/object; may not pay on M1 |
| Ray-traced vs rasterized primary visibility | Unified pipelines | Both exist: raster G-buffer (H47/48), ray-cast; raster-first hybrid (H124) in progress | Merge H124 if it validates |
| BVH / culling | Fast traversal | **BVH (size-gated) + light grid merged** (H119 partial, H121 confirmed 3.9x); SAH builder pending (H122) | Re-validate H122 on a quiet GPU |
| Path guiding (offline) | Learn where light comes from | Not started | **H130**: guiding for the optics scene's caustics (pairs with light tracing, H101) |
| Hybrid CPU+GPU execution (offline) | Use both processors | Metal, C and Lean backends exist separately | Not prioritized |

**Ranked next steps for this machine** (expected gain per effort): H125 alias tables (small,
helps every many-light scene) → H127 denoiser fix (largest perceptual gain at 1–4 spp) → H128
fractional tracing with reprojection (2–4x fewer rays) → H126 hash-grid cache (fewer bounces) →
H60 frame interpolation → H129/H130.
