#!/bin/bash
# A quick chat: a conversation that is answered, not handed in. Bulava signs for the folder AND the
# Claude session, and the gate then ends every turn with no Codex round and nothing asked about an
# outcome, while saying plainly that nobody reviewed it.
#
# Pinned:
#   1. Several turns in a row end at once, and so does one after the instance folder was made anew
#      (a resume): the record lives beside the instances and the session id stays the same.
#   2. It is written down as unreviewed: reviewer "gate", Codex's part "unreviewed".
#   3. A declaration does not govern it: a `blocked` left behind does not park the next answer.
#   4. No record, a record signed by another key, one for another session in the same folder, an
#      unattended run, or a folder with git commits: the ordinary way.
#   5. A message that came while the turn ran is handed over at its end.
#   6. The run cannot write the record from its shell.
set -u
BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../bin" && pwd)"
ROOT="$(cd "$BIN_DIR/.." && pwd)"
fails=0
ok()  { printf '  ✅ %s\n' "$1"; }
bad() { printf '  ❌ %s\n' "$1"; fails=$((fails + 1)); }
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT INT TERM
unset SUPERVISOR_PLAIN_FOLDER SUPERVISOR_UNATTENDED SUPERVISOR_PROFILE IDIR
export SUPERVISOR_STATE_DIR="$TMP/state"; mkdir -p "$SUPERVISOR_STATE_DIR"
export HOME="$TMP/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export SUPERVISOR_CODEX_USAGE_CMD=/usr/bin/true SUPERVISOR_CLAUDE_USAGE_CMD=/usr/bin/true
export SUPERVISOR_INJECT_CMD=/usr/bin/false CODEX_SESSIONS_DIR="$TMP/codex-sessions"; mkdir -p "$CODEX_SESSIONS_DIR"
. "$BIN_DIR/supervisor-lib.sh"

# The app's signing key, for real: the gate verifies with openssl against the public half.
KEYDIR="$TMP/keys"; mkdir -p "$KEYDIR"
openssl ecparam -name prime256v1 -genkey -noout -out "$KEYDIR/priv.pem" 2>/dev/null
openssl ec -in "$KEYDIR/priv.pem" -pubout -out "$SUPERVISOR_STATE_DIR/decision-key.pem" 2>/dev/null
openssl ecparam -name prime256v1 -genkey -noout -out "$KEYDIR/other.pem" 2>/dev/null
sign_with() {   # $1 = private key  $2 = payload → base64 signature
  printf '%s' "$2" > "$KEYDIR/payload"
  openssl dgst -sha256 -sign "$1" -out "$KEYDIR/sig" "$KEYDIR/payload" 2>/dev/null
  base64 < "$KEYDIR/sig" | tr -d '\n'
}
record_plain() {   # $1 = the folder
  local slug; slug="$(slug_for "$(canon_path "$1")")"
  mkdir -p "$SUPERVISOR_STATE_DIR/plain-folders"
  jq -nc --arg s "$(sign_with "$KEYDIR/priv.pem" "plain-folder|$slug")" '{signature:$s}' > "$(plain_folder_file "$slug")"
}
record_quick() {   # $1 = the folder  $2 = session  [$3 = private key]
  local slug; slug="$(slug_for "$(canon_path "$1")")"
  mkdir -p "$SUPERVISOR_STATE_DIR/quick-chats"
  jq -nc --arg s "$(sign_with "${3:-$KEYDIR/priv.pem}" "quick-chat|$slug|$2")" '{signature:$s}' > "$(quick_chat_file "$slug")"
}

GATE="$ROOT/hooks/review-gate.sh"
FAKE="$TMP/fake"; mkdir -p "$FAKE"; export CODEX_CALLED="$FAKE/called"
cat > "$FAKE/codex" <<'EOF'
#!/bin/bash
if [ "${1:-}" = login ]; then echo "Logged in using ChatGPT"; exit 0; fi
echo called >> "$CODEX_CALLED"
echo "STATE: COMPLETE"; echo "VERDICT: PASS"
EOF
chmod +x "$FAKE/codex"
TR="$TMP/transcript.jsonl"
printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"text","text":"Зустріч о 15:00."}]}}' > "$TR"
G="$TMP/desk"; mkdir -p "$G"; RID="quick-run-1"
GIDIR="$(instance_dir "$(slug_for "$(canon_path "$G")")")"
instance() {
  rm -rf "$GIDIR"; mkdir -p "$GIDIR"
  printf '%s\n' "$(canon_path "$G")" > "$GIDIR/project"; printf '%s\n' "$RID" > "$GIDIR/run-id"
}
mkcase() {
  rm -rf "$G" "$SUPERVISOR_STATE_DIR/quick-chats"; mkdir -p "$G"; instance; record_plain "$G"
  rm -f "$SUPERVISOR_STATE_DIR"/outcome-nudge-* "$SUPERVISOR_STATE_DIR"/rounds-* 2>/dev/null || true
}
rungate() {   # $1 = session
  rm -f "$CODEX_CALLED" "$GIDIR/done"
  printf '{"session_id":"%s","transcript_path":"%s","cwd":"%s","stop_hook_active":false}' "$1" "$TR" "$G" \
    | ORCHESTRATOR_RUN_ID="$RID" SUPERVISOR_VERIFIER_ENABLED=0 PATH="$FAKE:$PATH" "$GATE" 2>/dev/null
}
ended() { [ -z "$1" ] && [ ! -e "$CODEX_CALLED" ] && [ "$(cat "$GIDIR/done" 2>/dev/null)" = passed ]; }
# The ordinary way: the worker is asked something, or the reviewer is.
ordinary() { [ -n "$1" ] || [ -e "$CODEX_CALLED" ]; }

