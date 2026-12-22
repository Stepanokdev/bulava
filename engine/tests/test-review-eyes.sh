#!/bin/bash
# The reviewer sees what a person sees (bin/lib/review-eyes.sh, bin/show-reviewer.sh):
#   • show-reviewer records a frame, replaces its caption, refuses what is not a frame or a clip
#   • the gate attaches shown frames with -i and puts the prompt after `--` (or -i eats it)
#   • the prompt names each frame with its caption and says how to judge by it
#   • and to look past the criteria for what is plainly broken; in a long project that reopens
#     work even when an earlier, accepted piece made it
#   • a clip arrives as frames taken from it
#   • an image the change added is attached without being shown
#   • visual work with no frames is told so; frames are a tool, not a condition of acceptance
#   • visual work gets the reviewer's own browser with look-only tools; =0 takes it away
#   • work that is not visual gets none of this
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
GATE="$ROOT/hooks/review-gate.sh"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$(mktemp -d)"
# Who designed the visual change is test-design-by-codex.sh's question; here the review's eyes are,
# so the one-time "hand the design to Codex" reminder is off.
export SUPERVISOR_DESIGN_BY_CODEX=0
# One reviewer, whatever the shell this runs in says: as a registered check it runs inside a gate whose
# review is a team, and every member got the frames — "attached twice" failed only there (22 Dec).
unset SUPERVISOR_REVIEW_TEAM REVIEWER
RID="eyes-test-run-id"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

# Fake codex: records its argv one per line, answers a review with PASS.
FAKE="$(mktemp -d)"; ARGV="$FAKE/argv"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi   # the engine sends prompts on stdin
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  : > "$ARGV"; for a in "$@"; do printf '%s\n' "$a" >> "$ARGV"; done
  echo "STATE: COMPLETE"; echo "VERDICT: PASS"; exit 0
fi
echo "VERDICT: PASS"
EOF
# The browser is offered only where npx exists; the test does not depend on this machine's.
printf '#!/bin/bash\nexit 0\n' > "$FAKE/npx"
chmod +x "$FAKE/codex" "$FAKE/npx"
export ARGV
TR="$(mktemp)"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово, гра на http://127.0.0.1:4173"}]}}' > "$TR"

REPOS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$FAKE" "$TR" "$CODEX_SESSIONS_DIR" ${REPOS[@]+"${REPOS[@]}"}; }
trap cleanup EXIT

