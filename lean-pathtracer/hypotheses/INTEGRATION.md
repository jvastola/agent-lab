# Integration playbook (for whoever picks this up: Claude, Codex, or a human)

Five Codex workers were launched on 2026-11-29 in isolated copies:
`/Users/jv/projects/agent-lab/lean-pathtracer-workers/{wA,wB,wC,wD,wE}` (logs: `../wX.log`,
briefs: `wX/TASK.md`). Each copy is its own git repo whose first commit, "baseline snapshot", equals
the main tree at launch time.

| Worker | Hypotheses | Area | GPU needed to validate |
|---|---|---|---|
| wA | H47, H48 (+ proposals H61–H68) | Raster G-buffer, sphere impostors | yes |
| wB | H52 (+ H69–H76) | Triangle meshes + BVH (C backend), Lean BVH checker | no |
| wC | H58 (+ H77–H84) | Lean proofs: LOD cut exact cover, culling, MIS weights | no |
| wD | H42 (+ H85–H92) | ReSTIR spatial reuse (Metal) | yes |
| wE | H49, H39 (+ H93–H100) | Analytic direct light, light culling (C) | no |

## Steps

1. **Wait** until no `codex exec` process remains (`pgrep -f "codex exec"`).
2. **Per worker**, in order wC → wE → wB → wA → wD (least to most merge risk):
   1. Read `WORKER_REPORT.md` and `git -C wX log --oneline`. If nothing was committed beyond the
      baseline, record "no deliverable" in the registry notes and skip.
   2. **Validate in the worker copy, on the GPU Mac**: `cd wX && lake build && bash validate/run_all.sh`.
      Also run `pathtracer check` (full, with Metal) there. A worker whose `check` fails is not merged.
   3. Review the diff (`git -C wX diff <baseline>..HEAD -- . ':!TASK.md'`): no sorry/partial/unsafe,
      no edits outside the scope, `check` unaffected unless opt-in.
   4. **Merge** into the main tree: export the patch and apply from the agent-lab repo root with
      `git apply --directory=lean-pathtracer --reject --verbose`. **Check that hunks really
      applied** (a run from the wrong directory "skips" every file silently). Resolve `.rej` hunks
      by hand, then `lake build` and full `check` in the main tree.
   5. Update `hypotheses/registry.tsv` status from the **main-tree** validation result:
      CONFIRMED (exit 0) / REFUTED or PARTIAL (exit 1, with numbers) / SKIPPED (exit 2) / BROKEN.
      Copy `WORKER_REPORT.md` to `reports/2026-11-29-wX-*.md`.
3. Append a dated "Update" section to `SPEC.md` with the hypothesis table (ID, claim, result, numbers).
4. Write `hypotheses/INTEGRATION_REPORT.md`: per worker merged / partial / rejected, and why.
5. **Do not commit** unless the repo owner asked; leave a clear summary instead.

## Known pitfalls (learned this session)
- `git apply` from inside `lean-pathtracer/` silently skips every file: always use `--directory` from the repo root.
- Long single Metal dispatches trip the macOS GPU watchdog (black tiles): render in ≤ 64-spp chunks.
- Lean evaluates closed terms at init: benchmark inputs must depend on runtime values.
- Float literals inside recursive Lean functions get rebuilt with bignum math: hoist them to top-level `def`s.
- `codex exec`: `-s` conflicts with `--approve-for-me`; `-p meta` fails with a legacy `[profiles.meta]`
  in `~/.codex/config.toml`, so use `-m muse-spark-1.3-contributor -c 'model_provider="meta"'`.
