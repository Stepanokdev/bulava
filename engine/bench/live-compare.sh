#!/bin/bash
# Review bench, live: two engines, the real reviewer, the same real snapshots.
#
#   live-compare.sh ENGINE_A ENGINE_B CASES_DIR OUT_DIR CASE_ID [CASE_ID …]
#
# Each case through bench/live-case.sh with each engine (OUT_DIR/a/<case>, OUT_DIR/b/<case>), four at a
# time. Costs one reviewer call per case and engine. bench/live-score.py reads the result.
set -u
A="$1"; B="$2"; CASES="$3"; OUT="$4"; shift 4
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p "$OUT/a" "$OUT/b"
jobs_=0
for c in "$@"; do
  for side in a b; do
    eng="$A"; [ "$side" = b ] && eng="$B"
    [ -s "$OUT/$side/$c/gate.json" ] && continue
    ( "$HERE/live-case.sh" "$eng" "$CASES/$c" "$OUT/$side/$c" >/dev/null 2>&1; echo "$c $side rc=$?" ) &
    jobs_=$((jobs_ + 1))
    if [ "$jobs_" -ge "${LIVE_JOBS:-4}" ]; then wait -n 2>/dev/null || wait; jobs_=$((jobs_ - 1)); fi
  done
done
wait
