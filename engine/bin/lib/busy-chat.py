#!/usr/bin/env python3
"""Busy Chat: the director writes while the worker works, and the worker answers without stopping.

The chat a person reads in Bulava used to reach a worker only when its turn ended: a correction
written at 23:00 was read at 07:00, after eight hours spent on what it corrected. In Busy Chat a
message written while a turn runs waits here, and the worker's next tool call takes it
(hooks/busy-inbox.sh); the worker answers with `$IDIR/say`, and the app shows the answer in the
chat. Nothing in here types into a terminal.

One folder per project, outside the run's instance folder so that a run torn down while idle does
not take the conversation with it:

    $SUP_STATE/busy/<slug>/inbox/<ns>-<id>.json   his messages nobody has read yet
    $SUP_STATE/busy/<slug>/seen/<ns>-<id>.json    read: the same message with seen_at and by
    $SUP_STATE/busy/<slug>/outbox.jsonl           the worker's answers, one JSON line each
    $SUP_STATE/busy/<slug>/files/<say id>-<n>.png  the pictures those answers carry (copies)

A message is taken by renaming it from inbox/ to seen/: a rename either happens or does not, so a
hook and the gate's stop, racing for the same message, never both hand it over.

Subcommands (paths are the slug's folder):
    enqueue <dir> <message id or -> <run id or -> < text      → prints the file it wrote
    take    <dir> <by> [<run id>]                             → JSON array of the messages taken:
                                                                only that run's (and unstamped) ones
    foreign <dir> <by> <run id>                               → the same for every OTHER run's
                                                                messages: no longer anybody's to read
    count   <dir>                                             → how many wait unread
    say     <dir> <run id or -> <text> [image …]              → prints the answer's JSON line
"""
import fcntl
import json
import os
import shutil
import struct
import sys
import time
import uuid
import zlib

MAX_TEXT = 20000
MAX_IMAGE = 20 * 1024 * 1024
MAX_IMAGES = 8


def now_iso():
    return time.strftime("%Y-%m-%dT%H:%M:%S%z")


def ensure(d):
    for sub in ("inbox", "seen", "files"):
        os.makedirs(os.path.join(d, sub), exist_ok=True)


def write_atomic(path, data):
    tmp = "%s.tmp-%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(data)
    os.replace(tmp, path)


def enqueue(d, mid, rid):
    ensure(d)
    text = sys.stdin.read()
    if not text.strip():
        sys.exit("порожнє повідомлення")
    mid = "" if mid == "-" else mid
    # Whole: a correction at the end of a long message is the part that matters most.
    msg = {"id": mid or str(uuid.uuid4()), "at": now_iso(), "text": text}
    if rid and rid != "-":
        msg["run_id"] = rid
    safe = "".join(c for c in msg["id"] if c.isalnum() or c == "-")[:64] or "m"
    path = os.path.join(d, "inbox", "%d-%s.json" % (time.time_ns(), safe))
    write_atomic(path, json.dumps(msg, ensure_ascii=False))
    print(path)


def inbox_files(d):
    try:
        names = os.listdir(os.path.join(d, "inbox"))
    except FileNotFoundError:
        return []
    return sorted(n for n in names if n.endswith(".json"))


def take(d, by, run="", foreign=False):
    """Claim the waiting messages of one run (foreign=False) or of every other run (foreign=True).

    A message keeps the run it was sent to: after a restart the new run's worker must not read the
    old run's instructions as its own. Unstamped messages belong to whoever runs now."""
    ensure(d)
    out = []
    for name in inbox_files(d):
        src = os.path.join(d, "inbox", name)
        try:
            with open(src, encoding="utf-8") as f:
                msg = json.load(f)
        except FileNotFoundError:
            continue
        except (OSError, ValueError):
            msg = None
        mine = msg is not None and (not run or not msg.get("run_id") or msg.get("run_id") == run)
        if foreign == mine:
            continue
        dst = os.path.join(d, "seen", name)
        try:
            os.rename(src, dst)          # the claim: whoever renames it hands it over
        except FileNotFoundError:
            continue                      # somebody else took it a moment ago
        if msg is None:
            continue
        msg["seen_at"] = now_iso()
        msg["seen_by"] = by
        write_atomic(dst, json.dumps(msg, ensure_ascii=False))
        out.append(msg)
    print(json.dumps(out, ensure_ascii=False))


