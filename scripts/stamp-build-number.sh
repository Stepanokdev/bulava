#!/bin/sh
# A build that does not carry a release's number is given the minute it was built, in the form a
# release's number has.
#
# scripts/release.sh numbers a release with the minute it was built, and when two copies of Bulava
# meet, the one with the lower number quits (`SingleInstance`). Every other build was «1», lower than
# any release: on 4 Oct an installed 1.10 that was opened quit a Debug build with newer code in the
# middle of an automation's run, then wrote the conversations back without the fields it did not
# know. The copies already installed read this number as it is, so the number itself has to be
# right — nothing a newer app does can change how an older one reads it.
set -eu

PLIST="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
[ -f "$PLIST" ] || { echo "error: no Info.plist at $PLIST"; exit 1; }

# A release's own number, given on the command line, is the release's.
case "${CURRENT_PROJECT_VERSION:-}" in
  [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9])
    echo "build number ${CURRENT_PROJECT_VERSION} kept (a release's)"
    exit 0 ;;
esac

# One number for the whole build: the app and the widget extension inside it are stamped by their
# own targets, a moment apart, and an extension whose number differs from its app's is one macOS
# warns about. The first target of a build writes the minute down; the next one, within ten
# minutes, reads it.
SHARED="${SYMROOT:-$TARGET_BUILD_DIR}/bulava-build-stamp"
if [ -f "$SHARED" ] && [ $(( $(date +%s) - $(stat -f %m "$SHARED") )) -lt 600 ]; then
  STAMP="$(cat "$SHARED")"
else
  STAMP="$(date +%Y%m%d%H%M)"
  printf '%s\n' "$STAMP" > "$SHARED"
fi
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $STAMP" "$PLIST"
echo "build number ${CURRENT_PROJECT_VERSION:-?} → $STAMP"
# The widget extension's phase names this file as its output, so the build waits for the stamp
# before it copies the extension into the app.
[ -n "${DERIVED_FILE_DIR:-}" ] && mkdir -p "$DERIVED_FILE_DIR" && printf '%s\n' "$STAMP" > "$DERIVED_FILE_DIR/build-number-stamped" || true
