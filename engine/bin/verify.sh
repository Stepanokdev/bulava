#!/bin/bash
set -u
BIN_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="${BASH_SOURCE[0]}"; while [ -L "$SELF" ]; do d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"; case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac; done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"
. "$BIN_DIR/supervisor-lib.sh"
. "$BIN_DIR/lib/check-reuse.sh"

PROJ="$(canon_path "${1:?usage: verify.sh <project-dir> <session-id> [instance-dir] [base-sha]}")"
SID="${2:-adhoc}"
IDIR_ARG="${3:-}"; BASE_SHA_ARG="${4:-}"
STEP_TO="${SUPERVISOR_VERIFY_STEP_TIMEOUT}"
TOTAL_TO="${SUPERVISOR_VERIFY_TOTAL_TIMEOUT}"
START_TS=$(date +%s)

if [ -n "$IDIR_ARG" ]; then IDIR="$IDIR_ARG"; else IDIR="$(instance_dir "$(slug_for "$PROJ")")"; fi
if [ -d "$IDIR" ]; then EVIDENCE_DIR="$IDIR/evidence/$SID"; else EVIDENCE_DIR="$SUP_STATE/evidence/$SID"; fi
rm -rf "$EVIDENCE_DIR"; mkdir -p "$EVIDENCE_DIR"
if [ -n "$BASE_SHA_ARG" ]; then BASE_SHA="$BASE_SHA_ARG"
else BASE_SHA="$(read_base_sha "$IDIR")"; fi

VPROFILE="$(runspec_get "$IDIR" '.verification_profile')"; : "${VPROFILE:=standard}"

# Checks registered with `add-check --final` are the heavy ones: a full CI suite of 43 minutes ran
# before every review round of one server task (Nov 2026), eight times, all green, while each
# round changed a few lines. They run only once the reviewer has passed the work (review-gate.sh,
# VERIFY_FINAL=1): then only they run, and nothing of the stack's own steps.
FINAL_MODE=0
if [ "${VERIFY_FINAL:-0}" = 1 ]; then FINAL_MODE=1; SKIP_STACKS=1; fi
# Read once, then out of the environment: every check this verifier runs is run as the worker would
# run it by hand. Left exported, it reached a registered check that runs the review gate itself, and
# THAT gate's verifier became a final pass that built and tested nothing (8 Dec). The round number
# likewise: left exported, every test suite this verifier ran that calls verify.sh itself ran as a fix
# round and chose its tests from a snapshot it never meant to have (Dec 2026).
VROUND="${VERIFY_ROUND:-}"
unset VERIFY_FINAL VERIFY_ROUND

CRIT_JSON=""   # accumulates JSON objects, comma-separated
# $7 is how long the step took, in milliseconds, for a step that ran; $8 a JSON object merged in
# (a pass taken from an earlier round says where it came from). Both are additive: a reader that does
# not know them reads the same criterion as before.
add_criterion() {  # $1 crit  $2 command  $3 exit_code  $4 artifact  $5 status  $6 note  [$7 duration_ms]  [$8 extra json]
  local obj extra="${8:-}"; [ -n "$extra" ] || extra='{}'
  obj="$(jq -n --arg c "$1" --arg cmd "$2" --argjson ec "${3:-0}" \
    --arg art "${4:-}" --arg st "$5" --arg note "${6:-}" --arg ms "${7:-}" --argjson extra "$extra" \
    '{criterion:$c,command:$cmd,exit_code:$ec,artifact:$art,status:$st,note:$note}
     + (if ($ms | test("^[0-9]+$")) then {duration_ms:($ms|tonumber)} else {} end) + $extra')"
  CRIT_JSON="${CRIT_JSON:+$CRIT_JSON,}$obj"
}
last_criterion_status() { printf '[%s]' "$CRIT_JSON" | jq -r '.[-1].status // ""' 2>/dev/null; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%d", time()*1000' 2>/dev/null || printf '%s000' "$(date +%s)"; }
drop_last_criterion() { CRIT_JSON="$(printf '[%s]' "$CRIT_JSON" | jq -c '.[:-1][]' 2>/dev/null | paste -sd, -)"; }
VERIFY_T0="$(now_ms)"

redact() {  # mask obvious secrets in a captured log (portable: perl -i)
  local f="$1"; [ -f "$f" ] || return 0
  perl -i -pe 's/(AKIA|ASIA)[A-Z0-9]{8,}/[REDACTED-AWS]/g; s/gh[pousr]_[A-Za-z0-9]{20,}/[REDACTED-GH]/g; s/(Bearer\s+)\S{12,}/$1\[REDACTED\]/gi; s/\bsk-[A-Za-z0-9_-]{12,}/[REDACTED-KEY]/g; s/([A-Za-z0-9_]*(?:TOKEN|SECRET|PASSWORD|API_KEY)[A-Za-z0-9_]*\s*[=:]\s*)\S+/$1\[REDACTED\]/gi;' "$f" 2>/dev/null || true
}

# A criterion written in Ukrainian has no ASCII in it, so this used to return an empty string: the
# log became `.log`, hidden, and the NEXT such criterion overwrote it. The reviewer reads those
# logs — two checks sharing one file means one of them cannot be read at all. When there is nothing
# nameable left, the criterion's own digest names it: stable between runs, distinct per criterion.
slugify(){
  local out
  out="$(printf '%s' "$1" | tr -c 'A-Za-z0-9' '-' | sed 's/--*/-/g; s/^-//; s/-$//' | cut -c1-60)"
  case "$out" in
    ''|-) out="" ;;
  esac
  if [ "${#out}" -lt 3 ]; then
    out="check-$(printf '%s' "$1" | shasum -a 256 | cut -c1-10)"
  fi
  printf '%s' "$out"
}

budget_left(){ [ $(( $(date +%s) - START_TS )) -lt "$TOTAL_TO" ]; }

run_step() {  # $1 criterion  $2 timeout ; then the command + args
  local crit="$1" to="$2"; shift 2
  local tool="$1" log ec status note=""
  log="$EVIDENCE_DIR/$(slugify "$crit").log"
  # Two criteria whose names slug alike ("Full suite (Linux)", "Full suite - Linux") would share one
  # file, and the second would overwrite the first one's proof: each gets its own, by its digest.
  [ -e "$log" ] && log="${log%.log}-$(printf '%s' "$crit" | shasum -a 256 | cut -c1-10).log"
  if ! budget_left; then
    add_criterion "$crit" "$*" 0 "" inconclusive "skipped — total verify budget exceeded"; return
  fi
  if ! command -v "$tool" >/dev/null 2>&1; then
    add_criterion "$crit" "$*" 127 "" inconclusive "tool not found: $tool"; return
  fi
  # Stdin is closed for every step, and that is not tidiness.
  #
  # The loop below reads the registered checks FROM STDIN. One of them ran `ssh`, which drains
  # stdin when it is not given `-n` — so it swallowed the rest of the file, and every check
  # registered after it was never run and never appeared in the evidence. Not failed, not skipped:
  # absent. A registered check that can vanish without a trace is worse than no check at all,
  # because the report then reads as complete.
  local t0 ms; t0="$(now_ms)"
  ( cd "${STEP_DIR:-$PROJ}" && perl -e 'alarm shift; exec @ARGV' "$to" "$@" ) >"$log" 2>&1 </dev/null; ec=$?
  ms=$(( $(now_ms) - t0 )); [ "$ms" -ge 0 ] 2>/dev/null || ms=0
  LAST_STEP_LOG="$log"
  case "$ec" in
    0)   status=pass ;;
    142) status=inconclusive; note="timed out after ${to}s" ;;   # SIGALRM
    *)   status=fail ;;
  esac
  redact "$log"
  add_criterion "$crit" "$*" "$ec" "$log" "$status" "$note" "$ms"
}

NOBASE=0   # a run's instance with no base commit: suites run, a full-tree build does not (see below)
should_build() {  # $1 = ERE of buildable paths
  local re="$1" files
  [ "$NOBASE" = 1 ] && return 1
  [ -n "$BASE_SHA" ] && git -C "$PROJ" cat-file -e "$BASE_SHA" 2>/dev/null || return 0
  files="$(git -C "$PROJ" diff "$BASE_SHA" --name-only 2>/dev/null; worker_untracked "$PROJ" "$IDIR")"
  printf '%s\n' "$files" | grep -qiE "$re"
}
skip_build() {  # record a skipped build step (neutral, never blocks)
  if [ "$NOBASE" = 1 ]; then
    add_criterion "$1" "$2" 0 "" skipped "no base commit for this run — a full-tree build is refused"
  else
    add_criterion "$1" "$2" 0 "" skipped "no buildable change since base"
  fi
}

# Whether this folder holds nothing a test suite could fail on: no change at all since the run
# began, or only prose.
#
# The review reaches the verifier only when something changed — here, or in one of the product's
# other repositories. A primary folder with no change of its own therefore means the work was done
# next door, and the heavy root `npm test` that ran here anyway (a big monorepo's whole suite, after
# a fix in a sibling) measured a folder nobody touched and filed the result as a pass. A README edit
# is the same: no suite reads it.
#
# Deliberately narrow. Prose is .md/.rst/.adoc and nothing else — a `.yaml`, a `.txt` (requirements
# files), an `.env.example` all keep the suite. Renames are listed as a deletion and an addition, so
# code moved under a `.md` name still counts as code removed. No known base commit: nothing can be
# said, so the suite runs. A project's own `./verify.sh` is not governed by this at all — it may be
# what checks repositories nested inside a folder whose own git sees nothing.
UNTESTED=0; UNTESTED_NOTE=""
_x_covered=""   # the other repositories this pass verified (filled where they are, below)
nothing_testable_changed() {
  [ -n "$BASE_SHA" ] && git -C "$PROJ" cat-file -e "$BASE_SHA" 2>/dev/null || return 1
  local tracked files elsewhere
  tracked="$(git -C "$PROJ" diff --no-renames --name-only "$BASE_SHA" 2>/dev/null)" || return 1
  files="$(printf '%s\n%s\n' "$tracked" "$(worker_untracked "$PROJ" "$IDIR")" | grep .)"
  if [ -n "$files" ] && printf '%s\n' "$files" | grep -qviE '\.(md|markdown|rst|adoc)$'; then
    return 1
  fi
  if [ -z "$files" ]; then
    UNTESTED_NOTE="nothing in this folder changed since the run began, so its suite was not run"
  else
    UNTESTED_NOTE="only documentation changed in this folder since the run began, so its suite was not run"
  fi
  elsewhere="$( { [ -d "$IDIR" ] && extra_repos_changed "$IDIR"; } 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
  # Where the change is, not whether it was checked: that is decided further down, where the other
  # repositories are verified in this same pass (`unverified_elsewhere` says which were not).
  [ -n "$elsewhere" ] && UNTESTED_NOTE="$UNTESTED_NOTE; the change is in: $elsewhere"
  return 0
}
skip_suite() {  # $1 criterion  $2 command — a suite this run gave no reason to run
  add_criterion "$1" "$2" 0 "" skipped "$UNTESTED_NOTE"
}
has_npm_script(){ jq -e --arg s "$1" '.scripts[$s] // empty' "$PROJ/package.json" >/dev/null 2>&1; }

