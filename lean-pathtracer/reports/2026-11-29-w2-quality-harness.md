# Worker report — ROADMAP Phase 2.1, hypothesis H13 (equal-quality harness)

## What changed

`--no-nee` flag (NEE stays the default) in all backends, plus `pathtracer quality`:

- `PathTracer/FFI.lean`: new `setNoNee (v : UInt32)` extern (`pt_set_no_nee`).
- `native/native.m`: new `g_no_nee` global + setter. `c_pixel` skips the NEE
  block when set; `pt_c_render` / `pt_metal_render` override `Uni.light` with
  `0xFFFFFFFF` when set. Emit gate widened to `spec || g_no_nee || mirror`
  (see bug below).
- `native/kernel.metal`: emit gate widened to
  `spec || u.light == 0xFFFFFFFFu || mirror` (host already overrides `u.light`;
  no layout change).
- `PathTracer/Fast.lean`: `renderBand ... (useNee : Bool := true)`; `light`
  forced to `s.count` when false (the pre-existing disable rule); emit gate is
  now `countEmit := spec || light == s.count || mirror`.
- `PathTracer/App.lean`: `LeanCpu.frame`, `bench`, `check`, `viewer` take
  `useNee := true`; C/Metal flag set via `setNoNee` at entry. `check` now skips
  Metal gracefully when there is no GPU (was a hard crash here). New `mseRGBA`
  helper and `quality (w h) (nb := 16)`: renders the converged reference with
  the C backend at 4096 spp (fixed seed 7), then sweeps C and Lean × NEE on/off
  × spp 1..256 (fixed seed 123, independent of the reference) and prints
  `backend,nee,spp,mse,seconds` (MSE in 8-bit RGB levels, pure tracing time).
- `Main.lean`: `--no-nee` flag wired to `bench`/`check`/`viewer`; new
  `pathtracer quality [W H]` command (default 160x90); usage updated.
- No `sorry`/`partial`/`unsafe` added (`Transport.lean` untouched, still checks).

## Bug found and fixed (would have corrupted every number below)

First `--no-nee` implementation only skipped the NEE block but kept the `spec`
gate, so diffuse→diffuse→light transport was counted **zero** times without NEE:
NEE-off converged mean was 35 vs 146 with NEE on (80x45, 1024 spp), i.e. a dark
bias, not variance. Fix: with NEE off, BSDF light-hits always count (both the
textbook estimator and the on-mode proof need exactly-once; with no NEE there is
nothing to double-count). After the fix, C and Lean NEE-off means agree to 0.003
levels and the sweep converges (256-spp MSE 16052 → 315). All numbers below are
post-fix; pre-fix CSVs were discarded.

## Commands run

- `lake build` — green (30 jobs), incl. after the fix and after removing a dead helper.
- `pathtracer check 64 36 16` / `--no-nee`; `check 320 180 256` / `--no-nee`.
- `pathtracer quality 160 90` × 3 rounds (sequential; MSE bit-identical every round).
- `pathtracer bench 160 90 2 0 c|lean` × 3 rounds each, interleaved on/off/on/off… (R1 on,off R2 on,off R3 on,off).
- `pathtracer bench 80 45 1 1024 c` (±`--no-nee`), `bench 40 22 1 {1024,16384} c` (±`--no-nee`)
  for 8-bit mean-pixel values (means computed from the written PPMs with python).
- Metal never ran: no GPU in this sandbox (`note: no Metal device here`), so Metal
  numbers are absent and the Metal emit-gate line is compile-only (build is Apple-clang
  gated and passed; runtime path mirrors C exactly).

## Raw results

### quality 160x90 (MSE deterministic — identical in all 3 rounds)

spp:        1        2       4       8       16      32      64      128     256
C on MSE:   1311.87  739.84  440.21  278.60  184.33  112.17   60.20   33.47   17.58
Lean on:    1311.42  739.02  439.47  277.88  184.04  112.12   60.24   33.49   17.56
C off MSE:  19974.6 18895.4 16255.5 12047.4  6889.2  3138.8  1360.4   628.9   314.6
Lean off:   19975.6 18899.7 16263.5 12047.7  6887.3  3135.8  1359.3   629.5   314.8
(C vs Lean agree to ≤0.5 MSE in every cell.)

