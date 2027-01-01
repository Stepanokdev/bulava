import { DatabaseSync } from "node:sqlite";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import type { Item, PartialRun } from "../shared/types.ts";

export interface ProjectRow {
  id: string; name: string; path: string; state: "ready" | "cloning" | "failed"; error: string | null;
  run: string; created_at: number; archived: number;
}
export interface ChatRow {
  id: string; project_id: string; title: string; title_custom: number;
  session_id: string | null; run_id: string | null;
  /** What the live session was started with, as JSON, to notice a later change. */
  started_run: string | null; branch: string | null; base_sha: string | null;
  /** Where each repository inside the folder stood when the session began: JSON, path → commit. */
  repo_bases: string;
  transcript_sid: string | null; transcript_offset: number;
  run: string; created_at: number; updated_at: number; seen_at: number; archived_at: number | null;
  last_phase: string;
}

/** Omit, applied to each member of the union rather than to all of them at once. */
type Loose<T> = T extends unknown ? Omit<T, "rev" | "seq" | "deleted"> : never;
export type NewItem = Loose<Item>;

export class Store {
  readonly db: DatabaseSync;
  private rev: number;

  constructor(dir: string) {
    mkdirSync(dir, { recursive: true, mode: 0o700 });
    this.db = new DatabaseSync(join(dir, "bulava.db"));
    this.db.exec(`
      PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 5000; PRAGMA foreign_keys = ON;
      CREATE TABLE IF NOT EXISTS projects(
        id TEXT PRIMARY KEY, name TEXT NOT NULL, path TEXT NOT NULL UNIQUE, state TEXT NOT NULL, error TEXT,
        run TEXT NOT NULL DEFAULT '{}', created_at INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS chats(
        id TEXT PRIMARY KEY, project_id TEXT NOT NULL REFERENCES projects(id), title TEXT NOT NULL,
        title_custom INTEGER NOT NULL DEFAULT 0, session_id TEXT, run_id TEXT, started_run TEXT, branch TEXT, base_sha TEXT, repo_bases TEXT NOT NULL DEFAULT '{}',
        transcript_sid TEXT, transcript_offset INTEGER NOT NULL DEFAULT 0, run TEXT NOT NULL DEFAULT '{}',
        created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL, seen_at INTEGER NOT NULL DEFAULT 0, archived_at INTEGER,
        last_phase TEXT NOT NULL DEFAULT 'idle');
      CREATE TABLE IF NOT EXISTS items(
        id TEXT PRIMARY KEY, chat_id TEXT NOT NULL REFERENCES chats(id), at INTEGER NOT NULL, rev INTEGER NOT NULL,
        kind TEXT NOT NULL, data TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0);
      CREATE INDEX IF NOT EXISTS items_rev ON items(chat_id, rev);
      CREATE INDEX IF NOT EXISTS items_at ON items(chat_id, at);
      CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT NOT NULL);
      -- Sessions opened with a password alone; none of them is let in any more.
      DROP TABLE IF EXISTS logins;
      CREATE TABLE IF NOT EXISTS sessions(token TEXT PRIMARY KEY, id TEXT NOT NULL, name TEXT NOT NULL, passkey TEXT, created_at INTEGER NOT NULL, seen_at INTEGER NOT NULL, expires_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS passkeys(id TEXT PRIMARY KEY, public_key TEXT NOT NULL, counter INTEGER NOT NULL, transports TEXT NOT NULL, name TEXT NOT NULL, synced INTEGER NOT NULL, created_at INTEGER NOT NULL, used_at INTEGER);
      CREATE TABLE IF NOT EXISTS invites(token TEXT PRIMARY KEY, expires_at INTEGER NOT NULL);
    `);
    if (!this.one("SELECT 1 x FROM pragma_table_info('chats') WHERE name='repo_bases'")) this.db.exec("ALTER TABLE chats ADD COLUMN repo_bases TEXT NOT NULL DEFAULT '{}'");
    this.rev = (this.one<{ r: number | null }>("SELECT MAX(rev) r FROM items")?.r) ?? 0;
  }

  one<T>(sql: string, ...args: (string | number | null)[]): T | undefined {
    return this.db.prepare(sql).get(...args) as T | undefined;
  }
  all<T>(sql: string, ...args: (string | number | null)[]): T[] {
    return this.db.prepare(sql).all(...args) as T[];
  }
  run(sql: string, ...args: (string | number | null)[]): number {
    return Number(this.db.prepare(sql).run(...args).changes);
  }

