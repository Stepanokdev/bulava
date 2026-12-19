#!/bin/bash
# A review that ends (Dec 2026). On real runs 12% of reviews took 5+ rounds and held 40% of all rounds:
# one reviewer's first reading left no list, so every later round read everything again, and a list
# that closed one item and gained a narrower one each round never stalled. Pinned:
#   • a first reading that goes back starts the list — one reviewer's too; the next round is a fix check
#   • after SUPERVISOR_FIX_CHECKS fix checks with items open the run parks for a person with the list,
#     not debt and not another round; a new attempt of the task does not reset the count
#   • his message to a parked run keeps the list and buys SUPERVISOR_FIX_CHECKS_AFTER_MESSAGE more;
#     a new task starts clean
#   • a narrower case of a closed item is reopened under its id, and counts as churn
#   • a real new defect in a fix check still goes back to the worker
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-tmux.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
GATE="$ROOT/hooks/review-gate.sh"
LEDGER="$ROOT/bin/lib/review-ledger.py"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$(mktemp -d)"
unset SUPERVISOR_REVIEW_TEAM SUPERVISOR_PROFILE SUPERVISOR_REPORT_LANGUAGE
export ROOT SUPERVISOR_MAX_REMEDIATIONS=4 SUPERVISOR_MAX_ROUNDS=5 SUPERVISOR_MAX_ROUNDS_HARD=20 SUPERVISOR_STALL_LIMIT=2

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

FAKE="$(mktemp -d)"; export FAKE CALLS="$FAKE/calls"
# A Codex that answers with the text in $FAKE/team (a member of the team) or $FAKE/single.
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
p="${@: -1}"; [ "$p" = - ] && p="$(cat)"
case "$p" in
  *"Prioritize requirements and business correctness"*|*"Prioritize security and data integrity"*|*"Prioritize state transitions and integration"*) role=team ;;
  *) role=single ;;
esac
echo "$role" >> "$CALLS"
printf '%s' "$p" > "$CALLS.$role.prompt"
# Something that happens to the work while the reviewer reads it.
[ -s "$FAKE/during" ] && bash "$FAKE/during" >/dev/null 2>&1
# "{who}" in an answer is the member's own focus, so the team's three answers can differ in wording.
case "$p" in *"Prioritize security"*) who=security ;; *"Prioritize state"*) who=state ;; *) who=contract ;; esac
sed "s/{who}/$who/g" "$FAKE/$role"
exit 0
EOF
chmod +x "$FAKE/codex"
answer(){ printf '%s\n' "$2" > "$FAKE/$1"; }
TR="$(mktemp)"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово"}]}}' > "$TR"
REPOS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$FAKE" "$TR" "$CODEX_SESSIONS_DIR" ${REPOS[@]+"${REPOS[@]}"}; }
[ -n "${KEEP:-}" ] && echo "state: $SUPERVISOR_STATE_DIR" || trap cleanup EXIT

mkcase(){   # [$1=task id]
  RID="conv-run-$RANDOM$RANDOM"
  PROJ="$(mktemp -d)"; REPOS+=("$PROJ")
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t \
      && mkdir src && echo base > src/a.ts && git add -A && git commit -qm init >/dev/null )
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  work
  if [ -n "${1:-}" ]; then
    TID="$1"
    printf '%s\n' "$TID" > "$IDIR/task-id"
    task_create "$TID" "$PROJ" youtrack someone "Add the record model. every role can still open the form." "" ""
    attempt initial
  fi
  rm -f "$CALLS" "$CALLS".*
}
work(){ echo "work $RANDOM" >> "$PROJ/src/a.ts"; git -C "$PROJ" commit -qam work
        jq -nc --arg r "$RID" '{result:"succeeded_changes", summary:"готово", run_id:$r, ts:"2026-11-23 12:00"}' > "$IDIR/outcome.json"; }
