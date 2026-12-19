#!/usr/bin/env python3
"""Review bench: build replay cases from real worker sessions.

Every review round the gate sent back to a worker is in the worker's Claude Code transcript as
"Stop hook feedback": the gate's header, the reviewer's answer, and what the gate appended (the open
list, the closing instruction). A case is one gate run: the rounds of one session numbered upwards
from 1. For each round the case keeps what the REVIEWER said, separated from the gate's wrapper, and
for a team's first reading the answer of each member, split back out of the merged text — a fake
Codex then gives the real gate exactly those answers (bench/replay-case.sh).

Rounds the gate wrote itself (final checks, the verifier override) are not a reviewer's answer: the
case stops before them.

  build-cases.py OUT_DIR [--projects ~/.claude/projects] [--since 2026-10-01] [--until 2026-12-17T23:59:59Z]
                 [--judged findings-judged.json --sample findings-sample.json]

Writes OUT_DIR/<case>/meta.json and OUT_DIR/<case>/round-<k>/{single,contract,security,state}.txt.
The cases hold real task text and code: keep OUT_DIR out of any repository.
"""
import argparse, glob, hashlib, json, os, re, sys
from datetime import datetime

TITLES = {"Contract and business logic": "contract", "Security and data integrity": "security",
          "State transitions and integrations": "state", "Business rules and negative scenarios": "negative",
          "Compatibility with existing data": "legacy", "What the person gets": "outcome", "General": "general"}
ROUND = re.compile(r"\((?:раунд|round)\s*(\d+)")
ITER = re.compile(r"ітерація виправлень\s*(\d+)")
SECTION = re.compile(r"^— (.+?): ([A-Z/]+) —\s*$", re.M)
TAILS = ("\nSTILL OPEN FROM THE REVIEW", "\nВиправ усі пункти", "\nFix every item", "\nFix all items")
ITEM = re.compile(r"^\s*\d+[.)]\s*`?\[([a-z_]+)\]`?", re.M)


def text_of(content):
    if isinstance(content, str):
        return content
    out = []
    for b in content or []:
        if isinstance(b, dict) and b.get("type") == "text":
            out.append(b.get("text", ""))
    return "\n".join(out)


def machine_kind(fb):
    """What the gate wrote itself in one Stop feedback, or None when it carries a reviewer's answer."""
    if "[FINAL CHECKS]" in fb or "Фінальні перевірки (add-check --final)" in fb:
        return "final-checks"
    if "[VERIFIER OVERRIDE]" in fb:
        return "verifier-override"
    return None


def reviewer_part(fb):
    """The reviewer's answer inside one Stop feedback, or None for a round the gate wrote itself."""
    if machine_kind(fb):
        return None
    i = fb.find("STATE:")
    if i < 0:
        return None
    body = fb[i:]
    cut = len(body)
    for t in TAILS:
        j = body.find(t)
        if 0 <= j < cut:
            cut = j
    return body[:cut].rstrip() + "\n"


def split_team(answer):
    """{role: answer} of a merged team answer; {} when the answer is not a team's."""
    if "REVIEW TEAM:" not in answer:
        return {}
    marks = list(SECTION.finditer(answer))
    out = {}
    for n, m in enumerate(marks):
        role = TITLES.get(m.group(1).strip())
        if not role:
            continue
        end = marks[n + 1].start() if n + 1 < len(marks) else len(answer)
        body = answer[m.end():end].strip("\n")
        verdict = m.group(2)
        if verdict in ("PASS", "FAIL"):
            head = "STATE: COMPLETE\nVERDICT: %s\n" % verdict
        else:
            head = "STATE: %s\nVERDICT: N/A\n" % verdict
        out[role] = head + ("\n" + body if body.strip() else "") + "\n"
    return out


def sessions(projects, since):
    for f in glob.glob(os.path.join(projects, "*", "*.jsonl")):
        if datetime.fromtimestamp(os.path.getmtime(f)).strftime("%Y-%m-%d") < since:
            continue
        yield f


# Turns the session itself put in the user's place: a picture's size, a skill's own text, a note about a
# usage limit, a tag. None of them is what the person asked for. A summary that continues a session
# that ran out of context carries the task only second-hand: kept, but only when nothing else is there.
NOT_ASKED = ("[Image", "Base directory for this skill", "[Earlier usage-limit", "Caveat:", "[Request interrupted",
             "<command-", "<local-command", "<system-reminder", "<task-notification", "<bash-",
             "Продовжуй роботу над поточною задачею",    # the engine's own resume of a session
             "Codex знову доступний",                    # the engine's own resume after Codex's limit
             "(Re-invocation of", "[Usage limit")
SUMMARY = "This session is being continued from a previous conversation"


def asked(t):
    """'person' for a turn a person wrote (a pasted block of the app's included), 'summary' for a
    continuation summary, None for what the session put there itself."""
    s = t.strip()
    if s.startswith(SUMMARY):
        return "summary"
    if s.startswith("<pasted_content"):
        return "person"
    if not s or s.startswith(NOT_ASKED) or s.startswith("<") or len(s) <= 20 or "Stop hook" in s[:40]:
        return None
    return "person"


TASK_LIMIT = 12000


