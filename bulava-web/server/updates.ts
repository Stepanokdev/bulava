import { config } from "./config.ts";
import type { Store } from "./db.ts";
import type { UpdateView } from "../shared/types.ts";

export interface Release { version: string; notes: string }

/** Negative when `a` is older than `b`. "1.9" is older than "1.21". */
export function compareVersions(a: string, b: string): number {
  const x = a.split(".").map(Number), y = b.split(".").map(Number);
  for (let n = 0; n < Math.max(x.length, y.length); n++) if ((x[n] ?? 0) !== (y[n] ?? 0)) return (x[n] ?? 0) - (y[n] ?? 0);
  return 0;
}

const ENTITIES: Record<string, string> = { "&lt;": "<", "&gt;": ">", "&quot;": '"', "&apos;": "'", "&amp;": "&" };
/** The newest release in the feed the Mac app updates from (a Sparkle appcast). */
export function newest(feed: string): Release | undefined {
  let best: Release | undefined;
  for (const [, item] of feed.matchAll(/<item>([\s\S]*?)<\/item>/g)) {
    const version = /<sparkle:shortVersionString>\s*(\d+(?:\.\d+){0,3})\s*</.exec(item!)?.[1] ?? /sparkle:shortVersionString="(\d+(?:\.\d+){0,3})"/.exec(item!)?.[1];
    if (!version || (best && compareVersions(version, best.version) <= 0)) continue;
    const said = /<description[^>]*>([\s\S]*?)<\/description>/.exec(item!)?.[1]?.trim() ?? "";
    const text = /^<!\[CDATA\[([\s\S]*)\]\]>$/.exec(said)?.[1] ?? said.replace(/&(?:lt|gt|quot|apos|amp);/g, (e) => ENTITIES[e]!);
    best = { version, notes: text.replace(/<\/?[a-z][^>]*>/gi, "").trim().slice(0, 4000) };
  }
  return best;
}

const EVERY = 6 * 3600_000, LATER = 24 * 3600_000;
interface Answer { skipped?: string; until?: number }

/** Tells the page when a Bulava newer than the engine on this server is out. It installs nothing. */
export class Updates {
  constructor(private readonly store: Store, private readonly changed: () => void) {}

  start(): void {
    if (!config.engineRelease) return; // the stand-in engine of a development server has no version to compare
    void this.check();
    setInterval(() => void this.check(), EVERY).unref();
  }

  async check(): Promise<void> {
    try {
      const r = await fetch(config.updateFeed, { signal: AbortSignal.timeout(15_000) });
      if (!r.ok) throw new Error(`answered ${r.status}`);
      const release = newest(await r.text());
      if (!release) throw new Error("has no version in it");
      this.store.setSetting("release", release);
    } catch (e) { console.error("update feed:", (e as Error).message); } // what was known stays known
    this.changed();
  }

  view(): UpdateView | undefined {
    const { version, notes } = this.store.setting<Partial<Release>>("release", {});
    if (!version || !config.engineRelease || compareVersions(version, config.engineRelease) <= 0) return undefined;
    const { skipped, until = 0 } = this.store.setting<Answer>("release-answer", {});
    return { version, notes: notes ?? "", ask: skipped !== version && until <= Date.now() };
  }

  /** Kept here and not in the browser, so an answer on the phone counts on the computer too. */
  answer(how: "later" | "skip"): void {
    const version = this.view()?.version;
    if (version) this.store.setSetting("release-answer", how === "skip" ? { skipped: version } : { until: Date.now() + LATER });
    this.changed();
  }
}
