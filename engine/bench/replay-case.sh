#!/bin/bash
# Review bench: one real case through the real gate.
#
#   replay-case.sh ENGINE_ROOT CASE_DIR OUT.jsonl
#
# ENGINE_ROOT is an engine tree (the working copy, or an older commit unpacked with git archive).
# CASE_DIR is a case of bench/build-cases.py. A fake Codex gives the gate the reviewer's recorded
# answer of the round it is on — a team member its own part of a team's first reading. The worker is
# simulated: between rounds it commits a change and declares it finished, as the real one did.
#
# One JSON line per round: what the gate asked (first reading, team, fix check), what it decided
# (sent back, passed, parked), the text it sent back and the open list. The replay stops at the first
# round the gate does not send back, or when the recorded answers run out.
set -u
ENGINE="$(cd "$1" && pwd)"; CASE="$(cd "$2" && pwd)"; OUT="$3"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bench.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export SUPERVISOR_STATE_DIR="$WORK/state" HOME_REAL="$HOME"
mkdir -p "$SUPERVISOR_STATE_DIR"
# shellcheck disable=SC1091
. "$ENGINE/bin/supervisor-lib.sh"
export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true CODEX_SESSIONS_DIR="$WORK/codex-sessions"
mkdir -p "$CODEX_SESSIONS_DIR"
unset SUPERVISOR_REVIEW_TEAM SUPERVISOR_PROFILE SUPERVISOR_REPORT_LANGUAGE ORCHESTRATOR_RUN_ID
export SUPERVISOR_MAX_ROUNDS="${BENCH_MAX_ROUNDS:-20}" SUPERVISOR_MAX_ROUNDS_HARD="${BENCH_MAX_ROUNDS_HARD:-20}"
# A change to what the reviewer is asked to write is measured live (README), not by replaying answers
# given to another question. An engine tree that has a switch for one is replayed with it off.
export SUPERVISOR_REVIEW_TRIGGER=0

FAKE="$WORK/fake"; mkdir -p "$FAKE"; export FAKE CASE
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
p="${@: -1}"; [ "$p" = - ] && p="$(cat)"
k="$(cat "$FAKE/round")"
case "$p" in
  *"Prioritize requirements and business correctness"*) role=contract ;;
  *"Prioritize security and data integrity"*) role=security ;;
  *"Prioritize state transitions and integration"*) role=state ;;
  *"Prioritize business rules and negative"*) role=negative ;;
  *"Prioritize compatibility with data"*) role=legacy ;;
  *"Prioritize what the person actually gets"*) role=outcome ;;
  *) role=single ;;
esac
kind=first
case "$p" in *"FIX CHECK — this is not a first reading"*) kind=fixcheck ;; esac
echo "$k $role $kind" >> "$FAKE/calls"
printf '%s' "$p" > "$FAKE/prompt-$k-$role"
f="$CASE/round-$k/$role.txt"
# A member of a team whose round was recorded from one reviewer: that reviewer's answer, once.
if [ ! -f "$f" ]; then
  if [ "$role" = single ] || [ "$role" = contract ]; then f="$CASE/round-$k/single.txt"
  else printf 'STATE: COMPLETE\nVERDICT: PASS\n'; exit 0; fi
fi
cat "$f"
EOF
chmod +x "$FAKE/codex"

PROJ="$WORK/proj"
( mkdir -p "$PROJ/src" && cd "$PROJ" && git init -q && git config user.email b@b && git config user.name bench \
    && echo base > src/a.txt && git add -A && git commit -qm base >/dev/null )
RID="bench-$(basename "$CASE")"
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
printf '%s\n' "$RID" > "$IDIR/run-id"
printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
date +%s > "$IDIR/started-at"

# The task, as the human turn the reviewer reads.
TASK="$(jq -r '.task // ""' "$CASE/meta.json")"; [ -n "$TASK" ] || TASK="Зроби задачу."
TR="$WORK/transcript.jsonl"
jq -nc --arg t "$TASK" '{type:"user",message:{role:"user",content:$t}}' > "$TR"
jq -nc '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:"Готово."}]}}' >> "$TR"

