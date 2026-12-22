#!/bin/bash
# Busy Chat: what the director writes while the worker works reaches it mid-work, and the worker
# answers without stopping.
#   • worker-send --busy while a turn runs puts the message in the Busy Chat inbox (TIER=busy-inbox),
#     not in the queue for the end of the turn; without --busy it is queued as before
#   • the next tool call's PostToolUse hook hands it over once, with how to answer; a second call gets
#     nothing; it is marked read with the time; another project's message is not taken; a subagent's
#     tool call leaves it for the worker; a long message arrives whole
#   • what reached the worker is kept with the follow-ups the review reads, under the thread
#   • a message written to an earlier run of the project is not handed to the new one: it goes where
#     the ordinary queue puts a message whose run is gone
#   • nothing waits: the hook says nothing and exits 0
#   • `$IDIR/say` writes the answer with copies of its pictures (PNG that decodes whole); a non-picture,
#     a PNG cut off or damaged inside, a JPEG, a missing file and an empty answer are refused with the
#     reason and nothing is written
#   • a message no tool call took is handed over by the stop, before any review, the outcome kept
#   • a message the stop did not take either is parked for the ordinary delivery once no turn runs
#   • install.sh registers the hook for every tool
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-tmux.sh"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_DIR="$ROOT/bin"
TMP="$(mktemp -d)"
export HOME="$TMP/home"; mkdir -p "$HOME/.claude/sessions"
export SUPERVISOR_STATE_DIR="$TMP/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true" SUPERVISOR_CLAUDE_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$TMP/codex-sessions"; mkdir -p "$CODEX_SESSIONS_DIR"
export SUPERVISOR_INJECT_CMD="$TMP/inject"
printf '#!/bin/bash\necho typed >> "%s/typed"\nexit 0\n' "$TMP" > "$SUPERVISOR_INJECT_CMD"; chmod +x "$SUPERVISOR_INJECT_CMD"
. "$BIN_DIR/supervisor-lib.sh"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

PROJECT="$TMP/project"; mkdir -p "$PROJECT"
( cd "$PROJECT" && git init -q && git config user.email t@t && git config user.name t \
    && echo base > a.txt && git add -A && git commit -qm init >/dev/null )
SLUG="$(slug_for "$PROJECT")"; IDIR="$SUP_INSTANCES/$SLUG"; mkdir -p "$IDIR/dispatches"
SESSION="$(session_name "$SLUG")"; RID="RUN-BUSY-CHAT"
printf '%s\n' "$(canon_path "$PROJECT")" > "$IDIR/project"
printf '%s\n' "$SESSION" > "$IDIR/session"
printf '%s\n' "$RID" > "$IDIR/run-id"
printf '%s\n' "$(git -C "$PROJECT" rev-parse HEAD)" > "$IDIR/base-sha"
ln -s "$BIN_DIR/worker-say.sh" "$IDIR/say"
jq -nc '{id:"D-1", at:"2026-12-21T01:00:00Z", task:"кнопка", thread_id:"t-busy"}' > "$IDIR/dispatch.json"
FU="$IDIR/stop-followups.jsonl"
BUSY="$(busy_chat_dir "$IDIR")"
inbox(){ ls "$BUSY/inbox" 2>/dev/null | grep -c '\.json$'; }

trap 'tmux kill-session -t "$SESSION" 2>/dev/null || true; rm -rf "$TMP"' EXIT
tmux new-session -d -s "$SESSION" "sleep 600" 2>/dev/null
status(){ printf '{"pid":%s,"sessionId":"test","tmux":"%s:@1.%%1","status":"%s"}\n' "$$" "$SESSION" "$1" > "$HOME/.claude/sessions/$$.json"; }
status busy

echo "===== a message written while the turn runs waits for the next tool call ====="
out="$(bash "$BIN_DIR/worker-send.sh" --mode conversation --busy --message-id M-1 "$PROJECT" - - "$RID" "Кнопку зроби зеленою" 2>&1)"; rc=$?
check "TIER=busy-inbox, exit 0"              '[ "$rc" = 0 ] && printf "%s" "$out" | grep -q "TIER=busy-inbox"'
check "one message in the inbox, his words"  '[ "$(inbox)" = 1 ] && jq -e ".id == \"M-1\" and .text == \"Кнопку зроби зеленою\" and .run_id == \"$RID\"" "$BUSY"/inbox/*.json >/dev/null'
check "not queued for the end of the turn"   '[ ! -s "$(undelivered_file "$IDIR")" ]'
LONG="$(python3 -c 'print("слово " * 6000, end="")')ГОЛОВНЕ В КІНЦІ"
out="$(bash "$BIN_DIR/worker-send.sh" --mode conversation --busy --message-id M-LONG "$PROJECT" - - "$RID" "$LONG" 2>&1)"; rc=$?
check "a long message (36 000+ chars) kept whole" '[ "$rc" = 0 ] && jq -s -e --arg t "$LONG" "any(.[]; .id == \"M-LONG\" and .text == \$t)" "$BUSY"/inbox/*.json >/dev/null'
rm -f "$(grep -l M-LONG "$BUSY"/inbox/*.json)"

