#!/usr/bin/env python3
"""Whether the look of a change is Codex's design (bin/lib/review-eyes.sh, design_consulted).

The change's visual files arrive on stdin, one per line (as review_visual_files names them: a file of
the primary project as is, one of another repository of the run under that folder's name). The look
is Codex's when, after his designs under this task are taken back out of the file as it is now, no
visual line is left changed against the base:
  * his designs are the `consult-codex --design` calls of the task's dispatches recorded as applying;
    their patches are taken back newest first, each hunk where it now stands whole — its context and
    added lines, in order, anywhere in the file (lines of Claude's may have moved it) — replaced by
    its old side. A hunk that does not stand whole is not in the tree, and nothing of it is taken out;
  * an image is his when a design brought it in and the file still holds the bytes it brought.
Taking his hunks out, rather than matching lines against a set of his: one `padding: 8px;` of his in
.card does not cover a second one of Claude's in .banner, his line in the wrong block is not his
design, and a second design that turns his blue into green still leaves the first one's red→blue
explained (reviews of 20–21 Dec). A design already in the base covers nothing changed since, and one
that is in the base is not taken out again (an earlier piece's design under a later one).
All of it is read in the visual lines only — the file's, the base's and each hunk's: a logic line
Claude changes inside the context of his hunk neither hides the hunk nor becomes the look (22 Dec).

Usage: design-coverage.py --records design-consults.jsonl --ids '["D-1", …]'
                          --repos '[{"prefix": "", "dir": …, "base": …}, …]'  < visual files
Exit 0: covered. Exit 1: not, with the first line that is not his printed.
"""
import argparse
import difflib
import hashlib
import importlib.util
import json
import os
import subprocess
import sys

# What a visual line is, from the same rules that decide a file is visual (lib/visual-diff.py): in a
# style or markup file every line; in code the lines that carry interface, by themselves or by where
# they stand — a logic line Claude adds beside Codex's markup in the same App.tsx is not the look.
_spec = importlib.util.spec_from_file_location("visual_diff", os.path.join(os.path.dirname(os.path.abspath(__file__)), "visual-diff.py"))
_vd = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(_vd)

IMAGE = (".png", ".jpg", ".jpeg", ".webp", ".gif")


def git(repo, *args, check=False):
    r = subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, errors="replace")
    return (r.returncode == 0) if check else r.stdout


def norm(text):
    """A file's lines as compared here: stripped, blanks dropped (indentation and spacing are not
    authorship)."""
    return [l.strip() for l in text.splitlines() if l.strip()]


def unquote(name):
    """A path as git writes it in a diff header: "b/\\321\\201…" for a name with any byte it would
    escape (core.quotepath). Read back to the name on disk, so стилі.css is matched (22 Dec)."""
    if len(name) >= 2 and name[0] == '"' and name[-1] == '"':
        try:
            return name[1:-1].encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1").decode("utf-8")
        except (UnicodeError, ValueError):
            return name[1:-1]
    return name


def patch_hunks(path):
    """{file: [(new side, old side)]} of a unified diff, each side its lines in order, normalised."""
    out, cur, hunk = {}, None, None
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        return out
    for line in text.splitlines():
        if line.startswith("+++ "):
            name = line[4:].strip()
            name = unquote(name)
            cur = None if name == "/dev/null" else (name[2:] if name.startswith("b/") else name)
            hunk = None
            continue
        if line.startswith("--- ") or line.startswith("diff --git"):
            hunk = None
            continue
        if line.startswith("@@"):
            if cur is not None:
                hunk = ([], [])
                out.setdefault(cur, []).append(hunk)
            continue
        if cur is None or hunk is None or line.startswith("\\"):
            continue
        body = line[1:].strip()
        if not body:
            continue
        if line.startswith("+"):
            hunk[0].append(body)
        elif line.startswith("-"):
            hunk[1].append(body)
        else:
            hunk[0].append(body); hunk[1].append(body)
    return out


def find_run(lines, run):
    """Where `run` first stands as consecutive lines of `lines`, or -1."""
    n = len(run)
    if n == 0:
        return -1
    for i in range(len(lines) - n + 1):
        if lines[i:i + n] == run:
            return i
    return -1


