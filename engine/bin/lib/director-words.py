#!/usr/bin/env python3
"""The director's own words in a run: which messages are his, and when the last one reached the worker.

Read by the review gate (hooks/review-gate.sh) for two questions:
    turns <transcript> [<follow-ups.jsonl> <thread id>]   his last messages, for the reviewer
    last  <transcript> [<follow-ups.jsonl> <thread id>]   when the last one reached the worker
                                                          (epoch seconds; nothing when there is none)

Messages, not lines. Every message is sent to the worker inside a brief of some 25 lines, his words
first and the engine's notes after them; the reviewer used to be given the last six LINES of the
conversation, which were always those notes, and was told that they defined the task. So: the last
six messages, each whole, with its time and without the brief around it. When they do not fit, the
long ones are cut and the short ones are not: «підтверджую» must not be lost behind a pasted log.

His words are what he typed or sent. Not his: a tool's result, a hook's feedback, a notification, a
summary of a compacted conversation, a slash command's output, a nudge the engine types. A message
the app wrote for him ([BULAVA] …) is shown to the reviewer, marked, but answers no question.
"""
import json
import re
import sys
from datetime import datetime

KEEP = 6                 # messages of each kind
ROOM = 6000              # characters for what he typed, shared among those messages
ROOM_HANDED = 4000       # … and for what was handed over while the worker worked

# Lines the engine puts around his words (supervisor-lib.sh, compose_task_prompt and
# task_language_line; pipeline-compose.sh). Matched with what follows the heading, so a heading of
# his own is not taken for one. tests/test-director-words.sh composes a real brief against this.
PREFIXES = ("Працюй за стандартами якості (дизайн-скіли", "Пиши тільки в межах write_paths цього RunSpec")
NOTES = re.compile(r"^\s*(?:" + "|".join((
    r"\[QUALITY\] (?:Це візуальна зміна|Змінюється користувацький)",
    r"\[BUDGET\] profile=",
    r"\[ПРОДОВЖЕННЯ\] Це наступний крок",
    r"\[ДЕГРАДОВАНИЙ РЕЖИМ\]",
    r"\[СПІЛЬНЕ ОСМИСЛЕННЯ\] Перед реалізацією",
    r"\[РЕСЕРЧ\] Прочитай перед",
    r"\[ДИЗАЙН-ПРЕЦЕДЕНТ\] Прочитай",
    r"\[КОНСУЛЬТАЦІЇ З CODEX\] Під час",
    r"\[ДИЗАЙН ПИШЕ CODEX\] Усе, що",
    r"\[ДОСЛІДЖЕННЯ\] Результат цієї задачі",
    r"\[РОЛІ ПІДГОТОВКИ\] Узгоджене",
    r"\[ДОКАЗ\] Якщо твоє твердження",
    r"\[ПЛАН\] ",
    r"\[ЗАВЕРШЕННЯ\] Коли задача",
    r"\[LANGUAGE\] (?:The person wrote|The message above|Answer in the language)",
)) + ")", re.M)
# A Busy Chat message typed at an idle worker (supervisor-lib.sh, busy_chat_context).
BUSY = re.compile(r"\A📨 Директор написав тобі в Busy Chat[^\n]*\n(.*)\n\s*(?:Дай йому коротку|Це прийшло посеред)[^\n]*\Z", re.S)
PASTE = re.compile(r'^\s*</?pasted_content id="[0-9a-f]+">\s*$', re.M)

# Typed at the worker by the engine or written by Claude Code itself, in the person's place.
NOT_HIS = (
    "Stop hook feedback:", "<task-notification>", "<command-", "<local-command-", "<bash-",
    "[Request interrupted by user", "This session is being continued from a previous conversation",
    "[BULAVA] A permission dialog waited",
    "Продовжуй роботу над поточною задачею. Працюй за специфікацією",
    "Codex знову доступний, а перевірка твоєї роботи",
    "Сесію Claude Code перезапущено:",
    "Попередній хід обірвала помилка сервісу Claude",
)


def when(value):
    """Epoch seconds of an ISO time, or of the engine's own local «2026-12-25 17:20:38»; None if unreadable.

    A time written in whole seconds is taken as the beginning of that second: when a declaration was
    made in the same one, it counts as the later of the two and is honoured."""
    s = str(value or "").strip()
    try:
        t = datetime.fromisoformat(re.sub(r"([+-]\d\d)(\d\d)$", r"\1:\2", s.replace("Z", "+00:00")))
    except ValueError:
        return None
    return t.timestamp()


