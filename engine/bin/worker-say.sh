#!/bin/bash
#
# Say something to the director in Busy Chat, without ending the work.
#
# Busy Chat is the chat for a person who is busy: short human messages, no logs. What you write
# here appears there at once, with the pictures you attach; the turn goes on. Use it to say you
# took a task, at a milestone worth seeing, to answer what he wrote while you worked, and to show
# how something came out (a screenshot says more than a paragraph).
#
# USAGE
#   say "текст" [--image файл.png]…
#   say - [--image файл]…        текст зі stdin
#
#   One thought per message, in his language, without paths, commands or log lines.
#   Pictures: PNG only — the one format whose every byte can be checked to decode (screenshots from
#   capture, web-shot and simulators are PNG already); up to 8, each up to 20 MB. They are copied,
#   so the file may change afterwards.
set -u
SELF="${BASH_SOURCE[0]}"; while [ -L "$SELF" ]; do d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"; case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac; done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"; . "$BIN_DIR/supervisor-lib.sh"
usage() { sed -n '/^# USAGE/,/^set -u/p' "$SELF" | sed 's/^# \{0,1\}//; $d'; }

case "${1:-}" in ""|-h|--help) usage; [ -n "${1:-}" ]; exit $? ;; esac

# The run this process belongs to — the same lookup `show-reviewer` makes.
scope="$(worker_scope "$PWD")"
if [ "${scope%%:*}" = instance ]; then
  IDIR="$(instance_dir "${scope#instance:}")"
elif [ ! -d "${IDIR:-}" ]; then
  if [ -n "${ORCHESTRATOR_RUN_ID:-}" ]; then
    echo "❌ не сказано — прогін $ORCHESTRATOR_RUN_ID більше не існує" >&2; exit 1
  fi
  IDIR="$(instance_dir "$(slug_for "$PWD")")"
fi
[ -d "$IDIR" ] || { echo "❌ нема теки прогону — запусти через night-shift" >&2; exit 1; }

text=""; images=()
while [ $# -gt 0 ]; do
  case "$1" in
    --image) [ -n "${2:-}" ] || { echo "❌ --image без файлу" >&2; exit 1; }
             case "$2" in /*) images+=("$2") ;; *) images+=("$PWD/$2") ;; esac; shift 2 ;;
    -)       text="$text$(cat)"; shift ;;
    *)       text="${text:+$text }$1"; shift ;;
  esac
done
rid=""; [ -r "$IDIR/run-id" ] && rid="$(tr -d '[:space:]' < "$IDIR/run-id")"
out="$(python3 "$BIN_DIR/lib/busy-chat.py" say "$(busy_chat_dir "$IDIR")" "${rid:--}" "$text" ${images[@]+"${images[@]}"} 2>&1)" \
  || { echo "❌ не сказано: $out" >&2; exit 1; }
n="$(printf '%s' "$out" | jq '.images | length' 2>/dev/null || echo 0)"
echo "💬 сказано в Busy Chat${n:+$([ "$n" -gt 0 ] && printf ' (картинок: %s)' "$n")} — працюй далі"
