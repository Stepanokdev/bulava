#!/bin/bash
# Review bench, live: one real snapshot through a real gate with the REAL reviewer.
#
#   live-case.sh ENGINE_ROOT CASE_DIR OUT_DIR
#
# The replay (replay-case.sh) gives the gate answers a reviewer once wrote; a change to what the
# reviewer is asked to write cannot be measured that way. Here the code is what the reviewer read
# then: the project's repository at the last commit before the case's first review, compared with the
# last commit before its task was given. A clone of it (`git clone --shared`: the project's own
# repository is only read), the task as the human turn, the piece open then (its criteria), one reviewer
# (no team: the question is the prompt, not the team); the verifier's evidence only with LIVE_EVIDENCE. The real `codex` on PATH answers.
#
# OUT_DIR/answer.txt is what the reviewer said, OUT_DIR/gate.json what the gate did with it,
# OUT_DIR/snapshot.json which commits were read. Exit 0 when the gate decided something.
set -u
ENGINE="$(cd "$1" && pwd)"; CASE="$(cd "$2" && pwd)"; OUT="$3"
mkdir -p "$OUT"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bench-live.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Where and what: the project, the commit reviewed, the base, the task.
python3 - "$CASE/meta.json" "$OUT/snapshot.json" <<'PY' || exit 4
import json, shlex, subprocess, sys
import re
meta = json.load(open(sys.argv[1]))
cwd, task_at = None, None
norm = lambda t: re.sub(r"\s+", " ", t).strip()[:160]
# The task is the last turns a person wrote (build-cases.py); the base is the code before the first of
# them: everything they asked for is in the change.
turns = [norm(t) for t in (meta.get("task") or "").split("\n\n---\n\n") if t.strip()]
seen = {}   # each turn: its last appearance before the review (a "продовжуй" is said many times)
last_words = ""
piece = None
checks = {}


def words_of(text):
    """The words of one shell command, as the shell splits them; it ends at the shell's own &&, ||, ;, |,
    a redirect or a new line. None when it does not parse."""
    try:
        lx = shlex.shlex(text.replace("\\\n", " "), posix=True, punctuation_chars="();<>|&\n")
        lx.whitespace, lx.whitespace_split = " \t\r", True
        words = []
        for w in lx:
            if w and set(w) <= set("&|;<>()\n"):
                if w.startswith(">") and words and words[-1].isdigit():
                    words.pop()
                break
            words.append(w)
        return words
    except ValueError:
        return None


