#!/bin/bash
# A review that converges instead of going round for a day (a server task, Nov 2026: 14 hours, two
# attempts, a 43-minute suite before every round). Pinned:
#   • REACH: a blocking item the reviewer marks rare is advisory — it neither blocks nor joins the ledger
#   • progress is the open count going down: closing one id while a fix brings a new blocker is not
#     progress, and two such rounds park the run, saying that every fix opens a new blocker
#   • [spec_conflict] parks the run with a question for the task's author (needs_input), the worker
#     gets no FAIL
#   • a task keeps one ledger across attempts: a continuation is a fix check of the same ids, an older
#     run-keyed ledger is taken over, the brief lists what is open
#   • a stop closes the attempt on the task record with the commits it left
#   • `add-check --final` runs once, after the review passes; a failure there sends the work back
#   • every way to acceptance goes through it (an advisory-only FAIL too); nothing readable parks for a
#     person, never debt; a long check repeats its step; an edit while it runs is not accepted
#   • a report's review: advisory and rare items pass, an ordinary one goes back, [spec_conflict] asks
#   • a stopped or superseded attempt is never settled by a late verdict
set -u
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

echo "===== the ledger: REACH and net progress ====="
T="$(mktemp -d)"; REPOS+=("$T")
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" \
  "1. [regression_from_patch] a.py — a caller that catches AccessError and continues REACH: rare" \
  "2. [regression_from_patch] a.py — the form no longer opens REACH: ordinary" \
  "3. [acceptance_failure] **REACH:** Rare — seed renamed then recreated" > "$T/ans"
python3 "$LEDGER" reach "$T/ans" > "$T/out"
check "rare is re-tagged [related_improvement]"     'grep -q "^1. \[related_improvement\] a.py — a caller" "$T/out" && grep -q "^3. \[related_improvement\]" "$T/out"'
check "ordinary keeps its tag"                      'grep -q "^2. \[regression_from_patch\] a.py — the form no longer opens" "$T/out"'
python3 "$LEDGER" init "$T/l" "$T/ans" "[]" one >/dev/null
check "only the ordinary item joins the ledger"     '[ "$(python3 "$LEDGER" open "$T/l" | cut -d: -f1 | tr "\n" " ")" = "T1 " ]'
printf '%s\n' "1. [regression_from_patch] x — one REACH: ordinary" "2. [acceptance_failure] y — two REACH: ordinary" > "$T/a1"
python3 "$LEDGER" init "$T/m" "$T/a1" "[]" one >/dev/null
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: FIXED" "T2: OPEN — still" "1. [regression_from_patch] z — the fix broke the list REACH: ordinary" > "$T/a2"
r2="$(python3 "$LEDGER" apply "$T/m" "$T/a2" "[]")"
check "an id closed and a new blocker: churn, not a stall" '[ "$(printf "%s" "$r2" | jq .stall)" = 0 ] && [ "$(printf "%s" "$r2" | jq .churn)" = 1 ]'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T2: OPEN — still" "N1: FIXED" "1. [regression_from_patch] w — the guard leaks names REACH: ordinary" > "$T/a3"
r3="$(python3 "$LEDGER" apply "$T/m" "$T/a3" "[]")"
check "again: churn 2"                              '[ "$(printf "%s" "$r3" | jq .stall)" = 0 ] && [ "$(printf "%s" "$r3" | jq .churn)" = 2 ]'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T2: FIXED" "N2: OPEN — still" > "$T/a4"
r4="$(python3 "$LEDGER" apply "$T/m" "$T/a4" "[]")"
check "fewer open is progress again"                '[ "$(printf "%s" "$r4" | jq .stall)" = 0 ] && [ "$(printf "%s" "$r4" | jq .churn)" = 0 ]'
# 9 Dec, a piece of a long project: 16 → 1 open, a round that closed nothing, then the last one closed
# with three new blockers. One count read the last two as "no progress twice" and parked the piece
# with blockers its worker had not been shown.
printf '%s\n' "1. [acceptance_failure] p — one REACH: ordinary" "2. [acceptance_failure] q — two REACH: ordinary" > "$T/b1"
python3 "$LEDGER" init "$T/p" "$T/b1" "[]" one >/dev/null
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T1: FIXED" "T2: OPEN — still" > "$T/b2"
python3 "$LEDGER" apply "$T/p" "$T/b2" "[]" >/dev/null
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T2: OPEN — still" > "$T/b3"
q3="$(python3 "$LEDGER" apply "$T/p" "$T/b3" "[]")"
check "nothing closed: stall 1"                     '[ "$(printf "%s" "$q3" | jq .stall)" = 1 ] && [ "$(printf "%s" "$q3" | jq .churn)" = 0 ]'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "T2: FIXED" \
  "1. [regression_from_patch] n1 — new REACH: ordinary" "2. [regression_from_patch] n2 — new REACH: ordinary" "3. [regression_from_patch] n3 — new REACH: ordinary" > "$T/b4"
q4="$(python3 "$LEDGER" apply "$T/p" "$T/b4" "[]")"
check "then the last one closed, three new: not a second stall" '[ "$(printf "%s" "$q4" | jq .stall)" = 0 ] && [ "$(printf "%s" "$q4" | jq .churn)" = 1 ] && [ "$(printf "%s" "$q4" | jq ".open | length")" = 3 ]'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "N1: OPEN — still" "N2: OPEN — still" "N3: OPEN — still" > "$T/b5"
q5="$(python3 "$LEDGER" apply "$T/p" "$T/b5" "[]")"
check "a round that neither closes nor adds keeps the churn count" '[ "$(printf "%s" "$q5" | jq .stall)" = 1 ] && [ "$(printf "%s" "$q5" | jq .churn)" = 1 ]'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "N1: FIXED" "N2: OPEN — still" "N3: OPEN — still" "1. [regression_from_patch] n4 — new REACH: ordinary" > "$T/b6"
q6="$(python3 "$LEDGER" apply "$T/p" "$T/b6" "[]")"
check "so the two cannot take turns for ever: churn 2" '[ "$(printf "%s" "$q6" | jq .churn)" = 2 ]'
python3 "$LEDGER" rearm "$T/p"
check "rearm keeps the open items and starts the counts again" '[ "$(jq .stall "$T/p")" = 0 ] && [ "$(jq .churn "$T/p")" = 0 ] && [ "$(python3 "$LEDGER" count "$T/p")" = 3 ]'
printf '%s\n' "1. [spec_conflict] QUOTE: \"no migration\" — add one" "2. [acceptance_failure] q — real REACH: ordinary" > "$T/a5"
python3 "$LEDGER" init "$T/s" "$T/a5" "[]" one >/dev/null
check "[spec_conflict] is not a ledger item"        '[ "$(python3 "$LEDGER" count "$T/s")" = 1 ]'

