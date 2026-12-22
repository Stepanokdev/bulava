# Review bench

Real review rounds through the real gate, to see what a change to the gate would have done on
work that actually happened — before it ships.

Every round the gate sent back to a worker is kept in the worker's Claude Code transcript. The bench
takes the reviewer's answer out of each round and gives it back to `hooks/review-gate.sh` through a
fake Codex, round after round, with a simulated worker committing in between. Two engine trees
replayed on the same cases show where they part.

```
# cases (real task text and code: keep them out of any repository)
bench/build-cases.py ~/bench-cases [--judged findings-judged.json --sample findings-sample.json]

# an engine tree: the working copy, or an older commit
git archive <ref> engine | tar -x -C /tmp/eng-<ref>

bench/run.py /tmp/eng-<ref>/engine ~/bench-cases ~/bench-results/base     # ~6 min for 360 cases
bench/run.py ./engine            ~/bench-cases ~/bench-results/cand
bench/compare.py ~/bench-cases ~/bench-results/base ~/bench-results/cand --md diff.md
```

`run.py` prints the replay's fidelity: on rounds where the gate asked for the same kind of answer the
reviewer gave (a first reading, a team, a fix check), the share it sent back, as the recorded gate
did.

`compare.py` reads each case only up to the first round where the two engines differ. The recorded
answers after it were written for work the candidate would not have asked for, so what follows is
not measured. Each case reports:

- the first divergence, and what the candidate did there;
- known blockers it lost: an item a blind judge marked merge-blocking, or one marked
  `REACH: data-loss`, that the base sent back and the candidate passed or stopped sending back as
  blocking. Parking for a person is not a loss;
- the items it demoted, with the judge's label;
- an upper bound on the rounds it saves when it ends a case earlier.

What it cannot show: the worker's fixes are the recorded ones, so a candidate that asks for
different work is measured only up to that point. Nor a change to what the reviewer is asked to write:
the recorded answers were given to the old question. Such a change is measured live, with the real
reviewer on real snapshots (`bench/live-compare.sh`; the rule "a blocking item names its TRIGGER" was
measured so in Dec 2026 and removed). The verifier is off in a replay: checks are pinned by the
engine's own tests.

Live (`live-case.sh`, `live-compare.sh`, `live-score.py`): the reviewer reads the snapshot, the
person's last whole turns, the worker's real last report, and the piece open at that review with its
criteria. With `LIVE_EVIDENCE=<dir>` both engines read the same verifier evidence: a first pass with
`LIVE_EVIDENCE_ONLY=1` runs the real verifier once per case (at most `LIVE_VERIFY_SECS`), with the
checks the worker registered for that task (`add-check`) whose every path is in the repository, the
project's installed dependencies borrowed and the snapshot's code first on the Python path;
`LIVE_VERIFY_SKIP_REPOS` lists repositories whose verifier must not run on this Mac. `tests/test-bench-replay.sh` pins the bench on a made-up session.

Design and eyes, live (`live-design-eyes.sh OUT_DIR`, 5–15 min on the real Codex): a one-page site
served on 127.0.0.1; `consult-codex --design` asks Codex for a hero with a new illustration made by
his imagegen; the patch is applied and committed; the real gate reviews it with one Codex reviewer
and its own browser; `codex-screens.py` reads the reviewer's session under `~/.codex/sessions` and
writes the screenshots it looked at (the pictures its browser calls handed the model, whole — the
copy inside a logged tool result is cut when long). Exit 0 only when the image is in the project,
the patch applied, the reviewer opened the page and took screenshots, its answer says what it saw
and the gate did not mark the work "not checked visually". `tests/test-codex-screens.sh` pins the
log reader on made-up sessions.
