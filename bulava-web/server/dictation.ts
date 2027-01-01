/**
 * Speech to text: one request to OpenAI for each recording. The recording is never kept on disk, and neither the words nor
 * what OpenAI answers go to the log.
 */
import { spawn } from "node:child_process";
import { closeSync, existsSync, mkdtempSync, openSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { config } from "./config.ts";
import { DICTATION_LANGUAGES, MAX_DICTATION_SECONDS, type DictationEvent, type DictationLanguage } from "../shared/types.ts";

/** In a file and not in the environment: every agent started from here inherits that. */
const keyFile = join(config.privateDir, "openai-key");
/** Read for each recording, so a new key needs no restart. */
const key = () => { try { return readFileSync(keyFile, "utf8").trim(); } catch { return ""; } };
export const canDictate = () => !!key();
export function setSpeechKey(value: string): void {
  if (!/^[\x21-\x7e]+$/.test(value)) throw new Error("this is not an OpenAI key");
  writeFileSync(`${keyFile}.new`, value, { mode: 0o600 });
  renameSync(`${keyFile}.new`, keyFile);
}

/** By its first bytes: a browser does not always say what it recorded, and OpenAI goes by the name of the file. */
export function formatOf(audio: Uint8Array): "webm" | "ogg" | "mp4" | undefined {
  const head = Buffer.from(audio.subarray(0, 8)).toString("latin1");
  return head.startsWith("\x1a\x45\xdf\xa3") ? "webm" : head.startsWith("OggS") ? "ogg" : head.slice(4) === "ftyp" ? "mp4" : undefined;
}

const stopping = new AbortController();
/** For the end of the service: nobody is left to read the answer. */
export const stopDictation = () => stopping.abort();

const RATE = 8000;
/**
 * How long the recording really lasts, up to just over the limit, and whether there is any sound in it at all. Its own word for
 * the length is not taken: browsers leave it out. Only digital silence counts as none; a voice, however quiet, is OpenAI's to hear.
 */
function measure(audio: Uint8Array, signal: AbortSignal): Promise<{ seconds: number; sound: boolean }> {
  // An MP4 may have to be read from its end, which a pipe cannot do. The file is in memory where there is such a place, and has no name once it is open.
  const dir = mkdtempSync(join(existsSync("/dev/shm") ? "/dev/shm" : tmpdir(), "bulava-recording-")), file = join(dir, "r");
  let input: number;
  try { writeFileSync(file, audio, { mode: 0o600 }); input = openSync(file, "r"); } finally { rmSync(dir, { recursive: true }); }
  return new Promise((done, fail) => {
    const child = spawn("ffmpeg", ["-v", "quiet", "-nostdin", "-i", "/dev/stdin", "-vn", "-t", String(MAX_DICTATION_SECONDS + 20), "-ac", "1", "-ar", String(RATE), "-f", "s16le", "pipe:1"], { stdio: [input, "pipe", "ignore"], signal, killSignal: "SIGKILL" });
    closeSync(input);
    const parts: Buffer[] = [];
    child.stdout!.on("data", (b: Buffer) => parts.push(b));
    child.on("error", fail);
    child.on("close", () => {
      const pcm = Buffer.concat(parts);
      done({ seconds: pcm.length / 2 / RATE, sound: pcm.some((b) => b !== 0) });
    });
  });
}

const LANGUAGES = DICTATION_LANGUAGES.filter((l) => l !== "auto");

export async function dictate(audio: Uint8Array<ArrayBuffer>, language: DictationLanguage, signal: AbortSignal): Promise<DictationEvent> {
  const format = formatOf(audio);
  if (!format) return { error: "recording" };
  const end = AbortSignal.any([signal, stopping.signal, AbortSignal.timeout(120_000)]);
  const fail = (error: string, why: unknown): DictationEvent => { if (!signal.aborted) console.error(`dictation: ${why}`); return { error }; };
  try {
    const { seconds, sound } = await measure(audio, end);
    if (!seconds) return { error: "recording" };
    if (seconds > MAX_DICTATION_SECONDS + 15) return { error: "long" };
    if (!sound) return { text: "" }; // given silence, a speech model may make words up
  } catch (e) { return fail("speech", `the recording was not measured: ${(e as NodeJS.ErrnoException).code}`); }
  const form = new FormData();
  // No prompt and no keywords: compared on the same recordings, they spoiled as many file names as they mended.
  form.append("model", "gpt-transcribe");
  for (const l of language === "auto" ? LANGUAGES : [language]) form.append("languages[]", l);
  form.append("file", new Blob([audio], { type: `audio/${format}` }), `recording.${format}`);
  try {
    const r = await fetch(`${config.openaiUrl}/audio/transcriptions`, {
      method: "POST", headers: { Authorization: `Bearer ${key()}` }, body: form, signal: end,
    });
    const answer = await r.json().catch((e) => { if (e instanceof SyntaxError) return null; throw e; });
    if (r.ok) return typeof answer?.text === "string" ? { text: answer.text.trim() } : fail("speech", "OpenAI answered without a text");
    // The code alone: OpenAI's own message can quote the key.
    const code = String(answer?.error?.code ?? ""), kind = String(answer?.error?.type ?? ""), why = `OpenAI answered ${r.status} ${code.slice(0, 60)}`;
    if (r.status === 401 || r.status === 403 || code === "model_not_found") return fail("speechkey", why);
    if (kind === "insufficient_quota" || /quota|credit|_limit_exceeded$/.test(code) && code !== "rate_limit_exceeded") return fail("speechquota", why);
    return fail(r.status === 429 || r.status >= 500 ? "speechbusy" : "speech", why);
  } catch (e) {
    const { name, cause } = e as Error & { cause?: { code?: string } };
    return fail("speechbusy", `no answer from OpenAI: ${cause?.code ?? name}`);
  }
}
