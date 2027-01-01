// The built page in a real browser, against the stand-in engine.
import { appendFileSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { createServer as createWeb } from "node:http";
import { createServer, type AddressInfo } from "node:net";
import { join } from "node:path";
import { serve } from "@hono/node-server";
import { chromium, type Browser, type Page } from "@playwright/test";
import { afterAll, beforeAll, beforeEach, expect, it } from "vitest";
import { build } from "vite";
import { standIn } from "./openai.ts";
import { accepted, checks, lines, prepared, reviewing, row as line, sentBack, type Row } from "./journal.ts";

let agents: ReturnType<typeof import("../server/agent.ts").createAgentApp>;
let updates: import("../server/updates.ts").Updates, settings: typeof import("../server/config.ts").config;
let browser: Browser, page: Page, base = "", state = "", close = () => {}, cut = () => {};
let access: import("../server/auth.ts").Auth, device: import("@playwright/test").CDPSession, plugged = "";
/** A new authenticator in place of the old one, as on another device. `present`: whether a person confirms. */
const plug = async (present = true) => {
  if (plugged) await device.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId: plugged });
  plugged = (await device.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: present, automaticPresenceSimulation: true } })).authenticatorId;
};
const openai = await standIn();
const errors: string[] = [];
const files = (n: number) => Array.from({ length: n }, (_, i) => ({ name: `f${i + 1}.txt`, mimeType: "text/plain", buffer: Buffer.from(`${i + 1}`) }));
const field = () => page.getByRole("textbox", { name: "Message" });
const chips = () => page.locator(".composer .chip");
const row = (title: string) => page.locator(".row.chat", { hasText: title });
const project = async (name: string) => {
  await page.goto(base);
  await page.getByLabel("New project").first().click();
  await page.getByLabel("Name").fill(name);
  await page.getByRole("dialog").getByRole("button", { name: "Create project" }).click();
  await field().waitFor();
};
const newChat = async (name: string) => { await page.locator(".row", { hasText: name }).first().hover(); await page.getByRole("button", { name: `New chat in ${name}` }).click(); };
const send = async (text: string) => { await field().fill(text); await field().press("Enter"); await page.locator(".mine", { hasText: text }).waitFor(); };
/** Pictures to look at, only when asked for: SHOTS=<folder>. */
const shot = async (name: string) => { if (process.env.SHOTS) await page.screenshot({ path: join(process.env.SHOTS, `${name}.png`) }); };
const drop = (name: string) => page.evaluate((n) => {
  const data = new DataTransfer();
  data.items.add(new File(["x"], n));
  document.querySelector(".content")!.dispatchEvent(new DragEvent("drop", { bubbles: true, cancelable: true, dataTransfer: data }));
}, name);

beforeAll(async () => {
  const port = await new Promise<number>((done) => { const s = createServer().listen(0, "127.0.0.1", () => { const p = (s.address() as { port: number }).port; s.close(() => done(p)); }); });
  base = `http://localhost:${port}`;
  state = process.env.SUPERVISOR_STATE_DIR!;
  const web = join(state, "..", "web");
  Object.assign(process.env, { BULAVA_ORIGIN: base, BULAVA_WEB_ROOT: web });
  await build({ configFile: "web/vite.config.ts", logLevel: "error", build: { outDir: web, emptyOutDir: true } });
  const [{ config }, { Store }, { Auth }, { Manager }, { createApp }] = await Promise.all([import("../server/config.ts"), import("../server/db.ts"), import("../server/auth.ts"), import("../server/manager.ts"), import("../server/http.ts")]);
  mkdirSync(config.privateDir, { recursive: true });
  mkdirSync(state, { recursive: true });
  const store = new Store(config.privateDir), auth = new Auth(config.privateDir, store), manager = new Manager(store);
  await auth.setPassword("correct horse battery");
  manager.start();
  updates = manager.updates; settings = config;
  config.openaiUrl = openai.url;
  (await import("../server/dictation.ts")).setSpeechKey("sk-test");
  agents = (await import("../server/agent.ts")).createAgentApp(store, manager);
  const server = serve({ fetch: createApp(store, auth, manager).fetch, hostname: "127.0.0.1", port });
  close = () => { server.close(); };
  cut = () => (server as import("node:http").Server).closeAllConnections();
  browser = await chromium.launch({ args: ["--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream"] }); // a microphone that beeps once a second
  page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  page.setDefaultTimeout(5000);
  page.on("pageerror", (e) => errors.push(String(e)));
  access = auth;
  device = await page.context().newCDPSession(page);
  await device.send("WebAuthn.enable");
  await plug();
  await page.goto(auth.invite());
  await page.getByText("Enter your password to add a passkey").waitFor();
  await page.getByLabel("Password").fill("correct horse battery");
  await page.getByRole("button", { name: "Continue" }).click();
  await page.getByLabel("New project").first().waitFor();
}, 60_000);
afterAll(async () => { await browser?.close(); close(); openai.close(); });
beforeEach(() => { errors.length = 0; });

it("opens an archived chat, also after a reload, and brings it back", async () => {
  await project("Old work");
  await send("old conversation");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  await row("old conversation").hover();
  await row("old conversation").getByRole("button", { name: "Archive" }).click();
  await page.getByText("This chat is archived.").waitFor();
  await page.goto(base);
  await page.getByRole("button", { name: /Archive, 1/ }).click();
  await row("old conversation").locator(".main").click();
  await page.locator(".mine", { hasText: "old conversation" }).waitFor();
  await page.getByText("This chat is archived.").waitFor();
  await page.reload();
  await page.locator(".mine", { hasText: "old conversation" }).waitFor();
  await page.getByRole("button", { name: "Restore", exact: true }).click();
  await send("back again");
  expect(errors).toEqual([]);
});

it("shows at once what another chat does for the person, signed, and leaves the page where it is", async () => {
  const acts = async (path: string, body: object) => (await (await agents.request(path, { method: "POST", headers: { "x-bulava-chat": boss }, body: JSON.stringify({ id: crypto.randomUUID(), ...body }) })).json()) as { chat: { id: string } };
  await project("Target");
  const target = page.url().split("/").pop()!;
  await project("Control");
  await send("Run the others");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  const boss = page.url().split("/").pop()!, at = page.url();
  await field().fill("half a thought");
  const { chat } = await acts(`/projects/${target}/chats`, { text: "Fix the login page" });
  await row("Fix the login page").waitFor();
  expect([await row("Fix the login page").count(), page.url(), await field().inputValue()]).toEqual([1, at, "half a thought"]);
  await row("Fix the login page").getByLabel("Unread").waitFor();
  await row("Fix the login page").locator(".main").click();
  const signature = page.locator(".mine", { hasText: "Fix the login page" }).getByRole("button", { name: "Run the others" });
  await signature.waitFor();
  // The person goes on in that chat by hand, unsigned; then the other one stops it.
  await send("my own words");
  expect(await page.locator(".mine", { hasText: "my own words" }).getByText("Sent by").count()).toBe(0);
  await expect.poll(() => page.locator(".mine", { hasText: "my own words" }).locator(".delivery").getAttribute("class")).toBe("delivery delivered");
  const dir = readdirSync(join(state, "instances")).find((d) => d.startsWith("target-"))!, busy = join(state, "instances", dir, "pending", "1.json");
  writeFileSync(busy, JSON.stringify({ message_id: "other" }));
  await acts(`/chats/${chat.id}/stop`, {});
  rmSync(busy);
  await page.locator(".event", { hasText: /Stopped by.*Run the others/ }).waitFor();
  await page.locator(".top", { hasText: "Stopped" }).waitFor();
  await shot("signed-desktop");
  // A message after Stop: the chat is itself again.
  await acts(`/chats/${chat.id}/messages`, { text: "Go on" });
  await page.locator(".top", { hasText: "Done" }).waitFor();

  await page.reload();
  await signature.click();
  await page.locator(".bubble", { hasText: "Run the others" }).waitFor();
  expect([page.url(), await field().inputValue()]).toEqual([at, "half a thought"]);

  // A name as long as they get, on a phone, while the message waits; and a chat that is no longer on the list.
  const long = "W".repeat(160);
  await page.getByRole("button", { name: "Rename chat" }).click();
  await page.getByLabel("Chat name").fill(long);
  await page.keyboard.press("Enter");
  writeFileSync(join(state, "instances", readdirSync(join(state, "instances")).find((d) => d.startsWith("control-"))!, "pending", "1.json"), JSON.stringify({ message_id: "other" }));
  const control = (await (await agents.request("/chats", { headers: { "x-bulava-chat": boss } })).json() as { id: string; project: { id: string } }[]).find((c) => c.id === boss)!.project.id;
  const waits = await acts(`/projects/${control}/chats`, { text: "After you" });
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(`${base}/c/${waits.chat.id}`);
  await page.locator(".mine", { hasText: "Waiting its turn" }).waitFor();
  const button = page.locator(".mine").getByRole("button", { name: `“${long}”`, exact: true });
  expect((await button.boundingBox())!.height).toBeGreaterThanOrEqual(32);
  expect(await page.evaluate(() => [...document.querySelectorAll(".scroll, html")].every((e) => e.scrollWidth <= e.clientWidth))).toBe(true);
  await shot("signed-phone-waiting");
  await page.goto(`${base}/c/${chat.id}`);
  await page.locator(".event", { hasText: "Stopped by" }).waitFor();
  expect(await page.evaluate(() => [...document.querySelectorAll(".scroll, html")].every((e) => e.scrollWidth <= e.clientWidth))).toBe(true);
  await shot("signed-phone-stopped");
  await page.emulateMedia({ colorScheme: "dark" }); await shot("signed-phone-dark"); await page.emulateMedia({ colorScheme: null });
  await page.setViewportSize({ width: 1280, height: 800 });
  await page.goto(at);
  rmSync(join(state, "instances", readdirSync(join(state, "instances")).find((d) => d.startsWith("control-"))!, "pending", "1.json"));
  await expect.poll(async () => (await (await agents.request(`/chats/${waits.chat.id}`, { headers: { "x-bulava-chat": boss } })).json() as { chat: { phase: string } }).chat.phase).toBe("done");
  await page.locator(".row.project", { hasText: "Control" }).hover();
  await page.getByRole("button", { name: "Settings for Control" }).click();
  await page.getByRole("button", { name: "Remove project…" }).click();
  await page.getByRole("button", { name: "Remove from list" }).click();
  await page.goto(`${base}/c/${chat.id}`);
  const gone = page.locator(".event", { hasText: "Stopped by" });
  await gone.waitFor();
  expect([await gone.innerText(), await gone.getByRole("button").count()]).toEqual([expect.stringContaining("Run the others"), 0]);
  expect(errors).toEqual([]);
});

