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
  if [ -n "${FAKE_COVERAGE_WANTS:-}" ]; then   # covered only when the work after the last piece names it
    _work="$(printf '%s\n' "${@: -1}" | sed -n '/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p')"
    _missing=""; IFS='|' read -ra _wants <<< "$FAKE_COVERAGE_WANTS"
    for _w in "${_wants[@]}"; do printf '%s\n' "$_work" | grep -q -- "- ${_w}\$" || _missing="$_missing
- «${_w}»: ні в шматках, ні після них"; done
    if [ -z "$_missing" ]; then echo "COVERAGE: COMPLETE"; else printf 'COVERAGE: MISSING%s\n' "$_missing"; fi
    exit 0
  fi
  if [ -n "${FAKE_COVERAGE_READS:-}" ]; then   # a reviewer that reads: what the task or a message asks for must be in the work
    _said="$(printf '%s\n' "${@: -1}" | sed -n '/^THE TASK:/,/^THE ACCEPTED PIECES/p')"
    _work="$(printf '%s\n' "${@: -1}" | sed -n '/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p')"
    if printf '%s\n' "$_said" | grep -q -- "$FAKE_COVERAGE_READS" && ! printf '%s\n' "$_work" | grep -q -- "- ${FAKE_COVERAGE_READS}\$"; then
      printf 'COVERAGE: MISSING\n- «%s»: ні в шматках, ні після них\n' "$FAKE_COVERAGE_READS"
    else echo "COVERAGE: COMPLETE"; fi
    exit 0
  fi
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
check "the verdict names the task's dispatches: the first message's and the follow-up's" '[ "$(tr "\n" " " < "$IDIR/done-dispatches")" = "D-1 $(jq -r .id "$IDIR/dispatch.json") " ]'
check "and the verdict and evidence are kept under each of them, the settled record under the last" '[ "$(jq -r .disposition "$IDIR/dispatches/D-1.review.json")" = "$(cat "$IDIR/done")" ] && [ "$(jq -r .disposition "$IDIR/dispatches/$(jq -r .id "$IDIR/dispatch.json").review.json")" = "$(cat "$IDIR/done")" ] && [ ! -e "$IDIR/dispatches/D-1.done" ] && [ -s "$IDIR/dispatches/$(jq -r .id "$IDIR/dispatch.json").done" ]'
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
addcheck(){ ( cd "$PROJ" && IDIR="$IDIR" bash "$ROOT/bin/add-check.sh" "$@" ) 2>&1; }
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
check "the review record says who it waits for" '[ "$(jq -r .disposition "$RJ")" = needs-user ]'
# The same premature «done» when the reviewer does not answer the question at all: not an answer.
reset_review_budget "$IDIR"; redeclare; out="$(FAKE_COVERAGE="(no verdict in this answer)" rungate o2d)"
check "no answer to the coverage question closes nothing either" '[ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "не відповів на звірку"'
# And when the worker changes a file after B that does neither C nor D, and declares success: the
# change gets its ordinary review, and the plan is still held against the task before any pass.
reset_review_budget "$IDIR"; w extra-not-c; redeclare; out="$(FAKE_COVERAGE="$MISSING" rungate o2e)"
check "the change was reviewed"               '[ -f "$CALLED" ]'
check "and its PASS is not the run's: the task is still not covered, and the worker is told what is missing" 'reason "$out" | grep -q "«Друк»: у плані немає" && [ "$(state_now)" != passed ] && [ "$(terminals)" = 2 ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" != passed ]'
rm -f "$IDIR/done" "$IDIR/done-digest"
piece plan "Експорт" "Друк" >/dev/null                      # the worker plans what the plan left out
out="$(rungate o3)"
check "with pieces planned again the plan goes on" 'reason "$out" | grep -q "«Експорт»" && [ -z "$(state_now)" ]'
piece start -- "експорт працює" >/dev/null; w c; redeclare; out="$(rungate o4)"
check "C accepted, on to D, nothing said about the run" 'reason "$out" | grep -q "Наступний за планом: «Друк»" && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
piece start -- "друк працює" >/dev/null; w d; redeclare; out="$(rungate o5)"
check "D accepted, the plan ends again, still not passed" 'reason "$out" | grep -q "це був останній у плані" && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 2 ]'
redeclare; rungate o6 >/dev/null
check "passed only on the whole task's outcome, after D" '[ "$(state_now)" = passed ] && [ "$(run_said passed)" = 1 ] && [ "$(terminals)" = 3 ] && [ "$(jq -r .disposition "$RJ")" = passed ]'

echo "===== SUPERVISOR_PLAN_COVERAGE=0: the reviewer is not asked, the declaration closes the plan ====="
mkcase long; rj
redeclare; rungate c1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate c2 >/dev/null
rm -f "$FAKE/coverage-prompt"
redeclare; SUPERVISOR_PLAN_COVERAGE=0 FAKE_COVERAGE="(no verdict in this answer)" rungate c3 >/dev/null
check "switched off: the plan closes on the whole task's outcome, and nobody was asked" '[ "$(state_now)" = passed ] && [ "$(jq -r .disposition "$RJ")" = passed ] && [ ! -e "$FAKE/coverage-prompt" ]'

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

echo "===== a stop cut off right after the last piece's acceptance is written ====="
# The gate runs in a process group of its own; a jq put in front of the real one kills that group
# the first time it sees the last piece accepted on disk — the gate's next step after the write.
# (exec with the program named apart: this checkout's path has a space, and perl hands a single
# argument with one to a shell.)
mkcase long; rj
redeclare; rungate k1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare
REAL_JQ="$(command -v jq)"
cat > "$FAKE/jq" <<EOF
#!/bin/bash
if [ -e "$FAKE/cut" ] && "$REAL_JQ" -e '(.closing // null) != null and ([.pieces[] | select(.state == "accepted")] | length) == 2' "$IDIR/pieces.json" >/dev/null 2>&1; then
  rm -f "$FAKE/cut"; : > "$FAKE/was-cut"
  kill -9 -- -\$(ps -o pgid= -p \$\$ | tr -d ' ')
