#!/usr/bin/env python3
"""Review bench, live: score two engines' real reviews of the same snapshots.

  live-score.py packet CASES_DIR LIVE_DIR PACKET.json [--judged J --sample S]
  live-score.py score  CASES_DIR LIVE_DIR PACKET.json ADJUDICATION.json [--md OUT.md] [--json OUT.json]

`packet` gathers, for every case both engines reviewed, every numbered item either reviewer wrote,
shuffled and without saying which engine wrote it, beside the task and the blind-judged items known
for that round: the material for a judge who does not know which side is which. Each item keeps,
out of the judge's sight, who wrote it and whether that gate sent it back as blocking.

The judge answers (ADJUDICATION.json), per case:
  {"case": id, "items": {"F1": {"merge_blocking": true|false}, …},
   "known": {"<sid>": ["F3", …]}}   — the findings that are the blind-judged item, if any

`score` then says, per engine: blocking items per first reading; how many of them the judge would
refuse a merge over; and for every blind-judged merge-blocking item, whether that engine blocked on
it, only advised it, or did not raise it.
"""
import json, os, random, re, sys

NUM = re.compile(r"^\s*\d+[.)]\s*(.*)$")
BLOCK = re.compile(r"\[(acceptance_failure|regression_from_patch)\]")
TAG = re.compile(r"\[([a-z_]+)\]")


def items_of(answer):
    out = []
    for ln in (answer or "").splitlines():
        m = NUM.match(ln)
        if not m:
            continue
        t = TAG.search(ln)
        out.append(dict(text=m.group(1).strip(), tag=t.group(1) if t else "",
                        blocking=bool(BLOCK.search(ln)) or not t))
    return out


VERDICT = re.compile(r"^[\s*]*VERDICT:\s*(PASS|FAIL)", re.M)


def side(live, s, case):
    """One engine's review of a case, or None when there is none to compare: no record, or the gate
    stopped before the reviewer was asked (no VERDICT from it — an empty diff, a declaration refused)."""
    d = os.path.join(live, s, case)
    try:
        g = json.load(open(os.path.join(d, "gate.json")))
        a = open(os.path.join(d, "answer.txt")).read()
    except Exception:
        return None
    if g.get("rc") != 0 or not VERDICT.search(a):
        return None
    return dict(gate=g, items=items_of(a))


def neutral(text):
    """A finding as the judge reads it: what it says, without the marks of either engine's format —
    its tag, the gate's note, TRIGGER and its arrow, REACH. The action and its consequence stay."""
    t = TAG.sub("", text)
    t = re.sub(r"\(no ordinary-path trigger named[^)]*\)|\(rare: advisory[^)]*\)", "", t)
    t = re.sub(r"\bTRIGGER\**\s*[:—–-]\s*", "", t, flags=re.I)
    t = re.sub(r"\s*(→|->)\s*", ": ", t)
    t = re.sub(r"\bREACH\**\s*[:—–-]\s*\**\s*[a-z-]+\b", "", t, flags=re.I)
    return re.sub(r"\s+", " ", t).strip(" .")


def packet(cases, live, out, judged=None, sample=None):
    labels = {}
    if judged and sample:
        S = {x["sid"]: x for x in json.load(open(sample))}
        for j in json.load(open(judged)):
            labels[j["sid"]] = dict(text=S[j["sid"]]["text"], blocker=j["blocker_worthy"] in (True, "yes"),
                                    category=j["category"])
    P, dropped = [], []
    for case in sorted(os.listdir(os.path.join(live, "a"))):
        A, B = side(live, "a", case), side(live, "b", case)
        if not A or not B:
            dropped.append(dict(case=case, why="the reviewer did not answer for %s" % " and ".join(
                n for n, x in (("the old engine", A), ("the new engine", B)) if not x)))
            continue
        meta = json.load(open(os.path.join(cases, case, "meta.json")))
        pool = [("a", it) for it in A["items"]] + [("b", it) for it in B["items"]]
        # Shuffled per case, so a case keeps its ids when others are added to the comparison.
        random.Random("18:" + case).shuffle(pool)
        found, hidden = {}, {}
        for n, (s, it) in enumerate(pool, 1):
            fid = "F%d" % n
            # The tag is stripped for the judge: it would tell which rule wrote it.
            found[fid] = neutral(it["text"])
            hidden[fid] = dict(side=s, blocking=it["blocking"], tag=it["tag"])
        known = {str(sid): neutral(labels[sid]["text"]) for sid in meta["rounds"][0].get("judged", []) if sid in labels}
        # Whole turns only, newest kept, as build-cases.py keeps them: a turn cut in half reads as said.
        turns = [t for t in (meta.get("task") or "").split("\n\n---\n\n") if t.strip()]
        while len(turns) > 1 and sum(len(t) for t in turns) > 9000:
            turns.pop(0)
        task = "\n\n---\n\n".join(turns)
        # The piece open at that review: the reviewers held the work to its criteria, so the judge reads them.
        try:
            pc = json.load(open(os.path.join(live, "a", case, "snapshot.json"))).get("piece")
        except Exception:
            pc = None
        if pc:
            task += "\n\n---\n\nКРИТЕРІЇ ШМАТКА «%s» (контракт цього рев'ю):\n" % pc["title"] + "\n".join("- " + c for c in pc["criteria"])
        P.append(dict(case=case, task=task, findings=found, known_items=known,
                      _hidden=hidden, _known_blocker={k: labels[int(k)]["blocker"] for k in known}))
    json.dump(P, open(out, "w"), ensure_ascii=False, indent=1)
    json.dump(dropped, open(re.sub(r"\.json$", "", out) + "-dropped.json", "w"), ensure_ascii=False, indent=1)
    # What the judge reads: no hidden fields.
    json.dump([{k: v for k, v in p.items() if not k.startswith("_")} for p in P],
              open(re.sub(r"\.json$", "", out) + "-judge-view.json", "w"), ensure_ascii=False, indent=1)
    print("%d cases, %d findings, %d dropped" % (len(P), sum(len(p["findings"]) for p in P), len(dropped)))


