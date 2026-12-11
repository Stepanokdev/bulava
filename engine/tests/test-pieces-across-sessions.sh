#!/bin/bash
# The plan of a long project goes on with the conversation, through stops, idle teardowns and resumes.
#
# 4–5 Dec: piece 1 of four accepted, piece 2 under review — then the run folder went (a stop,
# then a resume) and the plan with it, since it lived nowhere else. The next messages were taken for
# new tasks, nothing said a plan had been there, and the worker stopped after each answer: the
# director had to ask "що далі?". Pinned, through the real start, stop, resume and pipeline:
#   1. stop → resume → "продовжуй" (a new task to the engine, Jev off) → the plan is still there, each
#      piece with its own base and criteria;
#   2. a message taken for a new task sets a live plan aside — named in its brief, with `piece resume`,
#      which brings it back exactly; `piece status` says it is waiting;
#   3. a plan set aside survives a stop and a resume too, and `piece resume` still finds it;
#   4. a new task said outright right after a resume sets the restored plan aside, as for any new task;
#   5. a plan kept with a bridge's task is left to the task (not copied beside the state);
#   6. a plan that cannot be moved aside is never deleted.
set -u
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fails=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fails=$((fails + 1)); }

. "$SRC/tests/lib-tmux.sh"
TMP="$(mktemp -d)"; TMP="$(cd "$TMP" && pwd -P)"; mkdir -p "$TMP/tmux"
tmux_isolate "$TMP/tmux"
trap 'tmux_cleanup; chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT INT TERM
unset SUPERVISOR_CHAT_CONTEXT_FILE SUPERVISOR_EXTRA_DIRS_FILE SUPERVISOR_DIRTY SUPERVISOR_DIRTY_DIGEST SUPERVISOR_JEV_MODE
unset SUPERVISOR_APP_ANSWERS SUPERVISOR_RUN_ENV_FROM_APP SUPERVISOR_PLAIN_FOLDER SUPERVISOR_UNATTENDED TYPESAFE_API_KEY
unset IDIR ORCHESTRATOR_RUN_ID
export SUPERVISOR_CLAUDE_CMD="cat" SUPERVISOR_HANDSHAKE_WAIT=0 SUPERVISOR_NO_SKILL_PICK=1
export SUPERVISOR_STATE_DIR="$TMP/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
export HOME="$TMP/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

ENG="$TMP/engine"; mkdir -p "$ENG"; cp -R "$SRC/bin" "$SRC/supervisor" "$SRC/hooks" "$ENG/" 2>/dev/null
cat > "$ENG/supervisor/pipelines/compose-only.json" <<'JSON'
{"name":"compose-only","stages":[{"id":"compose","run":["pipeline-compose.sh"]}]}
JSON
NS="$ENG/bin/night-shift.sh"; PIECE="$ENG/bin/piece.sh"
. "$ENG/bin/supervisor-lib.sh"; . "$ENG/bin/lib/pieces.sh"
[ "$(jev_mode)" = off ] && ok "Jev is off, as by default" || bad "Jev is $(jev_mode)"

P="$TMP/longproject"; mkdir -p "$P"
( cd "$P" && git init -q && git config user.email t@t && git config user.name t && echo x > f.txt && git add -A && git commit -qm init )
SLUG="$(slug_for "$(canon_path "$P")")"; IDIR="$(instance_dir "$SLUG")"; SES="$(session_name "$SLUG")"
APP=(env SUPERVISOR_RUN_ENV_FROM_APP=1 "SUPERVISOR_APP_ANSWERS=dirty mcp git heavy")
n=0
message() {   # $1 = text [$2 = the relation, as the engine bound it] — through the pipeline
  n=$((n + 1))
  local rel="${2:-}"; [ -n "$rel" ] || rel="$(thread_bind "$IDIR" "$1" "m$n" "$((90 + n))" | awk '{print $1}')"
  jq -nc --arg m "$1" --arg id "eeeeeeee-0000-0000-0000-00000000000$n" --arg seq "$((90 + n))" --arg rel "$rel" \
     '{message:$m, message_id:$id, seq:$seq, pipeline:"compose-only", relation:$rel}' > "$TMP/env.json"
  bash "$ENG/bin/pipeline.sh" "$IDIR" "$TMP/env.json" >/dev/null 2>&1
  LAST_REL="$rel"
}
piece() { ( cd "$P" && IDIR="$IDIR" bash "$PIECE" "$@" ); }
stop_it() { bash "$NS" stop "$P" >/dev/null 2>&1; tmux kill-session -t "$SES" 2>/dev/null; }
resume_it() { SUPERVISOR_ENABLE_RESUME=1 bash "$NS" resume "$P" "00000000-0000-4000-8000-00000000d0$1" - --no-attach >/dev/null 2>&1; }
ladder() { jq -r '.pieces[] | "\(.n):\(.state):\(.base_sha // "")"' "$IDIR/pieces.json" 2>/dev/null | tr '\n' '|'; }

echo "===== 1. stop → resume → «продовжуй»: the plan is still there ====="
"${APP[@]}" bash "$NS" start "$P" --no-attach >/dev/null 2>&1
message "Збудуй бота: місток, особа, роботи, пульс — шматками"
piece plan "Місток" "Особа" "Роботи" "Пульс" >/dev/null
D1="$(jq -r .id "$IDIR/dispatch.json")"
[ -n "$D1" ] && [ "$(jq -r .task.dispatch_id "$IDIR/pieces.json")" = "$D1" ] && jq -r .task.text "$IDIR/pieces.json" | grep -q "Збудуй бота" \
  && ok "the plan records the task it was made for" || bad "no task on the plan: $(jq -c .task "$IDIR/pieces.json")"
