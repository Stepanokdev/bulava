import { EventEmitter } from "node:events";
import { chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, join } from "node:path";
import { createHash, randomUUID } from "node:crypto";
import { config } from "./config.ts";
import { parseRun as storedRun, type ChatRow, type ProjectRow, type Store } from "./db.ts";
import * as E from "./engine.ts";
import { adoptFolder, baseFor, changes, clone, createRepository, each, nestedRepos, standsAt, summary, validRemote, workBase } from "./git.ts";
import { keysFor, type TerminalQuestion } from "./terminal.ts";
import { CLAUDE_UNKNOWN, claudeModels, codexModels, resolveRun } from "./models.ts";
import { Updates } from "./updates.ts";
import { readLines, reduce, squash, transcriptPath } from "./transcript.ts";
import type { Attachment, Changes, ChatView, EventItem, Item, ModelChoice, PartialRun, Phase, QuestionItem, RunItem, RunSettings, Snapshot, Source, StartBlock, ToolItem, UserItem } from "../shared/types.ts";
import { isOwnEvent } from "../shared/run.ts";
import { PIPELINES, entryOf } from "../shared/types.ts";

export class Refusal extends Error {
  constructor(readonly status: 400 | 404 | 409, readonly code: string, message = code) { super(message); }
}

const DEFAULTS: RunSettings = { claudeModel: "", claudeEffort: "", codexModel: "", codexEffort: "", review: true, pipeline: "review-team" };
/** Beyond this one argument no longer fits a Linux command line, so the text travels as a file. */
const ARGUMENT_LIMIT = 100_000;
/** Repositories one project can be started from. */
const MAX_REPOS = 50;
/** SUPERVISOR_STALL_PARK_SECS of the engine. */
const PARKED_MS = 900_000;
/** The page names its scripts by their content, so it changes with any of them. */
const PAGE = (() => { try { return createHash("sha1").update(readFileSync(join(config.webRoot, "index.html"))).digest("hex").slice(0, 12); } catch { return ""; } })();

type UserEntry = Extract<Item, { kind: "user" }>;
/** What a Stop did, by message: not sent at all, stopped as soon as its hand-over ends, still held by the engine and may run next. */
export interface Stopped { interrupted: boolean; cancelled: string[]; stopping: string[]; queued: string[] }
interface Live { phase: Phase; until?: number; waitingOn?: string; degraded?: string }

export class Manager extends EventEmitter {
  private readonly live = new Map<string, Live>();
  private readonly pumping = new Set<string>();
  /** Which chat a session being started right now belongs to: it has no run id to go by yet. */
  private readonly starting = new Map<string, string>();
  private readonly screens = new Map<string, { id: string; question: TerminalQuestion }>();
  private readonly prompts = new Map<string, { at: number; text: string }[]>();
  private readonly revivals = new Map<string, { count: number; busy: boolean }>();
  private readonly signer: E.Signer;
  private readonly models: { claude: ModelChoice[]; codex: ModelChoice[] };
  private cliVersion = "";
  private lastSnapshot = "";
  private ticking = false;

  readonly updates: Updates;

  constructor(private readonly store: Store) {
    super();
    this.updates = new Updates(store, () => this.changed());
    this.setMaxListeners(0);
    // Known from the first moment: a session is compared with these, and a gap would restart it for nothing.
    this.models = { claude: claudeModels(config.claudeDir) ?? CLAUDE_UNKNOWN, codex: store.setting("codex-models", { list: codexModels([]) }).list };
    this.signer = new E.Signer(config.privateDir);
  }

  // MARK: life

  start(): void {
    mkdirSync(config.projectsDir, { recursive: true });
    this.signer.publish();
    // A delivery outlives this service, but nobody is left to hear its answer: settled from the engine's own records.
    for (const chat of this.store.chats()) for (const m of this.store.userItems(chat.id))
      if (m.data.status === "sending") this.mark(m, { status: "uncertain" });
    for (const p of this.store.projects()) if (p.state === "cloning")
      this.store.run("UPDATE projects SET state='failed', error='interrupted' WHERE id=?", p.id);
    void this.loadModels();
    setInterval(() => void this.loadModels(), 6 * 3600_000).unref();
    setInterval(() => this.readClaudeModels(), 60_000).unref();
    setInterval(() => void this.tick(), config.pollMs).unref();
    void this.tick();
    this.updates.start();
  }

  private async loadModels(): Promise<void> {
    const [r, cli] = await Promise.all([E.run("codex", ["debug", "models"], { timeout: 25_000, limit: 32 << 20 }), E.run("claude", ["--version"], { timeout: 25_000 })]);
    this.cliVersion = /^\d+(\.\d+)+/.exec(cli.out.trim())?.[0] ?? "";
    this.readClaudeModels();
    try {
      const rows = JSON.parse(r.out.slice(r.out.indexOf("{"))).models as Record<string, any>[];
      const list = codexModels(rows);
      if (list.length > 1) { this.models.codex = list; this.store.setSetting("codex-models", { list }); this.changed(); }
    } catch { /* the list stays as it was; "automatic" always works */ }
  }

  private readClaudeModels(): void {
    const list = claudeModels(config.claudeDir, this.cliVersion);
    if (list) { this.models.claude = list; this.changed(); }
  }

  private changed(chatId?: string): void {
    if (chatId) this.emit("items", chatId);
    queueMicrotask(() => {
      const next = JSON.stringify(this.snapshot());
      if (next !== this.lastSnapshot) { this.lastSnapshot = next; this.emit("snapshot", next); }
    });
  }

  // MARK: views

  defaults(): RunSettings { return { ...DEFAULTS, ...cleanRun(this.store.setting<PartialRun>("run", {})) }; }
  private runFor(chat: ChatRow, project: ProjectRow): RunSettings { return { ...this.defaults(), ...parseRun(project.run), ...parseRun(chat.run) }; }

  snapshot(): Snapshot {
    const projects = this.store.projects();
    const ids = new Map(projects.map((p) => [p.id, p]));
    return {
      projects: projects.map((p) => ({ id: p.id, name: p.name, path: p.path, state: p.state, ...(p.error ? { error: p.error } : {}), run: parseRun(p.run), createdAt: p.created_at })),
      chats: this.store.chats().filter((c) => ids.has(c.project_id)).map((c): ChatView => {
        const live = this.live.get(c.id);
        return {
          id: c.id, projectId: c.project_id, title: c.title, phase: live?.phase ?? (c.last_phase as Phase),
          ...(live?.until ? { until: live.until } : {}), ...(live?.waitingOn ? { waitingOn: live.waitingOn } : {}), ...(live?.degraded ? { degraded: live.degraded } : {}),
          run: parseRun(c.run), settingsPending: !!c.run_id && !!c.started_run && c.started_run !== this.startKey(this.runFor(c, ids.get(c.project_id)!)),
          createdAt: c.created_at, updatedAt: c.updated_at, archived: !!c.archived_at, unread: c.updated_at > c.seen_at, ...(c.branch ? { branch: c.branch } : {}),
        };
      }),
      defaults: this.defaults(), usage: E.readUsage(), models: this.models, engineVersion: config.engineVersion, engineRelease: config.engineRelease, page: PAGE, update: this.updates.view(),
    };
  }

  /** The part of the settings a session is launched with. The rest applies to the next message anyway. */
  /** Also changes when the chosen name begins to mean a newer model, so the session moves to what the page shows. */
  private startKey(chosen: RunSettings): string {
    const run = resolveRun(chosen, this.models);
    return JSON.stringify([run.claudeModel, entryOf(this.models.claude, run.claudeModel).version, run.claudeEffort, run.codexModel, run.codexEffort, run.pipeline !== "plain"]);
  }

  needProject(id: string): ProjectRow { const p = this.store.project(id); if (!p) throw new Refusal(404, "project"); return p; }
  needChat(id: string): ChatRow { const c = this.store.chat(id); if (!c) throw new Refusal(404, "chat"); return c; }

