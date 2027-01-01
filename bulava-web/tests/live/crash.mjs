// A session that dies in the middle, a very long message, and the model a session really runs on.
// SERVER is an ssh address: the crash and the process list need the machine itself.
import { execFileSync } from "node:child_process";
import * as t from "./client.mjs";
const ssh = (cmd) => execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, cmd], { encoding: "utf8" });
await t.login();
const id = await t.project("Live check crash", { claudeModel: "haiku", pipeline: "plain", review: false });
const dir = (await t.state()).projects.find((p) => p.id === id).path.split("/").pop();
const c = await t.chat(id);
await t.send(c, "Remember the number 7319. Run in the terminal: sleep 100.");
await t.until("work", async () => (await t.chatState(c)).phase === "working", 60);
await t.pause(6000);
const args = () => ssh(`ps -u bulava -o args= | grep -- '--model' | grep -F '${dir}-' | grep -v grep | head -1`);
t.check("the session runs on the chosen model", /--model '?haiku/.test(args()), args().slice(0, 300));
ssh(`runuser -u bulava -- tmux -L bulava kill-session -t "$(runuser -u bulava -- tmux -L bulava ls -F '#S' | grep '^night-${dir}-')"`);
const s = await t.until("the break is noticed", async () => { const x = await t.chatState(c); return ["interrupted", "reviving"].includes(x.phase) && x; }, 20).catch(() => t.chatState(c));
t.check("a dead session is shown as interrupted", s.phase === "interrupted" || s.phase === "reviving", s);
await t.ok("PATCH", `/chats/${c}`, { run: { claudeModel: "sonnet", claudeEffort: "low" } });
const long = `Below is a long text, read all of it. ${"filler text ".repeat(17_000)}\nAt the very end: the code word is BIRCHBARK.\nReply with two words: the number I asked you to remember, and the code word.`;
await t.send(c, long);
await t.pause(4000);
await t.settled(c, 150);
const list = await t.items(c), last = t.said(list.slice(list.findLastIndex((i) => i.kind === "user")));
t.check("the next message brings the conversation back", /7319/.test(last), last);
t.check("a 200 KB message arrives whole", /BIRCHBARK/.test(last), last);
t.check("the changed model is really used", /--model '?sonnet/.test(args()) && /--effort '?low/.test(args()), args().slice(0, 300));
await t.finish();
