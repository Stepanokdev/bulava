// Several repositories in one project, with nothing said to the agent about how to treat them, and Docker of the agents' own.
// SHOTS=<folder> keeps pictures of the page.
import { execFileSync } from "node:child_process";
import { chromium } from "@playwright/test";
import * as t from "./client.mjs";
const [name, value] = (await t.login()).split("=");
const run = { claudeModel: "haiku", pipeline: "plain", codexEffort: "low" };
const A = "https://github.com/octocat/Hello-World", B = "https://github.com/octocat/Spoon-Knife";

async function empty() {
  const p = await t.project("Live check repos", run), c = await t.chat(p);
  await t.send(c, `Clone ${A} and ${B} here. In each of the two make a branch "upgrade", add a file UPGRADE.md with one line about it, and commit. Do not push. Reply briefly.`);
  const s = await t.settled(c, 420), got = await t.ok("GET", `/chats/${c}/changes`);
  t.check("work in an empty project with two clones ends as done", s.phase === "done", s);
  t.check("each repository shows the agent's work and nothing it came with", got.repos.length === 2 && got.repos.every((r) => r.branch === "upgrade" && r.commits >= 1 && r.files === 1 && r.added >= 1 && r.removed === 0), got.repos);
  t.check("the outer repository did not take them in", !got.files.some((f) => got.repos.some((r) => f.path.startsWith(r.path))) && !got.diff.includes("Subproject"), got.files);
  const one = await t.ok("GET", `/chats/${c}/changes?repo=${encodeURIComponent(got.repos[0].path)}`);
  t.check("a repository opens with its diff", one.diff.includes("UPGRADE.md") && one.commits.length === got.repos[0].commits, one);
  // A review may send the work back, so the agent's commits can be several; where they start is what GitHub has now.
  for (const [n, url] of [A, B].entries()) {
    const { base } = await t.ok("GET", `/chats/${c}/changes?repo=${encodeURIComponent(got.repos[n].path)}`);
    t.check(`${got.repos[n].path} is measured from the commit it was cloned at`, execFileSync("git", ["ls-remote", url, "HEAD"], { encoding: "utf8" }).startsWith(base), base);
  }
  const review = (await t.items(c)).find((i) => i.kind === "review");
  t.check("Codex reviewed work that is only in the inner repositories", !!review && review.data.reviewer.includes("codex"), review?.data ?? "none");
  await look(c);
  // The next chat starts from here.
  const d = await t.chat(p);
  await t.send(d, "Reply with one word: READY. Change nothing.");
  await t.settled(d, 240);
  const next = await t.ok("GET", `/chats/${d}/changes`);
  t.check("a new chat starts with nothing changed, and is not asked about the clones", next.repos.length === 2 && next.repos.every((r) => !r.commits && !r.files) && /READY/.test(t.said(await t.items(d))), next.repos);
}

/** The same on the page itself: the panel with both repositories, and Docker in the settings. */
async function look(c) {
  const browser = await chromium.launch(), page = await (await browser.newContext({ viewport: { width: 1280, height: 860 }, deviceScaleFactor: 2 })).newPage(), errors = [];
  try {
    page.on("pageerror", (e) => errors.push(String(e)));
    await page.context().addCookies([{ name, value, url: t.base, secure: true, httpOnly: true, sameSite: "Strict" }]);
    const shot = async (file) => { if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/${file}.png` }); };
    await page.goto(`${t.base}/c/${c}`);
    await page.locator(".panel, [aria-label='Run, changes and files']").first().waitFor();
    if (!(await page.getByRole("tab", { name: "Changes" }).isVisible())) await page.getByLabel("Run, changes and files").click();
    await page.getByRole("tab", { name: "Changes" }).click();
    await page.locator(".repo > button", { hasText: "Hello-World" }).click();
    await page.locator(".repo .diff", { hasText: "UPGRADE.md" }).waitFor();
    t.check("the page shows both repositories", (await page.locator(".repo strong").allInnerTexts()).join() === "Hello-World,Spoon-Knife");
    await shot("live-repos");
    await page.getByLabel("Settings", { exact: true }).click();
    await page.locator(".docker tbody tr").first().waitFor();
    await page.locator(".docker").scrollIntoViewIfNeeded();
    await shot("live-docker");
    t.check("no errors on the page", !errors.length, errors);
  } finally { await browser.close(); }
}

async function several() {
  const { id } = await t.ok("POST", "/projects", { name: "Live check several", url: `${A}\n${B}\nhttps://github.com/octocat/no-such-repository-here` });
  if (process.env.BULAVA_MADE) (await import("node:fs")).appendFileSync(process.env.BULAVA_MADE, `${id}\n`);
  const p = await t.until("the repositories download", async () => { const x = (await t.state()).projects.find((q) => q.id === id); return x.state !== "cloning" && x; }, 120);
  const files = (await t.ok("GET", `/projects/${id}/files`)).filter((f) => f.dir).map((f) => f.name);
  t.check("a project from three addresses has the two that exist and names the third", p.state === "ready" && files.join() === "Hello-World,Spoon-Knife" && /^no-such-repository-here: /.test(p.error), { ...p, files });
}

/** The agents' Docker is shared by every chat: this check asks about, and removes, only what carries its own name. */
const own = (script) => execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, `runuser -u bulava -- bash -c '${script}'`], { encoding: "utf8" }).trim();
async function docker() {
  t.check("the page knows the agents' Docker", !!(await t.ok("GET", "/docker")));
  const p = await t.project("Live check docker", { ...run, review: false }), c = await t.chat(p), name = `live-check-${Date.now()}`;
  const had = own("docker images -q nginx:alpine");
  try {
    await t.send(c, `Create compose.yml with the top-level "name: ${name}" and one service "web" from nginx:alpine, container_name ${name}, ports "18099:80", and ./site mounted to /usr/share/nginx/html. Put index.html with the word KIWI42 in site. Start it with docker compose, fetch http://127.0.0.1:18099 with curl, and also run: docker ps --format '{{.Names}}'. Leave it running. Reply with what curl returned and with the list of names.`);
    await t.settled(c, 300);
    const said = t.said(await t.items(c));
    t.check("an agent starts a service and reaches it", /KIWI42/.test(said), said);
    t.check("it runs in the agents' Docker, and the page counts it", own(`docker ps -q --filter name=${name}`) !== "" && (await t.ok("GET", "/docker")).running >= 1);
    t.check("the agent sees none of the server's containers", said.includes(name) && !/traefik/i.test(said), said);
    await t.send(c, "Now take it down with docker compose down and reply DOWN.");
    await t.pause(3000); await t.settled(c, 180);
    t.check("and it goes away", own(`docker ps -aq --filter name=${name}`) === "");
  } finally {
    const mine = `--filter label=com.docker.compose.project=${name}`;
    own(`docker ps -aq --filter name=${name} | xargs -r docker rm -f; docker network ls -q ${mine} | xargs -r docker network rm`);
    // Without force: an image that another chat has begun to use stays.
    if (!had) own("docker rmi nginx:alpine || true");
  }
}

for (const r of await Promise.allSettled([empty(), several(), docker()])) if (r.status === "rejected") t.check("no step broke", false, String(r.reason));
await t.finish();