# A team when the recorded first reading was a team's.
team="$(jq -r '.rounds[0].team | join(" ")' "$CASE/meta.json")"
[ -n "$team" ] && export SUPERVISOR_REVIEW_TEAM="$team"

work() {
  echo "fix $RANDOM$RANDOM" >> "$PROJ/src/a.txt"; git -C "$PROJ" commit -qam fix
  jq -nc --arg r "$RID" '{result:"succeeded_changes", summary:"Готово.", run_id:$r, ts:"2026-12-01 12:00"}' > "$IDIR/outcome.json"
}

n="$(jq '.rounds | length' "$CASE/meta.json")"
[ "$n" -gt 0 ] || { : > "$OUT"; exit 4; }   # no reviewer round to give back
: > "$OUT"
k=1
while [ "$k" -le "$n" ]; do
  work
  echo "$k" > "$FAKE/round"
  rm -f "$IDIR/done"
  t0=$(date +%s)
  out="$(printf '{"session_id":"bench","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$PROJ" \
     | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$ENGINE/hooks/review-gate.sh" 2>"$WORK/gate.err")"
  grc=$?
  dt=$(( $(date +%s) - t0 ))
  decision=$(printf '%s' "$out" | jq -r '.decision // empty' 2>/dev/null)
  reason=$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)
  done_v="$(cat "$IDIR/done" 2>/dev/null)"
  asked="$(awk -v k="$k" '$1==k{print $2"/"$3}' "$FAKE/calls" 2>/dev/null | sort -u | tr '\n' ' ')"
  led="$(ls "$SUPERVISOR_STATE_DIR"/review-ledger-* 2>/dev/null | head -1)"
  open="[]"; [ -n "$led" ] && open="$(jq -c '[.items[] | select(.open and (.same_as|not)) | .id]' "$led" 2>/dev/null || echo '[]')"
  # The gate failed, or ended with neither a block nor a recorded decision: nothing was decided, and
  # the replay of this case cannot be used.
  if [ "$grc" != 0 ] || { [ "$decision" != block ] && [ -z "$done_v" ]; }; then
    jq -nc --argjson k "$k" --argjson rc "$grc" --arg e "$(tail -c 600 "$WORK/gate.err" 2>/dev/null)" \
      '{round:$k, decision:"gate-failed", asked:"", done:"", open:[], secs:0, why:("gate exit \($rc), no decision: " + $e), reason:""}' >> "$OUT"
    exit 5
  fi
  # A block that is not a review round (a nudge, a missing outcome) is answered by the same round
  # again, and is not a row: the rows are the review rounds, numbered 1..n.
  if [ "$decision" = block ] && [ -z "$asked" ]; then
    if [ "${again:-0}" -ge 2 ]; then
      # The gate keeps sending the work back without asking the reviewer: the case cannot go on.
      jq -nc --argjson k "$k" --arg r "$reason" '{round:$k, decision:"replay-stopped", asked:"", done:"", open:[], secs:0, why:"the gate blocked three times without a review", reason:$r}' >> "$OUT"
      exit 3
    fi
    again=$(( ${again:-0} + 1 )); continue
  fi
  kind=sent_back; why=""
  if [ "$decision" != block ]; then
    kind="${done_v:-none}"
    why="$(grep -E '\[review-gate\]' "$SUPERVISOR_STATE_DIR/supervisor.log" 2>/dev/null | tail -4 | sed -E 's/^[0-9-]+ [0-9:]+ \[review-gate\] (\[[^]]+\] )?//')"
  fi
  jq -nc --argjson k "$k" --arg kind "$kind" --arg asked "$asked" --arg reason "$reason" --arg done "$done_v" \
        --argjson open "$open" --argjson secs "$dt" --arg why "$why" \
     '{round:$k, decision:$kind, asked:$asked, done:$done, open:$open, secs:$secs, why:$why, reason:$reason}' >> "$OUT"
  [ "$decision" = block ] || break
  again=0
  k=$((k + 1))
done
exit 0
