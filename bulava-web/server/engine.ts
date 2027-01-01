/** Everything the web app knows about the Bulava engine: its commands, its files, its worker's screen. */
import { spawn } from "node:child_process";
import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, sign as signBytes, type KeyObject } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { config } from "./config.ts";
import { isOwnEvent } from "../shared/run.ts";
import { parseTerminal, type TerminalQuestion } from "./terminal.ts";
import type { RunEvent, RunSettings, UsageWindow } from "../shared/types.ts";

export interface Result { code: number | null; out: string; timedOut: boolean }

/** Runs a program with an argument list; nothing a person typed ever passes through a shell. */
export function run(cmd: string, args: string[], opts: { env?: Record<string, string>; cwd?: string; timeout?: number; input?: string; limit?: number } = {}): Promise<Result> {
  return new Promise((done) => {
    // Its own process group: a restart of this service must not take a delivery down half way.
    const child = spawn(cmd, args, { cwd: opts.cwd, env: { ...process.env, ...opts.env }, detached: true, stdio: ["pipe", "pipe", "pipe"] });
    const parts: Buffer[] = [];
    let size = 0, timedOut = false, settled = false;
    const limit = opts.limit ?? 4 << 20;
    const take = (b: Buffer) => { if (size < limit) { parts.push(b); size += b.length; } };
    child.stdout.on("data", take);
    child.stderr.on("data", take);
    child.stdin.on("error", () => {});
    child.stdin.end(opts.input ?? "");
    const finish = (code: number | null) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      done({ code, out: Buffer.concat(parts).toString("utf8"), timedOut });
    };
    const timer = setTimeout(() => {
      timedOut = true;
      try { process.kill(-child.pid!, "SIGTERM"); } catch { /* already gone */ }
      setTimeout(() => finish(null), 2000);
    }, opts.timeout ?? 30_000);
    child.on("error", () => finish(127));
    child.on("exit", (code) => {
      // A watchdog started by the engine may hold the pipe open; the answer is the exit itself.
      setTimeout(() => { child.stdout.destroy(); child.stderr.destroy(); finish(code); }, 150);
    });
    child.on("close", (code) => finish(code));
  });
}

const read = (file: string): string => { try { return readFileSync(file, "utf8").trim(); } catch { return ""; } };
const json = (file: string): Record<string, any> | null => { try { return JSON.parse(readFileSync(file, "utf8")); } catch { return null; } };
const mtime = (file: string): number => { try { return statSync(file).mtimeMs; } catch { return 0; } };
const list = (dir: string): string[] => { try { return readdirSync(dir); } catch { return []; } };
const alive = (pid: unknown): boolean => {
  const n = Number(pid);
  if (!Number.isInteger(n) || n <= 1) return false;
  try { process.kill(n, 0); return true; } catch (e) { return (e as NodeJS.ErrnoException).code === "EPERM"; }
};
/** Engine times come as epoch seconds or as a date string. */
const time = (v: unknown): number | undefined => {
  if (typeof v === "number" && v > 0) return v < 1e12 ? v * 1000 : v;
  if (typeof v === "string" && v) return /^\d+$/.test(v) ? time(Number(v)) : Date.parse(v) || undefined;
  return undefined;
};
function writeJson(file: string, value: unknown): void {
  const tmp = `${file}.web.tmp`;
  writeFileSync(tmp, JSON.stringify(value), { mode: 0o600 });
  renameSync(tmp, file);
}

export function slugFor(path: string): string {
  const real = existsSync(path) ? realpathSync(path) : path;
  const base = basename(real).replace(/[^A-Za-z0-9]+/g, "-").replace(/^-|-$/g, "") || "proj";
  return `${base}-${createHash("sha1").update(real).digest("hex").slice(0, 12)}`;
}
export const instanceDir = (path: string) => join(config.stateDir, "instances", slugFor(path));
const messageKey = (id: string) => id.toLowerCase().replace(/[^a-z0-9-]/g, "");

