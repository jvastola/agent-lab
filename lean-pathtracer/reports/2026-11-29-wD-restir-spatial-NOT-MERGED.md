# Worker report: wD — H42 ReSTIR spatial reuse (Metal)

## What changed
- `native/kernel.metal` (+278 lines, appended; `trace` untouched): `Resv` struct and two
  new kernels. `tracePass1` finds the primary hit (mirrors followed exactly as in `trace`,
  same s=0 primary-ray stream) and writes one RIS reservoir per pixel (exact H35 math).
  `traceSpatial` is a full copy of `trace` whose FIRST diffuse vertex merges self +
  k=`u.spatial` random neighbor reservoirs (uniform offsets in [-20,+20]px, clamped;
  rejected unless normal·normal > 0.9 and |depth_n-depth_c|/depth_c <= 10%), streaming
  resample by source weight sums, then ONE shadow ray; deeper bounces are today's path.
  Documented as the common BIASED variant (no pairwise MIS weights; final estimator
  re-evaluates the target at the current pixel). Rationale in `hypotheses/H42.md`.
- `native/metal_backend.m`: `g_resv` buffer (48 B/px, `MTLResourceStorageModePrivate`),
  `tracePass1`/`traceSpatial` pipelines; `mb_render` runs pass1+pass2 iff
  `g_spatial != 0 && g_ris != 0`, else exactly today's single-`trace` dispatch.
  `u.spatial = 0` output is bit-identical (same kernel, same dispatch).
- `native/metal_backend.h`: documents the two-pass behavior.
- `PathTracer/App.lean` (`restir` only, +3/-2 lines): rows
  `(ris,spatial)` = (0,0),(4,0),(8,0),(16,0),(8,5),(8,10) per scene; efficiency and
  converged-bias columns unchanged. No Lean theorems added/changed (no new axioms;
  nothing to `#print axioms` — harness-only change, `lake build` is the gate).
- `hypotheses/H42.md`: filled from TEMPLATE; acceptance rule fixed BEFORE any run
  (efficiency ratio >= 1.5 on lights32 for spatial k=5 vs RIS M=8, converged worst-tile
  bias <= 1.5 levels).
- `hypotheses/registry.tsv`: H42 PROPOSED -> IMPLEMENTED; added H85-H92 (PROPOSED).
- `hypotheses/H85.md`..`H92.md`: 8 new PROPOSED hypotheses in the reserved range.
- `validate/H42.sh`: exit 2 without Metal; on GPU runs `restir 320 180`, parses the
  lights32 `RIS M=8` vs `RIS M=8 spatial 5` rows, exits 0 iff ratio >= 1.5 and tile <= 1.5.
- Viewer: left at spatial 0 (may enable later via `metalSetOptions`; `sdl-host` already
  forwards the spatial field, no change needed).

## Commands run (sandbox; label: sandbox)
- `lake build` -> success (31 jobs). One warning fixed (`MTLStorageModePrivate` ->
  `MTLResourceStorageModePrivate`, matching the existing `g_accum` line).
- `xcrun -sdk macosx metal -c native/kernel.metal -o /tmp/x.air` -> FAILED:
  `cannot execute tool 'metal' due to missing Metal Toolchain` (sandbox has no Metal
  toolchain/GPU). Mitigation: new kernels reviewed line-by-line against `trace` idioms
  (copied RIS/uniform blocks diffed identical modulo one comment); real compile happens
  on the GPU Mac via `lake build` JIT + `validate/H42.sh`.
- `.lake/build/bin/pathtracer check --no-metal` -> (result below; run 18:37 PST).
- `validate/H42.sh` dry-run in sandbox -> exit 2 with `H42 RESULT skipped=no-metal ...`
  (expected; probe `shot` fails with no Metal device).

## Raw results (sandbox; all sandbox-contended, other CPU-heavy agents concurrent)
- `lake build`: success, 31 jobs, no warnings (after one enum-spelling fix).
- `pathtracer check --no-metal` (320x180 @256spp, final code): ALL PASS —
  cornell/default mse 0.12 tile 0.12; cornell/mirror-floor mse 0.12 tile 0.11;
  showcase/default mse 0.28 tile 0.15; showcase/mirror-floor mse 0.24 tile 0.16
  (worst 0.16 << tol 1.5). C and Metal... (Metal skipped, no device); C/Lean untouched.
- Tiny sanity `check 80 45 8 --no-metal`: all PASS (worst tile 0.29).
- `validate/H42.sh` in sandbox: `H42 RESULT skipped=no-metal
  threshold=eff-ratio>=1.5,tiles<=1.5`, exit 2 (correctly skips; probe `shot` fails
  with no Metal device). Parse logic verified against synthetic harness output.
- No GPU numbers are claimed from the sandbox. GPU validation numbers are the only
  ones that count for H42.

## What I could not do
- GPU validation (no Metal device in sandbox): efficiency ratio, converged bias, and the
  offline `metal` compile-check all require the real Mac.
- Interleaved GPU A/B timing (same reason); the harness does 20-frame timing averages
  per row and compares time-adjacent rows to cancel clock drift (±20% caveat stands).

## Exact steps for the GPU validation run
1. `cd /Users/jv/projects/agent-lab/lean-pathtracer-workers/wD` (this directory).
2. `git log --oneline -1` should show the wD H42 commit; `git status --short` clean.
3. `lake build` (must succeed; this JIT-compiles `tracePass1`/`traceSpatial` — any syntax
   error fails here first via `mb_init` at runtime).
4. `xcrun -sdk macosx metal -c native/kernel.metal -o /tmp/x.air` (offline syntax check).
5. `.lake/build/bin/pathtracer check` (full, incl. Metal) — must still pass.
6. `.lake/build/bin/pathtracer restir 640 360` (eyeball: spatial rows print efficiency
   and converged worst tile).
7. `bash validate/H42.sh; echo $?` — expect `H42 RESULT ratio=... tile=... ...` + exit 0.
   On success, update `hypotheses/H42.md` (Status CONFIRMED + GPU numbers) and
   `hypotheses/registry.tsv` (IMPLEMENTED -> CONFIRMED) in the validation commit.
8. `bash validate/run_all.sh` for the full table.
