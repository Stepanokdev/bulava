#!/bin/bash
# "Needs a look" ends when the director answers, and the reviewer reads what he wrote.
#   • a question, blocker or failure declared before his last message is not taken as the answer to
#     it: the worker is asked once whether it still stands, before any verifier or review; it is
#     never thrown away — a second silent stop parks the chat on it as before
#   • declared after his message, or by the engine itself: parks at once, as before
#   • the same whichever way his words came: typed, in Busy Chat mid-turn, in Busy Chat at a stop
#   • the reviewer gets his last six messages whole, not the last six lines of the last brief
#   • a stop by the reviewer leaves its own reason in review.json, not the one before it
# A user's bug report, 25 Dec: the chat came back to "needs a look" whatever was written, and the
# reviewer asked for a confirmation it had already been given.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
. "$ROOT/bin/lib/pieces.sh"
BIN_DIR="$ROOT/bin"
GATE="$ROOT/hooks/review-gate.sh"; WORDS="$ROOT/bin/lib/director-words.py"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true" SUPERVISOR_CLAUDE_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$(mktemp -d)"
export SUPERVISOR_INJECT_CMD="/usr/bin/true"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

FAKE="$(mktemp -d)"; CALLED="$FAKE/called"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  printf '%s\n' "${@: -1}" > "$CALLED"
  case "${FAKE_STATE:-}" in
    BLOCKED) echo "STATE: BLOCKED"; echo "Потрібен ключ до тестового сервера"; exit 0 ;;
    HANDOFF) echo "STATE: HANDOFF"; echo "1. Доробити другий екран"; exit 0 ;;
  esac
  echo "STATE: COMPLETE"; echo "VERDICT: PASS"; exit 0
fi
echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"; export CALLED
TR="$FAKE/transcript.jsonl"
REPOS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$FAKE" "$CODEX_SESSIONS_DIR" ${REPOS[@]+"${REPOS[@]}"}; }
trap cleanup EXIT

THREAD="t-words"
mkcase(){   # a run with committed work; its conversation starts empty
  RID="words-run-$RANDOM$RANDOM"
  PROJ="$(mktemp -d)"; REPOS+=("$PROJ")
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t \
      && echo base > a.txt && git add -A && git commit -qm init >/dev/null )
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR/dispatches"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "night-$RID" > "$IDIR/session"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  jq -nc --arg t "$THREAD" '{id:"D-1", at:"2026-12-25T07:00:00Z", task:"таблиця", thread_id:$t}' > "$IDIR/dispatch.json"
  echo "work $RANDOM" >> "$PROJ/a.txt"; git -C "$PROJ" commit -qam work
  : > "$TR"; agent "роблю"
  RJ="$IDIR/reports/review.json"
}
iso(){ python3 -c 'import sys, time, datetime as d; print(d.datetime.fromtimestamp(time.time() - float(sys.argv[1]), d.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z")' "$1"; }
agent(){ jq -nc --arg s "$1" '{type:"assistant", message:{role:"assistant", content:[{type:"text", text:$s}]}}' >> "$TR"; }
he(){   # $1 = seconds ago, $2 = what he typed
  jq -nc --arg s "$2" --arg at "$(iso "$1")" '{type:"user", timestamp:$at, origin:{kind:"human"}, message:{role:"user", content:$s}}' >> "$TR"; }
