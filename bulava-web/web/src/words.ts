import { MAX_FILES, wantsPerson } from "../../shared/types.ts";
import type { ChatView, MessageStatus, Phase, Pipeline, Snapshot, StartBlock, ToolItem } from "../../shared/types.ts";
import { ApiError } from "./api.ts";

export const plural = (n: number, one: string, many: string) => `${n} ${n === 1 ? one : many}`;
const clockFormat = new Intl.DateTimeFormat("en-GB", { hour: "2-digit", minute: "2-digit" });
const dayFormat = new Intl.DateTimeFormat("en-GB", { day: "numeric", month: "long" });
const secondFormat = new Intl.DateTimeFormat("en-GB", { hour: "2-digit", minute: "2-digit", second: "2-digit" });
export const clock = (at: number) => clockFormat.format(at);
export const second = (at: number) => secondFormat.format(at);
export const duration = (ms: number) => {
  const s = Math.max(0, Math.round(ms / 1000)), m = Math.floor(s / 60), h = Math.floor(m / 60);
  return h ? `${h} h ${m % 60} min` : m ? `${m} min ${s % 60} s` : `${s} s`;
};
export const day = (at: number) => {
  const start = new Date().setHours(0, 0, 0, 0);
  return at >= start ? "Today" : at >= start - 86_400_000 ? "Yesterday" : dayFormat.format(at);
};
export const when = (at: number) => (at >= new Date().setHours(0, 0, 0, 0) && at < new Date().setHours(24, 0, 0, 0) ? `at ${clock(at)}` : `${dayFormat.format(at)} at ${clock(at)}`);
export const size = (n: number) => (n < 1024 ? `${n} B` : n < 1 << 20 ? `${Math.round(n / 1024)} KB` : `${(n / (1 << 20)).toFixed(1)} MB`);

export const isActive = (p: Phase) => ["sending", "queued", "preparing", "working", "verifying", "reviewing", "reviving", "limit", "offline"].includes(p);
export const canStop = (p: Phase) => ["sending", "queued", "preparing", "working", "verifying", "reviewing", "question", "codexDecision", "limit", "waitingTurn", "offline"].includes(p);
export { wantsPerson };

/** Going on, over and well, waiting for something, broken off; or nothing to say. */
export const phaseTone = (p: Phase): "live" | "good" | "warn" | "bad" | "" =>
  p === "done" ? "good" : p === "interrupted" ? "bad" : p === "limit" || p === "offline" || p === "waitingTurn" || wantsPerson(p) ? "warn" : isActive(p) ? "live" : "";

export function phaseText(c: ChatView, s: Snapshot): string {
  switch (c.phase) {
    case "idle": return "New chat";
    case "sending": return "Starting the session";
    case "waitingTurn": {
      const other = s.chats.find((x) => x.id === c.waitingOn);
      return other ? `Waiting for “${other.title}” to finish` : "Waiting for the folder to be free";
    }
    case "queued": return "Message queued";
    case "preparing": return "Claude and Codex are reading the task";
    case "working": return "Claude is working";
    case "verifying": return "Running checks";
    case "reviewing": return "Codex is reviewing the work";
    case "question": return "Needs your answer";
    case "codexDecision": return "Codex is unavailable, your call";
    case "limit": return `${c.waitingOn === "codex" ? "Codex" : "Claude"} limit reached${c.until ? `, resumes ${when(c.until)}` : ""}`;
    case "offline": return "No connection to the service, waiting";
    case "reviving": return "Resuming interrupted work";
    case "interrupted": return "Interrupted";
    case "needsReview": return "Needs a look";
    case "stopped": return "Stopped";
    case "blocked": return "Not started, needs a decision";
    case "done": return "Done";
  }
}

const VERBS: Record<string, string> = {
  reads: "reads", edits: "edits", searches: "searches the code for", runs: "runs", described: "", agent: "starts a subagent", skill: "uses the skill",
  docs: "reads the docs", plans: "plans the next step", mcp: "works with", tool: "uses",
};
export const stepText = (t: ToolItem): [string, string] => [VERBS[t.verb] ?? t.verb, t.object ?? ""];

