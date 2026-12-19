#!/bin/bash
# Cheaper checks (Dec 2026). In Night Shift 27 fix rounds spent 14.8 hours in the verifier and not one
# registered check was taken from an earlier round; fifteen failed final checks of one project took
# 26 hours, re-run on trees nobody had changed; a workspace's package scheme (Alamofire) was tested
# instead of the app's. What must hold:
#   • a fix round carries a registered check that passed in this run (said as carried), and it is owed:
#     it runs on the final tree before acceptance; a new, a failed and an --always check run;
#   • a regression a fix brings in outside what the fix round ran is caught before acceptance;
#   • shell tests and XCTest in a fix round are chosen by the change since the tree the previous round
#     verified; what an earlier round owes (the whole suite before acceptance) stays owed;
#   • a final check that failed is not re-run on the same state; a change, --always, a timeout run it;
#   • the scheme is the project's own, with tests; a scheme with no test action is inconclusive.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
VERIFY="$ROOT/bin/verify.sh"; ADD="$ROOT/bin/add-check.sh"; GATE="$ROOT/hooks/review-gate.sh"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true" CODEX_SESSIONS_DIR="$(mktemp -d)"
unset SUPERVISOR_REVIEW_TEAM SUPERVISOR_PROFILE SUPERVISOR_REPORT_LANGUAGE VERIFY_ROUND VERIFY_FINAL

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

TMPS=("$SUPERVISOR_STATE_DIR" "$CODEX_SESSIONS_DIR")
trap 'rm -rf "${TMPS[@]}"' EXIT
COUNT="$(mktemp -d)"; TMPS+=("$COUNT")
runs(){ [ -f "$COUNT/$1" ] && wc -l < "$COUNT/$1" | tr -d ' ' || echo 0; }

