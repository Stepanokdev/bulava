#!/bin/bash
# The whole shell suite of one tests folder, once, before a selected run is accepted.
#
# A review round runs only the tests that name what changed (verify.sh, select_shell_tests). What a
# selection cannot see — a test that exercises the changed script without naming it — is caught here:
# verify.sh registers this as the engine's final check whenever a round ran a selection, and the gate
# runs it once, after the reviewer passed the work. Exit 0 only when no test fails that passed at the
# run's base; a test that was red at base too is named and not counted, the same rule as the round.
#
#   shell-suite-full.sh <project> <tests dir, repo-relative> <base sha> <out dir>
set -uo pipefail
PROJ="${1:?project}"; TDIR="${2:?tests dir}"; BASE="${3:-}"; OUT="${4:?out dir}"
LIB="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/verify-suite-lib.sh"
. "$LIB"
rm -rf "$OUT/now" "$OUT/base"; mkdir -p "$OUT/now" "$OUT/base"

SKIPPED=" ${SUPERVISOR_TEST_SKIP:-} test-export-suite.sh "
planned="$( cd "$PROJ" 2>/dev/null && ls "$TDIR"/test-*.sh 2>/dev/null )"
[ -n "$planned" ] || { echo "NO TESTS: could not list $TDIR/test-*.sh in $PROJ"; exit 2; }
printf '%s\n' "$planned" | SUPERVISOR_TEST_SKIP="$SKIPPED" run_shell_suite "$PROJ" "$TDIR" "$OUT/now"

# Every planned test must have a result: a test with none (results not written, a crash of the
# runner) is a failure here, never a pass by omission.
failed=""; total=0; missing=""
while IFS= read -r t; do
  [ -n "$t" ] || continue
  n="$(basename "$t")"
  case "$SKIPPED" in *" $n "*) continue ;; esac
  rc="$OUT/now/$n.rc"
  if [ ! -f "$rc" ]; then missing="$missing $n"; continue; fi
  total=$((total + 1))
  case "$(cat "$rc")" in 0) ;; *) failed="$failed $n" ;; esac
done <<EOF_PLANNED
$planned
EOF_PLANNED
echo "whole suite $TDIR: $total ran"
if [ -n "$missing" ] || [ "$total" = 0 ]; then echo "NO RESULT FOR:${missing:- every test}"; exit 2; fi
[ -n "$failed" ] || { echo "all passed"; exit 0; }

new="$failed"
if [ -n "$BASE" ] && git -C "$PROJ" cat-file -e "$BASE" 2>/dev/null; then
  wt="$(mktemp -d -t shell-suite-base)"
  if git -C "$PROJ" worktree add -q --detach "$wt/tree" "$BASE" 2>/dev/null; then
    printf "$TDIR/%s\n" $failed | run_shell_suite "$wt/tree" "$TDIR" "$OUT/base"
    git -C "$PROJ" worktree remove --force "$wt/tree" >/dev/null 2>&1
    new=""; pre=""
    for t in $failed; do
      case "$(cat "$OUT/base/$t.rc" 2>/dev/null)" in ""|0|absent) new="$new $t" ;; *) pre="$pre $t" ;; esac
    done
    [ -n "$pre" ] && echo "red at base too (not counted):$pre"
  fi
  rm -rf "$wt"
fi
if [ -n "$new" ]; then
  echo "NEW FAILURES:$new"
  for t in $new; do echo "----- $t -----"; tail -n 60 "$OUT/now/$t.log" 2>/dev/null; done
  exit 1
fi
echo "no new failures"
