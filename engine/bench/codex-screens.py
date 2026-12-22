#!/usr/bin/env python3
"""What a Codex session did in its own browser, read from the session's log.

    codex-screens.py --cwd DIR --since EPOCH OUT_DIR [--sessions ~/.codex/sessions] [--server review_browser]
    codex-screens.py --rollout FILE OUT_DIR [--server review_browser]

Codex keeps every session as a rollout (`~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`). A call to
an MCP tool is an `event_msg` whose item is a `McpToolCall`: the server, the tool, its arguments, its
status and its result, a screenshot's picture included (base64 PNG). This reads the sessions that
started in DIR at or after EPOCH, keeps the calls to the browser server, writes each screenshot as
OUT_DIR/screen-<n>.png and prints a JSON summary:

    {"rollouts": [...], "calls": [{"rollout", "tool", "arguments", "status"}],
     "screenshots": N, "screens": [paths], "unreadable": N, "urls": [...]}

Exit 0 when at least one screenshot taken by that server was found, 1 when none was, 2 on bad input.
"""
import argparse
import base64
import json
import os
import sys


def real(p):
    return os.path.realpath(os.path.expanduser(p))


def rollouts_in(sessions, cwd, since):
    want = real(cwd)
    found = []
    for root, _dirs, files in os.walk(real(sessions)):
        for name in files:
            if not (name.startswith("rollout-") and name.endswith(".jsonl")):
                continue
            path = os.path.join(root, name)
            try:
                if os.path.getmtime(path) < since:
                    continue
                with open(path, encoding="utf-8", errors="replace") as fh:
                    first = json.loads(fh.readline() or "{}")
            except (OSError, ValueError):
                continue
            meta = first.get("payload") or {}
            if first.get("type") == "session_meta" and meta.get("cwd") and real(meta["cwd"]) == want:
                found.append(path)
    return sorted(found)


def images_in(content, depth=0):
    """The pictures of a tool result. Codex logs them two ways: an image item in the result's content,
    or (a call made from its code mode, 22 Dec) the whole result as JSON inside one text item."""
    found = []
    for c in content if isinstance(content, list) else []:
        if not isinstance(c, dict):
            continue
        if c.get("type") == "image" and c.get("data"):
            found.append(c["data"])
        elif c.get("type") == "text" and depth < 3 and '"image"' in (c.get("text") or ""):
            try:
                inner = json.loads(c["text"])
            except ValueError:
                continue
            if isinstance(inner, dict):
                found.extend(images_in(inner.get("content") or [], depth + 1))
            elif isinstance(inner, list):
                found.extend(images_in(inner, depth + 1))
    return found


def decode(data):
    """A picture's bytes from base64 or a data: URL; None when it is not a whole PNG or JPEG (Codex cuts
    a long text in its log, '…N chars truncated…', and what is left is no picture)."""
    if not isinstance(data, str):
        return None
    if data.startswith("data:"):
        data = data.split(",", 1)[-1]
    try:
        raw = base64.b64decode(data.encode("ascii"), validate=True)
    except (ValueError, TypeError, UnicodeEncodeError):
        return None
    if raw.startswith(b"\x89PNG") and raw.rstrip().endswith(b"IEND\xaeB`\x82"):
        return raw
    if raw.startswith(b"\xff\xd8") and raw.endswith(b"\xff\xd9"):
        return raw
    return None


def read_rollout(path, server):
    """The browser calls of one session, and the pictures of them that reached the model.

    A call is logged as an McpToolCall item. Its picture is in two places: in that item's result, and
    in the output the model was handed (an input_image of the tool call's output: a direct call to
    mcp__<server>__take_screenshot, or a code-mode call whose code calls it). The second is what the
    reviewer actually looked at, and it is kept whole; the first is cut when the result was logged as
    text. So the pictures come from the outputs, and from the items only when no output had one."""
    calls, item_images, out_images = [], [], []
    shot_calls = set()
    prefix = "mcp__%s__take_screenshot" % server
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            try:
                d = json.loads(line)
            except ValueError:
                continue
            p = d.get("payload") or {}
            item = p.get("item") or {}
            if item.get("type") == "McpToolCall" and item.get("server") == server:
                calls.append({"tool": item.get("tool"), "arguments": item.get("arguments") or {},
                              "status": item.get("status")})
                if item.get("tool") == "take_screenshot":
                    item_images.extend(images_in(((item.get("result") or {}).get("content")) or []))
                continue
            kind = p.get("type")
            if kind in ("custom_tool_call", "function_call"):
                body = (p.get("input") or "") + (p.get("arguments") or "") + (p.get("name") or "")
                if prefix in body or (p.get("name") == "take_screenshot" and p.get("namespace") == server):
                    shot_calls.add(p.get("call_id"))
            elif kind in ("custom_tool_call_output", "function_call_output") and p.get("call_id") in shot_calls:
                out = p.get("output")
                for o in out if isinstance(out, list) else []:
                    if isinstance(o, dict) and o.get("type") == "input_image" and o.get("image_url"):
                        out_images.append(o["image_url"])
    return calls, (out_images or item_images)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--cwd")
    ap.add_argument("--since", type=float, default=0)
    ap.add_argument("--rollout", action="append", default=[])
    ap.add_argument("--sessions", default="~/.codex/sessions")
    ap.add_argument("--server", default="review_browser")
    a = ap.parse_args()
    if not a.rollout and not a.cwd:
        print("give --rollout FILE or --cwd DIR", file=sys.stderr)
        return 2
    rollouts = a.rollout or rollouts_in(a.sessions, a.cwd, a.since)
    os.makedirs(a.out, exist_ok=True)
    calls, screens, urls, unreadable = [], [], [], 0
    for r in rollouts:
        rc, pictures = read_rollout(r, a.server)
        for c in rc:
            url = c["arguments"].get("url")
            if url and url not in urls:
                urls.append(url)
            calls.append(dict(c, rollout=r))
        for data in pictures:
            raw = decode(data)
            if raw is None:
                unreadable += 1
                continue
            path = os.path.join(a.out, "screen-%d.%s" % (len(screens) + 1, "png" if raw.startswith(b"\x89PNG") else "jpg"))
            with open(path, "wb") as fh:
                fh.write(raw)
            screens.append(path)
    print(json.dumps({"rollouts": rollouts, "calls": calls, "screenshots": len(screens), "screens": screens,
                      "unreadable": unreadable, "urls": urls}, ensure_ascii=False, indent=1))
    return 0 if screens else 1


if __name__ == "__main__":
    sys.exit(main())
