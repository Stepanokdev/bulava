import { ExternalLink, X } from "lucide-react";
import type { UpdateView } from "../../shared/types.ts";
import { Markdown } from "./Markdown.tsx";
import { Icon } from "./ui.tsx";

/** Beside the work, not over it: a draft keeps the focus. Closing it is "later", as in the Mac app. */
export function UpdateNotice({ update, running, answer }: { update: UpdateView; running: string; answer(how: "later" | "skip"): void }) {
  return (
    <section className="update" role="region" aria-label="Update available">
      <header><h2 role="status">Bulava {update.version} is available</h2><Icon label="Remind me later" onClick={() => answer("later")}><X /></Icon></header>
      <p className="hint">This server runs {running}.</p>
      {update.notes && <div className="notes" tabIndex={0}><Markdown text={update.notes} /></div>}
      <p><a href="https://bulava.app/changelog/" target="_blank" rel="noreferrer noopener">All changes<ExternalLink /></a></p>
      <p className="hint">It is not installed from here. The steps are in the README of Bulava Web, under “Deployment”.</p>
      <div className="buttons"><button type="button" className="button" onClick={() => answer("later")}>Remind me later</button><button type="button" className="button quiet" onClick={() => answer("skip")}>Skip this version</button></div>
    </section>
  );
}
