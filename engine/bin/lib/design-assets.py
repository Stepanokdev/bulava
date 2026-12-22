#!/usr/bin/env python3
"""The images Codex made for a design (`consult-codex --design`), checked and copied into the project.

Codex names each one in its answer:
    ===ASSET=== <generated file> -> <path relative to the repository root>
or says it made none:
    ===ASSETS-UNAVAILABLE=== <why> — used instead: <what it used>

An image is copied only when
  * it is a regular file (not a link) inside THIS call's own folder of generated images —
    <generated_images>/<the thread id of this Codex call>/ — so an image of another call, made a
    second before or at the same time, is never taken;
  * its bytes are an image (PNG, JPEG, WebP or GIF), whatever its name says;
  * the destination is inside the repository, reached through no symbolic link, allowed to this run
    (not an audit; inside its write_paths when it has any; the repository is the run's project or a
    folder the director let it write) — the same fence the write-gate keeps for the worker;
  * and nothing is there: a file is created, never written over (a -v2, -v3 … sibling instead).

Prints JSON: {"status": "made"|"unavailable"|"none", "images": [{"generated", "file"}], "notes": [...]}.
"""
import argparse
import hashlib
import json
import os
import re
import sys

IMAGE_EXT = {".png", ".jpg", ".jpeg", ".webp", ".gif"}


def is_image(path):
    try:
        with open(path, "rb") as fh:
            head = fh.read(12)
    except OSError:
        return False
    return (head.startswith(b"\x89PNG\r\n\x1a\n") or head.startswith(b"\xff\xd8\xff")
            or head.startswith(b"GIF87a") or head.startswith(b"GIF89a")
            or (head[:4] == b"RIFF" and head[8:12] == b"WEBP"))


def glob_re(pattern):
    """write_paths glob → regex: ** any depth, * within a segment, ? one character."""
    out, i = "", 0
    while i < len(pattern):
        c = pattern[i]
        if pattern.startswith("**/", i):
            out += "(?:.*/)?"; i += 3; continue
        if pattern.startswith("**", i):
            out += ".*"; i += 2; continue
        out += {"*": "[^/]*", "?": "[^/]"}.get(c, re.escape(c)); i += 1
    return re.compile("^" + out + "$")


