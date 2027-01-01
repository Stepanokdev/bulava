// Pictures of the deployed app: node tests/live/shots.mjs <out-dir>
import { chromium } from "@playwright/test";
import * as t from "./client.mjs";
const out = process.argv[2];
const [name, value] = (await t.login()).split("=");
const s = await t.state();
const by = (n) => s.projects.find((p) => p.name === n);
const work = s.chats.filter((c) => c.projectId === by(process.env.SHOT_PROJECT || "Live check work")?.id).at(-1);
const browser = await chromium.launch();
const errors = [];
async function page(width, height, scheme, path, act, file, mobile = false) {
  const ctx = await browser.newContext({ viewport: { width, height }, colorScheme: scheme, deviceScaleFactor: 2, isMobile: mobile, hasTouch: mobile });
  await ctx.addCookies([{ name, value, url: t.base, secure: true, httpOnly: true, sameSite: "Strict" }]);
  const p = await ctx.newPage();
  p.on("console", (m) => m.type() === "error" && errors.push(`${file}: ${m.text()}`)); p.on("pageerror", (e) => errors.push(`${file}: ${e}`));
  await p.goto(t.base + path); await p.waitForSelector(".app"); await p.waitForTimeout(1200);
  await act?.(p); await p.waitForTimeout(500);
  const wide = await p.evaluate(() => document.documentElement.scrollWidth - innerWidth);
  if (wide > 0) errors.push(`${file}: scrolls sideways by ${wide}`);
  await p.screenshot({ path: `${out}/${file}.png` }); await ctx.close();
}
await Promise.all([
  page(1440, 900, "dark", `/c/${work.id}`, null, "chat-dark"),
  page(1280, 800, "light", `/c/${work.id}`, (p) => p.getByRole("button", { name: /Codex/ }).last().click(), "run-light"),
  page(1280, 800, "dark", "/", (p) => p.getByLabel("New project").first().click(), "new-dark"),
  page(1280, 800, "dark", `/p/${work.projectId}`, null, "project-dark"),
  page(1280, 860, "light", "/", (p) => p.getByLabel("Settings", { exact: true }).click(), "settings-light"),
  page(390, 844, "dark", `/c/${work.id}`, null, "phone-chat", true),
  page(390, 844, "light", `/c/${work.id}`, (p) => p.getByLabel("Open menu").click(), "phone-menu", true),
  page(390, 844, "dark", `/c/${work.id}`, (p) => p.getByLabel("Run, changes and files").click(), "phone-run", true),
]);
await browser.close();
console.log(errors.length ? errors.join("\n") : "no page errors, nothing scrolls sideways");
process.exitCode = errors.length ? 1 : 0;
