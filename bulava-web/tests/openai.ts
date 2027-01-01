/** A stand-in for OpenAI's transcription: a real HTTP server, so that what is sent and when a request ends is seen as OpenAI would see it. */
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";

export interface Heard { path: string; key: string; model: string; languages: string[]; fields: string[]; name: string; type: string; audio: Buffer; /** The other side went away before the answer. */ dropped: boolean }
export async function standIn() {
  const calls: Heard[] = [];
  const openai = {
    url: "", calls, says: "Press the red button.", holds: false,
    /** Instead of the words: a status and a body, or a broken connection. */
    fails: null as null | "drop" | { status: number; body: string },
    close: () => { server.closeAllConnections(); server.close(); },
  };
  const server = createServer(async (req, res) => {
    const parts: Buffer[] = [];
    for await (const part of req) parts.push(part as Buffer);
    const form = await new Response(Buffer.concat(parts), { headers: { "content-type": req.headers["content-type"]! } }).formData(), file = form.get("file") as File;
    const call: Heard = {
      path: `${req.method} ${req.url}`, key: req.headers.authorization ?? "", model: String(form.get("model")), languages: form.getAll("languages[]").map(String), fields: [...new Set(form.keys())].sort(),
      name: file.name, type: file.type, audio: Buffer.from(await file.arrayBuffer()), dropped: false,
    };
    res.on("close", () => { call.dropped = !res.writableFinished; });
    calls.push(call);
    while (openai.holds && !call.dropped) await new Promise((r) => setTimeout(r, 20));
    if (call.dropped) return;
    if (openai.fails === "drop") return void req.socket.destroy();
    res.writeHead(openai.fails?.status ?? 200, { "content-type": "application/json" });
    res.end(openai.fails?.body ?? JSON.stringify({ text: openai.says, languages: [] }));
  });
  await new Promise<void>((done) => server.listen(0, "127.0.0.1", done));
  openai.url = `http://127.0.0.1:${(server.address() as AddressInfo).port}/v1`;
  return openai;
}
