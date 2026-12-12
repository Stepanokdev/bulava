#!/bin/bash
# A long project taken through the real Stop gate, left on disk for the application to read.
#
#   plan-accept-fixture.sh <dir> open|closed|tail|unproven|aside|between|moved|followed
#
# Not a test of the engine: it builds what Bulava reads when it decides whether a run may be
# accepted — the run's folder with its review record and the verifier's evidence — and the app's own
# test (Night ShiftTests/PlanAcceptanceTests.swift) hands that folder to the app's loader. Nothing in
# it is written by hand: the plan is made with piece.sh, each piece is accepted by review-gate.sh on
# a worker's stop with the verifier on, and the run is closed by the whole task's outcome.
#   open     A and B accepted, the whole task's outcome not declared yet
#   closed   …and declared: the plan's end is settled
#   tail     A and B accepted, more work committed after B, then the outcome: that work is reviewed
#            and the run closes on its pass
#   unproven A and B accepted and the outcome declared, but a check of the task's times out when the
#            whole run is verified: nothing is proven about that commit, and the run stays open
#   aside    A accepted, B still planned; a second task is delivered through pipeline.sh, done and
#            settled, and the plan is still set aside: the run's verdict is the second task's
#   between  A and B accepted; a second task is delivered through pipeline.sh, done and settled;
#            the plan is brought back (piece resume) and its end waits for the director, the
#            reviewer not having answered whether the plan covers the task
#   moved    the plan has a third piece; the second task is settled between; the plan is brought
#            back, its third piece opened and half done (a new commit), and the worker asks the
#            director a question: the branch has gone on past the second task's commit
#   followed the same as moved, but the second task got a follow-up from the director before it
#            was settled (handed over at a stop by the real pipeline): its verdict came under the
#            follow-up's dispatch, and `second_dispatch` printed here is its first message's
# Prints one JSON object: where the project and the engine's state are, and the ids the app is given.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:?usage: plan-accept-fixture.sh <dir> open|closed|tail|unproven|aside|between|moved|followed}"; STAGE="${2:-closed}"
case "$STAGE" in open|closed|tail|unproven|aside|between|moved|followed) ;; *) echo "open, closed, tail, unproven, aside, between, moved or followed" >&2; exit 2 ;; esac

# Never the run that is running this (see run-all.sh): started again without the engine's variables.
if [ -z "${PLAN_FIXTURE_CLEAN:-}" ]; then
  scrub=()
  while IFS= read -r name; do
    case "$name" in SUPERVISOR_*|ORCHESTRATOR_*|IDIR|BULAVA_*|RUN_EVENT_*|LEDGER_*|VERIFY_*) scrub+=(-u "$name") ;; esac
  done <<EOF_ENV
$(env | sed 's/=.*//' | sort -u)
EOF_ENV
  exec env ${scrub[@]+"${scrub[@]}"} PLAN_FIXTURE_CLEAN=1 bash "${BASH_SOURCE[0]}" "$OUT" "$STAGE"
fi

mkdir -p "$OUT" || exit 1; OUT="$(cd "$OUT" && pwd -P)"
export SUPERVISOR_STATE_DIR="$OUT/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
. "$ROOT/bin/supervisor-lib.sh"
. "$ROOT/bin/lib/pieces.sh"
GATE="$ROOT/hooks/review-gate.sh"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true" SUPERVISOR_CLAUDE_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$OUT/codex-sessions"; mkdir -p "$CODEX_SESSIONS_DIR"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

# The reviewer: passes what it is shown, and finds the task covered by the plan.
FAKE="$OUT/fake"; mkdir -p "$FAKE"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "PLAN COVERAGE CHECK"; then echo "${FAKE_COVERAGE:-COVERAGE: COMPLETE}"; exit 0; fi
echo "STATE: COMPLETE"; echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"
TR="$OUT/transcript.jsonl"
printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"шматок готовий"}]}}' > "$TR"

PROJ="$OUT/project"; mkdir -p "$PROJ/src"
( cd "$PROJ" && git init -q -b main && git config user.email t@t && git config user.name t \
    && echo base > src/a.ts && git add -A && git commit -qm init >/dev/null ) || exit 1
git -C "$PROJ" checkout -q -b night/plan-accept
RID="plan-accept-run"; SID="plan-accept-session"
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR/dispatches"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
printf '%s\n' "$RID" > "$IDIR/run-id"
printf '%s\n' "night-$RID" > "$IDIR/session"
printf '%s\n' "$SID" > "$IDIR/claude-session-id"
BASE="$(git -C "$PROJ" rev-parse HEAD)"; printf '%s\n' "$BASE" > "$IDIR/base-sha"
printf '%s\n' main > "$IDIR/base-branch"
jq -nc '{id:"D-plan", at:"2026-12-11T09:00:00Z", task:"Тендери: документи і рішення", thread_id:"thread-plan"}' > "$IDIR/dispatch.json"