for line in open(meta["transcript"], errors="replace"):
    try:
        d = json.loads(line)
    except Exception:
        continue
    if not cwd and d.get("cwd"):
        cwd = d["cwd"]
    m = d.get("message")
    # A piece the gate accepted before this review is no longer its contract.
    if piece and d.get("type") == "user" and isinstance(m, dict) and d.get("timestamp", "") <= meta["rounds"][0]["at"]:
        c0 = m.get("content")
        t0_ = c0 if isinstance(c0, str) else " ".join((b.get("text") or (b.get("content") if isinstance(b.get("content"), str) else ""))
                                                       for b in (c0 or []) if isinstance(b, dict))
        if re.search(r"Шматок \d+ «.+?» прийнято", t0_):
            piece = None
    if d.get("type") == "user" and isinstance(m, dict) and turns and d.get("timestamp", "") <= meta["rounds"][0]["at"]:
        c = m.get("content")
        t = c if isinstance(c, str) else " ".join(b.get("text", "") for b in (c or []) if isinstance(b, dict))
        if norm(t) in turns and d.get("timestamp"):
            seen[norm(t)] = d["timestamp"]
    # What the worker said last before the review: the report the reviewer read then.
    if d.get("type") == "assistant" and isinstance(m, dict) and d.get("timestamp", "") <= meta["rounds"][0]["at"]:
        c = m.get("content")
        t = " ".join(b.get("text", "") for b in (c or []) if isinstance(b, dict) and b.get("type") == "text") \
            if isinstance(c, list) else (c or "")
        if t.strip():
            last_words = t.strip()
        # The piece open at that review (its criteria are the contract the gate held the work to), and
        # the checks the worker had registered by then (add-check; --remove takes one back).
        for b in (c if isinstance(c, list) else []):
            if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") == "Bash":
                cmd = (b.get("input") or {}).get("command") or ""
                for m3 in re.finditer(r"add-check\"?\s(.*)", cmd, re.S):
                    w3 = words_of(m3.group(1))
                    if w3 is None:
                        continue
                    if w3[:1] == ["--remove"] and len(w3) > 1:
                        checks.pop(w3[1], None)
                        continue
                    if "--" not in w3:
                        continue
                    i = w3.index("--"); head, argv = w3[:i], w3[i + 1:]
                    flags = [h for h in head if h.startswith("--")]
                    names = [h for j, h in enumerate(head) if not h.startswith("--") and not (j and head[j - 1] == "--timeout")]
                    if names and argv:
                        checks[names[-1]] = dict(criterion=names[-1], argv=argv, final="--final" in flags, at=d.get("timestamp", ""))
                m2 = re.search(r"piece\"?\s+start\b(.*)", cmd, re.S)
                if not m2:
                    continue
                words = words_of(m2.group(1))
                if words is None:
                    continue
                if "--" in words:
                    i = words.index("--")
                    crit = [w for w in words[i + 1:] if w.strip() and not w.startswith(("|", ">", "2>"))]
                    if crit:
                        piece = dict(title=(words[0] if i > 0 else "Шматок"), criteria=crit)
if seen:
    task_at = min(seen.values())
if not cwd or not meta["rounds"]:
    sys.exit(4)
git = lambda *a: subprocess.run(["git", "-C", cwd, *a], capture_output=True, text=True).stdout.strip()
top = git("rev-parse", "--show-toplevel")
if not top:
    sys.exit(4)
reviewed = git("rev-list", "-1", "--before=" + meta["rounds"][0]["at"], "HEAD")
base = git("rev-list", "-1", "--before=" + (task_at or meta["first_at"]), "HEAD")
if not reviewed or not base:
    sys.exit(4)
# A registered check is re-run on the snapshot only when it was registered for this task (an earlier
# task's check proves that task against today's environment), everything it names is in the repository
# (a path elsewhere reads today's file, not that day's) and it is not a final one (those run after a pass).
kept, skipped = [], []
for ch in checks.values():
    paths = [w for w in ch["argv"] if w.startswith("/")]
    why = ("registered for an earlier task" if task_at and ch["at"] < task_at else "final" if ch["final"] else "names a shell variable" if any("$" in w for w in ch["argv"])
           else "reads a path outside the repository" if any(not (w == top or w.startswith(top + "/"))
                                                              and not w.startswith(("/usr/", "/bin/", "/opt/homebrew/"))
                                                              for w in paths) else "")
    (skipped if why else kept).append(dict(ch, why=why) if why else ch)
json.dump(dict(case=meta["id"], repo=top, reviewed=reviewed, base=base, task_at=task_at, report=last_words[-6000:],
               piece=piece, checks=kept, checks_skipped=skipped, same=reviewed == base), open(sys.argv[2], "w"), indent=1)
PY
REPO="$(jq -r .repo "$OUT/snapshot.json")"; SHA="$(jq -r .reviewed "$OUT/snapshot.json")"; BASE="$(jq -r .base "$OUT/snapshot.json")"
[ "$SHA" != "$BASE" ] || { echo "no change between base and reviewed commit" > "$OUT/skip"; exit 3; }

PROJ="$WORK/proj"
git clone -q --shared --no-checkout "$REPO" "$PROJ" 2>/dev/null && git -C "$PROJ" checkout -q "$SHA" 2>/dev/null \
  || { echo "clone or checkout failed" > "$OUT/skip"; exit 4; }

