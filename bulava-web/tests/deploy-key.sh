#!/bin/bash
# The part of deploy.sh that tries dictation before anything is replaced, run as it is against the built server. The real OpenAI
# refuses a made-up key; its other answers are played. Needs `npm run build` and ffmpeg. Nothing outside a temporary folder is touched.
set -euo pipefail
cd "$(dirname "$0")/.."
T="$(mktemp -d)"; trap 'rm -r "$T"' EXIT
mkdir -p "$T/app" "$T/bin"
export NODE="$PWD/node_modules/node/bin/node" SERVER="$PWD/dist/server.mjs" NODE_NO_WARNINGS=1 PATH="$T/bin:$PATH" \
  BULAVA_PRIVATE_DIR="$T/private" BULAVA_SHARED_DIR="$T/shared" BULAVA_PROJECTS_DIR="$T/projects"
printf '#!/bin/bash\nexec "$NODE" "$SERVER" "$@"\n' > "$T/bin/bulava-web"; chmod +x "$T/bin/bulava-web"
{ echo 'set -euo pipefail'; sed -n '/^# Before anything changes for the running page/,/^fi$/p' deploy/deploy.sh | sed "s#/opt/bulava-web/app#$T/app#"; echo 'echo replaced'; } > "$T/gate"
grep -q check-dictation "$T/gate"
refused() { if out="$(bash "$T/gate" 2>&1)"; then echo "FAIL deployed with $1"; exit 1; fi; [[ "$out" == *"not deployed"* && "$out" != *replaced* ]] || { echo "FAIL $1: $out"; exit 1; }; echo "ok   $1: the old page stays"; }
refused "no key"
echo sk-not-a-real-key | bulava-web set-openai-key > /dev/null
refused "a refused key"
answers() { export NODE_OPTIONS="--import=data:text/javascript,globalThis.fetch=async()=>{$1}"; }
answers 'return(Response.json({error:{code:%22credit_balance_exhausted%22}},{status:429}))'; refused "no credit"
answers 'throw(new(TypeError)(%22unreachable%22))'; refused "OpenAI out of reach"
answers 'return(Response.json({text:%22%22}))'
[ "$(bash "$T/gate")" = replaced ] || { echo "FAIL a working key does not deploy"; exit 1; }; echo "ok   a working key: deployed"
unset NODE_OPTIONS
rmdir "$T/app"
[ "$(bash "$T/gate")" = replaced ] && echo "ok   a first installation goes on without a key"
