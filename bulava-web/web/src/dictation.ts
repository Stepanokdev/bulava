/** Dictation outlives the field it was started from: the words go to that draft, whatever chat is open when they are ready. */
import { useSyncExternalStore } from "react";
import { DICTATION_LANGUAGES, MAX_DICTATION_SECONDS, type DictationLanguage } from "../../shared/types.ts";
import { transcribe } from "./api.ts";
import { addToDraft } from "./draft.ts";
import { errorText } from "./words.ts";

export type Dictation =
  | { phase: "asking" }
  | { phase: "recording"; since: number; /** How loud it is now, 0 to 1, from the microphone itself. */ level(): number }
  | { phase: "working" }
  | { phase: "failed"; error: string };
interface Job { view: Dictation; /** The draft it is spoken for. */ draft: string; cancel: AbortController; stop?(): void; audio?: Blob }

const jobs = new Map<string, Job>(), readers = new Set<() => void>();
let say = (_: string) => {};
export const onSaid = (f: (text: string) => void) => { say = f; };
const leaving = (e: BeforeUnloadEvent) => e.preventDefault();

/** False when the job was cancelled meanwhile: then nothing it brings may be shown or written. */
function show(slot: string, job: Job, view: Dictation | null): boolean {
  if (jobs.get(slot) !== job) return false;
  if (view) job.view = view; else jobs.delete(slot);
  // The recording is only in this page's memory.
  if (jobs.size) addEventListener("beforeunload", leaving); else removeEventListener("beforeunload", leaving);
  readers.forEach((f) => f());
  return true;
}
const subscribe = (f: () => void) => { readers.add(f); return () => { readers.delete(f); }; };
export const useDictation = (slot: string) => useSyncExternalStore(subscribe, () => jobs.get(slot)?.view ?? null);

export const language = (): DictationLanguage => { const l = localStorage.getItem("dictation-language") as DictationLanguage; return DICTATION_LANGUAGES.includes(l) ? l : "auto"; };
export const setLanguage = (l: string) => localStorage.setItem("dictation-language", l);

const FORMATS = ["audio/webm;codecs=opus", "audio/mp4", "audio/ogg;codecs=opus"];
const refusal = (e: unknown) => {
  const name = e instanceof DOMException ? e.name : "";
  return name === "NotAllowedError" || name === "SecurityError" ? "The browser did not allow the microphone. Allow it for this site in the browser settings." : name === "NotFoundError" ? "No microphone was found."
    : name === "NotReadableError" ? "The microphone could not be opened. Another program may be using it." : "This browser could not start recording.";
};

/** Called straight from the press: a phone gives sound to a page only then. */
export async function start(slot: string, draft: string): Promise<void> {
  if (jobs.has(slot)) return;
  const job: Job = { view: { phase: "asking" }, draft, cancel: new AbortController() };
  const cancelled = job.cancel.signal;
  jobs.set(slot, job);
  show(slot, job, job.view);
  let stream: MediaStream | undefined, sound: AudioContext | undefined;
  const release = () => { stream?.getTracks().forEach((t) => t.stop()); if (sound?.state !== "closed") void sound?.close(); };
  cancelled.addEventListener("abort", release);
  try {
    sound = new AudioContext();
    stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    if (cancelled.aborted) return release(); // answered after the wait was given up
    const meter = sound.createAnalyser(), wave = new Float32Array(meter.fftSize);
    sound.createMediaStreamSource(stream).connect(meter);
    const mimeType = FORMATS.find((f) => MediaRecorder.isTypeSupported(f));
    const recorder = new MediaRecorder(stream, { ...(mimeType ? { mimeType } : {}), audioBitsPerSecond: 48_000 });
    const parts: Blob[] = [];
    const limit = window.setTimeout(() => { job.stop?.(); say(`The recording stopped at ${MAX_DICTATION_SECONDS / 60} minutes.`); }, MAX_DICTATION_SECONDS * 1000);
    recorder.ondataavailable = (e) => { if (e.data.size) parts.push(e.data); };
    // Also when the microphone itself goes away, on a call or an unplugged headset: what was said until then is kept.
    recorder.onstop = () => {
      clearTimeout(limit);
      release();
      if (cancelled.aborted) return;
      job.audio = new Blob(parts, { type: recorder.mimeType });
      void read(slot, job);
    };
    job.stop = () => { if (recorder.state !== "inactive") recorder.stop(); };
    recorder.start();
    show(slot, job, { phase: "recording", since: Date.now(), level: () => {
      meter.getFloatTimeDomainData(wave);
      const loud = Math.sqrt(wave.reduce((sum, x) => sum + x * x, 0) / wave.length);
      return Math.min(1, Math.max(0, 1 + Math.log10(loud + 1e-6) / 2.5)); // quiet room near 0, close speech near 0.7
    } });
  } catch (e) {
    release();
    if (show(slot, job, null)) say(refusal(e));
  }
}

async function read(slot: string, job: Job): Promise<void> {
  if (!show(slot, job, { phase: "working" })) return;
  try {
    const text = await transcribe(job.audio!, language(), job.cancel.signal);
    if (text && jobs.get(slot) === job && !addToDraft(slot, job.draft, text)) { show(slot, job, { phase: "failed", error: "The draft this was spoken for has already been sent." }); return; }
    if (!show(slot, job, null)) return;
    if (!text) say("No speech was heard in the recording.");
  } catch (e) { show(slot, job, { phase: "failed", error: errorText(e) }); }
}

/** An empty draft gets a new id each time its field is opened; it is still the one that was spoken for. */
export const rebind = (slot: string, draft: string) => { const job = jobs.get(slot); if (job) job.draft = draft; };
/** Said in the row itself: a notice would cover the buttons it is about. */
export const remind = (slot: string) => { const job = jobs.get(slot); if (job) show(slot, job, { phase: "failed", error: "Try the recording again or discard it, then send." }); };
/** Ends the recording and has it written down. */
export const stop = (slot: string) => jobs.get(slot)?.stop?.();
export const retry = (slot: string) => { const job = jobs.get(slot); if (job?.view.phase === "failed") void read(slot, job); };
export function cancel(slot: string): void { const job = jobs.get(slot); if (job && show(slot, job, null)) job.cancel.abort(); }
/** The field is going away: nobody would see that the microphone is still on. */
export const leave = (slot: string) => { if (jobs.get(slot)?.view.phase === "asking") cancel(slot); else stop(slot); };
export const cancelAll = () => { for (const slot of [...jobs.keys()]) cancel(slot); };
