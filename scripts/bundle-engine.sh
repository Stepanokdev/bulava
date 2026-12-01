#!/bin/sh
# Put the engine inside the app, so installing the app is the whole installation.
#
# Whoever installs Bulava must get the engine the app was built against: the app calls these
# scripts by name and reads their output, and a version skew between them is the worst class of
# bug — it cannot be reproduced from either side alone.
set -eu

SRC="$SRCROOT/engine"
DST="$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/engine"

[ -d "$SRC" ] || { echo "error: engine/ not found at $SRC"; exit 1; }
mkdir -p "$(dirname "$DST")"

rsync -a --delete \
  --exclude '.git' --exclude '__pycache__' --exclude '*.pyc' \
  --exclude 'supervisor/memory' \
  --exclude 'supervisor/qa-history.jsonl' \
  --exclude '*.backup-*' --exclude '.DS_Store' \
  "$SRC/" "$DST/"

# Stamped with the SAME number the app itself carries, so an installed copy left behind by an older
# app is recognised as stale instead of quietly answering for the new one.
#
# This must equal the app's `CFBundleVersion`. The app is stamped by scripts/stamp-build-number.sh:
# a release's 12-digit number is kept, otherwise the minute of the build, shared between every phase
# of the build through one file. `CURRENT_PROJECT_VERSION` is «1» in the project, so writing it here
# gave the engine «1» while the app got the minute — and `installedIsStale` then read «202610… < 1»
# as false and never updated the engine. Reading the same shared stamp keeps the two in step whatever
# order the two build phases run in: whoever runs first writes the minute, the other reads it.
engine_build_number() {
  case "${CURRENT_PROJECT_VERSION:-}" in
    [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) printf '%s\n' "$CURRENT_PROJECT_VERSION"; return ;;
  esac
  shared="${SYMROOT:-$TARGET_BUILD_DIR}/bulava-build-stamp"
  if [ -f "$shared" ] && [ $(( $(date +%s) - $(stat -f %m "$shared") )) -lt 600 ]; then
    cat "$shared"
  else
    s="$(date +%Y%m%d%H%M)"; printf '%s\n' "$s" > "$shared"; printf '%s\n' "$s"
  fi
}
NUM="$(engine_build_number)"
printf '%s\n' "$NUM" > "$DST/.engine-version"
echo "engine bundled → $DST (build $NUM)"
