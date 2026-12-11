#!/bin/bash
# The director's words reach a busy worker at its next stop (stop_followup_head, the review gate,
# pipeline-deliver.sh with SUPERVISOR_DELIVER_TO_FILE):
#   • a follow-up to the current task is prepared by the usual pipeline and handed over as the stop's
#     reason, before any review against the old instruction — in an ordinary run and in a long
#     project alike; its envelope is gone, it is marked delivered, the old outcome is set aside
#   • the next review is told about it, though Stop-hook feedback is left out of the human turns
#   • a new task is never mixed in: it stays queued, and stops the follow-ups behind it
#   • a message taken back, one for another run or thread, or a pipeline already at work: left to
#     the pump, untouched
#   • a long project yields to a waiting new task at the end of the piece instead of the next one
#   • the pipeline does not prepare a message whose envelope left the queue while it waited
# Tenders automation, 5 Nov: a scope change waited 3 h 26 min, its follow-up 7 h 27 min, because the
# gate kept the long project's turn going from piece to piece.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
. "$ROOT/bin/lib/pieces.sh"
GATE="$ROOT/hooks/review-gate.sh"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true" SUPERVISOR_CLAUDE_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$(mktemp -d)"
# A real inject would type into tmux; any call to it here is a delivery that should not happen.
export SUPERVISOR_INJECT_CMD="$SUPERVISOR_STATE_DIR/inject-should-not-run"
printf '#!/bin/bash\necho typed >> "%s/typed"\nexit 0\n' "$SUPERVISOR_STATE_DIR" > "$SUPERVISOR_INJECT_CMD"; chmod +x "$SUPERVISOR_INJECT_CMD"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

FAKE="$(mktemp -d)"; CALLED="$FAKE/called"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi   # the engine sends prompts on stdin
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "PLAN COVERAGE CHECK"; then
  printf '%s\n' "${@: -1}" > "$(dirname "$0")/coverage-prompt"
  printf '%s\n' "${FAKE_COVERAGE:-COVERAGE: COMPLETE}"; exit 0
fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  printf '%s\n' "${@: -1}" > "$CALLED"
  [ -n "${FAKE_DURING:-}" ] && bash -c "$FAKE_DURING" >/dev/null 2>&1   # something that happens while the review runs
  echo "STATE: COMPLETE"; echo "VERDICT: PASS"; exit 0
fi
echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"; export CALLED
TR="$(mktemp)"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"роблю шматок"}]}}' > "$TR"
REPOS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$FAKE" "$TR" "$CODEX_SESSIONS_DIR" ${REPOS[@]+"${REPOS[@]}"}; }
trap cleanup EXIT

