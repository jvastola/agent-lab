# Hypothesis framework

Every performance or quality claim in this project is a hypothesis with a **numeric prediction**, a
**reproducible test**, and an **acceptance rule decided before the result is known**. Workers
(human or agent) implement; validation re-runs the tests on the real machine (M1 with Metal GPU),
because agent sandboxes have no GPU.

## Lifecycle

`PROPOSED` → `IMPLEMENTED` (code + test exist, not yet run where it counts) →
`CONFIRMED` / `REFUTED` / `PARTIAL` / `INCONCLUSIVE` (after `validate/run_all.sh` on the GPU Mac).
A hypothesis is only CONFIRMED by the validation run, never by the implementer's own claim.

## Files

- `hypotheses/registry.tsv`: one row per hypothesis: id, title, owner, status, needs_gpu, validate script.
- `hypotheses/Hxx.md`: one per hypothesis, from `TEMPLATE.md`.
- `validate/Hxx.sh`: the executable test. Contract:
  - Run from the project root after `lake build`; deterministic seeds; finish in < 10 minutes.
  - Print exactly one summary line: `Hxx RESULT metric=<value> threshold=<rule>`.
  - Exit code: **0** acceptance met · **1** acceptance not met · **2** cannot run here (e.g. no
    Metal device, missing input) · anything else = broken test.
- `validate/run_all.sh`: runs every `validate/H*.sh`, logs to `validate/results/`, prints a table.

## Rules that keep results honest

1. The acceptance rule is written in `Hxx.md` **before** running the test, and is not edited after.
2. Correctness gates come first: any change to a renderer must keep `pathtracer check` passing
   (or explain, in the hypothesis file, why the change is opt-in and excluded from `check`).
3. Timings: report every raw number; compare A/B interleaved (≥ 3 rounds); note machine load.
4. Bias and variance are reported separately (converged tile-mean error vs rmse at fixed spp).
5. Lean claims are accepted only if `lake build` passes with no `sorry`, `admit`, `partial` or
   `unsafe` in the relevant files, and no new axioms (`#print axioms` on the theorem).
