#!/usr/bin/env python3
"""Which XCTest classes a change can affect — so a review round runs those, not all of them.

Usage: xctest-select.py <project-dir> <base-sha> <test-target>... < changed-paths
       xctest-select.py --builds <project-dir> < changed-paths   → yes / no: does the app build from any of them

Prints one of:
  ALL                       run the whole suite (the change touches something everything reads,
                            or the selection would be most of the suite anyway)
  OUTSIDE + class lines     nothing the app is built from changed, but these tests read a changed
                            file outside it (an engine script, a fixture of the site): they run once
                            before acceptance, not in a review round — a round would build the app
                            for a change that is not in it
  NONE                      no test refers to anything that changed
  <Target>/<Class> lines    run exactly these

The rule is by reference, the same one the engine's shell suite uses (verify.sh,
select_shell_tests): a test is affected when it is itself changed, or when its text names something
the change declares — a type, or a member added in an extension — or the file name of a changed
resource. It errs towards running more: an unreadable file, a project file, a test helper with no
class of its own all answer ALL. The whole suite still runs once, as a final check, before the work
is accepted (verify.sh registers it), so a selection only decides what each round waits for.
"""
import os
import re
import subprocess
import sys

# A fix round compares two trees (the one the previous round verified, and the working tree as it is,
# new files included): verify.sh passes the second as XCTEST_SELECT_TO. Unset: base against the files.
TO = [os.environ["XCTEST_SELECT_TO"]] if os.environ.get("XCTEST_SELECT_TO") else []

PROJECT_WIDE = re.compile(r'(\.pbxproj|\.xcscheme|\.xctestplan|\.xcconfig|\.entitlements|Info\.plist|Package\.swift|Package\.resolved)$')
TYPE_DECL = re.compile(r'^(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|open|final|nonisolated|indirect)\s+)*(?:class|struct|enum|actor|protocol|typealias)\s+([A-Z][A-Za-z0-9_]*)', re.M)
EXTENSION = re.compile(r'^\s*(?:(?:public|internal|private|fileprivate)\s+)?extension\s+([A-Za-z0-9_.]+)', re.M)
MEMBER = re.compile(r'^\s+(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|static|final|override|nonisolated|mutating|class)\s+)*(?:func|var|let|case)\s+([A-Za-z_][A-Za-z0-9_]*)', re.M)
TEST_CLASS = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|final|open|nonisolated)\s+)*class\s+([A-Za-z0-9_]+)\s*:\s*([A-Za-z0-9_.]+)', re.M)
# Names too ordinary to mean "this test reads that code": every SwiftUI view has a body.
COMMON = {'body', 'id', 'init', 'name', 'title', 'value', 'text', 'description', 'hash', 'url', 'path',
          'state', 'model', 'store', 'items', 'count', 'data', 'error', 'kind', 'status', 'label',
          'none', 'some', 'true', 'false', 'self', 'start', 'stop', 'run', 'load', 'save', 'update'}
SHARE_FOR_ALL = 0.5
GENERAL_SHARE = 0.2


def read(path):
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            return f.read()
    except OSError:
        return None


DECL_LINE = re.compile(r'^[+-]\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|open|final|static|override|nonisolated|mutating|indirect|class)\s+)*(?:class|struct|enum|actor|protocol|typealias|func|var|let|case)\s+([A-Za-z_][A-Za-z0-9_]*)')
ENCLOSING = re.compile(r'^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|internal|private|fileprivate|open|final|static|override|nonisolated|mutating|class)\s+)*(?:func|var|init|class|struct|enum|actor)\s*([A-Za-z_][A-Za-z0-9_]*)?')


