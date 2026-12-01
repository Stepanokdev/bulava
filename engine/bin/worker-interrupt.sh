#!/bin/bash
set -u
SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
  d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"
  case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac
done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"
# Stop has 20 seconds before the app gives up on it, and loading the library used to spend them
# choosing between Codex installs: `codex --version` for each, up to 10 s apiece, again after every
# Codex update. Stop never calls Codex, so it does not choose. On 9 Nov a Stop ran past the ceiling
# that way and came back with no words at all: "Could not stop the current answer."
SUPERVISOR_CODEX_PREFER_NEWEST=0
. "$BIN_DIR/supervisor-lib.sh"

PROJ="$(canon_path "${1:?usage: worker-interrupt.sh <project-dir> <run-id|->}")"
RID="${2:-'-'}"; [ "$RID" = "-" ] && RID=""
slug="$(slug_for "$PROJ")"; idir="$SUP_INSTANCES/$slug"; session="$(session_name "$slug")"

[ -d "$idir" ] || { echo "нема живого інстанса"; exit 3; }
[ -n "$RID" ] || { echo "нема run-id для безпечної зупинки"; exit 4; }
inst_rid="$(tr -d '[:space:]' < "$idir/run-id" 2>/dev/null || true)"
[ -n "$inst_rid" ] && [ "$inst_rid" = "$RID" ] \
  || { echo "жива сесія належить іншому рану"; exit 4; }
tmux has-session -t "$session" 2>/dev/null || { echo "сесія вже закрита"; exit 3; }

# The Escape that carries Stop. The session was there a moment ago, but the turn can end and its
# session close in between — the readiness probe alone sleeps a second. A session that is gone has
# nothing left to stop, which is what Stop asked for; it used to come back as "не вдалося передати
# Stop" and a chat error (9 Nov, 1.18.1). Only a session that is still there and refused the key
# is a failure.
send_stop() {
  tmux send-keys -t "$session" Escape 2>/dev/null && return 0
  if ! tmux has-session -t "$session" 2>/dev/null; then
    echo "поточний хід уже зупинився"
    exit 2
  fi
  echo "не вдалося передати Stop"
  exit 1
}

# Stop is his decision, and it outlives the Escape that carries it. The frozen-turn recovery must
# not read a turn he stopped as a turn that hung and start it again; the next message he sends
# clears this.
: > "$idir/director-stopped" 2>/dev/null || true

# What Stop means depends on what is happening, and the order here is the order the app's own
# header uses: a running turn first, then preparation.
#
# Preparation counts as something to stop even though the pane is perfectly still: nothing has been
# typed at the worker, and the work is two model calls the director has just decided they do not
# want. And it counts from the moment the message is ACCEPTED, not from the moment a pipeline
# claims it — the app already says "preparing" for an envelope still waiting in the queue, so Stop
# in that gap used to do nothing at all and the pump delivered the message a moment later.
if ! _turn_running "$session" && [ ! -e "$idir/review-active" ]; then
  act="$(pipeline_active_file "$idir")"
  mid=""
  if pipeline_running "$idir"; then
    mid="$(jq -r '.message_id // empty' "$act" 2>/dev/null)"
  else
    head="$(pending_head "$idir" || true)"
    [ -n "$head" ] && mid="$(jq -r '.message_id // empty' "$head" 2>/dev/null)"
  fi
  if [ -n "$mid" ]; then
    # One implementation of taking a message back, not two. It knows the difference between a
    # message nothing has been typed for and one that is already in the composer, and Stop needs
    # exactly the same distinction.
    verdict="$("$BIN_DIR/worker-withdraw.sh" "$PROJ" "$mid" 2>/dev/null)"
    if [ "$verdict" = withdrawn ]; then
      echo "■ Зупиняю підготовку; діалог і черга залишаються"
      exit 0
    fi
    # It got there first. Stop the turn it started, which is what Stop meant anyway.
    if _turn_running "$session"; then
      send_stop
      echo "■ Зупиняю поточну відповідь; діалог і черга залишаються"
      exit 0
    fi
    echo "повідомлення вже дійшло до воркера"
    exit 2
  fi
  echo "поточний хід уже зупинився"
  exit 2
fi

# A review in progress is Codex working inside the Stop hook, after the turn itself has ended — the
# "it is Codex thinking, not Claude" case. An Escape does not reach a hook's children, so Stop used
# to need pressing again and again while the reviewer carried on. The gate records its pid; the
# whole tree goes, and its EXIT trap clears the marker.
if review_active_live "$idir"; then
  rpid="$(jq -r '.pid // empty' "$idir/review-active" 2>/dev/null)"
  case "$rpid" in ''|*[!0-9]*) rpid="" ;; esac
  if [ -n "$rpid" ]; then
    kill_tree "$rpid" TERM
    ( sleep 2; kill -0 "$rpid" 2>/dev/null && kill_tree "$rpid" KILL ) >/dev/null 2>&1 &
  fi
fi

send_stop
# One Escape is not always one stop: when a menu or a permission question is on the worker's screen,
# the first Escape closes that and the turn carries on. He pressed Stop once and meant it, so the
# turn is watched for a few seconds and given a second Escape if it is still going.
for _ in 1 2 3; do
  sleep 1
  _turn_running "$session" || break
done
_turn_running "$session" && tmux send-keys -t "$session" Escape 2>/dev/null
echo "■ Зупиняю поточну відповідь; діалог і черга залишаються"
exit 0
