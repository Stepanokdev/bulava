#!/bin/bash
# A long project, one piece at a time (bin/lib/pieces.sh, bin/piece.sh, the gate):
#   • a plan keeps its order and skips titles it already has
#   • a piece needs criteria, at most ten; a second one is refused while the first is open
#   • the review is given the open piece's criteria and its own diff, not the whole job's
#   • a PASS accepts the piece at HEAD and sends the worker to the next one — no finish, a fresh
#     budget, the old outcome set aside
#   • planned pieces left and none open: back to open one, no review spent
#   • a FAIL leaves the piece open
#   • with a piece open, a stop without a declaration since the last review spends no review —
#     until the worker has stopped that way too many times
#   • the last PASS does not close the run by itself: the worker is asked to hold the result against
#     the task (the director's messages delivered during the plan quoted) and closes it by declaring
#     the whole task's outcome, or plans more pieces; silent stops park it for the director and
#     never pass it; a declaration older than his last message closes nothing; the plan's end is
#     written with the last acceptance and survives a stop and a resume; work after the last piece is
#     reviewed from that piece
#   • an accepted piece cannot be reopened under its name
#   • the product's specification (named by the job or conventionally called so) is given to the
#     review, which holds the piece to it as well; the worker is shown it when a piece opens
#   • no plan: the gate behaves as before
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
. "$ROOT/bin/lib/pieces.sh"
GATE="$ROOT/hooks/review-gate.sh"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$(mktemp -d)"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

FAKE="$(mktemp -d)"; PROMPT="$FAKE/prompt"; CALLED="$FAKE/called"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi   # the engine sends prompts on stdin
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "PLAN COVERAGE CHECK"; then
  printf '%s\n' "${@: -1}" > "$(dirname "$0")/coverage-prompt"
  printf '%s\n' "${FAKE_COVERAGE:-COVERAGE: COMPLETE}"; exit 0
fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  : > "$CALLED"; printf '%s\n' "${@: -1}" > "$PROMPT"
  [ -n "${FAKE_DURING:-}" ] && bash -c "$FAKE_DURING" >/dev/null 2>&1   # something that happens while the review runs
  echo "STATE: COMPLETE"; echo "VERDICT: ${FAKE_VERDICT:-PASS}"
  # A fix check (Dec 2026: every first reading that goes back starts a list): a PASS answers its ids,
  # as a real reviewer does — on real runs none passed one without them.
  if [ "${FAKE_VERDICT:-PASS}" = PASS ] && printf '%s' "${@: -1}" | grep -q "FIX CHECK — this is not a first reading"; then
    printf '%s\n' "${@: -1}" | grep -oE '^[TN][0-9]+:' | tr -d : | awk '!s[$0]++{print $0": FIXED"}'
  fi
  if [ -n "${FAKE_HARNESS:-}" ]; then echo "1. [harness_failure] python compiles: .venv/olefile2.py — Python 2 syntax"
  elif [ "${FAKE_VERDICT:-PASS}" = FAIL ]; then echo "1. [acceptance_failure] ${FAKE_REPEAT:+[repeat] }src/a.ts — рука не тримає бластер"; fi
  exit 0
fi
echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"; export PROMPT CALLED
TR="$(mktemp)"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"шматок готовий"}]}}' > "$TR"

REPOS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$FAKE" "$TR" "$CODEX_SESSIONS_DIR" ${REPOS[@]+"${REPOS[@]}"}; }
trap cleanup EXIT

