import { claudeModels, codexModels, readCatalog } from "../server/models.ts";
import { compareVersions, newest } from "../server/updates.ts";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { deviceName, network } from "../server/auth.ts";
import { adoptFolder, baseFor, changes, createRepository, nestedRepos, summary, validRemote } from "../server/git.ts";
import { keysFor, parseTerminal } from "../server/terminal.ts";
import { reduce } from "../server/transcript.ts";

const RULE = "─".repeat(60);
describe("Claude's own screens", () => {
  it("reads a permission dialog and moves to the chosen line", () => {
    const q = parseTerminal(`${RULE}\n Bash command\n\n   touch /tmp/x\n\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, and always allow access\n   3. No\n\n Esc to cancel · Tab to amend`)!;
    expect(q.options).toEqual(["Yes", "Yes, and always allow access", "No"]);
    expect(q.text).toContain("Do you want to proceed?");
    expect(keysFor(q, { option: "No" })).toEqual([["Down"], ["Down"], ["Enter"]]);
  });
  it("reads a list without numbers", () => {
    const q = parseTerminal(`${RULE}\n Adding a new directory:\n Learn more\n ❯ No, start without it\n   Yes, add it\n enter to confirm · esc to exit`)!;
    expect(q.options).toEqual(["No, start without it", "Yes, add it"]);
    expect(keysFor(q, { option: "Yes, add it" })).toEqual([["Down"], ["Enter"]]);
  });
  it("stays one question while a countdown runs", () => {
    const screen = (t: string) => `${RULE}\n will automatically deny this request in ${t}\n Do you want to proceed?\n ❯ 1. Yes\n   2. No\n Esc to cancel`;
    expect(parseTerminal(screen("0:22"))).toEqual(parseTerminal(screen("0:05")));
  });
  it("types a custom answer into its own line", () => {
    const q = parseTerminal(`${RULE}\n Which?\n ❯ 1. Red\n   2. Blue\n   3. Type something.\n${RULE}\n   4. Chat about this\n Enter to select · Arrow keys to navigate · Esc to cancel`)!;
    expect(q.options).toEqual(["Red", "Blue"]);
    expect(keysFor(q, { custom: "vert foncé" })).toEqual([["Down"], ["Down"], ["-l", "vert foncé"], ["Enter"]]);
  });
  it("takes a numbered choice that goes on in the next line for one choice", () => {
    const q = parseTerminal(`${RULE}\n Do you want to proceed?\n ❯ 1. Yes\n   2. Yes, and don't ask again for commands in\n   /opt/bulava-projects/shop\n      Until the session ends\n   3. No\n\n Esc to cancel`)!;
    const long = "Yes, and don't ask again for commands in /opt/bulava-projects/shop";
    expect(q.options).toEqual(["Yes", long, "No"]);
    expect(q.indices).toEqual({ Yes: 1, [long]: 2, No: 3 });
    expect(q.descriptions).toEqual({ [long]: "Until the session ends" });
    expect(keysFor(q, { option: "No" })).toEqual([["Down"], ["Down"], ["Enter"]]);
  });
  it("does not take a running turn for a question", () => expect(parseTerminal(" ✻ Working… (12s · esc to interrupt)\n > \n")).toBeNull());
});

it("reduces a transcript to what a person reads", () => {
  const line = (o: object) => JSON.stringify({ timestamp: "2026-12-21T10:00:00Z", ...o });
  const out = reduce("c", [
    line({ type: "user", uuid: "1", promptSource: "typed", message: { content: "hello" } }), "{broken",
    line({ type: "assistant", uuid: "2", message: { content: [{ type: "text", text: "ok" }, { type: "tool_use", id: "x", name: "Edit", input: { file_path: "/a/b.ts", old_string: "1", new_string: "2" } }] } }),
    line({ type: "assistant", uuid: "3", isSidechain: true, message: { content: [{ type: "text", text: "internal" }] } }),
    line({ type: "user", uuid: "4", message: { content: [{ type: "tool_result", tool_use_id: "x", is_error: true, content: "no" }] } }),
  ]);
  expect(out.items.map((i) => i.data)).toMatchObject([{ text: "ok" }, { verb: "edits", object: "b.ts", status: "running" }]);
  expect(out.results).toEqual([{ toolId: "x", status: "failed", output: "no" }]);
  expect(out.prompts.map((p) => p.text)).toEqual(["hello"]);
});

