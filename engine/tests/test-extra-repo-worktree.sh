#!/bin/bash
# The run's work in one of its repositories, where that work actually is (refresh_extra_repos):
#   • in a worktree of a connected repository (`git worktree add ../app-offline`), a folder the list
#     taken at the start never named — reviewed, not "no diff" (Open edX, 20 Dec, br-e48f7814160b3f53);
#   • on a branch opened from upstream while an old branch was checked out at the start — measured
#     from where the new branch was opened, so the review reads the piece's files and not the old
#     branch's too (58 files instead of 29, br-b7054353b6637ff3);
#   • after a verdict, a new commit in that worktree is new work, not "same tree";
#   • a worktree nobody touched during the run stays out.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
GATE="$ROOT/hooks/review-gate.sh"
export SUPERVISOR_CODEX_USAGE_CMD="/usr/bin/true"
export CODEX_SESSIONS_DIR="$(mktemp -d)"
unset SUPERVISOR_REVIEW_TEAM REVIEWER
export SUPERVISOR_DESIGN_BY_CODEX=0

pass=0; fail=0
check(){ if eval "$2"; then echo "  ✅ $1"; pass=$((pass+1)); else echo "  ❌ $1 [$2]"; fail=$((fail+1)); fi; }

FAKE="$(mktemp -d)"; PROMPT="$FAKE/prompt.txt"; CALLED="$FAKE/called"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${@: -1}" = - ]; then _p="$(cat)"; set -- "${@:1:$(($# - 1))}" "$_p"; fi
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
if echo "$*" | grep -q "HANDOFF | BLOCKED"; then
  : > "$CODEX_CALLED"; printf '%s' "$*" > "$CODEX_PROMPT"
  echo "STATE: COMPLETE"; echo "VERDICT: PASS"
else
  echo "VERDICT: PASS"
fi
EOF
chmod +x "$FAKE/codex"
export CODEX_CALLED="$CALLED" CODEX_PROMPT="$PROMPT"
TR="$(mktemp)"; printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"готово"}]}}' > "$TR"
DIRS=()
cleanup(){ rm -rf "$SUPERVISOR_STATE_DIR" "$CODEX_SESSIONS_DIR" "$FAKE" "$TR" ${DIRS[@]+"${DIRS[@]}"}; }
trap cleanup EXIT

ago(){ python3 -c 'import os,sys,time; t=time.time()-int(sys.argv[1]); [os.utime(p,(t,t)) for p in sys.argv[2:] if os.path.exists(p)]' "$@"; }
commit(){ ( cd "$1" && echo "$2" > "$2" && git add "$2" && git commit -qm "$2" ); }