detect_pm(){
  local pm; pm="$(jq -r '.packageManager // empty' "$PROJ/package.json" 2>/dev/null | sed 's/@.*//')"
  case "$pm" in pnpm|yarn|npm) printf '%s\n' "$pm"; return;; esac
  { [ -f "$PROJ/pnpm-lock.yaml" ] || [ -f "$PROJ/pnpm-workspace.yaml" ]; } && { printf 'pnpm\n'; return; }
  [ -f "$PROJ/yarn.lock" ] && { printf 'yarn\n'; return; }
  printf 'npm\n'
}
is_js_workspace(){ [ -f "$PROJ/pnpm-workspace.yaml" ] || jq -e '.workspaces // empty' "$PROJ/package.json" >/dev/null 2>&1; }
pkg_has_script(){ jq -e --arg s "$2" '.scripts[$s] // empty' "$PROJ/$1/package.json" >/dev/null 2>&1; }
changed_js_pkgs(){
  { [ -n "$BASE_SHA" ] && git -C "$PROJ" diff --name-only "$BASE_SHA" 2>/dev/null; \
    worker_untracked "$PROJ" "$IDIR"; } \
  | while IFS= read -r f; do
      [ -n "$f" ] || continue
      local d; d="$(dirname "$f")"
      while [ "$d" != "." ] && [ "$d" != "/" ]; do
        [ -f "$PROJ/$d/package.json" ] && { printf './%s\n' "$d"; break; }
        d="$(dirname "$d")"
      done
    done | sort -u
}

