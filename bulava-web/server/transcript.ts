import { closeSync, fstatSync, openSync, readSync } from "node:fs";
import { basename, join } from "node:path";
import type { NewItem } from "./db.ts";
import type { ToolItem } from "../shared/types.ts";

export const transcriptPath = (claudeDir: string, projectPath: string, sid: string) =>
  join(claudeDir, "projects", projectPath.replace(/[^A-Za-z0-9]/g, "-"), `${sid}.jsonl`);

/** Whole lines written after `offset`. A line still being written stays for the next read. */
export function readLines(file: string, offset: number, max = 8 << 20): { lines: string[]; offset: number } {
  let fd: number;
  try { fd = openSync(file, "r"); } catch { return { lines: [], offset }; }
  try {
    const size = fstatSync(fd).size;
    if (size < offset) offset = 0;
    let want = Math.min(size - offset, max);
    for (;;) {
      if (want <= 0) return { lines: [], offset };
      const buf = Buffer.alloc(want);
      const got = readSync(fd, buf, 0, want, offset);
      const end = buf.subarray(0, got).lastIndexOf(10);
      if (end >= 0) return { lines: buf.toString("utf8", 0, end).split("\n"), offset: offset + end + 1 };
      if (offset + got >= size) return { lines: [], offset };
      want = Math.min(size - offset, want * 2); // one line longer than the window
    }
  } finally { closeSync(fd); }
}

type Json = Record<string, any>;
const clip = (s: string, n: number) => (s.length > n ? `${s.slice(0, n)}\n…` : s);
const flat = (c: unknown): string =>
  typeof c === "string" ? c : Array.isArray(c) ? c.map((b: Json) => (typeof b?.text === "string" ? b.text : "")).filter(Boolean).join("\n") : "";

/** The step in words, as the Mac app names it: a verb key the page translates, and what it is about. */
export function describeTool(name: string, input: Json): { verb: string; object?: string } {
  const file = input.file_path || input.notebook_path;
  // An upload keeps its own id in front of the name on disk; a person knows it by the name alone.
  const short = file ? basename(String(file)).replace(/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}-/, "") : undefined;
  if (name.startsWith("mcp__")) return { verb: "mcp", object: name.split("__")[1] };
  switch (name) {
    case "Read": case "NotebookRead": return { verb: "reads", object: short };
    case "Edit": case "Write": case "NotebookEdit": case "MultiEdit": return { verb: "edits", object: short };
    case "Grep": case "Glob": return { verb: "searches", object: input.pattern };
    case "Bash": case "BashOutput": {
      const said = String(input.description || "").trim();
      return said ? { verb: "described", object: said } : { verb: "runs", object: clip(String(input.command || "").replace(/\s+/g, " ").trim(), 90) };
    }
    case "Task": case "Agent": return { verb: "agent", object: input.description };
    case "Skill": return { verb: "skill", object: input.skill };
    case "WebFetch": case "WebSearch": return { verb: "docs", object: input.query || input.url };
    case "TodoWrite": case "ExitPlanMode": case "TaskCreate": case "TaskUpdate": return { verb: "plans" };
    default: return { verb: "tool", object: name };
  }
}

function toolInput(name: string, input: Json): string | undefined {
  if (name === "Bash") return clip(String(input.command || ""), 4000);
  if (name === "Edit") return clip(`- ${String(input.old_string ?? "").split("\n").join("\n- ")}\n+ ${String(input.new_string ?? "").split("\n").join("\n+ ")}`, 6000);
  if (name === "Write") return clip(String(input.content ?? ""), 6000);
  if (name === "Read") return String(input.file_path ?? "");
  const text = JSON.stringify(input, null, 2);
  return text === "{}" ? undefined : clip(text, 3000);
}

export interface Reduced {
  items: NewItem[];
  /** Results that belong to steps read earlier. */
  results: { toolId: string; status: ToolItem["status"]; output?: string }[];
  /** Prompts Claude Code recorded as typed, to anchor the person's messages in time. */
  prompts: { at: number; text: string }[];
  title?: string;
  turnEnded?: boolean;
}

const SKIP_TOOLS = new Set(["AskUserQuestion"]);

export function reduce(chatId: string, lines: string[]): Reduced {
  const out: Reduced = { items: [], results: [], prompts: [] };
  for (const line of lines) {
    if (!line.trim()) continue;
    let row: Json;
    try { row = JSON.parse(line); } catch { continue; }
    if (row.type === "ai-title" && typeof row.aiTitle === "string") { out.title = row.aiTitle; continue; }
    if (row.isSidechain) continue;
    const at = Date.parse(row.timestamp) || Date.now();
    const content = row.message?.content;
    if (row.type === "assistant" && Array.isArray(content)) {
      content.forEach((block: Json, i: number) => {
        // Lines of one timestamp keep their order: the page sorts by time, then by revision.
        if (block.type === "text" && String(block.text || "").trim()) {
          out.items.push({ id: `a:${row.uuid}:${i}`, chatId, at, kind: "text", data: { text: block.text, ...(row.isApiErrorMessage ? { error: true } : {}) } });
        } else if (block.type === "tool_use" && !SKIP_TOOLS.has(block.name)) {
          const input: Json = block.input ?? {};
          const said = describeTool(String(block.name), input);
          const detail = toolInput(String(block.name), input);
          out.items.push({ id: `t:${block.id}`, chatId, at, kind: "tool", data: { ...said, status: "running", ...(detail ? { input: detail } : {}) } });
        }
      });
      if (row.message?.stop_reason === "end_turn") out.turnEnded = true;
    } else if (row.type === "user") {
      out.turnEnded = false;
      if (Array.isArray(content)) {
        for (const block of content as Json[]) {
          if (block.type !== "tool_result") continue;
          const text = flat(block.content).trim();
          out.results.push({ toolId: block.tool_use_id, status: block.is_error ? "failed" : "done", ...(text ? { output: clip(text, 6000) } : {}) });
        }
      }
      if (row.promptSource === "typed" && !row.isMeta) {
        const text = flat(content).trim();
        if (text) out.prompts.push({ at, text });
      }
    }
  }
  return out;
}

/** Compared without whitespace: a terminal may wrap or trim what was typed. */
export const squash = (s: string) => s.replace(/\s+/g, "");
