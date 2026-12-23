#!/usr/bin/env python3
"""Stress the conversation view using a separately built Debug application.

Run from a macOS desktop session. Build with BULAVA_BUNDLE_BASE=stepanok.com.Night-Shift.verify
and pass the resulting Bulava.app with --app. Fixtures and logs are kept in a temporary directory.
Do not interact with the verification window while the synthetic gestures run.
"""
import argparse
import datetime as dt
import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import tempfile
import time
import uuid

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--app", required=True, type=pathlib.Path, help="Path to the isolated Debug Bulava.app")
parser.add_argument("--single-chat", action="store_true", help="Run pagination alone, without navigation")
args = parser.parse_args()
app = args.app.resolve()
info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
if (info.get("CFBundleIdentifier") != "stepanok.com.Night-Shift.verify"
        or info.get("BulavaChannel") != "dev"):
    parser.error("Expected a Debug verification bundle; refusing to open a production application")
root = pathlib.Path(tempfile.mkdtemp(prefix="bulava-pagination-"))
home, state, supervisor = (root / n for n in ("home", "state", "supervisor"))
for d in (home, state, supervisor, home / ".claude", home / ".codex", home / "tmp", supervisor / "tmux"):
    d.mkdir(parents=True, exist_ok=True)
# An engine already present in the disposable home avoids the automatic install path.
engine = home / "Library/Application Support/Bulava/engine"
engine.parent.mkdir(parents=True)
shutil.copytree(app / "Contents/Resources/engine", engine, symlinks=True)
inbox = root / "inbox.jsonl"
inbox.touch()
reply = root / "inbox.jsonl.reply"
log = root / "application.log"
def stamp(minutes):
    return (dt.datetime.now(dt.timezone.utc) + dt.timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")
def uid(): return str(uuid.uuid4()).upper()
def save(name, data): (state / name).write_text(json.dumps(data, ensure_ascii=False))
product = uid()
save("products.json", [{"id":product,"name":"Verification Fixture","summary":"","resources":[],"pinned":False,"addedAt":stamp(-1000),"brief":"","decisions":[]}])
chats, entries = [], []
single_chat = args.single_chat
titles = ("Layout stress A",) if single_chat else ("Layout stress A", "Layout stress B")
for j, title in enumerate(titles):
    chat = uid()
    chats.append({"id":chat,"productID":product,"title":title,"createdAt":stamp(-1000),"updatedAt":stamp(-2+j),"archived":False,"pinned":False,"firstMessage":"Synthetic layout fixture"})
    for i in range(180):
        user = i % 2 == 0
        marker = f"Fixture-{j}-{i:03d}"
        body = f"{marker}: Synthetic question for AppKit and SwiftUI." if user else (
            f"## {marker}\n\n" + ("A long synthetic paragraph testing wrapping, native text layout, and lazy scroll content. " * (2 + i % 7))
            + "\n\n- First item\n- Second item\n\n```swift\nlet example = 42\n```")
        entries.append({"id":uid(),"productID":product,"chatID":chat,"kind":"user" if user else "foreman","at":stamp(-500+i),"text":body,"blocks":[] if user else [{"id":"m","kind":"markdown","text":body,"artifacts":[]}],"tone":"neutral","attachments":[],"turnFinished":True})
save("chats.json", chats)
save("conversations.json", entries)

# This app uses Foundation's home folder and fixture-specific prefs. Both HOME and
# CFFIXED_USER_HOME must point at the disposable directory; no production state is copied.
env = {"PATH":"/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
       "HOME":str(home), "CFFIXED_USER_HOME":str(home), "TMPDIR":str(home / "tmp"),
       "BULAVA_STATE_DIR":str(state), "BULAVA_TEST_INBOX":str(inbox),
       "SUPERVISOR_STATE_DIR":str(supervisor), "TMUX_TMPDIR":str(supervisor / "tmux"),
       "CLAUDE_CONFIG_DIR":str(home / ".claude"), "CODEX_HOME":str(home / ".codex"),
       "USER":os.environ.get("USER",""), "LOGNAME":os.environ.get("LOGNAME",""),
       "LANG":"en_US.UTF-8"}
print(f"Fixture and logs: {root}", flush=True)
print(f"Launching isolated {info['CFBundleIdentifier']} ({len(entries)} synthetic messages).", flush=True)
f = log.open("wb")
proc = subprocess.Popen([str(app / "Contents/MacOS/Bulava"), "-AppleLanguages","(en)"], env=env, cwd=root, stdout=f, stderr=subprocess.STDOUT)
def read():
    return reply.read_text(errors="replace") if reply.exists() else ""
def wait_for(pattern, start=0, timeout=24):
    deadline=time.monotonic()+timeout
    while time.monotonic()<deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"Application exited unexpectedly with {proc.returncode}; see {log}")
        data=read()[start:]
        if re.search(pattern,data,re.M):
            return data
        time.sleep(.15)
    raise RuntimeError(f"Timed out waiting for {pattern!r}; see {reply} and {log}")
def send(verb="probe", **data):
    before=len(read())
    with inbox.open("a") as out:
        out.write(json.dumps({"do":verb, **data})+"\n")
    return before
def probe(name, pattern, **kwargs):
    result=wait_for(pattern,send(probe=name,**kwargs))
    print(result.strip(),flush=True)
    return result
