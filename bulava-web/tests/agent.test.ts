// One chat manages the others: the real command, over the real socket, against the stand-in engine.
import { spawn } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";
import { afterAll, beforeAll, expect, it } from "vitest";
import { createAgentApp, listenForAgents } from "../server/agent.ts";
import { Auth } from "../server/auth.ts";
import { config } from "../server/config.ts";
import { Store } from "../server/db.ts";
import { createApp } from "../server/http.ts";
import { Manager } from "../server/manager.ts";
import type { Item } from "../shared/types.ts";

for (const dir of [config.privateDir, config.stateDir, config.sharedDir]) mkdirSync(dir, { recursive: true });
const store = new Store(config.privateDir), manager = new Manager(store), web = createApp(store, new Auth(config.privateDir, store), manager);
const agents = createAgentApp(store, manager);
let socket: Awaited<ReturnType<typeof listenForAgents>>, home = "", me = "";

const until = async <T>(f: () => T | undefined | false | null): Promise<T> => {
  for (let n = 0; n < 150; n++) { const v = f(); if (v) return v; await new Promise((r) => setTimeout(r, 50)); }
  throw new Error("timed out");
};
const state = (...p: string[]) => join(config.stateDir, ...p);
const flag = (name: string, on = true) => (on ? writeFileSync(state(name), "") : rmSync(state(name), { force: true }));
const project = (name: string) => manager.createProject({ name });
const user = (id: string) => store.item(id) as Extract<Item, { kind: "user" }>;
const arrives = (id: string, as = "delivered") => until(() => user(id)?.data.status === as);
const mine = (chat: string, text: string) => { const id = randomUUID(); manager.post(chat, id, text, []); return id; };
const opened = (p: string) => { const id = randomUUID(); manager.createChat(p, id); return id; };
const instance = (p: string) => state("instances", readdirSync(state("instances")).find((d) => readFileSync(state("instances", d, "project"), "utf8").trim() === store.project(p)!.path)!);
const stops = (chat: string) => store.itemsAfter(chat, 0).filter((i) => i.kind === "event" && i.data.code === "stopped").map((i) => (i as Extract<Item, { kind: "event" }>).data.from);
const interrupts = (p: string) => (existsSync(state("interrupts.log")) ? readFileSync(state("interrupts.log"), "utf8").split("\n").filter((l) => l === store.project(p)!.path).length : 0);
/** Runs the file the chat is told about, as an agent does. */
const run = (args: string[], input = "", as = me) => new Promise<{ code: number | null; out: any; err: string }>((done) => {
  const child = spawn(join(config.sharedDir, "chats", as, "bulava-chat"), args);
  let out = "", err = "";
  child.stdout.on("data", (d) => { out += d; }); child.stderr.on("data", (d) => { err += d; });
  child.on("close", (code) => { let json: unknown = out; try { json = JSON.parse(out); } catch { /* the usage */ } done({ code, out: json, err }); });
  child.stdin.end(input);
});

beforeAll(async () => {
  manager.start();
  socket = await listenForAgents(agents, config.agentSocket);
  home = await project("Home"); me = opened(home);
  await arrives(mine(me, "Manage the others"));
});
afterAll(() => { socket.close(); });

it("tells the agent about the command, short enough for the engine to pass on whole", async () => {
  const context = readFileSync(join(config.sharedDir, "chats", me, "context.md"), "utf8");
  expect(context).toContain(`${join(config.sharedDir, "chats", me, "bulava-chat")} projects | list`);
  expect(Buffer.byteLength(context)).toBeLessThan(6000);
  expect((await run(["--help"])).out).toContain("bulava-chat stop CHAT");
  expect((await run(["delete", "x"])).code).toBe(2);
});

it("opens a chat in another project, which appears by itself, signed and unread, and answers like any other", async () => {
  const p = await project("Elsewhere"), seen: string[] = [];
  const look = (s: string) => seen.push(s);
  manager.on("snapshot", look);
  const text = "Fix «it»\n$(touch /tmp/no) `id` 'two' \\ → ✓", r = await run(["create", p], text);
  manager.off("snapshot", look);
  expect(r.code).toBe(0);
  const id = r.out.chat.id as string;
  expect(r.out.chat).toMatchObject({ project: { id: p, name: "Elsewhere" }, url: `${config.origin}/c/${id}` });
  expect(seen.some((s) => JSON.parse(s).chats.some((c: { id: string }) => c.id === id))).toBe(true);
  await arrives(id);
  expect(readFileSync(state(`sent-${id}`), "utf8")).toBe(text);
  expect(user(id).data.from).toEqual({ chat: me, title: "Manage the others" });
  expect(manager.snapshot().chats.find((c) => c.id === id)!.unread).toBe(true);
  const shown = (await run(["show", id])).out;
  expect(shown.items[0]).toMatchObject({ by: { chat: me }, text, status: "delivered" });
  // The person goes on by hand, unsigned; and it is on the list.
  const own = mine(id, "And this");
  await arrives(own);
  expect(user(own).data.from).toBeUndefined();
  expect((await run(["list", p])).out.map((c: { id: string }) => c.id)).toEqual([id]);
  expect((await run(["projects"])).out.find((x: { id: string }) => x.id === p)).toMatchObject({ name: "Elsewhere", chats: 1 });
});

