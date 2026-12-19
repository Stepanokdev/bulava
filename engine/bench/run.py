#!/usr/bin/env python3
"""Review bench: every case through one engine tree, in parallel.

  run.py ENGINE_ROOT CASES_DIR OUT_DIR [--jobs 8] [--only id,id]

OUT_DIR/<case>.jsonl is the replay of each case (bench/replay-case.sh); OUT_DIR/summary.json the
fidelity of the replay against what was recorded: a round is comparable when the gate asked for the
same kind of answer the reviewer recorded (a first reading, a team, a fix check); on a comparable
round the recorded gate sent the work back, so a faithful engine does too.
"""
import argparse, concurrent.futures as cf, glob, json, os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))


def one(engine, case, out):
    p = os.path.join(out, os.path.basename(case) + ".jsonl")
    try:
        rc = subprocess.run([os.path.join(HERE, "replay-case.sh"), engine, case, p],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1800).returncode
    except subprocess.TimeoutExpired:
        rc = "timeout"
    with open(p + ".rc", "w") as fh:
        fh.write(str(rc))
    return rc


def rows(p):
    """The replay's rows, or None when the file is missing or not JSON lines."""
    try:
        return [json.loads(l) for l in open(p) if l.strip()]
    except Exception:
        return None


ACCEPTED = ("passed", "debt")
TERMINAL = ("passed", "debt", "needs-user", "remediation")   # a decision the gate recorded


def problem(results, case_id, n_recorded):
    """Why one replay cannot be used, or None: it must have ended cleanly, its rows must be the review
    rounds 1..m, and it must end on a decision other than sending back — or on the last recorded round."""
    p = os.path.join(results, case_id + ".jsonl")
    try:
        rc = open(p + ".rc").read().strip()
    except Exception:
        rc = "missing"
    if rc != "0":
        return "replay exit %s" % rc
    rs = rows(p)
    if rs is None:
        return "unreadable rows"
    if not rs:
        return "no rows"
    if [r.get("round") for r in rs] != list(range(1, len(rs) + 1)):
        return "rounds out of sequence"
    last = rs[-1]["decision"]
    if last == "sent_back" and len(rs) != n_recorded:
        return "stopped at round %d of %d" % (len(rs), n_recorded)
    if last not in TERMINAL and last != "sent_back":
        return "ended on %s" % last
    return None


def form(asked):
    a = asked.split()
    if not a:
        return "none"
    if any(x.endswith("/fixcheck") for x in a):
        return "fixcheck"
    return "team" if len(a) > 1 else "first"


def recorded_form(r):
    if r.get("fixcheck"):
        return "fixcheck"
    return "team" if r.get("team") else "first"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("engine"); ap.add_argument("cases"); ap.add_argument("out")
    ap.add_argument("--jobs", type=int, default=8); ap.add_argument("--only", default="")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    cases = sorted(d for d in glob.glob(os.path.join(a.cases, "*")) if os.path.isfile(os.path.join(d, "meta.json")))
    if a.only:
        keep = set(a.only.split(","))
        cases = [c for c in cases if os.path.basename(c) in keep]
    metas = {c: json.load(open(os.path.join(c, "meta.json"))) for c in cases}
    no_rounds = [m["id"] for m in metas.values() if not m["rounds"]]
    scoped = [m["id"] for m in metas.values() if m["rounds"] and m["rounds"][0].get("scoped")]
    cases = [c for c in cases if metas[c]["rounds"] and not metas[c]["rounds"][0].get("scoped")]
    engine = os.path.abspath(a.engine)
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        list(ex.map(lambda c: one(engine, c, a.out), cases))
    comparable = faithful = 0
    misses, unusable = [], []
    later = {}
    for c in cases:
        meta = metas[c]
        why = problem(a.out, meta["id"], len(meta["rounds"]))
        if why:
            unusable.append(dict(case=meta["id"], why=why))
            continue
        for r in rows(os.path.join(a.out, meta["id"] + ".jsonl"))[1:]:
            key = "%s/%s" % (form(r["asked"]), r["decision"])
            later[key] = later.get(key, 0) + 1
        for r, rec in zip(rows(os.path.join(a.out, meta["id"] + ".jsonl")), meta["rounds"]):
            if form(r["asked"]) != recorded_form(rec):
                continue
            comparable += 1
            if r["decision"] == "sent_back":
                faithful += 1
            else:
                misses.append(dict(case=meta["id"], round=r["round"], decision=r["decision"], done=r["done"],
                                   reason=r["reason"][:300]))
    s = dict(engine=engine, cases=len(cases), usable=len(cases) - len(unusable), unusable=unusable,
             not_replayed=dict(no_reviewer_round=len(no_rounds), scoped=len(scoped)),
             comparable_rounds=comparable, faithful=faithful,
             fidelity=round(faithful / comparable, 3) if comparable else None,
             later_rounds_by_form_and_decision=later, misses=misses)
    json.dump(s, open(os.path.join(a.out, "summary.json"), "w"), ensure_ascii=False, indent=1)
    print(json.dumps({k: v for k, v in s.items() if k not in ("misses", "unusable")}, ensure_ascii=False))
    print("misses:", len(misses), "unusable:", len(unusable))
    return 1 if unusable else 0


if __name__ == "__main__":
    sys.exit(main())
