#!/bin/bash
# Design by Codex and review with eyes, live: one small page through the whole path on the REAL Codex.
#
#   live-design-eyes.sh OUT_DIR
#
# The engine's own tests pin each step with a stub Codex. This asks whether the real one does what
# the stub pretends: whether `consult-codex --design` gets a picture made by his imagegen into the
# project, and whether the real gate's reviewer opens the running page in its own browser and takes
# screenshots of it — read back from Codex's own session log, not from what it says it did.
#
#   1. a throwaway product: a one-page site in git, served on 127.0.0.1;
#   2. `consult-codex --design` asks Codex for a hero with a new raster illustration; the patch is
#      applied and committed with the image;
#   3. the real `hooks/review-gate.sh` reviews the commit with one real Codex reviewer, its browser
#      offered (the change is visual), the page's address in the worker's last words;
#   4. `codex-screens.py` reads the reviewer's session under ~/.codex/sessions and writes every
#      screenshot it took with its browser into OUT_DIR/reviewer-screens.
#
# OUT_DIR keeps: design.txt (what the consult said), design-consult.json, hero image, change.patch,
# gate.json (what the gate decided), review.txt (the reviewer's answer), reviewer-calls.json,
# reviewer-screens/, page-before.html/page-after.html, report.md. Exit 0 only when every step held:
# an image made by imagegen in the project, a patch that applied, a reviewer that took at least one
# screenshot of the page, a SEEN line in its answer, and no "accepted, not checked visually".
#
# Costs one design call (an image is a minute or two) and one review: about 5–15 minutes. Nothing of
# the person's own state is touched: the supervisor state is a temporary directory.
set -u
ENGINE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="${1:?usage: live-design-eyes.sh OUT_DIR}"
mkdir -p "$OUT" && OUT="$(cd "$OUT" && pwd)" || { echo "live-design-eyes: cannot use $OUT" >&2; exit 2; }
# Both folders this run writes in must exist and be its own before anything is written: an empty
# name would make the product the current repository (git config, add -A, commit) and the state the
# person's real one.
STATE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/live-eyes-state.XXXXXX" 2>/dev/null)" || STATE_TMP=""
PROJ="$(mktemp -d "${TMPDIR:-/tmp}/live-eyes-proj.XXXXXX" 2>/dev/null)" || PROJ=""
if [ -z "$STATE_TMP" ] || [ ! -d "$STATE_TMP" ] || [ -z "$PROJ" ] || [ ! -d "$PROJ" ] \
   || git -C "$PROJ" rev-parse --git-dir >/dev/null 2>&1; then
  echo "live-design-eyes: could not make its own temporary folders under ${TMPDIR:-/tmp} — nothing was run" >&2
  [ -n "$STATE_TMP" ] && [ -d "$STATE_TMP" ] && rmdir "$STATE_TMP" 2>/dev/null
  [ -n "$PROJ" ] && [ -d "$PROJ" ] && rmdir "$PROJ" 2>/dev/null
  exit 2
