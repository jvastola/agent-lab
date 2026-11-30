#!/bin/bash
# H49: analytic unshadowed disk lighting + stochastic shadow ratio (C backend).
# Contract: one summary line "H49 RESULT ...", exit 0 iff acceptance met,
# exit 1 iff not met, 2 iff cannot run here, 3 = broken test.
cd "$(dirname "$0")/.." || exit 3
mkdir -p validate/results
lake build >/dev/null 2>&1 || { echo "lake build failed"; exit 3; }
cc -O2 -o validate/results/h49_unit native/test_analytic.c -lm 2>/dev/null || exit 3
./validate/results/h49_unit > validate/results/H49-unit.log 2>&1 || { tail -15 validate/results/H49-unit.log; exit 3; }
out=$(.lake/build/bin/pathtracer h49 320 180 2>&1)
code=$?
echo "$out" > validate/results/H49.log
echo "$out"
echo "$out" | grep -c "^H49 RESULT" | grep -q "^1$" || exit 3
[ $code -eq 0 ] && exit 0 || exit 1
