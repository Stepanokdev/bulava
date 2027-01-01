#!/bin/bash
# What deploy/engine.patch is for: the gate tells what the reviewer saw from what it did not, and a message ends the Stop before
# it but not one pressed while it is being typed. Usage: engine-patch.sh ENGINE_FOLDER
. "$1/bin/lib/review-eyes.sh"; bad=0
yes() { review_saw_something "SEEN: $1" || { echo "MISSED: $1"; bad=1; }; }; no() { ! review_saw_something "SEEN: $1" || { echo "WRONG: $1"; bad=1; }; }
yes "Frames 1–2 — earlier desktop and phone layouts show “Brewing”. Frames 3–5 — final design."
yes "Frames 1, 2 and 5 — “Tea timer” above a green button."; yes "frame 1 — centered heading"; yes "frame 1 — 3 buttons in a row"; yes "Кадри 1–3 — кнопка зелена"; yes "http://127.0.0.1:4173/ — the form"
no "NOTHING"; no "Frames 1–2 — failed to load"; no "Frames 1 and 2 — unavailable"; no "frames — none attached"; no "Frames 1–2"

# The engine's own worker-send.sh. Only the terminal is a stand-in: $TYPED runs where the text would be typed, and its code is the answer.
T="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$T"' EXIT
cp -R "$1" "$T/engine"; mkdir -p "$T/home/.claude" "$T/path" "$T/project"; ENGINE="$T/engine/bin"
cat >> "$ENGINE/supervisor-lib.sh" <<'LIB'
_turn_running() { return 1; }
inject_task() { eval "$TYPED"; }
LIB
printf '#!/bin/bash\n[ "$1" = has-session ] && [ -e "%s/alive" ]\n' "$T" > "$T/path/tmux"
# What `resume` leaves: the old folder is gone, and the new one knows nothing of the Stop.
printf '#!/bin/bash\nrm -rf "$I"; mkdir -p "$I"; echo r2 > "$I/run-id"; : > "%s/alive"\n' "$T" > "$T/path/night-shift"
chmod +x "$T/path/"*
send() { # $1 = live | resumed, $2 = what happens while the text is typed; prints the tier and whether the chat is stopped after
  export HOME="$T/home" SUPERVISOR_STATE_DIR="$T/state" SUPERVISOR_NIGHT_SHIFT_CMD="$T/path/night-shift" TYPED="$2" PATH="$T/path:$PATH"
  I="$(. "$ENGINE/supervisor-lib.sh" >/dev/null 2>&1; instance_dir "$(slug_for "$T/project")")"; export I
  rm -rf "$I" "$T/alive"; mkdir -p "$I"; echo r1 > "$I/run-id"; [ "$1" = live ] && : > "$T/alive"
  : > "$I/director-stopped"; touch -t 202601010000 "$I/director-stopped"
  bash "$ENGINE/worker-send.sh" --message-id m1 "$T/project" s1 - r1 "go on" 2>/dev/null | sed -n 's/^TIER=//p' | tr '\n' ' '
  [ -e "$I/director-stopped" ] && printf stopped || printf going
  ls "$I" | grep -q 'director-stopped\.' && printf ' LEFTOVER'
}
is() { local got; got="$(send "$1" "$2")"; [ "$got" = "$3" ] || { echo "WRONG: $1, $4: $got, not $3"; bad=1; }; }
is live 'true' "live going" "a message after Stop"
is live ': > "$I/director-stopped"' "live stopped" "Stop while it is typed"
is live 'rm "$I/director-stopped"; : > "$I/director-stopped"' "live stopped" "a new Stop in place of the old"
is live 'return 1' "queued stopped" "a message that was not taken"
is resumed 'true' "resumed going" "a message after Stop"
is resumed ': > "$I/director-stopped"' "resumed stopped" "Stop while it is typed"
exit $bad
