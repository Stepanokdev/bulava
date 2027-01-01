// The site serves the build made here, and the end of one chat (CHAT=<id>) says what the server knows about it. Only looks.
// A browser that had closed the panel before there was a Run tab still gets the steps.
import { readFileSync } from "node:fs";
import { chromium } from "@playwright/test";
import * as t from "./client.mjs";
const files = (html) => html.match(/assets\/[^"]+/g)?.sort().join(" ");
const served = files(await (await fetch(`${t.base}/`)).text());
t.check("the site serves this build", !!served && served === files(readFileSync("dist/web/index.html", "utf8")), served);
const [name, value] = (await t.login()).split("="), browser = await chromium.launch();
try {
  await Promise.all([1452, 390].map(async (width) => {
    const ctx = await browser.newContext({ viewport: { width, height: 900 } });
    await ctx.addCookies([{ name, value, url: t.base, secure: true, httpOnly: true, sameSite: "Strict" }]);
    await ctx.addInitScript(() => localStorage.setItem("panel", "0"));
    const p = await ctx.newPage();
    await p.route("**/api/**", (r) => (r.request().method() === "GET" ? r.continue() : r.abort()));
    await p.goto(`${t.base}/c/${process.env.CHAT}`); await p.locator(".now").waitFor(); await p.waitForTimeout(1000);
    const { phase } = await t.chatState(process.env.CHAT), line = (await p.locator(".now").innerText()).replace(/\s+/g, " ");
    t.check(`${width}: the last line fits the state`, (phase === "done") === line.startsWith("Claude replied"), { phase, line });
    if (width < 1200) await p.getByRole("button", { name: "Show steps" }).click();
    t.check(`${width}: the steps are there`, await p.locator(".rail > li").first().waitFor({ timeout: 5000 }).then(() => true, () => false));
    console.log(width, phase, line);
  }));
} finally { await browser.close(); }
await t.finish();