record(){ jq -c --arg at "$(iso "$1")" '.timestamp = $at' >> "$TR"; }   # $1 = seconds ago, the record on stdin
declare_was(){   # $1 = seconds ago, $2 = result, $3 = summary [$4 = reason the engine gave]
  jq -nc --arg r "$2" --arg s "$3" --arg rid "$RID" --arg why "${4:-}" \
    '{result:$r, summary:$s, run_id:$rid, ts:"2026-12-25 09:14"} + (if $why == "" then {} else {reason:$why, source:"engine"} end)' > "$IDIR/outcome.json"
  python3 -c 'import os, sys, time; t = time.time() - float(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$IDIR/outcome.json" "$1"
}
stop(){
  rm -f "$CALLED"
  printf '{"session_id":"s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 SUPERVISOR_REVIEW_TEAM="" PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
reason(){ printf '%s' "$1" | jq -r '.reason // empty' 2>/dev/null; }
state(){ tr -d '[:space:]' 2>/dev/null < "$IDIR/done"; }
asked(){ reason "$1" | grep -q "Чи це ще так після того, що він написав"; }

for result in needs_input blocked failed; do
  echo "===== $result, then he writes, then the worker stops ====="
  mkcase
  declare_was 600 "$result" "Який сервер брати?"; echo needs-user > "$IDIR/done"
  he 300 "Бери тестовий"; agent "беру тестовий"
  out="$(stop)"
  check "asked whether it still stands, with the question itself" 'asked "$out" && reason "$out" | grep -q "Який сервер брати?" && reason "$out" | grep -q "report-outcome $result"'
  check "not parked, nothing reviewed or verified" '[ -z "$(state)" ] && [ ! -e "$CALLED" ]'
  check "the declaration is not thrown away"  '[ "$(jq -r .result "$IDIR/outcome.json")" = "$result" ]'
  check "the run says so"                     'grep -q "питаю в нього, чи воно ще стоїть" "$IDIR/run-events.jsonl"'
  out="$(stop)"
  check "a second silent stop: it stands, the chat waits for him" '[ -z "$out" ] && [ "$(state)" = needs-user ] && [ "$(jq -r .disposition "$RJ")" = needs-user ] && [ ! -e "$CALLED" ]'
  rm -f "$IDIR/done"; he 0 "То що там?"
  out="$(stop)"
  check "his next message: asked again, once" 'asked "$out"'
  rm -f "$IDIR/done"; out="$(stop)"
  check "…and parked after that"              '[ -z "$out" ] && [ "$(state)" = needs-user ]'
done

echo "===== answered and done: the new declaration is what counts ====="
mkcase
declare_was 600 needs_input "Який сервер брати?"; he 300 "Бери тестовий"
check "asked"                                 'asked "$(stop)"'
declare_was 0 succeeded_changes "взяв тестовий"
out="$(stop)"
check "the work is reviewed and accepted"     '[ -s "$CALLED" ] && [ "$(state)" = passed ]'

echo "===== it does not ask when there is nothing to ask ====="
mkcase; he 600 "Зроби таблицю"; declare_was 300 needs_input "Який сервер брати?"
out="$(stop)"
check "declared after his last message: parked at once" '[ -z "$out" ] && [ "$(state)" = needs-user ]'
mkcase; he 900 "Зроби таблицю"; declare_was 600 needs_input "Який сервер брати?"
jq -nc '{type:"user", origin:{kind:"task-notification"}, message:{role:"user", content:"<task-notification> <task-id>x</task-id>"}}' | record 300
jq -nc '{type:"user", isMeta:true, message:{role:"user", content:"Stop hook feedback:\n🌙 не все"}}' | record 290
jq -nc '{type:"user", isCompactSummary:true, message:{role:"user", content:"This session is being continued from a previous conversation"}}' | record 280
jq -nc '{type:"user", message:{role:"user", content:[{type:"tool_result", tool_use_id:"t", content:"ok"}]}}' | record 270
jq -nc '{type:"attachment", attachment:{type:"queued_command", commandMode:"task-notification", prompt:"<task-notification>", origin:{kind:"task-notification"}}}' | record 260
he 250 "[BULAVA] Підготуй звіт"
he 200 "$(sed -n 's/^RESUME_PROMPT="\(.*\)"$/\1/p' "$ROOT/bin/watchdog.sh")"
he 190 "$(sed -n 's/^REVIEW_PROMPT="\(.*\)"$/\1/p' "$ROOT/bin/watchdog.sh")"
he 180 "$HUNG_RELAUNCH_PROMPT"
he 170 "$HUNG_ERROR_PROMPT"
out="$(stop)"
check "notifications, summaries, hooks, the engine's and the app's own texts are not his answer" '[ -z "$out" ] && [ "$(state)" = needs-user ]'
check "(the engine's texts were found to test with)" '[ "$(grep -c "Продовжуй роботу над поточною задачею. Працюй\|Codex знову доступний\|перезапущено\|обірвала помилка" "$TR")" = 4 ]'
mkcase; declare_was 600 failed "Codex недоступний" codex_unavailable; he 300 "Продовжуй"
out="$(stop)"
check "a stop the engine declared itself: parked as before" '! asked "$out" && [ "$(state)" = needs-user ]'
mkcase; declare_was 600 blocked_by_harness "рушій"; he 300 "Продовжуй"
out="$(stop)"
check "blocked_by_harness: parked as before"  '! asked "$out" && [ "$(state)" = needs-user ]'

echo "===== Busy Chat: read in the middle of the turn ====="
mkcase; declare_was 600 needs_input "Який сервер брати?"; echo needs-user > "$IDIR/done"
gate_tree_digest "$PROJ" "$IDIR" > "$IDIR/done-digest" 2>/dev/null   # and the tree has not moved since the stop
busy_chat_enqueue "$IDIR" "Бери тестовий" B-1 >/dev/null
hook="$(jq -nc --arg c "$PROJ" '{hook_event_name:"PostToolUse", cwd:$c, session_id:"s", tool_name:"Bash"}' | ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/hooks/busy-inbox.sh")"
check "(the verdict stands on this very tree)" '[ -s "$IDIR/done-digest" ] || [ -z "$(state)" ]'
check "his message reached the worker"        'printf "%s" "$hook" | grep -q "Бери тестовий"'
check "the chat no longer waits for him"      '[ -z "$(state)" ]'
out="$(stop)"
check "the old question does not park the chat: asked" 'asked "$out"'
out="$(stop)"
check "still nothing new: it stands"          '[ -z "$out" ] && [ "$(state)" = needs-user ]'

