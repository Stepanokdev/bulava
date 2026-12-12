#!/bin/bash
# Run ONE message through an ordered list of stages.
#
# The list is data (supervisor/pipelines/<name>.json), not control flow, because the shape of the
# work is a product decision: which engines form a position, whether they argue first, what gets
# compared, what the worker is finally handed. Today two definitions ship — `adaptive-peer` and
# `plain` — and a pipeline the director assembles by hand later is the same file with a different
# order. Nothing here knows what a "peer brief" is; it knows how to run stages, run a group of them
# side by side, keep their artifacts apart, time them, and stop when the message is withdrawn.
set -u
SELF="${BASH_SOURCE[0]}"; while [ -L "$SELF" ]; do d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"; case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac; done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"
ROOT="$(cd "$BIN_DIR/.." && pwd)"
. "$BIN_DIR/supervisor-lib.sh"
. "$BIN_DIR/lib/pieces.sh"

IDIR="${1:?usage: pipeline.sh <instance-dir> <envelope.json>}"
ENVELOPE="${2:?usage: pipeline.sh <instance-dir> <envelope.json>}"
[ -s "$ENVELOPE" ] || { echo "❌ нема конверта: $ENVELOPE" >&2; exit 2; }

run_env_load "$IDIR"
LOG="$SUP_STATE/supervisor.log"
export INJECT_LOG="$LOG"

PROJ="$(cat "$IDIR/project" 2>/dev/null || true)"
[ -n "$PROJ" ] && [ -d "$PROJ" ] || { echo "❌ інстанс не називає проєкту" >&2; exit 2; }
SESSION="$(cat "$IDIR/session" 2>/dev/null || session_name "$(basename "$IDIR")")"

MSG="$(jq -r '.message // empty' "$ENVELOPE")"
MSG_ID="$(jq -r '.message_id // empty' "$ENVELOPE")"
SEQ="$(jq -r '.seq // "0"' "$ENVELOPE")"
PIPE="$(jq -r '.pipeline // "plain"' "$ENVELOPE")"
INTENT="$(jq -r '.intent // "conversation"' "$ENVELOPE")"
WANT_RID="$(jq -r '.run_id // empty' "$ENVELOPE")"
CTX_FILE="$(jq -r '.context_file // empty' "$ENVELOPE")"
DIRS_FILE="$(jq -r '.extra_dirs_file // empty' "$ENVELOPE")"
# Decided when the message was accepted, and carried here rather than re-derived: a result
# declared between acceptance and preparation must not turn a follow-up into a new task.
RELATION="$(jq -r '.relation // empty' "$ENVELOPE")"
THREAD_ID="$(jq -r '.thread_id // empty' "$ENVELOPE")"
case "$RELATION" in continue|new) ;; *) RELATION="" ;; esac
[ -n "$CTX_FILE" ] && export SUPERVISOR_CHAT_CONTEXT_FILE="$CTX_FILE"
[ -n "$DIRS_FILE" ] && export SUPERVISOR_EXTRA_DIRS_FILE="$DIRS_FILE"
# Each message re-reads which folders it may change: he can widen or narrow that mid-conversation.
[ -n "$DIRS_FILE" ] && record_writable_dirs "$IDIR"
[ -n "$MSG" ] || { echo "❌ порожній конверт" >&2; exit 2; }

case "$PIPE" in *[!a-z0-9-]*|"") PIPE=plain ;; esac   # a name goes onto a path
# Where the description lives. The built-ins keep their proven stage lists in the engine; a pipeline
# somebody built lives in the engine's STATE, because the engine folder is replaced wholesale on
# every update. A name that is neither is refused out loud: falling back to `plain` used to turn a
# misspelt pipeline into "no positions, no review" without a word to anyone.
# A built-in with no stage list of its own (`review-team`) runs from its description in the engine,
# compiled like anybody's — the same order `pipeline-tool.py resolve` answers with.
SRC_KIND=legacy
SRC_DEF="$ROOT/supervisor/pipelines/$PIPE.json"
if [ ! -s "$SRC_DEF" ]; then
  SRC_KIND=manifest
  SRC_DEF="$ROOT/supervisor/pipelines/manifests/$PIPE"
  [ -s "$SRC_DEF/pipeline.json" ] || SRC_DEF="$SUP_STATE/pipelines/$PIPE"
  if [ ! -s "$SRC_DEF/pipeline.json" ]; then
    echo "$(date '+%F %T') [pipeline/$PIPE] no such pipeline — refusing rather than running plain" >> "$LOG"
    RUN_EVENT_MESSAGE_ID="$MSG_ID" RUN_EVENT_PIPELINE="$PIPE" \
      run_event "$IDIR" pipeline failed "Пайплайн «${PIPE}» не знайдено" '{"reason":"unknown-pipeline"}'
    echo "❌ нема пайплайна «${PIPE}»" >&2
    exit 3
  fi
