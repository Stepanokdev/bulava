/**
 * What a chat may do with the person's other chats: see them, open one, write and stop. It is served on a Unix socket only, and
 * goes through the same Manager as the page, so whatever is done here appears there. All agents run as one user: the caller's id
 * says who acted, for the person to see, and proves nothing.
 */
import { lstatSync, chmodSync, rmSync } from "node:fs";
import { connect } from "node:net";
import { createAdaptorServer } from "@hono/node-server";
import { Hono } from "hono";
import { bodyLimit } from "hono/body-limit";
import { config } from "./config.ts";
import type { Store } from "./db.ts";
import { explain, text, uuid } from "./http.ts";
import { Refusal, type Manager, type Stopped } from "./manager.ts";
import { wantsPerson, type ChatView, type Item, type Snapshot, type Source } from "../shared/types.ts";

const CUT = 4000;
const TEXT_LIMIT = 4 << 20;

export function createAgentApp(store: Store, manager: Manager) {
  const app = new Hono<{ Variables: { me: Source } }>();
  app.onError(explain);
  app.use(bodyLimit({ maxSize: TEXT_LIMIT * 4, onError: (c) => c.json({ error: "large" }, 413) }));

  /** Only what the page shows: a project taken off the list keeps its chats, and work there would be seen by nobody. */
  const chatIn = (s: Snapshot, id: string): ChatView => { const c = s.chats.find((x) => x.id === uuid(id)); if (!c) throw new Refusal(404, "chat"); return c; };
  const projectIn = (s: Snapshot, id: string) => { const p = s.projects.find((x) => x.id === uuid(id)); if (!p) throw new Refusal(404, "project"); return p; };
  const other = (id: string, me: Source): string => { if (uuid(id) === me.chat) throw new Refusal(409, "self", "This is your own chat."); return uuid(id); };
  const at = (ms: number) => new Date(ms).toISOString();

  app.use(async (c, next) => {
    const chat = chatIn(manager.snapshot(), c.req.header("x-bulava-chat") ?? "");
    c.set("me", { chat: chat.id, title: chat.title });
    await next();
  });

  const view = (s: Snapshot, c: ChatView, me: Source) => {
    const holder = c.phase === "waitingTurn" ? s.chats.find((x) => x.id === c.waitingOn) : undefined;
    return {
      id: c.id, title: c.title || "New chat", project: { id: c.projectId, name: projectIn(s, c.projectId).name }, url: `${config.origin}/c/${c.id}`, phase: c.phase, updatedAt: at(c.updatedAt),
      ...(c.id === me.chat ? { you: true } : {}), ...(c.archived ? { archived: true } : {}),
      ...(c.phase === "limit" ? { limit: c.waitingOn, ...(c.until ? { until: at(c.until) } : {}) } : {}),
      ...(holder ? { waitingFor: { id: holder.id, title: holder.title } } : {}),
      ...(holder?.id === me.chat ? { note: "Your own chat holds this project's folder. This one starts only after your turn ends, so do not wait for it." }
        : wantsPerson(c.phase) ? { note: "Waits for the person, who answers on the page." } : {}),
    };
  };
  const message = (id: string) => { const m = store.item(id); if (m?.kind !== "user" || m.deleted) throw new Refusal(404, "message"); return m; };
  const delivery = ({ id, data: d }: Extract<Item, { kind: "user" }>) => ({ id, status: d.status, ...(d.error ? { error: d.error } : {}), ...(d.block ? { needsDecision: d.block.kind } : {}) });

  /** Tells what has become of the message, once it is known whether it goes now or waits for the folder. */
  const accepted = async (id: string, me: Source) => {
    for (let n = 0; n < 30 && message(id).data.status === "pending"; n++) await new Promise((r) => setTimeout(r, 100));
    const m = message(id);
    await manager.refresh(m.chatId);
    const s = manager.snapshot();
    return { message: delivery(m), chat: view(s, chatIn(s, m.chatId), me) };
  };

  app.get("/projects", (c) => {
    const s = manager.snapshot();
    return c.json(s.projects.map((p) => ({ id: p.id, name: p.name, path: p.path, state: p.state, chats: s.chats.filter((x) => x.projectId === p.id && !x.archived).length })));
  });

  app.get("/chats", (c) => {
    const s = manager.snapshot(), asked = c.req.query("project"), only = asked === undefined ? undefined : projectIn(s, asked).id;
    return c.json(s.chats.filter((x) => !x.archived && (!only || x.projectId === only)).map((x) => view(s, x, c.get("me"))));
  });

  app.get("/chats/:id", async (c) => {
    const id = chatIn(manager.snapshot(), c.req.param("id")).id, last = Math.min(200, Math.max(1, Number(c.req.query("last")) || 10)), full = c.req.query("full") !== undefined;
    await manager.refresh(id);
    const s = manager.snapshot(), short = (t: string) => (full || t.length <= CUT ? t : `${t.slice(0, CUT)}… (${t.length} characters in all: ask with --full)`);
    const items = store.itemsAfter(id, 0).flatMap((i): object[] => {
      const when = { at: at(i.at) };
      switch (i.kind) {
        case "user": return [{ ...when, by: i.data.from ?? "person", ...delivery(i), text: short(i.data.text), ...(i.data.attachments.length ? { files: i.data.attachments.map((a) => a.name) } : {}) }];
        case "text": return [{ ...when, by: "claude", text: short(i.data.text) }];
        case "question": return [{ ...when, question: i.data.headline, parts: i.data.parts, state: i.data.state, answer: i.data.answer }];
        case "review": return [{ ...when, by: "codex", verdict: i.data.verdict, findings: short(i.data.findings) }];
        case "event": return [{ ...when, event: i.data.code, by: i.data.from, result: i.data.result, text: i.data.text && short(i.data.text) }];
        default: return [];
      }
    });
    return c.json({ chat: view(s, chatIn(s, id), c.get("me")), earlier: Math.max(0, items.length - last), items: items.slice(-last) });
  });

  /** One id for the chat and its first message, so repeating a request that got no answer makes neither of them twice. */
  app.post("/projects/:id/chats", async (c) => {
    const b = await c.req.json(), id = uuid(b.id), words = text(b.text, TEXT_LIMIT), me = c.get("me");
    if (!words.trim()) throw new Refusal(400, "empty");
    manager.createChat(projectIn(manager.snapshot(), c.req.param("id")).id, other(id, me), false);
    manager.post(id, id, words, [], me);
    return c.json(await accepted(id, me));
  });

  app.post("/chats/:id/messages", async (c) => {
    const b = await c.req.json(), id = uuid(b.id), me = c.get("me");
    manager.post(chatIn(manager.snapshot(), other(c.req.param("id"), me)).id, id, text(b.text, TEXT_LIMIT), [], me);
    return c.json(await accepted(id, me));
  });

  /** A Stop repeated late must not end work begun since: one id stops once. */
  const stops = new Map<string, { chat: string; done: Promise<Stopped> }>();
  app.post("/chats/:id/stop", async (c) => {
    const me = c.get("me"), chat = chatIn(manager.snapshot(), other(c.req.param("id"), me)).id, id = uuid((await c.req.json()).id);
    const known = stops.get(id) ?? { chat, done: manager.stop(chat, me) };
    if (known.chat !== chat) throw new Refusal(409, "conflict");
    stops.set(id, known);
    const done = await known.done.catch((e) => { stops.delete(id); throw e; }); // one that failed may be tried again
    await manager.refresh(chat);
    const s = manager.snapshot();
    return c.json({ ...done, chat: view(s, chatIn(s, chat), me) });
  });

  app.all("*", (c) => c.json({ error: "not-found" }, 404));
  return app;
}

/** Whether someone answers there: a socket left by a crash refuses, and may be replaced. */
const answers = (path: string) => new Promise<boolean>((done) => {
  const s = connect(path, () => { s.destroy(); done(true); });
  s.on("error", () => done(false));
});

export async function listenForAgents(app: { fetch: (r: Request) => Response | Promise<Response> }, path: string) {
  const old = lstatSync(path, { throwIfNoEntry: false });
  if (old && !old.isSocket()) throw new Error(`${path} is not a socket`);
  if (old && (await answers(path))) throw new Error(`${path} is in use`);
  if (old) rmSync(path);
  const server = createAdaptorServer({ fetch: app.fetch });
  await new Promise<void>((done, failed) => { server.once("error", failed); server.listen(path, done); });
  chmodSync(path, 0o600);
  return server;
}