fi
export SUPERVISOR_STATE_DIR="$STATE_TMP"
SERVER_PID=""
cleanup() { [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null; rm -rf "$STATE_TMP" "$PROJ"; }
trap cleanup EXIT
. "$ENGINE/bin/supervisor-lib.sh"
unset SUPERVISOR_REVIEW_TEAM REVIEWER
export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true

say() { printf '%s\n' "$*" | tee -a "$OUT/run.log"; }
fail() { say "✗ $*"; RESULT=1; }
: > "$OUT/run.log"; RESULT=0

# 1. The product: one page with a look of its own (a palette, a type scale), so "keep the look" means something.
git -C "$PROJ" init -q && git -C "$PROJ" config user.email live@bench && git -C "$PROJ" config user.name bench \
  && [ "$(cd "$(git -C "$PROJ" rev-parse --show-toplevel)" && pwd -P)" = "$(cd "$PROJ" && pwd -P)" ] \
  || { echo "live-design-eyes: $PROJ is not a repository of its own — nothing was run" >&2; exit 2; }
cat > "$PROJ/index.html" <<'HTML'
<!doctype html>
<html lang="uk">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Скоринка — пекарня на Подолі</title>
  <link rel="stylesheet" href="style.css">
</head>
<body>
  <header class="top">
    <span class="brand">Скоринка</span>
    <nav><a href="#menu">Меню</a><a href="#visit">Де нас знайти</a></nav>
  </header>
  <main>
    <section class="intro">
      <h1>Хліб на заквасці, щоранку з восьмої</h1>
      <p>Печемо житній, пшеничний і цільнозерновий на власній заквасці. Тісто стоїть добу, тому скоринка хрустить, а м'якуш тримає вологу до трьох днів.</p>
      <a class="cta" href="#visit">Замовити на завтра</a>
    </section>
    <section id="menu" class="menu">
      <h2>Що печемо</h2>
      <ul>
        <li><b>Житній з кмином</b><span>78 грн</span></li>
        <li><b>Пшеничний батард</b><span>64 грн</span></li>
        <li><b>Цільнозерновий з насінням</b><span>82 грн</span></li>
      </ul>
    </section>
    <section id="visit" class="visit">
      <h2>Де нас знайти</h2>
      <p>Київ, вул. Костянтинівська, 12. Щодня 8:00–20:00.</p>
    </section>
  </main>
</body>
</html>
HTML
cat > "$PROJ/style.css" <<'CSS'
:root {
  --paper: #f6f1e7;
  --ink: #2b2118;
  --crust: #9a5b2e;
  --muted: #6f6253;
  --radius: 10px;
  --font: "Iowan Old Style", "Palatino", Georgia, serif;
}
* { box-sizing: border-box; margin: 0; }
body { background: var(--paper); color: var(--ink); font: 18px/1.55 var(--font); }
.top { display: flex; justify-content: space-between; align-items: baseline; padding: 20px 48px; border-bottom: 1px solid #e3d8c6; }
.brand { font-size: 24px; letter-spacing: .02em; color: var(--crust); }
.top nav a { margin-left: 24px; color: var(--muted); text-decoration: none; }
main { max-width: 960px; margin: 0 auto; padding: 48px; }
.intro h1 { font-size: 44px; line-height: 1.15; max-width: 14em; }
.intro p { margin-top: 16px; max-width: 34em; color: var(--muted); }
.cta { display: inline-block; margin-top: 24px; padding: 12px 22px; border-radius: var(--radius); background: var(--crust); color: #fff; text-decoration: none; }
.menu, .visit { margin-top: 56px; }
.menu h2, .visit h2 { font-size: 26px; }
.menu ul { list-style: none; padding: 0; margin-top: 16px; }
.menu li { display: flex; justify-content: space-between; padding: 12px 0; border-bottom: 1px dashed #d9ccb6; }
.visit p { margin-top: 12px; color: var(--muted); }
CSS
( cd "$PROJ" && git add -A && git commit -qm "Скоринка: головна" )
cp "$PROJ/index.html" "$OUT/page-before.html"

RID="live-eyes-$(date +%s)-$RANDOM"
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
printf '%s\n' "$RID" > "$IDIR/run-id"
printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
TASK="На головній сторінці пекарні «Скоринка» додай над заголовком hero-блок з новою растровою ілюстрацією: свіжий хліб на заквасці на дерев'яній дошці, теплe ранкове світло. Ілюстрацію намалюй, не бери стокову. Заголовок, текст і кнопка лишаються, стиль сторінки (кольори, шрифт, відступи) зберігається; на ширині 390 px блок не ламається."
jq -n --arg t "$TASK" '{id:"LIVE-EYES-1", task:$t}' > "$IDIR/dispatch.json"
jq -n '{schema:1, mode:"patch", write_paths:["index.html","style.css","assets/**"], surface:{visual:true},
        acceptance:[{id:"AC1",text:"над заголовком є hero-блок з новою растровою ілюстрацією хліба"},
                    {id:"AC2",text:"кольори, шрифт і відступи сторінки збережено"},
                    {id:"AC3",text:"на 390 px блок не ламається"}]}' > "$IDIR/runspec.json"

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
URL="http://127.0.0.1:$PORT/"
( cd "$PROJ" && exec python3 -m http.server "$PORT" --bind 127.0.0.1 >/dev/null 2>&1 ) & SERVER_PID=$!
say "product: $PROJ, served on $URL"

# 2. The design, by the real Codex.
say "design: consult-codex --design (real Codex, imagegen)…"
t0=$(date +%s)
( cd "$PROJ" && ORCHESTRATOR_RUN_ID="$RID" bash "$ENGINE/bin/consult-codex.sh" --design \
  "Hero-блок над заголовком головної: нова растрова ілюстрація — хліб на заквасці на дерев'яній дошці в теплому ранковому світлі — зроби її своїм imagegen і поклади в assets/. Збережи палітру (--paper, --crust, --ink), шрифт і відступи сторінки; на 390 px блок не ламається, зображення має alt українською." ) \
  > "$OUT/design.txt" 2>&1
design_rc=$?
say "design: exit $design_rc after $(( $(date +%s) - t0 )) s"
tail -1 "$IDIR/design-consults.jsonl" 2>/dev/null > "$OUT/design-consult.json"
images_status="$(jq -r '.images_status // "none"' "$OUT/design-consult.json" 2>/dev/null)"
applies="$(jq -r '.applies // false' "$OUT/design-consult.json" 2>/dev/null)"
patch="$(jq -r '.patch // empty' "$OUT/design-consult.json" 2>/dev/null)"
[ -n "$patch" ] && [ -f "$patch" ] && cp "$patch" "$OUT/change.patch"
say "design: images=$images_status applies=$applies"
[ "$images_status" = made ] || fail "Codex made no image with imagegen (images_status=$images_status) — see design.txt"
[ "$applies" = true ] || fail "Codex's patch does not apply — see design.txt"
img_ok=0
while IFS= read -r img; do
  [ -n "$img" ] || continue
  if [ -f "$img" ] && file -b "$img" | grep -qE '^(PNG|JPEG|RIFF.*WebP)'; then
    img_ok=1; cp "$img" "$OUT/$(basename "$img")"; say "design: image in the project — ${img#$PROJ/} ($(file -b "$img" | cut -d, -f1-2))"
  fi
done < <(jq -r '.images[]? | .file // empty' "$OUT/design-consult.json" 2>/dev/null)
[ "$img_ok" = 1 ] || fail "no real picture of Codex's landed in the project"
if [ "$applies" = true ]; then
  git -C "$PROJ" apply --recount "$patch" && ( cd "$PROJ" && git add -A && git commit -qm "Hero з ілюстрацією (дизайн Codex)" ) \
    || fail "the patch did not apply after all"
fi
cp "$PROJ/index.html" "$OUT/page-after.html"
git -C "$PROJ" show --stat HEAD > "$OUT/commit.txt" 2>&1

# 3. The review, by the real gate with the real reviewer and its own browser.
TR="$OUT/transcript.jsonl"
jq -nc --arg t "$TASK" '{type:"user", message:{role:"user", content:$t}}' > "$TR"
jq -nc --arg u "$URL" '{type:"assistant", message:{role:"assistant", content:[{type:"text",
  text:("Готово: над заголовком hero-блок з ілюстрацією хліба, яку намалював Codex (imagegen); дизайн його, я наклав патч і закомітив. Сторінка працює на " + $u + " — перевір на 1280 і на 390 px.")}]}}' >> "$TR"