def png_decodes(b):
    """The PNG decodes: every chunk whole with its CRC, IHDR first and IEND last, the image data
    inflates (zlib checks its own Adler-32) to exactly the rows IHDR promises, and every row of
    every pass starts with a filter a decoder knows (0–4). Unfiltering past that is arithmetic that
    cannot fail, so a file that passes is one a viewer shows whole; a damaged byte anywhere fails a
    CRC, the Adler-32, the length or a filter.

    Only PNG: JPEG, GIF and WebP carry no checksum over their pixels, so no reader can tell their
    damaged data from a picture, and the standard library has no decoder for them on either system."""
    if not b.startswith(b"\x89PNG\r\n\x1a\n"):
        return False
    pos, first, idat, ihdr, end = 8, True, [], None, False
    while pos + 12 <= len(b):
        n = struct.unpack(">I", b[pos:pos + 4])[0]
        kind = b[pos + 4:pos + 8]
        if pos + 12 + n > len(b):
            return False
        data = b[pos + 8:pos + 8 + n]
        if struct.unpack(">I", b[pos + 8 + n:pos + 12 + n])[0] != zlib.crc32(kind + data) & 0xFFFFFFFF:
            return False
        if first and kind != b"IHDR":
            return False
        first = False
        if kind == b"IHDR":
            if n != 13:
                return False
            ihdr = struct.unpack(">IIBBBBB", data)
        elif kind == b"IDAT":
            idat.append(data)
        elif kind == b"IEND":
            end = pos + 12 + n == len(b)
            break
        pos += 12 + n
    if not (end and ihdr and idat):
        return False
    w, h, depth, color, compression, filtering, interlace = ihdr
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}.get(color)
    if not w or not h or channels is None or depth not in (1, 2, 4, 8, 16) or compression or filtering or interlace > 1:
        return False
    try:
        d = zlib.decompressobj()
        raw = d.decompress(b"".join(idat))
        if not d.eof or d.unused_data:
            return False                  # cut short, or bytes after the stream
    except zlib.error:
        return False
    if interlace:
        passes = [(8, 8, 0, 0), (8, 8, 4, 0), (4, 8, 0, 4), (4, 4, 2, 0), (2, 4, 0, 2), (2, 2, 1, 0), (1, 2, 0, 1)]
        dims = [((w - x0 + dx - 1) // dx, (h - y0 + dy - 1) // dy) for dx, dy, x0, y0 in passes]
    else:
        dims = [(w, h)]
    at = 0
    for pw, ph in dims:
        if not pw or not ph:
            continue
        row = 1 + (pw * channels * depth + 7) // 8
        for _ in range(ph):
            if at >= len(raw) or raw[at] > 4:
                return False
            at += row
    return at == len(raw)


def image_ext(path):
    """"png" when the file is a PNG that decodes whole, else None."""
    with open(path, "rb") as f:
        b = f.read()
    return "png" if png_decodes(b) else None


def say(d, rid, text, images):
    text = text.strip()
    if not text and not images:
        sys.exit("нема що сказати: дай текст або --image")
    if len(text) > MAX_TEXT:
        sys.exit("задовго (%d знаків, до %d) — у Busy Chat пиши коротко" % (len(text), MAX_TEXT))
    if len(images) > MAX_IMAGES:
        sys.exit("забагато картинок (%d, до %d)" % (len(images), MAX_IMAGES))
    checked = []
    for p in images:
        if os.path.islink(p) or not os.path.isfile(p):
            sys.exit("нема такого файлу (або це посилання): %s" % p)
        if os.path.getsize(p) > MAX_IMAGE:
            sys.exit("завелика картинка (до 20 МБ): %s" % p)
        ext = image_ext(p)
        if not ext:
            sys.exit("це не цілий PNG: %s — у Busy Chat лише PNG, бо тільки його цілість можна перевірити "
                     "(інший формат переведи: sips -s format png <файл> --out <файл>.png на Mac)" % p)
        checked.append((p, ext))
    ensure(d)
    sid = str(uuid.uuid4())
    copies = []
    for n, (p, ext) in enumerate(checked, 1):
        dst = os.path.join(d, "files", "%s-%d.%s" % (sid, n, ext))
        shutil.copyfile(p, dst)
        copies.append(dst)
    line = {"id": sid, "at": now_iso(), "text": text, "images": copies}
    if rid and rid != "-":
        line["run_id"] = rid
    data = json.dumps(line, ensure_ascii=False)
    with open(os.path.join(d, "outbox.jsonl"), "a", encoding="utf-8") as f:
        fcntl.flock(f, fcntl.LOCK_EX)    # a line written whole, even beside another say
        f.write(data + "\n")
        f.flush()
        fcntl.flock(f, fcntl.LOCK_UN)
    print(data)


def main(argv):
    if len(argv) < 3:
        sys.exit(__doc__)
    cmd, d = argv[1], argv[2]
    if cmd == "enqueue":
        enqueue(d, argv[3] if len(argv) > 3 else "-", argv[4] if len(argv) > 4 else "-")
    elif cmd == "take":
        take(d, argv[3] if len(argv) > 3 else "hook", argv[4] if len(argv) > 4 else "")
    elif cmd == "foreign":
        take(d, argv[3], argv[4], foreign=True)
    elif cmd == "count":
        print(len(inbox_files(d)))
    elif cmd == "say":
        say(d, argv[3] if len(argv) > 3 else "-", argv[4] if len(argv) > 4 else "", argv[5:])
    else:
        sys.exit("невідома команда: %s" % cmd)


if __name__ == "__main__":
    main(sys.argv)