def score(cases, live, pkt, adj, md=None, js=None):
    P = {p["case"]: p for p in json.load(open(pkt))}
    J = {a["case"]: a for a in json.load(open(adj))}
    res = {s: dict(cases=0, blocking=0, blocking_worthy=0, advisory=0, advisory_worthy=0) for s in "ab"}
    known = []
    for case, p in P.items():
        j = J.get(case)
        if not j:
            continue
        for s in "ab":
            res[s]["cases"] += 1
        for fid, h in p["_hidden"].items():
            w = bool(j["items"].get(fid, {}).get("merge_blocking"))
            r = res[h["side"]]
            if h["blocking"]:
                r["blocking"] += 1; r["blocking_worthy"] += w
            else:
                r["advisory"] += 1; r["advisory_worthy"] += w
        for sid, blk in p["_known_blocker"].items():
            if not blk:
                continue
            fids = j.get("known", {}).get(sid, [])
            row = dict(case=case, sid=sid)
            for s in "ab":
                mine = [f for f in fids if p["_hidden"][f]["side"] == s]
                row[s] = "blocked" if any(p["_hidden"][f]["blocking"] for f in mine) else ("advised" if mine else "not raised")
            known.append(row)
    for s in "ab":
        r = res[s]
        r["blocking_per_case"] = round(r["blocking"] / max(1, r["cases"]), 2)
        r["blocking_worthy_share"] = r["blocking_worthy"] / max(1, r["blocking"])
        r["blocking_worthy_pct"] = round(100 * r["blocking_worthy_share"])
    summary = dict(engines=res, known_blockers=len(known),
                   known_blocked={s: sum(1 for k in known if k[s] == "blocked") for s in "ab"},
                   known_lost_by_b=[k for k in known if k["a"] == "blocked" and k["b"] != "blocked"])
    if js:
        json.dump(dict(summary=summary, known=known), open(js, "w"), ensure_ascii=False, indent=1)
    lines = ["# Live review comparison", "",
             "| | old (a) | new (b) |", "|---|---|---|",
             "| cases | %d | %d |" % (res["a"]["cases"], res["b"]["cases"]),
             "| blocking items | %d | %d |" % (res["a"]["blocking"], res["b"]["blocking"]),
             "| blocking per first reading | %s | %s |" % (res["a"]["blocking_per_case"], res["b"]["blocking_per_case"]),
             "| of them merge-blocking (judge) | %d (%d%%) | %d (%d%%) |" % (
                 res["a"]["blocking_worthy"], res["a"]["blocking_worthy_pct"],
                 res["b"]["blocking_worthy"], res["b"]["blocking_worthy_pct"]),
             "| advisory items | %d | %d |" % (res["a"]["advisory"], res["b"]["advisory"]),
             "| advisory the judge would block on | %d | %d |" % (res["a"]["advisory_worthy"], res["b"]["advisory_worthy"]),
             "| known merge-blocking items blocked | %d of %d | %d of %d |" % (
                 summary["known_blocked"]["a"], len(known), summary["known_blocked"]["b"], len(known)),
             "", "## Known merge-blocking items", ""]
    for k in known:
        lines.append("- %s judge#%s: old %s, new %s" % (k["case"], k["sid"], k["a"], k["b"]))
    txt = "\n".join(lines) + "\n"
    if md:
        open(md, "w").write(txt)
    print(txt)


def main():
    a = sys.argv[1:]
    opt = {}
    for k in ("--judged", "--sample", "--md", "--json"):
        if k in a:
            i = a.index(k); opt[k] = a[i + 1]; del a[i:i + 2]
    if a[0] == "packet":
        packet(a[1], a[2], a[3], opt.get("--judged"), opt.get("--sample"))
    elif a[0] == "score":
        score(a[1], a[2], a[3], a[4], opt.get("--md"), opt.get("--json"))
    else:
        print(__doc__); return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
