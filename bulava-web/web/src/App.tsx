import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { CircleAlert, FolderPlus, LoaderCircle, Menu, PanelRight, Pencil, X } from "lucide-react";
import type { Item, ProjectView, Snapshot } from "../../shared/types.ts";
import { ApiError, api, listen, onSignedOut, type Link } from "./api.ts";
import { Composer, type Handover } from "./Composer.tsx";
import { Conversation } from "./Conversation.tsx";
import { cancelAll, onSaid } from "./dictation.ts";
import { Login, invited } from "./Login.tsx";
import { NewProject, ProjectSettings, SettingsDialog } from "./Dialogs.tsx";
import { Panel, type Tab } from "./Panel.tsx";
import { Sidebar } from "./Sidebar.tsx";
import { UpdateNotice } from "./Update.tsx";
import { Icon } from "./ui.tsx";
import { errorText, phaseText, phaseTone, wantsPerson } from "./words.ts";

const wide = () => matchMedia("(min-width: 1200px)").matches;
export interface Route { project?: string; chat?: string }
const readRoute = (): Route => { const [, kind, id] = location.pathname.split("/"); return kind === "c" && id ? { chat: id } : kind === "p" && id ? { project: id } : {}; };

export function App() {
  const [signed, setSigned] = useState<boolean | null>(null);
  useEffect(() => { onSignedOut(() => setSigned(false)); if (invited()) return setSigned(false); void api("GET", "/state").then(() => setSigned(true), (e) => setSigned(e instanceof ApiError && e.status === 401 ? false : true)); }, []);
  // Opened in a tab that already shows the page, such a link changes only the part after "#" and loads nothing.
  useEffect(() => { const look = () => { if (invited()) location.reload(); }; addEventListener("hashchange", look); return () => removeEventListener("hashchange", look); }, []);
  if (signed === null) return <div className="splash"><LoaderCircle className="spin" /></div>;
  return signed ? <Workspace signOut={() => { cancelAll(); void api("POST", "/logout", {}).catch(() => {}).finally(() => setSigned(false)); }} /> : <Login done={() => setSigned(true)} />;
}

