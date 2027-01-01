import { useEffect, useState } from "react";
import { Check, ChevronRight, Minus, Pause, Undo2, X } from "lucide-react";
import { isOver, readRun, wasHandedOver, type Round, type Run, type Step, type StepState } from "../../shared/run.ts";
import type { ChatView, Item, Phase, ProjectView, RunEvent, RunItem, Snapshot } from "../../shared/types.ts";
import type { Link } from "./api.ts";
import { Markdown } from "./Markdown.tsx";
import { noteText } from "./notes.ts";
import { MODES, clock, duration, phaseText, plural, second } from "./words.ts";

type Message = Extract<Item, { kind: "user" }>;
interface Shown { message: Message; data: RunItem | null }

/** The message whose steps are going on, or went on last. */
export function pick(items: Item[], chat: ChatView, project: ProjectView, state: Snapshot): Shown | null {
  const runs = new Map(items.flatMap((i) => (i.kind === "run" ? [[i.id.slice(4), i.data] as const] : [])));
  const mine = items.filter((i): i is Message => i.kind === "user");
  const newest = mine.at(-1);
  if (!newest) return null;
  const own = runs.get(newest.id);
  // A message sent while Claude works waits its turn: what goes on now is still the one before it.
  if (["working", "verifying", "reviewing", "question", "codexDecision", "limit", "offline", "reviving"].includes(chat.phase) && !(own && wasHandedOver(own))) {
    const before = mine.slice(0, -1).findLast((m) => { const r = runs.get(m.id); return r && wasHandedOver(r); });
    const data = before && runs.get(before.id);
    if (data && !isOver(data)) return { message: before, data };
  }
  if (own) return { message: newest, data: own };
  const settings = { ...state.defaults, ...project.run, ...chat.run };
  return { message: newest, data: newest.data.status === "delivered" ? null : { pipeline: settings.pipeline, review: settings.review, sentAt: newest.at, events: [] } };
}

export function RunTab({ items, loaded, chat, project, state, link }: { items: Item[]; loaded: boolean; chat: ChatView; project: ProjectView; state: Snapshot; link: Link }) {
  const shown = pick(items, chat, project, state);
  if (!loaded) return <div className="panel-body" />;
  if (!shown) return <div className="empty"><p>Send a message, and the steps Claude and Codex go through will appear here.</p></div>;
  if (!shown.data) return <div className="empty"><p>The steps of this message were not recorded. They will be for the next one.</p></div>;
  return <RunCard key={shown.message.id} message={shown.message} data={shown.data} items={items} chat={chat} state={state} lost={link === "lost"} />;
}

const MOVING: Phase[] = ["sending", "preparing", "working", "verifying", "reviewing", "reviving"];

function RunCard({ message, data, items, chat, state, lost }: { message: Message; data: RunItem; items: Item[]; chat: ChatView; state: Snapshot; lost: boolean }) {
  const [log, setLog] = useState(false);
  const run = readRun(data, chat.phase);
  const moving = MOVING.includes(chat.phase) && !lost;
  const failed = message.data.status === "failed";
  const head = headline(run, data, chat, state, lost);
  return (
    <div className="panel-body run">
      <header>
        <p className="run-head" role="status"><i className={`dot ${head.tone}`} /><b>{head.text}</b></p>
        {head.more && <p className="run-more">{head.more}</p>}
        <p className="run-task" title={message.data.text}>{message.data.text || message.data.attachments[0]?.name}</p>
      </header>
      <ol className="rail" aria-label="Steps">
        {run.rows.map((row) => <Stop key={row[0]!.id} row={failed ? row.map(unsent) : row} data={data} run={run} items={items} moving={moving} lost={lost} />)}
      </ol>
      <footer>
        <p><Elapsed data={data} phase={chat.phase} lost={lost} /><span>{MODES[data.pipeline]}</span></p>
        {data.events.length > 0 && <button type="button" className="button" aria-expanded={log} onClick={() => setLog(!log)}>{log ? "Hide event log" : "Event log"}</button>}
      </footer>
      {log && <Log data={data} />}
    </div>
  );
}

const unsent = (s: Step): Step => (s.id === "chat" ? { ...s, state: "parked" } : s.state === "queued" || s.state === "running" ? { ...s, state: "notRun" } : s);

