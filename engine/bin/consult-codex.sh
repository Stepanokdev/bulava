#!/bin/bash
set -u
SELF="${BASH_SOURCE[0]}"; while [ -L "$SELF" ]; do d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"; case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac; done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"
. "$BIN_DIR/supervisor-lib.sh"

# `--patch`: not a question but a piece of work — "write the design of this screen" — and the answer
# is a patch Claude applies. Codex stays read-only, as in every consultation: it writes the change
# as a diff, this script checks the diff applies, and Claude applies it, inside its own scope gate,
# and answers for it in the review.
#
# `--design`: the same, for what a person sees — a screen, a layout, styles, the look of a component.
# Design is Codex's to write, every time, not only when the director asks (20 Dec): Codex writes the
# visual change as a patch, and when it needs a new raster image it makes one with its own `imagegen`
# skill. Codex stays read-only, so an image cannot travel in the diff: it names each one it made
# (`===ASSET=== <generated file> -> <path in the repo>`) and this script copies those — only files
# made during this call, in Codex's own folder of generated images — into the project, never over a
# file that is already there.
MODE=question
case "${1:-}" in
  --patch)  MODE=patch;  shift ;;
  --design) MODE=design; shift ;;
esac
QUESTION="$*"
[ -n "$QUESTION" ] || { echo 'usage: consult-codex [--patch|--design] "precise engineering question | the change to write"' >&2; exit 2; }
ASK_DIR="$(canon_path "$PWD")"
LOG="$SUP_STATE/supervisor.log"

# Which run is asking. This used to be decided by the FOLDER, and that is how the second engineer
# disappeared: a worker reading an allowed neighbouring repository — or simply standing in its own
# instance folder to run the handle that lives there — was told it was not in a supervised run, and
# wrote "I am deciding this myself" as if that were an engineering judgement rather than a broken pipe.
scope="$(worker_scope "$ASK_DIR")"
if [ "${scope%%:*}" != instance ]; then
  if [ -n "${ORCHESTRATOR_RUN_ID:-}" ]; then
    note="консультацію відхилено: токен $ORCHESTRATOR_RUN_ID не належить жодному живому прогону (тека: $ASK_DIR)"
  else
    note="консультацію відхилено: немає токена прогону — Codex доступний лише всередині супервізованого прогону (тека: $ASK_DIR)"
  fi
  printf '%s\n' "$note" >&2
  # A refusal that leaves no trace is how this lived for five days: the only witness was a line of
  # Claude's own prose in the feed.
  printf '%s [consult-codex] %s\n' "$(date '+%F %T')" "$note" >> "$LOG" 2>/dev/null || true
  exit 2