echo "===== a rare regression in a fix check does not block ====="
team_on; mkcase
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the empty state is missing REACH: ordinary"
rungate
check "the team's FAIL starts the ledger"           'blocked && [ "$(calls team)" = 3 ]'
work
# The three members said the same thing: T1..T3, one defect.
answer single "STATE: COMPLETE
VERDICT: FAIL
DUPLICATES: NAMED
T1: FIXED
T2: SAME AS T1
T3: SAME AS T1
1. [regression_from_patch] src/a.ts — a caller that catches the error and continues REACH: rare"
rungate
check "the fix check asks for REACH"                'grep -q "REACH: rare" "$CALLS.single.prompt"'
check "rare only: the work is accepted"             'done_is passed && ! blocked'

echo "===== the run's clock starts again from a round that left the list shorter ====="
# 10 Dec: 7 → 3 → 1 open items over three rounds, each round two hours of work and checks apart, and
# the fourth hand-in was parked by the 8-hour clock, counted from the run's start, before any review.
age_clock() { python3 -c 'import os,sys,time; t=time.time()-7*3600; os.utime(sys.argv[1],(t,t))' "$IDIR/started-at"; }
clock_age() { echo $(( $(date +%s) - $(stat -f %m "$IDIR/started-at" 2>/dev/null || echo 0) )); }
mkcase
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — one REACH: ordinary
2. [acceptance_failure] src/a.ts — two REACH: ordinary"
rungate; work
: > "$IDIR/started-at"; age_clock
answer single "STATE: COMPLETE
VERDICT: FAIL
DUPLICATES: NONE
T1: FIXED
T2: OPEN — still"
rungate
check "a round that closed an item restarts the clock" 'blocked && [ "$(clock_age)" -lt 600 ]'
work; age_clock
answer single "STATE: COMPLETE
VERDICT: FAIL
T2: FIXED
1. [regression_from_patch] src/a.ts — the fix broke the list REACH: ordinary"
rungate
check "a round that only swapped one blocker for another does not" 'blocked && [ "$(clock_age)" -gt 20000 ]'
work
python3 -c 'import os,sys,time; t=time.time()-9*3600; os.utime(sys.argv[1],(t,t))' "$IDIR/started-at"
rungate
check "and a review going nowhere for that long is still handed to a person" 'done_is needs-user && grep -q "run age" "$SUPERVISOR_STATE_DIR/supervisor.log"'

echo "===== nothing closed for two rounds: parked, and the reason is said ====="
mkcase
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — one REACH: ordinary"
rungate; work
answer single "STATE: COMPLETE
VERDICT: FAIL
DUPLICATES: NONE
T1: OPEN — still"
rungate; work
rungate
check "parked for a person"                         'done_is needs-user && ! blocked'
check "the journal's terminal event says why"       'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "не закрило жодного зауваження"'
check "and so does the run's own record, which the chat shows" 'jq -r "select(.stage == \"run\") | .note // empty" "$IDIR/run-events.jsonl" | tail -1 | grep -q "не закрило жодного зауваження"'

echo "===== every fix opens a new blocker: parked after two rounds ====="
mkcase
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — one REACH: ordinary
2. [acceptance_failure] src/a.ts — two REACH: ordinary"
rungate; work
answer single "STATE: COMPLETE
VERDICT: FAIL
DUPLICATES: NONE
T1: FIXED
T2: OPEN — still
1. [regression_from_patch] src/a.ts — the fix broke the list REACH: ordinary"
rungate
check "round 2 goes back"                           'blocked && ! done_is needs-user'
check "and does not promise rounds the stall rule would not give" 'printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "зупинюсь, якщо 2 раунди поспіль" && ! printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "можливих"'
work
answer single "STATE: COMPLETE
VERDICT: FAIL
T2: OPEN — still
N1: FIXED
1. [regression_from_patch] src/a.ts — the new guard leaks names REACH: ordinary"
rungate
check "round 3: parked for a person"                'done_is needs-user && ! blocked'
check "saying every fix opens a new blocker"        'grep -q "churn 2" "$SUPERVISOR_STATE_DIR/supervisor.log" && grep -rq "Кожне виправлення відкриває новий блокер" "$IDIR" "$SUPERVISOR_STATE_DIR" 2>/dev/null'
unset SUPERVISOR_REVIEW_TEAM

echo "===== the task's own decision disputed: a question for its author ====="
mkcase "PRJ-$RANDOM"
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [spec_conflict] QUOTE: \"every role can still open the form\" — a reader sees the record's name; I would hide it
2. [related_improvement] src/a.ts — the empty state could say more"
rungate
check "the worker gets no FAIL"                     '! blocked && done_is needs-user'
check "the task waits for an answer"                '[ "$(task_get "$TID" .state)" = needs_input ] && [ "$(task_get "$TID" .state_reason)" = spec_conflict ]'
check "the question quotes the task"                'task_get "$TID" .question.text | grep -q "every role can still open the form" && [ "$(task_get "$TID" ".question.options | length")" = 2 ]'
check "the record's question file is gone"          '[ ! -e "$IDIR/gate-question.json" ]'

