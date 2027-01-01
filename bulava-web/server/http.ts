import { createReadStream, createWriteStream, readFileSync, statSync } from "node:fs";
import { rename, rm } from "node:fs/promises";
import { extname, join, normalize, sep } from "node:path";
import { Readable, Transform } from "node:stream";
import { pipeline } from "node:stream/promises";
import { randomUUID } from "node:crypto";
import { Hono, type Context } from "hono";
import { bodyLimit } from "hono/body-limit";
import { getCookie, setCookie, deleteCookie } from "hono/cookie";
import type { HttpBindings } from "@hono/node-server";
import { Auth, COOKIE, SESSION_DAYS } from "./auth.ts";
import { config } from "./config.ts";
import type { Store } from "./db.ts";
import { canDictate, dictate } from "./dictation.ts";
import { inside, listFolder } from "./git.ts";
import { cleanDocker, dockerUse } from "./docker.ts";
import { Refusal, fileSize, uploadPath, type Manager } from "./manager.ts";
import { DICTATION_LANGUAGES, MAX_FILES, type Attachment, type DictationLanguage } from "../shared/types.ts";

type App = { Bindings: HttpBindings };
const UPLOAD_LIMIT = 50 << 20;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const TYPES: Record<string, string> = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".jpg": "image/jpeg",
  ".jpeg": "image/jpeg", ".gif": "image/gif", ".webp": "image/webp", ".ico": "image/x-icon", ".webmanifest": "application/manifest+json", ".woff2": "font/woff2",
  ".pdf": "application/pdf", ".mp4": "video/mp4", ".webm": "video/webm",
};
/** Shown in the page as they are; anything else from a project is text or a download, never a document. */
const VIEWABLE = new Set([".png", ".jpg", ".jpeg", ".gif", ".webp", ".mp4", ".webm"]);

export const text = (v: unknown, max: number): string => { if (typeof v !== "string" || v.length > max) throw new Refusal(400, "input"); return v; };
export const uuid = (v: unknown): string => { const s = String(v ?? "").toLowerCase(); if (!UUID.test(s)) throw new Refusal(400, "id"); return s; };

export const explain = (e: Error, c: Context) => {
  if (e instanceof Refusal) return c.json({ error: e.code, message: e.message }, e.status);
  if (e instanceof SyntaxError) return c.json({ error: "input" }, 400);
  console.error(e);
  return c.json({ error: "server", message: e.message.slice(0, 500) }, 500);
};

