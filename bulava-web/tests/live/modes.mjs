// The two modes in which Codex reads the task first: one reviewer in one, a team of three in the other.
// The engine writes who reviewed into its log, so this needs SERVER=root@HOST.
import { execFileSync } from "node:child_process";
import * as t from "./client.mjs";
await t.login();
const log = () => execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, "grep -h -e 'review by a team' -e 'verdict=' /home/bulava/.claude/supervisor/supervisor.log || true"], { encoding: "utf8" });
async function run(pipeline) {
  const p = await t.project(`Live check mode ${pipeline}`, { claudeModel: "haiku", codexEffort: "low", pipeline });
  const slug = (await t.state()).projects.find((x) => x.id === p).path.split("/").pop(), c = await t.chat(p);
  await t.send(c, "Create hello.txt with the single word hello and commit it. Nothing else.");
  await t.until(`${pipeline}: both read the task first`, async () => (await t.chatState(c)).phase === "preparing", 60);
  const end = await t.settled(c, 500), mine = log().split("\n").filter((l) => l.includes(`[${slug}-`));
  t.check(`${pipeline}: reviewed and done`, end.phase === "done" && mine.some((l) => l.includes("verdict=")), [end.phase, mine]);
  t.check(`${pipeline}: ${pipeline === "review-team" ? "a team of three" : "one reviewer"}`, mine.some((l) => /review by a team: contract security state/.test(l)) === (pipeline === "review-team"), mine);
}
await Promise.all([run("adaptive-peer"), run("review-team")]);
await t.finish();
