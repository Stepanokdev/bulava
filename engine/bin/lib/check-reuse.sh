#!/bin/bash
# A registered check that passed is not run again while nothing it reads has changed.
#
# A server task (1 Dec 2026) spent 25–31 minutes on "build and checks" before each of four review
# rounds while a round changed a few lines in one of its three repositories: checks about the other
# two, untouched since they passed, ran in full every time. The verifier now keeps each pass of a
# registered check with what it was run on, and the next round takes that pass instead of running
# the check again when all of it is still true:
#
#   • the same check: criterion, command, its own timeout;
#   • the same run (a new attempt, a /continue, starts with none) and the same base commit;
#   • every repository the check reads is byte for byte what it was (work_tree_digest: HEAD, the
#     diff against it, untracked files) — read before the run and after it, and kept only when the
#     two agree, so a tree that moved under a running check proves nothing;
#   • the pass is younger than SUPERVISOR_CHECK_REUSE_MAX_AGE (six hours by default): a stack, an
#     image or a service the check talks to can drift without a byte of the tree changing;
#   • its log is still there to read.
#
# Which repositories a check reads: the one it runs in (relative paths are read from there), and those
# its command names by path (the run's project and the extra repositories it was given). A command
# that names none of them, in the project's own folder — `make test` — reads all of them. A folder with no git has no digest worth the name, so a check about one always
# runs. A check whose result depends on something outside the trees (a live service, ignored config,
# a database) is registered with `add-check --always` and runs every round. A failure, a timeout and
# the final pass (`VERIFY_FINAL=1`) always run for real, and a failure forgets the pass before it.
# SUPERVISOR_CHECK_REUSE=0 turns it off.
#
#   check_reuse_id     <check line>                    → stable id of the check
#   check_run_dir      <check line> <project> <idir>   → the folder it runs in
#   check_reuse_inputs <check line> <project> <idir> <run dir> → the repositories it reads, one per line
#   check_reuse_digests <repos…>                       → {"repo":"digest",…}, or nothing when one has none
#   check_reuse_find   <idir> <id> <base> <digests>    → the record of a pass still valid, or nothing
#   check_reuse_store  <idir> <id> <record json> <log>
#   check_reuse_forget <idir> <id>

check_reuse_on() { [ "${SUPERVISOR_CHECK_REUSE:-1}" = 1 ]; }
check_reuse_dir() { printf '%s/check-passes' "$1"; }

check_reuse_id() {   # $1 = one line of checks.jsonl
  printf '%s' "$1" | jq -cS '{criterion:(.criterion // ""), argv:(.argv // []), timeout:(.timeout // null)}' 2>/dev/null \
    | shasum -a 256 | cut -c1-24
}

check_reuse_repos() {   # $1 = project  $2 = idir → the run's repositories, one per line
  local d
  printf '%s\n' "$1"
  if [ -s "$2/extra-repos" ]; then
    while IFS=$'\037' read -r d _; do [ -n "$d" ] && printf '%s\n' "$d"; done < "$2/extra-repos"
  fi
}

