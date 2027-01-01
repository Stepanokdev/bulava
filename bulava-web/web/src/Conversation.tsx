import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { ArrowDown, Check, ChevronRight, CircleAlert, CircleCheck, CircleHelp, CircleSlash, FileText, LoaderCircle, RotateCw, Undo2, X } from "lucide-react";
import type { Attachment, ChatView, Item, ProjectView, QuestionItem, ReviewItem, Snapshot, Source } from "../../shared/types.ts";
import { api, type Link } from "./api.ts";
import type { Route } from "./App.tsx";
import { Markdown } from "./Markdown.tsx";
import { Now } from "./Now.tsx";
import { BLOCKS, CHOICES, CODEX_CHOICES, STATUS, clock, day, failText, phaseTone, plural, size, stepText } from "./words.ts";

type Of<K extends Item["kind"]> = Extract<Item, { kind: K }>;
type Row = { key: string; at: number } & ({ item: Exclude<Item, { kind: "tool" | "run" }>; first?: boolean } | { steps: Of<"tool">[]; tail: boolean });
interface Ctx { chat: ChatView; state: Snapshot; go(r: Route): void; act(p: Promise<unknown>): void; restore(m: { text: string; files: Attachment[] }): void }

function rowsOf(items: Item[]): Row[] {
  const rows: Row[] = [];
  let speaker = "";
  for (const item of items) {
    if (item.kind === "run") continue; // shown in the panel
    const last = rows.at(-1);
    if (item.kind === "tool") {
      if (last && "steps" in last) last.steps.push(item);
      else rows.push({ key: item.id, at: item.at, steps: [item], tail: false });
      continue;
    }
    // Claude is named once per answer, not at every paragraph between its steps.
    const who = item.kind === "text" ? "claude" : item.kind;
    rows.push({ key: item.id, at: item.at, item, first: who !== speaker });
    speaker = who;
  }
  const last = rows.at(-1);
  if (last && "steps" in last) last.tail = true;
  return rows;
}

export function Conversation({ items, loaded, project, link, showSteps, ...ctx }: Ctx & { items: Item[]; loaded: boolean; project: ProjectView; link: Link; showSteps?: () => void }) {
  const box = useRef<HTMLDivElement>(null);
  const inner = useRef<HTMLDivElement>(null);
  const stuck = useRef(true);
  const [away, setAway] = useState(false);
  const rows = useMemo(() => rowsOf(items), [items]);
  const bottom = (smooth = false) => { const b = box.current; if (b) b.scrollTo({ top: b.scrollHeight, behavior: smooth ? "smooth" : "instant" }); };

  useLayoutEffect(() => { stuck.current = true; setAway(false); bottom(); }, [ctx.chat.id, loaded]);
  useEffect(() => {
    // Follows new text only while the reader is at the end; someone reading above is left alone.
    const o = new ResizeObserver(() => { if (stuck.current) bottom(); });
    o.observe(inner.current!); o.observe(box.current!);
    return () => o.disconnect();
  }, []);
  const mine = items.filter((i) => i.kind === "user").at(-1)?.id;
  useEffect(() => { if (mine) { stuck.current = true; bottom(); } }, [mine]);

  let lastDay = "";
  return (
    <div className="scroll-wrap">
      <div className="scroll" ref={box} role="log" aria-label="Conversation" tabIndex={0} onScroll={(e) => {
        const b = e.currentTarget; stuck.current = b.scrollHeight - b.scrollTop - b.clientHeight < 60; setAway(!stuck.current);
      }}>
        <div className="column" ref={inner}>
          {!loaded && <div className="loading"><LoaderCircle className="spin" /></div>}
          {rows.map((r) => {
            const d = day(r.at), head = d !== lastDay; lastDay = d;
            return <div key={r.key} className="entry">{head && <div className="day">{d}</div>}{"steps" in r ? <Steps steps={r.steps} live={r.tail && link !== "lost" && phaseTone(ctx.chat.phase) === "live"} /> : <Entry item={r.item} first={!!r.first} {...ctx} />}</div>;
          })}
          {loaded && <Now items={items} project={project} chat={ctx.chat} state={ctx.state} link={link} showSteps={showSteps} />}
          {ctx.chat.degraded && <div className="now warn" role="status"><CircleAlert />{ctx.chat.degraded}</div>}
        </div>
      </div>
      {away && <button type="button" className="to-end" onClick={() => { stuck.current = true; bottom(true); }}><ArrowDown />Jump to latest</button>}
    </div>
  );
}

function Entry({ item, first, ...ctx }: Ctx & { item: Exclude<Item, { kind: "tool" | "run" }>; first: boolean }) {
  switch (item.kind) {
    case "user": return <Mine item={item} {...ctx} />;
    case "text": return <article className="said">{first && <p className="who"><b className="avatar">C</b>Claude<time>{clock(item.at)}</time></p>}{item.data.error ? <p className="fault"><CircleAlert />{item.data.text}</p> : <Markdown text={item.data.text} />}</article>;
    case "question": return <Question item={item} {...ctx} />;
    case "review": return <Review data={item.data} at={item.at} />;
    case "event": return <Event item={item} {...ctx} />;
  }
}

