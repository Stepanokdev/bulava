#!/bin/bash
# The worker's own say over where one task ends and the next begins.
#
# The engine decides this structurally, when a message is accepted: while a task is open, the next
# message is the next step of it. That is right nearly always and it is what stops a one-line
# correction from being researched from scratch — but "nearly always" is not "always", and the
# implementer is the one who has actually read both the message and the code.
#
#   task-boundary new "what the new task is"   the message in hand is separate work; everything
#                                              downstream — the Codex brief, the review, the
#                                              report — follows the new objective instead of
#                                              staying quietly attached to the old one.
#   task-boundary continue                     the opposite: a message the engine treated as a
#                                              fresh task is really the next step of the last one.
#
# It changes what the ENGINE believes. It does not change what the director asked for.
set -u
SELF="${BASH_SOURCE[0]}"; while [ -L "$SELF" ]; do d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"; case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac; done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"; . "$BIN_DIR/supervisor-lib.sh"; . "$BIN_DIR/lib/pieces.sh"

WANT="${1:-}"; shift 2>/dev/null || true; WHY="$*"
case "$WANT" in
  new|continue) ;;
  *) echo 'usage: task-boundary new "what the new task is" | task-boundary continue' >&2; exit 2 ;;
esac

scope="$(worker_scope "$PWD")"
if [ "${scope%%:*}" != instance ]; then
  if [ -n "${ORCHESTRATOR_RUN_ID:-}" ]; then
    echo "❌ task boundary UNCHANGED — run $ORCHESTRATOR_RUN_ID no longer exists" >&2; exit 1
  fi
  echo "not in a supervised run — task boundary unchanged" >&2; exit 0
fi
IDIR="$(instance_dir "${scope#instance:}")"
run_still_ours "$IDIR" || { echo "❌ task boundary UNCHANGED — the run changed under it" >&2; exit 1; }

if [ "$WANT" = new ] && [ -z "$WHY" ]; then
  echo 'task-boundary new needs one line saying what the new task is.' >&2; exit 2
fi

thread_boundary "$IDIR" "$WANT" "$WHY" || { echo "could not change the task boundary" >&2; exit 1; }
# A long project's plan kept with the run belongs to the task that made it. Left in place, the gate
# keeps holding the new task to the old plan's open piece, and the worker cannot get out of it.
[ "$WANT" = new ] && pieces_set_aside "$IDIR"
# So do the checks it registered. The engine sets them aside itself when it takes a message for a new
# task (pipeline.sh); a new task the worker names here came as a continuation, and its predecessor's
# checks stayed in force: the factory update's (ssh to three servers, the Linux suites) ran before
# every review round of the Busy Chat that followed it, eleven of them (21 Dec). Kept the same way —
# under dispatches/, named in add-check --list, brought back with add-check --restore.
_aside_note=""
if [ "$WANT" = new ] && [ -s "$IDIR/checks.jsonl" ]; then
  _cur="$(jq -r '.id // empty' "$IDIR/dispatch.json" 2>/dev/null)"
  _aside="$IDIR/dispatches/before-${_cur:-task}.checks.jsonl"
  # Ones the engine already set aside for this same dispatch stay with them, in one file.
  _had="$(jq -r --arg d "$_cur" 'select(.dispatch_id == $d) | .file // empty' "$IDIR/checks-set-aside.json" 2>/dev/null)"
  [ -n "$_had" ] && [ -s "$_had" ] && _aside="$_had"
  mkdir -p "$IDIR/dispatches" 2>/dev/null || true
  _names="$(jq -r '"«" + .criterion + "»"' "$IDIR/checks.jsonl" 2>/dev/null | paste -sd ',' - | sed 's/,/, /g')"
  if cat "$IDIR/checks.jsonl" >> "$_aside" 2>/dev/null && rm -f "$IDIR/checks.jsonl"; then
    jq -nc --arg d "$_cur" --arg f "$_aside" '{dispatch_id:$d, file:$f}' > "$IDIR/checks-set-aside.json.tmp" 2>/dev/null \
      && mv -f "$IDIR/checks-set-aside.json.tmp" "$IDIR/checks-set-aside.json"
    _aside_note="Перевірки попередньої задачі відкладено: ${_names}. Якщо якась із них стосується й цієї — поверни: $IDIR/add-check --restore \"назва\" (або --restore-all)."
  fi
fi
# A new task starts its review afresh: its own budget, its own findings, and a full read by the
# review team rather than a check against the old task's list.
[ "$WANT" = new ] && reset_review_budget "$IDIR" "нова задача"
journal_event "$IDIR" task-boundary "$WANT: $(printf '%s' "$WHY" | clip_utf8 160)" '{"source":"worker"}'
echo "$(date '+%F %T') [task-boundary] $WANT — $(printf '%s' "$WHY" | clip_utf8 120)" >> "$SUP_STATE/supervisor.log"

case "$WANT" in
  new)      echo "Межу задачі оновлено: далі це нова задача — «$(printf '%s' "$WHY" | clip_utf8 120)»."
            [ -n "$_aside_note" ] && echo "$_aside_note" ;;
  continue) echo "Межу задачі оновлено: це продовження поточної задачі." ;;
esac
exit 0
