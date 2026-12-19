#!/bin/bash
# The advice a reviewer writes ([related_improvement], [pre_existing], or a blocking item it marked
# REACH: rare) is the person's to read, not work the worker owes: "fix every item" was sent beside it,
# and workers fixed it (Dec 2026 analysis). Pinned:
#   • lib worker-view: advice goes with all its lines, paragraphs included; blocking items and the
#     reviewer's own closing words stay
#   • gate: one reviewer, a team, a fix check — the worker is sent no advice; the review record keeps it
#   • the rule "a blocking item must name a TRIGGER" was tried and removed (live bench, Dec 2026: no
#     fewer blocking items, five real defects missed): the prompt asks for none and every tagged
#     blocking item blocks; what the gate writes itself is never touched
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


echo "===== worker-view ====="
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] keep me. REACH: ordinary" "   with its second line" \
  "2. [related_improvement] drop me" "   and my second line" "" "3. [pre_existing] drop me too" "4. [regression_from_patch] keep me too" > "$T/w"
python3 "$LEDGER" worker-view "$T/w" > "$T/wv"
check "blocking items stay with their lines, advice goes with its lines" 'grep -q "keep me\." "$T/wv" && grep -q "with its second line" "$T/wv" && grep -q "keep me too" "$T/wv" && ! grep -q "drop me" "$T/wv" && ! grep -q "my second line" "$T/wv"'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] keep." "2. [related_improvement] advice, first part" "" "   advice, second part" "" "The checks passed; the frames show the page." > "$T/m"
python3 "$LEDGER" worker-view "$T/m" > "$T/mv"
check "an indented paragraph after a blank line is still the advice" '! grep -q "advice" "$T/mv"'
check "the reviewer's own closing words stay"         'grep -q "The checks passed" "$T/mv" && grep -q "keep\." "$T/mv"'
printf '%s\n' "STATE: COMPLETE" "VERDICT: FAIL" "1. [acceptance_failure] src/a.ts — two windows at once REACH: rare" "2. [acceptance_failure] src/a.ts — no header REACH: ordinary" > "$T/r"
python3 "$LEDGER" reach "$T/r" > "$T/ro"
check "a rare item is advice, an ordinary one blocks" 'grep -q "^1. \[related_improvement\]" "$T/ro" && grep -q "^2. \[acceptance_failure\]" "$T/ro"'
check "the trigger rule is gone from the lib"        '! python3 "$LEDGER" reach-trigger "$T/r" >/dev/null 2>&1 || [ -z "$(python3 "$LEDGER" reach-trigger "$T/r" 2>/dev/null)" ]'

ADVICE="STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — export drops the header. REACH: ordinary
2. [acceptance_failure] src/a.ts — a race between two exports REACH: ordinary
3. [related_improvement] src/a.ts — the label could say more"

echo "===== one reviewer ====="
mkcase
answer single "$ADVICE"; rungate
check "the prompt asks for no trigger"               '! grep -q "TRIGGER" "$CALLS.single.prompt"'
check "and keeps the whole list of edge cases"       'grep -q "EDGE CASES — empty, first run, concurrent, cancelled, restarted, offline, out of quota" "$CALLS.single.prompt"'
check "sent back, both blocking items on the list"  'blocked && [ "$(python3 "$LEDGER" count "$SUPERVISOR_STATE_DIR/review-ledger-$RID")" = 2 ]'
check "the worker is sent both, and not the advice"  'printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "drops the header" && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "a race between two exports" && ! printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "the label could say more"'
check "the advice is in the review record"           'jq -r .findings "$IDIR/reports/review.json" | grep -q "\[related_improvement\] src/a.ts — the label could say more"'
check "the default config knows no trigger switch"   '( unset SUPERVISOR_REVIEW_TRIGGER; . "$ROOT/supervisor/config.sh"; [ -z "${SUPERVISOR_REVIEW_TRIGGER:-}" ] )'

echo "===== a team ====="
team_on; mkcase
answer team "STATE: COMPLETE
VERDICT: FAIL
1. [acceptance_failure] src/a.ts — {who}: export drops the header. REACH: ordinary
2. [related_improvement] src/a.ts — {who}: the label could say more"
rungate
check "the worker is sent none of the team's advice" 'blocked && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "drops the header" && ! printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "the label could say more"'
unset SUPERVISOR_REVIEW_TEAM

echo "===== a fix check ====="
mkcase
answer single "$ADVICE"; rungate
answer single "STATE: COMPLETE
VERDICT: FAIL
T1: FIXED
T2: OPEN — still racing
1. [related_improvement] src/a.ts — the button could be bigger
2. [regression_from_patch] src/a.ts — the fix breaks saving REACH: ordinary"
work; rungate
check "the fix check's advice is not sent to the worker" 'blocked && ! printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "the button could be bigger" && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "breaks saving"'

echo "===== what the gate writes itself is not touched ====="
mkcase
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "full suite" -- bash -c "exit 3" >/dev/null )
answer single "STATE: COMPLETE
VERDICT: PASS"
VERIFIER=1 rungate
check "a failed final check still goes back as a defect" 'blocked && printf "%s" "$GATE_OUT" | jq -r .reason | grep -q "\[acceptance_failure\] Final check not passed: full suite"'

echo; echo "review advice: $pass passed, $fail failed"
[ "$fail" = 0 ]
