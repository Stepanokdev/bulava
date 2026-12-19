#!/bin/bash
# What a heavy command has cost in this project, shown before the worker runs it again
# (hooks/command-time.sh, bin/lib/command-time.py). A platform upgrade, 8 Dec: a 224-minute image build
# to run one 16-minute check. Pinned:
#   • durations come from the transcript: a foreground command from its call to its result, a
#     background one (or one moved to the background) from its call to the notification it ended —
#     never the instant "running in background" result
#   • a heavy kind that took ten minutes or more here is stopped once per session and kind, with the
#     numbers; the same command again goes through; after an hour it is asked once more
#   • a cheap kind, a kind with no history, a light command, a run nobody supervises: never stopped
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
HOOK="$ROOT/hooks/command-time.sh"; LIB="$ROOT/bin/lib/command-time.py"
pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }
T="$(mktemp -d)"; trap 'rm -rf "$SUPERVISOR_STATE_DIR" "$T"' EXIT

# A transcript: an image build in the background (40 min to its notification), xcodebuild in the
# foreground (15 min), one moved to the background by Claude Code (finished 25 min later), pytest
# three times (30 s each), and a heavy command still running.
TR="$T/proj/sess-1.jsonl"; mkdir -p "$T/proj"
python3 - "$TR" <<'PY'
import json, sys
rows = []
def call(i, t, cmd, bg=False):
    rows.append({"type": "assistant", "timestamp": t, "message": {"content": [{"type": "tool_use", "id": i, "name": "Bash",
                 "input": {"command": cmd, "run_in_background": bg}}]}})
def result(i, t, text):
    rows.append({"type": "user", "timestamp": t, "message": {"content": [{"type": "tool_result", "tool_use_id": i, "content": text}]}})
def note(t, tid, st="completed"):
    rows.append({"type": "user", "timestamp": t, "message": {"content": "<task-notification>\n<task-id>%s</task-id>\n<status>%s</status>\n</task-notification>" % (tid, st)}})
call("u1", "2026-12-08T09:00:00Z", "cd /p && tutor images build openedx", bg=True)
result("u1", "2026-12-08T09:00:01Z", "Command running in background with ID: b1.")
note("2026-12-08T09:40:00Z", "b1")
call("u2", "2026-12-08T10:00:00Z", "xcodebuild test -scheme App")
result("u2", "2026-12-08T10:15:00Z", "** TEST SUCCEEDED **")
call("u3", "2026-12-08T11:00:00Z", "xcodebuild build -scheme App")
result("u3", "2026-12-08T11:10:00Z", "Command was moved to the background (ID: b3) after running for 600s")
note("2026-12-08T11:25:00Z", "b3", "failed")
for k in range(3):
    call("p%d" % k, "2026-12-08T12:0%d:00Z" % k, "pytest -q")
    result("p%d" % k, "2026-12-08T12:0%d:30Z" % k, "3 passed")
call("u9", "2026-12-08T13:00:00Z", "docker build -t x .", bg=True)
result("u9", "2026-12-08T13:00:01Z", "Command running in background with ID: b9.")
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
H="$T/hist.jsonl"
python3 "$LIB" scan "$TR" "$H"
dur(){ jq -r --arg i "$1" 'select(.id == $i) | .secs' "$H"; }
echo "===== durations from the transcript ====="
check "a background build: from its call to its notification (40 min)" '[ "$(dur u1)" = 2400 ]'
check "a foreground xcodebuild: to its result (15 min)"   '[ "$(dur u2)" = 900 ]'
check "moved to the background: to its notification (25 min), not the 10 min of its first result" '[ "$(dur u3)" = 1500 ]'
check "a heavy command still running is not counted"     '[ -z "$(dur u9)" ]'
check "pytest three times, 30 s each"                    '[ "$(jq -r "select(.kind == \"повний набір тестів\") | .secs" "$H" | sort -u)" = 30 ]'
python3 "$LIB" scan "$TR" "$H"
check "scanning twice adds nothing"                      '[ "$(wc -l < "$H" | tr -d " ")" = 6 ]'
check "light commands are no kind"                       '[ -z "$(python3 "$LIB" classify "ls -la")" ] && [ -z "$(python3 "$LIB" classify "pytest tests/a.py::test_one")" ]'

echo "===== what runs, not what is named ====="
kind(){ python3 "$LIB" classify "$1"; }
for c in "./gradlew :app:testProdDebugUnitTest" "./gradlew testDebugUnitTest" "bash -c \"cd app && ./gradlew assembleDebug\""; do
  check "gradle: $c" '[ "$(kind "$c")" = gradle ]'
