#!/bin/bash
# Busy Chat: the director's message reaches the worker after its next tool call, not when its work ends.
#
# PostToolUse, every tool. While a turn runs, a message he writes in Busy Chat waits in the project's
# inbox (worker-send.sh --busy → lib/busy-chat.py). This hook takes it — once: a message is moved
# into seen/ by a rename, so a second call or the gate's stop never hands it over again — and gives
# it to the worker as context beside the tool's result, with how to answer him without stopping
# (`$IDIR/say`). With nothing waiting anywhere it says nothing and costs one directory listing:
# it runs after every tool call of every worker.
set -u
STATE="${SUPERVISOR_STATE_DIR:-$HOME/.claude/supervisor}"
# Cheapest possible no-op first: no message waits for any project on this machine.
compgen -G "$STATE/busy/*/inbox/*.json" >/dev/null 2>&1 || exit 0

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$(cd "$HOOK_DIR/../bin" && pwd)"
. "$BIN_DIR/supervisor-lib.sh"

input=$(cat)
[ "$(printf '%s' "$input" | jq -r '.hook_event_name // ""')" = PostToolUse ] || exit 0
# A subagent's tool call fires this hook too, with its agent_id: what he wrote is for the worker
# doing the task, not for a helper whose answer the worker may only skim. It waits for the worker.
[ -z "$(printf '%s' "$input" | jq -r '.agent_id // empty')" ] || exit 0
cwd="$(printf '%s' "$input" | jq -r '.cwd // "."')"
scope="$(hook_scope "$cwd" busy-inbox once)"
[ "${scope%%:*}" = instance ] || exit 0
IDIR="$(instance_dir "${scope#instance:}")"
[ -d "$IDIR" ] || exit 0
busy_chat_waiting "$IDIR" || exit 0

msgs="$(busy_chat_take "$IDIR" tool-call)"
said="$(busy_chat_context "$msgs" "$IDIR")"
[ -n "$said" ] || exit 0
busy_chat_record "$IDIR" "$msgs"
echo "$(date '+%F %T') [busy-inbox] handed $(printf '%s' "$msgs" | jq 'length') Busy Chat message(s) to the worker mid-turn" \
  >> "$SUP_STATE/supervisor.log" 2>/dev/null
jq -n --arg r "$said" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $r}}'
exit 0
