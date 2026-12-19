#!/usr/bin/env python3
"""How long the heavy commands of a project took, read from the worker's own transcripts.

  command-time.py classify <command>                          → the kind of heavy command, or nothing
  command-time.py scan     <transcript> <history.jsonl>        → adds the heavy runs it finds (once each)
  command-time.py backfill <transcripts dir> <history.jsonl> [days] [max MB]
  command-time.py hint     <history.jsonl> <command>           → the words for the worker, or nothing

A model has no feel for time. In a large platform-upgrade project (Dec 2026) a worker rebuilt a whole image for 224
minutes to run one 16-minute check after a Python package edit, then did it again that day; its own
waits on builds, migrations and suites were 2.5 times the review gate's. Nothing told it what the
command it was about to run had cost before. This is that memory: every heavy command's duration in
the project, from the transcripts Claude Code already writes — a foreground command from its call
to its result, a background one (or one Claude Code moved to the background) from its call to the
notification that it ended. A background launch's own instant result is never taken as its time.
"""
import hashlib
import json
import os
import re
import shlex
import statistics
import sys
import time
from datetime import datetime

NOTIFY = re.compile(r"<task-id>([^<]+)</task-id>.*?<status>(completed|failed|killed|stopped|cancelled|canceled|error)</status>", re.S)
BG_ID = re.compile(r"(?:running in background with ID|moved to the background \(ID): ([A-Za-z0-9_-]+)")
IMAGE, XCODE, GRADLE, SUITE, MIGRATE = ("збірка образу", "xcodebuild", "gradle", "повний набір тестів",
                                         "міграція чи відновлення даних")
# Words that run the command after them: `env A=1 x`, `time x`, `timeout 600 x`, `uv run x`.
WRAP = {"env", "time", "nice", "sudo", "nohup", "command", "exec", "caffeinate", "stdbuf", "setsid"}
WRAP_RUN = {"uv", "poetry", "pipenv", "npx", "pnpx", "bundle"}       # `<tool> run|exec x`
GRADLE_TASK = re.compile(r"^(?:\S*:)?(?:test|build|assemble|bundle|connected|check|lint)\w*$", re.I)


def words(part):
    try:
        return shlex.split(part, posix=True)
    except ValueError:
        return part.split()


KEYWORDS = {"do", "then", "else", "elif", "if", "while", "until", "!", "{", "}", "time"}