THREAD="thread-tenders"
piece(){ ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" "$@" ); }
mkcase(){   # [long] — a long project with a piece open
  RID="stop-run-$RANDOM$RANDOM"
  PROJ="$(mktemp -d)"; REPOS+=("$PROJ")
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t \
      && mkdir src && echo base > src/a.ts && git add -A && git commit -qm init >/dev/null )
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR/dispatches"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "night-$RID" > "$IDIR/session"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  jq -nc --arg t "$THREAD" --arg task "${TASK_TEXT:-Тендери: таблиця}" '{id:"D-1", at:"2026-11-05T19:00:00Z", task:$task, thread_id:$t}' > "$IDIR/dispatch.json"
  if [ "${1:-}" = long ]; then
    piece plan "Документи" "Рішення" >/dev/null
    piece start -- "документи видно" >/dev/null
  fi
  echo "work $RANDOM" >> "$PROJ/src/a.ts"; git -C "$PROJ" commit -qam work
  jq -nc --arg r "$RID" --arg n "$RANDOM" '{result:"succeeded_changes", summary:("готово " + $n), run_id:$r, ts:"2026-11-05 21:00"}' > "$IDIR/outcome.json"
}
envelope(){   # $1=seq $2=message id $3=relation $4=text [$5=thread] [$6=run id]
  jq -nc --arg s "$1" --arg id "$2" --arg rel "$3" --arg m "$4" --arg t "${5:-$THREAD}" --arg rid "${6:-$RID}" \
    '{seq:$s, at:"2026-11-05T21:54:00Z", pipeline:"plain", intent:"conversation", message:$m,
      relation:$rel, revision:2, thread_id:$t, message_id:$id, run_id:$rid}' > "$(pending_dir "$IDIR")/$1-$2.json"
}
rungate(){
  rm -f "$CALLED"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
reason(){ printf '%s' "$1" | jq -r '.reason // empty' 2>/dev/null; }
queued(){ ls "$(pending_dir "$IDIR")" 2>/dev/null | grep -c '\.json$'; }

echo "===== an ordinary run: a follow-up arrives at the first stop, prepared, before any review ====="
mkcase
envelope 00000007 msg-usd continue "Ціни в доларах і сортування колонок"
out="$(rungate s1)"
check "the stop is blocked with his words"   'reason "$out" | grep -q "Ціни в доларах і сортування колонок"'
check "prepared by the pipeline (composed)"  '[ -s "$(ls -d "$IDIR"/messages/*msg-usd*/ 2>/dev/null | head -1)composed.txt" ]'
check "no review against the old task"       '[ ! -f "$CALLED" ]'
check "nothing typed into the pane"          '[ ! -e "$SUPERVISOR_STATE_DIR/typed" ]'
check "the envelope is gone"                 '[ "$(queued)" = 0 ]'
check "marked delivered"                     'was_delivered "$IDIR" msg-usd'
check "the dispatch is now this follow-up"   '[ "$(jq -r .message_id "$IDIR/dispatch.json")" = msg-usd ] && [ "$(jq -r .relation "$IDIR/dispatch.json")" = continue ]'
check "the old outcome no longer stands"     '[ ! -e "$IDIR/outcome.json" ] && [ -s "$IDIR/outcome.before-followup.json" ]'
check "locks released"                       '[ ! -d "$IDIR/pipeline.lock" ] && [ ! -d "$IDIR/delivery.lock" ]'
check "the run view says it was delivered"   'grep -q "\"delivered\"" "$IDIR/run-events.jsonl"'

echo "===== the next review is told about it ====="
echo "more $RANDOM" >> "$PROJ/src/a.ts"; git -C "$PROJ" commit -qam usd
jq -nc --arg r "$RID" '{result:"succeeded_changes", summary:"долари й сортування", run_id:$r, ts:"2026-11-05 22:30"}' > "$IDIR/outcome.json"
rungate s2 >/dev/null
check "reviewed"                             '[ -f "$CALLED" ]'
check "the prompt carries the follow-up"     'grep -q "Ціни в доларах і сортування колонок" "$CALLED"'

echo "===== a long project: the same, at the stop between rounds ====="
mkcase long
envelope 00000008 msg-long continue "Колонки сортувати за датою"
out="$(rungate s1l)"
check "handed over in a long project too"    'reason "$out" | grep -q "Колонки сортувати за датою" && was_delivered "$IDIR" msg-long'
check "the plan is kept (a follow-up)"       '[ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json" 2>/dev/null)" = open ]'
# …and the plan is named to the worker with the message, which is kept with it for the plan's end
# (10 Dec: «work through the whole list all night» arrived as a follow-up, the plan stayed three
# pieces, and the run closed when the third was accepted).
check "the brief names the plan and what is left" 'reason "$out" | grep -q "відкритий план довгого проєкту (лишилось 2: «Документи», «Рішення»)" && reason "$out" | grep -q "piece plan"'
check "the message is kept with the plan"    '[ "$(jq -r ".followups[0].id" "$IDIR/pieces.json")" = msg-long ] && jq -r ".followups[0].text" "$IDIR/pieces.json" | grep -q "Колонки сортувати"'
redeclare(){ jq -nc --arg r "$RID" --arg n "$RANDOM$RANDOM" '{result:"succeeded_changes", summary:("готово " + $n), run_id:$r, ts:"2026-11-05 22:00"}' > "$IDIR/outcome.json"; }
redeclare; out="$(rungate s2l)"
check "the first piece passes, on to the second" 'reason "$out" | grep -q "Наступний за планом: «Рішення»"'
piece start -- "рішення видно" >/dev/null
echo "work $RANDOM" >> "$PROJ/src/a.ts"; git -C "$PROJ" commit -qam decisions; redeclare
out="$(rungate s3l)"
check "the last piece passes and the run stays open" '[ "$(jq -r ".pieces[1].state" "$IDIR/pieces.json")" = accepted ] && [ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
check "the worker is shown his message again" 'reason "$out" | grep -q "директор написав" && reason "$out" | grep -q "Колонки сортувати за датою"'
check "nothing in the journal says it ended" '! grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" 2>/dev/null | grep -q "\"slug\":\"$(basename "$IDIR")\""'
# A newer message while the plan's end waits: handed over first, and the end still waits for a word.
redeclare
rm -f "$(run_reports_dir "$(slug_for "$PROJ")")/review.json"    # the last piece's own record, rightly a pass
envelope 00000009 msg-late continue "І ще експорт у CSV"
out="$(rungate s4l)"
check "no record of acceptance for the superseded outcome: neither done nor review.json" '[ ! -s "$IDIR/done" ] && ! jq -e ".disposition == \"passed\"" "$(run_reports_dir "$(slug_for "$PROJ")")/review.json" >/dev/null 2>&1'
check "the outcome declared before it does not close the run" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && [ ! -e "$IDIR/outcome.json" ]'
check "a later follow-up is handed over before the plan closes" 'reason "$out" | grep -q "І ще експорт у CSV" && reason "$out" | grep -q "План довгого проєкту вичерпано"'
check "and is kept with the plan too"        '[ "$(jq ".followups | length" "$IDIR/pieces.json")" = 2 ]'
out="$(rungate s5l)"; out="$(rungate s6l)"
check "silent stops after it park the run for him, not pass it" '[ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ]'
redeclare; rm -f "$IDIR/done"; out="$(rungate s7l)"
check "a declaration made after his message closes it" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== a new task is not mixed in, and stops the follow-ups behind it ====="
mkcase
envelope 00000001 msg-b new "Нова задача: перероби дизайн"
envelope 00000002 msg-c continue "до нової задачі"
out="$(rungate s3)"
check "not handed over at the stop"          '! was_delivered "$IDIR" msg-b && ! was_delivered "$IDIR" msg-c && [ "$(queued)" = 2 ]'
check "the stop is reviewed as usual"        '[ -f "$CALLED" ]'

echo "===== taken back, another run, another thread: left to the pump ====="
mkcase
envelope 00000001 msg-x continue "передумав"
cancel_message "$IDIR" msg-x
rungate s5 >/dev/null
check "a cancelled one is not delivered"     '! was_delivered "$IDIR" msg-x && [ "$(queued)" = 1 ]'
mkcase
envelope 00000001 msg-y continue "для іншого прогону" "$THREAD" "another-run"
rungate s6 >/dev/null
check "another run's one is not delivered"   '! was_delivered "$IDIR" msg-y'
mkcase
envelope 00000001 msg-z continue "інша нитка" "thread-other"
rungate s7 >/dev/null
check "another thread's one is not delivered" '! was_delivered "$IDIR" msg-z'

echo "===== the pipeline is already at work: hands off, no waiting ====="
mkcase
envelope 00000001 msg-l continue "поки пайплайн тримає замок"
mkdir -p "$IDIR/pipeline.lock"; sleep 300 & holder=$!; printf '%s\n' "$holder" > "$IDIR/pipeline.lock/pid"
t0=$(date +%s); rungate s8 >/dev/null; t1=$(date +%s)
check "not delivered while the lock is held" '! was_delivered "$IDIR" msg-l && [ "$(queued)" = 1 ]'
check "the stop did not wait for the lock"   '[ $((t1 - t0)) -lt 20 ]'
check "and the holder's lock is untouched"   '[ "$(cat "$IDIR/pipeline.lock/pid")" = "$holder" ]'
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; rm -rf "$IDIR/pipeline.lock"

w(){ echo "work $RANDOM" >> "$PROJ/src/a.ts"; git -C "$PROJ" commit -qam "$1"; }
state_now(){ cat "$IDIR/done" 2>/dev/null; }
rj(){ RJ="$(run_reports_dir "$(slug_for "$PROJ")")/review.json"; }
run_said(){ jq -r 'select(.stage == "run") | .state' "$IDIR/run-events.jsonl" 2>/dev/null | grep -c "^$1$"; }   # what the app and its push read
terminals(){ grep '"kind":"terminal"' "$SUPERVISOR_STATE_DIR/decisions.jsonl" 2>/dev/null | grep -c "\"slug\":\"$(basename "$IDIR")\""; }

echo "===== a long project yields to a new task at the end of the piece ====="
mkcase long; rj
envelope 00000009 msg-scope new "Нова задача: автоматичний go/no-go"
out="$(rungate s9)"
check "nothing says the run passed — its plan has a piece left: no done, no run event, no terminal" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ]'
check "the review record is the piece's"     '[ "$(jq -r .disposition "$RJ")" = piece-accepted ] && [ "$(jq -r .piece "$RJ")" = 1 ]'
check "the piece is accepted"                '[ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json")" = accepted ]'
check "the next piece is not opened"         '! reason "$out" | grep -q "Наступний за планом"'
check "the turn ends (no block)"             '[ -z "$(reason "$out")" ]'
check "his new task waits for the pump"      '[ "$(queued)" = 1 ]'

