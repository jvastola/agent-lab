# Worker report — wB, H52 triangle-mesh foundation (C backend)

## What changed

- `native/mesh.h`, `native/mesh.c` (new): single mesh slot (vertex + index +
  optional per-vertex normals + diffuse color + mirror flag), binned-SAH BVH
  build (`mesh_build`, 16 bins, leaf 4), Moller-Trumbore closest-hit
  (`mesh_hit`, smooth-normal interpolation with face-normal fallback), any-hit
  shadow test (`mesh_occluded`), 10-float/node export (`mesh_export`: mn xyz,
  mx xyz, left, right, start, count; leaf iff left < 0). No debug prints, no
  dead counters in the final code.
- `native/native.m`: `c_pixel` tests the mesh BVH for closest hit (mesh win =
  `bk -2`, fixing an earlier `bk < 0` miss-classification bug) and shadow rays
  (`mesh_occluded`); `cInit` clears the mesh slot so analytic-only behavior is
  the default; FFI wrappers `pt_mesh_set/build/clear/stats/nodes`.
- `PathTracer/Mesh.lean` (new, module + namespace `PathTracer.Search` — note:
  both are `Mesh`, not `Search`): icosphere soup generator with proven count,
  `tessShowcase` scene variant (showcase minus the green ball (76,10,42) r=10),
  FFI bindings, Lean BVH validator `bvhWellFormed` with proven soundness
  lemmas, and the `h52` convergence harness (NEE-off gated levels 1-5, plus a
  report-only NEE-on L5 spot check).
- `PathTracer/Scene.lean`: `showcase` factored into `showcaseRows` (shared with
  the mesh variant) + `showcase`; pixel-identical by construction.
- `Main.lean`: additive `h52 [W H SPP]` subcommand only.
- `lakefile.lean`: `mesh.c`/`mesh.h` added as `native.o` deps (same translation
  unit via `#include`, no link change).
- `hypotheses/H52.md` (filled, IMPLEMENTED), `validate/H52.sh` (new,
  executable), `hypotheses/registry.tsv` (H52 → IMPLEMENTED; H69–H76 added as
  PROPOSED), `hypotheses/H69.md`…`H76.md` (new PROPOSED follow-ups).
- Deleted development strays: `DbgDump.lean`, `dbg_*.ppm`, `dbg_*.png`.

## Proven vs checked (exact statement)

Proven (axiom-free): `icosSoup_length` (soup at level n has 20*4^n tris),
`boxSubsetB_true`, `checkNode_true`, `checkAllFrom_sound`, `checkLinks_sound`
(passing link check ⇒ every internal node's children are in-bounds with
contained boxes), `tilesFrom_cover` / `tilesFrom_lower` / `tilesFrom_unique`,
`bvhWellFormed_cover` / `bvhWellFormed_unique` (passing validator ⇒ every
triangle index is covered by exactly one leaf). Checked, not proven: numeric
float-containment values, the float→index roundtrip in `parseNodes`, C-side
facts (build terminates, traversal visits every candidate) — these run as
executable checks inside `h52`.

## Commands run and raw results (sandbox Mac, no Metal/GPU, 2026-11-29)

- `lake build` → success (only warning: unused `r` in `soupToBuffers`, line 142).
- `pathtracer h52 160 90 64` (three runs; tile values deterministic across runs):
  - L1 80 tris tile 1.342448, L2 320 tile 1.180990, L3 1280 tile 0.601562,
    L4 5120 tile 0.114583, L5 20480 tile 0.009115 — monotone, L5 ≤ 1.5,
    wellformed=true at all levels.
  - Build ms (varies with sandbox load): L1 ~0.04, L2 ~0.2, L3 0.8–1.2,
    L4 3.6–4.4, L5 12.9–17.6.
  - A/B render ms (3 interleaved rounds): analytic 123–159 vs mesh-L5 156–251
    (~1.2–1.6x mesh overhead, sandbox).
  - NEE-on L5 spot (report-only): tile 2.802083 — stalls as predicted (model
    difference: inscribed mesh casts a shadow crescent the analytic sphere does
    not), independent of spp and subdivision (incl. L6 = 81920 tris during
    development). Excluded from the gate by design.
- `bash validate/H52.sh` → exit 0:
  `H52 RESULT maxTileL5=0.009115 monotone=true wellformed=true
  analyticMs=#[123, 138, 130] meshL5Ms=#[156, 175, 164] threshold=mono+0.2,<=1.5`
- `pathtracer check 160 90 64 --no-metal` → all four scenes PASS
  (max tile-mean diff 0.15–0.25 vs tol 1.5; C vs Lean agreement unchanged).
- `grep sorry|admit|partial|unsafe` over `PathTracer/Mesh.lean`, `Main.lean`,
  `native/mesh.c`, `native/mesh.h` → clean.
- `#print axioms` for all 13 new theorems (single-unit source elaboration via
  stdin; see note below):
  `splitTri_length: [propext, Classical.choice, Quot.sound]`,
  `length_flatMap_all4: [propext, Quot.sound]`, and the other 11
  (`subdivSoup_length`, `icosSoup_length`, `boxSubsetB_true`, `checkNode_true`,
  `checkAllFrom_sound`, `checkLinks_sound`, `tilesFrom_cover`,
  `tilesFrom_lower`, `tilesFrom_unique`, `bvhWellFormed_cover`,
  `bvhWellFormed_unique`): all `[propext, Classical.choice, Quot.sound]`.
  No `sorryAx`, no new axioms.

## What I could not do / anomalies

- No GPU/Metal validation in this sandbox (no Metal device, no display).
  `validate/H52.sh` needs no GPU and passed here; `run_all.sh` and any
  Metal-path confirmation must run on the real Mac.
- A default-dims `check --no-metal` (320x180x256) exceeded the ~10 s command
  window; the gate evidence is the 160x90x64 run above (same code path — the
  mesh slot is empty during `check`, and `mesh_hit`/`mesh_occluded` short-circuit
  on no-mesh, as the passing run proves).
- `lake env lean <scratch>` could not see `PathTracer.Search` exports (import
  succeeds, environment shows zero `PathTracer.Search` constants), so the
  axioms audit was done by elaborating the module source as a single stdin unit
  with `#print axioms` probes placed before `end PathTracer.Search` (post-`end`
  qualified references also fail in that context, while pre-`end` checks of the
  same names succeed — same-session deterministic behavior, cause undetermined;
  possibly stale-artifact interference from concurrent agents sharing this
  tree). The `lake build` itself is green and the linked binary behaves per the
  current source, so this affects only the audit harness, not the deliverable.
- Other agents share this directory and machine: files were observed changing
  underfoot once; final state was re-verified (status + rebuild + behavior)
  before committing. Timings are labeled sandbox throughout.

## Exact GPU validation steps (real Mac)

1. `cd` to this directory; `lake build` (must succeed, no new warnings).
2. `bash validate/H52.sh` → expect exit 0 and one
   `H52 RESULT maxTileL5=… monotone=true wellformed=true …` line.
3. `bash validate/run_all.sh` → expect H52 CONFIRMED; full table in
   `validate/results/`.
4. `pathtracer check` (full, with Metal) → all backends agree (mesh path is
   opt-in and off by default; analytic paths untouched).