piece start -- "усі звернення в одному місці" >/dev/null
B1="$(git -C "$P" rev-parse HEAD)"
jq '.pieces[0].state = "accepted"' "$IDIR/pieces.json" > "$TMP/p" && mv "$TMP/p" "$IDIR/pieces.json"
( cd "$P" && echo y > g.txt && git add -A && git commit -qm piece1 )
piece start -- "відповідає стилем" "тримає межі довіри" >/dev/null
B2="$(git -C "$P" rev-parse HEAD)"
want="1:accepted:$B1|2:open:$B2|3:planned:|4:planned:|"
[ "$(ladder)" = "$want" ] && ok "a plan: piece 1 accepted, piece 2 open from its own base" || bad "set up: $(ladder)"
stop_it
[ -d "$IDIR" ] && bad "the run folder is still there" || ok "stopped: the run folder that held the plan is gone"
resume_it 01
[ "$(ladder)" = "$want" ] && ok "the resume brought the plan back, bases and all" || bad "not back: $(ladder)"
jq -e '.pieces[1].criteria == ["відповідає стилем","тримає межі довіри"]' "$IDIR/pieces.json" >/dev/null 2>&1 \
  && ok "…with the open piece's criteria" || bad "criteria lost"
message "продовжуй"
[ "$LAST_REL" = new ] && ok "with Jev off, «продовжуй» was taken for a new task (no task record)" || bad "relation was $LAST_REL"
[ "$(ladder)" = "$want" ] && ok "and still the plan is the conversation's" || bad "set aside by the first message: $(ladder)"

echo "===== 2. a message taken for a new task: named in its brief, and «piece resume» brings it back ====="
# Bound as the 4 Dec question was: a new task (its relation is the engine's, decided before the pipeline).
message "а бот уже вміє створювати чати в Булаві?" new
[ ! -s "$IDIR/pieces.json" ] && ok "the plan is set aside" || bad "still there: $(ladder)"
prompt="$(compose_task_prompt "$IDIR" "а бот уже вміє створювати чати в Булаві?" 2>/dev/null)"
printf %s "$prompt" | grep -q "План довгого проєкту відкладено" && printf %s "$prompt" | grep -q "лишилось 3" \
  && ok "the brief says a plan was set aside and how many pieces are left" || bad "the brief does not say so"
printf %s "$prompt" | grep -q "«Особа», «Роботи», «Пульс»" && ok "…naming them" || bad "the pieces are not named"
printf %s "$prompt" | grep -q "piece resume" && ok "…with the way back" || bad "no way back in the brief"
piece status | grep -q "piece resume" && ok "«piece status» says a plan is waiting" || bad "status: $(piece status)"
piece resume >/dev/null
[ "$(ladder)" = "$want" ] && ok "«piece resume» brought it back exactly" || bad "resumed: $(ladder)"
D2="$(jq -r .id "$IDIR/dispatch.json")"
[ -n "$D2" ] && [ "$D2" != "$D1" ] && [ "$(jq -r .task.dispatch_id "$IDIR/pieces.json")" = "$D1" ] \
  && ok "under the new task's dispatch it still names its own task" || bad "task binding: plan $(jq -r .task.dispatch_id "$IDIR/pieces.json"), dispatch $D2, first $D1"
( . "$ENG/bin/lib/pieces.sh"; pieces_task_note "$IDIR" ) | grep -q "Збудуй бота" \
  && ok "and its end will be held against that task's words" || bad "the plan's task is not quoted"
piece resume | grep -q "і так на місці" && ok "a second resume changes nothing" || bad "second resume"

echo "===== 3. a plan set aside survives a stop and a resume ====="
message "Інша справа: перейменуй README" new
[ ! -s "$IDIR/pieces.json" ] && ok "set aside again" || bad "kept: $(ladder)"
stop_it; resume_it 02
[ ! -s "$IDIR/pieces.json" ] && ok "a set-aside plan does not come back as the live one" || bad "came back live: $(ladder)"
piece resume >/dev/null
[ "$(ladder)" = "$want" ] && ok "but «piece resume» still finds it" || bad "lost with the folder: $(ladder)"

echo "===== 4. a new task said outright right after a resume sets the restored plan aside ====="
stop_it; resume_it 03
[ "$(ladder)" = "$want" ] && ok "brought back" || bad "not back: $(ladder)"
message "Це нова задача: експорт у CSV"
[ ! -s "$IDIR/pieces.json" ] && ok "a new task said outright: set aside" || bad "kept for a new task: $(ladder)"
ls "$IDIR"/dispatches/*.pieces.json >/dev/null 2>&1 && ok "kept under the task it belonged to" || bad "not on disk"
stop_it

echo "===== 5. a plan kept with a bridge's task is left to the task ====="
D="$TMP/bridge-run"; mkdir -p "$D"; echo '{"pieces":[{"n":1,"title":"x","state":"planned"}]}' > "$D/pieces.json"; echo T-1 > "$D/task-id"
pieces_keep "$D"
[ ! -e "$(pieces_kept_dir bridge-run)" ] && ok "nothing kept beside the state" || bad "copied"

echo "===== 6. a plan that cannot be moved aside is never deleted ====="
D="$TMP/locked-run"; mkdir -p "$D/dispatches"; printf '{"id":"OLD"}\n' > "$D/dispatch.json"
echo '{"pieces":[{"n":1,"title":"x","state":"open"}]}' > "$D/pieces.json"
chmod a-w "$D/dispatches"
pieces_set_aside "$D"
chmod u+w "$D/dispatches"
[ -s "$D/pieces.json" ] && ok "still there" || bad "deleted"

[ "$fails" -eq 0 ] && { echo "✅ pieces across sessions: all passed"; exit 0; } || { echo "❌ pieces across sessions: $fails failed"; exit 1; }
