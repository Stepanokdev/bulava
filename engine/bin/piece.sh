#!/bin/bash
#
# A long project, one piece at a time (bin/lib/pieces.sh has the why).
#
# USAGE
#   piece plan "Вхід: email, пароль, помилки" "Стрічка: картки, оновлення" …
#       Add pieces to the plan, in the order they are to be built: what the next one stands on
#       comes first. Titles already in the plan are skipped. Re-planning later is fine.
#   piece start ["назва"] -- "критерій 1" "критерій 2" …
#       Open a piece: the next planned one, or the one named (added if it is not in the plan).
#       Its criteria are what the review will hold it to, so write what a person must SEE — each
#       one checkable, 3 to 10 of them. Refused while another piece is open. When the project has a
#       specification, the review holds the piece to it as well: criteria cannot water it down.
#   piece status
#       The plan: ✓ accepted, ▶ open, · later.
#   piece resume
#       Bring back the plan the engine set aside when a message was taken for a new task — every
#       piece as it was, with its own base and criteria — and go on with it.
#   piece drop "назва" --by <id повідомлення>
#       Take a planned piece out of the plan because the director took it out of the task: only a
#       planned piece (an open one is finished or reviewed, an accepted one stays), and only on the
#       word of one of his messages received during the plan — its id, as `piece status` lists them.
#       The piece shows as dropped with his words; when no planned piece is left the plan ends as
#       usual: hold the result against the task and declare it.
#
#   Nothing here accepts a piece. The review does, when it passes the open piece; then it sends
#   you to the next one.
set -u
SELF="${BASH_SOURCE[0]}"; while [ -L "$SELF" ]; do d="$(cd -P "$(dirname "$SELF")" && pwd)"; SELF="$(readlink "$SELF")"; case "$SELF" in /*) ;; *) SELF="$d/$SELF";; esac; done
BIN_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"; . "$BIN_DIR/supervisor-lib.sh"; . "$BIN_DIR/lib/pieces.sh"
usage() { sed -n '/^# USAGE/,/^set -u/p' "$SELF" | sed 's/^# \{0,1\}//; $d'; }

op="${1:-}"
case "$op" in
  plan|start|status|resume|drop) shift ;;
  ""|-h|--help) usage; [ -n "$op" ]; exit $? ;;
  *) echo "piece: невідома дія «${op}» (plan, start, status, resume або drop)" >&2; exit 2 ;;
esac

# The run this process belongs to — the same lookup `add-check` makes.
scope="$(worker_scope "$PWD")"
if [ "${scope%%:*}" = instance ]; then
  IDIR="$(instance_dir "${scope#instance:}")"
elif [ ! -d "${IDIR:-}" ]; then
  if [ -n "${ORCHESTRATOR_RUN_ID:-}" ]; then
    echo "❌ нічого не записано — прогін $ORCHESTRATOR_RUN_ID більше не існує" >&2; exit 1
  fi
  IDIR="$(instance_dir "$(slug_for "$PWD")")"
fi
[ -d "$IDIR" ] || { echo "❌ нема теки прогону — запусти через night-shift" >&2; exit 1; }

case "$op" in
status)
  if ! pieces_present "$IDIR"; then
    aside="$(ls -t "$IDIR"/dispatches/*.pieces.json 2>/dev/null | head -1)"
    if [ -n "$aside" ]; then
      echo "плану зараз немає — відкладено попередній:"
      jq -r '.pieces[] | (if .state == "accepted" then "  ✓ " elif .state == "open" then "  ▶ " elif .state == "dropped" then "  ✗ " else "  · " end) + "\(.n). \(.title)"' "$aside" 2>/dev/null
      echo "повернути: piece resume"
    else
      echo "плану ще немає: piece plan \"…\" \"…\""
    fi
    exit 0
  fi
  pieces_ladder "$IDIR"
  # His messages during the plan, with the id `piece drop --by` takes.
  if pieces_json "$IDIR" | jq -e '(.followups // []) | length > 0' >/dev/null 2>&1; then
    echo "повідомлення директора під час плану:"
    pieces_json "$IDIR" | jq -r '.followups[] | "  [\(.id)] «\(.text)»"' 2>/dev/null
  fi
  exit 0 ;;

drop)
  title="${1:-}"; [ -n "$title" ] && shift
  by=""
  while [ "$#" -gt 0 ]; do
    case "$1" in --by) by="${2:-}"; if [ "$#" -ge 2 ]; then shift 2; else shift; fi ;; *) echo "❌ незрозуміле «$1»: piece drop \"назва\" --by <id повідомлення>" >&2; exit 2 ;; esac
  done
  [ -n "$title" ] || { echo "❌ назви шматок: piece drop \"назва\" --by <id повідомлення>" >&2; exit 2; }
  st="$(pieces_json "$IDIR" | jq -r --arg t "$title" 'first(.pieces[] | select(.title == $t) | .state) // empty' 2>/dev/null)"
  case "$st" in
    "") echo "❌ у плані немає шматка «${title}»" >&2; pieces_ladder "$IDIR" >&2; exit 2 ;;
    open) echo "❌ «${title}» уже у роботі: відкритий шматок не знімається — доведи його й заяви результат, або напиши директору" >&2; exit 2 ;;
    accepted) echo "❌ «${title}» уже прийнятий рев'ю — знімати нічого" >&2; exit 2 ;;
    dropped) echo "«${title}» уже винесено"; exit 0 ;;
  esac
  # Only his word takes a piece out: one of his messages delivered while the plan was in progress.
  quote="$( [ -n "$by" ] && pieces_json "$IDIR" | jq -r --arg id "$by" 'first(.followups[]? | select(.id == $id) | .text) // empty' 2>/dev/null)"
  if [ -z "$quote" ]; then
    if [ -n "$by" ]; then echo "❌ повідомлення директора з id «${by}» під час цього плану не було." >&2
    else echo "❌ шматок знімається лише рішенням директора: назви його повідомлення — piece drop \"${title}\" --by <id>." >&2; fi
    if pieces_json "$IDIR" | jq -e '(.followups // []) | length > 0' >/dev/null 2>&1; then
      echo "його повідомлення під час плану:" >&2
      pieces_json "$IDIR" | jq -r '.followups[] | "  [\(.id)] «\(.text)»"' >&2 2>/dev/null
    else
      echo "під час плану директор нічого не писав. Якщо шматок справді зайвий — спитай його (report-finding blocker)." >&2
    fi
    exit 2
  fi
  proj="$(cat "$IDIR/project" 2>/dev/null || printf '%s' "$PWD")"
  # The plan's end compares the tree with the one the last review read: work after the last accepted
  # piece is reviewed before the run closes (the gate's plan_tail). Dropping a piece reviews nothing,
  # so the tree is recorded as reviewed only when it IS the last accepted piece's commit, clean, in a
  # run of one repository; otherwise none is, and whatever came after goes through the review.
  last="$(pieces_json "$IDIR" | jq -r '[.pieces[] | select(.state == "accepted") | .reviewed_sha // empty] | last // empty')"
  tree=""
  if [ -n "$last" ] && [ "$(git -C "$proj" rev-parse HEAD 2>/dev/null)" = "$last" ] \
     && [ -z "$(git -C "$proj" status --porcelain 2>/dev/null)" ] && [ ! -s "$IDIR/extra-repos" ]; then
    tree="$(pieces_tree_print "$IDIR" "$proj")"
  fi
  pieces_json "$IDIR" | jq --arg t "$title" --arg by "$by" --arg q "$(printf '%s' "$quote" | clip_utf8 300)" --arg ts "$(date '+%F %T')" \
       --arg tree "$tree" --arg oc "$(piece_declaration_print "$IDIR")" '
      .pieces |= map(if .title == $t then .state = "dropped" | .dropped_by = $by | .dropped_quote = $q | .dropped_at = $ts else . end)
      # Nothing planned or open is left: the plan ends as when its last piece is accepted. A
      # declaration made before this is the plan'"'"'s, not the whole task'"'"'s (piece_outcome).
      | if any(.pieces[]; .state != "accepted" and .state != "dropped") or ((.closing // null) != null) then .
        else .closing = {asked: 1, state: $tree, widened: true, at: $ts, piece_outcome: $oc} end' \
    | pieces_write "$IDIR" || { echo "❌ не зміг записати план" >&2; exit 1; }
  echo "«${title}» винесено з плану за рішенням директора [${by}]."
  pieces_ladder "$IDIR"
  if [ -z "$(piece_next_planned_title "$IDIR")" ] && [ -z "$(piece_open "$IDIR")" ]; then
    echo "запланованих шматків більше немає: звір результат із задачею (з урахуванням його рішення) і заяви його — report-outcome."
  fi
  exit 0 ;;

resume)
  # A plan that is finished — every piece accepted or dropped, its end closed — holds nothing: it is
  # kept beside the dispatches (not where a resume looks) and the plan set aside comes back. It held
  # the place on 21 Dec: Busy Chat's closed plan stood between the director and the plan he asked
  # to go back to.
  if pieces_present "$IDIR" && jq -e '([.pieces[] | select(.state != "accepted" and .state != "dropped")] | length) == 0
        and (.closing.done // false) == true' "$(pieces_file "$IDIR")" >/dev/null 2>&1 \
     && jq -e '.file // empty' "$IDIR/pieces-set-aside.json" >/dev/null 2>&1; then
    _done_to="$IDIR/dispatches/$(jq -r '.id // "previous"' "$IDIR/dispatch.json" 2>/dev/null).finished-plan.json"
    mkdir -p "$IDIR/dispatches" 2>/dev/null
    mv -f "$(pieces_file "$IDIR")" "$_done_to" && echo "завершений план прибрано ($(basename "$_done_to")) — він нічого не тримає."
  fi
  if pieces_present "$IDIR"; then echo "план і так на місці:"; pieces_ladder "$IDIR"; exit 0; fi
  from="$(pieces_resume "$IDIR")" || { echo "❌ відкладеного плану немає — нічого повертати" >&2; exit 1; }
  echo "план повернуто (з $(basename "$from")):"
  pieces_ladder "$IDIR"
  # The checks registered for the plan's task were set aside with it (pipeline.sh): the plan's end
  # is judged by them, so they come back with it.
  _own="$(pieces_foreign "$IDIR")"
  _cur="$(jq -r '.id // empty' "$IDIR/dispatch.json" 2>/dev/null)"
  if [ -n "$_own" ] && [ -n "$_cur" ] && [ "$_own" != "$_cur" ] && [ ! -s "$IDIR/dispatches/$_own.checks.jsonl" ]; then
    # The plan's task registered none: the checks of the task in hand are not the plan's either.
    if [ -s "$IDIR/checks.jsonl" ] && mv -f "$IDIR/checks.jsonl" "$IDIR/dispatches/$_cur.checks.jsonl" 2>/dev/null; then
      jq -nc --arg d "$_cur" --arg f "$IDIR/dispatches/$_cur.checks.jsonl" '{dispatch_id:$d, file:$f}' > "$IDIR/checks-set-aside.json" 2>/dev/null
      echo "перевірки задачі, що прийшла після цього плану, відкладено — вони не його (add-check --list)."
    fi
  elif [ -n "$_own" ] && [ -n "$_cur" ] && [ "$_own" != "$_cur" ]; then
    # Swapped, not added: the checks of the task in hand are kept under its id (add-check --list
    # names them, --restore brings one back), and the plan's are the ones in force. One rename puts
    # the plan's in place, so there is no moment with none: if it fails, the checks in force stay as
    # they were and the plan's stay where add-check --restore-all finds them.
    _mine="$IDIR/dispatches/$_cur.checks.jsonl"; _kept=1
    if [ -s "$IDIR/checks.jsonl" ]; then cp -f "$IDIR/checks.jsonl" "$_mine" 2>/dev/null || _kept=0; fi
    if [ "$_kept" = 1 ] && mv -f "$IDIR/dispatches/$_own.checks.jsonl" "$IDIR/checks.jsonl" 2>/dev/null; then
      if [ -s "$_mine" ]; then
        jq -nc --arg d "$_cur" --arg f "$_mine" '{dispatch_id:$d, file:$f}' > "$IDIR/checks-set-aside.json" 2>/dev/null
      else
        rm -f "$IDIR/checks-set-aside.json" 2>/dev/null
      fi
      echo "перевірки, зареєстровані для задачі цього плану, знову чинні (add-check --list)."
    else
      rm -f "$_mine" 2>/dev/null
      echo "⚠️ перевірки задачі цього плану повернути не вдалося — чинні лишились ті, що були. Поверни їх сам: add-check --restore-all" >&2
    fi
  fi
  # The run has an open plan again: a verdict that settled the task in between is that task's
  # (kept as dispatches/<id>.done), not a reason to let the next stop through unread.
  rm -f "$IDIR/done" "$IDIR/done-digest" 2>/dev/null
  open="$(piece_open "$IDIR")"
  if [ -n "$open" ]; then
    echo "у роботі шматок $(jq -r .n <<<"$open") «$(jq -r .title <<<"$open")» від $(jq -r '.base_sha[0:9]' <<<"$open") — доведи його й заяви результат."
  elif [ -n "$(piece_next_planned_title "$IDIR")" ]; then
    echo "далі: piece start -- \"критерій\" … («$(piece_next_planned_title "$IDIR")»)"
  fi
  exit 0 ;;

plan)
  [ "$#" -gt 0 ] || { echo "❌ назви шматків: piece plan \"перший\" \"другий\" …" >&2; exit 2; }
  titles="$(python3 -c 'import json,sys; print(json.dumps([t.strip() for t in sys.argv[1:] if t.strip()]))' "$@")" \
    || { echo "❌ не зміг прочитати назви" >&2; exit 1; }
  pieces_json "$IDIR" | jq --argjson t "$titles" '
      .pieces as $p
      | reduce $t[] as $title (.;
          if any(.pieces[]; .title == $title) then .
          else .pieces += [{n: ((.pieces | map(.n) | max // 0) + 1), title: $title, state: "planned", criteria: []}]
          end)
      # More pieces after the last one was accepted: the plan goes on, its end is not being settled.
      | if any(.pieces[]; .state != "accepted" and .state != "dropped") then del(.closing) else . end' | pieces_task_stamp "$IDIR" | pieces_write "$IDIR" || { echo "❌ не зміг записати план" >&2; exit 1; }
  pieces_ladder "$IDIR"
  exit 0 ;;

start)
  title=""
  if [ "${1:-}" != "--" ] && [ "$#" -gt 0 ]; then title="$1"; shift; fi
  [ "${1:-}" = "--" ] || { echo "❌ після назви потрібен -- і критерії: piece start \"назва\" -- \"критерій\" …" >&2; exit 2; }
  shift
  [ "$#" -ge 1 ] || { echo "❌ шматок без критеріїв не відкриваю: що має побачити людина, коли він готовий?" >&2; exit 2; }
  [ "$#" -le 10 ] || { echo "❌ більше 10 критеріїв — це не один шматок. Розбий його: piece plan \"…\" \"…\"" >&2; exit 2; }
  open="$(piece_open "$IDIR")"
  if [ -n "$open" ]; then
    echo "❌ шматок $(jq -r .n <<<"$open") «$(jq -r .title <<<"$open")» ще не прийнятий рев'ю. Доведи його до кінця й заяви результат — наступний відкриється після приймання." >&2
    exit 2
  fi
  [ -n "$title" ] || title="$(piece_next_planned_title "$IDIR")"
  [ -n "$title" ] || { echo "❌ у плані нічого не лишилось — назви шматок: piece start \"назва\" -- …" >&2; exit 2; }
  proj="$(cat "$IDIR/project" 2>/dev/null || printf '%s' "$PWD")"
  # A real commit or nothing: in a repository with no commits `rev-parse HEAD` prints the word HEAD,
  # and a piece stored with that "base" can never be accepted (supervisor-lib.sh, resolve_base_sha).
  # Refused before anything is written, so the plan stays as it was.
  base="$(resolve_base_sha "$proj")"
  [ -n "$base" ] || { echo "❌ у $proj ще нема жодного git-коміту, а шматок міряється від коміту. Закоміть те, що вже є (git add -A && git commit -m \"початок\"), і відкрий шматок знову." >&2; exit 1; }
  crit="$(python3 -c 'import json,sys; print(json.dumps([c.strip() for c in sys.argv[1:] if c.strip()]))' "$@")" \
    || { echo "❌ не зміг прочитати критерії" >&2; exit 1; }
  if pieces_json "$IDIR" | jq -e --arg t "$title" 'any(.pieces[]; .title == $t and .state == "dropped")' >/dev/null 2>&1; then
    echo "❌ «${title}» директор виніс із задачі ($(pieces_json "$IDIR" | jq -r --arg t "$title" 'first(.pieces[] | select(.title == $t)) | "[\(.dropped_by)] «\(.dropped_quote)»"')). Якщо він повернув цю роботу — назви її новим шматком: piece plan \"нова назва\"" >&2
    exit 2
  fi
  if pieces_json "$IDIR" | jq -e --arg t "$title" 'any(.pieces[]; .title == $t and .state == "accepted")' >/dev/null 2>&1; then
    echo "❌ «${title}» уже прийнятий. Якщо в ньому знайшовся дефект — назви новий шматок, наприклад «$title: виправити …»" >&2
    exit 2
  fi
  pieces_json "$IDIR" | jq --arg t "$title" --argjson c "$crit" --arg b "$base" --arg ts "$(date '+%F %T')" '
      (if any(.pieces[]; .title == $t) then .
       else .pieces += [{n: ((.pieces | map(.n) | max // 0) + 1), title: $t, state: "planned", criteria: []}] end)
      | .pieces |= map(if .title == $t then .state = "open" | .criteria = $c | .base_sha = $b | .started_at = $ts else . end)
      | del(.closing)' \
    | pieces_write "$IDIR" || { echo "❌ не зміг відкрити шматок" >&2; exit 1; }
  p="$(piece_open "$IDIR")"
  echo "відкрив шматок $(jq -r .n <<<"$p") «${title}» від ${base:0:9}. Рев'ю оцінить його за цими критеріями й лише його diff:"
  jq -r '.criteria | to_entries[] | "  P\(.key + 1). \(.value)"' <<<"$p"
  note="$(piece_spec_note "$IDIR" "$proj")"
  [ -n "$note" ] && printf '\n%s\n' "$note"
  exit 0 ;;
esac