echo "===== a task keeps its ledger across attempts ====="
team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — upgrade on a base with requests is not proven REACH: ordinary"
rungate
TLEDGER="$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"
check "the ledger is the task's"                    '[ -s "$TLEDGER" ] && [ ! -e "$SUPERVISOR_STATE_DIR/review-ledger-$RID" ]'
# Stopped from outside before the next verdict, as a bridge's timeout does.
task_on_stop "$IDIR"
check "the stop closes the attempt"                 '[ "$(task_get "$TID" ".attempts[-1].result")" = stopped ] && [ -n "$(task_get "$TID" ".attempts[-1].ended_at")" ]'
check "with the commits it left"                    '[ "$(task_get "$TID" ".repos | length")" -ge 1 ] && [ -n "$(task_get "$TID" ".repos[0].head_sha // .repos[0].sha // .repos[0].path")" ]'
check "and the task state is the bridge's to set"   '[ "$(task_get "$TID" .state)" = running ]'
check "night-shift stop does it"                    'grep -q "task_on_stop \"\$idir\"" "$ROOT/bin/night-shift.sh"'
BRIEF="$(task_brief "$TID" "/continue" youtrack someone)"
check "the continuation brief lists the open ids"   'printf "%s" "$BRIEF" | grep -q "Що лишилось відкритим" && printf "%s" "$BRIEF" | grep -q "^T1: .*upgrade on a base"'
check "and where the work is"                       'printf "%s" "$BRIEF" | grep -A2 "Де робота зараз" | grep -q "$(basename "$PROJ")"'
# The continuation: a new run of the same task.
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; attempt continue; work; rm -f "$CALLS" "$CALLS".*
answer single "STATE: COMPLETE
VERDICT: PASS
DUPLICATES: NAMED
T1: FIXED
T2: SAME AS T1
T3: SAME AS T1"
rungate
check "the continuation is a fix check, not the team again" '[ "$(calls team)" = 0 ] && [ "$(calls single)" = 1 ] && grep -q "FIX CHECK" "$CALLS.single.prompt" && grep -q "^T1: .*upgrade on a base" "$CALLS.single.prompt"'
check "and passes on the same id"                   'done_is passed && [ ! -e "$TLEDGER" ]'

echo "===== an older attempt's run ledger is taken over ====="
mkcase "PRJ-$RANDOM"
OLD="$RID"; printf '%s\n' "1. [acceptance_failure] src/a.ts — N4 left open REACH: ordinary" > "$FAKE/old"
python3 "$LEDGER" init "$SUPERVISOR_STATE_DIR/review-ledger-$OLD" "$FAKE/old" "[]" one >/dev/null
jq '.stall = 2 | .churn = 2' "$SUPERVISOR_STATE_DIR/review-ledger-$OLD" > "$FAKE/l.tmp" && mv "$FAKE/l.tmp" "$SUPERVISOR_STATE_DIR/review-ledger-$OLD"
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; attempt continue; work; rm -f "$CALLS" "$CALLS".*
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OPEN — still there"
rungate
check "a new attempt starts its no-progress count again" '[ "$(jq .stall "$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")")" = 1 ] && [ "$(jq -r .run "$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")")" = "$RID" ]'
check "the old run's ledger became the task's"      '[ ! -e "$SUPERVISOR_STATE_DIR/review-ledger-$OLD" ] && [ -s "$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")" ]'
check "and the review checked its id"               '[ "$(calls team)" = 0 ] && grep -q "N4 left open" "$CALLS.single.prompt"'
unset SUPERVISOR_REVIEW_TEAM

echo "===== add-check --final: once, after the review passes ====="
mkcase
CNT="$FAKE/count"; : > "$CNT.quick"; : > "$CNT.heavy"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" "quick" -- bash -c "echo q >> '$CNT.quick'" >/dev/null \
  && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final --timeout 60 "full suite" -- bash -c "echo h >> '$CNT.heavy'; [ ! -e '$FAKE/heavy-fails' ]" >/dev/null )
check "registered as final"                         'jq -s -e "map(select(.criterion == \"full suite\"))[0].final == true" "$IDIR/checks.jsonl" >/dev/null'
check "the list says so"                            '( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --list ) | grep -q "фінальна"'
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — not yet REACH: ordinary"
export VERIFIER=1
rungate; work
# A first reading that goes back starts the list; the rounds after it are fix checks of its ids.
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OPEN — not yet"
for k in 2 3; do rungate; work; done
# The quick check passed in round 1; the fix rounds carry it (owed on the final tree), and it runs
# again in the final pass, with the heavy one (test-cheaper-checks.sh).
check "three FAIL rounds: quick ran once and was carried, the heavy one never" '[ "$(grep -c . "$CNT.quick")" = 1 ] && [ "$(grep -c . "$CNT.heavy")" = 0 ]'
check "the reviewer is told it is pending"          'grep -q "FINAL CHECKS (heavy" "$CALLS.single.prompt" && grep -q "full suite" "$CALLS.single.prompt"'
touch "$FAKE/heavy-fails"
answer single "STATE: COMPLETE
VERDICT: PASS
T1: FIXED"
rungate
check "a PASS runs it; its failure sends the work back" '[ "$(grep -c . "$CNT.heavy")" = 1 ] && blocked && ! done_is passed && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "Final check not passed: full suite"'
rm -f "$FAKE/heavy-fails"; work
rungate
check "the next PASS runs it once more and is accepted" '[ "$(grep -c . "$CNT.heavy")" = 2 ] && [ "$(grep -c . "$CNT.quick")" = 3 ] && done_is passed'
unset VERIFIER

echo "===== every way to acceptance goes through the final checks ====="
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "echo heavy; exit 3" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — a caller that catches it and goes on REACH: rare"
VERIFIER=1 rungate
check "an advisory-only FAIL runs the final check, and its failure blocks" 'blocked && ! done_is passed && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "Final check not passed: full suite"'
check "it goes back as a defect, never as debt"     '! done_is debt && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "\[acceptance_failure\] Final check"'

mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- /nonexistent/bulava-check >/dev/null 2>&1 )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
check "a final check that cannot start is not accepted, and not debt" 'done_is needs-user && ! blocked'

mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final --timeout 30 "slow suite" -- bash -c "sleep 4" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
SUPERVISOR_FINAL_HEARTBEAT=1 SUPERVISOR_FINAL_POLL=1 VERIFIER=1 rungate
check "a long final check says it is still running" '[ "$(jq -c "select(.stage == \"gate.verify\" and .state == \"running\" and .heartbeat == true)" "$IDIR/run-events.jsonl" 2>/dev/null | grep -c .)" -ge 2 ] && done_is passed'

mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "echo edited >> src/a.ts" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
check "an uncommitted edit during the final checks: not accepted" 'blocked && ! done_is passed && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "незакомічена правка"'