  // MARK: projects

  private freePath(name: string): string {
    const translit: Record<string, string> = { а: "a", б: "b", в: "v", г: "g", ґ: "g", д: "d", е: "e", є: "ye", ё: "yo", ж: "zh", з: "z", и: "i", і: "i", ї: "yi", й: "y", к: "k", л: "l", м: "m", н: "n", о: "o", п: "p", р: "r", с: "s", т: "t", у: "u", ф: "f", х: "h", ц: "ts", ч: "ch", ш: "sh", щ: "sch", ъ: "", ы: "y", ь: "", э: "e", ю: "yu", я: "ya" };
    const slug = [...name.toLowerCase()].map((c) => translit[c] ?? c).join("").replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 60) || "project";
    for (let n = 1; ; n++) {
      const path = join(config.projectsDir, n === 1 ? slug : `${slug}-${n}`);
      if (!existsSync(path) && !this.store.one("SELECT 1 x FROM projects WHERE path=?", path)) return path;
    }
  }

  private insertProject(name: string, path: string, state: ProjectRow["state"]): string {
    const id = randomUUID();
    this.store.run("INSERT INTO projects(id,name,path,state,created_at) VALUES(?,?,?,?,?)", id, name, path, state, Date.now());
    this.changed();
    return id;
  }

  async createProject(body: { name?: string; url?: string; folder?: string }): Promise<string> {
    if (body.folder) {
      const found = this.folders().find((f) => f === body.folder);
      if (!found) throw new Refusal(404, "folder");
      const path = realpathSync(join(config.projectsDir, found));
      const old = this.store.one<ProjectRow>("SELECT * FROM projects WHERE path=?", path);
      if (old) { this.store.run("UPDATE projects SET archived=0 WHERE id=?", old.id); this.changed(); return old.id; }
      await adoptFolder(path);
      return this.insertProject(found, path, "ready");
    }
    const urls = [...new Set((body.url ?? "").split(/\s+/).filter(Boolean))], url = urls.length === 1 ? urls[0] : undefined;
    const name = (body.name?.trim() || (url ? basename(url.replace(/\/+$/, "")).replace(/\.git$/, "") : "")).slice(0, 120);
    if (!name) throw new Refusal(400, "name");
    if (urls.length > MAX_REPOS || !urls.every(validRemote)) throw new Refusal(400, "url");
    if (urls.length > 1) return this.cloneGroup(name, urls);
    if (!url) {
      const path = this.freePath(name);
      await createRepository(path, name);
      return this.insertProject(name, realpathSync(path), "ready");
    }
    const path = this.freePath(name);
    const id = this.insertProject(name, path, "cloning");
    void clone(url, path).then(async (error) => {
      let failed = error;
      if (!failed) try { await adoptFolder(path); } catch (e) { failed = (e as Error).message; }
      this.store.run("UPDATE projects SET state=?, error=? WHERE id=?", failed ? "failed" : "ready", failed, id);
      this.changed();
    });
    return id;
  }

  /** Several repositories side by side, each with its own history, in a folder that has a history of its own. */
  private async cloneGroup(name: string, urls: string[]): Promise<string> {
    const path = this.freePath(name);
    await createRepository(path, name);
    const id = this.insertProject(name, realpathSync(path), "cloning");
    const taken = new Set<string>();
    const jobs = urls.map((url) => {
      const own = (basename(url.replace(/[/:]+$/, "").replace(/\.git$/, "").replace(/:/g, "/")).replace(/[^\w.-]+/g, "-").replace(/^[.-]+/, "")) || "repository";
      let folder = own;
      for (let n = 2; taken.has(folder.toLowerCase()); n++) folder = `${own}-${n}`;
      taken.add(folder.toLowerCase());
      return { url, folder };
    });
    void each(jobs, async ({ url, folder }) => {
      const error = await clone(url, join(path, folder));
      if (error) rmSync(join(path, folder), { recursive: true, force: true });
      return error && `${folder}: ${error}`;
    }).then((all) => {
      const failed = all.filter(Boolean);
      const none = failed.length === jobs.length;
      if (none) rmSync(path, { recursive: true, force: true });
      this.store.run("UPDATE projects SET state=?, error=? WHERE id=?", none ? "failed" : "ready", failed.join("\n") || null, id);
    }).catch((e) => { this.store.run("UPDATE projects SET state='failed', error=? WHERE id=?", (e as Error).message, id); }).finally(() => this.changed());
    return id;
  }

  /** Folders under the projects root that are not in the list: made elsewhere, or taken off it. */
  folders(): string[] {
    const known = new Set(this.store.projects().map((p) => p.path));
    return readdirSync(config.projectsDir, { withFileTypes: true })
      .filter((d) => d.isDirectory() && !d.name.startsWith(".") && !known.has(join(config.projectsDir, d.name))).map((d) => d.name).sort();
  }

  patchProject(id: string, body: { name?: string; run?: PartialRun }): void {
    const p = this.needProject(id);
    if (body.name?.trim()) this.store.run("UPDATE projects SET name=? WHERE id=?", body.name.trim().slice(0, 120), id);
    if (body.run) this.store.run("UPDATE projects SET run=? WHERE id=?", JSON.stringify({ ...parseRun(p.run), ...cleanRun(body.run) }), id);
    this.changed();
  }

  /** Takes the project off the list. Its folder and its chats stay where they are. */
  removeProject(id: string): void {
    const p = this.needProject(id);
    const i = E.readInstance(p.path);
    if (i && E.isRunning(i)) throw new Refusal(409, "busy");
    if (p.state === "cloning") throw new Refusal(409, "busy");
    if (p.state === "failed" && !existsSync(p.path) && !this.store.chats(id).length) this.store.run("DELETE FROM projects WHERE id=?", id);
    else this.store.run("UPDATE projects SET archived=1 WHERE id=?", id);
    this.changed();
  }

  setDefaults(run: PartialRun): void { this.store.setSetting("run", { ...this.defaults(), ...cleanRun(run) }); this.changed(); }

  // MARK: chats

  /** `seen`: whether the person opened it, rather than another chat for them. */
  createChat(projectId: string, id: string, seen = true): void {
    const p = this.needProject(projectId);
    if (p.state !== "ready") throw new Refusal(409, "not-ready");
    const now = Date.now();
    this.store.run("INSERT OR IGNORE INTO chats(id,project_id,title,created_at,updated_at,seen_at) VALUES(?,?,'',?,?,?)", id, projectId, now, now, seen ? now : 0);
    if (this.needChat(id).project_id !== projectId) throw new Refusal(409, "conflict");
    if (p.error) this.store.run("UPDATE projects SET error=NULL WHERE id=?", projectId); // read on the page this chat was started from
    this.changed();
  }

  patchChat(id: string, body: { title?: string; run?: PartialRun; archived?: boolean; seen?: boolean }): void {
    const c = this.needChat(id);
    if (body.title?.trim()) this.store.patchChat(id, { title: body.title.trim().slice(0, 160), title_custom: 1 });
    if (body.run) this.store.patchChat(id, { run: JSON.stringify({ ...parseRun(c.run), ...cleanRun(body.run) }) });
    if (body.archived !== undefined) {
      if (body.archived && ACTIVE.has(this.live.get(id)?.phase ?? "idle")) throw new Refusal(409, "busy");
      this.store.patchChat(id, { archived_at: body.archived ? Date.now() : null });
    }
    if (body.seen) this.store.patchChat(id, { seen_at: Date.now() });
    this.changed();
  }

  // MARK: changes

  anyActive(): boolean { return this.starting.size > 0 || [...this.live.values()].some((l) => ACTIVE.has(l.phase)); }

  async changes(chatId: string): Promise<Changes> {
    const chat = this.needChat(chatId), { path } = this.needProject(chat.project_id);
    const names = nestedRepos(path), bases = await this.noteRepos(chat, path, names);
    const [own, repos] = await Promise.all([changes(path, chat.base_sha, { except: names }), chat.session_id ? each(names, (n) => summary(path, n, bases[n])) : []]);
    return { ...own, repos };
  }

  async repoChanges(chatId: string, repo: string): Promise<Changes> {
    const chat = this.needChat(chatId), { path } = this.needProject(chat.project_id);
    if (!chat.session_id || !nestedRepos(path).includes(repo)) throw new Refusal(404, "file");
    const at = join(path, repo), bases = await this.noteRepos(chat, path, [repo]);
    return changes(at, await baseFor(at, bases[repo]));
  }

  /**
   * Writes down where a repository began the first time it is seen: one cloned in the middle of the work was not there
   * when the session opened, and once its branch is pushed nothing in it tells the agent's commits from the others.
   * One without a commit yet may be a clone still downloading: where it begins is known only once it has one.
   */
  private async noteRepos(chat: ChatRow, path: string, names: string[]): Promise<Record<string, string>> {
    const known = parseBases(chat.repo_bases), fresh = chat.session_id ? names.filter((n) => !known[n]) : [];
    if (!fresh.length) return known;
    const found = Object.fromEntries((await each(fresh, async (n) => [n, (await standsAt(join(path, n))) && await workBase(join(path, n))] as const)).filter(([, at]) => at));
    const now = this.needChat(chat.id);
    if (now.run_id !== chat.run_id || now.session_id !== chat.session_id) return { ...found, ...known };
    const all = { ...found, ...parseBases(now.repo_bases) };
    this.store.patchChat(chat.id, { repo_bases: JSON.stringify(all) });
    return all;
  }
  private readonly notedAt = new Map<string, number>();

  // MARK: messages

  /** `from`: written by another chat for the person, who has not seen this one because of that. */
  post(chatId: string, id: string, text: string, attachments: Attachment[], from?: Source): void {
    const chat = this.needChat(chatId);
    if (chat.archived_at) throw new Refusal(409, "archived");
    const old = this.store.item(id);
    if (old) {
      // The same press sent twice is one message; the same id with other words is a mistake.
      if (old.kind !== "user" || old.chatId !== chatId || old.data.text !== text) throw new Refusal(409, "conflict");
      return;
    }
    if (!text.trim() && !attachments.length) throw new Refusal(400, "empty");
    this.store.transaction(() => {
      this.store.put({ id, chatId, at: Date.now(), kind: "user", data: { text, attachments, status: "pending", ...(from ? { from } : {}) } });
      const line = text.trim().split("\n")[0] || attachments[0]?.name || "";
      this.store.patchChat(chatId, { updated_at: Date.now(), ...(from ? {} : { seen_at: Date.now() }), ...(chat.title ? {} : { title: line.length > 70 ? `${line.slice(0, 70).trimEnd()}…` : line }) });
    });
    this.changed(chatId);
    this.pump(chat.project_id);
  }

  private mark(m: UserEntry, patch: Partial<UserItem>): UserEntry {
    const now = this.store.item(m.id) as UserEntry | undefined;
    if (!now || now.deleted) return m;
    const data = { ...now.data, ...patch };
    for (const key of ["error", "block", "holder"] as const) if (!(key in patch)) delete data[key];
    const next = { ...now, data };
    if (this.store.put(next)) this.changed(m.chatId);
    return next;
  }

  private event(chatId: string, code: EventItem["code"], extra: Partial<EventItem> = {}, id = `e:${randomUUID()}`, at = Date.now()): void {
    if (this.store.put({ id, chatId, at, kind: "event", data: { code, ...extra } })) this.changed(chatId);
  }

  private needMessage(id: string): UserEntry {
    const m = this.store.item(id);
    if (!m || m.kind !== "user" || m.deleted) throw new Refusal(404, "message");
    return m;
  }

  /** Sends again what is known not to have arrived, or what the person says to send again. */
  retry(id: string, choice?: string): void {
    const m = this.needMessage(id);
    if (!["failed", "uncertain", "blocked"].includes(m.data.status)) throw new Refusal(409, "state");
    const chat = this.needChat(m.chatId);
    const project = this.needProject(chat.project_id);
    if (m.data.status === "blocked") {
      if (!choice || !m.data.block?.choices.includes(choice)) throw new Refusal(400, "choice");
      if (m.data.block.kind === "transcript") this.store.patchChat(chat.id, { session_id: null, run_id: null });
      else this.answers.set(id, { choice, digest: m.data.block.digest });
    }
    this.mark(m, { status: "pending" });
    this.pump(project.id);
  }
  private readonly answers = new Map<string, { choice: string; digest?: string }>();

  /** Takes back a message the worker has not read. Returns false when it already has it. */
  async withdraw(id: string): Promise<boolean> {
    const m = this.needMessage(id);
    if (["pending", "waiting", "failed", "blocked", "uncertain"].includes(m.data.status)) { this.forget(id); this.changed(m.chatId); return true; }
    if (m.data.status !== "queued") return false;
    const project = this.needProject(this.needChat(m.chatId).project_id);
    if (!(await E.engine.withdraw(project.path, id))) return false;
    this.forget(id);
    this.changed(m.chatId);
    return true;
  }

  private forget(id: string): void { this.store.remove(id); this.dropRun(id); }

  async stop(chatId: string, from?: Source): Promise<Stopped> {
    const chat = this.needChat(chatId);
    const project = this.needProject(chat.project_id);
    const done: Stopped = { interrupted: false, cancelled: [], stopping: [], queued: [] };
    // What has not left yet simply does not leave: Stop means the chat goes quiet.
    const opening = this.starting.get(project.id) === chatId;
    for (const m of this.store.userItems(chatId)) {
      if (m.data.status === "pending" || m.data.status === "waiting" || (opening && m.data.status === "sending")) { this.mark(m, { status: "failed", error: "stopped" }); done.cancelled.push(m.id); }
      // Already in the engine's hands: the hand-over ends first, and then what it began is stopped.
      else if (m.data.status === "sending") { this.halted.set(m.id, { from, told: false }); done.stopping.push(m.id); }
    }
    const held = this.store.userItems(chatId).filter((m) => m.data.status === "queued").map((m) => m.id);
    const i = opening ? null : E.readInstance(project.path);
    // The engine notes a Stop even when nothing runs, and a finished chat would call itself stopped.
    if (i && this.holder(project, i)?.id === chatId && ACTIVE.has(this.phase(project, chat, this.store.userItems(chatId), i).phase)) done.interrupted = await this.interrupt(chatId, project, i, from);
    if (done.interrupted) for (const id of done.stopping) { const h = this.halted.get(id); if (h) h.told = true; }
    if (from && done.cancelled.length && !done.interrupted) this.event(chatId, "stopped", { from });
    done.cancelled.push(...held.filter((id) => { const m = this.store.item(id); return m?.kind === "user" && m.data.error === "stopped"; }));
    done.queued = this.store.userItems(chatId).filter((m) => m.data.status === "queued").map((m) => m.id);
    await this.tick();
    return done;
  }
  /** Messages the engine was typing in when Stop came, who asked for it, and whether the chat already says so. */
  private readonly halted = new Map<string, { from?: Source; told: boolean }>();

  private cancel(m: UserEntry): void {
    const { from, told } = this.halted.get(m.id)!;
    this.halted.delete(m.id);
    this.mark(m, { status: "failed", error: "stopped" });
    if (from && !told) this.event(m.chatId, "stopped", { from });
  }

  private async interrupt(chatId: string, project: ProjectRow, i: E.Instance, from?: Source, told = false): Promise<boolean> {
    const r = await E.engine.interrupt(project.path, i.runId);
    if (r.code !== 0 && r.code !== 2 && r.code !== 3) throw new Refusal(409, "stop", r.out.trim().split("\n").pop());
    // What was still being prepared, the engine has taken back itself.
    for (const m of this.store.userItems(chatId)) if (m.data.status === "queued" && E.wasWithdrawn(i, m.id)) { this.dropRun(m.id); this.mark(m, { status: "failed", error: "stopped" }); }
    if (r.code === 0 && !told) this.event(chatId, "stopped", from ? { from } : {});
    return r.code === 0;
  }

  /** False once Stop, or the person, has taken back a message whose session was still starting. */
  private isLeaving(m: UserEntry): boolean { const now = this.store.item(m.id); return now?.kind === "user" && !now.deleted && now.data.status === "sending"; }

  /** Ends whatever holds the project's folder, so this chat's message can go now. */
  async takeOver(id: string): Promise<void> {
    const m = this.needMessage(id);
    const project = this.needProject(this.needChat(m.chatId).project_id);
    const i = E.readInstance(project.path);
    if (i) {
      const holder = this.holder(project, i);
      if (holder?.id === m.chatId) throw new Refusal(409, "state");
      if (this.pumping.has(project.id) && this.starting.has(project.id)) throw new Refusal(409, "starting");
      await E.engine.interrupt(project.path, i.runId);
      if (!(await this.release(project, i))) throw new Refusal(409, "stop");
      if (holder) this.event(holder.id, "stopped");
    }
    this.pump(project.id);
  }

  private async release(project: ProjectRow, i: E.Instance): Promise<boolean> {
    // The last lines and the verdict are read before the engine clears its folder.
    const holder = this.holder(project, i);
    if (holder) { this.readTranscript(holder, project); this.captureRun(holder, i); }
    if (!(await E.engine.stop(project.path, i))) return false;
    // Nobody follows this transcript once the folder changes hands, and a closing session still writes its last words.
    if (holder) { this.readTranscript(this.needChat(holder.id), project); this.store.patchChat(holder.id, { run_id: null }); }
    this.screens.delete(project.id);
    return true;
  }

  /** A message has just reached the worker, and what the engine says about the session may still be about the turn before. */
  private justDelivered(project: ProjectRow, i: E.Instance): boolean {
    return !i.stopped && Date.now() - Math.max(i.deliveredAt, this.delivered.get(project.id) ?? 0) < config.settleMs;
  }
  private readonly delivered = new Map<string, number>();
  private isFree(project: ProjectRow, i: E.Instance): boolean { return E.isTakeable(i) && !this.justDelivered(project, i); }

  private holder(project: ProjectRow, i: E.Instance): ChatRow | undefined {
    const chats = this.store.chats(project.id);
    return chats.find((c) => i.runId && c.run_id === i.runId) ?? chats.find((c) => i.sessionId && c.session_id === i.sessionId)
      ?? chats.find((c) => c.id === this.starting.get(project.id));
  }

  // MARK: delivery

  /** One folder has one live session, so its messages go one at a time, in the order they were written. */
  pump(projectId: string): void {
    if (this.pumping.has(projectId)) return;
    this.pumping.add(projectId);
    void (async () => {
      try {
        for (;;) {
          const next = this.nextMessage(projectId);
          if (!next || !(await this.deliver(next.chat, next.message))) break;
        }
      } catch (e) { console.error("delivery", e); }
      finally { this.pumping.delete(projectId); this.changed(); }
    })();
  }

  private nextMessage(projectId: string): { chat: ChatRow; message: UserEntry } | null {
    const project = this.needProject(projectId);
    const i = E.readInstance(project.path);
    // While a turn runs, only its own chat can add to it; the rest of the line waits for the folder.
    const running = i && !this.isFree(project, i) ? this.holder(project, i)?.id : undefined;
    let best: { chat: ChatRow; message: UserEntry } | null = null;
    for (const chat of this.store.chats(projectId)) {
      const mine = this.store.userItems(chat.id);
      // Order inside a chat is a promise: nothing overtakes a message that is stuck on a decision.
      if (mine.some((m) => m.data.status === "blocked")) continue;
      const m = mine.find((x) => x.data.status === "pending" || x.data.status === "waiting");
      if (m && chat.id === running) return { chat, message: m };
      if (m && (!best || m.at < best.message.at)) best = { chat, message: m };
    }
    return best;
  }

  private files(chat: ChatRow, project: ProjectRow): E.ChatFiles {
    const dir = join(config.sharedDir, "chats", chat.id);
    mkdirSync(dir, { recursive: true });
    const context = join(dir, "context.md"), directories = join(dir, "additional-directories.txt");
    const command = join(dir, "bulava-chat"), quote = (s: string) => `'${s.replaceAll("'", "'\\''")}'`;
    writeFileSync(command, `#!/bin/sh\nexec node ${[config.agentCommand, config.agentSocket, chat.id].map(quote).join(" ")} "$@"\n`);
    chmodSync(command, 0o700);
    writeFileSync(context, contextText(project, command));
    writeFileSync(directories, `${join(config.sharedDir, "uploads", chat.id)}\n`);
    mkdirSync(join(config.sharedDir, "uploads", chat.id), { recursive: true });
    writeFileSync(join(dir, "writable-directories.txt"), "");
    return { context, directories };
  }

  private body(m: UserEntry): string {
    let text = m.data.text;
    const dir = join(config.sharedDir, "uploads", m.chatId);
    if (Buffer.byteLength(text) > ARGUMENT_LIMIT) {
      const file = join(dir, `${m.id}-message.md`);
      writeFileSync(file, text);
      text = `The user's message is too long to type here, so it was saved whole. Read the entire file and treat its content as the user's message:\n${file}\n\nIt begins:\n${text.slice(0, 1500)}`;
    }
    if (m.data.attachments.length) text += `\n\nAttached files are available at these paths:\n${m.data.attachments.map((a) => `- ${a.name}: ${join(dir, `${a.id}-${a.name}`)}`).join("\n")}`;
    return text.trim();
  }

  /** Returns whether the next message may be tried. */
  private async deliver(chat: ChatRow, m: UserEntry): Promise<boolean> {
    const project = this.needProject(chat.project_id);
    const settings = this.runFor(chat, project);
    const env = E.engineEnv(resolveRun(settings, this.models), this.files(chat, project));
    let i = E.readInstance(project.path);
    if (i && !(await E.sessionAlive(i.session)) && !i.owesWork && !i.watchdogAlive) { await this.release(project, i); i = E.readInstance(project.path); }
    if (i) {
      const holder = this.holder(project, i);
      const mine = holder?.id === chat.id;
      const restart = mine && !!chat.started_run && chat.started_run !== this.startKey(settings);
      if (!mine || restart) {
        if (this.isFree(project, i)) {
          if (!(await this.release(project, i))) { this.mark(m, { status: "failed", error: "The previous session in this folder did not close." }); return true; }
          i = null;
          chat = this.needChat(chat.id);
        } else if (!mine) { this.mark(m, { status: "waiting", ...(holder ? { holder: holder.id } : {}) }); return false; }
        else if (E.isTakeable(i)) return false; // free in a moment, and then it restarts with the new settings
      }
    }
    this.halted.delete(m.id);
    m = this.mark(m, { status: "sending" });
    const revived = !i && !!chat.session_id;
    if (!i) {
      this.starting.set(project.id, chat.id);
      try {
        if (!(await this.open(chat, project, m, env))) return false;
      } finally { this.starting.delete(project.id); }
      i = E.readInstance(project.path);
      const bases = JSON.stringify(Object.fromEntries((await each(nestedRepos(project.path), async (n) => [n, await standsAt(join(project.path, n))])).filter(([, at]) => at)));
      if (!i?.runId) { if (this.isLeaving(m)) this.mark(m, { status: "failed", error: "The session closed right after it started." }); return true; }
      this.store.patchChat(chat.id, { run_id: i.runId, session_id: i.sessionId || chat.session_id, branch: i.branch || null, base_sha: i.baseSha || null, started_run: this.startKey(settings), repo_bases: bases });
      this.revivals.delete(project.id);
      // Stopped while the session started: it stands there with nothing to do, and has to say so rather than look busy.
      if (!this.isLeaving(m)) { await this.interrupt(chat.id, project, i); return true; }
    }
    this.signer.review(i, settings.review);
    // A turn cut off by a crash leaves its question unanswered in the transcript, and the engine would wait a minute and a
    // half for that answer before typing. The process that owed it is gone.
    if (revived || !(await E.sessionAlive(i.session))) env.INJECT_IGNORE_OWED = "1";
    if (this.halted.has(m.id)) { this.cancel(m); return true; }
    const { pipeline, review } = settings;
    this.saveRun(m, { pipeline, review, sentAt: Date.now(), events: [] });
    E.forgetWithdrawal(i, m.id);
    const r = await E.engine.send(project.path, i, m.id, settings.pipeline, this.body(m), env);
    const tier = /TIER=(\w+)/.exec(r.out)?.[1];
    const said = r.out.split("\n").filter((l) => l.includes("❌")).join("\n").replace(/❌\s*/g, "").trim();
    // Every answer but this one means the text went to Claude, or waits for it, as it was written.
    if (tier && tier !== "preparing") this.patchRun(m.id, { direct: true });
    if ((tier === "live" || tier === "resumed") && r.code === 0) { this.delivered.set(project.id, Date.now()); this.noteDelivery(m.id, Date.now()); this.mark(m, { status: "delivered" }); }
    else if (tier === "queued" || tier === "preparing") this.mark(m, { status: "queued" });
    else if (tier === "none" || tier === "conflict" || (said && r.code === 1)) { this.dropRun(m.id); this.mark(m, { status: "failed", error: said || "The session did not accept the message." }); }
    else this.mark(m, { status: "uncertain" });
    const now = E.readInstance(project.path);
    if (now?.runId) this.store.patchChat(chat.id, { run_id: now.runId, session_id: now.sessionId || i.sessionId });
    const halt = this.halted.get(m.id);
    if (halt) {
      if ((tier === "queued" || tier === "preparing") && (await E.engine.withdraw(project.path, m.id))) { this.dropRun(m.id); this.cancel(m); }
      else if (now) await this.interrupt(chat.id, project, now, halt.from, halt.told);
      this.halted.delete(m.id);
    }
    return true;
  }

  /** Starts a session for the chat, or brings its conversation back. */
  private async open(chat: ChatRow, project: ProjectRow, m: UserEntry, env: Record<string, string>): Promise<boolean> {
    const answer = this.answers.get(m.id);
    this.answers.delete(m.id);
    if (answer?.choice === "keep" || answer?.choice === "commit") {
      env = { ...env, SUPERVISOR_DIRTY: answer.choice, SUPERVISOR_DIRTY_DIGEST: answer.digest ?? "", SUPERVISOR_COMMIT_MESSAGE: "Save work in progress" };
    } else if (answer?.choice === "enable" || answer?.choice === "skip") await E.engine.mcpDecide(project.path, answer.choice);
    else if (answer?.choice === "local" || answer?.choice === "gitignore") await E.engine.heavyExclude(project.path, answer.choice);
    else if (answer?.choice === "create") await E.engine.allowGit(project.path);

    let r: E.Result;
    for (let attempt = 1; ; attempt++) {
      await this.trust(project.path, join(config.sharedDir, "uploads"));
      r = chat.session_id ? await E.engine.resume(project.path, chat.session_id, "", env) : await E.engine.start(project.path, env);
      if (r.code === 0) return true;
      // A Claude running elsewhere can write its own copy of that file over the mark at the same moment.
      if (attempt === 3 || !/handshake-blocked=trust|\btrust\b/.test(r.out)) break;
    }
    const block = await this.startBlock(project.path, r);
    if (!this.isLeaving(m)) return false;
    if (block) this.mark(m, { status: "blocked", block });
    else {
      const why = /handshake-blocked=(\w+)/.exec(r.out)?.[1];
      const lines = r.out.split("\n").map((l) => l.trim()).filter((l) => l && !/^[\w-]+=/.test(l));
      this.mark(m, { status: "failed", error: why === "login" ? "login" : r.out.includes("підтвердження нема") ? "handshake" : lines.filter((l) => l.includes("❌")).join("\n").replace(/❌\s*/g, "") || lines.slice(-4).join("\n") });
    }
    return false;
  }

  /**
   * Claude Code asks about every folder it has not seen; these were made by this app. The mark is one shared file
   * rewritten whole, so two chats starting at once take turns. A running Claude can still write its older copy over a
   * new mark, so attachments are trusted by their common folder: that mark is made once and is in every copy.
   */
  private trust(...folders: string[]): Promise<unknown> {
    const turn = this.trusting.then(async () => { for (const f of folders) await E.engine.trust(f); });
    this.trusting = turn.catch(() => {});
    return turn;
  }
  private trusting: Promise<unknown> = Promise.resolve();

  private async startBlock(path: string, r: E.Result): Promise<StartBlock | null> {
    if (r.out.includes("resume-refused=transcript")) return { kind: "transcript", choices: ["fresh"] };
    if (r.code === 76) return { kind: "git", choices: ["create"] };
    if (r.code === 77) {
      const s = await E.engine.dirtyState(path);
      const files = (s?.files ?? []).map((f: any) => (typeof f === "string" ? f : String(f.path ?? f.file ?? "")));
      return { kind: "dirty", files: files.slice(0, 100), total: s?.total ?? files.length, digest: s?.digest, choices: s?.keep_possible === false ? ["commit"] : ["keep", "commit"] };
    }
    if (r.code === 78) {
      const s = await E.engine.mcpState(path);
      const names = (s?.pending ?? s?.undecided ?? s?.servers ?? []).map((f: any) => (typeof f === "string" ? f : String(f.name ?? "")));
      return { kind: "mcp", files: names, choices: ["enable", "skip"] };
    }
    if (r.code === 79) {
      const s = await E.engine.heavyState(path);
      const files = (s?.files ?? []).map((f: any) => (typeof f === "string" ? f : String(f.path ?? f.file ?? "")));
      return { kind: "heavy", files: files.slice(0, 100), total: s?.total ?? files.length, choices: ["local", "gitignore"] };
    }
    return null;
  }

  // MARK: questions

  async answer(chatId: string, questionId: string, body: { answers?: string[][]; custom?: string; option?: string }): Promise<void> {
    const chat = this.needChat(chatId);
    const project = this.needProject(chat.project_id);
    const item = this.store.item(questionId);
    if (!item || item.kind !== "question" || item.chatId !== chatId) throw new Refusal(404, "question");
    if (item.data.state === "answered") return;
    const i = E.readInstance(project.path);
    const mine = i && this.holder(project, i)?.id === chatId ? i : null;
    if (item.data.source === "codex") {
      const open = mine?.codexDecision;
      if (!mine || !open || questionId !== `q:${mine.runId}:${open.id}` || !body.option || !open.choices.includes(body.option)) throw new Refusal(409, "closed");
      this.signer.codexDecision(mine, open.id, body.option);
      return this.closeQuestion(item, body.option);
    }
    if (item.data.source === "terminal") {
      const seen = this.screens.get(project.id);
      const now = mine && (await E.readScreen(mine.session));
      // The same question still has to be on the screen: a key pressed at another one is an answer nobody gave.
      if (!mine || !seen || !now || E.screenId(now) !== seen.id || questionId !== `q:${mine.runId || "start"}:${seen.id}`) throw new Refusal(409, "closed");
      const keys = keysFor(now, { option: body.option, custom: body.custom?.trim() || undefined });
      if (!keys) throw new Refusal(400, "choice");
      await E.pressKeys(mine, keys, seen.id);
      return this.closeQuestion(item, body.option ?? body.custom ?? "");
    }
    const parts = item.data.parts;
    const said = parts.map((_, n) => (body.answers?.[n] ?? []).map((a) => a.trim()).filter(Boolean).join(", "));
    if (said.length !== parts.length || said.some((s) => !s)) throw new Refusal(400, "answers");
    const text = parts.length === 1 ? said[0]! : parts.map((p, n) => `${p.question}\n→ ${said[n]}`).join("\n\n");
    const open = mine?.ask && questionId === `q:${mine.runId}:${mine.ask.id}`;
    this.closeQuestion(item, said.join(" · "));
    if (open && (await E.answerAsk(mine, text))) return;
    this.post(chatId, randomUUID(), parts.map((p, n) => `${p.question}\n→ ${said[n]}`).join("\n\n"), []);
  }

  private closeQuestion(item: Extract<Item, { kind: "question" }>, answer: string): void {
    this.store.put({ ...item, data: { ...item.data, state: "answered", answer } });
    this.changed(item.chatId);
  }

  private noteQuestion(chatId: string, id: string, data: Omit<QuestionItem, "state">): void {
    if (this.store.item(id)) return;
    this.store.put({ id, chatId, at: Date.now(), kind: "question", data: { ...data, state: "open" } });
    this.store.patchChat(chatId, { updated_at: Date.now() });
    this.changed(chatId);
  }

  // MARK: watching

  async tick(): Promise<void> {
    if (this.ticking) return;
    this.ticking = true;
    try {
      for (const project of this.store.projects()) if (project.state === "ready") await this.watch(project);
    } catch (e) { console.error("watch", e); }
    finally { this.ticking = false; }
    this.changed();
  }

  private async watch(project: ProjectRow): Promise<void> {
    const i = E.readInstance(project.path);
    const holder = i ? this.holder(project, i) : undefined;
    if (i && holder) {
      if (!i.workerStatus && !this.starting.has(project.id)) i.gone = !(await E.sessionAlive(i.session));
      const chat = this.needChat(holder.id);
      if (i.sessionId && i.runId && chat.run_id === i.runId && chat.session_id !== i.sessionId) this.store.patchChat(chat.id, { session_id: i.sessionId });
      await this.readQuestions(chat, project, i);
      this.captureRun(chat, i);
      if (E.needsRevival(i)) this.revive(project, chat);
      if (i.workerStatus === "busy" && Date.now() - (this.notedAt.get(project.id) ?? 0) > 3000) {
        this.notedAt.set(project.id, Date.now());
        void this.noteRepos(chat, project.path, nestedRepos(project.path)).catch((e) => console.error("repositories", e));
      }
    }
    let waiting = false;
    for (const row of this.store.chats(project.id)) {
      const chat = this.needChat(row.id);
      if (chat.session_id && (holder?.id === chat.id || chat.transcript_sid !== chat.session_id)) this.readTranscript(chat, project);
      const mine = this.store.userItems(chat.id);
      this.settle(project, chat, mine, i);
      waiting ||= mine.some((m) => m.data.status === "pending" || m.data.status === "waiting");
      const openQuestion = i && holder?.id === chat.id && (i.ask || i.codexDecision || this.screens.has(project.id));
      if (!openQuestion) this.expireQuestions(chat.id);
      this.setPhase(chat, this.phase(project, chat, mine, holder?.id === chat.id ? i : null));
    }
    if (waiting && !this.pumping.has(project.id) && (!i || this.isFree(project, i) || this.nextMessage(project.id)?.chat.id === holder?.id)) this.pump(project.id);
  }

  /** What `watch` would find now, for a caller that asks between two looks: the reply first, then the state that says it is over. */
  async refresh(chatId: string): Promise<void> {
    const chat = this.needChat(chatId), project = this.needProject(chat.project_id), found = E.readInstance(project.path);
    const i = found && this.holder(project, found)?.id === chatId ? found : null;
    if (i && !i.workerStatus && !this.starting.has(project.id)) i.gone = !(await E.sessionAlive(i.session));
    if (i && chat.session_id) this.readTranscript(this.needChat(chatId), project);
    this.setPhase(this.needChat(chatId), this.phase(project, chat, this.store.userItems(chatId), i));
    this.changed();
  }

  private setPhase(chat: ChatRow, live: Live): void {
    const before = this.live.get(chat.id)?.phase ?? chat.last_phase;
    const first = !this.live.has(chat.id);
    this.live.set(chat.id, live);
    if (first || before !== live.phase) this.clockRun(chat.id, live.phase, ACTIVE.has(before as Phase));
    if (before === live.phase) return;
    this.store.patchChat(chat.id, { last_phase: ACTIVE.has(live.phase) ? "interrupted" : live.phase });
    if (ACTIVE.has(before as Phase) && !ACTIVE.has(live.phase)) this.store.patchChat(chat.id, { updated_at: Date.now() });
  }

  private phase(project: ProjectRow, chat: ChatRow, mine: UserEntry[], i: E.Instance | null): Live {
    const degraded = i?.degraded ? { degraded: i.degraded } : {};
    const local = mine.find((m) => ["blocked", "sending", "waiting", "pending"].includes(m.data.status))?.data;
    if (local?.status === "blocked") return { phase: "blocked" };
    if (i) {
      if (i.ask || this.screens.has(project.id)) return { phase: "question", ...degraded };
      if (i.codexDecision) return { phase: "codexDecision", ...degraded };
      if (E.needsRevival(i)) return { phase: (this.revivals.get(project.id)?.count ?? 0) > 3 ? "interrupted" : "reviving" };
      if (i.reviewActive) return { phase: ["preparing", "verifying"].includes(i.reviewStage) ? "verifying" : "reviewing", ...degraded };
      if (i.workerStatus === "busy") return { phase: "working", ...degraded };
      if (i.preparing) return { phase: "preparing", ...degraded };
      if (i.offline) return { phase: "offline" };
      if (i.paused && !i.done) return { phase: "limit", waitingOn: i.paused.provider, ...(i.paused.until ? { until: i.paused.until } : {}), ...degraded };
      if (i.pendingFiles || i.undelivered.length) return { phase: "queued", ...degraded };
    }
    if (local?.status === "waiting") return { phase: "waitingTurn", ...(local.holder ? { waitingOn: local.holder } : {}) };
    if (local) return { phase: "sending" };
    if (i) {
      if (i.stopped) return { phase: "stopped" };
      // What Claude declared before the last message may be answered by it. The engine leaves it in place while it asks Claude, and
      // writes "needs-user" again if it still stands.
      const asks = !!i.outcome && ["blocked", "needs_input", "failed"].includes(i.outcome.result) && i.outcome.at > i.deliveredAt;
      if (i.done === "needs-user" || asks) return { phase: "needsReview", ...degraded };
      if (this.justDelivered(project, i) && !this.store.one("SELECT 1 x FROM items WHERE chat_id=? AND kind='text' AND at>?", chat.id, mine.at(-1)?.at ?? 0)) return { phase: "working", ...degraded };
      if (i.done && !this.isOpen(chat, i)) return { phase: "done", ...degraded };
      if (i.workerStatus === "idle") {
        // Claude has written its answer, and the engine has not closed the run: the checks and the review may still come,
        // or Claude waits for its own helpers. The engine closes every run, or parks it after a quarter of an hour of silence.
        if (i.stalled) return { phase: "needsReview", ...degraded };
        if (i.owesWork) return { phase: "reviving", ...degraded };
        if (Date.now() - Math.max(i.lastActivity, i.startedAt, i.deliveredAt) < PARKED_MS) return { phase: "working", ...degraded };
        return { phase: i.done ? "done" : "interrupted", ...degraded };
      }
      if (i.gone || (!i.workerStatus && !i.watchdogAlive)) return { phase: "interrupted" };
      return { phase: Date.now() - i.startedAt < 60_000 ? "sending" : "done" };
    }
    // No session. What it ended on stays, except a state that only a live one can be in.
    const last = chat.last_phase as Phase;
    const latest = mine.at(-1)?.data;
    if (latest?.status === "failed") return { phase: latest.error === "stopped" ? "stopped" : "interrupted" };
    return { phase: !mine.length ? "idle" : ACTIVE.has(last) ? "interrupted" : last === "idle" ? "done" : last };
  }

  /**
   * The engine leaves its last verdict in place when a further message comes. That one is over when a newer verdict is written, or
   * when the engine lets it end without a word: nothing has changed since. Once it has begun to check, only a verdict ends it.
   * A result Claude declares is not that beginning: the engine may still find nothing new, and then no verdict comes.
   */
  private isOpen(chat: ChatRow, i: E.Instance): boolean {
    const run = this.store.runItems(chat.id).findLast((r) => r.data.deliveredAt !== undefined)?.data;
    if (!run || i.doneAt >= run.deliveredAt!) return false;
    if (run.events.some((e) => !isOwnEvent(e.stage) && !(e.stage === "outcome" && e.state === "declared") && e.ms > i.doneAt)) return true;
    return !!this.store.one("SELECT 1 x FROM items WHERE chat_id=? AND kind IN ('text','tool') AND at>?", chat.id, Date.now() - config.settleMs);
  }

  /** Follows messages the engine holds until they are in front of the worker, or known not to be. */
  private settle(project: ProjectRow, chat: ChatRow, mine: UserEntry[], i: E.Instance | null): void {
    const prompts = this.prompts.get(chat.id) ?? [];
    let from = 0;
    for (const m of mine) {
      if (["failed", "blocked", "pending", "waiting"].includes(m.data.status)) continue;
      const head = squash(m.data.text).slice(0, 160);
      const hit = head ? prompts.findIndex((p, n) => n >= from && p.at >= m.at - 2000 && squash(p.text).includes(head)) : -1;
      if (hit >= 0) {
        from = hit + 1;
        this.noteDelivery(m.id, prompts[hit]!.at);
        // A message that waited in line belongs where it was read, not where it was written.
        const moved = m.data.status !== "sending" && prompts[hit]!.at - m.at > 15_000 ? prompts[hit]!.at - 1 : m.at;
        if (moved !== m.at && this.store.put({ ...m, at: moved })) this.changed(chat.id);
      }
      if (m.data.status !== "queued" && m.data.status !== "uncertain") continue;
      if (hit >= 0 || (i && E.wasDelivered(i, m.id))) { if (hit < 0) this.noteDelivery(m.id, Date.now()); this.mark({ ...m, at: m.at }, { status: "delivered" }); }
      else if (i && (i.pendingIds.includes(m.id) || i.undelivered.includes(m.id))) this.mark(m, { status: "queued" });
      else if (E.isStuck(project.path, m.id)) this.mark(m, { status: "failed", error: "The session never took this message." });
      else if (m.data.status === "queued" && Date.now() - m.at > 90_000 && !i) this.mark(m, { status: "failed", error: "The session closed before it read this message." });
    }
  }

  private revive(project: ProjectRow, chat: ChatRow): void {
    const r = this.revivals.get(project.id) ?? { count: 0, busy: false };
    if (r.busy || r.count > 3 || this.pumping.has(project.id)) return;
    this.revivals.set(project.id, { count: r.count + 1, busy: true });
    void E.engine.revive(project.path, E.engineEnv(resolveRun(this.runFor(chat, project), this.models), this.files(chat, project))).then((out) => {
      const i = E.readInstance(project.path);
      if (out.code === 0 && i?.runId) { this.store.patchChat(chat.id, { run_id: i.runId }); this.event(chat.id, "revived"); }
      this.revivals.set(project.id, { count: r.count + 1, busy: false });
    });
  }

  private async readQuestions(chat: ChatRow, project: ProjectRow, i: E.Instance): Promise<void> {
    if (i.ask) this.noteQuestion(chat.id, `q:${i.runId}:${i.ask.id}`, {
      source: "hook", custom: true, ...(i.ask.headline ? { headline: i.ask.headline } : {}), ...(i.ask.recommendation ? { recommendation: i.ask.recommendation } : {}),
      parts: i.ask.questions,
    });
    if (i.codexDecision) this.noteQuestion(chat.id, `q:${i.runId}:${i.codexDecision.id}`, {
      source: "codex", custom: false, headline: i.codexDecision.reason, parts: [{ question: "", options: i.codexDecision.choices, multi: false }],
    });
    const q = i.screenWaiting && !i.ask ? await E.readScreen(i.session) : null;
    if (!q) { this.screens.delete(project.id); return; }
    const id = E.screenId(q);
    this.screens.set(project.id, { id, question: q });
    this.noteQuestion(chat.id, `q:${i.runId || "start"}:${id}`, {
      source: "terminal", custom: q.customIndex !== undefined,
      parts: [{ question: q.text, options: q.options, multi: false, ...(Object.keys(q.descriptions).length ? { descriptions: q.descriptions } : {}) }],
    });
  }

  private expireQuestions(chatId: string): void {
    for (const row of this.store.all<{ id: string }>("SELECT id FROM items WHERE chat_id=? AND kind='question' AND deleted=0 AND json_extract(data,'$.state')='open'", chatId)) {
      const item = this.store.item(row.id);
      if (item?.kind !== "question") continue;
      this.store.put({ ...item, data: { ...item.data, state: "closed" } });
      this.changed(chatId);
    }
  }

  /** The verdict and the outcome, kept in the chat: the engine clears its folder when a session ends. */
  private captureRun(chat: ChatRow, i: E.Instance): void {
    if (i.runId !== chat.run_id) return;
    this.captureSteps(chat.id, i);
    const r = i.review;
    if (r?.ts && r.reviewer !== "gate") {
      const at = Date.parse(String(r.ts).replace(" ", "T")) || Date.now();
      const put = this.store.put({ id: `r:${i.runId}:${r.ts}`, chatId: chat.id, at, kind: "review", data: {
        verdict: String(r.verdict ?? ""), state: String(r.state ?? ""), round: Number(r.round) || 0, disposition: String(r.disposition ?? ""), reviewer: String(r.reviewer ?? ""),
        findings: String(r.findings ?? "").replace(/^(STATE|VERDICT):.*\n?/gm, "").trim().slice(0, 20_000), checks: E.readChecks(i),
      } });
      if (put) this.changed(chat.id);
    }
    if (i.outcome && ["blocked", "needs_input", "failed"].includes(i.outcome.result)) this.event(chat.id, "outcome", { text: i.outcome.summary, result: i.outcome.result }, `o:${i.runId}:${i.outcome.at}`, i.outcome.at);
    if (i.baseSha && !chat.base_sha) this.store.patchChat(chat.id, { base_sha: i.baseSha });
  }

  // MARK: steps

  /** What the steps of each message were last read from. */
  private readonly captured = new Map<string, string>();
  /** When Claude was handed each message, as already written down. */
  private readonly handed = new Map<string, number>();

  private saveRun(m: UserEntry, data: RunItem): void {
    this.handed.delete(m.id);
    this.captured.delete(m.chatId);
    if (this.store.put({ id: `run:${m.id}`, chatId: m.chatId, at: m.at, kind: "run", data })) this.changed(m.chatId);
  }
  private patchRun(messageId: string, patch: Partial<RunItem>): void {
    const item = this.store.item(`run:${messageId}`);
    if (item?.kind !== "run" || item.deleted) return;
    if (this.store.put({ ...item, data: { ...item.data, ...patch } })) this.changed(item.chatId);
    this.captured.delete(item.chatId);
  }
  private dropRun(messageId: string): void { if (this.store.item(`run:${messageId}`)) this.store.remove(`run:${messageId}`); }

  private noteDelivery(messageId: string, at: number): void {
    if (this.handed.get(messageId) === at) return;
    this.handed.set(messageId, at);
    this.patchRun(messageId, { deliveredAt: at });
  }

  /** The engine deletes its journal with the session, so the lines are kept with the messages they are about. */
  private captureSteps(chatId: string, i: E.Instance): void {
    const journal = E.readJournal(i);
    if (this.captured.get(chatId) === journal.key) return;
    const runs = this.store.runItems(chatId).map((item) => ({ item, id: item.id.slice(4), deliveredAt: item.data.deliveredAt }));
    let any = false;
    for (const [id, found] of E.assignJournal(journal.lines, runs)) {
      const { item } = runs.find((r) => r.id === id)!;
      if (!found.length) continue;
      // Lines the engine has already thrown away stay; the ones read again replace themselves.
      const kept = item.data.events.filter((e) => e.ms < found[0]!.ms);
      any = this.store.put({ ...item, data: { ...item.data, events: [...kept, ...found] } }) || any;
    }
    this.captured.set(chatId, journal.key);
    if (any) this.changed(chatId);
  }

  /** Stops the clock of the newest run when the chat comes to rest, and lets it go on if the work does. */
  private clockRun(chatId: string, phase: Phase, wasActive: boolean): void {
    const item = this.store.runItems(chatId).at(-1);
    if (!item) return;
    const { endedAt, ...data } = item.data;
    const last = data.events.at(-1);
    const next = !ACTIVE.has(phase) ? endedAt ?? (last?.stage === "run" || !wasActive ? last?.ms ?? data.deliveredAt ?? data.sentAt : Date.now())
      : phase === "sending" || phase === "queued" ? endedAt : undefined;
    if (next !== endedAt && this.store.put({ ...item, data: { ...data, ...(next === undefined ? {} : { endedAt: next }) } })) this.changed(chatId);
  }

  private readTranscript(chat: ChatRow, project: ProjectRow): void {
    const sid = chat.session_id;
    if (!sid) return;
    const first = !this.prompts.has(chat.id);
    let offset = chat.transcript_sid === sid && !first ? chat.transcript_offset : 0;
    const file = transcriptPath(config.claudeDir, project.path, sid);
    const known = this.prompts.get(chat.id) ?? [];
    let any = false;
    for (;;) {
      const got = readLines(file, offset);
      if (got.offset === offset && !got.lines.length) break;
      offset = got.offset;
      const out = reduce(chat.id, got.lines);
      this.store.transaction(() => {
        for (const item of out.items) {
          const old = item.kind === "tool" ? this.store.item(item.id) : undefined;
          if (old) continue; // a step already recorded may carry its result
          any = this.store.put(item) || any;
        }
        for (const res of out.results) {
          const step = this.store.item(`t:${res.toolId}`);
          if (step?.kind !== "tool") continue;
          const data: ToolItem = { ...step.data, status: res.status, ...(res.output ? { output: res.output } : {}) };
          any = this.store.put({ ...step, data }) || any;
        }
      });
      known.push(...out.prompts);
      if (out.title && !this.needChat(chat.id).title_custom) this.store.patchChat(chat.id, { title: out.title });
    }
    this.prompts.set(chat.id, known);
    if (offset !== chat.transcript_offset || chat.transcript_sid !== sid) this.store.patchChat(chat.id, { transcript_sid: sid, transcript_offset: offset });
    if (any) this.changed(chat.id);
  }
}