export SUPERVISOR_STATE_DIR="$WORK/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
# shellcheck disable=SC1091
. "$ENGINE/bin/supervisor-lib.sh"
export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true
unset SUPERVISOR_REVIEW_TEAM SUPERVISOR_PROFILE ORCHESTRATOR_RUN_ID
RID="live-$(basename "$CASE")"
IDIR="$(instance_dir "$(slug_for "$PROJ")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$PROJ")" > "$IDIR/project"
printf '%s\n' "$RID" > "$IDIR/run-id"
printf '%s\n' "$BASE" > "$IDIR/base-sha"
# The piece open at that review, as the gate's contract (bin/lib/pieces.sh reads the instance's plan).
jq -e '.piece' "$OUT/snapshot.json" >/dev/null 2>&1 \
  && jq --arg b "$BASE" '{pieces:[{n:1, title:.piece.title, state:"open", criteria:.piece.criteria, base_sha:$b,
                                   started_at:"2026-12-01 12:00:00"}]}' "$OUT/snapshot.json" > "$IDIR/pieces.json"

# The verifier's evidence, the same for both engines (LIVE_EVIDENCE=<dir>): LIVE_EVIDENCE_ONLY=1 runs the
# real verifier of ENGINE on the snapshot once, at most LIVE_VERIFY_SECS, and keeps what it wrote; a
# review run then reads that evidence through a stand-in verify.sh in a copy of the engine.
CASE_ID="$(basename "$CASE")"; VERIFIER=0
if [ -n "${LIVE_EVIDENCE:-}" ] && [ "${LIVE_EVIDENCE_ONLY:-0}" = 1 ]; then
  ED="$LIVE_EVIDENCE/$CASE_ID"; rm -rf "$ED"; mkdir -p "$ED"
  # The checks the worker had registered, on the snapshot; the project's installed dependencies
  # (untracked, so not in the clone) are borrowed from the project folder, and the snapshot's own code
  # comes first on the Python path (an editable install points at the project folder, not the clone).
  jq -c --arg top "$REPO" --arg proj "$PROJ" '.checks[]? | {criterion, argv:([.argv[] | if startswith($top) then $proj + .[($top|length):] else . end]
         | if (.[0] | startswith("/") | not) and (.[0] | contains("/")) then [$proj + "/" + .[0]] + .[1:] else . end),
       cwd:$proj, run_id:"live"}' "$OUT/snapshot.json" > "$IDIR/checks.jsonl"
  for d in .venv venv node_modules; do
    [ -e "$REPO/$d" ] && [ ! -e "$PROJ/$d" ] && ln -s "$REPO/$d" "$PROJ/$d"
  done
  t0=$(date +%s)
  # A repository whose verifier must not run here (it launches an app on this Mac, say): the same
  # "not run" for both engines, with the reason.
  case ":${LIVE_VERIFY_SKIP_REPOS:-}:" in *":$REPO:"*)
    jq -n '{overall_status:"inconclusive", criteria:[], note:"the verifier was not run for this repository in the bench"}' > "$ED/evidence.json"
    echo 0 > "$ED/secs"; exit 0 ;;
  esac
  perl -e '$s = shift; $p = fork; if (!$p) { setpgrp(0, 0); exec @ARGV; exit 127 }
           local $SIG{ALRM} = sub { kill "TERM", -$p; sleep 5; kill "KILL", -$p; print STDERR "verifier stopped after ${s}s\n" };
           alarm $s; waitpid($p, 0); exit($? >> 8)' "${LIVE_VERIFY_SECS:-600}" \
    env PYTHONPATH="$PROJ/src:$PROJ${PYTHONPATH:+:$PYTHONPATH}" \
    "$ENGINE/bin/verify.sh" "$PROJ" live "$IDIR" "$BASE" > "$ED/verify.out" 2> "$ED/verify.err"
  echo "$(( $(date +%s) - t0 ))" > "$ED/secs"
  if [ -s "$IDIR/evidence/live/evidence.json" ]; then
    cp -R "$IDIR/evidence/live/." "$ED/"
    # The logs moved with it: the evidence names them where they are now.
    python3 - "$ED/evidence.json" "$IDIR/evidence/live" "$ED" <<'PY'