attempt(){   # $1=initial|continue — a dispatch record and the attempt on the task
  DID="d-$RANDOM$RANDOM"
  jq -nc --arg d "$DID" '{id:$d, task:"Add the record model"}' > "$IDIR/dispatch.json"
  task_attempt_begin "$TID" "$IDIR" "$DID" "$1"
}
GATE_OUT=""
rungate(){
  GATE_OUT="$(printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "s-$RANDOM" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED="${VERIFIER:-0}" PATH="$FAKE:$PATH" "$GATE" 2>/dev/null)"
}
done_is(){ [ "$(cat "$IDIR/done" 2>/dev/null)" = "$1" ]; }
blocked(){ printf '%s' "$GATE_OUT" | grep -q '"decision"'; }
calls(){ grep -c "^$1\$" "$CALLS" 2>/dev/null || true; }
team_on(){ export SUPERVISOR_REVIEW_TEAM="contract security state"; }
export SUPERVISOR_FIX_CHECKS=3 SUPERVISOR_FIX_CHECKS_AFTER_MESSAGE=2

FIRST="STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the export drops the header REACH: ordinary
2. [acceptance_failure] src/a.ts — commas break the columns REACH: ordinary"
STILL="STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: OPEN — commas still break the columns"

echo "===== one reviewer's first reading starts the list ====="
FOUR="STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the export drops the header REACH: ordinary
2. [acceptance_failure] src/a.ts — commas break the columns REACH: ordinary
3. [acceptance_failure] src/a.ts — dates are in the wrong zone REACH: ordinary
4. [acceptance_failure] src/a.ts — an empty report has no file REACH: ordinary"
mkcase
answer single "$FOUR"; rungate
check "sent back, four items on the list"          'blocked && [ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 4 ]'
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: OPEN — still
T3: OPEN — still
T4: OPEN — still"
work; rungate                                     # fix check 1: T1 closed
check "the next round is a fix check of its ids"   'grep -q "FIX CHECK" "$CALLS.single.prompt" && grep -q "^T2: .*commas break" "$CALLS.single.prompt" && grep -q "fix check 1 of 3" "$CALLS.single.prompt"'
check "the worker is told how many are left"       'blocked && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "перевірок виправлень лишилось 2"'
answer single "STATE: COMPLETE
VERDICT: FAIL
T2: FIXED
T3: OPEN — still
T4: OPEN — still"
work; rungate                                     # fix check 2: T2 closed
check "a closed item is shown as closed to the next fix check" 'grep -A3 "CLOSED EARLIER" "$CALLS.single.prompt" | grep -q "^T1: .*drops the header"'

echo "===== the limit parks for a person ====="
answer single "STATE: COMPLETE
VERDICT: FAIL
T3: FIXED
T4: OPEN — still"
work; rungate                                     # fix check 3: progress every round, but the limit
check "after 3 fix checks: parked for a person"    '! blocked && done_is needs-user'
check "by the limit, not by a stall"               'grep -q "FAIL after 3 fix checks (limit 3 + 0) with 1 item(s) open" "$SUPERVISOR_STATE_DIR/supervisor.log" && ! grep -q "FAIL stalled" "$SUPERVISOR_STATE_DIR/supervisor.log"'
check "not debt, and the reason names the open item" '! done_is debt && grep -rq "Після 3 перевірок виправлень відкритих зауважень лишилось 1 .*Відкриті: T4" "$IDIR"'

echo "===== his message to the parked run, through the real live send: the list stays, two more ====="
# worker-send.sh --mode continue into a live session: a test tmux (lib-tmux.sh) with a pane that shows
# a prompt and starts a turn on Enter. The send clears `done` before it resets the review budget.
LIVE="$(mktemp -d)"; REPOS+=("$LIVE"); mkdir -p "$LIVE/home/.claude/sessions"
STUB="$LIVE/prompt.py"
cat > "$STUB" <<'PY'
import os, sys, tty
tty.setraw(sys.stdin.fileno())
sys.stdout.write("❯ "); sys.stdout.flush()
while True:
    b = os.read(sys.stdin.fileno(), 1)
    if not b:
        break
    if b in (b"\r", b"\n"):
        sys.stdout.write("\r\nworking · esc to interrupt\r\n"); sys.stdout.flush()
    else:
        sys.stdout.write(b.decode("utf-8", "ignore")); sys.stdout.flush()
