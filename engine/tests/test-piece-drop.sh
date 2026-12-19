#!/bin/bash
# The director takes planned pieces out of the task (a factory task, 17 Dec): «MR4–6 у
# цьому тікеті не продовжуй». The plan had no way to say so: the gate kept sending the worker to open
# MR4, the task parked with nothing published, and pieces.json was edited by hand on the server.
# `piece drop "<title>" --by <his message id>`:
#   • only a planned piece, and only on the word of one of his messages delivered during the plan;
#     without it, or with an id he never sent, refused with his messages and their ids listed
#   • a dropped piece is not work left: the gate does not send the worker to open it; status shows it
#     with his words; dropping the last planned piece ends the plan as usual (the worker holds the
#     result against the task and declares it), and the coverage question shows the dropped pieces
#     with his words, as not owed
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

echo "===== the plan, and his message narrowing it ====="
mkcase
piece plan "MR1 логін" "MR2 профіль" "MR3 налаштування" >/dev/null
piece start -- "логін працює" >/dev/null
work login a.ts; declare_done
rungate s-1 >/dev/null
check "MR1 accepted"                                  '[ "$(state_of "MR1 логін")" = accepted ]'
pieces_followup_add "$IDIR" m-scope "публікуй MR1; MR2–3 у цьому тікеті не продовжуй"
declare_done
out="$(rungate s-2)"
check "before the drop the gate sends the worker to open the next" 'printf "%s" "$out" | jq -r .reason | grep -q "piece start"'
check "status lists his message with its id"         'piece status | grep -q "\[m-scope\] «публікуй MR1"'

echo "===== what is refused ====="
check "no --by: refused"                              '! piece drop "MR2 профіль" >/dev/null 2>&1'
check "the refusal lists his messages with their ids" 'piece drop "MR2 профіль" 2>&1 | grep -q "\[m-scope\]"'
check "an id he never sent: refused"                  '! piece drop "MR2 профіль" --by m-nope >/dev/null 2>&1'
check "an accepted piece: refused"                    '! piece drop "MR1 логін" --by m-scope >/dev/null 2>&1 && [ "$(state_of "MR1 логін")" = accepted ]'
check "a piece not in the plan: refused"              '! piece drop "MR9" --by m-scope >/dev/null 2>&1'
piece start "MR3 налаштування" -- "налаштування" >/dev/null
check "an open piece: refused"                        '! piece drop "MR3 налаштування" --by m-scope >/dev/null 2>&1 && [ "$(state_of "MR3 налаштування")" = open ]'
jq '.pieces |= map(if .title == "MR3 налаштування" then .state = "planned" | del(.criteria, .base_sha, .started_at) else . end)' "$IDIR/pieces.json" > "$IDIR/p.tmp" && mv "$IDIR/p.tmp" "$IDIR/pieces.json"

echo "===== dropping ====="
piece drop "MR2 профіль" --by m-scope >/dev/null
check "dropped, with his words and the id"            '[ "$(state_of "MR2 профіль")" = dropped ] && [ "$(jq -r ".pieces[] | select(.title == \"MR2 профіль\") | .dropped_by" "$IDIR/pieces.json")" = m-scope ]'
check "status shows it as taken out, with his words"  'piece status | grep -q "✗ 2. MR2 профіль — винесено з задачі (рішення директора: «публікуй MR1"'
declare_done
out="$(rungate s-3)"
check "one planned piece left: the gate sends the worker to it, not to the dropped one" 'printf "%s" "$out" | jq -r .reason | grep -q "MR3" && ! printf "%s" "$out" | jq -r .reason | grep -q "«MR2"'
out="$(piece drop "MR3 налаштування" --by m-scope)"
check "dropping the last planned piece says the plan has ended" 'printf "%s" "$out" | grep -q "запланованих шматків більше немає"'
check "and opens the plan's end"                     '[ -n "$(pieces_closing "$IDIR")" ] && [ "$(jq -r ".closing.asked" "$IDIR/pieces.json")" = 1 ]'
out="$(rungate s-4)"
check "a declaration made before the drop does not close the run" '[ "$(cat "$IDIR/done" 2>/dev/null)" != passed ] && printf "%s" "$out" | jq -r .reason | grep -q "прогін ще не закрито"'
check "and the gate does not send it to open a piece" '! printf "%s" "$out" | jq -r .reason | grep -q "piece start --"'
declare_done
out="$(rungate s-5)"
check "the worker's word after the drop closes the run" '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'
check "the coverage question shows the dropped pieces with his words, as not owed" 'grep -q "PIECES THE DIRECTOR TOOK OUT OF THE TASK" "$FAKE/coverage-prompt" && grep -q "MR2 профіль — his message: «публікуй MR1" "$FAKE/coverage-prompt"'
check "and lists only MR1 as accepted"               'sed -n "/THE ACCEPTED PIECES/,/PIECES THE DIRECTOR/p" "$FAKE/coverage-prompt" | grep -q "^1. MR1 логін" && ! sed -n "/THE ACCEPTED PIECES/,/PIECES THE DIRECTOR/p" "$FAKE/coverage-prompt" | grep -q "^2. MR2"'

check "nothing changed after the last accepted piece: no review was spent on the close" '[ ! -f "$CALLED" ]'
check "the close says how many were accepted and how many dropped, not «all three accepted»" 'jq -r .findings "$IDIR/reports/review.json" | grep -q "План виконано: шматків прийнято: 1, винесено директором: 2 (3)" && ! jq -r .findings "$IDIR/reports/review.json" | grep -q "усі шматки прийнято"'
check "and so does the journal"                     'grep "\"kind\":\"terminal\"" "$SUPERVISOR_STATE_DIR/decisions.jsonl" | tail -1 | jq -r .why | grep -q "винесено директором: 2"'

echo "===== more refusals ====="
mkcase
piece plan "A" "B" >/dev/null
pieces_followup_add "$IDIR" m-1 "B не треба"
out="$(perl -e 'alarm 10; exec @ARGV' bash -c 'cd "$0" && ORCHESTRATOR_RUN_ID="$1" bash "$2" drop "B" --by 2>&1; echo "rc=$?"' "$PROJ" "$RID" "$ROOT/bin/piece.sh")"
check "--by with no id: refused at once, his messages listed" 'printf "%s" "$out" | grep -q "rc=2" && printf "%s" "$out" | grep -q "\[m-1\]"'
piece drop "B" --by m-1 >/dev/null
check "a dropped piece is not reopened by name"      '! piece start "B" -- "x" >/dev/null 2>&1 && [ "$(state_of B)" = dropped ]'
check "the refusal says whose decision it was"       'piece start "B" -- "x" 2>&1 | grep -q "\[m-1\]"'

echo "===== work after the last accepted piece, then the drop: it is reviewed ====="
mkcase
piece plan "A" "B" >/dev/null
piece start -- "a" >/dev/null; work a a.ts; declare_done; rungate s-t1 >/dev/null
check "A accepted"                                   '[ "$(state_of A)" = accepted ]'
pieces_followup_add "$IDIR" m-2 "B не роби"
work extra a.ts
piece drop "B" --by m-2 >/dev/null
declare_done
rungate s-t2 >/dev/null
check "the work committed after A was reviewed before the run closed" '[ -f "$CALLED" ] && grep -q "src/a.ts" "$PROMPT"'

echo; echo "piece drop: $pass passed, $fail failed"
[ "$fail" = 0 ]