export interface AskUser {
  id: string;
  headline?: string;
  recommendation?: string;
  questions: { question: string; header?: string; options: string[]; descriptions?: Record<string, string>; multi: boolean }[];
}

export interface Instance {
  dir: string; session: string; runId: string; sessionId: string; branch: string; baseSha: string;
  startedAt: number; lastActivity: number;
  watchdogAlive: boolean; done: string; doneAt: number; outcome: { result: string; summary: string; at: number } | null;
  reviewActive: boolean; reviewStage: string;
  review: Record<string, any> | null;
  workerStatus: string;
  /** Set by the caller that asked tmux: the terminal this session ran in no longer exists. */
  gone?: boolean;
  preparing: boolean; pendingFiles: number; pendingIds: string[]; undelivered: string[];
  paused: { until?: number; provider: string } | null;
  awaiting: boolean; stalled: boolean; offline: boolean; stopped: boolean;
  waitReason: string; owesWork: boolean; deliveredAt: number;
  ask: AskUser | null;
  codexDecision: { id: string; reason: string; choices: string[]; until?: number } | null;
  screenWaiting: boolean; screenAt: unknown;
  degraded: string;
}

/** Status Claude Code itself reports for the worker in this tmux session. */
function workerStatus(session: string): string {
  const dir = join(config.claudeDir, "sessions");
  for (const name of list(dir)) {
    if (!name.endsWith(".json")) continue;
    const row = json(join(dir, name));
    if (row && String(row.tmux ?? "").startsWith(`${session}:`) && alive(row.pid)) return String(row.status ?? "");
  }
  return "";
}