it("takes dropped files once, whatever chats are opened afterwards", async () => {
  await project("Dropping");
  await send("first chat");
  await newChat("Dropping");
  await send("second chat");
  await row("first chat").locator(".main").click();
  await page.locator(".mine", { hasText: "first chat" }).waitFor();
  await drop("diagram.txt");
  await expect.poll(() => chips().count()).toBe(1);
  await field().press("Enter");
  await expect.poll(() => page.locator(".mine").count()).toBe(2);
  await row("second chat").locator(".main").click();
  await page.locator(".mine", { hasText: "second chat" }).waitFor();
  await row("first chat").locator(".main").click();
  await expect.poll(() => page.locator(".mine").count()).toBe(2);
  await page.waitForTimeout(500);
  expect(await chips().count()).toBe(0);
  await drop("second.txt");
  await expect.poll(() => chips().count()).toBe(1);
  expect(errors).toEqual([]);
});

it("gives a taken-back message to the field once, with its files", async () => {
  await project("Taking back");
  await send("holds the folder");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  const dir = readdirSync(join(state, "instances")).find((d) => d.startsWith("taking-back-"))!;
  const busy = join(state, "instances", dir, "pending", "1.json");
  writeFileSync(busy, JSON.stringify({ message_id: "other" }));
  await newChat("Taking back");
  await page.locator('input[type="file"]').setInputFiles(files(1));
  await page.getByLabel("Remove f1.txt").waitFor();
  await page.getByText("Uploading").waitFor({ state: "detached" });
  await send("changed my mind");
  await page.getByRole("button", { name: "Take back", exact: true }).click();
  await expect.poll(() => field().inputValue()).toBe("changed my mind");
  expect(await chips().count()).toBe(1);
  await field().fill("");
  await page.getByLabel("Remove f1.txt").click();
  await row("holds the folder").locator(".main").click();
  await page.locator(".mine", { hasText: "holds the folder" }).waitFor();
  await page.locator(".row.chat:not(.selected)").filter({ hasText: "changed my mind" }).locator(".main").click();
  await page.waitForTimeout(500);
  expect(await field().inputValue()).toBe("");
  expect(await chips().count()).toBe(0);
  rmSync(busy);
  expect(errors).toEqual([]);
});

it("says before sending that there are too many files, and keeps the draft", async () => {
  await project("Attachments");
  await field().fill("sort these files");
  const pick = (n: number) => page.locator('input[type="file"]').setInputFiles(files(n));
  await pick(21);
  await page.getByText("can have up to 20 files").waitFor();
  expect(await chips().count()).toBe(0);
  await pick(20);
  await expect.poll(() => chips().count()).toBe(20);
  await page.getByLabel("Close", { exact: true }).click();
  await pick(1);
  await page.getByText("can have up to 20 files").waitFor();
  expect(await chips().count()).toBe(20);
  expect(await field().inputValue()).toBe("sort these files");
  await field().press("Enter");
  await page.locator(".mine", { hasText: "f20.txt" }).waitFor();
  expect(errors).toEqual([]);
});

/** The engine's folder for a project made in a test. */
const engineOf = (slug: string) => join(state, "instances", readdirSync(join(state, "instances")).find((d) => d.startsWith(`${slug}-`))!);
/** What Claude Code itself says about the session in this folder. */
const busy = (dir: string, on: boolean) => {
  const sessions = join(process.env.CLAUDE_CONFIG_DIR!, "sessions"), name = dir.split("/").at(-1)!;
  mkdirSync(sessions, { recursive: true });
  writeFileSync(join(sessions, `${name}.json`), JSON.stringify({ tmux: `night-${name}:0.0`, pid: process.pid, status: on ? "busy" : "idle" }));
};
const stepRow = (title: string) => page.locator(".stop", { hasText: title });