piece(){ ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" "$@" ) >/dev/null; }
work(){ echo "$1" >> "$PROJ/src/a.ts"; git -C "$PROJ" commit -qam "$1"; }
declare_outcome(){
  jq -nc --arg r "$RID" --arg s "$1" '{result:"succeeded_changes", summary:$s, run_id:$r, ts:"2026-12-11 09:30"}' > "$IDIR/outcome.json"
}
stop(){
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$SID" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" PATH="$FAKE:$PATH" "$GATE" >/dev/null 2>>"$OUT/gate.err"
}

# A check of the task's own, so the evidence holds something that ran.
( cd "$PROJ" && IDIR="$IDIR" bash "$ROOT/bin/add-check.sh" "таблиця на місці" -- test -s src/a.ts ) >/dev/null 2>&1
[ "$STAGE" != unproven ] || ( cd "$PROJ" && IDIR="$IDIR" bash "$ROOT/bin/add-check.sh" --timeout 10 "таблиця відповідає вчасно" -- bash -c "[ ! -e '$OUT/slow' ] || sleep 14" ) >/dev/null 2>&1

if [ "$STAGE" = moved ] || [ "$STAGE" = followed ]; then piece plan "Документи" "Рішення" "Друк"; else piece plan "Документи" "Рішення"; fi
piece start -- "документи видно"; work documents; declare_outcome "документи готові"; stop
[ "$STAGE" = aside ] || { piece start -- "рішення видно";   work decisions; declare_outcome "рішення готові"; stop; }
SECOND=""; SECOND_HEAD=""
second_task(){   # as the pump sends it: through the pipeline, the prompt to a file; done and settled
  jq -nc --arg r "$RID" '{seq:"00000002", at:"2026-12-11T10:00:00Z", pipeline:"plain", intent:"conversation",
      message:"Нова задача: звіт для ради", relation:"new", revision:2, thread_id:"thread-plan",
      message_id:"msg-second", run_id:$r}' > "$OUT/second.json"
  SUPERVISOR_DELIVER_TO_FILE="$OUT/second.prompt" bash "$ROOT/bin/pipeline.sh" "$IDIR" "$OUT/second.json" >/dev/null 2>>"$OUT/gate.err"
  SECOND="$(jq -r .id "$IDIR/dispatch.json")"
  ( cd "$PROJ" && IDIR="$IDIR" bash "$ROOT/bin/add-check.sh" "звіт на місці" -- test -s src/a.ts ) >/dev/null 2>&1
  if [ "$STAGE" = followed ]; then
    # He adds to it while it is in work: the follow-up waits in the queue and the stop hands it over.
    work report-draft; declare_outcome "чернетка звіту"
    jq -nc --arg r "$RID" '{seq:"00000003", at:"2026-12-11T10:20:00Z", pipeline:"plain", intent:"conversation",
        message:"І додай у звіт підсумкову таблицю", relation:"continue", revision:2, thread_id:"thread-plan",
        message_id:"msg-second-more", run_id:$r}' > "$(pending_dir "$IDIR")/00000003-msg-second-more.json"
    stop
  fi
  work report; declare_outcome "звіт для ради готовий"; stop
  SECOND_HEAD="$(git -C "$PROJ" rev-parse HEAD)"
}
case "$STAGE" in
  closed) declare_outcome "усю задачу виконано: документи й рішення"; stop ;;
  unproven) : > "$OUT/slow"; declare_outcome "усю задачу виконано: документи й рішення"; stop ;;
  tail)   work summary-row; declare_outcome "усю задачу виконано: документи, рішення й підсумковий рядок"; stop ;;
  aside) second_task ;;
  between)
    second_task
    piece resume                                                          # the plan comes back
    stop                                                                  # asked for the whole of the first task
    declare_outcome "усю першу задачу виконано: документи й рішення"
    FAKE_COVERAGE="(no verdict in this answer)" stop ;;                   # no answer: it waits for the director
  moved|followed)
    second_task
    piece resume
    piece start -- "друк працює"; work print-half
    ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/worker-outcome.sh" needs_input "який формат друку: A4 чи Letter?" ) >/dev/null 2>>"$OUT/gate.err"
    stop ;;                                                               # the plan's task waits for the director
esac

jq -n --arg project "$PROJ" --arg state "$SUPERVISOR_STATE_DIR" --arg run "$RID" --arg session "$SID" \
      --arg base "$BASE" --arg head "$(git -C "$PROJ" rev-parse HEAD)" --arg instance "$IDIR" \
      --arg done "$(cat "$IDIR/done" 2>/dev/null)" --arg second "$SECOND" --arg second_head "$SECOND_HEAD" \
      --arg accepted "$(jq '[.pieces[] | select(.state == "accepted")] | length' "$IDIR/pieces.json" "$IDIR"/dispatches/*.pieces.json 2>/dev/null | head -1)" \
   '{project:$project, state_dir:$state, instance:$instance, run_id:$run, session_id:$session,
     branch:"night/plan-accept", base_branch:"main", base_sha:$base, head_sha:$head,
     done:$done, accepted_pieces:($accepted | tonumber? // 0), plan_dispatch:"D-plan", second_dispatch:$second, second_head:$second_head}'