function Workspace({ signOut }: { signOut(): void }) {
  const [state, setState] = useState<Snapshot | null>(null);
  const [route, setRoute] = useState<Route>(readRoute);
  const [store, setStore] = useState<{ chat: string | null; items: Map<string, Item>; loaded: boolean }>({ chat: null, items: new Map(), loaded: false });
  const [link, setLink] = useState<Link>("connecting");
  const [menu, setMenu] = useState(false);
  const [panel, setPanel] = useState(() => wide() && localStorage.getItem("run-panel") !== "0");
  const [tab, setTab] = useState<Tab>("run");
  const [page, setPage] = useState<string>();
  const [dialog, setDialog] = useState<"new" | "settings" | { project: string } | null>(null);
  const [notice, setNotice] = useState("");
  const [news, setNews] = useState(false);
  const [handed, setHanded] = useState<(Handover & { slot: string }) | null>(null);
  const [renaming, setRenaming] = useState<string | null>(null);

  const go = useCallback((r: Route) => { history.pushState(null, "", r.chat ? `/c/${r.chat}` : r.project ? `/p/${r.project}` : "/"); setRoute(r); setMenu(false); setRenaming(null); }, []);
  useEffect(() => { const back = () => setRoute(readRoute()); addEventListener("popstate", back); return () => removeEventListener("popstate", back); }, []);

  // A chat is only listened to once the server knows it: a link to one that is gone is not retried for ever.
  const known = !!state?.chats.some((c) => c.id === route.chat);
  const chatId = known ? route.chat! : null;
  useEffect(() => {
    setStore({ chat: chatId, items: new Map(), loaded: false });
    return listen(chatId, {
      state: (s) => { setState(s); setPage((first) => first ?? s.page); }, link: setLink,
      items: (list) => setStore((s) => { if (s.chat !== chatId) return s; const items = new Map(s.items); for (const i of list) if (i.deleted) items.delete(i.id); else items.set(i.id, i); return { chat: chatId, items, loaded: true }; }),
    });
  }, [chatId]);
  const items = useMemo(() => [...store.items.values()].sort((a, b) => a.at - b.at || a.seq - b.seq), [store]);

  const chat = state?.chats.find((c) => c.id === chatId);
  const project = state?.projects.find((p) => p.id === (chat?.projectId ?? route.project));
  useEffect(() => { if (chat?.unread && document.visibilityState === "visible") void api("PATCH", `/chats/${chat.id}`, { seen: true }).catch(() => {}); }, [chat?.id, chat?.unread, chat?.updatedAt]);
  const waiting = state?.chats.filter((c) => wantsPerson(c.phase) && !c.archived).length ?? 0;
  useEffect(() => { document.title = `${waiting ? `(${waiting}) ` : ""}${chat?.title || project?.name || "Bulava"}`; }, [waiting, chat?.title, project?.name]);

  const timer = useRef(0);
  const say = useCallback((text: string) => { setNotice(text); clearTimeout(timer.current); timer.current = window.setTimeout(() => setNotice(""), 7000); }, []);
  useEffect(() => onSaid(say), [say]);
  const act = useCallback((p: Promise<unknown>) => { p.catch((e) => say(errorText(e))); }, [say]);
  // Closing it where it covers the chat says nothing about a window that has room for both.
  const showPanel = (v: boolean) => { setPanel(v); if (wide()) localStorage.setItem("run-panel", v ? "1" : "0"); };

  if (!state) return <div className="splash"><LoaderCircle className="spin" />{link === "lost" && <p>No connection to the server, trying again.</p>}</div>;
  const slot = chat?.id ?? project?.id ?? "";
  const edited: ProjectView | undefined = typeof dialog === "object" && dialog ? state.projects.find((p) => p.id === dialog.project) : undefined;
  return (
    <div className={`app ${panel && project ? "with-panel" : ""}`} onDragOver={(e) => { if (e.dataTransfer.types.includes("Files")) e.preventDefault(); }}
      onDrop={(e) => { if (!e.dataTransfer.files.length) return; e.preventDefault(); setHanded({ dropped: [...e.dataTransfer.files], slot }); }}>
      {menu && <div className="shade" onClick={() => setMenu(false)} />}
      <Sidebar state={state} route={{ project: project?.id, chat: chat?.id }} go={go} act={act} open={menu} close={() => setMenu(false)} onNewProject={() => setDialog("new")} onSettings={() => setDialog("settings")} onProject={(p) => setDialog({ project: p.id })} />
      <main className="content">
        <header className="top">
          <Icon label="Open menu" className="only-narrow" onClick={() => setMenu(true)}><Menu /></Icon>
          {chat && renaming !== null ? <form className="rename" onSubmit={(e) => { e.preventDefault(); act(api("PATCH", `/chats/${chat.id}`, { title: renaming })); setRenaming(null); }}><input autoFocus aria-label="Chat name" value={renaming} maxLength={160} onChange={(e) => setRenaming(e.target.value)} onKeyDown={(e) => { if (e.key === "Escape") setRenaming(null); }} onBlur={() => setRenaming(null)} /></form>
            : <div className="title"><h1>{chat ? chat.title || "New chat" : project?.name ?? "Bulava"}</h1><p>{chat ? <><span>{project?.name}. </span><span className={`state ${phaseTone(chat.phase)}`}><i className={`dot ${phaseTone(chat.phase)}`} />{phaseText(chat, state)}</span></> : project ? "New chat" : ""}</p></div>}
          {chat && renaming === null && <Icon label="Rename chat" onClick={() => setRenaming(chat.title)}><Pencil /></Icon>}
          {project?.state === "ready" && <Icon label={panel ? "Hide the panel" : chat ? "Run, changes and files" : "Files"} aria-pressed={panel} onClick={() => showPanel(!panel)}><PanelRight /></Icon>}
        </header>
        {!!page && !!state.page && page !== state.page && <p className="banner new" role="status">This page has been updated.<button type="button" onClick={() => location.reload()}>Reload</button></p>}
        {link === "lost" && <p className="banner" role="status"><LoaderCircle className="spin" />Connection lost, reconnecting. Work on the server continues.</p>}
        {chat && project ? <Conversation items={items} loaded={store.loaded && store.chat === chat.id} project={project} link={link} showSteps={panel && tab === "run" ? undefined : () => { setTab("run"); showPanel(true); }} chat={chat} state={state} go={go} act={act} restore={(restored) => setHanded({ restored, slot })} />
          : project ? <div className="start">
            {project.state === "cloning" ? <p className="now" role="status"><LoaderCircle className="spin" />Downloading the repositories</p>
              : project.state === "failed" ? <p className="fault download" role="alert"><CircleAlert /><span><strong>Download failed.</strong>{project.error}</span></p>
              : <>
                {project.error && <p className="fault download warn" role="status"><CircleAlert /><span><strong>Some repositories could not be downloaded. The rest are in place.</strong>{project.error}</span></p>}
                <h2>{project.name}</h2><p>Describe the task. Claude will do it in this folder{({ ...state.defaults, ...project.run }).review ? `, and ${({ ...state.defaults, ...project.run }).pipeline === "review-team" ? "a Codex team" : "Codex"} will review the result` : ""}.</p></>}
          </div>
          : route.chat || route.project ? <div className="start"><h2>Nothing here</h2><p>This chat or project was removed from the list.</p></div>
          : <div className="start"><img src="/mark.svg" alt="" width="52" height="52" /><h2>{state.projects.length ? "Choose a project or start a new one" : "Start with a project"}</h2><button type="button" className="button primary" onClick={() => setDialog("new")}><FolderPlus />New project</button></div>}
        {project?.state === "ready" && <Composer key={slot} project={project} chat={chat} state={state} act={act} notice={say} created={(id) => go({ project: project.id, chat: id })} handed={handed?.slot === slot ? handed : null} />}
      </main>
      {panel && project?.state === "ready" && <Panel key={`${slot}`} tab={tab} setTab={setTab} project={project} chat={chat} items={items} loaded={store.loaded && store.chat === chat?.id} state={state} link={link} close={() => showPanel(false)} />}
      {dialog === "new" && <NewProject close={() => setDialog(null)} done={(id) => { setDialog(null); go({ project: id }); }} />}
      {dialog === "settings" && <SettingsDialog state={state} close={() => setDialog(null)} act={act} signOut={signOut} news={() => { setDialog(null); setNews(true); }} />}
      {edited && <ProjectSettings key={edited.id} project={edited} state={state} act={act} close={() => setDialog(null)} removed={() => { setDialog(null); if (project?.id === edited.id) go({}); }} />}
      {state.update && (state.update.ask || news) && <UpdateNotice update={state.update} running={state.engineRelease} answer={(answer) => { setNews(false); act(api("POST", "/update", { answer })); }} />}
      {notice && <div className="toast" role="alert"><CircleAlert /><span>{notice}</span><Icon label="Close" onClick={() => setNotice("")}><X /></Icon></div>}
    </div>
  );
}
