#!/bin/bash
# bench/codex-screens.py: what a Codex reviewer did in its own browser, read from its session log.
#   • only sessions that started in the given folder, at or after the given time
#   • only calls to the browser server; a screenshot's picture written as a file
#   • the pages it opened; exit 1 when it took no screenshot
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/bench/codex-screens.py"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
check(){ if eval "$2"; then echo "  ✅ $1"; pass=$((pass+1)); else echo "  ❌ $1 [$2]"; fail=$((fail+1)); fi; }

PNG="$(python3 -c 'import base64,zlib,struct
def chunk(t,d): return struct.pack(">I",len(d))+t+d+struct.pack(">I",zlib.crc32(t+d)&0xffffffff)
raw=b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",1,1,8,2,0,0,0))+chunk(b"IDAT",zlib.compress(b"\x00\xff\x00\x00"))+chunk(b"IEND",b"")
print(base64.b64encode(raw).decode())')"
SES="$TMP/sessions/2026/12/22"; mkdir -p "$SES" "$TMP/proj" "$TMP/other"
roll(){   # $1=file $2=cwd, then lines of items (json)
  local f="$1" cwd="$2"; shift 2
  jq -nc --arg c "$cwd" '{type:"session_meta", payload:{id:"s", cwd:$c}}' > "$f"
  for it in "$@"; do jq -nc --argjson i "$it" '{type:"event_msg", payload:{type:"item_completed", item:$i}}' >> "$f"; done
}
call(){ jq -nc --arg s "$1" --arg t "$2" --argjson a "$3" --argjson c "$4" '{type:"McpToolCall", server:$s, tool:$t, arguments:$a, status:"completed", result:{content:$c}}'; }
IMG="$(jq -nc --arg d "$PNG" '[{type:"text",text:"Took a screenshot"},{type:"image",data:$d}]')"
roll "$SES/rollout-a.jsonl" "$TMP/proj" \
  "$(call review_browser new_page '{"url":"http://127.0.0.1:4173/"}' '[{"type":"text","text":"ok"}]')" \
  "$(call review_browser take_screenshot '{"pageId":1}' "$IMG")" \
  "$(call review_browser resize_page '{"width":390,"height":844}' '[]')" \
  "$(call review_browser take_screenshot '{"pageId":1}' "$IMG")" \
  "$(call other_server take_screenshot '{}' "$IMG")"
roll "$SES/rollout-b.jsonl" "$TMP/other" "$(call review_browser take_screenshot '{}' "$IMG")"
roll "$SES/rollout-old.jsonl" "$TMP/proj" "$(call review_browser take_screenshot '{}' "$IMG")"
touch -t 202612220900 "$SES/rollout-old.jsonl"
since=$(( $(date +%s) - 600 ))

python3 "$TOOL" --cwd "$TMP/proj" --since "$since" --sessions "$TMP/sessions" "$TMP/out" > "$TMP/r.json"; rc=$?
check "found a screenshot: exit 0"                 '[ "$rc" = 0 ]'
check "only the session started in that folder"     '[ "$(jq -r ".rollouts | length" "$TMP/r.json")" = 1 ] && jq -r ".rollouts[0]" "$TMP/r.json" | grep -q "rollout-a.jsonl$"'
check "an older session of that folder is left out" '! jq -r ".rollouts[]" "$TMP/r.json" | grep -q rollout-old'
check "only the browser server's calls"             '[ "$(jq -r ".calls | length" "$TMP/r.json")" = 4 ]'
check "both screenshots counted"                    '[ "$(jq -r .screenshots "$TMP/r.json")" = 2 ]'
check "written as real PNG files"                   'file -b "$TMP/out/screen-1.png" | grep -q "^PNG" && file -b "$TMP/out/screen-2.png" | grep -q "^PNG"'
check "the other server's picture is not written"   '[ ! -e "$TMP/out/screen-3.png" ]'
check "the page it opened"                          '[ "$(jq -r ".urls | join(\" \")" "$TMP/r.json")" = "http://127.0.0.1:4173/" ]'
check "a call keeps its tool and arguments"         'jq -e ".calls[] | select(.tool == \"resize_page\" and .arguments.width == 390)" "$TMP/r.json" >/dev/null'