PY
SESSION="$(session_name "$(slug_for "$PROJ")")"; printf '%s\n' "$SESSION" > "$IDIR/session"
tmux new-session -d -s "$SESSION" "python3 '$STUB'" 2>/dev/null; sleep 1
send_out="$(HOME="$LIVE/home" SUPERVISOR_PROMPT_WAIT=20 SUPERVISOR_INJECT_CALM=1 SUPERVISOR_INJECT_SETTLE=1 \
  bash "$ROOT/bin/worker-send.sh" --mode continue --message-id "123E4567-E89B-12D3-A456-4266141740AA" \
  "$PROJ" - - "$RID" "прийми рішення: давай ще два раунди" 2>&1)"; send_rc=$?
tmux kill-session -t "$SESSION" 2>/dev/null || true
check "the live send delivered it"                 '[ "$send_rc" = 0 ] && printf "%s" "$send_out" | grep -q "TIER=live"'
check "and cleared the park"                       '! done_is needs-user'
check "the list is kept"                           '[ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 1 ] && [ "$(python3 "$LEDGER" fixchecks "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = "3 2" ]'
answer single "STATE: COMPLETE
VERDICT: FAIL
T4: OPEN — still"
work; rm -f "$CALLS" "$CALLS".*; rungate
check "the next round is a fix check, sent back"   'blocked && [ "$(calls single)" = 1 ] && grep -q "fix check 4 of 5" "$CALLS.single.prompt"'
answer single "STATE: COMPLETE
VERDICT: PASS
T4: FIXED"
work; rungate
check "and a fix that closes everything is accepted" 'done_is passed'

echo "===== a limit of 0 is no limit ====="
mkcase
answer single "$FOUR"; rungate
for a in "T1: FIXED" "T2: FIXED" "T3: FIXED" "T1: FIXED"; do
  answer single "STATE: COMPLETE
VERDICT: FAIL
$a
T4: OPEN — still"; work; SUPERVISOR_FIX_CHECKS=0 rungate
done
check "four fix checks, still sent back"           'blocked && ! done_is needs-user'

echo "===== more than six open: the person is given all of them ====="
mkcase
answer single "STATE: COMPLETE
VERDICT: FAIL
$(for i in 1 2 3 4 5 6 7 8 9 10; do echo "$i. [acceptance_failure] src/a.ts — item number $i REACH: ordinary"; done)"; rungate
for k in 1 2 3; do
  answer single "STATE: COMPLETE
VERDICT: FAIL
T$k: FIXED
$(for i in $(seq $((k + 1)) 10); do echo "T$i: OPEN — still"; done)"
  work; rungate
done
# What the person reads: the gate's terminal note for the run (the chat's card and the journal).
PARK_NOTE="$(jq -r 'select(.stage == "run" and .state == "needs-user") | .note // empty' "$IDIR/run-events.jsonl" 2>/dev/null | tail -1)"
check "parked with 7 open"                         'done_is needs-user && printf "%s" "$PARK_NOTE" | grep -q "лишилось 7"'
check "and every one of the 7 ids is in what he reads" '( for i in 4 5 6 7 8 9 10; do printf "%s" "$PARK_NOTE" | grep -q "T$i: .*item number $i" || exit 1; done )'

