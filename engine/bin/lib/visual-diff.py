#!/usr/bin/env python3
"""The files of a change that alter what a person sees — decided by what changed in them, not only
by their names (bin/lib/review-eyes.sh, review_visual_files).

  * tests, snapshots and dependency folders are never visual;
  * styles, markup, layouts, images, asset catalogues and storyboards are visual by what they are;
  * code (JS/TS/JSX/TSX, Vue, Svelte, Swift, Kotlin, Dart) is visual when its changed lines carry
    interface: JSX elements and className/style, SwiftUI views and modifiers, Compose, Flutter
    widgets. A logic-only change in a .tsx or a *View.swift is not visual; markup changed in a plain
    src/App.js is (review of 20 Dec); a line is visual by its place too — inside a Vue <template> or
    <style>, Svelte markup, a JSX style={{ … }} over several lines, a styled`…` rule (21 Dec);

Usage: visual-diff.py --repo DIR [--base SHA] [--prefix NAME/]  → one path per line.
"""
import argparse
import re
import subprocess

TEST = re.compile(r"(^|/)(tests?|__tests__|__snapshots__|spec|specs|[^/]*UITests|[^/]*Tests)/"
                  r"|\.(test|spec|stories)\.[a-z]+$|Tests?\.(swift|kt)$|_test\.(dart|go|py)$|\.snap$", re.I)
VENDOR = re.compile(r"(^|/)(node_modules|vendor|Pods|build|dist|\.next|DerivedData|\.gradle)/")
BY_KIND = re.compile(r"\.(css|scss|sass|less|styl|html?|xib|storyboard|svg|png|jpe?g|webp|gif)$"
                     r"|\.xcassets/|(^|/)res/(layout|drawable|mipmap|values)[^/]*/", re.I)
CODE = re.compile(r"\.(jsx?|tsx?|mjs|vue|svelte|swift|kt|dart)$", re.I)
# What a line of code that carries interface looks like, per language: SwiftUI's `.fill(` is a view
# modifier in Swift and an array method in JavaScript (review of 22 Dec).
JSX_LINE = re.compile(
    # JSX / HTML-ish markup in code, and styling props
    # (an element, not a type argument: `useState<string>(` and `Array<Item>` follow a name)
    r"(?<![\w$.])</?[A-Za-z][\w.]*(\s+[\w:-]+=|\s*/>|>)|\bclassName=|\bstyle=\{|\bsx=\{|\bstyled[.(]|css`|<template\b")
SWIFT_LINE = re.compile(
    r"\.(padding|font|fontWeight|foregroundStyle|foregroundColor|background|frame|cornerRadius|shadow|opacity|overlay"
    r"|clipShape|fill|stroke|tint|buttonStyle|listStyle|navigationTitle|toolbar|blur|scaleEffect|rotationEffect"
    r"|rotation3DEffect|offset|border|mask|saturation|brightness|contrast|grayscale|hueRotation|blendMode"
    r"|colorMultiply|lineLimit|multilineTextAlignment|kerning|tracking|lineSpacing|textCase|bold|italic"
    r"|underline|strikethrough|aspectRatio|resizable|scaledToFit|scaledToFill|imageScale|symbolRenderingMode"
    r"|controlSize|labelStyle|toggleStyle|pickerStyle|textFieldStyle|ignoresSafeArea|safeAreaInset|zIndex"
    r"|position|fixedSize|layoutPriority|contentShape|animation|transition|preferredColorScheme|accentColor"
    r"|containerShape|presentationDetents|listRowBackground|scrollContentBackground)\("
    r"|\b(VStack|HStack|ZStack|LazyVStack|LazyHStack|LazyVGrid|LazyHGrid|Grid|Text|Image|Button|Label|Spacer"
    r"|Divider|ScrollView|Toggle|Form|List|NavigationStack|GeometryReader)\s*[({]"
    r"|\b(NSColor|UIColor|NSFont|UIFont)\b|\bColor\.\w+")