fi
exec "$REAL_JQ" "\$@"
EOF
chmod +x "$FAKE/jq"; : > "$FAKE/cut"
printf '{"session_id":"k2","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$PROJ" > "$FAKE/stdin.json"
{ ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" perl -e 'setpgrp(0,0); exec { $ARGV[0] } @ARGV' "$GATE" < "$FAKE/stdin.json" >/dev/null 2>&1; } 2>/dev/null
rm -f "$FAKE/jq"
accepted_at="$(jq -r '.pieces[1].accepted_at // .pieces[1].accepted // empty' "$IDIR/pieces.json")"
check "the stop was cut off, after the acceptance was written" '[ -e "$FAKE/was-cut" ] && [ "$(jq -r ".pieces[1].state" "$IDIR/pieces.json")" = accepted ] && [ -n "$(pieces_closing "$IDIR")" ]'
check "what it left says nothing of a passed run" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
out="$(rungate k3)"                                         # the next stop, nothing new declared
check "the next stop asks for the whole task's outcome" 'reason "$out" | grep -q "прогін ще не закрито"'
check "the piece is accepted once, as it was"  '[ "$(jq "[.pieces[] | select(.state == \"accepted\")] | length" "$IDIR/pieces.json")" = 2 ] && [ "$(jq -r ".pieces[1].accepted_at // .pieces[1].accepted // empty" "$IDIR/pieces.json")" = "$accepted_at" ] && [ ! -f "$CALLED" ]'
check "and the run is still open"              '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
redeclare; rungate k4 >/dev/null
check "closed by the whole task's outcome, both records agreeing" '[ "$(state_now)" = passed ] && [ "$(jq -r .disposition "$RJ")" = passed ] && [ "$(run_said passed)" = 1 ]'
rm -f "$FAKE/was-cut" "$FAKE/stdin.json"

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
addcheck "таблиця відкривається" -- true >/dev/null
pieces_set_aside "$IDIR"
mv -f "$IDIR/checks.jsonl" "$IDIR/dispatches/D-1.checks.jsonl"
jq -nc --arg f "$IDIR/dispatches/D-1.checks.jsonl" '{dispatch_id:"D-2", file:$f}' > "$IDIR/checks-set-aside.json"
jq -nc --arg t "$THREAD" '{id:"D-2", at:"2026-11-05T23:00:00Z", task:"Нова задача: звіт для ради", thread_id:$t}' > "$IDIR/dispatch.json"
check "it goes aside with the plan"             '[ ! -e "$IDIR/pieces.json" ] && [ -s "$IDIR/dispatches/D-1.pieces.json" ]'
rm -f "$(pending_dir "$IDIR")"/*.json
# First, the same resume when the plan's checks cannot be put in place (the rename fails): the
# checks in force stay as they were, and the plan's are still where --restore-all finds them.
cp -R "$IDIR" "$FAKE/idir-before"
addcheck "звіт зібрано" -- true >/dev/null
mkdir -p "$FAKE/nomv"; printf '#!/bin/bash\n[ "${@: -1}" = "%s/checks.jsonl" ] && exit 1\nexec /bin/mv "$@"\n' "$IDIR" > "$FAKE/nomv/mv"; chmod +x "$FAKE/nomv/mv"
said="$(PATH="$FAKE/nomv:$PATH" piece resume 2>&1)"
check "a resume that cannot bring the checks back says so, with the way to do it" 'printf "%s" "$said" | grep -q "add-check --restore-all" && ! printf "%s" "$said" | grep -q "знову чинні"'
check "the checks in force are still the ones of the task in hand" '[ "$(jq -r .criterion "$IDIR/checks.jsonl" | tr "\n" "|")" = "звіт зібрано|" ]'
check "and the plan's are where they were, to be brought back" '[ -s "$IDIR/dispatches/D-1.checks.jsonl" ] && addcheck --restore-all >/dev/null && jq -e "select(.criterion == \"таблиця відкривається\")" "$IDIR/checks.jsonl" >/dev/null'
rm -rf "$IDIR" "$FAKE/nomv"; mv "$FAKE/idir-before" "$IDIR"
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
check "the end is written for that dispatch, in its record and in the journal" '[ "$(cat "$IDIR/dispatches/D-1.done")" = passed ] && [ ! -e "$IDIR/dispatches/D-2.done" ] && [ "$(grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .plan_dispatch_id)" = D-1 ]'

echo "===== two tasks through the real delivery, each with its own check: the plan ends as its own task ====="
# Both tasks go through bin/pipeline.sh, as the pump sends them (the prompt to a file instead of the
# pane): the second one's dispatch replaces the first, whose plan and checks go aside. Each task
# registers a check that leaves a mark, and the stops that settle them run the verifier for real.
deliver(){   # $1=seq $2=message id [$3=text] — a new task, through the pipeline
  [ -s "$(pending_dir "$IDIR")/$1-$2.json" ] || envelope "$1" "$2" new "$3"
  SUPERVISOR_DELIVER_TO_FILE="$FAKE/delivered-$2" bash "$ROOT/bin/pipeline.sh" "$IDIR" "$(pending_dir "$IDIR")/$1-$2.json" >/dev/null 2>&1
  rm -f "$(pending_dir "$IDIR")/$1-$2.json"
}
vgate(){   # a stop with the verifier on: the registered checks are run
  rm -f "$CALLED"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
last_run_event(){ jq -c 'select(.stage == "run")' "$IDIR/run-events.jsonl" | tail -1; }
mkcase; rj; rm -f "$IDIR/outcome.json"
deliver 00000031 msg-t1 "Тендери: таблиця і рішення"
D1="$(jq -r .id "$IDIR/dispatch.json")"
check "the first task is delivered: the dispatch in hand is its own" '[ -n "$D1" ] && [ "$D1" != D-1 ] && [ "$(jq -r .message_id "$IDIR/dispatch.json")" = msg-t1 ] && [ -s "$FAKE/delivered-msg-t1" ]'
addcheck "таблиця відкривається" -- touch "$FAKE/ran-t1" >/dev/null
piece plan "Документи" "Рішення" >/dev/null; piece start -- "документи видно" >/dev/null; w a; redeclare; rungate t1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare
envelope 00000032 msg-t2 new "Нова задача: звіт для ради"
out="$(rungate t2)"
check "the last piece is accepted and the turn ends for the task that waits" '[ "$(jq -r ".pieces[1].state" "$IDIR/pieces.json")" = accepted ] && [ -z "$(reason "$out")" ] && [ -z "$(state_now)" ] && [ "$(jq -r .task.dispatch_id "$IDIR/pieces.json")" = "$D1" ]'
deliver 00000032 msg-t2
D2="$(jq -r .id "$IDIR/dispatch.json")"
check "the second task took the run; the first one's plan and checks are aside under its id" '[ -n "$D2" ] && [ "$D2" != "$D1" ] && [ ! -e "$IDIR/pieces.json" ] && [ -s "$IDIR/dispatches/$D1.pieces.json" ] && [ ! -s "$IDIR/checks.jsonl" ] && jq -e "select(.criterion == \"таблиця відкривається\")" "$IDIR/dispatches/$D1.checks.jsonl" >/dev/null'
addcheck "звіт зібрано" -- touch "$FAKE/ran-t2" >/dev/null
w report; redeclare; vgate t3 >/dev/null
check "the second task is reviewed and settled as itself, by its own check" '[ -f "$CALLED" ] && [ "$(state_now)" = passed ] && [ "$(cat "$IDIR/dispatches/$D2.done" 2>/dev/null)" = passed ] && [ ! -e "$IDIR/dispatches/$D1.done" ] && [ -e "$FAKE/ran-t2" ] && [ ! -e "$FAKE/ran-t1" ]'
check "its verdict and evidence are kept under its own id" '[ "$(jq -r .disposition "$IDIR/dispatches/$D2.review.json")" = passed ] && [ "$(jq -r .head_sha "$IDIR/dispatches/$D2.evidence.json")" = "$(git -C "$PROJ" rev-parse HEAD)" ]'
check "the run's verdict says it is the second task's, not the first's" '[ "$(tr "\n" " " < "$IDIR/done-dispatches")" = "$D2 " ]'
check "its records name no plan"              '[ "$(jq -r ".plan_dispatch_id // empty" "$RJ")" = "" ] && [ "$(last_run_event | jq -r ".plan_dispatch_id // empty")" = "" ] && [ "$(last_run_event | jq -r .dispatch_id)" = "$D2" ]'
d2_done="$(ls -l "$IDIR/dispatches/$D2.done")"; rm -f "$FAKE/ran-t1" "$FAKE/ran-t2"
resumed="$(piece resume)"
check "the plan comes back with its own task's check in force" '[ "$(jq -r .task.dispatch_id "$IDIR/pieces.json")" = "$D1" ] && [ "$(jq -r .criterion "$IDIR/checks.jsonl" | tr "\n" "|")" = "таблиця відкривається|" ] && printf "%s" "$resumed" | grep -q "знову чинні"'
check "the second task's check is kept under its id, named by add-check --list" 'jq -e "select(.criterion == \"звіт зібрано\")" "$IDIR/dispatches/$D2.checks.jsonl" >/dev/null && addcheck --list | grep -q "звіт зібрано"'
out="$(rungate t4)"
check "a stop asks for the whole of the first task, in its words" 'reason "$out" | grep -q "прогін ще не закрито" && reason "$out" | grep -q "Тендери: таблиця і рішення" && ! reason "$out" | grep -q "звіт для ради" && [ -z "$(state_now)" ]'
redeclare; vgate t5 >/dev/null
check "the plan closes as the first task: its record, the review record, the journal and the run view name it" '[ "$(state_now)" = passed ] && [ "$(cat "$IDIR/dispatches/$D1.done" 2>/dev/null)" = passed ] && [ "$(jq -r .plan_dispatch_id "$RJ")" = "$D1" ] && [ "$(grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .plan_dispatch_id)" = "$D1" ] && [ "$(last_run_event | jq -r "[.state, .plan_dispatch_id] | join(\" \")")" = "passed $D1" ]'
check "and the verdict now says it is the first task's" 'grep -qxF "$D1" "$IDIR/done-dispatches" && ! grep -qxF "$D2" "$IDIR/done-dispatches"'
check "judged by the first task's check, not the second's" '[ -e "$FAKE/ran-t1" ] && [ ! -e "$FAKE/ran-t2" ]'
check "and was not shown the second task's commit as work done for the first" '! sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "report"'
check "the reviewer was asked about the first task only" 'grep -q "Тендери: таблиця і рішення" "$FAKE/coverage-prompt" && ! grep -q "звіт для ради" "$FAKE/coverage-prompt"'
check "and so are its own verdict and evidence, beside the plan's" '[ "$(jq -r "[.disposition, (.plan_dispatch_id // \"\")] | join(\" \")" "$IDIR/dispatches/$D2.review.json")" = "passed " ] && [ "$(jq -r "[.disposition, .plan_dispatch_id] | join(\" \")" "$IDIR/dispatches/$D1.review.json")" = "passed $D1" ] && [ -s "$IDIR/dispatches/$D2.evidence.json" ]'
check "the second task's result is as it was: its record untouched, its check still kept" '[ "$(cat "$IDIR/dispatches/$D2.done")" = passed ] && [ "$(ls -l "$IDIR/dispatches/$D2.done")" = "$d2_done" ] && jq -e "select(.criterion == \"звіт зібрано\")" "$IDIR/dispatches/$D2.checks.jsonl" >/dev/null'
rm -f "$FAKE"/ran-t* "$FAKE"/delivered-*

echo "===== the plan's task registered no check: the later task's check is not run for the plan ====="
mkcase; rj; rm -f "$IDIR/outcome.json"
deliver 00000041 msg-u1 "Тендери: таблиця і рішення"
D1="$(jq -r .id "$IDIR/dispatch.json")"
piece plan "Документи" "Рішення" >/dev/null; piece start -- "документи видно" >/dev/null; w a; redeclare; rungate u1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate u2 >/dev/null
deliver 00000042 msg-u2 "Нова задача: звіт для ради"
D2="$(jq -r .id "$IDIR/dispatch.json")"
addcheck "звіт зібрано" -- bash -c "echo ran >> '$FAKE/ran-u2'" >/dev/null
w report; redeclare; vgate u3 >/dev/null
check "the second task's check ran for the second task" '[ "$(state_now)" = passed ] && [ "$(cat "$IDIR/dispatches/$D2.done" 2>/dev/null)" = passed ] && [ "$(wc -l < "$FAKE/ran-u2" | tr -d " ")" -ge 1 ]'
ran_before="$(wc -l < "$FAKE/ran-u2" | tr -d ' ')"
resumed="$(piece resume)"
check "the plan comes back with no check in force: the later task's is set aside under its id" '[ ! -s "$IDIR/checks.jsonl" ] && jq -e "select(.criterion == \"звіт зібрано\")" "$IDIR/dispatches/$D2.checks.jsonl" >/dev/null && printf "%s" "$resumed" | grep -q "відкладено" && addcheck --list | grep -q "звіт зібрано"'
vgate u4 >/dev/null
redeclare; out="$(FAKE_COVERAGE_WANTS="Експорт і Друк" vgate u4b)"
check "the later task's commit does not count as the plan's work: the run stays open" '[ -z "$(state_now)" ] && reason "$out" | grep -q "«Експорт і Друк»" && ! sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "report"'
w "Експорт і Друк"; redeclare; FAKE_COVERAGE_WANTS="Експорт і Друк" vgate u5 >/dev/null
check "work done for the plan after it came back does" 'sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "Експорт і Друк"'
check "the plan closes as its own task" '[ "$(state_now)" = passed ] && [ "$(cat "$IDIR/dispatches/$D1.done" 2>/dev/null)" = passed ]'
check "and the later task's check was not run once for it" '[ "$(wc -l < "$FAKE/ran-u2" | tr -d " ")" = "$ran_before" ]'
rm -f "$FAKE"/ran-u* "$FAKE"/delivered-*

echo "===== work after the last piece: reviewed from that piece, verified from the run's base, and counted in the coverage question ====="
TASK_TEXT="Тендери: Документи, Рішення, а далі Експорт і Друк" mkcase long; rj
RUN_BASE="$(cat "$IDIR/base-sha")"
redeclare; vgate x1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; vgate x2 >/dev/null
w "щось стороннє"; redeclare; out="$(FAKE_COVERAGE_WANTS="Експорт і Друк" vgate x3)"
check "an unrelated change after B is reviewed and leaves the run open" '[ -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»"'
check "the reviewer was shown that work, by its commit" 'sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "щось стороннє" && sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "src/a.ts"'
w "Експорт і Друк"; redeclare; out="$(FAKE_COVERAGE_WANTS="Експорт і Друк" vgate x4)"
check "C and D done after B, reviewed, with a fresh outcome: the run closes" '[ -f "$CALLED" ] && [ "$(state_now)" = passed ] && [ "$(run_said passed)" = 1 ] && [ "$(jq -r .disposition "$RJ")" = passed ]'
check "the run's recorded base did not move to the last piece" '[ "$(cat "$IDIR/base-sha")" = "$RUN_BASE" ]'
check "and the evidence beside the pass is for that commit, from the run's base" '[ "$(jq -r .base_sha "$IDIR/evidence/x4/evidence.json")" = "$RUN_BASE" ] && [ "$(jq -r .head_sha "$IDIR/evidence/x4/evidence.json")" = "$(git -C "$PROJ" rev-parse HEAD)" ] && [ "$(jq -r .overall_status "$IDIR/dispatches/D-1.evidence.json")" != fail ]'

echo "===== a run over the director's uncommitted work: the coverage question is still shown the work after the last piece ====="
TASK_TEXT="Тендери: Документи, Рішення, а далі Експорт і Друк" mkcase long; rj
: > "$IDIR/base-snapshot"
redeclare; rungate y1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate y2 >/dev/null
w "Експорт і Друк"; redeclare; FAKE_COVERAGE_WANTS="Експорт і Друк" rungate y3 >/dev/null
check "C and D done after B close the plan there too" '[ -f "$CALLED" ] && [ "$(state_now)" = passed ] && sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "Експорт і Друк"'

echo "===== the plan brought back needs a decision while its piece is open: the settled task between keeps what it had ====="
mkcase; rj; rm -f "$IDIR/outcome.json"
deliver 00000051 msg-z1 "Тендери: документи, рішення і друк"
D1="$(jq -r .id "$IDIR/dispatch.json")"
piece plan "Документи" "Рішення" "Друк" >/dev/null; piece start -- "документи видно" >/dev/null; w a; redeclare; rungate z1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate z2 >/dev/null
deliver 00000052 msg-z2 "Нова задача: звіт для ради"
D2="$(jq -r .id "$IDIR/dispatch.json")"
addcheck "звіт зібрано" -- true >/dev/null
w report; redeclare; vgate z3 >/dev/null
second_head="$(git -C "$PROJ" rev-parse HEAD)"
check "the task between is settled, with its own verdict and evidence" '[ "$(cat "$IDIR/dispatches/$D2.done" 2>/dev/null)" = passed ] && [ "$(jq -r .disposition "$IDIR/dispatches/$D2.review.json")" = passed ] && [ "$(jq -r .head_sha "$IDIR/dispatches/$D2.evidence.json")" = "$second_head" ]'
d2_files="$(ls -l "$IDIR/dispatches/$D2.done" "$IDIR/dispatches/$D2.review.json" "$IDIR/dispatches/$D2.evidence.json")"
piece resume >/dev/null; piece start -- "друк працює" >/dev/null; w print-half
# The worker asks the director, with the real command: the declaration is the plan's task's.
( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/worker-outcome.sh" needs_input "який формат друку: A4 чи Letter?" ) >/dev/null 2>&1
check "the declaration is stamped with the plan's task, not the task between" '[ "$(jq -r .dispatch_id "$IDIR/outcome.json")" = "$D1" ] && [ "$(jq -r .id "$IDIR/dispatch.json")" = "$D2" ]'
check "and the event of that declaration carries the plan's task too" '[ "$(jq -c "select(.stage == \"outcome\" and .state == \"declared\")" "$IDIR/run-events.jsonl" | tail -1 | jq -r .dispatch_id)" = "$D1" ]'
out="$(rungate z4)"
check "the plan's task waits for the director, its piece still open" '[ "$(state_now)" = needs-user ] && [ "$(jq -r ".pieces[2].state" "$IDIR/pieces.json")" = open ] && [ "$(cat "$IDIR/dispatches/$D1.done" 2>/dev/null)" = needs-user ]'
check "the stop's events are the plan's task's" '[ "$(last_run_event | jq -r .dispatch_id)" = "$D1" ]'
check "the task between keeps its record, verdict and evidence, untouched" '[ "$(cat "$IDIR/dispatches/$D2.done")" = passed ] && [ "$(jq -r .disposition "$IDIR/dispatches/$D2.review.json")" = passed ] && [ "$(ls -l "$IDIR/dispatches/$D2.done" "$IDIR/dispatches/$D2.review.json" "$IDIR/dispatches/$D2.evidence.json")" = "$d2_files" ]'
# He answers: an ordinary follow-up, delivered at the stop by the real pipeline. It gets a dispatch
# id of its own, and the plan is still the first task's.
rm -f "$IDIR/done" "$IDIR/done-digest"
envelope 00000053 msg-z3 continue "Формат A4"
out="$(rungate z5)"
D3="$(jq -r .id "$IDIR/dispatch.json")"
check "his follow-up is handed over, under a dispatch of its own" 'reason "$out" | grep -q "Формат A4" && [ -n "$D3" ] && [ "$D3" != "$D2" ] && [ "$D3" != "$D1" ]'
check "the plan is still the first task's" '[ "$(pieces_foreign "$IDIR")" = "$D1" ]'
w print-a4
( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/worker-outcome.sh" needs_input "а поля які?" ) >/dev/null 2>&1
check "a declaration after it is the plan's task's again" '[ "$(jq -r .dispatch_id "$IDIR/outcome.json")" = "$D1" ]'
check "and its event, under neither the task between nor the follow-up" '[ "$(jq -c "select(.stage == \"outcome\" and .state == \"declared\")" "$IDIR/run-events.jsonl" | tail -1 | jq -r "[.dispatch_id, .note] | join(\" \")")" = "$D1 а поля які?" ]'
out="$(rungate z6)"
check "and so are the verdict and the stop's events: the follow-up has no settled record of its own, only the plan's verdict kept under it" '[ "$(state_now)" = needs-user ] && [ "$(cat "$IDIR/dispatches/$D1.done" 2>/dev/null)" = needs-user ] && [ ! -e "$IDIR/dispatches/$D3.done" ] && [ "$(jq -r .disposition "$IDIR/dispatches/$D3.review.json")" = needs-user ] && [ "$(last_run_event | jq -r .dispatch_id)" = "$D1" ]'
check "the verdict names the plan's task and his follow-up, not the task between" '[ "$(tr "\n" " " < "$IDIR/done-dispatches")" = "$D1 $D3 " ]'
check "the task between still keeps its record, verdict and evidence, untouched" '[ "$(cat "$IDIR/dispatches/$D2.done")" = passed ] && [ "$(jq -r .disposition "$IDIR/dispatches/$D2.review.json")" = passed ] && [ "$(jq -r .head_sha "$IDIR/dispatches/$D2.evidence.json")" = "$second_head" ] && [ "$(ls -l "$IDIR/dispatches/$D2.done" "$IDIR/dispatches/$D2.review.json" "$IDIR/dispatches/$D2.evidence.json")" = "$d2_files" ]'
rm -f "$FAKE"/delivered-*

echo "===== the plan did C, was interrupted by another task, came back and did D: both count, the other task's commit does not ====="
TASK_TEXT="Тендери: Документи, Рішення, а далі Експорт і Друк" mkcase; rj; rm -f "$IDIR/outcome.json"
deliver 00000061 msg-v1 "Тендери: Документи, Рішення, а далі Експорт і Друк"
D1="$(jq -r .id "$IDIR/dispatch.json")"
piece plan "Документи" "Рішення" >/dev/null; piece start -- "документи видно" >/dev/null; w a; redeclare; rungate v1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate v2 >/dev/null
w "Експорт"                                                # C, after the last piece, before the interruption
deliver 00000062 msg-v2 "Нова задача: звіт для ради"
D2="$(jq -r .id "$IDIR/dispatch.json")"
w "Друк чернетка для ради"; redeclare; rungate v3 >/dev/null   # the other task's commit, settled
check "the other task is settled" '[ "$(cat "$IDIR/dispatches/$D2.done" 2>/dev/null)" = passed ]'
piece resume >/dev/null; rungate v4 >/dev/null
redeclare; out="$(FAKE_COVERAGE_WANTS="Експорт|Друк" rungate v5)"
check "with D not done the plan stays open: the other task's commit cannot stand in for it" '[ -z "$(state_now)" ] && reason "$out" | grep -q "«Друк»" && ! reason "$out" | grep -q "«Експорт»"'
check "the reviewer was shown C from before the interruption, and not the other task's commit" 'sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q -- "- Експорт$" && ! sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "для ради"'
w "Друк"; redeclare; FAKE_COVERAGE_WANTS="Експорт|Друк" rungate v6 >/dev/null
check "C and D with a fresh outcome close the plan, as the first task" '[ "$(state_now)" = passed ] && [ "$(cat "$IDIR/dispatches/$D1.done" 2>/dev/null)" = passed ] && [ "$(cat "$IDIR/dispatches/$D2.done")" = passed ]'
check "the reviewer was shown both, from both stretches" 'sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q -- "- Експорт$" && sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q -- "- Друк$" && ! sed -n "/^WORK DONE AFTER THE LAST ACCEPTED PIECE/,/^THE WORKER/p" "$FAKE/coverage-prompt" | grep -q "для ради"'
rm -f "$FAKE"/delivered-*

echo "===== the plan's end is verified as a whole run, from the run's base ====="
# The evidence Bulava reads before «Прийняти» is the run's: the checks on the commit being accepted,
# measured from the run's base — not the last piece's, measured from where that piece began. A
# check that passed for each piece and fails for the whole closes nothing.
mkcase long; rj
RUN_BASE="$(cat "$IDIR/base-sha")"
addcheck "таблиця на місці" -- test ! -e "$FAKE/break" >/dev/null
redeclare; vgate v1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; vgate v2 >/dev/null
check "both pieces accepted with the verifier on; the evidence so far is the last piece's" '[ "$(jq "[.pieces[] | select(.state == \"accepted\")] | length" "$IDIR/pieces.json")" = 2 ] && [ "$(jq -r .base_sha "$IDIR/evidence/v2/evidence.json")" != "$RUN_BASE" ]'
: > "$FAKE/break"; redeclare; out="$(vgate v3)"
check "a whole run that does not verify closes nothing" '[ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
check "the worker is told which check failed, and that declaration is set aside" 'reason "$out" | grep -q "перевірки всього прогону" && reason "$out" | grep -q "таблиця на місці" && [ ! -e "$IDIR/outcome.json" ]'
redeclare; out="$(vgate v4)"
check "declared again with nothing fixed: it goes to the director with the reason, not passed" '[ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = needs-user ] && grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "перевірки всього прогону не проходять"'
reset_review_budget "$IDIR"; rm -f "$FAKE/break" "$IDIR/done" "$IDIR/done-digest"; redeclare; vgate v5 >/dev/null
check "fixed and declared: the run closes" '[ "$(state_now)" = passed ] && [ "$(jq -r .disposition "$RJ")" = passed ] && [ "$(jq -r .verify_status "$RJ")" = pass ]'
check "and its evidence is for the accepted commit, from the run's base" '[ "$(jq -r .base_sha "$IDIR/evidence/v5/evidence.json")" = "$RUN_BASE" ] && [ "$(jq -r .head_sha "$IDIR/evidence/v5/evidence.json")" = "$(git -C "$PROJ" rev-parse HEAD)" ] && [ "$(jq -r .overall_status "$IDIR/evidence/v5/evidence.json")" = pass ]'

echo "===== the coverage question is asked with the whole of his messages ====="
# What he asks for at the end of a long message, or in the eighth message, is the task as much as
# its first line. The question used to be given the first 4000 bytes of his messages, oldest first,
# each cut to 700 where it was kept: C and D asked for last were never shown to the reviewer, who
# then found the task covered.
FILL="$(printf 'уточнення щодо колонок, дат і підписів у таблиці. %.0s' 1 2 3 4 5 6 7 8)"
said(){ sed -n "/^THE DIRECTOR'S LATER MESSAGES:/,/^THE ACCEPTED PIECES/p" "$FAKE/coverage-prompt"; }
coverage_case(){   # $1=tag $2=close|tail, then the messages he sends while the first piece is open
  local tag="$1" how="$2" n=0 m; shift 2
  mkcase long; rj
  for m in "$@"; do n=$((n+1)); envelope "0000006$n" "msg-$tag$n" continue "$m"; rungate "$tag-m$n" >/dev/null; done
  redeclare; rungate "$tag-1" >/dev/null
  piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate "$tag-2" >/dev/null
  rm -f "$FAKE/coverage-prompt"
  case "${OLD_PLAN:-}" in   # the plan as an engine before 1.20.19 kept it: each message cut to 700 bytes, no `whole`
    kept|lost) jq 'del(.followups[].whole)' "$IDIR/pieces.json" > "$IDIR/pieces.json.t" && mv -f "$IDIR/pieces.json.t" "$IDIR/pieces.json" ;;
  esac
  if [ "${OLD_PLAN:-}" = lost ]; then   # …and the record of the dispatch the message came in is gone too
    for m in "$IDIR/dispatch.json" "$IDIR"/dispatches/*.json; do
      jq -e '(.message_id // "") | startswith("msg-")' "$m" >/dev/null 2>&1 && jq 'del(.task)' "$m" > "$m.t" && mv -f "$m.t" "$m"
    done
  fi
  [ "$how" = tail ] && w "щось стороннє"   # work after the last piece: its end goes through an ordinary review
  redeclare; out="$(FAKE_COVERAGE_READS="Експорт і Друк" rungate "$tag-3")"
}
LONG="$FILL $FILL $FILL $FILL $FILL $FILL $FILL $FILL
і наприкінці: Експорт і Друк"
coverage_case many close "1: $FILL" "2: $FILL" "3: $FILL" "4: $FILL" "5: $FILL" "6: $FILL" "7: $FILL" "Додай ще Експорт і Друк"
check "eight messages, the last one short: all kept with the plan" '[ "$(jq ".followups | length" "$IDIR/pieces.json")" = 8 ] && [ "$(said | wc -c | tr -d " ")" -gt 4000 ]'
check "the plan's end on a declaration: the reviewer read the eighth message, and the run stays open" '[ ! -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && said | grep -q "Додай ще Експорт і Друк"'
w "Експорт і Друк"; redeclare; FAKE_COVERAGE_READS="Експорт і Друк" rungate many-4 >/dev/null
check "done after that, the run closes" '[ "$(state_now)" = passed ]'
coverage_case manyt tail "1: $FILL" "2: $FILL" "3: $FILL" "4: $FILL" "5: $FILL" "6: $FILL" "7: $FILL" "Додай ще Експорт і Друк"
check "the review of work after the last piece: the eighth message is read there too, and the run stays open" '[ -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && said | grep -q "Додай ще Експорт і Друк"'
coverage_case end close "$LONG"
check "one message of several thousand bytes is kept whole beside its short form" '[ "$(jq -r ".followups[0].whole" "$IDIR/pieces.json" | wc -c | tr -d " ")" -gt 4000 ] && [ "$(jq -r ".followups[0].text" "$IDIR/pieces.json" | wc -c | tr -d " ")" -le 701 ]'
check "the plan's end on a declaration: the reviewer read its last line, and the run stays open" '[ ! -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && said | grep -q "наприкінці: Експорт і Друк"'
coverage_case endt tail "$LONG"
check "the review of work after the last piece: its last line is read there too" '[ -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && said | grep -q "наприкінці: Експорт і Друк"'
BIGTASK="Тендери: Документи і Рішення. $FILL $FILL $FILL $FILL $FILL $FILL $FILL $FILL $FILL $FILL $FILL $FILL А ще Експорт і Друк"
TASK_TEXT="$BIGTASK" mkcase long; rj
redeclare; rungate big-1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate big-2 >/dev/null
redeclare; out="$(FAKE_COVERAGE_READS="Експорт і Друк" rungate big-3)"
check "a task of more than six thousand bytes is read to its end too" '[ "$(printf "%s" "$BIGTASK" | wc -c | tr -d " ")" -gt 6000 ] && [ -z "$(state_now)" ] && reason "$out" | grep -q "«Експорт і Друк»" && grep -q "А ще Експорт і Друк" "$FAKE/coverage-prompt"'

echo "===== a plan kept by an engine that cut his messages: the whole text is taken from the dispatch records, or the run stays open ====="
# A plan in flight across the update has only the short forms. Read as they are, a requirement
# after the 700th byte never reaches the reviewer and the run closes without it.
OLD_PLAN=kept coverage_case old close "$LONG"
check "the plan is in the old form: no whole text, the message cut" '[ "$(jq -r ".followups[0] | has(\"whole\")" "$IDIR/pieces.json")" = false ] && ! jq -r ".followups[0].text" "$IDIR/pieces.json" | grep -q "наприкінці"'
check "the plan's end on a declaration: the reviewer read the message's last line from its dispatch record, and the run stays open" '[ ! -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && said | grep -q "наприкінці: Експорт і Друк"'
OLD_PLAN=kept coverage_case oldt tail "$LONG"
check "the review of work after the last piece: the same" '[ -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && said | grep -q "наприкінці: Експорт і Друк"'
OLD_PLAN=lost coverage_case gone close "$LONG"
check "no record has the message whole: the question is not asked, and the run waits for the director with that reason" '[ ! -e "$FAKE/coverage-prompt" ] && [ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = needs-user ] && grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "збереглися лише обрізаними"'
OLD_PLAN=lost coverage_case gonet tail "$LONG"
check "the review of work after the last piece: the same, nothing is passed" '[ -f "$CALLED" ] && [ ! -e "$FAKE/coverage-prompt" ] && [ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = needs-user ]'
OLD_PLAN=lost coverage_case short close "Колонки сортувати за датою"
check "a short message in the old form is whole as it is: asked, and the run closes" '[ -e "$FAKE/coverage-prompt" ] && said | grep -q "Колонки сортувати за датою" && [ "$(state_now)" = passed ]'
# The task as an engine before 1.20.20 kept it with the plan: cut to 6000 bytes, nothing saying so.
cut_task(){   # $1=the dispatch the plan names $2=the task as he wrote it
  jq --arg t "$(printf '%s' "$2" | clip_utf8 6000)" --arg d "$1" '.task = {dispatch_id:$d, text:$t}' "$IDIR/pieces.json" > "$IDIR/pieces.json.t" && mv -f "$IDIR/pieces.json.t" "$IDIR/pieces.json"
}
task_case(){   # $1=tag $2=close|tail $3=the dispatch the plan names $4=the task
  TASK_TEXT="$4" mkcase long; rj
  redeclare; rungate "$1-1" >/dev/null
  piece start -- "рішення видно" >/dev/null; w b; redeclare; rungate "$1-2" >/dev/null
  cut_task "$3" "$4"; rm -f "$FAKE/coverage-prompt"
  [ "$2" = tail ] && w "щось стороннє"
  redeclare; out="$(FAKE_COVERAGE_READS="Експорт і Друк" rungate "$1-3")"
}
check "a plan made now says its task is kept whole" 'TASK_TEXT="$BIGTASK" mkcase long && [ "$(jq -r .task.whole "$IDIR/pieces.json")" = true ] && [ "$(jq -r .task.text "$IDIR/pieces.json")" = "$BIGTASK" ]'
task_case bigo close D-1 "$BIGTASK"
check "a task cut to six thousand bytes in the plan is read whole from its dispatch" '! jq -r .task.text "$IDIR/pieces.json" | grep -q "А ще Експорт і Друк" && [ -z "$(state_now)" ] && reason "$out" | grep -q "«Експорт і Друк»" && grep -q "А ще Експорт і Друк" "$FAKE/coverage-prompt"'
task_case bign close D-gone "$BIGTASK"
check "and with no record of that dispatch the run waits for the director" '[ ! -e "$FAKE/coverage-prompt" ] && [ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ]'
# The cut can fall among blank lines, which are dropped as the text is kept: what is left is
# shorter than the limit and looks whole. Its length proves nothing; the dispatch's record does.
BLANKS=""; for _n in 1 2 3 4 5 6; do BLANKS="$BLANKS"$'\n\n\n\n\n'; done   # thirty blank lines, built without a command substitution, which would drop them
BLANKTASK="Тендери: Документи і Рішення. $(printf 'x%.0s' $(seq 1 5920))${BLANKS}А ще Експорт і Друк"
task_case blank close D-1 "$BLANKTASK"
check "a task cut among blank lines is shorter than the limit in the plan, its end gone" '[ "$(printf "%s" "$BLANKTASK" | wc -c | tr -d " ")" -gt 6000 ] && [ "$(jq -r .task.text "$IDIR/pieces.json" | tr -d "\n" | wc -c | tr -d " ")" -lt 6000 ] && ! jq -r .task.text "$IDIR/pieces.json" | grep -q "А ще Експорт і Друк"'
check "the plan's end on a declaration: it is read whole from its dispatch all the same, and the run stays open" '[ ! -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && grep -q "А ще Експорт і Друк" "$FAKE/coverage-prompt"'
task_case blankt tail D-1 "$BLANKTASK"
check "the review of work after the last piece: the same" '[ -f "$CALLED" ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && reason "$out" | grep -q "«Експорт і Друк»" && grep -q "А ще Експорт і Друк" "$FAKE/coverage-prompt"'
task_case blankn close D-gone "$BLANKTASK"
check "with no record of its dispatch its length is not taken for proof: the run waits for the director with the reason" '[ ! -e "$FAKE/coverage-prompt" ] && [ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = needs-user ] && grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "збереглися лише обрізаними"'
task_case blanknt tail D-gone "$BLANKTASK"
check "the review of work after the last piece: the same, nothing is passed" '[ -f "$CALLED" ] && [ ! -e "$FAKE/coverage-prompt" ] && [ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = needs-user ]'

echo "===== a whole run whose checks give no result is not written as passed ====="
# A check that timed out proves nothing about this commit, and Bulava refuses to accept a run with
# such evidence: the plan's end used to be written as passed over it, a finished run nobody could
# accept. It goes the way a failed check goes — to the worker, then to the director with the reason.
mkcase long; rj
addcheck --timeout 10 "таблиця відповідає вчасно" -- bash -c "[ ! -e '$FAKE/slow' ] || sleep 14" >/dev/null
redeclare; vgate n1 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; vgate n2 >/dev/null
check "both pieces accepted while the check answers" '[ "$(jq "[.pieces[] | select(.state == \"accepted\")] | length" "$IDIR/pieces.json")" = 2 ]'
: > "$FAKE/slow"; redeclare; out="$(vgate n3)"
check "the check times out for the whole run: nothing is closed" '[ "$(jq -r .overall_status "$IDIR/evidence/n3/evidence.json")" = inconclusive ] && [ -z "$(state_now)" ] && [ "$(run_said passed)" = 0 ] && [ "$(terminals)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = piece-accepted ]'
check "the worker is told which check gave no result" 'reason "$out" | grep -q "перевірки всього прогону" && reason "$out" | grep -q "таблиця відповідає вчасно — перевірка не дала результату" && reason "$out" | grep -q "timed out"'
redeclare; out="$(vgate n4)"
check "declared again with the check still silent: it goes to the director, not passed" '[ "$(state_now)" = needs-user ] && [ "$(run_said passed)" = 0 ] && [ "$(jq -r .disposition "$RJ")" = needs-user ] && jq -r ".. | strings" "$RJ" | grep -q "таблиця відповідає вчасно — перевірка не дала результату"'
reset_review_budget "$IDIR"; rm -f "$FAKE/slow" "$IDIR/done" "$IDIR/done-digest"; redeclare; vgate n5 >/dev/null
check "once the check answers on that commit, the run closes with its evidence" '[ "$(state_now)" = passed ] && [ "$(jq -r .disposition "$RJ")" = passed ] && [ "$(jq -r .overall_status "$IDIR/evidence/n5/evidence.json")" = pass ]'
mkcase long; rj
redeclare; vgate n6 >/dev/null
piece start -- "рішення видно" >/dev/null; w b; redeclare; vgate n7 >/dev/null
redeclare; vgate n8 >/dev/null
check "a project with nothing to build or test still closes: the pieces' reviews are its evidence" '[ "$(state_now)" = passed ] && [ "$(jq -r .disposition "$RJ")" = passed ]'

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