# A review round runs the XCTest classes the change can reach, not the whole suite.
#
# Bulava's own suite is ~1950 tests and seven minutes; it ran in full before every round, for a
# one-line change as much as for a new screen. lib/xctest-select.py picks the classes by reference
# (what the changed lines declare, the member each hunk sits in, the catalogue keys that changed) and
# answers ALL whenever it cannot be sure. When it selected, the full suite is registered as a final
# check (`add-check --final` machinery, marked as the engine's): it runs once, after the reviewer
# passed the work, and a failure there sends the work back with its log. A round that ran the whole
# suite and passed retires that check again. SUPERVISOR_XCTEST_SELECT=0 runs everything every round.
XCTEST_FULL_CRIT="повний набір XCTest — один раз, перед прийняттям (рушій)"
xctest_full_check() {   # $1=register|retire  $2=scheme $3=dest
  [ -d "$IDIR" ] || return 0
  # The full suite owed, or run green, covers the classes owed for changes outside the app.
  [ -n "${XCTEST_OUTSIDE_CRIT:-}" ] && xctest_outside_check retire
  local checks="$IDIR/checks.jsonl" argv line
  if [ -f "$checks" ]; then
    jq -c --arg c "$XCTEST_FULL_CRIT" 'select(.criterion != $c)' "$checks" > "$checks.tmp.$$" 2>/dev/null \
      && mv -f "$checks.tmp.$$" "$checks" || rm -f "$checks.tmp.$$"
  fi
  [ "$1" = register ] || return 0
  argv="$(jq -nc --arg s "$2" --arg d "$3" --arg dd "$DD" \
    '["xcodebuild","test","-scheme",$s,"-destination",$d,"-derivedDataPath",$dd,"CODE_SIGNING_ALLOWED=NO"]')"
  line="$(jq -nc --arg c "$XCTEST_FULL_CRIT" --argjson argv "$argv" --arg cwd "$PROJ" --arg to "$STEP_TO" \
    --arg ts "$(date '+%F %T')" --arg rid "$(cat "$IDIR/run-id" 2>/dev/null || true)" \
    '{ts:$ts, run_id:$rid, criterion:$c, argv:$argv, cwd:$cwd, timeout:($to|tonumber), final:true, engine:true}')" \
    && printf '%s\n' "$line" >> "$checks"
}
# The same for the shell suite: a round that ran a selection owes the whole folder once, before
# acceptance (lib/shell-suite-full.sh, judged against the base like the round); a round that ran
# every test of the folder and passed settles it.
shell_full_crit() { printf 'весь shell-набір %s — один раз, перед прийняттям (рушій)' "$1"; }
shell_full_check() {   # $1=register|retire  $2=tests dir
  [ -d "$IDIR" ] || return 0
  local checks="$IDIR/checks.jsonl" crit argv line
  crit="$(shell_full_crit "$2")"
  if [ -f "$checks" ]; then
    jq -c --arg c "$crit" 'select(.criterion != $c)' "$checks" > "$checks.tmp.$$" 2>/dev/null \
      && mv -f "$checks.tmp.$$" "$checks" || rm -f "$checks.tmp.$$"
  fi
  [ "$1" = register ] || return 0
  argv="$(jq -nc --arg s "$BIN_DIR/lib/shell-suite-full.sh" --arg p "$PROJ" --arg t "$2" --arg b "$BASE_SHA" \
    --arg o "$IDIR/shell-full-$(printf '%s' "$2" | tr '/' '-')" '["bash",$s,$p,$t,$b,$o]')"
  line="$(jq -nc --arg c "$crit" --argjson argv "$argv" --arg cwd "$PROJ" --arg to "$TOTAL_TO" \
    --arg ts "$(date '+%F %T')" --arg rid "$(cat "$IDIR/run-id" 2>/dev/null || true)" \
    '{ts:$ts, run_id:$rid, criterion:$c, argv:$argv, cwd:$cwd, timeout:($to|tonumber), final:true, engine:true}')" \
    && printf '%s\n' "$line" >> "$checks"
}
# A change outside what the app is built from (the engine, the site) that some XCTest classes read:
# those classes are owed once before acceptance, not run in every round. Night Shift, 8–19 Dec: a
# change to the engine's scripts built the whole app and ran its tests each round, because a few test
# classes read the scripts (the interface's words for the engine's sentences). Kept as one final
# check of the classes, every round's added to the earlier ones; a full suite owed covers them.
XCTEST_OUTSIDE_CRIT="класи XCTest, що читають змінені файли поза застосунком — один раз, перед прийняттям (рушій)"
xctest_outside_check() {   # $1=register|retire  [$2=scheme $3=dest $4=classes, one per line]
  [ -d "$IDIR" ] || return 0
  local checks="$IDIR/checks.jsonl" prev="" all line argv
  if [ -f "$checks" ]; then
    prev="$(jq -r --arg c "$XCTEST_OUTSIDE_CRIT" 'select(.criterion == $c) | .argv[] | select(startswith("-only-testing:")) | sub("^-only-testing:"; "")' "$checks" 2>/dev/null)"
    jq -c --arg c "$XCTEST_OUTSIDE_CRIT" 'select(.criterion != $c)' "$checks" > "$checks.tmp.$$" 2>/dev/null \
      && mv -f "$checks.tmp.$$" "$checks" || rm -f "$checks.tmp.$$"
  fi
  [ "$1" = register ] || return 0
  # The full suite is owed already: it runs these classes too.
  [ -f "$checks" ] && jq -e --arg c "$XCTEST_FULL_CRIT" 'select(.criterion == $c)' "$checks" >/dev/null 2>&1 && return 0
  all="$(printf '%s\n%s\n' "$prev" "$4" | grep . | sort -u)"
  argv="$(printf '%s\n' "$all" | jq -R . | jq -sc --arg s "$2" --arg d "$3" --arg dd "$DD" \
    '["xcodebuild","test","-scheme",$s,"-destination",$d,"-derivedDataPath",$dd,"CODE_SIGNING_ALLOWED=NO"] + map("-only-testing:" + .)')"
  line="$(jq -nc --arg c "$XCTEST_OUTSIDE_CRIT" --argjson argv "$argv" --arg cwd "$PROJ" --arg to "$STEP_TO" \
    --arg ts "$(date '+%F %T')" --arg rid "$(cat "$IDIR/run-id" 2>/dev/null || true)" \
    '{ts:$ts, run_id:$rid, criterion:$c, argv:$argv, cwd:$cwd, timeout:($to|tonumber), final:true, engine:true}')" \
    && printf '%s\n' "$line" >> "$checks"
}
# A scheme with no test action is not a failure of the work: xcodebuild says "Scheme X is not currently
# configured for the test action", and the round said FAIL for code nobody broke (a client iOS app, Dec 2026).
xctest_no_test_action() {   # $1 = scheme; rewrites the last criterion when that is what happened
  [ "$(last_criterion_status)" = fail ] && [ -n "${LAST_STEP_LOG:-}" ] \
    && grep -q "is not currently configured for the test action" "$LAST_STEP_LOG" 2>/dev/null || return 0
  CRIT_JSON="$(printf '[%s]' "$CRIT_JSON" | jq -c --arg s "$1" '.[:-1][], (.[-1] | .status = "inconclusive"
      | .note = "scheme \($s) has no test action configured: nothing was tested, and nothing failed")' | paste -sd, -)"
}
xctest_last_no_test_action() { printf '[%s]' "$CRIT_JSON" | jq -e '.[-1].note // "" | test("has no test action")' >/dev/null 2>&1; }
xctest_round() {   # $1=scheme $2=dest $3=test targets, one per line
  local scheme="$1" dest="$2" targets="$3" sel="ALL" n changed
  local -a only=() tlist=()
  while IFS= read -r t; do [ -n "$t" ] && tlist[${#tlist[@]}]="$t"; done <<< "$targets"
  if [ "${SUPERVISOR_XCTEST_SELECT:-1}" != 0 ] && [ -n "$BASE_SHA" ] && git -C "$PROJ" cat-file -e "$BASE_SHA" 2>/dev/null; then
    if [ "$SEL_INCREMENTAL" = 1 ]; then
      changed="$(printf '%s\n' "$SEL_CHANGED" | grep . | sort -u)"
    else
      changed="$( { git -C "$PROJ" diff --no-renames --name-only "$BASE_SHA" 2>/dev/null; worker_untracked "$PROJ" "$IDIR"; } | grep . | sort -u)"
    fi
    sel="$(printf '%s\n' "$changed" | XCTEST_SELECT_TO="$SEL_TO" python3 "$BIN_DIR/lib/xctest-select.py" "$PROJ" "$SEL_FROM" "${tlist[@]}" 2>/dev/null)" || sel="ALL"
    [ -n "$sel" ] || sel="ALL"
  fi
  case "$sel" in
    ALL)
      run_step "unit tests pass" "$STEP_TO" xcodebuild test -scheme "$scheme" \
        -destination "$dest" -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO
      xctest_no_test_action "$scheme"
      # Green settles the full suite; red keeps it owed until a full run is green; a scheme that has
      # no test action can never run it, and owes nothing.
      if [ "$(last_criterion_status)" = pass ] || xctest_last_no_test_action; then xctest_full_check retire
      else xctest_full_check register "$scheme" "$dest"; fi
      ;;
    UNTOUCHED)
      if [ "$SEL_INCREMENTAL" = 1 ]; then
        # Nothing the app is built from changed in this fix round; what earlier rounds owe stays owed.
        add_criterion "unit tests pass" "xcodebuild test -scheme $scheme" 0 "" skipped \
          "nothing the app is built from changed since the previous round; a full suite an earlier round owed still runs before acceptance"
        return 0
      fi
      # A version stamp, the website, another language's code: nothing any test target builds.
      # Nothing is owed at the end either — a full run would test the same app as at the base.
      add_criterion "unit tests pass" "xcodebuild test -scheme $scheme" 0 "" skipped \
        "nothing the app is built from changed (a version stamp or files outside the app); no test runs, now or before acceptance"
      xctest_full_check retire
      ;;
    OUTSIDE*)
      local outside; outside="$(printf '%s\n' "$sel" | sed 1d | grep .)"
      add_criterion "unit tests pass" "xcodebuild test -scheme $scheme" 0 "" skipped \
        "nothing the app is built from changed; $(printf '%s\n' "$outside" | grep -c .) test classes read the files that did ($(printf '%s' "$outside" | sed 's#.*/##' | tr '\n' ' ' | sed 's/ $//')) and run once before acceptance — no app build in this round"
      xctest_outside_check register "$scheme" "$dest" "$outside"
      ;;
    NONE)
      add_criterion "unit tests pass" "xcodebuild test -scheme $scheme" 0 "" skipped \
        "no test class refers to anything this change touches; the full suite runs once before acceptance"
      xctest_full_check register "$scheme" "$dest"
      ;;
    *)
      while IFS= read -r one; do [ -n "$one" ] && only[${#only[@]}]="-only-testing:$one"; done <<< "$sel"
      n="${#only[@]}"
      run_step "unit tests pass ($n classes the change reaches)" "$STEP_TO" xcodebuild test -scheme "$scheme" \
        -destination "$dest" -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO "${only[@]}"
      xctest_no_test_action "$scheme"
      if xctest_last_no_test_action; then xctest_full_check retire
      else xctest_full_check register "$scheme" "$dest"; fi
      ;;
  esac
}

# A fix round chooses its tests by what changed since the tree the previous round verified, not since
# the task's base: in Night Shift, 27 fix rounds (8–19 Dec) re-ran every test the whole task reached,
# 14.8 hours, for fixes of a few lines. What the task as a whole owes is not lost: a round that ran a
# selection registered the whole suite as a final check (shell_full_check, xctest_full_check), and a
# later round never retires it on its own smaller change. The tree is the working tree as it was when
# this round began — staged, unstaged and new files included (a throwaway index; the repository's own
# index is not touched) — kept per run and base. No snapshot, a different run or base, a folder that
# is not its repository's top: the selection is from the base, as before. SUPERVISOR_FIX_ROUND_SELECT=0
# turns it off.
SEL_FROM="$BASE_SHA"; SEL_TO=""; SEL_INCREMENTAL=0; SEL_CHANGED=""; VERIFY_TREE=""
verify_tree_now() {   # → the tree id of the project's working tree as it is now, or nothing
  local idx top
  top="$(git -C "$PROJ" rev-parse --show-toplevel 2>/dev/null)" || return 0
  [ "$(cd "$top" 2>/dev/null && pwd -P)" = "$(cd "$PROJ" 2>/dev/null && pwd -P)" ] || return 0
  idx="$(mktemp "${TMPDIR:-/tmp}/verify-index.XXXXXX")" || return 0
  rm -f "$idx"
  if GIT_INDEX_FILE="$idx" git -C "$PROJ" read-tree HEAD 2>/dev/null \
     && GIT_INDEX_FILE="$idx" git -C "$PROJ" add -A . 2>/dev/null; then
    GIT_INDEX_FILE="$idx" git -C "$PROJ" write-tree 2>/dev/null
  fi
  rm -f "$idx" "$idx.lock" 2>/dev/null
}
if [ "$FINAL_MODE" = 0 ] && [ -d "$IDIR" ] && [ -n "$BASE_SHA" ]; then
  VERIFY_TREE="$(verify_tree_now)"
  _snap="$IDIR/verify-snapshot.json"
  if [ -n "$VERIFY_TREE" ] && [ "${VROUND:-1}" -ge 2 ] 2>/dev/null && [ "${SUPERVISOR_FIX_ROUND_SELECT:-1}" != 0 ] \
     && [ -s "$_snap" ] && jq -e --arg b "$BASE_SHA" --arg p "$PROJ" --arg run "$(check_reuse_run_id "$IDIR")" \
          '.base_sha == $b and .project == $p and (.run_id // "") == $run' "$_snap" >/dev/null 2>&1; then
    _prev_tree="$(jq -r '.tree // empty' "$_snap")"
    if [ -n "$_prev_tree" ] && git -C "$PROJ" cat-file -e "$_prev_tree^{tree}" 2>/dev/null; then
      SEL_FROM="$_prev_tree"; SEL_TO="$VERIFY_TREE"; SEL_INCREMENTAL=1
      SEL_CHANGED="$(git -C "$PROJ" diff --no-renames --name-only "$SEL_FROM" "$SEL_TO" 2>/dev/null | sort -u)"
    fi
  fi
fi

STACKS="$(detect_stacks "$PROJ")"
ran_any=0

if [ "$VPROFILE" = none ] && [ "$FINAL_MODE" = 0 ]; then
  add_criterion "automated verification" "(profile=none)" 0 "" skipped "verification_profile=none (docs/non-code task)"
fi

# A run's instance with no base commit: nobody can say what changed. The unbounded full-tree build
# is still refused (an hour of xcodebuild for a run that may have touched one file), and that is said
# as inconclusive, so the evidence never reads as a pass. But the suites run: skipping them because
# "nothing changed" needs a base to say so, and with none the honest answer is to look.
if [ "$VPROFILE" != none ] && [ "$FINAL_MODE" = 0 ] && [ -d "$IDIR" ] && [ -z "$BASE_SHA" ]; then
  add_criterion "automated verification" "(no base_sha)" 0 "" inconclusive "instance run without a base SHA — refusing an unbounded full-tree build; test suites still run"
  NOBASE=1
fi

if [ "$VPROFILE" != none ] && [ -z "${SKIP_STACKS:-}" ]; then

UNTESTED=0; nothing_testable_changed && UNTESTED=1

if echo " $STACKS " | grep -q ' ios-native '; then
  ran_any=1
  # Whether to build and whether to test are two questions.
  # - The separate build runs when a file the build itself reads changed (and never with no base:
  #   a full-tree build for a run nobody can say anything about is refused).
  # - The tests run whenever anything but prose changed, the same rule as every other stack. A test
  #   reads more than the build list — fixtures, a .json or .yaml it loads, the strings catalogue,
  #   scripts bundled into the app — and `xcodebuild test` builds what it tests anyway. Only a folder
  #   with no change, or only prose, skips them (`nothing_testable_changed`).
  native_build=0; native_test=0
  # Only a file the app is built from builds it (lib/xctest-select.py --builds reads the project's own
  # list): a Swift script of the website is no reason to build Bulava.
  if [ "$NOBASE" != 1 ] && should_build '\.swift$|\.xcodeproj|\.xcworkspace|Package\.swift|\.plist$|\.xcassets' \
     && [ "$( { git -C "$PROJ" diff "$BASE_SHA" --name-only 2>/dev/null; worker_untracked "$PROJ" "$IDIR"; } | python3 "$BIN_DIR/lib/xctest-select.py" --builds "$PROJ" 2>/dev/null || echo yes)" != no ]; then
    native_build=1
  fi
  [ "$UNTESTED" != 1 ] && native_test=1
  [ "$native_build" = 1 ] && native_test=1
  if [ "$native_build" = 0 ] && [ "$native_test" = 0 ]; then
    skip_build "app builds" "xcodebuild build"
    skip_suite "unit tests pass" "xcodebuild test"
  elif ! command -v xcodebuild >/dev/null 2>&1; then
    add_criterion "app builds" "xcodebuild build" 127 "" inconclusive "tool not found: xcodebuild"
    [ "$native_build" = 0 ] && add_criterion "unit tests pass" "xcodebuild test" 127 "" inconclusive "tool not found: xcodebuild"
  else
    # The project's own scheme with tests, never a package dependency's (lib/xcode-scheme.py).
    scheme="$(cd "$PROJ" && xcodebuild -list -json 2>/dev/null | python3 "$BIN_DIR/lib/xcode-scheme.py" "$PROJ" 2>/dev/null)"
    if [ -n "$scheme" ]; then
      settings="$(cd "$PROJ" && xcodebuild -scheme "$scheme" -showBuildSettings 2>/dev/null)"
      sdk="$(printf '%s\n' "$settings" | awk -F' = ' '/[[:space:]]SDKROOT[[:space:]]*=/{print $2; exit}')"
      plats="$(printf '%s\n' "$settings" | awk -F' = ' '/SUPPORTED_PLATFORMS/{print $2; exit}')"
      case "$sdk$plats" in
        *macosx*) dest='platform=macOS' ;;
        *iphoneos*|*iphonesimulator*) dest='generic/platform=iOS Simulator' ;;
        *) dest='platform=macOS' ;;
      esac
      # Where this run's app ends up, for any suite that needs to audit the built bundle rather
      # than the sources. Without it a shell suite comparing app-against-checkout reads whatever
      # older build is lying around and reports a mismatch this run did not cause.
      # Build products are kept between the rounds of a run: the evidence folder is emptied at the
      # start of every round, and a DerivedData inside it made each round a clean build of the whole
      # app (two minutes before the first test, Bulava 7 Dec). Incremental is what Xcode is for.
      DD="$EVIDENCE_DIR/DerivedData"
      [ -d "$IDIR" ] && DD="$IDIR/DerivedData"
      export BULAVA_APP="$DD/Build/Products/Debug/Bulava.app"
      if [ "$native_build" = 0 ]; then
        skip_build "app builds ($dest)" "xcodebuild build -scheme $scheme"
      else
        run_step "app builds ($dest)" "$STEP_TO" xcodebuild build -scheme "$scheme" \
          -destination "$dest" -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO
      fi
      test_targets="$(cd "$PROJ" && xcodebuild -list -json 2>/dev/null | jq -r '((.project.targets // .workspace.targets) // [])[] | select(test("(?i)tests?$"))' 2>/dev/null)"
      has_tests="$(printf '%s\n' "$test_targets" | grep -c .)"
      if [ "$native_test" = 1 ] && [ "${has_tests:-0}" -gt 0 ] && [ "$dest" = 'platform=macOS' ]; then
        xctest_round "$scheme" "$dest" "$test_targets"
      fi
    else
      add_criterion "app builds" "xcodebuild build" 0 "" inconclusive "no scheme found (xcodebuild -list)"
    fi
  fi
  [ -f "$PROJ/.swiftlint.yml" ] && run_step "swiftlint clean" "$STEP_TO" swiftlint