it("counts guesses by network, and names devices", () => {
  expect(network("2001:db8:1:1::1")).toBe(network("2001:db8:1:1:9:8:7:6"));
  expect(network("2001:db8:1:1::1")).not.toBe(network("2001:db8:1:2::1"));
  expect([network("1.2.3.4"), network("::ffff:1.2.3.4"), network("::1"), network("inside 1:2:3:4:5::")]).toEqual(["1.2.3.4", "::ffff:1.2.3.4", "0:0:0:0::/64", "inside 1:2:3:4::/64"]);
  expect(deviceName("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1")).toBe("Safari on iPhone");
  expect(deviceName("<b>")).toBe("b");
});

it("clones only from real addresses", () => {
  for (const good of ["https://github.com/a/b", "git@github.com:a/b.git", "ssh://git@host/a"]) expect(validRemote(good), good).toBe(true);
  for (const bad of ["ext::sh -c id", "--upload-pack=x", "/etc", "file:///etc", "http://a/b", "ssh://-oProxyCommand=x", "a b"]) expect(validRemote(bad), bad).toBe(false);
});

it("finds the newest version in the update feed", () => {
  const item = (v: string, d: string) => `<item><title>x</title><sparkle:version>9</sparkle:version><sparkle:shortVersionString>${v}</sparkle:shortVersionString><description>${d}</description></item>`;
  expect(newest(`<rss>${item("1.9.3", "old")}${item("1.21", "<![CDATA[Reviews <b>end</b>.\n]]>")}${item("1.20.21", "older")}</rss>`)).toEqual({ version: "1.21", notes: "Reviews end." });
  expect(newest(item("2.0", "Q &amp; A &lt;p&gt;more&lt;/p&gt;"))?.notes).toBe("Q & A more");
  expect(newest("<html>Bad gateway</html>")).toBeUndefined();
  expect(compareVersions("1.21.1", "1.21")).toBeGreaterThan(0);
  expect(compareVersions("1.21.0", "1.21")).toBe(0);
});

it("reads the model list Claude Code keeps, and does without one", () => {
  const row = (id: string, name: string, more = {}) => ({ id, name, short_name: name.split(" ")[0], thinking: { type: "effort", effort_options: [{ id: "low" }, { id: "high" }] }, ...more });
  const catalog = { config: { models: [row("claude-opus-9", "Opus 9", { min_claude_code_version: "3.0" }), row("claude-opus-8", "Opus 8"), row("claude-x", "X", { offered_on: ["bedrock"] }), row("--evil", "Evil")] }, state: { model: "claude-opus-8" } };
  expect(readCatalog(catalog, undefined, "2.9")!.map((m) => [m.id, m.version, m.level])).toEqual([["", "Opus 8", "high"], ["opus", "Opus 8", "high"], ["claude-opus-8", undefined, "high"]]);
  expect(readCatalog(catalog, "opus[1m]", "3.0")![0]!.version).toBe("Opus 9");
  expect(claudeModels("/nowhere")).toBeUndefined();
  expect(codexModels([])).toMatchObject([{ id: "", level: "medium" }]);
});