import sys
p, old, new = sys.argv[1:]
t = open(p).read()
open(p, "w").write(t.replace(old, new))
PY
  else
    jq -n --arg why "$(tail -c 400 "$ED/verify.err")" '{overall_status:"inconclusive", criteria:[], note:("the verifier wrote no evidence: " + $why)}' > "$ED/evidence.json"
  fi
  exit 0
fi
if [ -n "${LIVE_EVIDENCE:-}" ] && [ -s "$LIVE_EVIDENCE/$CASE_ID/evidence.json" ]; then
  cp -R "$ENGINE" "$WORK/engine"; ENGINE="$WORK/engine"; VERIFIER=1
  printf '#!/bin/bash\nprintf "%%s\\n" "%s"\n' "$LIVE_EVIDENCE/$CASE_ID/evidence.json" > "$ENGINE/bin/verify.sh"
fi
date +%s > "$IDIR/started-at"
# The worker's own last words before that review, as its report and its declared summary: with a bare
# "Готово." both reviewers spent the round on the missing report instead of the code.
REPORT="$(jq -r '.report // ""' "$OUT/snapshot.json")"; [ -n "$REPORT" ] || REPORT="Готово."
jq -nc --arg r "$RID" --arg s "$REPORT" '{result:"succeeded_changes", summary:($s | .[0:1500]), run_id:$r, ts:"2026-12-01 12:00"}' > "$IDIR/outcome.json"
TASK="$(jq -r '.task // ""' "$CASE/meta.json")"; [ -n "$TASK" ] || TASK="Зроби задачу."
TR="$WORK/transcript.jsonl"
# The last turns a person wrote (build-cases.py joins them with a rule), each a turn of its own, as the
# gate's RECENT HUMAN TURNS read them.
python3 - "$TASK" > "$TR" <<'PY'
import json, sys
for t in sys.argv[1].split("\n\n---\n\n"):
    if t.strip():
        print(json.dumps({"type": "user", "message": {"role": "user", "content": t}}, ensure_ascii=False))
PY
jq -nc --arg t "$REPORT" '{type:"assistant",message:{role:"assistant",content:[{type:"text",text:$t}]}}' >> "$TR"

t0=$(date +%s)
out="$(printf '{"session_id":"live","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$TR" "$PROJ" \
   | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED="$VERIFIER" SUPERVISOR_REVIEW_TEAM= "$ENGINE/hooks/review-gate.sh" 2>"$OUT/gate.err")"
grc=$?
done_v="$(cat "$IDIR/done" 2>/dev/null)"
cp "$IDIR/reports/review.json" "$OUT/review.json" 2>/dev/null || true
# What the reviewer said, whole: the review record (the worker is sent it without the advice), or the
# text sent back when an engine writes no record for a round that goes back.
jq -r '.findings // empty' "$OUT/review.json" 2>/dev/null > "$OUT/answer.txt"
if ! grep -qE '^[[:space:]*]*VERDICT:' "$OUT/answer.txt" 2>/dev/null; then
  printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null > "$OUT/answer.txt"
fi
jq -n --argjson rc "$grc" --arg out "$out" --arg done "$done_v" --argjson secs "$(( $(date +%s) - t0 ))" \
  '{rc:$rc, decision:(if ($out | test("\"decision\"")) then "sent_back" else ($done | if . == "" then "none" else . end) end),
    reason:(try ($out | fromjson | .reason) catch ""), done:$done, secs:$secs}' > "$OUT/gate.json"
[ "$grc" = 0 ] && { [ -n "$done_v" ] || printf '%s' "$out" | grep -q '"decision"'; }
