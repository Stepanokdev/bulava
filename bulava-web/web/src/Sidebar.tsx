import { useMemo, useState } from "react";
import { Archive, ArchiveRestore, ChevronRight, Folder, FolderPlus, LoaderCircle, Plus, Search, Settings, SlidersHorizontal, X } from "lucide-react";
import type { ChatView, ProjectView, Snapshot, UsageWindow } from "../../shared/types.ts";
import { api } from "./api.ts";
import { Icon } from "./ui.tsx";
import { isActive, wantsPerson, when } from "./words.ts";
import type { Route } from "./App.tsx";

const VISIBLE = 6;

export function Dot({ chat }: { chat: ChatView }) {
  if (wantsPerson(chat.phase)) return <i className="dot warn" role="img" aria-label="Needs you" />;
  if (isActive(chat.phase)) return <i className="dot live" role="img" aria-label="Working" />;
  if (chat.phase === "interrupted") return <i className="dot bad" role="img" aria-label="Interrupted" />;
  if (chat.unread) return <i className="dot new" role="img" aria-label="Unread" />;
  return null;
}

export function Sidebar({ state, route, go, act, open, close, onNewProject, onSettings, onProject }: {
  state: Snapshot; route: Route; go(r: Route): void; act(p: Promise<unknown>): void; open: boolean; close(): void;
  onNewProject(): void; onSettings(): void; onProject(p: ProjectView): void;
}) {
  const [query, setQuery] = useState("");
  const q = query.trim().toLowerCase();
  const projects = useMemo(() => {
    const latest = (p: ProjectView) => Math.max(p.createdAt, ...state.chats.filter((c) => c.projectId === p.id).map((c) => c.updatedAt));
    return [...state.projects].sort((a, b) => latest(b) - latest(a));
  }, [state]);
  const running = state.chats.filter((c) => isActive(c.phase)).length;
  return (
    <nav className={`sidebar ${open ? "open" : ""}`} aria-label="Projects and chats">
      <div className="brand">
        <img src="/mark.svg" alt="" width="26" height="26" /><strong>bulava</strong>
        <Icon label="Close menu" className="only-narrow" onClick={close}><X /></Icon>
      </div>
      <label className="search"><Search /><input type="search" placeholder="Find a project or chat" aria-label="Find a project or chat" value={query} onChange={(e) => setQuery(e.target.value)} /></label>
      <div className="section"><span>Projects</span><Icon label="New project" onClick={onNewProject}><Plus /></Icon></div>
      <div className="projects">
        {projects.map((p) => {
          const chats = state.chats.filter((c) => c.projectId === p.id && (!q || p.name.toLowerCase().includes(q) || c.title.toLowerCase().includes(q)));
          if (q && !chats.length && !p.name.toLowerCase().includes(q)) return null;
          return <Group key={p.id} project={p} chats={chats} route={route} go={go} act={act} settings={() => onProject(p)} searching={!!q} />;
        })}
        {!projects.length && <button type="button" className="add-first" onClick={onNewProject}><FolderPlus />Create project</button>}
      </div>
      <footer>
        <Limits name="Claude" five={state.usage.claude?.five} seven={state.usage.claude?.seven} />
        <Limits name="Codex" five={state.usage.codex?.five} seven={state.usage.codex?.seven} />
        <div className="foot-row"><i className={`dot ${running ? "live" : "off"}`} /><span>{running ? `Running: ${running}` : "Nothing is running"}</span><Icon label="Settings" onClick={onSettings}><Settings /></Icon></div>
      </footer>
    </nav>
  );
}

function Limits({ name, five, seven }: { name: string; five?: UsageWindow; seven?: UsageWindow }) {
  if (!five && !seven) return null;
  const one = (label: string, w?: UsageWindow) => w && (
    <span className={w.used >= 95 ? "bad" : w.used >= 80 ? "warn" : ""} title={w.resetsAt ? `Resets ${when(w.resetsAt)}` : undefined}>{label} <b>{w.used}%</b></span>
  );
  return <div className="limits"><span>{name}</span>{one("5 h", five)}{one("week", seven)}</div>;
}

function Group({ project, chats, route, go, act, settings, searching }: { project: ProjectView; chats: ChatView[]; route: Route; go(r: Route): void; act(p: Promise<unknown>): void; settings(): void; searching: boolean }) {
  const [all, setAll] = useState(false);
  const [archives, setArchives] = useState(false);
  const live = chats.filter((c) => !c.archived), archived = chats.filter((c) => c.archived);
  const shown = all || searching ? live : live.filter((c, i) => i < VISIBLE || c.id === route.chat || wantsPerson(c.phase) || isActive(c.phase));
  const here = route.project === project.id && !route.chat;
  return (
    <section className="group">
      <div className={`row project ${here ? "selected" : ""}`}>
        <button type="button" className="main" title={project.path} onClick={() => (project.state === "ready" ? go({ project: project.id }) : settings())}>
          {project.state === "cloning" ? <LoaderCircle className="spin" /> : <Folder />}<span>{project.name}</span>{project.state === "failed" && <i className="dot bad" role="img" aria-label="Clone failed" />}
        </button>
        <span className="tools"><Icon label={`Settings for ${project.name}`} onClick={settings}><SlidersHorizontal /></Icon>
          {project.state === "ready" && <Icon label={`New chat in ${project.name}`} onClick={() => go({ project: project.id })}><Plus /></Icon>}</span>
      </div>
      {shown.map((c) => <Row key={c.id} chat={c} selected={route.chat === c.id} go={go} act={act} />)}
      {live.length > shown.length && <button type="button" className="more" onClick={() => setAll(true)}>{live.length - shown.length} more</button>}
      {archived.length > 0 && <button type="button" className="more" aria-expanded={archives} onClick={() => setArchives(!archives)}><ChevronRight className={archives ? "down" : ""} />Archive, {archived.length}</button>}
      {(archives || searching) && archived.map((c) => <Row key={c.id} chat={c} selected={route.chat === c.id} go={go} act={act} />)}
    </section>
  );
}

function Row({ chat, selected, go, act }: { chat: ChatView; selected: boolean; go(r: Route): void; act(p: Promise<unknown>): void }) {
  return (
    <div className={`row chat ${selected ? "selected" : ""} ${chat.unread ? "unread" : ""}`}>
      <button type="button" className="main" aria-current={selected ? "page" : undefined} title={chat.title} onClick={() => go({ project: chat.projectId, chat: chat.id })}><span>{chat.title || "New chat"}</span><Dot chat={chat} /></button>
      <span className="tools"><Icon label={chat.archived ? "Restore from archive" : "Archive"} onClick={() => act(api("PATCH", `/chats/${chat.id}`, { archived: !chat.archived }))}>{chat.archived ? <ArchiveRestore /> : <Archive />}</Icon></span>
    </div>
  );
}
