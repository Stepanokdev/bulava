#!/bin/bash
# The shell suite's selection in a checkout whose path has a space in it, and the whole suite owed
# once at the end of a selected run.
#
# Bulava's own checkout is "…/Night Shift". The selection grepped the test list split on words, found
# no test naming anything, and every round fell back to all 146 engine tests (review of 1.20.14). And a
# round that ran a selection owed nothing afterwards: a test that runs the changed script without
# naming it was never run before acceptance. What must hold:
#   - in a path with a space, a changed script selects the tests that name it, and only those;
#   - that round registers the whole folder as the engine's final check;
#   - the final pass runs every test, and a failure outside the selection fails it;
#   - a test red at the base too is named and not counted.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
VERIFY="$ROOT/bin/verify.sh"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

TOP="$(mktemp -d)"; REPO="$TOP/My Project"
trap 'rm -rf "$SUPERVISOR_STATE_DIR" "$TOP"' EXIT
mkdir -p "$REPO/engine/bin" "$REPO/engine/tests"
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t
  printf '#!/bin/bash\necho one\n' > engine/bin/greet.sh
  printf '#!/bin/bash\necho two\n' > engine/bin/other.sh
  # Names greet.sh: selected when it changes.
  printf '#!/bin/bash\n[ "$(bash "$(dirname "$0")/../bin/greet.sh")" != "" ]\n' > engine/tests/test-greet.sh
  # Runs greet.sh through a variable, without naming it: outside any selection, yet it depends on it.
  printf '#!/bin/bash\ns=gre; s="${s}et"\n[ "$(bash "$(dirname "$0")/../bin/$s.sh")" = one ]\n' > engine/tests/test-indirect.sh
  # Red before anything changed: named, never counted against the change.
  printf '#!/bin/bash\nbash "$(dirname "$0")/../bin/other.sh" >/dev/null; exit 3\n' > engine/tests/test-already-red.sh
  git add -A && git commit -qm init )
BASE="$(git -C "$REPO" rev-parse HEAD)"
IDIR="$(instance_dir "$(slug_for "$REPO")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$REPO")" > "$IDIR/project"
CHECKS="$IDIR/checks.jsonl"
export SUPERVISOR_TEST_CACHE=0
crit(){ jq -r --arg c "$1" '[.criteria[]|select(.criterion|startswith($c))|"\(.status)\t\(.note)"]|first // "absent"' "$EV" 2>/dev/null; }

echo "== a round in a path with a space =="
printf '#!/bin/bash\necho ONE\n' > "$REPO/engine/bin/greet.sh"
git -C "$REPO" commit -qam "louder"
EV="$("$VERIFY" "$REPO" round-1 "$IDIR" "$BASE" 2>/dev/null)"
LINE="$(crit "shell suite")"
check "the round selected by reference, not all tests" 'printf "%s" "$LINE" | grep -q "1 of 3 selected by reference"'
check "and the selected test passed"                   'printf "%s" "$LINE" | grep -q "^pass"'
check "the whole folder is owed as the engine's final check" \
  'jq -e "select(.engine == true and .final == true and (.criterion | startswith(\"весь shell-набір engine/tests\")))" "$CHECKS" >/dev/null'

echo "== the final pass =="
EV="$(VERIFY_FINAL=1 "$VERIFY" "$REPO" final-1 "$IDIR" "$BASE" 2>/dev/null)"
FLINE="$(crit "весь shell-набір engine/tests")"
check "a failure outside the selection fails the final pass" 'printf "%s" "$FLINE" | grep -q "^fail"'
LOG="$(jq -r '[.criteria[]|select(.criterion|startswith("весь shell-набір"))|.artifact]|first' "$EV")"
check "it names the test that broke"                    'grep -q "NEW FAILURES: test-indirect.sh" "$LOG"'
check "and does not count the one red at base"          'grep -q "red at base too (not counted): test-already-red.sh" "$LOG" && ! grep -q "NEW FAILURES:.*test-already-red" "$LOG"'

echo "== fixed: the final pass passes =="
printf '#!/bin/bash\necho one\n' > "$REPO/engine/bin/greet.sh"
printf '#!/bin/bash\n# louder later\necho one\n' > "$REPO/engine/bin/greet.sh"
git -C "$REPO" commit -qam "back to one"
EV="$(VERIFY_FINAL=1 "$VERIFY" "$REPO" final-2 "$IDIR" "$BASE" 2>/dev/null)"
check "only the test red at base is left, and it is not counted" \
  'printf "%s" "$(crit "весь shell-набір engine/tests")" | grep -q "^pass"'

echo "== a helper reached only through the script that runs it =="
mkdir -p "$REPO/engine/bin/lib"
printf '#!/bin/bash\necho helped\n' > "$REPO/engine/bin/lib/helper.sh"
printf '#!/bin/bash\nbash "$(dirname "$0")/lib/helper.sh"\n' > "$REPO/engine/bin/runner.sh"
printf '#!/bin/bash\n[ "$(bash "$(dirname "$0")/../bin/runner.sh")" = helped ]\n' > "$REPO/engine/tests/test-runner.sh"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "a runner and its helper"
B2="$(git -C "$REPO" rev-parse HEAD)"
printf '#!/bin/bash\n# quieter\necho helped\n' > "$REPO/engine/bin/lib/helper.sh"
git -C "$REPO" commit -qam "helper"
rm -f "$CHECKS"
EV="$("$VERIFY" "$REPO" round-2 "$IDIR" "$B2" 2>/dev/null)"
check "the tests of the script that runs it are selected, not all" 'printf "%s" "$(crit "shell suite")" | grep -q "1 of 4 selected by reference"'

echo "== a change no test names, in the suite's root =="
printf '{"a":1}\n' > "$REPO/engine/bin/settings.json"
git -C "$REPO" add -A && git -C "$REPO" commit -qm "data"
B3="$(git -C "$REPO" rev-parse HEAD~1)"
rm -f "$CHECKS"
EV="$("$VERIFY" "$REPO" round-3 "$IDIR" "$B3" 2>/dev/null)"
check "nothing runs in the round"                 'printf "%s" "$(crit "shell suite")" | grep -q "^skipped"'
check "and the whole folder is owed at the end"   'jq -e "select(.engine == true and (.criterion | startswith(\"весь shell-набір\")))" "$CHECKS" >/dev/null'

echo "== the whole-suite check never passes without results =="
check "no tests folder: it fails"   '! bash "$ROOT/bin/lib/shell-suite-full.sh" "$REPO" engine/no-such-tests "" "$TOP/out-a" >/dev/null 2>&1'
check "an unwritable results folder: it fails" \
  '! bash "$ROOT/bin/lib/shell-suite-full.sh" "$REPO" engine/tests "" /dev/null/out >/dev/null 2>&1'

echo "RESULT: $pass passed, $fail failed"
[ "$fail" = 0 ]