done
for c in "xcodebuild -scheme App" "xcodebuild test -scheme 'Night Shift' > log.txt"; do
  check "xcodebuild: $c" '[ "$(kind "$c")" = xcodebuild ]'
done
check "a whole suite: bash engine/tests/run-all.sh"      '[ "$(kind "bash engine/tests/run-all.sh")" = "повний набір тестів" ]'
check "an image build behind cd and a pipe"              '[ "$(kind "cd /x && docker compose -f a.yml build lms 2>&1 | tail -5")" = "збірка образу" ]'
check "a migration run in a service"                     '[ "$(kind "tutor local run lms ./manage.py lms migrate")" = "міграція чи відновлення даних" ]'
for c in 'rg "run-all.sh" engine' 'echo "docker build"' "cat engine/tests/run-all.sh" "tail -100 engine/tests/run-all.sh" \
         "git diff -- engine/tests/run-all.sh" "xcodebuild -list" "pytest tests/a.py" 'grep -n "gradlew test" README.md'; do
  check "named, not run: $c" '[ -z "$(kind "$c")" ]'
done

echo "===== a line that sends its work to the background is not measured ====="
TRD="$T/det.jsonl"
python3 - "$TRD" <<'PY'
import json, sys
rows = [{"type": "assistant", "timestamp": "2026-12-08T09:00:00Z", "message": {"content": [{"type": "tool_use", "id": "d1", "name": "Bash",
         "input": {"command": "nohup docker build . >build.log 2>&1 &"}}]}},
        {"type": "user", "timestamp": "2026-12-08T09:00:02Z", "message": {"content": [{"type": "tool_result", "tool_use_id": "d1", "content": ""}]}}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
HD="$T/det-hist.jsonl"; python3 "$LIB" scan "$TRD" "$HD"
check "nohup … & is not two seconds of a build"          '[ ! -s "$HD" ]'

echo "===== the history keeps no command text ====="
TRS="$T/secret.jsonl"
# Put together at run time: written whole in this file it would itself look like a leaked key to the
# export's secret audit (bin/publish-engine.sh).
SECRET="$(printf '%s-%s' sk SYNTHETIC-SECRET-1234567890abcdef)"
python3 - "$TRS" "$SECRET" <<'PY'
import json, sys
rows = [{"type": "assistant", "timestamp": "2026-12-08T09:00:00Z", "message": {"content": [{"type": "tool_use", "id": "s1", "name": "Bash",
         "input": {"command": "docker build --build-arg TOKEN=%s ." % sys.argv[2]}}]}},
        {"type": "user", "timestamp": "2026-12-08T09:20:00Z", "message": {"content": [{"type": "tool_result", "tool_use_id": "s1", "content": "built"}]}}]
open(sys.argv[1], "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
HS="$T/secret-hist.jsonl"; python3 "$LIB" scan "$TRS" "$HS"
check "a token in the command is not in the history"     '[ -s "$HS" ] && grep -q "$SECRET" "$TRS" && ! grep -q "$SECRET" "$HS"'
printf '%s\n' '{"id":"old1","kind":"збірка образу","sig":"docker build --build-arg PASSWORD=hunter2-OLD .","start":1765000000,"secs":1200}' >> "$HS"
python3 "$LIB" hint "$HS" "docker build ." >/dev/null
check "a record written with text before is rewritten without it" '! grep -q "hunter2-OLD" "$HS" && grep -q "\"old1\"" "$HS"'

echo "===== the last run is the latest, whatever order the sessions were read in ====="
HL="$T/last-hist.jsonl"
SIG="$(python3 -c 'import importlib.util as u, sys; s = u.spec_from_file_location("c", sys.argv[1]); m = u.module_from_spec(s); s.loader.exec_module(m); print(m.sig("tutor images build openedx"))' "$LIB")"
printf '%s\n' "{\"id\":\"n\",\"kind\":\"збірка образу\",\"sig\":\"$SIG\",\"start\":1765200000,\"secs\":1200}" \
               "{\"id\":\"o\",\"kind\":\"збірка образу\",\"sig\":\"$SIG\",\"start\":1765100000,\"secs\":600}" > "$HL"
check "the newer run (20 min) is the last one, not the one read last (10 min)" 'python3 "$LIB" hint "$HL" "tutor images build openedx" | grep -q "останній раз 20 хв"'

echo "===== the hook ====="
P="$(canon_path "$(mktemp -d)")"; mkdir -p "$P"
IDIR="$(instance_dir "$(slug_for "$P")")"; mkdir -p "$IDIR"
printf '%s\n' "$P" > "$IDIR/project"; echo run-ct > "$IDIR/run-id"
cp "$TR" "$T/proj/sess-2.jsonl"
hook(){   # $1 = command  [$2 = session]
  jq -nc --arg c "$1" --arg cwd "$P" --arg tr "$T/proj/sess-2.jsonl" --arg s "${2:-s1}" \
    '{hook_event_name:"PreToolUse", tool_name:"Bash", tool_input:{command:$c}, cwd:$cwd, transcript_path:$tr, session_id:$s}' \
    | ORCHESTRATOR_RUN_ID=run-ct bash "$HOOK" 2>/dev/null
}
out="$(hook "tutor images build openedx --no-cache")"
check "a heavy kind that took long here is stopped, with the numbers" 'printf "%s" "$out" | jq -e ".hookSpecificOutput.permissionDecision == \"deny\"" >/dev/null && printf "%s" "$out" | jq -r .hookSpecificOutput.permissionDecisionReason | grep -q "«збірка образу» у цьому проєкті: 1 запусків, медіана 40 хв, найдовший 40 хв"'
check "and asked whether a narrower step would do"      'printf "%s" "$out" | jq -r .hookSpecificOutput.permissionDecisionReason | grep -q "вужчий крок"'
check "the same command again goes through"            '[ -z "$(hook "tutor images build openedx --no-cache")" ]'
check "another command of that kind in the session goes through too" '[ -z "$(hook "docker build -t y .")" ]'
check "xcodebuild, another kind, is asked once"         'hook "xcodebuild test -scheme App" | grep -q "«xcodebuild»"'
check "pytest, cheap here, is never stopped"            '[ -z "$(hook "pytest -q")" ]'
check "a kind with no history here is not stopped"      '[ -z "$(hook "./gradlew test")" ]'
check "a light command is not stopped"                  '[ -z "$(hook "git status")" ]'
check "another session is asked again"                  'hook "tutor images build openedx" s2 | grep -q deny'
touch -t 202001010000 "$IDIR/command-times-asked/"*
check "an hour later it is asked again"                 'hook "tutor images build openedx" | grep -q deny'
check "SUPERVISOR_COMMAND_TIME_HINT=0 turns it off"     '[ -z "$(SUPERVISOR_COMMAND_TIME_HINT=0 hook "xcodebuild test -scheme Z" s3)" ]'
echo "===== a fresh session: the earlier sessions count before its first heavy command ====="
P2="$(canon_path "$(mktemp -d)")"
I2="$(instance_dir "$(slug_for "$P2")")"; mkdir -p "$I2"; printf '%s\n' "$P2" > "$I2/project"; echo run-ct2 > "$I2/run-id"
mkdir -p "$T/proj2"; cp "$TR" "$T/proj2/earlier.jsonl"; : > "$T/proj2/now.jsonl"
fresh(){ jq -nc --arg c "$1" --arg cwd "$P2" --arg tr "$T/proj2/now.jsonl" \
  '{hook_event_name:"PreToolUse", tool_name:"Bash", tool_input:{command:$c}, cwd:$cwd, transcript_path:$tr, session_id:"new"}' \
  | ORCHESTRATOR_RUN_ID=run-ct2 bash "$HOOK" 2>/dev/null; }
check "the first heavy command of an empty session is stopped by the earlier session's numbers" 'fresh "tutor images build openedx" | grep -q "«збірка образу» у цьому проєкті: 1 запусків"'
check "and the import is marked done"                   '[ -e "$I2/command-times.backfilled" ]'
rm -rf "$P2"

Q="$(canon_path "$(mktemp -d)")"
unsupervised(){ jq -nc --arg c "tutor images build x" --arg cwd "$Q" \
  '{hook_event_name:"PreToolUse", tool_name:"Bash", tool_input:{command:$c}, cwd:$cwd, session_id:"s9"}' | bash "$HOOK" 2>/dev/null; }
check "a folder no run supervises: nothing"             '[ -z "$(unsupervised)" ]'
check "the project's folder is not written to"          '[ -z "$(ls -A "$P")" ]'
check "the hook is installed for workers"                'grep -q "hooks/command-time.sh" "$ROOT/install.sh"'
rm -rf "$Q" "$P"

echo; echo "command time: $pass passed, $fail failed"
[ "$fail" = 0 ]
