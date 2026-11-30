#!/bin/bash
# H119: Metal BVH speedup + identical images (3 runs, all must pass) + check with BVH on.
cd "$(dirname "$0")/.." || exit 3
B=.lake/build/bin/pathtracer
$B perf 640 360 2>&1 | grep -q "no Metal device" && { echo "H119 RESULT metric=none threshold=needs-gpu"; exit 2; }
fails=0; last=""
for i in 1 2 3; do
  out=$($B perf 640 360 2>&1); code=$?
  [ $code -ne 0 ] && fails=$((fails+1))
  last=$(echo "$out" | grep -E "lights128|spheres1000" | sed -E 's/.*\((.*)\): .*speedup ([0-9.]+)x.*/\1:\2x/' | tr '\n' ' ')
done
$B check 160 90 64 >/dev/null 2>&1 || { echo "H119 RESULT metric=check-failed threshold=check-pass"; exit 1; }
echo "H119 RESULT metric=fails=$fails/3 ${last}threshold=speedup>=5-large,>=0.8-small,tile<=0.1"
[ $fails -eq 0 ] && exit 0 || exit 1
