#!/bin/bash
# A stand-in for the engine: the same files and exit codes, no agent behind them.
cmd="$1"; dir="$2"; S="$SUPERVISOR_STATE_DIR"
slug="$(basename "$dir" | tr -c 'A-Za-z0-9\n' '-')-$(printf '%s' "$dir" | shasum | cut -c1-12)"; I="$S/instances/$slug"
echo "$*" >> "$S/calls.log"
case "$cmd" in start|resume) echo "[$SUPERVISOR_CLAUDE_MODEL] [$SUPERVISOR_CLAUDE_EFFORT] [$SUPERVISOR_CODEX_MODEL] [$SUPERVISOR_CODEX_EFFORT]" > "$S/run-$(basename "$dir")" ;; esac
open() {
  mkdir -p "$I/delivered" "$I/pending" "$S/sessions"
  echo "night-$slug" > "$I/session"; echo main > "$I/branch"; : > "$I/started-at"
  uuidgen > "$I/run-id"; echo "$1" > "$I/claude-session-id"; git -C "$dir" rev-parse HEAD > "$I/base-sha"
  : > "$S/sessions/night-$slug"; echo passed > "$I/done"; echo "$dir" > "$I/project"
}
case "$cmd" in start|resume) while [ -e "$S/opening-holds" ]; do sleep 0.05; done ;; esac
case "$cmd" in
  start)
    if [ -e "$S/dirty" ] && [ -z "$SUPERVISOR_DIRTY" ]; then exit 77; fi
    [ -e "$S/refuse" ] && { echo "❌ refused"; exit 1; }
    open "$(uuidgen | tr A-Z a-z)" ;;
  resume) open "$3" ;;
  stop)
    # What a session writes while it closes: the first line names the file, the rest goes into it.
    [ -e "$S/last-words" ] && { tail -n +2 "$S/last-words" >> "$(head -1 "$S/last-words")"; rm "$S/last-words"; }
    rm -rf "$I" ;;
  dirty-state) echo '{"dirty":true,"digest":"d1","keep_possible":true,"total":1,"files":["a.txt"]}' ;;
  trust) ;;
  *) exit 2 ;;
esac
