import { useEffect, useMemo, useState } from "react";
import { ChevronRight, Download, File, Folder, GitCommitHorizontal, LoaderCircle, RotateCw, X } from "lucide-react";
import type { Changes, ChatView, FileEntry, Item, ProjectView, RepoSummary, Snapshot } from "../../shared/types.ts";
import { api, type Link } from "./api.ts";
import { RunTab } from "./Run.tsx";
import { Icon } from "./ui.tsx";
import { errorText, isActive, plural, size } from "./words.ts";

export type Tab = "run" | "changes" | "files";
export function Panel({ project, chat, close, tab: chosen, setTab, ...run }: { project: ProjectView; chat?: ChatView; tab: Tab; setTab(t: Tab): void; items: Item[]; loaded: boolean; state: Snapshot; link: Link; close(): void }) {
  const tab = chat ? chosen : "files";
  return (
    <aside className="panel" aria-label="Project">
      <header>
        <div role="tablist">{chat && <button type="button" role="tab" aria-selected={tab === "run"} onClick={() => setTab("run")}>Run</button>}{chat && <button type="button" role="tab" aria-selected={tab === "changes"} onClick={() => setTab("changes")}>Changes</button>}<button type="button" role="tab" aria-selected={tab === "files"} onClick={() => setTab("files")}>Files</button></div>
        <Icon label="Close panel" onClick={close}><X /></Icon>
      </header>
      {tab === "run" && chat ? <RunTab project={project} chat={chat} {...run} /> : tab === "changes" && chat ? <ChangesTab chat={chat} /> : <FilesTab project={project} />}
    </aside>
  );
}

function ChangesTab({ chat, repo }: { chat: ChatView; repo?: string }) {
  const [data, setData] = useState<Changes | null>(null);
  const [error, setError] = useState("");
  const [n, again] = useState(0);
  const active = isActive(chat.phase);
  useEffect(() => {
    let gone = false;
    const url = `/chats/${chat.id}/changes${repo ? `?repo=${encodeURIComponent(repo)}` : ""}`;
    const get = () => api<Changes>("GET", url).then((d) => { if (!gone) { setData(d); setError(""); } }, (e) => { if (!gone) setError(errorText(e)); });
    void get();
    const t = active ? setInterval(get, 6000) : 0;
    return () => { gone = true; clearInterval(t); };
  }, [chat.id, chat.phase, active, n, repo]);
  if (error) return <div className="empty"><p role="alert">{error}</p><button type="button" className="button" onClick={() => { setError(""); again(n + 1); }}><RotateCw />Try again</button></div>;
  if (!data) return <div className="empty" role="status" aria-label="Loading changes"><LoaderCircle className="spin" /></div>;
  if (repo) return <ChangeBody data={data} nested />;
  return (
    <div className="panel-body">
      {data.repos?.length ? <Repositories chat={chat} data={data} repos={data.repos} /> : <ChangeBody data={data} />}
    </div>
  );
}