def kind_of(argv, depth=0):
    """The kind of one simple command, by the program it runs and its arguments."""
    while argv and argv[0] in KEYWORDS:
        argv = argv[1:]
    if argv and argv[0] in ("for", "case", "select", "function"):
        return ""
    while argv and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", argv[0]):
        argv = argv[1:]
    while argv:
        a0 = os.path.basename(argv[0])
        if a0 in WRAP:
            argv = argv[1:]
            while argv and (argv[0].startswith("-") or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", argv[0])):
                argv = argv[1:]
            continue
        if a0 == "timeout":
            argv = [x for x in argv[1:] if not x.startswith("-")][1:]
            continue
        if a0 in WRAP_RUN and len(argv) > 1 and argv[1] in ("run", "exec"):
            argv = argv[2:]
            continue
        if a0 in WRAP_RUN and a0 in ("npx", "pnpx"):
            argv = argv[1:]
            continue
        break
    if not argv:
        return ""
    a0 = os.path.basename(argv[0])
    rest = argv[1:]
    if a0 in ("bash", "sh", "zsh") and rest:
        if rest[0] == "-c" and len(rest) > 1 and depth < 3:
            return classify(rest[1], depth + 1)
        script = next((x for x in rest if not x.startswith("-")), "")
        return kind_of([script] + rest[rest.index(script) + 1:], depth + 1) if script else ""
    if a0 in ("python", "python3") and rest[:1] == ["-m"] and len(rest) > 1:
        return kind_of(rest[1:], depth + 1)
    if a0 in ("python", "python3") and rest and rest[0].endswith("manage.py"):
        return kind_of(rest, depth + 1)
    if a0 == "manage.py" or a0.endswith("/manage.py"):
        return MIGRATE if any(x in ("migrate", "loaddata") for x in rest) else ""
    if a0 in ("docker", "podman"):
        sub = [x for x in rest if not x.startswith("-")]
        if sub[:1] == ["build"] or sub[:2] == ["buildx", "build"] or sub[:2] == ["image", "build"]:
            return IMAGE
        if sub[:1] == ["compose"] and "build" in sub[1:3]:
            return IMAGE
        if sub[:1] == ["compose"] and len(sub) > 2 and sub[1] in ("run", "exec") and depth < 3:
            return kind_of(sub[3:], depth + 1)
        return ""
    if a0 == "docker-compose":
        return IMAGE if "build" in [x for x in rest if not x.startswith("-")][:2] else ""
    if a0 == "tutor":
        sub = [x for x in rest if not x.startswith("-")]
        if sub[:2] == ["images", "build"] or (len(sub) > 1 and sub[1] == "launch"):
            return IMAGE
        if len(sub) > 2 and sub[1] == "do" and sub[2] in ("init", "importdemocourse"):
            return MIGRATE
        if len(sub) > 2 and sub[1] in ("run", "exec") and depth < 3:
            return kind_of(sub[3:], depth + 1)
        return ""
    if re.match(r"^build_mfe(\.sh)?$", a0):
        return IMAGE
    if a0 == "xcodebuild":
        quiet = {"-list", "-showBuildSettings", "-version", "-showsdks", "-help", "-usage", "-showdestinations",
                 "-showTestPlans", "-resolvePackageDependencies"}
        return "" if quiet & set(rest) else XCODE
    if a0 in ("gradlew", "gradle"):
        return GRADLE if any(GRADLE_TASK.match(x) for x in rest if not x.startswith("-")) else ""
    if a0 in ("run-all.sh", "verify.sh", ".night-verify.sh", "run_tests.sh"):
        return SUITE
    if a0 in ("pytest", "py.test"):
        # Narrow when it names test files or tests (or picks by -k); what follows --deselect, --ignore
        # and the like is the suite minus something, still the suite.
        takes = {"--deselect", "--ignore", "--ignore-glob", "-m", "-p", "-c", "-o", "--rootdir", "--maxfail", "-n"}
        pos, skip = [], False
        for x in rest:
            if skip:
                skip = False; continue
            if x in takes:
                skip = True; continue
            if not x.startswith("-"):
                pos.append(x)
        narrow = "-k" in rest or any("::" in x or x.endswith(".py") for x in pos)
        return "" if narrow else SUITE
    if a0 in ("npm", "yarn", "pnpm"):
        sub = [x for x in rest if not x.startswith("-")]
        return SUITE if sub[:1] == ["test"] or sub[:2] == ["run", "test"] else ""
    if a0 == "go":
        return SUITE if rest[:1] == ["test"] and "./..." in rest else ""
    if a0 == "cargo":
        return SUITE if rest[:1] == ["test"] else ""
    if a0 == "make":
        return SUITE if any(x in ("test", "verify", "check") for x in rest) else ""
    if a0 in ("pg_restore", "mongorestore") or a0.startswith("restore_to"):
        return MIGRATE
    return ""


def commands(line):
    """The simple commands of a shell line, each as its words, split where the shell splits them —
    `&&`, `||`, `;`, `|`, `&`, a new line — outside quotes; redirections and their targets dropped."""
    line = (line or "").replace("\\\n", " ")
    # A here-document's body is text, not commands: `python3 - <<'E' … E` runs python3, whatever the
    # script inside says.
    for m in list(re.finditer(r"<<-?\s*['\"]?(\w+)['\"]?", line))[::-1]:
        nl = line.find("\n", m.end())
        if nl < 0:
            continue
        end = re.search(r"\n\s*%s\s*(?:\n|$)" % re.escape(m.group(1)), line[nl:])
        line = line[:nl] + (line[nl + end.end() - 1:] if end else "")
    try:
        # Not split on spaces alone: `cd /x; make` has its `;` glued to a word.
        lx = shlex.shlex(line, posix=True, punctuation_chars="();<>|&\n")
        lx.whitespace, lx.whitespace_split = " \t\r", False
        lx.wordchars += "$:~@%+,=^!{}[]#*?"
        toks = list(lx)
    except ValueError:
        # Unbalanced quotes (a line cut short): split where the shell would, then on spaces.
        return [p.split() for p in re.split(r"\s*(?:&&|\|\||;|\||&|\n)\s*", line) if p.strip()]
    out, cur, skip = [], [], False
    for t in toks:
        if skip:
            skip = False; continue
        if t and set(t) <= set(";&|\n()"):
            if cur:
                out.append(cur)
            cur = []
            continue
        if t and t[0] in "<>" and set(t) <= set("<>&"):
            skip = True                      # `> file`: the target is no word of the command
            if cur and cur[-1].isdigit():
                cur.pop()                    # the `2` of `2>`
            continue
        cur.append(t)
    if cur:
        out.append(cur)
    return out


def classify(cmd, depth=0):
    """The heaviest kind among the commands a shell line runs; nothing for a line that only names one
    (`cat run-all.sh`, `rg "docker build"`, `echo …`)."""
    for argv in commands(cmd or ""):
        k = kind_of(argv, depth)
        if k:
            return k
    return ""


def detached(cmd):
    """A line that sends its work to the background itself (`… &`, nohup … &, setsid, disown): its
    result comes at once, and nothing in the transcript says when the work ended."""
    c = re.sub(r"'[^']*'|\"[^\"]*\"", "''", cmd or "")
    return bool(re.search(r"(?<![&>])&(?![&>])\s*(?:$|;|\n|\)|disown)", c)) or "disown" in c or bool(re.match(r"\s*setsid\b", c))


def sig(cmd):
    """The command as a repeat of itself, kept as a digest: a command line can carry a token or a
    password, and the history needs only to know two runs were the same command."""
    c = re.sub(r"^\s*cd\s+(\"[^\"]*\"|'[^']*'|\S+)\s*(&&|;)\s*", "", cmd or "")
    return hashlib.sha256(re.sub(r"\s+", " ", c).strip().encode()).hexdigest()[:20]


def ts(s):
    try:
        return datetime.fromisoformat((s or "").replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def text_of(content):
    if isinstance(content, str):
        return content
    out = []
    for b in content or []:
        if isinstance(b, dict):
            c = b.get("content", b.get("text", ""))
            out.append(c if isinstance(c, str) else text_of(c))
    return "\n".join(out)


def runs_in(path):
    """Every heavy command of one transcript that has ended, with how long it took."""
    calls, bg, out = {}, {}, []
    session = os.path.basename(path).rsplit(".", 1)[0]
    try:
        f = open(path, errors="replace")
    except OSError:
        return out
    with f:
        for line in f:
            if '"Bash"' not in line and "tool_result" not in line and "task-id" not in line:
                continue
            try:
                r = json.loads(line)
            except ValueError:
                continue
            t = ts(r.get("timestamp"))
            m = r.get("message") if isinstance(r.get("message"), dict) else {}
            content = m.get("content")
            if r.get("type") == "assistant" and isinstance(content, list):
                for b in content:
                    if isinstance(b, dict) and b.get("type") == "tool_use" and b.get("name") == "Bash" and t:
                        cmd = (b.get("input") or {}).get("command") or ""
                        kind = classify(cmd)
                        if kind and not detached(cmd):
                            calls[b.get("id")] = dict(id=b.get("id"), kind=kind, sig=sig(cmd), start=t, session=session,
                                                      bg=bool((b.get("input") or {}).get("run_in_background")))
                continue
            text = r.get("content") if r.get("type") == "queue-operation" else None
            if r.get("type") == "user" and isinstance(content, list):
                for b in content:
                    if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("tool_use_id") in calls and t:
                        c = calls.pop(b["tool_use_id"])
                        res = text_of(b.get("content"))
                        m2 = BG_ID.search(res)
                        if m2:
                            bg[m2.group(1)] = c          # its time is when it ends, not this
                        elif not c["bg"]:
                            out.append(dict(c, secs=round(t - c["start"]), status="error" if b.get("is_error") else "done"))
                text = text_of(content)
            elif r.get("type") == "user" and isinstance(content, str):
                text = content
            if text and t:
                for tid, st in NOTIFY.findall(text):
                    c = bg.pop(tid, None)
                    if c:
                        out.append(dict(c, secs=round(t - c["start"]), status=st, bg=True))
    return out


def load(history):
    seen, rows, plain = set(), [], False
    try:
        for line in open(history):
            try:
                r = json.loads(line)
            except ValueError:
                continue
            s_ = r.get("sig") or ""
            if not re.fullmatch(r"[0-9a-f]{20}", s_):
                r["sig"] = sig(s_); plain = True       # a record from before digests: its text goes
            if r.get("id") not in seen:
                seen.add(r.get("id")); rows.append(r)
    except OSError:
        pass
    if plain:
        tmp = history + ".tmp"
        with open(tmp, "w") as f:
            for r in rows:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
        os.replace(tmp, history)
    return seen, rows


def add(history, runs):
    seen, _ = load(history)
    new = [r for r in runs if r.get("id") and r["id"] not in seen]
    if new:
        os.makedirs(os.path.dirname(history) or ".", exist_ok=True)
        with open(history, "a") as f:
            for r in new:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    return len(new)


def mins(s):
    m = s / 60
    return "%d хв" % round(m) if m >= 1 else "%d с" % s


def hint(history, cmd, now=None):
    kind = classify(cmd)
    if not kind:
        return ""
    _, rows = load(history)
    same_kind = [r for r in rows if r.get("kind") == kind and r.get("secs", 0) > 0]
    if not same_kind:
        return ""
    long_s = int(os.environ.get("SUPERVISOR_COMMAND_TIME_LONG", "600"))
    durs = [r["secs"] for r in same_kind]
    if max(durs) < long_s and statistics.median(durs) < long_s / 2:
        return ""        # cheap enough here: no reason to stop and think
    now = now or time.time()
    today = time.strftime("%Y-%m-%d", time.localtime(now))
    n_today = sum(1 for r in same_kind if time.strftime("%Y-%m-%d", time.localtime(r["start"])) == today)
    exact = [r["secs"] for r in sorted(same_kind, key=lambda r: r.get("start", 0)) if r.get("sig") == sig(cmd)]
    n_long = sum(1 for d in durs if d >= long_s)
    lines = ["⏱ «%s» у цьому проєкті: %d запусків, медіана %s, найдовший %s, довших за %s — %d; сьогодні вже %d."
             % (kind, len(durs), mins(statistics.median(durs)), mins(max(durs)), mins(long_s), n_long, n_today)]
    if exact:
        lines.append("Саме ця команда: %d разів, медіана %s, останній раз %s."
                     % (len(exact), mins(statistics.median(exact)), mins(exact[-1])))
    lines.append("Перш ніж запускати: чи доведе те, що ти змінив, вужчий крок — тести саме зміненого файлу, пакет у "
                 "вже запущеному контейнері, dev-сервер замість збірки образу? Повний набір і фінальні перевірки рушій "
                 "проганяє сам перед прийняттям — для цього запускати їх не треба. Якщо команда справді потрібна, "
                 "запусти її ще раз — вдруге її не зупинять; довгу — у фоні (run_in_background), і чекай сповіщення, а не "
                 "в циклі sleep.")
    return " ".join(lines)


def backfill(tdir, history, days=30, max_mb=300):
    cutoff = time.time() - days * 86400
    files = []
    for fn in os.listdir(tdir):
        if fn.endswith(".jsonl"):
            p = os.path.join(tdir, fn)
            try:
                st = os.stat(p)
            except OSError:
                continue
            if st.st_mtime >= cutoff:
                files.append((st.st_mtime, st.st_size, p))
    budget, n = max_mb * 1024 * 1024, 0
    for _, size, p in sorted(files, reverse=True):     # newest first, until the budget is spent
        if size > budget:
            continue
        budget -= size
        n += add(history, runs_in(p))
    return n


def main():
    a = sys.argv[1:]
    if not a:
        return 2
    if a[0] == "classify" and len(a) >= 2:
        print(classify(a[1]))
    elif a[0] == "scan" and len(a) >= 3:
        add(a[2], runs_in(a[1]))
    elif a[0] == "backfill" and len(a) >= 3:
        backfill(a[1], a[2], int(a[3]) if len(a) > 3 else 30, int(a[4]) if len(a) > 4 else 300)
    elif a[0] == "hint" and len(a) >= 3:
        h = hint(a[1], a[2])
        if h:
            print(h)
    else:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