fi

if [ -f "$PROJ/package.json" ]; then
  ran_any=1; export CI=1
  PM="$(detect_pm)"
  case "$PM" in
    pnpm) PM_INSTALL="pnpm install --frozen-lockfile" ;;
    yarn) PM_INSTALL="yarn install --immutable" ;;
    *)    if [ -f "$PROJ/package-lock.json" ]; then PM_INSTALL="npm ci"; else PM_INSTALL="npm install"; fi ;;
  esac
  if should_build '\.(ts|tsx|js|jsx|mjs|cjs|css|scss|sass|less|html|vue|svelte|astro|mdx|json)$'; then
    run_step "dependencies install" "$STEP_TO" $PM_INSTALL
    NODE_PKGS=""; [ "$PM" = pnpm ] && is_js_workspace && NODE_PKGS="$(changed_js_pkgs)"
    if [ -n "$NODE_PKGS" ]; then
      node_scoped=0
      while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        [ -n "$(cd "$PROJ" && pnpm --filter "$pkg" ls --depth -1 --parseable 2>/dev/null)" ] || continue
        pkg_has_script "$pkg" build && { run_step "web build succeeds ($pkg)" "$STEP_TO" pnpm --filter "$pkg" run build; node_scoped=1; }
        pkg_has_script "$pkg" test  && { run_step "tests pass ($pkg)" "$STEP_TO" pnpm --filter "$pkg" run test; node_scoped=1; }
        pkg_has_script "$pkg" lint  && { run_step "lint clean ($pkg)" "$STEP_TO" pnpm --filter "$pkg" run lint; node_scoped=1; }
      done <<EOF_PKGS
$NODE_PKGS
EOF_PKGS
      [ "$node_scoped" = 1 ] || NODE_PKGS=""   # nothing runnable in changed pkgs ⇒ root scripts
    fi
    if [ -z "$NODE_PKGS" ]; then
      has_npm_script build && run_step "web build succeeds" "$STEP_TO" $PM run build
      has_npm_script test  && run_step "tests pass" "$STEP_TO" $PM run test
      has_npm_script lint  && run_step "lint clean" "$STEP_TO" $PM run lint
    fi
  else
    skip_build "web build succeeds" "$PM run build"
    if [ "$UNTESTED" = 1 ]; then
      has_npm_script test && skip_suite "tests pass" "$PM run test"
      has_npm_script lint && skip_suite "lint clean" "$PM run lint"
    else
      has_npm_script test && run_step "tests pass" "$STEP_TO" $PM run test
      has_npm_script lint && run_step "lint clean" "$STEP_TO" $PM run lint
    fi
  fi
fi

if echo " $STACKS " | grep -q ' backend-go '; then
  ran_any=1
  if should_build '\.go$|go\.mod|go\.sum'; then run_step "go builds" "$STEP_TO" go build ./...
  else skip_build "go builds" "go build ./..."; fi
  if [ "$UNTESTED" = 1 ]; then skip_suite "go tests pass" "go test ./..."
  else run_step "go tests pass" "$STEP_TO" go test ./...; fi
fi

if echo " $STACKS " | grep -q ' backend-python '; then
  ran_any=1
  # The project's own files only — never its .venv (lib/py-compile-project.py says why).
  if [ "$UNTESTED" = 1 ]; then
    skip_suite "python compiles" "python3 lib/py-compile-project.py"
    command -v pytest >/dev/null 2>&1 && skip_suite "pytest passes" "pytest -q"
  else
    if [ "$(python3 "$BIN_DIR/lib/py-compile-project.py" "$PROJ" --count 2>/dev/null || echo 0)" -gt 0 ]; then
      run_step "python compiles" "$STEP_TO" python3 "$BIN_DIR/lib/py-compile-project.py" "$PROJ"
    else
      add_criterion "python compiles" "python3 lib/py-compile-project.py" 0 "" skipped "no project Python files"
    fi
    command -v pytest >/dev/null 2>&1 && run_step "pytest passes" "$STEP_TO" pytest -q
  fi
fi

# ------------------------------------------------------------------------- the shell suites
#
# Two things changed here, and both came out of one afternoon in the log: six review rounds, each
# FAILED by this step, for a change that touched none of the tests that were red.
#
# 1. Only the tests that can see the change run. A test that sources nothing the diff touched
#    cannot fail because of it, and a suite of eighty-odd scripts takes a quarter of an hour that
#    the round then pays for nothing. The selection is by reference: a test is picked when its text
#    names a changed script, a changed function of the shared library, or is itself changed. When
#    the library changed in a way no function name can be read off the diff, or a changed script is
#    named by no test at all, the whole suite runs — a guess that skips a real regression is worse
#    than fifteen minutes.
# 2. A test that is red at the BASE commit is not this change's failure. Every red test is run once
#    more in a throwaway worktree of the base; those red there too are listed and excluded, and the
#    step passes when nothing else is red. That is what "pre-existing" is allowed to mean here —
#    the base showing it — not the worker's word for it.
_shell_changed=""      # files changed since base (tracked + untracked), or "?" when unknown
if [ "$SEL_INCREMENTAL" = 1 ]; then
  _shell_changed="$SEL_CHANGED"   # a fix round: since the tree the previous round verified
elif [ -n "$BASE_SHA" ] && git -C "$PROJ" cat-file -e "$BASE_SHA" 2>/dev/null; then
  _shell_changed="$( { git -C "$PROJ" diff "$BASE_SHA" --name-only 2>/dev/null;
                       worker_untracked "$PROJ" "$IDIR"; } | sort -u)"
else
  _shell_changed="?"
