#!/bin/bash
# A duplicate of a fixed defect is fixed with it. Bulava 1.21's own release review (20 Dec) answered
# a PASS with every id fixed — and for four ids also "T3: SAME AS T1"; the list read the two lines of
# one id as a disagreement, kept the four open, and sent the work back «not confirmed fixed». Pinned:
#   • SAME AS + FIXED for one id: it follows its defect, closed when that is fixed
#   • a real disagreement still reads as open: FIXED with OPEN, SAME AS with OPEN, two SAME AS targets
#   • through the gate: that very answer accepts the work
set -u
# The rule is off by default (supervisor/config.sh); this suite pins it switched on, and the default.
export SUPERVISOR_REVIEW_TRIGGER=1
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
T="$(mktemp -d)"; REPOS+=("$T")

seven(){ printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL"; for k in 1 2 3 4 5 6 7; do echo "$k. [acceptance_failure] src/a.ts — defect $k REACH: ordinary"; done; }
ledger(){ seven > "$T/first"; rm -f "$T/L"; python3 "$LEDGER" init "$T/L" "$T/first" >/dev/null; printf '%s\n' "$@" > "$T/ans"; python3 "$LEDGER" apply "$T/L" "$T/ans" >/dev/null; }
open_ids(){ python3 "$LEDGER" open "$T/L" | sed 's/:.*//' | tr '\n' ' '; }
RELEASE_ANSWER=("STATE: COMPLETE" "VERDICT: PASS" "T3: SAME AS T1" "T4: SAME AS T2" "T5: SAME AS T1" "T6: SAME AS T2" "DUPLICATES: NAMED"
                "T1: FIXED" "T2: FIXED" "T3: FIXED" "T4: FIXED" "T5: FIXED" "T6: FIXED" "T7: FIXED")

echo "===== the list ====="
ledger "${RELEASE_ANSWER[@]}"
check "the release review's answer: nothing left open"          '[ -z "$(open_ids)" ]'
ledger "STATE: COMPLETE" "VERDICT: FAIL" "T3: FIXED" "T3: SAME AS T1" "DUPLICATES: NAMED" "T1: OPEN — still there" "T2: FIXED" "T4: FIXED" "T5: FIXED" "T6: FIXED" "T7: FIXED"
check "a duplicate of a defect still open stays open with it"   '[ "$(open_ids)" = "T1 " ]'
ledger "STATE: COMPLETE" "VERDICT: FAIL" "DUPLICATES: NONE" "T1: FIXED" "T1: OPEN — not really" "T2: FIXED" "T3: FIXED" "T4: FIXED" "T5: FIXED" "T6: FIXED" "T7: FIXED"
check "FIXED and OPEN for one id: open"                         '[ "$(open_ids)" = "T1 " ]'
ledger "STATE: COMPLETE" "VERDICT: FAIL" "T3: SAME AS T1" "T3: OPEN — the narrower case" "DUPLICATES: NAMED" "T1: FIXED" "T2: FIXED" "T4: FIXED" "T5: FIXED" "T6: FIXED" "T7: FIXED"
check "SAME AS and OPEN for one id: open"                       'open_ids | grep -q T'
ledger "STATE: COMPLETE" "VERDICT: FAIL" "T3: SAME AS T1" "T3: SAME AS T2" "DUPLICATES: NAMED" "T1: FIXED" "T2: FIXED" "T3: FIXED" "T4: FIXED" "T5: FIXED" "T6: FIXED" "T7: FIXED"
check "SAME AS onto two different ids: open"                    'open_ids | grep -q T3'

echo "===== through the gate ====="
mkcase
answer single "$(seven)"; rungate
check "round 1 goes back with seven items"                      'blocked && [ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 7 ]'
answer single "$(printf '%s\n' "${RELEASE_ANSWER[@]}")"; work; rungate
check "the release review's PASS accepts the work"              '! blocked && done_is passed'
check "and says nothing is still open"                          '! printf "%s" "$GATE_OUT" | grep -q "STILL OPEN"'

echo; echo "ledger duplicates: $pass passed, $fail failed"
[ "$fail" = 0 ]