KOTLIN_LINE = re.compile(
    r"\bModifier\.|@Composable|\b(Column|Row|Box|Icon|Surface|Card|Text|Image|Button|Spacer|LazyColumn|LazyRow)\s*\("
    r"|MaterialTheme|\.dp\b|\.sp\b|Color\(0x")
DART_LINE = re.compile(
    r"\bWidget build\b|\b(Container|Padding|EdgeInsets|TextStyle|BoxDecoration|Column|Row|Text|SizedBox|Center"
    r"|Scaffold|Icon)\s*\(|\bColors\.\w+")
UI_LINE = re.compile("|".join(r.pattern for r in (JSX_LINE, SWIFT_LINE, KOTLIN_LINE, DART_LINE)))
# A container whose arguments go on over lines (`VStack(\n spacing: 24\n)`, `Column(\n modifier = …`):
# every line until its parenthesis closes is the look too.
CONTAINER_OPEN = re.compile(r"\b(VStack|HStack|ZStack|LazyVStack|LazyHStack|LazyVGrid|LazyHGrid|Grid|ScrollView"
                            r"|Column|Row|Box|LazyColumn|LazyRow|Container|Padding|SizedBox|Text|Button)\s*\(")


def comment_lines(lines):
    """Per line: whether it is only a comment — `//`, a `/* … */` or `<!-- … -->` on its own lines, or
    any line inside one that runs over lines. Read with the comment's bounds, not by its first
    character: `* { margin: 0; }` and `#hero .title { … }` are rules (review of 22 Dec)."""
    out, closing = [], None
    for line in lines:
        s = line.strip()
        if closing:
            out.append(True)
            if closing in s:
                rest = s.split(closing, 1)[1].strip()
                closing = None
                if rest:
                    out[-1] = False      # code after the comment ends on this line
            continue
        if s.startswith("//"):
            out.append(True); continue
        for opener, closer in (("/*", "*/"), ("<!--", "-->")):
            if s.startswith(opener):
                body = s[len(opener):]
                if closer in body:
                    out.append(not body.split(closer, 1)[1].strip())
                else:
                    out.append(True); closing = closer
                break
        else:
            out.append(False)
    return out


def ui_line_for(path):
    ext = path.lower().rsplit(".", 1)[-1]
    if ext == "swift":
        return SWIFT_LINE
    if ext == "kt":
        return KOTLIN_LINE
    if ext == "dart":
        return DART_LINE
    return JSX_LINE


# A changed line is visual by what is around it, too (review of 21 Dec): `color: red;` inside a Vue
# file's <style>, `backgroundColor: 'red',` inside a JSX style={{ … }} spread over lines, a rule in a
# styled`…` template. Sections and blocks are found by reading the whole file, a line at a time.
STYLE_BLOCK = re.compile(r"\b(style|sx|contentContainerStyle|imageStyle|textStyle)=\{\{|\bStyleSheet\.create\(")
STYLE_TICK = re.compile(r"\bstyled(\.\w+|\([^)]*\))(\.attrs\([^)]*\))?`|\b(css|keyframes|createGlobalStyle)`")


