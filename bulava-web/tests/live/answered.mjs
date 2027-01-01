// Claude declares that it needs the person, the person answers, and the work goes on to its review instead of back to the old question.
// Needs SERVER=root@HOST to read what the engine gives the reviewer as the person's own words.
import { execFileSync } from "node:child_process";
import * as t from "./client.mjs";
await t.login();
const p = await t.project("Live check answered", { claudeModel: "sonnet", claudeEffort: "low", pipeline: "plain", codexEffort: "low" });
const slug = (await t.state()).projects.find((x) => x.id === p).path.split("/").pop(), c = await t.chat(p);
const ssh = (script) => execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, script], { encoding: "utf8" });
await t.send(c, "I will name a colour in my next message; only I can choose it. Do not use the AskUserQuestion tool and change no files yet. Declare the outcome needs_input with report-outcome, asking me for the colour, and stop.");
await t.until("the chat to ask for a person", async () => (await t.chatState(c)).phase === "needsReview", 180);
t.check("the chat waits for a person", true);

// A message that settles nothing: the engine asks Claude whether the question still stands, and the chat waits for the person again.
const asked = () => ssh(`cat /home/bulava/.claude/supervisor/instances/${slug}-*/run-events.jsonl`).includes("питаю в нього, чи воно ще стоїть");
t.check("nothing was asked again before the person wrote", !asked());
await t.send(c, "I have not chosen yet. Meanwhile, how much is 2+2? Just reply with the number, and do not run report-outcome for this message.");
await t.until("the engine to ask whether it still stands", async () => asked(), 120);
await t.until("the chat to wait again", async () => (await t.chatState(c)).phase === "needsReview" && (await t.pause(5000), (await t.chatState(c)).phase === "needsReview"), 120);
t.check("a question that still stands comes back, once the engine has asked about it", true);

const seen = [];
let watching = true;
const second = "Green. Write the word green into colour.txt and commit it.";
await t.send(c, second);
const watch = (async () => { while (watching) { const { phase } = await t.chatState(c); if (phase !== seen.at(-1)) seen.push(phase); await t.pause(300); } })();
await t.until("the answer to be taken", async () => seen.includes("working"), 60);
const end = await t.settled(c, 600);
watching = false; await watch;
const list = await t.items(c), review = list.findLast((i) => i.kind === "review");
t.check("the work went on and was finished", end.phase === "done", end);
t.check("the old question did not come back", !seen.slice(seen.indexOf("working")).includes("needsReview"), seen);
t.check("the work was reviewed", /^pass/i.test(review?.data.verdict ?? "") && review.data.state === "COMPLETE", review?.data);
const words = ssh(`I=$(echo /home/bulava/.claude/supervisor/instances/${slug}-*); python3 /opt/bulava-web/engine/bin/lib/director-words.py turns /home/bulava/.claude/projects/-opt-bulava-projects-${slug}/$(cat "$I/claude-session-id").jsonl`);
t.check("the reviewer is given both messages whole, and nothing of the engine's brief", words.includes("I will name a colour") && words.includes(second) && !/\[ЗАВЕРШЕННЯ\]|\[LANGUAGE\]/.test(words), words);
await t.finish();