fi

# A caller that already owns the dispatch record (the night dispatcher does — it allocated the
# report folder and wrote the product memory against that id) says so, and this run reuses it
# instead of replacing a record other tools are already reading.
OWNED_DISPATCH="$(jq -r '.dispatch_id // empty' "$ENVELOPE")"
GUARD_DISPATCH="$(jq -r '.guard_dispatch // empty' "$ENVELOPE")"
DISPATCH_ID="${OWNED_DISPATCH:-$(uuidgen 2>/dev/null || printf '%s-%s' "$(date +%s)" "$$")}"

# One preparation at a time for this run, whoever asked for it. Taken here rather than in the two
# callers, so a night dispatch and a chat message cannot be mid-preparation together — which is
# what let them overwrite each other's active-stage marker and dispatch record, and left the
# dispatcher aborting its own work as superseded by the chat's.
if ! pipeline_lock_acquire "$IDIR" "$PIPE/${SEQ}" "${SUPERVISOR_PIPELINE_LOCK_WAIT:-${SUPERVISOR_PREFLIGHT_LOCK_WAIT:-3600}}"; then
  echo "$(date '+%F %T') [pipeline/$PIPE] gave up waiting for the run — message $SEQ stays queued" \
    >> "$LOG"
  exit 75
fi
trap 'pipeline_lock_release "$IDIR"' EXIT INT TERM
# The envelope was read before the lock was ours, and the review gate hands a follow-up over at the
# worker's stop by running this pipeline itself (stop_followup_head); its delivery removes the
# envelope while still holding this lock. If that happened while this waited, the
# message has reached the worker already: preparing it again would deliver it twice and overwrite
# the dispatch it was recorded on. The envelope is what tells: the gate removes it under this lock.
# (Not the delivered mark by id — a message re-sent under the same id was delivered once before.)
if [ ! -s "$ENVELOPE" ]; then
  echo "$(date '+%F %T') [pipeline/$PIPE] message $SEQ was handed over at the worker's stop meanwhile — nothing to prepare" >> "$LOG"
  exit 8