function ChangeBody({ data, nested = false }: { data: Changes; nested?: boolean }) {
  const parts = useMemo(() => new Map((data.diff ?? "").split(/^(?=diff --git )/m).filter(Boolean).map((t) => [/^\+\+\+ b\/(.*)$/m.exec(t)?.[1] ?? /^--- a\/(.*)$/m.exec(t)?.[1] ?? /^diff --git a\/(.*?) b\//.exec(t)?.[1] ?? "", t])), [data]);
  return (
    <>
      {data.commits.length > 0 && <ul className="commits">{data.commits.map((c) => <li key={c.sha}><GitCommitHorizontal /><span>{c.subject}</span><code>{c.sha.slice(0, 7)}</code></li>)}</ul>}
      {!data.files.length && (!nested || !data.commits.length) && <div className="empty"><p>{data.base ? "Nothing has changed here yet." : "Changes will appear after the first message."}</p></div>}
      {data.files.length > 0 && <p className="total">{plural(data.files.length, "file", "files")} changed since the session began{!nested && data.branch && <>, branch <b>{data.branch}</b></>}</p>}
      {data.files.map((f) => <Diff key={f.path} name={f.path} added={f.added} removed={f.removed} status={f.status} text={parts.get(f.path) ?? ""} open={data.files.length <= 3} />)}
      {data.truncated && <p className="hint">Only part of the diff is shown: it is too large.</p>}
    </>
  );
}

function Repositories({ chat, data, repos }: { chat: ChatView; data: Changes; repos: RepoSummary[] }) {
  const [showRest, toggle] = useState(false);
  const changed = repos.filter((r) => r.files || r.commits);
  const rest = repos.filter((r) => !r.files && !r.commits);
  if (data.files.length || data.commits.length) {
    changed.push({
      path: "", branch: data.branch ?? "", files: data.files.length, commits: data.commits.length,
      added: data.files.reduce((sum, f) => sum + f.added, 0),
      removed: data.files.reduce((sum, f) => sum + f.removed, 0),
    });
  }
  return (
    <>
      {!changed.length && <div className="empty"><p>No changes in any repository or the project folder.</p></div>}
      {changed.map((repo) => <RepoRow key={repo.path} repo={repo} initial={changed.length === 1}>
        {repo.path ? <ChangesTab chat={chat} repo={repo.path} /> : <ChangeBody data={data} nested />}
      </RepoRow>)}
      {rest.length > 0 && <>
        <button type="button" className="fold repo-rest" aria-expanded={showRest} onClick={() => toggle(!showRest)}>
          <ChevronRight className={showRest ? "down" : ""} />{plural(rest.length, "repository", "repositories")} without changes
        </button>
        {showRest && <ul className="repo-list hint">{rest.map((r) => <li key={r.path}><span>{r.path}</span><span>{r.branch}</span></li>)}</ul>}
      </>}
    </>
  );
}

function RepoRow({ repo, initial, children }: { repo: RepoSummary; initial: boolean; children: React.ReactNode }) {
  const [open, setOpen] = useState(initial);
  return (
    <section className="repo">
      <button type="button" aria-expanded={open} onClick={() => setOpen(!open)}>
        <ChevronRight className={open ? "down" : ""} />
        <span>
          <strong>{repo.path || "Project folder"}</strong>
          {repo.branch && <span className="repo-branch" title={repo.branch}>{repo.branch}</span>}
          <span className="repo-stats">
            <span>{plural(repo.commits, "commit", "commits")}</span>
            <span>{plural(repo.files, "file", "files")}</span>
            <ins>+{repo.added}</ins><del>−{repo.removed}</del>
          </span>
        </span>
      </button>
      {open && <div className="repo-body">{children}</div>}
    </section>
  );
}

function Diff({ name, added, removed, status, text, open }: { name: string; added: number; removed: number; status: string; text: string; open: boolean }) {
  const [shown, setShown] = useState(open);
  const lines = shown ? text.replace(/\n$/, "").split("\n").slice(text.split("\n").findIndex((l) => l.startsWith("@@"))) : [];
  const usable = text.includes("\n@@");
  return (
    <section className="diff">
      <button type="button" aria-expanded={shown} onClick={() => setShown(!shown)}><ChevronRight className={shown ? "down" : ""} /><span title={name}>{name}</span>{status === "D" ? <small>deleted</small> : status === "A" ? <small>new</small> : null}{added > 0 && <ins>+{added}</ins>}{removed > 0 && <del>−{removed}</del>}</button>
      {shown && (usable ? <pre tabIndex={0}>{lines.slice(0, 1500).map((l, i) => l.startsWith("\\") ? null : <span key={i} className={l.startsWith("@@") ? "at" : l[0] === "+" ? "add" : l[0] === "-" ? "cut" : ""}>{l || " "}{"\n"}</span>)}</pre> : <p className="hint">Binary or empty file.</p>)}
    </section>
  );
}

function FilesTab({ project }: { project: ProjectView }) {
  const [path, setPath] = useState("");
  const [list, setList] = useState<FileEntry[] | null>(null);
  const [file, setFile] = useState<FileEntry | null>(null);
  const [error, setError] = useState("");
  useEffect(() => { setPath(""); setFile(null); }, [project.id]);
  useEffect(() => { let gone = false; setList(null); setError(""); api<FileEntry[]>("GET", `/projects/${project.id}/files?path=${encodeURIComponent(path)}`).then((l) => { if (!gone) setList(l); }, (e) => { if (!gone) setError(errorText(e)); }); return () => { gone = true; }; }, [project.id, path]);
  const crumbs = path ? path.split("/") : [];
  return (
    <div className="panel-body">
      <nav className="crumbs" aria-label="Path"><button type="button" onClick={() => { setPath(""); setFile(null); }}>{project.name}</button>{crumbs.map((c, i) => <button key={i} type="button" onClick={() => { setPath(crumbs.slice(0, i + 1).join("/")); setFile(null); }}>/ {c}</button>)}{file && <span>/ {file.name}</span>}</nav>
      {error && <div className="empty"><p>{error}</p></div>}
      {file ? <Preview project={project} file={file} /> : !list && !error ? <div className="empty"><LoaderCircle className="spin" /></div> :
        <ul className="listing">{list?.map((f) => <li key={f.path}><button type="button" onClick={() => (f.dir ? setPath(f.path) : setFile(f))}>{f.dir ? <Folder /> : <File />}<span>{f.name}</span>{!f.dir && <small>{size(f.size)}</small>}</button></li>)}{list?.length === 0 && <li className="hint">This folder is empty.</li>}</ul>}
    </div>
  );
}

function Preview({ project, file }: { project: ProjectView; file: FileEntry }) {
  const url = `/api/projects/${project.id}/file?path=${encodeURIComponent(file.path)}`;
  const image = /\.(png|jpe?g|gif|webp)$/i.test(file.name), video = /\.(mp4|webm)$/i.test(file.name);
  const [text, setText] = useState<string | null>(null);
  const big = file.size > 1 << 20;
  useEffect(() => { let gone = false; if (!image && !video && !big) fetch(url).then((r) => r.text()).then((t) => { if (!gone) setText(t); }, () => { if (!gone) setText(""); }); return () => { gone = true; }; }, [url]);
  return (
    <div className="preview">
      <a className="button" href={`${url}&download`}><Download />Download, {size(file.size)}</a>
      {image ? <img src={url} alt={file.name} /> : video ? <video src={url} controls /> : big || text?.includes("\0") ? <p className="hint">This file cannot be shown here, but you can download it.</p> : text === null ? <LoaderCircle className="spin" /> : <pre tabIndex={0}>{text}</pre>}
    </div>
  );
}