def changed_names(proj, base, rel, text):
    """The names a change in one Swift file touches: what its changed lines declare, and the member
    each hunk sits in. None when there is no diff to read."""
    import subprocess
    try:
        out = subprocess.run(['git', '-C', proj, 'diff', '-U0', '--no-color', base, *TO, '--', rel],
                             capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.SubprocessError):
        return None
    if out.returncode != 0 or not out.stdout.strip():
        return None
    if '\nnew file mode' in out.stdout or out.stdout.startswith('new file mode'):
        return None
    lines = text.split('\n')
    names = set()
    for line in out.stdout.split('\n'):
        m = re.match(r'^@@ -\d+(?:,\d+)? \+(\d+)', line)
        if m:
            # The member this hunk is inside: the nearest declaration above it.
            i = min(int(m.group(1)), len(lines)) - 1
            while i >= 0:
                e = ENCLOSING.match(lines[i])
                if e and e.group(1):
                    names.add(e.group(1)); break
                i -= 1
            continue
        if line.startswith(('+++', '---')):
            continue
        d = DECL_LINE.match(line)
        if d:
            names.add(d.group(1))
    return {n for n in names if len(n) >= 4 and n not in COMMON}


def changed_string_keys(proj, base, rel):
    """The catalogue keys whose entries a change touches (a key line, or any line under it)."""
    import subprocess
    try:
        out = subprocess.run(['git', '-C', proj, 'diff', '-U0', '--no-color', base, *TO, '--', rel],
                             capture_output=True, text=True, timeout=30)
        cur = read(os.path.join(proj, rel))
    except (OSError, subprocess.SubprocessError):
        return None
    if out.returncode != 0 or cur is None:
        return None
    lines = cur.split('\n')
    key_line = re.compile(r'^    "((?:[^"\\]|\\.)+)" : \{')
    keys = set()
    for line in out.stdout.split('\n'):
        m = re.match(r'^@@ -\d+(?:,\d+)? \+(\d+)', line)
        if m:
            i = min(int(m.group(1)), len(lines)) - 1
            while i >= 0:
                k = key_line.match(lines[i])
                if k:
                    keys.add(k.group(1)); break
                i -= 1
            continue
        k = key_line.match(line[1:]) if line[:1] in '+-' and not line.startswith(('+++', '---')) else None
        if k:
            keys.add(k.group(1))
    # A key is matched by its leading words: a test quotes the sentence, not the format specifiers.
    out_keys = set()
    for k in keys:
        lead = re.split(r'%[@dlfs0-9$.]+|\\n', k)[0].strip()
        if len(lead) >= 8:
            out_keys.add(lead)
    return out_keys


VERSION_LINE = re.compile(r'^\s*(MARKETING_VERSION|CURRENT_PROJECT_VERSION)\s*=\s*[^;]*;\s*$')


def only_version_changed(proj, base, rel):
    """True when every changed line of the file sets a version number, and something changed."""
    try:
        diff = subprocess.run(['git', '-C', proj, 'diff', '--no-renames', '-U0', base, *TO, '--', rel],
                              capture_output=True, text=True, timeout=60).stdout
    except Exception:
        return False
    lines = [l for l in diff.splitlines()
             if l[:1] in '+-' and not l.startswith('+++') and not l.startswith('---')]
    return bool(lines) and all(VERSION_LINE.match(l[1:]) for l in lines)


SYNC_ROOT = re.compile(r'isa = PBXFileSystemSynchronizedRootGroup;(?:(?!\};).)*?path = ("[^"]+"|[^;\s]+);', re.S)


def synchronized_roots(proj):
    """The folders an Xcode 16+ project builds from, as it lists them; empty when it lists none."""
    out = []
    for dp, dns, fns in os.walk(proj):
        dns[:] = [d for d in dns if not d.startswith('.') and d not in ('node_modules', 'DerivedData', 'build')]
        if dp.endswith('.xcodeproj') and 'project.pbxproj' in fns:
            text = read(os.path.join(dp, 'project.pbxproj')) or ''
            base = os.path.relpath(os.path.dirname(dp), proj)
            for m in SYNC_ROOT.finditer(text):
                path = m.group(1).strip('"')
                out.append(path if base == '.' else os.path.join(base, path))
            dns[:] = []
    return out


