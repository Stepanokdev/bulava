import { CircleAlert, CircleCheck, CircleHelp, CirclePause, CircleSlash } from "lucide-react";
import { readRun } from "../../shared/run.ts";
import type { ChatView, Item, ProjectView, Snapshot } from "../../shared/types.ts";
import type { Link } from "./api.ts";
import { headline, pick, useElapsed } from "./Run.tsx";
import { duration, phaseText, phaseTone, wantsPerson } from "./words.ts";

/** The last line of a chat: what goes on now, or how it ended. It is read from the state of the whole run, not from what was written last. */
export function Now({ items, chat, project, state, link, showSteps }: { items: Item[]; chat: ChatView; project: ProjectView; state: Snapshot; link: Link; showSteps?: () => void }) {
  const shown = pick(items, chat, project, state), data = shown?.data ?? null, lost = link === "lost";
  const tone = phaseTone(chat.phase);
  const time = useElapsed(data, chat.phase, lost);
  const line = data && tone === "live" ? headline(readRun(data, chat.phase), data, chat, state, false) : { text: phaseText(chat, state) };
  let { text, more } = line as { text: string; more?: string };
  let bad = tone === "bad";

  if (chat.phase === "idle") return null;
  if (chat.phase === "interrupted") { text = "The work was interrupted."; more = "Send a message and Claude will pick up from here."; }
  if (chat.phase === "done") {
    // A message that did not get through says so itself, and what came before it is not an answer to it.
    if (shown?.message.data.status !== "delivered") return null;
    const answer = items.slice(items.indexOf(shown.message)).findLast((i) => i.kind === "text");
    bad = answer?.kind === "text" && !!answer.data.error;
    text = bad ? "Claude stopped with an error" : answer ? "Claude replied" : "Done";
  }
  const stale = lost && tone === "live";
  const kind = stale ? "warn" : bad ? "bad" : tone;
  return (
    <div className={`now ${kind}`}>
      {kind === "live" ? <i className="dot live" /> : kind === "good" ? <CircleCheck /> : kind === "bad" ? <CircleAlert /> : wantsPerson(chat.phase) ? <CircleHelp /> : kind === "warn" ? <CirclePause /> : <CircleSlash />}
      <p role="status"><b>{stale ? `Connection lost. Last seen: ${text}` : text}</b>{more && !stale && <span>{more}</span>}</p>
      {data && time !== null && (tone === "live" || kind === "good") && <time>{tone === "live" ? "" : "Worked for "}{duration(time)}</time>}
      {data && showSteps && <button type="button" onClick={showSteps}>Show steps</button>}
    </div>
  );
}