it("shows the steps of a run as they happen, with what was skipped and every round of the review", async () => {
  await project("Watching");
  writeFileSync(join(state, "preparing"), "");
  await send("make the page faster");
  await page.getByRole("tab", { name: "Run" }).waitFor(); // open by itself on a wide window
  await expect.poll(() => page.locator(".delivery").innerText()).toContain("Queued");
  rmSync(join(state, "preparing"));
  const dir = engineOf("watching"), id = readdirSync(join(dir, "pending"))[0]!.replace(".json", "");
  const write = (rows: Row[]) => appendFileSync(join(dir, "run-events.jsonl"), lines(rows));
  const engine = (name: string, on: string | false) => (on === false ? rmSync(join(dir, name), { force: true }) : writeFileSync(join(dir, name), on));
  let t = Date.now();
  write(prepared(t, id, true));
  engine("done", false);
  busy(dir, true);
  engine(join("delivered", id), ""); engine(join("pending", `${id}.json`), false);
  await expect.poll(() => stepRow("Codex’s position").innerText()).toMatch(/Skipped\s+Continuing an open task/);
  await expect.poll(() => stepRow("Claude does the work").innerText()).toMatch(/Working\s+The session confirmed it received the brief/);
  expect(await stepRow("Review by a Codex team").innerText()).toContain("Not yet");
  await page.locator(".run-head", { hasText: "Claude is working" }).waitFor();
  await shot("run-start");

  // Claude stops, and the engine begins the checks: its marker first, then the lines about them.
  busy(dir, false);
  engine("review-active", String(process.pid)); engine("review-stage", "preparing");
  t = Date.now(); write(checks(t, id).slice(0, 1));
  await page.locator(".run-head", { hasText: "Running checks" }).waitFor();
  await expect.poll(() => stepRow("Scope of changes").innerText()).toContain("Working");
  expect(await stepRow("Claude does the work").innerText()).toContain("Done");
  engine("review-stage", "verifying"); write(checks(t, id).slice(1, 3));
  await expect.poll(() => stepRow("Build and checks").innerText()).toContain("Working");
  await expect.poll(() => stepRow("Scope of changes").innerText()).toContain("Done");
  await shot("run-checks");

  // Two rounds go back; the page follows without a reload, and the count is the review's own.
  const verdict = (round: number, findings: string, verdict = "FAIL") => writeFileSync(join(dir, "reports", "review.json"), JSON.stringify({ ts: new Date().toISOString(), verdict, state: "COMPLETE", round, reviewer: "codex", disposition: "remediation", findings }));
  mkdirSync(join(dir, "reports"), { recursive: true });
  engine("review-stage", "reviewing");
  t = Date.now(); write([...checks(t, id).slice(3), reviewing(t + 4, id, 1)]);
  await page.locator(".run-more", { hasText: "Round 1 of 5." }).waitFor();
  verdict(1, "1. The button is off the screen.\n2. No test covers it.");
  await expect.poll(() => page.locator(".review").count()).toBe(1);
  t = Date.now(); write([sentBack(t, id, 1, 2)]);
  engine("review-active", false); busy(dir, true);
  await page.locator(".run-more", { hasText: "Fixing what review round 1 sent back: 2 findings." }).waitFor();
  expect(await stepRow("Claude does the work").innerText()).toContain("Working");
  await expect.poll(() => stepRow("Review by a Codex team").innerText()).toMatch(/round 1 of 5\s+Sent back\s+Sent back with 2 findings/);
  busy(dir, false); engine("review-active", String(process.pid));
  t = Date.now(); write([...checks(t, id), reviewing(t + 4, id, 2)]);
  await page.locator(".run-more", { hasText: "Round 2 of 5." }).waitFor();
  expect(await page.locator(".rail > li.moving").count()).toBe(1);
  await page.getByRole("button", { name: "2 rounds" }).click();
  expect(await page.locator(".rounds > li").allInnerTexts()).toEqual([expect.stringMatching(/Round 1\s+2 findings\s+Sent back/), expect.stringMatching(/Round 2\s+Reviewing/)]);
  await page.locator(".rounds summary").click();
  await page.locator(".rounds").getByText("The button is off the screen.").waitFor();
  expect(await page.locator(".rounds .prose ol").evaluate((e) => getComputedStyle(e).listStyleType)).toBe("decimal");
  await page.getByRole("button", { name: "Event log" }).click();
  await page.locator(".log").getByText("Продовження відкритої задачі").first().waitFor();
  expect(await page.locator(".entry").count()).toBe(2); // the message and the verdict: the steps add nothing to the conversation
  const fits = () => page.locator(".panel-body").evaluate((e) => e.scrollWidth - e.clientWidth);
  expect(await fits()).toBe(0);
  await page.locator(".panel-body").evaluate((e) => { e.scrollTop = 0; });
  await shot("run-review-light"); await page.emulateMedia({ colorScheme: "dark" }); await shot("run-review-dark");

  // On a phone it is one press away, fits, and gives the chat back.
  await page.setViewportSize({ width: 390, height: 844 });
  await page.reload();
  await page.getByLabel("Run, changes and files").click();
  await stepRow("Claude does the work").waitFor();
  await page.getByRole("button", { name: "2 rounds" }).click();
  expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
  expect(await fits()).toBe(0);
  await shot("run-phone");
  await page.getByRole("tab", { name: "Changes" }).click();
  await page.getByRole("tab", { name: "Files" }).click();
  await page.getByLabel("Close panel").click();
  await field().waitFor();
  await page.setViewportSize({ width: 1280, height: 800 });
  await page.emulateMedia({ colorScheme: null });

  // Accepted: nothing moves, and the clock stands.
  t = Date.now(); write(accepted(t, id));
  engine("review-active", false); engine("done", "passed");
  await page.getByRole("button", { name: "Show steps" }).click();
  await page.locator(".run-head", { hasText: "Work accepted" }).waitFor();
  expect(await page.locator(".rail > li.moving").count()).toBe(0);
  await expect.poll(() => stepRow("Review by a Codex team").innerText()).toMatch(/round 2 of 5\s+Approved/);
  await page.getByRole("button", { name: "Event log" }).click(); await page.locator(".log li").last().scrollIntoViewIfNeeded(); await shot("run-accepted-log");
  const time = page.locator(".run > footer time"), stood = await time.innerText();
  await page.waitForTimeout(1300);
  expect(await time.innerText()).toBe(stood);

  // Another chat has steps of its own, and this one still has its after the folder changed hands.
  await newChat("Watching");
  await send("a second task");
  await expect.poll(() => page.locator(".run-task").innerText()).toBe("a second task");
  await expect.poll(() => stepRow("position").count()).toBe(0); // it went to Claude as it was
  await row("make the page faster").locator(".main").click();
  await page.locator(".run-head", { hasText: "Work accepted" }).waitFor();
  await page.getByRole("button", { name: "2 rounds" }).waitFor();
  expect(errors).toEqual([]);
});