out="$(bash "$BIN_DIR/worker-send.sh" --mode conversation --message-id M-2 "$PROJECT" - - "$RID" "звичайне" 2>&1)"; rc=$?
check "without --busy: queued as before"     '[ "$rc" = 2 ] && printf "%s" "$out" | grep -q "TIER=queued" && [ "$(inbox)" = 1 ]'
: > "$(undelivered_file "$IDIR")"

echo "===== the next tool call hands it over, once ====="
hook(){ printf '{"hook_event_name":"PostToolUse","tool_name":"%s","cwd":"%s","session_id":"s"%s}' "${2:-Read}" "$1" "${3:-}" \
          | ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/hooks/busy-inbox.sh"; }
# Another project's message waits too: it is not this worker's to read.
OTHER="$TMP/other"; mkdir -p "$OTHER"; OIDIR="$SUP_INSTANCES/$(slug_for "$OTHER")"; mkdir -p "$OIDIR"
printf '%s\n' "$(canon_path "$OTHER")" > "$OIDIR/project"
busy_chat_enqueue "$OIDIR" "не тобі" O-1 >/dev/null
out="$(hook "$PROJECT" Read ',"agent_id":"sub-1","agent_type":"Explore"')"; rc=$?
check "a subagent's tool call: nothing, left for the worker" '[ "$rc" = 0 ] && [ -z "$out" ] && [ "$(inbox)" = 1 ]'
out="$(hook "$PROJECT")"; rc=$?
ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)"
check "exit 0, PostToolUse context"          '[ "$rc" = 0 ] && [ "$(printf "%s" "$out" | jq -r .hookSpecificOutput.hookEventName)" = PostToolUse ]'
check "his words in it"                      'printf "%s" "$ctx" | grep -q "«Кнопку зроби зеленою»"'
check "how to answer without stopping"       'printf "%s" "$ctx" | grep -q "не закінчуй її" && printf "%s" "$ctx" | grep -qF "$IDIR/say"'
check "marked read, with the time and by whom" '[ "$(inbox)" = 0 ] && jq -e "(.seen_at | length) > 0 and .seen_by == \"tool-call\"" "$BUSY"/seen/*.json >/dev/null'
check "kept with the follow-ups the review reads, under the thread" 'jq -s -e "any(.[]; .message_id == \"M-1\" and .thread_id == \"t-busy\" and .text == \"Кнопку зроби зеленою\")" "$FU" >/dev/null'
check "another project's message left alone" '[ "$(ls "$(busy_chat_dir "$OIDIR")/inbox" | grep -c json)" = 1 ]'
out="$(hook "$PROJECT" Bash)"; rc=$?
check "a second call: nothing, exit 0"       '[ "$rc" = 0 ] && [ -z "$out" ]'

echo "===== nothing waits anywhere: silent and quick ====="
rm -rf "$SUPERVISOR_STATE_DIR/busy"
# The hook runs after every tool, so it must be cheap. Measured as the fastest of three calls: the
# hook's own cost, not the moment of a machine that also runs the rest of the suite and a live Codex
# (one call took over 0.5 s in the final run of 22 Dec and passed three times alone).
best=""
for _ in 1 2 3; do
  t0=$(python3 -c 'import time; print(time.time())')
  out="$(hook "$PROJECT")"; rc=$?
  t1=$(python3 -c 'import time; print(time.time())')
  [ "$rc" = 0 ] && [ -z "$out" ] || break
  best="$(python3 -c "print(min(x for x in [$t1 - $t0, ${best:-99}]))")"
done
check "exit 0, no output"                    '[ "$rc" = 0 ] && [ -z "$out" ]'
check "under half a second (fastest of three)" 'python3 -c "import sys; sys.exit(0 if ${best:-99} < 0.5 else 1)"'