echo "===== two messages before the next review: the list survives both ====="
mkcase
answer single "$FOUR"; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OPEN — still
T2: OPEN — still
T3: OPEN — still
T4: OPEN — still"
work; rungate; work; rungate                      # nothing closed twice: parked by the stall
check "parked"                                     'done_is needs-user'
reset_review_budget "$IDIR"; reset_review_budget "$IDIR"
check "the list and its count are still there"     '[ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 4 ] && [ "$(python3 "$LEDGER" fixchecks "$SUPERVISOR_STATE_DIR/review-ledger-$RID" | cut -d" " -f1)" = 2 ]'
work; rm -f "$CALLS" "$CALLS".*; rungate
check "and the next review is a fix check of it"   'grep -q "FIX CHECK" "$CALLS.single.prompt" && grep -q "^T4: .*empty report" "$CALLS.single.prompt"'

mkcase
answer single "$FIRST"; rungate
reset_review_budget "$IDIR" "новий запит"
check "a new task starts clean"                    '[ ! -e "$SUPERVISOR_STATE_DIR/review-ledger-$RID" ]'

echo "===== a task's new attempt keeps the count ====="
mkcase "PRJ-$RANDOM"
TL(){ printf '%s' "$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"; }
answer single "$FOUR"; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: OPEN — still
T3: OPEN — still
T4: OPEN — still"
work; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T2: FIXED
T3: OPEN — still
T4: OPEN — still"
work; rungate
check "two fix checks on the task's list"          'blocked && [ "$(python3 "$LEDGER" fixchecks "$(TL)")" = "2 0" ]'
# Stopped from outside, then the bridge's /continue: a new run of the same task.
task_on_stop "$IDIR"
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; rm -f "$IDIR/done"; attempt continue; work
answer single "STATE: COMPLETE
VERDICT: FAIL
T3: OPEN — still
T4: OPEN — still"
rungate
check "the continuation's first fix check is the third: parked" 'done_is needs-user && ! blocked && grep -q "FAIL after 3 fix checks" "$SUPERVISOR_STATE_DIR/supervisor.log"'

echo "===== a task's own ceiling bounds rounds, not the limit or the churn ====="
mkcase "PRJ-$RANDOM"
jq '.pipeline_gates = {roundsCeiling: 30}' "$IDIR/dispatch.json" > "$IDIR/d.tmp" && mv "$IDIR/d.tmp" "$IDIR/dispatch.json"
answer single "$FOUR"; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: OPEN — still
T3: OPEN — still
T4: OPEN — still"
work; rungate
task_on_stop "$IDIR"
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; rm -f "$IDIR/done"; attempt continue
jq '.pipeline_gates = {roundsCeiling: 30}' "$IDIR/dispatch.json" > "$IDIR/d.tmp" && mv "$IDIR/d.tmp" "$IDIR/dispatch.json"
for a in "T2: FIXED
T3: OPEN — still
T4: OPEN — still" "T3: FIXED
T4: OPEN — still"; do
  answer single "STATE: COMPLETE
VERDICT: FAIL
$a"; work; rungate; [ -e "$IDIR/done" ] && break
done
check "--max-rounds 30 and a /continue: still parked after 3 fix checks" 'done_is needs-user && grep -q "FAIL after 3 fix checks" "$SUPERVISOR_STATE_DIR/supervisor.log"'
mkcase
jq -n '{id:"d", task:"x", pipeline_gates:{roundsCeiling:30}}' > "$IDIR/dispatch.json"
answer single "$FOUR"; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: OPEN — still
T3: OPEN — still
T4: OPEN — still"
work; rungate
LOGN=$(wc -l < "$SUPERVISOR_STATE_DIR/supervisor.log")
answer single "STATE: COMPLETE
VERDICT: FAIL
T2: FIXED
T1: OPEN — the same case, another input
T3: OPEN — still
T4: OPEN — still"
work; rungate                                     # closed one, reopened one: churn 1
answer single "STATE: COMPLETE
VERDICT: FAIL
T3: FIXED
T2: OPEN — the same case, another place
T1: OPEN — still
T4: OPEN — still"
work; rungate                                     # again: churn 2
check "two reopenings in a row park it, ceiling or not" 'done_is needs-user && tail -n +$((LOGN + 1)) "$SUPERVISOR_STATE_DIR/supervisor.log" | grep -q "churn 2"'