def whole_turns(turns, limit=TASK_LIMIT):
    """The turns joined by a rule, newest kept: an older turn that does not fit is left out whole —
    a turn cut in the middle would read as something the person said."""
    kept, size = [], 0
    for t in reversed(turns):
        if kept and size + len(t) > limit:
            break
        kept.insert(0, t); size += len(t) + 7
    return "\n\n---\n\n".join(kept)


def scan(f):
    """[(timestamp, feedback text, the task before it)] of one transcript: the last turn a person wrote
    before the feedback, or the continuation summary when no such turn is there."""
    out, turns, summary = [], [], ""
    with open(f, errors="replace") as fh:
        for line in fh:
            if '"user"' not in line:
                continue
            try:
                d = json.loads(line)
            except Exception:
                continue
            if d.get("type") != "user":
                continue
            m = d.get("message")
            if not isinstance(m, dict):
                continue
            t = text_of(m.get("content"))
            if not t:
                continue
            if t.startswith("Stop hook feedback"):
                if "НЕ приймає" in t or "VERDICT: FAIL" in t or "не прийняло" in t or "[FINAL CHECKS]" in t:
                    # The last three turns a person wrote, oldest first, as the gate shows the reviewer
                    # its recent human turns: "продовжуй" is a request only beside the one it continues.
                    task = whole_turns(turns[-3:]) if turns else summary
                    out.append((d.get("timestamp") or "", t, task))
            else:
                kind = asked(t)
                if kind == "person":
                    turns.append(t)
                elif kind == "summary":
                    summary = t
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--projects", default=os.path.expanduser("~/.claude/projects"))
    ap.add_argument("--since", default="2026-10-01")
    # The corpus as it stood at a moment: feedback written after it is left out, so a session that went
    # on since does not change a case the results were taken on.
    ap.add_argument("--until", default="")
    ap.add_argument("--judged")
    ap.add_argument("--sample")
    a = ap.parse_args()
    labels = []
    if a.judged and a.sample:
        sample = {s["sid"]: s for s in json.load(open(a.sample))}
        for j in json.load(open(a.judged)):
            s = sample.get(j["sid"])
            if s:
                labels.append(dict(sid=j["sid"], snippet=s["text"][:80], category=j["category"],
                                   blocker=j["blocker_worthy"] in (True, "yes")))
    os.makedirs(a.out, exist_ok=True)
    n_cases = n_rounds = n_machine = 0
    for f in sessions(a.projects, a.since):
        fbs = scan(f)
        if a.until:
            fbs = [x for x in fbs if x[0] and x[0] <= a.until]
        if not fbs:
            continue
        chains, cur = [], []
        for ts, fb, task in fbs:
            m = ROUND.search(fb) or ITER.search(fb)
            k = int(m.group(1)) if m else 0
            # A round with no number (the gate's own final checks) belongs to the run it ends.
            if cur and k and (k == 1 or k <= cur[-1][0]):
                chains.append(cur)
                cur = []
            cur.append((k, ts, fb, task))
        if cur:
            chains.append(cur)
        for ch in chains:
            cid = hashlib.sha1((f + ch[0][1]).encode()).hexdigest()[:12]
            d = os.path.join(a.out, cid)
            rounds, cut = [], None
            for i, (k, ts, fb, task) in enumerate(ch, 1):
                ans = reviewer_part(fb)
                if ans is None:
                    # A round the gate wrote: the replay stops before it, and the case says where and why.
                    n_machine += 1
                    cut = dict(at=i, recorded_round=k, kind=machine_kind(fb) or "no-answer", ts=ts)
                    break
                rd = os.path.join(d, "round-%d" % i)
                os.makedirs(rd, exist_ok=True)
                with open(os.path.join(rd, "single.txt"), "w") as fh:
                    fh.write(ans)
                team = split_team(ans)
                for role, t in team.items():
                    with open(os.path.join(rd, role + ".txt"), "w") as fh:
                        fh.write(t)
                items = [dict(tag=t) for t in ITEM.findall(ans)]
                found = [l["sid"] for l in labels if l["snippet"][:60] and l["snippet"][:60] in fb]
                rounds.append(dict(n=i, recorded_round=k, at=ts, team=sorted(team), items=len(items),
                                   scoped="ітерація виправлень" in fb,
                                   fixcheck=bool(re.search(r"^\s*[TN]\d+\s*:", ans, re.M)),
                                   data_loss=len(re.findall(r"REACH:\s*data-loss", ans)), judged=found))
                n_rounds += 1
            os.makedirs(d, exist_ok=True)
            meta = dict(id=cid, transcript=f, project=os.path.basename(os.path.dirname(f)), task=ch[0][3],
                        first_at=ch[0][1], rounds=rounds, cut=cut,
                        labels=[l for l in labels if any(l["sid"] in r["judged"] for r in rounds)])
            with open(os.path.join(d, "meta.json"), "w") as fh:
                json.dump(meta, fh, ensure_ascii=False, indent=1)
            n_cases += 1
    print("%d cases, %d reviewer rounds, %d cases cut at a round the gate wrote" % (n_cases, n_rounds, n_machine))


if __name__ == "__main__":
    sys.exit(main())
