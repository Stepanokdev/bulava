#!/bin/bash
# Stop answers well inside the app's 20-second ceiling even when choosing a Codex install is slow.
#
# Loading supervisor-lib.sh picks the newest of several `codex` installs by asking each for its
# version, up to 10 s apiece, and asks again after every Codex update. Stop never calls Codex, yet it
# paid for that choice: with two slow installs it took 25 s, the app killed it at 20 s before it had
# printed anything, and the chat said "Could not stop the current answer." (1.18.1, 9 Nov).
set -u
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"

fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home"; mkdir -p "$HOME/.claude/sessions"
export SUPERVISOR_STATE_DIR="$TMP/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
unset SUPERVISOR_CODEX_BIN SUPERVISOR_CODEX_PREFER_NEWEST

# Two npm-shaped installs (the library recognises one by its @openai/codex path), each taking 12 s
# to say its version, as a freshly updated CLI can.
for i in 1 2; do
  d="$TMP/npm$i/lib/node_modules/@openai/codex/bin"; mkdir -p "$d" "$TMP/path$i"
  printf '#!/bin/bash\nsleep 12\necho "codex-cli 0.%s.0"\n' "$i" > "$d/codex"; chmod +x "$d/codex"
  ln -s "$d/codex" "$TMP/path$i/codex"
done
export PATH="$TMP/path1:$TMP/path2:$PATH"

timed() {   # $1 = label, rest = command → prints "<seconds> <exit> <output>"
  local start out rc
  start=$(date +%s)
  out="$("${@:2}" 2>&1)"; rc=$?
  printf '%s %s %s' "$(( $(date +%s) - start ))" "$rc" "$out"
}

echo "===== Stop does not wait for Codex installs to answer ====="
read -r secs rc out <<<"$(timed stop bash "$BIN_DIR/worker-interrupt.sh" "$TMP/project" RUN-1)"
[ "$secs" -lt 10 ] && ok "Stop answered in ${secs}s" || bad "Stop took ${secs}s — the app gives up at 20"
[ -n "$out" ] && ok "and said why (rc=$rc: $out)" || bad "Stop ended with no words (rc=$rc)"

echo "===== nor does taking a message back, which Stop calls ====="
# A state folder of its own: the installs seen are remembered there, and a probe made by the case
# above must not make this one look fast.
export SUPERVISOR_STATE_DIR="$TMP/state-withdraw"; mkdir -p "$SUPERVISOR_STATE_DIR"
read -r secs rc out <<<"$(timed withdraw bash "$BIN_DIR/worker-withdraw.sh" "$TMP/project" 123E4567-E89B-12D3-A456-426614174099)"
[ "$secs" -lt 10 ] && ok "withdraw answered in ${secs}s" || bad "withdraw took ${secs}s"

echo "===== the choice itself still happens for what does call Codex ====="
read -r secs rc out <<<"$(timed lib bash -c '. "$1/supervisor-lib.sh"; command -v codex' _ "$BIN_DIR")"
case "$out" in
  *codex-bin/codex) ok "a script that loads the library unasked still picks the newest install" ;;
  *) bad "the newest-install choice no longer happens elsewhere (got: $out)" ;;
esac

echo
[ "$fails" = 0 ] && echo "✅ stop skips the codex probe: all passed" || echo "❌ $fails problem(s)"
exit "$fails"
