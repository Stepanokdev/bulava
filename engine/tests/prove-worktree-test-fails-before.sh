#!/bin/bash
# The proof that tests/test-extra-repo-worktree.sh tests what it says: run against the engine as it
# was before the fix (2b4ebf748 by default), it must fail exactly where that engine lost the work —
# the worktree missing from the run, the base on the old branch, upstream news in front of the
# reviewer, a pushed first commit hidden. Exit 0 only when every one of those fails there and the
# same test passes on this tree.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "$ROOT/.." && pwd)"
REF="${1:-2b4ebf748}"
OLD="$(mktemp -d)"; trap 'rm -rf "$OLD"' EXIT
git -C "$REPO" archive "$REF" engine | tar -x -C "$OLD" || { echo "cannot read engine at $REF"; exit 2; }
cp "$ROOT/tests/test-extra-repo-worktree.sh" "$OLD/engine/tests/"
before="$(bash "$OLD/engine/tests/test-extra-repo-worktree.sh" 2>&1)"
now="$(bash "$ROOT/tests/test-extra-repo-worktree.sh" 2>&1)"
rc=0
for want in "❌ reviewed, not «no diff»" "❌ the worktree is one of the run repositories" \
            "❌ measured from upstream/develop, not the old branch" "❌ …and none of the three old branch files" \
            "❌ measured from the newer upstream/develop it was opened from" "❌ …and not upstream news nobody in this run wrote" \
            "❌ the worktree is still the run work"; do
  if printf '%s\n' "$before" | grep -qF -- "$want"; then echo "fails at $REF as it should: ${want#❌ }"
  else echo "DID NOT FAIL at $REF: ${want#❌ }"; rc=1; fi
done
printf '%s\n' "$before" | tail -1 | sed "s/^/at $REF: /"
if printf '%s\n' "$now" | tail -1 | grep -q ' 0 failed'; then printf '%s\n' "$now" | tail -1 | sed 's/^/now: /'
else echo "the test does not pass on this tree:"; printf '%s\n' "$now" | grep '❌'; rc=1; fi
exit "$rc"
