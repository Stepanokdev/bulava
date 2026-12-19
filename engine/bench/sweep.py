#!/usr/bin/env python3
"""Review bench: what a limit costs, from compare.py results of several candidates.

  sweep.py CASES_DIR BASE_RESULTS NAME=COMPARE_JSON [NAME=COMPARE_JSON …] [--json OUT]

For each candidate, of the cases it parks for a person:
  • parks        — how many;
  • last_round   — parked at the last round the recording has, where the real run most likely passed
                   next (the recording keeps only the rounds sent back): an interruption it did not need;
  • later_known  — known blockers (blind-judged merge-blocking, or REACH: data-loss) that the base's
                   reviewer raised only after the round the candidate parked at (compare.py,
                   known_blockers_not_reached): with the park, a person decides whether they are looked for;
  • native       — of those, cases whose later recorded rounds were fix checks of a list (the rest were
                   full readings, replayed as fix checks with nothing answered by id: they overstate parks);
  • saved        — the recorded rounds after the park, an upper bound of what it saves;
and lost known blockers / demoted items, which must stay 0.
"""
import json, os, re, sys

BLOCK = re.compile(r"\[(acceptance_failure|regression_from_patch)\]")


def rows(p):
    return [json.loads(l) for l in open(p) if l.strip()]


def main():
    args = sys.argv[1:]
    jout = None
    if "--json" in args:
        i = args.index("--json"); jout = args[i + 1]; del args[i:i + 2]
    cases, base = args[0], args[1]
    out = {}
    for arg in args[2:]:
        name, path = arg.split("=", 1)
        d = json.load(open(path))
        parks = [r for r in d["cases"] if r["cand_at_divergence"] == "needs-user"]
        native = 0
        for r in parks:
            meta = json.load(open(os.path.join(cases, r["case"], "meta.json")))
            # Native: the recorded rounds after the first were fix checks of a list, as the candidate
            # asks. Otherwise they are full readings the candidate turns into fix checks: their items
            # were never answered by id, so the candidate keeps open what a live fix check might close.
            if any(x.get("fixcheck") for x in meta["rounds"][1:]):
                native += 1
        out[name] = dict(parks=len(parks), native=native, last_round=sum(1 for r in parks if r["saved_upper"] == 0),
                         later_known=d["summary"]["known_blockers_not_reached"], saved=sum(r["saved_upper"] for r in parks),
                         base_rounds=d["summary"]["base_rounds_total"],
                         lost=d["summary"]["known_blockers_lost"], demoted=d["summary"]["demoted"],
                         unusable=d["summary"]["unusable"])
    print("%-8s %6s %7s %10s %11s %6s %5s %7s" % ("limit", "parks", "native", "last_round", "later_known", "saved", "lost", "demoted"))
    for k, v in out.items():
        print("%-8s %6d %7d %10d %11d %6d %5d %7d" % (k, v["parks"], v["native"], v["last_round"], v["later_known"], v["saved"], v["lost"], v["demoted"]))
    if jout:
        json.dump(out, open(jout, "w"), indent=1)
    return 1 if any(v["lost"] or v["demoted"] or v["unusable"] for v in out.values()) else 0


if __name__ == "__main__":
    sys.exit(main())
