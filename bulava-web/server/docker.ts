/** The agents' own Docker: what it holds, and throwing it away. */
import { config } from "./config.ts";
import { run } from "./engine.ts";
import type { DockerKind, DockerUse } from "../shared/types.ts";

const docker = (args: string[], timeout = 30_000) => run("docker", ["-H", config.dockerHost, ...args], { timeout });
const KINDS: Record<string, DockerKind> = { Containers: "containers", Images: "images", "Local Volumes": "volumes", "Build Cache": "cache" };

/** Null when the server has no Docker for the agents, or it does not answer. */
export async function dockerUse(): Promise<DockerUse | null> {
  if (!config.dockerHost) return null;
  const r = await docker(["system", "df", "--format", "json"], 60_000);
  if (r.code !== 0) return null;
  const none = () => ({ count: 0, size: "0B" });
  const out: DockerUse = { kinds: { containers: none(), images: none(), volumes: none(), cache: none() }, running: 0 };
  for (const line of r.out.split("\n").filter((l) => l.startsWith("{"))) {
    const row = JSON.parse(line) as { Type: string; TotalCount: string; Active: string; Size: string };
    const kind = KINDS[row.Type];
    if (!kind) continue;
    out.kinds[kind] = { count: Number(row.TotalCount) || 0, size: row.Size };
    if (kind === "containers") out.running = Number(row.Active) || 0;
  }
  return out;
}

let cleaning: Promise<string> | null = null;
/** "unused" keeps running containers and every volume; "all" leaves nothing. Returns what went wrong, or "". */
export function cleanDocker(what: "unused" | "all"): Promise<string> {
  if (!config.dockerHost) return Promise.resolve("Docker is not set up on this server.");
  // The second press waits for the first and then does its own: it may have asked for more.
  const turn = (cleaning ?? Promise.resolve("")).then(() => clean(what));
  cleaning = turn;
  return turn;
}

async function clean(what: "unused" | "all"): Promise<string> {
  const steps: string[][] = [["container", "prune", "-f"]];
  if (what === "all") {
    const list = await docker(["ps", "-aq"]);
    if (list.code !== 0) return list.out.trim();
    const ids = list.out.split("\n").filter((l) => /^[0-9a-f]+$/.test(l));
    steps[0] = ids.length ? ["rm", "-f", ...ids] : ["container", "prune", "-f"];
    steps.push(["volume", "prune", "-af"]);
  }
  steps.push(["network", "prune", "-f"], ["image", "prune", "-af"], ["builder", "prune", "-af"]);
  const errors: string[] = [];
  for (const args of steps) {
    const r = await docker(args, 600_000);
    if (r.code !== 0) errors.push(r.out.trim().split("\n").pop() || `docker ${args[0]} failed`);
  }
  return errors.join("\n");
}
