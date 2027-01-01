// The command a chat manages the person's other chats with. Started by the "bulava-chat" file in the chat's own folder, which
// puts the socket and the chat's id first. Answers with JSON; the exit code is 0 only when the request was accepted.
import { randomUUID } from "node:crypto";
import { readFileSync } from "node:fs";
import { request } from "node:http";
import { parseArgs } from "node:util";

const USAGE = `bulava-chat projects                 the projects and their ids
bulava-chat list [PROJECT]           chats that are not archived, and what each is doing
bulava-chat show CHAT [--last N]     its state and last messages (10 unless N is given; --full: long ones whole)
bulava-chat create PROJECT           a new chat; its first message is read from standard input
bulava-chat send CHAT                a message to a chat, read from standard input
bulava-chat stop CHAT                interrupts its work and cancels what was not sent yet

create, send and stop take --id ID: repeat with the same one when no answer came, and nothing happens twice.
create and send take --file PATH instead of standard input.`;

const [socket, me, ...rest] = process.argv.slice(2);
const out = (value, code = 0) => { process.exitCode = code; process.stdout.write(`${JSON.stringify(value, null, 2)}\n`); };
const wrong = (why) => { console.error(`${why}\n\n${USAGE}`); process.exit(2); };

let args;
try { args = parseArgs({ args: rest, allowPositionals: true, options: { id: { type: "string" }, file: { type: "string" }, last: { type: "string" }, full: { type: "boolean" }, help: { type: "boolean" } } }); }
catch (e) { wrong(e.message); }
const { values: v, positionals: [command, target, ...extra] } = args;
if (v.help || !command) { console.log(USAGE); process.exit(0); }
if (extra.length) wrong("Too many arguments. The message goes to standard input.");
if (!target && !["projects", "list"].includes(command)) wrong(`${command}: which one?`);

const words = () => { try { return readFileSync(v.file ?? 0, "utf8"); } catch (e) { return wrong(`The message cannot be read: ${e.message}`); } };
const id = v.id ?? randomUUID(), to = encodeURIComponent(target ?? "");
const last = new URLSearchParams({ ...(v.last ? { last: v.last } : {}), ...(v.full ? { full: "" } : {}) });
const calls = {
  projects: () => ["GET", "/projects"],
  list: () => ["GET", target ? `/chats?project=${to}` : "/chats"],
  show: () => ["GET", `/chats/${to}?${last}`],
  create: () => ["POST", `/projects/${to}/chats`, { id, text: words() }],
  send: () => ["POST", `/chats/${to}/messages`, { id, text: words() }],
  stop: () => ["POST", `/chats/${to}/stop`, { id }],
};
if (!Object.hasOwn(calls, command)) wrong(`Unknown command: ${command}`);

const [method, path, body] = calls[command]();
const again = body ? { id, retry: `No answer came, so it is not known whether this was done. Repeat with --id ${id}.` } : {};
const data = body && Buffer.from(JSON.stringify(body));
const req = request({ socketPath: socket, method, path, timeout: 60_000, headers: { "x-bulava-chat": me, ...(data ? { "content-type": "application/json", "content-length": data.length } : {}) } }, (res) => {
  const parts = [];
  res.on("data", (p) => parts.push(p));
  res.on("error", (e) => out({ error: "network", message: e.message, ...again }, 1));
  res.on("end", () => {
    const answer = JSON.parse(Buffer.concat(parts).toString());
    if (res.statusCode === 200) out(answer); else out(res.statusCode >= 500 ? { ...answer, ...again } : answer, 1);
  });
});
req.on("timeout", () => req.destroy(new Error("no answer in a minute")));
req.on("error", (e) => out({ error: "network", message: e.message, ...again }, 1));
req.end(data);
