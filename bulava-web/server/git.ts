import { closeSync, existsSync, mkdirSync, openSync, readSync, readdirSync, realpathSync, statSync, writeFileSync } from "node:fs";
import { join, relative, sep } from "node:path";
import { run } from "./engine.ts";
import type { ChangedFile, Changes, FileEntry, RepoSummary } from "../shared/types.ts";

/** A repository's own config is written by whoever worked in it; nothing it names may run here. */
const SAFE = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.quotepath=false", "-c", "protocol.ext.allow=never"];
const git = (cwd: string, args: string[], opts: { timeout?: number; limit?: number; env?: Record<string, string> } = {}) =>
  run("git", [...SAFE, "-C", cwd, ...args], { timeout: 20_000, ...opts, env: { GIT_TERMINAL_PROMPT: "0", GIT_OPTIONAL_LOCKS: "0", ...opts.env } });

export async function createRepository(path: string, name: string): Promise<void> {
  mkdirSync(path);
  writeFileSync(join(path, "README.md"), `# ${name}\n`);
  writeFileSync(join(path, ".gitignore"), "artifacts/\nnode_modules/\n.env\n.DS_Store\n");
  await commitAll(path, true);
}

async function commitAll(path: string, init: boolean): Promise<void> {
  // A repository inside keeps its own history: added here, it would become a bare pointer to one of its commits.
  const steps = [...(init ? [["init", "-q", "-b", "main"]] : []), ["add", "-A", "--", ".", ...without(nestedRepos(path))], ["commit", "-qm", "Initial commit", "--allow-empty"]];
  for (const args of steps) {
    const r = await git(path, args);
    if (r.code !== 0) throw new Error(r.out.trim() || "git failed");
  }
}
const without = (repos: string[]) => repos.map((r) => `:(exclude,literal)${r}`);

/**
 * Repositories of their own inside a folder, up to two levels down: the same ones the engine takes to the review
 * (`nested_repos` in supervisor-lib.sh). A submodule or a worktree has a file for its .git and belongs to its parent.
 */
