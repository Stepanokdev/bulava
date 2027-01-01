// The agents see a page: Claude opens it in a browser and takes a screenshot, and Codex accepts the look having seen it.
import { execFileSync } from "node:child_process";
import * as t from "./client.mjs";
await t.login();
const p = await t.project("Live check browser", { claudeModel: "sonnet", pipeline: "plain", codexEffort: "low" });
const slug = (await t.state()).projects.find((x) => x.id === p).path.split("/").pop(), c = await t.chat(p);
const id = await t.send(c, "Create index.html: the heading “Tea timer” and a green Start button; a click on it changes its text to “Brewing”. Commit it. Open the page in the browser, click the button and check on a screenshot that it worked. Reply briefly.");
const end = await t.settled(c, 900), list = await t.items(c), run = list.find((i) => i.id === `run:${id}`)?.data;
const own = (cmd) => execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, cmd], { encoding: "utf8" });
const used = own(`cat /home/bulava/.claude/projects/-opt-bulava-projects-${slug}/*.jsonl | jq -r 'select(.type == "assistant") | .message.content[]? | select(.type == "tool_use") | .name'`).split("\n");
t.check("the work ends as done, without a question about the browser", end.phase === "done" && !list.some((i) => i.kind === "question"), end);
t.check("Claude clicked in the browser and took a screenshot", ["click", "take_screenshot"].every((n) => used.includes(`mcp__browser__${n}`)), used);
const review = run?.events.filter((e) => e.stage === "gate.review") ?? [];
t.check("Codex accepted it having seen how it looks", review.at(-1)?.state === "verified" && !/візуально не перевірено/.test(review.at(-1).note), review);
const log = own(`grep -h '${slug}-' /home/bulava/.claude/supervisor/supervisor.log`);
t.check("the reviewer had a browser of its own", log.includes("the reviewer has its own browser"), log.slice(-1500));
await t.finish();
