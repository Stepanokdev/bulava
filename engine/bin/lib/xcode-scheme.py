#!/usr/bin/env python3
"""Which Xcode scheme the verifier builds and tests.

Usage: xcodebuild -list -json | xcode-scheme.py <project-dir>   → one scheme name, or nothing

`xcodebuild -list` on a workspace lists the schemes of its Swift packages too, and the first one that
was not named "<x>-Package" was taken: in a client iOS app that was Alamofire, a dependency with no
tests, and nine review rounds there came back "harness_failure" (Dec 2026). The order now:
  1. a scheme whose .xcscheme file is in the project's own folders (not Pods, SourcePackages, .build,
     DerivedData, Carthage, node_modules) and whose Test action has tests or a test plan — the one
     named after the project first;
  2. any scheme of the project's own folders, the one named after the project first;
  3. no scheme file of its own (schemes Xcode makes itself): the one named after the project, or one
     named after a target of the project;
  4. otherwise nothing — the verifier says no scheme was found rather than test someone else's code.
"""
import json
import os
import re
import sys

SKIP = {"Pods", "SourcePackages", ".build", "DerivedData", "Carthage", "node_modules", ".git", "checkouts", ".swiftpm"}


def own_schemes(proj):
    """{scheme name: has tests} for every .xcscheme file in the project's own folders."""
    out = {}
    for dp, dirs, files in os.walk(proj):
        dirs[:] = [d for d in dirs if d not in SKIP]
        for f in files:
            if not f.endswith(".xcscheme"):
                continue
            name = f[:-len(".xcscheme")]
            try:
                text = open(os.path.join(dp, f), encoding="utf-8", errors="replace").read()
            except OSError:
                text = ""
            m = re.search(r"<TestAction\b.*?</TestAction>", text, re.S)
            tests = bool(m and ("<TestableReference" in m.group(0) or "<TestPlanReference" in m.group(0)))
            out[name] = out.get(name, False) or tests
    return out


def main():
    proj = sys.argv[1]
    try:
        data = json.load(sys.stdin)
    except Exception:
        return 0
    c = data.get("project") or data.get("workspace") or {}
    schemes = c.get("schemes") or []
    if not schemes:
        return 0
    name = c.get("name") or ""
    own = own_schemes(proj)
    first = lambda xs: (name if name in xs else xs[0]) if xs else None
    mine = [s for s in schemes if s in own]
    pick = first([s for s in mine if own[s]]) or first(mine)
    if not pick and name in schemes:
        pick = name
    if not pick:
        targets = set(c.get("targets") or [])
        pick = first([s for s in schemes if s in targets])
    if pick:
        print(pick)
    return 0


if __name__ == "__main__":
    sys.exit(main())