it("does a repeated request once, and refuses the same id with other words", async () => {
  const p = await project("Twice"), id = randomUUID(), message = randomUUID();
  await Promise.all([run(["create", p, "--id", id], "one"), run(["create", p, "--id", id], "one")]);
  for (const words of ["two", "two"]) expect((await run(["send", id, "--id", message], words)).code).toBe(0);
  await arrives(message);
  expect(store.userItems(id).map((m) => m.data.text)).toEqual(["one", "two"]);
  expect((await run(["send", id, "--id", message], "three")).out.error).toBe("conflict");
  expect((await run(["create", home, "--id", id], "one")).out.error).toBe("conflict");
  expect(store.chats(p)).toHaveLength(1);
});

it("leaves the person's unread reply unread", async () => {
  const c = opened(await project("Unread"));
  await arrives(mine(c, "one"));
  store.patchChat(c, { updated_at: 2000, seen_at: 1000 });
  await run(["send", c], "from the agent");
  expect(store.chat(c)!.seen_at).toBe(1000);
  mine(c, "read it");
  expect(store.chat(c)!.seen_at).toBeGreaterThan(1000);
});

it("says at once that a chat of its own project waits for it, and starts that one afterwards", async () => {
  const busy = join(instance(home), "pending", "1.json");
  writeFileSync(busy, JSON.stringify({ message_id: "other" }));
  const r = (await run(["create", home], "later")).out;
  expect(r).toMatchObject({ message: { status: "waiting" }, chat: { phase: "waitingTurn", waitingFor: { id: me } } });
  expect(r.chat.note).toContain("do not wait");
  const before = interrupts(home), gone = (await run(["create", home], "changed my mind")).out.chat.id;
  expect((await run(["stop", gone])).out).toMatchObject({ interrupted: false, cancelled: [gone], chat: { phase: "stopped" } });
  expect(interrupts(home)).toBe(before);
  rmSync(busy);
  await arrives(r.chat.id);
  await arrives(mine(me, "back to me"));
});

it("stops work once however often it is asked, and signs that", async () => {
  const p = await project("Stopping"), c = opened(p), id = randomUUID();
  await arrives(mine(c, "one"));
  const busy = join(instance(p), "pending", "1.json");
  writeFileSync(busy, JSON.stringify({ message_id: "other" }));
  expect((await run(["stop", c, "--id", id])).out.interrupted).toBe(true);
  expect((await run(["stop", c, "--id", id])).out.interrupted).toBe(true);
  expect(interrupts(p)).toBe(1);
  expect(stops(c)).toEqual([{ chat: me, title: "Manage the others" }]);
  rmSync(busy);
});

it("does not call a finished chat stopped", async () => {
  const p = await project("Finished"), c = opened(p);
  await arrives(mine(c, "one"));
  await until(() => manager.snapshot().chats.find((x) => x.id === c)!.phase === "done");
  expect((await run(["stop", c])).out).toMatchObject({ interrupted: false, cancelled: [], stopping: [], queued: [], chat: { phase: "done" } });
  expect([interrupts(p), stops(c)]).toEqual([0, []]);
});

it("stops a message whose session is still starting, and it never leaves", async () => {
  const p = await project("Starting");
  flag("opening-holds");
  const c = (await run(["create", p], "too early")).out.chat.id;
  await arrives(c, "sending");
  expect((await run(["stop", c])).out).toMatchObject({ cancelled: [c], chat: { phase: "stopped" } });
  flag("opening-holds", false);
  await until(() => existsSync(state("instances")) && readdirSync(state("instances")).some((d) => d.startsWith("starting-")));
  await new Promise((r) => setTimeout(r, 600));
  expect([user(c).data.status, existsSync(state(`sent-${c}`))]).toEqual(["failed", false]);
  expect((await run(["show", c])).out.chat.phase).toBe("stopped");
  expect(stops(c)).toHaveLength(1);
  await arrives(mine(c, "now go"));
});

it("stops what a message begins when Stop came while it was being typed", async () => {
  const p = await project("Typing"), c = opened(p);
  await arrives(mine(c, "one"));
  flag("typing-holds");
  const id = mine(c, "two");
  await until(() => existsSync(state(`sent-${id}`)));
  expect((await run(["stop", c])).out.stopping).toEqual([id]);
  expect(stops(c)).toEqual([]);
  flag("running"); flag("typing-holds", false);
  await until(() => stops(c).length);
  flag("running", false);
  expect(stops(c)).toEqual([{ chat: me, title: "Manage the others" }]);
  // The same while an earlier turn runs: both are stopped, and the chat says it once.
  flag("running"); flag("typing-holds");
  const more = mine(c, "and more"), so = interrupts(p);
  await until(() => existsSync(state(`sent-${more}`)));
  expect((await run(["stop", c])).out).toMatchObject({ interrupted: true, stopping: [more] });
  flag("typing-holds", false);
  await until(() => interrupts(p) === so + 2);
  await manager.tick();
  flag("running", false);
  expect(stops(c)).toHaveLength(2);
  // One the engine only put in line is taken out of it.
  flag("typing-holds"); flag("preparing");
  const queued = mine(c, "three");
  await until(() => existsSync(state(`sent-${queued}`)));
  await manager.stop(c);
  flag("typing-holds", false);
  await arrives(queued, "failed");
  flag("preparing", false);
  expect(user(queued).data.error).toBe("stopped");
});