echo "===== a scoped run and a report the app asked for keep a list too ====="
mkcase
printf '%s' '{"schema":1,"mode":"patch","write_paths":["src/**"],"objective":"export","acceptance":["export works"]}' > "$IDIR/runspec.json"
answer single "$FIRST"; rungate
check "a scoped run's first FAIL starts a list"    'blocked && [ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 2 ]'
work; rm -f "$CALLS" "$CALLS".*; answer single "$STILL"; rungate
check "and its next round is a fix check"          'grep -q "FIX CHECK" "$CALLS.single.prompt" && blocked'
mkcase
jq -n '{id:"d", task:"[BULAVA] The app asks for a report on the work already done in this conversation — only the report"}' > "$IDIR/dispatch.json"
answer single "$FIRST"; rungate
check "a report the app asked for: a list"         '[ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 2 ]'
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OPEN — still
T2: OPEN — still"
work; rungate; work; rungate
check "and at its ceiling it is still accepted with the notes" 'done_is debt'

echo "===== a narrower case of a closed item is reopened, and counts as churn ====="
T="$(mktemp -d)"; REPOS+=("$T")
printf '%s\n' "1. [acceptance_failure] v — accepts 40 000 from 40 000 courses REACH: ordinary" "2. [acceptance_failure] w — other REACH: ordinary" > "$T/a"
python3 "$LEDGER" init "$T/l" "$T/a" "[]" one >/dev/null
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: FIXED" "T2: OPEN — still" > "$T/b"
python3 "$LEDGER" apply "$T/l" "$T/b" "[]" >/dev/null
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: OPEN — the same check accepts 12 GB from 12 TB" "T2: FIXED" > "$T/c"
r="$(python3 "$LEDGER" apply "$T/l" "$T/c" "[]")"
check "T1 reopened under its id, not a new N item" '[ "$(printf "%s" "$r" | jq -c .reopened)" = "[\"T1\"]" ] && [ "$(printf "%s" "$r" | jq -c .added)" = "[]" ] && [ "$(printf "%s" "$r" | jq -c .open)" = "[\"T1\"]" ]'
check "a closing that reopens another is churn"    '[ "$(printf "%s" "$r" | jq .churn)" = 1 ]'
printf '%s\n' "1. [acceptance_failure] a — one REACH: ordinary" "2. [acceptance_failure] b — one, said again REACH: ordinary" "3. [acceptance_failure] c — other REACH: ordinary" > "$T/d1"
python3 "$LEDGER" init "$T/m2" "$T/d1" "[]" >/dev/null                  # a team's: grouping asked for
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T2: SAME AS T1" "DUPLICATES: NAMED" "T1: FIXED" "T3: OPEN — still" > "$T/d2"
python3 "$LEDGER" apply "$T/m2" "$T/d2" "[]" >/dev/null
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T2: OPEN — a narrower case" "T3: FIXED" > "$T/d3"
r2="$(python3 "$LEDGER" apply "$T/m2" "$T/d3" "[]")"
check "reopened through its duplicate: T2 OPEN reopens T1" '[ "$(printf "%s" "$r2" | jq -c .reopened)" = "[\"T1\"]" ] && [ "$(printf "%s" "$r2" | jq -c .open)" = "[\"T1\"]" ]'

echo "===== a real new defect in a fix check still goes back ====="
mkcase
answer single "$FIRST"; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: FIXED
1. [acceptance_failure] src/a.ts — the link in the report opens the invite page REACH: ordinary"
work; rungate
check "sent back with the new item on the list"    'blocked && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "the link in the report" && [ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 1 ]'

echo; echo "fix-check limit: $pass passed, $fail failed"
[ "$fail" = 0 ]