echo "===== a report's review: advisory items pass, the task's decisions go to its author ====="
report_case(){   # [$1=task id]
  mkcase ${1:+"$1"}
  : > "$IDIR/direct-chat"
  # A research run changed no code: the base is where the repository is now.
  printf 'artifacts/\n' > "$PROJ/.gitignore"
  git -C "$PROJ" add .gitignore && git -C "$PROJ" commit -qm ignore && git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"
  jq -nc --arg d "${DID:-d-r}" '{id:$d, task:"Research the market. Use only 2025 figures.", pipeline:"my-flow",
    pipeline_gates:{review:false, reportReview:true, research:true, reportMaxRounds:5}}' > "$IDIR/dispatch.json"
  mkdir -p "$PROJ/artifacts"; printf '# Report\nThe market grew 40%% in 2025 ([source](https://example.org/m)).\n' > "$PROJ/artifacts/report.md"
  jq -nc --arg r "$RID" '{result:"succeeded_research", summary:"Done: artifacts/report.md", run_id:$r, ts:"2026-11-24 10:00"}' > "$IDIR/outcome.json"
}
report_case
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] \"grew 40%\" — a reader who converts currencies would get 39% REACH: rare
2. [related_improvement] one more source would help REACH: ordinary"
rungate
check "a report with only rare and advisory items is accepted" 'done_is passed && ! blocked && grep -q "gate.reportReview" "$IDIR/run-events.jsonl"'
check "the first reading asks for tags and REACH"   'grep -q "REACH: rare does not hold the report back" "$CALLS.single.prompt" && grep -q "\[spec_conflict\]" "$CALLS.single.prompt"'

report_case
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] \"grew 40%\" — the source says 14% REACH: ordinary"
rungate
check "an ordinary defect sends the report back"    'blocked && ! done_is passed'
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
1. [regression_from_patch] the new figure is rounded differently REACH: rare"
rungate
check "a fix check with every id closed and only a rare item passes" 'done_is passed && ! blocked'

report_case "PRJ-$RANDOM"
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [spec_conflict] QUOTE: \"Use only 2025 figures\" — 2026 forecasts exist and would make it stronger
2. [related_improvement] wording REACH: ordinary"
rungate
check "a report's [spec_conflict] parks it for the task's author" '! blocked && done_is needs-user && [ "$(task_get "$TID" .state)" = needs_input ] && task_get "$TID" .question.text | grep -q "Use only 2025 figures"'

echo "===== a report's objection no edit of the report can meet (factory reports, 26 Nov and 1 Dec) ====="
report_case
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [outside_report] a clean review run with every fetch in a throwaway clone is needed; the fetch in the reviewed checkout already happened REACH: ordinary"
rungate
check "an [outside_report] item alone does not send the report back" 'done_is passed && ! blocked'
check "it is shown beside the accepted report" 'jq -r ".accepted_with_notes, .summary // .review // \"\"" "$IDIR/reports/review.json" 2>/dev/null | grep -q true && grep -rq "throwaway clone" "$IDIR/reports/review.json"'
check "the first reading offers the tag"       'grep -q "\[outside_report\]" "$CALLS.single.prompt"'

report_case
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] criterion 5 needs a clean run with fetches confined to a throwaway clone REACH: ordinary
2. [outside_report] the 6 test orgs deleted earlier cannot be restored REACH: ordinary"
rungate
check "with an ordinary defect beside it the report goes back" 'blocked && ! done_is passed'
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OUTSIDE — only a new run in a throwaway clone can meet it; the report already discloses the fetch"
rungate
check "a fix check may close an item as OUTSIDE"         'done_is passed && ! blocked'
check "both objections are shown beside the report"     'grep -q "throwaway clone" "$IDIR/reports/review.json" && grep -q "test orgs" "$IDIR/reports/review.json"'
check "the fix check was told what OUTSIDE means"       'grep -q "T4: OUTSIDE" "$CALLS.single.prompt"'

report_case
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] \"grew 40%\" — the source says 14% REACH: ordinary"
rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OUTSIDE"
rungate
check "OUTSIDE with no reason closes nothing"            'blocked && ! done_is passed'

LG="$(mktemp)"; AN="$(mktemp)"
printf '1. [acceptance_failure] null deref in a.ts REACH: ordinary\n' > "$AN"
python3 "$ROOT/bin/lib/review-ledger.py" init "$LG" "$AN" "[]" one >/dev/null
printf 'STATE: COMPLETE\nVERDICT: FAIL\nT1: OUTSIDE — needs another run\n' > "$AN"
python3 "$ROOT/bin/lib/review-ledger.py" apply "$LG" "$AN" "[]" >/dev/null
check "code review cannot close a defect as OUTSIDE"     '[ "$(python3 "$ROOT/bin/lib/review-ledger.py" count "$LG")" = 1 ]'
rm -f "$LG" "$AN"

echo "===== a mixed report review: only what the report can fix goes back; the rest reaches the director at the limit ====="
report_case
jq '.pipeline_gates.reportMaxRounds = 2 | .pipeline_gates.reportAtLimit = "accept"' "$IDIR/dispatch.json" > "$FAKE/d.tmp" && mv "$FAKE/d.tmp" "$IDIR/dispatch.json"
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] \"grew 40%\" — the source says 14% REACH: ordinary
2. [outside_report] the archived orgs cannot be restored; only a new run would show it REACH: ordinary"
rungate
_back="$(printf '%s' "$GATE_OUT" | jq -r .reason)"
check "the worker is sent the defect it can fix"        'printf "%s" "$_back" | grep -q "the source says 14%"'
check "but not the objection outside the report"        '! printf "%s" "$_back" | grep -q "archived orgs"'
check "and is told one is kept for the director"        'printf "%s" "$_back" | grep -q "збережені для директора"'
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: OPEN — still 40%"
rungate
check "accepted at the limit"                            'done_is passed'
check "the earlier outside objection is shown with it"  'grep -q "archived orgs" "$IDIR/reports/review.json"'