it("knows a message the engine took back while preparing it, and can send it again", async () => {
  const p = await project("Preparing"), c = opened(p);
  flag("preparing");
  const id = mine(c, "prepare this");
  await arrives(id, "queued");
  await until(() => manager.snapshot().chats.find((x) => x.id === c)!.phase === "queued");
  expect((await run(["stop", c])).out).toMatchObject({ interrupted: true, cancelled: [id], queued: [], chat: { phase: "stopped" } });
  expect(user(id).data).toMatchObject({ status: "failed", error: "stopped" });
  expect(stops(c)).toEqual([{ chat: me, title: "Manage the others" }]);
  manager.retry(id);
  await arrives(id, "queued");
  expect(existsSync(join(instance(p), "pending", `${id}.json`))).toBe(true);
  // The person's own Stop does the same.
  await until(() => manager.snapshot().chats.find((x) => x.id === c)!.phase === "queued");
  await manager.stop(c);
  expect(user(id).data.status).toBe("failed");
  flag("preparing", false);
});

it("reaches nothing the person took off the list, nor itself", async () => {
  const p = await project("Hidden"), c = opened(p);
  await manager.tick();
  manager.removeProject(p);
  for (const args of [["create", p], ["send", c], ["stop", c], ["show", c], ["list", p]]) expect((await run(args, "x")).code, args[0]).toBe(1);
  expect(store.chats(p)).toHaveLength(1);
  expect(store.userItems(c)).toEqual([]);
  for (const args of [["send", me], ["stop", me]]) expect((await run(args, "x")).out.error).toBe("self");
  const empty = randomUUID();
  expect((await run(["create", home, "--id", empty], " \n")).out.error).toBe("empty");
  expect(store.chat(empty)).toBeUndefined();
});

it("offers the agent nothing else, and the network nothing of this", async () => {
  const ask = (path: string, method = "GET", chat = me) => agents.request(path, { method, headers: { "x-bulava-chat": chat }, ...(method === "GET" ? {} : { body: "{}" }) });
  for (const [method, path] of [["PATCH", "/defaults"], ["POST", "/projects"], ["DELETE", `/projects/${home}`], ["PATCH", `/chats/${me}`], ["GET", "/access"], ["POST", "/password"], ["GET", "/api/state"]] as const) expect((await ask(path, method)).status, path).toBe(404);
  expect((await ask("/projects", "GET", randomUUID())).status).toBe(404);
  expect((await ask("/projects", "GET", "")).status).toBe(400);
  const outside = await web.request(`/chats/${me}`, { headers: { "x-bulava-chat": me } }, {});
  expect(outside.headers.get("content-type") ?? "").not.toContain("json");
  expect((await web.request(`/api/chats/${me}/stop`, { method: "POST", headers: { "x-bulava-chat": me, origin: config.origin }, body: "{}" }, {})).status).toBe(401);
  expect(statSync(config.agentSocket).mode & 0o777).toBe(0o600);
});

it("replaces a socket left by a crash, never one in use or a file", async () => {
  await expect(listenForAgents(agents, config.agentSocket)).rejects.toThrow("in use");
  expect((await run(["projects"])).code).toBe(0);
  const dir = join(config.sharedDir, "s"), left = join(dir, "a"), file = join(dir, "b");
  mkdirSync(dir);
  const crash = spawn(process.execPath, ["-e", `require("net").createServer().listen(${JSON.stringify(left)},()=>process.kill(process.pid,"SIGKILL"))`]);
  await new Promise((r) => crash.on("close", r));
  expect(existsSync(left)).toBe(true);
  (await listenForAgents(agents, left)).close();
  writeFileSync(file, "keep");
  await expect(listenForAgents(agents, file)).rejects.toThrow("not a socket");
  expect(readFileSync(file, "utf8")).toBe("keep");
  // Nobody there: the agent learns the id to repeat with.
  const silent = createServer((s) => s.destroy());
  await new Promise<void>((r) => silent.listen(join(dir, "c"), r));
  const child = spawn(process.execPath, [config.agentCommand, join(dir, "c"), me, "send", me], { stdio: ["pipe", "pipe", "ignore"] });
  let out = ""; child.stdout.on("data", (d) => { out += d; }); child.stdin.end("x");
  expect(await new Promise((r) => child.on("close", r))).toBe(1);
  silent.close();
  const said = JSON.parse(out);
  expect(said.retry).toContain(said.id);
});