seconds, three rounds [R1, R2, R3]:
C on 256:    [0.871, 0.871, 0.881]   C off 256:   [0.493, 0.473, 0.457]
Lean on 256: [3.682, 2.327, 2.781]   Lean off 256:[1.373, 1.174, 1.236]

### bench 160x90 interleaved (Msamples/s; R1 on,off / R2 on,off / R3 on,off)

C on:  4.3, 4.5, 4.2 (mean 4.33)   C off:  7.7, 7.5, 6.7 (mean 7.30)
Lean on:  1.0, 1.1, 0.7 (mean 0.93)   Lean off:  1.1, 2.1, 1.5 (mean 1.57)
(absolute numbers drift with machine load/thermals; ratios are the signal.)

### check gates (post-fix)

- `check 64 36 16`: on PASS (mse 0.82/0.90, tile 0.17/0.17);
  off PASS (mse 5.41/17.28, tile 0.32/0.45).
- `check 320 180 256`: on PASS (mse 0.12/0.12, tile 0.07/0.08 — matches the
  documented post-mirror-fix values); off PASS (mse 0.49/0.41, tile 0.43/0.13).

### converged means, 8-bit levels (unbiasedness check)

80x45 @1024: on C 146.479 / Lean 146.464; off C 143.609 / Lean 143.606.
40x22 @1024: on 147.174 / 147.155; off 144.862 / 144.847.
40x22 @16384: on 147.172 / 147.157; off 144.475 / 144.470.
Cross-backend agreement ≤0.02 levels everywhere; on/off gap ≈ 2.7 levels (1.8%).

## Conclusions (fit: MSE ≈ k·(1/spp + 1/4096) on spp ∈ {64,128,256})

- k_C_on = 4061, k_Lean_on = 4062; k_C_off = 79866, k_Lean_off = 79882.
- (a) NEE variance-reduction per sample ≈ 79866/4061 ≈ **20x** (both backends).
  Low-spp MSE is inflated by tone-map effects (k drifts 1312→4236 on,
  19975→75807 off from 1 to 256 spp), hence the high-spp-tail fit.
- (b) NEE per-sample cost: C **1.7–1.8x** (bench ratio 7.30/4.33 = 1.69;
  quality 256-spp means 0.874/0.474 = 1.84). Lean **1.7–2.3x** (bench means
  1.57/0.93 = 1.68; quality 2.13x mean... [2.93/1.26]; noisy, machine-loaded).
- (c) Equal-MSE speedup of NEE: C ≈ 19.7/1.7–1.8 ≈ **11x**;
  Lean ≈ 19.7/1.7–2.3 ≈ **8–12x**.
- (d) Equal-MSE speedup vs Lean-without-NEE: Lean+NEE ≈ **8–12x** (same as c);
  C+NEE ≈ **7–14x** (quality-table point 13.6x, bench point 7.1x — spread is
  Lean_noNEE backend-speed noise, not estimator noise).
- The original `Render` renderer uses a different scene (huge-sphere Cornell box
  vs the flat-primitive `cornell`), so it cannot be MSE-compared; only its raw
  ~0.2–1.0 Msamples/s is quoted for context (it is single-threaded and boxed).

## What I could not finish / open problems

- Metal backend untested at runtime (no GPU here); `--no-nee` plumbing for Metal
  is implemented and builds but never executed.
- Unbiasedness is NOT clean: NEE-off converges to a mean ~2.7 8-bit levels
  (~3.8% linear, unsaturated pixels) below NEE-on, stable from 1024 to 16384 spp
  with uniform spatial distribution (no leak cluster near light/mirror) and
  C–Lean agreement to 0.01%. Both estimators verify by hand; the `exactly_once`
  proof covers the on-mode flag logic. Suspects: NEE weight constant vs BSDF
  counting in an unexamined corner, or tone-map/clamp Jensen residuals — needs a
  linear-radiance comparison harness as follow-up. Do not treat on/off as
  interchangeable past ~2% until resolved.
