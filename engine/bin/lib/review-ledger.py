#!/usr/bin/env python3
"""The list of open defects a review team handed back, kept with stable ids across fix rounds.

  review-ledger.py init  <ledger> <review-file> [<snapshot-json>] [one]
                                                    the blocking findings → T1..Tn; "one" = they come
                                                    from one reviewer's list, already distinct
  review-ledger.py apply <ledger> <review-file> [<snapshot-json>]  one fix-check answer; prints JSON
  review-ledger.py open  <ledger>                                   the open items, one per line
  review-ledger.py count <ledger>                                   how many are open
  review-ledger.py grouped <ledger>                                 1 once duplicates were checked, else 0
  review-ledger.py attempt <ledger> <run id>                        a new attempt of the task: its no-progress
                                                                    count starts again, the open items stay
  review-ledger.py reach <review-file>                              the answer with every blocking item whose
                                                                    REACH is rare re-tagged [related_improvement]
  review-ledger.py spec  <review-file> [<decisions-json-file>]      the answer with every [spec_conflict] that
                                                                    does not stop the work re-tagged (see SPEC)
  review-ledger.py spec-group <items-file>                          the gate's question items, one per dispute
Exit 3 when the ledger cannot be read or written: the caller must not pass on it.

Why a ledger and not the last round's list. Progress used to be "fewer [repeat]s than the last
round's numbered lines", and the last round's lines were whatever the reviewer printed: the team's
three lists one under another, so one defect described by two members counted twice, and a single
[repeat] for it read as progress. A defect the next reviewer did not mention fell off the list.

Here every blocking defect has an id from the moment it is found. A fix-check answer reports each
open id as FIXED or OPEN; an id it does not mention stays open. Progress is an id closed — two ids
for one defect close together or not at all, so duplicates cannot fake it. New blocking defects the
answer lists (numbered, as before) join as N1, N2, ...

One defect the team described twice gets two ids at first. The first fix check is asked to name
them ("T2: SAME AS T1" lines and "DUPLICATES: NAMED", or "DUPLICATES: NONE"); from then on T2
follows T1: it is not counted on its own, and the defect closes once. Until an answer has done that
("grouped") nothing closes and the stall counts on: "T1: FIXED" with "T2: OPEN" may be one defect
still open, and the next fix check sees both descriptions again. A SAME AS onto an unknown or a
closed id groups nothing. Statuses that disagree for one id (FIXED and OPEN
both), or an OPEN said of any description of a defect, read as OPEN. [scope_violation]
is never a ledger item: the gate quarantines it on its own path.

REACH. Every blocking item is asked for one: ordinary (a person meets it on the ordinary path of this
task, or a written criterion is plainly unmet), data-loss, or rare. A rare one is advisory whatever its
tag. The proportion rule used to be a sentence in the prompt, and on a server (Nov 2026) the
reviewer kept tagging rare combinations [regression_from_patch]: "a caller that catches AccessError and
continues", "a recordset of another model". Each blocked, the worker wrote one more guard, and the
next round found a rare hole in that. A line the gate can read is something the gate can enforce; an
item with no REACH still blocks, as before.

SPEC. A [spec_conflict] disputes what the task decided, and it parks the whole run with a question
for the task's author. On a server (Nov 2026) one task was parked twice on one topic: the author
answered the first question (125 characters a part, no joined check), and the next round one reviewer
of three quoted that very answer and disputed it again for a legacy surname of more than 129
characters, while another reviewer called the same point covered by the author's decision. So a
[spec_conflict] is advisory ([related_improvement]) when
  • its REACH is rare: a rare case is reported, it does not stop a person, or
  • it quotes a decision the author already answered (its QUOTE is in a question the gate asked
    this task before, or in the author's answer) and its REACH is not ordinary or data-loss: an
    answered decision is reopened only on a path a person meets.
One with no REACH that quotes nothing answered still parks, as before. spec-group joins the items
the gate is about to ask by their quote, so the author reads each dispute once, not once per reviewer.

Two counts say a fix check is not moving, and each stops the review after SUPERVISOR_STALL_LIMIT
rounds in a row. "stall": nothing asked for was closed and the list is no shorter. "churn": new
blockers came in and the list is no shorter — the fixes breeding the blockers (a server task closed
one id and gained one [regression_from_patch] round after round, 6 → 4 → 2 → 2 open). Churn ends only
when the list gets shorter, so a round of each kind in turn still stops. They were one count for a
while, and "nothing closed" followed by "one closed, three new" parked a piece with blockers its
worker had not been shown once. Grouping duplicates is not progress: the count before a round is
taken after its SAME AS lines are applied.

[outside_report] is not a ledger item either, and "T1: OUTSIDE — why" closes an open one as outside:
an objection no edit of the report can meet — it asks for a new run, an access the run does not have,
or a past action undone (26 Nov: a `git fetch` already done; 1 Dec: test organisations already deleted). Sent
back, it re-asked the same thing for every round left. It is shown beside the accepted report instead
(`outside`), and the director decides on it.

[spec_conflict] is not a ledger item either: the reviewer disputes something the task decided in so
many words, and that goes to the task's author as a question (review-gate.sh), never to the worker.

The ledger file is JSON: {"items":[{"id","text","open","same_as"?}], "stall":n, "churn":n, "rounds":n, "grouped":bool,
"extra":n, "repos":[{"path","reviewed_sha"}]}. "rounds" is the fix checks the list has had — it survives a
new attempt and a message, and the gate stops at SUPERVISOR_FIX_CHECKS of them plus "extra", the checks
his messages added (rearm). "repos" are the commits of the last review, for the next one's diff.
"""
import json
import os
import re
import sys

