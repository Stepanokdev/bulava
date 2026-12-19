#!/bin/bash
# Proving a claim a build system cannot express.
#
# `verify.sh` proves things by running the stack's own build and test commands, so a criterion like
# "the button is still visible after scrolling, and tapping it opens a new chat" could never enter
# evidence.json. A run that verified exactly that on a simulator was failed — correctly, under the
# rules the reviewer had — for evidence the harness gave it no way to produce.
#
# The rule this keeps: the run registers a COMMAND, never a verdict. The status is the exit code
# the ENGINE observed, and the command is written down for the reviewer to judge.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"

pass=0; fail=0
ok(){ printf '  \xe2\x9c\x85 %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  \xe2\x9d\x8c %s\n' "$1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

PROJ="$(mktemp -d)"; cd "$PROJ" || exit 1
git init -q; git config user.email t@t; git config user.name t
echo hi > a.txt; git add -A; git commit -qm base
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
trap 'rm -rf "$SUPERVISOR_STATE_DIR" "$PROJ"' EXIT

ADD="$ROOT/bin/add-check.sh"

echo "===== a check is a command, not a claim ====="
out="$(IDIR="$IDIR" bash "$ADD" "AC-004: кнопка видима після скролу" 2>&1)"; rc=$?
check "a criterion with no command is refused"    '[ "$rc" != 0 ]'
out="$(IDIR="$IDIR" bash "$ADD" "AC-004" -- 2>&1)"; rc=$?
check "an empty command is refused"               '[ "$rc" != 0 ]'

IDIR="$IDIR" bash "$ADD" "AC-004: кнопка видима після скролу" -- ./ui-check.sh --after-scroll >/dev/null 2>&1
check "the check is recorded"                     '[ -s "$IDIR/checks.jsonl" ]'
check "argv is kept as a list, not a string"      '[ "$(jq -r ".argv|length" "$IDIR/checks.jsonl")" = 2 ]'
check "the criterion is kept verbatim"            '[ "$(jq -r .criterion "$IDIR/checks.jsonl")" = "AC-004: кнопка видима після скролу" ]'
check "no status field is written by the worker"  '[ "$(jq -r "has(\"status\")" "$IDIR/checks.jsonl")" = false ]'

echo
echo "===== the engine runs it and records what IT saw ====="
cat > "$PROJ/ui-check.sh" <<'SH'
#!/bin/bash
[ "${1:-}" = "--pass" ] && exit 0
exit 3
SH
chmod +x "$PROJ/ui-check.sh"
rm -f "$IDIR/checks.jsonl"
IDIR="$IDIR" bash "$ADD" "AC-004: видима після скролу" -- ./ui-check.sh --pass >/dev/null 2>&1
IDIR="$IDIR" bash "$ADD" "AC-006: тап відкриває чат"   -- ./ui-check.sh --fail >/dev/null 2>&1

SID="add-check-test"
bash "$ROOT/bin/verify.sh" "$PROJ" "$SID" "$IDIR" "$(git -C "$PROJ" rev-parse HEAD)" >/dev/null 2>&1
EV="$IDIR/evidence/$SID/evidence.json"
check "evidence.json written"                     '[ -s "$EV" ]'
check "the passing check is a pass"               '[ "$(jq -r ".criteria[]|select(.criterion|startswith(\"AC-004\"))|.status" "$EV")" = pass ]'
check "the failing check is a fail"               '[ "$(jq -r ".criteria[]|select(.criterion|startswith(\"AC-006\"))|.status" "$EV")" = fail ]'
check "its real exit code is recorded"            '[ "$(jq -r ".criteria[]|select(.criterion|startswith(\"AC-006\"))|.exit_code" "$EV")" = 3 ]'

echo
echo "===== a script given inline runs WHOLE, not just its first line ====="
# 13 Oct: a check written as `bash -c "set -e\n…\nexit …"` was cut into one argument per line, so
# bash ran `set -e` alone and the check passed without testing anything.
rm -f "$IDIR/checks.jsonl"
IDIR="$IDIR" bash "$ADD" "AC-007: багаторядкова перевірка" -- bash -c 'set -e
n=1
exit 7' >/dev/null 2>&1
check "a multi-line argument stays one argument"  '[ "$(jq -r ".argv|length" "$IDIR/checks.jsonl")" = 3 ]'
SID2="add-check-multiline"
bash "$ROOT/bin/verify.sh" "$PROJ" "$SID2" "$IDIR" "$(git -C "$PROJ" rev-parse HEAD)" >/dev/null 2>&1
EV2="$IDIR/evidence/$SID2/evidence.json"
check "its failure is a fail, not a pass"         '[ "$(jq -r ".criteria[]|select(.criterion|startswith(\"AC-007\"))|.exit_code" "$EV2")" = 7 ]'
check "the command is written down for review"    'jq -r ".criteria[]|select(.criterion|startswith(\"AC-004\"))|.command" "$EV" | grep -q "ui-check.sh --pass"'
check "one failing check fails the whole run"     '[ "$(jq -r .overall_status "$EV")" = fail ]'
check "the output is kept"                        '[ -n "$(jq -r ".criteria[]|select(.criterion|startswith(\"AC-006\"))|.artifact" "$EV")" ]'

echo
echo "===== the engine's own final check is not one of the worker's ten, and is never cut ====="
# verify.sh registers the full XCTest suite as a final check after a round that ran a selection
# (`engine: true`). Ten checks of the worker's own beside it: the eleventh of HIS is refused, the
# engine's is still there and still runs in the final pass.
rm -f "$IDIR/checks.jsonl"
jq -nc --arg cwd "$PROJ" '{criterion:"повний набір XCTest — один раз, перед прийняттям (рушій)", argv:["/bin/sh","-c","echo engine-suite-ran"], cwd:$cwd, final:true, engine:true}' > "$IDIR/checks.jsonl"
for i in $(seq 1 10); do IDIR="$IDIR" bash "$ADD" --final "his check $i" -- /usr/bin/true "$i" >/dev/null 2>&1; done
check "his ten are accepted beside the engine's"   '[ "$(jq -c "select(.engine != true)" "$IDIR/checks.jsonl" | grep -c .)" = 10 ]'
out="$(IDIR="$IDIR" bash "$ADD" --final "his check 11" -- /usr/bin/true 11 2>&1)"; rc=$?
check "his eleventh is refused"                    '[ "$rc" != 0 ] && ! jq -e "select(.criterion == \"his check 11\")" "$IDIR/checks.jsonl" >/dev/null'
check "the engine's check is still registered"     'jq -e "select(.engine == true)" "$IDIR/checks.jsonl" >/dev/null'
# The engine's line LAST, as when it is registered after his ten: the cap must not cut it off.
jq -c 'select(.engine == true)' "$IDIR/checks.jsonl" > "$IDIR/e.jsonl"; jq -c 'select(.engine != true)' "$IDIR/checks.jsonl" > "$IDIR/w.jsonl"
cat "$IDIR/w.jsonl" "$IDIR/e.jsonl" > "$IDIR/checks.jsonl"; rm -f "$IDIR/e.jsonl" "$IDIR/w.jsonl"
EVFIN="$(VERIFY_FINAL=1 bash "$ROOT/bin/verify.sh" "$PROJ" cap-final "$IDIR" "$(git -C "$PROJ" rev-parse HEAD)" 2>/dev/null)"
check "the final pass runs the engine's check"     '[ "$(jq -r ".criteria[] | select(.criterion | startswith(\"повний набір XCTest\")) | .status" "$EVFIN")" = pass ]'
check "…and all ten of his"                        '[ "$(jq -r ".criteria[] | select(.criterion | startswith(\"his check\")) | .status" "$EVFIN" | grep -c pass)" = 10 ]'
rm -f "$IDIR/checks.jsonl"
# A final check that itself runs the gate must not inherit the verifier's own final mode: a nested
# verifier in final mode builds and tests nothing (8 Dec, three live gate checks failed only there).
IDIR="$IDIR" bash "$ADD" --final "runs as by hand" -- /bin/sh -c '[ -z "${VERIFY_FINAL:-}" ]' >/dev/null 2>&1
EVFIN="$(VERIFY_FINAL=1 bash "$ROOT/bin/verify.sh" "$PROJ" mode-final "$IDIR" "$(git -C "$PROJ" rev-parse HEAD)" 2>/dev/null)"
check "a final check does not see the verifier's final mode" '[ "$(jq -r ".criteria[] | select(.criterion == \"runs as by hand\") | .status" "$EVFIN")" = pass ]'
rm -f "$IDIR/checks.jsonl"

echo
echo "===== bounded ====="
rm -f "$IDIR/checks.jsonl"
for i in $(seq 1 12); do IDIR="$IDIR" bash "$ADD" "check $i" -- /usr/bin/true "$i" >/dev/null 2>&1; done
check "no more than ten checks are accepted"      '[ "$(grep -c . "$IDIR/checks.jsonl")" -le 10 ]'

echo
echo "===== a wrong command is corrected by registering the same claim again ====="
# At the cap, a broken command could never be fixed: the file is control state, nothing but this
# handle may write it, and it only appended.
out="$(IDIR="$IDIR" bash "$ADD" "check 3" -- /bin/echo fixed 2>&1)"; rc=$?
check "the same words replace the earlier check, even at the cap" '[ "$rc" = 0 ] && printf %s "$out" | grep -q "замінив"'
check "…so there is still one check per claim"     '[ "$(jq -r "select(.criterion==\"check 3\")|.criterion" "$IDIR/checks.jsonl" | grep -c .)" = 1 ]'
check "…carrying the new command"                  '[ "$(jq -r "select(.criterion==\"check 3\")|.argv[0]" "$IDIR/checks.jsonl")" = /bin/echo ]'
check "…and the others are untouched"              '[ "$(grep -c . "$IDIR/checks.jsonl")" = 10 ] && [ "$(jq -r "select(.criterion==\"check 7\")|.argv[0]" "$IDIR/checks.jsonl")" = /usr/bin/true ]'
out="$(IDIR="$IDIR" bash "$ADD" "check 99" -- /usr/bin/true 2>&1)"; rc=$?
check "a NEW claim at the cap is still refused"   '[ "$rc" != 0 ]'

echo
echo "===== the same command under another name replaces it; --remove and --list ====="
# Tenders, 5 Nov: four copies of one command, each under a new name, and the eleventh claim had no room.
rm -f "$IDIR/checks.jsonl"
IDIR="$IDIR" bash "$ADD" "експорт проходить" -- bash scripts/export-tests.sh >/dev/null 2>&1
out="$(IDIR="$IDIR" bash "$ADD" "експорт проходить повністю" -- bash scripts/export-tests.sh 2>&1)"
check "the same command in the same folder replaces the earlier name" '[ "$(grep -c . "$IDIR/checks.jsonl")" = 1 ] && [ "$(jq -r .criterion "$IDIR/checks.jsonl")" = "експорт проходить повністю" ]'
check "…and says which it replaced"                'printf %s "$out" | grep -q "замінив перевірку «експорт проходить»"'
( mkdir -p "$PROJ/sub" && cd "$PROJ/sub" && IDIR="$IDIR" bash "$ADD" "те саме з іншої теки" -- bash scripts/export-tests.sh >/dev/null 2>&1 )
check "the same command from another folder is another check" '[ "$(grep -c . "$IDIR/checks.jsonl")" = 2 ]'
out="$(IDIR="$IDIR" bash "$ADD" --list 2>&1)"
check "--list names them, with their commands"     'printf %s "$out" | grep -q "експорт проходить повністю" && printf %s "$out" | grep -q "export-tests.sh"'
IDIR="$IDIR" bash "$ADD" --remove "те саме з іншої теки" >/dev/null 2>&1
check "--remove takes one away"                    '[ "$(grep -c . "$IDIR/checks.jsonl")" = 1 ] && ! grep -q "з іншої теки" "$IDIR/checks.jsonl"'
check "--remove of a name that is not there is refused" '! IDIR="$IDIR" bash "$ADD" --remove "немає такої" >/dev/null 2>&1'

echo
echo "===== a check's own time limit ====="
# 3 Nov: the export suite took longer than the step limit, and a worker spent an hour splitting it in three.
# (Its limit is then lowered to two seconds in the file, so the verifier's hold on it is seen quickly.)
rm -f "$IDIR/checks.jsonl"
IDIR="$IDIR" bash "$ADD" --timeout 10 "коротка межа" -- sleep 6 >/dev/null 2>&1
check "--timeout is written with the check"        '[ "$(jq -r .timeout "$IDIR/checks.jsonl")" = 10 ]'
check "fewer than ten seconds is refused"          '! IDIR="$IDIR" bash "$ADD" --timeout 3 "x" -- true >/dev/null 2>&1'
check "a timeout that is not a number is refused"  '! IDIR="$IDIR" bash "$ADD" --timeout 3x "x" -- true >/dev/null 2>&1'
out="$(SUPERVISOR_ADD_CHECK_TIMEOUT_MAX=100 IDIR="$IDIR" bash "$ADD" --timeout 5000 "довга" -- sleep 1 2>&1)"
check "above the ceiling it is brought down to it, and said" '[ "$(jq -r "select(.criterion==\"довга\")|.timeout" "$IDIR/checks.jsonl")" = 100 ] && printf %s "$out" | grep -q "стелю"'
jq -c 'if .criterion == "коротка межа" then .timeout = 2 else . end' "$IDIR/checks.jsonl" > "$IDIR/c.tmp" && mv "$IDIR/c.tmp" "$IDIR/checks.jsonl"
SUPERVISOR_VERIFY_STEP_TIMEOUT=60 bash "$ROOT/bin/verify.sh" "$PROJ" add-check-timeout "$IDIR" "$(git -C "$PROJ" rev-parse HEAD)" >/dev/null 2>&1
EVT="$IDIR/evidence/add-check-timeout/evidence.json"
check "the verifier holds the check to its own limit" 'jq -e ".criteria[]|select(.criterion==\"коротка межа\")|.status == \"inconclusive\" and (.note|test(\"2s\"))" "$EVT" >/dev/null'
check "and a check with a longer limit is given it"  'jq -e ".criteria[]|select(.criterion==\"довга\")|.status == \"pass\"" "$EVT" >/dev/null'

echo
echo "===== a new task sets the old checks aside — named in its brief, with the way back ====="
rm -f "$IDIR/checks.jsonl" "$IDIR/checks-set-aside.json"; rm -rf "$IDIR/dispatches"; mkdir -p "$IDIR/dispatches"
IDIR="$IDIR" bash "$ADD" "форма зберігається" -- true form >/dev/null 2>&1
IDIR="$IDIR" bash "$ADD" "звіт будується" -- true report >/dev/null 2>&1
mv "$IDIR/checks.jsonl" "$IDIR/dispatches/OLD.checks.jsonl"
jq -nc --arg f "$IDIR/dispatches/OLD.checks.jsonl" '{dispatch_id:"NEW", file:$f}' > "$IDIR/checks-set-aside.json"
printf '{"id":"NEW"}\n' > "$IDIR/dispatch.json"
prompt="$(compose_task_prompt "$IDIR" "Продовжуй з формою")"
check "the brief names the checks set aside"       'printf %s "$prompt" | grep -q "«форма зберігається», «звіт будується»"'
check "…and how to bring them back"                'printf %s "$prompt" | grep -q -- "--restore-all"'
printf '{"id":"LATER"}\n' > "$IDIR/dispatch.json"
prompt="$(compose_task_prompt "$IDIR" "Інше")"
check "a later task's brief does not repeat it"    '! printf %s "$prompt" | grep -q "відкладено"'
out="$(IDIR="$IDIR" bash "$ADD" --list 2>&1)"
check "--list shows what was set aside"            'printf %s "$out" | grep -q "Відкладені" && printf %s "$out" | grep -q "звіт будується"'
IDIR="$IDIR" bash "$ADD" --restore "форма зберігається" >/dev/null 2>&1
check "--restore brings one back"                  '[ "$(grep -c . "$IDIR/checks.jsonl")" = 1 ] && grep -q "форма зберігається" "$IDIR/checks.jsonl"'
IDIR="$IDIR" bash "$ADD" --restore-all >/dev/null 2>&1
check "--restore-all brings the rest, with no duplicate" '[ "$(grep -c . "$IDIR/checks.jsonl")" = 2 ]'
rm -f "$IDIR/checks.jsonl" "$IDIR/checks-set-aside.json" "$IDIR/dispatch.json"; rm -rf "$IDIR/dispatches"

echo
echo "===== the checks outlive the run folder: a resumed conversation has them ====="
rm -f "$IDIR/checks.jsonl"
IDIR="$IDIR" bash "$ADD" "переживає новий сеанс" -- true session >/dev/null 2>&1
checks_keep "$IDIR"
SAVED="$(mktemp -d)"; mv "$IDIR" "$SAVED/old"; mkdir -p "$IDIR"
checks_restore "$IDIR"
check "a new run folder for the same folder gets them back" 'grep -q "переживає новий сеанс" "$IDIR/checks.jsonl"'
rm -f "$IDIR/checks.jsonl"; checks_forget "$(basename "$IDIR")"
! checks_restore "$IDIR" && ok "…and nothing after a fresh start forgot them" || no "a forgotten set came back"
cp -R "$SAVED/old/." "$IDIR/" 2>/dev/null; rm -rf "$SAVED"
for site in 'night-shift.sh' 'watchdog.sh'; do
  grep -q "checks_keep" "$ROOT/bin/$site" && ok "kept before the folder goes: $site" || no "no checks_keep in $site"
done
grep -q "checks_keep" "$ROOT/hooks/safety-check.sh" && ok "kept before the folder goes: safety-check.sh" || no "no checks_keep in safety-check.sh"
grep -q "checks_restore" "$ROOT/bin/night-shift.sh" && ok "restored by resume" || no "resume does not restore"

echo
echo "===== every run is told the channel exists, not just the visual ones ====="
# A CLI job has no RunSpec at all — which is exactly the run that spent twelve hours failing review
# because it did not know it could register a check.
prompt="$(compose_task_prompt "/tmp/no-such-idir" "Полагодь експорт")"
check "a run with NO runspec is told about add-check"  'printf %s "$prompt" | grep -q "add-check"'
check "…and told what it is for"                       'printf %s "$prompt" | grep -q "ДОКАЗ"'
check "…and that it is not a way to declare success"   'printf %s "$prompt" | grep -q "не спосіб оголосити"'

echo
echo "===== the project's own verify.sh becomes real evidence ====="
# The wrapper case that cost a day: no stack at the root (the real projects are nested repos), but an
# executable verify.sh sitting right there. The verifier used to report `stacks: []` and the reviewer
# read that as "nothing proven", six rounds running.
WRAP="$(mktemp -d)"
( cd "$WRAP" && git init -q && git config user.email t@t && git config user.name t \
  && printf '#!/bin/bash\nexit 0\n' > verify.sh && chmod +x verify.sh \
  && echo x > note.md && git add -A && git commit -qm init >/dev/null 2>&1 \
  && mkdir inner && ( cd inner && git init -q && echo "plugins { id 'x' }" > build.gradle ) )
bash "$ROOT/bin/verify.sh" "$WRAP" wrap-pass >/dev/null 2>&1
EVW="$SUPERVISOR_STATE_DIR/evidence/wrap-pass/evidence.json"
check "a wrapper with no stack still produces evidence" '[ "$(jq -r .overall_status "$EVW")" = pass ]'
check "and it is the project's own script that ran"     'jq -r ".criteria[].criterion" "$EVW" | grep -q "project verify.sh"'

printf '#!/bin/bash\nexit 3\n' > "$WRAP/verify.sh"; chmod +x "$WRAP/verify.sh"
bash "$ROOT/bin/verify.sh" "$WRAP" wrap-fail >/dev/null 2>&1
EVF="$SUPERVISOR_STATE_DIR/evidence/wrap-fail/evidence.json"
check "a failing project script fails the evidence"     '[ "$(jq -r .overall_status "$EVF")" = fail ]'
check "with the real exit code recorded"                '[ "$(jq -r ".criteria[]|select(.criterion==\"project verify.sh\")|.exit_code" "$EVF")" = 3 ]'

# A path with a SPACE — the case that nearly shipped a silent false pass. run_step runs through
# `perl -e 'exec @ARGV'`, and a single argument holding "…/Night Shift/verify.sh" is split on
# whitespace: nothing execs, perl returns 0, and the step would be filed as PASS with an empty log.
# Two of this machine's three real projects have a space in their path.
SPW="$(mktemp -d)/wrap space"; mkdir -p "$SPW"
( cd "$SPW" && git init -q && git config user.email t@t && git config user.name t \
  && printf '#!/bin/bash\necho RAN-FOR-REAL\nexit 4\n' > verify.sh && chmod +x verify.sh \
  && echo x > note.md && git add -A && git commit -qm init >/dev/null 2>&1 )
bash "$ROOT/bin/verify.sh" "$SPW" wrap-space >/dev/null 2>&1
EVS="$SUPERVISOR_STATE_DIR/evidence/wrap-space/evidence.json"
check "a path with a space still RUNS the script"  '[ "$(jq -r ".criteria[]|select(.criterion==\"project verify.sh\")|.exit_code" "$EVS")" = 4 ]'
check "…and its output was really captured"        'grep -q RAN-FOR-REAL "$SUPERVISOR_STATE_DIR/evidence/wrap-space/project-verify-sh.log"'
check "…so a failure is a failure, not a pass"     '[ "$(jq -r .overall_status "$EVS")" = fail ]'
rm -rf "$SPW"

rm -rf "$WRAP"

echo
echo "===== registered checks are verification, even where the folder has no stack ====="
# OMD-1: the main folder held a README and nothing else, the worker registered six checks against the
# repositories it really changed, all six passed — and "no automated verification available" made the
# evidence inconclusive, turning the reviewer's PASS into debt. The same work with NO checks passed.
BARE="$(mktemp -d)"; BI="$SUPERVISOR_STATE_DIR/instances/bare"; mkdir -p "$BI"
( cd "$BARE" && git init -q && git config user.email t@t && git config user.name t && echo "# profile" > README.md && git add -A && git commit -qm init )
jq -nc '{criterion:"the real repository builds", argv:["true"]}' > "$BI/checks.jsonl"
bash "$ROOT/bin/verify.sh" "$BARE" bare-checks "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVB="$SUPERVISOR_STATE_DIR/evidence/bare-checks/evidence.json"
[ -f "$EVB" ] || EVB="$BI/evidence/bare-checks/evidence.json"
check "a green registered check in a folder with no stack is a pass" '[ "$(jq -r .overall_status "$EVB")" = pass ]'
check "…and nothing claims that nothing was available"              '! jq -r ".criteria[].command" "$EVB" | grep -q "(none available)"'
rm -f "$BI/checks.jsonl"
bash "$ROOT/bin/verify.sh" "$BARE" bare-none "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVN="$BI/evidence/bare-none/evidence.json"; [ -f "$EVN" ] || EVN="$SUPERVISOR_STATE_DIR/evidence/bare-none/evidence.json"
check "with nothing registered it is still said plainly"            'jq -r ".criteria[].command" "$EVN" | grep -q "(none available)"'

echo
echo "===== a changed extra repository is verified where the work was done ====="
XR="$(mktemp -d)"
( cd "$XR" && git init -q && git config user.email t@t && git config user.name t \
  && printf 'test:\n\t@echo extra-tests-ran\n' > Makefile && git add -A && git commit -qm init )
printf '%s\037%s\037%s\037%s\n' "$XR" "$(git -C "$XR" rev-parse HEAD)" d 0 > "$BI/extra-repos"
( cd "$XR" && echo y > y.txt && git add y.txt && git commit -qm work )
bash "$ROOT/bin/verify.sh" "$BARE" bare-extra "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVX="$BI/evidence/bare-extra/evidence.json"; [ -f "$EVX" ] || EVX="$SUPERVISOR_STATE_DIR/evidence/bare-extra/evidence.json"
check "the extra repository's own tests are in the evidence"        'jq -r ".criteria[].criterion" "$EVX" | grep -q "$(basename "$XR"): make test"'
check "…they ran inside it, and the evidence passes"                '[ "$(jq -r .overall_status "$EVX")" = pass ] && grep -q extra-tests-ran "$(jq -r ".criteria[] | select(.criterion | endswith(\"make test\")) | .artifact" "$EVX")"'
rm -f "$BI/extra-repos"
( cd "$XR" && printf 'test:\n\t@exit 4\n' > Makefile && git add -A && git commit -qm red )
printf '%s\037%s\037%s\037%s\n' "$XR" "$(git -C "$XR" rev-parse HEAD~2)" d 0 > "$BI/extra-repos"
bash "$ROOT/bin/verify.sh" "$BARE" bare-extra-red "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVR="$BI/evidence/bare-extra-red/evidence.json"; [ -f "$EVR" ] || EVR="$SUPERVISOR_STATE_DIR/evidence/bare-extra-red/evidence.json"
check "a red extra repository fails the evidence"                   '[ "$(jq -r .overall_status "$EVR")" = fail ]'
# The worker said how this repository is verified (its tests need a venv the raw machine lacks):
# its check wins, and the plain `make test` that would fail for the machine's reasons is not run.
jq -nc --arg cwd "$XR" '{criterion:"courses tests in its venv", argv:["true"], cwd:$cwd}' > "$BI/checks.jsonl"
bash "$ROOT/bin/verify.sh" "$BARE" bare-extra-own "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVO="$BI/evidence/bare-extra-own/evidence.json"; [ -f "$EVO" ] || EVO="$SUPERVISOR_STATE_DIR/evidence/bare-extra-own/evidence.json"
check "a repository the worker's own check covers is not auto-verified" '[ "$(jq -r .overall_status "$EVO")" = pass ] && ! jq -r ".criteria[].criterion" "$EVO" | grep -q "make test"'
check "…and the evidence says why"                                  'jq -r ".criteria[] | select(.status == \"skipped\") | .note" "$EVO" | grep -q "checks the worker registered"'
jq -nc --arg d "$XR" '{criterion:"by path", argv:["bash","-c",("cd " + $d + " && true")], cwd:"/elsewhere"}' > "$BI/checks.jsonl"
bash "$ROOT/bin/verify.sh" "$BARE" bare-extra-path "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVP="$BI/evidence/bare-extra-path/evidence.json"; [ -f "$EVP" ] || EVP="$SUPERVISOR_STATE_DIR/evidence/bare-extra-path/evidence.json"
check "…also when the check names the repository by its path"       '[ "$(jq -r .overall_status "$EVP")" = pass ]'
jq -nc --arg d "${XR}-plugin" '{criterion:"a sibling", argv:["bash","-c",("cd " + $d + " && true")], cwd:"/elsewhere"}' > "$BI/checks.jsonl"
bash "$ROOT/bin/verify.sh" "$BARE" bare-extra-sib "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVS="$BI/evidence/bare-extra-sib/evidence.json"; [ -f "$EVS" ] || EVS="$SUPERVISOR_STATE_DIR/evidence/bare-extra-sib/evidence.json"
check "…but a sibling whose name merely starts the same does not count" 'jq -r ".criteria[].criterion" "$EVS" | grep -q "make test"'
rm -f "$BI/checks.jsonl"
SUPERVISOR_EXTRA_REPO_AUTOVERIFY=0 bash "$ROOT/bin/verify.sh" "$BARE" bare-extra-off "$BI" "$(git -C "$BARE" rev-parse HEAD)" >/dev/null 2>&1
EVF2="$BI/evidence/bare-extra-off/evidence.json"; [ -f "$EVF2" ] || EVF2="$SUPERVISOR_STATE_DIR/evidence/bare-extra-off/evidence.json"
check "the operator can turn extra-repository detection off"         '! jq -r ".criteria[].criterion" "$EVF2" | grep -q "make test"'
rm -rf "$BARE" "$XR" "$BI"

echo
[ "$fail" -eq 0 ] && { echo "RESULT: $pass passed, 0 failed"; exit 0; } || { echo "RESULT: $fail failed"; exit 1; }
