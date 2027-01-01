// The defaults a new user gets: both read the task, and a Codex team reviews the work.
import * as t from "./client.mjs";
await t.login();
const p = await t.project("Live check full cycle");
const c = await t.chat(p);
await t.send(c, "Make a small index.html page: the heading “Weather” and a button that switches 21 degrees between °C and °F. One file, no libraries. Commit it.");
const seen = new Set();
await t.until("the end", async () => { const x = await t.chatState(c); seen.add(x.phase); return seen.size > 2 && ["done", "needsReview", "interrupted", "stopped"].includes(x.phase) && x; }, 560);
await t.settled(c, 300);
const list = await t.items(c), s = await t.chatState(c);
console.log("phases", [...seen].join(" "), "chat", c);
t.check("both read the task first", seen.has("preparing"), [...seen]);
t.check("ends done", s.phase === "done", s);
t.check("reviewed", list.some((i) => i.kind === "review"), list.map((i) => i.kind));
t.check("the file is there", (await t.ok("GET", `/projects/${p}/files`)).some((f) => f.name === "index.html"));
await t.finish();