echo "===== Busy Chat: read at the stop ====="
mkcase; declare_was 600 needs_input "Який сервер брати?"
busy_chat_enqueue "$IDIR" "Бери тестовий" B-2 >/dev/null
out="$(stop)"
check "handed over, told to say it again if it still stands" 'reason "$out" | grep -q "Бери тестовий" && reason "$out" | grep -q "заяви це знову" && ! reason "$out" | grep -q "лишається в силі"'
out="$(stop)"
check "stopped without saying: asked"         'asked "$out"'
declare_was 0 needs_input "Тестовий не відповідає — що далі?"
out="$(stop)"
check "asked him anew: parked on the new question" '[ -z "$out" ] && [ "$(state)" = needs-user ]'
mkcase; declare_was 600 succeeded_changes "готово"
busy_chat_enqueue "$IDIR" "Ти тут?" B-3 >/dev/null
check "a finished result stays in force, as before" 'reason "$(stop)" | grep -q "заява результату лишається в силі"'

echo "===== the ordinary chat: his message waits for the stop and is handed over there, prepared ====="
envelope(){   # $1 = message id, $2 = text
  jq -nc --arg id "$1" --arg m "$2" --arg t "$THREAD" --arg rid "$RID" \
    '{seq:"00000007", at:"2026-12-25T07:20:00Z", pipeline:"plain", intent:"conversation", message:$m,
      relation:"continue", revision:2, thread_id:$t, message_id:$id, run_id:$rid}' > "$(pending_dir "$IDIR")/00000007-$1.json"
}
for result in needs_input blocked failed; do
  mkcase; declare_was 600 "$result" "Який сервер брати?"; envelope "m-$result" "Бери тестовий"
  out="$(stop)"
  check "$result: handed over at the stop by the pipeline" 'was_delivered "$IDIR" "m-$result" && reason "$out" | grep -q "Бери тестовий"'
  check "$result: told to say it again if it still stands" 'reason "$out" | grep -q "заяви це знову" && ! reason "$out" | grep -q "скасовано"'
  check "$result: the declaration is kept"    '[ "$(jq -r .result "$IDIR/outcome.json" 2>/dev/null)" = "$result" ]'
  out="$(stop)"
  check "$result: stopped without saying: asked, nothing reviewed" 'asked "$out" && [ ! -e "$CALLED" ]'
  out="$(stop)"
  check "$result: silent again: parked on it"  '[ -z "$out" ] && [ "$(state)" = needs-user ] && [ ! -e "$CALLED" ]'
done
mkcase; declare_was 600 succeeded_changes "готово"; envelope m-done "Додай підпис"
out="$(stop)"
check "a finished result is set aside by a new request, as before" 'reason "$out" | grep -q "Попередню заяву результату скасовано" && [ ! -e "$IDIR/outcome.json" ]'

echo "===== an open piece of a long project ====="
mkcase
( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" plan "Документи" "Рішення" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" start -- "документи видно" ) >/dev/null
declare_was 600 needs_input "Який сервер брати?"; he 300 "Бери тестовий"
check "asked there too"                       'asked "$(stop)"'
stop >/dev/null
check "and parked on it after that"           '[ "$(state)" = needs-user ]'

