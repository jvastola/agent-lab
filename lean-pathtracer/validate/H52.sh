#!/bin/bash
# H52: tessellated-vs-analytic sphere convergence (C backend, no GPU needed).
# Run from the project root after `lake build`. Deterministic seeds, < 10 min.
# Prints exactly one summary line `H52 RESULT ...`; exit 0 met / 1 not met /
# 2 cannot run here (no binary).
cd "$(dirname "$0")/.." || exit 3
BIN=.lake/build/bin/pathtracer
[ -x "$BIN" ] || exit 2
out=$("$BIN" h52 160 90 64 2>&1)
code=$?
line=$(printf '%s\n' "$out" | grep -m1 '^H52 RESULT')
[ -n "$line" ] || { printf '%s\n' "$out" | tail -n 5; exit 1; }
printf '%s\n' "$line"
[ "$code" -eq 0 ] && exit 0 || exit 1
