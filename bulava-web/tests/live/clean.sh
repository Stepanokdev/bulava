#!/bin/bash
# Runs as root on the server: removes the projects whose ids are given, and nothing else.
# Only folders the live checks make ("Live check …") are ever deleted.
set -uo pipefail
S=/home/bulava/.claude/supervisor
bu() { runuser -u bulava -- env -i $(grep -v '^#' /etc/bulava-web/engine.env | xargs) "$@"; }
db() { runuser -u bulava -- node --disable-warning=ExperimentalWarning -e '
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync("/var/lib/bulava-web/private/bulava.db", { timeout: 5000 }), [what, id] = process.argv.slice(1);
  if (what === "path") console.log(db.prepare("SELECT path FROM projects WHERE id=?").get(id)?.path ?? "");
  if (what === "chats") for (const c of db.prepare("SELECT id FROM chats WHERE project_id=?").all(id)) console.log(c.id);
  if (what === "hide") db.prepare("UPDATE projects SET archived=1 WHERE id=?").run(id);
  if (what === "drop") {
    db.exec("BEGIN IMMEDIATE");
    db.prepare("DELETE FROM items WHERE chat_id IN (SELECT id FROM chats WHERE project_id=?)").run(id);
    db.prepare("DELETE FROM chats WHERE project_id=?").run(id);
    db.prepare("DELETE FROM projects WHERE id=?").run(id);
    db.exec("COMMIT");
  }' "$@"; }
cd /home/bulava
bad=0
for id in "$@"; do
  [[ "$id" =~ ^[0-9a-f-]{36}$ ]] || { echo "not an id: $id"; bad=1; continue; }
  path="$(db path "$id")"
  name="${path#/opt/bulava-projects/}"
  [[ "$name" =~ ^live-check-[a-z0-9-]+$ ]] || { echo "left alone: $id"; bad=1; continue; }
  db hide "$id"; sleep 2 # the page stops looking at it first
  bu timeout 60 bash /opt/bulava-web/engine/bin/night-shift.sh stop "$path" --yes >/dev/null 2>&1
  for s in $(bu tmux -L bulava ls -F '#S' 2>/dev/null | grep -E "^night-$name-[0-9a-f]{12}$"); do bu tmux -L bulava kill-session -t "=$s"; done
  for c in $(db chats "$id"); do rm -rf "/var/lib/bulava-web/shared/uploads/$c" "/var/lib/bulava-web/shared/chats/$c"; done
  db drop "$id"
  find "$S/instances" "$S/undelivered" "$S/kept-checks" "$S/kept-pieces" -maxdepth 1 -regextype posix-extended -regex ".*/$name-[0-9a-f]{12}(\.jsonl)?" -exec rm -r {} +
  rm -rf "/home/bulava/.claude/projects/-opt-bulava-projects-$name" "/tmp/claude-$(id -u bulava)/-opt-bulava-projects-$name" "$path"
  [ -e "$path" ] && bad=1
done
exit $bad
