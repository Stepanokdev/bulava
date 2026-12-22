# A long project, one piece at a time — sourced by bin/piece.sh and hooks/review-gate.sh.
#
# A big task done in one go comes out thin: a night built a whole product, every gate ticked, and
# every part half-finished. Done by hand it goes better: "make the sign-in", and only when the
# sign-in is good, "now the screens behind it".
# This is that, without a person cutting the work up.
#
# The worker keeps a plan of pieces and works on exactly one. A piece has its own acceptance
# criteria, written before its code, and its own base: the commit it started from. The review judges
# the open piece against its criteria and its diff only. A PASS accepts the piece and the gate sends
# the worker on to the next planned one, with a fresh review budget. When no planned piece is left
# the worker holds the result against the task and declares its outcome ("The end of the plan",
# below). Opening a piece while another is open is refused, so nothing is built on top of work the
# review has not accepted.
#
# State: $idir/pieces.json
#   {"pieces": [{"n", "title", "state": planned|open|accepted|dropped, "criteria": [...],
#                "base_sha", "reviewed_sha", "started_at", "accepted_at",
#                "dropped_by", "dropped_quote", "dropped_at"}],      — dropped: `piece drop`, below
#    "followups": [...], "closing": {...}}        — see "The end of the plan"

# Where the plan lives: with the task when the run is an attempt of one (a server's follow-up starts a
# fresh instance, and a plan kept there would be forgotten with it), otherwise with the run.
pieces_home() {   # $1=instance dir
  local tid; tid="$(cat "$1/task-id" 2>/dev/null || true)"
  if [ -n "$tid" ] && declare -F task_exists >/dev/null && task_exists "$tid"; then
    printf '%s' "$(task_dir "$tid")"
  else
    printf '%s' "$1"
  fi
}
pieces_file() { printf '%s/pieces.json' "$(pieces_home "$1")"; }
# The frames shown to the reviewer belong to the open piece, so they live beside the plan.
review_frames_file() { printf '%s/review-frames.jsonl' "$(pieces_home "$1")"; }

pieces_present() { [ -s "$(pieces_file "$1")" ] && jq -e '(.pieces // []) | length > 0' "$(pieces_file "$1")" >/dev/null 2>&1; }

# Writes the file through a temporary one: a half-written plan is worse than the old one.
pieces_write() {   # $1=idir, stdin=json
  local f; f="$(pieces_file "$1")"
  cat > "$f.tmp.$$" && jq -e '.pieces | type == "array"' "$f.tmp.$$" >/dev/null 2>&1 \
    && mv -f "$f.tmp.$$" "$f" || { rm -f "$f.tmp.$$"; return 1; }
}

pieces_json() { [ -s "$(pieces_file "$1")" ] && cat "$(pieces_file "$1")" || printf '{"pieces":[]}'; }

# The open piece as one JSON object, or nothing.
piece_open() { pieces_json "$1" | jq -c 'first(.pieces[] | select(.state == "open")) // empty' 2>/dev/null; }

pieces_planned_count() { pieces_json "$1" | jq '[.pieces[] | select(.state == "planned")] | length' 2>/dev/null || echo 0; }

piece_next_planned_title() { pieces_json "$1" | jq -r 'first(.pieces[] | select(.state == "planned") | .title) // empty' 2>/dev/null; }

# The ladder as lines a person and a reviewer can read.
pieces_ladder() {   # $1=idir
  pieces_json "$1" | jq -r '.pieces[] |
    (if .state == "accepted" then "✓" elif .state == "open" then "▶" elif .state == "dropped" then "✗" else "·" end)
    + " \(.n). \(.title)"
    + (if .state == "accepted" then " — прийнято\(if .reviewed_sha then " (" + (.reviewed_sha[0:9]) + ")" else "" end)"
       elif .state == "dropped" then " — винесено з задачі (рішення директора: «\(.dropped_quote // "")»)"
       elif .state == "open" then " — у роботі" else "" end)' 2>/dev/null
}

# The text the job was given, from wherever this run keeps it: the RunSpec, the dispatch, the task.
piece_job_text() {   # $1=idir
  local tid
  runspec_present "$1" 2>/dev/null && runspec_objective "$1" 2>/dev/null
  jq -r '.task // empty' "$1/dispatch.json" 2>/dev/null
  tid="$(cat "$1/task-id" 2>/dev/null || true)"
  [ -n "$tid" ] && declare -F task_get >/dev/null && task_get "$tid" .objective 2>/dev/null
  return 0
}

