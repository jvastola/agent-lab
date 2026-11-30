#!/bin/bash
# H121: Metal coplanar light grid (port of H39). Contract: one summary line "H121 RESULT ...",
# exit 0 iff acceptance met, exit 1 iff not met, exit 2 iff cannot run here, 3 = broken test.
# Acceptance (hypotheses/H121.md): lights128 speedup >= 2.0, lights32 >= 1.3, worst tile <= 0.1,
# and `pathtracer check 160 90 64` passes.
cd "$(dirname "$0")/.." || exit 3
mkdir -p validate/results
lake build >/dev/null 2>&1 || { echo "lake build failed"; exit 3; }
B=.lake/build/bin/pathtracer
out=$($B h121 640 360 2>&1)
code=$?
echo "$out" > validate/results/H121.log
echo "$out" | grep -q "no Metal device" && { echo "H121 RESULT metric=none threshold=needs-gpu"; exit 2; }
echo "$out" | grep -c "^H121 RESULT" | grep -q "^1$" || { echo "$out"; exit 3; }
$B check 160 90 64 >/dev/null 2>&1 && chk=pass || chk=fail
line=$(echo "$out" | grep "^H121 RESULT")
echo "H121 RESULT ${line#H121 RESULT } check=$chk"
[ "$chk" = pass ] || exit 1
[ $code -eq 0 ] && exit 0 || exit 1