export function headline(run: Run, data: RunItem, chat: ChatView, state: Snapshot, lost: boolean): { text: string; tone: string; more?: string } {
  if (lost) return { text: "Connection lost", tone: "warn", more: "This is the last state that reached the page. Work on the server continues." };
  const last = run.rounds.at(-1), note = run.outcome?.note && noteText(run.outcome.note);
  // The engine clears its marker a moment after the review has sent the work back; by then Claude has it again.
  const phase = chat.phase === "reviewing" && last?.state === "returned" ? "working" : chat.phase;
  const text = phaseText({ ...chat, phase }, state);
  switch (phase) {
    case "working": return { text, tone: "live", ...(last?.state === "returned" ? { more: `Fixing what ${last.report ? "the report’s review" : "review"} round ${last.round} sent back${last.findings ? `: ${plural(last.findings, "finding", "findings")}` : ""}.` } : {}) };
    case "verifying": return { text: run.finalChecks ? "Running the final checks" : text, tone: "live" };
    case "reviewing": return run.finalChecks ? { text: "Running the final checks", tone: "live", more: "Codex accepted the work." } : { text, tone: "live", ...(last?.state === "running" ? { more: `${roundText(last)}.` } : {}) };
    case "sending": case "preparing": case "reviving": return { text, tone: "live" };
    case "done": {
      const result = run.outcome?.result;
      if (result === "passed") return { text: "Work accepted", tone: "good", ...(note ? { more: note } : {}) };
      if (result === "debt") return { text: run.rounds.length ? "Accepted with notes" : "Finished without review", tone: "good", more: note || (data.review ? undefined : "Codex review is off.") };
      return { text, tone: "good" };
    }
    case "needsReview": case "interrupted": case "question": case "codexDecision": case "blocked": case "limit": case "offline":
      return { text, tone: chat.phase === "interrupted" ? "bad" : "warn", ...(chat.phase === "needsReview" && note ? { more: note } : {}) };
    default: return { text, tone: "" };
  }
}

const roundText = (r: { round?: number; max?: number }) => `Round ${r.round}${r.max ? ` of ${r.max}` : ""}`;

const TITLES: Record<Step["id"], string> = {
  chat: "Chat message", context: "Neutral context", "peer-claude": "Claude’s position", "peer-codex": "Codex’s position", align: "Align the positions",
  compose: "Brief for Claude", deliver: "Claude does the work", scope: "Scope of changes", verify: "Build and checks", review: "Codex review",
};
const titleOf = (id: Step["id"], data: RunItem) => (id === "review" && data.pipeline === "review-team" ? "Review by a Codex team" : TITLES[id]);

const LABELS: Record<StepState, string> = {
  queued: "Not yet", running: "Working", done: "Done", approved: "Approved", failed: "Failed", returned: "Sent back", waiting: "Waiting", skipped: "Skipped",
  unavailable: "Unavailable", cancelled: "Cancelled", parked: "Not delivered", notRun: "Not run", noRecord: "No record", stopped: "Stopped", interrupted: "Interrupted",
};
const TONES: Record<StepState, string> = {
  queued: "next", running: "going", done: "good", approved: "good", failed: "bad", returned: "warn", waiting: "warn", skipped: "none", unavailable: "none",
  cancelled: "none", parked: "warn", notRun: "none", noRecord: "none", stopped: "none", interrupted: "bad",
};
/** Several steps side by side show the state that matters most among them. */
function together(row: Step[]): StepState {
  const states = row.map((s) => s.state);
  return (["failed", "interrupted", "returned", "waiting", "parked", "running", "stopped"] as const).find((s) => states.includes(s))
    ?? (states.includes("queued") && new Set(states).size > 1 ? "running" : states.find((s) => s === "done" || s === "approved") ?? states[0]!);
}

function Mark({ state }: { state: StepState }) {
  return <i className={`mark ${TONES[state]} ${state}`} aria-hidden="true">{state === "done" || state === "approved" ? <Check /> : state === "failed" || state === "interrupted" ? <X /> : state === "returned" ? <Undo2 /> : state === "waiting" || state === "parked" ? <Pause /> : state === "stopped" ? <Minus /> : null}</i>;
}

function Stop({ row, data, run, items, moving, lost }: { row: Step[]; data: RunItem; run: Run; items: Item[]; moving: boolean; lost: boolean }) {
  const state = together(row), busy = state === "running";
  return (
    <li className={`${TONES[state]} ${busy && moving ? "moving" : ""}`} aria-current={busy && moving ? "step" : undefined}>
      <Mark state={state} />
      <div className="stops">
        {row.map((s) => {
          const why = whyOf(s, data);
          return (
            <div key={s.id} className={`stop ${TONES[s.state]}`}>
              <p>{row.length > 1 && <i className="dot" aria-hidden="true" />}<span>{titleOf(s.id, data)}</span>{s.round !== undefined && <small>{roundText(s).toLowerCase()}</small>}<em>{s.state === "running" && lost ? "Was working" : LABELS[s.state]}</em></p>
              {why && <p className="why">{why}</p>}
              {s.id === "review" && <Rounds rounds={run.rounds} items={items} />}
            </div>
          );
        })}
      </div>
    </li>
  );
}