export function readInstance(projectPath: string): Instance | null {
  const dir = instanceDir(projectPath);
  if (!existsSync(join(dir, "project"))) return null;
  const at = (f: string) => join(dir, f);
  const has = (f: string) => existsSync(at(f));
  const slug = basename(dir);
  const session = read(at("session")) || `night-${slug}`;
  const undeliveredDir = join(config.stateDir, "undelivered", slug);
  const undeliveredRows = (f: string) => read(join(undeliveredDir, f)).split("\n").filter(Boolean)
    .map((l) => { try { return String(JSON.parse(l).id ?? "").toLowerCase(); } catch { return ""; } });
  const waitingRows = undeliveredRows("undelivered.jsonl");
  const pending = list(at("pending")).filter((n) => n.endsWith(".json"));
  const paused = json(at("paused-for-limit.json"));
  const ask = json(at("ask-user.json"));
  const decision = json(at("codex-decision.json"));
  const answered = json(at("codex-decision-answer.json"));
  const outcome = json(at("outcome.json"));
  const pipeline = json(at("pipeline-active.json"));
  const reviewLock = json(at("review-active"));
  const screen = json(at("screen-wait.json"));
  const status = workerStatus(session);
  const reviewPid = typeof reviewLock === "number" ? reviewLock : reviewLock?.pid;
  return {
    dir, session, runId: read(at("run-id")), sessionId: read(at("claude-session-id")),
    branch: read(at("branch")), baseSha: read(at("base-sha")),
    startedAt: mtime(at("started-at")), lastActivity: mtime(at("last-activity")),
    watchdogAlive: alive(read(at("watchdog.pid"))), done: read(at("done")), doneAt: mtime(at("done")),
    outcome: outcome ? { result: String(outcome.result ?? ""), summary: String(outcome.summary ?? ""), at: Math.round(mtime(at("outcome.json"))) } : null,
    reviewActive: has("review-active") && (reviewPid === undefined || alive(reviewPid)),
    reviewStage: read(at("review-stage")), review: json(at("reports/review.json")),
    workerStatus: status,
    preparing: !!pipeline && alive(pipeline.pid),
    pendingFiles: pending.length,
    pendingIds: pending.map((n) => String(json(join(dir, "pending", n))?.message_id ?? "").toLowerCase()).filter(Boolean),
    undelivered: waitingRows.filter(Boolean),
    paused: paused ? { until: time(paused.resume_after), provider: String(paused.provider ?? "claude") } : null,
    awaiting: has("awaiting-codex"), stalled: has("stalled.json"), offline: has("offline.json"), stopped: has("director-stopped"),
    deliveredAt: Math.max(0, ...list(at("delivered")).map((n) => mtime(join(dir, "delivered", n)))),
    waitReason: String(json(at("queue-wait.json"))?.reason ?? ""),
    owesWork: !!paused || has("review-pending") || has("resume-pending") || has("dispatch-held.json") || pending.length > 0 || waitingRows.length > 0,
    ask: ask?.questions?.length ? {
      id: String(ask.tool_use_id || ask.asked_at),
      headline: ask.headline || undefined, recommendation: ask.recommendation || undefined,
      questions: ask.questions.map((q: Record<string, any>) => ({
        question: String(q.question ?? ""), header: q.header || undefined, options: (q.options ?? []).map(String),
        descriptions: q.optionDescriptions ?? undefined, multi: !!q.multiSelect,
      })),
    } : null,
    codexDecision: decision?.id && (decision.choices?.length ?? 0) > 0 && answered?.request_id !== decision.id
      ? { id: String(decision.id), reason: String(decision.reason ?? ""), choices: decision.choices.map(String), until: time(decision.resets_at) } : null,
    screenWaiting: status === "waiting" || has("permission-wait.json") || !!screen, screenAt: screen?.at,
    degraded: read(at("degraded.md")).split("\n").find((l) => l.trim())?.replace(/^[#\-* ]+/, "") ?? "",
  };
}

export interface JournalLine extends RunEvent { messageId: string }
const journals = new Map<string, { key: string; lines: JournalLine[] }>();
/**
 * What happened to the runs of this folder, oldest first. The engine appends a line at a time and moves a long file to ".1".
 * `key` changes when there is something new to read.
 */
export function readJournal(i: Instance): { key: string; lines: JournalLine[] } {
  const files = ["run-events.jsonl.1", "run-events.jsonl"].map((f) => join(i.dir, f));
  const key = files.map((f) => { try { const s = statSync(f); return `${s.ino}:${s.size}:${s.mtimeMs}`; } catch { return "-"; } }).join("|");
  const old = journals.get(i.dir);
  if (old?.key === key) return old;
  const lines: JournalLine[] = [];
  for (const line of files.flatMap((f) => read(f).split("\n"))) {
    let row: Record<string, any>;
    // The last line may be half written; it is read whole the next time.
    try { row = JSON.parse(line); } catch { continue; }
    if (!row || typeof row.stage !== "string" || typeof row.state !== "string" || typeof row.ms !== "number") continue;
    const text = (v: unknown, limit: number) => (typeof v === "string" && v ? v.slice(0, limit) : undefined);
    const number = (v: unknown) => (typeof v === "number" ? v : undefined);
    const event = {
      messageId: String(row.message_id ?? "").toLowerCase(), ms: row.ms, stage: row.stage, state: row.state, node: text(row.node, 80), note: text(row.note, 2000),
      round: number(row.round), max: row.max === null ? null : number(row.max), findings: number(row.findings), result: text(row.result, 40), reason: text(row.reason, 40), heartbeat: row.heartbeat === true || undefined,
    };
    lines.push(Object.fromEntries(Object.entries(event).filter(([, v]) => v !== undefined)) as unknown as JournalLine);
  }
  const now = { key, lines };
  journals.set(i.dir, now);
  return now;
}

/**
 * Which message each line is about. Lines of the preparation name their own. The checks after the work name the last *prepared*
 * message, or none, whatever Claude was really working on: they belong to the last message handed over before them.
 */
export function assignJournal(lines: JournalLine[], runs: { id: string; deliveredAt?: number }[]): Map<string, RunEvent[]> {
  const out = new Map<string, RunEvent[]>(runs.map((r) => [r.id, []]));
  const handed = new Map(runs.flatMap((r) => (r.deliveredAt === undefined ? [] : [[r.id, r.deliveredAt] as const])));
  for (const l of lines) if (l.stage === "deliver" && l.state === "delivered" && out.has(l.messageId)) handed.set(l.messageId, Math.min(l.ms, handed.get(l.messageId) ?? Infinity));
  const order = [...handed].sort((a, b) => a[1] - b[1]);
  for (const { messageId, ...event } of lines) {
    const owner = isOwnEvent(event.stage) ? messageId : order.findLast(([, at]) => at <= event.ms)?.[0] ?? messageId;
    const mine = out.get(owner);
    if (!mine) continue;
    // A long check says every minute that it is still running; the last time is enough.
    if (event.heartbeat && mine.at(-1)?.heartbeat) mine.pop();
    mine.push(event);
  }
  return out;
}

/** What the engine's own verifier ran for the latest review, leaving out checks that do not exist here. */
export function readChecks(i: Instance): { name: string; status: string }[] {
  const root = join(i.dir, "evidence");
  const file = list(root).map((n) => join(root, n, "evidence.json")).filter((f) => existsSync(f)).sort((a, b) => mtime(b) - mtime(a))[0];
  return ((file && json(file)?.criteria) || []).filter((c: Record<string, any>) => c.status !== "inconclusive").slice(0, 40)
    .map((c: Record<string, any>) => ({ name: String(c.criterion ?? c.command ?? "").slice(0, 300), status: String(c.status ?? "") }));
}

/** Something is running, or accepted and about to. Nobody may take the folder away now. */
export const isRunning = (i: Instance) =>
  i.workerStatus === "busy" || i.reviewActive || i.preparing || i.pendingFiles > 0 || i.undelivered.length > 0;
const isWaiting = (i: Instance) => !!i.ask || !!i.codexDecision || i.awaiting || !!i.paused || i.stalled || i.offline || i.screenWaiting;
/** The run is over, or nothing will ever come back to it: another chat may take the folder. */
export function isTakeable(i: Instance): boolean {
  if (isRunning(i) || isWaiting(i)) return false;
  if (i.done || i.stopped) return true;
  if (Date.now() - i.startedAt < 60_000) return false;
  return !i.watchdogAlive || !i.workerStatus || i.workerStatus === "idle" && Date.now() - Math.max(i.lastActivity, i.startedAt) > 90_000;
}
export const needsRevival = (i: Instance) =>
  !i.watchdogAlive && i.owesWork && !i.done && !i.stopped && Date.now() - i.startedAt > 60_000;

/** True once the engine has put the message in front of the worker. */
export const wasDelivered = (i: Instance, id: string) => existsSync(join(i.dir, "delivered", messageKey(id)));
/** The engine took the message back before the worker had it, by a Stop or on request. */
export const wasWithdrawn = (i: Instance, id: string) => read(join(i.dir, "withdrawn", messageKey(id))) === "withdrawn";
/** For a message sent again under its own id: the engine would drop it as one taken back. */
export function forgetWithdrawal(i: Instance, id: string): void { for (const f of ["withdrawn", "cancelled"]) rmSync(join(i.dir, f, messageKey(id)), { force: true }); }
export function isStuck(projectPath: string, id: string): boolean {
  return read(join(config.stateDir, "undelivered", slugFor(projectPath), "undelivered-stuck.jsonl")).toLowerCase().includes(`"${id.toLowerCase()}"`);
}

const shell = (script: string, args: string[], timeout: number, env: Record<string, string> = {}, limit?: number) =>
  run("bash", [join(config.engineBin, script), ...args], { env, timeout, limit });

export interface ChatFiles { context: string; directories: string }

export function engineEnv(settings: RunSettings, files: ChatFiles): Record<string, string> {
  return {
    SUPERVISOR_CHAT_CONTEXT_FILE: files.context,
    SUPERVISOR_EXTRA_DIRS_FILE: files.directories,
    SUPERVISOR_HANDSHAKE_WAIT: "12",
    SUPERVISOR_SCREEN_ANSWER_WAIT: "420",
    SUPERVISOR_ENABLE_RESUME: "1",
    SUPERVISOR_RUN_ENV_FROM_APP: "1",
    SUPERVISOR_APP_ANSWERS: "dirty mcp git heavy",
    SUPERVISOR_CLAUDE_MODEL: settings.claudeModel,
    SUPERVISOR_CLAUDE_EFFORT: settings.claudeEffort,
    SUPERVISOR_CODEX_MODEL: settings.codexModel,
    SUPERVISOR_CODEX_EFFORT: settings.codexEffort,
    SUPERVISOR_COLLABORATION_MODE: settings.pipeline === "plain" ? "legacy" : "adaptive_peer",
    SUPERVISOR_REPORT_LANGUAGE: "English",
  };
}

const START = 580_000;
export const engine = {
  trust: (dir: string) => shell("night-shift.sh", ["trust", dir], 30_000),
  start: (dir: string, env: Record<string, string>) => shell("night-shift.sh", ["start", dir, "--no-attach"], START, env),
  resume: (dir: string, sid: string, branch: string, env: Record<string, string>) =>
    shell("night-shift.sh", ["resume", dir, sid, branch || "-", "--no-attach"], START, env),
  revive: (dir: string, env: Record<string, string>) => shell("night-shift.sh", ["revive", dir], START, env),
  dirtyState: async (dir: string) => parseLast((await shell("night-shift.sh", ["dirty-state", dir], 30_000)).out),
  mcpState: async (dir: string) => parseLast((await shell("night-shift.sh", ["mcp-state", dir], 30_000)).out),
  heavyState: async (dir: string) => parseLast((await shell("night-shift.sh", ["heavy-state", dir], 30_000)).out),
  mcpDecide: (dir: string, how: "enable" | "skip") => shell("night-shift.sh", ["mcp-decide", dir, how], 30_000),
  heavyExclude: (dir: string, how: "local" | "gitignore") => shell("night-shift.sh", ["heavy-exclude", dir, how], 60_000),
  allowGit: (dir: string) => shell("night-shift.sh", ["allow-git", dir], 60_000),
  send: (dir: string, i: Instance, messageId: string, pipeline: string, text: string, env: Record<string, string>) =>
    shell("worker-send.sh", ["--mode", "conversation", "--message-id", messageId, "--pipeline", pipeline,
      dir, i.sessionId || "-", i.branch || "-", i.runId || "-", text], 660_000, env),
  interrupt: (dir: string, runId: string) => shell("worker-interrupt.sh", [dir, runId], 25_000),
  withdraw: async (dir: string, id: string) => (await shell("worker-withdraw.sh", [dir, id], 25_000)).out.includes("withdrawn"),

  /** Ends the live session in a folder and confirms that it is gone. */
  async stop(dir: string, i: Instance): Promise<boolean> {
    await shell("night-shift.sh", ["stop", dir, "--yes"], 60_000);
    await tmux(["kill-session", "-t", `=${i.session}`]);
    for (let n = 0; n < 20; n++) {
      if ((await tmux(["has-session", "-t", `=${i.session}`])).code !== 0 && !existsSync(join(i.dir, "project"))) return true;
      await new Promise((r) => setTimeout(r, 250));
    }
    return false;
  },
};

function parseLast(out: string): Record<string, any> | null {
  const from = out.indexOf("{");
  try { return JSON.parse(out.slice(from, out.lastIndexOf("}") + 1)); } catch { return null; }
}

const tmux = (args: string[]) => run("tmux", ["-L", config.tmuxSocket, ...args], { timeout: 8000 });
export const sessionAlive = async (session: string) => (await tmux(["has-session", "-t", `=${session}`])).code === 0;

export async function readScreen(session: string): Promise<TerminalQuestion | null> {
  const pane = await tmux(["capture-pane", "-p", "-t", session, "-S", "-160"]);
  return pane.code === 0 ? parseTerminal(pane.out) : null;
}
export const screenId = (q: TerminalQuestion) => createHash("sha1").update(q.text + "\0" + q.options.join("\0")).digest("hex").slice(0, 16);

export async function pressKeys(i: Instance, keys: string[][], id: string): Promise<void> {
  if (i.screenAt !== undefined) writeJson(join(i.dir, "screen-answer.json"), { at: i.screenAt, answer: "web" });
  for (const key of keys) {
    if (key[0] === "Enter?") {
      // A yes/no that already moved on must not hand this Enter to whatever comes next.
      await new Promise((r) => setTimeout(r, 400));
      const now = await readScreen(i.session);
      if (now && screenId(now) === id) await tmux(["send-keys", "-t", i.session, "Enter"]);
      continue;
    }
    await tmux(["send-keys", "-t", i.session, ...key]);
    await new Promise((r) => setTimeout(r, 90));
  }
}

/**
 * Hands an answer to the waiting question. False means it came too late and was taken back: the
 * caller sends it as a message instead, so it is never lost and never delivered twice.
 */
export async function answerAsk(i: Instance, answer: string): Promise<boolean> {
  const id = crypto.randomUUID();
  const file = join(i.dir, "answer.json");
  const taken = () => json(join(i.dir, "answer-taken.json"))?.id === id;
  writeJson(file, { answer, answered_at: Math.floor(Date.now() / 1000), id });
  for (let n = 0; n < 30; n++) {
    if (taken()) return true;
    await new Promise((r) => setTimeout(r, 200));
  }
  const back = `${file}.back.${id}`;
  try { renameSync(file, back); rmSync(back); return false; }
  catch {
    // The hook renamed it first; its receipt follows in a moment.
    await new Promise((r) => setTimeout(r, 1500));
    return taken() || !existsSync(file);
  }
}

/** Proves to the engine that a decision came from this app. */
export class Signer {
  private readonly key: KeyObject;
  constructor(privateDir: string) {
    const file = join(privateDir, "decision-key.pem");
    if (existsSync(file)) this.key = createPrivateKey(readFileSync(file));
    else {
      this.key = generateKeyPairSync("ec", { namedCurve: "P-256" }).privateKey;
      writeFileSync(file, this.key.export({ type: "pkcs8", format: "pem" }), { mode: 0o600 });
    }
  }
  publish(): void {
    mkdirSync(config.stateDir, { recursive: true });
    const file = join(config.stateDir, "decision-key.pem");
    const pem = createPublicKey(this.key).export({ type: "spki", format: "pem" }).toString();
    if (read(file) !== pem.trim()) writeFileSync(file, pem);
  }
  private sign(payload: string) { return signBytes("sha256", Buffer.from(payload), this.key).toString("base64"); }

  /** Whether finished work of this run is checked by Codex. Read by the engine at every stop. */
  review(i: Instance, on: boolean): void {
    const file = join(i.dir, "review-off");
    if (on) rmSync(file, { force: true });
    else writeJson(file, { signature: this.sign(`review-off|${basename(i.dir)}`), at: Math.floor(Date.now() / 1000) });
  }
  codexDecision(i: Instance, id: string, choice: string): void {
    const dispatch = String(json(join(i.dir, "dispatch.json"))?.id ?? "");
    writeJson(join(i.dir, "codex-decision-answer.json"), {
      request_id: id, choice, answered_at: Math.floor(Date.now() / 1000), signature: this.sign(`${id}|${choice}|${i.runId}|${dispatch}`),
    });
  }
}

export function readUsage() {
  const one = (file: string) => {
    const row = json(join(config.stateDir, file));
    const win = (w: Record<string, any> | undefined): UsageWindow | undefined => {
      if (!w || typeof w.used_percentage !== "number" || w.window_minutes === 0) return undefined;
      const resetsAt = time(w.resets_at);
      return { used: resetsAt && resetsAt < Date.now() ? 0 : Math.round(w.used_percentage), ...(resetsAt ? { resetsAt } : {}) };
    };
    return row ? { five: win(row.five_hour), seven: win(row.seven_day) } : undefined;
  };
  return { claude: one("usage.json"), codex: one("codex-usage.json") };
}