echo "===== say: an answer with a picture, without stopping ====="
# A real 2×2 picture, made here; the same picture cut short; damaged inside with its header and
# its end whole — a pixel byte changed under a stale CRC, the same with every CRC made right again
# (zlib's own checksum then fails), and a row filter no decoder knows under correct checksums; and a
# JPEG, whose pixels no reader can check.
python3 - "$TMP" <<'PY'
import struct, sys, zlib
d = sys.argv[1]
def chunk(k, data): return struct.pack(">I", len(data)) + k + data + struct.pack(">I", zlib.crc32(k + data) & 0xFFFFFFFF)
def png(raw, idat=None):
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", idat if idat is not None else zlib.compress(raw)) + chunk(b"IEND", b""))
raw = b"".join(b"\x00" + b"\xff\x00\x00" * 2 for _ in range(2))
good = png(raw)
open(d + "/shot.png", "wb").write(good)
z = bytearray(zlib.compress(raw)); z[len(z) // 2] ^= 0x55
stale = bytearray(good); at = good.index(b"IDAT") + 4 + len(z) // 2; stale[at] ^= 0x55
open(d + "/stale-crc.png", "wb").write(bytes(stale))
open(d + "/bad-data.png", "wb").write(png(raw, bytes(z)))
open(d + "/bad-filter.png", "wb").write(png(b"\x07" + raw[1:]))
open(d + "/photo.jpg", "wb").write(b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9")
PY
head -c 40 "$TMP/shot.png" > "$TMP/cut.png"
echo "not an image" > "$TMP/notes.txt"
out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "Зробив, глянь" --image "$TMP/shot.png" 2>&1)"; rc=$?
line="$(tail -1 "$BUSY/outbox.jsonl" 2>/dev/null)"
check "said, exit 0, work goes on"           '[ "$rc" = 0 ] && printf "%s" "$out" | grep -q "працюй далі"'
check "the answer and its run in the outbox" 'printf "%s" "$line" | jq -e ".text == \"Зробив, глянь\" and .run_id == \"$RID\" and (.id | length) > 0" >/dev/null'
check "the picture copied beside it"         'img="$(printf "%s" "$line" | jq -r ".images[0]")"; [ -f "$img" ] && cmp -s "$img" "$TMP/shot.png" && case "$img" in "$BUSY/files/"*.png) true ;; *) false ;; esac'
out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "ось" --image "$TMP/notes.txt" 2>&1)"; rc=$?
check "a non-picture refused with the reason" '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "це не цілий PNG"'
out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "ось" --image "$TMP/cut.png" 2>&1)"; rc=$?
check "a cut-off PNG refused"                 '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "це не цілий PNG"'
for f in stale-crc bad-data bad-filter; do
  out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "ось" --image "$TMP/$f.png" 2>&1)"; rc=$?
  check "a PNG damaged inside, header and end whole ($f) refused" '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "це не цілий PNG"'
done
out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "ось" --image "$TMP/photo.jpg" 2>&1)"; rc=$?
check "a JPEG refused, told to save it as PNG" '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "лише PNG" && printf "%s" "$out" | grep -q "sips -s format png"'
out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "ось" --image "$TMP/nope.png" 2>&1)"; rc=$?
check "a missing file refused"               '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "нема такого файлу"'
out="$(cd "$PROJECT" && ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" "   " 2>&1)"; rc=$?
check "an empty answer refused"              '[ "$rc" != 0 ] && printf "%s" "$out" | grep -q "нема що сказати"'
out="$(cd "$PROJECT" && printf 'з stdin\nдругий рядок' | ORCHESTRATOR_RUN_ID="$RID" "$IDIR/say" - 2>&1)"; rc=$?
check "text from stdin"                      '[ "$rc" = 0 ] && tail -1 "$BUSY/outbox.jsonl" | jq -e "(.text | split(\"\\n\")) == [\"з stdin\", \"другий рядок\"] and .images == []" >/dev/null'
check "nothing written by the refusals: only the said lines in the outbox"    '[ "$(wc -l < "$BUSY/outbox.jsonl" | tr -d " ")" = 2 ]'

echo "===== no tool call came: the stop hands it over before any review ====="
FAKE="$TMP/fake"; mkdir -p "$FAKE"; CALLED="$TMP/codex-called"
printf '#!/bin/bash\necho called > "%s"\necho "VERDICT: PASS"\n' "$CALLED" > "$FAKE/codex"; chmod +x "$FAKE/codex"
TR="$TMP/transcript.jsonl"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово"}]}}' > "$TR"
echo work >> "$PROJECT/a.txt"; git -C "$PROJECT" commit -qam work
jq -nc --arg r "$RID" '{result:"succeeded_changes", summary:"готово", run_id:$r, ts:"2026-12-21 01:10"}' > "$IDIR/outcome.json"
busy_chat_enqueue "$IDIR" "А ще додай підпис" M-3 >/dev/null
out="$(printf '{"session_id":"s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$PROJECT" \
        | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$ROOT/hooks/review-gate.sh" 2>/dev/null)"
