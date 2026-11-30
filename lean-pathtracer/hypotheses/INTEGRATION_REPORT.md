# Integration report (2026-11-29)

Validated on the M1 GPU per `hypotheses/INTEGRATION.md`, order wC → wE → wB → wA → wD. Full
`pathtracer check` (Metal + C + Lean, both scenes) passed in the main tree after every merge.
Nothing committed. Worker patches saved in `../lean-pathtracer-workers/patches/`.

| Worker | Outcome | Hypotheses (main-tree validation) |
|---|---|---|
| wC | **Merged** (clean) | H58 **CONFIRMED**: LOD-cut exact-cover theorem + checker (accepts example DAG, rejects non-monotone mutation); culling and MIS-weight-sum proofs. Axioms: only propext/Classical.choice/Quot.sound. Note: proofs are over an abstract numeric interface (`NumAbs`) whose laws (incl. Cauchy-Schwarz) are structure fields, i.e. hypotheses, not proven for Float. |
| wE | **Merged** (registry hunk by hand) | H39 **CONFIRMED**: C light-grid culling, lights128 speedup 6.9x / 8.4x / 10.1x across runs, tile diff 0.0 (byte-identical). H49 **CONFIRMED**: analytic direct light, efficiency 3.16–3.39x on showcase, converged bias 0.22 (= NEE self-noise); lights32 only 1.5–1.6x. Opt-in, default off. Caveat: the shipped estimator is analytic × binary visibility of one sample plus stratified light choice, not the full Heitz ratio; bias is small but nonzero in penumbrae. |
| wB | **Merged** (C kernel hooks re-applied by hand around wE's culling) | H52 **CONFIRMED**: icosphere level 5 vs analytic sphere max tile diff 0.009, monotone; Lean `bvhWellFormed` checker with proven soundness, exported BVH well-formed. Meshes are C-backend only. |
| wA | **Not merged** | H47/H48 **INCONCLUSIVE**: the raster G-buffer is non-deterministic: 6 identical runs gave ID match 100/0/~1/100/0/0 %. Likely GPU synchronization / readback race in `native/raster.m`. `validate/H47.sh` passed on a lucky run, so single-run validation is not enough for GPU tests (see below). Timing when correct: raster vs ray-cast ratio 2.2 (15 prims) → 0.32 (1007 prims), which supports H48's direction but cannot count until H47 is deterministic. |
| wD | **Not merged** | H42 **REFUTED** (this implementation): ReSTIR spatial reuse k=5 on lights32 gives 0.83x efficiency vs RIS M=8 alone, converged worst-tile bias 6.19 levels (biased combination without MIS weights, as the worker documented). `check` unaffected (opt-in). |

Proposals added as PROPOSED: H61–H68 (wA), H69–H76 (wB), H77–H84 (wC), H85–H92 (wD),
H93–H100 (wE), plus the optics rows from `registry-optics.tsv` (H101+). Registry: 4 CONFIRMED,
1 REFUTED, 2 INCONCLUSIVE, 58 PROPOSED.

## Framework findings
- **Flaky GPU tests:** a single run can pass by luck (H47). Proposal: GPU validate scripts run
  ≥ 3 times and require every run to pass.
- **Offline Metal compiler** is missing on this Mac too (`xcodebuild -downloadComponent MetalToolchain`),
  so shader compile-checks fall back to runtime JIT.
- **Concurrent main-tree edits** (a separate Codex session: `Optics.lean` (not imported, does not
  compile), `optics` scene, `--depth` keys) were left in place; merges went around them.

## Needs a decision
1. wA: fix the raster readback race (then re-run H47/H48 ≥ 3 times) or drop it.
2. wD: redo spatial reuse with proper MIS weights (unbiased) or accept bias for the viewer only.
3. Commit the merged state (nothing is committed).