# The product's specification, as paths relative to the project: the documents the job names
# ("за специфікацією SPEC.md") and the ones a specification is conventionally called. The worker
# writes a piece's criteria itself, so they can quietly drop what the specification requires — a
# product whose SPEC says "ready-made models first, not primitives" got a criterion "a procedural model",
# and a review held only to the criteria passed it. The review reads the specification itself.
# A file the job merely mentions is not a specification ("see KNOWN_ISSUES.md"): only one named
# right after a word that says it is — a specification, ТЗ, requirements — counts.
piece_spec_files() {   # $1=idir $2=project dir
  local proj="$2" f
  [ -d "$proj" ] || return 0
  {
    piece_job_text "$1" | python3 -c '
import re, sys
word = re.compile(r"(специфікац|спецификац|\bspec|\bТЗ\b|технічн\w* завдан|техническ\w* задан|вимог|требован|requirement|\bPRD\b)", re.I)
name = re.compile(r"[A-Za-z0-9_./-]*[A-Za-z0-9_-]\.(?:md|MD|txt)\b")
for line in sys.stdin:
    for m in word.finditer(line):
        for f in name.findall(line[m.end():m.end() + 80]):
            print(f[2:] if f.startswith("./") else f)
' 2>/dev/null
    ( cd "$proj" && find . -maxdepth 2 -type f 2>/dev/null | sed 's#^\./##' \
        | grep -E '^(docs/)?([Ss][Pp][Ee][Cc]|[Ss][Pp][Ee][Cc][Ii][Ff][Ii][Cc][Aa][Tt][Ii][Oo][Nn]|[Pp][Rr][Dd]|[Rr][Ee][Qq][Uu][Ii][Rr][Ee][Mm][Ee][Nn][Tt][Ss]|ТЗ|тз)\.(md|txt)$' )
  } | while IFS= read -r f; do
    case "$f" in /*|*..*) continue ;; esac
    [ -f "$proj/$f" ] && printf '%s\n' "$f"
  done | awk '!seen[$0]++' | head -5
}

# The block the review is given while a piece is open. Empty without one.
piece_contract_block() {   # $1=idir [$2=project dir]
  local p; p="$(piece_open "$1")"; [ -n "$p" ] || return 0
  local total; total="$(pieces_json "$1" | jq '.pieces | length')"
  local proj="${2:-$(cat "$1/project" 2>/dev/null || true)}" spec
  spec="$(piece_spec_files "$1" "$proj")"
  printf 'LONG PROJECT — ONE PIECE AT A TIME. This review is about the open piece ONLY.\n'
  printf 'CURRENT PIECE %s of %s: %s\n' "$(jq -r .n <<<"$p")" "$total" "$(jq -r .title <<<"$p")"
  printf 'ACCEPTANCE FOR THIS PIECE (written by the worker before its code — judge against THESE):\n'
  jq -r '.criteria | to_entries[] | "P\(.key + 1). \(.value)"' <<<"$p"
  if [ -n "$spec" ]; then
    printf '\nTHE PRODUCT SPECIFICATION (in the repository — open it and read the parts that govern what this piece builds):\n'
    printf '%s\n' "$spec" | sed 's/^/  /'
  fi
  printf '\nTHE PLAN (✓ accepted earlier, ▶ this piece, · later):\n'
  pieces_ladder "$1"
  cat <<'EOF'

Rules for a piece review:
- The diff and the frames are measured from the commit this piece started at. Later pieces are not
  owed now: their absence is never a defect.
- Hold THIS piece to a finished standard. "Works" is not "done": every criterion above, every state
  it names, seen working — not a first pass to polish later. A thin piece passed now is the defect
  this mode exists to prevent.
- A piece accepted earlier that this change broke is [regression_from_patch].
EOF
  [ -n "$spec" ] && cat <<'EOF'
- The criteria above are the worker's own reading of the specification, not a replacement for it.
  What the specification requires of the things THIS piece builds binds this piece as much as the
  criteria do: what it must be built from or with, how, how it must look or behave, what must not
  be done, the quality bar. A piece that departs from such a requirement — or a criterion that
  writes a weaker version of it in — is [acceptance_failure]. Name the section or quote the line.
  Only a requirement that clearly applies to what this piece builds counts; features the
  specification places in later pieces are still not owed. An alternative the specification
  itself allows counts only when it was really tried: "where possible" means attempted, and a
  free tool the specification or the job lets the worker install is possible — its absence on the
  machine is not a reason. A departure is excused only by the director's own words, or by an
  attempt the evidence shows (what was tried, what failed, the blocker filed); the worker's own say-so in a report or a criterion excuses nothing.
EOF
  return 0
}

# What the open piece is judged by besides its criteria: its number and the specification it is held
# to. Recorded at each review; 0 when it differs from the last review's — the rules moved under the
# piece (a spec appeared, the engine began holding pieces to it), so the next round's findings are
# counted against a new bar and must not be compared with the old count as "no progress".
# Raised whenever the rules piece_contract_block gives the review change in substance.
PIECE_REVIEW_RULES=2
piece_contract_changed() {   # $1=idir $2=project dir
  local p f cur
  p="$(piece_open "$1")"; [ -n "$p" ] || return 1
  f="$(pieces_home "$1")/piece-review-contract"
  cur="$(jq -r .n <<<"$p")|$PIECE_REVIEW_RULES|$(piece_spec_files "$1" "$2" | paste -sd ',' -)"
  [ "$(cat "$f" 2>/dev/null)" = "$cur" ] && return 1
  printf '%s\n' "$cur" > "$f" 2>/dev/null || true
  return 0
}

# The specification, for the worker: printed when a piece opens and when the gate sends it to the
# next one. Empty when the project has none.
piece_spec_note() {   # $1=idir $2=project dir
  local spec; spec="$(piece_spec_files "$1" "$2")"; [ -n "$spec" ] || return 0
  printf 'Специфікація продукту: %s. Рев'"'"'ю звіряє шматок і з нею, не лише з твоїми критеріями: з чого й як має бути зроблено, як має виглядати й поводитися, що заборонено. Критерії не можуть її послаблювати. Якщо вимогу специфікації не виконати — спершу спробуй те, що вона сама пропонує; не вийшло — це рішення директора: report-finding blocker «що саме і чому», а не рядок у звіті й не спрощений критерій.\n' \
    "$(printf '%s' "$spec" | paste -sd ',' - | sed 's/,/, /g')"
}

# The commit the open piece is measured from, if it is still in the history; else nothing. Not while
# the run protects uncommitted work it started on (base-snapshot): the scope gate restores files
# outside the fence from the run's base, and a piece's HEAD in its place would overwrite his edits.
piece_base_sha() {   # $1=idir $2=project dir
  local p b; p="$(piece_open "$1")"; [ -n "$p" ] || return 0
  [ -e "$1/base-snapshot" ] && return 0
  # Only an object id: a plan written before piece.sh refused unborn repositories may hold the word
  # HEAD, which "is an ancestor of HEAD" forever and so measured every piece from the latest commit.
  b="$(only_object_id "$(jq -r '.base_sha // empty' <<<"$p")")"; [ -n "$b" ] || return 0
  git -C "$2" merge-base --is-ancestor "$b" HEAD 2>/dev/null && printf '%s\n' "$b"
}

# Whether the tree holds uncommitted work that is the worker's. 0 = it does (the piece waits).
#
# A run started on top of the director's uncommitted work («leave my changes») is told never to
# commit, stage or stash it, and that work was snapshotted at the start (`snapshot-ref`: the tracked
# files as they were on disk, its third parent the untracked ones). Counting it as the worker's
# uncommitted work meant such a piece could never be accepted: a passed review, then "commit
# everything" for files the worker is forbidden to touch, round after round. So a dirty path counts
# only when it is not exactly as the snapshot holds it — a file the worker changed, or one it made.
# Without a snapshot every dirty path counts, as before.
piece_worker_uncommitted() {   # $1=idir $2=project dir
  local idir="$1" cwd="$2" snap="" path xy untracked
  local status
  status="$(git -C "$cwd" status --porcelain=v1 -z --untracked-files=all --no-renames 2>/dev/null | tr '\0' '\n')"
  [ -n "$status" ] || return 1
  if [ -f "$idir/base-snapshot" ] && [ -s "$idir/snapshot-ref" ]; then
    snap="$(git -C "$cwd" rev-parse --verify -q "$(tr -d '[:space:]' < "$idir/snapshot-ref")^{commit}" 2>/dev/null)"
  fi
  [ -n "$snap" ] || return 0
  untracked="$(git -C "$cwd" rev-parse --verify -q "$snap^3^{commit}" 2>/dev/null)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    xy="${line:0:2}"; path="${line:3}"
    if [ "$xy" = "??" ]; then
      # A new file: the director's only if the snapshot's untracked files hold it, byte for byte.
      [ -n "$untracked" ] || return 0
      [ "$(git -C "$cwd" rev-parse -q --verify "$untracked:$path" 2>/dev/null)" \
        = "$(git -C "$cwd" hash-object -- "$path" 2>/dev/null)" ] || return 0
    else
      # A tracked file: the director's change only if it is on disk exactly as snapshotted (a
      # deletion included: the snapshot then has no such path either).
      git -C "$cwd" diff --quiet "$snap" -- "$path" 2>/dev/null || return 0
    fi
  done <<EOF_STATUS
$status
EOF_STATUS
  return 1
}

# The review passed. With a piece open: accept it at this commit. Prints what is next —
#   "next<TAB>title"  another planned piece is waiting
#   "plan-done"       that was the last one: the plan's end has begun (`closing`)
#   "dirty"           uncommitted work: a piece is accepted only as a commit, or the next one
#                     would start from a HEAD without it
#   "write-failed"    the acceptance could not be recorded — nothing may be finished on it
#   ""                no piece was open (not a long project, or nothing to accept)
piece_accept_open() {   # $1=idir $2=project dir
  local idir="$1" cwd="$2" p n head next
  p="$(piece_open "$idir")"; [ -n "$p" ] || return 0
  if piece_worker_uncommitted "$idir" "$cwd"; then
    printf 'dirty\n'; return 0
  fi
  n="$(jq -r .n <<<"$p")"; head="$(git -C "$cwd" rev-parse HEAD 2>/dev/null || true)"
  # When this is the last piece the plan's end ("The end of the plan", below) begins in the same
  # write: a gate cut off between two writes would leave a plan with every piece accepted and
  # nothing owed, and the next stop would take the run for an ordinary one. The declaration this
  # piece was reviewed on is fingerprinted with it (`piece_outcome`): it is the piece's, and a gate
  # cut off before setting it aside must not read it as the whole task's (pieces_outcome_is_pieces).
  pieces_json "$idir" | jq --argjson n "$n" --arg sha "$head" --arg ts "$(date '+%F %T')" \
       --arg tree "$(pieces_tree_print "$idir" "$cwd")" --arg oc "$(piece_declaration_print "$idir")" \
    '.pieces |= map(if .n == $n then .state = "accepted" | .reviewed_sha = $sha | .accepted_at = $ts else . end)
     | if any(.pieces[]; .state != "accepted" and .state != "dropped") then .
       else .closing = {asked: 1, state: $tree, widened: ((.followups // []) | length > 0), at: $ts, piece_outcome: $oc} end' \
    | pieces_write "$idir" || { printf 'write-failed\n'; return 0; }
  next="$(piece_next_planned_title "$idir")"
  if [ -n "$next" ]; then printf 'next\t%s\n' "$next"; else printf 'plan-done\n'; fi
}

# A piece is reviewed when the worker says it is done, not every time it stops. A piece takes hours,
# and a worker waiting on a forty-minute browser run ends its turn: each such stop used to be a
# review of half-made, uncommitted work, and two of them in a row are the stall that parks the job.
# When a review of the open piece begins, the declaration it answered is fingerprinted; a stop counts
# as "done" only with a declaration other than that one. (A fingerprint, not a file time: the gate
# usually starts within the same second the worker declared, and some shells compare whole seconds.)
piece_review_mark() { printf '%s/piece-reviewed-declaration' "$(pieces_home "$1")"; }
piece_declaration_print() { cksum 2>/dev/null < "$1/outcome.json" | awk '{print $1 "-" $2}'; }
piece_mark_reviewed() { piece_declaration_print "$1" > "$(piece_review_mark "$1")" 2>/dev/null || true; }

piece_declared_since_review() {   # $1=instance dir → 0 when a review of the open piece is due
  local idir="$1" f r rid cur m
  f="$idir/outcome.json"; [ -s "$f" ] || return 1
  r="$(jq -r '.result // empty' "$f" 2>/dev/null)"
  case "$r" in succeeded_*) ;; *) return 1 ;; esac
  rid="$(jq -r '.run_id // empty' "$f" 2>/dev/null)"; cur="$(cat "$idir/run-id" 2>/dev/null || true)"
  [ -n "$rid" ] && [ "$rid" = "$cur" ] || return 1
  m="$(piece_review_mark "$idir")"
  [ "$(cat "$m" 2>/dev/null)" != "$(piece_declaration_print "$idir")" ]
}

# A new request in the same run is not the next piece of the last one: its plan, kept with the run,
# is set aside under the dispatch it belonged to. A plan kept with a task is left alone — a new task
# is a new record.
pieces_set_aside() {   # $1=instance dir  [$2=the dispatch it is set aside for; default the current one]
  local idir="$1" did for
  [ -s "$idir/pieces.json" ] && [ ! -s "$idir/task-id" ] || return 0
  did="$(jq -r '.id // empty' "$idir/dispatch.json" 2>/dev/null || true)"
  mkdir -p "$idir/dispatches" 2>/dev/null || true
  # Never deleted when it cannot be moved: a plan that stays where it was is a nuisance, a plan
  # removed is the work forgotten.
  mv -f "$idir/pieces.json" "$idir/dispatches/${did:-previous}.pieces.json" 2>/dev/null || return 0
  # Where the work stood when it went aside: what is committed from here until it comes back is the
  # later task's, not this plan's (pieces_foreign).
  local at; at="$(git -C "$(cat "$idir/project" 2>/dev/null)" rev-parse HEAD 2>/dev/null || true)"
  if [ -n "$at" ] && jq --arg at "$at" --arg chain "$(cat "$idir/task-dispatches" 2>/dev/null)" \
       '.aside_at = $at | .aside_chain = ($chain | split("\n") | map(select(. != "")))' \
       "$idir/dispatches/${did:-previous}.pieces.json" > "$idir/dispatches/${did:-previous}.pieces.json.tmp.$$" 2>/dev/null; then
    mv -f "$idir/dispatches/${did:-previous}.pieces.json.tmp.$$" "$idir/dispatches/${did:-previous}.pieces.json" 2>/dev/null
  fi
  rm -f "$idir/dispatches/${did:-previous}.pieces.json.tmp.$$" 2>/dev/null
  rm -f "$idir/pieces-restored" 2>/dev/null
  # Said to the worker in the brief of the task it was set aside for, with `piece resume`.
  for="${2:-$did}"
  jq -nc --arg d "$for" --arg f "$idir/dispatches/${did:-previous}.pieces.json" '{dispatch_id:$d, file:$f}' \
    > "$idir/pieces-set-aside.json" 2>/dev/null || true
}

# The task a plan was made for: written with the plan's first pieces (piece.sh) — the dispatch in
# hand then and its text. A plan set aside for a new task and brought back with `piece resume`
# stands under another dispatch; its end is still held against its own task.
pieces_task_stamp() {   # $1=instance dir → the plan JSON on stdin, with .task set when it had none
  local idir="$1" d="$1/dispatch.json"
  jq --arg id "$(jq -r '.id // empty' "$d" 2>/dev/null)" --arg t "$(jq -r '.task // ""' "$d" 2>/dev/null)" \
     'if (.task // null) == null and ($id != "" or $t != "") then .task = {dispatch_id:$id, text:$t, whole:true} else . end'
}
pieces_task_text() {   # $1=instance dir → the plan's own task, or the dispatch's when it never recorded one
  local t; t="$(pieces_json "$1" | jq -r '.task.text // empty' 2>/dev/null)"
  [ -n "$t" ] || t="$(jq -r '.task // ""' "$1/dispatch.json" 2>/dev/null)"
  printf '%s' "$t"
}
pieces_task_note() {   # $1=instance dir → the plan's task, only while it stands under a later task's dispatch
  [ -n "$(pieces_foreign "$1")" ] || return 0
  pieces_json "$1" | jq -r '.task.text // empty' 2>/dev/null | clip_utf8 3000
}
# A plan brought back under a later task's dispatch (`piece resume` writes `.foreign`): whose it is.
# Every message gets a dispatch id of its own, a follow-up included, so "the plan's dispatch is not
# the one in hand" says nothing; what says it is that the plan was set aside for a new task and
# brought back under that task's dispatch. `own` is the dispatch that was in hand when the plan was
# set aside — the last of the plan's task, the id its checks and its record are kept under; `under`
# is the dispatch in hand now, moved on by every message delivered while the plan is there
# (pieces_foreign_follow), so a follow-up after the plan came back leaves it the plan's task's;
# `from` and `at` are the commits it was set aside and came back at: what lies between them was
# done for the later task.
pieces_foreign() {   # $1=instance dir → the plan's own dispatch id, or nothing
  local cur; cur="$(jq -r '.id // empty' "$1/dispatch.json" 2>/dev/null)"
  [ -n "$cur" ] || return 0
  pieces_json "$1" | jq -r --arg cur "$cur" 'select((.foreign.under // "") == $cur) | .foreign.own // empty' 2>/dev/null
}
pieces_foreign_span() {   # $1=instance dir → "from at": the commits the later task's work lies between
  [ -n "$(pieces_foreign "$1")" ] || return 0
  pieces_json "$1" | jq -r '.foreign | "\(.from // "") \(.at // "")"' 2>/dev/null
}
pieces_foreign_follow() {   # $1=instance dir $2=the dispatch about to be in hand
  [ -n "$(pieces_foreign "$1")" ] && [ -n "${2:-}" ] || return 0
  pieces_json "$1" | jq --arg id "$2" '.foreign.under = $id | .foreign.chain = (((.foreign.chain // []) + [$id]) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end))' | pieces_write "$1"
}
pieces_foreign_chain() {   # $1=instance dir → the dispatches of the plan's own task, one a line
  [ -n "$(pieces_foreign "$1")" ] || return 0
  pieces_json "$1" | jq -r '.foreign.chain // [] | .[]' 2>/dev/null
}

# `piece resume`: the plan set aside last comes back as it was — each piece's base and criteria.
pieces_resume() {   # $1=instance dir → prints the file brought back; 1 when there is none or a plan is there
  local idir="$1" f=""
  [ -s "$(pieces_file "$idir")" ] && return 1
  f="$(jq -r '.file // empty' "$idir/pieces-set-aside.json" 2>/dev/null)"
  [ -n "$f" ] && [ -s "$f" ] || f="$(ls -t "$idir"/dispatches/*.pieces.json 2>/dev/null | head -1)"
  [ -n "$f" ] && [ -s "$f" ] || return 1
  jq -e '.pieces | type == "array"' "$f" >/dev/null 2>&1 || return 1
  local own cur at
  own="$(basename "$f" .pieces.json)"; cur="$(jq -r '.id // empty' "$idir/dispatch.json" 2>/dev/null)"
  at="$(git -C "$(cat "$idir/project" 2>/dev/null)" rev-parse HEAD 2>/dev/null || true)"
  jq --arg oc "$(piece_declaration_print "$idir")" --arg own "$own" --arg cur "$cur" --arg at "$at" '
      (if (.closing // null) != null and (.closing.done // false) == false
       then .closing.asked = 1 | .director_outcome = $oc else . end)
      | if $own != "" and $own != "previous" and $cur != "" and $own != $cur
        then .foreign = {own:$own, under:$cur, from:(.aside_at // ""), at:$at,
                         chain:(((.aside_chain // []) + [$own]) | reduce .[] as $x ([]; if index($x) then . else . + [$x] end))} else del(.foreign) end
      | del(.aside_at, .aside_chain)' "$f" | pieces_write "$idir" || return 1
  rm -f "$f" "$idir/pieces-set-aside.json" 2>/dev/null
  printf '%s' "$f"
}

# ── The end of the plan ───────────────────────────────────────────────────────────────────────────
#
# The last planned piece accepted used to be the end of the job, with nothing said to anyone: the
# gate let the stop through, the worker's last words were "waiting for the review", and the run
# was written as passed. That holds only while the plan is the whole task, and the plan is the
# worker's own list, written at the start. A director who wrote in the evening "work through the
# list all night, then look for what we forgot" had that message delivered as a follow-up to the
# task; the plan stayed the three pieces of the afternoon; at 01:17 the third was accepted and the
# run closed, seven and a half hours before he looked (10 Dec).
#
# So the plan's end is a step of its own (`closing`, kept in the plan's file so it survives a stop
# and a resume): the worker is told the last piece is accepted and asked to hold the result against
# the task as it stands now — the director's messages delivered while the plan was open are quoted —
# and then either plans the pieces still owed or declares the whole task's outcome. The run is
# closed on that declaration, not on the next stop.
#
#   {"pieces": [...],
#    "followups": [{"id", "text", "whole", "at"}],         the director's messages delivered during the plan
#    "director_at_s": epoch,                       when he last wrote to this run, by any way in
#    "director_outcome": "<fingerprint>",          the declaration that stood when he did
#    "task": {"dispatch_id", "text", "whole"},      the task the plan was made for (`whole`: text not cut)
#    "closing": {"asked": n, "state": "<tree print>", "widened": bool, "at", "piece_outcome", "tail"}}

# The run's repositories as they are now, in one line: the piece just accepted, to tell "nothing
# changed since" from work done after it. Every repository of the run, uncommitted files included.
pieces_tree_print() {   # $1=idir $2=project dir
  local idir="$1" cwd="$2" rs=""
  declare -F repos_state_json >/dev/null && rs="$(repos_state_json "$idir" "$cwd" 2>/dev/null | jq -c '[.[] | {path, reviewed_sha}]' 2>/dev/null)"
  case "$rs" in '['*) ;; *) rs="$(jq -nc --arg p "$cwd" '[{path:$p}]')" ;; esac
  jq -r '.[].path' <<<"$rs" 2>/dev/null | while IFS= read -r p; do
    [ -n "$p" ] && [ -d "$p" ] || continue
    printf '%s %s\n' "$p" "$(work_tree_digest "$p" 2>/dev/null)"
  done | shasum 2>/dev/null | cut -c1-40
}

# Whether the plan is still being worked through: a piece open or planned, or its end not yet settled.
pieces_in_progress() {   # $1=idir
  pieces_present "$1" || return 1
  pieces_json "$1" | jq -e 'any(.pieces[]; .state != "accepted" and .state != "dropped") or ((.closing // null) != null and (.closing.done // false) == false)' >/dev/null 2>&1
}

# A message from the director delivered while the plan is in progress (bin/pipeline-deliver.sh).
#
# While the plan's end waits for the worker's word, a new message makes any word already given an
# answer to the task as it was: the declared outcome is set aside, as at a stop (the review gate's
# stop delivery), and the asking starts again. `at_s` is when it arrived, for the gate to hold a
# declaration against (pieces_outcome_current).
pieces_followup_add() {   # $1=idir $2=message id $3=text
  local idir="$1" t whole="${3:-}"
  pieces_in_progress "$idir" || return 0
  # `text` is the short form quoted to the worker; `whole` is the message as he wrote it, which is
  # what the plan's end is held against (the coverage question).
  t="$(printf '%s' "$whole" | tr '\n' ' ' | clip_utf8 700)"
  [ -n "$t" ] || return 0
  if [ -n "${2:-}" ] && pieces_json "$idir" | jq -e --arg id "$2" 'any(.followups[]?; .id == $id)' >/dev/null 2>&1; then return 0; fi
  pieces_json "$idir" | jq --arg id "${2:-}" --arg t "$t" --arg w "$whole" --arg at "$(date '+%F %T')" --argjson s "$(date +%s)" \
      --arg oc "$(piece_declaration_print "$idir")" '
      .followups = ((.followups // []) + [{id:$id, text:$t, whole:$w, at:$at, at_s:$s}])
      | .director_outcome = $oc
      | if (.closing // null) != null and (.closing.done // false) == false
        then .closing.widened = true | .closing.asked = 1 else . end' | pieces_write "$idir" || return 1
  if [ -n "$(pieces_closing "$idir")" ] && [ -s "$idir/outcome.json" ]; then
    mv -f "$idir/outcome.json" "$idir/outcome.before-followup.json" 2>/dev/null || true
  fi
  return 0
}
# Whether the declared outcome answers the task as it reads now. Every delivery of a message of
# the director's records the declaration that stood at that moment (`director_outcome`, its
# fingerprint; reset_review_budget and pieces_followup_add): the same declaration still in place is
# a word about the task as it was before his message. 1 when it is that one.
pieces_outcome_current() {   # $1=idir
  local was; was="$(pieces_json "$1" | jq -r '.director_outcome // empty' 2>/dev/null)"
  [ -z "$was" ] || [ "$was" != "$(piece_declaration_print "$1")" ]
}
# What the plan's end was decided on: the messages delivered and the declaration, in one line. Taken
# when the gate reads them and again when it publishes; a difference is a message that came between.
pieces_closing_print() {   # $1=idir
  printf '%s|%s' "$(pieces_json "$1" | jq -r '"\((.followups // []) | length)|\(.director_at_s // 0)"' 2>/dev/null)" "$(cksum 2>/dev/null < "$1/outcome.json" | awk '{print $1 "-" $2}')"
}
# Whether the declaration in place is the one the last piece was reviewed on, not a word about the
# whole task. 0 when it is.
pieces_outcome_is_pieces() {   # $1=idir
  local was; was="$(pieces_json "$1" | jq -r '.closing.piece_outcome // empty' 2>/dev/null)"
  [ -n "$was" ] && [ "$was" = "$(piece_declaration_print "$1")" ]
}
# Work after the last accepted piece goes to the ordinary review; the plan's end stays open until
# that review publishes its verdict (the gate's plan_end_check and plan_end_settle).
pieces_closing_tail() { pieces_json "$1" | jq '.closing.tail = true' | pieces_write "$1"; }
pieces_followups_lines() {   # $1=idir → "— text" per message, oldest first
  pieces_json "$1" | jq -r '.followups[]? | "— «" + .text + "»"' 2>/dev/null
}
# The task and his messages as he wrote them, for the question the plan's end is held against.
#
# A plan written by an engine before `whole` was kept has only the short forms: a message cut to
# 700 bytes, a task cut to 6000. For such a plan the text is taken first from the record of the
# dispatch it came in (dispatches/<id>.json keeps `task` whole, with `message_id`). With no such
# record: a message's short form under its limit is the whole message (its newlines were made
# spaces, so nothing else was dropped); a task's short form proves nothing by its length — the cut
# may have fallen among blank lines, which were then dropped — so the task is not vouched for.
# Status 1 then, and the caller leaves the run open rather than ask the reviewer about a task with
# its end missing.
_pieces_dispatch_text() {   # $1=idir $2=jq filter choosing the record → its task text, or nothing
  local f
  for f in "$1/dispatch.json" "$1"/dispatches/*.json; do
    case "$f" in *.pieces.json|*.review.json|*.evidence.json) continue ;; esac
    [ -s "$f" ] || continue
    if jq -e "$2" "$f" >/dev/null 2>&1; then jq -r '.task // empty' "$f" 2>/dev/null; return 0; fi
  done
  return 0
}
pieces_task_whole() {   # $1=idir → the plan's task whole; 1 when its end cannot be vouched for
  local idir="$1" id rec
  # Kept whole by this engine, or never kept with the plan (then it is the dispatch's own, whole).
  if pieces_json "$idir" | jq -e '(.task.whole // false) == true or ((.task.text // "") == "")' >/dev/null 2>&1; then
    pieces_task_text "$idir"; return 0
  fi
  id="$(pieces_json "$idir" | jq -r '.task.dispatch_id // empty' 2>/dev/null)"
  rec=""; [ -z "$id" ] || rec="$(_pieces_dispatch_text "$idir" "$(printf '.id == "%s"' "$id")")"
  [ -n "$rec" ] || return 1
  printf '%s' "$rec"
}
pieces_followups_whole() {   # $1=idir → "— «text»" per message, oldest first, each whole; 1 as above
  local idir="$1" n i one id rec
  n="$(pieces_json "$idir" | jq '(.followups // []) | length' 2>/dev/null)"; case "$n" in ''|*[!0-9]*) n=0 ;; esac
  i=0
  while [ "$i" -lt "$n" ]; do
    one="$(pieces_json "$idir" | jq -c --argjson i "$i" '.followups[$i]' 2>/dev/null)"; i=$((i + 1))
    if jq -e 'has("whole")' <<<"$one" >/dev/null 2>&1; then
      rec="$(jq -r '.whole' <<<"$one")"
    else
      id="$(jq -r '.id // ""' <<<"$one")"
      rec=""; [ -z "$id" ] || rec="$(_pieces_dispatch_text "$idir" "$(printf '(.message_id // "") | ascii_downcase == ("%s" | ascii_downcase)' "$id")")"
      if [ -z "$rec" ]; then
        rec="$(jq -r '.text // ""' <<<"$one")"
        [ "$(printf '%s' "$rec" | wc -c | tr -d ' ')" -lt 690 ] || return 1
      fi
    fi
    printf '— «%s»\n' "$rec"
  done
  return 0
}

# What a follow-up's brief says about the plan, so a message that widens the task is planned when it
# arrives and not discovered missing at the end. Empty when no plan is in progress.
pieces_plan_note() {   # $1=idir
  local idir="$1" left
  pieces_in_progress "$idir" || return 0
  left="$(pieces_json "$idir" | jq -r '[.pieces[] | select(.state != "accepted" and .state != "dropped")] | if length == 0 then empty else "лишилось \(length): " + (map("«" + .title + "»") | join(", ")) end' 2>/dev/null)"
  if [ -n "$left" ]; then
    printf '🧩 У цього прогону відкритий план довгого проєкту (%s). Якщо це повідомлення додає роботу, якої в плані немає, допиши її шматками зараз — %s/piece plan "назва" … — інакше прогін закінчиться на останньому шматку плану.' "$left" "$idir"
  else
    printf '🧩 План довгого проєкту вичерпано: %s, прогін чекає твого підсумку. Якщо це повідомлення додає роботу — заплануй її шматками (%s/piece plan "назва" …) і відкрий перший; якщо ні — заяви підсумок усієї задачі.' "$(pieces_done_phrase "$idir" lower)" "$idir"
  fi
}

# "Every piece accepted" — or, when the director took some out of the task, how many were accepted
# and how many dropped: a plan of one accepted piece and two dropped ones is not "all three accepted".
pieces_done_phrase() {   # $1=idir [$2=lower] → the sentence's opening
  local a d
  a="$(pieces_json "$1" | jq '[.pieces[] | select(.state == "accepted")] | length' 2>/dev/null)"
  d="$(pieces_json "$1" | jq '[.pieces[] | select(.state == "dropped")] | length' 2>/dev/null)"
  if [ "${d:-0}" -gt 0 ] 2>/dev/null; then
    # The app reads the run's closing line by its words (RunNoteWording): this form has its own.
    if [ -n "${2:-}" ]; then printf 'шматків прийнято: %s, винесено директором: %s' "${a:-0}" "$d"
    else printf 'Усі шматки плану прийнято або винесено директором (прийнято %s, винесено %s)' "${a:-0}" "$d"; fi
  else
    if [ -n "${2:-}" ]; then printf 'усі шматки прийнято'; else printf 'Усі шматки плану прийнято'; fi
  fi
}

pieces_closing() { pieces_json "$1" | jq -c '(.closing // empty) | select((.done // false) == false)' 2>/dev/null; }
# (The plan's end begins in piece_accept_open, in the write that accepts the last piece.)
pieces_closing_asked() {   # $1=idir → the count after one more ask
  local idir="$1"
  pieces_json "$idir" | jq '.closing.asked = ((.closing.asked // 0) + 1)' | pieces_write "$idir" || return 1
  pieces_json "$idir" | jq -r '.closing.asked'
}
pieces_closing_done() { pieces_json "$1" | jq '.closing.done = true' | pieces_write "$1"; }
# Whether the director's messages widened the task while the plan was open: at the ask, or since.
pieces_closing_widened() { pieces_json "$1" | jq -e '(.closing.widened // false) or ((.followups // []) | length > 0)' >/dev/null 2>&1; }
