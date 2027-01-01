#!/bin/bash
# Builds here, ships to the server and restarts only the page. Running work is not interrupted.
# Usage: deploy/deploy.sh root@host domain        (deploy/provision.sh has to have run there once)
set -euo pipefail
cd "$(dirname "$0")/.."
HOST="${1:?usage: deploy.sh root@host domain}"
DOMAIN="${2:?usage: deploy.sh root@host domain}"
[[ "$DOMAIN" =~ ^[a-z0-9.-]+$ ]] || { echo "bad domain" >&2; exit 1; }

read -r RELEASE COMMIT < deploy/engine.version
PATH="$PWD/node_modules/node/bin:$PWD/node_modules/.bin:$PATH" npm run build --silent
ssh "$HOST" 'mkdir -p /opt/bulava-web/app.new'
rsync -a --delete dist/ "$HOST:/opt/bulava-web/app.new/"
rsync -a deploy/ "$HOST:/root/bulava-release/deploy/"
ssh "$HOST" DOMAIN="$DOMAIN" RELEASE="$RELEASE" VERSION="$COMMIT" 'bash -s' <<'REMOTE'
set -euo pipefail
D=/root/bulava-release/deploy
bash "$D/node.sh"
ADDRESS="$(docker network inspect traefik-public -f '{{(index .IPAM.Config 0).Gateway}}')"
chown -R root:root /opt/bulava-web/app.new
chmod -R u=rwX,go=rX /opt/bulava-web/app.new
install -d -o bulava -g bulava -m 700 /var/lib/bulava-web /var/lib/bulava-web/private /var/lib/bulava-web/shared

install -m 755 "$D/bulava-web" /usr/local/bin/bulava-web
# Before anything changes for the running page: it keeps its dictation until the new one has got a recording through OpenAI.
if [ -d /opt/bulava-web/app ]; then
  ffmpeg -v error -nostdin -f lavfi -i sine=duration=1 -c:a libopus -f webm pipe:1 | bulava-web check-dictation || {
    echo "not deployed: the reason is above. For a missing or refused key run bulava-web set-openai-key on the server, then deploy again" >&2; exit 1; }
fi

cat > /etc/bulava-web/web.env <<ENV
BULAVA_HOST=$ADDRESS
BULAVA_PORT=8787
BULAVA_ORIGIN=https://$DOMAIN
BULAVA_PRIVATE_DIR=/var/lib/bulava-web/private
BULAVA_SHARED_DIR=/var/lib/bulava-web/shared
BULAVA_PROJECTS_DIR=/opt/bulava-projects
BULAVA_ENGINE_BIN=/opt/bulava-web/engine/bin
BULAVA_ENGINE_VERSION=$VERSION
BULAVA_ENGINE_RELEASE=$RELEASE
BULAVA_WEB_ROOT=/opt/bulava-web/app/web
ENV
cmp -s "$D/bulava-web.service" /etc/systemd/system/bulava-web.service || { install -m 644 "$D/bulava-web.service" /etc/systemd/system/; systemctl daemon-reload; }

# Before anything is installed: a package must not end the agents' work.
install -D -m 644 "$D/needrestart.conf" /etc/needrestart/conf.d/bulava.conf
# Before the new page is in place: if one of these fails, the old page goes on working.
bash "$D/docker.sh"
bash "$D/browser.sh"

rm -rf /opt/bulava-web/app.old
[ -d /opt/bulava-web/app ] && mv /opt/bulava-web/app /opt/bulava-web/app.old
mv /opt/bulava-web/app.new /opt/bulava-web/app

if [ ! -s /var/lib/bulava-web/private/password.json ]; then
  # Readable by root alone; the page keeps only a hash.
  (umask 077; openssl rand -base64 18 | tr -d '/+=\n' > /root/bulava-web-password)
  runuser -u bulava -- env BULAVA_PRIVATE_DIR=/var/lib/bulava-web/private BULAVA_SHARED_DIR=/var/lib/bulava-web/shared \
    /usr/bin/node --disable-warning=ExperimentalWarning /opt/bulava-web/app/server.mjs set-password < /root/bulava-web-password
fi
systemctl enable -q bulava-web
systemctl restart bulava-web
for _ in $(seq 40); do curl -fsS "http://$ADDRESS:8787/api/health" >/dev/null 2>&1 && ok=1 && break; sleep 0.25; done
[ "${ok:-}" = 1 ] || { journalctl -u bulava-web -n 30 --no-pager; exit 1; }
sed "s/__DOMAIN__/$DOMAIN/; s/__ADDRESS__/$ADDRESS/" "$D/traefik.yml" > /opt/traefik/dynamic/.bulava.new
cmp -s /opt/traefik/dynamic/.bulava.new /opt/traefik/dynamic/bulava.yml && rm /opt/traefik/dynamic/.bulava.new || mv /opt/traefik/dynamic/.bulava.new /opt/traefik/dynamic/bulava.yml
echo "running at https://$DOMAIN"
[ -s /var/lib/bulava-web/private/openai-key ] || echo "dictation is off until it has an OpenAI key: run bulava-web set-openai-key on the server"
[ -n "$(runuser -u bulava -- /usr/bin/node --disable-warning=ExperimentalWarning -e 'const {DatabaseSync}=require("node:sqlite");console.log(new DatabaseSync("/var/lib/bulava-web/private/bulava.db").prepare("SELECT id FROM passkeys LIMIT 1").get()?.id??"")')" ] || echo "nobody can sign in yet: run bulava-web passkey-link on the server and open the link"
REMOTE
