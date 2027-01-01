#!/bin/bash
# <dir> <run id>. Leaves its marker whatever goes on, as the engine does; 2 means that nothing was running.
S="$SUPERVISOR_STATE_DIR"; echo "$1" >> "$S/interrupts.log"
I="$S/instances/$(basename "$1" | tr -c 'A-Za-z0-9\n' '-')-$(printf '%s' "$1" | shasum | cut -c1-12)"
: > "$I/director-stopped"
# A message still being prepared is taken back, and the engine notes that.
for f in "$I"/pending/*-*.json; do
  [ -e "$f" ] || break
  id="$(basename "$f" .json)"; rm "$f"; mkdir -p "$I/withdrawn"; echo withdrawn > "$I/withdrawn/$id"; exit 0
done
[ -e "$S/running" ] || ls "$I/pending" | grep -q . || exit 2
