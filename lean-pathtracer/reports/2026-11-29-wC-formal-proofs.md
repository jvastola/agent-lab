# Worker wC report (H58 + H77–H84)

## What changed
Pure-Lean formalization (no renderer/GPU touch):
- `PathTracer/Formal/NumAbs.lean` (new): shared ordered numeric abstraction (`T`, `zero/one/add/mul/neg/div/le` + only the laws used). Interface fields `dotsub` (dot distributivity), `cs` (squared Cauchy–Schwarz), `sq_le` (root-free bound `a²≤b²,0≤b ⇒ -b≤a`) documented as standard Q/R consequences; no global `axiom`s.
- `PathTracer/Formal/LodCut.lean` (new): abstract LOD DAG (`err/parent/groupOf`), cut rule Prop `selected` + Bool `selectedB` with `selectedB_spec`, chains `IsChain`/`isChainB` + spec, monotone `MonoOn`/`monoOnB` + spec, `countSelected` (fixed `G` recursion), `checkChain`/`checkExactCover`, `mono_cons_le`, main `exact_cover` (witness + uniqueness, no `ExistsUnique` notation), 3-level `exampleDAG`/`exampleChains`/`exampleTau`/`mutatedDAG`, `example_chains_ok`/`example_mid_ok`/`mutated_chains_bad` (all `by decide`), `example_exact` (general theorem applied to all 4 chains via Bool specs), minimized `badDAG` + `badDAG_chain`/`badDAG_overlap`/`badDAG_not_mono`.
- `PathTracer/Formal/Culling.lean` (new): `side`, 12-step `add_rearr`, `side_eq` (plane-side decomposition via `dotsub`), `cull` (sphere-outside ⇒ all inside points outside via `cs`+`sq_le`+`add_le_add`).
- `PathTracer/Formal/Restir.lean` (new): `wsum`/`wdiv` (custom recursions), `wsum_div` (via `div_add`), `mis_sum_one` (via `div_self`).
- `PathTracer/Formal.lean` (new): aggregator importing all four.
- `PathTracer/App.lean`: one additive line `import PathTracer.Formal` so `lake build` checks proofs.
- `validate/H58Runner.lean` (new): prints `example=true mutated=false`.
- `validate/H58.sh` (new, executable): exit 0 iff build passes, no-sorry grep clean, all 17 named theorems exist with no `sorryAx`, runner output matches.
- `hypotheses/H58.md`: Status IMPLEMENTED, Results filled (sandbox).
- `hypotheses/registry.tsv`: H58 → IMPLEMENTED; added H77–H84 PROPOSED rows.
- `hypotheses/H77.md`…`H84.md` (new, PROPOSED): export-DAG check, meshlet pre-pass, MIS assert, visibility buffer, CPU rasterizer, coarse-secondary bias, streaming, MetalFX upscale.
- Deleted stray untracked `probe5.lean`.

## Commands run (sandbox)
- `/Users/jv/.elan/toolchains/leanprover--lean4---v4.36.0/bin/lean PathTracer/Formal/LodCut.lean` → clean (exit 0, no output) after fixes.
- `lake build` → `Build completed successfully (46 jobs)`.
- `bash validate/H58.sh` → `H58 RESULT metric=example-true-mutated-false threshold=exact-cover-holds`, exit 0.
- `lake env lean --run validate/H58Runner.lean` → `example=true mutated=false`.
- `grep -rEn '\b(sorry|admit|partial|unsafe)\b' PathTracer/Formal/` → 0 matches.
- `#print axioms` (via script): no `sorryAx`; `exact_cover`/`example_exact` `[propext, Classical.choice, Quot.sound]`; 8 theorems `[propext]`; 7 theorems no axioms (list in H58.md).
- `.lake/build/bin/pathtracer check --no-metal` (default 320x180 SPP256, sandbox with other workers active) → exit 0, `all backends agree`: cornell/default mse 0.12 maxdiff 0.12; cornell/mirror-floor mse 0.12 maxdiff 0.11; showcase/default mse 0.28 maxdiff 0.15; showcase/mirror-floor mse 0.24 maxdiff 0.16 (tol 1.5). Reduced `check 80 45 16 --no-metal` → PASS (mse 1.55/0.55/0.04/0.27, maxdiff 0.18/0.19/0.02/0.11).
- Perf A/B: N/A (proof-only; no runtime path touched, no benchmark needed; interleaved-bench requirement does not apply).

## What could not be done
- No Metal GPU in sandbox: full `pathtracer check` (with Metal) and H77–H84 GPU gates not runnable here; left PROPOSED for the GPU Mac run.
- H77–H84 are proposals only (main task done; implementations deferred as instructed).

## GPU validation run (exact steps, on the Mac)
1. `cd /Users/jv/projects/agent-lab/lean-pathtracer-workers/wC` (this directory).
2. `lake build` (must succeed).
3. `bash validate/H58.sh` → expect exit 0 and `H58 RESULT metric=example-true-mutated-false threshold=exact-cover-holds`.
4. `.lake/build/bin/pathtracer check` (full, with Metal) → expect `all backends agree`.
5. `.lake/build/bin/pathtracer check --no-metal` → expect PASS (parity with sandbox numbers above).
6. `bash validate/run_all.sh` → H58 row should read CONFIRMED; H77–H84 remain PROPOSED (no scripts yet, rows show BROKEN/missing — expected until implemented).