echo "===== a late verdict and the attempt record ====="
mkcase "PRJ-$RANDOM"
task_on_stop "$IDIR"
answer single "STATE: COMPLETE
VERDICT: PASS"
rungate
check "a PASS after the stop does not reopen the stopped attempt" '[ "$(task_get "$TID" ".attempts[-1].result")" = stopped ] && [ "$(task_get "$TID" .state)" = running ]'
check "it is recorded as stale"                     'grep -q "\"kind\":\"stale-verdict\"" "$(task_dir "$TID")/events.jsonl"'
# A continuation, then a second one before the first got its verdict.
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; attempt continue; OLD_DID="$DID"; OLD_RID="$RID"
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; attempt continue
check "two continuations leave one open attempt"    '[ "$(task_get "$TID" "[.attempts[] | select(.ended_at == null)] | length")" = 1 ] && [ "$(task_get "$TID" ".attempts[-2].result")" = superseded ]'
# The first continuation's verdict arrives late, from its own folder state.
LATE="$(mktemp -d)"; REPOS+=("$LATE"); cp -R "$IDIR/." "$LATE/"
printf '%s\n' "$OLD_RID" > "$LATE/run-id"; jq -nc --arg d "$OLD_DID" '{id:$d}' > "$LATE/dispatch.json"
task_on_terminal "$LATE" passed
check "the superseded attempt's verdict changes nothing" '[ "$(task_get "$TID" .state)" = running ] && [ -z "$(task_get "$TID" ".attempts[-1].ended_at")" ]'
# The check and the write are one step under the lock: a stop landing between them cannot be overwritten.
check "the attempt check is made under the task lock" 'sed -n "/^task_update_attempt()/,/^}/p" "$ROOT/bin/lib/tasks.sh" | awk "/_task_lock/{l=NR} /jq -e/{j=NR} END{exit !(l && j && l < j)}"'

echo "===== a /continue while the final checks run: the old gate writes nothing ====="
team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the empty state is missing REACH: ordinary"
rungate
TLEDGER="$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"
unset SUPERVISOR_REVIEW_TEAM; work
# The final check is where the next attempt arrives: the folder is given to it mid-check.
cat > "$FAKE/continue.sh" <<EOF2
#!/bin/bash
. "$ROOT/bin/supervisor-lib.sh" >/dev/null 2>&1
printf '%s\n' "conv-run-next" > "$IDIR/run-id"
jq -nc '{id:"d-next", task:"Add the record model"}' > "$IDIR/dispatch.json"
task_attempt_begin "$TID" "$IDIR" "d-next" continue
task_brief "$TID" "/continue" youtrack someone > "$FAKE/brief-continue"
EOF2
chmod +x "$FAKE/continue.sh"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- "$FAKE/continue.sh" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS
DUPLICATES: NAMED
T1: FIXED
T2: SAME AS T1
T3: SAME AS T1"
VERIFIER=1 rungate
check "the old gate's PASS settles nothing"          '[ "$(task_get "$TID" .state)" = running ] && [ "$(task_get "$TID" ".attempts[-1].dispatch_id")" = d-next ] && [ -z "$(task_get "$TID" ".attempts[-1].ended_at")" ]'
check "the attempt it was about is closed as superseded" '[ "$(task_get "$TID" ".attempts[-2].result")" = superseded ]'
# The closures of the abandoned answer are taken back: the next attempt's brief still sees T1.
check "the continuation's brief, read mid-check, lists T1" 'grep -q "^T1: " "$FAKE/brief-continue"'
check "its review list is as it was before that answer" '[ -s "$TLEDGER" ] && python3 "$LEDGER" open "$TLEDGER" | grep -q "^T1: " && task_brief "$TID" "/continue" youtrack someone | grep -q "^T1: "'
check "no done mark, no pass written in the folder"  '! done_is passed && grep -q "\"kind\":\"stale-verdict\"" "$(task_dir "$TID")/events.jsonl"'

echo "===== any acceptance waits for the final checks, debt included ====="
mkcase
: > "$FAKE/debt-count"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "echo r >> '$FAKE/debt-count'; exit 6" >/dev/null )
# A tool failure alone is banked as debt — but not past a final check: it runs first, and fails here.
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [harness_failure] the build tool crashed"
VERIFIER=1 rungate
check "a debt waits for the final checks: run once, failed, sent back" '[ "$(grep -c . "$FAKE/debt-count")" = 1 ] && blocked && ! done_is debt && ! done_is passed'
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "exit 0" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [harness_failure] the build tool crashed"
VERIFIER=1 rungate
check "with the final check passing, the debt is written" 'done_is debt'

echo "===== a repository the reviewer read that is gone: not accepted ====="
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "rm -rf .git" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
check "a repository gone after the review blocks acceptance" '! done_is passed'

echo "===== a report goes through the final checks ====="
report_case
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "report data check" -- bash -c "echo stale data; exit 2" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
rungate
check "a report PASS with a failing final check goes back" 'blocked && ! done_is passed && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "Final check not passed: report data check"'

echo "===== an advisory-only FAIL in a scoped run is accepted too ====="
mkcase
jq -nc '{schema:1, task_id:"t", mode:"scoped", objective:"Add the empty state", acceptance:["the empty state shows"], write_paths:["src/"]}' > "$IDIR/runspec.json"
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [related_improvement] src/a.ts — a nicer name REACH: ordinary"
rungate
check "scoped: advisory only, accepted"              'done_is passed && ! blocked && grep -q "advisory-only FAIL taken as PASS" "$SUPERVISOR_STATE_DIR/supervisor.log" && tail -3 "$SUPERVISOR_STATE_DIR/supervisor.log" | grep -q "bounded PASS"'

echo "===== a stop while the final checks run: nothing is published ====="
team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the empty state is missing REACH: ordinary"
rungate
TLEDGER="$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"
unset SUPERVISOR_REVIEW_TEAM; work
cat > "$FAKE/stop.sh" <<EOF2
#!/bin/bash
. "$ROOT/bin/supervisor-lib.sh" >/dev/null 2>&1
task_on_stop "$IDIR"
# The continuation's brief, read now — while the old gate is still inside its final check.
task_brief "$TID" "/continue" youtrack someone > "$FAKE/brief-during"
python3 "$LEDGER" open "$TLEDGER" > "$FAKE/open-during"
EOF2
chmod +x "$FAKE/stop.sh"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- "$FAKE/stop.sh" >/dev/null )
rm -f "$IDIR/review.json"
answer single "STATE: COMPLETE
VERDICT: PASS
DUPLICATES: NAMED
T1: FIXED
T2: SAME AS T1
T3: SAME AS T1"
VERIFIER=1 rungate
check "a stop during the final checks: no pass is written" '! done_is passed && ! jq -e ".disposition == \"passed\"" "$IDIR/review.json" >/dev/null 2>&1'
check "the stopped attempt stays stopped"            '[ "$(task_get "$TID" ".attempts[-1].result")" = stopped ]'
check "the brief read during the old gate's check still lists T1" 'grep -q "^T1: " "$FAKE/brief-during" && grep -q "^T1: " "$FAKE/open-during"'
check "and its review list keeps T1 open for the next attempt" '[ -s "$TLEDGER" ] && python3 "$LEDGER" open "$TLEDGER" | grep -q "^T1: " && task_brief "$TID" "/continue" youtrack someone | grep -q "^T1: "'

