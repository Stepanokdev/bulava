#!/bin/bash
# What a round of checks costs, said to the worker when it is too much (a server task, 1 Dec 2026:
# 25–31 minutes of checks before each of four rounds, while the worker had been told to keep a round
# under 25 and had no way to know it was over). Pinned:
#   • each criterion in evidence.json says how long it took; the run's gate.verify event carries the
#     total and the longest registered check
#   • a round over SUPERVISOR_VERIFY_ROUND_BUDGET tells the worker, in the FAIL it gets back, the
#     minutes and the longest registered check by name, with the way to move it to --final
#   • under the budget, or with the budget 0, nothing is added
#   • the reviewer is told that a reused pass counts, that a live-stack proof is asked for as
#     add-check --final, and what to do with a criterion that cannot be proven on this machine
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
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED="${VERIFIER:-0}" PATH="$FAKE:$PATH" "$GATE" 2>>"${GATE_ERR:-/dev/null}")"
}
done_is(){ [ "$(cat "$IDIR/done" 2>/dev/null)" = "$1" ]; }
blocked(){ printf '%s' "$GATE_OUT" | grep -q '"decision"'; }
calls(){ grep -c "^$1\$" "$CALLS" 2>/dev/null || true; }
team_on(){ export SUPERVISOR_REVIEW_TEAM="contract security state"; }

FAILANS="$(printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] src/a.ts — the form does not open REACH: ordinary")"
reg(){ (cd "$PROJ" && IDIR="$IDIR" bash "$ROOT/bin/add-check.sh" "$@" >/dev/null 2>&1); }

echo "===== over the budget: the worker hears the minutes and the longest check ====="
mkcase
reg "quick lint" -- true
reg "stack: live e2e" -- bash -c 'sleep 2'
answer single "$FAILANS"
VERIFIER=1 SUPERVISOR_VERIFY_ROUND_BUDGET=1 rungate
REASON="$(printf '%s' "$GATE_OUT" | jq -r '.reason // empty')"
check "the work went back"                         'blocked'
check "the reason says the round was over budget"  'printf "%s" "$REASON" | grep -q "⏱ Перевірки цього раунду тривали"'
check "it names the longest registered check"      'printf "%s" "$REASON" | grep -q "Найдовша з твоїх — «stack: live e2e»"'
check "it says how to move it to --final"          'printf "%s" "$REASON" | grep -q -- "--final"'
EV="$(ls "$IDIR"/evidence/*/evidence.json | head -1)"
check "each criterion carries duration_ms"         '[ "$(jq "[.criteria[] | select(.status==\"pass\") | has(\"duration_ms\")] | all" "$EV")" = true ]'
check "the slow one took about two seconds"        '[ "$(jq "[.criteria[] | select(.criterion==\"stack: live e2e\") | .duration_ms][0] >= 1900" "$EV")" = true ]'
check "the verify event carries the longest check" 'jq -e "select(.stage==\"gate.verify\") | .longest.criterion == \"stack: live e2e\" and .duration_ms >= 1900" "$IDIR/run-events.jsonl" >/dev/null'
P="$CALLS.single.prompt"
check "the reviewer: a reused pass counts"         'grep -q "An entry with \"reused\" was not run again this round" "$P"'
check "the reviewer: live proof is a --final"      'grep -q "register it with add-check --final" "$P"'
check "the reviewer: not verifiable here"          'grep -q "UNVERIFIED HERE: <criterion>" "$P"'

echo "===== a long step that is not a registered check still counts ====="
mkcase
mkdir -p "$PROJ/tests"
printf '#!/bin/bash\nsleep 2\nexit 0\n' > "$PROJ/tests/test-slow.sh"; chmod +x "$PROJ/tests/test-slow.sh"
git -C "$PROJ" add -A; git -C "$PROJ" commit -qm "a slow suite"
answer single "$FAILANS"
VERIFIER=1 SUPERVISOR_VERIFY_ROUND_BUDGET=1 rungate
EV="$(ls -t "$IDIR"/evidence/*/evidence.json | head -1)"
check "the pass has a total over the budget"       '[ "$(jq ".duration_ms >= 1000" "$EV")" = true ]'
check "the worker hears the minutes all the same"  'printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "⏱ Перевірки цього раунду тривали"'
check "no registered check: none named"            '! printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "Найдовша з твоїх"'

echo "===== within the budget, or with none, nothing is added ====="
mkcase
reg "stack: live e2e" -- bash -c 'sleep 2'
answer single "$FAILANS"
VERIFIER=1 SUPERVISOR_VERIFY_ROUND_BUDGET=600 rungate
check "under the budget: no note"                  'blocked && ! printf "%s" "$GATE_OUT" | grep -q "⏱"'
mkcase
reg "stack: live e2e" -- bash -c 'sleep 2'
answer single "$FAILANS"
VERIFIER=1 SUPERVISOR_VERIFY_ROUND_BUDGET=0 rungate
check "budget 0 is off"                            'blocked && ! printf "%s" "$GATE_OUT" | grep -q "⏱"'

echo
[ "$fail" -eq 0 ] && { echo "✅ verify budget: all $pass passed"; exit 0; }
echo "❌ verify budget: $fail failed, $pass passed"; exit 1