mkcase(){
  RID="pieces-run-$RANDOM$RANDOM"
  PROJ="$(mktemp -d)"; REPOS+=("$PROJ")
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t \
      && mkdir src && echo base > src/a.ts && git add -A && git commit -qm init >/dev/null )
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  printf '%s' '{"schema":1,"mode":"patch","write_paths":["src/**"],"objective":"ціла гра","acceptance":["гра цілком"]}' > "$IDIR/runspec.json"
}
piece(){ ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" "$@" ); }
work(){ echo "$1 $RANDOM" >> "$PROJ/src/$2"; git -C "$PROJ" add -A; git -C "$PROJ" commit -qm "$1"; }
declare_done(){ jq -nc --arg r "$RID" --arg n "$RANDOM$RANDOM" '{result:"succeeded_changes", summary:("шматок " + $n), run_id:$r, ts:"2026-10-27 12:00"}' > "$IDIR/outcome.json"; }
rungate(){
  rm -f "$CALLED" "$PROMPT"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
state_of(){ jq -r --arg t "$1" '.pieces[] | select(.title == $t) | .state' "$IDIR/pieces.json"; }

echo "===== a plan, and a piece needs criteria ====="
mkcase
piece plan "Острів" "Фабрика" >/dev/null
piece plan "Острів" "Казино" >/dev/null
check "three pieces, in order"            '[ "$(jq -r "[.pieces[].title] | join(\",\")" "$IDIR/pieces.json")" = "Острів,Фабрика,Казино" ]'
check "all planned"                       '[ "$(jq "[.pieces[] | select(.state == \"planned\")] | length" "$IDIR/pieces.json")" = 3 ]'
check "no criteria — refused"             '! piece start -- >/dev/null 2>&1'
check "eleven criteria — refused"         '! piece start -- 1 2 3 4 5 6 7 8 9 10 11 >/dev/null 2>&1'
piece start -- "озеро видно з пірса" "стежка до поля" >/dev/null
check "the first planned piece is open"   '[ "$(state_of Острів)" = open ]'
check "measured from HEAD"                '[ "$(jq -r ".pieces[0].base_sha" "$IDIR/pieces.json")" = "$(git -C "$PROJ" rev-parse HEAD)" ]'
check "a second one is refused"           '! piece start "Фабрика" -- "x" >/dev/null 2>&1'
check "status shows the ladder"           'piece status | grep -q "▶ 1. Острів — у роботі"'

echo "===== the review sees this piece only ====="
work island a.ts; island_base="$(jq -r '.pieces[0].base_sha' "$IDIR/pieces.json")"
declare_done
out="$(FAKE_VERDICT=FAIL rungate s-p1)"
check "the reviewer was called"           '[ -f "$CALLED" ]'
check "it got the piece's criteria"       'grep -q "P1. озеро видно з пірса" "$PROMPT"'
check "and was told later pieces are not owed" 'grep -q "Later pieces are not" "$PROMPT"'
check "the whole job only as context"     'grep -q "THE WHOLE JOB (context" "$PROMPT"'
check "no specification: no spec rule"    '! grep -q "THE PRODUCT SPECIFICATION" "$PROMPT" && ! grep -q "not a replacement for it" "$PROMPT"'
check "a FAIL leaves the piece open"      '[ "$(state_of Острів)" = open ]'
check "and goes back to the worker"       'printf "%s" "$out" | grep -q "\"decision\""'

work island-try a.ts; declare_done
out="$(FAKE_VERDICT=FAIL rungate s-p1b)"
check "a second FAIL with the piece open is not parked" '[ ! -f "$IDIR/done" ]'
check "it goes back to the worker again"   'printf "%s" "$out" | grep -q "\"decision\""'

echo "===== a stop without a new declaration is not a review ====="
work island-wip a.ts
out="$(rungate s-p1c)"
check "the reviewer was not called"       '[ ! -f "$CALLED" ]'
check "the worker is told to declare"     'printf "%s" "$out" | jq -r .reason | grep -q "не заявив"'
check "and to wait with a blocking command" 'printf "%s" "$out" | jq -r .reason | grep -q "блокуючою командою"'
out="$(FAKE_VERDICT=FAIL SUPERVISOR_PIECE_UNDECLARED_MAX=1 rungate s-p1d)"
check "too many such stops: reviewed anyway" '[ -f "$CALLED" ]'
git -C "$PROJ" commit -qam wip

echo "===== a PASS accepts it and sends the worker on ====="
work island-fix a.ts; declare_done
out="$(rungate s-p2)"
check "the piece is accepted"             '[ "$(state_of Острів)" = accepted ]'
check "at the reviewed commit"            '[ "$(jq -r ".pieces[0].reviewed_sha" "$IDIR/pieces.json")" = "$(git -C "$PROJ" rev-parse HEAD)" ]'
check "the job is not finished"           '[ ! -f "$IDIR/done" ] || [ "$(cat "$IDIR/done")" != passed ]'
check "the worker is sent to the next"    'printf "%s" "$out" | jq -r .reason | grep -q "Наступний за планом: «Фабрика»"'
check "the old outcome is set aside"      '[ ! -f "$IDIR/outcome.json" ] && [ -f "$IDIR/outcome.piece-1.json" ]'
check "a fresh review budget"             '! ls "$SUPERVISOR_STATE_DIR"/rounds-"$RID" >/dev/null 2>&1'
check "an accepted piece cannot be reopened" '! piece start "Острів" -- "x" >/dev/null 2>&1'

echo "===== planned pieces left and none open: no review is spent ====="
work stray a.ts; declare_done
out="$(rungate s-p3)"
check "the reviewer was not called"       '[ ! -f "$CALLED" ]'
check "the worker is told to open one"    'printf "%s" "$out" | jq -r .reason | grep -q "piece start"'

echo "===== the next piece is measured from where it started ====="
piece start -- "будівлі на полі" >/dev/null
fbase="$(jq -r '.pieces[1].base_sha' "$IDIR/pieces.json")"
check "its base is the accepted HEAD"     '[ "$fbase" = "$(git -C "$PROJ" rev-parse HEAD)" ]'
work factory b.ts; declare_done
rungate s-p4 >/dev/null
check "the review saw only its own file"  'grep -q "src/b.ts" "$PROMPT" && ! grep -q "src/a.ts" "$PROMPT"'
check "Фабрика accepted"                  '[ "$(state_of Фабрика)" = accepted ]'

echo "===== the last PASS finishes the job ====="
piece start -- "рулетка крутиться" >/dev/null
work casino c.ts; declare_done
out="$(rungate s-p5)"
check "Казино accepted"                   '[ "$(state_of Казино)" = accepted ]'
check "the run is not closed by the last PASS alone" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
check "the worker is told it was the last piece" 'printf "%s" "$out" | jq -r .reason | grep -q "це був останній у плані"'
check "and how to go on or to close"      'printf "%s" "$out" | jq -r .reason | grep -q "piece plan" && printf "%s" "$out" | jq -r .reason | grep -q "report-outcome"'
check "no follow-up: none is quoted"      '! printf "%s" "$out" | jq -r .reason | grep -q "директор написав"'
check "the piece's outcome is set aside"  '[ ! -f "$IDIR/outcome.json" ] && [ -f "$IDIR/outcome.piece-3.json" ]'
out="$(rungate s-p5b)"
check "a stop with nothing said: asked again, no review" '[ ! -f "$CALLED" ] && printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито"'
check "still not closed"                  '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
declare_done
out="$(rungate s-p5c)"
check "the whole task's outcome closes the run" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'
check "without another review"            '[ ! -f "$CALLED" ] && [ -z "$out" ]'
check "the journal says why it ended"     'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "План виконано"'

echo "===== the plan ends, nobody says anything: never written as passed ====="
# The plan is the worker's own list. A brief that asked for the island, the casino and the port,
# planned as one piece «Острів», is not done when that piece is accepted, and a stop says nothing.
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done
rungate s-q1 >/dev/null
out="$(rungate s-q2)"
check "asked a second time"               'printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито"'
out="$(rungate s-q3)"
check "then parked for the director, not passed" '[ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ]'
check "with the reason in the journal"    'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "не підтвердивши, що задачу виконано повністю"'
check "no review was spent on it"         '[ ! -f "$CALLED" ]'
check "the plan's end is still open"      '[ -n "$(pieces_closing "$IDIR")" ]'
# He answers; the asking starts again, and the word given after his message closes the run.
rm -f "$IDIR/done"
pieces_followup_add "$IDIR" m-go "так, це все, закривай"
out="$(rungate s-q4)"
check "after his message the worker is asked again" 'printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито" && [ "$(cat "$IDIR/done" 2>/dev/null)" != needs-user ]'
declare_done; rungate s-q5 >/dev/null
check "and its declaration closes the run" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== the director writes while the plan's end waits: an earlier declaration does not close it ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done; rungate s-v1 >/dev/null
declare_done
pieces_followup_add "$IDIR" m-late "і ще додай порт"
check "a delivered message sets the declaration aside" '[ ! -e "$IDIR/outcome.json" ] && [ -s "$IDIR/outcome.before-followup.json" ]'
out="$(rungate s-v2)"
check "the run stays open and his message is quoted" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && printf "%s" "$out" | jq -r .reason | grep -q "і ще додай порт"'
# The same when the declaration is still in place (a delivery that could not move it): the plan
# holds the fingerprint of what stood when his message arrived — no file times, the same on Linux.
declare_done
pieces_followup_add "$IDIR" m-later "і маяк"
mv -f "$IDIR/outcome.before-followup.json" "$IDIR/outcome.json"
check "the declaration that stood when he wrote is known as such" '! pieces_outcome_current "$IDIR"'
out="$(rungate s-v3)"
check "a declaration older than his last message closes nothing" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && [ ! -e "$IDIR/outcome.json" ] && printf "%s" "$out" | jq -r .reason | grep -q "і маяк"'
declare_done
check "a new declaration is current"      'pieces_outcome_current "$IDIR"'
rungate s-v4 >/dev/null
check "and closes the run"                '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== a final check registered after the last piece still decides ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done; rungate s-f1 >/dev/null
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "повний набір" -- false >/dev/null )
declare_done; out="$(rungate s-f2)"
check "a failing final check blocks the plan's pass" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
( cd "$PROJ" && IDIR="$IDIR" "$ROOT/bin/add-check.sh" --remove "повний набір" >/dev/null; IDIR="$IDIR" "$ROOT/bin/add-check.sh" --final "повний набір" -- true >/dev/null )
rm -f "$IDIR/done"; declare_done; rungate s-f3 >/dev/null
check "and a passing one lets it close"   '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== a message that came by another way in (a direct send, the retry queue) counts the same ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done; rungate s-d1 >/dev/null; rungate s-d2 >/dev/null
check "asked twice already"               '[ "$(jq -r ".closing.asked" "$IDIR/pieces.json")" = 2 ]'
declare_done
reset_review_budget "$IDIR"      # what every delivery of his message ends with
check "the plan notes that he wrote"      '[ "$(jq -r ".director_at_s // 0" "$IDIR/pieces.json")" -gt 0 ]'
check "the declaration made before it is set aside" '[ ! -e "$IDIR/outcome.json" ] && [ -s "$IDIR/outcome.before-followup.json" ]'
out="$(rungate s-d3)"
check "the worker is asked again, the run neither passed nor parked" 'printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито" && [ ! -s "$IDIR/done" ]'
reset_review_budget "$IDIR" "шматок 1 прийнято"
check "the engine's own resets are not his messages" '[ "$(jq -r ".closing.asked" "$IDIR/pieces.json")" = 2 ]'

echo "===== he writes while the review of work after the last piece is running ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done; rungate s-r1 >/dev/null
work extra e.ts; declare_done
rm -f "$(run_reports_dir "$(slug_for "$PROJ")")/review.json"    # the last piece's own record, rightly a pass
out="$(FAKE_DURING=". '$ROOT/bin/supervisor-lib.sh'; reset_review_budget '$IDIR'" rungate s-r2)"
check "the review ran"                    '[ -f "$CALLED" ]'
check "no record of acceptance is written: neither done nor review.json" '[ ! -s "$IDIR/done" ] && ! jq -e ".disposition == \"passed\"" "$(run_reports_dir "$(slug_for "$PROJ")")/review.json" >/dev/null 2>&1'
check "its PASS does not close the run: he wrote meanwhile" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && printf "%s" "$out" | jq -r .reason | grep -q "директор написав, поки йшла перевірка"'
check "the plan's end is still open"      '[ -n "$(pieces_closing "$IDIR")" ]'
declare_done; rungate s-r3 >/dev/null
check "and then both records say passed" '[ "$(jq -r .disposition "$(run_reports_dir "$(slug_for "$PROJ")")/review.json")" = passed ]'
check "a declaration after his message, reviewed again, closes it" '[ -f "$CALLED" ] && [ "$(cat "$IDIR/done" 2>/dev/null)" = passed ] && [ -z "$(pieces_closing "$IDIR")" ]'

echo "===== the gate is cut off right after the last piece is accepted ====="
# Acceptance and the plan's end are one write: there is no moment with every piece accepted and
# nothing owed, which the next stop would have taken for an ordinary run.
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done
r="$(piece_accept_open "$IDIR" "$PROJ")"
check "the write that accepts the last piece opens the plan's end" '[ "$r" = plan-done ] && [ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json")" = accepted ] && [ "$(jq -r ".closing.asked" "$IDIR/pieces.json")" = 1 ]'
check "and fingerprints the declaration the piece was reviewed on" '[ -n "$(jq -r ".closing.piece_outcome // empty" "$IDIR/pieces.json")" ] && pieces_outcome_is_pieces "$IDIR"'
# The gate itself accepts the last piece and is cut off before it sets the piece's declaration
# aside: the state it leaves is the plan as written, with that declaration still in place.
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done
rungate s-g0 >/dev/null
accepted_at="$(jq -r '.pieces[0].accepted_at' "$IDIR/pieces.json")"
mv -f "$IDIR/outcome.piece-1.json" "$IDIR/outcome.json"
out="$(rungate s-g1)"
check "the next stop asks, and nothing is passed" 'printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито" && [ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && [ ! -f "$CALLED" ]'
check "the piece's declaration did not close the run: it is set aside" '[ ! -e "$IDIR/outcome.json" ] && [ -s "$IDIR/outcome.piece-last.json" ]'
declare_done; rungate s-g2 >/dev/null
check "a fresh declaration of the whole task does" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'
check "the piece is accepted once"        '[ "$(jq -r ".pieces[0].accepted_at" "$IDIR/pieces.json")" = "$accepted_at" ]'
mkcase; piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts
r="$(piece_accept_open "$IDIR" "$PROJ")"
check "a piece in the middle opens no plan's end" '[ "${r%%	*}" = next ] && [ "$(jq -r ".closing // \"none\"" "$IDIR/pieces.json")" = none ]'

echo "===== the director widened the task while the plan was open ====="
# The night of 10 Dec: «work through the whole list, then look for what we forgot», delivered as a
# follow-up to the task while its plan of pieces stayed as it was. The last piece passed and the run closed.
mkcase; piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
. "$ROOT/bin/lib/pieces.sh"
note="$(pieces_plan_note "$IDIR")"
check "a follow-up's brief names the plan and what is left" 'printf "%s" "$note" | grep -q "лишилось 2: «Острів», «Фабрика»" && printf "%s" "$note" | grep -q "piece plan"'
pieces_followup_add "$IDIR" m-1 "після цього зроби ще Казино і Порт"
pieces_followup_add "$IDIR" m-1 "після цього зроби ще Казино і Порт"
check "the follow-up is kept with the plan, once" '[ "$(jq ".followups | length" "$IDIR/pieces.json")" = 1 ]'
work island a.ts; declare_done; rungate s-w1 >/dev/null
piece start -- "будівлі" >/dev/null; work factory b.ts; declare_done
out="$(rungate s-w2)"
check "the last planned piece is accepted" '[ "$(state_of Фабрика)" = accepted ]'
check "the run is not closed"             '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
check "his message is quoted to the worker" 'printf "%s" "$out" | jq -r .reason | grep -q "директор написав" && printf "%s" "$out" | jq -r .reason | grep -q "зроби ще Казино і Порт"'
piece plan "Казино" "Порт" >/dev/null
check "more pieces planned: the plan goes on" '[ -z "$(pieces_closing "$IDIR")" ] && [ "$(pieces_planned_count "$IDIR")" = 2 ]'
out="$(rungate s-w3)"
check "a stop then is sent to open the next piece" 'printf "%s" "$out" | jq -r .reason | grep -q "Наступний: «Казино»"'
piece start -- "рулетка" >/dev/null; work casino c.ts; declare_done
out="$(rungate s-w4)"
check "Казино accepted, on to Порт"       '[ "$(state_of Казино)" = accepted ] && printf "%s" "$out" | jq -r .reason | grep -q "Наступний за планом: «Порт»"'
piece start -- "причал" >/dev/null; work port d.ts; declare_done
out="$(rungate s-w5)"
check "the plan ends again, his message is not quoted twice as new" '[ "$(state_of Порт)" = accepted ] && [ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
declare_done; rungate s-w6 >/dev/null
check "closed on the whole task's outcome" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== widened, and the worker only stops: parked for the director with the reason ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
pieces_followup_add "$IDIR" m-2 "і ще перевір усе, що ми забули"
work island a.ts; declare_done
rungate s-n1 >/dev/null; rungate s-n2 >/dev/null
out="$(rungate s-n3)"
check "not passed on a silent stop"       '[ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ]'
check "the reason is in the journal"      'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "дописав до задачі"'

echo "===== the session is interrupted after the last piece was recorded as accepted ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; declare_done; rungate s-i1 >/dev/null
accepted_at="$(jq -r '.pieces[0].accepted_at' "$IDIR/pieces.json")"
pieces_keep "$IDIR"; rm -f "$IDIR/pieces.json"; pieces_restore "$IDIR"
out="$(rungate s-i2)"
check "the plan's end came back with the plan" 'printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито"'
check "the piece is not accepted twice"   '[ "$(jq -r ".pieces[0].accepted_at" "$IDIR/pieces.json")" = "$accepted_at" ] && [ "$(jq ".pieces | length" "$IDIR/pieces.json")" = 1 ]'
check "and nothing is passed on the stop" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'

echo "===== work after the last accepted piece is not passed with the plan ====="
mkcase; piece plan "Острів" >/dev/null; piece start -- "озеро" >/dev/null
run_base="$(cat "$IDIR/base-sha")"
work island a.ts; declare_done; rungate s-x1 >/dev/null
island_sha="$(git -C "$PROJ" rev-parse HEAD)"
work extra e.ts; declare_done
out="$(FAKE_VERDICT=FAIL rungate s-x2)"
check "it is reviewed, not closed with the plan" '[ -f "$CALLED" ] && [ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'
check "from the last accepted piece: only the new work" 'grep -q "src/e.ts" "$PROMPT" && ! grep -q "src/a.ts" "$PROMPT"'
check "the run's recorded base stays the run's" '[ "$(cat "$IDIR/base-sha")" = "$run_base" ] && [ "$run_base" != "$island_sha" ]'
work extra-fix e.ts; declare_done
rungate s-x3 >/dev/null
check "the fix round reads the same new work" 'grep -q "src/e.ts |" "$PROMPT" && ! grep -q "src/a.ts |" "$PROMPT"'
check "and its PASS closes the run"       '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== the director writes while a piece is in review: its list of open items stays ====="
# 9 Dec: a piece parked with three items open; «продовжуй» dropped the list with the budget, and the
# next stop was the whole team reading the same tree from nothing — ten new findings, twice that day.
mkcase; piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts
LEDGER_PY="$ROOT/bin/lib/review-ledger.py"; LF="$SUPERVISOR_STATE_DIR/review-ledger-$RID"
printf '%s\n' "1. [acceptance_failure] src/a.ts — пірс не видно REACH: ordinary" "2. [acceptance_failure] src/a.ts — стежка обривається REACH: ordinary" > "$FAKE/team"
python3 "$LEDGER_PY" init "$LF" "$FAKE/team" "[]" one >/dev/null
jq '.stall = 2 | .churn = 1' "$LF" > "$LF.t" && mv "$LF.t" "$LF"
echo 3 > "$SUPERVISOR_STATE_DIR/rounds-$RID"
reset_review_budget "$IDIR"
check "the list is still there, with its ids" '[ "$(python3 "$LEDGER_PY" open "$LF" | cut -d: -f1 | tr "\n" " ")" = "T1 T2 " ]'
check "its no-progress counts start again"    '[ "$(jq .stall "$LF")" = 0 ] && [ "$(jq .churn "$LF")" = 0 ]'
check "the round count stays with the list"   '[ "$(cat "$SUPERVISOR_STATE_DIR/rounds-$RID")" = 3 ]'
declare_done
out="$(FAKE_VERDICT=FAIL rungate s-keep)"
check "the next review is a fix check of that list" 'grep -q "^FIX CHECK" "$PROMPT" && grep -q "^T1: .*пірс не видно" "$PROMPT"'
check "told that the director wrote since"    'grep -q "THE DIRECTOR WROTE TO THE WORKER SINCE" "$PROMPT"'
check "that review was round 4, not round 1"  '[ "$(cat "$SUPERVISOR_STATE_DIR/rounds-$RID")" = 4 ]'
declare_done; work island-2 a.ts; declare_done
FAKE_VERDICT=FAIL rungate s-keep2 >/dev/null
check "said once: the round after is a plain fix check" 'grep -q "^FIX CHECK" "$PROMPT" && ! grep -q "THE DIRECTOR WROTE TO THE WORKER SINCE" "$PROMPT"'
reset_review_budget "$IDIR"
check "the round his message came at is kept beside the count" '[ "$(cat "$SUPERVISOR_STATE_DIR/rounds-heard-$RID")" = "$(cat "$SUPERVISOR_STATE_DIR/rounds-$RID")" ]'
reset_review_budget "$IDIR" "нова задача"
check "a new task still starts clean"         '[ ! -f "$LF" ] && [ ! -f "$SUPERVISOR_STATE_DIR/rounds-heard-$RID" ]'

echo "===== on a server, at a ceiling: the round number goes on, and his message is read ====="
# Through Stop, server profile. The engine's ceiling, then the task's own (dispatch --max-rounds).
ceiling_case(){   # $1=rounds so far $2=the task's own ceiling, or ""
  mkcase; piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
  work island a.ts
  LF="$SUPERVISOR_STATE_DIR/review-ledger-$RID"
  python3 "$LEDGER_PY" init "$LF" "$FAKE/team" "[]" one >/dev/null
  echo "$1" > "$SUPERVISOR_STATE_DIR/rounds-$RID"
  [ -z "${2:-}" ] || jq -nc --argjson c "$2" '{id:"D-c", task:"ціла гра", pipeline_gates:{roundsCeiling:$c}}' > "$IDIR/dispatch.json"
}
srv(){ SUPERVISOR_PROFILE=server FAKE_VERDICT=FAIL rungate "$1"; }
rounds_now(){ cat "$SUPERVISOR_STATE_DIR/rounds-$RID" 2>/dev/null; }
ceiling_case 16 ""
reset_review_budget "$IDIR"; declare_done; out="$(srv s-c1)"
check "below the ceiling: his message moves no number — round 17 is next" '[ "$(rounds_now)" = 17 ] && [ -f "$CALLED" ]'
check "and the ceiling is the same 20"        'printf "%s" "$out" | jq -r .reason | grep -q "стеля — 20"'
ceiling_case 20 ""
declare_done; out="$(srv s-c2)"
check "at the ceiling with nobody writing: no review" '[ ! -f "$CALLED" ] && [ -n "$(cat "$IDIR/done" 2>/dev/null)" ]'
reset_review_budget "$IDIR"; rm -f "$IDIR/done" "$IDIR/done-digest"; declare_done; out="$(srv s-c3)"
check "he writes: the review reads the list again, as round 21" '[ -f "$CALLED" ] && grep -q "^FIX CHECK" "$PROMPT" && [ "$(rounds_now)" = 21 ]'
work fix a.ts; declare_done; out="$(srv s-c4)"
check "round 22 is the last his message bought: parked, the list still open" '[ -f "$CALLED" ] && [ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ] && [ "$(python3 "$LEDGER_PY" count "$LF")" -gt 0 ]'
work fix2 a.ts; declare_done; rm -f "$IDIR/done" "$IDIR/done-digest"; out="$(srv s-c5)"
check "and no further round without him"      '[ ! -f "$CALLED" ] && [ "$(rounds_now)" = 22 ]'
# That stop came in with the ceiling already reached and the list still open: it waits for him, and
# says why in the journal, on the run view and in the review record — one status in all of them.
check "a stop that meets the ceiling already reached says why, in the journal and in the chat" 'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "Стеля раундів рев.ю (22) досягнута, а зауваження ще відкриті" && jq -r "select(.stage == \"run\") | .note // empty" "$IDIR/run-events.jsonl" | tail -1 | grep -q "Стеля раундів рев.ю (22) досягнута, а зауваження ще відкриті"'
check "and both records say it waits for him" '[ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ] && [ "$(jq -r .disposition "$(run_reports_dir "$(slug_for "$PROJ")")/review.json")" = needs-user ] && [ "$(jq ".open_items | length" "$(run_reports_dir "$(slug_for "$PROJ")")/review.json")" -gt 0 ]'
ceiling_case 3 3
declare_done; out="$(srv s-c6)"
check "the task's own ceiling of 3 is the one in force" '[ ! -f "$CALLED" ] && [ -n "$(cat "$IDIR/done" 2>/dev/null)" ]'
reset_review_budget "$IDIR"; rm -f "$IDIR/done" "$IDIR/done-digest"; declare_done; out="$(srv s-c7)"
check "he writes: round 4 is reviewed, the count is not started over" '[ -f "$CALLED" ] && [ "$(rounds_now)" = 4 ]'
work fix a.ts; declare_done; out="$(srv s-c8)"
check "round 5 parks it — two rounds, not the task's whole budget again" '[ "$(rounds_now)" = 5 ] && [ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ]'
ceiling_case 3 3
reset_review_budget "$IDIR"; declare_done; out="$(SUPERVISOR_ROUNDS_AFTER_MESSAGE=1 srv s-c9)"
check "parked at the ceiling with the list open, before any stall" '[ "$(rounds_now)" = 4 ] && [ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ] && [ "$(jq .stall "$LF")" -lt 2 ]'
check "the ceiling says why, in the journal and in the run's record" 'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "Стеля раундів рев.ю (4) досягнута" && jq -r "select(.stage == \"run\") | .note // empty" "$IDIR/run-events.jsonl" | tail -1 | grep -q "Стеля раундів"'
mkcase; piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
LF="$SUPERVISOR_STATE_DIR/review-ledger-$RID"
python3 "$LEDGER_PY" init "$LF" "$FAKE/team" "[]" one >/dev/null
jq '.pieces |= map(.state = "accepted")' "$IDIR/pieces.json" > "$IDIR/p.t" && mv "$IDIR/p.t" "$IDIR/pieces.json"
reset_review_budget "$IDIR"
check "and so does a message with no piece open" '[ ! -f "$LF" ]'
# A task a bridge named keeps its plan and its ledger with the task; the same rule reads them there.
mkcase
TID="PRJ-$RANDOM"; mkdir -p "$(task_dir "$TID")"; printf '{"id":"%s"}' "$TID" > "$(task_file "$TID")"
printf '%s\n' "$TID" > "$IDIR/task-id"
piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
TLF="$SUPERVISOR_STATE_DIR/review-ledger-$(task_key "$TID")"
python3 "$LEDGER_PY" init "$TLF" "$FAKE/team" "[]" one >/dev/null
jq '.stall = 2 | .churn = 2' "$TLF" > "$TLF.t" && mv "$TLF.t" "$TLF"
reset_review_budget "$IDIR"
check "a bridge task's open piece: its list stays, counts start again" '[ "$(python3 "$LEDGER_PY" count "$TLF")" = 2 ] && [ "$(jq .stall "$TLF")" = 0 ] && [ "$(jq .churn "$TLF")" = 0 ]'
check "and the next fix check will be told he wrote" '[ -e "$SUPERVISOR_STATE_DIR/ledger-kept-$(task_key "$TID")" ]'
work island a.ts; declare_done
FAKE_VERDICT=FAIL rungate s-bridge >/dev/null
check "the bridge task's fix check carries the notice" 'grep -q "^FIX CHECK" "$PROMPT" && grep -q "THE DIRECTOR WROTE TO THE WORKER SINCE" "$PROMPT"'
rm -f "$IDIR/task-id"

echo "===== a PASS over uncommitted work accepts nothing ====="
mkcase; piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
work island a.ts; echo "not committed" >> "$PROJ/src/a.ts"; declare_done
out="$(rungate s-dirty)"
check "the piece stays open"              '[ "$(state_of Острів)" = open ]'
check "the worker is told to commit"      'printf "%s" "$out" | jq -r .reason | grep -q "Закоміть"'
check "and the job is not finished"       '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'

echo "===== a recorded acceptance that cannot be written finishes nothing ====="
git -C "$PROJ" commit -qam fix; declare_done
chmod a-w "$IDIR"
out="$(rungate s-ro)"
chmod u+w "$IDIR"
check "the worker is told it was not recorded" 'printf "%s" "$out" | jq -r .reason | grep -q "не зміг записати"'
check "the job is not finished"           '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ]'

echo "===== the director's uncommitted work, left in place, does not hold a piece back ====="
# A run started «leave my changes»: the worker may not commit, stage or stash the director's files,
# so they cannot be what keeps a passed piece from being accepted. Only the worker's own are.
mkcase
echo "director draft" >> "$PROJ/src/a.ts"                 # a tracked file he changed
mkdir -p "$PROJ/notes"; echo "his notes" > "$PROJ/notes/todo.md"   # a file he made
SNAP="$(snapshot_director_work "$PROJ" "refs/night-shift/$RID")"
: > "$IDIR/base-snapshot"; printf 'refs/night-shift/%s\n' "$RID" > "$IDIR/snapshot-ref"
untracked_manifest "$PROJ" > "$IDIR/base-untracked"
printf '%s\n' "$SNAP" > "$IDIR/base-sha"
piece plan "Острів" "Фабрика" >/dev/null; piece start -- "озеро" >/dev/null
echo "worker code" > "$PROJ/src/w.ts"; git -C "$PROJ" add src/w.ts; git -C "$PROJ" commit -qm "worker: w.ts"
declare_done
out="$(rungate s-director)"
check "his files are still uncommitted"   '[ -n "$(git -C "$PROJ" status --porcelain)" ]'
check "the piece is accepted"             '[ "$(state_of Острів)" = accepted ]'
check "the worker is sent on, not told to commit" '! printf "%s" "$out" | jq -r .reason | grep -q "Закоміть"'
dirty_now(){ bash -c '. "$1/bin/supervisor-lib.sh"; . "$1/bin/lib/pieces.sh"; piece_worker_uncommitted "$2" "$3"' _ "$ROOT" "$IDIR" "$PROJ"; }
check "only his files dirty: not the worker's"     '! dirty_now'
echo "worker wip" > "$PROJ/src/new.ts"
check "a new file of the worker's is"              'dirty_now'
rm -f "$PROJ/src/new.ts"
echo "worker edit" >> "$PROJ/notes/todo.md"
check "his file changed further is the worker's"   'dirty_now'
echo "his notes" > "$PROJ/notes/todo.md"
echo "worker edit" >> "$PROJ/src/a.ts"
check "his tracked file changed further is too"    'dirty_now'
git -C "$PROJ" checkout -q -- src/a.ts 2>/dev/null; git -C "$PROJ" show "$SNAP:src/a.ts" > "$PROJ/src/a.ts"
echo "worker edit" >> "$PROJ/src/w.ts"
check "an uncommitted change to a committed file is" 'dirty_now'
git -C "$PROJ" checkout -q -- src/w.ts
check "back to only his: clean of the worker"      '! dirty_now'
rm -f "$IDIR/base-snapshot"
check "no snapshot: every dirty path counts"       'dirty_now'

echo "===== the plan of a task lives with the task, not the attempt ====="
mkcase
TID="PRJ-$RANDOM"; mkdir -p "$(task_dir "$TID")"; printf '{"id":"%s"}' "$TID" > "$(task_file "$TID")"
printf '%s\n' "$TID" > "$IDIR/task-id"
if task_exists "$TID"; then
  piece plan "Острів" "Фабрика" >/dev/null
  check "stored in the task's folder"     '[ -s "$(task_dir "$TID")/pieces.json" ] && [ ! -e "$IDIR/pieces.json" ]'
  rm -f "$IDIR/task-id"
  check "a run without the task sees none" '! piece status | grep -q Острів'
else
  echo "  (SKIP: task_create unavailable here — the case did not run)"
fi

echo "===== a new request does not inherit the last one's plan ====="
mkcase; piece plan "Острів" >/dev/null
check "the plan is there"                 '[ -s "$IDIR/pieces.json" ]'
( . "$ROOT/bin/lib/pieces.sh"; pieces_set_aside "$IDIR" )
check "pipeline.sh sets it aside for a new request" 'grep -q "pieces_set_aside \"\$IDIR\" \"\$DISPATCH_ID\"" "$ROOT/bin/pipeline.sh"'
check "archived aside for a new request"  '[ ! -e "$IDIR/pieces.json" ] && ls "$IDIR"/dispatches/*.pieces.json >/dev/null 2>&1'

echo "===== the product's specification binds a piece too ====="
mkcase
printf '# Гра\n## Асети\nСпочатку готові моделі, а не примітиви.\n' > "$PROJ/SPEC.md"
mkdir -p "$PROJ/docs" && echo "арт" > "$PROJ/docs/art-direction.md" && echo "x" > "$PROJ/README.md"
echo "x" > "$PROJ/KNOWN_ISSUES.md"; echo "x" > "$PROJ/spec-notes.md"
git -C "$PROJ" add -A && git -C "$PROJ" commit -qm spec
jq '.objective = "Збудуй гру за специфікацією SPEC.md і docs/art-direction.md, див. також ../secret.md.\nВідомі вади — у KNOWN_ISSUES.md, їх не чіпай."' "$IDIR/runspec.json" > "$IDIR/rs.tmp" && mv "$IDIR/rs.tmp" "$IDIR/runspec.json"
specs="$(bash -c '. "$1/bin/supervisor-lib.sh"; . "$1/bin/lib/pieces.sh"; piece_spec_files "$2" "$3"' _ "$ROOT" "$IDIR" "$PROJ")"
check "SPEC.md is found"                  'printf "%s\n" "$specs" | grep -qx SPEC.md'
check "a document the job names is found" 'printf "%s\n" "$specs" | grep -qx docs/art-direction.md'
check "listed once"                       '[ "$(printf "%s\n" "$specs" | grep -cx SPEC.md)" = 1 ]'
check "nothing outside the project, no README" '! printf "%s\n" "$specs" | grep -qE "secret|README"'
check "a file merely mentioned is not a spec" '! printf "%s\n" "$specs" | grep -q KNOWN_ISSUES'
check "nor one only named like a spec"    '! printf "%s\n" "$specs" | grep -q spec-notes'
piece plan "Руки" "Риба" >/dev/null
out="$(piece start -- "дві руки тримають вудку")"
check "opening a piece names the spec"    'printf "%s" "$out" | grep -q "Специфікація продукту: SPEC.md"'
check "and says a departure goes to the director" 'printf "%s" "$out" | grep -q "рішення директора"'
work hands a.ts; declare_done
printf '4 1\n' > "$SUPERVISOR_STATE_DIR/rounds-meta-$RID"
FAKE_VERDICT=FAIL rungate s-spec >/dev/null
check "new rules: the stall count starts again" '[ "$(cut -d" " -f2 "$SUPERVISOR_STATE_DIR/rounds-meta-$RID")" = 0 ]'
git -C "$PROJ" commit -qam wip >/dev/null 2>&1; work hands-2 a.ts; declare_done
FAKE_VERDICT=FAIL FAKE_REPEAT=1 rungate s-spec1 >/dev/null
check "same rules, same finding back: counted as before"     '[ "$(cut -d" " -f2 "$SUPERVISOR_STATE_DIR/rounds-meta-$RID")" = 1 ]'
check "the review is given the spec"      'grep -q "THE PRODUCT SPECIFICATION" "$PROMPT" && grep -q "^  SPEC.md" "$PROMPT"'
check "criteria do not replace it"        'grep -q "not a replacement for it" "$PROMPT"'
check "a watered-down criterion is a defect" 'grep -q "writes a weaker version" "$PROMPT" && grep -q "acceptance_failure" "$PROMPT"'
check "later pieces still not owed"       'grep -q "still not" "$PROMPT"'
check "the rule names no tool of one project" '! grep -qiE "blender|procedural" "$PROMPT"'
check "a missing free tool is no excuse"  'grep -q "machine is not a reason" "$PROMPT"'
check "the worker's say-so excuses nothing" 'grep -q "say-so" "$PROMPT"'
git -C "$PROJ" commit -qam wip >/dev/null 2>&1; work hands-fix a.ts; declare_done
out="$(rungate s-spec2)"
check "the next piece is sent with the spec" 'printf "%s" "$out" | jq -r .reason | grep -q "Специфікація продукту: SPEC.md"'
rm -f "$PROJ/SPEC.md" "$PROJ/docs/art-direction.md"; git -C "$PROJ" commit -qam nospec
specs="$(bash -c '. "$1/bin/supervisor-lib.sh"; . "$1/bin/lib/pieces.sh"; piece_spec_files "$2" "$3"' _ "$ROOT" "$IDIR" "$PROJ")"
check "a named file that is gone is not listed" '[ -z "$specs" ]'

echo "===== a piece stopped only by the check tool itself is not silently finished ====="
# Tenders automation, 5 Nov: a harness_failure as the sole finding was banked as debt and the run
# finished — with the piece open, so the job stopped and nobody was told.
mkcase
piece plan "Документи" >/dev/null; piece start -- "документи видно" >/dev/null
work docs a.ts; declare_done
out="$(FAKE_VERDICT=FAIL FAKE_HARNESS=1 rungate s-h1)"
check "not finished as debt"              '[ "$(cat "$IDIR/done" 2>/dev/null)" != debt ]'
check "the worker hears about it"         'printf "%s" "$out" | jq -e ".decision == \"block\"" >/dev/null'
check "the piece is still open"           '[ "$(state_of Документи)" = open ]'
declare_done
FAKE_VERDICT=FAIL FAKE_HARNESS=1 rungate s-h2 >/dev/null
check "the second time: parked for the director" '[ "$(cat "$IDIR/done" 2>/dev/null)" = needs-user ]'
check "…with the reason in words"         'grep -q "інструмент перевірки" "$IDIR/run-events.jsonl"'

echo "===== a repository with no commits: refused, and nothing is written ====="
# Tenders automation, 2026-11-05: `rev-parse HEAD` in an unborn repo printed the word HEAD, it was
# stored as the piece's base, and the piece could never be accepted.
RID="pieces-run-$RANDOM$RANDOM"
PROJ="$(mktemp -d)"; REPOS+=("$PROJ")
( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t && mkdir src && echo x > src/a.ts )
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"; printf '%s\n' "$RID" > "$IDIR/run-id"
piece plan "Документи" >/dev/null
before="$(shasum "$IDIR/pieces.json")"
err="$(piece start -- "документ відкривається" 2>&1 >/dev/null)"; rc=$?
check "piece start refuses"               '[ "$rc" -ne 0 ]'
check "and says to commit first"          'grep -q "коміт" <<<"$err"'
check "the plan is unchanged"             '[ "$(shasum "$IDIR/pieces.json")" = "$before" ]'
git -C "$PROJ" add -A; git -C "$PROJ" commit -qm first
piece start -- "документ відкривається" >/dev/null
check "after the first commit: a full object id" '[[ "$(jq -r ".pieces[0].base_sha" "$IDIR/pieces.json")" =~ ^[0-9a-f]{40}$ ]]'

echo "===== a stored base that is the word HEAD is not a base ====="
jq '.pieces[0].base_sha = "HEAD"' "$IDIR/pieces.json" > "$IDIR/p.tmp" && mv "$IDIR/p.tmp" "$IDIR/pieces.json"
pb="$(bash -c '. "$1/bin/supervisor-lib.sh"; . "$1/bin/lib/pieces.sh"; piece_base_sha "$2" "$3"' _ "$ROOT" "$IDIR" "$PROJ")"
check "piece_base_sha gives nothing"      '[ -z "$pb" ]'

echo "===== no plan: as before ====="
mkcase; work plain a.ts; declare_done
rungate s-plain >/dev/null
check "reviewed"                          '[ -f "$CALLED" ]'
check "no piece block"                    '! grep -q "ONE PIECE AT A TIME" "$PROMPT"'
check "finished on PASS"                  '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'

echo "===== a finished plan does not stand in the way of the one set aside ====="
# 21 Dec: Busy Chat's plan, every piece accepted and its end closed, stayed in place, and
# «piece resume» answered "the plan is already here" to the director's request to go back to the
# plan set aside before it.
mkcase
printf '{"id":"D-NOW"}' > "$IDIR/dispatch.json"
mkdir -p "$IDIR/dispatches"
jq -nc '{pieces:[{n:1,title:"Дизайн",state:"open",criteria:["x"],base_sha:"HEAD"},{n:2,title:"Реліз",state:"planned",criteria:[]}]}' \
  > "$IDIR/dispatches/D-OLD.pieces.json"
jq -nc --arg f "$IDIR/dispatches/D-OLD.pieces.json" '{dispatch_id:"D-MID", file:$f}' > "$IDIR/pieces-set-aside.json"
jq -nc '{pieces:[{n:1,title:"Busy",state:"accepted",criteria:["y"]},{n:2,title:"Зайве",state:"dropped",criteria:[]}], closing:{done:true}}' \
  | pieces_write "$IDIR"
said="$(piece resume 2>&1)"
check "the plan set aside comes back"     '[ "$(state_of Дизайн)" = open ] && [ "$(state_of Реліз)" = planned ]'
check "the finished one is kept, out of a resume's way" '[ -s "$IDIR/dispatches/D-NOW.finished-plan.json" ] && [ "$(jq -r ".pieces[0].title" "$IDIR/dispatches/D-NOW.finished-plan.json")" = Busy ]'
check "and the worker is told"            'printf "%s" "$said" | grep -q "завершений план прибрано" && printf "%s" "$said" | grep -q "план повернуто"'
# One not finished still holds its place.
mkcase
printf '{"id":"D-NOW"}' > "$IDIR/dispatch.json"
mkdir -p "$IDIR/dispatches"
jq -nc '{pieces:[{n:1,title:"Дизайн",state:"open",criteria:["x"],base_sha:"HEAD"}]}' > "$IDIR/dispatches/D-OLD.pieces.json"
jq -nc --arg f "$IDIR/dispatches/D-OLD.pieces.json" '{dispatch_id:"D-MID", file:$f}' > "$IDIR/pieces-set-aside.json"
jq -nc '{pieces:[{n:1,title:"Busy",state:"accepted",criteria:["y"]},{n:2,title:"Ще",state:"planned",criteria:[]}], closing:null}' \
  | pieces_write "$IDIR"
said="$(piece resume 2>&1)"
check "a plan with work left stays where it is" '[ "$(state_of Ще)" = planned ] && [ -s "$IDIR/dispatches/D-OLD.pieces.json" ] && printf "%s" "$said" | grep -q "план і так на місці"'
rm -f "$IDIR/dispatch.json"

echo
echo "pieces: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