# The primary (an iOS app, untouched) and a connected repository (Android) whose upstream has a
# develop line; at the start an OLD feature branch with three files of its own is checked out there,
# and a worktree someone made earlier for other work lies beside it.
mkcase(){
  local t; t="$(mktemp -d)"; DIRS+=("$t")
  PROJ="$t/ios"; ANDROID="$t/android"; UPB="$t/upstream.git"; OLDWT="$t/android-other"; WT="$t/android-offline"
  mkdir -p "$PROJ" "$ANDROID"
  ( cd "$PROJ" && git init -q && git config user.email t@t && git config user.name t && echo ios > app.swift && git add -A && git commit -qm ios )
  ( cd "$ANDROID" && git init -q -b main && git config user.email t@t && git config user.name t \
      && echo a > base.kt && git add -A && git commit -qm base \
      && git checkout -qb develop && echo d > develop.kt && git add -A && git commit -qm develop \
      && git clone -q --bare . "$UPB" && git remote add upstream "$UPB" && git fetch -q upstream \
      && git checkout -qb old-feature develop )
  commit "$ANDROID" old1.kt; commit "$ANDROID" old2.kt; commit "$ANDROID" old3.kt
  ORIGIN="$t/origin.git"; git init -q --bare "$ORIGIN"; git -C "$ANDROID" remote add origin "$ORIGIN"
  # START_ON=develop: the run finds the local develop checked out, upstream's at the same point.
  [ "${START_ON:-}" = develop ] && git -C "$ANDROID" checkout -q develop
  git -C "$ANDROID" worktree add -q -b other "$OLDWT" upstream/develop 2>/dev/null
  commit "$OLDWT" other-work.kt
  gd="$(git -C "$OLDWT" rev-parse --absolute-git-dir)"; ago 600 "$gd/logs/HEAD" "$gd/HEAD" "$gd/index"
  EXTRA_FILE="$t/extra.txt"; printf '%s\n' "$ANDROID" > "$EXTRA_FILE"
  RID="wt-run-$RANDOM$RANDOM"
  IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
  printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
  printf '%s\n' "$RID" > "$IDIR/run-id"
  printf '%s\n' "$(git -C "$PROJ" rev-parse HEAD)" > "$IDIR/base-sha"
  : > "$IDIR/started-at"; ago 60 "$IDIR/started-at"
  SUPERVISOR_EXTRA_DIRS_FILE="$EXTRA_FILE" record_extra_repos "$IDIR"
  DEVELOP="$(git -C "$ANDROID" rev-parse upstream/develop)"
}
declare_done(){ jq -nc --arg r "$RID" --arg n "$RANDOM" '{result:"succeeded_changes", summary:("x" + $n), run_id:$r, ts:"2026-12-22 12:00"}' > "$IDIR/$(printf 'outcome').json"; }
rungate(){
  rm -f "$CALLED" "$PROMPT"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$PROJ" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
in_prompt(){ grep -qF -- "$1" "$PROMPT" 2>/dev/null; }
listed(){ cut -d$'\037' -f1 "$IDIR/extra-repos" | grep -qxF "$(canon_path "$1")"; }
base_of(){ awk -F$'\037' -v d="$(canon_path "$1")" '$1 == d {print $2}' "$IDIR/extra-repos"; }

echo "===== the work committed in a worktree of the connected repository ====="
mkcase
git -C "$ANDROID" worktree add -q -b feat/offline "$WT" upstream/develop 2>/dev/null
commit "$WT" offline-1.kt; commit "$WT" offline-2.kt
declare_done
out="$(rungate s-wt-1)"
check "reviewed, not «no diff»"                          '[ -f "$CALLED" ] && ! printf "%s" "$out" | grep -q "діффу немає"'
check "the worktree is one of the run repositories"  'listed "$WT"'
check "measured from where its branch was opened"        '[ "$(base_of "$WT")" = "$DEVELOP" ]'
check "the reviewer is shown its files"                  'in_prompt offline-1.kt && in_prompt offline-2.kt && in_prompt "$(canon_path "$WT")"'
check "…and not the old branch files"                       '! in_prompt old1.kt'
check "a worktree untouched during the run stays out"    '! listed "$OLDWT" && ! in_prompt other-work.kt'

echo "===== after the verdict, a new commit there is new work, not «same tree» ====="
check "the first review passed"                          '[ "$(cat "$IDIR/done" 2>/dev/null)" = passed ]'
commit "$WT" offline-3.kt; declare_done
rungate s-wt-2 >/dev/null
check "reviewed again"                                   '[ -f "$CALLED" ] && in_prompt offline-3.kt'

echo "===== a branch opened from upstream in the connected repository itself ====="
mkcase
git -C "$ANDROID" checkout -qb feat/x upstream/develop
commit "$ANDROID" x-1.kt
declare_done
rungate s-br-1 >/dev/null
check "reviewed"                                          '[ -f "$CALLED" ]'
check "measured from upstream/develop, not the old branch" '[ "$(base_of "$ANDROID")" = "$DEVELOP" ]'
check "the reviewer is shown the piece file"           'in_prompt x-1.kt'
check "…and none of the three old branch files"              '! in_prompt old1.kt && ! in_prompt old2.kt && ! in_prompt old3.kt'

echo "===== the old branch built on as before: its base stands ====="
mkcase
OLDTIP="$(git -C "$ANDROID" rev-parse HEAD)"
commit "$ANDROID" more.kt
declare_done
rungate s-old-1 >/dev/null
check "reviewed"                                          '[ -f "$CALLED" ] && in_prompt more.kt'
check "the base is still where the run started"           '[ "$(base_of "$ANDROID")" = "$OLDTIP" ]'

echo "===== the old develop under a newer upstream/develop: a new branch from upstream ====="
START_ON=develop mkcase
OLDDEV="$(git -C "$ANDROID" rev-parse develop)"
# Upstream moves on while the run works: somebody else's commit there.
CL="$(mktemp -d)"; DIRS+=("$CL"); git clone -q "$UPB" "$CL/up" && ( cd "$CL/up" && git config user.email o@o && git config user.name o && git checkout -q develop && echo u > upstream-news.kt && git add -A && git commit -qm news && git push -q origin develop )
git -C "$ANDROID" fetch -q upstream
NEWDEV="$(git -C "$ANDROID" rev-parse upstream/develop)"
git -C "$ANDROID" checkout -qb feat/y upstream/develop
commit "$ANDROID" y-1.kt
declare_done
rungate s-dev-1 >/dev/null
check "the start commit is an ancestor of the new branch"  'git -C "$ANDROID" merge-base --is-ancestor "$OLDDEV" HEAD'
check "measured from the newer upstream/develop it was opened from" '[ "$(base_of "$ANDROID")" = "$NEWDEV" ]'
check "the reviewer sees the piece file"                  '[ -f "$CALLED" ] && in_prompt y-1.kt'
check "…and not upstream news nobody in this run wrote"   '! in_prompt upstream-news.kt'

echo "===== the first commit pushed, the second not: both are the piece ====="
mkcase
git -C "$ANDROID" checkout -qb feat/z upstream/develop
commit "$ANDROID" z-1.kt
git -C "$ANDROID" push -q origin feat/z 2>/dev/null; git -C "$ANDROID" fetch -q origin
commit "$ANDROID" z-2.kt
declare_done
rungate s-push-1 >/dev/null
check "measured from where feat/z was opened, not its pushed first commit" '[ "$(base_of "$ANDROID")" = "$DEVELOP" ]'
check "both commits in front of the reviewer"             'in_prompt z-1.kt && in_prompt z-2.kt'

echo "===== a pause moves the start time; a worktree commit before it is still the run's ====="
mkcase
git -C "$ANDROID" worktree add -q -b feat/p "$WT" upstream/develop 2>/dev/null
commit "$WT" before-pause.kt
: > "$IDIR/started-at"; ago -120 "$IDIR/started-at"   # the engine moves it forward by the length of a pause (two minutes here)
declare_done
rungate s-pause-1 >/dev/null
check "the worktree is still the run work"                'listed "$WT" && in_prompt before-pause.kt'

echo "===== the branch the run found, built on while upstream moved: its base stands ====="
START_ON=develop mkcase
STARTDEV="$(git -C "$ANDROID" rev-parse HEAD)"
CL="$(mktemp -d)"; DIRS+=("$CL"); git clone -q "$UPB" "$CL/up" && ( cd "$CL/up" && git config user.email o@o && git config user.name o && git checkout -q develop && echo u > upstream-later.kt && git add -A && git commit -qm later && git push -q origin develop )
git -C "$ANDROID" fetch -q upstream
commit "$ANDROID" on-develop.kt
declare_done
rungate s-cont-1 >/dev/null
check "reviewed, measured from where the run started"    '[ -f "$CALLED" ] && in_prompt on-develop.kt && [ "$(base_of "$ANDROID")" = "$STARTDEV" ]'

echo
echo "extra repo worktree: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
