import type { ModelChoice, PartialRun, Pipeline, RunSettings, Snapshot } from "../../shared/types.ts";
import { depthOf, entryOf } from "../../shared/types.ts";
import { EFFORTS, MODES, modeNote } from "./words.ts";
import { Toggle } from "./ui.tsx";

const depthName = (level: string) => EFFORTS[level] ?? level;
const label = (m: ModelChoice) => (m.version ? `${m.name} · ${m.version}` : m.name);
/** What a message will run on, in a few words: "Opus 5.6 medium". */
export const runsOn = (list: ModelChoice[], id: string, effort: string, who: string) => {
  const model = entryOf(list, id);
  return `${model.version ?? (id ? model.name : who)} ${depthName(depthOf(model, effort)).toLowerCase()}`.trim();
};

function Pick({ label, value, set, children }: { label: string; value: string; set(v: string): void; children: React.ReactNode }) {
  return <label className="pick"><span>{label}</span><select value={value} onChange={(e) => set(e.target.value)}>{children}</select></label>;
}

function Engine({ title, list, model, effort, set }: { title: string; list: ModelChoice[]; model: string; effort: string; set(p: { model?: string; effort: string }): void }) {
  const entry = entryOf(list, model), known = list.includes(entry);
  const option = (m: ModelChoice) => <option key={m.id} value={m.id}>{label(m)}</option>;
  const group = (g: ModelChoice["group"]) => list.filter((m) => m.group === g);
  return (
    <fieldset><legend>{title}</legend>
      <Pick label="Model" value={model} set={(v) => set({ model: v, effort: effort && depthOf(entryOf(list, v), effort) === effort ? effort : "" })}>
        {group(undefined).map(option)}
        {!known && option(entry)}
        {group("newest").length > 0 && <optgroup label="Newest of each">{group("newest").map(option)}</optgroup>}
        {group("fixed").length > 0 && <optgroup label="A fixed version">{group("fixed").map(option)}</optgroup>}
      </Pick>
      {entry.levels.length > 0 && <Pick label="Effort" value={effort && depthOf(entry, effort)} set={(v) => set({ effort: v })}>
        <option value="">Automatic · {depthName(entry.level)}</option>
        {entry.levels.map((l) => <option key={l} value={l}>{depthName(l)}</option>)}
      </Pick>}
    </fieldset>
  );
}

/** The same controls for a chat, a project and the defaults: each only says what it changes. */
export function RunFields({ run, models, change }: { run: RunSettings; models: Snapshot["models"]; change(p: PartialRun): void }) {
  return (
    <div className="run-fields">
      <div className="mode">
        <Pick label="Mode" value={run.pipeline} set={(v) => change({ pipeline: v as Pipeline })}>{Object.entries(MODES).map(([v, t]) => <option key={v} value={v}>{t}</option>)}</Pick>
        <p className="hint" aria-live="polite">{modeNote(run.pipeline, run.review)}</p>
      </div>
      <Engine title="Claude does the work" list={models.claude} model={run.claudeModel} effort={run.claudeEffort} set={(p) => change({ ...(p.model !== undefined && { claudeModel: p.model }), claudeEffort: p.effort })} />
      <Engine title="Codex reviews it" list={models.codex} model={run.codexModel} effort={run.codexEffort} set={(p) => change({ ...(p.model !== undefined && { codexModel: p.model }), codexEffort: p.effort })} />
      <Toggle label="Codex review" note="Codex reads the finished work and can send it back for changes." on={run.review} set={(review) => change({ review })} />
    </div>
  );
}
