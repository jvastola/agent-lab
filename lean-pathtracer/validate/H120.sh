#!/bin/bash
# H120: demo mode. Build passes, correctness gate passes, and demo-selftest passes 3 runs in a row
# (every demo scene renders with image mean > 5 levels through the viewer's switch path).
cd "$(dirname "$0")/.." || exit 3
B=.lake/build/bin/pathtracer
lake build >/dev/null 2>&1 || { echo "H120 RESULT metric=build=fail threshold=lake-build+check+selftest-3x"; exit 1; }
out=$($B demo-selftest 2>&1); code=$?
echo "$out" | grep -q "no Metal" && { echo "H120 RESULT metric=none threshold=needs-gpu"; exit 2; }
$B check 160 90 64 >/dev/null 2>&1 || { echo "H120 RESULT metric=check=fail threshold=check-pass"; exit 1; }
fails=0; minmean=999; runs=""
for i in 1 2 3; do
  if [ $i -gt 1 ]; then out=$($B demo-selftest 2>&1); code=$?; fi
  runs="$runs $code"
  [ $code -ne 0 ] && fails=$((fails+1))
  m=$(echo "$out" | grep -o "mean=[0-9.]*" | sed 's/mean=//' | sort -n | head -1)
  [ -n "$m" ] && minmean=$(echo "$m $minmean" | awk '{print ($1<$2)?$1:$2}')
done
echo "H120 RESULT metric=selftest_exit=[$runs ] min_mean=$minmean threshold=build+check+every-scene-mean>5-3runs"
[ $fails -eq 0 ] && exit 0 || exit 1
