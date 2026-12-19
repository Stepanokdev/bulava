#!/usr/bin/env python3
"""Review bench: two engines on the same cases.

  compare.py CASES_DIR BASE_RESULTS CAND_RESULTS [--md OUT.md] [--json OUT.json]

The replay is faithful only up to the first round where the two engines decide differently or send
the worker something different: after it the recorded answers were written for work the candidate
would not have asked for. So every case is read up to that round and no further:

  • first divergence — the first round where the candidate decided otherwise or no longer sent back
    an item the base sent back as blocking (restating its own open list is not a divergence: the
    worker is asked for no other work), and what it did there;
  • lost known blockers — an item the blind judge marked merge-blocking, or one the reviewer marked
    REACH: data-loss, that the base sent back and the candidate, at that round or before, either
    accepted (passed, or debt: accepted with notes) or no longer sends back as blocking. Parking for a
    person is not a loss: he sees the list;
  • demoted items — sent back as blocking by the base, advisory or absent in the candidate, with the
    judge's label where there is one;
  • cases a replay cannot be trusted for (it failed, its rows are out of sequence, it stopped before
    the recorded rounds ran out) are listed apart and not compared;
  • rounds the candidate ends earlier — only when it parks or passes at the divergence round: the
    recorded rounds after it are an upper bound of what it saved, not a measurement.
"""
import argparse, glob, json, os, re, sys

BLOCK = re.compile(r"\[(acceptance_failure|regression_from_patch)\]")
ADVISORY = re.compile(r"\[(related_improvement|pre_existing|harness_failure|outside_report|scope_violation|spec_conflict)\]")
NUMBERED = re.compile(r"^\s*\d+[.)]\s")
# "T2: [acceptance_failure] text" — an open item of the list, restated by the gate.
LEDGER_ITEM = re.compile(r"^\s*([TN]\d+)\s*:\s*`?\[([a-z_]+)\]")
# "T1: FIXED", "T2: OPEN — …", "T3: SAME AS T1" — the reviewer's answer about an item: a status, not an item.
LEDGER_STATUS = re.compile(r"^\s*\**([TN]\d+)\**\s*[:—–-]\s*\**(FIXED|OPEN|SAME AS|STILL OPEN|NOT FIXED|OUTSIDE|WITHDRAWN|UNVERIFIED)", re.I)
ACCEPTED = ("passed", "debt")          # the work is accepted: a blocker still in it is lost
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run import problem, rows        # noqa: E402  one definition of a usable replay


def norm(s):
    return re.sub(r"\s+", " ", s or "").strip()


def items(reason):
    """{full normalized text: blocking?} of the items the gate sent back: numbered items and the open
    items of the list. Statuses (FIXED, SAME AS, OPEN — …) are not items. Never cut: a REACH tag sits
    at the end of a long line."""
    out = {}
    for ln in (reason or "").splitlines():
        if LEDGER_STATUS.match(ln):
            continue
        m = LEDGER_ITEM.match(ln)
        if m or NUMBERED.match(ln):
            t = norm(ln)
            if ADVISORY.search(ln):
                out[t] = False
            elif BLOCK.search(ln):
                out[t] = True
    return out


def blocking_has(reason, snippet):
    snip = norm(snippet)[:50]
    if not snip:
        return False
    return any(b for t, b in items(reason).items() if snip in t)


def blocking_set(row):
    return {t for t, b in items(row["reason"]).items() if b}


