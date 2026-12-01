#!/bin/bash
# Stop pressed just as the turn ends and its session closes: nothing is left to stop, so that is
# not a failure. Reported from 1.18.1 on 9 Nov as "не вдалося передати Stop" — the session was
# there when worker-interrupt.sh looked, and gone by the time its Escape was sent.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-tmux.sh"
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"

fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }

TMP="$(mktemp -d)"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
tmux_isolate "$TMP/tmux"
export HOME="$TMP/home"; mkdir -p "$HOME/.claude/sessions"
export SUPERVISOR_STATE_DIR="$TMP/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
. "$BIN_DIR/supervisor-lib.sh"

PROJECT="$TMP/project"; mkdir -p "$PROJECT"
SLUG="$(slug_for "$PROJECT")"; IDIR="$SUP_INSTANCES/$SLUG"; mkdir -p "$IDIR"
SESSION="$(session_name "$SLUG")"; RID="RUN-STOP-GONE"
printf '%s\n' "$PROJECT" > "$IDIR/project"
printf '%s\n' "$SESSION" > "$IDIR/session"
printf '%s\n' "$RID" > "$IDIR/run-id"

REAL_TMUX="$(command -v tmux)"
# A tmux whose `send-keys` arrives after the session has closed: it closes the session and then
# fails, exactly as the real one does when its target has just gone. `REFUSE=1` instead keeps the
# session and refuses the key — the case that is still a real failure.
SHIM="$TMP/shim"; mkdir -p "$SHIM"
cat > "$SHIM/tmux" <<SH
#!/bin/bash
if [ "\${1:-}" = send-keys ]; then
  [ "\${REFUSE:-0}" = 1 ] || "$REAL_TMUX" kill-session -t "$SESSION" 2>/dev/null
  exit 1
fi
exec "$REAL_TMUX" "\$@"
SH
chmod +x "$SHIM/tmux"

start_busy_session() {
  "$REAL_TMUX" new-session -d -s "$SESSION" "sleep 60" 2>/dev/null
  cat > "$HOME/.claude/sessions/$$.json" <<JSON
{"pid":$$,"sessionId":"test","tmux":"$SESSION:@1.%1","status":"busy"}
JSON
}

echo "===== the session closes between the check and the Escape ====="
start_busy_session
out="$(PATH="$SHIM:$PATH" bash "$BIN_DIR/worker-interrupt.sh" "$PROJECT" "$RID" 2>&1)"; rc=$?
[ "$rc" = 2 ] \
  && ok "Stop says there is nothing left to stop (exit 2, which the app does not call an error)" \
  || bad "a session that closed under Stop was reported as a failure (rc=$rc: $out)"
printf '%s' "$out" | grep -q 'не вдалося передати Stop' \
  && bad "the chat would still show 'не вдалося передати Stop'" \
  || ok "no 'could not deliver Stop' for a turn that already ended"

echo "===== the session is still there and refuses the key ====="
start_busy_session
out="$(REFUSE=1 PATH="$SHIM:$PATH" bash "$BIN_DIR/worker-interrupt.sh" "$PROJECT" "$RID" 2>&1)"; rc=$?
[ "$rc" = 1 ] && printf '%s' "$out" | grep -q 'не вдалося передати Stop' \
  && ok "a live session that did not take Stop is still a failure" \
  || bad "a real delivery failure was hidden (rc=$rc: $out)"
"$REAL_TMUX" kill-session -t "$SESSION" 2>/dev/null || true

echo
[ "$fails" = 0 ] && echo "✅ stop with the session gone: all passed" || echo "❌ $fails problem(s)"
exit "$fails"
