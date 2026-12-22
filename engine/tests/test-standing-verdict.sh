#!/bin/bash
# A verdict stands until something it was given has changed — and the run's other repositories, a
# message from the director and a piece handed in are all things that change it.
#
# A Vyriy run (19 Dec) did its work in three repositories beside the primary one. After a `debt` the
# gate answered every stop for seven hours with "nothing changed since the last verdict: same tree,
# no new message": the tree it measured was the primary's alone, five of his messages came through
# the pipeline and none of them lifted the verdict, and the plan's first piece — one that needed no
# change — was settled as the run's `debt` and never accepted, so `piece start` refused the second.
# (br-49854d7c703acd40, br-74a708a3f07c5179, br-ecacb6ff9faf7078.) Every case goes through the real
# review-gate.sh; the old economy — an unchanged stop with no message is not reviewed twice — stays.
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
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "PLAN COVERAGE CHECK"; then echo "COVERAGE: COMPLETE"; exit 0; fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  : > "$CALLED"; printf '%s\n' "${@: -1}" > "$PROMPT"
  echo "STATE: COMPLETE"; echo "VERDICT: ${FAKE_VERDICT:-PASS}"
  [ "${FAKE_VERDICT:-PASS}" = FAIL ] && echo "1. [acceptance_failure] src/a.ts — не доведено"
  exit 0
fi
echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"; export PROMPT CALLED
TR="$(mktemp)"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово"}]}}' > "$TR"

DIRS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$FAKE" "$TR" "$CODEX_SESSIONS_DIR" ${DIRS[@]+"${DIRS[@]}"}; }
trap cleanup EXIT

