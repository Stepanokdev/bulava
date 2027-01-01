import type { Attachment, DictationEvent, DictationLanguage, Item, Snapshot } from "../../shared/types.ts";

export class ApiError extends Error {
  constructor(readonly status: number, readonly code: string, message: string, readonly seconds = 0) { super(message); }
}
let signedOut = () => {};
export const onSignedOut = (f: () => void) => { signedOut = f; };

export async function api<T = { ok: true }>(method: string, path: string, body?: unknown): Promise<T> {
  let r: Response;
  try {
    r = await fetch(`/api${path}`, { method, headers: body === undefined ? {} : { "Content-Type": "application/json" }, ...(body === undefined ? {} : { body: JSON.stringify(body) }) });
  } catch { throw new ApiError(0, "network", "No connection to the server."); }
  return parse<T>(r);
}
async function parse<T>(r: Response): Promise<T> {
  const data = await r.json().catch(() => ({}));
  if (r.ok) return data as T;
  if (r.status === 401 && data.error === "auth") signedOut();
  throw new ApiError(r.status, data.error ?? "server", data.message ?? "", data.seconds ?? 0);
}

export async function upload(chatId: string, file: File): Promise<Attachment> {
  let r: Response;
  try { r = await fetch(`/api/chats/${chatId}/uploads/${encodeURIComponent(file.name || "file")}`, { method: "PUT", body: file, headers: { "Content-Type": file.type || "application/octet-stream" } }); }
  catch { throw new ApiError(0, "network", "No connection to the server."); }
  return parse<Attachment>(r);
}

/** The words of a recording. Empty lines come before them while the server waits for the answer. */
export async function transcribe(audio: Blob, language: DictationLanguage, signal: AbortSignal): Promise<string> {
  let rest = "";
  try {
    const r = await fetch(`/api/dictation?language=${language}`, { method: "POST", body: audio, headers: { "Content-Type": audio.type || "application/octet-stream" }, signal });
    if (!r.ok || !r.body) return await parse(r);
    const reader = r.body.getReader(), decoder = new TextDecoder();
    for (;;) {
      const { done, value } = await reader.read();
      const lines = (rest + decoder.decode(value, { stream: !done })).split("\n");
      rest = lines.pop()!;
      for (const line of lines) {
        if (!line) continue;
        const e = JSON.parse(line) as DictationEvent;
        if ("error" in e) throw new ApiError(200, e.error, "");
        if ("text" in e) return e.text; // a server rolled back to an older version says first what it is doing
      }
      if (done) break;
    }
  } catch (e) { if (e instanceof ApiError) throw e; }
  throw new ApiError(0, "network", "No connection to the server.");
}

export type Link = "connecting" | "open" | "lost";
/** The live stream. The browser reconnects by itself and says which revision it had last. */
export function listen(chatId: string | null, on: { state(s: Snapshot): void; items(i: Item[]): void; link(l: Link): void }): () => void {
  let source: EventSource | null = null, timer = 0, rev = 0, closed = false;
  const open = () => {
    source = new EventSource(`/api/events${chatId ? `?chat=${chatId}&rev=${rev}` : ""}`);
    source.onopen = () => on.link("open");
    source.addEventListener("state", (e) => on.state(JSON.parse(e.data)));
    source.addEventListener("items", (e) => { rev = Number(e.lastEventId) || rev; on.items(JSON.parse(e.data)); });
    source.onerror = () => {
      on.link("lost");
      if (source?.readyState !== EventSource.CLOSED || closed) return;
      // Refused outright: signed out, or the service is restarting behind the proxy.
      timer = window.setTimeout(() => { void api("GET", "/state").catch(() => {}); open(); }, 2500);
    };
  };
  open();
  return () => { closed = true; window.clearTimeout(timer); source?.close(); };
}
