#!/bin/bash
# --mode conversation --message-id <id> --pipeline <p> <dir> <sid> <branch> <run> <text>
S="$SUPERVISOR_STATE_DIR"; id="$4"; dir="$7"; text="${11}"
slug="$(basename "$dir" | tr -c 'A-Za-z0-9\n' '-')-$(printf '%s' "$dir" | shasum | cut -c1-12)"
printf '%s' "$text" > "$S/sent-$id"; echo "$id $8" >> "$S/sends.log"; echo "$6 $SUPERVISOR_COLLABORATION_MODE" > "$S/mode-$id"
while [ -e "$S/typing-holds" ]; do sleep 0.05; done
[ -e "$S/uncertain" ] && exit 1
# As the engine's pump: what was once taken back is dropped without a word.
[ -e "$S/preparing" ] && [ -e "$S/instances/$slug/withdrawn/$id" ] && { echo TIER=preparing; exit 5; }
[ -e "$S/preparing" ] && { echo "{\"message_id\":\"$id\"}" > "$S/instances/$slug/pending/$id.json"; echo TIER=preparing; exit 5; }
rm -f "$S/instances/$slug/director-stopped"
: > "$S/instances/$slug/delivered/$id"
echo TIER=live
