#!/bin/bash
# Before a heavy command, what it has cost here (bin/lib/command-time.py has the why).
#
# PreToolUse on Bash. A command of a heavy kind — an image build, xcodebuild, gradle, a whole test
# suite, a migration — whose kind has taken ten minutes or more in this project is stopped once per
# session and kind (again after an hour), with its history and the question whether a narrower step
# would do; the same command run again goes through. Context added alongside an allowed call reaches the model only with
# the command's result, after the hours are spent — a stop is the one way to be read before.
# Never stops a command whose kind is cheap here, nor one with no history; SUPERVISOR_COMMAND_TIME_HINT=0
# turns it off. Nothing is written to the project.
set -u
HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="$(cd "$HOOK_DIR/../bin" && pwd)"
[ "${SUPERVISOR_COMMAND_TIME_HINT:-1}" = 1 ] || exit 0
. "$BIN_DIR/supervisor-lib.sh"
LIB="$BIN_DIR/lib/command-time.py"

input=$(cat)
[ "$(printf '%s' "$input" | jq -r '.hook_event_name // ""')" = PreToolUse ] || exit 0
[ "$(printf '%s' "$input" | jq -r '.tool_name // ""')" = Bash ] || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // ""')"
cwd="$(printf '%s' "$input" | jq -r '.cwd // "."')"
tr="$(printf '%s' "$input" | jq -r '.transcript_path // ""')"
sid="$(printf '%s' "$input" | jq -r '.session_id // ""')"
[ -n "$(python3 "$LIB" classify "$cmd" 2>/dev/null)" ] || exit 0

scope="$(hook_scope "$cwd" command-time once)"
[ "${scope%%:*}" = "instance" ] || exit 0
IDIR="$(instance_dir "${scope#instance:}")"
[ -d "$IDIR" ] || exit 0
HIST="$IDIR/command-times.jsonl"

# The project's earlier sessions, once, before the first decision (a large project's month of
# transcripts takes a second or two): a first heavy command in a fresh session is judged by them too.
# Marked done only when it finished; cut off by its time limit, it is tried again next time.
if [ ! -e "$IDIR/command-times.backfilled" ] && [ -n "$tr" ]; then
  perl -e 'alarm 20; exec @ARGV' python3 "$LIB" backfill "$(dirname "$tr")" "$HIST" 30 300 >/dev/null 2>&1 \
    && : > "$IDIR/command-times.backfilled"
fi
[ -s "$tr" ] && perl -e 'alarm 15; exec @ARGV' python3 "$LIB" scan "$tr" "$HIST" >/dev/null 2>&1

# Once per session and kind of command, and again only after an hour: a second image build an
# hour later is the moment that cost the most (seven builds of one image in a day, 8 Dec).
kind="$(python3 "$LIB" classify "$cmd" 2>/dev/null)"
key="$(printf '%s\n%s' "$sid" "$kind" | shasum | cut -c1-20)"
mark="$IDIR/command-times-asked/$key"
if [ -e "$mark" ]; then
  age=$(( $(date +%s) - $(python3 -c 'import os, sys; print(int(os.path.getmtime(sys.argv[1])))' "$mark" 2>/dev/null || echo 0) ))
  [ "$age" -ge "${SUPERVISOR_COMMAND_TIME_REASK:-3600}" ] || exit 0
fi
said="$(python3 "$LIB" hint "$HIST" "$cmd" 2>/dev/null)"
[ -n "$said" ] || exit 0
mkdir -p "$IDIR/command-times-asked" 2>/dev/null && : > "$mark"
jq -n --arg r "$said" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
exit 0