echo "===== the reviewer reads his messages, not the end of the last brief ====="
mkcase
PASTE_ID=fb6c
brief(){ printf '\n\n<pasted_content id="%s">\n%s\n</pasted_content id="%s">\n' "$PASTE_ID" "$(compose_task_prompt "$IDIR" "$1")" "$PASTE_ID"; }
mkdir -p "$IDIR"; : > "$IDIR/consult-codex"; chmod +x "$IDIR/consult-codex"
echo факти > "$IDIR/research.md"; echo план > "$IDIR/peer-claude.md"; echo патерни > "$IDIR/design.md"; echo continue > "$IDIR/.relation"
LONG="$(python3 -c 'print("ПОЧАТОК журнал " + "рядок журналу\n" * 3000 + " КІНЕЦЬ")')"
he 700 "$(brief "Найстаріше: сьоме з кінця")"
he 600 "$(brief "Дальше ничего делать не надо, тут пока стоп")"
he 500 "$(brief "Ось журнал: $LONG")"
he 400 "В чем проблема, что упало?"
jq -nc '{type:"user", origin:{kind:"human"}, message:{role:"user", content:[{type:"text", text:"Глянь на знімок"}, {type:"image", source:{}}]}}' | record 350
he 300 "$(brief "[ЗАВЕРШЕННЯ] — цей розділ додай у документ
і другий рядок")"
he 100 "$(brief "Подтверждаю, это был я")"
jq -nc '{type:"user", origin:{kind:"task-notification"}, message:{role:"user", content:"<task-notification> СПОВІЩЕННЯ"}}' | record 50
jq -nc --arg t "$THREAD" '{thread_id:$t, text:"Уточнення посеред роботи\nз двох рядків", at:"2026-12-25T09:00:00+0200"}, {thread_id:"інша", text:"ЧУЖА РОЗМОВА", at:"2026-12-25T09:00:00+0200"}' > "$(stop_followups_file "$IDIR")"
declare_was 0 succeeded_changes "готово"
stop >/dev/null
TURNS="$(sed -n '/^RECENT HUMAN TURNS/,/^STEP 0/p' "$CALLED" 2>/dev/null)"
has(){ printf '%s' "$TURNS" | grep -qF -- "$1"; }
check "the confirmation is there"             'has "Подтверждаю, это был я"'
check "and the «stop» it answers"             'has "Дальше ничего делать не надо, тут пока стоп"'
check "and the short question between"        'has "В чем проблема, что упало?"'
check "and the words sent with a picture"     'has "Глянь на знімок"'
check "a heading of his own is not taken for the engine's" 'has "[ЗАВЕРШЕННЯ] — цей розділ додай у документ" && has "і другий рядок"'
check "the long one is cut by itself, its beginning and end kept" 'has "ПОЧАТОК журнал" && has "КІНЕЦЬ" && has "пропущено"'
check "six messages, in order, each with its time" '[ "$(printf "%s" "$TURNS" | sed "/follow-ups/,\$d" | grep -cE "^\[20[0-9-]+ [0-9:]+\]$")" = 6 ] && ! has "сьоме з кінця" && [ "$(printf "%s" "$TURNS" | grep -n "пока стоп" | cut -d: -f1)" -lt "$(printf "%s" "$TURNS" | grep -n "Подтверждаю" | cut -d: -f1)" ]'
check "nothing of the briefs around them"     '! has "report-outcome" && ! has "[LANGUAGE]" && ! has "[ДОКАЗ]" && ! has "[ПРОДОВЖЕННЯ]" && ! has "[РЕСЕРЧ]" && ! has "consult-codex" && ! has "pasted_content" && ! has "Працюй за стандартами"'
check "no notification among them"            '! has "СПОВІЩЕННЯ"'
check "what was handed over mid-work: whole, timed, of this conversation only" 'has "Уточнення посеред роботи" && has "з двох рядків" && ! has "ЧУЖА РОЗМОВА"'
he 10 "$(busy_chat_context '[{"text":"Так, роби"}]' "$IDIR" after)"
SAID="$(python3 "$WORDS" turns "$TR")"
check "a message typed at an idle worker in Busy Chat is his words alone" 'printf "%s" "$SAID" | grep -qx "«Так, роби»" && ! printf "%s" "$SAID" | grep -q "Дай йому коротку"'
check "nothing readable: nothing said, no failure" '[ -z "$(python3 "$WORDS" turns /nonexistent)" ] && [ -z "$(python3 "$WORDS" last /nonexistent)" ] && python3 "$WORDS" last /nonexistent'

echo "===== the reviewer stops the work: its reason is the one shown ====="
mkcase; mkdir -p "$IDIR/reports"
jq -nc '{state:"BLOCKED", disposition:"needs-user", findings:"worker declared: needs_input"}' > "$RJ"
declare_was 0 succeeded_changes "готово"
FAKE_STATE=BLOCKED stop >/dev/null
check "BLOCKED is written with the reviewer's words" '[ "$(state)" = needs-user ] && [ "$(jq -r .state "$RJ")" = BLOCKED ] && jq -r .findings "$RJ" | grep -q "Потрібен ключ до тестового сервера"'
mkcase; mkdir -p "$IDIR/reports"
jq -nc '{state:"BLOCKED", disposition:"needs-user", findings:"worker declared: needs_input"}' > "$RJ"
for _ in 1 2 3 4 5 6; do
  [ "$(state)" = needs-user ] && break
  echo "more $RANDOM" >> "$PROJ/a.txt"; git -C "$PROJ" commit -qam more; declare_was 0 succeeded_changes "готово $RANDOM"
  FAKE_STATE=HANDOFF SUPERVISOR_MAX_ROUNDS=2 stop >/dev/null
done
check "a turn handed back again and again: the same" '[ "$(state)" = needs-user ] && [ "$(jq -r .state "$RJ")" = HANDOFF ] && jq -r .findings "$RJ" | grep -q "Доробити другий екран"'

echo; echo "director-words: pass=$pass fail=$fail"
[ "$fail" = 0 ]