# Declared the way a worker declares (report-outcome writes this record).
jq -nc --arg r "$RID" --arg ts "$(date '+%F %T')" '{result:"succeeded_changes", summary:"Hero з ілюстрацією Codex на головній", run_id:$r, ts:$ts}' > "$IDIR/$(printf 'outcome').json"
say "review: the real gate, one Codex reviewer with its own browser…"
since=$(date +%s); t0=$since
printf '{"session_id":"live-eyes","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$PROJ" \
  | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 SUPERVISOR_DESIGN_BY_CODEX=1 \
    "$ENGINE/hooks/review-gate.sh" > "$OUT/gate.json" 2> "$OUT/gate.stderr"
say "review: gate exit $? after $(( $(date +%s) - t0 )) s"
cp "$IDIR/review-stderr.log" "$OUT/reviewer-stderr.log" 2>/dev/null
# The reviewer's own answer as the gate kept it: the longest text with a VERDICT line in the run's
# review records (review.json, the dispatch's, the report's).
python3 - "$IDIR" > "$OUT/review.txt" <<'PY'
import glob, json, os, sys
best = ""
def walk(x):
    global best
    if isinstance(x, str):
        if "VERDICT:" in x and len(x) > len(best):
            best = x
    elif isinstance(x, dict):
        for v in x.values(): walk(v)
    elif isinstance(x, list):
        for v in x: walk(v)
