#!/usr/bin/env python3
"""Whether an interpreter command line may write (hooks/write-gate.sh).

The command arrives on stdin. Exit 1 when everything it runs is a RECOGNISED read; exit 0 (may
write) otherwise. Nothing is a read by default:

  * only Python is read, and only code the command line shows — `-c '…'` or a here-document;
    a script by name, code piped in, node, ruby and perl are writes (cat and jq read the run's
    state well enough);
  * the code is parsed (ast) and every call in it must be one of the reads listed below; a name
    this list does not know — `unknown_operation(path)` — is a write;
  * `open` is a read only in mode r, rt or rb (or with no mode), the mode a plain string;
  * an import is allowed only of a module listed here.

A Vyriy worker reading its plan with `python3 -c "json.load(open(…))"` was refused twice in an
afternoon (19 Dec); a rule that recognised writes instead of reads then let `open(…,'wb')`, which
empties the file, through. This one names what is allowed.
"""
import ast
import re
import shlex
import sys

READ_MODES = {"r", "rt", "tr", "rb", "br"}
MODULES = {"json", "sys", "os", "os.path", "pathlib", "re", "datetime", "collections", "glob",
           "time", "itertools", "textwrap", "pprint", "math", "statistics", "string"}
# Calls by their last name. None of these writes, deletes, or runs other code.
READ_CALLS = {
    # builtins
    "print", "len", "str", "int", "float", "bool", "list", "dict", "tuple", "set", "frozenset",
    "sorted", "reversed", "enumerate", "range", "zip", "min", "max", "sum", "any", "all", "repr",
    "isinstance", "type", "map", "filter", "abs", "round", "format", "next", "iter", "hash", "ord",
    "chr", "divmod", "hasattr", "id",
    # reading files and folders
    "load", "loads", "dumps", "read", "readline", "readlines", "read_text", "read_bytes", "Path",
    "PurePath", "exists", "is_file", "is_dir", "stat", "lstat", "iterdir", "glob", "rglob", "listdir",
    "scandir", "walk", "getsize", "getmtime", "getctime", "basename", "dirname", "join", "isfile",
    "isdir", "islink", "abspath", "realpath", "expanduser", "relpath", "splitext", "resolve",
    "getenv", "getcwd", "as_posix", "with_suffix", "relative_to", "close",
    # strings, collections, numbers, time
    "get", "keys", "values", "items", "split", "rsplit", "strip", "rstrip", "lstrip", "startswith",
    "endswith", "lower", "upper", "title", "encode", "decode", "count", "index",
    "find", "rfind", "splitlines", "zfill", "ljust", "rjust", "center", "isdigit", "isalpha",
    "append", "extend", "insert", "pop", "sort", "copy", "setdefault", "update", "most_common",
    "Counter", "defaultdict", "OrderedDict", "deque", "namedtuple", "chain", "groupby", "islice",
    "fromtimestamp", "fromisoformat", "strftime", "strptime", "isoformat", "now", "utcnow", "today",
    "time", "timestamp", "timedelta", "datetime", "date", "match", "search", "fullmatch", "findall",
    "finditer", "sub", "group", "groups", "groupdict", "span", "start", "end", "pprint", "pformat",
    "dedent", "indent", "shorten", "fill", "wrap", "mean", "median", "exit",
}
# Attributes that are data, not operations (os.path, a stat result, a date, a path's parts).
DATA_ATTRS = {
    "path", "argv", "environ", "stdin", "st_size", "st_mtime", "st_ctime", "st_mode", "name", "stem",
    "suffix", "suffixes", "parent", "parents", "parts", "days", "seconds", "microseconds", "year",
    "month", "day", "hour", "minute", "second", "sep", "linesep", "maxsize", "version", "platform",
    "real", "imag", "pi", "e", "inf", "nan", "JSONDecodeError", "pathsep", "curdir",
}
BUILTIN_NAMES = set(dir(__import__("builtins")))
WRITE_INTERPRETERS = re.compile(r"(^|[\s;&|(`/])(node|nodejs|ruby|perl|php|deno|bun|osascript|swift)(\s|$)")
PYTHON = re.compile(r"^(.*/)?python[0-9.]*$")


