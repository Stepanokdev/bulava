import { useEffect, useState, type FormEvent } from "react";
import type { DockerUse, PartialRun, ProjectView, Snapshot } from "../../shared/types.ts";
import { api } from "./api.ts";
import { AccessFields } from "./Access.tsx";
import { RunFields } from "./RunSettings.tsx";
import { Dialog } from "./ui.tsx";
import { errorText } from "./words.ts";

function useForm(work: () => Promise<void>) {
  const [error, setError] = useState(""), [busy, setBusy] = useState(false);
  const submit = async (e: FormEvent) => { e.preventDefault(); setError(""); setBusy(true); try { await work(); } catch (x) { setError(errorText(x)); } finally { setBusy(false); } };
  return { error, busy, submit };
}

export function NewProject({ close, done }: { close(): void; done(id: string): void }) {
  const [kind, setKind] = useState<"new" | "clone" | "folder">("new");
  const [name, setName] = useState(""), [url, setUrl] = useState(""), [folder, setFolder] = useState("");
  const [folders, setFolders] = useState<string[]>([]);
  const several = kind === "clone" && new Set(url.split(/\s+/).filter(Boolean)).size > 1;
  useEffect(() => { void api<string[]>("GET", "/folders").then((f) => { setFolders(f); setFolder(f[0] ?? ""); }, () => {}); }, []);
  const { error, busy, submit } = useForm(async () => done((await api<{ id: string }>("POST", "/projects", kind === "folder" ? { folder } : kind === "clone" ? { url, name } : { name })).id));
  return (
    <Dialog title="New project" onClose={close}>
      <form onSubmit={submit}>
        <div className="tabs" role="tablist">
          <button type="button" role="tab" aria-selected={kind === "new"} onClick={() => setKind("new")}>From scratch</button>
          <button type="button" role="tab" aria-selected={kind === "clone"} onClick={() => setKind("clone")}>From a repository</button>
          {folders.length > 0 && <button type="button" role="tab" aria-selected={kind === "folder"} onClick={() => setKind("folder")}>Folder on the server</button>}
        </div>
        {kind === "clone" && <label className="field">Repository address or addresses
          <textarea required autoFocus rows={3} value={url} onChange={(e) => setUrl(e.target.value)}
            placeholder={"https://github.com/user/api\nhttps://github.com/user/web"} autoCapitalize="off" autoCorrect="off" spellCheck={false} />
        </label>}
        {kind === "folder" ? <label className="field">Folder<select value={folder} onChange={(e) => setFolder(e.target.value)}>{folders.map((f) => <option key={f}>{f}</option>)}</select></label>
          : <label className="field">{kind === "clone" && !several ? "Name, if you want a different one" : "Name"}<input required={kind === "new" || several} autoFocus={kind === "new"} value={name} maxLength={120} onChange={(e) => setName(e.target.value)} /></label>}
        <p className="hint">{kind === "new" ? "A folder with git and a first commit will be created on the server. Repositories cloned inside it later are tracked separately." : several ? "Give the project a name. Each repository will download into its own folder in this project." : kind === "clone" ? "Separate addresses with spaces or new lines. For a private repository, use its SSH address if the server has a key." : "The folder stays where it is. If it has no git repository, one will be created."}</p>
        {error && <p className="fault" role="alert">{error}</p>}
        <div className="buttons end"><button type="submit" className="button primary" disabled={busy || (kind === "clone" && !url.trim())}>{busy ? "Creating" : "Create project"}</button></div>
      </form>
    </Dialog>
  );
}

export function ProjectSettings({ project, state, close, act, removed }: { project: ProjectView; state: Snapshot; close(): void; act(p: Promise<unknown>): void; removed(): void }) {
  const [name, setName] = useState(project.name);
  const [sure, setSure] = useState(false);
  const rename = useForm(async () => { await api("PATCH", `/projects/${project.id}`, { name }); close(); });
  const remove = useForm(async () => { await api("DELETE", `/projects/${project.id}`); removed(); });
  return (
    <Dialog title={project.name} onClose={close}>
      {project.state === "failed" && <p className="fault">The repository could not be cloned. {project.error}</p>}
      <form onSubmit={rename.submit}><label className="field">Name<span className="inline"><input required maxLength={120} value={name} onChange={(e) => setName(e.target.value)} /><button type="submit" className="button" disabled={rename.busy || name.trim() === project.name}>Save</button></span></label>
        <p className="hint path">{project.path}</p>{rename.error && <p className="fault">{rename.error}</p>}</form>
      <h3>Mode and models for this project’s chats</h3>
      <RunFields run={{ ...state.defaults, ...project.run }} models={state.models} change={(run: PartialRun) => act(api("PATCH", `/projects/${project.id}`, { run }))} />
      <form onSubmit={remove.submit} className="danger">
        <p className="hint">The project will leave the list. Its folder and messages stay, and you can bring it back with “New project”, “Folder on the server”.</p>
        {remove.error && <p className="fault" role="alert">{remove.error}</p>}
        {sure ? <div className="buttons"><button type="submit" className="button bad" disabled={remove.busy}>Remove from list</button><button type="button" className="button quiet" onClick={() => setSure(false)}>Cancel</button></div>
          : <button type="button" className="button" onClick={() => setSure(true)}>Remove project…</button>}
      </form>
    </Dialog>
  );
}

