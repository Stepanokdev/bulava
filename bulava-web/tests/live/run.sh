#!/bin/bash
# Live checks against the deployed app with real models, then removal of what they created.
# Usage: tests/live/run.sh root@HOST DOMAIN check...     (ask answered turns crash restart work full modes models rounds ui dictation repos browser manage)
set -uo pipefail
cd "$(dirname "$0")/../.."
export PATH="$PWD/node_modules/node/bin:$PATH" # the project's own Node reads TypeScript
export SERVER="$1" BULAVA_URL="https://$2"; shift 2
T="$(mktemp -d)"; export BULAVA_MADE="$T/made"; : > "$BULAVA_MADE"
BULAVA_PASSWORD="$(ssh -o BatchMode=yes "$SERVER" cat /root/bulava-web-password)" || exit 1
export BULAVA_PASSWORD
clean() {
  trap - EXIT
  local rc=$1
  if [ -s "$BULAVA_MADE" ]; then
    ssh -o BatchMode=yes "$SERVER" "bash -s -- $(tr '\n' ' ' < "$BULAVA_MADE")" < tests/live/clean.sh && echo "cleaned $(wc -l < "$BULAVA_MADE" | tr -d ' ') projects" || { echo "FAIL cleaning"; rc=1; }
  fi
  # The passkey and sessions of these checks, by the name only they carry.
  ssh -o BatchMode=yes "$SERVER" "runuser -u bulava -- node --disable-warning=ExperimentalWarning -e 'const { DatabaseSync } = require(\"node:sqlite\"); const db = new DatabaseSync(\"/var/lib/bulava-web/private/bulava.db\", { timeout: 5000 }); for (const t of [\"passkeys\", \"sessions\"]) db.prepare(\"DELETE FROM \" + t + \" WHERE name=?\").run(\"BulavaLiveCheck\");'" || { echo "FAIL cleaning sign-ins"; rc=1; }
  rm -r "$T"; exit "$rc"
}
trap 'clean 1' EXIT; trap 'exit 1' INT TERM
rc=0; pids=()
for c in "$@"; do node "tests/live/$c.mjs" > "$T/$c.out" 2>&1 & pids+=($!); done
i=0
for c in "$@"; do wait "${pids[$i]}" || rc=1; i=$((i + 1)); echo "== $c"; cat "$T/$c.out"; done
clean "$rc"