def inside(child, parent):
    return child == parent or child.startswith(parent.rstrip("/") + "/")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--answer", required=True)
    ap.add_argument("--generated-root", required=True)
    ap.add_argument("--thread", default="")
    ap.add_argument("--repo-root", required=True)
    ap.add_argument("--project", required=True)
    ap.add_argument("--writable-dirs", default="")
    ap.add_argument("--write-paths", default="[]")
    ap.add_argument("--mode", default="broad")
    a = ap.parse_args()

    notes, images, failed, status = [], [], [], "none"
    text = open(a.answer, encoding="utf-8", errors="replace").read()

    for m in re.finditer(r"^===ASSETS-UNAVAILABLE===[ \t]*(.*)$", text, re.M):
        status = "unavailable"
        said = m.group(1).strip()
        if not re.search(r"used instead|замість|instead", said, re.I):
            said += " (Codex не назвав, чим замінив зображення)"
        notes.append("Зображень Codex не зробив: " + said)

    call_dir = os.path.realpath(os.path.join(a.generated_root, a.thread)) if a.thread else ""
    root = os.path.realpath(a.repo_root)
    project = os.path.realpath(a.project)
    # The write-gate's own rule (hooks/write-gate.sh): a broad run writes in its project and in the
    # folders the director opened to it; an audit writes nothing in the repository; any other mode
    # writes in its project only, and only inside its write_paths (none listed: nowhere).
    allowed_roots = [project]
    if a.mode == "broad" and a.writable_dirs and os.path.isfile(a.writable_dirs):
        allowed_roots += [os.path.realpath(l.strip()) for l in open(a.writable_dirs) if l.strip()]
    try:
        write_paths = [p for p in json.loads(a.write_paths or "[]") if p]
    except ValueError:
        write_paths = []

    for m in re.finditer(r"^===ASSET===[ \t]+(.+?)[ \t]+->[ \t]+(.+?)[ \t]*$", text, re.M):
        gen, dest = m.group(1).strip(), m.group(2).strip()
        if not call_dir:
            notes.append(f"Пропущено «{gen}»: невідомо, яка сесія Codex його зробила."); continue
        if os.path.islink(gen) or not os.path.isfile(gen):
            notes.append(f"Пропущено «{gen}»: не звичайний файл."); continue
        real = os.path.realpath(gen)
        if not inside(real, call_dir) or real == call_dir:
            notes.append(f"Пропущено «{gen}»: не з теки зображень цього виклику Codex."); continue
        if not is_image(real):
            notes.append(f"Пропущено «{gen}»: це не зображення."); continue
        if os.path.isabs(dest) or any(part in ("..", "") for part in dest.split("/")) or dest.startswith("./"):
            notes.append(f"Пропущено «{dest}»: шлях має бути всередині репозиторію, без «..»."); continue
        if os.path.splitext(dest)[1].lower() not in IMAGE_EXT:
            notes.append(f"Пропущено «{dest}»: призначення не має розширення зображення."); continue
        if a.mode == "audit":
            notes.append(f"Пропущено «{dest}»: прогін в режимі аудиту, у репозиторій не пишемо."); continue
        if a.mode != "broad" and root != project and not inside(root, project):
            notes.append(f"Пропущено «{dest}»: у режимі {a.mode} прогін пише лише у свій проєкт."); continue
        if not any(inside(root, r) for r in allowed_roots):
            notes.append(f"Пропущено «{dest}»: ця тека не належить прогону і не відкрита йому для запису."); continue
        def fenced(rel):
            """True when the run may not create this path (checked for every name tried). The
            write_paths are the project's, as the write-gate reads them: a path is taken from the
            project's root, not from the root of a repository nested inside it."""
            if a.mode == "broad":
                return False
            from_project = os.path.relpath(os.path.join(root, rel), project)
            if from_project.startswith(".."):
                return True
            return not any(glob_re(p).match(from_project) for p in write_paths)
        if fenced(dest):
            notes.append(f"Пропущено «{dest}»: поза write_paths прогону ({', '.join(write_paths) or 'не задано'}; шлях від кореня проєкту — {os.path.relpath(os.path.join(root, dest), project)})."); continue
        # Every folder on the way that already exists must be a folder, not a link out of the repository.
        parts, here, linked = dest.split("/"), root, False
        for part in parts[:-1]:
            here = os.path.join(here, part)
            if os.path.islink(here):
                linked = True; break
            if os.path.exists(here) and not os.path.isdir(here):
                linked = True; break
        if linked:
            notes.append(f"Пропущено «{dest}»: по дорозі символьне посилання або файл замість теки."); continue
        folder = os.path.join(root, *parts[:-1]) if len(parts) > 1 else root
        # One image that cannot be written is that image's failure, said by name; the others stand,
        # and nothing half-written is left (review of 22 Dec: one error lost every image's record).
        made, k, refused, target = None, 1, None, None
        try:
            os.makedirs(folder, exist_ok=True)
            if not inside(os.path.realpath(folder), root):
                notes.append(f"Пропущено «{dest}»: тека веде поза репозиторій."); continue
            stem, ext = os.path.splitext(parts[-1])
            data = open(real, "rb").read()
            while made is None and k < 100:
                name = parts[-1] if k == 1 else f"{stem}-v{k}{ext}"
                target = os.path.join(folder, name)
                if fenced("/".join(parts[:-1] + [name])):
                    refused = "/".join(parts[:-1] + [name]); break
                try:
                    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o644)
                except FileExistsError:
                    k += 1; target = None; continue
                with os.fdopen(fd, "wb") as fh:
                    fh.write(data)
                made = target
        except OSError as e:
            if target and made is None:
                try:
                    os.unlink(target)
                except OSError:
                    pass
            failed.append(dest)
            notes.append(f"Не вдалося покласти «{dest}»: {e.strerror or e}. Це зображення не перенесено — попроси Codex ще раз або поклади його сам і скажи про це.")
            continue
        if refused:
            notes.append(f"Пропущено «{dest}»: він уже є, а «{refused}» поза write_paths прогону — не кладу ні туди, ні поверх."); continue
        if made is None:
            notes.append(f"Не вдалося покласти «{dest}»: зайняті всі назви до -v99."); continue
        rel = os.path.relpath(made, root)
        if rel != dest:
            notes.append(f"«{dest}» уже є — зображення покладено поруч як «{rel}», і патч Codex уже посилається на цю назву.")
        notes.append(f"Зображення Codex: {rel} (з {gen})")
        # Its bytes, for the gate: an image is his only while the file still holds what he made, not
        # whatever someone later saved under the same name (design-coverage.py).
        images.append({"generated": real, "file": made, "dest": dest, "rel": rel, "sha256": hashlib.sha256(data).hexdigest()})
        status = "made"

    print(json.dumps({"status": status, "images": images, "failed": failed, "notes": notes}, ensure_ascii=False))


if __name__ == "__main__":
    sys.exit(main())
