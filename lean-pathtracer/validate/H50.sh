#!/bin/bash
# H50: MetalFX spatial/temporal upscaling vs native at equal ray budget (see hypotheses/H50.md).
# Contract: one summary line "H50 RESULT ...", exit 0 met / 1 not met / 2 cannot run.
cd "$(dirname "$0")/.." || exit 3
mkdir -p validate/results
lake build >/dev/null 2>&1 || { echo "lake build failed"; exit 3; }
.lake/build/bin/pathtracer check 160 90 64 > validate/results/H50-check.log 2>&1 || { echo "H50 RESULT check=fail"; exit 3; }
out=$(.lake/build/bin/pathtracer upscale 640 360 --rounds 1 2>&1)
code=$?
echo "$out" > validate/results/H50.log
echo "$out" | grep -c "^H50 RESULT" | grep -q "^1$" || exit 3
echo "$out" | grep "^H50 RESULT"
exit $code