function whyOf(s: Step, data: RunItem): string {
  if (s.id === "chat") return "";
  if (s.reason === "review-off") return "Codex review is off";
  if (s.reason === "followup") return "Continuing an open task";
  if (s.state === "returned" && s.findings) return `Sent back with ${plural(s.findings, "finding", "findings")}`;
  if (s.note && !["done", "queued"].includes(s.state)) return noteText(s.note);
  // The one step that lasts always says what is going on in it.
  if (s.id === "deliver" && s.state === "running") return data.direct || data.pipeline === "plain" ? "Working from your message" : wasHandedOver(data) ? "Working from the brief" : "Handing over the brief";
  return "";
}

const ROUND_LABELS: Record<Round["state"], string> = { running: "Reviewing", waiting: "Waiting", returned: "Sent back", approved: "Approved", stopped: "Stopped" };

/** What each round of the review returned. The verdicts themselves are already in the chat; each is matched by the time it was given. */
function Rounds({ rounds, items }: { rounds: Round[]; items: Item[] }) {
  const [open, setOpen] = useState(false);
  if (!rounds.length || (rounds.length === 1 && !rounds[0]!.to)) return null;
  const reviews = items.filter((i): i is Extract<Item, { kind: "review" }> => i.kind === "review");
  return (
    <>
      <button type="button" className="fold" aria-expanded={open} onClick={() => setOpen(!open)}><ChevronRight className={open ? "down" : ""} />{plural(rounds.length, "round", "rounds")}</button>
      {open && <ol className="rounds">{rounds.map((r, n) => {
        const until = Math.min(rounds[n + 1]?.from ?? Infinity, (r.to ?? 0) + 60_000);
        const verdict = r.to === undefined ? undefined : reviews.findLast((v) => v.at >= r.from - 1000 && v.at < until);
        const head = <><span>{r.report && "Report, "}{r.report ? roundText({ round: r.round }).toLowerCase() : roundText({ round: r.round })}</span>{!!r.findings && <small>{plural(r.findings, "finding", "findings")}</small>}<em className={r.state === "approved" ? "good" : r.state === "running" ? "going" : r.state === "stopped" ? "" : "warn"}>{ROUND_LABELS[r.state]}</em><time>{clock(r.to ?? r.from)}</time></>;
        return <li key={n}>{verdict?.data.findings ? <details><summary>{head}</summary><Markdown text={verdict.data.findings} /></details> : <p>{head}</p>}</li>;
      })}</ol>}
    </>
  );
}

/** How long the run has gone on, or took. */
export function useElapsed(data: RunItem | null, phase: Phase, lost: boolean): number | null {
  const [now, setNow] = useState(Date.now);
  const over = !data ? 0 : data.endedAt ?? (["done", "stopped", "interrupted", "needsReview", "idle"].includes(phase) ? data.events.at(-1)?.ms ?? data.deliveredAt ?? data.sentAt : undefined);
  const ticking = over === undefined && !lost;
  useEffect(() => {
    if (!ticking) return;
    setNow(Date.now());
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [ticking]);
  return data && (over ?? now) - data.sentAt;
}
function Elapsed({ data, phase, lost }: { data: RunItem; phase: Phase; lost: boolean }) {
  return <span>Started {clock(data.sentAt)}, <time>{duration(useElapsed(data, phase, lost)!)}</time></span>;
}

const PLACES: Record<string, string> = { pipeline: "Preparation", gate: "Checks", outcome: "Result", agent: "Claude", run: "Verdict", "gate.piece": "Part of the plan", "gate.scope": TITLES.scope, "gate.verify": TITLES.verify, "gate.reportReview": "Report review", "gate.skill": "Skill" };
const placeOf = (e: RunEvent, data: RunItem) => (e.stage === "gate.review" ? titleOf("review", data) : PLACES[e.stage] ?? TITLES[(e.node ?? e.stage) as Step["id"]] ?? e.stage);

function Log({ data }: { data: RunItem }) {
  return (
    <section className="log" aria-label="Event log">
      <p className="hint">What the engine wrote down for this message, in its own words.</p>
      <ol>{data.events.map((e, n) => (
        <li key={n}><time>{second(e.ms)}</time><div><p>{placeOf(e, data)}<code>{e.state}{e.round !== undefined && ` ${e.round}${e.max ? `/${e.max}` : ""}`}</code></p>{e.note && <p className="why" lang="uk">{e.note}</p>}</div></li>
      ))}</ol>
    </section>
  );
}