NUMBERED = re.compile(r"^\s*[0-9]+[.)]\s*(.*)$")
BLOCKING_TAG = re.compile(r"\[(acceptance_failure|regression_from_patch)\]")
ADVISORY = re.compile(r"\[(related_improvement|pre_existing|harness_failure|scope_violation|spec_conflict|outside_report)\]")
# "REACH: rare", "**REACH:** rare", "REACH — rare"; the value decides, the spelling around it does not.
REACH = re.compile(r"\bREACH\**\s*[:—–-]\s*\**\s*(ordinary|data[-_ ]?loss|rare)\b", re.I)
# "T1: FIXED" and nothing after it but a full stop; "T1: OPEN — why"; "T2: SAME AS T1". Anything
# else ("FIXED?", "FIXED or OPEN", "fixed, probably") is no status, and the id stays as it was.
# The answer's own statement that it grouped the list: NONE (every id a different defect) or NAMED
# (the pairs are the SAME AS lines it gave).
DUPLICATES = re.compile(r"^\s*\**DUPLICATES:\**\s*\**(NONE|NAMED)\**\s*\.?\s*$", re.M | re.I)
STATUS = re.compile(r"^\s*[-*•]?\s*\**([TN][0-9]+)\**\s*[:—–-]\s*\**"
                    r"(?:(FIXED)\**\s*\.?\s*$|(OPEN)\**(?=\s*$|\s*[—–:-]|\s+[^?\s])|SAME AS\s+([TN][0-9]+)\**\s*\.?\s*$"
                    r"|(OUTSIDE)\**\s*[—–:-]\s*(\S.*)$)")


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except FileNotFoundError:
        return ""


class Unreadable(Exception):
    pass


def load(path):
    try:
        with open(path, encoding="utf-8") as fh:
            d = json.load(fh)
    except (OSError, ValueError) as e:
        raise Unreadable(str(e))
    if not (isinstance(d, dict) and isinstance(d.get("items"), list)):
        raise Unreadable("not a ledger")
    return d


def save(path, d):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(d, fh, ensure_ascii=False)
    os.replace(tmp, path)


def rare(line):
    m = REACH.search(line)
    return bool(m) and m.group(1).lower() == "rare"


