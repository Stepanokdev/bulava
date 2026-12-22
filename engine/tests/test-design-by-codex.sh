#!/bin/bash
# Design is Codex's, every time (20 Dec, the director: "коли справа стосується дизайну, треба щоб цим
# завжди займався кодекс; якщо є скіл imagen — щоб кодекс його використовував для асетів").
#   • `consult-codex --design`: Codex writes the visual change as a patch, read-only, and names the
#     images it made with its imagegen skill; the engine copies those into the project — only files of
#     THIS call's own session folder (named by the thread id it reports), only real images, never a
#     link, only inside the repository and the run's fence (not an audit, inside write_paths, a
#     folder the run may write), never over a file that is there
#   • without imagegen Codex is told so and says what it used instead
#   • the gate sends a change to what a person sees back once when no design of Codex's that is in
#     the tree now covers it, before anything is verified or reviewed; the second time it goes on and
#     the review is told who wrote the look. Visual is decided by what changed: markup in a plain
#     src/App.js is visual, a logic-only change in a component's test is not
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/bin"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export SUPERVISOR_STATE_DIR="$TMP/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true CODEX_SESSIONS_DIR="$TMP/sessions"
export CODEX_HOME="$TMP/codex-home"; mkdir -p "$CODEX_HOME/skills/.system/imagegen" "$CODEX_HOME/generated_images"
printf -- '---\nname: imagegen\n---\n' > "$CODEX_HOME/skills/.system/imagegen/SKILL.md"
pass=0; fail=0
ok()  { printf '  \xe2\x9c\x85 %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  \xe2\x9d\x8c %s\n' "$1"; fail=$((fail + 1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1 [$2]"; fi; }

PROJ="$TMP/project"; mkdir -p "$PROJ/src" "$PROJ/assets"
git -C "$PROJ" init -q
printf 'body { color: black; }\n' > "$PROJ/style.css"
printf 'def total(): return 1\n' > "$PROJ/src/calc.py"
printf 'export function App() {\n  return null\n}\n' > "$PROJ/src/App.js"
printf 'test("adds", () => {\n  expect(1 + 1).toBe(2)\n})\n' > "$PROJ/src/Button.test.tsx"
printf 'OLD-HERO\n' > "$PROJ/assets/taken.png"
git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm init
OUTSIDE="$TMP/outside"; mkdir -p "$OUTSIDE"; ln -s "$OUTSIDE" "$PROJ/linked"

mkdir -p "$TMP/stub" "$TMP/rec"; export REC="$TMP/rec"
# A Codex stand-in: JSON events on stdout (the thread id first, as codex exec --json gives it), the
# answer into -o. A design call makes its image in its own session folder; STUB_* choose what it names.
cat > "$TMP/stub/codex" <<'STUB'
#!/bin/bash
[ "${1:-}" = login ] && { echo "Logged in using ChatGPT"; exit 0; }
out=""; prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
prompt="$(cat)"
n=$(( $(ls "$REC" | grep -c '\.prompt$') + 1 ))
printf '%s' "$prompt" > "$REC/codex-$n.prompt"; printf '%s\n' "$*" > "$REC/codex-$n.argv"
thread="thread-$n-$RANDOM"
printf '{"type":"thread.started","thread_id":"%s"}\n' "$thread"
case "$prompt" in
  *"WHAT CLAUDE ASKS YOU TO DESIGN"*)
    sess="$CODEX_HOME/generated_images/$thread"; mkdir -p "$sess"
    printf '\x89PNG\r\n\x1a\nNEW-IMAGE-%s' "$n" > "$sess/exec-hero.png"
    gen="${STUB_GEN:-$sess/exec-hero.png}"
    [ -n "${STUB_GEN_IN_SESSION:-}" ] && { eval "$STUB_GEN_IN_SESSION"; gen="$sess/odd.png"; }
    answer="===PATCH===
diff --git a/style.css b/style.css
--- a/style.css
+++ b/style.css
@@ -1 +1,2 @@
 body { color: black; }
+.hero { background: url(assets/hero.png); }
===END===
===ASSET=== $gen -> ${STUB_DEST:-assets/hero.png}
${STUB_EXTRA_DEST:+===ASSET=== $gen -> $STUB_EXTRA_DEST}
Додав .hero у style.css; покажи головний екран на 1280 і 390."
    [ "${STUB_APP:-0}" = 1 ] && answer="===PATCH===
diff --git a/src/App.js b/src/App.js
--- a/src/App.js
+++ b/src/App.js
@@ -1,3 +1,3 @@
 export function App() {
-  return null
+  return <main className=\"page\">Привіт</main>
 }
===END===
Головна сторінка."
    [ -n "${STUB_PATCH_FILE:-}" ] && answer="===PATCH===
$(cat "$STUB_PATCH_FILE")
===END===
${STUB_WITH_ASSET:+===ASSET=== $gen -> ${STUB_DEST:-assets/hero.png}}
Дизайн."
    [ "${STUB_CARD:-0}" = 1 ] && answer="===PATCH===
diff --git a/style.css b/style.css
--- a/style.css
+++ b/style.css
@@ -2,3 +2,4 @@
 .card {
   color: red;
+  padding: 8px;
 }
===END===
Відступ у картці."
    [ -n "${STUB_UNAVAILABLE:-}" ] && answer="===PATCH===
diff --git a/style.css b/style.css
--- a/style.css
+++ b/style.css
@@ -1 +1,2 @@
 body { color: black; }
+.hero { background: linear-gradient(#fff, #eee); }
===END===
===ASSETS-UNAVAILABLE=== $STUB_UNAVAILABLE
Градієнт замість зображення." ;;
  *"HANDOFF | BLOCKED"*)
    : > "$REC/reviewed"; printf '%s' "$prompt" > "$REC/review.prompt"
    answer="STATE: COMPLETE
VERDICT: PASS" ;;
  *) answer="VERDICT: PASS" ;;
esac
[ -n "$out" ] && printf '%s\n' "$answer" > "$out"
exit 0
STUB
chmod +x "$TMP/stub/codex"; export PATH="$TMP/stub:$PATH" SUPERVISOR_CODEX_BIN="$TMP/stub/codex"

. "$BIN/supervisor-lib.sh"
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
printf '%s\n' RUN-D > "$IDIR/run-id"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
jq -n '{id:"D-1",task:"онови головний екран"}' > "$IDIR/dispatch.json"
design(){ ( cd "${DESIGN_IN:-$PROJ}" && ORCHESTRATOR_RUN_ID=RUN-D bash "$BIN/consult-codex.sh" --design "$@" 2>&1 ); }

echo "===== consult-codex --design: a patch and the image of this call ====="
out="$(design "головний екран з ілюстрацією")"; rc=$?
check "it answers (exit 0) with a patch that applies"     '[ "$rc" = 0 ] && printf "%s" "$out" | grep -q "Накладається чисто"'
check "the image Codex made in this call is in the project" 'grep -q "NEW-IMAGE" "$PROJ/assets/hero.png"'
check "…and Claude is told where"                          'printf "%s" "$out" | grep -q "Зображення Codex: assets/hero.png"'
check "and to show the review the states"                  'printf "%s" "$out" | grep -q "show-reviewer"'
dp="$(ls -t $(grep -l "WHAT CLAUDE ASKS YOU TO DESIGN" "$REC"/*.prompt) | head -1)"
check "the prompt tells Codex to use imagegen for new raster images" 'grep -q "imagegen skill (the built-in image_gen tool)" "$dp"'
check "the call is read-only"                              'grep -q -- "--sandbox read-only" "${dp%.prompt}.argv"'
check "the patch itself was not applied by Codex"          'git -C "$PROJ" diff --quiet -- style.css'
check "the call is recorded for the gate, with its image and its repository" \
  '[ "$(jq -s "length" "$IDIR/design-consults.jsonl")" = 1 ] && jq -e "(.images | length) == 1 and .applies == true and .dispatch_id == \"D-1\" and (.root | length > 0)" "$IDIR/design-consults.jsonl" >/dev/null'

echo "===== only an image of this call, only a real one, never a link ====="
OTHER="$CODEX_HOME/generated_images/another-call"; mkdir -p "$OTHER"
printf '\x89PNG\r\n\x1a\nOTHER-CALL' > "$OTHER/fresh.png"
out="$(STUB_GEN="$OTHER/fresh.png" STUB_DEST=assets/other.png design "чужа сесія")"
check "a fresh image of another call, at the same moment, is not taken" '[ ! -e "$PROJ/assets/other.png" ] && printf "%s" "$out" | grep -q "не з теки зображень цього виклику"'
printf '\x89PNG\r\n\x1a\nSECRET' > "$OUTSIDE/secret.png"
out="$(STUB_GEN_IN_SESSION='ln -s "$OUTSIDE/secret.png" "$sess/odd.png"' STUB_DEST=assets/linked.png design "посилання")"
check "a link in the call's folder to a file outside is not followed" '[ ! -e "$PROJ/assets/linked.png" ] && printf "%s" "$out" | grep -q "не звичайний файл"'
out="$(STUB_GEN_IN_SESSION='printf "not an image" > "$sess/odd.png"' STUB_DEST=assets/fake.png design "не зображення")"
check "a file named .png that is not an image is not copied" '[ ! -e "$PROJ/assets/fake.png" ] && printf "%s" "$out" | grep -q "це не зображення"'

echo "===== never over a file, never out of the repository or the run's fence ====="
out="$(STUB_DEST=assets/taken.png design "ще раз")"
check "an existing image is kept"                          'grep -q "OLD-HERO" "$PROJ/assets/taken.png"'
check "…the new one lies beside it as -v2, and Claude is told to point at it" 'grep -q "NEW-IMAGE" "$PROJ/assets/taken-v2.png" && printf "%s" "$out" | grep -q "taken-v2.png"'
out="$(STUB_DEST=linked/escape.png design "через посилання")"
check "a destination through a link out of the repository is refused" '[ ! -e "$OUTSIDE/escape.png" ] && printf "%s" "$out" | grep -q "символьне посилання"'
out="$(STUB_DEST=../escape.png design "назовні")"
check "and one with .. in it"                              '[ ! -e "$TMP/escape.png" ] && printf "%s" "$out" | grep -q "без «..»"'
printf '%s' '{"schema":1,"mode":"patch","write_paths":["src/**"]}' > "$IDIR/runspec.json"
out="$(STUB_DEST=assets/fenced.png design "поза write_paths")"
check "an image outside the run's write_paths is refused"  '[ ! -e "$PROJ/assets/fenced.png" ] && printf "%s" "$out" | grep -q "поза write_paths"'
out="$(STUB_DEST=src/inside.png design "у write_paths")"
check "…and one inside them is taken"                      '[ -e "$PROJ/src/inside.png" ]'
printf '%s' '{"schema":1,"mode":"audit"}' > "$IDIR/runspec.json"
out="$(STUB_DEST=assets/audit.png design "аудит")"
check "an audit writes nothing into the repository"        '[ ! -e "$PROJ/assets/audit.png" ] && printf "%s" "$out" | grep -q "режимі аудиту"'
# write_paths that allow exactly one name: the name is taken, and its -v2 sibling is outside them.
printf '%s' '{"schema":1,"mode":"patch","write_paths":["assets/taken.png"]}' > "$IDIR/runspec.json"
before_v="$(ls "$PROJ/assets" | wc -l)"
out="$(STUB_DEST=assets/taken.png design "точна назва")"
check "a sibling name outside write_paths is not made either" '[ "$(ls "$PROJ/assets" | wc -l)" = "$before_v" ] && grep -q "OLD-HERO" "$PROJ/assets/taken.png" && printf "%s" "$out" | grep -q "поза write_paths прогону — не кладу ні туди, ні поверх"'
rm -f "$IDIR/runspec.json"
FOREIGN="$TMP/foreign-repo"; mkdir -p "$FOREIGN"; git -C "$FOREIGN" init -q; printf 'x\n' > "$FOREIGN/a.css"
# The stand-in's design patches style.css: there for it to apply, since a design that does not apply
# takes its images back out.
printf 'body { color: black; }\n' > "$FOREIGN/style.css"
git -C "$FOREIGN" add -A; git -C "$FOREIGN" -c user.email=t@t -c user.name=t commit -qm i
out="$(DESIGN_IN="$FOREIGN" STUB_DEST=assets/there.png design "чужий репозиторій")"
check "a repository that is not the run's and not open to it gets nothing" '[ ! -e "$FOREIGN/assets/there.png" ] && printf "%s" "$out" | grep -q "не належить прогону"'
# A sibling repository the director opened to the run: a broad run may write there, a scoped one not
# (the write-gate's own rule).
printf '%s\n' "$(cd "$FOREIGN" && pwd -P)" > "$IDIR/writable-dirs"
out="$(DESIGN_IN="$FOREIGN" STUB_DEST=assets/opened.png design "відкрита тека")"
check "a broad run writes into a folder opened to it"    '[ -e "$FOREIGN/assets/opened.png" ]'
printf '%s' '{"schema":1,"mode":"patch","write_paths":["assets/**"]}' > "$IDIR/runspec.json"
out="$(DESIGN_IN="$FOREIGN" STUB_DEST=assets/scoped.png design "відкрита тека, режим patch")"
check "a scoped run does not, though the folder is opened" '[ ! -e "$FOREIGN/assets/scoped.png" ] && printf "%s" "$out" | grep -q "пише лише у свій проєкт"'
rm -f "$IDIR/runspec.json" "$IDIR/writable-dirs"

echo "===== without imagegen: Codex is told, and says what it used instead ====="
rm -rf "$CODEX_HOME/skills/.system/imagegen"
out="$(STUB_UNAVAILABLE="no imagegen skill — used instead: CSS-градієнт від білого до сірого" design "без зображень")"
dp="$(ls -t $(grep -l "WHAT CLAUDE ASKS YOU TO DESIGN" "$REC"/*.prompt) | head -1)"
check "the prompt says there is no image skill and asks what was used instead" 'grep -q "you have no image generation skill here" "$dp" && grep -q "used instead: <what you used in its place>" "$dp"'
check "Claude is told what Codex used instead"             'printf "%s" "$out" | grep -q "used instead: CSS-градієнт від білого до сірого"'
out="$(STUB_UNAVAILABLE="no imagegen skill" design "без заміни")"
check "an answer that does not say what replaced the image is pointed out" 'printf "%s" "$out" | grep -q "Codex не назвав, чим замінив"'
check "recorded as such"                                   '[ "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .images_status)" = unavailable ]'

echo "===== the gate: is the change's look Codex's design? ====="
TR="$TMP/tr.jsonl"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово"}]}}' > "$TR"
rungate(){
  rm -f "$REC/reviewed" "$REC/review.prompt"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID=RUN-D SUPERVISOR_VERIFIER_ENABLED=0 "$ROOT/hooks/review-gate.sh" 2>/dev/null
}
newcase(){   # $1=what the worker does  $2=a new dispatch id
  git -C "$PROJ" reset -q --hard "$(cat "$IDIR/base-sha")"; git -C "$PROJ" clean -qfd
  rm -f "$IDIR/design-consults.jsonl" "$IDIR/design-reminded" "$IDIR/done" "$IDIR/done-digest" "$SUPERVISOR_STATE_DIR"/rounds-* 2>/dev/null
  jq -n --arg id "$2" '{id:$id,task:"задача"}' > "$IDIR/dispatch.json"
  eval "$1"
  git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm w
  jq -nc --arg r RUN-D --arg n "$RANDOM" '{result:"succeeded_changes", summary:("x" + $n), run_id:$r, ts:("2026-12-20 18:" + $n)}' > "$IDIR/outcome.json"
}
sent_back(){ [ ! -e "$REC/reviewed" ] && printf "%s" "$1" | jq -r .reason 2>/dev/null | grep -q "дизайн у цій задачі пише Codex"; }

newcase 'printf ".card { padding: 4px; }\n" >> "$PROJ/style.css"' D-2
out="$(rungate s1)"
check "Claude's own CSS: sent back once, before any review, naming the file" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "style.css"'
out="$(rungate s1)"
check "the second time it goes on to the review"           '[ -e "$REC/reviewed" ]'
check "and the review is told who wrote the look"          'grep -q "DESIGN AUTHOR: the visual part of this change was written by Claude" "$REC/review.prompt"'

# Codex's design applied as it came: the call is made in this dispatch, the patch applied and committed.
newcase 'jq -n "{id:\"D-3\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-3
out="$(rungate s2)"
check "Codex's design, applied, goes straight to the review" '[ -e "$REC/reviewed" ] && ! grep -q "DESIGN AUTHOR" "$REC/review.prompt"'

newcase 'jq -n "{id:\"D-4\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; printf ".mine { margin: 0; }\n" >> "$PROJ/style.css"' D-4
out="$(rungate s3)"
check "a design asked for and NOT applied (Claude wrote its own) is sent back" 'sent_back "$out"'

newcase 'jq -n "{id:\"D-5\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; P="$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; jq -c ".applies = false" "$IDIR/design-consults.jsonl" > "$IDIR/dc.tmp" && mv "$IDIR/dc.tmp" "$IDIR/design-consults.jsonl"; git -C "$PROJ" apply --recount "$P"' D-5
out="$(rungate s4)"
check "a design recorded as not applying does not count"    'sent_back "$out"'

newcase 'jq -n "{id:\"D-6\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; printf "export function App() {\n  return <main className=\"page\">Привіт</main>\n}\n" > "$PROJ/src/App.js"' D-6
out="$(rungate s5)"
check "Codex designed one screen, Claude another: sent back for the other" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/App.js"'

newcase 'printf "export function App() {\n  return <main className=\"page\">Привіт</main>\n}\n" > "$PROJ/src/App.js"' D-7
out="$(rungate s6)"
check "markup in a plain src/App.js is a visual change"    'sent_back "$out"'

# A design of Codex's already in the base of this part, and Claude adds a style of his own beside it.
newcase 'jq -n "{id:\"D-10\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-10
git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"        # the design is in the base now
printf ".mine { margin: 0; }\n" >> "$PROJ/style.css"; git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm mine
out="$(rungate s9)"
check "a design already in the base does not cover a style added beside it" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "style.css"'
git -C "$PROJ" reset -q --hard HEAD~2; git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"

# His patch put `padding: 8px;` in `.card`; the worker put the same line in `.banner`. The line is in
# the file, but not where his design put it: not his design (review of 20 Dec).
blocks(){
  git -C "$PROJ" reset -q --hard "$(cat "$IDIR/base-sha")"
  printf 'body { color: black; }\n.card {\n  color: red;\n}\n.banner {\n  color: red;\n}\n' > "$PROJ/style.css"
  git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm blocks
  BASE_BEFORE_BLOCKS="$(cat "$IDIR/base-sha")"; git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"
}
blocks
newcase 'jq -n "{id:\"D-15\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_CARD=1 design "картка" >/dev/null; python3 -c "import sys; p=sys.argv[1]; t=open(p).read(); open(p,\"w\").write(t.replace(\".banner {\n  color: red;\n\", \".banner {\n  color: red;\n  padding: 8px;\n\"))" "$PROJ/style.css"' D-15
check "his patch recorded as applying to the card"          '[ "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .applies)" = true ]'
out="$(rungate s14)"
check "his line put in another block is not his design: sent back" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "style.css"'
# A hunk moved by a line of Claude's above it still counts: the App.js case above (D-13), at line 1.

# His patch applied, and Claude adds a second `padding: 8px;` of his own in .banner: one of his does
# not cover two (review of 21 Dec).
newcase 'jq -n "{id:\"D-17\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_CARD=1 design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; python3 -c "import sys; p=sys.argv[1]; t=open(p).read(); open(p,\"w\").write(t.replace(\".banner {\n  color: red;\n\", \".banner {\n  color: red;\n  padding: 8px;\n\"))" "$PROJ/style.css"' D-17
out="$(rungate s16)"
check "his patch applied plus a copy of his line in another block: sent back" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "Не з дизайну Codex: style.css: + padding: 8px;"'
newcase 'jq -n "{id:\"D-18\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_CARD=1 design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-18
out="$(rungate s17)"
check "his patch applied as it came: his design"           '[ -e "$REC/reviewed" ] && ! grep -q "DESIGN AUTHOR" "$REC/review.prompt"'

# Two designs of his, one after the other: red → blue, then blue → green. The first no longer
# reverses on its own; together they explain the change (review of 21 Dec).
printf '%s\n' 'diff --git a/style.css b/style.css' '--- a/style.css' '+++ b/style.css' '@@ -2,3 +2,3 @@' ' .card {' '-  color: red;' '+  color: blue;' ' }' > "$TMP/red-blue.patch"
printf '%s\n' 'diff --git a/style.css b/style.css' '--- a/style.css' '+++ b/style.css' '@@ -2,3 +2,3 @@' ' .card {' '-  color: blue;' '+  color: green;' ' }' > "$TMP/blue-green.patch"
newcase 'jq -n "{id:\"D-19\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/red-blue.patch" design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; STUB_PATCH_FILE="$TMP/blue-green.patch" design "картка ще раз" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-19
out="$(rungate s18)"
check "two designs of his in a row (red → blue → green): his design" '[ "$(grep -c . "$IDIR/design-consults.jsonl")" = 2 ] && grep -q "color: green" "$PROJ/style.css" && [ -e "$REC/reviewed" ] && ! sent_back "$out"'

# Forty files of his and a forty-first of Claude's, sorted last: every visual file is checked.
python3 - "$TMP/many.patch" <<'PYM'
import sys
out = []
for i in range(1, 41):
    out += [f"diff --git a/a{i:02d}.css b/a{i:02d}.css", "new file mode 100644", "--- /dev/null", f"+++ b/a{i:02d}.css", "@@ -0,0 +1 @@", f"+.a{i:02d} {{ color: red; }}"]
open(sys.argv[1], "w").write("\n".join(out) + "\n")
PYM
newcase 'jq -n "{id:\"D-20\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/many.patch" design "сорок блоків" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; printf ".zz { margin: 0; }\n" > "$PROJ/zz.css"' D-20
out="$(rungate s19)"
check "a 41st visual file of Claude's after forty of his: sent back, named" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "Не з дизайну Codex: zz.css"'

git -C "$PROJ" reset -q --hard "$BASE_BEFORE_BLOCKS"; printf '%s\n' "$BASE_BEFORE_BLOCKS" > "$IDIR/base-sha"

# His image, then other bytes saved under its name: not his image any more (review of 21 Dec).
newcase 'jq -n "{id:\"D-21\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-21
check "the design recorded its image with its bytes"       '[ -n "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r ".images[0].sha256 // empty")" ]'
out="$(rungate s20)"
check "his image as he made it: his design"               '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
newcase 'jq -n "{id:\"D-22\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; f="$(tail -1 "$IDIR/design-consults.jsonl" | jq -r ".images[0].file")"; printf "\x89PNG\r\n\x1a\nCLAUDES-OWN" > "$f"' D-22
out="$(rungate s21)"
check "another image saved under his image's name: sent back" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "not the image Codex"'

# A line is visual by where it stands too: a colour inside a Vue <style>, a property inside a JSX
# style={{ … }} over several lines, a SwiftUI modifier. A logic line in the same files is not.
printf '<template>\n  <div class="card">Привіт</div>\n</template>\n<script>\nexport default { data() { return { n: 1 } } }\n</script>\n<style>\n.card {\n  color: black;\n}\n</style>\n' > "$PROJ/src/Card.vue"
printf 'export function Box({ items }) {\n  const n = items.length\n  return <div style={{\n    backgroundColor: "white",\n    fontSize: 14,\n  }}>{n}</div>\n}\n' > "$PROJ/src/Box.jsx"
printf 'struct Card: View {\n  var body: some View {\n    Text("Привіт")\n      .padding()\n  }\n}\nfunc total(_ xs: [Int]) -> Int { xs.reduce(0, +) }\n' > "$PROJ/src/Card.swift"
git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm ui-files; BASE_BEFORE_UI="$(cat "$IDIR/base-sha")"; git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"
newcase 'sed -i.bak "s/  color: black;/  color: red;/" "$PROJ/src/Card.vue"; rm -f "$PROJ/src/Card.vue.bak"' D-23
out="$(rungate s22)"
check "only a colour inside a Vue <style>: visual, sent back" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/Card.vue"'
newcase 'sed -i.bak "s/n: 1/n: 2/" "$PROJ/src/Card.vue"; rm -f "$PROJ/src/Card.vue.bak"' D-24
rungate s23 >/dev/null
check "only the Vue script: not visual"                   '[ -e "$REC/reviewed" ]'
newcase 'sed -i.bak "s/backgroundColor: \"white\"/backgroundColor: \"red\"/" "$PROJ/src/Box.jsx"; rm -f "$PROJ/src/Box.jsx.bak"' D-25
out="$(rungate s24)"
check "a property inside a JSX style={{ … }} over lines: visual, sent back" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/Box.jsx"'
newcase 'sed -i.bak "s/const n = items.length/const n = items.length + 1/" "$PROJ/src/Box.jsx"; rm -f "$PROJ/src/Box.jsx.bak"' D-26
rungate s25 >/dev/null
check "a logic line beside it: not visual"                '[ -e "$REC/reviewed" ]'
newcase 'sed -i.bak "s/      .padding()/      .padding()\n      .blur(radius: 8)/" "$PROJ/src/Card.swift"; rm -f "$PROJ/src/Card.swift.bak"' D-27
out="$(rungate s26)"
check "a SwiftUI .blur added: visual, sent back"          'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/Card.swift"'
newcase 'sed -i.bak "s/xs.reduce(0, +)/xs.reduce(1, +)/" "$PROJ/src/Card.swift"; rm -f "$PROJ/src/Card.swift.bak"' D-28
rungate s27 >/dev/null
check "a logic line in the same Swift file: not visual"  '[ -e "$REC/reviewed" ]'
git -C "$PROJ" reset -q --hard "$BASE_BEFORE_UI"; printf '%s\n' "$BASE_BEFORE_UI" > "$IDIR/base-sha"

echo "===== round of 22 Dec: logic inside his hunk, images, pieces, languages ====="
rebase_here(){ git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm "$1"; git -C "$PROJ" rev-parse HEAD > "$IDIR/base-sha"; }
KEEP_BASE="$(cat "$IDIR/base-sha")"

# A logic line inside the context of his hunk, changed after it was applied: still his markup.
printf 'export function App() {\n  const n = 1\n  return null\n}\n' > "$PROJ/src/App.js"; rebase_here app-logic
printf '%s\n' 'diff --git a/src/App.js b/src/App.js' '--- a/src/App.js' '+++ b/src/App.js' '@@ -1,4 +1,4 @@' ' export function App() {' '   const n = 1' '-  return null' '+  return <main className="page">Привіт</main>' ' }' > "$TMP/app-markup.patch"
newcase 'jq -n "{id:\"D-30\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/app-markup.patch" design "головна" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; sed -i.bak "s/const n = 1/const n = items.length/" "$PROJ/src/App.js"; rm -f "$PROJ/src/App.js.bak"' D-30
out="$(rungate s30)"
check "a logic line changed inside his hunk: still his design" '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
newcase 'jq -n "{id:\"D-31\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/app-markup.patch" design "головна" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; sed -i.bak "s/Привіт/Вітаю/" "$PROJ/src/App.js"; rm -f "$PROJ/src/App.js.bak"' D-31
out="$(rungate s31)"
check "…but his markup changed by Claude: sent back"      'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/App.js"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# His image's name is taken: it lands as hero-v2.png and his patch names hero-v2.png; applied, it is his.
printf '\x89PNG\r\n\x1a\nOLD' > "$PROJ/assets/hero.png"; rebase_here hero-taken
newcase 'jq -n "{id:\"D-32\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" > "$TMP/d32.out"; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-32
check "a taken name: the image lands beside it and his patch names it" '[ -f "$PROJ/assets/hero-v2.png" ] && grep -q "assets/hero-v2.png" "$PROJ/style.css" && grep -q "патч Codex уже посилається" "$TMP/d32.out"'
out="$(rungate s32)"
check "…and the gate takes it as his, no reminder"         '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# A design that does not apply leaves no image behind; the retry lays its own under the same name.
printf '%s\n' 'diff --git a/style.css b/style.css' '--- a/style.css' '+++ b/style.css' '@@ -1 +1,2 @@' ' nothing like this here' '+.hero { background: url(assets/hero.png); }' > "$TMP/bad.patch"
newcase 'jq -n "{id:\"D-33\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/bad.patch" STUB_WITH_ASSET=1 design "картка" > "$TMP/d33.out"' D-33
check "a design that does not apply: its image taken back out" '[ ! -e "$PROJ/assets/hero.png" ] && grep -q "Зображення цього дизайну прибрано" "$TMP/d33.out" && [ "$(tail -1 "$IDIR/design-consults.jsonl" | jq ".images | length")" = 0 ]'
design "картка ще раз" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"
check "…the retry's image under the name asked for"       '[ -f "$PROJ/assets/hero.png" ] && [ ! -e "$PROJ/assets/hero-v2.png" ]'
git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm retry
out="$(rungate s33)"
check "…and it is his, no reminder"                       '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# Two images, one destination not writable: that one is named as failed, the other stands.
mkdir -p "$PROJ/locked"; printf 'x' > "$PROJ/locked/.keep"; rebase_here locked
newcase 'chmod 555 "$PROJ/locked"; jq -n "{id:\"D-34\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_EXTRA_DEST=locked/x.png design "картка" > "$TMP/d34.out"' D-34
check "one image not writable: named as not laid, nothing half-written" 'grep -q "Не вдалося покласти «locked/x.png»" "$TMP/d34.out" && [ ! -e "$PROJ/locked/x.png" ]'
check "…the other laid and recorded"                      '[ -f "$PROJ/assets/hero.png" ] && [ "$(tail -1 "$IDIR/design-consults.jsonl" | jq ".images | length")" = 1 ]'
chmod 755 "$PROJ/locked"; git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# Two pieces of one task on one stylesheet: the first piece's design is in the second piece's base.
printf 'body { color: black; }\n.card {\n  color: red;\n}\n' > "$PROJ/style.css"; rebase_here card-red
rm -f "$IDIR/design-consults.jsonl"
jq -n '{id:"D-35",task:"x"}' > "$IDIR/dispatch.json"
STUB_PATCH_FILE="$TMP/red-blue.patch" design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"
rebase_here piece-one                                     # the first piece accepted: its design is the base now
TD="$IDIR/task-dispatches"; printf 'D-35\n' > "$TD"
jq -n '{id:"D-36",task:"x"}' > "$IDIR/dispatch.json"
STUB_PATCH_FILE="$TMP/blue-green.patch" design "картка, друга частина" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"
git -C "$PROJ" add -A; git -C "$PROJ" -c user.email=t@t -c user.name=t commit -qm piece-two
rm -f "$IDIR/design-reminded" "$IDIR/done" "$IDIR/done-digest"
OC="$IDIR/outcome.json"; jq -nc --arg r RUN-D --arg n "$RANDOM" '{result:"succeeded_changes", summary:("x" + $n), run_id:$r, ts:("2026-12-22 10:" + $n)}' > "$OC"
out="$(rungate s35)"
check "the second piece's design over the first one's in its base: his, no reminder" '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
rm -f "$TD"
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# Language by language: a SwiftUI container's spacing over lines is visual; Array(3).fill(0) in JS
# is not; a comment in a stylesheet is not; a Cyrillic name is read as it is.
printf 'struct Feed: View {\n  var body: some View {\n    VStack(\n      alignment: .leading,\n      spacing: 8\n    ) {\n      Text("x")\n    }\n  }\n}\n' > "$PROJ/src/Feed.swift"
printf 'export const zeros = () => new Array(2).fill(0)\n' > "$PROJ/src/zeros.js"
printf '/* стилі */\n.a { color: red; }\n' > "$PROJ/стилі.css"
rebase_here lang
newcase 'sed -i.bak "s/spacing: 8/spacing: 24/" "$PROJ/src/Feed.swift"; rm -f "$PROJ/src/Feed.swift.bak"' D-37
out="$(rungate s37)"
check "spacing changed inside a SwiftUI VStack( … ) over lines: visual" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/Feed.swift"'
newcase 'sed -i.bak "s/Array(2)/Array(3)/" "$PROJ/src/zeros.js"; rm -f "$PROJ/src/zeros.js.bak"' D-38
rungate s38 >/dev/null
check "new Array(3).fill(0) in JavaScript: not visual"    '[ -e "$REC/reviewed" ]'
newcase 'sed -i.bak "s|/\* стилі \*/|/* стилі картки */|" "$PROJ/стилі.css"; rm -f "$PROJ/стилі.css.bak"' D-39
rungate s39 >/dev/null
check "only a comment changed in a stylesheet: not visual" '[ -e "$REC/reviewed" ]'
newcase 'sed -i.bak "s/color: red/color: blue/" "$PROJ/стилі.css"; rm -f "$PROJ/стилі.css.bak"' D-40
out="$(rungate s40)"
check "a tracked Cyrillic stylesheet changed: visual, named as it is" 'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "стилі.css"'
newcase 'printf ".b { margin: 0; }\n" > "$PROJ/нові-стилі.css"' D-41
out="$(rungate s41)"
check "a new Cyrillic stylesheet: visual, named as it is"  'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "нові-стилі.css"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

echo "===== round 2 of 22 Dec: his block, his picture's old name, comments, quoted names ====="
# Two functions that return null; his patch puts markup in the first. Markup put in the second is not his.
printf 'export function A() {\n  return null\n}\nexport function B() {\n  return null\n}\n' > "$PROJ/src/AB.js"; rebase_here two-fns
printf '%s\n' 'diff --git a/src/AB.js b/src/AB.js' '--- a/src/AB.js' '+++ b/src/AB.js' '@@ -1,3 +1,3 @@' ' export function A() {' '-  return null' '+  return <main className="page">Привіт</main>' ' }' > "$TMP/fn-a.patch"
newcase 'jq -n "{id:\"D-42\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/fn-a.patch" design "A" >/dev/null; python3 -c "import sys; p=sys.argv[1]; t=open(p).read().split(\"\\n\"); t[4]=\"  return <main className=\\\"page\\\">Привіт</main>\"; open(p,\"w\").write(\"\\n\".join(t))" "$PROJ/src/AB.js"' D-42
check "the markup is in B only (his patch was for A)"     'sed -n 5p "$PROJ/src/AB.js" | grep -q "<main" && sed -n 2p "$PROJ/src/AB.js" | grep -q "return null"'
out="$(rungate s42)"
check "his markup for A put in B: not his, sent back"     'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "src/AB.js"'
newcase 'jq -n "{id:\"D-43\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/fn-a.patch" design "A" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-43
out="$(rungate s43)"
check "…and in A as he wrote it: his"                     '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# The picture's name is taken AND a rule already names it: only his added line is made to name hero-v2.
printf 'body { color: black; }\n.old { background: url(assets/hero.png); }\n' > "$PROJ/style.css"
printf '\x89PNG\r\n\x1a\nOLD' > "$PROJ/assets/hero.png"; rebase_here hero-named
printf '%s\n' 'diff --git a/style.css b/style.css' '--- a/style.css' '+++ b/style.css' '@@ -1,2 +1,3 @@' ' body { color: black; }' ' .old { background: url(assets/hero.png); }' '+.hero { background: url(assets/hero.png); }' > "$TMP/hero-ctx.patch"
newcase 'jq -n "{id:\"D-44\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/hero-ctx.patch" STUB_WITH_ASSET=1 design "картка" > "$TMP/d44.out"; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-44
check "a rule already naming the picture stays; his new one names hero-v2" 'grep -q "^.old { background: url(assets/hero.png); }" "$PROJ/style.css" && grep -q "^.hero { background: url(assets/hero-v2.png); }" "$PROJ/style.css" && [ "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .applies)" = true ]'
out="$(rungate s44)"
check "…applied, his, no reminder"                       '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# Comments by their bounds: text inside a comment over lines is not the look; `* {…}` and `#id .x {…}` are rules.
printf '/*\n  стара примітка\n*/\n* { margin: 0; }\n#hero .title { color: red; }\n' > "$PROJ/rules.css"; rebase_here rules
newcase 'sed -i.bak "s/стара примітка/нова примітка/" "$PROJ/rules.css"; rm -f "$PROJ/rules.css.bak"' D-45
rungate s45 >/dev/null
check "text inside a comment over lines changed: not visual" '[ -e "$REC/reviewed" ]'
newcase 'sed -i.bak "s/margin: 0/margin: 4px/" "$PROJ/rules.css"; rm -f "$PROJ/rules.css.bak"' D-46
out="$(rungate s46)"
check "* { margin } changed: visual"                      'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "rules.css"'
newcase 'sed -i.bak "s/color: red/color: blue/" "$PROJ/rules.css"; rm -f "$PROJ/rules.css.bak"' D-47
out="$(rungate s47)"
check "#hero .title { color } changed: visual"            'sent_back "$out" && printf "%s" "$out" | jq -r .reason | grep -q "rules.css"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# His patch for стилі.css with git's own quoted header ("b/\321\201…"): applied, it is his.
printf '.a { color: red; }\n' > "$PROJ/стилі.css"; rebase_here cyr
python3 - "$TMP/cyr.patch" <<'PYQ'
import sys
q = '"' + "".join(chr(c) if c < 128 else "\\%03o" % c for c in "стилі.css".encode()) + '"'
qa, qb = q[0] + "a/" + q[1:], q[0] + "b/" + q[1:]
open(sys.argv[1], "w").write("\n".join([f"diff --git {qa} {qb}", f"--- {qa}", f"+++ {qb}", "@@ -1 +1 @@", "-.a { color: red; }", "+.a { color: teal; }"]) + "\n")
PYQ
newcase 'jq -n "{id:\"D-48\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_PATCH_FILE="$TMP/cyr.patch" design "кольори" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"' D-48
check "his quoted-name patch applied to стилі.css"       'grep -q "color: teal" "$PROJ/стилі.css"'
out="$(rungate s48)"
check "…his, no reminder"                                '[ -e "$REC/reviewed" ] && ! sent_back "$out"'
git -C "$PROJ" reset -q --hard "$KEEP_BASE"; git -C "$PROJ" clean -qfd; printf '%s\n' "$KEEP_BASE" > "$IDIR/base-sha"

# The task says it is about the interface (surface.ui): a technical file is still not visual.
printf '%s' '{"schema":1,"mode":"broad","surface":{"ui":true,"visual":true}}' > "$IDIR/runspec.json"
newcase 'printf "def total(): return 3\n" > "$PROJ/src/calc.py"' D-11
rungate s10 >/dev/null
check "surface.ui and only a logic file changed: not sent back" '[ -e "$REC/reviewed" ]'
newcase 'jq -n "{id:\"D-12\",task:\"x\"}" > "$IDIR/dispatch.json"; design "картка" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; printf "def total(): return 4\n" > "$PROJ/src/calc.py"' D-12
rungate s11 >/dev/null
check "surface.ui, Codex's design applied plus a logic change: not sent back" '[ -e "$REC/reviewed" ]'
rm -f "$IDIR/runspec.json"

newcase 'printf "test(\"adds\", () => {\n  expect(2 + 2).toBe(4)\n})\n" > "$PROJ/src/Button.test.tsx"; printf "def total(): return 2\n" > "$PROJ/src/calc.py"' D-8
rungate s7 >/dev/null
check "a component's test and a logic file are not visual" '[ -e "$REC/reviewed" ]'

newcase 'printf ".card { padding: 4px; }\n" >> "$PROJ/style.css"' D-9
SUPERVISOR_DESIGN_BY_CODEX=0 rungate s8 >/dev/null
check "SUPERVISOR_DESIGN_BY_CODEX=0 turns it off"          '[ -e "$REC/reviewed" ]'

# One file, both hands: Codex's markup applied, and a logic line of Claude's beside it.
newcase 'jq -n "{id:\"D-13\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_APP=1 design "головна" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; printf "const total = items.length\n%s\n" "$(cat "$PROJ/src/App.js")" > "$PROJ/src/App.js"' D-13
rungate s12 >/dev/null
check "Codex's markup and Claude's logic line in the same App.js: not sent back" '[ -e "$REC/reviewed" ] && ! grep -q "DESIGN AUTHOR" "$REC/review.prompt"'
newcase 'jq -n "{id:\"D-14\",task:\"x\"}" > "$IDIR/dispatch.json"; STUB_APP=1 design "головна" >/dev/null; git -C "$PROJ" apply --recount "$(tail -1 "$IDIR/design-consults.jsonl" | jq -r .patch)"; printf "export const Badge = () => <span className=\"badge\">1</span>\n%s\n" "$(cat "$PROJ/src/App.js")" > "$PROJ/src/App.js"' D-14
out="$(rungate s13)"
check "…but markup of Claude's own beside it is sent back" 'sent_back "$out"'

echo "===== a repository nested in the project: write_paths are the project's ====="
git -C "$PROJ" reset -q --hard "$(cat "$IDIR/base-sha")"; git -C "$PROJ" clean -qfd
NEST="$PROJ/mobile"; mkdir -p "$NEST"; git -C "$NEST" init -q; printf 'x\n' > "$NEST/a.css"; printf 'body { color: black; }\n' > "$NEST/style.css"
git -C "$NEST" add -A; git -C "$NEST" -c user.email=t@t -c user.name=t commit -qm i
printf '%s' '{"schema":1,"mode":"patch","write_paths":["assets/**"]}' > "$IDIR/runspec.json"
out="$(DESIGN_IN="$NEST" STUB_DEST=assets/image.png design "вкладений, поза межею")"
check "assets/** of the project does not open mobile/assets" '[ ! -e "$NEST/assets/image.png" ] && printf "%s" "$out" | grep -q "шлях від кореня проєкту — mobile/assets/image.png"'
printf '%s' '{"schema":1,"mode":"patch","write_paths":["mobile/assets/**"]}' > "$IDIR/runspec.json"
out="$(DESIGN_IN="$NEST" STUB_DEST=assets/image.png design "вкладений, у межі")"
check "mobile/assets/** does"                              '[ -e "$NEST/assets/image.png" ]'
rm -rf "$NEST" "$IDIR/runspec.json"

echo
echo "design by codex: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
