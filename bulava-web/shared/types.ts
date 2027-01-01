/** What the server sends and the page draws. One definition for both sides. */
import type { PublicKeyCredentialCreationOptionsJSON, PublicKeyCredentialRequestOptionsJSON } from "@simplewebauthn/server";

export type Phase =
  | "idle" | "sending" | "waitingTurn" | "queued" | "preparing" | "working" | "verifying" | "reviewing"
  | "question" | "codexDecision" | "limit" | "offline" | "reviving" | "interrupted" | "needsReview"
  | "stopped" | "done" | "blocked";

/** Nothing goes on until the person answers or looks. */
export const wantsPerson = (p: Phase) => ["question", "codexDecision", "blocked", "needsReview"].includes(p);

export const PIPELINES = ["plain", "adaptive-peer", "review-team"] as const;
export type Pipeline = (typeof PIPELINES)[number];

export interface RunSettings {
  claudeModel: string;
  claudeEffort: string;
  codexModel: string;
  codexEffort: string;
  /** Codex checks finished work and can send it back. */
  review: boolean;
  /** How the two work together: the id of one of the engine's built-in pipelines. */
  pipeline: Pipeline;
}
export type PartialRun = Partial<RunSettings>;

export interface ProjectView {
  id: string;
  name: string;
  path: string;
  state: "ready" | "cloning" | "failed";
  error?: string;
  run: PartialRun;
  createdAt: number;
}

export interface ChatView {
  id: string;
  projectId: string;
  title: string;
  phase: Phase;
  /** When a paused run expects to continue, ms. */
  until?: number;
  waitingOn?: string;
  run: PartialRun;
  /** Settings changed since the live session started; they apply when it next starts. */
  settingsPending: boolean;
  createdAt: number;
  updatedAt: number;
  archived: boolean;
  unread: boolean;
  branch?: string;
  degraded?: string;
}

/** What the browser is asked for after a right password. `options` go to the browser's own passkey dialog as they are. */
export type SignInStep = { ticket: string } & ({ kind: "sign-in"; options: PublicKeyCredentialRequestOptionsJSON } | { kind: "add"; options: PublicKeyCredentialCreationOptionsJSON });
export interface Access {
  passkeys: { id: string; name: string; synced: boolean; createdAt: number; usedAt?: number }[];
  sessions: { id: string; name: string; createdAt: number; seenAt: number; current: boolean }[];
}

export interface UsageWindow { used: number; resetsAt?: number }
export interface Usage { claude?: { five?: UsageWindow; seven?: UsageWindow }; codex?: { five?: UsageWindow; seven?: UsageWindow } }

/** `version` is what a name such as "Opus" stands for today; `level` is the effort the model runs at when nobody chooses. */
export interface ModelChoice { id: string; name: string; version?: string; group?: "newest" | "fixed"; levels: string[]; level: string }
/** The chosen model; one that has left the list still runs under its id, and nothing is known about its levels. */
export const entryOf = (list: ModelChoice[], id: string): ModelChoice => list.find((m) => m.id === id) ?? { id, name: id, levels: list[0]?.levels ?? [], level: list[0]?.level ?? "" };
/** The effort that is really used: one the model does not take becomes the nearest lower one it does. */
export function depthOf(model: ModelChoice, effort: string): string {
  const all = ["minimal", "low", "medium", "high", "xhigh", "max", "ultra"];
  if (!effort || model.levels.includes(effort)) return effort || model.level;
  return all.slice(0, Math.max(0, all.indexOf(effort))).reverse().find((l) => model.levels.includes(l)) ?? model.level;
}
export interface Snapshot {
  projects: ProjectView[];
  chats: ChatView[];
  defaults: RunSettings;
  usage: Usage;
  models: { claude: ModelChoice[]; codex: ModelChoice[] };
  engineVersion: string;
  engineRelease: string;
  /** Which build of the page this server gives out: an open tab learns that it is an older one. */
  page: string;
  update?: UpdateView;
}
/** A newer Bulava than the one on this server. `ask` is false once it was put off or skipped. */
export interface UpdateView { version: string; notes: string; ask: boolean }

