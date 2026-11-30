#!/bin/bash
# H48: raster primary pass cheaper than ray-cast at ~1000 prims and scales better.
# Exit 0 iff (a) raster_ms <= ray_ms for spheres1000 AND
# (b) ratio(spheres1000) < ratio(showcase), from 5 interleaved rounds each.
# Exit 2 when no Metal device is available.
cd "$(dirname "$0")/.." || exit 3
lake build >/dev/null 2>&1 || { echo "H48 RESULT metric=build-failed threshold=raster<=ray-at-1000-and-ratio-falls"; exit 3; }
out=$(timeout 570 .lake/build/bin/pathtracer raster 640 360 2>&1)
echo "$out"
if echo "$out" | grep -q NO_METAL; then
  echo "H48 RESULT metric=no-metal threshold=raster<=ray-at-1000-and-ratio-falls"
  exit 2
fi
get() { echo "$out" | awk -v s="$1" -v f="$2" '$1=="timing" && $2==("scene="s){for(i=1;i<=NF;i++) if($i~("^"f"=")){sub(f"=","",$i); print $i}}'; }
rr=$(get spheres1000 raster_ms); cr=$(get spheres1000 ray_ms)
rs=$(get showcase raster_ms); cs=$(get showcase ray_ms)
if [ -z "$rr" ] || [ -z "$cr" ] || [ -z "$rs" ] || [ -z "$cs" ]; then
  echo "H48 RESULT metric=parse-failed threshold=raster<=ray-at-1000-and-ratio-falls"
  exit 3
fi
ratio1000=$(awk -v a="$rr" -v b="$cr" 'BEGIN{print (b>0)?a/b:0}')
ratio15=$(awk -v a="$rs" -v b="$cs" 'BEGIN{print (b>0)?a/b:0}')
echo "H48 RESULT metric=raster1000=${rr}ms-vs-ray1000=${cr}ms-ratio1000=${ratio1000}-ratio15=${ratio15} threshold=raster<=ray-at-1000-and-ratio-falls"
awk -v a="$rr" -v b="$cr" -v q1="$ratio1000" -v q0="$ratio15" 'BEGIN{exit !((a<=b)&&(q1<q0))}'
