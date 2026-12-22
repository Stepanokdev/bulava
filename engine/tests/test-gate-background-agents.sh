#!/bin/bash
# A server worker that ends its turn to wait for its own background subagents.
#
# What happened (6 Nov, a factory task on a server): the worker gave the phone checks to two background
# subagents and ended its turn with "waiting on the device agents". The gate took the stop for a
# hand-in; the independent check ran while a subagent was still changing the Android repository,
# voided its own result, and the run was parked for a person.
#
# `background_agents_live` reads the transcript the Stop hook is given and names the subagents that
# are still at work. Asserted:
#   - a launched subagent with no terminal task-notification is live
#   - a notification that is only queued (`queue-operation`) settles it, as does a delivered one
#   - a subagent whose own transcript has been still past the idle limit is taken as gone
#   - background shells and the tool descriptions in the system prompt are not subagents
#   - nothing in the transcript at all: nothing live, and no error
set -u
GATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../hooks" && pwd)/review-gate.sh"

fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }

command -v python3 >/dev/null 2>&1 || { echo "SKIP: python3 not installed"; exit 0; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fn="$T/fn.sh"
sed -n '/^background_agents_live() {/,/^}/p' "$GATE" > "$fn"
[ -s "$fn" ] || { echo "background_agents_live not found in $GATE"; exit 1; }
# shellcheck disable=SC1090
. "$fn"

A1=a3641e6b359cd2c73; A2=a74783cf3e3a553e5
tx="$T/sess.jsonl"; mkdir -p "$T/sess/subagents"
python3 - "$tx" "$A1" "$A2" <<'PY'
import json, sys
tx, a1, a2 = sys.argv[1:4]
rows = [
  {"type": "api-request-shape", "x": "<task-notification> arrives when the workflow completes. agentId: a0000000000000000"},
  {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "Agent", "input": {"prompt": "android"}},
     {"type": "tool_use", "id": "t2", "name": "Agent", "input": {"prompt": "ios", "run_in_background": True}},
     {"type": "tool_use", "id": "t3", "name": "Bash", "input": {"command": "./gradlew test", "run_in_background": True}},
     {"type": "tool_use", "id": "t4", "name": "Bash", "input": {"command": "grep agentId transcript.jsonl"}},
     {"type": "tool_use", "id": "t5", "name": "Agent", "input": {"prompt": "read the docs"}}]}},
  {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1",
     "content": [{"type": "text", "text": "Async agent launched successfully.\nagentId: %s (internal ID)" % a1}]}]}},
  {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t2",
     "content": [{"type": "text", "text": "Async agent launched successfully.\nagentId: %s (internal ID)" % a2}]}]}},
  {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t3",
     "content": "Command running in background with ID: b0zjqh7f5."}]}},
  # 21 Dec: a shell that printed a transcript naming agents launched none of them
  {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t4",
     "content": "{\"x\": \"agentId: a0000000000000000 (internal ID)\"} agentId: a5555555555555555"}]}},
  # an agent that ran in the foreground and has already answered is not waited for
  {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t5",
     "content": [{"type": "text", "text": "The docs say X.\nagentId: a6666666666666666 (use SendMessage to continue)"}]}]}},
  {"type": "assistant", "message": {"content": [{"type": "text", "text": "Waiting on the device agents."}]}},
]
open(tx, "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
touch "$T/sess/subagents/agent-$A1.jsonl" "$T/sess/subagents/agent-$A2.jsonl"

live="$(background_agents_live "$tx" | tr '\n' ' ')"
[ "$live" = "$A1 $A2 " ] && ok "two launched subagents with no notification are live" || bad "expected both live, got '$live'"
case " $live" in *a0000000000000000*|*a5555555555555555*|*a6666666666666666*)
  bad "an agentId in a shell's output or a finished foreground agent was taken for a launch: '$live'" ;;
  *) ok "an agentId in a shell's output, or a foreground agent that already answered, is no launch" ;; esac

python3 - "$tx" "$A2" <<'PY'
import json, sys
tx, a = sys.argv[1:3]
row = {"type": "queue-operation", "operation": "enqueue",
       "content": "<task-notification>\n<task-id>%s</task-id>\n<status>completed</status>\n</task-notification>" % a}
