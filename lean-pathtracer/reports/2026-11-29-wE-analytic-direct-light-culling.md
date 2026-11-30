# Worker wE report — H49 (analytic direct) + H39 (light culling), C backend

Sandbox has no Metal GPU and no display. All numbers below are sandbox CPU
numbers (shared machine, other agents' loads running); A/B comparisons are
interleaved in one process. GPU validation must rerun `validate/H49.sh` and
`validate/H39.sh` on the real Mac (scripts exit 2 without Metal only where
the Metal path is required; these two are CPU-only).

## What changed
- `native/analytic_light.h` (new): exact polygonal-irradiance edge-sum
  `h49_disk_G` for the area-matched regular octagon (Van Oosterom-Strackee /
  Snyder 1996 form). Returns E/Le in area units, or -1 on horizon fail.
- `native/native.m`: `g_analytic` + `g_cull` flags (both default OFF;
  `check` with default flags is unaffected), `pt_c_set_analytic/cull` FFI.
  H49: same disk point / shadow ray as NEE, analytic `G/pi` weight swap
  (K=1 ratio = binary visibility), classic fallback on G<0; stratified
  light pick with per-pixel phase `pcg(pix ^ pcg(seed + accum*7919))` and
  strided round-robin `(off + s*S) % nl`, gcd(S,nl)=1 (a per-sample phase
  does NOT stratify — it just permutes a uniform pick; a contiguous block
  samples a correlated position/hue cluster on many-light scenes).
  H39: coplanar-light grid (plane
  test + uniform 2D lookup, candidates verified with identical `c_isect`).
- `native/test_analytic.c` (new): G vs 2M-sample MC unit test.
- `PathTracer/Analytic.lean` (new): `shadowRatio` + 3 sorry-free theorems
  (`shadowRatio_self/zero_num/nonneg`); axioms checked: only
  `[propext, Classical.choice, Quot.sound]`.
- `PathTracer/AnalyticBench.lean` (new): `directBench` (H49), `lightBench`
  (H39); `Main.lean`: additive `h49`/`h39` subcommands; `lakefile.lean`
  tracks `analytic_light.h`.
- `hypotheses/H49.md`, `hypotheses/H39.md`: filled, Status IMPLEMENTED,
  acceptance rules fixed before measuring (never edited after).
- `hypotheses/H93-H100.md`: 8 new PROPOSED hypotheses + registry rows.
- `validate/H49.sh`, `validate/H39.sh`: contract scripts (one RESULT line,
  exit 0/1/2/3).

## Design history (important)
First attempt (exhaustive-over-lights, K=4/1) FAILED: 4-18x per-sample cost
(12 shadow rays/bounce on showcase) for ~2x variance win (eff ~0.3).
Second attempt (same-sample weight swap, random pick) reached cost parity
but eff ~0.95: point-noise removal alone is not enough. Final design adds
light cycling to remove light-choice variance at zero extra rays.

## Raw results
Official sandbox runs (this session, final binary; mse bit-stable across
reruns, timings vary with machine load — A/B interleaved):
- H39 (`validate/H39.sh` exit 0; 320x180 depth 5): lights8 speedup 1.38 /
  tilediff 0.0; lights32 speedup 2.36 / 0.0; lights128 speedup 8.39 / 0.0
  (off ms 123.36/127.17/136.50/138.29, on ms 14.15/15.23/15.91/17.35).
- H49 (`validate/H49.sh` exit 0; 320x180 depth 1, ref = converged NEE):
  showcase rounds NEE mse 78.63/75.75/74.55 @8spp vs ANA mse
  22.03/22.80/23.00 @6spp (equal time), eff-ratio 3.15/3.05/2.35,
  gmean-eff 2.83 (gate >= 2.0), bias-tile 0.22 (gate <= 1.5, nee-self 0.22).
  lights32 (reported): NEE ~294-305 @8spp vs ANA ~191-203 @7spp,
  gmean-eff 1.50, bias-tile 0.41 (nee-self 0.47).
  Full-coverage probe: lights32 ANA @32spp mse ~10 vs NEE-8spp ~330.
- Unit test: max rel err 0.07% over 10 configs, `H49-UNIT OK`.
- `pathtracer check --no-metal 320 180 256`: all backends agree (see log).

## What I could not do
- No Metal GPU in sandbox: `kernel.metal` untouched (C-only feature);
  offline `xcrun` compile check of Metal not needed (no Metal edits).
- Stray background jobs from earlier in the session could not be killed
  (`killall`/`ps` not permitted); timing runs were repeated after they
  drained where needed.

## GPU validation steps (real Mac)
1. `git log` to confirm this commit; `lake build`.
2. `cc -O2 -o /tmp/h49_unit native/test_analytic.c -lm && /tmp/h49_unit`
   (expect `H49-UNIT OK`).
3. `.lake/build/bin/pathtracer check` (full, incl. Metal) — must pass.
4. `bash validate/H39.sh` → expect `H39 RESULT speedup>=2.0 tilediff<=0.1`,
   exit 0. `bash validate/H49.sh` → expect `H49 RESULT eff>=2.0 bias<=1.5`,
   exit 0.
5. On pass, flip registry H49/H39 rows to CONFIRMED (only the GPU run may).