echo "===== one run, start to finish: «далі C і D» arrives mid-plan, and the run goes B → C → D by itself ====="
mkcase long; rj
envelope 00000021 msg-cd continue "Далі зроби ще Експорт і Друк"
out="$(rungate e1)"
check "his message is handed over at the stop"  'reason "$out" | grep -q "Далі зроби ще Експорт і Друк" && reason "$out" | grep -q "piece plan"'
piece plan "Експорт" "Друк" >/dev/null                     # the worker adds what he asked for
redeclare; out="$(rungate e2)"
check "A accepted, on to B"                     'reason "$out" | grep -q "Наступний за планом: «Рішення»"'
piece start -- "рішення видно" >/dev/null; w b; redeclare; out="$(rungate e3)"
check "B accepted — and the run goes on to C, nobody asked" 'reason "$out" | grep -q "Наступний за планом: «Експорт»" && [ -z "$(state_now)" ]'
piece start -- "експорт працює" >/dev/null; w c; redeclare; out="$(rungate e4)"
check "C accepted, on to D"                     'reason "$out" | grep -q "Наступний за планом: «Друк»" && [ -z "$(state_now)" ]'
piece start -- "друк працює" >/dev/null; w d; redeclare; out="$(rungate e5)"
check "D accepted: the worker is asked to hold it against the task, his words quoted" 'reason "$out" | grep -q "це був останній у плані" && reason "$out" | grep -q "Далі зроби ще Експорт і Друк"'
check "nothing has said passed so far: no done, no run event, no terminal" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ]'
redeclare; out="$(rungate e6)"
check "the whole task's outcome closes it"      '[ "$(state_now)" = passed ] && [ -z "$(reason "$out")" ]'
check "the reviewer was asked whether the plan covers the task, with his message" 'grep -q "Тендери: таблиця" "$FAKE/coverage-prompt" && grep -q "Далі зроби ще Експорт і Друк" "$FAKE/coverage-prompt" && grep -q "4. Друк" "$FAKE/coverage-prompt"'
check "the review record is the run's now: passed, as done says — what the app's Accept reads" '[ "$(jq -r .disposition "$RJ")" = passed ] && [ "$(jq -r .verdict "$RJ")" = PASS ] && [ "$(jq -r ".piece // empty" "$RJ")" = "" ]'
check "and only now is it said, once"           '[ "$(run_said passed)" = 1 ] && [ "$(terminals)" = 1 ]'

