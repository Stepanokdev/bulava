import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { appendFileSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { afterAll, beforeAll, expect, it, vi } from "vitest";
import { Auth } from "../server/auth.ts";
import { config } from "../server/config.ts";
import { Store } from "../server/db.ts";
import { formatOf, setSpeechKey, stopDictation } from "../server/dictation.ts";
import { run } from "../server/engine.ts";
import { createApp } from "../server/http.ts";
import { Manager } from "../server/manager.ts";
import { transcriptPath } from "../server/transcript.ts";
import { readRun } from "../shared/run.ts";
import type { Item, RunItem, Snapshot } from "../shared/types.ts";
import { standIn } from "./openai.ts";
import { accepted, checks, lines, prepared, reviewing, sentBack, type Row } from "./journal.ts";

mkdirSync(config.privateDir, { recursive: true });
mkdirSync(config.stateDir, { recursive: true });
const store = new Store(config.privateDir), auth = new Auth(config.privateDir, store), manager = new Manager(store);
const app = createApp(store, auth, manager);
let cookie = "";

const ask = async (method: string, path: string, body?: unknown, headers: Record<string, string> = {}) => app.request(`/api${path}`, {
  method, headers: { origin: config.origin, cookie, "content-type": "application/json", "x-forwarded-for": "10.0.0.1", ...headers }, ...(body === undefined ? {} : { body: JSON.stringify(body) }),
}, {});
const json = async (method: string, path: string, body?: unknown): Promise<any> => (await ask(method, path, body)).json();
const until = async <T>(f: () => T | undefined | false | null): Promise<T> => {
  for (let n = 0; n < 150; n++) { const v = f(); if (v) return v; await new Promise((r) => setTimeout(r, 100)); }
  throw new Error("timed out");
};
const state = (...p: string[]) => join(config.stateDir, ...p);
const flag = (name: string, on = true) => (on ? writeFileSync(state(name), "") : rmSync(state(name), { force: true }));
const project = async (name: string) => (await json("POST", "/projects", { name })).id as string;
const chat = async (p: string) => (await json("POST", `/projects/${p}/chats`, { id: randomUUID() })).id as string;
const send = async (c: string, text: string, id: string = randomUUID()) => {
  expect((await ask("POST", `/chats/${c}/messages`, { id, text, attachments: [] })).status).toBe(200);
  return id;
};
const status = (id: string) => (store.item(id) as Extract<Item, { kind: "user" }> | undefined)?.data.status;
const arrives = (id: string, as = "delivered") => until(() => status(id) === as);
const instance = (p: string) => {
  const path = store.project(p)!.path;
  return state("instances", readdirSync(state("instances")).find((d) => readFileSync(state("instances", d, "project"), "utf8").trim() === path)!);
};
const sent = (id: string) => readFileSync(state(`sent-${id}`), "utf8");
const timesSent = (id: string) => readFileSync(state("sends.log"), "utf8").split(id).length - 1;

beforeAll(async () => {
  await auth.setPassword("correct horse battery");
  manager.start();
  cookie = `__Host-bulava=${auth.issue("Test", null)}`;
});

it("lets nobody in without a session, the stream included", async () => {
  for (const path of ["/state", "/events", "/folders", `/chats/${randomUUID()}/changes`]) expect((await ask("GET", path, undefined, { cookie: "" })).status, path).toBe(401);
  expect((await ask("POST", "/projects", { name: "x" }, { cookie: "bulava=wrong" })).status).toBe(401);
});

it("takes changes only from its own page", async () => {
  expect((await ask("POST", "/projects", { name: "x" }, { origin: "https://evil.test" })).status).toBe(403);
  expect((await ask("POST", "/login", { password: "x" }, { origin: "" })).status).toBe(403);
});

it("opens nothing for the password alone, and adds a passkey without one only by a fresh link", async () => {
  const login = (body: object) => ask("POST", "/login", { password: "correct horse battery", ...body });
  const alone = await login({});
  expect([alone.status, (await alone.json()).error, alone.headers.get("set-cookie")]).toEqual([403, "nokey", null]);
  expect((await login({ invite: "made-up" })).status).toBe(403);
  const invite = auth.invite().split("=")[1]!;
  expect((await login({ invite, password: "wrong password" })).status).toBe(401);
  const step = await (await login({ invite })).json();
  expect(step).toMatchObject({ kind: "add", options: { rp: { id: "bulava.test" }, authenticatorSelection: { userVerification: "required" } } });
  const forged = await ask("POST", "/login/add", { ticket: step.ticket, response: { id: "x", rawId: "x", type: "public-key", response: {}, clientExtensionResults: {} } });
  expect([forged.status, forged.headers.get("set-cookie")]).toEqual([401, null]);
  // A ticket from a link is not good inside, and one from inside is not good without a session.
  const other = await (await login({ invite })).json(), inside = await json("POST", "/access/start", { password: "correct horse battery" });
  expect((await ask("POST", "/access/add", { ticket: other.ticket, response: {} })).status).toBe(400);
  expect((await ask("POST", "/login/add", { ticket: inside.ticket, response: {} })).status).toBe(401);
  expect((await ask("POST", "/access/start", { password: "not this one" })).status).toBe(400);
  store.run("UPDATE invites SET expires_at=1");
  expect((await (await login({ invite })).json()).error).toBe("invite");
  expect(auth.access(undefined).passkeys).toEqual([]);
  for (const path of ["/access", "/state"]) expect((await ask("GET", path, undefined, { cookie: "" })).status, path).toBe(401);
});

it("slows down guessing, whatever address the guesser claims", async () => {
  const guess = (n: number) => ask("POST", "/login", { password: "nope" }, { "x-forwarded-for": `1.1.1.${n}, 9.9.9.9` });
  await Promise.all(Array.from({ length: 8 }, (_, n) => guess(n)));
  expect((await ask("POST", "/login", { password: "correct horse battery" }, { "x-forwarded-for": "9.9.9.9" })).status).toBe(429);
});

it("delivers once, whole and unchanged", async () => {
  const c = await chat(await project("Delivery")), id = randomUUID();
  const text = "línea \"one\"\n$(touch /tmp/no) `id` 'two' \\ ñ → ✓\n-- end";
  await Promise.all([send(c, text, id), send(c, text, id), send(c, text, id)]);
  await arrives(id);
  expect(sent(id)).toBe(text);
  expect(timesSent(id)).toBe(1);
  expect((await ask("POST", `/chats/${c}/messages`, { id, text: "other", attachments: [] })).status).toBe(409);
});

it("refuses more files than a message can hold instead of dropping some", async () => {
  const c = await chat(await project("Many")), id = randomUUID();
  const a = await (await app.request(`/api/chats/${c}/uploads/a.txt`, { method: "PUT", headers: { origin: config.origin, cookie, "x-forwarded-for": "10.0.0.1" }, body: "x" }, {})).json();
  const post = (n: number) => ask("POST", `/chats/${c}/messages`, { id, text: "files", attachments: Array(n).fill(a) });
  const refused = await post(21);
  expect([refused.status, (await refused.json() as { error: string }).error]).toEqual([400, "files"]);
  expect(store.item(id)).toBeUndefined();
  expect((await post(20)).status).toBe(200);
  expect((store.item(id) as Extract<Item, { kind: "user" }>).data.attachments).toHaveLength(20);
});

it("sends a message too long for a command line through a file", async () => {
  const c = await chat(await project("Long")), text = `start ${"é".repeat(150_000)} end`;
  const id = await send(c, text);
  await arrives(id);
  expect(readFileSync(/^(\/\S+-message\.md)$/m.exec(sent(id))![1]!, "utf8")).toBe(text);
});

it("keeps a second chat waiting while the folder is busy, then gives it a session of its own", async () => {
  const p = await project("Queue"), a = await chat(p), b = await chat(p);
  await arrives(await send(a, "one"));
  const dir = instance(p), run = readFileSync(join(dir, "run-id"), "utf8");
  writeFileSync(join(dir, "pending", "1.json"), JSON.stringify({ message_id: "other" }));
  const second = await send(b, "two");
  await arrives(second, "waiting");
  await arrives(await send(a, "more")); // the running chat is not held up by the one in line
  expect(status(second)).toBe("waiting");
  rmSync(join(dir, "pending", "1.json"));
  await arrives(second);
  expect(readFileSync(join(instance(p), "run-id"), "utf8")).not.toBe(run);
  expect(store.chat(b)!.session_id).not.toBe(store.chat(a)!.session_id);
  const sid = store.chat(a)!.session_id;
  await arrives(await send(a, "three"));
  expect(store.chat(a)!.session_id).toBe(sid);
});

it("does not hand the folder over right after a delivery, and keeps the last words of a closing session", async () => {
  const p = await project("Handover"), a = await chat(p), b = await chat(p);
  await arrives(await send(a, "one"));
  const path = store.project(p)!.path, file = transcriptPath(config.claudeDir, path, store.chat(a)!.session_id!);
  mkdirSync(join(file, ".."), { recursive: true });
  writeFileSync(file, "");
  // The engine still says "done" about the turn before, though a message has only now reached the worker.
  const fresh = setInterval(() => writeFileSync(join(instance(p), "delivered", "late"), ""), 100);
  const second = await send(b, "two");
  await arrives(second, "waiting");
  await new Promise((r) => setTimeout(r, 1200));
  expect(status(second)).toBe("waiting");
  writeFileSync(state("last-words"), `${file}\n${JSON.stringify({ type: "assistant", uuid: "w1", timestamp: new Date().toISOString(), message: { content: [{ type: "text", text: "the last word" }] } })}\n`);
  clearInterval(fresh);
  await arrives(second);
  expect(store.itemsAfter(a, 0).flatMap((i) => (i.kind === "text" ? [i.data.text] : []))).toEqual(["the last word"]);
});

const recorded = (id: string) => (store.item(`run:${id}`) as Extract<Item, { kind: "run" }> | undefined)?.data;
const write = (p: string, rows: Row[]) => appendFileSync(join(instance(p), "run-events.jsonl"), lines(rows));
const has = (id: string, f: (r: RunItem) => boolean) => until(() => { const r = recorded(id); return r && f(r) && r; });

it("keeps the steps of each message apart, and after the engine has thrown its journal away", async () => {
  const p = await project("Steps"), a = await chat(p), b = await chat(p);
  flag("preparing");
  const one = await send(a, "one");
  await arrives(one, "queued");
  const t = Date.now();
  write(p, prepared(t, one));
  rmSync(join(instance(p), "pending", `${one}.json`));
  writeFileSync(join(instance(p), "delivered", one), "");
  await arrives(one);
  flag("preparing", false);
  write(p, [...checks(t + 100, one), reviewing(t + 110, one, 1), sentBack(t + 120, one, 1, 2), reviewing(t + 130, one, 2), ...accepted(t + 140, one)]);
  const first = await has(one, (r) => r.events.at(-1)?.stage === "run");
  expect(first).toMatchObject({ pipeline: "review-team", review: true });
  expect(first.direct).toBeUndefined();
  await has(one, (r) => r.endedAt !== undefined);

  // A message with no preparation: the engine goes on naming the one before it.
  await ask("PATCH", `/chats/${a}`, { run: { review: false } });
  const two = await send(a, "two");
  await arrives(two);
  const kept = structuredClone(recorded(one)!);
  const later = Date.now() + 50;
  write(p, checks(later, one));
  const second = await has(two, (r) => r.events.length === 4);
  expect(second).toMatchObject({ direct: true, review: false });
  expect(recorded(one)).toEqual(kept);

  // Another chat takes the folder, and the engine clears it.
  const third = await send(b, "three");
  await arrives(third);
  await new Promise((r) => setTimeout(r, 400));
  expect(recorded(one)).toEqual(kept);
  expect(recorded(two)!.events).toEqual(second.events);
  expect(recorded(third)!.events).toEqual([]);
  expect(store.itemsAfter(b, 0).filter((i) => i.kind === "run").map((i) => i.id)).toEqual([`run:${third}`]);
  // The same from the file, as after a restart of this service.
  const again = new Store(config.privateDir);
  expect(readRun(again.runItems(a)[0]!.data, "done").rounds.map((r) => r.state)).toEqual(["returned", "approved"]);
  again.db.close();
});

it("does not go back to a question the person has written after, and keeps one that still stands", async () => {
  const p = await project("Answered"), c = await chat(p);
  await arrives(await send(c, "one"));
  const at = (...f: string[]) => join(instance(p), ...f), phase = async () => ((await json("GET", "/state")) as Snapshot).chats.find((x) => x.id === c)!.phase;
  const becomes = async (want: string) => { for (let n = 0; n < 60 && (await phase()) !== want; n++) await new Promise((r) => setTimeout(r, 100)); expect(await phase()).toBe(want); };
  const review = (ts: string, state: string, findings: string) => { mkdirSync(at("reports"), { recursive: true }); writeFileSync(at("reports", "review.json"), JSON.stringify({ ts, verdict: "N/A", state, round: 1, disposition: "needs-user", reviewer: "codex", findings })); };
  rmSync(at("done"));
  writeFileSync(at("outcome.json"), JSON.stringify({ result: "needs_input", summary: "Which one?" }));
  review("2026-12-29 10:00:00", "COMPLETE", "worker declared: needs_input");
  await becomes("needsReview"); // declared, before the engine has written anything else

  // The engine lets go of its own mark when a message comes, and leaves the declaration where it is.
  await arrives(await send(c, "the first one"));
  writeFileSync(at("last-activity"), "");
  await new Promise((r) => setTimeout(r, 1500)); // longer than settleMs
  expect(await phase()).not.toBe("needsReview");
  writeFileSync(at("done"), "needs-user"); // asked, and Claude stopped without a new word
  await becomes("needsReview");

  // A later stop by the reviewer stands beside the older question with its own reason.
  review("2026-12-29 10:05:00", "BLOCKED", "STATE: BLOCKED\nVERDICT: N/A\nNo access to the staging server.");
  const cards = await until(() => { const r = store.itemsAfter(c, 0).flatMap((i) => (i.kind === "review" ? [i.data] : [])); return r.length === 2 && r; });
  expect(cards.map((r) => [r.state, r.findings])).toEqual([["COMPLETE", "worker declared: needs_input"], ["BLOCKED", "No access to the staging server."]]);
});

it("keeps no steps for a message that never left", async () => {
  const p = await project("No steps"), c = await chat(p);
  await arrives(await send(c, "one"));
  flag("uncertain");
  const id = await send(c, "two");
  await arrives(id, "uncertain");
  flag("uncertain", false);
  expect(recorded(id)).toBeDefined();
  expect((await json("POST", `/messages/${id}/withdraw`, {})).withdrawn).toBe(true);
  expect(store.runItems(c).some((i) => i.id === `run:${id}`)).toBe(false);
});

it("asks about unsaved work and starts with the answer", async () => {
  flag("dirty");
  const c = await chat(await project("Dirty")), id = await send(c, "task");
  await arrives(id, "blocked");
  expect((await ask("POST", `/messages/${id}/retry`, { choice: "no" })).status).toBe(400);
  await ask("POST", `/messages/${id}/retry`, { choice: "keep" });
  await arrives(id);
  flag("dirty", false);
});

it("says when a start failed, and sends again on request", async () => {
  flag("refuse");
  const c = await chat(await project("Refusal")), id = await send(c, "task");
  await arrives(id, "failed");
  flag("refuse", false);
  await ask("POST", `/messages/${id}/retry`, {});
  await arrives(id);
});

it("does not resend by itself what may have arrived", async () => {
  const c = await chat(await project("Unclear"));
  await arrives(await send(c, "one"));
  flag("uncertain");
  const id = await send(c, "two");
  await arrives(id, "uncertain");
  flag("uncertain", false);
  await new Promise((r) => setTimeout(r, 500));
  expect(timesSent(id)).toBe(1);
});

it("applies new settings by restarting the same conversation, for that project only", async () => {
  const p = await project("Model"), c = await chat(p);
  await arrives(await send(c, "one"));
  const sid = store.chat(c)!.session_id;
  await ask("PATCH", `/projects/${p}`, { run: { claudeModel: "opus", claudeEffort: "high; rm -rf /" } });
  const s = (await json("GET", "/state")) as Snapshot;
  expect(s.projects.find((x) => x.id === p)!.run).toEqual({ claudeModel: "opus" });
  expect(s.projects.filter((x) => x.run.claudeModel)).toHaveLength(1);
  await arrives(await send(c, "two"));
  expect(readFileSync(state("calls.log"), "utf8")).toContain(`resume ${store.project(p)!.path} ${sid}`);
});

it("tells the engine the level that is shown, and restarts when a name begins to mean a newer model", async () => {
  const p = await project("Levels"), c = await chat(p), started = () => readFileSync(state(`run-${store.project(p)!.path.split("/").pop()}`), "utf8").trim();
  const go = async (run: object) => { await ask("PATCH", `/chats/${c}`, { run }); await arrives(await send(c, "go")); return started(); };
  expect(await go({})).toBe("[] [medium] [] [medium]");
  expect(await go({ claudeModel: "claude-opus-5" })).toBe("[claude-opus-5] [xhigh] [] [medium]");
  expect(await go({ claudeModel: "claude-opus-4-6", claudeEffort: "xhigh" })).toBe("[claude-opus-4-6] [high] [] [medium]");
  expect(await go({ claudeModel: "claude-haiku-4-5-20251001", claudeEffort: "max", codexModel: "gpt-6.3-astra" })).toBe("[claude-haiku-4-5-20251001] [none] [gpt-6.3-astra] [low]");
  await go({ claudeModel: "opus", claudeEffort: "" });
  const pending = async () => ((await json("GET", "/state")) as Snapshot).chats.find((x) => x.id === c)!.settingsPending;
  expect(await pending()).toBe(false);
  const file = join(config.claudeDir, "cache/model-catalog/account-cc.json"), before = readFileSync(file, "utf8");
  writeFileSync(file, before.replaceAll("claude-opus-5-6", "claude-opus-5-7").replaceAll("Opus 5.6", "Opus 5.7"));
  (manager as unknown as { readClaudeModels(): void }).readClaudeModels();
  expect(await pending()).toBe(true);
  writeFileSync(file, before);
  (manager as unknown as { readClaudeModels(): void }).readClaudeModels();
  expect(await pending()).toBe(false);
});

it("sends each message in the mode chosen for it", async () => {
  const p = await project("Modes"), c = await chat(p), mode = (id: string) => readFileSync(state(`mode-${id}`), "utf8").trim();
  const go = async (text: string) => { const id = await send(c, text); await arrives(id); return mode(id); };
  expect(await go("one")).toBe("review-team adaptive_peer");
  const run = store.chat(c)!.run_id;
  await ask("PATCH", `/projects/${p}`, { run: { pipeline: "adaptive-peer" } });
  expect(await go("two")).toBe("adaptive-peer adaptive_peer");
  expect(store.chat(c)!.run_id).toBe(run); // who reviews is decided per message, so the session goes on
  await ask("PATCH", `/chats/${c}`, { run: { pipeline: "plain" } });
  expect(await go("three")).toBe("plain legacy");
  await ask("PATCH", `/chats/${c}`, { run: { pipeline: "--evil" } });
  expect(((await json("GET", "/state")) as Snapshot).chats.find((x) => x.id === c)!.run).toEqual({ pipeline: "plain" });
});

it("keeps what was chosen before there were three modes", async () => {
  const off = await project("Was off"), on = await project("Was on");
  store.run("UPDATE projects SET run=? WHERE id=?", '{"planning":false,"claudeModel":"opus"}', off);
  store.run("UPDATE projects SET run=? WHERE id=?", '{"planning":true}', on);
  store.setSetting("run", { claudeModel: "", claudeEffort: "", codexModel: "", codexEffort: "", review: false, planning: false });
  const s = (await json("GET", "/state")) as Snapshot, run = (id: string) => s.projects.find((x) => x.id === id)!.run;
  expect(run(off)).toEqual({ pipeline: "plain", claudeModel: "opus" });
  expect(run(on)).toEqual({ pipeline: "review-team" });
  expect(s.defaults).toMatchObject({ pipeline: "plain", review: false });
  store.run("DELETE FROM settings WHERE key='run'");
});

it("shows files of the project and nothing outside it", async () => {
  const p = await project("Files"), root = store.project(p)!.path;
  symlinkSync("/etc", join(root, "leak"));
  writeFileSync(join(root, "page.html"), "<script>1</script>");
  const get = (path: string) => ask("GET", `/projects/${p}/file?path=${encodeURIComponent(path)}`);
  for (const bad of ["../../private/password.json", "/etc/passwd", "leak/passwd", ".git/config", "a\0b"]) expect((await get(bad)).status, bad).toBe(404);
  expect((await json("GET", `/projects/${p}/files`)).map((f: { name: string }) => f.name)).toEqual([".gitignore", "page.html", "README.md"]);
  const page = await get("page.html");
  expect(page.headers.get("content-type")).toContain("text/plain");
  expect(page.headers.get("content-security-policy")).toContain("sandbox");
});

it("shows what changed, new files included", async () => {
  const p = await project("Diff"), c = await chat(p);
  await arrives(await send(c, "one"));
  writeFileSync(join(store.project(p)!.path, "résumé.txt"), "one\ntwo\n");
  await until(() => store.chat(c)!.base_sha);
  const got = await json("GET", `/chats/${c}/changes`);
  expect(got.files).toEqual([{ path: "résumé.txt", added: 2, removed: 0, status: "A" }]);
  expect(got.diff).toContain("+two");
});

it("shows each repository inside the project by itself, from where it stood when the session began", async () => {
  const p = await project("Group"), c = await chat(p), root = store.project(p)!.path;
  const sh = (script: string) => execFileSync("bash", ["-ec", script], { cwd: root, encoding: "utf8" }).trim();
  const made = (name: string) => sh(`mkdir -p ${name}; cd ${name}; git init -q -b main; echo a > a.txt; git add -A; git commit -qm start`);
  made("edx"); made("group/mfe");
  expect((await json("GET", `/chats/${c}/changes`)).repos).toEqual([]); // nothing to compare with before the first message
  await arrives(await send(c, "one"));
  sh("echo b >> edx/a.txt; git -C edx commit -qam work; echo note > note.md");
  const got = await json("GET", `/chats/${c}/changes`);
  expect(got.files.map((f: { path: string }) => f.path)).toEqual(["note.md"]);
  expect(got.repos).toEqual([{ path: "edx", branch: "main", files: 1, added: 1, removed: 0, commits: 1 }, { path: "group/mfe", branch: "main", files: 0, added: 0, removed: 0, commits: 0 }]);
  const one = await json("GET", `/chats/${c}/changes?repo=edx`);
  expect([one.commits.map((x: { subject: string }) => x.subject), one.diff.includes("+b"), one.repos]).toEqual([["work"], true, undefined]);
  for (const bad of ["", "..", "nothing", "../group", "edx/.git"]) expect((await ask("GET", `/chats/${c}/changes?repo=${encodeURIComponent(bad)}`)).status, bad).toBe(404);
  // The next session starts from what the last one left.
  const d = await chat(p);
  await arrives(await send(d, "two"));
  expect((await json("GET", `/chats/${d}/changes`)).repos.every((r: { commits: number }) => r.commits === 0)).toBe(true);
  expect(readFileSync(join(config.sharedDir, "chats", d, "context.md"), "utf8")).toMatch(/several git repositories[\s\S]*add-check[\s\S]*Docker is available/);
});

it("does not take a clone seen half way for work of the agent", async () => {
  const p = await project("Cloning late"), c = await chat(p), root = store.project(p)!.path;
  const sh = (script: string) => execFileSync("bash", ["-ec", script], { cwd: root, encoding: "utf8" });
  // As git leaves them: one while the session opens, one while the work goes on. No commit in either yet.
  sh("git init -q -b main early");
  await arrives(await send(c, "one"));
  sh("git init -q -b main late");
  expect((await json("GET", `/chats/${c}/changes`)).repos.map((r: { path: string }) => r.path)).toEqual(["early", "late"]);
  expect(JSON.parse(store.chat(c)!.repo_bases)).toEqual({});
  // The download ends.
  const remote = join(config.sharedDir, "late-remote");
  sh(`git init -q -b main ${remote}; cd ${remote}; seq 90 > history.txt; git add -A; git commit -qm history`);
  for (const r of ["early", "late"]) sh(`cd ${r}; git remote add origin ${remote}; git fetch -q; git reset -q --hard origin/main`);
  const counts = async () => (await json("GET", `/chats/${c}/changes`)).repos.map((r: { files: number; commits: number }) => [r.files, r.commits]);
  expect(await counts()).toEqual([[0, 0], [0, 0]]);
  // Work after that counts, and still does once it is pushed.
  sh("cd late; git switch -qc mine; echo x > x.txt; git add -A; git commit -qm mine; git push -q origin mine 2>/dev/null");
  expect(await counts()).toEqual([[0, 0], [1, 1]]);
});

it("starts a project from several repositories, and says which of them did not come", async () => {
  // Addresses that git itself leads to folders here, so nothing leaves this machine.
  const made = join(config.sharedDir, "remotes");
  for (const r of ["a/tool", "b/tool", "c/site"]) execFileSync("bash", ["-ec", `mkdir -p ${made}/${r}; cd ${made}/${r}; git init -q -b main; echo ${r} > name; git add -A; git commit -qm start`]);
  Object.assign(process.env, { GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: `url.${made}/.insteadOf`, GIT_CONFIG_VALUE_0: "https://git.test/" });
  const urls = (...names: string[]) => names.map((n) => `https://git.test/${n}`).join("\n");
  const settled = (id: string) => until(() => { const x = store.project(id); return x?.state !== "cloning" && x; });
  expect((await json("POST", "/projects", { url: urls("a/tool", "c/site") })).error).toBe("name");
  expect((await json("POST", "/projects", { name: "Bad", url: `${urls("a/tool")} /etc` })).error).toBe("url");
  const some = await settled((await json("POST", "/projects", { name: "Some", url: urls("a/tool", "b/tool", "c/site", "gone") })).id);
  expect([some.state, some.error?.startsWith("gone: ")]).toEqual(["ready", true]);
  expect(["tool", "tool-2", "site"].map((d) => readFileSync(join(some.path, d, "name"), "utf8").trim())).toEqual(["a/tool", "b/tool", "c/site"]);
  await chat(some.id);
  expect(store.project(some.id)!.error).toBeNull();
  const none = await settled((await json("POST", "/projects", { name: "None", url: urls("x", "y") })).id);
  expect([none.state, none.error?.split("\n").length, existsSync(none.path)]).toEqual(["failed", 2, false]);
  for (const k of ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"]) delete process.env[k];
});

it("throws away what the agents left in their Docker, and only there", async () => {
  const log = () => readFileSync(state("docker.log"), "utf8").trim().split("\n");
  expect(await json("GET", "/docker")).toEqual({ running: 1, kinds: { containers: { count: 3, size: "120MB" }, images: { count: 12, size: "6.4GB" }, volumes: { count: 2, size: "320MB" }, cache: { count: 18, size: "3GB" } } });
  expect((await ask("POST", "/docker/clean", { what: "volumes" })).status).toBe(400);
  expect((await json("POST", "/docker/clean", { what: "unused" })).kinds.volumes.count).toBe(2);
  expect(log().some((l) => /volume|rm -f/.test(l))).toBe(false);
  await until(() => !manager.anyActive());
  expect((await json("POST", "/docker/clean", { what: "all" })).kinds.volumes.count).toBe(0);
  expect(log().some((l) => l.endsWith("rm -f aaa111 bbb222"))).toBe(true);
  expect(log().every((l) => l.startsWith("unix:///run/user/999/docker.sock "))).toBe(true);
  flag("docker-stuck");
  expect(await json("POST", "/docker/clean", { what: "unused" })).toMatchObject({ error: "docker", message: "Error: image is in use" });
  flag("docker-stuck", false); flag("docker-off");
  expect(await json("GET", "/docker")).toBeNull();
  for (const f of ["docker-off", "docker-empty", "docker-unused-gone"]) flag(f, false);
});

it("does not empty Docker under a working agent", async () => {
  const c = await chat(await project("Uses Docker"));
  await arrives(await send(c, "one"));
  await until(() => !manager.anyActive());
  const p = store.chat(c)!.project_id;
  rmSync(join(instance(p), "done")); writeFileSync(join(instance(p), "review-active"), "");
  await until(() => manager.anyActive());
  expect(await json("POST", "/docker/clean", { what: "all" })).toMatchObject({ error: "busy" });
  rmSync(join(instance(p), "review-active")); writeFileSync(join(instance(p), "done"), "passed");
});

it("resumes a stream from the revision a page already has", async () => {
  const c = await chat(await project("Stream")), id = await send(c, "one");
  await arrives(id);
  await has(id, (r) => r.endedAt !== undefined); // the last thing written about a message
  const read = async (rev: number) => {
    const reader = (await ask("GET", `/events?chat=${c}&rev=${rev}`)).body!.getReader();
    let text = "";
    for (;;) {
      const x = await Promise.race([reader.read(), new Promise<null>((r) => setTimeout(() => r(null), 400))]);
      if (!x || x.done) break;
      text += new TextDecoder().decode(x.value);
    }
    void reader.cancel();
    return text;
  };
  const all = await read(0), rev = Number(/id: (\d+)\nevent: items/.exec(all)![1]);
  expect(all).toContain(id);
  expect(await read(rev)).not.toContain("event: items");
});

it("takes a project off the list without touching its folder, and brings it back with its chats", async () => {
  // A Cyrillic name on purpose: it must become a readable Latin folder.
  const p = await project("Архив"), c = await chat(p), path = store.project(p)!.path;
  await ask("DELETE", `/projects/${p}`);
  expect(existsSync(path)).toBe(true);
  expect(((await json("GET", "/state")) as Snapshot).chats.some((x) => x.id === c)).toBe(false);
  expect(await json("GET", "/folders")).toContain("arhiv");
  expect((await json("POST", "/projects", { folder: "arhiv" })).id).toBe(p);
});

const openai = await standIn();
afterAll(() => openai.close());
/** A real recording at the bitrate the page asks for, as ffmpeg makes it from this source. An MP4 made so has its index at the end. */
const record = (format: string, source: string) => {
  const file = state(`recording.${format}`);
  execFileSync("ffmpeg", ["-v", "error", "-y", "-f", "lavfi", "-i", source, ...(format === "mp4" ? [] : ["-c:a", "libopus"]), "-b:a", "48k", file]);
  return new Uint8Array(readFileSync(file));
};
const tone = record("webm", "sine=duration=1"), sound = () => tone;
const speak = (body: BodyInit = sound(), query = "", headers: Record<string, string> = {}) => app.request(`/api/dictation${query}`, { method: "POST", headers: { origin: config.origin, cookie, "content-type": "audio/webm", ...headers }, body }, {});
const heard = async (r: Response | Promise<Response>) => (await (await r).text()).split("\n").filter(Boolean).map((l) => JSON.parse(l));

it("writes down a recording only for its owner, with a key, and only one that is a recording of a sane size", async () => {
  config.openaiUrl = openai.url;
  const without = await speak();
  expect([without.status, (await without.json()).error]).toEqual([503, "nospeechkey"]);
  expect(() => setSpeechKey("two\nlines")).toThrow();
  setSpeechKey("sk-first");
  expect(statSync(join(config.privateDir, "openai-key")).mode & 0o777).toBe(0o600);
  expect((await speak(sound(), "", { cookie: "" })).status).toBe(401);
  expect((await speak(sound(), "", { origin: "https://evil.test" })).status).toBe(403);
  expect((await speak(sound(), "?language=de")).status).toBe(400);
  expect((await speak("")).status).toBe(400);
  expect((await speak(new Uint8Array((20 << 20) + 1))).status).toBe(413);
  expect(await heard(speak("not a recording"))).toEqual([{ error: "recording" }]);
  expect(await heard(speak("OggS and nothing more"))).toEqual([{ error: "recording" }]);
  const long = record("webm", "sine=duration=330");
  expect(long.length).toBeLessThan(5 << 20); // far under the limit of size
  expect(await heard(speak(long))).toEqual([{ error: "long" }]);
  for (const format of ["webm", "ogg", "mp4"]) expect(await heard(speak(record(format, "anullsrc=duration=1")))).toEqual([{ text: "" }]);
  expect(openai.calls).toHaveLength(0);
});

it("asks OpenAI once, with the whole recording under its real format, and gives its words", async () => {
  // The type the page names is not trusted: it may be empty or wrong.
  for (const [format, seconds] of [["webm", 310], ["ogg", 2], ["mp4", 2]] as const) {
    const before = openai.calls.length, audio = record(format, `sine=duration=${seconds}`);
    expect(await heard(speak(audio, "?language=uk", { "content-type": "application/octet-stream" }))).toEqual([{ text: "Press the red button." }]);
    expect(openai.calls.slice(before)).toEqual([{
      path: "POST /v1/audio/transcriptions", key: "Bearer sk-first", model: "gpt-transcribe", languages: ["uk"], fields: ["file", "languages[]", "model"],
      name: `recording.${format}`, type: `audio/${format}`, audio: Buffer.from(audio), dropped: false,
    }]);
  }
  expect(formatOf(new Uint8Array())).toBeUndefined();
  setSpeechKey("sk-second"); // used at once, with no restart
  await heard(speak());
  expect(openai.calls.at(-1)).toMatchObject({ key: "Bearer sk-second", languages: ["uk", "ru", "en"] });
  const before = openai.calls.length;
  // However quiet, it is sent: the second one never gets above 2 of 32767.
  for (const volume of [0.01, 0.0005]) await heard(speak(record("mp4", `sine=duration=1,volume=${volume}:precision=float`)));
  expect(openai.calls).toHaveLength(before + 2);
  openai.says = " \n";
  expect(await heard(speak())).toEqual([{ text: "" }]);
  openai.says = "Press the red button.";
});

it("says why there are no words, asks no second time, and logs neither the key nor what OpenAI wrote", async () => {
  const log = vi.spyOn(console, "error").mockImplementation(() => {});
  const body = (code: string | null, type = "x") => JSON.stringify({ error: { code, type, message: "secret sk-second" } });
  for (const [fails, error] of [
    [{ status: 401, body: body("invalid_api_key") }, "speechkey"], [{ status: 403, body: body(null) }, "speechkey"], [{ status: 404, body: body("model_not_found") }, "speechkey"],
    [{ status: 429, body: body("credit_balance_exhausted", "insufficient_quota") }, "speechquota"], [{ status: 429, body: body("project_spend_limit_exceeded") }, "speechquota"],
    [{ status: 429, body: body("rate_limit_exceeded") }, "speechbusy"], [{ status: 503, body: "<html>secret" }, "speechbusy"], ["drop", "speechbusy"],
    [{ status: 400, body: body("invalid_value") }, "speech"], [{ status: 200, body: "{\"te" }, "speech"], [{ status: 200, body: "{}" }, "speech"],
  ] as const) {
    const before = openai.calls.length;
    openai.fails = fails;
    expect(await heard(speak()), JSON.stringify(fails)).toEqual([{ error }]);
    expect(openai.calls.length, JSON.stringify(fails)).toBe(before + 1);
  }
  openai.fails = null;
  expect(log).toHaveBeenCalledTimes(11);
  expect(log.mock.calls.join("\n")).not.toMatch(/secret|sk-/);
  log.mockRestore();
});

it("keeps the OpenAI key from everything it starts", async () => {
  const { out } = await run("env", []);
  expect(out).toContain("PATH=");
  expect(out).not.toContain("sk-second");
});

it("hangs up on OpenAI when nobody waits for the words, and when the service stops", async () => {
  openai.holds = true;
  const before = openai.calls.length, given = (await speak()).body!, other = heard(speak());
  await until(() => openai.calls.length === before + 2);
  await given.cancel();
  await until(() => openai.calls.slice(before).filter((c) => c.dropped).length === 1);
  const log = vi.spyOn(console, "error").mockImplementation(() => {});
  stopDictation(); // for good: no dictation after this one
  expect(await other).toEqual([{ error: "speechbusy" }]);
  await until(() => openai.calls.slice(before).every((c) => c.dropped));
  openai.holds = false;
  log.mockRestore();
});