def demote(text):
    """The answer with each blocking item marked REACH: rare re-tagged [related_improvement]."""
    out = []
    for ln in text.splitlines():
        if NUMBERED.match(ln) and BLOCKING_TAG.search(ln) and rare(ln):
            ln = BLOCKING_TAG.sub("[related_improvement]", ln, count=1) + " (rare: advisory, does not block)"
        out.append(ln)
    return "\n".join(out) + ("\n" if text.endswith("\n") else "")


SPEC_TAG = re.compile(r"\[spec_conflict\]")
QUOTE = re.compile(r"QUOTE\**\s*:\s*\**\s*[\"\u201c\u201e\u00ab'](.+?)[\"\u201d\u00bb']", re.I)


def reach_of(line):
    # The last one: the line ends with it, and a quote earlier on the line may hold the same words.
    ms = list(REACH.finditer(line))
    if not ms:
        return ""
    v = ms[-1].group(1).lower()
    return "data-loss" if v.startswith("data") else v


def norm(s):
    s = s.lower()
    for a, b in (("\u201c", '"'), ("\u201d", '"'), ("\u201e", '"'), ("\u00ab", '"'), ("\u00bb", '"'),
                 ("\u2019", "'"), ("\u2018", "'"), ("\u2014", "-"), ("\u2013", "-")):
        s = s.replace(a, b)
    return re.sub(r"\s+", " ", s).strip().strip('.,;:"\'')


def quote_of(line):
    m = QUOTE.search(line)
    return norm(m.group(1)) if m else ""


def decided_text(path):
    """Everything the task's author was already asked and answered, normalized, one string each.
    SPEC_ANSWERED_ONLY=1 (a task with a record of its answers): a question nobody answered is not a
    decision yet."""
    if not path:
        return []
    try:
        with open(path, encoding="utf-8") as fh:
            v = json.load(fh)
    except (OSError, ValueError):
        return []
    out = []
    only = os.environ.get("SPEC_ANSWERED_ONLY") == "1"
    for d in v if isinstance(v, list) else []:
        if isinstance(d, dict) and not (only and not str(d.get("answer") or "").strip()):
            out.append(norm(" ".join(str(d.get(k) or "") for k in ("question", "answer"))))
    return [t for t in out if t]


def spec_filter(text, decided):
    out = []
    for ln in text.splitlines():
        if NUMBERED.match(ln) and SPEC_TAG.search(ln):
            r, q = reach_of(ln), quote_of(ln)
            why = ""
            if r == "rare":
                why = "rare: advisory, does not stop the work"
            elif r not in ("ordinary", "data-loss") and len(q) >= 6 and any(q in t for t in decided):
                why = "the task's author already decided this: advisory"
            if why:
                ln = SPEC_TAG.sub("[related_improvement]", ln, count=1) + " (" + why + ")"
        out.append(ln)
    return "\n".join(out) + ("\n" if text.endswith("\n") else "")


def spec_group(text):
    """One line per dispute: items with the same quote are one, the first wording kept, the count said."""
    order, by = [], {}
    for ln in text.splitlines():
        ln = ln.strip()
        if not ln:
            continue
        k = quote_of(ln) or norm(ln)
        if k not in by:
            by[k] = [ln, 0]
            order.append(k)
        by[k][1] += 1
    lines = []
    for k in order:
        ln, n = by[k]
        lines.append(ln + (" (raised by %d reviewers)" % n if n > 1 else ""))
    return "\n".join(lines) + ("\n" if lines else "")


def blocking(text):
    out = []
    for ln in text.splitlines():
        m = NUMBERED.match(ln)
        if m and not ADVISORY.search(ln) and not (BLOCKING_TAG.search(ln) and rare(ln)):
            body = re.sub(r"\s*\[repeat\]", "", m.group(1)).strip()
            if body:
                out.append(body)
    return out


OUTSIDE_TAG = re.compile(r"\[outside_report\]")