png(){ printf '\x89PNG\r\n\x1a\nfake-frame-%s' "$RANDOM" > "$1"; }
mkcase(){
  RID="eyes-run-$RANDOM$RANDOM"     # one run per case: a run id names exactly one instance
  PROJ="$(mktemp -d)"; REPOS+=("$PROJ")
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t \
      && mkdir src && echo base > src/app.ts && git add -A && git commit -qm init >/dev/null )
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  rm -f "$SUPERVISOR_STATE_DIR"/rounds-* "$SUPERVISOR_STATE_DIR"/remediations-* 2>/dev/null || true
  echo "change $RANDOM" >> "$PROJ/src/app.ts"
}
visual(){ printf '%s' '{"schema":1,"mode":"patch","write_paths":["src/**","evidence/**"],"surface":{"visual":true}}' > "$IDIR/runspec.json"; }
plain(){ printf '%s' '{"schema":1,"mode":"patch","write_paths":["src/**","evidence/**"]}' > "$IDIR/runspec.json"; }
show(){ ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/show-reviewer.sh" "$@" ); }
rungate(){
  rm -f "$ARGV"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" >/dev/null 2>&1
}
argv_has(){ grep -qxF -- "$1" "$ARGV" 2>/dev/null; }
# The value right after a flag, every time it appears.
after(){ awk -v f="$1" 'p{print; p=0} $0==f{p=1}' "$ARGV" 2>/dev/null; }
prompt(){ awk 'p{print} $0=="--"{p=1}' "$ARGV" 2>/dev/null; }

echo "===== show-reviewer records, replaces, refuses ====="
mkcase; visual
mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/fp.png"; png "$PROJ/evidence/tp.png"
show evidence/fp.png "1. рука тримає бластер" >/dev/null
show evidence/fp.png "1. рука тримає бластер, ствол у приціл" >/dev/null
check "one entry per file"               '[ "$(grep -c . "$IDIR/review-frames.jsonl")" = 1 ]'
check "the newer caption wins"           'jq -r .caption "$IDIR/review-frames.jsonl" | grep -q "ствол у приціл"'
check "stored as an absolute path"       'jq -r .path "$IDIR/review-frames.jsonl" | grep -q "^/"'
echo "notes" > "$PROJ/evidence/notes.txt"
check "a text file is refused"           '! show evidence/notes.txt "x" >/dev/null 2>&1'
check "a missing file is refused"        '! show evidence/none.png "x" >/dev/null 2>&1'
show evidence/tp.png "3. від третьої особи" >/dev/null
check "--list names what was shown"      'show --list | grep -q "від третьої особи"'

echo "===== the gate attaches them and the prompt survives -i ====="
( cd "$PROJ" && git add -A && git commit -qm work )
rungate s-eyes-1
check "the reviewer was called"          '[ -s "$ARGV" ]'
check "the first frame is attached"      'after -i | grep -q "/evidence/fp.png$"'
check "the second frame is attached"     'after -i | grep -q "/evidence/tp.png$"'
check "the prompt comes after --"        'argv_has -- && prompt | grep -q "HANDOFF | BLOCKED"'
check "nothing after -i is the prompt"   '! after -i | grep -q "HANDOFF"'
check "the prompt lists the frames"      'prompt | grep -q "FRAMES ATTACHED TO THIS MESSAGE"'
check "with their captions"              'prompt | grep -q "ствол у приціл"'
check "and how to judge by them"         'prompt | grep -q "Use these frames to judge what a person sees"'
check "and to look past the criteria"    'prompt | grep -q "LOOK PAST THE CRITERIA FIRST"'
check "no pieces: no piece clause"       '! prompt | grep -q "one piece of a long project"'
check "a frame shown is not attached twice" '[ "$(after -i | grep -c "/evidence/fp.png$")" = 1 ]'

echo "===== visual work gets a browser of the reviewer's own ====="
check "the browser server is configured" 'after -c | grep -q "^mcp_servers.review_browser.command="'
check "headless and isolated"            'after -c | grep "^mcp_servers.review_browser.args=" | grep -q "\"--headless\",\"--isolated\""'
check "it sends Google no usage statistics" 'after -c | grep "^mcp_servers.review_browser.args=" | grep -q "\"--no-usage-statistics\",\"--no-performance-crux\""'
check "only look-only tools are offered" 'after -c | grep "^mcp_servers.review_browser.enabled_tools=" | grep -q "take_screenshot"'
check "no script evaluation among them"  '! after -c | grep "^mcp_servers.review_browser.enabled_tools=" | grep -q "evaluate_script"'
check "each offered tool is approved"    'after -c | grep -q "^mcp_servers.review_browser.tools.click.approval_mode=\"approve\"$"'
check "the prompt tells it to look"      'prompt | grep -q "YOUR OWN BROWSER"'
mkcase; visual; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/fp.png"
show evidence/fp.png "1. рука тримає бластер" >/dev/null
SUPERVISOR_REVIEW_BROWSER=0 rungate s-eyes-2
check "=0: the reviewer was called"      '[ -s "$ARGV" ]'
check "=0: no browser"                   '! after -c | grep -q review_browser'
check "=0: frames still attached"        'after -i | grep -q "/evidence/fp.png$"'

echo "===== a clip arrives as frames ====="
if command -v ffmpeg >/dev/null 2>&1; then
  mkcase; visual; mkdir -p "$PROJ/evidence"
  ffmpeg -nostdin -loglevel error -f lavfi -i testsrc=duration=3:size=320x240:rate=10 -pix_fmt yuv420p "$PROJ/evidence/cast.mp4" 2>/dev/null
  show evidence/cast.mp4 "2. закид" >/dev/null
  rungate s-eyes-clip
  check "frames from the clip are attached"  '[ "$(after -i | grep -c "review-eyes/clip1-[0-9]*\.jpg$")" -ge 3 ]'
  check "they are real images"               'for f in $(after -i); do [ -s "$f" ] || exit 1; done'
  check "each says which clip and when"      'prompt | grep -q "з кліпу cast.mp4: 2. закид"'
  check "the clip itself is not attached"    '! after -i | grep -q "cast.mp4$"'
else
  echo "  (SKIP: no ffmpeg — the clip case did not run)"
fi

echo "===== an image the change added is attached unasked ====="
mkcase; plain; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/after.png"
( cd "$PROJ" && git add -A && git commit -qm shot )
rungate s-eyes-diff
check "the added image is attached"      'after -i | grep -q "/evidence/after.png$"'
check "and named as the change's own"    'prompt | grep -q "зображення, яке ця зміна додала або змінила: evidence/after.png"'

echo "===== a texture the change added is not a frame ====="
mkcase; plain; mkdir -p "$PROJ/evidence/textures/grass"
png "$PROJ/evidence/textures/grass/diff.png"; png "$PROJ/evidence/rock_nor_1k.png"; png "$PROJ/evidence/pier-view.png"
( cd "$PROJ" && git add -A && git commit -qm textures )
rungate s-eyes-tex
check "a texture folder is skipped"       '! after -i | grep -q "/textures/"'
check "a normal map is skipped"           '! after -i | grep -q "rock_nor_1k"'
check "a picture beside them is attached" 'after -i | grep -q "/evidence/pier-view.png$"'

echo "===== visual work with nothing shown: the reviewer is told, and judges it itself ====="
mkcase; visual
rungate s-eyes-none
check "no frames attached"               '! argv_has -i'
check "the prompt says NO FRAMES"        'prompt | grep -q "NO FRAMES"'
check "and how the worker shows one"     'prompt | grep -q "show-reviewer"'
check "frames are a tool, not a condition" 'prompt | grep -q "Frames are a tool, not a condition of acceptance"'
check "not every visual criterion is UNPROVEN" '! prompt | grep -q "Every criterion about what a person sees is UNPROVEN"'

echo "===== work that is not visual gets none of it ====="
mkcase; plain
rungate s-eyes-plain
check "no frames"                        '! argv_has -i'
check "no browser"                       '! grep -q review_browser "$ARGV"'
check "no visual block"                  '! prompt | grep -q "WHAT A PERSON SEES"'
check "the prompt still after --"        'argv_has -- && prompt | grep -q "HANDOFF | BLOCKED"'

echo "===== a long project: what an earlier piece broke still reopens work ====="
. "$ROOT/bin/lib/review-eyes.sh"; . "$ROOT/bin/lib/pieces.sh"
EYES="$(mktemp -d)"; REPOS+=("$EYES")
mkdir -p "$EYES/review-eyes"; printf '%s\t%s\n' "$EYES/grass.png" "трава біля води" > "$EYES/review-eyes/frames.tsv"
printf '%s' '{"pieces":[{"n":1,"title":"Ліс","state":"accepted"},{"n":2,"title":"Вода","state":"open"}]}' > "$EYES/pieces.json"
check "the piece clause is there"        'review_eyes_block "$EYES" 0 | grep -q "one piece of a long project"'
check "earlier pieces are not pre_existing" 'review_eyes_block "$EYES" 0 | grep -q "never \[pre_existing\]"'
check "taste does not reopen"            'review_eyes_block "$EYES" 0 | grep -q "matter of taste.*related_improvement"'
rm -f "$EYES/pieces.json"
check "without a plan, no piece clause"  '! review_eyes_block "$EYES" 0 | grep -q "one piece of a long project"'
check "but still look past the criteria" 'review_eyes_block "$EYES" 0 | grep -q "LOOK PAST THE CRITERIA FIRST"'
check "own screenshots too"              'review_eyes_block "$EYES" 1 | grep -q "looking past the criteria in them too"'

echo "===== P1–P5: something to look at, SEEN, «visually unverified», the eyes reviewer ====="
# The fake reviewer says SEEN only when told to; every prompt it gets is kept.
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  : > "$ARGV"; for a in "$@"; do printf '%s\n' "$a" >> "$ARGV"; done
  printf '%s\n=====\n' "${@: -1}" >> "$ARGV.all"
  echo "STATE: COMPLETE"; echo "VERDICT: PASS"
  [ -n "${FAKE_SEEN:-}" ] && echo "SEEN: $FAKE_SEEN"
  exit 0
fi
echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"
export FAKE_SEEN=""
gateout(){   # like rungate, its answer kept
  rm -f "$ARGV" "$ARGV.all"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
ui_change(){ printf 'export function App() {\n  return <main className="page">Привіт %s</main>\n}\n' "$RANDOM" > "$PROJ/src/App.tsx"; ( cd "$PROJ" && git add -A && git commit -qm ui ); }
declare_done(){ jq -nc --arg r "$RID" --arg n "$RANDOM" '{result:"succeeded_changes", summary:("x" + $n), run_id:$r, ts:"2026-12-22 12:00"}' > "$IDIR/$(printf 'outcome').json"; }
done_is(){ [ "$(cat "$IDIR/done" 2>/dev/null)" = "$1" ]; }

# P1: a visual change, no frame, no browser for the reviewer: back once, before any review.
mkcase; plain; ui_change; declare_done
out="$(SUPERVISOR_REVIEW_BROWSER=0 gateout s-p1a)"
check "P1: nothing to look at — sent back before the review" '[ ! -s "$ARGV" ] && printf "%s" "$out" | jq -r .reason | grep -q "рецензентові нема на що подивитися" && printf "%s" "$out" | jq -r .reason | grep -q "src/App.tsx"'
check "P1: and the run says so"          'grep -q "Рецензентові нема на що подивитися" "$IDIR/run-events.jsonl"'
FAKE_SEEN="код і нічого більше" SUPERVISOR_REVIEW_BROWSER=0 gateout s-p1b >/dev/null
check "P1: the second time it goes on to the review" '[ -s "$ARGV" ]'
mkcase; plain; ui_change; declare_done
FAKE_SEEN="http://127.0.0.1:4173 — головна з заголовком" gateout s-p1c >/dev/null
check "P1: with a browser of the reviewer's own it goes straight on" '[ -s "$ARGV" ] && after -c | grep -q review_browser'

# P2: the reviewer of a visual change is asked to say what it saw.
check "P2: the prompt asks for SEEN"     'prompt | grep -q "SAY WHAT YOU SAW" && prompt | grep -q "SEEN: NOTHING"'

# P3: PASS with nothing seen — asked once, then accepted marked visually unverified.
mkcase; plain; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/page.png"; show evidence/page.png "1. головна" >/dev/null; ui_change; declare_done
out="$(FAKE_SEEN="NOTHING" gateout s-p3a)"
check "P3: PASS with SEEN: NOTHING is not accepted" '! done_is passed && printf "%s" "$out" | jq -r .reason | grep -q "не бачив, як це виглядає"'
check "P3: the run says why"             'grep -q "Рецензент не бачив, як це виглядає" "$IDIR/run-events.jsonl"'
declare_done
out="$(FAKE_SEEN="NOTHING" gateout s-p3b)"
check "P3: the second time accepted"     'done_is passed'
check "P3: marked «visually unverified» on the run" 'grep -q "Прийнято, візуально не перевірено" "$IDIR/run-events.jsonl"'
mkcase; plain; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/page.png"; show evidence/page.png "1. головна" >/dev/null; ui_change; declare_done
out="$(FAKE_SEEN="" gateout s-p3c)"
check "P3: no SEEN line at all is nothing seen" '! done_is passed'
mkcase; plain; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/page.png"; show evidence/page.png "1. головна" >/dev/null; ui_change; declare_done
FAKE_SEEN="кадр 1: заголовок «Привіт» по центру" gateout s-p3d >/dev/null
check "P3: SEEN with what it saw: accepted plainly" 'done_is passed && ! grep -q "візуально не перевірено" "$IDIR/run-events.jsonl"'

# P4: a team reviewing a visual change has a reviewer of the look.
mkcase; plain; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/page.png"; show evidence/page.png "1. головна" >/dev/null; ui_change; declare_done
FAKE_SEEN="кадр 1 — заголовок по центру" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-p4a >/dev/null
check "P4: the team of a visual change has «What a person sees»" 'grep -q "YOUR FOCUS: Prioritize how it looks" "$ARGV.all" && [ "$(grep -c "^=====$" "$ARGV.all")" = 3 ]'
check "P4: and the verdict names it"      'jq -r ".members[].role" "$IDIR/review-team.json" | grep -qx eyes'

# P5: a change that is not visual: as before.
mkcase; plain; declare_done
out="$(SUPERVISOR_REVIEW_BROWSER=0 FAKE_SEEN="" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-p5)"
check "P5: not visual — no reminder, reviewed, accepted without SEEN" '[ -s "$ARGV" ] && done_is passed && ! grep -q "SAY WHAT YOU SAW" "$ARGV.all"'
check "P5: and no reviewer of the look in its team" '! grep -q "Prioritize how it looks" "$ARGV.all" && [ "$(grep -c "^=====$" "$ARGV.all")" = 2 ]'

echo "===== round 1 of the eyes piece: what counts as seen, per piece, the reason, one event ====="
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  : > "$ARGV"; for a in "$@"; do printf '%s\n' "$a" >> "$ARGV"; done
  printf '%s\n=====\n' "${@: -1}" >> "$ARGV.all"
  if [ "${FAKE_STATE:-}" = BLOCKED ]; then
    echo "STATE: BLOCKED"; echo "SEEN: NOTHING"; echo "Немає доступу до тестового сервера — потрібен ключ від директора"; exit 0
  fi
  echo "STATE: COMPLETE"; echo "VERDICT: PASS"
  [ -n "${FAKE_SEEN:-}" ] && echo "SEEN: $FAKE_SEEN"
  exit 0
fi
echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"
framed_ui(){ mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/page.png"; show evidence/page.png "1. головна" >/dev/null; ui_change; declare_done; }

for said in "NOTHING — no frames attached" "code only" "код і нічого більше"; do
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" gateout s-neg >/dev/null
  check "«SEEN: ${said}» is nothing seen: not accepted" '! done_is passed'
done
mkcase; plain; framed_ui
FAKE_SEEN="NOTHING — browser unavailable" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-neg-team >/dev/null
check "a team where every SEEN is an explained NOTHING: not accepted" '! done_is passed && [ "$(grep -c "^=====$" "$ARGV.all")" = 3 ]'
check "sent back as a retry on the review's line"  'grep "\"gate.review\"" "$IDIR/run-events.jsonl" | grep "\"retrying\"" | grep -q "не бачив, як це виглядає"'

# Two visual pieces of one dispatch: the second is asked again, not waved through on the first's marks.
mkcase; plain
printf '{"id":"D-EYES","task":"x"}' > "$IDIR/dispatch.json"
piece(){ ( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/bin/piece.sh" "$@" ); }
piece plan "Головна" "Профіль" >/dev/null; piece start -- "заголовок" >/dev/null
framed_ui
FAKE_SEEN="NOTHING" gateout s-pc1a >/dev/null; declare_done
FAKE_SEEN="NOTHING" gateout s-pc1b >/dev/null
check "piece 1: asked once, then accepted visually unverified" '[ "$(pieces_json "$IDIR" | jq -r ".pieces[0].state")" = accepted ] && grep -q "Прийнято, візуально не перевірено" "$IDIR/run-events.jsonl"'
piece start -- "аватар" >/dev/null
ui_change; show evidence/page.png "2. профіль" >/dev/null; declare_done
out="$(FAKE_SEEN="NOTHING" gateout s-pc2a)"
check "piece 2: its unseen PASS is asked about again" '[ "$(pieces_json "$IDIR" | jq -r ".pieces[1].state")" = open ] && printf "%s" "$out" | jq -r .reason | grep -q "не бачив, як це виглядає"'
rm -f "$IDIR/dispatch.json"

# A change that is not visual in a project marked visual, with a frame attached: no SEEN asked.
mkcase; visual; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/page.png"; show evidence/page.png "1. головна" >/dev/null; declare_done
FAKE_SEEN="" gateout s-nonvis >/dev/null
check "not visual by its diff (visual RunSpec, a frame): no SEEN asked, accepted" '! grep -q "SAY WHAT YOU SAW" "$ARGV.all" && done_is passed'

# A visual BLOCKED: the reason the person reads is the blocker, not the SEEN line.
mkcase; plain; framed_ui
FAKE_STATE=BLOCKED gateout s-blocked >/dev/null
check "BLOCKED after SEEN: the person reads the blocker" 'done_is needs-user && grep -q "Немає доступу до тестового сервера" "$IDIR/run-events.jsonl" && ! grep "\"run\"" "$IDIR/run-events.jsonl" | grep -q "SEEN: NOTHING"'

# The unverified acceptance is said once, and only when acceptance happened.
mkcase; plain; framed_ui
FAKE_SEEN="NOTHING" gateout s-once-a >/dev/null; declare_done
FAKE_SEEN="NOTHING" gateout s-once-b >/dev/null
check "an ordinary run: «visually unverified» said exactly once" 'done_is passed && [ "$(grep -c "Прийнято, візуально не перевірено" "$IDIR/run-events.jsonl")" = 1 ]'
mkcase; plain
printf '{"id":"D-DIRTY","task":"x"}' > "$IDIR/dispatch.json"
piece plan "Головна" >/dev/null; piece start -- "заголовок" >/dev/null
framed_ui
FAKE_SEEN="NOTHING" gateout s-dirty-a >/dev/null; declare_done
echo "uncommitted $RANDOM" >> "$PROJ/src/app.ts"
out="$(FAKE_SEEN="NOTHING" gateout s-dirty-b)"
check "a piece not committed: not accepted, and no «accepted» said" 'printf "%s" "$out" | jq -r .reason | grep -q "не закомічена" && ! grep -q "Прийнято, візуально не перевірено" "$IDIR/run-events.jsonl"'
rm -f "$IDIR/dispatch.json"

echo "===== round 2 of the eyes piece: only a named frame or page is seen; a shown product asset is still the look ====="
for said in "Browser unavailable, no frames attached" "I could not open the browser" "Кадрів немає, браузер недоступний"; do
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" gateout s-neg2 >/dev/null
  check "«SEEN: ${said}»: nothing seen, not accepted" '! done_is passed'
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-neg2-team >/dev/null
  check "…nor by a team saying it" '! done_is passed'
done
mkcase; plain; framed_ui
FAKE_SEEN="frame 1: заголовок «Привіт» по центру" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-pos-team >/dev/null
check "a team naming frame 1: seen, accepted"     'done_is passed'

# A logo the product ships, replaced and shown to the reviewer: still a change to the look.
mkcase; plain
mkdir -p "$PROJ/src/assets"; png "$PROJ/src/assets/logo.png"; ( cd "$PROJ" && git add -A && git commit -qm logo ); git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"
png "$PROJ/src/assets/logo.png"; ( cd "$PROJ" && git add -A && git commit -qm new-logo )
show src/assets/logo.png "1. новий логотип" >/dev/null; declare_done
FAKE_SEEN="frame 1: новий логотип" gateout s-logo >/dev/null
check "a shipped logo replaced and shown: visual (SEEN asked)" 'grep -q "SAY WHAT YOU SAW" "$ARGV.all"'
# A screenshot made to be shown, in an evidence folder: not the look.
mkcase; plain; mkdir -p "$PROJ/evidence"; png "$PROJ/evidence/shot.png"; ( cd "$PROJ" && git add -A && git commit -qm shot )
show evidence/shot.png "1. екран" >/dev/null; declare_done
FAKE_SEEN="" gateout s-shot >/dev/null
check "a committed screenshot in evidence/ shown: not visual"   '! grep -q "SAY WHAT YOU SAW" "$ARGV.all" && done_is passed'

echo "===== round 3 of the eyes piece: the form, failures, a product folder named screens ====="
for said in "Could not open http://localhost:3000 — connection refused" "Frame 1 failed to load" "frame 1"; do
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" gateout s-neg3 >/dev/null
  check "«SEEN: ${said}»: nothing seen, not accepted" '! done_is passed'
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-neg3-team >/dev/null
  check "…nor by a team saying it" '! done_is passed'
done
mkcase; plain; framed_ui
FAKE_SEEN="http://127.0.0.1:4173/login — форма входу з помилкою під полем" gateout s-pos3 >/dev/null
check "a page by its address and a visible error described: seen, accepted" 'done_is passed'
for said in "frame 1 — the form shows Login failed under the password field" "frame 2 — error toast \"Upload failed\" over the list" "frame 1 — the form shows an error toast “Failed to load data” above the list" "кадр 2 — тост «Не вдалося завантажити дані» над списком" "кадр 1 — порожній список із кнопкою «Додати»" "frame 1 — empty state with a centered Add button" "frame 1 — white card on grey background with the logo"; do
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" gateout s-pos-failword >/dev/null
  check "«SEEN: ${said}»: a visible state described is seen, accepted" 'done_is passed'
done
for said in "frame 1 — page is blank" "кадр 1 — сторінка не завантажилась" "кадр 1 — не вдалося переглянути" "http://localhost:4173 — unavailable" "NOTHING — no frames" "код і нічого більше" "кадр 1 — сторінка порожня" "http://localhost:4173" "кадр 1 — не бачив" "кадр 1 — немає доступу" "frame 1 — not available" "frame 1 — blank"; do
  mkcase; plain; framed_ui
  out="$(FAKE_SEEN="$said" gateout s-neg-blank)"
  check "«SEEN: ${said}»: nothing seen, asked for frames (P3)" '! done_is passed && printf "%s" "$out" | jq -r .reason | grep -q "не бачив, як це виглядає"'
  declare_done
  FAKE_SEEN="$said" gateout s-neg-blank2 >/dev/null
  check "…then accepted marked «visually unverified»" 'done_is passed && grep -q "Прийнято, візуально не перевірено" "$IDIR/run-events.jsonl"'
  mkcase; plain; framed_ui
  FAKE_SEEN="$said" SUPERVISOR_REVIEW_TEAM="contract security" gateout s-neg-blank-team >/dev/null
  check "…nor by a team saying it" '! done_is passed'
done
mkcase; plain
mkdir -p "$PROJ/src/screens/Login"; png "$PROJ/src/screens/Login/logo.png"; ( cd "$PROJ" && git add -A && git commit -qm logo ); git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"
png "$PROJ/src/screens/Login/logo.png"; ( cd "$PROJ" && git add -A && git commit -qm new-logo )
show src/screens/Login/logo.png "1. логотип входу" >/dev/null; declare_done
FAKE_SEEN="frame 1 — новий логотип" gateout s-screens >/dev/null
check "a product image under src/screens/, replaced and shown: still visual" 'grep -q "SAY WHAT YOU SAW" "$ARGV.all"'

echo
echo "review eyes: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