  project(id: string) { return this.one<ProjectRow>("SELECT * FROM projects WHERE id=?", id); }
  projects() { return this.all<ProjectRow>("SELECT * FROM projects WHERE archived=0 ORDER BY created_at"); }
  chat(id: string) { return this.one<ChatRow>("SELECT * FROM chats WHERE id=?", id); }
  chats(projectId?: string) {
    return projectId
      ? this.all<ChatRow>("SELECT * FROM chats WHERE project_id=? ORDER BY updated_at DESC", projectId)
      : this.all<ChatRow>("SELECT * FROM chats ORDER BY updated_at DESC");
  }
  patchChat(id: string, patch: Partial<Omit<ChatRow, "id">>): void {
    const keys = Object.keys(patch) as (keyof typeof patch)[];
    if (!keys.length) return;
    this.run(`UPDATE chats SET ${keys.map((k) => `${k}=?`).join(",")} WHERE id=?`,
      ...keys.map((k) => (patch[k] ?? null) as string | number | null), id);
  }

  setting<T>(key: string, fallback: T): T {
    const row = this.one<{ value: string }>("SELECT value FROM settings WHERE key=?", key);
    return row ? { ...fallback, ...(JSON.parse(row.value) as T) } : fallback;
  }
  setSetting(key: string, value: unknown): void {
    this.run("INSERT INTO settings(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", key, JSON.stringify(value));
  }

  private toItem(row: { seq: number; id: string; chat_id: string; at: number; rev: number; kind: string; data: string; deleted: number }): Item {
    return { id: row.id, chatId: row.chat_id, at: row.at, seq: row.seq, rev: row.rev, kind: row.kind, data: JSON.parse(row.data), ...(row.deleted ? { deleted: true } : {}) } as Item;
  }
  item(id: string): Item | undefined {
    const row = this.one<Parameters<Store["toItem"]>[0]>("SELECT rowid seq, * FROM items WHERE id=?", id);
    return row && this.toItem(row);
  }
  /** Everything of a chat that changed after `rev`. A fresh page asks from 0 and does not need the deleted. */
  itemsAfter(chatId: string, rev: number): Item[] {
    return this.all<Parameters<Store["toItem"]>[0]>(
      `SELECT rowid seq, * FROM items WHERE chat_id=? AND rev>? ${rev === 0 ? "AND deleted=0" : ""} ORDER BY at, rowid`, chatId, rev).map((r) => this.toItem(r));
  }
  userItems(chatId: string): Extract<Item, { kind: "user" }>[] {
    return this.all<Parameters<Store["toItem"]>[0]>(
      "SELECT rowid seq, * FROM items WHERE chat_id=? AND kind='user' AND deleted=0 ORDER BY at, rowid", chatId).map((r) => this.toItem(r)) as Extract<Item, { kind: "user" }>[];
  }
  runItems(chatId: string): Extract<Item, { kind: "run" }>[] {
    return this.all<Parameters<Store["toItem"]>[0]>(
      "SELECT rowid seq, * FROM items WHERE chat_id=? AND kind='run' AND deleted=0 ORDER BY at, rowid", chatId).map((r) => this.toItem(r)) as Extract<Item, { kind: "run" }>[];
  }
  /** Writes an item if anything about it changed; returns whether it did. */
  put(item: NewItem): boolean {
    const data = JSON.stringify(item.data);
    const old = this.one<{ data: string; at: number; deleted: number }>("SELECT data, at, deleted FROM items WHERE id=?", item.id);
    if (old && old.data === data && old.at === item.at && !old.deleted) return false;
    this.run(`INSERT INTO items(id,chat_id,at,rev,kind,data) VALUES(?,?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET at=excluded.at, rev=excluded.rev, data=excluded.data, deleted=0`,
      item.id, item.chatId, Math.round(item.at), ++this.rev, item.kind, data);
    return true;
  }
  remove(id: string): void { this.run("UPDATE items SET deleted=1, rev=? WHERE id=?", ++this.rev, id); }

  transaction<T>(work: () => T): T {
    this.db.exec("BEGIN IMMEDIATE");
    try { const out = work(); this.db.exec("COMMIT"); return out; }
    catch (e) { this.db.exec("ROLLBACK"); throw e; }
  }
}

export const parseRun = (json: string | null): PartialRun => { try { return JSON.parse(json || "{}"); } catch { return {}; } };