def builds(proj, changed):
    """Whether any changed path is one the app is built from (or the project itself): the verifier
    builds the app only then. The same rule as the selection below."""
    roots = synchronized_roots(proj)
    for rel in changed:
        if PROJECT_WIDE.search(rel):
            return True
        if roots:
            if any(rel == r or rel.startswith(r.rstrip('/') + '/') for r in roots):
                return True
        elif re.search(r'\.(swift|xcassets|plist)$|\.xcassets/', rel):
            return True
    return False


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == '--builds':
        changed = [l.strip() for l in sys.stdin if l.strip()]
        print('yes' if builds(sys.argv[2], changed) else 'no'); return
    if len(sys.argv) < 4:
        print('ALL'); return
    proj, base = sys.argv[1], sys.argv[2]
    targets = [t for t in sys.argv[3:] if t and not t.endswith('UITests')]
    changed = [l.strip() for l in sys.stdin if l.strip()]
    if not targets or not changed:
        print('ALL' if not targets else 'NONE'); return

    # Each test target's folder is the folder named like it, at the root (Xcode's default layout).
    tests = {}   # rel path -> (target, text, [classes])
    for t in targets:
        root = os.path.join(proj, t)
        if not os.path.isdir(root):
            print('ALL'); return          # a target we cannot find is a suite we cannot select from
        for dp, dns, fns in os.walk(root):
            for fn in fns:
                if not fn.endswith('.swift'):
                    continue
                full = os.path.join(dp, fn)
                text = read(full)
                if text is None:
                    print('ALL'); return
                classes = [c for c, base in TEST_CLASS.findall(text)]
                tests[os.path.relpath(full, proj)] = (t, text, classes)

    all_classes = {(t, c) for t, _, cs in tests.values() for c in cs}
    if not all_classes:
        print('ALL'); return
    selected = set()
    words = set()
    phrases = set()   # whole strings (catalogue keys), matched as they are

    # Folders the app is built from: a top-level folder that holds Swift. A file anywhere else — the
    # website's pages, a bot in another language, the engine's scripts — is not in any test's build.
    roots = synchronized_roots(proj)

    def builds_app(rel):
        if roots:
            return any(rel == r or rel.startswith(r.rstrip('/') + '/') for r in roots)
        top = rel.split('/', 1)[0]
        if '/' not in rel:
            return False
        if top not in app_dirs:
            d = os.path.join(proj, top)
            has = False
            for dp, dns, fns in os.walk(d):
                dns[:] = [x for x in dns if not x.startswith('.') and x not in ('node_modules', 'build', 'DerivedData')]
                if any(f.endswith('.swift') for f in fns):
                    has = True; break
            app_dirs[top] = has
        return app_dirs[top]
    app_dirs = {}
    touched = False
    app_side = False   # a changed file the app is built from, or a test of it
    same_name = {}
    try:
        listed = subprocess.run(['git', '-C', proj, 'ls-files'], capture_output=True, text=True, timeout=60).stdout
        for f in listed.splitlines():
            n = f.rsplit('/', 1)[-1]
            same_name[n] = same_name.get(n, 0) + 1
    except Exception:
        same_name = {}

    for rel in changed:
        if PROJECT_WIDE.search(rel):
            # A release stamps its version into the project file. A diff that changes nothing but
            # the version numbers builds the same code, so it selects nothing by itself.
            if rel.endswith('project.pbxproj') and only_version_changed(proj, base, rel):
                continue
            print('ALL'); return
        # A Swift file is the app's only where the project says what it builds from (a script of the
        # website in Swift is not): with no such list, any Swift counts, as before.
        if not builds_app(rel) and (roots or not rel.endswith('.swift')):
            # Outside what the app builds — yet a test may run it directly (the engine's
            # pipeline-tool.py, read by the app's tests). A file a test names by name is touched.
            # Named by its folder and name ("bin/pipeline-tool.py"), not the bare name: "index.html"
            # is a name half the tests use for files of their own.
            parts = rel.split('/')
            names = {rel, '/'.join(parts[-2:])} if len(parts) >= 2 else {rel}
            # As a path of its own: "artifacts/site/index.html" in a test is not the site's page.
            rxs = [re.compile(r'(?<![\w./-])' + re.escape(n) + r'(?![\w-])') for n in names]
            # A test may build the path itself and name only the file ("tests/\(script)" with
            # "test-artifact.sh"): the bare name counts when no other file in the repository has it.
            # "index.html", one of many, does not.
            base_name = parts[-1]
            if same_name.get(base_name, 0) == 1:
                rxs.append(re.compile(r'(?<![\w.-])' + re.escape(base_name) + r'(?![\w-])'))
            hit = [(t, c) for (t, text, classes) in tests.values() if classes and any(r.search(text) for r in rxs)
                   for c in classes]
            if hit:
                touched = True
                selected.update(hit)
            continue
        touched = True
        app_side = True
        if rel in tests:
            t, text, classes = tests[rel]
            if not classes:
                # A helper every test may lean on (a fixture builder, a base class).
                print('ALL'); return
            selected.update((t, c) for c in classes)
            continue
        if any(rel.startswith(t + '/') for t in targets):
            # A test target's resource (a fixture): the tests that name it.
            words.add(os.path.basename(rel))
            continue
        full = os.path.join(proj, rel)
        if rel.endswith('.swift'):
            text = read(full)
            stem = os.path.splitext(os.path.basename(rel))[0]
            if text is None:
                # Deleted: what it declared is gone, and the tests that named it still say so.
                words.add(stem); continue
            names = changed_names(proj, base, rel, text)
            if names is None:
                # No diff to read (a new file, or git would not say): everything it declares.
                names = set(TYPE_DECL.findall(text))
            words.update(names)
            words.add(stem.split('+')[-1])
        elif rel.endswith('.xcstrings'):
            # The strings catalogue is named by most tests that render anything; the strings that
            # changed are what a test can actually see.
            keys = changed_string_keys(proj, base, rel)
            if keys is None:
                print('ALL'); return
            phrases.update(keys)
        else:
            words.add(os.path.basename(rel))

    words = {w for w in words if w and w.lower() not in COMMON and len(w) >= 4}
    # A word most test files contain says nothing about which of them read the change ("when",
    # "AppModel"): such a word is dropped, and if dropping it leaves nothing, the change is too
    # general to select for — everything runs.
    texts = [text for (_, text, classes) in tests.values() if classes]
    general = set()
    for w in words:
        rx = re.compile(r'(?<![A-Za-z0-9_])' + re.escape(w) + r'(?![A-Za-z0-9_])')
        if sum(1 for tx in texts if rx.search(tx)) > GENERAL_SHARE * len(texts):
            general.add(w)
    words -= general
    if general and not words and not phrases and not selected:
        print('ALL'); return
    if words:
        pattern = re.compile(r'(?<![A-Za-z0-9_])(?:' + '|'.join(re.escape(w) for w in sorted(words, key=len, reverse=True)) + r')(?![A-Za-z0-9_])')
        for rel, (t, text, classes) in tests.items():
            if classes and pattern.search(text):
                selected.update((t, c) for c in classes)

    if phrases:
        for rel, (t, text, classes) in tests.items():
            if classes and any(p in text for p in phrases):
                selected.update((t, c) for c in classes)

    if not touched:
        # Nothing the app is built from changed: no test can see this change, now or at the end.
        print('UNTOUCHED'); return
    if not selected:
        print('NONE'); return
    if not app_side:
        # Only files outside the app changed, and some tests read them: those classes, once, at the end.
        print('OUTSIDE')
        for t, c in sorted(selected):
            print(f'{t}/{c}')
        return
    if len(selected) >= SHARE_FOR_ALL * len(all_classes):
        print('ALL'); return
    for t, c in sorted(selected):
        print(f'{t}/{c}')


if __name__ == '__main__':
    main()