roll "$SES/rollout-c.jsonl" "$TMP/none" "$(call review_browser new_page '{"url":"http://127.0.0.1:1/"}' '[]')"
mkdir -p "$TMP/none"
python3 "$TOOL" --cwd "$TMP/none" --since "$since" --sessions "$TMP/sessions" "$TMP/out2" > "$TMP/r2.json"; rc=$?
check "no screenshot: exit 1"                       '[ "$rc" = 1 ] && [ "$(jq -r .screenshots "$TMP/r2.json")" = 0 ]'
python3 "$TOOL" "$TMP/out3" >/dev/null 2>&1; rc=$?
check "no folder and no rollout: exit 2"            '[ "$rc" = 2 ]'
python3 "$TOOL" --rollout "$SES/rollout-b.jsonl" "$TMP/out4" > "$TMP/r4.json"; rc=$?
check "--rollout reads that file whatever its folder" '[ "$rc" = 0 ] && [ "$(jq -r .screenshots "$TMP/r4.json")" = 1 ]'


# A call from Codex's code mode: the item logs the result as JSON text, cut in the middle; the whole
# picture is the input_image of the code call's output — that one is what the model looked at.
JPG="$(python3 -c 'import base64; print(base64.b64encode(b"\xff\xd8\xff\xe0JFIF-body\xff\xd9").decode())')"
CUT="$(jq -nrc --arg d "${JPG:0:8}…99 chars truncated…${JPG: -4}" '{content:[{type:"text",text:"Took"},{type:"image",data:$d}]} | tostring')"
f="$SES/rollout-code.jsonl"; mkdir -p "$TMP/code"
jq -nc --arg c "$TMP/code" '{type:"session_meta", payload:{id:"s", cwd:$c}}' > "$f"
jq -nc '{type:"response_item", payload:{type:"custom_tool_call", call_id:"c1", name:"exec", input:"for(let b of (await tools.mcp__review_browser__take_screenshot({pageId:2})).content) image(b)"}}' >> "$f"
jq -nc --arg t "$CUT" '{type:"event_msg", payload:{type:"item_completed", item:{type:"McpToolCall", server:"review_browser", tool:"take_screenshot", arguments:{pageId:2}, status:"completed", result:{content:[{type:"text", text:$t}]}}}}' >> "$f"
jq -nc --arg u "data:image/jpeg;base64,$JPG" '{type:"response_item", payload:{type:"custom_tool_call_output", call_id:"c1", output:[{type:"input_text",text:"done"},{type:"input_image",image_url:$u}]}}' >> "$f"
jq -nc --arg u "data:image/jpeg;base64,$JPG" '{type:"response_item", payload:{type:"custom_tool_call_output", call_id:"other", output:[{type:"input_image",image_url:$u}]}}' >> "$f"
python3 "$TOOL" --cwd "$TMP/code" --since "$since" --sessions "$TMP/sessions" "$TMP/out5" > "$TMP/r5.json"; rc=$?
check "code mode: the picture the model got is taken whole" '[ "$rc" = 0 ] && [ "$(jq -r .screenshots "$TMP/r5.json")" = 1 ] && file -b "$TMP/out5/screen-1.jpg" | grep -q "^JPEG"'
check "…not the cut copy in the item, nor another call's picture" '[ "$(jq -r .unreadable "$TMP/r5.json")" = 0 ] && [ ! -e "$TMP/out5/screen-2.jpg" ]'
check "the call itself is still listed"             '[ "$(jq -r ".calls | length" "$TMP/r5.json")" = 1 ]'
# Only the cut copy: nothing whole to write, said as unreadable, exit 1.
f="$SES/rollout-cut.jsonl"; mkdir -p "$TMP/cut"
jq -nc --arg c "$TMP/cut" '{type:"session_meta", payload:{id:"s", cwd:$c}}' > "$f"
jq -nc --arg t "$CUT" '{type:"event_msg", payload:{type:"item_completed", item:{type:"McpToolCall", server:"review_browser", tool:"take_screenshot", arguments:{}, status:"completed", result:{content:[{type:"text", text:$t}]}}}}' >> "$f"
python3 "$TOOL" --cwd "$TMP/cut" --since "$since" --sessions "$TMP/sessions" "$TMP/out6" > "$TMP/r6.json"; rc=$?
check "a cut picture is no screenshot: exit 1, counted unreadable" '[ "$rc" = 1 ] && [ "$(jq -r .unreadable "$TMP/r6.json")" = 1 ]'

echo
echo "codex screens: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