# The folder it was registered in when that is the project or inside one of the run's repositories;
# otherwise the project. A check registered in a nested repository ran from the project's root before,
# so a relative `make verify` there ran somebody else's Makefile.
check_run_dir() {   # $1 = check line  $2 = project  $3 = idir
  local cwd r
  cwd="$(printf '%s' "$1" | jq -r '.cwd // empty' 2>/dev/null)"; cwd="${cwd%/}"
  if [ -n "$cwd" ] && [ -d "$cwd" ]; then
    while IFS= read -r r; do
      r="${r%/}"; [ -n "$r" ] || continue
      case "$cwd" in "$r"|"$r"/*) printf '%s\n' "$cwd"; return 0 ;; esac
    done < <(check_reuse_repos "$2" "$3")
  fi
  printf '%s\n' "$2"
}

# Each path counts for the deepest repository it lies in: the project can be a folder holding the
# others, and `make -C <project>/courses` is about courses, not about the folder around it. The folder it
# runs in always counts, for what it reads by relative path. Run in the project's own folder and naming
# nothing, it reads them all.
check_reuse_inputs() {   # $1 = check line  $2 = project dir  $3 = instance dir  [$4 = run dir]
  local line="$1" proj="$2" idir="$3" rundir="${4:-$2}" d repos=()
  while IFS= read -r d; do [ -n "$d" ] && repos+=("$d"); done < <(check_reuse_repos "$proj" "$idir")
  printf '%s' "$line" | python3 -c '
import json, re, sys
rundir, proj = sys.argv[1].rstrip("/"), sys.argv[2].rstrip("/")
repos = list(dict.fromkeys(r.rstrip("/") for r in sys.argv[3:] if r))
try:
    argv = json.load(sys.stdin).get("argv") or []
except Exception:
    argv = []
def deepest(path):
    hits = [r for r in repos if path == r or path.startswith(r + "/")]
    return max(hits, key=len) if hits else None
named = []
for arg in argv:
    for tok in re.split(r"[\s\"\x27=:;,&|()<>]+", str(arg)):
        tok = tok.rstrip("/")
        if tok.startswith("/"):
            best = deepest(tok)
            if best and best not in named:
                named.append(best)
if rundir == proj and not named:
    named = repos
else:
    here = deepest(rundir)
    if here and here not in named:
        named.insert(0, here)
print("\n".join(named or repos))
' "$rundir" "$proj" "${repos[@]}"
}

# Only a repository of its own: a folder with no git digests to the same empty string whatever is in
# it, and one inside another repository says nothing about the files outside it.
check_reuse_digests() {   # repos as arguments
  local out='{}' d top dg
  for d in "$@"; do
    [ -d "$d" ] || return 1
    top="$(git -C "$d" rev-parse --show-toplevel 2>/dev/null)" || return 1
    [ "$(cd "$top" 2>/dev/null && pwd -P)" = "$(cd "$d" 2>/dev/null && pwd -P)" ] || return 1
    dg="$(work_tree_digest "$d" 2>/dev/null)"
    [ -n "$dg" ] || return 1
    out="$(printf '%s' "$out" | jq -c --arg k "$d" --arg v "$dg" '. + {($k): $v}')" || return 1
  done
  [ "$out" != '{}' ] || return 1
  printf '%s' "$out"
}

check_reuse_run_id() { tr -d '[:space:]' < "$1/run-id" 2>/dev/null || true; }

check_reuse_find() {   # $1 = idir  $2 = id  $3 = base sha  $4 = digests json now
  local rec="$(check_reuse_dir "$1")/$2.json" max now at log
  [ -s "$rec" ] || return 1
  max="${SUPERVISOR_CHECK_REUSE_MAX_AGE:-21600}"; case "$max" in ''|*[!0-9]*) max=21600 ;; esac
  now="$(date +%s)"
  at="$(jq -r '.at // 0' "$rec" 2>/dev/null)"; case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ $((now - at)) -le "$max" ] || return 1
  jq -e --arg b "$3" --argjson d "$4" --arg run "$(check_reuse_run_id "$1")" \
    '.base_sha == $b and .inputs == $d and (.run_id // "") == $run' "$rec" >/dev/null 2>&1 || return 1
  log="$(jq -r '.log // empty' "$rec" 2>/dev/null)"
  [ -n "$log" ] && [ -f "$log" ] || return 1
  cat "$rec"
}

# Each pass keeps a log of its own: a later round's evidence may point at this one while a newer pass
# of the same check is written. Logs older than twice the reuse window are let go.
check_reuse_store() {   # $1 = idir  $2 = id  $3 = record json (without .log)  $4 = the run's log
  local dir log max; dir="$(check_reuse_dir "$1")"
  mkdir -p "$dir" 2>/dev/null || return 1
  log="$dir/$2.$(date +%s).$$.log"
  cp -f "$4" "$log" 2>/dev/null || return 1
  printf '%s' "$3" | jq -c --arg l "$log" '. + {log:$l}' > "$dir/$2.json.tmp" 2>/dev/null \
    && mv -f "$dir/$2.json.tmp" "$dir/$2.json" \
    || { rm -f "$dir/$2.json.tmp" "$log"; return 1; }
  max="${SUPERVISOR_CHECK_REUSE_MAX_AGE:-21600}"; case "$max" in ''|*[!0-9]*) max=21600 ;; esac
  find "$dir" -name '*.log' -type f -mmin +$(( (2 * max + 59) / 60 )) -delete 2>/dev/null || true
}

# The record goes; its logs stay for the evidence that points at them, until they age out.
check_reuse_forget() {   # $1 = idir  $2 = id
  local dir; dir="$(check_reuse_dir "$1")"
  rm -f "$dir/$2.json" 2>/dev/null || true
}

# ── Fix rounds and acceptance (Dec 2026) ─────────────────────────────────────────────────────────
# Night Shift, 8–19 Dec: 27 fix rounds of one product spent 14.8 hours in the verifier, and not one
# registered check was taken from an earlier round — a fix changes the repository, and every check
# that reads it ran again in full. A fix round now carries a pass of this run (same base, any trees):
# it is said as carried, and the check is OWED — it runs on the accepted tree before acceptance, with
# the final checks (VERIFY_FINAL=1), unless it passed on that very tree since. A failure is never
# carried: a check that failed has no pass record (check_reuse_forget).
#
#   check_reuse_find_carried <idir> <id> <base>        → a pass of this run on any trees, or nothing
#   check_owed_mark / check_owed_clear <idir> <id> [line]; check_owed_has <idir> <id>; check_owed_any <idir>
#   check_owed_criteria <idir>                          → this run's owed checks' criteria, one per line
check_reuse_find_carried() {   # $1 = idir  $2 = id  $3 = base sha
  local rec="$(check_reuse_dir "$1")/$2.json" max now at log
  [ -s "$rec" ] || return 1
  max="${SUPERVISOR_CHECK_REUSE_MAX_AGE:-21600}"; case "$max" in ''|*[!0-9]*) max=21600 ;; esac
  now="$(date +%s)"
  at="$(jq -r '.at // 0' "$rec" 2>/dev/null)"; case "$at" in ''|*[!0-9]*) return 1 ;; esac
  [ $((now - at)) -le "$max" ] || return 1
  jq -e --arg b "$3" --arg run "$(check_reuse_run_id "$1")" \
    '.base_sha == $b and (.run_id // "") == $run' "$rec" >/dev/null 2>&1 || return 1
  log="$(jq -r '.log // empty' "$rec" 2>/dev/null)"
  [ -n "$log" ] && [ -f "$log" ] || return 1
  cat "$rec"
}
check_owed_dir() { printf '%s/check-owed' "$1"; }
# A mark is this run's: one left by an earlier run (a new attempt, a /continue) owes nothing.
check_owed_mark() {   # $1 = idir  $2 = id  $3 = the check's line
  mkdir -p "$(check_owed_dir "$1")" 2>/dev/null \
    && printf '%s' "$3" | jq -c --arg run "$(check_reuse_run_id "$1")" '. + {owed_run:$run}' > "$(check_owed_dir "$1")/$2"
}
check_owed_clear() { rm -f "$(check_owed_dir "$1")/$2" 2>/dev/null || true; }
check_owed_has() {   # $1 = idir  $2 = id
  [ -f "$(check_owed_dir "$1")/$2" ] \
    && jq -e --arg run "$(check_reuse_run_id "$1")" '.owed_run == $run' "$(check_owed_dir "$1")/$2" >/dev/null 2>&1
}
# Only marks of checks still registered as they were: one removed (add-check --remove) or replaced by
# another command owes nothing — the final pass would never run it, and the gate would wait for a
# result that cannot come.
check_owed_criteria() {   # $1 = idir → this run's owed checks' criteria, one per line
  local f run l ids=" "; run="$(check_reuse_run_id "$1")"
  [ -s "$1/checks.jsonl" ] || return 0
  while IFS= read -r l || [ -n "$l" ]; do
    [ -n "$l" ] && ids="$ids$(check_reuse_id "$l") "
  done < "$1/checks.jsonl"
  for f in "$(check_owed_dir "$1")"/*; do
    [ -f "$f" ] || continue
    case "$ids" in *" $(basename "$f") "*) ;; *) continue ;; esac
    jq -r --arg run "$run" 'select(.owed_run == $run) | .criterion // empty' "$f" 2>/dev/null
  done
}
check_owed_any() { [ -n "$(check_owed_criteria "$1")" ]; }

# A final check that failed is not run again on the same state: the same check (criterion, command,
# timeout), the same run and base, the trees it reads byte for byte the same. Fifteen failed finals of
# one project took 26 hours (Dec 2026), and a rerun on an unchanged tree only repeats the verdict. A
# timeout or an inconclusive result is not kept; a check registered --always (it reads something
# outside the trees: a stack, a VM) always runs.
#
#   check_fail_find <idir> <id> <base> <digests> → the record of that failure, or nothing
#   check_fail_store <idir> <id> <record json> <log>;  check_fail_forget <idir> <id>
check_fail_dir() { printf '%s/check-fails' "$1"; }
check_fail_find() {   # $1 = idir  $2 = id  $3 = base sha  $4 = digests json now
  local rec="$(check_fail_dir "$1")/$2.json" log
  [ -s "$rec" ] || return 1
  jq -e --arg b "$3" --argjson d "$4" --arg run "$(check_reuse_run_id "$1")" \
    '.base_sha == $b and .inputs == $d and (.run_id // "") == $run' "$rec" >/dev/null 2>&1 || return 1
  log="$(jq -r '.log // empty' "$rec" 2>/dev/null)"
  [ -n "$log" ] && [ -f "$log" ] || return 1
  cat "$rec"
}
check_fail_store() {   # $1 = idir  $2 = id  $3 = record json (without .log)  $4 = the run's log
  local dir log; dir="$(check_fail_dir "$1")"
  mkdir -p "$dir" 2>/dev/null || return 1
  log="$dir/$2.$(date +%s).$$.log"
  cp -f "$4" "$log" 2>/dev/null || return 1
  printf '%s' "$3" | jq -c --arg l "$log" '. + {log:$l}' > "$dir/$2.json.tmp" 2>/dev/null \
    && mv -f "$dir/$2.json.tmp" "$dir/$2.json" \
    || { rm -f "$dir/$2.json.tmp" "$log"; return 1; }
}
check_fail_forget() { rm -f "$(check_fail_dir "$1")/$2.json" 2>/dev/null || true; }
