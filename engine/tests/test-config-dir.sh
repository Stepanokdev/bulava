#!/bin/bash
# Claude Code reads its settings and slash commands from $CLAUDE_CONFIG_DIR when that is set.
#
# The installer wrote to ~/.claude whatever the variable said: somebody who keeps a second Claude
# account in a folder of its own got the status line and /night in the other account, and nothing in
# the one they were installing for.
set -u
ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset CLAUDE_CONFIG_DIR SUPERVISOR_STATE_DIR   # the real ones must not be written to

fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

TMP="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$TMP"' EXIT
cp -R "$ENGINE" "$TMP/engine"
FAKE="$TMP/home"
HOME_DIR="$FAKE/.claude"; WORK="$FAKE/claude work"   # a space, because a path can have one
mkdir -p "$HOME_DIR" "$WORK"

run_install()   { HOME="$FAKE" bash "$TMP/engine/install.sh" > "$TMP/install.log" 2>&1; }
run_uninstall() { HOME="$FAKE" bash "$TMP/engine/bin/night-shift.sh" uninstall --force > "$TMP/uninstall.log" 2>&1; }

printf '{"theme":"dark","hooks":{}}\n' > "$HOME_DIR/settings.json"
printf '{"theme":"light"}\n' > "$WORK/settings.json"
cp "$HOME_DIR/settings.json" "$TMP/home.before"

echo "===== the install goes where CLAUDE_CONFIG_DIR points ====="
CLAUDE_CONFIG_DIR="$WORK" run_install || bad "install.sh failed: $(tail -2 "$TMP/install.log" | tr '\n' ' ')"
check "the status line is set there" 'jq -e ".statusLine.command | contains(\"statusline.sh\")" "$WORK/settings.json" >/dev/null'
check "what was in those settings is kept" '[ "$(jq -r .theme "$WORK/settings.json")" = light ]'
check "and they were backed up beside themselves" 'ls "$WORK"/settings.json.backup-* >/dev/null 2>&1'
check "the slash commands are there" '[ -f "$WORK/commands/night.md" ] && [ -f "$WORK/commands/queue.md" ] && [ -f "$WORK/commands/deep-audit.md" ]'

echo "===== and nowhere else ====="
check "~/.claude/settings.json is byte for byte what it was" 'cmp -s "$TMP/home.before" "$HOME_DIR/settings.json"'
check "no backup and no slash commands in ~/.claude" '! ls "$HOME_DIR"/settings.json.backup-* >/dev/null 2>&1 && [ ! -e "$HOME_DIR/commands" ]'
check "the engine's own state stays where the engine and the app look for it" '[ -s "$HOME_DIR/supervisor/worker-settings.json" ]'

echo "===== uninstall finds it from a shell that does not have the variable ====="
# The variable is often set per folder (direnv), so the shell that removes the engine need not be
# the one that installed it.
run_uninstall || bad "uninstall failed: $(tail -2 "$TMP/uninstall.log" | tr '\n' ' ')"
check "the status line is gone" '[ "$(jq -r ".statusLine // \"none\"" "$WORK/settings.json")" = none ]'
check "the other settings are not" '[ "$(jq -r .theme "$WORK/settings.json")" = light ]'
check "the slash commands are gone" '[ ! -e "$WORK/commands/night.md" ]'
check "~/.claude/settings.json, which never named the engine, is not rewritten" 'cmp -s "$TMP/home.before" "$HOME_DIR/settings.json"'

echo "===== an older install in ~/.claude is still taken out ====="
run_install || bad "install.sh failed: $(tail -2 "$TMP/install.log" | tr '\n' ' ')"
check "without the variable it installs into ~/.claude" 'jq -e .statusLine "$HOME_DIR/settings.json" >/dev/null && [ -f "$HOME_DIR/commands/night.md" ]'
CLAUDE_CONFIG_DIR="$WORK" run_uninstall || bad "uninstall failed: $(tail -2 "$TMP/uninstall.log" | tr '\n' ' ')"
check "uninstalling with the variable set cleans ~/.claude too" '[ "$(jq -r ".statusLine // \"none\"" "$HOME_DIR/settings.json")" = none ] && [ ! -e "$HOME_DIR/commands/night.md" ]'

echo
[ "$fails" = 0 ] && echo "✅ config dir: installed where Claude Code reads, and taken back out" || echo "❌ config dir: $fails problem(s)"
exit "$fails"