def same_work(ra, rb):
    """Whether the worker was asked for at least the same in both: the same decision, and every item
    the base sent back as blocking is sent back as blocking by the candidate too. A candidate that
    also restates the open items of its list asks for no other work, and the worker's recorded fixes
    still answer it; one that drops an item, or decides otherwise, does not."""
    if ra["decision"] != rb["decision"]:
        return False
    return blocking_set(ra) <= blocking_set(rb)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("cases"); ap.add_argument("base"); ap.add_argument("cand")
    ap.add_argument("--md"); ap.add_argument("--json")
    a = ap.parse_args()
    res, unusable = [], []
    for d in sorted(glob.glob(os.path.join(a.cases, "*"))):
        mp = os.path.join(d, "meta.json")
        if not os.path.isfile(mp):
            continue
        meta = json.load(open(mp))
        if not meta["rounds"] or meta["rounds"][0].get("scoped"):
            continue
        bad = [w for w in (problem(a.base, meta["id"], len(meta["rounds"])),
                           problem(a.cand, meta["id"], len(meta["rounds"]))) if w]
        if bad:
            unusable.append(dict(case=meta["id"], why="; ".join(bad)))
            continue
        A = rows(os.path.join(a.base, meta["id"] + ".jsonl"))
        B = rows(os.path.join(a.cand, meta["id"] + ".jsonl"))
        div = None
        for i in range(min(len(A), len(B))):
            if not same_work(A[i], B[i]):
                div = i
                break
        # Both are complete (problem() above): a different length means a different decision at the
        # shorter one's last round, which the loop has already found.
        r = dict(case=meta["id"], project=meta["project"], rounds_recorded=len(meta["rounds"]),
                 base_rounds=len(A), cand_rounds=len(B), divergence=None if div is None else div + 1,
                 cand_at_divergence=None, lost=[], demoted=[], parked_items=0, kept_blockers=0, saved_upper=0,
                 parked_blockers=0, not_reached=[], not_comparable=0, known_total=0,
                 same_rounds=len(A) if div is None else div)
        if div is not None:
            rb, ra = B[div], A[div]
            r["cand_at_divergence"] = rb["decision"]
            r["cand_why"] = (rb.get("why") or "")[-300:]
            ia, ib = items(ra["reason"]), items(rb["reason"])
            # Demoted: the candidate still sends the work back, or accepts it, without the item. A
            # candidate that parks the run hands the whole list to a person: those are "parked".
            for t, blk in ia.items():
                if blk and not ib.get(t, False) and not any(t[:60] in u and v for u, v in ib.items()):
                    if rb["decision"] == "needs-user":
                        r["parked_items"] += 1
                    else:
                        r["demoted"].append(dict(text=t, advisory_in_cand=t in ib))
            if rb["decision"] != "sent_back" and ra["decision"] == "sent_back":
                r["saved_upper"] = len(A) - (div + 1)
        # Known blockers: judged merge-blocking or REACH: data-loss, in every round of the base, each
        # counted once and put in exactly one place:
        #   kept        — the candidate sends it back as blocking in the same round, the work asked the same;
        #   lost        — the candidate accepts before or at it, or sends the round back without it;
        #   parked      — the candidate parks at that very round: it is in the list the person gets;
        #   not_reached — the candidate parked in an earlier round: the base's reviewer found it only later,
        #                 and whether it is ever looked for is the person's call;
        #   not_comparable — after a round where the candidate asked for other work and went on.
        known = {}
        for n in range(len(A)):
            rec = meta["rounds"][n] if n < len(meta["rounds"]) else {"judged": []}
            for l in meta.get("labels", []):
                if l["blocker"] and l["sid"] in rec["judged"] and blocking_has(A[n]["reason"], l["snippet"]):
                    known.setdefault((n, norm(l["snippet"])[:40]), ("judge#%d" % l["sid"], l["snippet"]))
            for t, blk in items(A[n]["reason"]).items():
                if blk and "REACH: data-loss" in t:
                    body = norm(re.sub(r"^\s*(\d+[.)]|[TN]\d+:)\s*(`?\[[a-z_]+\]`?\s*)?(\[repeat\]\s*)?", "", t))
                    if not any(k[0] == n and (body[:40] in v[1] or norm(v[1])[:40] in body) for k, v in known.items()):
                        known.setdefault((n, body[:40]), ("data-loss", t))
        for (n, _), (src, snip) in sorted(known.items()):
            where = dict(round=n + 1, source=src, text=norm(snip)[:160])
            if div is None or n < div:
                if n < len(B) and blocking_has(B[n]["reason"], snip):
                    r["kept_blockers"] += 1
                else:
                    r["lost"].append(dict(where, how="not sent back"))
            elif n == div:
                d = B[n]["decision"]
                if d == "needs-user":
                    r["parked_blockers"] += 1
                elif d in ACCEPTED or not blocking_has(B[n]["reason"], snip):
                    r["lost"].append(dict(where, how=d))
                else:
                    r["kept_blockers"] += 1
            else:
                d = B[div]["decision"]
                if d in ACCEPTED:
                    r["lost"].append(dict(where, how=d + " before it"))
                elif d == "needs-user":
                    r["not_reached"].append(where)
                else:
                    r["not_comparable"] += 1
        r["known_total"] = len(known)
        for dm in r["demoted"]:
            for l in meta.get("labels", []):
                if norm(l["snippet"])[:50] and norm(l["snippet"])[:50] in dm["text"]:
                    dm["judge"] = dict(sid=l["sid"], blocker=l["blocker"], category=l["category"])
        res.append(r)
    lost = [x for r in res for x in r["lost"]]
    dem = [x for r in res for x in r["demoted"]]
    judged_dem = [x for x in dem if "judge" in x]
    div = [r for r in res if r["divergence"]]
    summary = dict(
        cases=len(res), unusable=len(unusable), diverged=len(div),
        cand_at_divergence={k: sum(1 for r in div if r["cand_at_divergence"] == k) for k in ("sent_back", "needs-user", "passed", "debt")},
        known_blockers_total=sum(r["known_total"] for r in res),
        known_blockers_kept=sum(r["kept_blockers"] for r in res), known_blockers_lost=len(lost),
        known_blockers_parked=sum(r["parked_blockers"] for r in res),
        known_blockers_not_reached=sum(len(r["not_reached"]) for r in res),
        known_blockers_not_comparable=sum(r["not_comparable"] for r in res),
        demoted=len(dem), demoted_judged=len(judged_dem), parked_items=sum(r["parked_items"] for r in res),
        rounds_compared=sum(r["same_rounds"] + (1 if r["divergence"] else 0) for r in res),
        demoted_judged_blockers=sum(1 for x in judged_dem if x["judge"]["blocker"]),
        rounds_saved_upper_bound=sum(r["saved_upper"] for r in res),
        base_rounds_total=sum(r["base_rounds"] for r in res),
        cases_ending_earlier=sum(1 for r in res if r["saved_upper"]))
    if a.json:
        json.dump(dict(summary=summary, cases=res, unusable=unusable), open(a.json, "w"), ensure_ascii=False, indent=1)
    lines = ["# Review bench: %s vs %s" % (os.path.basename(a.base.rstrip("/")), os.path.basename(a.cand.rstrip("/"))), ""]
    for k, v in summary.items():
        lines.append("- %s: %s" % (k, v))
    if lost:
        lines += ["", "## Known blockers lost", ""]
        for r in res:
            for x in r["lost"]:
                lines.append("- %s r%s %s (%s): %s" % (r["case"], x["round"], x["source"], x["how"], x["text"]))
    nr = [(r["case"], x) for r in res for x in r["not_reached"]]
    if nr:
        lines += ["", "## Known blockers not reached: the candidate parked earlier", ""]
        for c, x in nr:
            lines.append("- %s r%s %s: %s" % (c, x["round"], x["source"], x["text"]))
    if judged_dem:
        lines += ["", "## Demoted items the judge saw", ""]
        for x in judged_dem:
            lines.append("- judge#%s blocker=%s %s: %s" % (x["judge"]["sid"], x["judge"]["blocker"], x["judge"]["category"], x["text"][:200]))
    if unusable:
        lines += ["", "## Cases not compared", ""] + ["- %s: %s" % (u["case"], u["why"]) for u in unusable]
    txt = "\n".join(lines) + "\n"
    if a.md:
        open(a.md, "w").write(txt)
    print(txt)
    # An incomplete comparison is not a result: the report is written, and the exit says so.
    return 1 if unusable else 0


if __name__ == "__main__":
    sys.exit(main())
