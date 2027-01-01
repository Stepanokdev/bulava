import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { ArrowUp, ChevronDown, FileText, LoaderCircle, Mic, Paperclip, Square, X } from "lucide-react";
import type { Attachment, ChatView, PartialRun, ProjectView, RunSettings, Snapshot } from "../../shared/types.ts";
import { MAX_FILES } from "../../shared/types.ts";
import { api, upload } from "./api.ts";
import { Dictating } from "./Dictate.tsx";
import { leave, rebind, remind, start, stop, useDictation } from "./dictation.ts";
import { added, fresh, keep, load, onAdded, slotOf, stored } from "./draft.ts";
import { RunFields, runsOn } from "./RunSettings.tsx";
import { Icon, useDismiss } from "./ui.tsx";
import { MODES, canStop, errorText } from "./words.ts";

export interface ComposerProps {
  project: ProjectView; chat?: ChatView; state: Snapshot; act(p: Promise<unknown>): void; notice(text: string): void;
  created(chatId: string): void; handed: Handover | null;
}
/** Something given to the field from outside it: files dropped on the page, or a message taken back. */
export interface Handover { dropped?: File[]; restored?: { text: string; files: Attachment[] } }
/** The page keeps the last one while chats are switched; each is acted on once. */
const taken = new WeakSet<Handover>();