def visual_flags(path, lines):
    """Per line of `lines` (a file's lines in order, as they are or stripped): whether it is visual."""
    if BY_KIND.search(path):
        # A comment in a stylesheet or markup changes nothing a person sees (review of 22 Dec).
        return [not c for c in comment_lines(lines)]
    ext = path.lower().rsplit(".", 1)[-1]
    ui = ui_line_for(path)
    flags, section, depth, tick, cdepth = [], None, 0, False, 0
    comments = comment_lines(lines)
    for idx, line in enumerate(lines):
        s = line.strip().lower()
        v = bool(ui.search(line))
        if cdepth > 0:
            v = True
            cdepth = max(cdepth + line.count("(") - line.count(")"), 0)
        elif ext in ("swift", "kt", "dart"):
            m = CONTAINER_OPEN.search(line)
            if m:
                cdepth = max(line[m.start():].count("(") - line[m.start():].count(")"), 0)
        if ext in ("vue", "svelte"):
            # Vue: <template> and <style> are the look, <script> is not. Svelte: all but <script>.
            if s.startswith("<script"):
                section = "script"
            elif s.startswith("<template") or s.startswith("<style"):
                section = "ui"
            if section == "ui" or (ext == "svelte" and section is None):
                v = True
            if s.startswith("</script") or s.startswith("</template") or s.startswith("</style"):
                section = None
            if s.startswith("<script") or s.startswith("</script"):
                v = False   # the script's own tags are not the look
        if tick:
            v = True
            if line.count("`") % 2 == 1:
                tick = False
        elif depth > 0:
            v = True
            depth += line.count("{") + line.count("(") - line.count("}") - line.count(")")
            depth = max(depth, 0)
        else:
            m = STYLE_BLOCK.search(line)
            if m:
                v = True
                rest = line[m.start():]
                depth = max(rest.count("{") + rest.count("(") - rest.count("}") - rest.count(")"), 0)
            m = STYLE_TICK.search(line)
            if m:
                v = True
                tick = line[m.end():].count("`") % 2 == 0
        if comments[idx]:
            v = False
        flags.append(v)
    return flags


def changed_visual(repo, base, f, untracked):
    """Whether any line that changed in code file `f` since `base` is visual, read in its file's context."""
    try:
        now = open(f"{repo}/{f}", encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        now = []
    if untracked:
        return any(visual_flags(f, now))
    old = git(repo, "show", f"{base}:{f}").splitlines()
    new_flags, old_flags = visual_flags(f, now), visual_flags(f, old)
    for h in re.finditer(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", git(repo, "diff", "-U0", base, "--", f), re.M):
        o, oc, n, nc = int(h[1]), int(h[2] or 1), int(h[3]), int(h[4] or 1)
        if any(old_flags[i - 1] for i in range(o, o + oc) if 0 < i <= len(old_flags)):
            return True
        if any(new_flags[i - 1] for i in range(n, n + nc) if 0 < i <= len(new_flags)):
            return True
    return False


def git(repo, *args):
    try:
        return subprocess.run(["git", "-c", "core.quotepath=off", "-C", repo, *args], capture_output=True, text=True,
                              errors="replace").stdout
    except OSError:
        return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo", required=True)
    ap.add_argument("--base", default="")
    ap.add_argument("--prefix", default="")
    a = ap.parse_args()
    if git(a.repo, "rev-parse", "--git-dir").strip() == "":
        return
    base = a.base if a.base and git(a.repo, "cat-file", "-t", a.base).strip() else "HEAD"
    # Names as they are: NUL-separated, never git's quoted "\\321\\201…" for a Cyrillic name, which
    # matched no extension and let стилі.css through (review of 22 Dec).
    tracked = [f for f in git(a.repo, "diff", "--name-only", "-z", base, "--").split("\0") if f]
    untracked = [f for f in git(a.repo, "ls-files", "-z", "--others", "--exclude-standard").split("\0") if f]
    out = []
    for f in sorted(set(tracked + untracked)):
        if TEST.search(f) or VENDOR.search(f):
            continue
        if BY_KIND.search(f):
            # A picture or a binary asset is the look whatever changed; a stylesheet or markup only
            # when more than its comments did.
            if re.search(r"\.(png|jpe?g|webp|gif|svg)$|\.xcassets/|(^|/)res/(drawable|mipmap)", f, re.I) \
                    or changed_visual(a.repo, base, f, f in untracked):
                out.append(f)
            continue
        if not CODE.search(f):
            continue
        if changed_visual(a.repo, base, f, f in untracked):
            out.append(f)
    for f in out:
        print(a.prefix + f)


if __name__ == "__main__":
    main()