fi
IDIR="$(instance_dir "${scope#instance:}")"
# Two different directories, and conflating them is what sent Codex to read a state folder.
#   PROJ    — the repository this RUN is about; the diff in the brief is its diff.
#   ASK_DIR — where Codex actually starts looking. The worker's own folder when that is real
#             product code, the project otherwise.
PROJ="$(canon_path "$(run_project_dir "$IDIR" "$ASK_DIR")")"
STATE_ROOT="$(canon_path "$SUP_INSTANCES")"
case "$ASK_DIR/" in
  "$STATE_ROOT"/*) ASK_DIR="$PROJ" ;;   # the run's notes, not anybody's source
esac
[ -d "$ASK_DIR" ] || ASK_DIR="$PROJ"
# The depth and model the composer is showing. A consultation started from inside the worker's
# tmux session inherits them from its launch line; one started by anything else did not, and
# quietly ran at the engine's default instead of the director's choice.
run_env_load "$IDIR"
RUN_ID="$(cat "$IDIR/run-id" 2>/dev/null || echo unknown)"
DISPATCH_ID="$(jq -r '.id // "unknown"' "$IDIR/dispatch.json" 2>/dev/null || echo unknown)"
CODEX_USAGE="${SUPERVISOR_CODEX_USAGE_CMD:-$BIN_DIR/codex-usage.sh}"
CODEX_BIN="${SUPERVISOR_CODEX_BIN:-codex}"
strip_paid_api_env "$LOG" >/dev/null 2>&1 || true
unset OPENAI_API_KEY CODEX_API_KEY 2>/dev/null || true

ROOT="$IDIR/consultations/$RUN_ID"; mkdir -p "$ROOT"
lock="$ROOT/.counter-lock"; tries=0
while ! mkdir "$lock" 2>/dev/null; do tries=$((tries + 1)); [ "$tries" -lt 200 ] || { echo "Could not allocate a consultation record." >&2; exit 1; }; sleep 0.05; done
n="$(cat "$ROOT/count" 2>/dev/null || echo 0)"; case "$n" in ''|*[!0-9]*) n=0;; esac
n=$((n + 1)); printf '%s\n' "$n" > "$ROOT/count"; rmdir "$lock" 2>/dev/null || true
CALL_DIR="$ROOT/$(printf '%04d' "$n")"; mkdir -p "$CALL_DIR"
printf '%s\n' "$QUESTION" > "$CALL_DIR/question.md"

# Is there a Codex to ask, right now?
#
# This used to read `.five_hour.used_percentage // 0` through a jq that turned an explicitly
# UNKNOWN reading into "0% used" — the most optimistic possible answer to "I could not find out".
#
# And when it did see an exhausted window it would WAIT for it, up to five and a half hours, with
# `sleep`. A consultation runs inside Claude's own turn: that is not a peer being patient, it is
# the implementer sitting frozen for a third of a day over one question. A short reset is worth
# waiting out; anything longer is answered honestly, and Claude goes on and asks again later.
"$CODEX_USAGE" >/dev/null 2>&1 || true
# The one thing the meter cannot see: it reads the last SUCCESSFUL measurement, so a login that
# died an hour ago still shows a half-full window. Costs sixty milliseconds and is asked every
# time — a reading that was fresh a minute ago proves the login worked THEN, not now.
if codex_signed_out "$CODEX_BIN"; then
  CODEX_SIGNED_OUT=1
else
  CODEX_SIGNED_OUT=0
fi
state_line="$(provider_state codex)"
state="${state_line%% *}"
reset="$(printf '%s' "$state_line" | awk '{print $2}')"
used="$(printf '%s' "$state_line" | awk '{print $3}')"
case "$used" in ''|*[!0-9]*) used=0 ;; esac
case "$reset" in ''|*[!0-9]*) reset=0 ;; esac

decline() {   # $1=human reason
  printf '%s\n' "$1" | tee "$CALL_DIR/final.md" >&2
  jq -n --argjson n "$n" --arg status unavailable --arg st "$state" --argjson used "$used" \
        --argjson reset "$reset" \
    '{call:$n, status:$status, provider_state:$st, codex_used_percent:$used, resets_at:$reset}' \
    > "$CALL_DIR/metrics.json"
  # Only if this is still our run. A consultation can outlive the run that started it, and the
  # journal stamps whichever run-id is on disk NOW — so a late entry would be filed as the new
  # run's business.
  if run_still_ours "$IDIR"; then
    journal_event "$IDIR" peer-consultation-unavailable "consultation $n: Codex unavailable ($state)" '{"source":"worker"}'
    # A consultation stays non-blocking on purpose — it runs inside Claude's own turn, and freezing
    # that for days over one question helps nobody. But the absence is recorded on the RUN, so the
    # review gate cannot later mistake an unreadable meter for a Codex that took part.
    codex_owe "$IDIR" consultation "$1"
    # And the question itself, so it is asked again when Codex comes back instead of depending on
    # Claude remembering it four hours and thirty messages later.
    codex_owe_consultation "$IDIR" "$n" "$QUESTION" "$1"
    codex_gap "$IDIR" consultation "$1"
  fi
  exit 75
}

if [ "$CODEX_SIGNED_OUT" = 1 ]; then
  state=signed_out   # so the record says WHICH kind of unavailable, not the stale meter's opinion
  decline "Codex не авторизований — \`codex login status\` каже «Not logged in», тож викликати нема чим — облікових даних просто немає. Потрібен повторний вхід у Codex; лічильник цього не бачить, бо читає останнє вдале вимірювання. Працюй далі на доказах з репозиторію й повтори питання, коли вхід відновлять — прогін від цього не завершиться без Codex."
fi

# Only a POSITIVE reading that the window is gone stops the call. A meter that cannot be read is
# not a reason to refuse to ask — the call itself is the better test, and it fails in seconds.
if [ "$state" = exhausted ]; then
  wait=$(( reset - $(date +%s) ))
  max_wait="${SUPERVISOR_CONSULT_WAIT_MAX:-180}"
  if [ "$wait" -gt 0 ] && [ "$wait" -le "$max_wait" ]; then
    # Short enough to be worth standing still for, and the marker says WHO is waiting and for how
    # long, so nothing later mistakes an abandoned wait for one still in progress.
    jq -n --argjson at "$(( reset + 30 ))" --argjson pid "$$" --arg rid "$RUN_ID" \
       '{await_until:$at, pid:$pid, run_id:$rid,
         reason:"peer consultation waiting for the codex window to reset"}' > "$IDIR/awaiting-codex.tmp" \
      && mv -f "$IDIR/awaiting-codex.tmp" "$IDIR/awaiting-codex"
    # Only ever clear OUR marker. A consultation can outlive the run that started it, and a blind
    # `rm` on the way out would then delete the wait a NEW run is in the middle of.
    drop_wait_marker() {
      [ "$(jq -r '.pid // empty' "$IDIR/awaiting-codex" 2>/dev/null)" = "$$" ] \
        && rm -f "$IDIR/awaiting-codex" 2>/dev/null
      rm -f "$IDIR/awaiting-codex.tmp" 2>/dev/null
      return 0
    }
    trap drop_wait_marker EXIT
    sleep $(( wait + 20 ))
    drop_wait_marker; trap - EXIT
    "$CODEX_USAGE" >/dev/null 2>&1 || true
    state="$(provider_state codex)"; state="${state%% *}"
  fi
  if [ "$state" = exhausted ]; then
    if [ "$reset" -gt "$(date +%s)" ]; then
      decline "Codex недоступний зараз ($(provider_unavailable_note codex)). Працюй далі на доказах з репозиторію й постав це питання знову після $(date -r "$reset" '+%H:%M' 2>/dev/null || echo "скидання вікна"). Прогін від цього не завершиться без Codex: перевірка все одно його чекатиме, а якщо чекати задовго — директор вирішить сам."
    fi
    decline "Codex недоступний зараз ($(provider_unavailable_note codex)). Працюй далі на доказах з репозиторію й повтори питання пізніше. Прогін від цього не завершиться без Codex: перевірка все одно його чекатиме."
  fi
fi

task="$(jq -r '.task // empty' "$IDIR/dispatch.json" 2>/dev/null || true)"
context=""
for f in peer-claude.md peer-codex.md peer-alignment.md; do [ -s "$IDIR/$f" ] && context="$context
$f: $IDIR/$f"; done
# Codex arrives with no memory of this conversation, by design. What it needs is not a transcript
# but the operational picture of the ONE task in hand: the objective, what the tree looks like
# now, and anything the director has said since that the worker has not been given yet. Built
# fresh from live state on every call — it is a view, not a store.
brief="$(thread_brief "$IDIR" "$PROJ" "" 2>/dev/null || true)"
CODEX_HOME_DIR="${CODEX_HOME:-$HOME/.codex}"
IMAGEGEN=0
for f in "$CODEX_HOME_DIR/skills/.system/imagegen/SKILL.md" "$CODEX_HOME_DIR/skills/imagegen/SKILL.md"; do
  [ -f "$f" ] && IMAGEGEN=1
done
if [ "$MODE" = design ]; then
prompt="You are the designer of this change. Claude is implementing a task in this repository and the
visual part of it — what a person sees — is yours: the layout, the styles, the components' look, the
images. Claude applies your patch, builds it, runs the product and shows the result to the review,
and the review looks at it with its own eyes. You are read-only: you write the change as a diff, you
do not edit files.

TASK CLAUDE IS WORKING ON (context)
$task

${brief:+WHERE THE WORK STANDS NOW
$brief
}
THE REPOSITORY
You start in $ASK_DIR. Read the product's own look first: its design tokens, components, the screens
next to the one you change, its CLAUDE.md / AGENTS.md / design docs.

WHAT CLAUDE ASKS YOU TO DESIGN
$QUESTION

HOW TO DESIGN IT
- A product that already has a look keeps it: its tokens, type, spacing, components. Do not restyle
  what you were not asked to. Only a product with no visual identity yet gets one, and then exactly
  one coherent aesthetic, not a mix.
- No placeholder text or images, no lorem ipsum, nothing that reads as templated. Every state the task
  names is designed: empty, loading, error, long text, narrow window.
- Images: $( if [ "$IMAGEGEN" = 1 ]; then printf '%s' "when the design needs a NEW raster image (an illustration, a photo, a texture, a hero, a sprite) use your imagegen skill (the built-in image_gen tool) to make it — transparent background where it sits on the UI. Icons, shapes and diagrams stay vector or code (SVG, CSS). For every image you make and want in the project, write a line
    ===ASSET=== <absolute path of the generated file> -> <path relative to the repository root>
  outside the patch, and reference that repository path in your code. The image is copied there for
  you. If image generation fails, write '===ASSETS-UNAVAILABLE=== <why> — used instead: <what you used in its place>' and design without it."; else printf '%s' "you have no image generation skill here. Use what exists in the repository, or vector/code (SVG, CSS) — and if the design would have wanted a new raster image, write '===ASSETS-UNAVAILABLE=== no imagegen skill — used instead: <what you used in its place>'."; fi )

WHAT TO ANSWER
The change as ONE unified diff against the current working tree of $ASK_DIR, the kind \`git apply\`
accepts: 'diff --git a/PATH b/PATH' headers, paths relative to that folder's repository root, enough
context lines, new text files as '--- /dev/null'. Images are never in the diff. Put the diff between a
line '===PATCH===' and a line '===END===', the ===ASSET=== lines after it, and then a short note: what
it does, file by file, and which states Claude must show the review (the screens and how to reach them)."
elif [ "$MODE" = patch ]; then
prompt="You are a peer engineer writing one piece of a change for Claude, who is implementing a
task in this repository. Claude asked you to write it; Claude applies your patch, builds on it and
answers for it. You are read-only: you write the change as a diff, you do not edit files.

TASK CLAUDE IS WORKING ON (context)
$task

${brief:+WHERE THE WORK STANDS NOW
$brief
}
THE REPOSITORY
You start in $ASK_DIR. Read what you need: the components, the design tokens, the files you change.

WHAT CLAUDE ASKS YOU TO WRITE
$QUESTION

WHAT TO ANSWER
The change as ONE unified diff against the current working tree of $ASK_DIR, the kind \`git apply\`
accepts: 'diff --git a/PATH b/PATH' headers, paths relative to that folder's repository root, enough
context lines, new files as '--- /dev/null'. Finished code — not advice, not placeholders. Match
what is already here: components, tokens, naming, comment style. Put the diff between a line
'===PATCH===' and a line '===END===', and after it a short note: what it does, file by file, and
how Claude should check it."
else
prompt="You are a read-only peer engineer advising Claude during an active autonomous implementation.
Claude remains the implementer and final technical decision maker. Answer the precise question;
do not restart the task, produce a generic plan, edit files, or merely reassure Claude.

TASK
$task

${brief:+WHERE THE WORK STANDS NOW
$brief
}
AVAILABLE PREFLIGHT CONTEXT
${context:-(none; inspect the repository and current diff directly)}

WHERE YOU ARE LOOKING
You start in $ASK_DIR. The run's own repository — the one the diff above belongs to — is $PROJ.$(
  [ "$ASK_DIR" = "$PROJ" ] || printf '\nThese differ: the question is about the folder you start in, while the state of the work above describes the run'"'"'s repository.'
)

PRECISE QUESTION
$QUESTION

Inspect the current repository and diff read-only. Separate requirements from optional polish.
For interactive behavior compare activation paths (tap/drag/combine/chain), visual orientation
against actual direction or footprint, animation order, target reachability, and post-use cleanup.
Reply with exactly these compact sections: RECOMMENDATION, MISSED RISKS, REPOSITORY EVIDENCE,
PROOF, CONFIDENCE. Name uncertainty honestly and make checks concrete."
fi

TIMEOUT="${SUPERVISOR_CONSULT_TIMEOUT:-900}"
# A design that also makes its images takes longer than a question: an image is a minute or two.
[ "$MODE" = design ] && TIMEOUT="${SUPERVISOR_DESIGN_TIMEOUT:-1800}"

# Before the call. `codex exec` refuses the whole invocation when an argument is not valid UTF-8,
# in its argument parser, and the usage block it prints afterwards is what used to reach the
# reader instead of the reason. Every truncation on the way here now goes through `clip_utf8`, so
# what is left is text that was already broken when it arrived — and that is worth saying plainly,
# locally, rather than spending fifteen minutes of budget to be told by a parser.
if ! printf '%s' "$prompt" | text_is_utf8; then
  reason="Питання не передано: підготовлений текст не є коректним UTF-8, і codex exec відхилив би виклик ще до старту сесії. Зіпсуті байти прийшли зі збереженого контексту — виправ джерело, а не питання."
  printf '%s\n' "$reason" >&2
  printf '%s [consult-codex] consultation %s refused locally — prompt is not valid UTF-8\n' \
    "$(date '+%F %T')" "$n" >> "$LOG" 2>/dev/null || true
  run_still_ours "$IDIR" && journal_event "$IDIR" peer-consultation-failed "consultation $n: $reason" \
    "$(jq -nc --argjson n "$n" '{source:"worker",call:$n,status:"refused"}')"
  run_still_ours "$IDIR" && codex_gap "$IDIR" consultation "$reason"
  exit 5
fi

# The images Codex named for the project (`===ASSET=== <generated> -> <repo path>`), checked and
# copied by lib/design-assets.py: only files in THIS call's own folder of generated images (named by
# the thread id Codex reports), only real images, only inside the repository and the run's fence,
# never over a file that is there.
design_assets() {   # $1=Codex's answer -> sets assets_note, assets_json, images_status
  local thread root out wp mode
  thread="$(jq -r 'select(.type == "thread.started") | .thread_id // empty' "$CALL_DIR/events.jsonl" 2>/dev/null | head -1)"
  root="$(git -C "$ASK_DIR" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$ASK_DIR")"
  wp="$(runspec_write_paths "$IDIR" 2>/dev/null | jq -R . | jq -sc 'map(select(length > 0))' 2>/dev/null)"
  mode="$(runspec_mode "$IDIR" 2>/dev/null)"
  out="$(python3 "$BIN_DIR/lib/design-assets.py" --answer "$1" \
           --generated-root "$CODEX_HOME_DIR/generated_images" --thread "$thread" \
           --repo-root "$root" --project "$PROJ" --writable-dirs "$IDIR/writable-dirs" \
           --write-paths "${wp:-[]}" --mode "${mode:-broad}" 2>/dev/null)"
  images_status="$(printf '%s' "$out" | jq -r '.status // "none"' 2>/dev/null)"; images_status="${images_status:-none}"
  assets_json="$(printf '%s' "$out" | jq -c '.images // []' 2>/dev/null)"; assets_json="${assets_json:-[]}"
  assets_note="$(printf '%s' "$out" | jq -r '.notes[]?' 2>/dev/null)"
  # The helper always answers; no answer at all is said, never passed over as "no images".
  [ -n "$out" ] || assets_note="Не вдалося перенести зображення Codex: помічник не відповів (запис: $CALL_DIR)."
  DESIGN_ROOT="$root"
  return 0
}

# What the design calls were, for the gate (it asks whether a change to what a person sees went
# through Codex) and for the record: the call, its files, its images, whether the patch applied.
design_record() {   # $1=applies true/false
  local files
  files="$(grep -E '^diff --git ' "$patch" 2>/dev/null | sed -E 's|^diff --git a/(.*) b/.*$|\1|' | sort -u | jq -R . | jq -sc .)"
  jq -nc --argjson n "$n" --arg did "$DISPATCH_ID" --arg run "$RUN_ID" --argjson at "$(date +%s)" \
     --argjson files "${files:-[]}" --argjson images "$assets_json" --arg imgs "$images_status" \
     --argjson imagegen "$IMAGEGEN" --argjson applies "$1" --arg patch "$patch" \
     --arg root "${DESIGN_ROOT:-$ASK_DIR}" \
     '{call:$n, dispatch_id:$did, run_id:$run, at:$at, files:$files, images:$images,
       images_status:$imgs, imagegen_installed:($imagegen == 1), applies:$applies, patch:$patch, root:$root}' \
     >> "$IDIR/design-consults.jsonl" 2>/dev/null || true
  run_still_ours "$IDIR" && journal_event "$IDIR" design-by-codex "design $n: $(printf '%s' "$files" | jq -r 'join(", ")' 2>/dev/null | clip_utf8 200)" \
    "$(jq -nc --argjson n "$n" --arg s "$images_status" --argjson a "$1" '{source:"codex",call:$n,images:$s,applies:$a}')" 2>/dev/null || true
}

started="$(date +%s)"
# The question on stdin: an argument is capped at 128 KiB on Linux.
( cd "$ASK_DIR" && printf '%s' "$prompt" | perl -e 'alarm shift; exec @ARGV' "$TIMEOUT" \
  "$CODEX_BIN" exec $(codex_effort_flags) --sandbox read-only --skip-git-repo-check --ephemeral --json \
  -o "$CALL_DIR/final.md" - > "$CALL_DIR/events.jsonl" 2> "$CALL_DIR/stderr.log" )
rc=$?; ended="$(date +%s)"; elapsed=$((ended - started))
usage="$(jq -sc '[.. | objects | .usage? // empty] | last // {}' "$CALL_DIR/events.jsonl" 2>/dev/null || echo '{}')"
[ -n "$usage" ] || usage='{}'

# What Codex actually said on its way out. The reason was always on disk and never reached anyone:
# the feed showed a bare "code 1" and the director was left guessing between a crash, an expired
# login and a subscription that had run out.
#
# And it is not the LAST lines. A refusal says why on line 1 and prints five lines of usage after
# it, so `tail -3` kept "Usage: codex exec [OPTIONS] <COMMAND> [ARGS] For more information, try
# '--help'" and dropped `error: invalid UTF-8 was detected in one or more arguments` — the only
# line that said anything. The same rule as `preflight.sh`'s `peer_stderr_note`, deliberately.
stderr_note() {
  [ -s "$CALL_DIR/stderr.log" ] || return 0
  local clean note
  clean="$(grep -v -e '^[[:space:]]*$' -e 'Reading additional input from stdin' "$CALL_DIR/stderr.log" 2>/dev/null)"
  [ -n "$clean" ] || return 0
  note="$(printf '%s\n' "$clean" \
    | awk 'BEGIN { seen = 0 }
           !seen && /^([[:space:]]*)(error|Error|ERROR)[:[:space:]]|invalid|[Nn]ot logged in|[Uu]nauthorized|401|403|quota|rate limit/ { seen = 1 }
           seen { print; if (++n == 3) exit }' \
    | grep -v -E "^Usage:|^For more information|^Options:|^Commands:|^Arguments:|try .--help.")"
  [ -n "$note" ] || note="$(printf '%s\n' "$clean" \
      | grep -v -E "^Usage:|^For more information|^Options:|^Commands:|^Arguments:|try .--help." \
      | tail -3)"
  [ -n "$note" ] || note="$(printf '%s\n' "$clean" | tail -3)"
  printf '%s' "$note" | tr '\n' ' ' | sed 's/[[:space:]]\{2,\}/ /g' | cut -c1-300
}

if [ "$rc" = 0 ] && [ -s "$CALL_DIR/final.md" ]; then
  status=ok
else
  # An empty answer with a clean exit used to be reported as a SUCCESSFUL consultation that
  # happened to say nothing: the script printed a failure to stderr and then exited 0. Claude read
  # the zero, believed it had asked, and moved on having been told nothing.
  case "$rc" in
    0)   status=empty;   reason="Codex завершився без помилки, але не сказав нічого" ;;
    142) status=timeout; reason="Codex не відповів за ${TIMEOUT}с — виклик зупинено за таймаутом" ;;
    *)   status=failed;  reason="Codex зупинився з помилкою (код $rc) через ${elapsed}с" ;;
  esac
  note="$(stderr_note)"
  [ -n "$note" ] && reason="$reason — $note"
  hint="$(auth_failure_hint "$note")"
  [ -n "$hint" ] && reason="$reason
$hint"
  # The line that fitted is a hint; the file behind it is the answer.
  [ -s "$CALL_DIR/stderr.log" ] && reason="$reason
Повний лог запуску: $CALL_DIR/stderr.log"
fi

jq -n --argjson n "$n" --arg run "$RUN_ID" --arg dispatch "$DISPATCH_ID" --argjson rc "$rc" \
  --argjson seconds "$elapsed" --argjson usage "$usage" --arg status "$status" \
  --arg reason "${reason:-}" \
  --arg effort "${SUPERVISOR_CODEX_EFFORT:-}" --arg model "${SUPERVISOR_CODEX_MODEL:-}" \
  '{call:$n,run_id:$run,dispatch_id:$dispatch,status:$status,exit_code:$rc,
    duration_seconds:$seconds,usage:$usage,codex_effort:$effort,codex_model:$model}
   + (if $reason == "" then {} else {reason:$reason} end)' > "$CALL_DIR/metrics.json"

if [ "$status" = ok ]; then
  # Codex answered, so the queue of questions he never saw is no longer owed: the worker is back in
  # touch with him and can ask the rest itself.
  run_still_ours "$IDIR" && codex_consultations_settled "$IDIR"
  run_still_ours "$IDIR" && journal_event "$IDIR" peer-consultation "consultation $n completed" "$(jq -nc --argjson n "$n" --arg q "$(printf '%s' "$QUESTION" | clip_utf8 180)" --arg m "$MODE" '{source:"worker",call:$n,question:$q,mode:$m}')"
  if [ "$MODE" = patch ] || [ "$MODE" = design ]; then
    patch="$CALL_DIR/change.patch"
    awk '/^===PATCH===[[:space:]]*$/ {on=1; next} /^===END===[[:space:]]*$/ {on=0} on' "$CALL_DIR/final.md" > "$patch"
    if [ ! -s "$patch" ]; then
      rm -f "$patch"
      cat "$CALL_DIR/final.md"
      printf '\nCodex відповів без патча між ===PATCH=== і ===END===. Запис: %s\n' "$CALL_DIR" >&2
      exit 3
    fi
    sed -n '/^===END===[[:space:]]*$/,$p' "$CALL_DIR/final.md" | sed '1d' | grep -v -E '^===ASSET(S-UNAVAILABLE)?===' || true
    printf '\nПатч Codex: %s\nФайли: %s\n' "$patch" \
      "$(grep -E '^diff --git ' "$patch" | sed -E 's|^diff --git a/(.*) b/.*$|\1|' | sort -u | tr '\n' ' ')"
    assets_note=""; assets_json="[]"; images_status=none
    if [ "$MODE" = design ]; then
      design_assets "$CALL_DIR/final.md"
      # An image laid beside a file of that name: his patch is made to name the file it got, so the
      # patch applied is the one the gate later checks (review of 22 Dec: "fix the reference" made
      # the worker's line differ from his).
      printf '%s' "$assets_json" | jq -r '.[] | select(.dest and .rel and .dest != .rel) | [.dest, .rel] | @tsv' 2>/dev/null \
        | while IFS=$'\t' read -r _from _to; do
            # Only the lines his patch adds: a line already in the file that names the old picture is
            # context, and changing it there would make the patch apply nowhere (22 Dec).
            python3 -c 'import sys; p, a, b = sys.argv[1:4]; ls = open(p, encoding="utf-8").read().split("\n"); open(p, "w", encoding="utf-8").write("\n".join(l.replace(a, b) if l.startswith("+") and not l.startswith("+++") else l for l in ls))' \
              "$patch" "$_from" "$_to"
          done
    fi
    applies=false
    if check="$(git -C "$ASK_DIR" apply --check --recount "$patch" 2>&1)"; then applies=true; fi
    if [ "$MODE" = design ] && [ "$applies" = false ] && [ "$assets_json" != "[]" ]; then
      # A design that does not apply leaves nothing in the project: its images go with it, so a
      # retry lays its own under the same names (review of 22 Dec).
      printf '%s' "$assets_json" | jq -r '.[].file // empty' 2>/dev/null | while IFS= read -r _img; do
        [ -f "$_img" ] && [ ! -L "$_img" ] && rm -f "$_img"
      done
      assets_note="$(printf '%s\n' "$assets_note" | grep -v '^Зображення Codex: ')
Зображення цього дизайну прибрано з проєкту, бо патч не накладається."
      assets_json="[]"; images_status=none
    fi
    [ "$MODE" = design ] && design_record "$applies"
    if [ "$applies" = true ]; then
      printf 'Накладається чисто. Застосуй: git -C %s apply --recount %s — і перевір: за результат відповідаєш ти.\n' "$(printf '%q' "$ASK_DIR")" "$(printf '%q' "$patch")"
      [ -n "$assets_note" ] && printf '%s\n' "$assets_note"
      [ "$MODE" = design ] && printf 'Потім запусти продукт і покажи рецензенту стани, які Codex назвав: %s/show-reviewer <кадр> "що на ньому".\n' "$IDIR"
      exit 0
    fi
    [ -n "$assets_note" ] && printf '%s\n' "$assets_note"
    printf 'НЕ накладається на поточну теку: %s\nПопроси Codex ще раз з тим, що змінилось%s.\n' \
      "$(printf '%s' "$check" | head -3 | tr '\n' ' ')" \
      "$([ "$MODE" = design ] && printf ' — дизайн пише він, тож переробляти його вручну не треба' || printf ' або зроби зміну сам')"
    exit 3
  fi
  cat "$CALL_DIR/final.md"
  exit 0
fi

printf '%s\n' "$reason" > "$CALL_DIR/final.md"
printf '%s\n' "$reason" >&2
echo "Працюй далі на доказах з репозиторію й повтори питання пізніше (запис: $CALL_DIR). Прогін від цього не завершиться без Codex." >&2
printf '%s [consult-codex] consultation %s %s — %s\n' "$(date '+%F %T')" "$n" "$status" "$reason" >> "$LOG" 2>/dev/null || true
run_still_ours "$IDIR" && journal_event "$IDIR" peer-consultation-failed "consultation $n: $reason" \
  "$(jq -nc --argjson n "$n" --arg s "$status" '{source:"worker",call:$n,status:$s}')"
run_still_ours "$IDIR" && codex_gap "$IDIR" consultation "$(printf '%s' "$reason" | head -1)"
case "$status" in
  empty)   exit 3 ;;
  timeout) exit 4 ;;
  *)       exit "$rc" ;;
esac