function Files({ chatId, list }: { chatId: string; list: Attachment[] }) {
  return <div className="files">{list.map((a) => {
    const url = `/api/chats/${chatId}/uploads/${a.id}/${encodeURIComponent(a.name)}`;
    return /^image\/(png|jpeg|gif|webp)$/.test(a.type)
      ? <a key={a.id} href={url} target="_blank" rel="noreferrer"><img src={url} alt={a.name} loading="lazy" /></a>
      : <a key={a.id} className="file" href={`${url}?download`}><FileText />{a.name}<small>{size(a.size)}</small></a>;
  })}</div>;
}

function sourceTitle(from: Source, state: Snapshot, go: Ctx["go"]) {
  const source = state.chats.find((c) => c.id === from.chat);
  const title = (source ? source.title : from.title).trim() || "New chat";
  return source ? <button type="button" title={title} onClick={() => go({ project: source.projectId, chat: source.id })}>“{title}”</button>
    : <span title={title}>“{title}”</span>;
}

function Mine({ item, chat, state, go, act, restore }: Ctx & { item: Of<"user"> }) {
  const { status, block, error, holder, from } = item.data;
  const label = STATUS[status];
  const takeBack = async () => {
    const { withdrawn } = await api<{ withdrawn: boolean }>("POST", `/messages/${item.id}/withdraw`);
    if (withdrawn) restore({ text: item.data.text, files: item.data.attachments });
  };
  const other = state.chats.find((c) => c.id === holder);
  return (
    <article className="mine">
      {from && <p className="byline">Sent by {sourceTitle(from, state, go)}</p>}
      <div className="bubble">{item.data.text && <p>{item.data.text}</p>}{item.data.attachments.length > 0 && <Files chatId={chat.id} list={item.data.attachments} />}</div>
      <div className={`delivery ${status}`}>
        <time>{clock(item.at)}</time>
        {label && <span>{label}</span>}
        {(status === "waiting" || status === "queued") && <button type="button" onClick={() => act(takeBack())}><Undo2 />Take back</button>}
        {status === "waiting" && <button type="button" onClick={() => act(api("POST", `/messages/${item.id}/takeover`, {}))}>{other ? `Stop “${other.title}” and send` : "Stop the current work and send"}</button>}
        {(status === "failed" || status === "uncertain") && <><button type="button" onClick={() => act(api("POST", `/messages/${item.id}/retry`, {}))}><RotateCw />Send again</button><button type="button" onClick={() => act(takeBack())}><Undo2 />Move back to draft</button></>}
      </div>
      {status === "failed" && error && <p className="fault"><CircleAlert />{failText(error)}</p>}
      {status === "uncertain" && <p className="hint">Claude may have received this message. Check the reply before sending it again.</p>}
      {block && <div className="card ask">
        <p className="lead">{BLOCKS[block.kind].text(block)}</p>
        {!!block.files?.length && <details><summary>Show the list</summary><ul className="paths">{block.files.map((f) => <li key={f}>{f}</li>)}</ul></details>}
        <p className="hint">{BLOCKS[block.kind].note}</p>
        <div className="buttons">{block.choices.map((c, n) => <button key={c} type="button" className={n ? "button" : "button primary"} onClick={() => act(api("POST", `/messages/${item.id}/retry`, { choice: c }))}>{CHOICES[c] ?? c}</button>)}
          <button type="button" className="button quiet" onClick={() => act(takeBack())}>Don’t send</button></div>
      </div>}
    </article>
  );
}

function Steps({ steps, live }: { steps: Of<"tool">[]; live: boolean }) {
  const [open, setOpen] = useState(false);
  const folded = !open && steps.length > (live ? 4 : 1);
  const shown = folded ? (live ? steps.slice(-3) : []) : steps;
  const failed = steps.filter((s) => s.data.status === "failed").length;
  return (
    <div className="steps">
      {(folded || open) && <button type="button" className="fold" aria-expanded={open} onClick={() => setOpen(!open)}><ChevronRight className={open ? "down" : ""} />{plural(live && folded ? steps.length - 3 : steps.length, "step", "steps")}{failed > 0 && !live && `, ${failed} failed`}</button>}
      {shown.map((s) => <Step key={s.id} step={s} live={live} />)}
    </div>
  );
}

function Step({ step, live }: { step: Of<"tool">; live: boolean }) {
  const [open, setOpen] = useState(false);
  const [verb, object] = stepText(step.data);
  const { status, input, output } = step.data;
  const mark = status === "running" && live ? <LoaderCircle className="spin" /> : status === "failed" ? <X className="bad" /> : status === "running" ? <CircleSlash /> : <Check />;
  return (
    <div className="step">
      <button type="button" aria-expanded={open} disabled={!input && !output} onClick={() => setOpen(!open)}>{mark}<span>{verb} {object}</span></button>
      {open && <div className="detail">{input && <pre tabIndex={0}>{input}</pre>}{output && <pre tabIndex={0} className={status === "failed" ? "bad" : ""}>{output}</pre>}</div>}
    </div>
  );
}

