// The list comes from Claude Code's own catalogue, and a session starts on exactly what the page names.
import { execFileSync } from "node:child_process";
import * as t from "./client.mjs";
await t.login();
const { models } = await t.state(), auto = models.claude[0];
t.check("every family names its version", models.claude.filter((m) => m.group === "newest").length === 4 && models.claude.filter((m) => m.group === "newest").every((m) => m.version), models.claude);
t.check("there are fixed versions, and Automatic names one of them", models.claude.some((m) => m.group === "fixed" && m.name === auto.version), auto);
t.check("Codex models are listed", models.codex.length > 1, models.codex);
const bare = models.claude.find((m) => m.group === "fixed" && !m.levels.length);
async function run(name, claudeModel, right) {
  const p = await t.project(`Live check model ${name}`, { claudeModel, claudeEffort: "", pipeline: "plain", review: false });
  const dir = (await t.state()).projects.find((x) => x.id === p).path.split("/").pop(), c = await t.chat(p);
  await t.send(c, "Reply with one word: READY. Do not change any files.");
  await t.settled(c, 150);
  const args = execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, `ps -u bulava -o args= | grep -F '${dir}-' | grep -e '--session-id' -e '--resume' -e '--add-dir' | grep -v grep | head -1`], { encoding: "utf8" });
  t.check(`${name}: the session runs as shown`, args.length > 0 && right(args), args.slice(0, 400));
  t.check(`${name}: it answers`, /READY/.test(t.said(await t.items(c))));
}
await Promise.all([
  run("automatic", "", (a) => !/--model/.test(a) && new RegExp(`--effort '?${auto.level}\\b`).test(a)),
  bare && run("fixed", bare.id, (a) => new RegExp(`--model '?${bare.id}\\b`).test(a) && !/--effort/.test(a)),
]);
await t.finish();
