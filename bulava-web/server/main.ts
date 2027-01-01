import { mkdirSync } from "node:fs";
import { serve } from "@hono/node-server";
import { createAgentApp, listenForAgents } from "./agent.ts";
import { Auth } from "./auth.ts";
import { config } from "./config.ts";
import { Store } from "./db.ts";
import { canDictate, dictate, setSpeechKey, stopDictation } from "./dictation.ts";
import { createApp } from "./http.ts";
import { Manager } from "./manager.ts";

process.umask(0o077);
mkdirSync(config.privateDir, { recursive: true, mode: 0o700 });
mkdirSync(config.sharedDir, { recursive: true, mode: 0o700 });
const store = new Store(config.privateDir);
const auth = new Auth(config.privateDir, store);

const typed = async () => { let input = ""; for await (const chunk of process.stdin) input += chunk; return input.replace(/\r?\n$/, ""); };
if (process.argv[2] === "set-password") {
  await auth.setPassword(await typed());
  console.log("password saved; every signed-in browser has to sign in again");
  process.exit(0);
}

if (process.argv[2] === "set-openai-key") {
  setSpeechKey((await typed()).trim());
  console.log("key saved; dictation uses it from the next recording on");
  process.exit(0);
}

// For deploy.sh: whether the recording on stdin gets through OpenAI, and why not.
if (process.argv[2] === "check-dictation") {
  const parts: Buffer[] = [];
  for await (const chunk of process.stdin) parts.push(chunk);
  const answer = canDictate() ? await dictate(new Uint8Array(Buffer.concat(parts)), "auto", new AbortController().signal) : { error: "nospeechkey" };
  if ("error" in answer) console.error(`dictation does not work: ${answer.error}`);
  process.exit("error" in answer ? 1 : 0);
}

if (process.argv[2] === "passkey-link") {
  console.log(auth.invite());
  process.exit(0);
}
// For the live checks: whoever can run this already owns the machine.
if (process.argv[2] === "session") {
  console.log(auth.issue(process.argv[3] ?? "", null, 3600_000));
  process.exit(0);
}

const manager = new Manager(store);
manager.start();
if (!auth.configured) console.warn("no password is set: nobody can sign in until `server.mjs set-password` is run");
let agents: Awaited<ReturnType<typeof listenForAgents>> | undefined;
const server = serve({ fetch: createApp(store, auth, manager).fetch, hostname: config.host, port: config.port }, () => {
  console.log(`bulava-web on ${config.host}:${config.port}`);
  // Only now: a second copy of this service never gets the port, so it cannot take the socket from the first.
  listenForAgents(createAgentApp(store, manager), config.agentSocket).then((s) => { agents = s; }, (e) => console.error("agents cannot manage chats:", e.message));
});

for (const signal of ["SIGTERM", "SIGINT"] as const) process.on(signal, () => {
  // Deliveries run in groups of their own and finish without this process.
  stopDictation();
  server.close();
  agents?.close();
  setTimeout(() => process.exit(0), 300).unref();
});