echo "===== the beat stops with the attempt ====="
mkcase "PRJ-$RANDOM"
cat > "$FAKE/continue-slow.sh" <<EOF2
#!/bin/bash
. "$ROOT/bin/supervisor-lib.sh" >/dev/null 2>&1
printf '%s\n' "conv-run-after" > "$IDIR/run-id"
jq -nc '{id:"d-after", task:"Add the record model"}' > "$IDIR/dispatch.json"
task_attempt_begin "$TID" "$IDIR" "d-after" continue
date +%s > "$FAKE/replaced-at"
sleep 90
: > "$FAKE/slow-finished"
EOF2
chmod +x "$FAKE/continue-slow.sh"
rm -f "$FAKE/replaced-at" "$FAKE/slow-finished"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final --timeout 300 "slow suite" -- "$FAKE/continue-slow.sh" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
SUPERVISOR_FINAL_HEARTBEAT=1 SUPERVISOR_FINAL_POLL=1 VERIFIER=1 rungate
_t1=$(date +%s)
# Counted from the moment the check itself replaced the attempt, against a check that sleeps 90 s
# after it: how long the gate took to start on a loaded machine is not what is asked here.
check "the check ran and replaced the attempt"       '[ -s "$FAKE/replaced-at" ]'
check "the old gate stops its checks once the attempt is gone" '[ ! -e "$FAKE/slow-finished" ] && [ $((_t1 - $(cat "$FAKE/replaced-at" 2>/dev/null || echo 0))) -lt 60 ] && ! done_is passed'
check "no beat is written for the new attempt"       '[ "$(jq -c "select(.dispatch_id == \"d-after\" and .heartbeat == true)" "$IDIR/run-events.jsonl" 2>/dev/null | grep -c .)" = 0 ]'
check "the old gate's events carry its own attempt"  '[ "$(jq -r "select(.stage == \"gate.verify\") | .dispatch_id" "$IDIR/run-events.jsonl" | sort -u | grep -c d-after)" = 0 ]'

echo "===== a final check whose log is gone is not a pass ====="
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c 'rm -f "$0"/evidence/*-final/full-suite.log; exit 0' "$IDIR" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
check "pass and exit 0 without its log: parked, not accepted" 'done_is needs-user && ! blocked'

echo "===== a report: an edit during its final checks, and the at-limit acceptance ====="
report_case
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "report data check" -- bash -c "echo edited >> src/a.ts" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
rungate
check "an edit to a tracked file during a report's final check: not accepted" 'blocked && ! done_is passed && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "незакомічена правка"'

report_case
jq '.pipeline_gates.reportMaxRounds = 1 | .pipeline_gates.reportAtLimit = "accept"' "$IDIR/dispatch.json" > "$FAKE/d.tmp" && mv "$FAKE/d.tmp" "$IDIR/dispatch.json"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "report data check" -- bash -c "exit 4" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] \"grew 40%\" — the source says 14% REACH: ordinary"
rungate
check "at its limit, a failing final check is not accepted with notes" 'done_is needs-user && ! done_is passed && [ -s "$SUPERVISOR_STATE_DIR/report-ledger-$RID" ]'

echo "===== the export test's own skip is a skip ====="
check "it says SKIP, so the cache never keeps it"    'grep -q "echo \"SKIP: already running from an exported tree" "$ROOT/tests/test-export-suite.sh" && printf "SKIP: already running from an exported tree\n" > "$FAKE/skip.log" && . "$ROOT/bin/lib/test-cache.sh" && test_cache_skipped "$FAKE/skip.log"'

echo "===== two /continue at once ====="
team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the empty state is missing REACH: ordinary"
rungate; unset SUPERVISOR_REVIEW_TEAM
TLEDGER="$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"
( task_attempt_begin "$TID" "$IDIR" "d-c1" continue ) & ( task_attempt_begin "$TID" "$IDIR" "d-c2" continue ) & wait
check "two continuations at once leave one open attempt" '[ "$(task_get "$TID" "[.attempts[] | select(.ended_at == null)] | length")" = 1 ]'
check "and the open ids are still there for it"      'python3 "$LEDGER" open "$TLEDGER" | grep -q "^T1: " && task_brief "$TID" "/continue" youtrack someone | grep -q "^T1: "'

echo "===== each final check has its own log ====="
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "Full suite (Linux)" -- bash -c "echo first" >/dev/null \
  && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "Full suite - Linux" -- bash -c "echo second" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
EV="$(ls -td "$IDIR"/evidence/*-final 2>/dev/null | head -1)/evidence.json"
check "two names that slug alike get two logs"       '[ "$(jq -r "[.criteria[] | .artifact] | unique | length" "$EV")" = 2 ] && done_is passed'
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "Full suite (Linux)" -- bash -c "echo first" >/dev/null \
  && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "Full suite - Linux" -- bash -c 'rm -f "$0"/evidence/*-final/Full-suite-Linux.log; echo second' "$IDIR" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
check "either log gone: not accepted"                '! done_is passed && done_is needs-user'

echo "===== a working tree that cannot be fingerprinted is not accepted ====="
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "chmod -R a-w .git/objects; echo touched >> src/a.ts" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
chmod -R u+w "$PROJ/.git/objects" 2>/dev/null
check "no fingerprint after the checks: not accepted" '! done_is passed'

echo "===== a report's final check runs once a round ====="
report_case
jq '.pipeline_gates.reportMaxRounds = 1 | .pipeline_gates.reportAtLimit = "accept"' "$IDIR/dispatch.json" > "$FAKE/d.tmp" && mv "$FAKE/d.tmp" "$IDIR/dispatch.json"
: > "$FAKE/rep-count"
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "report data check" -- bash -c "echo r >> '$FAKE/rep-count'; exit 3" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
rungate
check "PASS, final fails, at the limit with accept: one run, not accepted" '[ "$(grep -c . "$FAKE/rep-count")" = 1 ] && ! done_is passed'