def outside_items(items, text):
    """Each numbered [outside_report] line of an answer, kept closed on the ledger to be shown later."""
    n = sum(1 for it in items if it["id"].startswith("O"))
    have = {it["text"] for it in items if it.get("outside")}
    for ln in text.splitlines():
        m = NUMBERED.match(ln)
        if m and OUTSIDE_TAG.search(ln):
            body = m.group(1).strip()
            if body and body not in have:
                n += 1
                items.append({"id": "O%d" % n, "text": body, "open": False, "outside": "outside the report"})
                have.add(body)


def statuses(text):
    """id → FIXED | OPEN | ("SAME", other id) | ("OUTSIDE", why). Disagreeing lines for one id read as OPEN."""
    st = {}
    for ln in text.splitlines():
        m = STATUS.match(ln)
        if not m:
            continue
        i = m.group(1).upper()
        if m.group(5):
            v = ("OUTSIDE", m.group(6).strip())
        else:
            v = ("SAME", m.group(4).upper()) if m.group(4) else ("FIXED" if m.group(2) else "OPEN")
        if i in st and st[i] != v:
            # "T3: SAME AS T1" and "T3: FIXED" agree: a duplicate of a defect, fixed with it (Bulava
            # 1.21's own release review: a PASS with every id fixed was sent back because four ids said
            # both). The duplicate follows its defect; a disagreement with OPEN, or two different
            # SAME AS targets, still reads as OPEN.
            same = [x for x in (st[i], v) if isinstance(x, tuple) and x[0] == "SAME"]
            if len(same) == 1 and "FIXED" in (st[i], v):
                st[i] = same[0]
                continue
            v = "OPEN"
        st[i] = v
    return st


def by_id(items, i):
    return next(it for it in items if it["id"] == i)


def canonical(items, i):
    seen = set()
    by = {it["id"]: it for it in items}
    while i in by and by[i].get("same_as") and i not in seen:
        seen.add(i)
        i = by[i]["same_as"]
    return i


def snapshot(arg):
    try:
        v = json.loads(arg) if arg else []
        return v if isinstance(v, list) else []
    except ValueError:
        return []


def main():
    cmd, path = sys.argv[1], sys.argv[2]
    try:
        return run(cmd, path)
    except (Unreadable, OSError) as e:
        sys.stderr.write("ledger %s: %s\n" % (path, e))
        return 3


