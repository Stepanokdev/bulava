#!/bin/bash
# Prepares the host once; safe to run again. Runs as root on the server, from the uploaded
# release folder: deploy/ and engine/ sit next to each other in it.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
ROOT=/opt/bulava-web
PROJECTS=/opt/bulava-projects
DATA=/var/lib/bulava-web

install -D -m 644 "$HERE/deploy/needrestart.conf" /etc/needrestart/conf.d/bulava.conf # before the first package
need=()
# bubblewrap: the packaged one has the AppArmor profile Codex needs to sandbox its reviewer.
for p in jq nodejs ripgrep build-essential openssl bubblewrap patch; do
  dpkg -s "$p" >/dev/null 2>&1 || need+=("$p")
done
[ -x /usr/bin/npm ] || need+=(npm) # NodeSource's nodejs brings its own, and the package npm conflicts with it
if [ ${#need[@]} -gt 0 ]; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${need[@]}"
fi
bash "$HERE/deploy/node.sh"

id bulava >/dev/null 2>&1 || useradd --system --create-home --home-dir /home/bulava --shell /bin/bash bulava
chmod 700 /home/bulava
install -d -m 755 -o root -g root "$ROOT" /etc/bulava-web
install -d -m 750 -o bulava -g bulava "$PROJECTS"
# private/ has to exist before the engine unit starts, or systemd has nothing to hide from the agents.
install -d -m 700 -o bulava -g bulava "$DATA" "$DATA/private" "$DATA/shared"
install -d -m 700 -o bulava -g bulava /home/bulava/.claude /home/bulava/.codex
install -d -m 755 -o bulava -g bulava /home/bulava/.local /home/bulava/.local/bin /home/bulava/.local/share /home/bulava/.local/share/claude /home/bulava/.local/share/claude/versions

# The engine is owned by root: an agent cannot rewrite the gates that check it.
if [ -d "$HERE/engine" ]; then
  # Our correction of the engine. One that no longer fits stops here, with the old engine still in place.
  patch --dry-run -s -p1 -d "$HERE/engine" < "$HERE/deploy/engine.patch"
  rsync -a --delete --chown=root:root "$HERE/engine/" "$ROOT/engine/"
  patch -s --no-backup-if-mismatch -p1 -d "$ROOT/engine" < "$HERE/deploy/engine.patch"
  # Read by the worker and by the reviewer alike.
  cat "$HERE/deploy/standards.md" >> "$ROOT/engine/supervisor/STANDARDS.md"
fi

# Claude Code and Codex, copied from the installs the owner already made for root.
if ! runuser -u bulava -- test -x /home/bulava/.local/bin/claude; then
  src="$(readlink -f /root/.local/bin/claude)"
  install -m 755 -o bulava -g bulava "$src" "/home/bulava/.local/share/claude/versions/$(basename "$src")"
  runuser -u bulava -- ln -sfn "/home/bulava/.local/share/claude/versions/$(basename "$src")" /home/bulava/.local/bin/claude
fi
if ! runuser -u bulava -- test -x /home/bulava/.local/bin/codex; then
  rsync -a --chown=bulava:bulava /root/.codex/packages /home/bulava/.codex/
  # The "current" link may name /root; point it at the copy.
  cur=/home/bulava/.codex/packages/standalone/current
  if [ -L "$cur" ]; then
    t="$(readlink "$cur")"; runuser -u bulava -- ln -sfn "${t/#\/root\//\/home\/bulava\/}" "$cur"
  fi
  runuser -u bulava -- ln -sfn "$cur/bin/codex" /home/bulava/.local/bin/codex
fi

# The owner's sign-ins, given to the service user. Only when it has none: a later run must not
# put an old token over one that has been refreshed since. Root's own copies stay as they are.
[ -s /home/bulava/.claude/.credentials.json ] || install -m 600 -o bulava -g bulava /root/.claude/.credentials.json /home/bulava/.claude/.credentials.json
[ -s /home/bulava/.codex/auth.json ] || install -m 600 -o bulava -g bulava /root/.codex/auth.json /home/bulava/.codex/auth.json
if [ ! -s /home/bulava/.claude.json ]; then
  # Account and onboarding only — not root's project list.
  jq 'del(.projects)' /root/.claude.json > /home/bulava/.claude.json
  chown bulava:bulava /home/bulava/.claude.json; chmod 600 /home/bulava/.claude.json
fi
runuser -u bulava -- env HOME=/home/bulava git config --global --get user.name  >/dev/null || runuser -u bulava -- env HOME=/home/bulava git config --global user.name "Bulava"
runuser -u bulava -- env HOME=/home/bulava git config --global --get user.email >/dev/null || runuser -u bulava -- env HOME=/home/bulava git config --global user.email "bulava@localhost"
runuser -u bulava -- env HOME=/home/bulava git config --global init.defaultBranch main

install -m 644 "$HERE/deploy/engine.env" /etc/bulava-web/engine.env
install -m 644 "$HERE/deploy/bulava-engine.service" /etc/systemd/system/bulava-engine.service

runuser -u bulava -- env -i $(grep -v '^#' /etc/bulava-web/engine.env | xargs) bash "$ROOT/engine/install.sh"

bash "$HERE/deploy/docker.sh" # after engine.env was put in place: it adds DOCKER_HOST there
bash "$HERE/deploy/browser.sh"

# The design skill the standards above name.
as_bulava() { runuser -u bulava -- env -i $(grep -v '^#' /etc/bulava-web/engine.env | xargs) "$@"; }
if ! as_bulava claude plugin list 2>/dev/null | grep -q 'frontend-design@'; then
  as_bulava claude plugin marketplace add anthropics/claude-plugins-official
  as_bulava claude plugin install frontend-design@claude-plugins-official
fi

systemctl daemon-reload
systemctl enable --now bulava-engine.service
echo "provisioned"
