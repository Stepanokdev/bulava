/**
 * The engine's journal, read as the steps of a run. The rules are those of the Mac app (RunTimeline.swift): a step changes
 * only when an event about it arrives, and nothing is guessed from how long it has been.
 */
import type { Phase, RunEvent, RunItem } from "./types.ts";

export const PREPARATION = ["context", "peer-claude", "peer-codex", "align", "compose"] as const;
export type StepId = "chat" | (typeof PREPARATION)[number] | "deliver" | "scope" | "verify" | "review";
export type StepState =
  | "queued" | "running" | "done" | "approved" | "failed" | "returned" | "waiting" | "skipped" | "unavailable" | "cancelled" | "parked"
  /** The run ended without this step; the journal has nothing about it; the step was cut off. */
  | "notRun" | "noRecord" | "stopped" | "interrupted";
export interface Step { id: StepId; state: StepState; note?: string; reason?: string; round?: number; max?: number; findings?: number }
export interface Round { report: boolean; round: number; max?: number; from: number; to?: number; findings?: number; state: "running" | "waiting" | "returned" | "approved" | "stopped" }
export interface Run {
  /** Steps in one row went on side by side. */
  rows: Step[][];
  rounds: Round[];
  /** The review accepted the work and the last checks are running. */
  finalChecks: boolean;
  /** How the engine closed the run: "passed", "debt" (accepted unreviewed or with notes) or something that needs the person. */
  outcome?: { result: string; note?: string; at: number };
}

const STATES: Record<string, StepState> = {
  running: "running", delivered: "running", done: "done", verified: "approved", passed: "approved", failed: "failed", retrying: "returned",
  waiting: "waiting", skipped: "skipped", unavailable: "unavailable", cancelled: "cancelled", parked: "parked",
};
const isPreparation = (id: string): id is (typeof PREPARATION)[number] => (PREPARATION as readonly string[]).includes(id);
/** Written while the message is prepared and handed over, always under its own id. */
export const isOwnEvent = (stage: string) => stage === "pipeline" || stage === "deliver" || isPreparation(stage);

/** What Claude was given and has not finished: the steps of a message sent meanwhile are not the ones going on now. */
export const wasHandedOver = (r: RunItem) => r.deliveredAt !== undefined || r.events.some((e) => e.stage === "deliver" && e.state === "delivered");
export const isOver = (r: RunItem) => r.endedAt !== undefined || r.events.at(-1)?.stage === "run";