function Question({ item, chat, act }: Ctx & { item: Of<"question"> }) {
  const q: QuestionItem = item.data;
  const [picked, setPicked] = useState<string[][]>(() => q.parts.map(() => []));
  const [own, setOwn] = useState<string[]>(() => q.parts.map(() => ""));
  const [busy, setBusy] = useState(false);
  const send = (body: object) => { setBusy(true); act(api("POST", `/chats/${chat.id}/answer`, { question: item.id, ...body }).finally(() => setBusy(false))); };
  const heading = q.headline || q.parts[0]?.question || "Question";
  if (q.state !== "open") return (
    <div className="answered"><CircleHelp /><div><p className="clamp">{heading}</p><p className="hint">{q.state === "answered" ? `Answer: ${q.source === "codex" ? CODEX_CHOICES[q.answer ?? ""] ?? q.answer : q.answer}` : "The question closed without an answer."}</p></div></div>
  );
  const answers = q.parts.map((_, n) => [...picked[n]!, ...(own[n]!.trim() ? [own[n]!] : [])]);
  const single = q.parts.length === 1 && !q.parts[0]!.multi;
  const direct = q.source !== "hook";
  const toggle = (n: number, option: string, multi: boolean) => {
    if (direct) return send({ option });
    if (single) return send({ answers: [[option]] });
    setPicked(picked.map((p, i) => (i !== n ? p : p.includes(option) ? p.filter((o) => o !== option) : multi ? [...p, option] : [option])));
  };
  return (
    <section className="card ask" aria-label="Question for you">
      <p className="lead"><CircleHelp />{heading}</p>
      {q.recommendation && <p className="hint">Codex suggests: {q.recommendation}</p>}
      {q.parts.map((p, n) => (
        <div key={n} className="part">
          {p.question && p.question !== heading && <p className="asked">{p.question}</p>}
          <div className="options">{p.options.map((o) => (
            <button key={o} type="button" disabled={busy} aria-pressed={single || direct ? undefined : picked[n]!.includes(o)} onClick={() => toggle(n, o, p.multi)}>
              <span>{q.source === "codex" ? CODEX_CHOICES[o] ?? o : o}</span>{p.descriptions?.[o] && <small>{p.descriptions[o]}</small>}
            </button>
          ))}</div>
          {q.custom && <textarea rows={1} aria-label="Your own answer" placeholder="Answer in your own words" value={own[n]} onChange={(e) => setOwn(own.map((v, i) => (i === n ? e.target.value : v)))} />}
        </div>
      ))}
      {q.custom && (!single || own[0]!.trim()) && <div className="buttons"><button type="button" className="button primary" disabled={busy || answers.some((a) => !a.length)} onClick={() => send(direct ? { custom: own[0] } : { answers })}>Answer</button></div>}
    </section>
  );
}

function Review({ data, at }: { data: ReviewItem; at: number }) {
  const passed = /^(pass|approve|accept)/i.test(data.verdict);
  const [open, setOpen] = useState(!passed && !!data.findings);
  const title = passed ? "Codex accepted the work" : /fail|reject|change/i.test(data.verdict) ? "Codex asked for changes" : data.state === "BLOCKED" ? "Codex stopped the review" : "Codex could not reach a verdict";
  const more = !!data.findings || data.checks.length > 0;
  return (
    <section className={`card review ${passed ? "ok" : "no"}`}>
      <button type="button" className="lead" aria-expanded={open} disabled={!more} onClick={() => setOpen(!open)}>
        {passed ? <CircleCheck /> : <CircleAlert />}<span>{title}</span><small>{data.round > 1 && `round ${data.round}, `}{clock(at)}</small>{more && <ChevronRight className={open ? "down" : ""} />}
      </button>
      {open && <div className="body">{data.findings && <Markdown text={data.findings} />}{data.checks.length > 0 && <ul className="checks">{data.checks.map((c, i) => <li key={i}>{/pass|ok|success/i.test(c.status) ? <Check /> : <X className="bad" />}{c.name}</li>)}</ul>}</div>}
    </section>
  );
}

function Event({ item, state, go }: Ctx & { item: Of<"event"> }) {
  const d = item.data;
  if (d.code === "outcome") return <div className="card review no"><p className="lead"><CircleAlert />{d.result === "failed" ? "Could not finish" : "Your turn"}</p>{d.text && <div className="body"><Markdown text={d.text} /></div>}</div>;
  if (d.code === "stopped" && d.from) return <p className="event byline">Stopped by {sourceTitle(d.from, state, go)}<time>{clock(item.at)}</time></p>;
  const words: Record<string, string> = { stopped: "Stopped", revived: "Work resumed after a break", resumed: "Session restored", fresh: "New session" };
  return <p className="event">{words[d.code]}<time>{clock(item.at)}</time></p>;
}
