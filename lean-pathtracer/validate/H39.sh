#!/bin/bash
# H39: coplanar light grid culling (C backend).
# Contract: one summary line "H39 RESULT ...", exit 0 iff acceptance met,
# exit 1 iff not met, 2 iff cannot run here, 3 = broken test.
cd "$(dirname "$0")/.." || exit 3
mkdir -p validate/results
lake build >/dev/null 2>&1 || { echo "lake build failed"; exit 3; }
out=$(.lake/build/bin/pathtracer h39 320 180 2>&1)
code=$?
echo "$out" > validate/results/H39.log
echo "$out"
echo "$out" | grep -c "^H39 RESULT" | grep -q "^1$" || exit 3
[ $code -eq 0 ] && exit 0 || exit 1