def open_is_read(call):
    """open(path, mode) or <path>.open(mode); only a literal read mode."""
    is_method = isinstance(call.func, ast.Attribute) and not (
        isinstance(call.func.value, ast.Name) and call.func.value.id in ("io", "codecs"))
    mode = None
    for kw in call.keywords:
        if kw.arg == "mode":
            mode = kw.value
        elif kw.arg is None:
            return False            # **kwargs: the mode cannot be read
    if mode is None:
        idx = 0 if is_method else 1
        if any(isinstance(a, ast.Starred) for a in call.args):
            return False
        if len(call.args) > idx:
            mode = call.args[idx]
    if mode is None:
        return True
    return isinstance(mode, ast.Constant) and isinstance(mode.value, str) and mode.value in READ_MODES


def call_name(func):
    if isinstance(func, ast.Name):
        return func.id
    if isinstance(func, ast.Attribute):
        return func.attr
    return None


def code_is_read(code):
    try:
        tree = ast.parse(code)
    except SyntaxError:
        return False
    # `open` is judged by its mode, so it must be called where it is named: passed on as a value
    # (`map(open, paths, ['w'])`, `f = open`) its mode cannot be read.
    called = {id(n.func) for n in ast.walk(tree) if isinstance(n, ast.Call)}
    for node in ast.walk(tree):
        if (isinstance(node, ast.Name) and node.id == "open"
                or isinstance(node, ast.Attribute) and node.attr == "open") and id(node) not in called:
            return False
        if isinstance(node, ast.Import):
            if any(a.name not in MODULES for a in node.names):
                return False
        elif isinstance(node, ast.ImportFrom):
            if (node.module or "") not in MODULES or node.level:
                return False
        elif isinstance(node, ast.Call):
            name = call_name(node.func)
            if name is None:
                return False                    # a call of a call, a subscript: unknown
            if name == "open":
                if not open_is_read(node):
                    return False
            elif name == "compile":
                # re.compile only
                if not (isinstance(node.func, ast.Attribute) and isinstance(node.func.value, ast.Name)
                        and node.func.value.id == "re"):
                    return False
            elif name not in READ_CALLS:
                return False
        elif isinstance(node, (ast.Global, ast.Nonlocal, ast.Delete)):
            return False
        # A function is also reached without calling it here: `map(os.remove, paths)`. So every
        # attribute must be a known read or plain data, and a builtin named anywhere must be one of
        # the reads — not only the ones called by name.
        if isinstance(node, ast.Attribute):
            if node.attr == "compile":
                if not (isinstance(node.value, ast.Name) and node.value.id == "re"):
                    return False
            elif node.attr not in READ_CALLS and node.attr not in DATA_ATTRS and node.attr != "open":
                return False
        elif isinstance(node, ast.Name) and node.id in BUILTIN_NAMES \
                and node.id not in READ_CALLS and node.id != "open" \
                and node.id not in ("True", "False", "None", "Exception", "KeyError", "ValueError",
                                    "IndexError", "OSError", "FileNotFoundError", "StopIteration"):
            return False
    return True