open(tx, "a").write(json.dumps(row) + "\n")
PY
live="$(background_agents_live "$tx" | tr '\n' ' ')"
[ "$live" = "$A1 " ] && ok "a queued completion settles a subagent before it is delivered" || bad "expected only $A1, got '$live'"

touch -t 202001010000 "$T/sess/subagents/agent-$A1.jsonl"
live="$(SUPERVISOR_BG_IDLE_SECONDS=600 background_agents_live "$tx")"
[ -z "$live" ] && ok "a subagent whose transcript is long still is taken as gone" || bad "idle subagent still live: '$live'"
touch "$T/sess/subagents/agent-$A1.jsonl"

python3 - "$tx" "$A1" <<'PY'
import json, sys
tx, a = sys.argv[1:3]
row = {"type": "user", "message": {"content": "<task-notification>\n<task-id>%s</task-id>\n<status>killed</status>" % a}}
open(tx, "a").write(json.dumps(row) + "\n")
PY
live="$(background_agents_live "$tx")"
[ -z "$live" ] && ok "a delivered notification with a terminal status settles the last one" || bad "still live: '$live'"

# After the worker declared its result (17 Dec: a server task waited 50 minutes of 90 on a subagent
# that had nothing more to do): one with nothing moving for five minutes is taken as finished.
B1=ab1111111111111111; B2=ab2222222222222222; B3=ab3333333333333333
tx2="$T/decl.jsonl"; mkdir -p "$T/decl/subagents"
python3 - "$tx2" "$B1" "$B2" "$B3" <<'PY'
import json, sys
tx, *ids = sys.argv[1:]
rows = [{"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t%d" % i, "name": "Agent", "input": {}} for i in range(len(ids))]}}]
rows += [{"type": "user", "timestamp": "2026-12-17T19:00:00Z", "message": {"content": [{"type": "tool_result", "tool_use_id": "t%d" % i,
         "content": [{"type": "text", "text": "Async agent launched successfully.\nagentId: %s (internal ID)" % a}]}]}}
        for i, a in enumerate(ids)]
open(tx, "w").write("".join(json.dumps(r) + "\n" for r in rows))
PY
touch -t 202001010000 "$T/decl/subagents/agent-$B1.jsonl"     # still since long ago
touch "$T/decl/subagents/agent-$B2.jsonl"                     # writing right now
#                                                               B3: no transcript of its own at all
IDIR_SCOPE="$T/idir"; mkdir -p "$IDIR_SCOPE"; echo run-7 > "$IDIR_SCOPE/run-id"
live="$(background_agents_live "$tx2" | tr '\n' ' ')"
[ "$live" = "$B2 $B3 " ] && ok "before the worker declares, the hour rule stands (still since 2020: gone; the rest live)" \
  || bad "undeclared: expected '$B2 $B3 ', got '$live'"
printf '{"run_id":"run-7","result":"succeeded_changes"}\n' > "$IDIR_SCOPE/outcome.json"
touch -t "$(date -v-10M +%Y%m%d%H%M 2>/dev/null || date -d '-10 min' +%Y%m%d%H%M)" "$IDIR_SCOPE/outcome.json"
Q="$T/quiet"; : > "$Q"
live="$(BG_QUIET_FILE="$Q" background_agents_live "$tx2" | tr '\n' ' ')"
[ "$live" = "$B2 " ] && ok "declared ten minutes ago: the one still writing is waited for, the silent ones are not" \
  || bad "declared: expected '$B2 ', got '$live'"
grep -q "$B3" "$Q" && ok "and the ones taken as finished are named for the log" || bad "quiet ones not named: $(cat "$Q")"
touch "$IDIR_SCOPE/outcome.json"
live="$(background_agents_live "$tx2" | tr '\n' ' ')"
[ "$live" = "$B2 $B3 " ] && ok "declared a moment ago: the short wait has not run out yet" || bad "fresh declaration: got '$live'"
printf '{"run_id":"run-6","result":"succeeded_changes"}\n' > "$IDIR_SCOPE/outcome.json"
touch -t "$(date -v-10M +%Y%m%d%H%M 2>/dev/null || date -d '-10 min' +%Y%m%d%H%M)" "$IDIR_SCOPE/outcome.json"
live="$(background_agents_live "$tx2" | tr '\n' ' ')"
[ "$live" = "$B2 $B3 " ] && ok "a declaration of another run is no declaration" || bad "foreign declaration: got '$live'"
grep -q 'taken as finished, not waited for' "$GATE" && ok "the gate logs whom it stopped waiting for" || bad "no log line in the gate"
unset IDIR_SCOPE

