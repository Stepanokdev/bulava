#!/bin/bash
# <dir> <message id>: what still waits is taken out of the line.
slug="$(basename "$1" | tr -c 'A-Za-z0-9\n' '-')-$(printf '%s' "$1" | shasum | cut -c1-12)"
rm "$SUPERVISOR_STATE_DIR/instances/$slug/pending/$2.json" 2>/dev/null && echo withdrawn
exit 0