def take_out(path, full, hunks, base_v, seen):
    """`full` (a file's lines, normalised) with each of his hunks that stands in it replaced by its old
    side, last hunk first. Two ways to stand:
      * whole, every line of it in order — replaced as it is;
      * its visual lines in order among the file's visual lines, with a logic line of its context
        changed (Claude may edit logic inside his hunk) — taken only where one of that context still
        stands beside them, so his markup for one function is not found in another's (22 Dec).
    A hunk whose visual new side is in the base and whose old side is not was there before this part
    began: the base's, not something to explain."""
    for new, old in reversed(hunks):
        new_v, old_v = visual_only(path, new, seen), visual_only(path, old, seen)
        if not new_v or (find_run(base_v, new_v) >= 0 and (not old_v or find_run(base_v, old_v) < 0) and new_v != old_v):
            continue
        at = find_run(full, new)
        if at >= 0:
            full = full[:at] + old + full[at + len(new):]
            continue
        # His context on each side of his visual lines, and how many lines of it: one of those on each
        # side must stand in as many lines right there in the file.
        vis_at = [i for i, l in enumerate(new) if l in new_v]
        pre = [l for l in new[:vis_at[0]] if l in old] if vis_at else []
        post = [l for l in new[vis_at[-1] + 1:] if l in old] if vis_at else []
        flags = _vd.visual_flags(path, full)
        where = [i for i, f in enumerate(flags) if f]
        vis = [full[i] for i in where]
        k = find_run(vis, new_v)
        while k >= 0:
            s, e = where[k], where[k + len(new_v) - 1]
            before, after = full[max(0, s - len(pre)):s], full[e + 1:e + 1 + len(post)]
            if (not pre or any(c in before for c in pre)) and (not post or any(c in after for c in post)):
                drop = set(where[k:k + len(new_v)])
                full = [l for i, l in enumerate(full[:s]) if i not in drop] + old_v + \
                       [l for i, l in enumerate(full[s:], s) if i not in drop]
                break
            nxt = find_run(vis[k + 1:], new_v)
            k = -1 if nxt < 0 else k + 1 + nxt
    return full


def visual_only(path, lines, keep=frozenset()):
    """The visual lines of `lines`, in order; `keep` adds lines known visual from the file around."""
    return [l for l, f in zip(lines, _vd.visual_flags(path, lines)) if f or l in keep]


def sha256(path):
    try:
        with open(path, "rb") as fh:
            return hashlib.sha256(fh.read()).hexdigest()
    except OSError:
        return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--records", required=True)
    ap.add_argument("--ids", default="[]")
    ap.add_argument("--repos", default="[]")
    a = ap.parse_args()
    ids = set(json.loads(a.ids or "[]"))
    repos = json.loads(a.repos or "[]")
    visual = [l.strip() for l in sys.stdin if l.strip()]
    if not visual:
        return 1

    def real(p):
        return os.path.realpath(p)

    def repo_of(path):
        """The repository a visual file belongs to, and the file's path inside it."""
        for r in sorted(repos, key=lambda r: -len(r.get("prefix", ""))):
            pre = r.get("prefix", "")
            if pre and path.startswith(pre):
                return r, path[len(pre):]
        for r in repos:
            if not r.get("prefix"):
                return r, path
        return None, path

    # His designs, oldest first: per visual path, the hunks of each; his images with their bytes.
    designs, images = [], {}
    try:
        records = [json.loads(l) for l in open(a.records) if l.strip()]
    except (OSError, ValueError):
        records = []
    for rec in records:
        if not rec.get("applies") or rec.get("dispatch_id") not in ids:
            continue
        root, patch = rec.get("root", ""), rec.get("patch", "")
        if not root or not os.path.isdir(root):
            continue
        repo = next((r for r in repos if real(r["dir"]) == real(root)), None)
        pre = repo.get("prefix", "") if repo else os.path.basename(root.rstrip("/")) + "/"
        if os.path.isfile(patch):
            designs.append({pre + f: h for f, h in patch_hunks(patch).items()})
        for img in rec.get("images", []):
            fp, digest = img.get("file", ""), img.get("sha256", "")
            if fp and digest:
                images[pre + os.path.relpath(real(fp), real(root))] = (fp, digest)

    for path in visual:
        if path.lower().endswith(IMAGE):
            fp, digest = images.get(path, ("", ""))
            if not digest:
                print(f"{path}: an image no design of Codex's brought in"); return 1
            if sha256(fp) != digest:
                print(f"{path}: not the image Codex's design brought in (the file has changed since)"); return 1
            continue
        repo, inner = repo_of(path)
        if repo is None:
            print(f"{path}: not in any repository of the run"); return 1
        try:
            now = norm(open(os.path.join(repo["dir"], inner), encoding="utf-8", errors="replace").read())
        except OSError:
            now = []
        at_base = bool(repo.get("base")) and git(repo["dir"], "cat-file", "-e", f"{repo['base']}:{inner}", check=True)
        base = norm(git(repo["dir"], "show", f"{repo['base']}:{inner}")) if at_base else []
        base_v, now_v = visual_only(path, base), visual_only(path, now)
        seen = frozenset(base_v) | frozenset(now_v)
        full = now
        for d in reversed(designs):
            if path in d:
                full = take_out(path, full, d[path], base_v, seen)
        his = visual_only(path, full, seen)
        # What is left changed against the base, once his hunks are out, is not his.
        for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(None, base_v, his, autojunk=False).get_opcodes():
            if tag == "equal":
                continue
            if j2 > j1:
                print(f"{path}: + {his[j1][:120]}"); return 1
            print(f"{path}: - {base_v[i1][:120]}"); return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
