#!/bin/bash
# The gate's own clock: it stops its long steps before Claude Code kills it.
#
# What happened (21 Dec, a Mac chat): a round's verifier took 73 minutes, the final checks after the
# reviewer's PASS ran on, and at three hours to the second Claude Code killed the Stop hook mid-check.
# No verdict, no event: the run showed "final checks" with nobody running them, and the review the
# director was waiting for never came.
#
# Asserted, with the hook's limit shrunk to seconds, each step finishing before that limit:
#   - the limit the gate assumes is the one install.sh writes for it
#   - a round's checks that outlive the gate's time are stopped, with everything they started, even
#     when they ignore TERM; the worker gets the turn back with the reason, the run's events say so,
#     nothing is accepted
#   - the same again parks the run for a person, with the reason
#   - final checks after a PASS that outlive it are stopped the same way, no pass is written, and
#     running out twice in a row parks the run although the round's checks before them were in time
#   - a long project's closing verify of the whole run is bounded the same way
#   - checks that finish in time change nothing
set -u
GATE="$(cd "$(dirname "$0")/.." && pwd)/hooks/review-gate.sh"
ROOT="$(cd "$(dirname "$GATE")/.." && pwd)"
fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }

TMP="$(mktemp -d)" && [ -d "$TMP" ] || { echo "no temp folder"; exit 1; }
# Only what this suite started under its own folder, should a check outlive a failed assertion.
trap 'pkill -f "$TMP/" 2>/dev/null; rm -rf "$TMP"' EXIT

echo "===== the limit is the one the hook is given ====="
_inst="$(grep -o 'cmd("hooks/review-gate.sh"), "timeout": [0-9]*' "$ROOT/install.sh" | grep -o '[0-9]*$')"
_conf="$(bash -c ". '$ROOT/supervisor/config.sh' >/dev/null 2>&1; echo \$SUPERVISOR_GATE_HOOK_SECONDS")"
[ -n "$_inst" ] && [ "$_inst" = "$_conf" ] && ok "install.sh gives the gate ${_inst}s and the gate counts from ${_conf}s" \
  || bad "install.sh says '${_inst}', the gate assumes '${_conf}'"