export function createApp(store: Store, auth: Auth, manager: Manager) {
  const app = new Hono<App>();

  /** Traefik appends the caller's address last; what stands before it, the caller wrote. */
  const address = (c: Context<App>) => c.req.header("x-forwarded-for")?.split(",").pop()?.trim() || c.env.incoming?.socket?.remoteAddress || "?";
  const cookie = { httpOnly: true, secure: config.secureCookie, sameSite: "Strict" as const, path: "/", maxAge: SESSION_DAYS * 86_400 };

  app.use(async (c, next) => {
    await next();
    c.header("X-Content-Type-Options", "nosniff");
    c.header("Referrer-Policy", "no-referrer");
    c.header("X-Frame-Options", "DENY");
    if (config.secureCookie) c.header("Strict-Transport-Security", "max-age=31536000");
    if (!c.res.headers.has("Content-Security-Policy")) c.header("Content-Security-Policy",
      "default-src 'self'; img-src 'self' data: blob:; style-src 'self' 'unsafe-inline'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'");
  });

  app.onError(explain);

  app.get("/api/health", (c) => c.json({ ok: true }));

  app.use("/api/*", async (c, next) => {
    c.header("Cache-Control", "no-store");
    // A change comes only from this app's own page: no other site, and nothing that hides where it is from.
    if (c.req.method !== "GET" && c.req.method !== "HEAD" && c.req.header("origin") !== config.origin) return c.json({ error: "origin" }, 403);
    if (["/api/login", "/api/login/passkey", "/api/login/add", "/api/health"].includes(c.req.path)) return next();
    if (!auth.valid(getCookie(c, COOKIE))) return c.json({ error: "auth" }, 401);
    return next();
  });

  const agent = (c: Context<App>) => (c.req.header("user-agent") ?? "").slice(0, 500);
  const enter = (c: Context<App>, passkey: string) => { setCookie(c, COOKIE, auth.issue(agent(c), passkey), cookie); return c.json({ ok: true }); };
  /** Asked before a new way in is made, so a page left open is not enough for that. */
  const confirm = async (c: Context<App>, password: unknown) => {
    const who = `inside ${address(c)}`;
    if (auth.wait(who)) throw new Refusal(409, "wait");
    if (!(await auth.check(who, text(password, 500)))) throw new Refusal(400, "password");
  };

  app.post("/api/login", async (c) => {
    const who = address(c);
    const wait = auth.wait(who);
    if (wait) return c.json({ error: "wait", seconds: wait }, 429);
    const body = await c.req.json();
    if (!(await auth.check(who, text(body.password, 500)))) return c.json({ error: "password", seconds: auth.wait(who) }, 401);
    const step = await auth.next(text(body.invite ?? "", 100));
    return typeof step === "string" ? c.json({ error: step }, 403) : c.json(step);
  });
  app.post("/api/login/passkey", async (c) => {
    const { ticket, response } = await c.req.json();
    const passkey = await auth.signIn(text(ticket, 100), response);
    return passkey ? enter(c, passkey) : c.json({ error: "passkey" }, 401);
  });
  app.post("/api/login/add", async (c) => {
    const { ticket, response } = await c.req.json();
    const passkey = await auth.add(text(ticket, 100), response, agent(c), true);
    return passkey ? enter(c, passkey) : c.json({ error: "passkey" }, 401);
  });
  app.post("/api/logout", (c) => { auth.logout(getCookie(c, COOKIE)); deleteCookie(c, COOKIE, { path: "/", secure: config.secureCookie }); return c.json({ ok: true }); });

  app.get("/api/access", (c) => c.json(auth.access(getCookie(c, COOKIE))));
  app.post("/api/access/start", async (c) => { await confirm(c, (await c.req.json()).password); return c.json(await auth.startAdding()); });
  app.post("/api/access/add", async (c) => {
    const { ticket, response } = await c.req.json();
    if (!(await auth.add(text(ticket, 100), response, agent(c), false))) throw new Refusal(400, "passkey");
    return c.json({ ok: true });
  });
  app.delete("/api/access/passkeys/:id", (c) => { if (!auth.removeKey(c.req.param("id"))) throw new Refusal(409, "lastkey"); return c.json({ ok: true }); });
  app.post("/api/access/sign-out", (c) => { auth.signOutAll(); return c.json({ ok: true }); });
  app.post("/api/password", async (c) => {
    const body = await c.req.json();
    const next = text(body.next, 500);
    if (next.length < 10) throw new Refusal(400, "short");
    await confirm(c, body.current);
    const passkey = auth.passkeyOf(getCookie(c, COOKIE));
    await auth.setPassword(next);
    setCookie(c, COOKIE, auth.issue(agent(c), passkey), cookie);
    return c.json({ ok: true });
  });

  app.get("/api/state", (c) => c.json(manager.snapshot()));

  /** One stream per page: the lists, and the open chat's items from the revision the page already has. */
  app.get("/api/events", (c) => {
    const chat = c.req.query("chat");
    const asked = Number(c.req.header("last-event-id") ?? c.req.query("rev") ?? 0);
    let rev = Number.isSafeInteger(asked) && asked >= 0 ? asked : 0;
    if (chat) manager.needChat(uuid(chat));
    const token = getCookie(c, COOKIE);
    let close = () => {};
    const stream = new ReadableStream<Uint8Array>({
      start(ctl) {
        const enc = new TextEncoder();
        const send = (event: string, data: string, id?: number) => {
          // A page that stopped reading is dropped rather than buffered for ever; it resumes by revision.
          if ((ctl.desiredSize ?? 0) < -(64 << 20)) return close();
          ctl.enqueue(enc.encode(`${id === undefined ? "" : `id: ${id}\n`}event: ${event}\ndata: ${data}\n\n`));
        };
        const items = (id: string) => {
          if (id !== chat) return;
          const got = store.itemsAfter(chat, rev);
          if (!got.length && rev) return;
          rev = got.reduce((m, i) => Math.max(m, i.rev), rev);
          send("items", JSON.stringify(got), rev);
        };
        const snapshot = (s: string) => send("state", s);
        const beat = setInterval(() => { if (auth.valid(token)) ctl.enqueue(enc.encode(": \n\n")); else close(); }, 20_000);
        close = () => {
          close = () => {};
          clearInterval(beat);
          manager.off("items", items); manager.off("snapshot", snapshot);
          try { ctl.close(); } catch { /* the page went first */ }
        };
        manager.on("items", items); manager.on("snapshot", snapshot);
        send("state", JSON.stringify(manager.snapshot()));
        if (chat) items(chat);
      },
      cancel() { close(); },
    }, new ByteLengthQueuingStrategy({ highWaterMark: 1 << 20 }));
    return new Response(stream, { headers: { "Content-Type": "text/event-stream", "Cache-Control": "no-store", "X-Accel-Buffering": "no" } });
  });

  app.patch("/api/defaults", async (c) => { manager.setDefaults(await c.req.json()); return c.json({ ok: true }); });

  app.post("/api/update", async (c) => {
    const { answer } = await c.req.json();
    if (answer !== "later" && answer !== "skip") return c.json({ error: "input" }, 400);
    manager.updates.answer(answer);
    return c.json({ ok: true });
  });

  app.get("/api/folders", (c) => c.json(manager.folders()));
  app.post("/api/projects", async (c) => {
    const b = await c.req.json();
    return c.json({ id: await manager.createProject({ name: text(b.name ?? "", 200), url: text(b.url ?? "", 20_000), folder: text(b.folder ?? "", 255) }) });
  });
  app.patch("/api/projects/:id", async (c) => { manager.patchProject(uuid(c.req.param("id")), await c.req.json()); return c.json({ ok: true }); });
  app.delete("/api/projects/:id", (c) => { manager.removeProject(uuid(c.req.param("id"))); return c.json({ ok: true }); });
  app.post("/api/projects/:id/chats", async (c) => { const id = uuid((await c.req.json()).id); manager.createChat(uuid(c.req.param("id")), id); return c.json({ id }); });

  app.get("/api/projects/:id/files", (c) => {
    const files = listFolder(manager.needProject(uuid(c.req.param("id"))).path, c.req.query("path") ?? "");
    if (!files) throw new Refusal(404, "file");
    return c.json(files);
  });
  app.get("/api/projects/:id/file", (c) => {
    const real = inside(manager.needProject(uuid(c.req.param("id"))).path, c.req.query("path") ?? "");
    if (!real || !statSync(real).isFile()) throw new Refusal(404, "file");
    return sendFile(real, real.split(sep).pop()!, c.req.query("download") !== undefined);
  });

  app.patch("/api/chats/:id", async (c) => { manager.patchChat(uuid(c.req.param("id")), await c.req.json()); return c.json({ ok: true }); });
  app.get("/api/chats/:id/changes", async (c) => {
    const chat = manager.needChat(uuid(c.req.param("id")));
    const repo = c.req.query("repo");
    return c.json(await (repo === undefined ? manager.changes(chat.id) : manager.repoChanges(chat.id, repo)));
  });
  app.get("/api/docker", async (c) => c.json(await dockerUse()));
  app.post("/api/docker/clean", async (c) => {
    const { what } = await c.req.json();
    if (what !== "unused" && what !== "all") return c.json({ error: "input" }, 400);
    if (what === "all" && manager.anyActive()) throw new Refusal(409, "busy");
    const error = await cleanDocker(what);
    if (error) throw new Refusal(409, "docker", error);
    return c.json(await dockerUse());
  });
  app.post("/api/chats/:id/stop", async (c) => { await manager.stop(uuid(c.req.param("id"))); return c.json({ ok: true }); });
  app.post("/api/chats/:id/answer", async (c) => {
    const b = await c.req.json();
    await manager.answer(uuid(c.req.param("id")), text(b.question, 300), {
      ...(Array.isArray(b.answers) ? { answers: b.answers.map((a: unknown) => (Array.isArray(a) ? a : [a]).map((x) => text(x, 20_000))) } : {}),
      ...(b.option !== undefined ? { option: text(b.option, 2000) } : {}), ...(b.custom !== undefined ? { custom: text(b.custom, 5000) } : {}),
    });
    return c.json({ ok: true });
  });
  app.post("/api/chats/:id/messages", async (c) => {
    const chat = uuid(c.req.param("id"));
    manager.needChat(chat);
    const b = await c.req.json();
    const files = Array.isArray(b.attachments) ? b.attachments : [];
    if (files.length > MAX_FILES) throw new Refusal(400, "files");
    const attachments: Attachment[] = files.map((a: Attachment) => {
      const id = uuid(a.id), name = cleanName(a.name), size = fileSize(uploadPath(chat, id, name));
      if (size < 0) throw new Refusal(400, "attachment");
      return { id, name, size, type: text(a.type ?? "", 200) };
    });
    manager.post(chat, uuid(b.id), text(b.text, 4 << 20), attachments);
    return c.json({ ok: true });
  });
  app.post("/api/messages/:id/retry", async (c) => { const b = await c.req.json(); manager.retry(uuid(c.req.param("id")), b.choice ? text(b.choice, 40) : undefined); return c.json({ ok: true }); });
  app.post("/api/messages/:id/withdraw", async (c) => c.json({ withdrawn: await manager.withdraw(uuid(c.req.param("id"))) }));
  app.post("/api/messages/:id/takeover", async (c) => { await manager.takeOver(uuid(c.req.param("id"))); return c.json({ ok: true }); });

  app.put("/api/chats/:id/uploads/:name", async (c) => {
    const chat = uuid(c.req.param("id"));
    manager.needChat(chat);
    const name = cleanName(c.req.param("name"));
    const id = randomUUID();
    const path = uploadPath(chat, id, name);
    if (Number(c.req.header("content-length") ?? 0) > UPLOAD_LIMIT) throw new Refusal(400, "large");
    let size = 0;
    const count = new Transform({ transform(chunk: Buffer, _e, done) { size += chunk.length; done(size > UPLOAD_LIMIT ? new Refusal(400, "large") : null, chunk); } });
    try {
      await pipeline(c.req.raw.body ? Readable.fromWeb(c.req.raw.body as never) : Readable.from([]), count, createWriteStream(`${path}.part`, { mode: 0o600 }));
      await rename(`${path}.part`, path);
    } catch (e) { await rm(`${path}.part`, { force: true }); throw e; }
    return c.json({ id, name, size, type: c.req.header("content-type") ?? "" } satisfies Attachment);
  });
  app.get("/api/chats/:id/uploads/:file/:name", (c) => {
    const name = cleanName(c.req.param("name"));
    const path = uploadPath(uuid(c.req.param("id")), uuid(c.req.param("file")), name);
    if (fileSize(path) < 0) throw new Refusal(404, "file");
    return sendFile(path, name, c.req.query("download") !== undefined);
  });
  /**
   * A recording in, a line of JSON out: the words or why there are none. A long one takes a while, and an empty line now and then
   * keeps the connection from looking dead.
   */
  app.post("/api/dictation", bodyLimit({ maxSize: 20 << 20, onError: (c) => c.json({ error: "long" }, 413) }), async (c) => {
    const language = (c.req.query("language") ?? "auto") as DictationLanguage;
    if (!DICTATION_LANGUAGES.includes(language)) throw new Refusal(400, "input");
    if (!canDictate()) return c.json({ error: "nospeechkey" }, 503);
    const audio = new Uint8Array(await c.req.arrayBuffer());
    if (!audio.length) throw new Refusal(400, "recording");
    const gone = new AbortController();
    const stream = new ReadableStream<Uint8Array>({
      async start(ctl) {
        const enc = new TextEncoder(), send = (line: string) => { if (!gone.signal.aborted) ctl.enqueue(enc.encode(`${line}\n`)); };
        const beat = setInterval(() => send(""), 10_000);
        send("");
        send(JSON.stringify(await dictate(audio, language, gone.signal)));
        clearInterval(beat);
        if (!gone.signal.aborted) ctl.close();
      },
      cancel() { gone.abort(); },
    });
    return new Response(stream, { headers: { "Content-Type": "application/x-ndjson", "Cache-Control": "no-store", "X-Accel-Buffering": "no" } });
  });
  app.all("/api/*", (c) => c.json({ error: "not-found" }, 404));

  app.get("*", (c) => {
    const asked = normalize(decodeURIComponent(c.req.path)).replace(/^([/\\.])+/, "");
    const file = join(config.webRoot, asked);
    const real = asked && file.startsWith(config.webRoot + sep) && fileSize(file) >= 0 && statSync(file).isFile() ? file : null;
    if (!real && extname(asked)) return c.text("not found", 404);
    const path = real ?? join(config.webRoot, "index.html");
    return new Response(readFileSync(path), { headers: {
      "Content-Type": TYPES[extname(path)] ?? "application/octet-stream",
      "Cache-Control": asked.startsWith("assets/") ? "public, max-age=31536000, immutable" : "no-cache",
    } });
  });
  return app;
}

function cleanName(raw: string): string {
  const name = String(raw).normalize("NFC").replace(/[/\\\0-\x1f\x7f]/g, "_").replace(/^\.+/, "_");
  const ext = extname(name).slice(0, 12);
  return (name.length > 100 ? name.slice(0, 100 - ext.length) + ext : name) || "file";
}

/** A project's own page or script must never run as this app: it is shown as text, or downloaded. */
function sendFile(path: string, name: string, download: boolean): Response {
  const ext = extname(name).toLowerCase();
  const type = VIEWABLE.has(ext) ? TYPES[ext]! : "text/plain; charset=utf-8";
  return new Response(Readable.toWeb(createReadStream(path)) as ReadableStream, { headers: {
    "Content-Type": download ? "application/octet-stream" : type, "Content-Length": String(statSync(path).size), "Cache-Control": "private, no-cache",
    "Content-Disposition": `${download ? "attachment" : "inline"}; filename*=UTF-8''${encodeURIComponent(name).replace(/['()*]/g, (x) => `%${x.charCodeAt(0).toString(16)}`)}`,
    "Content-Security-Policy": "default-src 'none'; sandbox",
  } });
}