def words(content):
    """The text of a message, or None when it is a tool's answer rather than something written."""
    if isinstance(content, str):
        return content
    if not isinstance(content, list):
        return None
    out = []
    for b in content:
        if not isinstance(b, dict):
            continue
        if b.get("type") == "tool_result":
            return None
        if b.get("type") == "text":
            out.append(b.get("text") or "")
        elif b.get("type") == "image":
            out.append("[зображення]")
    return "\n".join(out)


def without_brief(text):
    busy = BUSY.match(text)
    if busy:
        return busy.group(1).strip()
    briefed = text.startswith(PREFIXES)
    if briefed:
        text = text.partition("Задача:")[2] or text
    # The notes follow his words; the first of them ends the message. At the very start there is
    # nothing before it that could be his, so nothing is cut there.
    m = NOTES.search(text)
    if m and text[:m.start()].strip():
        text = text[:m.start()]
    return text.strip()


def typed(path):
    """[(epoch or None, text, from the app)] — the messages of the conversation, in order."""
    out = []
    try:
        f = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return out
    with f:
        for line in f:
            if '"user"' not in line and "queued_command" not in line:
                continue
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if not isinstance(r, dict) or r.get("isMeta") or r.get("isCompactSummary") or r.get("isSidechain"):
                continue
            src = r
            if r.get("type") == "user":
                text = words((r.get("message") or {}).get("content"))
            elif r.get("type") == "attachment":
                # Written into the terminal while a turn ran, taken by that turn.
                src = r.get("attachment") or {}
                if src.get("type") != "queued_command" or src.get("isMeta") \
                        or src.get("commandMode", "prompt") != "prompt":
                    continue
                text = words(src.get("prompt"))
            else:
                continue
            origin = src.get("origin")
            if isinstance(origin, dict) and origin.get("kind", "human") != "human":
                continue
            text = PASTE.sub("", text or "").strip()
            if not text or text.startswith(NOT_HIS):
                continue
            text = without_brief(text)
            if text and not text.startswith(NOT_HIS):
                out.append((when(r.get("timestamp")), text, text.startswith("[BULAVA]")))
    return out


def handed(path, thread):
    """What reached the worker inside a turn or at a stop: kept by the engine, not in the turns above."""
    out = []
    try:
        f = open(path, encoding="utf-8", errors="replace")
    except OSError:
        return out
    with f:
        for line in f:
            try:
                r = json.loads(line)
            except ValueError:
                continue
            if isinstance(r, dict) and (r.get("thread_id") or "") == thread and str(r.get("text") or "").strip():
                text = str(r["text"]).strip()
                out.append((when(r.get("at")), text, text.startswith("[BULAVA]")))
    return out


def fit(texts, room):
    """The same texts within `room` characters: the short ones whole, the long ones cut to equal size,
    each keeping its beginning and its end."""
    left, share = room, {}
    order = sorted(range(len(texts)), key=lambda i: len(texts[i]))
    for n, i in enumerate(order):
        share[i] = min(len(texts[i]), left // (len(order) - n))
        left -= share[i]
    out = []
    for i, t in enumerate(texts):
        if len(t) > share[i]:
            tail = share[i] // 4
            t = "%s\n[… пропущено %d знаків …]\n%s" % (
                t[:share[i] - tail].rstrip(), len(t) - share[i], t[len(t) - tail:].lstrip())
        out.append(t)
    return out


def show(messages, room):
    messages = messages[-KEEP:]
    texts = fit([m[1] for m in messages], room)
    out = []
    for (at, _, app), text in zip(messages, texts):
        stamp = datetime.fromtimestamp(at).strftime("%Y-%m-%d %H:%M:%S") if at else "час невідомий"
        out.append("[%s%s]\n%s" % (stamp, " · написав застосунок" if app else "", text))
    return "\n\n".join(out)


def main(argv):
    if len(argv) < 3 or argv[1] not in ("turns", "last"):
        sys.exit(__doc__)
    said = typed(argv[2])
    later = handed(argv[3], argv[4] if len(argv) > 4 else "") if len(argv) > 3 and argv[3] else []
    if argv[1] == "last":
        times = [at for at, _, app in said + later if at and not app]
        if times:
            print("%.3f" % max(times))
        return
    parts = []
    if said:
        parts.append(show(said, ROOM))
    if later:
        parts.append("(The director's follow-ups, handed to the worker while it worked — the times say which "
                     "request is the newest:)\n" + show(later, ROOM_HANDED))
    if parts:
        print("\n\n".join(parts))


if __name__ == "__main__":
    main(sys.argv)