export const STATUS: Partial<Record<MessageStatus, string>> = {
  pending: "Sending", sending: "Sending", waiting: "Waiting its turn", queued: "Queued", failed: "Not delivered", uncertain: "Delivery not confirmed", blocked: "Not sent yet",
};

export const BLOCKS: Record<StartBlock["kind"], { text(b: StartBlock): string; note: string }> = {
  dirty: { text: (b) => `The project has uncommitted changes${b.total ? `: ${plural(b.total, "file", "files")}` : ""}.`, note: "If you leave them as they are, Claude will not treat them as its own work." },
  mcp: { text: () => "The project asks to connect its own MCP servers.", note: "They run code from the repository. Enable them only if you trust it." },
  heavy: { text: (b) => `The project has large files outside git${b.total ? `: ${plural(b.total, "file", "files")}` : ""}.`, note: "They will be left out of checkpoints. Nothing is deleted from disk." },
  git: { text: () => "This folder has no git repository.", note: "Without one, changes cannot be shown or undone." },
  transcript: { text: () => "Claude no longer has this conversation.", note: "The messages stay here, but a new session will start without their context." },
};
export const CHOICES: Record<string, string> = {
  keep: "Leave as is", commit: "Commit and start", enable: "Enable", skip: "Work without them", local: "Exclude locally", gitignore: "Add to .gitignore", create: "Create a git repository", fresh: "Start a new session",
};
export const CODEX_CHOICES: Record<string, string> = { wait: "Wait for Codex", claude: "Let Claude review" };

/** Named as in the Mac app. */
export const MODES: Record<Pipeline, string> = { plain: "Claude", "adaptive-peer": "Claude + Codex", "review-team": "Claude + a Codex team" };
export const modeNote = (p: Pipeline, review: boolean) =>
  `${p === "plain" ? "Claude starts on the task right away." : "Claude and Codex both read the task before work starts."} ${
    !review ? "Nobody reviews the result." : p === "review-team" ? "Three Codex reviewers check the result, each from its own angle. This uses more of your Codex limit." : "One Codex reviewer checks the result."}`;

export const EFFORTS: Record<string, string> = { minimal: "Minimal", low: "Low", medium: "Medium", high: "High", xhigh: "Very high", max: "Maximum", ultra: "Ultra" };

export function errorText(e: unknown): string {
  if (!(e instanceof ApiError)) return "Something broke on this page. Reload it.";
  const known: Record<string, string> = {
    network: "No connection to the server. Try again.", auth: "Your session has ended. Sign in again.", busy: "Wait for the work to finish, or stop it first.",
    url: "Enter a repository address: https://… or git@…", name: "Enter a name.", closed: "This question is already closed.", large: "The file is larger than 50 MB.", files: `A message can have up to ${MAX_FILES} files.`,
    stop: "Could not stop it. Try again.", starting: "The session is just starting. Try again in a few seconds.",
    password: "The current password is wrong.", short: "Use at least 10 characters.", conflict: "This message was already sent with different text.", wait: "Too many attempts. Wait a little.",
    passkey: "This passkey was not accepted. Enter the password again.", nokey: "No passkey has been added yet. Run “bulava-web passkey-link” on the server and open the link it prints.",
    invite: "This link has expired or was already used. Run “bulava-web passkey-link” on the server for a new one.", lastkey: "This is the only passkey, so it has to stay.",
    nospeechkey: "Dictation needs an OpenAI key. Run “bulava-web set-openai-key” on the server.", speechkey: "OpenAI did not accept the key. Run “bulava-web set-openai-key” on the server with another one.",
    speechquota: "The OpenAI account is out of credit or over its spending limit.", speechbusy: "OpenAI did not answer. Try again in a moment.", speech: "The recording could not be transcribed.", recording: "The recording could not be read.", long: "The recording is too long.",
    state: "The state has already changed.", archived: "This chat is archived. Restore it to continue.", origin: "The page was opened from a different address.",
  };
  return known[e.code] ?? (e.message || "The server could not do this.");
}
export const failText = (error: string | undefined): string =>
  error === "login" ? "Claude is signed out on the server. Sign in again: `runuser -l bulava -c claude`." : error === "handshake" ? "Claude did not start in time. Send it again." : error === "stopped" ? "Stopped before it was sent." : error ?? "";