/** Mounted once per chat or project (`key`), so one chat's words never appear in another. */
export function Composer({ project, chat, state, act, notice, created, handed }: ComposerProps) {
  const slot = slotOf(project.id, chat?.id);
  const [draft, setDraft] = useState(() => { const d = load(slot, chat?.id); if (!stored(slot)) rebind(slot, d.id); return d; });
  const [run, setRun] = useState<PartialRun>({});
  const [sending, setSending] = useState(false);
  const [loading, setLoading] = useState(0);
  const [panel, setPanel] = useState(false);
  const field = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const pop = useDismiss<HTMLDivElement>(panel, () => setPanel(false));
  const made = useRef(!!chat);
  const spoken = useDictation(slot);
  /** Words are still on their way, and a message sent now would leave without them. */
  const dictating = !!spoken && spoken.phase !== "failed";
  const wide = () => matchMedia("(min-width: 800px)").matches;

  useEffect(() => keep(slot, draft), [slot, draft]);
  useEffect(() => { if (wide()) field.current?.focus(); }, []);
  // Written at once: a chat opened in the same moment would take the change away with this field.
  const id = useRef(draft.id);
  id.current = draft.id;
  useEffect(() => onAdded(slot, (text, spokenFor) => { if (id.current !== spokenFor) return false; flushSync(() => setDraft((d) => added(d, text))); const f = field.current; if (f && wide()) { f.focus(); f.setSelectionRange(f.value.length, f.value.length); } if (f) f.scrollTop = f.scrollHeight; return true; }), [slot]);
  useEffect(() => () => leave(slot), [slot]);
  useEffect(() => {
    if (!handed || taken.has(handed)) return;
    taken.add(handed);
    const { dropped, restored } = handed;
    if (restored) { setDraft((d) => ({ ...d, text: [restored.text, d.text].filter(Boolean).join("\n\n"), files: [...restored.files, ...d.files] })); field.current?.focus(); }
    if (dropped && !chat?.archived) void attach(dropped);
  }, [handed]);
  useLayoutEffect(() => { const f = field.current; if (!f) return; f.style.height = "auto"; f.style.height = `${Math.min(f.scrollHeight, window.innerHeight * 0.4)}px`; }, [draft.text, chat?.archived]);

  const settings: RunSettings = { ...state.defaults, ...project.run, ...chat?.run, ...run };
  const change = (p: PartialRun) => (chat ? act(api("PATCH", `/chats/${chat.id}`, { run: p })) : setRun({ ...run, ...p }));

  const ensure = async () => {
    if (made.current) return;
    await api("POST", `/projects/${project.id}/chats`, { id: draft.chat });
    made.current = true;
  };
  const attach = async (files: File[]) => {
    if (draft.files.length + loading + files.length > MAX_FILES) { notice(`A message can have up to ${MAX_FILES} files. Not added: ${files.length}.`); return; }
    setLoading((n) => n + files.length);
    for (const file of files) {
      try { await ensure(); const a = await upload(draft.chat, file); setDraft((d) => ({ ...d, files: [...d.files, a] })); }
      catch (e) { notice(`${file.name}: ${errorText(e)}`); }
      finally { setLoading((n) => n - 1); }
    }
  };
  const full = !!draft.text.trim() || draft.files.length > 0;
  const send = async () => {
    if (!full || sending || loading || dictating) return;
    if (spoken) return remind(slot);
    setSending(true);
    try {
      await ensure();
      if (!chat && Object.keys(run).length) await api("PATCH", `/chats/${draft.chat}`, { run });
      await api("POST", `/chats/${draft.chat}/messages`, { id: draft.id, text: draft.text, attachments: draft.files });
      keep(slot, fresh());
      if (chat) setDraft(fresh(chat.id)); else created(draft.chat);
    } catch (e) { notice(errorText(e)); }
    finally { setSending(false); }
  };
  const working = !!chat && canStop(chat.phase);
  const claude = runsOn(state.models.claude, settings.claudeModel, settings.claudeEffort, "Claude");
  const codex = settings.review || settings.pipeline !== "plain" ? runsOn(state.models.codex, settings.codexModel, settings.codexEffort, "Codex") : "";
  const models = [claude, codex, !settings.review && "no review"].filter(Boolean).join(", ");

  if (chat?.archived) return <div className="composer-wrap"><div className="closed"><span>This chat is archived.</span><button type="button" className="button" onClick={() => act(api("PATCH", `/chats/${chat.id}`, { archived: false }))}>Restore</button></div></div>;
  return (
    <div className="composer-wrap">
      <form className="composer" onSubmit={(e) => { e.preventDefault(); void send(); }}>
        {(draft.files.length > 0 || loading > 0) && <div className="chips">
          {draft.files.map((a) => <span key={a.id} className="chip"><FileText /><span>{a.name}</span><Icon label={`Remove ${a.name}`} onClick={() => setDraft({ ...draft, files: draft.files.filter((x) => x.id !== a.id) })}><X /></Icon></span>)}
          {loading > 0 && <span className="chip"><LoaderCircle className="spin" />Uploading</span>}
        </div>}
        <textarea ref={field} rows={1} value={draft.text} placeholder={chat ? "Message" : "What needs to be done?"} aria-label="Message" onChange={(e) => setDraft({ ...draft, text: e.target.value })}
          onPaste={(e) => { const files = [...e.clipboardData.files]; if (files.length) { e.preventDefault(); void attach(files); } }}
          onKeyDown={(e) => {
            // Enter that confirms a composed character is not Enter; on a phone it is a new line.
            if (e.key !== "Enter" || e.shiftKey || e.altKey || e.nativeEvent.isComposing || e.keyCode === 229) return;
            if (!wide() && !e.metaKey && !e.ctrlKey) return;
            e.preventDefault(); void send();
          }} />
        <div className="controls">
          <input ref={picker} type="file" multiple hidden onChange={(e) => { void attach([...(e.target.files ?? [])]); e.target.value = ""; }} />
          {spoken ? <Dictating slot={slot} now={spoken} /> : <>
          <Icon label="Attach files" onClick={() => picker.current?.click()}><Paperclip /></Icon>
          <div className="pill-wrap" ref={pop}>
            <button type="button" className="pill" aria-expanded={panel} aria-haspopup="dialog" onClick={() => setPanel(!panel)}>
              <span>{MODES[settings.pipeline]}</span><small>{models}</small><ChevronDown />
            </button>
            {panel && <div className="popover" role="dialog" aria-label="Mode and models for this chat"><RunFields run={settings} models={state.models} change={change} />
              {chat?.settingsPending && <p className="hint">The model and effort will change with the next message, once the current work is finished.</p>}</div>}
          </div>
          <span className="where" title={project.path}>{project.path.split("/").pop()}{chat?.branch ? `, ${chat.branch}` : ""}</span>
          </>}
          {spoken?.phase === "recording" ? <Icon label="Stop recording" className="recording" onClick={() => stop(slot)}><Square fill="currentColor" /></Icon>
            : spoken?.phase !== "failed" && <Icon label="Dictate" disabled={dictating || sending} onClick={() => void start(slot, draft.id)}><Mic /></Icon>}
          {working && <button type="button" className="round" aria-label="Stop" title="Stop" onClick={() => act(api("POST", `/chats/${chat.id}/stop`, {}))}><Square fill="currentColor" /></button>}
          {(!working || full && !dictating) && <button type="submit" className="round" aria-label="Send" title="Send" disabled={!full || sending || loading > 0 || dictating}>{sending ? <LoaderCircle className="spin" /> : <ArrowUp />}</button>}
        </div>
      </form>
    </div>
  );
}