def measured_page(attempts=1, chat_index=0):
    for attempt in range(attempts):
        data=probe("page",r"page: chat .* markers",prefix=f"Fixture-{chat_index}-")
        match=re.search(r"page: chat ([A-Fa-f0-9-]+); elasticity (none|enabled); answer views (\d+); markers (\d+); first (-?\d+), last (-?\d+)",data)
        if not match:
            raise RuntimeError("Measured fixture page statistics missing")
        if match[1].upper() != chats[chat_index]["id"]:
            raise RuntimeError(f"Unexpected chat change: {match[1]} (expected {chats[chat_index]['id']})")
        if match[2] != "none":
            if attempt+1 < attempts:
                time.sleep(.5)
                continue
            raise RuntimeError("Native scroll boundary configuration not applied")
        views, markers, first, last=map(int,match.groups()[2:])
        if markers < 1 or views > 46:
            if attempt+1 < attempts:
                time.sleep(.5)
                continue
            raise RuntimeError(f"Measured page failed: {views} answers, {markers} markers")
        return views, first, last

try:
    wait_for("test-drive armed",timeout=45)
    probe("order",r"order front:",to="front")
    probe("chat",r"chat: opened .* — 180 messages",title="Layout stress A")
    initial, first, last=measured_page(attempts=4)
    if not 14 <= initial <= 16 or first != 151 or last != 179:
        raise RuntimeError(f"Unexpected initial page: {initial} answers, markers {first}…{last}")
    start=send(probe="stream",product="Verification Fixture",seconds=34)
    send(probe="blankwatch",seconds=37)
    biggest=initial
    resize_changed=False
    previous_first=first
    for i in range(3):
        probe("scrolltop",r"scrolltop: content")
        probe("wheel",r"wheel: content",lines=6)
        time.sleep(.4)
        count, first, last=measured_page()
        biggest=max(biggest,count)
        if first >= previous_first and previous_first > 1:
            raise RuntimeError(f"Older page did not advance: first marker {first} (was {previous_first})")
        previous_first=first
        probe("width",rf"width {930 if i%2==0 else 1240}:",width=930 if i%2==0 else 1240)
        print(f"Earlier-page step {i+1}: markers {first}…{last}, {count} answer views.",flush=True)
        resized_count, resized_first, resized_last = measured_page()
        if (resized_first, resized_last) != (first, last):
            resize_changed=True
            print(f"RESIZE WARNING: marker range changed without a requested page: {first}…{last} -> {resized_first}…{resized_last}",flush=True)
        count, first, last = resized_count, resized_first, resized_last
        biggest=max(biggest,count)
        previous_first=first
    if biggest < 42:
        raise RuntimeError(f"Only {biggest} answer views reached; three-page history not exercised")
    previous_last=last
    for i in range(2):
        probe("scrollbottom",r"scrollbottom: content")
        probe("wheel",r"wheel: content",lines=-6)
        time.sleep(.4)
        count, first, last=measured_page()
        biggest=max(biggest,count)
        if last <= previous_last and previous_last < 179:
            raise RuntimeError(f"Newer page did not advance: last marker {last} (was {previous_last})")
        previous_last=last
        print(f"Newer-page step {i+1}: markers {first}…{last}, {count} answer views.",flush=True)
    stream=wait_for(r"stream: \d+ chunks in 34 s",start,timeout=44)
    print(next(line for line in stream.splitlines() if "stream:" in line),flush=True)
    blank=wait_for(r"visibility: bounds-only \d+, longest visual warning stretch \d+ frames",start,timeout=44)
    sample=next(line for line in blank.splitlines() if "blankwatch:" in line)
    visual=next(line for line in blank.splitlines() if "visibility: bounds-only" in line)
    print(sample,flush=True)
    print(visual,flush=True)
    final_count, _, _ = measured_page()
    biggest=max(biggest,final_count)
    print(f"PAGINATION PASS: initial {initial} answer views; maximum {biggest}; older and newer marker ranges advanced; process remained alive.",flush=True)
    warning=re.search(r"longest visual warning stretch (\d+) frames",visual)
    if warning and int(warning[1]) == 0:
        print("VISIBILITY PASS: no missing/undrawn/faded answers detected.",flush=True)
    else:
        raise RuntimeError("VISIBILITY NEEDS REVIEW: inspect the raw metric and first visual warning.")
    if resize_changed:
        raise RuntimeError("Resize unexpectedly changed a measured page; see RESIZE WARNING above.")
    if not single_chat:
        # Deliberate navigation after the paging test checks that each chat resets its window.
        probe("chat",r"chat: opened .* — 180 messages",title="Layout stress B")
        _, bfirst, blast = measured_page(attempts=4,chat_index=1)
        if (bfirst,blast) != (151,179):
            raise RuntimeError(f"Second chat did not reset to its own tail: {bfirst}…{blast}")
        probe("scrolltop",r"scrolltop: content")
        probe("wheel",r"wheel: content",lines=6)
        _, older_bfirst, older_blast = measured_page(chat_index=1)
        if older_bfirst >= bfirst or older_blast != blast:
            raise RuntimeError(f"New chat's native pagination did not advance: {older_bfirst}…{older_blast}")
        probe("chat",r"chat: opened .*messages",title="Layout stress A")
        _, afirst, alast = measured_page(attempts=4)
        if afirst < 151 or alast != 179:
            raise RuntimeError(f"First chat did not reopen at its own tail: {afirst}…{alast}")
        print("NAVIGATION PASS: A → B → A, with native pagination in B.",flush=True)
except Exception as exc:
    print(f"INCONCLUSIVE/FAILED: {exc}",flush=True)
    raise
finally:
    if proc.poll() is None:
        proc.terminate()
        try: proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            proc.kill(); proc.wait()
    f.close()
    print(f"Logs: {root}",flush=True)
