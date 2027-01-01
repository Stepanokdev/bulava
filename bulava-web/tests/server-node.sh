#!/bin/bash
# The Node a clean server gets. The real deploy/provision.sh runs in fresh Ubuntu containers: on 24.04 it stops at Node 18; on 24.04 with
# NodeSource's Node 22 and on 26.04 it goes on, and the built server, started by the unit's own command, answers /api/health.
# Provisioning ends where it copies Claude Code from root, which a container does not have; systemd, Docker and Traefik are not tried.
# Needs Docker and `npm run build`. Usage: tests/server-node.sh
set -uo pipefail
cd "$(dirname "$0")/.."
docker info >/dev/null 2>&1 || { echo "FAIL Docker is not running"; exit 1; }
[ -f dist/server.mjs ] || { echo "FAIL run npm run build first"; exit 1; }
T="$(mktemp -d)"; trap 'rm -r "$T"' EXIT
cat > "$T/inside" <<'IN'
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
fail() { echo "FAIL $1"; tail -15 /tmp/out; exit 1; }
# What Ubuntu Server has and the container image does not.
{ apt-get update -qq && apt-get install -y -qq --no-install-recommends curl ca-certificates rsync; } >/tmp/out 2>&1 || fail "the container has no packages"
if [ "$1" = nodesource ]; then { curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt-get install -y -qq nodejs; } >/tmp/out 2>&1 || fail "NodeSource"; fi
mkdir -p /root/bulava-release; cp -R /src/engine /src/deploy /root/bulava-release/
bash /root/bulava-release/deploy/provision.sh >/tmp/out 2>&1
if [ "$1" = old ]; then
  grep -q 'needs 22.16 or newer' /tmp/out || fail "an old Node is not named"
  ! id bulava >/dev/null 2>&1 && [ ! -e /opt/bulava-web ] || fail "something was installed with an old Node"
  echo "ok   $(/usr/bin/node --version): stopped, nothing installed"; exit 0
fi
[ -f /opt/bulava-web/engine/bin/night-shift.sh ] || fail "provisioning did not reach the engine"
mkdir -p /opt/bulava-web/app; cp -R /src/dist/. /opt/bulava-web/app/; install -m 755 /src/deploy/bulava-web /usr/local/bin/bulava-web
cp /src/deploy/engine.env /etc/bulava-web/engine.env
printf '%s\n' BULAVA_HOST=127.0.0.1 BULAVA_PORT=8787 BULAVA_ORIGIN=https://bulava.test BULAVA_PRIVATE_DIR=/var/lib/bulava-web/private \
  BULAVA_SHARED_DIR=/var/lib/bulava-web/shared BULAVA_PROJECTS_DIR=/opt/bulava-projects BULAVA_ENGINE_BIN=/opt/bulava-web/engine/bin \
  BULAVA_WEB_ROOT=/opt/bulava-web/app/web > /etc/bulava-web/web.env
echo "a long test password" | bulava-web set-password >/tmp/out 2>&1 || fail "bulava-web set-password"
start="$(sed -n 's/^ExecStart=//p' /src/deploy/bulava-web.service)"
cd /var/lib/bulava-web; runuser -u bulava -- env $(cat /etc/bulava-web/engine.env /etc/bulava-web/web.env | xargs) $start >/tmp/out 2>&1 &
for _ in $(seq 40); do got="$(curl -fsS http://127.0.0.1:8787/api/health 2>/dev/null)" && break; sleep 0.25; done
[ "${got:-}" = '{"ok":true}' ] || fail "no answer from /api/health"
echo "ok   $(/usr/bin/node --version): the server answers /api/health"
IN
try() { # name, image, case
  docker run --rm -v "$PWD/deploy:/src/deploy:ro" -v "$PWD/dist:/src/dist:ro" -v "$PWD/../engine:/src/engine:ro" -v "$T/inside:/inside:ro" "$2" bash /inside "$3" > "$T/$3" 2>&1
  local rc=$?; sed "s/^/$1: /" "$T/$3"; return $rc
}
pids=(); rc=0
try "Ubuntu 24.04" ubuntu:24.04 old & pids+=($!)
try "Ubuntu 24.04 with NodeSource" ubuntu:24.04 nodesource & pids+=($!)
try "Ubuntu 26.04" ubuntu:26.04 new & pids+=($!)
for p in "${pids[@]}"; do wait "$p" || rc=1; done
exit $rc