const ACTIVE = new Set<Phase>(["sending", "queued", "preparing", "working", "verifying", "reviewing", "question", "codexDecision", "limit", "offline", "reviving"]);

const word = (v: unknown) => (typeof v === "string" && /^[\w.:[\]-]{0,80}$/.test(v) ? v : undefined);
const parseRun = (json: string): PartialRun => cleanRun(storedRun(json));
/** Only known fields, and only values that may stand on a command line. An empty string means "automatic". */
function cleanRun(run: PartialRun): PartialRun {
  const out: PartialRun = {};
  for (const k of ["claudeModel", "claudeEffort", "codexModel", "codexEffort"] as const) { const v = word(run[k]); if (v !== undefined) out[k] = v; }
  if (typeof run.review === "boolean") out.review = run.review;
  // Settings saved before there was a choice of three hold a yes or no called "planning".
  const { planning } = run as { planning?: unknown };
  if (PIPELINES.includes(run.pipeline!)) out.pipeline = run.pipeline;
  else if (typeof planning === "boolean") out.pipeline = planning ? "review-team" : "plain";
  return out;
}

const parseBases = (json: string): Record<string, string> => { try { return JSON.parse(json); } catch { return {}; } };

function contextText(project: ProjectRow, command: string): string {
  return `# Bulava — where you are working
You are in a long-lived conversation in Bulava, opened from its web interface on a Linux server. The person writes from a
browser, often from a phone, and does not see this terminal. Codex checks finished work.

- Project: ${project.name}
- Folder you may change: ${project.path}

There is no macOS here: \`capture\`, \`ui\`, \`phone-link\`, \`automation\` and the \`browser\`/\`accounts\` browsers are not available. The
person can open the project's files and the changes you made in the web interface, so name a file by its path inside the project.
Other applications on this server are not part of this project; do not look for them or touch them.

The project may hold several git repositories, each in a folder of its own, up to two levels down. Put a repository you clone
there. Each keeps its own history: branch and commit inside the repository the change belongs to. The outer repository is the
project's own folder, not one of them: "every repository" does not mean it. It holds only notes and files shared by all, such as a
common plan. Never add an inner repository to it, neither as a submodule nor with \`git add -A\` at the
top, and do not list it in the outer .gitignore: search tools would then skip its code. The review and the web interface show each
one by itself.

Before the review the engine runs, on this machine as it is, the test command (\`verify.sh\`, \`make verify\`, \`make test\`, pytest or
\`npm test\`) of every inner repository you changed. Where that cannot work here, because the code needs an older Python or Node, or
services, a failure would say nothing about your change. Run the tests ${config.dockerHost ? "in Docker, in the versions the code needs," : "in an environment that fits"} and register that command
with \`add-check\` while standing in that repository: the engine then runs it instead. For a change no test can see, such as
documentation alone, register a quick check of what you did change.
${config.dockerHost ? `
Docker is available: \`docker\`, \`docker compose\` and \`docker buildx\` talk to a daemon that belongs to the agents alone and sees none
of the server's own containers. Use it freely for services, builds and tests. It has no root on the host: publish ports above 1024
(they open on 127.0.0.1 only), and a privileged container is limited to what this user may do. Other chats share this daemon, so give
your containers and volumes names of their own, remove what you no longer need, and never prune or stop what you did not start.
` : ""}
You can manage the person's other chats, in this project and the others, with one command. Use it only when the person asks for that in
this chat, and only as the session that does the work: never while preparing a position, a plan or a review. What you do appears on
the page at once, signed with this chat's name.

    ${command} projects | list [PROJECT] | show CHAT | create PROJECT | send CHAT | stop CHAT

PROJECT and CHAT are ids. \`create\` and \`send\` read the message from standard input (\`<<'END'\`). The other Claude sees only that
text, as the person's own words: write it to stand alone. If an answer does not come, repeat with the \`--id\` it printed, or the work is done twice. Accepted is
not finished: \`show\` tells the state and the reply. One folder has one worker, so a chat in this project starts only after your turn
ends: never wait for it. A question or decision in another chat is the person's to answer: tell them, with the chat's link.

Write a short plain summary when you finish. Reports, if asked for, go to \`artifacts/\` in the project.
`;
}

export function uploadPath(chatId: string, id: string, name: string): string {
  const dir = join(config.sharedDir, "uploads", chatId);
  mkdirSync(dir, { recursive: true });
  return join(dir, `${id}-${name}`);
}
export const fileSize = (path: string) => { try { return statSync(path).size; } catch { return -1; } };