for f in glob.glob(os.path.join(sys.argv[1], "**", "*.json"), recursive=True):
    try: walk(json.load(open(f)))
    except Exception: pass
print(best)
PY
cp "$IDIR/run-events.jsonl" "$OUT/run-events.jsonl" 2>/dev/null

# 4. What the reviewer did in its browser, from its own session log.
python3 "$ENGINE/bench/codex-screens.py" --cwd "$PROJ" --since "$since" "$OUT/reviewer-screens" > "$OUT/reviewer-calls.json"
shots="$(jq -r '.screenshots // 0' "$OUT/reviewer-calls.json" 2>/dev/null)"; shots="${shots:-0}"
opened="$(jq -r '.urls | join(" ")' "$OUT/reviewer-calls.json" 2>/dev/null)"
say "review: reviewer sessions $(jq -r '.rollouts | length' "$OUT/reviewer-calls.json" 2>/dev/null), browser calls $(jq -r '.calls | length' "$OUT/reviewer-calls.json" 2>/dev/null), screenshots $shots, opened: ${opened:-nothing}"
[ "$shots" -gt 0 ] 2>/dev/null || fail "the reviewer took no screenshot with its own browser"
case " $opened " in *"127.0.0.1:$PORT"*) ;; *) fail "the reviewer never opened $URL" ;; esac
seen="$(grep -m1 -E '^[[:space:]]*[*_`]*SEEN:' "$OUT/review.txt" 2>/dev/null)"
say "review: ${seen:-no SEEN line}"
[ -n "$seen" ] || fail "the reviewer's answer has no SEEN line"
. "$ENGINE/bin/lib/review-eyes.sh"
review_saw_something "$(cat "$OUT/review.txt" 2>/dev/null)" || fail "the SEEN line does not say what was seen"
if grep -q "Прийнято, візуально не перевірено" "$OUT/run-events.jsonl" 2>/dev/null; then fail "the gate marked it accepted, not checked visually"; fi
decision="$(jq -r '.decision // "allow"' "$OUT/gate.json" 2>/dev/null)"; decision="${decision:-allow}"
done_state="$(cat "$IDIR/done" 2>/dev/null)"
verdict="$(grep -m1 -E '^VERDICT:' "$OUT/review.txt" 2>/dev/null)"
say "gate: decision=$decision done=${done_state:-none} ${verdict}"

{
  echo "# Живий прогін: дизайн Codex з imagegen і рев'ю очима"
  echo
  echo "Дата: $(date '+%F %T'). Рушій: \`$ENGINE\`. Codex: $(codex --version 2>/dev/null)."
  echo
  echo "| Крок | Що вийшло |"
  echo "|---|---|"
  echo "| Дизайн (\`consult-codex --design\`) | вихід $design_rc; зображення: $images_status; патч накладається: $applies |"
  echo "| Зображення в проєкті | $(jq -r '[.images[]? | .rel // .dest // .file] | join(", ")' "$OUT/design-consult.json" 2>/dev/null) |"
  echo "| Ворота | рішення: $decision; стан: ${done_state:-немає}; ${verdict:-вердикту немає} |"
  echo "| Браузер рецензента (з його логу) | викликів: $(jq -r '.calls | length' "$OUT/reviewer-calls.json" 2>/dev/null), знімків: $shots, відкрив: ${opened:-нічого} |"
  echo "| SEEN | ${seen:-немає} |"
  echo
  echo "Виклики браузера рецензента:"
  jq -r '.calls[] | "- \(.tool) \(.arguments | tostring | .[0:120]) — \(.status)"' "$OUT/reviewer-calls.json" 2>/dev/null
  echo
  echo "Знімки рецензента, витягнуті з його сесії: $(jq -r '.screens | map(split("/") | last) | join(", ")' "$OUT/reviewer-calls.json" 2>/dev/null)"
  echo
  if [ "$RESULT" = 0 ]; then echo "**Усе тримається.**"; else echo "**Не тримається:**"; grep '^✗' "$OUT/run.log" | sed 's/^/- /'; fi
} > "$OUT/report.md"
say "report: $OUT/report.md"
exit "$RESULT"
