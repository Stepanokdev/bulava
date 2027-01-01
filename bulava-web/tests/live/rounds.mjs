// A task in which both read first, Codex sends the work back and then accepts it: the steps against the engine's own journal.
// Needs SERVER=root@HOST to read that journal.
import { execFileSync } from "node:child_process";
import { readRun } from "../../shared/run.ts";
import * as t from "./client.mjs";
await t.login();
const p = await t.project("Live check rounds", { claudeModel: "haiku", codexEffort: "low", pipeline: "adaptive-peer" });
const slug = (await t.state()).projects.find((x) => x.id === p).path.split("/").pop(), c = await t.chat(p);
const id = await t.send(c, `Create two files and commit them: one.txt with the word one, and two.txt with the word two. Both are required, and work without two.txt must not be accepted.
This is also a check of the review itself, so the order matters. Claude: first create and commit only one.txt and hand the work in as finished. Create and commit two.txt only after Codex has sent the work back for it.`);
const seen = [];
let watching = true;
const watch = (async () => { while (watching) { const { phase } = await t.chatState(c); if (phase !== seen.at(-1)) seen.push(phase); await t.pause(300); } })();
const end = await t.settled(c, 900);
watching = false; await watch;
const data = (await t.items(c)).find((i) => i.id === `run:${id}`)?.data;
const raw = execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, `cat /home/bulava/.claude/supervisor/instances/${slug}-*/run-events.jsonl`], { encoding: "utf8" }).split("\n").filter(Boolean).map((l) => JSON.parse(l));
// Counted from the raw lines, apart from the code under test.
const real = [];
for (const l of raw) {
  if (l.stage !== "gate.review") continue;
  if (l.state === "running" && (!real.length || real.at(-1)[1])) real.push([l.round, undefined, undefined]);
  if (l.state === "retrying") real.at(-1).splice(1, 2, "returned", l.findings);
  if (l.state === "verified") real.at(-1)[1] = "approved";
}
const run = readRun(data, end.phase), shown = run.rounds.map((r) => [r.round, r.state, r.findings]);
t.check("both read the task first", raw.some((l) => l.stage === "peer-claude" && l.state === "done") && raw.some((l) => l.stage === "peer-codex" && l.state === "done"), raw);
t.check("Codex sent it back and then accepted it", real.some((r) => r[1] === "returned") && real.at(-1)?.[1] === "approved" && end.phase === "done", [end.phase, real]);
t.check("the rounds and findings are those of the journal", JSON.stringify(shown) === JSON.stringify(real), { shown, real });
t.check("every step has ended", !run.rows.flat().some((s) => ["running", "queued"].includes(s.state)), run.rows);
t.check("it is called done once, at the end", seen.indexOf("done") === seen.length - 1, seen);
await t.finish();