fi
ART="$IDIR/messages/$SEQ-$(printf '%s' "${MSG_ID:-$DISPATCH_ID}" | tr -cd 'A-Za-z0-9-')"
mkdir -p "$ART" 2>/dev/null || true
# Each message keeps its own reasoning, and an instance lives for days. Keep the recent ones — the
# app and a person reading back both want them — and let the rest go.
( cd "$IDIR/messages" 2>/dev/null && ls -1dt ./*/ 2>/dev/null | tail -n +"${SUPERVISOR_KEEP_MESSAGE_ARTIFACTS:-12}" \
    | while IFS= read -r old_dir; do [ "$(basename "$old_dir")" = "$(basename "$ART")" ] || rm -rf "$old_dir"; done ) 2>/dev/null || true
printf '%s\n' "$MSG" > "$ART/task.txt"
STAGES_LOG="$ART/stages.jsonl"
: > "$STAGES_LOG" 2>/dev/null || true

# Who every event of this preparation belongs to, fixed now — not looked up later from a marker
# another message may have overwritten by then.
export RUN_EVENT_MESSAGE_ID="$MSG_ID" RUN_EVENT_DISPATCH_ID="$DISPATCH_ID" RUN_EVENT_PIPELINE="$PIPE"

# The run reads its own copy of the description. The runner used to re-read the live file at every
# step, so a pipeline saved while a message was being prepared shifted the stages of that very run.
REVISION=0
if [ "$SRC_KIND" = legacy ]; then
  DEF="$ART/pipeline.def.json"
  cp -f "$SRC_DEF" "$DEF" 2>/dev/null || DEF="$SRC_DEF"
else
  DEF="$ART/pipeline.compiled.json"
  if ! python3 "$BIN_DIR/pipeline-tool.py" compile "$SRC_DEF" --out "$DEF" --snapshot "$ART/pipeline" >>"$LOG" 2>&1 \
     || [ ! -s "$DEF" ]; then
    echo "$(date '+%F %T') [pipeline/$PIPE] the description does not compile — refusing to run it" >> "$LOG"
    run_event "$IDIR" pipeline failed "Опис пайплайна «${PIPE}» не проходить перевірку" '{"reason":"invalid-pipeline"}'
    exit 4
  fi
  REVISION="$(jq -r '.revision // 0' "$DEF" 2>/dev/null || echo 0)"
fi
[ -s "$DEF" ] || { echo "❌ нема опису пайплайна" >&2; exit 2; }
GATES="$(jq -c '.gates // {}' "$DEF" 2>/dev/null || echo '{}')"
case "$GATES" in '{'*'}') ;; *) GATES='{}' ;; esac

now_ms() { perl -MTime::HiRes -e 'printf "%.0f", Time::HiRes::time()*1000' 2>/dev/null || printf '%s000' "$(date +%s)"; }
plog() { echo "$(date '+%F %T') [pipeline/$PIPE] $*" >> "$LOG"; }

# A message can be taken back while its positions are still being formed. Every stage boundary and
# the moment before injection ask again, because the whole point of preparing is that it takes
# minutes — long enough for the director to change their mind, stop the run, or start another.
withdrawn() {
  # The whole run being torn down counts, and it is asked first: everything below reads files
  # inside a folder that may no longer exist.
  [ -d "$IDIR" ] || { plog "message $SEQ abandoned — the run is gone"; return 0; }
  if [ ! -s "$ENVELOPE" ]; then
    # Prepared for the gate at a stop, the delivery stage takes the envelope out of the queue itself
    # once the prompt is written (pipeline-deliver.sh): gone, then, means delivered, not taken back.
    [ -n "${SUPERVISOR_DELIVER_TO_FILE:-}" ] && [ -s "$SUPERVISOR_DELIVER_TO_FILE" ] && return 1
    plog "message $SEQ withdrawn — envelope gone"; return 0
  fi
  if [ -n "$MSG_ID" ] && message_cancelled "$IDIR" "$MSG_ID"; then
    plog "message $SEQ cancelled by the director"
    return 0
  fi
  local have; have="$(tr -d '[:space:]' < "$IDIR/run-id" 2>/dev/null || true)"
  if [ -n "$WANT_RID" ] && [ -n "$have" ] && [ "$WANT_RID" != "$have" ]; then
    plog "message $SEQ abandoned — run changed ($WANT_RID → $have)"
    return 0
  fi
  # Prepared for the gate at the worker's stop: the worker is the one asking, from its Stop hook.
  [ -n "${SUPERVISOR_DELIVER_TO_FILE:-}" ] \
    || tmux has-session -t "$SESSION" 2>/dev/null || { plog "message $SEQ abandoned — session $SESSION is gone"; return 0; }
  if [ -n "$GUARD_DISPATCH" ]; then
    local cur; cur="$(jq -r '.id // empty' "$IDIR/dispatch.json" 2>/dev/null || true)"
    if [ "$cur" != "$GUARD_DISPATCH" ]; then
      plog "dispatch $GUARD_DISPATCH superseded by ${cur:-none} — not injecting"
      return 0
    fi
  fi
  return 1
}

# What the worker's own tools read: the task it was actually given. Without this record
# consult-codex asks Codex about an empty task and the review gate has no dispatch to name.
record_dispatch() {
  local rk chat=false
  # Checks a worker registered were checks for the PREVIOUS task. Left in place, the verifier ran
  # `tests/check_form.py` for a dispatch that had been asked to delete the very site the form was
  # on — and overrode the reviewer's PASS with the file-not-found. A follow-up keeps its checks; a
  # new task starts with none, and the old ones stay on disk under the dispatch they belonged to.
  # Checks a resume brought back with the conversation (checks_restore) stay for its first message,
  # even when the engine, with no task record to go on, takes that message for a new task: "go on"
  # after a stop is the same work. A new task said outright still sets them aside.
  _keep_restored=0
  if [ -f "$IDIR/checks-restored" ]; then
    rm -f "$IDIR/checks-restored" 2>/dev/null
    if [ "${RELATION:-}" != continue ] && [ -s "$IDIR/checks.jsonl" ] && ! explicit_new_task "$MSG"; then
      _keep_restored=1
      plog "registered checks brought back by the resume kept for its first message"
    fi
  fi
  if [ "${RELATION:-}" != continue ] && [ "$_keep_restored" = 0 ] && [ -s "$IDIR/checks.jsonl" ]; then
    _prev_did="$(jq -r '.id // empty' "$IDIR/dispatch.json" 2>/dev/null || true)"
    mkdir -p "$IDIR/dispatches" 2>/dev/null || true
    mv -f "$IDIR/checks.jsonl" "$IDIR/dispatches/${_prev_did:-previous}.checks.jsonl" 2>/dev/null \
      || rm -f "$IDIR/checks.jsonl" 2>/dev/null || true
    plog "registered checks of the previous task set aside (dispatches/${_prev_did:-previous}.checks.jsonl)"
    # Said to the worker, by name, in this task's brief, with the way back: a task the engine took
    # for new was sometimes the same work, and its checks vanished without a word (Tenders 5 and
    # 6 Nov) — each cost a review round. Whether they apply is the worker's to judge.
    if [ -s "$IDIR/dispatches/${_prev_did:-previous}.checks.jsonl" ]; then
      jq -nc --arg d "$DISPATCH_ID" --arg f "$IDIR/dispatches/${_prev_did:-previous}.checks.jsonl" \
         '{dispatch_id:$d, file:$f}' > "$IDIR/checks-set-aside.json" 2>/dev/null || true
    fi
  elif [ "${RELATION:-}" != continue ]; then
    rm -f "$IDIR/checks-set-aside.json" 2>/dev/null || true
  fi
  # So does the plan of a long project kept with the run: a new request is not its next piece. (A
  # task a bridge named keeps its plan with the task record, and a new task is a new record.)
  # A plan a resume brought back is the conversation's, like its checks: only a new task said outright
  # sets it aside. Otherwise it is set aside under the old dispatch and named in this one's brief.
  if [ -f "$IDIR/pieces-restored" ]; then
    rm -f "$IDIR/pieces-restored" 2>/dev/null
    [ "${RELATION:-}" != continue ] && explicit_new_task "$MSG" && pieces_set_aside "$IDIR" "$DISPATCH_ID"
  elif [ "${RELATION:-}" != continue ]; then
    rm -f "$IDIR/pieces-set-aside.json" 2>/dev/null
    pieces_set_aside "$IDIR" "$DISPATCH_ID"
  fi
  # The frames shown to the reviewer belong to the task they were shown for, exactly like its checks.
  if [ "${RELATION:-}" != continue ] && [ -s "$IDIR/review-frames.jsonl" ]; then
    _prev_did="$(jq -r '.id // empty' "$IDIR/dispatch.json" 2>/dev/null || true)"
    mkdir -p "$IDIR/dispatches" 2>/dev/null || true
    mv -f "$IDIR/review-frames.jsonl" "$IDIR/dispatches/${_prev_did:-previous}.review-frames.jsonl" 2>/dev/null \
      || rm -f "$IDIR/review-frames.jsonl" 2>/dev/null || true
  fi
  # A plan brought back under a later task stays that plan's task's through the messages that follow.
  pieces_foreign_follow "$IDIR" "$DISPATCH_ID" 2>/dev/null || true
  # Which dispatches are one task: every message has a dispatch id of its own, and a follow-up is
  # the same task as the message it follows. Kept beside the dispatch (one id a line); a verdict
  # names the whole chain (`done-dispatches`), so a card bound to any of them is the one it is for
  # — and a card of the task before, whose plan was set aside, is not.
  if [ "${RELATION:-}" = continue ] && [ -s "$IDIR/task-dispatches" ]; then
    printf '%s\n' "$DISPATCH_ID" >> "$IDIR/task-dispatches" 2>/dev/null || true
  else
    { [ "${RELATION:-}" = continue ] && jq -r '.id // empty' "$IDIR/dispatch.json" 2>/dev/null; printf '%s\n' "$DISPATCH_ID"; } \
      > "$IDIR/task-dispatches" 2>/dev/null || true
  fi
  rk="$(printf '%s' "$DISPATCH_ID" | tr 'A-Z' 'a-z' | tr -cd 'a-f0-9' | cut -c1-8)"
  # A turn of a conversation, not a task somebody filed. The backlog adopts finished dispatches
  # into cards, and a chat that filed a card for every message the director typed would be its own
  # small disaster.
  [ -f "$IDIR/direct-chat" ] && chat=true
  mkdir -p "$IDIR/dispatches" 2>/dev/null || true
  jq -nc --arg id "$DISPATCH_ID" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg task "$MSG" \
     --arg rk "$rk" --arg pipe "$PIPE" --arg intent "$INTENT" --arg mid "${MSG_ID:-}" \
     --arg tid "${THREAD_ID:-}" --arg rel "${RELATION:-}" \
     --argjson chat "$chat" --argjson gates "$GATES" --arg kind "$SRC_KIND" --arg rev "$REVISION" \
     '{id:$id, at:$at, task:$task, report_key:$rk, pipeline:$pipe, intent:$intent, chat:$chat}
      + (if $kind == "manifest" then {pipeline_gates:$gates, pipeline_revision:($rev|tonumber? // 0)} else {} end)
      + (if $mid == "" then {} else {message_id:$mid} end)
      + (if $tid == "" then {} else {thread_id:$tid} end)
      + (if $rel == "" then {} else {relation:$rel} end)' > "$IDIR/dispatch.json.tmp" 2>/dev/null \
    && cp -f "$IDIR/dispatch.json.tmp" "$IDIR/dispatches/$DISPATCH_ID.json" 2>/dev/null \
    && mv -f "$IDIR/dispatch.json.tmp" "$IDIR/dispatch.json" \
    || rm -f "$IDIR/dispatch.json.tmp" 2>/dev/null || true
  # A follow-up to a task a bridge sent is reviewed by the budget the task was sent with.
  [ -s "$IDIR/task-id" ] && review_policy_apply "$IDIR"
  return 0
}

mark_stage() {   # $1=stage id  $2=state  (for the app and for the tests)
  local f; f="$(pipeline_active_file "$IDIR")"
  jq -nc --argjson pid "$$" --arg m "${MSG_ID:-}" --arg d "$DISPATCH_ID" --arg p "$PIPE" \
     --arg s "$1" --arg st "${2:-running}" --arg seq "$SEQ" --arg at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
     '{pid:$pid, pipeline:$p, stage:$s, state:$st, seq:$seq, dispatch_id:$d, at:$at}
      + (if $m == "" then {} else {message_id:$m} end)' > "$f.tmp" 2>/dev/null \
    && mv -f "$f.tmp" "$f" 2>/dev/null || rm -f "$f.tmp" 2>/dev/null || true
}

# One stage. The command name is resolved inside bin/ and never taken as a path, so a pipeline
# definition can choose among the engine's own stages and nothing else.
run_stage() {   # $1=stage id  $2..=argv from the definition
  local id="$1"; shift
  local cmd="$1"; shift
  case "$cmd" in */*|..*|"") plog "stage $id: refusing command '$cmd'"; return 127 ;; esac
  [ -x "$BIN_DIR/$cmd" ] || { plog "stage $id: no such stage command '$cmd'"; return 127; }
  local s e rc node
  node="$(jq -r --arg id "$id" '[.stages[] | select(.id == $id) | (.node // .id)][0] // $id' "$DEF" 2>/dev/null)"
  [ -n "$node" ] && [ "$node" != null ] || node="$id"
  run_event "$IDIR" "$id" running "" "$(jq -nc --arg n "$node" '{node:$n}')"
  s="$(now_ms)"
  PIPE_STAGE_HOLDS="$(jq -r --arg id "$id" '[.stages[] | select(.id == $id) | (.hold_on_failure // false)][0] | if . then 1 else 0 end' "$DEF" 2>/dev/null)" \
  PIPE_IDIR="$IDIR" PIPE_ART="$ART" PIPE_PROJ="$PROJ" PIPE_SESSION="$SESSION" \
  PIPE_ENVELOPE="$ENVELOPE" PIPE_DISPATCH_ID="$DISPATCH_ID" PIPE_STAGE="$id" \
  PIPE_MESSAGE_ID="$MSG_ID" PIPE_PIPELINE="$PIPE" PIPE_INTENT="$INTENT" \
  PIPE_RELATION="$RELATION" PIPE_THREAD_ID="$THREAD_ID" \
    "$BIN_DIR/$cmd" "$@" --art "$ART" "$PROJ" "$MSG" >>"$LOG" 2>&1
  rc=$?
  e="$(now_ms)"
  jq -nc --arg id "$id" --argjson s "$s" --argjson e "$e" --argjson rc "$rc" \
     '{stage:$id, started_ms:$s, ended_ms:$e, exit:$rc}' >> "$STAGES_LOG" 2>/dev/null || true
  plog "stage $id finished in $((e - s))ms (exit $rc)"
  case "$rc" in
    0) # Finished, but with nothing to do — the agreement when the triage called none of the roles.
       if [ -s "$ART/.skip-$id" ]; then
         run_event "$IDIR" "$id" skipped "$(head -c 400 "$ART/.skip-$id")" "$(jq -nc --arg n "$node" '{node:$n}')"
       else
         run_event "$IDIR" "$id" done "" "$(jq -nc --arg n "$node" --argjson d "$((e - s))" '{node:$n, ms_taken:$d}')"
       fi ;;
    7) run_event "$IDIR" "$id" cancelled "" "$(jq -nc --arg n "$node" '{node:$n}')" ;;
    *) # A stage that could not take part, or chose not to, says so in a file; that is not a failure.
       if [ -s "$ART/.unavailable-$id" ]; then
         run_event "$IDIR" "$id" unavailable "$(head -c 400 "$ART/.unavailable-$id")" "$(jq -nc --arg n "$node" '{node:$n}')"
       elif [ -s "$ART/.skip-$id" ]; then
         run_event "$IDIR" "$id" skipped "$(head -c 400 "$ART/.skip-$id")" "$(jq -nc --arg n "$node" '{node:$n}')"
       else
         run_event "$IDIR" "$id" failed "exit $rc" "$(jq -nc --arg n "$node" --argjson rc "$rc" '{node:$n, exit:$rc}')"
       fi ;;
  esac
  return "$rc"
}

