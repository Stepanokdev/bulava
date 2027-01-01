import { useEffect, useRef, useState } from "react";
import { LoaderCircle, X } from "lucide-react";
import type { DictationLanguage } from "../../shared/types.ts";
import { cancel, language, retry, setLanguage, type Dictation } from "./dictation.ts";
import { Icon } from "./ui.tsx";

const LANGUAGES: Record<DictationLanguage, string> = { auto: "Auto", uk: "Українська", ru: "Русский", en: "English" };
const clock = (ms: number) => { const s = Math.floor(ms / 1000); return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`; };

/** Stands in the row of controls while something is being dictated into this field. */
export function Dictating({ slot, now }: { slot: string; now: Dictation }) {
  const [spoken, setSpoken] = useState(language);
  const choice = <select aria-label="Spoken language" value={spoken} onChange={(e) => { setLanguage(e.target.value); setSpoken(language()); }}>{Object.entries(LANGUAGES).map(([v, name]) => <option key={v} value={v}>{name}</option>)}</select>;
  return (
    <div className={`dictating ${now.phase}`}>
      <Icon label={now.phase === "failed" ? "Discard the recording" : "Cancel dictation"} onClick={() => cancel(slot)}><X /></Icon>
      {now.phase === "recording" ? <><Meter now={now} />{choice}</>
        : now.phase === "failed" ? <><span role="alert">{now.error}</span>{choice}<button type="button" className="button" onClick={() => retry(slot)}>Try again</button></>
        : <span role="status">{now.phase === "working" && <LoaderCircle className="spin" />}{now.phase === "asking" ? "Allow the microphone in the browser" : "Transcribing"}</span>}
    </div>
  );
}

function Meter({ now }: { now: Extract<Dictation, { phase: "recording" }> }) {
  const bar = useRef<HTMLElement>(null), time = useRef<HTMLSpanElement>(null);
  useEffect(() => {
    let frame = 0;
    const draw = () => {
      if (bar.current) bar.current.style.transform = `scaleX(${now.level()})`;
      const t = clock(Date.now() - now.since);
      if (time.current && time.current.textContent !== t) time.current.textContent = t;
      frame = requestAnimationFrame(draw);
    };
    draw();
    return () => cancelAnimationFrame(frame);
  }, [now]);
  return <><span className="time" role="timer" aria-label="Recording" ref={time} /><span className="meter" aria-hidden="true"><i ref={bar} /></span></>;
}
