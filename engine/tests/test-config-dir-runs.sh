#!/bin/bash
# A run belongs to the Claude account it was started for.
#
# CLAUDE_CONFIG_DIR picks the account. The launch line did not carry it, and a tmux session inherits
# the tmux SERVER's environment: with a server started from another shell, a run for the work account
# quietly ran on the personal one. The engine then looked for the run's session, transcript, skills
# and MCP answers in ~/.claude, where that run had never written anything.
set -u
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-tmux.sh"
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"
command -v tmux >/dev/null 2>&1 || { echo "SKIP: tmux not installed"; exit 0; }
unset CLAUDE_CONFIG_DIR SUPERVISOR_CLAUDE_CMD SUPERVISOR_TRANSCRIPT_ROOT

TMP="$(cd "$(mktemp -d)" && pwd -P)"
tmux_isolate "$TMP/tmux"
export HOME="$TMP/home" SUPERVISOR_STATE_DIR="$TMP/state"
WORK="$TMP/claude work"
mkdir -p "$HOME/.claude/sessions" "$HOME/.claude/projects/p" "$WORK/sessions" "$WORK/projects/p" "$SUPERVISOR_STATE_DIR"
. "$BIN_DIR/supervisor-lib.sh"

fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }
check() { if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }
cleanup() { tmux_cleanup; rm -rf "$TMP"; }
trap cleanup EXIT INT TERM

seen_by_worker() {   # what a worker launched the way night-shift.sh launches it finds in its environment
  rm -f "$TMP/seen"
  tmux new-session -d -s "probe$1" "$(subscription_env_prefix) $(run_env_stamp) bash -c 'printf %s \"\${CLAUDE_CONFIG_DIR-unset}\" > \"$TMP/seen.tmp\"; mv \"$TMP/seen.tmp\" \"$TMP/seen\"'"
  for _ in $(seq 1 50); do [ -f "$TMP/seen" ] && break; sleep 0.1; done
  cat "$TMP/seen" 2>/dev/null
}

echo "===== the worker gets the folder of the shell that started it ====="
tmux new-session -d -s keep 'sleep 60'          # the server, started without the variable
check "a server that never had the variable"  '[ "$(CLAUDE_CONFIG_DIR="$WORK" seen_by_worker 1)" = "$WORK" ]'
tmux set-environment -g CLAUDE_CONFIG_DIR /somebody/else
check "a server that carries another one"     '[ "$(CLAUDE_CONFIG_DIR="$WORK" seen_by_worker 2)" = "$WORK" ]'
check "and none at all when there was none"   '[ "$(seen_by_worker 3)" = unset ]'

echo "===== whoever works on the run later uses that folder too ====="
IDIR="$SUPERVISOR_STATE_DIR/instances/demo"; mkdir -p "$IDIR"
( export CLAUDE_CONFIG_DIR="$WORK"; claude_config_dir_record "$IDIR"; run_env_save "$IDIR" )
check "a process without the variable gets it"         '[ "$(run_env_load "$IDIR"; printf %s "${CLAUDE_CONFIG_DIR-unset}")" = "$WORK" ]'
( run_env_save "$IDIR" )
check "a message sent from elsewhere does not move it" '[ "$(run_env_load "$IDIR"; printf %s "${CLAUDE_CONFIG_DIR-unset}")" = "$WORK" ]'
printf '%s\n' "$TMP/forged" > "$IDIR/claude-config-dir"
check "a folder no start ever used is not believed"    '[ "$(run_env_load "$IDIR"; printf %s "${CLAUDE_CONFIG_DIR-unset}")" = unset ]'
DEF="$SUPERVISOR_STATE_DIR/instances/plain"; mkdir -p "$DEF"
claude_config_dir_record "$DEF"; run_env_save "$DEF"
check "a run of the default account drops another one" '[ "$(export CLAUDE_CONFIG_DIR="$WORK"; run_env_load "$DEF"; printf %s "${CLAUDE_CONFIG_DIR-unset}")" = unset ]'

echo "===== the run's session and conversation are found from any shell ====="
SID="11111111-2222-3333-4444-555555555555"
printf '{"pid":%s,"tmux":"ns-demo:0","status":"busy","sessionId":"%s"}\n' "$$" "$SID" > "$WORK/sessions/$$.json"
printf '{}\n' > "$WORK/projects/p/$SID.jsonl"
check "its status"      '[ "$(worker_status ns-demo)" = busy ]'
check "its transcript"  '[ "$(worker_transcript ns-demo)" = "$WORK/projects/p/$SID.jsonl" ]'
check "and that it can be resumed" 'claude_transcript_kept "$SID"'
check "a resume without the variable goes to the conversation's folder" \
  '[ "$(claude_config_dir_follow "$SID"; printf %s "${CLAUDE_CONFIG_DIR-unset}")" = "$WORK" ]'
DSID="99999999-2222-3333-4444-555555555555"; printf '{}\n' > "$HOME/.claude/projects/p/$DSID.jsonl"
check "and one of the default account leaves the work folder" \
  '[ "$(export CLAUDE_CONFIG_DIR="$WORK"; claude_config_dir_follow "$DSID"; printf %s "${CLAUDE_CONFIG_DIR-unset}")" = unset ]'

echo "===== skills and MCP answers are read from the same folder ====="
. "$BIN_DIR/skill-resolver-lib.sh"
mkdir -p "$WORK/skills/mine" "$HOME/.claude/skills/other" "$TMP/proj"
echo x > "$WORK/skills/mine/SKILL.md"; echo x > "$HOME/.claude/skills/other/SKILL.md"
check "a skill installed there counts"        '( export CLAUDE_CONFIG_DIR="$WORK"; skill_installed "$TMP/proj" mine )'
check "one of the other account does not"     '! ( export CLAUDE_CONFIG_DIR="$WORK"; skill_installed "$TMP/proj" other )'
printf '{"projects":{"%s":{"enabledMcpjsonServers":["db"]}}}\n' "$TMP/proj" > "$WORK/.claude.json"
check "an MCP server approved there is approved" '[ "$(CLAUDE_CONFIG_DIR="$WORK" project_mcp_decided "$TMP/proj")" = db ]'
check "and is not for the other account"      '[ -z "$(project_mcp_decided "$TMP/proj")" ]'

echo "===== the limits are those of the account that works ====="
# Claude Code keeps the sign-in of such a folder under a Keychain name of its own.
mkdir -p "$TMP/bin"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/asked"\nexit 44\n' "$TMP" > "$TMP/bin/security"; chmod +x "$TMP/bin/security"
want="Claude Code-credentials-$(printf %s "$WORK" | shasum -a 256 | cut -c1-8)"
( unset CLAUDE_CODE_OAUTH_TOKEN; PATH="$TMP/bin:$PATH" CLAUDE_CONFIG_DIR="$WORK" bash "$BIN_DIR/claude-usage.sh" )
check "its own Keychain entry is asked for"   'grep -qF -- "-s $want -w" "$TMP/asked"'
: > "$TMP/asked"; ( unset CLAUDE_CODE_OAUTH_TOKEN; PATH="$TMP/bin:$PATH" bash "$BIN_DIR/claude-usage.sh" )
check "and the usual one without the variable" 'grep -qF -- "-s Claude Code-credentials -w" "$TMP/asked"'

echo
[ "$fails" = 0 ] && echo "✅ config dir: a run stays with the account it was started for" || echo "❌ config dir: $fails problem(s)"
exit "$fails"
