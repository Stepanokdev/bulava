#!/bin/bash
# The one Node the page runs on: /usr/bin/node, for the service and for every command here. Older ones have no node:sqlite, or
# not all of it that is used. Runs as root on the server, before anything is replaced; it only looks.
set -euo pipefail
/usr/bin/node -e 'const [a, b] = process.versions.node.split(".").map(Number); process.exit(a > 22 || (a === 22 && b >= 16) ? 0 : 1)' 2>/dev/null || {
  echo "/usr/bin/node is $(/usr/bin/node --version 2>/dev/null || echo missing), and Bulava Web needs 22.16 or newer: see \"What the server needs\" in README.md" >&2; exit 1; }
