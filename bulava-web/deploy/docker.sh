#!/bin/bash
# Gives the agents a Docker of their own. Runs as root on the server; safe to run again, and a run that finds
# everything in place only checks. It is rootless: the daemon is the user bulava's, so it cannot see the server's own
# containers, and a container's root is no more than that user. The server's Docker is not touched.
set -euo pipefail
OWNER=bulava
ID="$(id -u "$OWNER")"
SOCKET="/run/user/$ID/docker.sock"

need=()
for p in uidmap slirp4netns docker-ce-rootless-extras; do dpkg -s "$p" >/dev/null 2>&1 || need+=("$p"); done
if [ ${#need[@]} -gt 0 ]; then
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${need[@]}"
fi

# The ids a container's other users become. After every range already given out, so nobody shares one.
for f in /etc/subuid /etc/subgid; do
  grep -q "^$OWNER:" "$f" 2>/dev/null || {
    start="$(awk -F: 'BEGIN { m = 524288 } $2 + $3 > m { m = $2 + $3 } END { print m }' "$f" 2>/dev/null || echo 524288)"
    echo "$OWNER:$start:65536" >> "$f"
  }
done

put() { # file, content on stdin; true when it changed
  local new; new="$(mktemp)"; cat > "$new"
  if cmp -s "$new" "$1"; then rm "$new"; return 1; fi
  install -D -m 644 "$new" "$1"; rm "$new"
}
changed=0
# The user's service manager runs the daemon, so what is hidden from it is hidden from every container too.
put "/etc/systemd/system/user@$ID.service.d/bulava.conf" <<CONF && changed=1
[Service]
InaccessiblePaths=-/opt/traefik -/opt/containerd -/run/docker.sock -/root -/var/lib/bulava-web/private
Delegate=cpu cpuset io memory pids
CONF
# Containers may fill this much and no more: the other sites on this server keep the rest.
put "/etc/systemd/system/user-$ID.slice.d/bulava.conf" <<CONF && changed=1
[Slice]
MemoryMax=65%
CPUWeight=50
CONF
[ "$changed" = 0 ] || systemctl daemon-reload

loginctl enable-linger "$OWNER"
if [ "$changed" = 1 ] || ! systemctl is-active -q "user@$ID.service"; then systemctl restart "user@$ID.service"; fi
as_owner() { runuser -u "$OWNER" -- env -i HOME="/home/$OWNER" USER="$OWNER" LANG=C.UTF-8 PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin XDG_RUNTIME_DIR="/run/user/$ID" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$ID/bus" "$@"; }
cd /

as_owner mkdir -p "/home/$OWNER/.config/docker"
# Published ports open on this machine only, whatever a compose file leaves out. The build cache cleans itself.
# The folder is the agents' own, so the file is read and replaced as their user: root following a link there could write anywhere.
same=0
as_owner sh -c 'set -e; cd ~/.config/docker; new="$(mktemp ./.daemon.XXXXXX)"; cat > "$new"
  if cmp -s "$new" daemon.json; then rm "$new"; exit 9; fi; mv -fT "$new" daemon.json' <<'CONF' || same=$?
{
  "ip": "127.0.0.1",
  "default-network-opts": { "bridge": { "com.docker.network.bridge.host_binding_ipv4": "127.0.0.1" } },
  "builder": { "gc": { "enabled": true, "defaultKeepStorage": "20GB" } },
  "log-opts": { "max-size": "20m", "max-file": "3" }
}
CONF
case "$same" in 0) changed=1 ;; 9) ;; *) echo "the agents' Docker settings could not be written" >&2; exit 1 ;; esac

as_owner test -f "/home/$OWNER/.config/systemd/user/docker.service" || as_owner dockerd-rootless-setuptool.sh install
as_owner systemctl --user enable -q docker
as_owner systemctl --user reset-failed docker 2>/dev/null || true # or systemd refuses a daemon that failed too often
if [ "$changed" = 1 ]; then as_owner systemctl --user restart docker; else as_owner systemctl --user start docker; fi
for _ in $(seq 60); do as_owner docker -H "unix://$SOCKET" info >/dev/null 2>&1 && ok=1 && break; sleep 0.5; done
[ "${ok:-}" = 1 ] || { journalctl "_UID=$ID" --user-unit docker -n 30 --no-pager; exit 1; }

# For programs that do not read Docker's contexts. The running tmux server learns it for the sessions it opens next.
grep -qx "DOCKER_HOST=unix://$SOCKET" /etc/bulava-web/engine.env || {
  sed -i '/^DOCKER_HOST=/d' /etc/bulava-web/engine.env
  echo "DOCKER_HOST=unix://$SOCKET" >> /etc/bulava-web/engine.env
}
as_owner tmux -L bulava set-environment -g DOCKER_HOST "unix://$SOCKET" 2>/dev/null || true
echo "the agents' Docker is running"