def heredocs(cmd):
    """Bodies of here-documents, in order: (start index of '<<', body)."""
    out = []
    for m in re.finditer(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1", cmd):
        tag = m.group(2)
        nl = cmd.find("\n", m.end())
        if nl < 0:
            continue
        end = re.search(r"(?m)^\s*" + re.escape(tag) + r"\s*$", cmd[nl + 1:])
        if not end:
            continue
        out.append((m.start(), cmd[nl + 1:nl + 1 + end.start()]))
    return out


SAFE_FLAGS = {"-I", "-S", "-E", "-s", "-B", "-u", "-q", "-O", "-OO", "-P"}
SAFE_VALUE = re.compile(r"^[\w./@:+,~=%-]*$")
VAR = re.compile(r"\$(?:\{(\w+)\}|(\w+))")


def resolve(text, known):
    """The text with every $NAME / ${NAME} replaced by its known value; None if one is unknown.

    The shell expands these inside double quotes BEFORE Python reads the code, so a variable is
    part of the code: `X="'); import shutil; ('"; python3 -c "print('$X')"` runs shutil. Only a
    value that is a plain path-like word is put in; anything else is not a recognised read."""
    out, pos = [], 0
    for m in VAR.finditer(text):
        name = m.group(1) or m.group(2)
        if name not in known:
            return None
        out.append(text[pos:m.start()]); out.append(known[name]); pos = m.end()
    out.append(text[pos:])
    return "".join(out)


def shadowed(cwd, code):
    """Whether the folder Python runs in holds a module a read would import instead of the real one.

    `python3 -c` puts the current folder first on sys.path: a `json.py` there runs on `import json`,
    and so does an `enum.py` on the imports `json` makes itself. Any importable file or package in
    it named like a module of the standard library counts."""
    import os
    try:
        names = os.listdir(cwd)
    except OSError:
        return True
    std = set(getattr(sys, "stdlib_module_names", ())) | MODULES
    for n in names:
        full = os.path.join(cwd, n)
        stem = n.split(".", 1)[0]
        if stem not in std:
            continue
        if os.path.isdir(full):
            if os.path.exists(os.path.join(full, "__init__.py")):
                return True
        elif re.search(r"\.(py|pyc|so|pyd|pth)$", n):
            return True
    return False


def may_write(cmd, idir="", cwd="."):
    if WRITE_INTERPRETERS.search(cmd):
        return True
    # Command substitution runs a command before anything here could read it.
    if "$(" in cmd or "`" in cmd or "<(" in cmd or ">(" in cmd:
        return True
    docs = heredocs(cmd)
    # The shell words outside the here-documents' bodies.
    shell = cmd
    for _, body in docs:
        shell = shell.replace(body, "")
    try:
        lex = shlex.shlex(shell, posix=True, punctuation_chars=";&|()<>")
        lex.whitespace_split = True
        words = list(lex)
    except ValueError:
        return True
    import os
    known = {}
    for k in ("HOME", "TMPDIR", "USER"):
        if os.environ.get(k) and SAFE_VALUE.match(os.environ[k]):
            known[k] = os.environ[k]
    if idir and SAFE_VALUE.match(idir.replace(" ", "")):
        known["IDIR"] = idir
    if cwd and SAFE_VALUE.match(cwd.replace(" ", "")):
        known["PWD"] = cwd
    for w in words:
        # The environment Python starts with, and the folder it starts in, are part of what it runs.
        if re.match(r"^PYTHON\w*=", w) or w in ("env", "cd", "pushd", "popd", "source", ".", "eval", "exec", "alias"):
            return True
        m = re.match(r"^([A-Za-z_]\w*)=(.*)$", w, re.S)
        if m:
            v = resolve(m.group(2), known)
            if v is not None and SAFE_VALUE.match(v.replace(" ", "")) and "'" not in v and '"' not in v:
                known[m.group(1)] = v
            else:
                known.pop(m.group(1), None)
    pythons = 0
    doc_i = 0
    i = 0
    while i < len(words):
        w = words[i]
        if PYTHON.match(w):
            pythons += 1
            j = i + 1
            code = None
            while j < len(words):
                a = words[j]
                if a == "-c" and j + 1 < len(words):
                    code = words[j + 1]
                    break
                if a == "-" or a.startswith("<<"):
                    # code from a here-document right after it
                    k = j if a.startswith("<<") else j + 1
                    if k < len(words) and words[k].startswith("<<") or a.startswith("<<"):
                        if doc_i < len(docs):
                            code = docs[doc_i][1]; doc_i += 1
                    break
                if a in SAFE_FLAGS:
                    j += 1
                    continue
                break                           # a script by name, -m, -i or a flag not known
            if code is not None:
                code = resolve(code, known)
            if code is None or not code_is_read(code):
                return True
            if shadowed(cwd or ".", code):
                return True
            i = j + 1
            continue
        if w.startswith("<<"):
            doc_i += 1                          # a here-document for something else (cat)
        i += 1
    # No interpreter as a word (a file named "nodes", a grep for "python"): nothing runs code.
    return False


if __name__ == "__main__":
    _idir = sys.argv[1] if len(sys.argv) > 1 else ""
    _cwd = sys.argv[2] if len(sys.argv) > 2 else "."
    sys.exit(0 if may_write(sys.stdin.read(), _idir, _cwd) else 1)