mkproj(){   # a repository with one source file, its instance, a run id and a base
  P="$(canon_path "$(mktemp -d)")"; TMPS+=("$P")
  ( cd "$P" && git init -q && git config user.email t@t && git config user.name t && mkdir -p src \
      && echo good > src/a.txt && echo base > src/b.txt && git add -A && git commit -qm base )
  IDIR="$(instance_dir "$(slug_for "$P")")"; mkdir -p "$IDIR"
  printf '%s\n' "$P" > "$IDIR/project"; printf 'run-%s\n' "$RANDOM$RANDOM" > "$IDIR/run-id"
  BASE="$(git -C "$P" rev-parse HEAD)"; printf '%s\n' "$BASE" > "$IDIR/base-sha"
  rm -f "$COUNT"/*
}
reg(){ (cd "$P" && IDIR="$IDIR" bash "$ADD" "$@" >/dev/null 2>&1); }
verify(){   # $1 = round (0 = the final pass)
  if [ "$1" = 0 ]; then EV="$(VERIFY_FINAL=1 bash "$VERIFY" "$P" "sid-final" "$IDIR" "$BASE" 2>/dev/null)"
  else EV="$(VERIFY_ROUND="$1" bash "$VERIFY" "$P" "sid" "$IDIR" "$BASE" 2>/dev/null)"; fi
}
crit(){ jq -c --arg c "$1" '[.criteria[] | select(.criterion == $c)] | last // {}' "$EV"; }
st(){ crit "$1" | jq -r '.status // "absent"'; }

echo "===== a fix round carries a check that passed; it is owed before acceptance ====="
mkproj
reg "a is good" -- bash -c "echo x >> '$COUNT/a'; grep -q good src/a.txt"
reg --always "outside" -- bash -c "echo x >> '$COUNT/o'"
reg "flaky" -- bash -c "echo x >> '$COUNT/f'; test -e '$COUNT/f.ok'"
echo one >> "$P/src/b.txt"
reg "no round number" -- bash -c 'test -z "${VERIFY_ROUND:-}${VERIFY_FINAL:-}"'
verify 1
check "round 1: every check ran"                       '[ "$(runs a)" = 1 ] && [ "$(runs o)" = 1 ] && [ "$(runs f)" = 1 ]'
check "round 1: the failing one failed"                '[ "$(st flaky)" = fail ]'
echo two >> "$P/src/b.txt"; touch "$COUNT/f.ok"
reg "new one" -- bash -c "echo x >> '$COUNT/n'"
verify 2
check "fix round: the check that passed did not run"   '[ "$(runs a)" = 1 ]'
check "it is a carried pass, with the round it passed in" '[ "$(st "a is good")" = pass ] && [ "$(crit "a is good" | jq -r .carried.round)" = 1 ]'
check "its note says it runs before acceptance"        'crit "a is good" | jq -r .note | grep -q "runs on the final tree before the work is accepted"'
check "the --always one ran"                           '[ "$(runs o)" = 2 ]'
check "the one that failed ran (and passes now)"       '[ "$(runs f)" = 2 ] && [ "$(st flaky)" = pass ]'
check "the new one ran"                                '[ "$(runs n)" = 1 ]'
check "a check the verifier runs does not inherit its round number" '[ "$(st "no round number")" = pass ]'
check "the carried one is owed"                        '(. "$ROOT/bin/lib/check-reuse.sh"; check_owed_criteria "$IDIR") | grep -qx "a is good"'
verify 0
check "the final pass runs the owed check on the final tree" '[ "$(runs a)" = 2 ] && [ "$(st "a is good")" = pass ]'
check "and nothing else that is not --final"           '[ "$(runs n)" = 1 ] && [ "$(runs o)" = 2 ]'
check "it is owed no longer"                           '[ -z "$(. "$ROOT/bin/lib/check-reuse.sh"; check_owed_criteria "$IDIR")" ]'
verify 3
check "a later fix round on the same tree takes it as reused" '[ "$(runs a)" = 2 ] && crit "a is good" | jq -e .reused >/dev/null'
echo three >> "$P/src/b.txt"
SUPERVISOR_FIX_ROUND_CARRY=0 verify 4
check "SUPERVISOR_FIX_ROUND_CARRY=0 runs it"           '[ "$(runs a)" = 3 ]'
printf 'run-other\n' > "$IDIR/run-id"; echo four >> "$P/src/b.txt"
verify 5
check "a new run carries nothing from the last one"    '[ "$(runs a)" = 4 ]'

owed(){ (. "$ROOT/bin/lib/check-reuse.sh"; check_owed_criteria "$IDIR"); }
echo
echo "===== an owed check that fails stays owed; a removed or replaced one owes nothing ====="
mkproj
reg "a is good" -- bash -c "echo x >> '$COUNT/a'; grep -q good src/a.txt"
reg "b ok" -- bash -c "echo x >> '$COUNT/b'"
verify 1; echo broken > "$P/src/a.txt"; verify 2
check "both carried, both owed"                        '[ "$(owed | sort | tr "\n" ,)" = "a is good,b ok," ]'
verify 0
check "the final pass: the owed check failed and stays owed" '[ "$(st "a is good")" = fail ] && owed | grep -qx "a is good"'
check "the one that passed is owed no longer"          '! owed | grep -qx "b ok"'
echo good > "$P/src/a.txt"; verify 0
check "once it passes on the final tree it is settled" '[ "$(st "a is good")" = pass ] && [ -z "$(owed)" ]'
echo more >> "$P/src/b.txt"; verify 3
check "carried again after another fix"                '[ "$(owed | sort | tr "\n" ,)" = "a is good,b ok," ]'
(cd "$P" && IDIR="$IDIR" bash "$ADD" --remove "a is good" >/dev/null 2>&1)
check "a removed check owes nothing"                   '! owed | grep -qx "a is good"'
reg "b ok" -- bash -c "echo y >> '$COUNT/b'"
check "a check replaced by another command owes nothing" '[ -z "$(owed)" ]'

echo
echo "===== the gate: a regression the fix brought in is caught before acceptance ====="
FAKE="$(mktemp -d)"; TMPS+=("$FAKE")
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
cat "$FAKE/answer"
EOF
chmod +x "$FAKE/codex"; export FAKE
TR="$(mktemp)"; TMPS+=("$TR")
printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово"}]}}' > "$TR"
mkproj; RID="$(cat "$IDIR/run-id")"
reg "a is good" -- bash -c "echo x >> '$COUNT/a'; grep -q good src/a.txt"
rungate(){
  jq -nc --arg r "$RID" '{result:"succeeded_changes", summary:"готово", run_id:$r, ts:"2026-12-19 12:00"}' > "$IDIR/outcome.json"
  GATE_OUT="$(printf '{"session_id":"s1","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$P" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=1 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null)"
}
echo one >> "$P/src/b.txt"; git -C "$P" commit -qam one
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] src/b.txt — the total is wrong REACH: ordinary" > "$FAKE/answer"
rungate
check "round 1 goes back with the item"                'printf "%s" "$GATE_OUT" | grep -q "the total is wrong"'
check "and the check ran"                              '[ "$(runs a)" = 1 ]'
# The fix of b.txt breaks a.txt, which the reviewer did not look at.
echo fixed >> "$P/src/b.txt"; echo broken > "$P/src/a.txt"; git -C "$P" commit -qam fix
printf '%s\n' "STATE: COMPLETE" "VERDICT: PASS" "T1: FIXED" "DUPLICATES: NONE" > "$FAKE/answer"
rungate
check "the fix round carried the check"                '[ "$(runs a)" = 2 ]'
check "the final pass ran it on the final tree and it failed: not accepted" 'printf "%s" "$GATE_OUT" | grep -q "\"decision\"" && [ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
check "the worker is told which check and why"         'printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "a is good"'

mkproj; RID="$(cat "$IDIR/run-id")"
reg "a is good" -- bash -c "echo x >> '$COUNT/a'; grep -q good src/a.txt"
echo one >> "$P/src/b.txt"; git -C "$P" commit -qam one
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] src/b.txt — the total is wrong REACH: ordinary" > "$FAKE/answer"
rungate
echo fix >> "$P/src/b.txt"; git -C "$P" commit -qam fix
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: OPEN — still wrong" "DUPLICATES: NONE" > "$FAKE/answer"
rungate
check "gate: the fix round carried the check"          '[ "$(runs a)" = 1 ] && owed | grep -qx "a is good"'
(cd "$P" && IDIR="$IDIR" bash "$ADD" --remove "a is good" >/dev/null 2>&1)
echo fix2 >> "$P/src/b.txt"; git -C "$P" commit -qam fix2
printf '%s\n' "STATE: COMPLETE" "VERDICT: PASS" "T1: FIXED" "DUPLICATES: NONE" > "$FAKE/answer"
rungate
check "gate: a check removed after it was carried does not hold the work" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'
mkproj; RID="$(cat "$IDIR/run-id")"
reg "a is good" -- bash -c "echo x >> '$COUNT/a'; grep -q good src/a.txt"
echo one >> "$P/src/b.txt"; git -C "$P" commit -qam one
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] src/b.txt — the total is wrong REACH: ordinary" > "$FAKE/answer"
rungate
echo fix >> "$P/src/b.txt"; git -C "$P" commit -qam fix
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: OPEN — still wrong" "DUPLICATES: NONE" > "$FAKE/answer"
rungate
reg "a is good" -- bash -c "echo y >> '$COUNT/a2'; grep -q good src/a.txt"
echo fix2 >> "$P/src/b.txt"; git -C "$P" commit -qam fix2
printf '%s\n' "STATE: COMPLETE" "VERDICT: PASS" "T1: FIXED" "DUPLICATES: NONE" > "$FAKE/answer"
rungate
check "gate: a check replaced after it was carried runs as new and the work is accepted" '[ "$(runs a2)" = 1 ] && [ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo
echo "===== the gate at its round limit: the one carried check fails, nothing is accepted ====="
mkproj; RID="$(cat "$IDIR/run-id")"
reg "a is good" -- bash -c "echo x >> '$COUNT/a'; grep -q good src/a.txt"
echo one >> "$P/src/b.txt"; git -C "$P" commit -qam one
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] src/b.txt — the total is wrong REACH: ordinary" > "$FAKE/answer"
SUPERVISOR_MAX_ROUNDS=2 SUPERVISOR_MAX_ROUNDS_HARD=2 rungate
echo fixed >> "$P/src/b.txt"; echo broken > "$P/src/a.txt"; git -C "$P" commit -qam fix
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: FIXED" "DUPLICATES: NONE" "1. [acceptance_failure] src/b.txt — two windows at once REACH: rare" > "$FAKE/answer"
SUPERVISOR_MAX_ROUNDS=2 SUPERVISOR_MAX_ROUNDS_HARD=2 rungate
check "the last round carried the only check, the final pass ran it" '[ "$(runs a)" = 2 ]'
check "it failed: the work is not accepted, not banked as debt" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && [ "$(cat "$IDIR/done" 2>/dev/null)" != debt ]'
check "it is still owed"                               'owed | grep -qx "a is good"'

echo
echo "===== the gate says why a failed final check was not run again ====="
mkproj; RID="$(cat "$IDIR/run-id")"
reg --final "heavy" -- bash -c "echo x >> '$COUNT/h'; grep -q good src/b.txt"
echo one >> "$P/src/a.txt"; git -C "$P" commit -qam one
printf '%s\n' "STATE: COMPLETE" "VERDICT: PASS" > "$FAKE/answer"
rungate
check "gate: the final check ran and failed, the work goes back" '[ "$(runs h)" = 1 ] && printf "%s" "$GATE_OUT" | grep -q "\"decision\""'
rungate
check "gate: on the same state it did not run again"   '[ "$(runs h)" = 1 ] && printf "%s" "$GATE_OUT" | grep -q "\"decision\""'
check "gate: the worker is told why, what runs it again and about --always" 'printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "not re-run: failed" && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "once they change" && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q -- "--always"'

echo
echo "===== a final check that failed is not re-run on the same state ====="
mkproj
reg --final "heavy" -- bash -c "echo x >> '$COUNT/h'; grep -q good src/b.txt"
reg --final --always "stack" -- bash -c "echo x >> '$COUNT/s'; exit 1"
# add-check allows no timeout under 10 s; written by hand so the test does not wait for one.
jq -nc --arg p "$P" --arg c "$COUNT" '{criterion:"slow", argv:["bash","-c",("echo x >> \u0027" + $c + "/t\u0027; sleep 3")], cwd:$p, timeout:1, final:true}' >> "$IDIR/checks.jsonl"
verify 0
check "first final pass: all three ran"                '[ "$(runs h)" = 1 ] && [ "$(runs s)" = 1 ] && [ "$(runs t)" = 1 ]'
check "heavy failed"                                   '[ "$(st heavy)" = fail ]'
LOG1="$(crit heavy | jq -r .artifact)"
verify 0
check "same state: heavy did not run"                  '[ "$(runs h)" = 1 ]'
check "its failure stands, exit code and log kept"     '[ "$(st heavy)" = fail ] && [ "$(crit heavy | jq -r .exit_code)" != 0 ] && [ -f "$(crit heavy | jq -r .artifact)" ]'
check "the note says why and what runs it again"       'crit heavy | jq -r .note | grep -q "not re-run: failed" && crit heavy | jq -r .note | grep -q -- "--always"'
check "the --always one ran again"                     '[ "$(runs s)" = 2 ]'
check "the one that timed out ran again"               '[ "$(runs t)" = 2 ]'
echo good > "$P/src/b.txt"
verify 0
check "after a change it runs, and passes"             '[ "$(runs h)" = 2 ] && [ "$(st heavy)" = pass ]'

echo
echo "===== shell tests in a fix round: by the change since the previous round ====="
mkproj
mkdir -p "$P/bin" "$P/tests"
printf '#!/bin/bash\necho a\n' > "$P/bin/alpha.sh"; printf '#!/bin/bash\necho b\n' > "$P/bin/beta.sh"
printf '#!/bin/bash\n# alpha.sh\necho x >> "%s/ta"\n' "$COUNT" > "$P/tests/test-alpha.sh"
printf '#!/bin/bash\n# beta.sh\necho x >> "%s/tb"\n' "$COUNT" > "$P/tests/test-beta.sh"
printf '#!/bin/bash\n# nothing\necho x >> "%s/tc"\n' "$COUNT" > "$P/tests/test-gamma.sh"
git -C "$P" add -A; git -C "$P" commit -qm tests; BASE="$(git -C "$P" rev-parse HEAD)"; printf '%s\n' "$BASE" > "$IDIR/base-sha"
echo '# one' >> "$P/bin/alpha.sh"; echo '# one' >> "$P/bin/beta.sh"
verify 1
check "round 1: both tests the change reaches ran"     '[ "$(runs ta)" = 1 ] && [ "$(runs tb)" = 1 ] && [ "$(runs tc)" = 0 ]'
check "round 1 owes the whole folder before acceptance" 'grep -q "весь shell-набір tests" "$IDIR/checks.jsonl"'
echo '# fix' >> "$P/bin/beta.sh"
verify 2
check "fix round: only the test of what the fix changed" '[ "$(runs ta)" = 1 ] && [ "$(runs tb)" = 2 ]'
check "the evidence names the selection"               'jq -r ".criteria[] | select(.criterion|startswith(\"shell suite\")) | .note" "$EV" | grep -q "1 of 3 selected"'
check "the whole folder is still owed"                 'grep -q "весь shell-набір tests" "$IDIR/checks.jsonl"'
verify 3
check "a fix round with no change runs no shell test"  '[ "$(runs ta)" = 1 ] && [ "$(runs tb)" = 2 ]'
check "and still owes the whole folder"                'grep -q "весь shell-набір tests" "$IDIR/checks.jsonl"'
echo 'untracked' > "$P/bin/readme.txt"; echo '# two' >> "$P/bin/alpha.sh"
verify 4
check "uncommitted edits since the previous round count" '[ "$(runs ta)" = 2 ] && [ "$(runs tb)" = 2 ]'
rm -f "$IDIR/verify-snapshot.json"; echo 'three' >> "$P/bin/readme.txt"
verify 5
check "no snapshot: chosen from the base, as before"   '[ "$(runs ta)" = 3 ] && [ "$(runs tb)" = 3 ]'
check "the project's own index is untouched"           '[ -z "$(git -C "$P" diff --cached --name-only)" ]'

echo
echo "===== a red whole-folder run owes the whole folder until a whole run is green ====="
mkproj
mkdir -p "$P/bin" "$P/tests"; printf '#!/bin/bash\necho a\n' > "$P/bin/alpha.sh"
printf '#!/bin/bash\n# alpha.sh\necho x >> "%s/tr"\ntest ! -e "%s/tr.red"\n' "$COUNT" "$COUNT" > "$P/tests/test-red.sh"
git -C "$P" add -A; git -C "$P" commit -qm tests; BASE="$(git -C "$P" rev-parse HEAD)"; printf '%s\n' "$BASE" > "$IDIR/base-sha"
touch "$COUNT/tr.red"; echo '# one' >> "$P/bin/alpha.sh"
check "nothing owed before the first run"              '! grep -qs "весь shell-набір tests" "$IDIR/checks.jsonl"'
SUPERVISOR_TEST_SELECT=0 verify 1
check "a first whole-folder run that is red owes the whole folder" '[ "$(st "shell suite (tests)")" != pass ] && grep -q "весь shell-набір tests" "$IDIR/checks.jsonl"'
echo 'doc' > "$P/README.txt"; TR1="$(runs tr)"
verify 2
check "a fix round of documentation runs no test and leaves it owed" '[ "$(runs tr)" = "$TR1" ] && grep -q "весь shell-набір tests" "$IDIR/checks.jsonl"'
rm -f "$COUNT/tr.red"; echo '# two' >> "$P/bin/alpha.sh"
SUPERVISOR_TEST_SELECT=0 verify 3
check "a green whole-folder run settles it"            '[ "$(st "shell suite passes (tests)")" = pass ] && ! grep -q "весь shell-набір tests" "$IDIR/checks.jsonl"'

echo
echo "===== XCTest: the project's own scheme; a fix round keeps what is owed ====="
STUB="$(mktemp -d)"; TMPS+=("$STUB"); CALLS="$STUB/calls"
cat > "$STUB/xcodebuild" <<SH
#!/bin/bash
case " \$* " in
  *" -list "*) echo '{"workspace":{"name":"Shop","schemes":["Alamofire","Alamofire-Package","AppTests","AppDev"],"targets":["App","AppTests"]}}' ;;
  *" -showBuildSettings "*) echo '    SDKROOT = macosx' ;;
  *" test "*) echo "xcodebuild \$*" >> "$CALLS"
      if [ -n "\${XC_NO_TEST_ACTION:-}" ]; then echo "xcodebuild: error: Scheme AppDev is not currently configured for the test action."; exit 66; fi
      [ -n "\${XC_FAIL:-}" ] && exit 65 ;;
  *) echo "xcodebuild \$*" >> "$CALLS" ;;
esac
exit 0
SH
chmod +x "$STUB/xcodebuild"
mkproj
( cd "$P" && mkdir -p App AppTests App.xcodeproj/xcshareddata/xcschemes Pods/Alamofire.xcodeproj/xcshareddata/xcschemes \
  && printf 'struct Ledger {\n    func total() -> Int { 1 }\n}\n' > App/Ledger.swift \
  && printf 'enum Palette { case dark }\n' > App/Palette.swift \
  && printf '{ "objects": {} }\n' > App.xcodeproj/project.pbxproj \
  && printf '<Scheme><TestAction><Testables><TestableReference/></Testables></TestAction></Scheme>\n' > App.xcodeproj/xcshareddata/xcschemes/AppTests.xcscheme \
  && printf '<Scheme><TestAction></TestAction></Scheme>\n' > App.xcodeproj/xcshareddata/xcschemes/AppDev.xcscheme \
  && printf '<Scheme><TestAction><Testables><TestableReference/></Testables></TestAction></Scheme>\n' > Pods/Alamofire.xcodeproj/xcshareddata/xcschemes/Alamofire.xcscheme \
  && printf 'import XCTest\nfinal class LedgerTests: XCTestCase { func testTotal() { _ = Ledger().total() } }\n' > AppTests/LedgerTests.swift \
  && printf 'import XCTest\nfinal class PaletteTests: XCTestCase { func testDark() { _ = Palette.dark } }\n' > AppTests/PaletteTests.swift \
  && for n in One Two Three; do printf 'import XCTest\nfinal class Other%sTests: XCTestCase { func testNothing() {} }\n' "$n" > "AppTests/Other${n}Tests.swift"; done \
  && git add -A && git commit -qm app )
BASE="$(git -C "$P" rev-parse HEAD)"; printf '%s\n' "$BASE" > "$IDIR/base-sha"
xround(){ : > "$CALLS"; EV="$(PATH="$STUB:$PATH" VERIFY_ROUND="$1" bash "$VERIFY" "$P" sid "$IDIR" "$BASE" 2>/dev/null)"; }
printf 'struct Ledger {\n    func total() -> Int { 2 }\n}\n' > "$P/App/Ledger.swift"
xround 1
check "the scheme is the project's own with tests, not the package's" 'grep -q -- "-scheme AppTests" "$CALLS" && ! grep -q -- "-scheme Alamofire" "$CALLS"'
check "round 1 ran the class the change reaches and owes the full suite" 'grep -q "only-testing:AppTests/LedgerTests" "$CALLS" && grep -q "повний набір XCTest" "$IDIR/checks.jsonl"'
jq -c 'select(.criterion | startswith("повний набір XCTest") | not)' "$IDIR/checks.jsonl" > "$IDIR/checks.tmp"; mv "$IDIR/checks.tmp" "$IDIR/checks.jsonl"
check "with nothing owed yet"                          '! grep -q "повний набір XCTest" "$IDIR/checks.jsonl"'
printf '{ "objects": { "x": 1 } }\n' > "$P/App.xcodeproj/project.pbxproj"
XC_FAIL=1 xround 1
check "a first full XCTest run that fails owes the full suite" '[ "$(jq -r "[.criteria[] | select(.criterion==\"unit tests pass\") | .status] | first" "$EV")" = fail ] && grep -q "повний набір XCTest" "$IDIR/checks.jsonl"'
echo note > "$P/notes.txt"
xround 2
check "a fix round that touches nothing the app builds from runs no test" '! grep -q " test " "$CALLS"'
check "and the full suite an earlier round owed stays owed" 'grep -q "повний набір XCTest" "$IDIR/checks.jsonl"'
printf '{ "objects": { "x": 2 } }\n' > "$P/App.xcodeproj/project.pbxproj"
xround 3
check "a green full run settles it"                    'grep -q "xcodebuild test -scheme AppTests" "$CALLS" && ! grep -q -- "-only-testing" "$CALLS" && ! grep -q "повний набір XCTest" "$IDIR/checks.jsonl"'
printf 'enum Palette { case dark, light }\n' > "$P/App/Palette.swift"
xround 4
check "a fix round runs the class its own change reaches, not round 1's" 'grep -q "only-testing:AppTests/PaletteTests" "$CALLS" && ! grep -q "only-testing:AppTests/LedgerTests" "$CALLS"'
SCHEME_OUT="$(cd "$P" && printf '%s' '{"workspace":{"name":"Shop","schemes":["Alamofire","AppDev"]}}' | python3 "$ROOT/bin/lib/xcode-scheme.py" "$P")"
check "with no own scheme that has tests, an own one still beats a package" '[ "$SCHEME_OUT" = AppDev ]'
SCHEME_OUT="$(printf '%s' '{"project":{"name":"App","schemes":["Lib","App"]}}' | python3 "$ROOT/bin/lib/xcode-scheme.py" "$P")"
check "the scheme named after the project still comes first" '[ "$SCHEME_OUT" = App ]'
mv "$P/App.xcodeproj/xcshareddata/xcschemes/AppTests.xcscheme" "$STUB/"
printf 'struct Ledger {\n    func total() -> Int { 3 }\n}\n' > "$P/App/Ledger.swift"
XC_NO_TEST_ACTION=1 xround 5
check "a scheme with no test action is inconclusive, not a failure" '[ "$(jq -r "[.criteria[] | select(.criterion|startswith(\"unit tests pass\")) | .status] | first" "$EV")" = inconclusive ] && jq -r ".criteria[] | select(.criterion|startswith(\"unit tests pass\")) | .note" "$EV" | grep -q "no test action"'
check "and it owes no full suite it could never run"  '! grep -q "повний набір XCTest" "$IDIR/checks.jsonl"'
jq -nc --arg p "$P" '{criterion:"повний набір XCTest — один раз, перед прийняттям (рушій)", argv:["xcodebuild","test","-scheme","AppDev","-destination","platform=macOS"], cwd:$p, final:true, engine:true}' >> "$IDIR/checks.jsonl"
: > "$CALLS"
EV="$(PATH="$STUB:$PATH" XC_NO_TEST_ACTION=1 VERIFY_FINAL=1 bash "$VERIFY" "$P" sid-final "$IDIR" "$BASE" 2>/dev/null)"
check "the final XCTest with no test action is inconclusive too" '[ "$(jq -r "[.criteria[] | select(.criterion|startswith(\"повний набір XCTest\")) | .status] | first" "$EV")" = inconclusive ]'
check "and no failure is kept for it"                  '[ -z "$(ls "$IDIR/check-fails" 2>/dev/null)" ]'
EV="$(PATH="$STUB:$PATH" XC_NO_TEST_ACTION=1 VERIFY_FINAL=1 bash "$VERIFY" "$P" sid-final "$IDIR" "$BASE" 2>/dev/null)"
check "so the next final pass on the same tree runs it again" '[ "$(grep -c " test " "$CALLS")" = 2 ]'
mv "$STUB/AppTests.xcscheme" "$P/App.xcodeproj/xcshareddata/xcschemes/"
SCHEME_OUT="$(printf '%s' '{"project":{"name":"App","schemes":["App","AppTests"]}}' | python3 "$ROOT/bin/lib/xcode-scheme.py" "$P")"
check "an own scheme with tests beats one named after the project without them" '[ "$SCHEME_OUT" = AppTests ]'
PLAN="$(mktemp -d)"; TMPS+=("$PLAN"); mkdir -p "$PLAN/S.xcodeproj/xcshareddata/xcschemes"
printf '<Scheme><TestAction><TestPlans><TestPlanReference/></TestPlans></TestAction></Scheme>\n' > "$PLAN/S.xcodeproj/xcshareddata/xcschemes/Planned.xcscheme"
printf '<Scheme><TestAction></TestAction></Scheme>\n' > "$PLAN/S.xcodeproj/xcshareddata/xcschemes/Bare.xcscheme"
SCHEME_OUT="$(printf '%s' '{"project":{"name":"S","schemes":["Bare","Planned"]}}' | python3 "$ROOT/bin/lib/xcode-scheme.py" "$PLAN")"
check "a test plan counts as tests"                    '[ "$SCHEME_OUT" = Planned ]'
NONE="$(mktemp -d)"; TMPS+=("$NONE")
SCHEME_OUT="$(printf '%s' '{"workspace":{"name":"Shop","schemes":["Alamofire","ShopDev"]}}' | python3 "$ROOT/bin/lib/xcode-scheme.py" "$NONE")"
check "no scheme file of its own and none named after it: no dependency is chosen" '[ -z "$SCHEME_OUT" ]'
SCHEME_OUT="$(printf '%s' '{"project":{"name":"Shop","schemes":["Alamofire","ShopApp"],"targets":["ShopApp","ShopAppTests"]}}' | python3 "$ROOT/bin/lib/xcode-scheme.py" "$NONE")"
check "schemes Xcode made itself: the one named after a target" '[ "$SCHEME_OUT" = ShopApp ]'

echo; echo "cheaper checks: $pass passed, $fail failed"
[ "$fail" = 0 ]
