#!/bin/bash
# Run every hypothesis test and print a status table. Run from the project root on the GPU Mac.
cd "$(dirname "$0")/.." || exit 3
mkdir -p validate/results
lake build >/dev/null 2>&1 || { echo "lake build failed"; exit 3; }
printf "%-6s %-12s %s\n" "ID" "STATUS" "SUMMARY"
for t in validate/H*.sh; do
  [ -e "$t" ] || continue
  id=$(basename "$t" .sh)
  log="validate/results/$id.log"
  timeout 900 bash "$t" > "$log" 2>&1
  code=$?
  case $code in
    0) st="CONFIRMED" ;; 1) st="NOT-MET" ;; 2) st="SKIPPED" ;; 124) st="TIMEOUT" ;; *) st="BROKEN($code)" ;;
  esac
  printf "%-6s %-12s %s\n" "$id" "$st" "$(grep -m1 "^$id RESULT" "$log")"
done