def run(cmd, path):
    if cmd == "reach":
        sys.stdout.write(demote(read(path)))
        return 0
    if cmd == "worker-view":
        # What the worker is sent back with: the answer without its advice. A numbered item tagged
        # [related_improvement] or [pre_existing] — the reviewer's own, or one the gate made advice
        # (rare) — is not work the worker owes, and "fix every item" beside it said it
        # was. Its lines go, up to the next item, a blank line or a team member's header; the whole
        # answer stays in the review record for the person.
        adv = re.compile(r"\[(related_improvement|pre_existing)\]")
        out, skip, gap = [], False, False
        for ln in read(path).splitlines():
            if NUMBERED.match(ln):
                skip, gap = bool(adv.search(ln)), False
            elif re.match(r"^\s*(— .+ —|[TN]\d+\s*:|STILL OPEN|STATE:|VERDICT:)", ln):
                skip, gap = False, False
            elif not ln.strip():
                gap = skip            # a blank line inside advice: the advice may go on, indented
                if skip:
                    continue
            elif skip and gap and not ln[:1].isspace():
                skip, gap = False, False   # after a blank line, unindented text is the reviewer's own
            if not skip:
                out.append(ln)
        sys.stdout.write("\n".join(out).rstrip() + "\n")
        return 0
    if cmd == "spec":
        sys.stdout.write(spec_filter(read(path), decided_text(sys.argv[3] if len(sys.argv) > 3 else "")))
        return 0
    if cmd == "spec-group":
        sys.stdout.write(spec_group(read(path)))
        return 0
    if cmd == "init":
        text = read(sys.argv[3])
        items = [{"id": "T%d" % (i + 1), "text": t, "open": True} for i, t in enumerate(blocking(text))]
        outside_items(items, text)
        one = len(sys.argv) > 5 and sys.argv[5] == "one"
        save(path, {"items": items, "stall": 0, "churn": 0, "rounds": 0, "run": os.environ.get("LEDGER_RUN", ""), "grouped": one or len(items) <= 1,
                    "repos": snapshot(sys.argv[4] if len(sys.argv) > 4 else "")})
        print(sum(1 for it in items if it["open"]))
        return 0
    d = load(path)
    counted = [it for it in d["items"] if not it.get("same_as")]
    if cmd == "open":
        for it in counted:
            if it["open"]:
                print("%s: %s" % (it["id"], it["text"]))
        return 0
    if cmd == "closed":
        # What the list closed as fixed: a narrower case of one of them is reopened under its id.
        for it in counted:
            if not it["open"] and not it.get("outside"):
                print("%s: %s" % (it["id"], it["text"]))
        return 0
    if cmd == "outside":
        # What was closed as outside the report: shown beside it when it is accepted.
        for it in counted:
            if it.get("outside"):
                print("%s: %s" % (it["id"], it["text"]) if it["id"].startswith("O")
                      else "%s: %s — %s" % (it["id"], it["text"], it["outside"]))
        return 0
    if cmd == "count":
        print(sum(1 for it in counted if it["open"]))
        return 0
    if cmd == "attempt":
        # The person who answered a parked task has spent the no-progress budget for it: the
        # attempt that follows gets its own, and the open items are still there to check.
        rid = sys.argv[3] if len(sys.argv) > 3 else ""
        if rid and d.get("run") != rid:
            d["run"], d["stall"], d["churn"] = rid, 0, 0
            save(path, d)
        return 0
    if cmd == "rearm":
        # The same person, the same piece of work, a new word from them (reset_review_budget): the
        # open items stay, with their ids, and the no-progress counts start again.
        d["stall"], d["churn"] = 0, 0
        # His word also buys fix checks past the limit (SUPERVISOR_FIX_CHECKS): the list is what he
        # answered, and a parked list he wrote to gets a few more rounds, not a fresh reading.
        try:
            more = int(os.environ.get("SUPERVISOR_FIX_CHECKS_AFTER_MESSAGE", "2"))
        except ValueError:
            more = 2
        d["extra"] = int(d.get("extra", 0)) + max(0, more)
        save(path, d)
        return 0
    if cmd == "fixchecks":
        # How many fix checks the list has had, and how many past the limit his messages bought.
        print("%d %d" % (int(d.get("rounds", 0)), int(d.get("extra", 0))))
        return 0
    if cmd == "repos":
        print(json.dumps(d.get("repos") or []))
        return 0
    if cmd == "grouped":
        print(1 if d.get("grouped", True) else 0)
        return 0
    if cmd == "apply":
        text = read(sys.argv[3])
        st = statuses(text)
        ids = {it["id"] for it in d["items"]}
        def merge_ok(it, v):
            # Only onto a known defect still open: "SAME AS" a closed one would close this one unfixed.
            return isinstance(v, tuple) and v[0] == "SAME" and v[1] in ids and canonical(d["items"], v[1]) != it["id"] \
                and (by_id(d["items"], canonical(d["items"], v[1]))["open"] or not it["open"])
        # Grouping. Until one answer has said which ids are one defect, nothing on the list closes:
        # "T1: FIXED" with "T2: OPEN" may be one defect still open, and the reviewer has to see both
        # descriptions again to say so. An answer groups the list when it declares it did
        # (DUPLICATES: NONE / NAMED) and every SAME AS it gave holds; one that points at an unknown or
        # a closed id groups nothing. A ledger written before this field existed counts as grouped.
        grouped_before = bool(d.get("grouped", True))
        sames = [(it, st.get(it["id"])) for it in d["items"]
                 if isinstance(st.get(it["id"]), tuple) and st.get(it["id"])[0] == "SAME"]
        decl = DUPLICATES.search(text)
        grouped_now = grouped_before or (bool(decl) and all(merge_ok(it, v) for it, v in sames))
        # Duplicates first: T2 SAME AS T1 makes T2 follow T1 from now on.
        if grouped_now:
            for it, v in sames:
                if merge_ok(it, v):
                    it["same_as"] = canonical(d["items"], v[1])
                    it["open"] = False
        counted = [it for it in d["items"] if not it.get("same_as")]
        was_open = [it for it in counted if it["open"]]
        # A defect is FIXED only when its own id says so and no description of it says OPEN.
        said_open = {canonical(d["items"], i) for i, v in st.items() if v == "OPEN"}
        closed = []
        for it in was_open:
            v = st.get(it["id"])
            if grouped_now and v == "FIXED" and it["id"] not in said_open:
                it["open"] = False
                closed.append(it["id"])
            elif grouped_now and isinstance(v, tuple) and v[0] == "OUTSIDE" and it["id"] not in said_open \
                    and os.environ.get("LEDGER_OUTSIDE") == "1":
                # Only a report's review offers this status (LEDGER_OUTSIDE): code can always be changed.
                # No edit of the report meets it: off the list that goes back, kept to be shown.
                it["open"] = False
                it["outside"] = v[1]
                closed.append(it["id"])
        # A narrower case of a defect the list already closed comes back under its id: "T3: OPEN — …"
        # for a closed T3 reopens it. A fix that did not hold is not a new defect, and the list says
        # so: it counts as churn, as a new blocker would.
        reopened = []
        for it in counted:
            # Through a duplicate too: "T2: OPEN" for T2 SAME AS T1 reopens T1 (said_open is canonical).
            if not it["open"] and not it.get("outside") and it["id"] not in closed and it["id"] in said_open:
                it["open"] = True
                reopened.append(it["id"])
        n = sum(1 for it in d["items"] if it["id"].startswith("N"))
        added = []
        for t in blocking(text):
            # A fix check adds a defect only when it says it is one: "1. Ran the project tests." is
            # a sentence, not a blocker.
            if re.match(r"^\**[TN][0-9]+\**\s*[:—–-]", t) or not BLOCKING_TAG.search(t):
                continue
            n += 1
            d["items"].append({"id": "N%d" % n, "text": t, "open": True})
            added.append("N%d" % n)
        outside_items(d["items"], text)
        open_now = sum(1 for it in d["items"] if it["open"] and not it.get("same_as"))
        if was_open:
            # Two ways a fix check fails to move, counted apart, each stopping the review at its own
            # SUPERVISOR_STALL_LIMIT rounds in a row.
            #   stall: nothing the worker was asked for was closed and the list is no shorter.
            #   churn: a round brought new blockers and the list is no shorter — every fix opening
            #          another. A round that neither adds nor shortens leaves the count as it is, so
            #          the two cannot take turns for ever; only a shorter list ends it.
            # They were one count: "nothing closed" one round and "T13 closed, three new ones" the
            # next read as two rounds without progress, and a piece was parked for a person with
            # blockers its worker had never been shown (9 Dec).
            net = open_now < len(was_open)
            d["stall"] = 0 if (closed or net) else int(d.get("stall", 0)) + 1
            if net:
                d["churn"] = 0
            elif added or reopened:
                d["churn"] = int(d.get("churn", 0)) + 1
        d["grouped"] = grouped_now
        d["rounds"] = int(d.get("rounds", 0)) + 1
        snap = snapshot(sys.argv[4] if len(sys.argv) > 4 else "")
        if snap:
            d["repos"] = snap
        save(path, d)
        print(json.dumps({"was_open": len(was_open), "closed": closed, "added": added, "reopened": reopened,
                          "rounds": d["rounds"], "extra": int(d.get("extra", 0)),
                          "open": [it["id"] for it in d["items"] if it["open"] and not it.get("same_as")],
                          "stall": d["stall"], "churn": int(d.get("churn", 0)), "grouped": grouped_now}))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