describe("repositories inside a project", () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "bulava-repos-")));
  const sh = (cwd: string, script: string) => execFileSync("bash", ["-ec", script], { cwd, encoding: "utf8" }).trim();
  const make = (name: string) => { const path = join(root, name); mkdirSync(path, { recursive: true }); return path; };
  /** A remote with a release branch that has gone its own way. */
  const remote = make("remote");
  sh(remote, "git init -q -b main; echo a > a.txt; git add -A; git commit -qm one; git switch -qc release; seq 50 > release.txt; git add -A; git commit -qm release; git switch -q main; echo b > b.txt; git add -A; git commit -qm two");

  it("finds the ones the engine reviews, and no submodule, worktree or dependency", () => {
    const at = make("find");
    for (const p of ["edx", "group/mfe", "a/b/too-deep", "node_modules/x", ".hidden"]) sh(at, `mkdir -p ${p}; git init -q ${p}`);
    sh(at, "mkdir sub; echo 'gitdir: ../x' > sub/.git; ln -s /etc link");
    expect(nestedRepos(at)).toEqual(["edx", "group/mfe"]);
  });

  it("takes a folder of clones without adding them to its own history", async () => {
    const at = make("adopt");
    sh(at, `git clone -q ${remote} one; git init -q empty; echo x > notes.md`);
    await adoptFolder(at);
    expect(sh(at, "git ls-tree -r --name-only HEAD")).toBe("notes.md");
    expect((await changes(at, sh(at, "git rev-parse HEAD"), { except: nestedRepos(at) })).files).toEqual([]);
  });

  it("does not show a clone as a file, even one that got into the outer history", async () => {
    const at = make("pointer");
    await createRepository(join(at, "p"), "P");
    const p = join(at, "p"), base = sh(p, "git rev-parse HEAD");
    sh(p, `git clone -q ${remote} one; git add -A 2>/dev/null; git commit -qm oops; git clone -q ${remote} two; echo n > n.md`);
    expect((await changes(p, base, { except: nestedRepos(p) })).files.map((f) => f.path)).toEqual(["n.md"]);
  });

  it("counts only the work done here: not what a clone brought, nor another branch, nor a merged release", async () => {
    const at = make("bases"), clone = (n: string) => { sh(at, `git clone -q ${remote} ${n}`); return join(at, n); };
    const quiet = clone("quiet");
    expect(await summary(at, "quiet", undefined)).toEqual({ path: "quiet", branch: "main", files: 0, added: 0, removed: 0, commits: 0 });
    const start = sh(quiet, "git rev-parse HEAD");
    // Seen on main when the session began, then moved to the release and worked on there.
    sh(quiet, "git switch -q release; git switch -qc upgrade; echo z >> a.txt; git commit -qam mine; echo new > new.txt");
    expect(await summary(at, "quiet", start)).toEqual({ path: "quiet", branch: "upgrade", files: 2, added: 2, removed: 0, commits: 1 });
    const merged = clone("merged");
    sh(merged, "git switch -qc upgrade; echo z >> a.txt; git commit -qam mine; git merge -q --no-edit origin/release");
    const c = await changes(merged, await baseFor(merged, undefined));
    expect(c.files.map((f) => f.path)).toEqual(["a.txt", "release.txt"]);
    // Pushed work stays visible while the start is on record.
    const pushed = clone("pushed"), before = sh(pushed, "git rev-parse HEAD");
    sh(pushed, "git switch -qc mine; echo z >> a.txt; git commit -qam mine; git push -q origin mine 2>/dev/null");
    expect((await summary(at, "pushed", before)).commits).toBe(1);
  });

  it("shows a repository that was made here from its first commit", async () => {
    const at = make("fresh");
    sh(at, "git init -q -b main born; cd born; echo 1 > a; git add -A; git commit -qm first");
    expect(await summary(at, "born", undefined)).toMatchObject({ files: 1, added: 1, commits: 1 });
    const c = await changes(join(at, "born"), await baseFor(join(at, "born"), undefined));
    expect([c.commits.map((x) => x.subject), c.diff.includes("+1")]).toEqual([["first"], true]);
    sh(at, "git init -q -b main blank; echo 1 > blank/a");
    expect(await summary(at, "blank", undefined)).toMatchObject({ files: 1, commits: 0 });
  });
});
