#!/bin/bash
# H58: LOD DAG cut exact cover + culling + ReSTIR weights (Lean, no GPU needed).
# Contract: exit 0 iff lake build passes, no sorry/admit/partial/unsafe in
# PathTracer/Formal/, every named theorem exists with no sorryAx, and the
# checker runner prints "example=true mutated=false". Exit 2 only if the Lean
# toolchain is missing.
cd "$(dirname "$0")/.." || exit 3
if ! command -v lake >/dev/null 2>&1; then
  echo "H58 RESULT metric=toolchain-missing threshold=lean-required"
  exit 2
fi
if ! lake env lean --version >/dev/null 2>&1; then
  echo "H58 RESULT metric=toolchain-missing threshold=lean-required"
  exit 2
fi
fail() { echo "H58 RESULT metric=$1 threshold=$2"; exit 1; }
lake build >/tmp/h58_build.log 2>&1 || { cat /tmp/h58_build.log; fail build-failed lake-build-passes; }
if grep -rEn '\b(sorry|admit|partial|unsafe)\b' PathTracer/Formal/ >/tmp/h58_grep.log 2>&1; then
  cat /tmp/h58_grep.log
  fail sorry-found no-sorry-admit-partial-unsafe
fi
THEOREMS="LodDAG.exact_cover LodDAG.mono_cons_le LodDAG.selectedB_spec LodDAG.isChainB_spec LodDAG.monoOnB_spec example_chains_ok example_mid_ok mutated_chains_bad example_exact badDAG_chain badDAG_overlap badDAG_not_mono Culling.side_eq Culling.cull Culling.add_rearr Restir.wsum_div Restir.mis_sum_one"
for th in $THEOREMS; do
  short="${th##*.}"
  if ! grep -rq "theorem .*$short" PathTracer/Formal/; then
    echo "missing theorem $th"
    fail "missing-$short" theorem-exists
  fi
done
{
echo "import PathTracer.Formal"
echo "open PathTracer.Formal"
} >/tmp/h58_axioms_head.lean
{
cat /tmp/h58_axioms_head.lean
for th in $THEOREMS; do
  case "$th" in
    LodDAG.*) echo "#print axioms PathTracer.Formal.LodCut.$th" ;;
    Culling.*|Restir.*) echo "#print axioms PathTracer.Formal.$th" ;;
    *) echo "#print axioms PathTracer.Formal.LodCut.$th" ;;
  esac
done
} >/tmp/h58_axioms.lean
cp /tmp/h58_axioms.lean /tmp/h58_check_axioms_tmp.lean
if ! lake env lean /tmp/h58_axioms.lean >/tmp/h58_axioms.log 2>&1; then
  cat /tmp/h58_axioms.log
  fail axioms-check-failed no-sorryAx
fi
if grep -q "sorryAx" /tmp/h58_axioms.log; then
  cat /tmp/h58_axioms.log
  fail sorryAx-found no-sorryAx
fi
OUT="$(lake env lean --run validate/H58Runner.lean 2>/tmp/h58_runner.err)"
if [ "$OUT" != "example=true mutated=false" ]; then
  echo "runner output: $OUT"
  cat /tmp/h58_runner.err
  fail "runner-$OUT" "example=true mutated=false"
fi
echo "H58 RESULT metric=example-true-mutated-false threshold=exact-cover-holds"
exit 0