echo "===== a stop between the last ownership check and the publication ====="
team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the empty state is missing REACH: ordinary"
rungate; unset SUPERVISOR_REVIEW_TEAM; work
TLEDGER="$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"
cat > "$FAKE/stop-now.sh" <<EOF2
#!/bin/bash
. "$ROOT/bin/supervisor-lib.sh" >/dev/null 2>&1
task_on_stop "$IDIR"
EOF2
answer single "STATE: COMPLETE
VERDICT: PASS
DUPLICATES: NAMED
T1: FIXED
T2: SAME AS T1
T3: SAME AS T1"
rm -f "$IDIR/review.json"
SUPERVISOR_TEST_HOOK_BEFORE_HOLD="$FAKE/stop-now.sh" rungate
check "stopped just before the publication: no PASS anywhere" '! done_is passed && ! jq -e ".disposition == \"passed\"" "$IDIR/review.json" >/dev/null 2>&1 && ! jq -e "select(.state == \"passed\" or .note == \"Прийнято\")" "$IDIR/run-events.jsonl" 2>/dev/null | grep -q . && [ ! -e "$IDIR/dispatches/$DID.done" ]'
check "the attempt is the stop's, the open ids kept"  '[ "$(task_get "$TID" ".attempts[-1].result")" = stopped ] && python3 "$LEDGER" open "$TLEDGER" | grep -q "^T1: " && task_brief "$TID" "/continue" youtrack someone | grep -q "^T1: "'

team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — the empty state is missing REACH: ordinary"
rungate; unset SUPERVISOR_REVIEW_TEAM; work
cat > "$FAKE/stop-later.sh" <<EOF2
#!/bin/bash
( . "$ROOT/bin/supervisor-lib.sh" >/dev/null 2>&1; task_on_stop "$IDIR"; date +%s > "$FAKE/stop-done" ) </dev/null >/dev/null 2>&1 &
sleep 2
EOF2
rm -f "$FAKE/stop-done"
answer single "STATE: COMPLETE
VERDICT: PASS
DUPLICATES: NAMED
T1: FIXED
T2: SAME AS T1
T3: SAME AS T1"
SUPERVISOR_TEST_HOOK_IN_HOLD="$FAKE/stop-later.sh" rungate
for _w in $(seq 1 100); do [ -s "$FAKE/stop-done" ] && break; sleep 0.1; done
check "a stop arriving during the publication waits for it" '[ -s "$FAKE/stop-done" ] && done_is passed'
check "and finds the attempt settled: the record says passed, not stopped" '[ "$(task_get "$TID" ".attempts[-1].disposition")" = passed ] && [ "$(task_get "$TID" ".attempts[-1].result")" != stopped ]'

echo "===== [spec_conflict]: rare, already answered, one question per dispute ====="
T="$(mktemp -d)"; REPOS+=("$T")
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" \
  "1. [spec_conflict] QUOTE: “neither a joined check nor a row lock.” — a legacy 150-character part plus 125 gives 276" \
  "2. [spec_conflict] QUOTE: \"no migration\" — add one REACH: rare" \
  "3. [spec_conflict] QUOTE: \"every role can open the form\" — hide it" \
  "4. [spec_conflict] QUOTE: \"neither a joined check nor a row lock\" — everyone who edits one field meets it REACH: ordinary" > "$T/a"
printf '%s\n' '[{"id":"spec-x","question":"QUOTE: \"each part ≤150, per-field rules only\" — 150+150 > 255","answer":"Make it 125. Neither a joined check nor a row lock."}]' > "$T/d"
python3 "$LEDGER" spec "$T/a" "$T/d" > "$T/o"
check "a dispute of an answered decision with no REACH is advisory"  'grep -q "^1. \[related_improvement\] QUOTE: “neither" "$T/o"'
check "a rare dispute is advisory"                   'grep -q "^2. \[related_improvement\] QUOTE: \"no migration\"" "$T/o"'
check "a new dispute with no REACH still asks"       'grep -q "^3. \[spec_conflict\]" "$T/o"'
check "an answered decision reopens on an ordinary path" 'grep -q "^4. \[spec_conflict\]" "$T/o"'
python3 "$LEDGER" spec "$T/a" "" > "$T/o2"
check "with nothing answered only the rare one changes" '[ "$(grep -c "\[spec_conflict\]" "$T/o2")" = 3 ]'
printf '%s\n' '[{"id":"spec-y","question":"QUOTE: \"neither a joined check nor a row lock\" — x","answer":""}]' > "$T/u"
SPEC_ANSWERED_ONLY=1 python3 "$LEDGER" spec "$T/a" "$T/u" > "$T/o3"
check "on a task, a question nobody answered is not a decision" 'grep -q "^1. \[spec_conflict\]" "$T/o3"'
SPEC_ANSWERED_ONLY=0 python3 "$LEDGER" spec "$T/a" "$T/u" > "$T/o4"
check "in a chat, the question asked is the one answered" 'grep -q "^1. \[related_improvement\]" "$T/o4"'
printf '%s\n' '1. [spec_conflict] QUOTE: "REACH: rare is fine" — wrong for everyone REACH: ordinary' > "$T/r"
check "the line's own REACH is its last one"         'python3 "$LEDGER" spec "$T/r" "" | grep -q "^1. \[spec_conflict\]"'
printf '%s\n' 'QUOTE: "a b c d" — one view' 'QUOTE: “A b  c d.” — the same, said again' 'QUOTE: "other" — x' > "$T/g"
check "the same quote is one question"               '[ "$(python3 "$LEDGER" spec-group "$T/g" | wc -l | tr -d " ")" = 2 ] && python3 "$LEDGER" spec-group "$T/g" | grep -q "raised by 2 reviewers"'

team_on; mkcase "PRJ-$RANDOM"
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [spec_conflict] QUOTE: \"each part ≤150\" — 150 + 150 is over the LMS limit of 255, as {who} reads it REACH: ordinary"
rungate
check "a team's one dispute asks once"               'done_is needs-user && [ "$(task_get "$TID" .question.text | grep -c "each part")" = 1 ] && task_get "$TID" .question.text | grep -q "raised by 3 reviewers"'
check "and is remembered for the task"               'jq -e "length == 1 and .[0].answer == \"\"" "$SUPERVISOR_STATE_DIR/spec-decisions-$(task_key "$TID")" >/dev/null'
unset SUPERVISOR_REVIEW_TEAM