[ -n "$OWNED_DISPATCH" ] || record_dispatch
plog "message $SEQ (${MSG_ID:-no id}) → $(jq -r '[.stages[].id] | join(" → ")' "$DEF")"
run_event "$IDIR" pipeline running "" "$(jq -nc --arg k "$SRC_KIND" --arg snap "$ART" --argjson rev "${REVISION:-0}" \
  --argjson stages "$(jq -c '[.stages[] | {id, node:(.node // .id), group:(.group // null), optional:(.optional // false)}]' "$DEF" 2>/dev/null || echo '[]')" \
  '{kind:$k, snapshot:$snap, revision:$rev, stages:$stages}')"

# Stages in order; stages sharing a `group` start together and are waited on together. That is the
# whole of the parallelism: two positions formed side by side, neither able to see the other's file
# because each writes only its own and nothing is read until both have exited.
# An argv element may legitimately contain a space once these definitions are written by hand, so
# the list is read element by element rather than split on whitespace.
stage_argv() {   # $1 = index ; fills the global RUN_ARGV
  local a
  RUN_ARGV=()
  while IFS= read -r a; do RUN_ARGV+=("$a"); done < <(jq -r ".stages[$1].run[]" "$DEF")
}

# A follow-up to the open task does not get the two independent positions again.
#
# Every message the director typed ran the whole ceremony: Claude's position (Opus in plan mode, five
# to fifteen minutes), Codex's position, the comparison — sixty times in one week, for messages like
# «продовжуй» and «backdrop не перемикається». The worker already holds the context those positions
# were meant to give it, and it has `consult-codex` for the moment it actually wants a second opinion.
# So the stages that say so in the definition are skipped when the context stage has marked the
# message a follow-up. The first message of a task keeps the full flow.
followup_now() {
  [ "${SUPERVISOR_FOLLOWUP_PEERS:-0}" = 1 ] && return 1
  [ "$(cat "$ART/.scale" 2>/dev/null)" = followup ]
}
stage_skipped() {   # $1 = index → 0 when this stage is to be skipped for this message
  [ "$(jq -r ".stages[$1].skip_when_followup // false" "$DEF")" = true ] && followup_now
}

# A step the pipeline calls "when triage decides", and the triage decided this task does not need.
# The choice is in roles-chosen.json, written by the context stage; with no choice on file — triage
# unavailable, or a pipeline without such steps — every step runs, as before.
not_picked() {   # $1 = index → 0 when the triage left this stage out; the reason in NOT_PICKED_WHY
  NOT_PICKED_WHY=""
  [ "$(jq -r ".stages[$1].pick // false" "$DEF")" = true ] || return 1
  [ -s "$ART/roles-chosen.json" ] || return 1
  local node
  node="$(jq -r ".stages[$1].node // .stages[$1].id" "$DEF")"
  # Not `.run // true`: jq's `//` takes false for missing, and every "no" read as "yes".
  [ "$(jq -r --arg n "$node" '[.roles[]? | select(.id == $n) | .run][0] | if . == false then "no" else "yes" end' "$ART/roles-chosen.json" 2>/dev/null)" = no ] || return 1
  NOT_PICKED_WHY="$(jq -r --arg n "$node" '[.roles[]? | select(.id == $n) | .why][0] // ""' "$ART/roles-chosen.json" 2>/dev/null)"
  # The roles after it and the agreement read this instead of a missing result.
  printf '%s\n' "${NOT_PICKED_WHY:-тріаж вирішив, що для цієї задачі цей крок не потрібен}" > "$ART/role-$node.skipped" 2>/dev/null || true
  return 0
}
skip_not_picked() {   # $1 = index
  local id node
  id="$(jq -r ".stages[$1].id" "$DEF")"; node="$(jq -r ".stages[$1].node // .stages[$1].id" "$DEF")"
  plog "stage $id skipped — triage left it out: ${NOT_PICKED_WHY:-no reason given}"
  run_event "$IDIR" "$id" skipped "Тріаж: не потрібен для цієї задачі${NOT_PICKED_WHY:+ — $NOT_PICKED_WHY}" \
    "$(jq -nc --arg n "$node" '{node:$n, reason:"triage"}')"
}

# A stage as he named it on the canvas, for the line he reads.
stage_title() { jq -r ".stages[$1] | .title // .id" "$DEF" 2>/dev/null; }

total="$(jq '.stages | length' "$DEF")"
i=0
while [ "$i" -lt "$total" ]; do
  grp="$(jq -r ".stages[$i].group // empty" "$DEF")"
  if [ -z "$grp" ]; then
    id="$(jq -r ".stages[$i].id" "$DEF")"
    opt="$(jq -r ".stages[$i].optional // false" "$DEF")"
    withdrawn && { run_event "$IDIR" pipeline cancelled "Повідомлення забрано"; exit 7; }
    if not_picked "$i"; then
      skip_not_picked "$i"
      i=$((i + 1))
      continue
    fi
    if stage_skipped "$i"; then
      plog "stage $id skipped — follow-up to the open task; the worker consults Codex itself when it needs to"
      run_event "$IDIR" "$id" skipped "Продовження відкритої задачі" "$(jq -nc --arg n "$(jq -r ".stages[$i].node // .stages[$i].id" "$DEF")" '{node:$n, reason:"followup"}')"
      i=$((i + 1))
      continue
    fi
    mark_stage "$id" running
    stage_argv "$i"
    # Captured, not read out of `$?` after a `!` — the negation would have overwritten it.
    run_stage "$id" "${RUN_ARGV[@]}"; st=$?
    if [ "$st" != 0 ]; then
      if [ "$st" = 7 ] || { [ -n "$MSG_ID" ] && message_cancelled "$IDIR" "$MSG_ID"; }; then
        plog "stage $id stopped because the message was taken back"
        run_event "$IDIR" pipeline cancelled "Повідомлення забрано"
        rm -f "$(pipeline_active_file "$IDIR")" 2>/dev/null || true
        exit 7
      fi
      if [ "$opt" != true ]; then
        plog "stage $id failed and is required — stopping"
        mark_stage "$id" failed
        if [ "$(jq -r ".stages[$i].hold_on_failure // false" "$DEF")" = true ]; then
          run_event "$IDIR" pipeline failed "Обов'язковий крок «$(stage_title "$i")» не вдався — повідомлення затримано, виконавець його не отримав" '{"held":true}'
          exit 5
        fi
        run_event "$IDIR" pipeline failed "Обов'язковий крок $id не вдався"
        exit 1
      fi
      plog "stage $id failed but is optional — continuing degraded"
    fi
    i=$((i + 1))
    continue
  fi

  withdrawn && { run_event "$IDIR" pipeline cancelled "Повідомлення забрано"; exit 7; }
  pids=""; ids=""; skipped_ids=""; required_ids=""; hold_ids=""
  while [ "$i" -lt "$total" ] && [ "$(jq -r ".stages[$i].group // empty" "$DEF")" = "$grp" ]; do
    id="$(jq -r ".stages[$i].id" "$DEF")"
    if not_picked "$i"; then
      skip_not_picked "$i"
      i=$((i + 1)); continue
    fi
    if stage_skipped "$i"; then
      skipped_ids="$skipped_ids $id"
      run_event "$IDIR" "$id" skipped "Продовження відкритої задачі" "$(jq -nc --arg n "$(jq -r ".stages[$i].node // .stages[$i].id" "$DEF")" '{node:$n, reason:"followup"}')"
      i=$((i + 1)); continue
    fi
    [ -n "$pids" ] || mark_stage "$grp" running
    [ "$(jq -r ".stages[$i].optional // false" "$DEF")" = true ] || required_ids="$required_ids $id"
    [ "$(jq -r ".stages[$i].hold_on_failure // false" "$DEF")" = true ] && hold_ids="$hold_ids $id:$i"
    stage_argv "$i"
    run_stage "$id" "${RUN_ARGV[@]}" &
    pids="$pids $!"; ids="$ids $id"
    i=$((i + 1))
  done
  [ -z "$skipped_ids" ] || plog "group $grp: skipped$skipped_ids — follow-up to the open task; the worker consults Codex itself when it needs to"
  [ -n "$pids" ] || continue
  plog "group $grp: started$ids side by side"
  # Waited on one by one, so a REQUIRED stage that fails stops the run just as it would on its own.
  # `optional` used to mean nothing inside a group: any failure there was waved through.
  grp_rc=0; failed_required=""
  set -- $ids
  for pid in $pids; do
    sid="${1:-}"; shift || true
    if ! wait "$pid" 2>/dev/null; then
      grp_rc=1
      case " $required_ids " in *" $sid "*) failed_required="$failed_required $sid" ;; esac
    fi
  done
  if [ -n "$MSG_ID" ] && message_cancelled "$IDIR" "$MSG_ID"; then
    plog "group $grp stopped because the message was taken back"
    run_event "$IDIR" pipeline cancelled "Повідомлення забрано"
    rm -f "$(pipeline_active_file "$IDIR")" 2>/dev/null || true
    exit 7
  fi
  if [ -n "$failed_required" ]; then
    plog "group $grp: required stage(s)$failed_required failed — stopping"
    mark_stage "$grp" failed
    held_titles=""
    for f in $failed_required; do
      for h in $hold_ids; do
        [ "${h%%:*}" = "$f" ] && held_titles="${held_titles:+$held_titles, }«$(stage_title "${h#*:}")»"
      done
    done
    if [ -n "$held_titles" ]; then
      run_event "$IDIR" pipeline failed "Обов'язковий крок $held_titles не вдався — повідомлення затримано, виконавець його не отримав" '{"held":true}'
      exit 5
    fi
    run_event "$IDIR" pipeline failed "Обов'язковий крок$failed_required не вдався"
    exit 1
  fi
  [ "$grp_rc" = 0 ] || plog "group $grp: an optional stage failed — the pipeline continues with what it has"
done

withdrawn && { run_event "$IDIR" pipeline cancelled "Повідомлення забрано"; exit 7; }
rm -f "$(pipeline_active_file "$IDIR")" 2>/dev/null || true
run_event "$IDIR" pipeline done "Підготовку завершено"
exit 0
