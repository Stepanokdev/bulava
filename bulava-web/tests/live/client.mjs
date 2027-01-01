// A small client of the deployed app, for checks against the real engine.
// BULAVA_URL and SERVER, an ssh address, come from the environment; nothing is printed or stored.
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { appendFileSync } from "node:fs";

export const base = process.env.BULAVA_URL;
let cookie = "";
/** A connection that was never made carried no request, so trying again cannot send anything twice. Any other failure stands. */
async function reach(url, init, tries = 2) {
  try { return await fetch(url, init); } catch (e) {
    if (e.cause?.code !== "UND_ERR_CONNECT_TIMEOUT" || !tries) throw e;
    console.log(`no connection to the server, trying again (${tries} left)`);
    return reach(url, init, tries - 1);
  }
}
export async function call(method, path, body, headers = {}) {
  const r = await reach(`${base}/api${path}`, {
    method, headers: { origin: base, cookie, ...(body === undefined ? {} : { "content-type": "application/json" }), ...headers },
    ...(body === undefined ? {} : { body: typeof body === "string" ? body : JSON.stringify(body) }),
  });
  return { status: r.status, headers: r.headers, body: await r.json().catch(() => null) };
}
export async function ok(method, path, body, tries = 10) {
  const r = await call(method, path, body);
  if (method === "GET" && r.status >= 502 && tries) { await pause(1000); return ok(method, path, body, tries - 1); } // a redeploy meanwhile
  if (r.status >= 300) throw new Error(`${method} ${path} → ${r.status} ${JSON.stringify(r.body)}`);
  return r.body;
}
/** A session made on the server for an hour: there is no finger here to confirm a passkey with. `finish` ends it. */
export async function login() {
  const token = execFileSync("ssh", ["-o", "BatchMode=yes", process.env.SERVER, "bulava-web session BulavaLiveCheck"], { encoding: "utf8" }).trim();
  cookie = `__Host-bulava=${token}`;
  return cookie;
}
export const state = () => ok("GET", "/state");
export async function chatState(id) { return (await state()).chats.find((c) => c.id === id); }

/** Reads a chat's items the way a page does: one stream from revision 0. */
export async function items(chat) {
  const ctl = new AbortController();
  const r = await reach(`${base}/api/events?chat=${chat}&rev=0`, { headers: { cookie }, signal: ctl.signal });
  let buf = "";
  for await (const chunk of r.body.pipeThrough(new TextDecoderStream())) {
    buf += chunk;
    const m = /event: items\ndata: (.*)\n\n/.exec(buf);
    if (m) { ctl.abort(); return JSON.parse(m[1]).sort((a, b) => a.at - b.at || a.seq - b.seq); }
  }
  throw new Error("stream ended");
}
export async function project(name, run) {
  const { id } = await ok("POST", "/projects", { name });
  if (process.env.BULAVA_MADE) appendFileSync(process.env.BULAVA_MADE, `${id}\n`); // for run.sh to clean up
  if (run) await ok("PATCH", `/projects/${id}`, { run });
  return id;
}
export async function chat(projectId) { return (await ok("POST", `/projects/${projectId}/chats`, { id: randomUUID() })).id; }
export async function send(chatId, text, id = randomUUID()) { await ok("POST", `/chats/${chatId}/messages`, { id, text, attachments: [] }); return id; }
export const pause = (ms) => new Promise((r) => setTimeout(r, ms));
export async function until(what, check, seconds = 180) {
  const end = Date.now() + seconds * 1000;
  for (;;) { const v = await check(); if (v) return v; if (Date.now() > end) throw new Error(`timed out: ${what}`); await pause(1000); }
}
const ACTIVE = ["sending", "queued", "preparing", "working", "verifying", "reviewing", "reviving", "question", "waitingTurn"];
export const settled = (id, seconds = 180) => until("the chat settles", async () => { let c = await chatState(id); return !ACTIVE.includes(c.phase) && (await pause(2500), c = await chatState(id), !ACTIVE.includes(c.phase)) && c; }, seconds);
export const said = (list) => list.filter((i) => i.kind === "text").map((i) => i.data.text).join("\n");
let failed = 0;
export function check(name, good, detail = "") { if (!good) failed++; console.log(`${good ? "PASS" : "FAIL"} ${name}${good && !process.env.VERBOSE ? "" : ` ${typeof detail === "string" ? detail : JSON.stringify(detail)}`}`); }
export const finish = async () => { process.exitCode = failed ? 1 : 0; if (cookie) await call("POST", "/logout", {}); };