fi
_BASE_WT=""
# Sets _BASE_WT to a detached worktree at BASE_SHA, made once and removed when the verifier exits.
# Called in THIS shell, never in a $(...) — a subshell's EXIT trap would remove the tree the moment
# the path was returned.
base_worktree() {
  [ -n "$_BASE_WT" ] && return 0
  [ -n "$BASE_SHA" ] && git -C "$PROJ" cat-file -e "$BASE_SHA" 2>/dev/null || return 1
  _BASE_WT="$(mktemp -d "${TMPDIR:-/tmp}/ns-verify-base-XXXXXX")/base"
  if git -C "$PROJ" worktree add --detach "$_BASE_WT" "$BASE_SHA" >/dev/null 2>&1; then
    trap 'git -C "$PROJ" worktree remove --force "$_BASE_WT" >/dev/null 2>&1; rm -rf "$(dirname "$_BASE_WT")" 2>/dev/null' EXIT
    return 0
  fi
  rm -rf "$(dirname "$_BASE_WT")" 2>/dev/null; _BASE_WT=""; return 1
}
# Names of functions the diff of a shared library touched, read off git's hunk headers. Empty when
# the diff has hunks whose nearest heading is not a function — then nothing can be said about who
# is affected, and the caller runs everything.
changed_functions() {   # $1 = repo-relative file
  local diff hunks fns tops vars users=""
  diff="$(git -C "$PROJ" diff -U0 "$SEL_FROM" ${SEL_TO:+"$SEL_TO"} -- "$1" 2>/dev/null)"
  hunks="$(printf '%s\n' "$diff" | grep '^@@' || true)"
  [ -n "$hunks" ] || { printf ''; return 0; }
  # A changed line at column zero is outside every function body — a top-level statement, an export,
  # a new definition — and git's hunk heading would still name whatever function came before it.
  tops="$(printf '%s\n' "$diff" | grep -E '^[-+][^-+ #}]' | grep -vE '^[-+][A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)[[:space:]]*\{?[[:space:]]*$' || true)"
  if [ -n "$tops" ]; then
    # Only a setting changed (`NAME="${NAME:-…}"`, 7 Dec: one directory name added to a list): what
    # it reaches is the functions that read it, and those are named as if they had changed. Any
    # other top-level line — a statement run when the library loads — still selects everything.
    printf '%s\n' "$tops" | grep -qvE '^[-+][A-Za-z_][A-Za-z0-9_]*=' && { printf ''; return 0; }
    vars="$(printf '%s\n' "$tops" | sed -E 's/^[-+]([A-Za-z_][A-Za-z0-9_]*)=.*/\1/' | sort -u)"
    local v
    while IFS= read -r v; do
      [ -n "$v" ] || continue
      users="$users
$v
$(awk -v v="$v" '/^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)/ { f = $1; sub(/\(.*/, "", f) }
                 f != "" && (index($0, "$" v) || index($0, "${" v)) { print f }' "$PROJ/$1" | sort -u)"
    done <<< "$vars"
    users="$(printf '%s\n' "$users" | grep . | sort -u)"
    [ -n "$users" ] || { printf ''; return 0; }
  fi
  fns="$(printf '%s\n' "$hunks" | sed -E 's/^@@[^@]*@@ *//' | grep -oE '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)' | tr -d ' ()' | sort -u)"
  # Every hunk must have named a function, or the selection is not safe — unless the hunks that
  # named none are the settings above, which are answered by their readers.
  if [ -z "$users" ] && [ "$(printf '%s\n' "$hunks" | grep -c .)" -ne "$(printf '%s\n' "$hunks" | sed -E 's/^@@[^@]*@@ *//' | grep -cE '^[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)')" ]; then
    printf ''; return 0
  fi
  printf '%s\n%s\n' "$fns" "$users" | grep . | sort -u
}
# The tests that contain a word, as whole paths. The list is one path per line and the checkout may
# have spaces in its path ("…/Night Shift/engine/tests"): splitting it on words made every grep look
# for files that do not exist, and every selection quietly fell back to the whole suite.
tests_naming() {   # $1 = word  $2 = newline-separated test paths
  printf '%s\n' "$2" | grep . | tr '\n' '\0' | xargs -0 grep -lF -- "$1" 2>/dev/null || true
}
select_shell_tests() {   # $1 = tests dir (repo-relative)  $2 = code root the tests cover ; prints test paths, one per line
  local tdir="$1" root="$2" all t f base fn hits sel="" why="" caller
  all="$(ls "$PROJ/$tdir"/test-*.sh 2>/dev/null)"
  [ -n "$all" ] || return 0
  if [ "${SUPERVISOR_TEST_SELECT:-1}" != 1 ] || [ "$_shell_changed" = "?" ]; then
    printf '%s' "all tests (selection off or no base)" > "$SHELL_SELECT_NOTE_FILE"; printf '%s\n' "$all"; return 0
  fi
  # Anything in the code root that is not a test: scripts the tests exercise.
  local code; code="$(printf '%s\n' "$_shell_changed" | grep -E "^${root}" | grep -vE "^${tdir}/" || true)"
  local changed_tests; changed_tests="$(printf '%s\n' "$_shell_changed" | grep -E "^${tdir}/test-.*\.sh$" || true)"
  if [ -z "$code" ] && [ -z "$changed_tests" ]; then
    printf '%s' "nothing under $root changed" > "$SHELL_SELECT_NOTE_FILE"; return 0
  fi
  while IFS= read -r t; do [ -n "$t" ] && sel="$sel
$PROJ/$t"; done <<EOF_CT
$changed_tests
EOF_CT
  # The suite's own plumbing changed: everything runs.
  if printf '%s\n' "$code" | grep -qE "^${tdir}/(run-all|lib-[^/]*)\.sh$|^${root}supervisor/config\.sh$"; then
    printf '%s' "all tests (test plumbing or config changed)" > "$SHELL_SELECT_NOTE_FILE"; printf '%s\n' "$all"; return 0
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in "${tdir}"/*) continue ;; esac
    base="$(basename "$f")"
    case "$base" in
      supervisor-lib.sh|*-lib.sh)
        fn="$(changed_functions "$f")"
        if [ -z "$fn" ]; then printf '%s' "all tests ($base changed outside named functions)" > "$SHELL_SELECT_NOTE_FILE"; printf '%s\n' "$all"; return 0; fi
        # Tests that name the function — and tests that name a script which calls it, because a
        # test rarely calls a library function by name; it runs the script that does.
        hits=""
        while IFS= read -r n; do
          [ -n "$n" ] || continue
          hits="$hits
$(tests_naming "$n" "$all")"
          while IFS= read -r caller; do
            [ -n "$caller" ] || continue
            [ "$(basename "$caller")" = "$base" ] && continue
            hits="$hits
$(tests_naming "$(basename "$caller")" "$all")"
          done <<EOF_CALLERS
$(grep -lF -- "$n" "$PROJ/${root}bin"/*.sh "$PROJ/${root}hooks"/*.sh 2>/dev/null)
EOF_CALLERS
        done <<EOF_FN
$fn
EOF_FN
        why="$why $base{$(printf '%s' "$fn" | tr '\n' ',')}" ;;
      *.sh|*.py|*.json|*.md)
        hits="$(tests_naming "$base" "$all")"
        # A script no test names directly is reached through the scripts that run it (lib/foo.sh,
        # run by verify.sh): the tests of those. Only a script nobody names at all is one whose
        # regressions the suite cannot catch selectively.
        case "$f" in
          *bin/*.sh|*hooks/*.sh)
            if [ -z "$hits" ]; then
              while IFS= read -r caller; do
                [ -n "$caller" ] || continue
                [ "$(basename "$caller")" = "$base" ] && continue
                hits="$hits
$(tests_naming "$(basename "$caller")" "$all")"
              done <<EOF_RUNBY
$(grep -rlF -- "$base" "$PROJ/${root}bin" "$PROJ/${root}hooks" 2>/dev/null | grep -E '\.sh$')
EOF_RUNBY
              hits="$(printf '%s\n' "$hits" | grep . || true)"
            fi
            [ -n "$hits" ] || { printf '%s' "all tests (no test names $base or a script that runs it)" > "$SHELL_SELECT_NOTE_FILE"; printf '%s\n' "$all"; return 0; } ;;
        esac
        why="$why $base" ;;
      *) hits="" ;;
    esac
    sel="$sel
$hits"
  done <<EOF_CODE
$code
EOF_CODE
  sel="$(printf '%s\n' "$sel" | grep . | sort -u)"
  if [ -z "$sel" ]; then printf '%s' "no test references the change (${why# })" > "$SHELL_SELECT_NOTE_FILE"; return 0; fi
  printf '%s' "$(printf '%s\n' "$sel" | grep -c .) of $(printf '%s\n' "$all" | grep -c .) selected by reference to:${why}" > "$SHELL_SELECT_NOTE_FILE"
  printf '%s\n' "$sel"
}
. "$BIN_DIR/verify-suite-lib.sh"

for _tdir in tests engine/tests; do
  ls "$PROJ/$_tdir"/test-*.sh >/dev/null 2>&1 || continue
  case "$_tdir" in engine/tests) _root="engine/" ;; *) _root="" ;; esac
  if ! budget_left; then
    add_criterion "shell suite ($_tdir)" "bash tests" 0 "" inconclusive "skipped — total verify budget exceeded"; continue
  fi
  SHELL_SELECT_NOTE_FILE="$EVIDENCE_DIR/.select-note"; : > "$SHELL_SELECT_NOTE_FILE"
  _sel="$(select_shell_tests "$_tdir" "$_root" | sed "s#^$PROJ/##")"
  SHELL_SELECT_NOTE="$(cat "$SHELL_SELECT_NOTE_FILE" 2>/dev/null)"
  if [ -z "$_sel" ]; then
    # Code under the suite's root changed and no test names it: nothing runs in the round, and the
    # whole folder is owed once before acceptance, so a test that reaches it indirectly still runs.
    case "${SHELL_SELECT_NOTE:-}" in "no test references the change"*) shell_full_check register "$_tdir" ;; esac
    add_criterion "shell suite ($_tdir)" "bash tests" 0 "" skipped "${SHELL_SELECT_NOTE:-no buildable change since base}"
    continue
  fi
  ran_any=1
  # The suite gets whatever is left of the WHOLE verifier's budget, not the per-step ceiling: for a
  # shell project the suite IS the verification, and a suite that cannot finish inside its ceiling
  # is a suite whose result nobody ever collects.
  SH_TO="$STEP_TO"; _sh_left=$(( TOTAL_TO - ( $(date +%s) - START_TS ) - 10 ))
  [ "$_sh_left" -gt "$SH_TO" ] && SH_TO="$_sh_left"
  # `test-export-suite.sh` publishes the tree and runs the whole suite again inside the copy; what
  # it proves is proved outside a review round, by tests/run-all.sh and the publishing check.
  _rcdir="$EVIDENCE_DIR/shell-rc-$(printf '%s' "$_tdir" | tr '/' '-')"
  _log="$EVIDENCE_DIR/$(slugify "shell suite ($_tdir)").log"
  _sh_t0="$(now_ms)"
  ( export SUPERVISOR_TEST_SKIP="${SUPERVISOR_TEST_SKIP:-} test-export-suite.sh"
    printf '%s\n' "$_sel" | perl -e 'alarm shift; exec @ARGV' "$SH_TO" bash -c '
      . "$0"; run_shell_suite "$1" "$2" "$3"' "$BIN_DIR/verify-suite-lib.sh" "$PROJ" "$_tdir" "$_rcdir" ) </dev/null >"$_log.driver" 2>&1; _ec=$?
  _failed=""; _absent=""
  for _rc in "$_rcdir"/*.rc; do
    [ -f "$_rc" ] || continue
    _tn="$(basename "$_rc" .rc)"
    case "$(cat "$_rc" 2>/dev/null)" in
      0) ;;
      absent) _absent="$_absent $_tn" ;;
      *) _failed="$_failed $_tn" ;;
    esac
  done
  _selected_n="$(printf '%s\n' "$_sel" | grep -c .)"
  _ran_n="$(ls "$_rcdir"/*.rc 2>/dev/null | wc -l | tr -d ' ')"
  { echo "selection: ${SHELL_SELECT_NOTE:-all}"; echo "ran: $_ran_n of $_selected_n selected"
    for _tn in $_failed; do echo "FAILED: $_tdir/$_tn"; echo "----- $_tn -----"; tail -n 60 "$_rcdir/$_tn.log" 2>/dev/null; done
    [ "$_ec" = 142 ] && echo "TIMED OUT after ${SH_TO}s — results above are those that finished"
  } > "$_log" 2>/dev/null
  redact "$_log"
  _note="${SHELL_SELECT_NOTE:-all tests}"
  # Passes taken from the cache are said as such: the reviewer reads which ones and where their log is.
  _cached_n="$(ls "$_rcdir"/*.cached 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${_cached_n:-0}" -gt 0 ]; then
    _note="$_note; $_cached_n from the cache (passed before on byte-identical inputs: $(ls "$_rcdir"/*.cached 2>/dev/null | xargs -n1 basename | sed 's/\.cached$//' | tr '\n' ' ' | sed 's/ $//'))"
    echo "cached (passed before on identical inputs): $_cached_n" >> "$_log"
  fi
  if [ "$_ec" = 142 ] && [ "$_ran_n" -lt "$_selected_n" ]; then
    add_criterion "shell suite ($_tdir)" "bash tests" 142 "$_log" inconclusive "timed out after ${SH_TO}s; $_note" "$(( $(now_ms) - _sh_t0 ))"
    continue
  fi
  # A selection owes the whole folder at the end; every test of it, green, settles that.
  case "${SHELL_SELECT_NOTE:-}" in
    *"selected by reference"*) shell_full_check register "$_tdir" ;;
    # The whole folder ran: green settles it; red stays owed until a whole run is green, so a later
    # fix round that changes something else cannot leave the failure behind unseen.
    "all tests"*) if [ -z "$_failed" ]; then shell_full_check retire "$_tdir"; else shell_full_check register "$_tdir"; fi ;;
  esac
  if [ -z "$_failed" ]; then
    add_criterion "shell suite passes ($_tdir)" "bash tests" 0 "$_log" pass "$_note" "$(( $(now_ms) - _sh_t0 ))"
    continue
  fi
  # Red. Which of these were red before this change?
  _pre=""; _new=""
  if [ "${SUPERVISOR_VERIFY_BASELINE:-1}" = 1 ] && budget_left && base_worktree; then
    _wt="$_BASE_WT"
    _suite_key="$(printf '%s' "$_tdir" | tr '/' '-')"
    _cache="$IDIR/verify-baseline/$BASE_SHA/$_suite_key"; mkdir -p "$_cache" 2>/dev/null || _cache="$EVIDENCE_DIR/baseline-$_suite_key"
    mkdir -p "$_cache"
    _todo=""
    for _tn in $_failed; do [ -f "$_cache/$_tn.rc" ] || _todo="$_todo
$_tdir/$_tn"; done
    if [ -n "$(printf '%s' "$_todo" | grep .)" ]; then
      _bl_to=$(( TOTAL_TO - ( $(date +%s) - START_TS ) - 10 )); [ "$_bl_to" -lt 60 ] && _bl_to=60
      ( export SUPERVISOR_TEST_SKIP="${SUPERVISOR_TEST_SKIP:-} test-export-suite.sh"
        printf '%s\n' "$_todo" | perl -e 'alarm shift; exec @ARGV' "$_bl_to" bash -c '
          . "$0"; run_shell_suite "$1" "$2" "$3"' "$BIN_DIR/verify-suite-lib.sh" "$_wt" "$_tdir" "$_cache" ) </dev/null >>"$_log.driver" 2>&1 || true
    fi
    for _tn in $_failed; do
      case "$(cat "$_cache/$_tn.rc" 2>/dev/null)" in
        ""|0|absent) _new="$_new $_tn" ;;   # green at base, not there at base, or never measured: this change's
        *) _pre="$_pre $_tn" ;;             # red at base too
      esac
    done
  else
    _new="$_failed"
  fi
  { echo; echo "baseline ($BASE_SHA): red at base too →${_pre:- none}; new →${_new:- none}"; } >> "$_log"
  if [ -n "$_new" ]; then
    add_criterion "shell suite passes ($_tdir)" "bash tests" 1 "$_log" fail "new failures:${_new}${_pre:+; red at base too (not counted):$_pre}; $_note" "$(( $(now_ms) - _sh_t0 ))"
  else
    add_criterion "shell suite: no new failures vs base ($_tdir)" "bash tests" 0 "$_log" pass "red at base too, excluded:${_pre}; $_note" "$(( $(now_ms) - _sh_t0 ))"
  fi
done

# The task's other repositories, when the work changed them. A task spread over several repositories
# is verified where it was done: the main folder can be a repository with nothing to build — a
# profile, a README — while the change and its tests live in an extra one, and "nothing to verify
# here" was then the verdict on work that had tests of its own. The same plain detection as the
# main folder's fallback below, run inside each changed repository and named after it.
#
# Two ways it stays out of the way. The worker's own checks win: when one it registered names this
# repository — registered while standing in it, or with its path in the command — that is how this
# repository is verified, and a plain `pytest` in the raw environment beside it (no venv, no
# services) would only add a failure that is the machine's, not the work's. And an operator who
# verifies everything through registered checks turns it off: SUPERVISOR_EXTRA_REPO_AUTOVERIFY=0.
extra_ran=0
check_line_about() {   # $1=one line of checks.jsonl  $2=repository → 0 when that check is about it
  local line="$1" d="$2" cmd
  printf '%s' "$line" | jq -e --arg d "$d" \
    '((.cwd // "") == $d) or ((.cwd // "") | startswith($d + "/"))' >/dev/null 2>&1 && return 0
  # The repository's path in the command, ending where a path ends — so …/courses does not claim a
  # command that only names …/courses-plugin.
  cmd="$(printf '%s' "$line" | jq -r '(.argv // []) | map(tostring) | join(" ")' 2>/dev/null) "
  case "$cmd" in
    *"$d/"*|*"$d "*|*"$d\""*|*"$d'"*|*"$d;"*|*"$d&"*|*"$d|"*|*"$d)"*) return 0 ;;
  esac
  return 1
}
extra_checked_by_worker() {   # $1=repository → 0 when a registered check is about it
  local d="$1" line
  [ -s "$IDIR/checks.jsonl" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    check_line_about "$line" "$d" && return 0
  done < "$IDIR/checks.jsonl"
  return 1
}
# The repositories this pass did verify go into `_x_covered`, one per line — so the evidence does not
# then name them as unchecked. A repository counts when a step really ran in it to a verdict, pass or
# fail. A step that ran out of budget, timed out, or found its tool missing said nothing about the
# repository, and it stays unchecked. A repository left to the worker's registered checks waits in
# `_x_by_checks` until those checks have run (below): it counts only when one of them about it
# reached a verdict — registering a check is not running it.
_x_by_checks=""
last_criterion_status() { printf '[%s]' "$CRIT_JSON" | jq -r '.[-1].status // ""' 2>/dev/null; }
if [ -n "$IDIR" ] && [ -s "$IDIR/extra-repos" ] && [ "${SUPERVISOR_EXTRA_REPO_AUTOVERIFY:-1}" = 1 ]; then
  while IFS=$'\037' read -r _xd _xbase _xdig _xdirty _xacc; do
    [ -n "$_xd" ] && [ -d "$_xd" ] || continue
    _xhead="$(git -C "$_xd" rev-parse HEAD 2>/dev/null || true)"
    [ "$_xhead" != "${_xacc:-$_xbase}" ] || [ -n "$(git -C "$_xd" status --porcelain 2>/dev/null | head -1)" ] || continue
    _xn="$(basename "$_xd")"
    if extra_checked_by_worker "$_xd"; then
      add_criterion "$_xn: own detection" "(skipped)" 0 "" skipped "left to the checks the worker registered for it — their results are their own criteria"
      extra_ran=1; _x_by_checks="$_x_by_checks$_xd"$'\n'; continue
    fi
    STEP_DIR="$_xd"; _x_step=1
    if [ -x "$_xd/verify.sh" ] && [ -f "$_xd/verify.sh" ] && [ "${SUPERVISOR_PROJECT_VERIFY:-1}" = 1 ]; then
      run_step "$_xn: verify.sh" "$STEP_TO" env ./verify.sh; extra_ran=1
    elif [ -f "$_xd/Makefile" ] && grep -qE '^verify:' "$_xd/Makefile"; then
      run_step "$_xn: make verify" "$STEP_TO" make verify; extra_ran=1
    elif [ -f "$_xd/Makefile" ] && grep -qE '^test:' "$_xd/Makefile"; then
      run_step "$_xn: make test" "$STEP_TO" make test; extra_ran=1
    elif command -v pytest >/dev/null 2>&1 && ls "$_xd"/test_*.py "$_xd"/tests/*.py "$_xd"/*/tests/*.py >/dev/null 2>&1; then
      run_step "$_xn: pytest passes" "$STEP_TO" pytest -q; extra_ran=1
    elif [ -f "$_xd/package.json" ] && jq -e '.scripts.test // empty' "$_xd/package.json" >/dev/null 2>&1 \
         && command -v npm >/dev/null 2>&1 && [ -d "$_xd/node_modules" ]; then
      run_step "$_xn: npm test" "$STEP_TO" npm test --silent; extra_ran=1
    else
      _x_step=0
    fi
    unset STEP_DIR
    if [ "$_x_step" = 1 ]; then
      case "$(last_criterion_status)" in pass|fail) _x_covered="$_x_covered$_xd"$'\n' ;; esac
    fi
  done < "$IDIR/extra-repos"
fi

# Checks the worker registered (`add-check`, run below) are verification. When there is at least one,
# "no automated verification available" is not true and must not be said: it turned a reviewer's
# PASS with six green checks into debt, while the same work with no checks at all was accepted.
registered_checks=0
[ -n "$IDIR" ] && [ -s "$IDIR/checks.jsonl" ] \
  && registered_checks="$(jq -s '[.[] | select((.criterion // "") != "" and ((.argv // []) | length) > 0)] | length' "$IDIR/checks.jsonl" 2>/dev/null || echo 0)"
case "$registered_checks" in ''|*[!0-9]*) registered_checks=0 ;; esac

if [ "$ran_any" = 0 ]; then
  PV_TO="$STEP_TO"; _left=$(( TOTAL_TO - ( $(date +%s) - START_TS ) - 10 ))
  [ "$_left" -gt "$PV_TO" ] && PV_TO="$_left"
  if [ -x "$PROJ/verify.sh" ] && [ -f "$PROJ/verify.sh" ] && [ "$PROJ" != "$BIN_DIR" ] \
     && [ "${SUPERVISOR_PROJECT_VERIFY:-1}" = 1 ]; then
    run_step "project verify.sh" "$PV_TO" env ./verify.sh
  elif [ -f "$PROJ/Makefile" ] && grep -qE '^verify:' "$PROJ/Makefile"; then
    run_step "make verify" "$PV_TO" make verify
  elif [ -f "$PROJ/Makefile" ] && grep -qE '^test:' "$PROJ/Makefile"; then
    run_step "make test" "$STEP_TO" make test
  elif command -v pytest >/dev/null 2>&1 && ls "$PROJ"/test_*.py "$PROJ"/tests/*.py >/dev/null 2>&1; then
    run_step "pytest passes" "$STEP_TO" pytest -q
  elif [ "$extra_ran" = 0 ] && [ "$registered_checks" = 0 ]; then
    add_criterion "automated verification" "(none available)" 0 "" inconclusive "no automated verification available for this stack"
  fi
fi

fi   # end: VPROFILE != none — all stack build/test steps skipped for docs/non-code tasks

# Set inside the stack block above, which the final pass skips.
: "${_x_by_checks:=}" "${_x_covered:=}"
CHECKS_FILE="$IDIR/checks.jsonl"
if [ -f "$CHECKS_FILE" ]; then
  # Read the whole file FIRST, then run. Closing each step's stdin is the real fix, but a loop
  # whose input survives only as long as every command it invokes happens to be well-behaved is
  # one badly-chosen tool away from silently dropping work again.
  _lines=()
  # `|| [ -n "$_l" ]` because a file whose last line has no newline would otherwise lose it — and
  # the last line is the check registered most recently, which is invariably the one being asked
  # about. add-check writes a newline today; a reader that depends on that is a reader waiting to
  # drop the newest check the day something else appends to this file.
  while IFS= read -r _l || [ -n "$_l" ]; do _lines+=("$_l"); done < "$CHECKS_FILE"
  _n=0
  for _line in ${_lines[@]+"${_lines[@]}"}; do
    [ -n "$_line" ] || continue
    # The cap add-check enforces, on the worker's own checks: the engine's (the full XCTest suite it
    # owes after a selected round) is not one of the ten and must never be the one cut off.
    if ! printf '%s' "$_line" | jq -e '.engine == true' >/dev/null 2>&1; then
      _n=$((_n + 1)); [ "$_n" -le 10 ] || continue
    fi
    _crit="$(printf '%s' "$_line" | jq -r '.criterion // empty' 2>/dev/null)"
    [ -n "$_crit" ] || continue
    # A --final check runs in the final pass only, and only it runs there — with the checks a fix
    # round carried (lib/check-reuse.sh: owed), which run on the tree about to be accepted.
    _fin="$(printf '%s' "$_line" | jq -r 'if .final == true then 1 else 0 end' 2>/dev/null)"
    _always="$(printf '%s' "$_line" | jq -r '.always // false' 2>/dev/null)"
    _owed=0
    if [ "$FINAL_MODE" = 1 ] && [ "${_fin:-0}" = 0 ]; then
      [ -d "$IDIR" ] && check_owed_has "$IDIR" "$(check_reuse_id "$_line")" || continue
      _owed=1
    else
      [ "${_fin:-0}" = "$FINAL_MODE" ] || continue
    fi
    _argv=()
    while IFS= read -r -d '' _a; do _argv+=("$_a"); done < <(
      printf '%s' "$_line" | jq -j '.argv[]? | . + "\u0000"' 2>/dev/null)
    [ "${#_argv[@]}" -gt 0 ] || continue
    # Its own limit when the worker set one (add-check --timeout), up to the ceiling; else the step's.
    # A suite of an hour was split in three by hand to fit the step limit (3 Nov) — a run's whole
    # budget (TOTAL_TO) still bounds them all.
    _to="$(printf '%s' "$_line" | jq -r '.timeout // empty' 2>/dev/null)"
    _to_max="${SUPERVISOR_ADD_CHECK_TIMEOUT_MAX:-7200}"; case "$_to_max" in ''|*[!0-9]*) _to_max=7200 ;; esac
    case "$_to" in ''|*[!0-9]*) _to="$STEP_TO" ;; esac
    [ "$_to" -gt "$_to_max" ] && _to="$_to_max"
    # Where it runs: the folder it was registered in, when that is the project or one of the run's
    # repositories (a check registered from a nested repository runs there, and its relative paths
    # mean what they meant when it was written); anything else runs in the project, as it always did.
    _rundir="$(check_run_dir "$_line" "$PROJ" "$IDIR")"
    # What it reads, and the digests of those trees before it runs. A pass from an earlier round of
    # this run, on the same inputs, stands (lib/check-reuse.sh); a final check's own pass never does,
    # nor a check registered --always, nor one in a folder with no base.
    _rid=""; _rdig=""; _rinputs=()
    if [ -d "$IDIR" ]; then
      while IFS= read -r _ri; do [ -n "$_ri" ] && _rinputs+=("$_ri"); done < <(check_reuse_inputs "$_line" "$PROJ" "$IDIR" "$_rundir")
      [ "${#_rinputs[@]}" -gt 0 ] && { _rdig="$(check_reuse_digests "${_rinputs[@]}" 2>/dev/null)" || _rdig=""; }
      if check_reuse_on && [ -n "$BASE_SHA" ] && [ -n "$_rdig" ] && [ "$_always" != true ]; then
        _rid="$(check_reuse_id "$_line")"
      fi
      _cmdline="$(printf '%s' "$_line" | jq -r '(.argv // []) | map(tostring) | join(" ")')"
      if [ -n "$_rid" ] && [ "$_fin" = 0 ] && _rrec="$(check_reuse_find "$IDIR" "$_rid" "$BASE_SHA" "$_rdig")"; then
        _rround="$(printf '%s' "$_rrec" | jq -r '.round // empty')"
        _rwhen="$(printf '%s' "$_rrec" | jq -r '.at | strftime("%Y-%m-%d %H:%M UTC")' 2>/dev/null)"
        _rnames="$(printf '%s' "$_rdig" | jq -r 'keys | map(split("/") | last) | join(", ")')"
        add_criterion "$_crit" "$_cmdline" 0 \
          "$(printf '%s' "$_rrec" | jq -r '.log')" pass \
          "not re-run: passed${_rround:+ in round $_rround}${_rwhen:+ at $_rwhen}, and nothing it reads has changed since ($_rnames: same tree)" \
          0 "$(printf '%s' "$_rrec" | jq -c '{reused:{round:(.round // null), at:.at, duration_ms:(.duration_ms // null), inputs:.inputs, log:.log}}')"
        # It passed on the very tree it would run on: nothing is owed for it.
        check_owed_clear "$IDIR" "$_rid"
        # Counts for the repositories it is about, as a pass that ran would.
        if [ -n "$_x_by_checks" ]; then
          while IFS= read -r _xd; do
            [ -n "$_xd" ] || continue
            check_line_about "$_line" "$_xd" && _x_covered="$_x_covered$_xd"$'\n'
          done <<EOF_BYCHECKS_R
$_x_by_checks
EOF_BYCHECKS_R
        fi
        continue
      fi
      # A fix round (a round after the first reading): a pass of this run is carried even though the
      # fixes moved the trees, and the check is owed before acceptance. A new check has no pass, a
      # failed one lost its pass, an --always one has no id: those run.
      if [ "$FINAL_MODE" = 0 ] && [ -n "$_rid" ] && [ "${VROUND:-1}" -ge 2 ] 2>/dev/null \
         && [ "${SUPERVISOR_FIX_ROUND_CARRY:-1}" = 1 ] && _rrec="$(check_reuse_find_carried "$IDIR" "$_rid" "$BASE_SHA")"; then
        _rround="$(printf '%s' "$_rrec" | jq -r '.round // empty')"
        add_criterion "$_crit" "$_cmdline" 0 "$(printf '%s' "$_rrec" | jq -r '.log')" pass \
          "carried: passed${_rround:+ in round $_rround}; not re-run in this fix round although the code changed — it runs on the final tree before the work is accepted" \
          0 "$(printf '%s' "$_rrec" | jq -c '{carried:{round:(.round // null), at:.at, log:.log}}')"
        check_owed_mark "$IDIR" "$_rid" "$_line"
        continue
      fi
      # A final check that failed on this very state: its failure stands, with its log.
      if [ "$FINAL_MODE" = 1 ] && [ "$_fin" = 1 ] && [ -n "$_rid" ] && _frec="$(check_fail_find "$IDIR" "$_rid" "$BASE_SHA" "$_rdig")"; then
        add_criterion "$_crit" "$_cmdline" "$(printf '%s' "$_frec" | jq -r '.exit_code // 1')" "$(printf '%s' "$_frec" | jq -r '.log')" fail \
          "not re-run: failed at $(printf '%s' "$_frec" | jq -r '.at | strftime("%Y-%m-%d %H:%M UTC")' 2>/dev/null) on this same state (the trees it reads have not changed); it runs again once they change, or every time if registered with --always (it depends on something outside the repositories)" \
          0 "$(printf '%s' "$_frec" | jq -c '{failed_before:{at:.at, log:.log}}')"
        continue
      fi
    fi
    # A result is about the trees it ran on. When they moved while it ran, it proves nothing about
    # either: it runs once more on the trees as they are, and if they move again it is inconclusive.
    _rmoved=0
    for _rtry in 1 2; do
      LAST_STEP_LOG=""
      STEP_DIR="$_rundir"; run_step "$_crit" "$_to" "${_argv[@]}"; unset STEP_DIR
      # A registered XCTest run (the full suite the engine owes, or the worker's own) reads the same
      # "no test action" as a round does: nothing was tested, nothing failed.
      if [ "${_argv[0]}" = xcodebuild ]; then
        xctest_no_test_action "$(printf '%s\n' "${_argv[@]}" | grep -A1 -x -- -scheme | tail -n 1)"
      fi
      # The final pass runs once, whatever moves (the gate checks the tree after it, and an edit made
      # by a final check is refused there); its result is kept below only when nothing moved.
      if [ "$FINAL_MODE" = 1 ]; then
        [ -n "$_rdig" ] && [ "$(check_reuse_digests "${_rinputs[@]}" 2>/dev/null)" != "$_rdig" ] && _rmoved=1
        break
      fi
      [ -n "$_rdig" ] || break
      _rafter="$(check_reuse_digests "${_rinputs[@]}" 2>/dev/null)" || _rafter=""
      [ "$_rafter" = "$_rdig" ] && break
      if [ "$_rtry" = 1 ] && [ -n "$_rafter" ]; then
        drop_last_criterion; _rdig="$_rafter"; continue
      fi
      _rmoved=1
      CRIT_JSON="$(printf '[%s]' "$CRIT_JSON" | jq -c '.[:-1][], (.[-1] | .status = "inconclusive"
          | .note = "the repositories it reads changed while it ran, twice: its result proves nothing about either tree")' \
          | paste -sd, -)"
      break
    done
    # It ran: a pass on these trees settles what it owed. A failure keeps it owed — whatever way the
    # gate then goes, the work is not accepted until it passes on the final tree.
    if [ "$(last_criterion_status)" = pass ] && [ "$_rmoved" = 0 ]; then
      check_owed_clear "$IDIR" "$(check_reuse_id "$_line")"
    fi
    # A final check's failure on trees that stood still is kept, so the same state is not run again.
    if [ "$FINAL_MODE" = 1 ] && [ -n "$_rid" ] && [ "$_fin" = 1 ]; then
      if [ "$_rmoved" = 0 ] && [ "$(last_criterion_status)" = fail ] && [ -n "$LAST_STEP_LOG" ] && [ -f "$LAST_STEP_LOG" ]; then
        check_fail_store "$IDIR" "$_rid" "$(jq -nc --arg b "$BASE_SHA" --argjson d "$_rdig" --argjson at "$(date +%s)" \
            --argjson ec "$(printf '[%s]' "$CRIT_JSON" | jq '.[-1].exit_code // 1')" --arg run "$(check_reuse_run_id "$IDIR")" \
            '{base_sha:$b, run_id:$run, inputs:$d, at:$at, exit_code:$ec}')" "$LAST_STEP_LOG" || true
      else
        check_fail_forget "$IDIR" "$_rid"
      fi
    fi
    # Kept for the next round only when it passed on trees that stood still.
    if [ -n "$_rid" ]; then
      if [ "$_rmoved" = 0 ] && [ "$(last_criterion_status)" = pass ] && [ -n "$LAST_STEP_LOG" ] && [ -f "$LAST_STEP_LOG" ]; then
        check_reuse_store "$IDIR" "$_rid" "$(jq -nc --arg b "$BASE_SHA" --argjson d "$_rdig" \
            --arg r "${VROUND:-}" --argjson at "$(date +%s)" \
            --argjson ms "$(printf '[%s]' "$CRIT_JSON" | jq '.[-1].duration_ms // null')" \
            --arg c "$_crit" --arg run "$(check_reuse_run_id "$IDIR")" \
            '{criterion:$c, base_sha:$b, run_id:$run, inputs:$d, at:$at, duration_ms:$ms} + (if $r == "" then {} else {round:($r|tonumber? // $r)} end)')" \
          "$LAST_STEP_LOG" || true
      else
        check_reuse_forget "$IDIR" "$_rid"
      fi
    fi
    # A repository left to the worker's checks is verified once one about it reached a verdict.
    if [ -n "$_x_by_checks" ]; then
      case "$(last_criterion_status)" in
        pass|fail)
          while IFS= read -r _xd; do
            [ -n "$_xd" ] || continue
            check_line_about "$_line" "$_xd" && _x_covered="$_x_covered$_xd"$'\n'
          done <<EOF_BYCHECKS
$_x_by_checks
EOF_BYCHECKS
          ;;
      esac
    fi
  done
fi

# The product's other repositories this run changed and this pass did not verify — those the
# block above ran something in are not among them. Named here, as data, so the app can say under the
# answer that they went unchecked and offer to check them (`night-shift verify-elsewhere`), and so can
# the reviewer reading this file.
#
# Each with the digest of its tree as it is now. The changes are counted from the start of the run,
# so the same repository is named again after every later answer; a check made from the chat since,
# of this very tree, still stands, and the digest is what lets the app tell that it does.
ELSEWHERE_LIST="$( { [ -d "$IDIR" ] && extra_repos_changed "$IDIR"; } 2>/dev/null | while IFS= read -r _xd; do
  [ -n "$_xd" ] || continue
  printf '%s' "$_x_covered" | grep -qxF -- "$_xd" && continue
  printf '%s\n' "$_xd"
done)"
ELSEWHERE_JSON="$(printf '%s' "$ELSEWHERE_LIST" | grep . | jq -R . | jq -s -c . 2>/dev/null)"
[ -n "$ELSEWHERE_JSON" ] || ELSEWHERE_JSON='[]'
ELSEWHERE_DIGESTS='{}'
while IFS= read -r _xd; do
  [ -n "$_xd" ] || continue
  _xdg="$(work_tree_digest "$_xd" 2>/dev/null)"
  [ -n "$_xdg" ] || continue
  ELSEWHERE_DIGESTS="$(printf '%s' "$ELSEWHERE_DIGESTS" | jq -c --arg k "$_xd" --arg v "$_xdg" '. + {($k): $v}' 2>/dev/null || printf '%s' "$ELSEWHERE_DIGESTS")"
done <<EOF_ELSEWHERE
$ELSEWHERE_LIST
EOF_ELSEWHERE
UNTOUCHED_JSON=false; [ "$UNTESTED" = 1 ] && UNTOUCHED_JSON=true

# What this round verified, for the next fix round to choose from (see SEL_INCREMENTAL above).
if [ "$FINAL_MODE" = 0 ] && [ -n "$VERIFY_TREE" ] && [ -d "$IDIR" ]; then
  jq -nc --arg t "$VERIFY_TREE" --arg b "$BASE_SHA" --arg p "$PROJ" --arg run "$(check_reuse_run_id "$IDIR")" \
    --arg r "${VROUND:-}" '{tree:$t, base_sha:$b, project:$p, run_id:$run, round:$r}' > "$IDIR/verify-snapshot.json.tmp" 2>/dev/null \
    && mv -f "$IDIR/verify-snapshot.json.tmp" "$IDIR/verify-snapshot.json"
fi

EVIDENCE_JSON="$EVIDENCE_DIR/evidence.json"
HEAD_SHA="$(resolve_base_sha "$PROJ")"
TREE_DIGEST="$(work_tree_digest "$PROJ" 2>/dev/null || echo "")"
VERIFY_MS=$(( $(now_ms) - VERIFY_T0 )); [ "$VERIFY_MS" -ge 0 ] 2>/dev/null || VERIFY_MS=0
jq -n --argjson crit "[${CRIT_JSON}]" --argjson vms "$VERIFY_MS" --arg proj "$PROJ" --arg sid "$SID" --arg base "$BASE_SHA" --arg stacks "$STACKS" --arg vprofile "$VPROFILE" --arg head "$HEAD_SHA" --arg tree "$TREE_DIGEST" \
      --argjson elsewhere "$ELSEWHERE_JSON" --argjson elsewhere_digests "$ELSEWHERE_DIGESTS" --argjson untouched "$UNTOUCHED_JSON" '
  {project_dir:$proj, session_id:$sid, base_sha:$base, head_sha:$head, work_tree_digest:$tree, stacks:($stacks|split(" ")|map(select(.!=""))),
   verification_profile:$vprofile,
   primary_untouched:$untouched, unverified_elsewhere:$elsewhere, unverified_elsewhere_digests:$elsewhere_digests,
   criteria:$crit, duration_ms:$vms,
   overall_status: (
     # "pass" ONLY when at least one criterion actually passed and nothing failed/was inconclusive.
     # An empty or all-"skipped" set is NOT a pass — it means nothing was verified → inconclusive,
     # so the gate records review debt instead of silently accepting unverified work.
     if   ($crit|map(select(.status=="fail"))|length)         > 0 then "fail"
     elif ($crit|map(select(.status=="inconclusive"))|length) > 0 then "inconclusive"
     elif ($crit|map(select(.status=="pass"))|length)         > 0 then "pass"
     else "inconclusive" end)
  }' > "$EVIDENCE_JSON" 2>/dev/null || { echo "$EVIDENCE_DIR/evidence.json"; exit 1; }

echo "$EVIDENCE_JSON"
