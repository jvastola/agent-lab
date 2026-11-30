#!/bin/bash
# H47: rasterized G-buffer object IDs match the ray-cast baseline.
# Exit 0 iff match >= 99.9% on BOTH showcase and lights32 at 640x360.
# Exit 2 when no Metal device is available.
cd "$(dirname "$0")/.." || exit 3
lake build >/dev/null 2>&1 || { echo "H47 RESULT metric=build-failed threshold=99.9"; exit 3; }
if xcrun -sdk macosx metal -c native/raster.metal -o /tmp/raster_h47.air >/dev/null 2>&1; then
  echo "note: raster.metal offline compile OK" >&2
else
  echo "note: Metal Toolchain missing, skipping offline compile check" >&2
fi
out=$(timeout 570 .lake/build/bin/pathtracer raster 640 360 2>&1)
echo "$out"
if echo "$out" | grep -q NO_METAL; then
  echo "H47 RESULT metric=no-metal threshold=99.9"
  exit 2
fi
ms=$(echo "$out" | awk '/^raster scene=showcase /{for(i=1;i<=NF;i++) if($i~/^match=/){sub(/match=/,"",$i); print $i}}')
ml=$(echo "$out" | awk '/^raster scene=lights32 /{for(i=1;i<=NF;i++) if($i~/^match=/){sub(/match=/,"",$i); print $i}}')
if [ -z "$ms" ] || [ -z "$ml" ]; then
  echo "H47 RESULT metric=parse-failed threshold=99.9"
  exit 3
fi
metric=$(awk -v a="$ms" -v b="$ml" 'BEGIN{print (a<b)?a:b}')
echo "H47 RESULT metric=$metric threshold=99.9"
awk -v a="$ms" -v b="$ml" 'BEGIN{exit !((a>=99.9)&&(b>=99.9))}'
