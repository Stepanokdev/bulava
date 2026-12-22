#!/bin/bash
# bench/live-design-eyes.sh writes in two folders of its own (a throwaway product, a throwaway
# supervisor state). When they cannot be made it stops before writing anything: an empty name would
# have made the product the current repository (git config, add -A, commit) and the state the
# person's real one (review of 22 Dec, REACH: data-loss).
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIVE="$ROOT/bench/live-design-eyes.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check(){ if eval "$2"; then echo "  ✅ $1"; pass=$((pass+1)); else echo "  ❌ $1 [$2]"; fail=$((fail+1)); fi; }

# Someone's repository with work in progress, as the current folder.
REPO="$TMP/repo"; mkdir -p "$REPO"
( cd "$REPO" && git init -q && git config user.email owner@x && git config user.name owner \
    && echo one > a.txt && git add a.txt && git commit -qm one && echo wip >> a.txt && echo new > b.txt )
before_head="$(git -C "$REPO" rev-parse HEAD)"; before_status="$(git -C "$REPO" status --porcelain)"
before_cfg="$(git -C "$REPO" config --local --list | sort)"
# The person's state, as if exported in the shell that runs it.
STATE="$TMP/state"; mkdir -p "$STATE/instances"; echo keep > "$STATE/instances/marker"
before_state="$(cd "$STATE" && find . | sort)"
# A Codex that records being called: nothing may reach it.
mkdir -p "$TMP/bin"; printf '#!/bin/bash\necho called >> "%s/codex-called"\nexit 0\n' "$TMP" > "$TMP/bin/codex"; chmod +x "$TMP/bin/codex"

mkdir -p "$REPO/tmp-inside"   # an existing folder inside the repository: a temp folder there is not the run's own
for bad in "$TMP/no/such/dir" "$TMP/repo/a.txt" "$REPO/tmp-inside"; do
  ( cd "$REPO" && TMPDIR="$bad" SUPERVISOR_STATE_DIR="$STATE" SUPERVISOR_CODEX_BIN="$TMP/bin/codex" PATH="$TMP/bin:$PATH" \
      bash "$LIVE" "$TMP/out-$RANDOM" > "$TMP/o.txt" 2>&1 ); rc=$?
  check "TMPDIR=$(basename "$bad"): stops with exit 2"   '[ "$rc" = 2 ]'
  check "…and says nothing was run"                       'grep -q "nothing was run" "$TMP/o.txt"'
  check "…the current repository's commits untouched"    '[ "$(git -C "$REPO" rev-parse HEAD)" = "$before_head" ]'
  check "…its work in progress untouched"                '[ "$(git -C "$REPO" status --porcelain)" = "$before_status" ]'
  check "…its git config untouched"                      '[ "$(git -C "$REPO" config --local --list | sort)" = "$before_cfg" ]'
  check "…the person's state untouched"                  '[ "$(cd "$STATE" && find . | sort)" = "$before_state" ]'
  check "…and Codex never called"                        '[ ! -e "$TMP/codex-called" ]'
done

echo
echo "live design eyes guard: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