reason="$(printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null)"
check "the stop is blocked with his words"   '[ "$(printf "%s" "$out" | jq -r .decision)" = block ] && printf "%s" "$reason" | grep -q "«А ще додай підпис»"'
check "no review this stop"                  '[ ! -e "$CALLED" ]'
check "the declared outcome stands"          '[ -s "$IDIR/outcome.json" ]'
check "read by the stop"                     '[ "$(inbox)" = 0 ] && jq -s -e "any(.[]; .id == \"M-3\" and .seen_by == \"stop\")" "$BUSY"/seen/*.json >/dev/null'
check "nothing typed into the pane"          '[ ! -e "$TMP/typed" ]'
check "kept with the follow-ups too"         'jq -s -e "any(.[]; .message_id == \"M-3\" and .thread_id == \"t-busy\")" "$FU" >/dev/null'

echo "===== the turn ended with it unread: queued for the ordinary delivery ====="
busy_chat_enqueue "$IDIR" "Ти тут?" M-4 >/dev/null
check "not while a turn runs"                '! busy_chat_park_unread "$IDIR" "$SESSION" && [ "$(inbox)" = 1 ]'
status idle
check "parked once the worker is idle"       'busy_chat_park_unread "$IDIR" "$SESSION" && [ "$(inbox)" = 0 ]'
check "in the retry queue, worded as Busy Chat, with its id" 'jq -e "select(.id == \"M-4\") | .message | contains(\"«Ти тут?»\") and contains(\"Busy Chat\")" "$(undelivered_file "$IDIR")" >/dev/null'
check "nothing left to park"                 '! busy_chat_park_unread "$IDIR" "$SESSION"'

echo "===== a message to an earlier run of this project is not the new run's ====="
: > "$(undelivered_file "$IDIR")"
printf '%s' "Стара вказівка" | python3 "$BIN_DIR/lib/busy-chat.py" enqueue "$BUSY" M-OLD RUN-EARLIER >/dev/null
status busy
out="$(hook "$PROJECT")"
check "the new run's tool call: nothing"     '[ -z "$out" ] && [ "$(inbox)" = 1 ]'
status idle
busy_chat_park_unread "$IDIR" "$SESSION"
check "not queued for the new run"           '[ ! -s "$(undelivered_file "$IDIR")" ] && [ "$(inbox)" = 0 ]'
check "kept where a message whose run is gone goes, with the reason" 'jq -s -e "any(.[]; .id == \"M-OLD\" and .run_id == \"RUN-EARLIER\" and .message == \"Стара вказівка\" and .reason == \"run gone before delivery\")" "$(undelivered_stuck_file "$IDIR")" >/dev/null'

echo "===== idle worker, --busy: the usual way, not the inbox ====="
: > "$(undelivered_file "$IDIR")"
out="$(SUPERVISOR_TURN_PROBE_GAP=0 perl -e 'alarm 120; exec @ARGV' bash "$BIN_DIR/worker-send.sh" --mode conversation --busy --message-id M-5 "$PROJECT" - - "$RID" "привіт" 2>&1)"; rc=$?
# The usual way here: worker-send types into the idle pane; this pane (a sleep) takes no turn, so the
# message lands in the ordinary retry queue with its id — the channel a non-Busy message takes.
check "the usual way: typed, not confirmed, kept in the ordinary queue (exit 2)" '[ "$rc" = 2 ] && printf "%s" "$out" | grep -q "TIER=queued" && jq -s -e "any(.[]; .id == \"M-5\" and .message == \"привіт\" and .run_id == \"$RID\")" "$(undelivered_file "$IDIR")" >/dev/null'
check "not put in the inbox"                 '[ "$(inbox)" = 0 ]'

echo "===== install.sh: the hook runs after every tool ====="
WS="$TMP/ws-state"; mkdir -p "$WS"
SUPERVISOR_STATE_DIR="$WS" bash "$ROOT/install.sh" --worker-settings-only >/dev/null 2>&1
check "PostToolUse for every tool"           'jq -e "[.hooks.PostToolUse[] | select(.matcher == \"\") | .hooks[].command | select(contains(\"/hooks/busy-inbox.sh\"))] | length == 1" "$WS/worker-settings.json" >/dev/null'
check "the Bash entry still there"           'jq -e "[.hooks.PostToolUse[] | select(.matcher == \"Bash\")] | length == 1" "$WS/worker-settings.json" >/dev/null'

echo
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