echo "===== 1. turns end at once, one after another and after a resume ====="
mkcase; record_quick "$G" s1
for n in 1 2 3; do
  echo "note $n" >> "$G/memory.md"
  out="$(rungate s1)"; ended "$out" && ok "turn $n: ended, no Codex, nothing asked" || bad "turn $n: done=$(cat "$GIDIR/done" 2>/dev/null) out=$out"
done

echo "===== 2. and it says nobody reviewed it ====="
RJ="$(run_reports_dir "$(slug_for "$(canon_path "$G")")")/review.json"
[ "$(jq -r .reviewer "$RJ" 2>/dev/null)" = gate ] && ok "the verdict names the gate, not Codex" || bad "review.json: $(cat "$RJ" 2>/dev/null)"
[ "$(codex_participation "$GIDIR" | jq -r .status)" = unreviewed ] && ok "Codex's part: unreviewed" || bad "participation: $(codex_participation "$GIDIR")"
instance
out="$(rungate s1)"; ended "$out" && ok "after a resume into a fresh instance folder too" || bad "after a resume: out=$out"

echo "===== 3. a declaration left behind does not park the next answer ====="
jq -nc --arg rid "$RID" --arg ts "$(date '+%F %T')" \
  '{schema:1, result:"blocked", summary:"нема доступу", ts:$ts, run_id:$rid}' > "$GIDIR/outcome.json"
out="$(rungate s1)"; ended "$out" && ok "a blocked from before: the turn still ends" || bad "done=$(cat "$GIDIR/done" 2>/dev/null) out=$out"
out="$(rungate s1)"; ended "$out" && ok "and so does the one after it" || bad "done=$(cat "$GIDIR/done" 2>/dev/null) out=$out"

echo "===== 4. everything else goes the ordinary way ====="
mkcase; out="$(rungate s1)"
ordinary "$out" && ok "no record" || bad "no record, and the turn ended unreviewed"
mkcase; record_quick "$G" s1 "$KEYDIR/other.pem"; out="$(rungate s1)"
ordinary "$out" && ok "signed by another key" || bad "another key was believed"
mkcase; record_quick "$G" s1; out="$(rungate s2)"
ordinary "$out" && ok "another session in the same folder" || bad "another session inherited it"
mkcase; record_quick "$G" s1; rm -rf "$SUPERVISOR_STATE_DIR/plain-folders"
quick_chat_run "$GIDIR" s1 && bad "believed without the folder's own record" || ok "the folder itself not signed for"
mkcase; record_quick "$G" s1
quick_chat_run "$GIDIR" s1 && ok "(the same case is believed before git)" || bad "the genuine record was not believed"
( cd "$G" && git init -q && git config user.email t@t && git config user.name t && echo a > a && git add -A && git commit -qm init )
quick_chat_run "$GIDIR" s1 && bad "believed in a folder with commits" || ok "a folder with git commits"
out="$(rungate s1)"; ordinary "$out" && ok "and its turn is not waved through" || bad "a repository's turn ended unreviewed"
mkcase; record_quick "$G" s1; printf "export SUPERVISOR_UNATTENDED='1'\n" > "$(run_env_file "$GIDIR")"
quick_chat_run "$GIDIR" s1 && bad "an unattended run was taken for a quick chat" || ok "an unattended run"

echo "===== 5. a message that came during the turn is handed over at its end ====="
mkcase; record_quick "$G" s1
jq -nc '{id:"D-1", at:"2027-01-01T10:00:00Z", task:"питання", thread_id:"desk"}' > "$GIDIR/dispatch.json"
mkdir -p "$GIDIR/dispatches" "$(pending_dir "$GIDIR")"
jq -nc --arg rid "$RID" '{seq:"00000002", at:"2027-01-01T10:01:00Z", pipeline:"plain", intent:"conversation",
  message:"І ще: хто буде на зустрічі?", relation:"continue", revision:2, thread_id:"desk", message_id:"m2", run_id:$rid}' \
  > "$(pending_dir "$GIDIR")/00000002-m2.json"
out="$(rungate s1)"
printf '%s' "$out" | jq -r '.reason // empty' 2>/dev/null | grep -q "хто буде на зустрічі" && ok "handed over" || bad "not handed over: $out"
[ ! -e "$CODEX_CALLED" ] && was_delivered "$GIDIR" m2 && ok "marked delivered, with no Codex round" || bad "not marked delivered, or Codex was called"
out="$(rungate s1)"; ended "$out" && ok "and the turn after it ends" || bad "the turn after it: out=$out"

echo "===== 6. the run cannot write the record itself ====="
w="$(jq -n --arg c "cp x $SUPERVISOR_STATE_DIR/quick-chats/a.json" --arg cwd "$G" '{tool_name:"Bash", cwd:$cwd, tool_input:{command:$c}}' \
  | ORCHESTRATOR_RUN_ID="$RID" bash "$ROOT/hooks/write-gate.sh" 2>/dev/null)"
printf '%s' "$w" | grep -q '"deny"' && ok "a shell write is refused" || bad "let through: $w"

echo
[ "$fails" = 0 ] && echo "✅ quick chats are verified" || { echo "❌ quick chats: $fails problem(s)"; exit 1; }