newrepo(){
  local d; d="$(mktemp -d)"; DIRS+=("$d")
  ( cd "$d" && git init -q && git config user.email t@t && git config user.name t \
      && mkdir -p src && echo base > "src/$1.txt" && git add -A && git commit -qm init >/dev/null )
  printf '%s\n' "$d"
}
mkcase(){
  RID="standing-$RANDOM$RANDOM"
  PROJ="$(newrepo primary)"; SIBLING="$(newrepo sibling)"
  EXTRA_FILE="$(mktemp)"; DIRS+=("$EXTRA_FILE"); printf '%s\n' "$SIBLING" > "$EXTRA_FILE"
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  SUPERVISOR_EXTRA_DIRS_FILE="$EXTRA_FILE" record_extra_repos "$IDIR"
}
declare_as(){ jq -nc --arg r "$RID" --arg res "$1" --arg n "$RANDOM$RANDOM" '{result:$res, summary:("підсумок " + $n), run_id:$r, ts:("2026-12-19 16:" + $n)}' > "$IDIR/outcome.json"; }
rungate(){
  rm -f "$CALLED" "$PROMPT"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
piece(){ ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" "$@" ); }
LOG="$SUPERVISOR_STATE_DIR/supervisor.log"
said_unchanged(){ tail -n "${1:-3}" "$LOG" 2>/dev/null | grep -q "nothing changed since the last verdict"; }
done_is(){ [ "$(cat "$IDIR/done" 2>/dev/null | tr -d '[:space:]')" = "$1" ]; }

echo "===== a debt, then work only in the run's other repository ====="
mkcase
declare_as succeeded_no_change
rungate s1 >/dev/null
check "an empty-diff no-change claim with no plan is still the run's debt" 'done_is debt'
check "and Codex was not asked"                                   '[ ! -e "$CALLED" ]'
rungate s1 >/dev/null
check "an unchanged stop after it is not reviewed again"          'said_unchanged 1'
echo "mobile login" >> "$SIBLING/src/sibling.txt"; git -C "$SIBLING" commit -qam "mobile login"
declare_as succeeded_changes
rungate s1 >/dev/null
check "a commit in the other repository is not 'nothing changed'" '! said_unchanged 4'
check "…it is reviewed"                                           '[ -e "$CALLED" ]'
check "…with that repository's work in front of the reviewer"     'grep -q "$(canon_path "$SIBLING")" "$PROMPT"'
done_is passed && rungate s1 >/dev/null
check "and once passed, the same state is not reviewed again"     'said_unchanged 1 && [ ! -e "$CALLED" ]'

echo "===== the list of repositories changes once ====="
mkcase
declare_as succeeded_no_change
rungate s2 >/dev/null
d1="$(cat "$IDIR/done-digest")"
THIRD="$(newrepo third)"; printf '%s\n%s\n' "$SIBLING" "$THIRD" > "$EXTRA_FILE"
SUPERVISOR_EXTRA_DIRS_FILE="$EXTRA_FILE" record_extra_repos "$IDIR"
check "a repository added to the run changes what the verdict was given" '[ "$(gate_tree_digest "$PROJ" "$IDIR")" != "$d1" ]'
rm -rf "$THIRD"
check "a repository that went away is a stable mark, not an empty digest" \
  '[ -n "$(gate_tree_digest "$PROJ" "$IDIR")" ] && [ "$(gate_tree_digest "$PROJ" "$IDIR")" = "$(gate_tree_digest "$PROJ" "$IDIR")" ]'

echo "===== his message lifts a debt, not an accepted verdict — through both real deliveries ====="
# A debt over work that is there to review (what the fix-check limit or the round ceiling leaves):
# a committed change, the verdict and the state it was given written as the gate writes them.
debt_over_work(){
  mkcase
  echo "mobile login $RANDOM" >> "$PROJ/src/primary.txt"; git -C "$PROJ" commit -qam work
  printf 'debt\n' > "$IDIR/done"; gate_tree_digest "$PROJ" "$IDIR" > "$IDIR/done-digest"
  declare_as succeeded_changes
}
# The pipeline's last stage, as the pump runs it at a stop (the prompt into a file, not a pane).
via_pipeline(){   # $1=message id
  mkdir -p "$IDIR/art-$1"; printf '%s\n' "$2" > "$IDIR/art-$1/composed.txt"
  PIPE_IDIR="$IDIR" PIPE_SESSION="$(session_name "$(slug_for "$PROJ")")" PIPE_MESSAGE_ID="$1" \
    SUPERVISOR_DELIVER_TO_FILE="$FAKE/delivered-$1" \
    bash "$ROOT/bin/pipeline-deliver.sh" --art "$IDIR/art-$1" "$PROJ" "$2" >/dev/null 2>&1
}
# The live send into a session: a test tmux whose pane shows a prompt and starts a turn on Enter.
LIVE="$(mktemp -d)"; DIRS+=("$LIVE"); mkdir -p "$LIVE/home/.claude/sessions"
cat > "$LIVE/prompt.py" <<'PY'
import codecs, os, sys, tty
tty.setraw(sys.stdin.fileno())
dec = codecs.getincrementaldecoder("utf-8")("ignore")   # one byte at a time: Cyrillic is two
sys.stdout.write("❯ "); sys.stdout.flush()
while True:
    b = os.read(sys.stdin.fileno(), 1)
    if not b:
        break
    if b in (b"\r", b"\n"):
        sys.stdout.write("\r\nworking · esc to interrupt\r\n"); sys.stdout.flush()
    else:
        sys.stdout.write(dec.decode(b)); sys.stdout.flush()
PY
via_send(){   # $1=message id $2=text
  local s; s="$(session_name "$(slug_for "$PROJ")")"; printf '%s\n' "$s" > "$IDIR/session"
  tmux new-session -d -s "$s" "python3 '$LIVE/prompt.py'" 2>/dev/null
  # The pane is ready when it shows its prompt (a tmux server that just started takes a moment).
  local w=0; until tmux capture-pane -pt "$s" 2>/dev/null | grep -q '❯' || [ "$w" -ge 50 ]; do sleep 0.2; w=$((w + 1)); done
  SEND_OUT="$(HOME="$LIVE/home" SUPERVISOR_PROMPT_WAIT=20 SUPERVISOR_INJECT_CALM=1 SUPERVISOR_INJECT_SETTLE=1 \
    bash "$ROOT/bin/worker-send.sh" --mode conversation --message-id "$1" "$PROJ" - - "$RID" "$2" 2>&1)"
  tmux kill-session -t "$s" 2>/dev/null || true
}

debt_over_work
rungate s3 >/dev/null
check "a debt over unchanged work: the stop is not reviewed again"  'said_unchanged 1 && [ ! -e "$CALLED" ]'
via_pipeline m-pipe "переглянь ще раз вхід у мобілці"
check "pipeline-deliver.sh delivered his message"                   '[ -s "$FAKE/delivered-m-pipe" ]'
check "…and lifted the debt"                                         '[ ! -e "$IDIR/done" ] && [ ! -e "$IDIR/done-digest" ]'
sleep 1; declare_as succeeded_changes
rungate s3 >/dev/null
check "the next stop with a new declaration is reviewed by Codex"   '[ -e "$CALLED" ] && ! said_unchanged 4'

debt_over_work
rungate s3b >/dev/null
check "(the same debt again stands on an unchanged stop)"         'said_unchanged 1 && [ ! -e "$CALLED" ]'
via_send 123E4567-E89B-12D3-A456-4266141740AB "переглянь ще раз вхід у мобілці"
check "worker-send.sh delivered his message live"                  'printf "%s" "$SEND_OUT" | grep -q "TIER=live"'
check "…and lifted the debt"                                        '[ ! -e "$IDIR/done" ] && [ ! -e "$IDIR/done-digest" ]'
sleep 1; declare_as succeeded_changes
rungate s3b >/dev/null
check "the next stop with a new declaration is reviewed by Codex"  '[ -e "$CALLED" ] && ! said_unchanged 4'

mkcase
echo x >> "$PROJ/src/primary.txt"; git -C "$PROJ" commit -qam work
declare_as succeeded_changes
rungate s4 >/dev/null
check "a reviewed change passes"                                    'done_is passed && [ -e "$CALLED" ]'
via_pipeline m-q1 "а що з тестами?"
check "a plain question by the pipeline keeps the accepted verdict" '[ -s "$FAKE/delivered-m-q1" ] && done_is passed && [ -s "$IDIR/done-digest" ]'
rungate s4 >/dev/null
check "…and the next stop is not a new review"                      'said_unchanged 1 && [ ! -e "$CALLED" ]'
via_send 123E4567-E89B-12D3-A456-4266141740AC "а що з тестами?"
check "a plain question sent live keeps it too"                     'printf "%s" "$SEND_OUT" | grep -q "TIER=live" && done_is passed'
rungate s4 >/dev/null
check "…and the next stop is not a new review"                      'said_unchanged 1 && [ ! -e "$CALLED" ]'
printf 'debt\n' > "$IDIR/done"
reset_review_budget "$IDIR" "шматок 1 прийнято"
check "the engine's own resets (not his message) leave a debt alone" 'done_is debt'

echo "===== a piece that needed no change ====="
mkcase
piece plan "Сервер: обмін токена вже в main" "Dev: конфіги застосунків" >/dev/null
piece start -- "обмін токена вже злитий у main" >/dev/null
declare_as succeeded_no_change
out="$(rungate s5)"
check "an open piece declared with no change goes to the review"  '[ -e "$CALLED" ]'
check "…told that the empty diff is the claim"                    'grep -q "NEEDED NO CHANGE" "$PROMPT"'
check "…against the piece's criteria"                             'grep -q "обмін токена вже злитий у main" "$PROMPT"'
check "on PASS the piece is accepted"                             '[ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json")" = accepted ]'
check "…and the worker is sent to the next one"                   'printf "%s" "$out" | jq -r .reason | grep -q "Dev: конфіги"'
check "…not settled as the run's debt"                            '! done_is debt'
check "the next piece can start"                                  'piece start -- "конфіги dev" >/dev/null 2>&1 && [ "$(jq -r ".pieces[1].state" "$IDIR/pieces.json")" = open ]'

echo "===== a debt standing over an open piece, then the piece handed in ====="
mkcase
piece plan "Перший" "Другий" >/dev/null
piece start -- "перше зроблено" >/dev/null
printf 'debt\n' > "$IDIR/done"; gate_tree_digest "$PROJ" "$IDIR" > "$IDIR/done-digest"
rungate s6 >/dev/null
check "with nothing declared the standing verdict holds"          'said_unchanged 1'
sleep 1; declare_as succeeded_no_change
rungate s6 >/dev/null
check "a new declaration for the open piece is reviewed"          '[ -e "$CALLED" ] && [ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json")" = accepted ]'

echo "===== a FAIL on a no-change piece goes back to the worker ====="
mkcase
piece plan "Перший" "Другий" >/dev/null
piece start -- "перше зроблено" >/dev/null
declare_as succeeded_no_change
out="$(FAKE_VERDICT=FAIL rungate s7)"
check "the piece stays open"                                      '[ "$(jq -r ".pieces[0].state" "$IDIR/pieces.json")" = open ]'
check "and the worker gets the finding"                           'printf "%s" "$out" | jq -r .reason | grep -q "не доведено"'
rungate s7 >/dev/null
check "a stop with the same declaration is not reviewed again"    '[ ! -e "$CALLED" ]'

echo ""
echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