it("ends a chat with what goes on now, and says that Claude replied only when the whole run is over", async () => {
  await page.evaluate(() => { localStorage.clear(); localStorage.setItem("panel", "0"); }); // closed in a version that had no Run tab
  await project("Ending");
  await send("make it faster");
  await page.locator(".now", { hasText: "Done" }).waitFor(); // over, and nothing was answered
  await page.getByRole("tab", { name: "Run" }).waitFor(); // the old choice was about other things
  const dir = engineOf("ending"), id = readdirSync(join(dir, "delivered"))[0]!;
  const engine = (name: string, on: string | false) => (on === false ? rmSync(join(dir, name), { force: true }) : writeFileSync(join(dir, name), on));
  const write = (rows: Row[]) => appendFileSync(join(dir, "run-events.jsonl"), lines(rows));
  const now = page.locator(".now"), says = (text: string) => page.locator(".now", { hasText: text }).waitFor();
  const { transcriptPath } = await import("../server/transcript.ts");
  const file = transcriptPath(process.env.CLAUDE_CONFIG_DIR!, readFileSync(join(dir, "project"), "utf8").trim(), readFileSync(join(dir, "claude-session-id"), "utf8").trim());
  const answer = (text: string) => { mkdirSync(join(file, ".."), { recursive: true }); appendFileSync(file, `${JSON.stringify({ type: "assistant", uuid: crypto.randomUUID(), timestamp: new Date().toISOString(), message: { role: "assistant", content: [{ type: "text", text }] } })}\n`); };

  busy(dir, true); engine("done", false);
  await says("Claude is working");
  // Everything the line says from here on is kept, however short a time it stands.
  await page.evaluate(() => {
    const said: string[] = []; (window as any).said = said;
    const look = () => { const t = document.querySelector(".now b")?.textContent ?? ""; if (t !== said.at(-1)) said.push(t); };
    look(); new MutationObserver(look).observe(document.body, { subtree: true, childList: true, characterData: true });
  });
  const said = () => page.evaluate(() => (window as any).said as string[]);

  // Closed by the person it stays closed, and the line still leads to the steps.
  expect(await page.getByRole("button", { name: "Show steps" }).count()).toBe(0);
  await page.getByLabel("Close panel").click();
  await page.getByRole("button", { name: "Show steps" }).waitFor();
  await shot("now-working");

  // The answer is written and Claude is idle, but the engine has not begun its checks yet.
  answer("It is faster now."); busy(dir, false);
  await page.locator(".said", { hasText: "It is faster now." }).waitFor();
  await page.waitForTimeout(1800); // longer than settleMs, and nothing says that a review is owed
  await says("Claude is working");
  let t = Date.now();
  engine("review-active", String(process.pid)); engine("review-stage", "reviewing"); write([...checks(t, id), reviewing(t + 4, id, 1)]);
  await says("Round 1 of 5.");
  t = Date.now(); write([sentBack(t, id, 1, 2)]); engine("review-active", false); busy(dir, true);
  await says("Fixing what review round 1 sent back: 2 findings.");
  // A review the engine still owes, for longer than any pause between two steps.
  answer("Both are fixed."); busy(dir, false); engine("review-pending", "{}");
  await page.waitForTimeout(1000);
  engine("review-active", String(process.pid)); engine("review-pending", false);
  t = Date.now(); write([...checks(t, id), reviewing(t + 4, id, 2)]);
  await says("Round 2 of 5.");
  mkdirSync(join(dir, "reports"), { recursive: true });
  engine("reports/review.json", JSON.stringify({ ts: new Date().toISOString(), verdict: "PASS", state: "COMPLETE", round: 2, reviewer: "codex", findings: "" }));
  await page.locator(".review").waitFor();
  t = Date.now(); write([line(t, id, "gate.verify", "running", { note: "Рев'ю прийняло роботу — виконую фінальні перевірки" })]);
  await says("Running the final checks");
  expect(await said()).not.toContain("Claude replied");
  expect(await said()).not.toContain("Done");
  t = Date.now(); write(accepted(t, id)); engine("review-active", false); engine("done", "passed");
  await expect.poll(() => now.innerText()).toMatch(/^Claude replied\s+Worked for \d+ s\s+Show steps$/);
  expect((await said()).filter((x) => x === "Claude replied")).toHaveLength(1);
  expect(await page.locator(".column > :last-child").getAttribute("class")).toContain("now good"); // below the verdict
  await shot("now-replied");
  const over = await now.innerText();
  await page.waitForTimeout(1100);
  await page.reload();
  await expect.poll(() => now.innerText()).toBe(over);
  expect(await page.locator(".panel").count()).toBe(0);

  // Seen at any width without opening anything; the button opens the steps, whatever tab was open before.
  await page.getByLabel("Run, changes and files").click(); await page.getByRole("tab", { name: "Files" }).click();
  for (const width of [1100, 390]) {
    await page.setViewportSize({ width, height: 800 });
    if (width === 1100) await page.getByLabel("Close panel").click();
    await now.waitFor();
    expect(await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBe(0);
    if (width === 390) { await page.emulateMedia({ colorScheme: "dark" }); await page.waitForTimeout(300); await shot("now-phone"); }
    await page.getByRole("button", { name: "Show steps" }).click();
    await page.locator(".run-head", { hasText: "Work accepted" }).waitFor();
    await page.getByLabel("Close panel").click();
  }
  await page.setViewportSize({ width: 1280, height: 800 }); await page.emulateMedia({ colorScheme: null });
  await page.reload();
  await page.getByRole("tab", { name: "Run" }).waitFor(); // closed on a narrow window only

  // Whatever is not an answer does not look like one.
  engine("done", false);
  engine("paused-for-limit.json", JSON.stringify({ provider: "claude" })); await says("Claude limit reached"); expect(await now.getAttribute("class")).toBe("now warn"); engine("paused-for-limit.json", false);
  engine("ask-user.json", JSON.stringify({ tool_use_id: "q1", questions: [{ question: "Which one?", options: ["a", "b"] }] })); await says("Needs your answer"); await shot("now-question"); engine("ask-user.json", false);
  engine("director-stopped", ""); await says("Stopped"); engine("director-stopped", false);
  engine("done", "needs-user"); await says("Needs a look"); engine("done", "passed"); await says("Claude replied");
  // The next message takes the check away at once and does not get the old one back.
  await page.evaluate(() => { (window as any).said = undefined; const w = window as any; w.after = []; new MutationObserver(() => { const m = [...document.querySelectorAll(".mine")].at(-1)?.textContent ?? ""; if (m.includes("and now the other")) w.after.push(document.querySelector(".now b")?.textContent ?? ""); }).observe(document.body, { subtree: true, childList: true, characterData: true }); });
  await send("and now the other");
  await page.locator(".mine", { hasText: "and now the other" }).locator(".delivery.delivered").waitFor();
  await page.waitForTimeout(1200);
  expect(await page.evaluate(() => (window as any).after)).not.toContain("Claude replied");
  // The old verdict still stands there, and Claude waits for its helpers before the checks: this message is not over.
  busy(dir, false); t = Date.now();
  write([line(t, id, "gate", "running"), line(t + 1, id, "agent", "waiting")]);
  answer("Done as well."); await page.locator(".said", { hasText: "Done as well." }).waitFor();
  await page.waitForTimeout(1800);
  await says("Claude is working");
  engine("stalled.json", "{}"); engine("done", false); await says("Needs a look"); engine("stalled.json", false);
  t = Date.now(); write([line(t, id, "run", "passed")]); engine("done", "passed"); await says("Claude replied");
  // A question about finished work: the engine finds nothing new and writes nothing.
  await send("why so"); await page.locator(".mine", { hasText: "why so" }).locator(".delivery.delivered").waitFor();
  answer("Because."); await page.locator(".said", { hasText: "Because." }).waitFor(); await says("Claude replied");
  // The same, with a result declared first, as Claude does at the end of its work: still nothing to check, and no verdict will come.
  await send("go on"); await page.locator(".mine", { hasText: "go on" }).locator(".delivery.delivered").waitFor();
  busy(dir, true); await says("Claude is working");
  t = Date.now(); write([line(t, id, "outcome", "declared", { result: "succeeded_changes" })]);
  await page.waitForTimeout(1800);
  await says("Claude is working"); // declared, but Claude has not stopped yet
  answer("Nothing was left."); busy(dir, false);
  await page.locator(".said", { hasText: "Nothing was left." }).waitFor(); await says("Claude replied");
  engine("last-activity", ""); // the terminal repaints itself, which is not work
  await page.waitForTimeout(1800);
  await says("Claude replied");
  // Checks that do begin after a declaration keep it open, whatever the old verdict says.
  t = Date.now(); write([line(t, id, "gate", "running")]); await says("Claude is working");
  t = Date.now(); write([line(t, id, "run", "passed")]); engine("done", "passed"); await says("Claude replied");
  // Codex stops the review: the card says so and gives its reason at once.
  engine("reports/review.json", JSON.stringify({ ts: new Date().toISOString(), verdict: "N/A", state: "BLOCKED", round: 1, disposition: "needs-user", reviewer: "codex", findings: "STATE: BLOCKED\nVERDICT: N/A\nNo access to the staging server." }));
  engine("done", "needs-user"); await says("Needs a look");
  await page.locator(".review", { hasText: "Codex stopped the review" }).getByText("No access to the staging server.").waitFor();
  await shot("review-blocked");
  expect(errors).toEqual([]);
}, 40_000);

it("shows the work in every repository of a project, on a phone too", async () => {
  await project("Open edX");
  const root = join(settings.projectsDir, "open-edx");
  const sh = (script: string) => execFileSync("bash", ["-ec", script], { cwd: root });
  const names = ["edx-platform", "credentials", "course-discovery", "ecommerce", "group/frontend-app-learning-dashboard-with-a-long-name"];
  for (const n of names) sh(`mkdir -p ${n}; cd ${n}; git init -q -b main; echo a > a.txt; git add -A; git commit -qm start`);
  await send("upgrade them");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  const refresh = async () => { await page.getByRole("tab", { name: "Files" }).click(); await page.getByRole("tab", { name: "Changes" }).click(); };
  if (!(await page.getByRole("tab", { name: "Changes" }).isVisible())) await page.getByLabel("Run, changes and files").click();
  await refresh();
  await page.getByText("No changes in any repository or the project folder.").waitFor();
  await page.getByRole("button", { name: "5 repositories without changes" }).click();
  await page.locator(".repo-list", { hasText: "course-discovery" }).waitFor();
  // A short branch stays in one piece beside a long path.
  expect(await page.locator(".repo-list li > span:last-child").evaluateAll((all) => all.map((e) => (() => { const r = document.createRange(); r.selectNodeContents(e); return new Set([...r.getClientRects()].map((x) => x.top)).size; })()))).toEqual([1, 1, 1, 1, 1]);
  await shot("repos-none");

  sh("cd edx-platform; git switch -qc upgrade/verawood; echo b >> a.txt; git commit -qam 'Move to the new release'; echo c > new.txt");
  await refresh();
  // The only one that changed is open already.
  await page.locator(".repo .commits", { hasText: "Move to the new release" }).waitFor();
  expect(await page.locator(".repo .diff").count()).toBe(2);
  await shot("repos-one");
  sh(`cd ${names[4]}; git switch -qc upgrade/verawood-with-a-very-long-branch-name-that-goes-on; seq 40 > a.txt; echo x > ../../plan.md`);
  await refresh();
  await expect.poll(() => page.locator(".repo strong").allInnerTexts()).toEqual(["edx-platform", names[4], "Project folder"]);
  expect(await page.locator(".repo > button[aria-expanded=true]").count()).toBe(0);
  await page.route("**/changes?repo=*", (r) => r.abort(), { times: 1 });
  await page.locator(".repo > button", { hasText: "edx-platform" }).click();
  await page.locator(".repo").getByRole("button", { name: "Try again" }).click();
  await page.locator(".repo .diff", { hasText: "new.txt" }).waitFor();
  await page.locator(".repo > button", { hasText: "Project folder" }).click();
  await page.locator(".repo .diff", { hasText: "plan.md" }).waitFor();
  await shot("repos-open");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.reload();
  await page.getByLabel("Run, changes and files").click();
  await page.getByRole("tab", { name: "Changes" }).click();
  await page.locator(".repo > button", { hasText: names[4]! }).click();
  await page.locator(".repo .diff").first().waitFor();
  expect(await page.evaluate(() => Math.max(document.documentElement.scrollWidth - innerWidth, document.querySelector(".panel-body")!.scrollWidth - document.querySelector(".panel-body")!.clientWidth))).toBe(0);
  await page.emulateMedia({ colorScheme: "dark" });
  await shot("repos-phone-dark");
  await page.emulateMedia({ colorScheme: null });
  await page.getByLabel("Close panel").click();
  await page.setViewportSize({ width: 1280, height: 800 });
  expect(errors).toEqual([]);
});

it("starts a project from several addresses, and names those that did not come", async () => {
  const remote = join(state, "..", "remotes", "one");
  execFileSync("bash", ["-ec", `mkdir -p ${remote}; cd ${remote}; git init -q -b main; echo 1 > a; git add -A; git commit -qm start`]);
  Object.assign(process.env, { GIT_CONFIG_COUNT: "1", GIT_CONFIG_KEY_0: `url.${join(remote, "..")}/.insteadOf`, GIT_CONFIG_VALUE_0: "https://git.test/" });
  await page.goto(base);
  await page.getByLabel("New project").first().click();
  const dialog = page.getByRole("dialog");
  await dialog.getByRole("tab", { name: "From a repository" }).click();
  const url = dialog.getByLabel("Repository address or addresses");
  await url.fill("https://git.test/one");
  await dialog.getByLabel("Name, if you want a different one").waitFor();
  await url.fill("https://git.test/one\nhttps://git.test/missing\nhttps://git.test/also-missing");
  await dialog.getByLabel("Name", { exact: true }).fill("Several");
  await shot("new-several");
  await dialog.getByRole("button", { name: "Create project" }).click();
  await page.getByText("Some repositories could not be downloaded.").waitFor();
  expect(await page.locator(".download").innerText()).toMatch(/missing: .*does not (exist|appear).*\nalso-missing: .*does not/);
  await shot("start-partial");
  await send("go on");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  for (const k of ["GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"]) delete process.env[k];
  expect(errors).toEqual([]);
});

it("empties the agents' Docker from the settings, everything only after a second press", async () => {
  await page.goto(base);
  await page.getByLabel("Settings", { exact: true }).click();
  const box = page.locator(".docker");
  const cell = (name: string) => box.locator("tbody tr", { hasText: name });
  await expect.poll(() => cell("Images").innerText()).toMatch(/12\s+6\.4GB/);
  await box.scrollIntoViewIfNeeded(); await shot("docker");
  await box.getByRole("button", { name: "Remove unused" }).click();
  await expect.poll(() => cell("Containers").innerText()).toMatch(/1 running\s+1\s/);
  expect(await cell("Volumes").innerText()).toMatch(/2\s+320MB/);
  await box.getByRole("button", { name: "Remove everything…" }).click();
  await box.getByText("including running containers and volumes").waitFor();
  await box.getByRole("button", { name: "Cancel" }).scrollIntoViewIfNeeded();
  await shot("docker-sure");
  await box.getByRole("button", { name: "Cancel" }).click();
  expect(await cell("Volumes").innerText()).toMatch(/2\s/);
  await box.getByRole("button", { name: "Remove everything…" }).click();
  await box.getByRole("button", { name: "Remove everything", exact: true }).click();
  await expect.poll(() => cell("Volumes").innerText()).toMatch(/0\s+0MB/);
  await page.setViewportSize({ width: 390, height: 844 });
  await box.scrollIntoViewIfNeeded(); await shot("docker-phone");
  expect(await page.evaluate(() => { const d = document.querySelector("dialog[open]")!; return d.scrollWidth - d.clientWidth; })).toBe(0);
  await page.setViewportSize({ width: 1280, height: 800 });
  // Without a Docker for the agents there is nothing to show.
  writeFileSync(join(state, "docker-off"), "");
  await page.reload();
  await page.getByLabel("Settings", { exact: true }).click();
  await page.getByRole("heading", { name: "Appearance" }).waitFor();
  await page.waitForTimeout(300);
  expect(await box.count()).toBe(0);
  for (const f of ["docker-off", "docker-empty", "docker-unused-gone"]) rmSync(join(state, f), { force: true });
  expect(errors).toEqual([]);
});

it("tells an open tab that the page was updated", async () => {
  await page.goto(base);
  await page.getByLabel("New project").first().waitFor();
  await page.waitForTimeout(300);
  expect(await page.locator(".banner").count()).toBe(0);
  await page.route("**/api/events**", async (r) => { await r.fulfill({ status: 200, contentType: "text/event-stream", body: `event: state\ndata: ${JSON.stringify({ ...(await (await page.request.get(`${base}/api/state`)).json()), page: "newer" })}\n\n` }); });
  cut();
  await page.getByRole("button", { name: "Reload" }).waitFor();
  await page.unroute("**/api/events**");
  await page.getByRole("button", { name: "Reload" }).click();
  await page.getByLabel("New project").first().waitFor();
  await expect.poll(() => page.locator(".banner").count()).toBe(0);
});

it("stops saying that work goes on when the connection is lost", async () => {
  await project("Offline");
  await send("a long task");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  const dir = engineOf("offline");
  rmSync(join(dir, "done"));
  writeFileSync(join(dir, "review-active"), String(process.pid));
  await page.locator(".run-head", { hasText: "Codex is reviewing the work" }).waitFor();
  await page.locator(".rail > li.moving").waitFor();
  await page.route("**/api/events**", (r) => r.abort());
  cut();
  await page.locator(".run-head", { hasText: "Connection lost" }).waitFor();
  expect(await stepRow("Review by a Codex team").innerText()).toContain("Was working");
  expect(await page.locator(".rail > li.moving").count()).toBe(0);
  await page.unroute("**/api/events**");
  await page.locator(".run-head", { hasText: "Codex is reviewing the work" }).waitFor();
  rmSync(join(dir, "review-active")); writeFileSync(join(dir, "done"), "passed");
  await page.locator(".run-head", { hasText: "Done" }).waitFor();
  expect(errors).toEqual([]);
});

// A journal the real engine wrote, shown on the page: JOURNAL=<file>. MESSAGE=<id> names the run, or it is the
// last one reviewed. ACCEPTED=1 also asks for the end of that run.
it.runIf(process.env.JOURNAL)("shows the rounds of a real run as its journal has them", async () => {
  type Line = Row & { ms: number; message_id: string; stage: string; state: string; round?: number; max?: number; findings?: number };
  const all: Line[] = readFileSync(process.env.JOURNAL!, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
  const sent = process.env.MESSAGE ?? all.findLast((l) => l.stage === "gate.review")!.message_id, real = all.filter((l) => l.message_id === sent);
  // Counted from the raw lines, apart from the code under test: a verdict ends the round opened before it.
  const rounds: { n: number; max?: number; findings?: number; end?: string }[] = [];
  for (const l of real) {
    if (l.stage === "gate.review" && l.state === "running" && (!rounds.length || rounds.at(-1)!.end)) rounds.push({ n: l.round!, max: l.max });
    const last = rounds.at(-1);
    if (l.stage === "gate.review" && l.state === "retrying") Object.assign(last!, { end: "Sent back", findings: l.findings });
    if (last && !last.end && (l.stage === "gate.verify" && l.state === "running" || l.stage === "gate.review" && l.state === "verified")) last.end = "Approved";
  }
  expect(rounds.filter((r) => r.end === "Sent back").length).toBeGreaterThan(0);
  expect(real.some((l) => l.stage === "peer-codex")).toBe(true);
  if (process.env.ACCEPTED) expect(rounds.at(-1)!.end).toBe("Approved");

  await project("Real");
  writeFileSync(join(state, "preparing"), "");
  await send("a real task");
  await expect.poll(() => page.locator(".delivery").innerText()).toContain("Queued");
  rmSync(join(state, "preparing"));
  const dir = engineOf("real"), id = readdirSync(join(dir, "pending"))[0]!.replace(".json", "");
  writeFileSync(join(dir, "run-events.jsonl"), lines(real.map((l) => ({ ...l, message_id: id.toUpperCase() }))));
  rmSync(join(dir, "done"), { force: true });
  if (rounds.at(-1)!.end === "Sent back") busy(dir, true);
  else { writeFileSync(join(dir, "review-active"), String(process.pid)); writeFileSync(join(dir, "review-stage"), "reviewing"); }
  writeFileSync(join(dir, "delivered", id), ""); rmSync(join(dir, "pending", `${id}.json`));
  await page.locator(".fold", { hasText: rounds.length === 1 ? "1 round" : `${rounds.length} rounds` }).click();
  const shown = (await page.locator(".rounds > li").allInnerTexts()).map((x) => x.replace(/\s+/g, " "));
  console.log(shown.join("\n"));
  expect(shown).toEqual(rounds.map((r) => expect.stringMatching(new RegExp(`^Round ${r.n} ${r.findings ? `${r.findings} findings? ` : ""}${r.end ?? "Reviewing"} `))));
  await shot("run-real");
  expect(errors).toEqual([]);
});

it("chooses one of the three modes, says what each does, and keeps it", async () => {
  await project("Modes");
  const pill = page.locator(".composer .pill"), mode = page.locator(".popover").getByRole("combobox", { name: "Mode", exact: true });
  await expect.poll(() => pill.innerText()).toBe("Claude + a Codex team\nOpus 5.6 medium, Codex medium");
  await pill.click();
  await mode.waitFor();
  expect(await mode.locator("option").allTextContents()).toEqual(["Claude", "Claude + Codex", "Claude + a Codex team"]);
  await page.getByText("Three Codex reviewers check the result").waitFor();
  await mode.selectOption({ label: "Claude + Codex" });
  await page.getByText("One Codex reviewer checks the result.").waitFor();
  await page.keyboard.press("Escape");
  await send("in the middle mode");
  await page.reload();
  await expect.poll(() => pill.innerText()).toBe("Claude + Codex\nOpus 5.6 medium, Codex medium");
  await pill.click();
  await page.getByRole("switch", { name: /Codex review/ }).click();
  await page.getByText("Nobody reviews the result.").waitFor();
  await expect.poll(() => pill.innerText()).toMatch(/no review/);
  expect(errors).toEqual([]);
});

it("says once that a newer Bulava is out, and keeps the answer", async () => {
  let version = "1.21.1", status = 200;
  const feed = createWeb((_, r) => { r.statusCode = status; r.end(`<item><sparkle:shortVersionString>${version}</sparkle:shortVersionString><description><![CDATA[Shorter **reviews**.]]></description></item>`); }).listen(0, "127.0.0.1");
  await new Promise((r) => feed.once("listening", r));
  Object.assign(settings, { engineRelease: "1.21.1", updateFeed: `http://127.0.0.1:${(feed.address() as AddressInfo).port}/` });
  const card = page.getByRole("region", { name: "Update available" });
  await page.goto(base);
  await updates.check();
  await page.waitForTimeout(300);
  expect(await card.count()).toBe(0); // the same version is no news

  version = "1.22";
  await project("Updates");
  await field().fill("half a thought");
  await updates.check();
  await card.getByText("Bulava 1.22 is available").waitFor(); // by itself, without a reload
  await card.getByText("This server runs 1.21.1.").waitFor();
  expect(await card.locator("strong").innerText()).toBe("reviews");
  expect(await field().evaluate((f) => f === document.activeElement)).toBe(true);

  await card.getByRole("button", { name: "Skip this version" }).click();
  await card.waitFor({ state: "detached" });
  status = 502; await updates.check(); // a feed that is down forgets nothing
  await page.reload();
  await field().waitFor();
  expect(await card.count()).toBe(0);
  await page.getByLabel("Settings", { exact: true }).click();
  await page.getByRole("button", { name: "1.22 is available" }).click();
  await card.waitFor();
  await card.getByRole("button", { name: "Remind me later" }).last().click();
  await card.waitFor({ state: "detached" });

  status = 200; version = "1.22.1"; await updates.check();
  await page.waitForTimeout(300);
  expect(await card.count()).toBe(0); // put off for a day
  updates.answer("skip"); version = "1.23"; await updates.check();
  await card.getByText("Bulava 1.23 is available").waitFor(); // skipping one version is not skipping the next
  settings.engineRelease = "1.23"; await updates.check();
  await card.waitFor({ state: "detached" });
  settings.engineRelease = "";
  feed.close();
  expect(errors).toEqual([]);
});

it("names the version behind every model, and offers only the levels it takes", async () => {
  await project("Models");
  const pill = page.locator(".composer .pill"), pick = (n: string, at = 0) => page.locator(".popover").getByRole("combobox", { name: n, exact: true }).nth(at);
  await pill.click();
  expect(await pick("Model").locator("> option").allTextContents()).toEqual(["Automatic · Opus 5.6"]);
  expect(await pick("Model").locator("optgroup").evaluateAll((all) => all.map((g) => [(g as HTMLOptGroupElement).label, ...[...g.children].map((o) => o.textContent)]))).toEqual([
    ["Newest of each", "Fable · Fable 5.2", "Opus · Opus 5.6", "Sonnet · Sonnet 5.6", "Haiku · Haiku 5.5"],
    ["A fixed version", "Opus 5.6", "Fable 5.2", "Sonnet 5.6", "Haiku 5.5", "Opus 5", "Haiku 4.5", "Opus 4.6"]]);
  expect(await pick("Model", 1).locator("option").allTextContents()).toEqual(["Automatic", "GPT-6.3 Astra", "GPT-6 Luna"]);
  await pick("Model").selectOption({ label: "Opus 5" });
  expect(await pick("Effort").locator("option").allTextContents()).toEqual(["Automatic · Very high", "Low", "Medium", "High", "Very high", "Maximum"]);
  await pick("Effort").selectOption({ label: "Very high" });
  await pick("Model").selectOption({ label: "Opus 4.6" }); // takes no "Very high", so the choice goes back to its own level
  await expect.poll(() => pick("Effort").locator("option:checked").textContent()).toBe("Automatic · High");
  await pick("Model").selectOption({ label: "Haiku 4.5" });
  await expect.poll(() => page.locator(".popover").getByRole("combobox", { name: "Effort", exact: true }).count()).toBe(1); // only Codex has one
  await expect.poll(() => pill.innerText()).toContain("Haiku 4.5, Codex medium");
  await pick("Model").selectOption("haiku");
  await expect.poll(() => pill.innerText()).toContain("Haiku 5.5 medium, Codex medium");
  expect(errors).toEqual([]);
});

it("signs in with the password and the passkey, and with neither alone", async () => {
  await page.goto(base);
  await page.getByLabel("Settings", { exact: true }).click();
  await page.getByRole("button", { name: "Sign out", exact: true }).click();
  const enter = async () => { await page.getByLabel("Password").fill("correct horse battery"); await page.getByRole("button", { name: "Sign in" }).click(); };
  // A signature is good once: the same one sent again opens nothing.
  const [sent] = await Promise.all([page.waitForRequest("**/api/login/passkey"), enter()]);
  await page.getByLabel("New project").first().waitFor();
  const again = await fetch(`${base}/api/login/passkey`, { method: "POST", headers: { origin: base, "content-type": "application/json" }, body: sent.postData()! });
  expect([again.status, again.headers.get("set-cookie")]).toEqual([401, null]);

  // Settings: who can come in, who is in, and a second passkey, which asks for the password.
  await page.getByLabel("Settings", { exact: true }).click();
  const box = page.locator(".access");
  await box.getByText("This browser").waitFor();
  expect(await box.getByRole("button", { name: /^Remove/ }).count()).toBe(0); // the only passkey stays
  const old = (await device.send("WebAuthn.getCredentials", { authenticatorId: plugged })).credentials[0]!;
  await plug();
  await box.getByRole("button", { name: "Add a passkey" }).click();
  await box.getByLabel("Your password").fill("correct horse battery");
  await box.getByRole("button", { name: "Continue" }).click();
  await expect.poll(() => access.access(undefined).passkeys.length).toBe(2);

  // Removing the first one ends the session it opened, and it signs nobody in again.
  await box.getByRole("button", { name: /^Remove/ }).first().click();
  await box.getByText("Browsers that signed in with it will be signed out.").waitFor();
  await box.getByRole("button", { name: "Remove", exact: true }).click();
  await page.getByLabel("Password").waitFor();
  const added = (await device.send("WebAuthn.getCredentials", { authenticatorId: plugged })).credentials[0]!;
  await plug();
  await device.send("WebAuthn.addCredential", { authenticatorId: plugged, credential: old });
  await enter();
  await page.getByText("Not confirmed.").waitFor();
  expect(access.access(undefined).sessions).toEqual([]);

  // The right device works after a refusal, without typing the password again.
  await plug();
  await device.send("WebAuthn.addCredential", { authenticatorId: plugged, credential: added });
  await page.getByRole("button", { name: "Try again" }).click();
  await page.getByLabel("New project").first().waitFor();
  await page.getByLabel("Settings", { exact: true }).click();
  await page.getByRole("button", { name: "Sign out everywhere…" }).click();
  await page.getByRole("button", { name: "Sign out everywhere, here too" }).click();
  await page.getByLabel("Password").waitFor();
  expect(errors).toEqual([]);
});

it("takes a link once, and says so the second time", async () => {
  const link = access.invite();
  await plug();
  const enter = async () => { await page.goto(base); await page.goto(link); await page.getByText("Enter your password to add a passkey").waitFor(); await page.getByLabel("Password").fill("correct horse battery"); await page.getByRole("button", { name: "Continue" }).click(); };
  await enter();
  await page.getByLabel("New project").first().waitFor();
  expect(page.url()).not.toContain("passkey");
  await enter();
  await page.getByText("This link has expired or was already used.").waitFor();
  expect(errors).toEqual([]);
});

const BROKEN = { status: 400, body: "{}" };
const recordings = () => openai.calls.length;
const mic = () => page.getByRole("button", { name: "Dictate", exact: true }), stopRecording = () => page.getByRole("button", { name: "Stop recording" });
const loudness = () => page.locator(".meter i").evaluate((e) => Number(/scaleX\((.*)\)/.exec((e as HTMLElement).style.transform)?.[1]));
/** Records until the microphone has beeped, or for so long: what has no sound in it is not sent. */
const speak = async (ms?: number) => {
  await mic().click(); await stopRecording().waitFor();
  if (ms === undefined) await expect.poll(loudness, { interval: 20, timeout: 3000 }).toBeGreaterThan(0.4);
  await page.waitForTimeout(ms ?? 150);
};
/** Keeps every microphone the page opens, to see that each is let go. */
const watchMicrophones = () => page.evaluate(() => {
  const w = window as unknown as { tracks: MediaStreamTrack[]; opened?: boolean };
  w.tracks = [];
  if (w.opened) return;
  w.opened = true;
  const real = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
  navigator.mediaDevices.getUserMedia = async (c) => { const s = await real(c); w.tracks.push(...s.getTracks()); return s; };
});
const live = () => page.evaluate(() => (window as unknown as { tracks: MediaStreamTrack[] }).tracks.filter((t) => t.readyState === "live").length);

it("adds dictated words to the draft and its files, shows the real level, and sends nothing", async () => {
  await project("Speaking");
  await watchMicrophones();
  await page.locator('input[type="file"]').setInputFiles(files(1));
  await page.getByLabel("Remove f1.txt").waitFor();
  await field().fill("Typed before");
  await speak(0);
  expect(await live()).toBe(1);
  await expect.poll(loudness, { interval: 30 }).toBeGreaterThan(0.4);
  await expect.poll(() => page.locator(".dictating .time").innerText()).toBe("0:01");
  await shot("dictation-recording");
  await field().press("Enter");
  await page.locator(".composer").evaluate((f) => (f as HTMLFormElement).requestSubmit());
  expect(await page.getByRole("button", { name: "Send" }).isDisabled()).toBe(true);
  openai.holds = true;
  await stopRecording().click();
  await page.getByText("Transcribing").waitFor();
  expect(await live()).toBe(0);
  await shot("dictation-working");
  await field().fill("Typed before, and meanwhile");
  openai.holds = false;
  await expect.poll(() => field().inputValue()).toBe("Typed before, and meanwhile\nPress the red button.");
  expect(await chips().count()).toBe(1);
  expect(await page.locator(".mine").count()).toBe(0);
  expect(openai.calls.at(-1)).toMatchObject({ name: "recording.webm", languages: ["uk", "ru", "en"] });
  expect(openai.calls.at(-1)!.audio.length).toBeGreaterThan(1000);
  await field().press("Enter");
  await page.locator(".mine", { hasText: "Press the red button." }).waitFor();
  expect(errors).toEqual([]);
});

it("brings the words to the chat they were spoken in, once, whatever is open by then", async () => {
  await project("Two chats");
  await send("chat A");
  await newChat("Two chats");
  await send("chat B");
  const go = async (title: string) => { await row(title).locator(".main").click(); await page.locator(".mine", { hasText: title }).waitFor(); };
  await go("chat A");
  await watchMicrophones();
  await field().fill("draft of A");
  openai.holds = true;
  await speak();
  await go("chat B"); // leaving ends the recording
  await expect.poll(live).toBe(0);
  expect(await page.locator(".dictating").count()).toBe(0);
  await field().fill("draft of B");
  await go("chat A");
  await page.getByText("Transcribing").waitFor();
  await go("chat B");
  openai.holds = false;
  await page.waitForTimeout(800);
  expect(await field().inputValue()).toBe("draft of B");
  await go("chat A");
  expect(await field().inputValue()).toBe("draft of A\nPress the red button.");
  await newChat("Two chats"); // the same for a chat that does not exist yet
  await speak();
  await go("chat B");
  await page.waitForTimeout(800);
  expect(await field().inputValue()).toBe("draft of B");
  await newChat("Two chats");
  await expect.poll(() => field().inputValue()).toBe("Press the red button.");
  await field().fill("");
  expect(errors).toEqual([]);
});

it("keeps a recording that could not be written down, to try again or throw away", async () => {
  await project("Trying again");
  await field().fill("kept");
  openai.fails = BROKEN;
  await speak(); await stopRecording().click();
  await page.getByText("The recording could not be transcribed.").waitFor();
  await shot("dictation-failed");
  openai.fails = null;
  await page.getByLabel("Spoken language").selectOption("uk");
  await page.getByRole("button", { name: "Try again" }).click();
  await expect.poll(() => field().inputValue()).toBe("kept\nPress the red button.");
  const [failed, again] = openai.calls.slice(-2);
  expect(again!.languages).toEqual(["uk"]);
  expect(again!.audio.equals(failed!.audio)).toBe(true);
  await page.reload();
  await speak();
  expect(await page.getByLabel("Spoken language").inputValue()).toBe("uk");
  await page.getByLabel("Spoken language").selectOption("auto");
  await page.route("**/api/dictation**", (r) => r.abort());
  await stopRecording().click();
  await page.getByText("No connection to the server.").waitFor();
  await page.unroute("**/api/dictation**");
  await page.getByRole("button", { name: "Discard the recording" }).click();
  await mic().waitFor();
  // The server went back to the version before OpenAI while this page stayed open.
  await page.route("**/api/dictation**", (r) => r.fulfill({ contentType: "application/x-ndjson", body: '\n{"stage":"tidying"}\n{"text":"From the old one.","tidied":true}\n' }));
  await speak(); await stopRecording().click();
  await expect.poll(() => field().inputValue()).toBe("kept\nPress the red button.\nFrom the old one.");
  await page.unroute("**/api/dictation**");
  await field().fill("kept\nPress the red button.");
  expect(await field().inputValue()).toBe("kept\nPress the red button.");
  openai.says = "";
  await speak(); await stopRecording().click();
  await page.getByText("No speech was heard").waitFor();
  openai.says = "Press the red button.";
  await field().fill("");
  expect(errors).toEqual([]);
});

it("does not ask OpenAI about silence, but does about a quiet voice", async () => {
  await project("Silence");
  /** A microphone that hears a steady tone this loud. */
  const hears = (loud: number) => page.evaluate((gain) => {
    navigator.mediaDevices.getUserMedia = async () => {
      const c = new AudioContext(), tone = c.createOscillator(), volume = c.createGain(), out = c.createMediaStreamDestination();
      volume.gain.value = gain; tone.connect(volume).connect(out); tone.start();
      return out.stream;
    };
  }, loud);
  const before = recordings();
  await hears(0);
  await speak(500); await stopRecording().click();
  await page.getByText("No speech was heard").waitFor();
  expect([recordings(), await field().inputValue()]).toEqual([before, ""]);
  await hears(0.001);
  await speak(500); await stopRecording().click();
  await expect.poll(() => field().inputValue()).toBe("Press the red button.");
  expect(recordings()).toBe(before + 1);
  await field().fill("");
  await page.reload(); // the real microphone again
  expect(errors).toEqual([]);
});

it("lets the microphone go on every way out, and explains a refusal", async () => {
  await project("Letting go");
  await watchMicrophones();
  const before = recordings();
  await speak(); await page.getByRole("button", { name: "Cancel dictation" }).click();
  await mic().waitFor();
  expect(await live()).toBe(0);
  await mic().dblclick(); // the second press stops what the first one began, or does nothing; never two microphones
  await page.waitForTimeout(500);
  expect(await page.evaluate(() => (window as unknown as { tracks: unknown[] }).tracks.length)).toBe(2);
  if (await stopRecording().count()) await page.getByRole("button", { name: "Cancel dictation" }).click();
  await expect.poll(live).toBe(0);
  await expect.poll(() => mic().isEnabled()).toBe(true);
  const after = recordings();
  expect(after - before).toBeLessThanOrEqual(1);
  await field().fill("");
  // Given up while the browser still asks; the answer comes later.
  await page.evaluate(() => {
    const w = window as unknown as { allow(): void }, real = navigator.mediaDevices.getUserMedia.bind(navigator.mediaDevices);
    navigator.mediaDevices.getUserMedia = (c) => new Promise((done) => { w.allow = () => { navigator.mediaDevices.getUserMedia = real; done(real(c)); }; });
  });
  await mic().click();
  await page.getByText("Allow the microphone in the browser").waitFor();
  expect(await page.locator(".meter").count()).toBe(0);
  await page.getByRole("button", { name: "Cancel dictation" }).click();
  await page.evaluate(() => (window as unknown as { allow(): void }).allow());
  await page.waitForTimeout(400);
  expect(await live()).toBe(0);
  expect(await page.locator(".dictating").count()).toBe(0);
  // The microphone goes away by itself: what was said is kept.
  await speak();
  await page.evaluate(() => { const t = (window as unknown as { tracks: MediaStreamTrack[] }).tracks.at(-1)!; t.stop(); });
  await expect.poll(() => field().inputValue()).toBe("Press the red button.");
  await field().fill("");
  await page.evaluate(() => { navigator.mediaDevices.getUserMedia = () => Promise.reject(new DOMException("no", "NotAllowedError")); });
  await mic().click();
  await page.getByText("did not allow the microphone").waitFor();
  await mic().waitFor();
  expect(errors).toEqual([]);
});

it("ends the work on the server when dictation is cancelled in the page", async () => {
  await project("Giving up");
  openai.holds = true;
  const before = recordings();
  await speak(); await stopRecording().click();
  await expect.poll(recordings).toBe(before + 1);
  await page.getByRole("button", { name: "Cancel dictation" }).click();
  await expect.poll(() => openai.calls.at(-1)!.dropped).toBe(true);
  openai.holds = false;
  await page.waitForTimeout(300);
  expect(await field().inputValue()).toBe("");
  expect(errors).toEqual([]);
});

it("keeps every control in reach on a small phone while Claude works", async () => {
  await project("On a phone");
  await send("long work");
  await page.locator(".top", { hasText: "Done" }).waitFor();
  const dir = engineOf("on-a-phone");
  rmSync(join(dir, "done"), { force: true }); busy(dir, true);
  const agent = page.getByRole("button", { name: "Stop", exact: true });
  await agent.waitFor();
  const fits = async (name: string, width: number) => {
    const off = await page.locator(".composer .controls :is(button, select, .time, .meter, [role=status], [role=alert])").evaluateAll((all) => {
      const boxes = all.map((e) => ({ name: e.getAttribute("aria-label") ?? e.textContent, r: e.getBoundingClientRect() })), field = document.querySelector(".composer")!.getBoundingClientRect();
      return boxes.flatMap((a, i) => [...(a.r.left < field.left || a.r.right > field.right || a.r.bottom > innerHeight || a.r.width < 1 ? [`${a.name} is outside`] : []),
        ...boxes.slice(i + 1).filter((b) => a.r.left < b.r.right - 1 && b.r.left < a.r.right - 1 && a.r.top < b.r.bottom - 1 && b.r.top < a.r.bottom - 1).map((b) => `${a.name} covers ${b.name}`)]);
    });
    expect(off, `${name} at ${width}`).toEqual([]);
    expect(await page.locator(".composer .pill").evaluateAll((all) => all.filter((e) => e.scrollWidth > e.clientWidth).length), "words run out of the mode button").toBe(0);
    await shot(`dictation-${name}-${width}`);
  };
  if (await page.locator(".app.with-panel").count()) await page.getByRole("button", { name: "Hide the panel" }).click();
  for (const width of [320, 375]) {
    await page.setViewportSize({ width, height: 640 });
    await field().fill("also this");
    await page.waitForTimeout(300); // the list of chats slides away
    await fits("idle", width);
    await speak();
    await agent.waitFor();
    await fits("recording", width);
    openai.fails = { status: 401, body: "{}" }; openai.holds = true; // the longest explanation
    await stopRecording().click();
    await page.getByText("Transcribing").waitFor();
    await fits("working", width);
    openai.holds = false;
    await page.getByRole("button", { name: "Try again" }).waitFor();
    await fits("failed", width);
    openai.fails = null;
    await page.getByRole("button", { name: "Discard the recording" }).click();
  }
  await page.setViewportSize({ width: 1280, height: 800 });
  await field().fill("");
  busy(dir, false); writeFileSync(join(dir, "done"), "passed");
  await page.evaluate(() => localStorage.removeItem("run-panel"));
  expect(errors).toEqual([]);
});

it("never puts a recording into another message than the one it was spoken for", async () => {
  await project("One message");
  const fail = async () => { openai.fails = BROKEN; await speak(); await stopRecording().click(); await page.getByRole("button", { name: "Try again" }).waitFor(); openai.fails = null; };
  const again = () => page.getByRole("button", { name: "Try again" }).click();
  // A new chat with an empty field: left, opened again and typed in, it is still the same draft.
  await fail();
  await newChat("Speaking");
  await newChat("One message");
  await field().fill("opening words");
  await field().press("Enter");
  await page.getByText("Try the recording again or discard it, then send.").waitFor();
  await page.getByRole("button", { name: "Send" }).click();
  await page.waitForTimeout(300);
  expect(await page.locator(".mine").count()).toBe(0);
  await again();
  await expect.poll(() => field().inputValue()).toBe("opening words\nPress the red button.");
  await field().press("Enter");
  await page.locator(".mine", { hasText: "Press the red button." }).waitFor();
  expect(await field().inputValue()).toBe("");
  // In a chat, the draft is sent from a second tab, and the next one is begun there.
  await field().fill("second");
  await fail();
  const chat = page.url().split("/").at(-1)!;
  await newChat("One message");
  await page.evaluate((c) => localStorage.setItem(`draft:${c}`, JSON.stringify({ text: "third", files: [], id: crypto.randomUUID(), chat: c })), chat);
  await row("opening words").locator(".main").click();
  await expect.poll(() => field().inputValue()).toBe("third");
  await again();
  await page.getByText("has already been sent").waitFor();
  expect(await field().inputValue()).toBe("third");
  await page.getByRole("button", { name: "Discard the recording" }).click();
  await field().press("Enter");
  await page.locator(".mine", { hasText: "third" }).waitFor();
  expect(errors).toEqual([]);
});