/** `phase` is what the chat is doing now. The journal has no line for a Stop or a lost session, so the phase has the last word on what still moves. */
export function readRun(data: RunItem, phase: Phase): Run {
  const steps = new Map<StepId, Step>();
  for (const id of ["chat", ...PREPARATION, "deliver", "scope", "verify", "review"] as const) steps.set(id, { id, state: "queued" });
  const at = (id: StepId) => steps.get(id)!;
  const set = (id: StepId, state: StepState, e?: RunEvent) => steps.set(id, { id, state, ...(e?.note ? { note: e.note } : {}), ...(e?.reason ? { reason: e.reason } : {}) });
  const reset = (...ids: StepId[]) => ids.forEach((id) => set(id, "queued"));
  const rounds: Round[] = [];
  let outcome: Run["outcome"], finalChecks = false, before = 0, parkedAt = 0;
  set("chat", "done");

  const review = (e: RunEvent) => {
    const report = e.stage === "gate.reportReview", last = rounds.at(-1);
    let now = last && last.report === report && !["returned", "approved"].includes(last.state) ? last : undefined;
    // Every round is opened by "running", so a verdict that comes when none is open repeats or corrects the last one.
    if (!now && last?.report === report && (e.state === "verified" || (e.state === "retrying" && rounds.length > before && (e.round ?? 0) <= last.round))) now = last;
    if (!now) {
      // In a run held to a written brief the engine's own number stands still between rounds, so it is only a lower bound.
      const past = rounds.slice(before).filter((r) => r.report === report).at(-1)?.round ?? 0;
      now = { report, round: Math.max(e.round ?? 1, past + 1), from: e.ms, state: "running" };
      rounds.push(now);
    }
    if (typeof e.max === "number" && e.max >= now.round && now.max === undefined) now.max = e.max;
    if (e.findings !== undefined) now.findings = e.findings;
    now.state = e.state === "retrying" ? "returned" : e.state === "verified" ? "approved" : e.state === "running" ? "running" : e.state === "failed" ? "stopped" : "waiting";
    if (now.state === "running" || now.state === "waiting") delete now.to; else now.to ??= e.ms;
    set("review", STATES[e.state] ?? "queued", e);
    Object.assign(at("review"), { round: now.round, ...(now.max ? { max: now.max } : {}), ...(now.findings !== undefined ? { findings: now.findings } : {}) });
  };

  for (const e of data.events) {
    const known = STATES[e.state];
    switch (e.stage) {
      case "pipeline":
        if (e.state === "cancelled") for (const s of steps.values()) if (s.state === "running" || s.state === "waiting") set(s.id, "cancelled", e);
        if (e.state === "failed") outcome = { result: "failed", note: e.note, at: e.ms };
        break;
      case "deliver":
        // The hand-over being done is not the work being done.
        if (known && e.state !== "done") set("deliver", known, e);
        if (e.state === "parked") parkedAt = e.ms;
        break;
      case "gate":
        if (e.state !== "running") break;
        outcome = undefined; finalChecks = false;
        if (["running", "queued", "waiting"].includes(at("deliver").state)) set("deliver", "done");
        reset("scope", "verify");
        break;
      case "gate.scope": if (known) set("scope", known, e); break;
      case "gate.verify":
        // The checks come before the review; the ones that start during it are the last, run on work it has accepted.
        if (e.state === "running" && at("review").state === "running") { at("review").state = "approved"; finalChecks = true; }
        if (known) set("verify", known, e);
        break;
      case "gate.review": case "gate.reportReview":
        review(e);
        finalChecks = false;
        if (e.state === "retrying") { set("deliver", "running", e); reset("scope", "verify"); }
        break;
      case "gate.piece":
        // One part of a larger plan is accepted, and the next one is checked and counted from the start.
        if (rounds.length > before) { const last = rounds.at(-1)!; last.state = "approved"; last.to ??= e.ms; }
        before = rounds.length; finalChecks = false;
        set("deliver", "running", e); reset("scope", "verify", "review");
        break;
      case "outcome": case "agent":
        if (e.state === "nudged") { outcome = undefined; set("deliver", "running", e); }
        else if (e.state === "waiting") set("deliver", "waiting", e);
        else if (e.state === "failed" || e.result === "failed") { set("deliver", "failed", e); if (e.state === "failed") outcome = { result: "failed", note: e.note, at: e.ms }; }
        else if (e.state === "declared") set("deliver", ["needs_input", "blocked"].includes(e.result ?? "") ? "waiting" : "done", e);
        break;
      case "run": {
        const accepted = e.state === "passed" || e.state === "debt";
        outcome = { result: e.state, note: e.note, at: e.ms };
        finalChecks = false;
        for (const s of steps.values()) if (s.state === "running") s.state = accepted ? (s.id === "review" ? "approved" : "done") : "waiting";
        const last = rounds.at(-1);
        if (last && (last.state === "running" || last.state === "waiting")) { last.state = e.state === "passed" && last.state === "running" ? "approved" : "stopped"; last.to = e.ms; }
        break;
      }
      default: if (isPreparation(e.stage) && known) set(e.stage, known, e);
    }
  }

  // Delivered by hand or from the queue of things not taken the first time: the journal has no line for either.
  const deliver = at("deliver"), handed = wasHandedOver(data);
  if (data.deliveredAt !== undefined && (deliver.state === "queued" || (deliver.state === "parked" && data.deliveredAt > parkedAt))) set("deliver", "running");
  // A limit that passed leaves no line either; a busy Claude does.
  if (phase === "working" && handed && ["waiting", "done"].includes(at("deliver").state)) { set("deliver", "running"); outcome = undefined; }

  // The engine marks what it is doing a moment before it writes it down, so its marker says that Claude has handed the work in.
  if (phase === "verifying" && ["running", "done"].includes(at("deliver").state)) {
    set("deliver", "done");
    if (at("scope").state === "queued") set("scope", "running");
  }
  if (phase === "reviewing" && at("deliver").state === "running" && at("review").state !== "returned") {
    set("deliver", "done"); set("review", "running");
    for (const id of ["scope", "verify"] as const) if (at(id).state === "queued") at(id).state = "noRecord";
  }

  if (!data.review && at("review").state === "queued") { at("review").state = "skipped"; at("review").reason = "review-off"; }
  for (const id of PREPARATION) if (handed && at(id).state === "queued") at(id).state = "noRecord";
  if (outcome) for (const s of steps.values()) if (s.state === "queued") s.state = "notRun";

  // Nothing moves unless the chat does.
  const rest: Partial<Record<Phase, StepState>> = {
    stopped: "stopped", interrupted: "interrupted", question: "waiting", codexDecision: "waiting", limit: "waiting", offline: "waiting", needsReview: "waiting", blocked: "waiting", done: "done", idle: "done",
  };
  const still = rest[phase];
  if (still) for (const s of steps.values()) if (s.state === "running") { s.state = still === "done" && s.id !== "deliver" ? "interrupted" : still; if (still !== "waiting") delete s.note; }
  const last = rounds.at(-1);
  if (finalChecks && last?.state === "running") last.state = "approved";
  if (still && last?.state === "running") last.state = still === "waiting" ? "waiting" : "stopped";

  const prepared = data.pipeline !== "plain" && !data.direct || data.events.some((e) => isPreparation(e.stage));
  const rows: StepId[][] = [["chat"], ...(prepared ? [["context"], ["peer-claude", "peer-codex"], ["align"], ["compose"]] as StepId[][] : []), ["deliver"], ["scope"], ["verify"], ["review"]];
  return { rows: rows.map((r) => r.map(at)), rounds, finalChecks, ...(outcome ? { outcome } : {}) };
}