echo "===== the same when the task named C and D from the start and the plan left them out ====="
TASK_TEXT="Тендери: Документи, Рішення, а далі Експорт і Друк" mkcase long; rj
redeclare; rungate o1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; out="$(rungate o2)"
check "the plan's last piece does not pass the run" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && reason "$out" | grep -q "Звір зроблене з задачею"'
check "the record of that review is the piece's, not the run's" '[ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
# The worker says the whole task is done right there. The reviewer holds the plan against the task.
MISSING="$(printf 'COVERAGE: MISSING\n- «Експорт»: у плані немає\n- «Друк»: у плані немає')"
redeclare; out="$(FAKE_COVERAGE="$MISSING" rungate o2b)"
check "a premature «done» after B closes nothing: no done, no run event, no terminal" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
check "the reviewer read the task as the brief gave it" 'grep -q "а далі Експорт і Друк" "$FAKE/coverage-prompt"'
check "the worker is told what is missing"    'reason "$out" | grep -q "«Експорт»: у плані немає" && reason "$out" | grep -q "piece plan"'
check "and that declaration is set aside"     '[ ! -e "$IDIR/outcome.json" ]'
redeclare; out="$(FAKE_COVERAGE="$MISSING" rungate o2c)"
check "said again with nothing planned: it goes to the director, with the reason, not passed" '[ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "план не покрив" && jq -r .findings "$RJ" | grep -q "Друк"'
rm -f "$IDIR/done" "$IDIR/done-digest"
piece plan "Експорт" "Друк" >/dev/null                      # the worker plans what the plan left out
out="$(rungate o3)"
check "with pieces planned again the plan goes on" 'reason "$out" | grep -q "«Експорт»" && [ -z "$(state_now)" ]'
piece start -- "експорт працює" >/dev/null; w c; redeclare; out="$(rungate o4)"
check "C accepted, on to D, nothing said about the run" 'reason "$out" | grep -q "Наступний за планом: «Друк»" && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
piece start -- "друк працює" >/dev/null; w d; redeclare; out="$(rungate o5)"
check "D accepted, the plan ends again, still not passed" 'reason "$out" | grep -q "це був останній у плані" && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 1 ]'
redeclare; rungate o6 >/dev/null
check "passed only on the whole task's outcome, after D" '[ "$(state_now)" = passed ] && [ "$(run_said passed)" = 1 ] && [ "$(terminals)" = 2 ] && [ "$(jq -r .disposition "$RJ")" = passed ]'

