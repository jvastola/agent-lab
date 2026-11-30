# Optics hypotheses (from the Codex optics chat, 2026-11-29) and the project's two directions

## State of the optics work found in the tree

A separate Codex session added `PathTracer/Optics.lean`, an `optics` scene, `--depth` and +/− depth
keys, and `optics-preview.svg`. Checked on 2026-11-29:
- `Optics.lean` is **not imported** anywhere, so `lake build` never compiled it, and it **does not
  compile** (`le_max_left`, `mul_nonneg` are Mathlib lemmas; this project has no Mathlib).
- Its theorem `attenuation_nonnegative` is **false for IEEE Float**: `attenuate 1 NaN = NaN` and
  `0 ≤ NaN` is false (checked with `#eval`). H112 restates it correctly.
- The `optics` scene renders the lens and grating as mirrors; no refraction or diffraction exists yet.

## Your requests → hypotheses

| Request (chat message) | Hypotheses |
|---|---|
| Pancake lens, holographic waveguide (1) | H108 (polarization, ≤ 25% throughput), H109 (TIR, pupil replication), H110 (efficiency tables) |
| Convex mirrors, lasers, diffraction gratings (1) | H105 (sphere caps), H106 (grating equation), H101 (lasers need light tracing) |
| Laser optics stacks, EUV machinery (2) | H113 (ABCD / Gaussian beams), H111 (EUV multilayer chains), H107 (spectral) |
| Research papers + formal Lean verification (3) | H110, H112 (energy conservation, NaN counterexample), H113 (ABCD proofs) |
| Faithful optics fork (6) | H104 (refraction), H106, H107, H116 (backends agree) |
| Can't tell convex from concave; rasterizer (10) | H105, H114 (false-color + beam-path overlay) |
| Bounces from light vs from camera, bidirectional (11) | H101, H102 (BDPT ≥ 3x on caustics), H103 (s/t limits) |
| UI overlays with tunable parameters (12) | H115 |

**The key insight for your laser scenes (H101):** a laser is a *delta* light, a single position
and direction. A camera path can never hit it by chance, and NEE can't connect to it. Through
mirrors and lenses, every path is specular → specular → diffuse, a class that unidirectional path
tracing cannot sample at all. So the current renderer will show **no laser spot**, at any number of
samples. Light tracing or BDPT is required, not optional. That's why "bounces from the light" is
the right instinct.

Suggested order: H112 (fix the proof) → H105 + H104 (caps, refraction) → H101 (light tracing) →
H106 + H107 (gratings, spectral) → H114 (overlay) → H102/H103 (BDPT) → H108/H109/H113 → H110/H111.

## Two directions: realistic simulation vs game-useful rendering, and where they meet

| | Realistic (predictive) simulation | Game-useful (real-time) rendering |
|---|---|---|
| Question answered | "How much light reaches the sensor, and where?" | "Does the frame look right, at 60+ fps, while things move?" |
| Must be | Unbiased or with bounded, stated bias; validated against analytic or measured references | Stable, low-noise, low-latency; bias is acceptable if it isn't visible |
| Light model | Spectral, polarization, wave effects via hybrid models (efficiency tables), BDPT / light tracing for delta lights | RGB, ReSTIR, radiance caches, denoising, upscaling, raster primary visibility |
| Output | Radiometric numbers (power, irradiance maps) and images | Images |
| Examples | Lens stacks, AR waveguides, EUV, sensor simulation, ground truth | Games, interactive viz, previews |

They converge in four places, and this project is already built around the first two:

1. **One scene description, two pipelines, one validator.** The same Lean scene feeds a *reference*
   pipeline (spectral BDPT, unbiased) and a *real-time* pipeline (hybrid ReSTIR, cache, denoise).
   The harnesses (`check`, `noise`, `temporal`, `restir`) measure every real-time approximation's
   error against the reference. This is how Unreal validates Lumen against its own path tracer.
2. **Shared, proven transport contracts.** `Transport.exactly_once`, energy conservation (H112) and
   bounds-proven buffers hold in both modes. Real-time mode adds approximations only as **declared
   bias contracts** with measured bounds (like the firefly clamp, ~256/N bias).
3. **Real-time techniques double as variance reduction for simulation.** Unbiased ReSTIR (with
   MIS), path guiding and caches with consistent estimators cut simulation time too. Only the
   explicitly biased parts (denoising, clamping) stay game-only.
4. **Differentiable rendering is the meeting point for design.** Optimizing a lens, grating or
   waveguide (inverse problems) and authoring game assets and lighting both need gradients through
   the renderer (Mitsuba 3 is the established reference). A later direction for both.

**Recommendation:** make this project's distinctive value a **trustworthy reference with certified
approximations**: a verified, unbiased (where claimed) simulation core, plus a real-time mode whose
every shortcut has a measured error budget against it. That serves the optics work (correctness
first) and the game direction (speed, with known costs), instead of forcing a choice.

| ID | Hypothesis | Test |
|---|---|---|
| H117 | Real-time mode stays within a per-scene error budget of the reference (e.g. worst tile ≤ 3 levels at 60 fps after 1 s still) | Run both pipelines on every scene; fail on budget breach |
| H118 | Every real-time approximation can be switched off individually, and its measured bias matches its declared contract | Ablation: toggle each (clamp, history, RIS reuse, cache, denoise) and record bias vs reference |
