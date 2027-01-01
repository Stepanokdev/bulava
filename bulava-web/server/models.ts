import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { ModelChoice, RunSettings } from "../shared/types.ts";
import { depthOf, entryOf } from "../shared/types.ts";
import { compareVersions } from "./updates.ts";

type Row = Record<string, any>;
const LEVELS = ["low", "medium", "high", "xhigh", "max"];
const FAMILIES = ["fable", "opus", "sonnet", "haiku"];
const safe = (id: unknown): id is string => typeof id === "string" && /^\w[\w.:-]{0,79}$/.test(id);
const title = (id: string) => id[0]!.toUpperCase() + id.slice(1);

/** What is offered when nothing is known about the models. "high" is what the engine itself falls back to. */
export const CLAUDE_UNKNOWN: ModelChoice[] = [
  { id: "", name: "Automatic", levels: LEVELS, level: "high" },
  ...FAMILIES.map((id): ModelChoice => ({ id, name: title(id), group: "newest", levels: LEVELS, level: "high" })),
];

/**
 * Claude Code keeps a list of the models this account may run, and refreshes it itself. The newest file wins; a folder
 * without a readable one gives nothing, and the caller keeps what it had.
 */
export function claudeModels(claudeDir: string, cli = ""): ModelChoice[] | undefined {
  const dir = join(claudeDir, "cache", "model-catalog");
  let best: { at: number; catalog: Row } | undefined;
  let names: string[] = [];
  try { names = readdirSync(dir); } catch { return undefined; }
  for (const name of names) {
    if (!name.endsWith("-cc.json")) continue;
    const file = readJson(join(dir, name)), at = Number(file?.fetchedAt) || 0;
    if (Array.isArray(file?.catalog?.config?.models) && (!best || at > best.at)) best = { at, catalog: file!.catalog };
  }
  return best && readCatalog(best.catalog, readJson(join(claudeDir, "settings.json"))?.model, cli);
}

export function readCatalog(catalog: Row, own?: unknown, cli = ""): ModelChoice[] | undefined {
  const depths = new Map<string, string>((catalog.state?.thinking_by_model ?? []).map((r: Row) => [r.id, r.thinking?.effort]));
  const rows = (catalog.config.models as Row[]).filter((m) => safe(m.id) && (!m.offered_on?.length || m.offered_on.includes("first_party"))
    && !(cli && m.min_claude_code_version && compareVersions(cli, m.min_claude_code_version) < 0));
  if (!rows.length) return undefined;
  const fixed = rows.map((m): ModelChoice => {
    const levels = m.thinking?.type === "none" ? [] : ((m.runtime?.effort_levels ?? (m.thinking?.effort_options ?? []).map((o: Row) => o.id)) as unknown[]).filter(safe);
    const level = [depths.get(m.id), m.runtime?.default_effort, "high"].find((l) => levels.includes(l)) ?? levels[0] ?? "";
    return { id: m.id, name: String(m.name ?? m.id), group: "fixed", levels, level };
  });
  const family = (m: Row) => String(m.runtime?.family ?? m.short_name ?? "").toLowerCase();
  const newest = FAMILIES.flatMap((id): ModelChoice[] => {
    const target = catalog.config.provider_alias_targets?.[id]?.default ?? rows.find((m) => family(m) === id)?.id;
    const model = fixed.find((m) => m.id === target);
    return model ? [{ ...model, id, name: title(id), version: model.name, group: "newest" }] : [];
  });
  // The model named in Claude's own settings answers when none is passed; "opus[1m]" is still Opus.
  const find = (id: unknown) => { const name = String(id ?? "").split("[")[0]; return name ? [...fixed, ...newest].find((m) => m.id === name) : undefined; };
  const answers = find(own) ?? find(catalog.state?.model);
  const auto: ModelChoice = answers
    ? { id: "", name: "Automatic", version: answers.version ?? answers.name, levels: answers.levels, level: answers.level }
    : CLAUDE_UNKNOWN[0]!;
  return [auto, ...newest, ...fixed];
}

/** From `codex debug models`. Which one answers by itself is not said there, so "Automatic" offers what all of them take. */
export function codexModels(rows: Row[]): ModelChoice[] {
  const list = rows.filter((m) => (m.visibility ?? "list") === "list" && safe(m.slug))
    .sort((a, b) => (a.priority ?? 99) - (b.priority ?? 99))
    .map((m): ModelChoice => {
      const levels = (m.supported_reasoning_levels ?? []).map((l: Row) => l.effort).filter((l: unknown) => safe(l) && l !== "persistent");
      return { id: m.slug, name: String(m.display_name ?? m.slug).replace(/-(?=[A-Z][a-z]+$)/, " "), levels, level: levels.includes(m.default_reasoning_level) ? m.default_reasoning_level : levels.includes("medium") ? "medium" : levels[0] ?? "" };
    });
  return [{ id: "", name: "Automatic", levels: LEVELS.filter((l) => list.every((m) => m.levels.includes(l))), level: "medium" }, ...list];
}

/**
 * The settings as the engine should get them. It reads an empty effort as "high" whatever the model is, so the model's
 * own level is always named, and "none" is its word for a model that takes no level.
 */
export function resolveRun(run: RunSettings, models: { claude: ModelChoice[]; codex: ModelChoice[] }): RunSettings {
  return { ...run, claudeEffort: depthOf(entryOf(models.claude, run.claudeModel), run.claudeEffort) || "none", codexEffort: depthOf(entryOf(models.codex, run.codexModel), run.codexEffort) };
}

function readJson(file: string): Row | undefined {
  try { return JSON.parse(readFileSync(file, "utf8")); } catch { return undefined; }
}