export const MAX_FILES = 20;

export const DICTATION_LANGUAGES = ["auto", "uk", "ru", "en"] as const;
export type DictationLanguage = (typeof DICTATION_LANGUAGES)[number];
export const MAX_DICTATION_SECONDS = 300;
/** What the server makes of a recording. The text is empty when nobody spoke. */
export type DictationEvent = { text: string } | { error: string };
export interface Attachment { id: string; name: string; size: number; type: string }

export type MessageStatus =
  | "pending" | "waiting" | "sending" | "queued" | "delivered" | "failed" | "uncertain" | "blocked";

/** Something the engine wants decided before it starts work in this folder. */
export interface StartBlock {
  kind: "dirty" | "mcp" | "heavy" | "git" | "transcript";
  files?: string[];
  total?: number;
  digest?: string;
  keepPossible?: boolean;
  choices: string[];
}

/** The chat that acted for the person. The title is as it was then: the chat may be renamed or gone. */
export interface Source { chat: string; title: string }
export interface UserItem { text: string; attachments: Attachment[]; status: MessageStatus; error?: string; block?: StartBlock; holder?: string; from?: Source }
export interface TextItem { text: string; error?: boolean }
export interface ToolItem { verb: string; object?: string; status: "running" | "done" | "failed"; input?: string; output?: string }
export interface QuestionPart { question: string; header?: string; options: string[]; descriptions?: Record<string, string>; multi: boolean }
export interface QuestionItem {
  source: "hook" | "terminal" | "codex";
  headline?: string;
  recommendation?: string;
  parts: QuestionPart[];
  custom: boolean;
  state: "open" | "answered" | "closed";
  answer?: string;
}
/** `round` is 0 when the engine did not say which one it was. */
export interface ReviewItem { verdict: string; state: string; round: number; disposition: string; reviewer: string; findings: string; checks: { name: string; status: string }[] }
export interface EventItem { code: "stopped" | "resumed" | "fresh" | "outcome" | "revived"; text?: string; result?: string; from?: Source }

/** One line of the engine's journal: something that happened to a run. `note` is in the engine's own words. */
export interface RunEvent {
  ms: number; stage: string; state: string; node?: string; note?: string;
  /** `max` is null when the engine sets no limit. */
  round?: number; max?: number | null; findings?: number; result?: string; reason?: string; heartbeat?: boolean;
}
/** What happened to one message: facts only. `readRun` in run.ts turns them into the steps a person sees. */
export interface RunItem {
  pipeline: Pipeline;
  /** Whether Codex was asked to check the result. */
  review: boolean;
  /** The message went straight to Claude, with no preparation. */
  direct?: boolean;
  sentAt: number;
  deliveredAt?: number;
  /** When the work was last seen to come to rest. */
  endedAt?: number;
  events: RunEvent[];
}

/** `seq` keeps the order of items written in one moment; `rev` grows with every change. */
export type Item = { id: string; chatId: string; at: number; seq: number; rev: number; deleted?: boolean } & (
  | { kind: "user"; data: UserItem }
  | { kind: "text"; data: TextItem }
  | { kind: "tool"; data: ToolItem }
  | { kind: "question"; data: QuestionItem }
  | { kind: "review"; data: ReviewItem }
  | { kind: "event"; data: EventItem }
  | { kind: "run"; data: RunItem });

export interface ChangedFile { path: string; added: number; removed: number; status: string }
/** A repository of its own inside the project's folder, and how much changed in it since the session began. */
export interface RepoSummary { path: string; branch: string; files: number; added: number; removed: number; commits: number }
export interface Changes { base?: string; branch?: string; files: ChangedFile[]; diff: string; truncated: boolean; commits: { sha: string; subject: string; at: number }[]; repos?: RepoSummary[] }
/** The agents' own Docker. Sizes are as Docker writes them, such as "1.2GB". */
export type DockerKind = "containers" | "images" | "volumes" | "cache";
export interface DockerUse { kinds: Record<DockerKind, { count: number; size: string }>; running: number }
export interface FileEntry { name: string; path: string; dir: boolean; size: number }
