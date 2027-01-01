#!/bin/bash
# Gives the agents eyes: Google Chrome without a window, the tools to drive it, and ffmpeg for clips of a page.
# Claude gets it as the MCP server `browser`; the engine finds the same Chrome for Codex's review and for `web-shot`.
# Runs as root on the server from both provision.sh and deploy.sh; when everything is in place it only checks.
set -euo pipefail
MCP=1.10.1 # the version the engine names (bin/lib/review-eyes.sh): its `npx` then finds this copy and downloads nothing
umask 022

# Google's own package: Ubuntu's Chromium is a snap, which does not start inside the agents' service. The first copy comes from a
# source named here; the package then brings a source of its own and keeps it, so this one goes.
FIRST=/etc/apt/sources.list.d/bulava-chrome.list
if ! dpkg -s google-chrome-stable >/dev/null 2>&1; then
  key="$(mktemp)"
  curl -fsSL --retry 3 -o "$key" https://dl.google.com/linux/linux_signing_key.pub
  gpg --show-keys --with-colons "$key" 2>/dev/null | grep -q '^fpr:.*:EB4C1BFD4F042F6DDDCCEC917721F63BD38B4796:' || { echo "this is not Google's signing key" >&2; exit 1; }
  install -D -m 644 "$key" /etc/apt/keyrings/bulava-chrome.asc; rm "$key"
  echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/bulava-chrome.asc] https://dl.google.com/linux/chrome/deb/ stable main" > "$FIRST"
fi
# A browser that opens any page has to get its security fixes by itself, as the system's own packages do.
echo 'Unattended-Upgrade::Origins-Pattern { "origin=Google LLC,suite=stable"; };' > /etc/apt/apt.conf.d/51bulava-chrome

need=()
# The fonts are for what pages do not bring with them: other alphabets and emoji would be empty boxes on a screenshot.
for p in google-chrome-stable ffmpeg fontconfig fonts-liberation fonts-noto-core fonts-noto-color-emoji; do dpkg -s "$p" >/dev/null 2>&1 || need+=("$p"); done
if [ ${#need[@]} -gt 0 ]; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${need[@]}"
fi
[ ! -s /etc/apt/sources.list.d/google-chrome.sources ] || rm -f "$FIRST" /etc/apt/keyrings/bulava-chrome.asc

[ "$(jq -r .version /usr/local/lib/node_modules/chrome-devtools-mcp/package.json 2>/dev/null)" = "$MCP" ] || npm install -g --silent --no-fund --no-audit "chrome-devtools-mcp@$MCP"

# For every session of Claude's, in its own settings: the engine gives a chat a browser only beside the Mac app.
# Each session has a Chrome and an empty profile to itself; Chrome starts with the first page it opens.
as_bulava() { runuser -u bulava -- env -i HOME=/home/bulava USER=bulava LANG=C.UTF-8 PATH=/home/bulava/.local/bin:/usr/local/bin:/usr/bin:/bin "$@"; }
cd /
want='["--headless","--isolated","--viewport","1280x800","--no-usage-statistics","--no-performance-crux"]'
have="$(as_bulava jq -c '.mcpServers.browser | select(.command == "chrome-devtools-mcp") | .args' /home/bulava/.claude.json 2>/dev/null || true)"
if [ "$have" != "$want" ]; then
  as_bulava claude mcp remove -s user browser >/dev/null 2>&1 || true
  mapfile -t args < <(jq -r '.[]' <<< "$want")
  as_bulava claude mcp add -s user browser -- chrome-devtools-mcp "${args[@]}" >/dev/null
fi

# Allowed whole, so that a chat does not stop at a question about each click. The file is the agents' own: written as their user.
as_bulava bash -c 'set -e; cd ~/.claude; [ -s settings.json ] || echo "{}" > settings.json
  jq -e "(.permissions.allow // []) | index(\"mcp__browser\")" settings.json >/dev/null && exit 0
  new="$(mktemp ./.settings.XXXXXX)"; jq ".permissions.allow = ((.permissions.allow // []) + [\"mcp__browser\"])" settings.json > "$new"; mv -fT "$new" settings.json'

# Seen working, not only installed: as the agents' user, held as their service is, with Chrome's own sandbox on.
out="$(as_bulava mktemp -d)"
systemd-run -q --wait --pipe --collect -p User=bulava -p NoNewPrivileges=true -p Environment=HOME=/home/bulava \
  timeout 60 google-chrome --headless --user-data-dir="$out/profile" --screenshot="$out/page.png" 'data:text/html,<h1>ok' >"$out.log" 2>&1 || true
if ! [ -s "$out/page.png" ]; then tail -20 "$out.log" >&2; rm -rf "$out" "$out.log"; echo "Chrome does not start for the agents" >&2; exit 1; fi
rm -rf "$out" "$out.log"
echo "the agents' browser is ready"