echo "===== the record never says passed while a piece is being accepted ====="
# Sampled through the whole stop: a gate cut off right after the acceptance must leave no `passed`.
mkcase long; rj
redeclare
( while :; do jq -r '.disposition // empty' "$RJ" 2>/dev/null >> "$FAKE/seen"; done ) & sampler=$!
rungate i1 >/dev/null
kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null
check "the piece was accepted and the record was sampled" '[ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json")" = accepted ] && grep -q "^piece-accepted$" "$FAKE/seen"'
check "at no moment did it read passed"       '! grep -q "^passed$" "$FAKE/seen"'
rm -f "$FAKE/seen"

echo "===== a new task waiting when the LAST piece is accepted: the plan's end goes aside open ====="
mkcase long; rj
redeclare; rungate n1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare
envelope 00000022 msg-new new "Нова задача: звіт для ради"
out="$(rungate n2)"
check "the last piece is accepted and the turn ends for his task" '[ "$(jq -r ".pieces[1].state" "$IDIR/pieces.json")" = accepted ] && [ -z "$(reason "$out")" ] && [ "$(queued)" = 1 ]'
check "nothing says the run passed: no done, no run event, no terminal, no passed review record" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
check "the plan's end is not settled"           '[ -n "$(pieces_closing "$IDIR")" ]'
# What the new task's pipeline does (pipeline.sh): the plan and the checks of the task in hand go
# aside under its id, and the dispatch is replaced by the new one.
( cd "$PROJ" && IDIR="$IDIR" bash "$ROOT/bin/add-check.sh" "таблиця відкривається" -- true >/dev/null )
pieces_set_aside "$IDIR"
mv -f "$IDIR/checks.jsonl" "$IDIR/dispatches/D-1.checks.jsonl"
jq -nc --arg f "$IDIR/dispatches/D-1.checks.jsonl" '{dispatch_id:"D-2", file:$f}' > "$IDIR/checks-set-aside.json"
jq -nc --arg t "$THREAD" '{id:"D-2", at:"2026-11-05T23:00:00Z", task:"Нова задача: звіт для ради", thread_id:$t}' > "$IDIR/dispatch.json"
check "it goes aside with the plan"             '[ ! -e "$IDIR/pieces.json" ] && [ -s "$IDIR/dispatches/D-1.pieces.json" ]'
rm -f "$(pending_dir "$IDIR")"/*.json
resumed="$(piece resume)"                                   # after the new task, under its dispatch
check "the plan comes back knowing whose it is" '[ "$(jq -r .task.dispatch_id "$IDIR/pieces.json")" = D-1 ] && [ "$(jq -r .id "$IDIR/dispatch.json")" = D-2 ]'
check "with the checks registered for its task" 'jq -e "select(.criterion == \"таблиця відкривається\")" "$IDIR/checks.jsonl" >/dev/null && printf "%s" "$resumed" | grep -q "перевірки"'
check "brought back, it is still open"          '[ -n "$(pieces_closing "$IDIR")" ]'
out="$(rungate n3)"
check "a stop then asks for the whole task's outcome; the declaration in place is not it" 'reason "$out" | grep -q "прогін ще не закрито" && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ]'
check "held against the plan's own task, not the one that came last" 'reason "$out" | grep -q "Тендери: таблиця" && ! reason "$out" | grep -q "звіт для ради"'
redeclare; rungate n4 >/dev/null
check "and a declaration made after it closes the plan" '[ "$(state_now)" = passed ] && [ "$(run_said passed)" = 1 ]'
check "the reviewer compared it with the plan's task" 'grep -q "Тендери: таблиця" "$FAKE/coverage-prompt" && ! grep -q "звіт для ради" "$FAKE/coverage-prompt"'
check "and the record names the dispatch the plan was made for" '[ "$(jq -r .disposition "$RJ")" = passed ] && [ "$(jq -r .plan_dispatch_id "$RJ")" = D-1 ]'

echo "===== he writes while the last review runs, and the message is still in the queue ====="
# The pump does not deliver while a review is running, so the message waits as an envelope. The gate
# looked at the queue only when the stop began.
mkcase long; rj
redeclare; rungate q1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate q2 >/dev/null
check "the last piece's review record is the piece's" '[ "$(jq -r .disposition "$RJ")" = piece-accepted ] && [ "$(jq -r .piece "$RJ")" = 2 ]'
w after; redeclare                                          # work after the last piece: reviewed as usual
envelope 00000023 msg-mid continue "І ще підсумковий рядок"
mv "$(pending_dir "$IDIR")/00000023-msg-mid.json" "$FAKE/mid.json"
out="$(FAKE_DURING="cp '$FAKE/mid.json' '$(pending_dir "$IDIR")/00000023-msg-mid.json'" rungate q3)"
check "the review ran and his message came in meanwhile" '[ -f "$CALLED" ] && [ "$(queued)" = 1 ]'
check "no record of acceptance: neither done nor review.json nor a run event" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
check "the stop is let through for the message"  '[ -z "$(reason "$out")" ]'
out="$(rungate q4)"
check "it is handed over at the next stop"      'reason "$out" | grep -q "І ще підсумковий рядок" && [ "$(queued)" = 0 ] && [ -z "$(state_now)" ] && [ "$(jq -r .disposition "$RJ")" != passed ]'
w more; redeclare; rungate q5 >/dev/null
check "and the run closes on what was declared after it" '[ "$(state_now)" = passed ] && [ "$(run_said passed)" = 1 ] && [ "$(jq -r .disposition "$RJ")" = passed ]'

echo "===== the pipeline does not prepare what left the queue while it waited ====="
mkcase
envelope 00000004 msg-p continue "двічі не можна"
ENV="$(pending_dir "$IDIR")/00000004-msg-p.json"
mkdir -p "$IDIR/pipeline.lock"; sleep 300 & holder=$!; printf '%s\n' "$holder" > "$IDIR/pipeline.lock/pid"
( SUPERVISOR_PIPELINE_LOCK_WAIT=30 bash "$ROOT/bin/pipeline.sh" "$IDIR" "$ENV" >/dev/null 2>&1; echo $? > "$IDIR/pipe.rc" ) &
sleep 2
rm -f "$ENV"
kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; rm -rf "$IDIR/pipeline.lock"
for _ in $(seq 1 30); do [ -s "$IDIR/pipe.rc" ] && break; sleep 1; done
check "the pipeline stops with 8"            '[ "$(cat "$IDIR/pipe.rc" 2>/dev/null)" = 8 ]'
check "and wrote no dispatch over it"        '[ "$(jq -r .id "$IDIR/dispatch.json")" = D-1 ]'

echo
echo "stop delivery: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