export function nestedRepos(root: string): string[] {
  const out: string[] = [];
  const walk = (at: string, depth: number) => {
    let entries;
    try { entries = readdirSync(join(root, at), { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      if (!e.isDirectory() || e.name.startsWith(".") || ["node_modules", "Pods", "vendor"].includes(e.name)) continue;
      const path = at ? `${at}/${e.name}` : e.name;
      if (statSync(join(root, path, ".git"), { throwIfNoEntry: false })?.isDirectory()) out.push(path);
      if (depth < 2) walk(path, depth + 1);
    }
  };
  walk("", 1);
  return out.sort((a, b) => a.localeCompare(b));
}

const commitOf = async (path: string, ref: string) => {
  const r = await git(path, ["rev-parse", "--verify", "-q", `${ref}^{commit}`]);
  return r.code === 0 ? r.out.trim() : "";
};
const emptyTree = async (path: string) => (await git(path, ["hash-object", "-t", "tree", "/dev/null"])).out.trim();

/** Where a repository stands now. Empty before its first commit, and while a clone is still downloading. */
export const standsAt = (path: string) => commitOf(path, "HEAD");

/** Where the work in a repository began, when nobody saw it begin: before the first commit that is on no remote. */
export async function workBase(path: string): Promise<string> {
  const head = await commitOf(path, "HEAD");
  if (!head) return emptyTree(path);
  const own = (await git(path, ["rev-list", "--first-parent", "HEAD", "--not", "--remotes"])).out.trim().split("\n").filter(Boolean);
  return own.length ? (await commitOf(path, `${own.at(-1)}^`)) || emptyTree(path) : head;
}

/** The recorded start while it still leads to where the repository is. After a switch to another line of history it does not. */
export async function baseFor(path: string, recorded: string | undefined): Promise<string> {
  if (recorded && /^[0-9a-f]{40,64}$/.test(recorded)) {
    if (recorded === (await emptyTree(path))) return recorded;
    if ((await git(path, ["merge-base", "--is-ancestor", recorded, "HEAD"])).code === 0) return recorded;
  }
  return workBase(path);
}

export async function summary(root: string, repo: string, recorded: string | undefined): Promise<RepoSummary> {
  const path = join(root, repo), base = await baseFor(path, recorded);
  const [c, count] = await Promise.all([changes(path, base, { text: false }), git(path, ["rev-list", "--count", ...(await range(path, base))])]);
  const sum = (key: "added" | "removed") => c.files.reduce((n, f) => n + f[key], 0);
  return { path: repo, branch: c.branch ?? "", files: c.files.length, added: sum("added"), removed: sum("removed"), commits: Number(count.out.trim()) || 0 };
}
/** The commits since a base, which may be the empty tree and then has no place in a range. */
const range = async (path: string, base: string) => ((await commitOf(path, base)) ? [`${base}..HEAD`] : ["HEAD"]);

/** Runs over a list a few at a time: a group can hold dozens of large repositories. */
export async function each<T, R>(list: T[], work: (item: T) => Promise<R>, atOnce = 4): Promise<R[]> {
  const out: R[] = [];
  let next = 0;
  await Promise.all(Array.from({ length: Math.min(atOnce, list.length) }, async () => { while (next < list.length) { const n = next++; out[n] = await work(list[n]!); } }));
  return out;
}

/** A folder already on the server: it needs a repository with at least one commit to start from. */
export async function adoptFolder(path: string): Promise<void> {
  const top = await git(path, ["rev-parse", "--show-toplevel"]);
  if (top.code !== 0 || top.out.trim() !== realpathSync(path)) await commitAll(path, true);
  else if ((await git(path, ["rev-parse", "--verify", "-q", "HEAD"])).code !== 0) await commitAll(path, false);
}

export const validRemote = (url: string) =>
  /^(https:\/\/[^\s]+|ssh:\/\/[^\s-][^\s]*|[A-Za-z0-9_][\w.-]*@[\w.-]+:[^\s]+)$/.test(url) && !url.startsWith("-");

export async function clone(url: string, path: string): Promise<string | null> {
  const r = await run("git", [...SAFE, "clone", "--", url, path], {
    timeout: 600_000, env: { GIT_TERMINAL_PROMPT: "0", GIT_SSH_COMMAND: "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new" },
  });
  if (r.code === 0) return null;
  // An address may carry a token; the message goes to the page and the log.
  // What went wrong, without the progress before it and the advice git always ends with.
  const said = r.out.replace(/\/\/[^/@\s]+@/g, "//").split("\n").map((l) => l.trim()).filter((l) => l && !/^(Cloning into|Please make sure|and the repository exists)/.test(l));
  return said.slice(-2).join(" ").replace(/\b(fatal|ERROR): /g, "") || (r.timedOut ? "it took too long" : "git clone failed");
}

const DIFF_LIMIT = 1 << 20;
export async function changes(path: string, base: string | null, { text: wanted = true, except = [] as string[] } = {}): Promise<Changes> {
  const branch = (await git(path, ["branch", "--show-current"])).out.trim();
  const known = !!base && /^[0-9a-f]{7,64}$/.test(base) && (await git(path, ["cat-file", "-e", `${base}^{tree}`])).code === 0;
  const from = known ? base! : "HEAD";
  const where = ["--", ".", ...without(except)];
  const flags = ["--no-ext-diff", "--no-textconv", "--no-color"];
  const [stat, names, diff, untracked, log] = await Promise.all([
    git(path, ["diff", ...flags, "--numstat", "-z", "--no-renames", from, ...where]),
    git(path, ["diff", ...flags, "--name-status", "-z", "--no-renames", from, ...where]),
    wanted ? git(path, ["diff", ...flags, "--no-renames", from, ...where], { limit: DIFF_LIMIT }) : Promise.resolve({ out: "" }),
    git(path, ["ls-files", "--others", "--exclude-standard", "-z", ...where]),
    known ? range(path, base!).then((r) => git(path, ["log", "--format=%H%x1f%s%x1f%ct", "-50", ...r])) : Promise.resolve(null),
  ]);
  const states = new Map<string, string>();
  const parts = names.out.split("\0");
  for (let i = 0; i + 1 < parts.length; i += 2) states.set(parts[i + 1]!, parts[i]!);
  const files: ChangedFile[] = stat.out.split("\0").filter(Boolean).map((row) => {
    const [added, removed, ...name] = row.split("\t");
    const file = name.join("\t");
    return { path: file, added: Number(added) || 0, removed: Number(removed) || 0, status: states.get(file) ?? "M" };
  });
  let text = diff.out;
  let truncated = Buffer.byteLength(text) >= DIFF_LIMIT;
  for (const file of untracked.out.split("\0").filter(Boolean).slice(0, 200)) {
    const entry: ChangedFile = { path: file, added: 0, removed: 0, status: "A" };
    files.push(entry);
    if (text.length > DIFF_LIMIT) { truncated = true; continue; }
    const body = readText(path, file, 100_000);
    if (body === null) continue;
    const lines = body.replace(/\n$/, "").split("\n");
    entry.added = lines.length;
    text += `diff --git a/${file} b/${file}\nnew file\n--- /dev/null\n+++ b/${file}\n@@ -0,0 +1,${lines.length} @@\n${lines.map((l) => `+${l}`).join("\n")}\n`;
  }
  return {
    ...(known ? { base: base! } : {}), branch, files, diff: text, truncated,
    commits: (log?.code === 0 ? log.out : "").split("\n").filter(Boolean).map((l) => {
      const [sha, subject, at] = l.split("\x1f");
      return { sha: sha!, subject: subject ?? "", at: Number(at) * 1000 };
    }),
  };
}

/** The real path of a file inside a project, or null when it leads anywhere else. */
export function inside(root: string, path: string): string | null {
  if (path.includes("\0")) return null;
  try {
    const home = realpathSync(root);
    const real = realpathSync(join(home, path));
    if (real !== home && !real.startsWith(home + sep)) return null;
    if (relative(home, real).split(sep).includes(".git")) return null;
    return real;
  } catch { return null; }
}

function readText(root: string, path: string, limit: number): string | null {
  const real = inside(root, path);
  if (!real || !statSync(real).isFile()) return null;
  const fd = openSync(real, "r");
  try {
    const buf = Buffer.alloc(limit);
    const got = buf.subarray(0, readSync(fd, buf, 0, limit, 0));
    return got.includes(0) ? null : got.toString("utf8");
  } finally { closeSync(fd); }
}

export function listFolder(root: string, path: string): FileEntry[] | null {
  const real = inside(root, path);
  if (!real || !existsSync(real) || !statSync(real).isDirectory()) return null;
  const out: FileEntry[] = [];
  for (const entry of readdirSync(real, { withFileTypes: true })) {
    const rel = [path, entry.name].filter(Boolean).join("/");
    if (entry.name === ".git" || !inside(root, rel)) continue;
    const info = statSync(join(real, entry.name));
    out.push({ name: entry.name, path: rel, dir: info.isDirectory(), size: info.size });
  }
  return out.sort((a, b) => Number(b.dir) - Number(a.dir) || a.name.localeCompare(b.name));
}