mkcase "PRJ-$RANDOM"
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — sign-out is undone by a late save REACH: ordinary
2. [spec_conflict] QUOTE: \"every role can still open the form\" — a legacy record needs a 130-letter word REACH: rare"
rungate
check "a rare dispute does not stop the task"        'blocked && [ "$(task_get "$TID" .state)" = running ] && [ ! -e "$SUPERVISOR_STATE_DIR/spec-pending-$(task_key "$TID")" ]'
# Advice is the person's to read, not work the worker owes (review_for_worker): it is in the review
# record, and the worker is sent the defect alone.
check "the person reads it as advisory, the worker is not sent it" 'jq -r .findings "$IDIR/reports/review.json" | grep -q "\[related_improvement\] QUOTE: \"every role" && ! printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "every role" && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "sign-out is undone"'

echo "===== a question waits behind the round's ordinary defects ====="
mkcase "PRJ-$RANDOM"
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — sign-out is undone by a late save REACH: ordinary
2. [spec_conflict] QUOTE: \"every role can still open the form\" — a reader sees the record's name"
rungate
SPEND="$SUPERVISOR_STATE_DIR/spec-pending-$(task_key "$TID")"
check "the defect goes back first"                   'blocked && [ "$(task_get "$TID" .state)" = running ]'
check "the question waits, marked for the worker"    '[ -s "$SPEND" ] && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "WAITS FOR THE TASK.S AUTHOR"'
work
answer single "STATE: COMPLETE
VERDICT: PASS
T1: FIXED"
rungate
check "the round with no defect asks it"             'done_is needs-user && [ "$(task_get "$TID" .state_reason)" = spec_conflict ] && task_get "$TID" .question.text | grep -q "every role can still open the form"'
check "and nothing waits any more"                   '[ ! -e "$SPEND" ]'

echo "===== the author's answer is kept and read as decided ====="
SBIN="$(mktemp -d)"; REPOS+=("$SBIN")
for f in "$ROOT"/bin/*; do ln -s "$f" "$SBIN/$(basename "$f")"; done
rm -f "$SBIN/worker-send.sh" "$SBIN/dispatch.sh"; cp "$ROOT/bin/worker-send.sh" "$SBIN/worker-send.sh"
printf '#!/bin/bash\necho TIER=dispatched\nexit 0\n' > "$SBIN/dispatch.sh"; chmod +x "$SBIN/dispatch.sh"
QID="$(task_get "$TID" .question.id)"
"$SBIN/worker-send.sh" --task-id "$TID" --relation continue --answers "$QID" "$PROJ" - - - \
  "Keep it. Neither a joined check nor a row lock; a reader may see the name." >/dev/null 2>&1
SDEC="$SUPERVISOR_STATE_DIR/spec-decisions-$(task_key "$TID")"
check "the answer is written beside its question"    'jq -e --arg q "$QID" "any(.[]; .id == \$q and (.answer | test(\"row lock\")))" "$SDEC" >/dev/null'
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; attempt continue; work; rm -f "$CALLS" "$CALLS".*
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [spec_conflict] QUOTE: \"neither a joined check nor a row lock\" — a legacy 150-character part can still be kept"
rungate
check "the reviewer is shown what was decided"       'grep -q "DECISIONS THE TASK.S AUTHOR ALREADY MADE" "$CALLS.single.prompt" && grep -q "a reader may see the name" "$CALLS.single.prompt"'
check "a new angle on it does not stop the task"     'done_is passed && ! blocked && [ "$(task_get "$TID" .state)" != needs_input ]'
RID="conv-run-$RANDOM$RANDOM"; printf '%s\n' "$RID" > "$IDIR/run-id"; attempt continue; work; rm -f "$CALLS" "$CALLS".*
answer single "STATE: COMPLETE
VERDICT: FAIL
1. [spec_conflict] QUOTE: \"neither a joined check nor a row lock\" — every person who edits one field loses the save REACH: ordinary"
rungate
check "it is reopened only on an ordinary path"      'done_is needs-user && [ "$(task_get "$TID" .state_reason)" = spec_conflict ]'

echo "===== a state nobody can read parks once; work that keeps moving parks on the third refusal ====="
report_case "PRJ-$RANDOM"
# The server ticket: the report in the task's folder, the code in a connected repository whose objects
# are borrowed from a folder the engine user cannot open ("bad object HEAD").
XR="$(mktemp -d)"; REPOS+=("$XR")
( cd "$XR" && git init -q && git config user.email t@t && git config user.name t && echo x > x.txt && git add -A && git commit -qm x )
printf '%s\037%s\037%s\037%s\n' "$XR" "$(git -C "$XR" rev-parse HEAD)" d 0 > "$IDIR/extra-repos"
SRC="$(mktemp -d)"; REPOS+=("$SRC"); mkdir -p "$SRC/objects"
git -C "$XR" repack -qad && mv "$XR/.git/objects/pack" "$SRC/objects/pack" && mkdir "$XR/.git/objects/pack"
printf '%s\n' "$SRC/objects" > "$XR/.git/objects/info/alternates"
chmod 000 "$SRC/objects/pack"
answer single "STATE: COMPLETE
VERDICT: PASS"
SUPERVISOR_GUARD_RETRY_SECONDS=0 rungate
chmod 755 "$SRC/objects/pack"
check "an unreadable repository after a PASS parks for a person" 'done_is needs-user && ! blocked'
check "saying what could not be read"                'grep -q "cannot be read after the review" "$SUPERVISOR_STATE_DIR/supervisor.log" && grep -q "не вдалося прочитати" "$IDIR/run-events.jsonl"'
check "once: never sent back, never debt"            '[ "$(calls single)" = 1 ] && ! done_is debt'

mkcase "PRJ-$RANDOM"
# Something commits between the reviewer's PASS and its acceptance, every time.
printf 'cd "%s" && echo moved >> src/a.ts && git commit -qam moved\n' "$PROJ" > "$FAKE/move.sh"
answer single "STATE: COMPLETE
VERDICT: PASS"
SUPERVISOR_TEST_HOOK_BEFORE_HOLD="$FAKE/move.sh" rungate
check "work that moved after the review goes back"   'blocked && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "змінився код"'
SUPERVISOR_TEST_HOOK_BEFORE_HOLD="$FAKE/move.sh" rungate
check "the second refusal goes back too"             'blocked && ! done_is needs-user'
SUPERVISOR_TEST_HOOK_BEFORE_HOLD="$FAKE/move.sh" rungate
check "the third parks for a person"                 'done_is needs-user && ! blocked && grep -q "refusal 3 in a row at acceptance" "$SUPERVISOR_STATE_DIR/supervisor.log"'
rm -f "$FAKE/during"

echo
echo "review converges: $pass passed, $fail failed"
[ "$fail" = 0 ]