# One project, one run, a fake Codex that passes. $1 = case name.
setup() {
  local name="$1"
  export SUPERVISOR_STATE_DIR="$TMP/state-$name"; mkdir -p "$SUPERVISOR_STATE_DIR"
  . "$ROOT/bin/supervisor-lib.sh"
  export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true CODEX_SESSIONS_DIR="$TMP/cs-$name"; mkdir -p "$CODEX_SESSIONS_DIR"
  unset SUPERVISOR_PROFILE SUPERVISOR_REVIEW_TEAM SUPERVISOR_REPORT_LANGUAGE VERIFY_ROUND
  FAKE="$TMP/fake-$name"; mkdir -p "$FAKE"
  printf '#!/bin/bash\nif [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi\necho reviewed >> "%s/reviews"\nprintf "STATE: COMPLETE\\nVERDICT: PASS\\n"\n' "$FAKE" > "$FAKE/codex"
  chmod +x "$FAKE/codex"
  P="$TMP/proj-$name"; mkdir -p "$P"; git -C "$P" init -q; git -C "$P" config user.email t@t; git -C "$P" config user.name t
  echo a > "$P/a.txt"; git -C "$P" add -A; git -C "$P" commit -qm base; BASE="$(git -C "$P" rev-parse HEAD)"
  echo b >> "$P/a.txt"; git -C "$P" commit -qam work
  IDIR="$(instance_dir "$(slug_for "$P")")"; mkdir -p "$IDIR"
  RID="run-$name"
  printf '%s\n' "$(canon_path "$P")" > "$IDIR/project"; echo "$RID" > "$IDIR/run-id"; echo "$BASE" > "$IDIR/base-sha"
  declare_done
  # A check that would run for two minutes, deaf to TERM (its children inherit that), and a child of
  # it that leaves a mark if it is not stopped.
  printf '#!/bin/bash\ntrap "" TERM\n( sleep 120; : > "%s/child-finished" ) &\nsleep 120\n: > "%s/finished"\n' "$FAKE" "$FAKE" > "$FAKE/slow.sh"
  chmod +x "$FAKE/slow.sh"
}
declare_done() {
  jq -nc --arg r "$RID" --arg n "$RANDOM" '{result:"succeeded_changes", summary:("готово " + $n), run_id:$r, ts:"2026-12-21 12:00"}' \
    > "$IDIR/outcome.json"
}
gate() {   # $1 = the hook's limit in seconds [$2 = session id] → the gate's stdout
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "${2:-s-clock}" "${TR:-}" "$P" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_GATE_HOOK_SECONDS="$1" SUPERVISOR_GATE_RESERVE_SECONDS=10 \
      SUPERVISOR_GATE_KILL_GRACE=3 SUPERVISOR_FINAL_POLL=1 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
left_running() { sleep 3; pgrep -f "$FAKE/slow.sh" >/dev/null && echo STILL_RUNNING; [ -e "$FAKE/child-finished" ] && echo CHILD_RAN; true; }

echo "===== a round's checks that outlive the gate's time ====="
( setup round
  ( cd "$P" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --timeout 600 "slow suite" -- "$FAKE/slow.sh" >/dev/null )
  t0=$(date +%s); out="$(gate 30)"; t1=$(date +%s)
  echo "TOOK=$((t1 - t0))"
  printf '%s' "$out" | jq -e '.decision == "block"' >/dev/null 2>&1 && echo BLOCK
  printf '%s' "$out" | grep -q "не вмістилися" && echo SAID
  grep -qs '"gate.verify".*"failed".*Перевірки раунду не вмістилися' "$IDIR/run-events.jsonl" && echo EVENT
  [ -s "$FAKE/reviews" ] && echo REVIEWED
  left_running
  echo "DONE=$(cat "$IDIR/done" 2>/dev/null)"
  out="$(gate 30)"
  echo "DONE2=$(cat "$IDIR/done" 2>/dev/null)"
  grep -qs "двічі поспіль" "$IDIR/run-events.jsonl" && echo EVENT2
) > "$TMP/round" 2>&1
_took="$(sed -n 's/^TOOK=//p' "$TMP/round")"
[ -n "$_took" ] && [ "$_took" -lt 30 ] && grep -q BLOCK "$TMP/round" && grep -q SAID "$TMP/round" \
  && ok "stopped before the hook's limit (${_took}s of 30), the turn back with the reason" || bad "round: $(tr '\n' ' ' < "$TMP/round")"
grep -q EVENT "$TMP/round" && ! grep -q REVIEWED "$TMP/round" && grep -q "^DONE=$" "$TMP/round" \
  && ok "the run's events say so; no review spent, nothing accepted" || bad "round events/verdict: $(tr '\n' ' ' < "$TMP/round")"
! grep -qE "STILL_RUNNING|CHILD_RAN" "$TMP/round" && [ ! -e "$TMP/fake-round/finished" ] \
  && ok "the check, deaf to TERM, is stopped with what it started" || bad "the check or its child ran on: $(tr '\n' ' ' < "$TMP/round")"
grep -q "DONE2=needs-user" "$TMP/round" && grep -q EVENT2 "$TMP/round" \
  && ok "the same again: parked for a person, with the reason" || bad "second time: $(tr '\n' ' ' < "$TMP/round")"

echo "===== final checks after a PASS that outlive it, twice ====="
( setup final
  ( cd "$P" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" "quick" -- true >/dev/null )
  ( cd "$P" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final --timeout 600 "slow suite" -- "$FAKE/slow.sh" >/dev/null )
  t0=$(date +%s); out="$(gate 45)"; t1=$(date +%s)
  echo "TOOK=$((t1 - t0))"
  [ -s "$FAKE/reviews" ] && echo REVIEWED
  printf '%s' "$out" | grep -q "фінальні перевірки ще йшли" && echo SAID
  grep -qs '"gate.verify".*"failed".*Фінальні перевірки не вмістилися' "$IDIR/run-events.jsonl" && echo EVENT
  left_running
  echo "DONE=$(cat "$IDIR/done" 2>/dev/null)"
  # The worker stops again on the same work: the round's checks pass in time, the final ones do not.
  declare_done
  t0=$(date +%s); out="$(gate 45 s-clock-2)"; t1=$(date +%s)
  echo "TOOK2=$((t1 - t0))"
  echo "DONE2=$(cat "$IDIR/done" 2>/dev/null)"
  grep -qs "двічі поспіль" "$IDIR/run-events.jsonl" && echo EVENT2
) > "$TMP/final" 2>&1
_took="$(sed -n 's/^TOOK=//p' "$TMP/final")"; _took2="$(sed -n 's/^TOOK2=//p' "$TMP/final")"
grep -q REVIEWED "$TMP/final" && grep -q SAID "$TMP/final" && grep -q EVENT "$TMP/final" && grep -q "^DONE=$" "$TMP/final" \
  && [ -n "$_took" ] && [ "$_took" -lt 45 ] \
  && ok "reviewed and passed, then the final checks stopped before the hook's limit (${_took}s of 45) — no pass written" || bad "final: $(tr '\n' ' ' < "$TMP/final")"
! grep -qE "STILL_RUNNING|CHILD_RAN" "$TMP/final" && [ ! -e "$TMP/fake-final/finished" ] \
  && ok "the final check, deaf to TERM, is stopped with what it started" || bad "the final check or its child ran on: $(tr '\n' ' ' < "$TMP/final")"
grep -q "DONE2=needs-user" "$TMP/final" && grep -q EVENT2 "$TMP/final" && [ -n "$_took2" ] && [ "$_took2" -lt 45 ] \
  && ok "the final checks running out again: parked for a person, though the round's checks were in time" || bad "final twice: $(tr '\n' ' ' < "$TMP/final")"

echo "===== a long project's closing verify of the whole run ====="
( setup plan
  TR="$TMP/tr-plan.jsonl"
  printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"шматок готовий"}]}}' > "$TR"
  piece() { ( cd "$P" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" "$@" ); }
  piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
  echo c >> "$P/a.txt"; git -C "$P" commit -qam piece
  declare_done
  printf '{"session_id":"s-p1","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$P" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" >/dev/null 2>&1
  . "$ROOT/bin/lib/pieces.sh"
  echo "PIECE=$(pieces_json "$IDIR" | jq -r '.pieces[0].state' 2>/dev/null)"
  # The coverage question is the reviewer's, asked before the closing verify; not what is tested here.
  export SUPERVISOR_PLAN_COVERAGE=0
  ( cd "$P" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --timeout 600 "slow suite" -- "$FAKE/slow.sh" >/dev/null )
  declare_done
  t0=$(date +%s); out="$(gate 30 s-p2)"; t1=$(date +%s)
  echo "TOOK=$((t1 - t0))"
  grep -qs "the whole task's outcome declared" "$SUPERVISOR_STATE_DIR"/*.log && echo CLOSING
  printf '%s' "$out" | grep -q "не вмістилися" && echo SAID
  echo "DONE=$(cat "$IDIR/done" 2>/dev/null)"
  left_running
) > "$TMP/plan" 2>&1
_took="$(sed -n 's/^TOOK=//p' "$TMP/plan")"
grep -q "PIECE=accepted" "$TMP/plan" && grep -q CLOSING "$TMP/plan" && grep -q SAID "$TMP/plan" && grep -q "^DONE=$" "$TMP/plan" \
  && ! grep -qE "STILL_RUNNING|CHILD_RAN" "$TMP/plan" && [ -n "$_took" ] && [ "$_took" -lt 30 ] \
  && ok "the plan's closing verify stops before the hook's limit (${_took}s of 30), not closed as passed" || bad "plan: $(tr '\n' ' ' < "$TMP/plan")"

echo "===== checks that finish in time change nothing ====="
( setup quick
  ( cd "$P" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" "quick" -- true >/dev/null )
  out="$(gate 600)"
  [ -s "$FAKE/reviews" ] && echo REVIEWED
  printf '%s' "$out" | grep -q "не вмістилися" && echo SAID
  echo "DONE=$(cat "$IDIR/done" 2>/dev/null)"
) > "$TMP/quick" 2>&1
grep -q REVIEWED "$TMP/quick" && ! grep -q SAID "$TMP/quick" && grep -q "DONE=passed" "$TMP/quick" \
  && ok "reviewed and accepted as before" || bad "quick: $(tr '\n' ' ' < "$TMP/quick")"

echo
[ "$fails" -eq 0 ] && echo "gate clock: all passed" || echo "gate clock: $fails failed"
exit "$fails"