live="$(background_agents_live "$T/none.jsonl"; echo "rc=$?")"
[ "$live" = "rc=0" ] && ok "no transcript: nothing live, no error" || bad "missing transcript gave '$live'"

grep -q 'Subagents still at work' "$GATE" && grep -q 'SUPERVISOR_BG_WAIT_ON_MAC:-1}" = 1' "$GATE" \
  && ok "the wait is wired into the gate, on a server and on the Mac" || bad "the gate does not call the wait"

# The wait itself, through the gate on the server profile: the worker declared, its one subagent goes
# quiet while the gate waits — the same stop goes on to the review, no second declaration asked for.
ROOT="$(cd "$(dirname "$GATE")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$T/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
( . "$ROOT/bin/supervisor-lib.sh"
  export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true CODEX_SESSIONS_DIR="$T/cs"; mkdir -p "$CODEX_SESSIONS_DIR"
  unset SUPERVISOR_REVIEW_TEAM SUPERVISOR_REPORT_LANGUAGE VERIFY_ROUND
  FAKE="$T/fake"; mkdir -p "$FAKE"
  printf '#!/bin/bash\nif [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi\necho reviewed >> "%s/reviews"\nprintf "STATE: COMPLETE\\nVERDICT: PASS\\n"\n' "$FAKE" > "$FAKE/codex"
  chmod +x "$FAKE/codex"
  P="$T/proj"; mkdir -p "$P"; git -C "$P" init -q; git -C "$P" config user.email t@t; git -C "$P" config user.name t
  echo a > "$P/a.txt"; git -C "$P" add -A; git -C "$P" commit -qm base; BASE="$(git -C "$P" rev-parse HEAD)"
  echo b >> "$P/a.txt"; git -C "$P" commit -qam work
  IDIR="$(instance_dir "$(slug_for "$P")")"; mkdir -p "$IDIR"
  printf '%s\n' "$(canon_path "$P")" > "$IDIR/project"; echo run-w > "$IDIR/run-id"; echo "$BASE" > "$IDIR/base-sha"
  W=ac1111111111111111; tx="$T/w.jsonl"; mkdir -p "$T/w/subagents"
  printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Agent","input":{"run_in_background":true}}]}}' "{\"type\":\"user\",\"timestamp\":\"2026-12-17T19:00:00Z\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":[{\"type\":\"text\",\"text\":\"agentId: $W (internal ID)\"}]}]}}" \
    '{"type":"assistant","message":{"content":[{"type":"text","text":"готово"}]}}' > "$tx"
  touch "$T/w/subagents/agent-$W.jsonl"
  jq -nc '{result:"succeeded_changes", summary:"готово", run_id:"run-w", ts:"2026-12-19 12:00"}' > "$IDIR/outcome.json"
  # The subagent keeps writing until the gate has started waiting for it, however long the gate takes
  # to get there; then it falls silent. So the gate cannot find it quiet before the wait begins.
  ( for _ in $(seq 1 600); do
      grep -qs "waiting for them" "$SUPERVISOR_STATE_DIR"/*.log && break
      touch "$T/w/subagents/agent-$W.jsonl"; sleep 0.2
    done ) &
  out="$(printf '{"session_id":"sw","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$tx" "$P" \
    | SUPERVISOR_PROFILE=server ORCHESTRATOR_RUN_ID=run-w SUPERVISOR_VERIFIER_ENABLED=0 SUPERVISOR_BG_IDLE_DECLARED_SECONDS=2 \
      SUPERVISOR_BG_POLL_SECONDS=5 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null)"
  grep -q "waiting for them" "$SUPERVISOR_STATE_DIR"/*.log 2>/dev/null && echo WAITED
  grep -q "all quiet after the declaration" "$SUPERVISOR_STATE_DIR"/*.log 2>/dev/null && echo QUIET
  [ -s "$FAKE/reviews" ] && echo REVIEWED
  printf '%s' "$out" | grep -q "завершили роботу" && echo ASKED_AGAIN
  echo "DONE=$(cat "$IDIR/done" 2>/dev/null)"
) > "$T/integ" 2>&1
grep -q WAITED "$T/integ" && grep -q QUIET "$T/integ" && ok "gate: it waited, then took the silent subagent as finished" || bad "gate: no wait or no quiet ($(tr '\n' ' ' < "$T/integ"))"
grep -q REVIEWED "$T/integ" && ! grep -q ASKED_AGAIN "$T/integ" && grep -q "DONE=passed" "$T/integ" \
  && ok "gate: the same stop went on to the review and was accepted, no second declaration asked" || bad "gate: $(tr '\n' ' ' < "$T/integ")"

# On the Mac (21 Dec): the worker launched two research subagents, said it would plan once they
# reported, and ended its turn without declaring anything. The gate ran the whole verifier for 39
# minutes on an untouched tree and then Codex said "it handed the turn back", while the reports sat
# unread. Now the stop waits for them, with no verifier and no review, and sends the worker on to
# their reports; a message he writes during the wait is handed over at once.
mac_case() {   # $1=case name; runs the gate on the Mac profile, prints markers into $T/mac-$1
  local name="$1"
  ( . "$ROOT/bin/supervisor-lib.sh"
    export SUPERVISOR_STATE_DIR="$T/state-$name"; mkdir -p "$SUPERVISOR_STATE_DIR"
    . "$ROOT/bin/supervisor-lib.sh"; BIN_DIR="$ROOT/bin"
    unset SUPERVISOR_PROFILE SUPERVISOR_REVIEW_TEAM SUPERVISOR_REPORT_LANGUAGE VERIFY_ROUND
    export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true CODEX_SESSIONS_DIR="$T/cs-$name"; mkdir -p "$CODEX_SESSIONS_DIR"
    FAKE="$T/fake-$name"; mkdir -p "$FAKE"
    printf '#!/bin/bash\nif [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi\necho reviewed >> "%s/reviews"\nprintf "STATE: COMPLETE\\nVERDICT: PASS\\n"\n' "$FAKE" > "$FAKE/codex"
    chmod +x "$FAKE/codex"
    P="$T/proj-$name"; mkdir -p "$P"; git -C "$P" init -q; git -C "$P" config user.email t@t; git -C "$P" config user.name t
    echo a > "$P/a.txt"; git -C "$P" add -A; git -C "$P" commit -qm base; BASE="$(git -C "$P" rev-parse HEAD)"
    IDIR="$(instance_dir "$(slug_for "$P")")"; mkdir -p "$IDIR"
    printf '%s\n' "$(canon_path "$P")" > "$IDIR/project"; echo run-m > "$IDIR/run-id"; echo "$BASE" > "$IDIR/base-sha"
    W=ad2222222222222222; tx="$T/m-$name.jsonl"; mkdir -p "$T/m-$name/subagents"
    printf '%s\n' '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t","name":"Agent","input":{"prompt":"research"}}]}}' "{\"type\":\"user\",\"timestamp\":\"2026-12-21T00:16:16Z\",\"message\":{\"content\":[{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":[{\"type\":\"text\",\"text\":\"Async agent launched successfully.\\nagentId: $W (internal ID)\"}]}]}}" \
      '{"type":"assistant","message":{"content":[{"type":"text","text":"Двоє помічників вивчають, план складу, коли вони повернуться."}]}}' > "$tx"
    touch "$T/m-$name/subagents/agent-$W.jsonl"
    # The subagent writes until the gate waits for it; then, by case, it reports or he writes.
    ( for _ in $(seq 1 600); do
        grep -qs "waiting for them" "$SUPERVISOR_STATE_DIR"/*.log && break
        touch "$T/m-$name/subagents/agent-$W.jsonl"; sleep 0.2
      done
      case "$name" in
        report) printf '%s\n' "{\"type\":\"user\",\"message\":{\"content\":\"<task-notification><task-id>$W</task-id><status>completed</status></task-notification>\"}}" >> "$tx" ;;
        busy)   busy_chat_enqueue "$IDIR" "Зроби ще й темну тему" m-busy >/dev/null || echo ENQUEUE_FAILED
                for _ in $(seq 1 100); do touch "$T/m-$name/subagents/agent-$W.jsonl"; sleep 0.2; done ;;
        restart) echo run-new > "$IDIR/run-id"     # the folder passes to another run mid-wait…
                busy_chat_enqueue "$IDIR" "Повідомлення новому прогону" m-new >/dev/null || echo ENQUEUE_FAILED
                for _ in $(seq 1 100); do touch "$T/m-$name/subagents/agent-$W.jsonl"; sleep 0.2; done ;;
      esac ) &
    out="$(printf '{"session_id":"sm","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$tx" "$P" \
      | ORCHESTRATOR_RUN_ID=run-m SUPERVISOR_BG_POLL_SECONDS=5 SUPERVISOR_BG_WAIT_SECONDS=60 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null)"
    wait
    grep -q "waiting for them" "$SUPERVISOR_STATE_DIR"/*.log 2>/dev/null && echo WAITED
    grep -q "verif" "$IDIR/review-stage" 2>/dev/null && echo VERIFYING_LEFT
    grep -qs '"gate.verify"' "$IDIR/run-events.jsonl" && echo VERIFIED
    [ -s "$FAKE/reviews" ] && echo REVIEWED
    printf '%s' "$out" | grep -q "завершили роботу" && echo SENT_TO_REPORTS
    printf '%s' "$out" | grep -q "Зроби ще й темну тему" && echo HANDED_OVER
    printf '%s' "$out" | jq -e '.decision == "block"' >/dev/null 2>&1 && echo BLOCK
    printf '%s' "$out" | grep -q "Повідомлення новому прогону" && echo TOOK_NEW_RUNS
    busy_chat_waiting "$IDIR" && echo STILL_UNREAD
    grep -q "passed to another run while waiting" "$SUPERVISOR_STATE_DIR"/*.log 2>/dev/null && echo LEFT
    echo "DONE=$(cat "$IDIR/done" 2>/dev/null)"
  ) > "$T/mac-$name" 2>&1
}
mac_case report
grep -q WAITED "$T/mac-report" && grep -q SENT_TO_REPORTS "$T/mac-report" && grep -q BLOCK "$T/mac-report" \
  && ok "Mac: a stop with a subagent at work waits for it, then sends the worker on to its report" || bad "Mac report: $(tr '\n' ' ' < "$T/mac-report")"
! grep -qE "VERIFIED|REVIEWED" "$T/mac-report" && grep -q "DONE=$" "$T/mac-report" \
  && ok "Mac: no verifier, no review and no verdict on that stop" || bad "Mac report reviewed: $(tr '\n' ' ' < "$T/mac-report")"
mac_case busy
grep -q WAITED "$T/mac-busy" && grep -q HANDED_OVER "$T/mac-busy" && grep -q BLOCK "$T/mac-busy" \
  && ok "Mac: his Busy Chat message written during the wait reaches the worker at once" || bad "Mac busy: $(tr '\n' ' ' < "$T/mac-busy")"
! grep -qE "VERIFIED|REVIEWED|SENT_TO_REPORTS" "$T/mac-busy" \
  && ok "Mac: …without waiting for the subagent and without a review" || bad "Mac busy reviewed: $(tr '\n' ' ' < "$T/mac-busy")"
mac_case restart
grep -q WAITED "$T/mac-restart" && grep -q LEFT "$T/mac-restart" && grep -q STILL_UNREAD "$T/mac-restart" \
  && ! grep -qE "TOOK_NEW_RUNS|BLOCK|REVIEWED|VERIFIED" "$T/mac-restart" \
  && ok "Mac: the folder passes to another run mid-wait — the old stop leaves, the new run's message stays unread for it" \
  || bad "Mac restart: $(tr '\n' ' ' < "$T/mac-restart")"

echo
[ "$fails" -eq 0 ] && echo "background agents: all passed" || echo "background agents: $fails failed"
exit "$fails"
