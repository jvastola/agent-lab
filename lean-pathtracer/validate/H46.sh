#!/bin/bash
# H46: temporal reprojection under camera motion (see hypotheses/H46.md).
# Exit 0 iff `pathtracer reproject` passes on both scenes in this run and `check` passes.
cd "$(dirname "$0")/.." || exit 3
B=.lake/build/bin/pathtracer
out=$($B reproject 320 180 2>&1); code=$?
echo "$out" | grep -q "no Metal device" && { echo "H46 RESULT metric=none threshold=needs-gpu"; exit 2; }
echo "$out" | grep -E "^(PASS|FAIL)" >&2
sum=$(echo "$out" | grep -E "^(PASS|FAIL)" | sed -E 's/^(PASS|FAIL) +([a-z]+): mean rmse reset ([0-9.]+) reproj ([0-9.]+) ratio ([0-9.]+)x.*worst tile reset ([0-9.]+) reproj ([0-9.]+).*overhead (-?[0-9.]+).*/\2:ratio=\5,tile=\6->\7,ovh=\8ms/' | tr '\n' ' ')
$B check 160 90 64 >/dev/null 2>&1 || { echo "H46 RESULT metric=check-failed ${sum}threshold=check-pass"; exit 1; }
echo "H46 RESULT metric=${sum}threshold=ratio>=1.5,tile<=1.2x,overhead<=1ms"
[ $code -eq 0 ] && exit 0 || exit 1