function DockerSettings() {
  const [usage, setUsage] = useState<DockerUse | null>(null);
  const [error, setError] = useState("");
  const [retry, again] = useState(0);
  const [sure, setSure] = useState(false);
  const [busy, setBusy] = useState<"unused" | "all" | null>(null);
  useEffect(() => {
    let gone = false;
    api<DockerUse | null>("GET", "/docker").then(
      (value) => { if (!gone) setUsage(value); },
      (e) => { if (!gone) setError(errorText(e)); },
    );
    return () => { gone = true; };
  }, [retry]);

  async function clean(what: "unused" | "all") {
    setBusy(what);
    setError("");
    try {
      setUsage(await api<DockerUse | null>("POST", "/docker/clean", { what }));
    } catch (e) {
      setError(errorText(e));
    } finally {
      setSure(false);
      setBusy(null);
    }
  }

  if (!usage && !error) return null;
  return (
    <section>
      <h3>Docker</h3>
      <div className="docker">
        <p className="hint">This Docker belongs only to the agents.</p>
        {usage && <table>
          <thead><tr><th>Resource</th><th>Count</th><th>Size</th></tr></thead>
          <tbody>{(["containers", "images", "volumes", "cache"] as const).map((kind) =>
            <tr key={kind}>
              <th scope="row">{kind === "cache" ? "Build cache" : kind[0]!.toUpperCase() + kind.slice(1)}
                {kind === "containers" && <span className="hint"> · {usage.running} running</span>}
              </th>
              <td>{usage.kinds[kind].count}</td><td>{usage.kinds[kind].size}</td>
            </tr>)}</tbody>
        </table>}
        {error && <p className="fault" role="alert">{error}</p>}
        {!usage ? <div className="buttons"><button type="button" className="button" onClick={() => { setError(""); again(retry + 1); }}>Try again</button></div> : <>
          {sure ? <p className="fault" role="alert">This removes all Docker resources across all projects, including running containers and volumes with their data. Project folders stay untouched.</p>
            : <p className="hint">Remove unused clears stopped containers, unused images and networks, and build cache. Running containers and volumes stay.</p>}
          <div className="buttons">
            {sure ? <button type="button" className="button quiet" disabled={!!busy} onClick={() => setSure(false)}>Cancel</button>
              : <button type="button" className="button" disabled={!!busy} onClick={() => clean("unused")}>{busy === "unused" ? "Removing unused…" : "Remove unused"}</button>}
            <button type="button" className={sure ? "button bad" : "button"} disabled={!!busy}
              onClick={() => sure ? clean("all") : setSure(true)}>
              {busy === "all" ? "Removing everything…" : sure ? "Remove everything" : "Remove everything…"}
            </button>
          </div>
        </>}
      </div>
    </section>
  );
}

export function SettingsDialog({ state, close, act, signOut, news }: { state: Snapshot; close(): void; act(p: Promise<unknown>): void; signOut(): void; news(): void }) {
  const [theme, setTheme] = useState(document.documentElement.dataset.theme ?? "");
  const [current, setCurrent] = useState(""), [next, setNext] = useState(""), [saved, setSaved] = useState(false);
  const password = useForm(async () => { setSaved(false); await api("POST", "/password", { current, next }); setCurrent(""); setNext(""); setSaved(true); });
  const pick = (t: string) => { setTheme(t); if (t) { document.documentElement.dataset.theme = t; localStorage.setItem("theme", t); } else { delete document.documentElement.dataset.theme; localStorage.removeItem("theme"); } };
  return (
    <Dialog title="Settings" onClose={close}>
      <h3>Defaults for all projects</h3>
      <RunFields run={state.defaults} models={state.models} change={(run) => act(api("PATCH", "/defaults", run))} />
      <h3>Appearance</h3>
      <div className="tabs" role="radiogroup" aria-label="Appearance">{[["", "System"], ["light", "Light"], ["dark", "Dark"]].map(([v, t]) => <button key={v} type="button" role="radio" aria-checked={theme === v} onClick={() => pick(v!)}>{t}</button>)}</div>
      <DockerSettings />
      <AccessFields signedOut={signOut} />
      <h3>Password</h3>
      <form onSubmit={password.submit}>
        <input type="text" autoComplete="username" value="bulava" readOnly hidden />
        <label className="field">Current<input type="password" required autoComplete="current-password" value={current} onChange={(e) => setCurrent(e.target.value)} /></label>
        <label className="field">New<input type="password" required minLength={10} autoComplete="new-password" value={next} onChange={(e) => setNext(e.target.value)} /></label>
        {password.error && <p className="fault" role="alert">{password.error}</p>}{saved && <p className="hint" role="status">Password changed. Sign in again on your other devices.</p>}
        <div className="buttons"><button type="submit" className="button" disabled={password.busy}>Change password</button><button type="button" className="button quiet" onClick={signOut}>Sign out</button></div>
      </form>
      <div className="version"><p className="hint path">Bulava {state.engineRelease && `${state.engineRelease}, `}engine {state.engineVersion.slice(0, 7)}</p>
        {state.update && <button type="button" className="button" onClick={news}>{state.update.version} is available</button>}</div>
    </Dialog>
  );
}
