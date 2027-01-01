/**
 * Reads a question off Claude Code's own screen: permission dialogs, selection forms and any other
 * screen that waits on a key. A port of the Mac app's TerminalQuestionParser.
 */
export interface TerminalQuestion {
  text: string;
  options: string[];
  descriptions: Record<string, string>;
  indices: Record<string, number>;
  selected?: number;
  customIndex?: number;
  keys: Record<string, string[]>;
}

const RULE = /^[─━═╌┄┈╭╮╰╯├┤┌┐└┘│┃║ ]*$/;
const CURSORS = new Set(["❯", "›", "▶", "►", "→", ">"]);
const HINT = /(enter|return) to (confirm|select|continue|submit|accept|approve|choose|proceed)|esc to (cancel|exit|go back|close|dismiss|skip|reject|deny|decline)|press (enter|return)|arrow keys to|↑\/↓ to|\((y\/n|yes\/no)\)|\[(y\/n)\]/i;
const YES_NO = /\((y\/n|yes\/no)\)|\[(y\/n)\]/i;
const TAIL = "(?=\\s*(?:[·•,;.…)]|$|\\s{2,}))";

/** The screen counts down by itself; without the number it stays one question while it waits. */
export const steady = (pane: string) =>
  pane.replace(/(deny[\s│]+this[\s│]+request[\s│]+in[\s│]+)(?:\d{1,2}:\d{2}|\d+\s?s\b)/gi, "$1a moment");

function inside(line: string): string {
  let t = line.trimEnd();
  if (/[│┃║]$/.test(t)) t = t.slice(0, -1).trimEnd();
  const lead = t.search(/[^ ]/);
  if (lead >= 0 && "│┃║".includes(t[lead]!)) t = t.slice(lead + 1);
  return t;
}
const blank = (t: string) => RULE.test(t);
const isRule = (t: string) => !!t.trim() && blank(t);
const column = (t: string) => t.length - t.trimStart().length;

function cursor(t: string): { glyph: number; label: number } | null {
  const glyph = column(t);
  if (glyph + 2 >= t.length || !CURSORS.has(t[glyph]!) || t[glyph + 1] !== " ") return null;
  const label = glyph + 1 + (t.slice(glyph + 1).length - t.slice(glyph + 1).trimStart().length);
  return label < t.length ? { glyph, label } : null;
}

export function parseTerminal(pane: string): TerminalQuestion | null {
  const lines = steady(pane).split("\n").map(inside);
  const filled = lines.map((t, i) => [t, i] as const).filter(([t]) => !blank(t));
  const footer = filled.slice(-6).reverse().find(([t]) => HINT.test(t))?.[1];
  if (footer === undefined) return null;
  return list(lines, footer) ?? keysOnly(lines, footer);
}

function textAbove(lines: string[], row: number): string {
  const got: string[] = [];
  let i = row - 1, gaps = 0;
  while (i >= 0 && !lines[i]!.trim()) i--;
  for (; i >= 0 && got.length < 16; i--) {
    const t = lines[i]!;
    if (/─{4}/.test(t) || (isRule(t) && !t.includes("╌"))) break;
    if (!t.trim()) { if (++gaps >= 2) break; continue; }
    gaps = 0;
    if (!isRule(t) && !/[☐☒✔]/.test(t)) got.push(t.trim());
  }
  return got.reverse().join("\n");
}

function list(lines: string[], footer: number): TerminalQuestion | null {
  const floor = Math.max(0, footer - 40);
  let at = -1;
  for (let i = footer - 1; i >= floor; i--) if (cursor(lines[i]!)) { at = i; break; }
  if (at < 0) return null;
  const col = cursor(lines[at]!)!;
  const belongs = (t: string) => !blank(t) && (cursor(t)?.glyph === col.glyph || column(t) >= col.label);
  let first = at, last = at;
  while (first - 1 >= floor && belongs(lines[first - 1]!)) first--;
  while (last + 1 < footer && (belongs(lines[last + 1]!) || (isRule(lines[last + 1]!) && last + 2 < footer && belongs(lines[last + 2]!)))) last++;
  while (first < at && !cursor(lines[first]!) && column(lines[first]!) !== col.label) first++;

  const q: TerminalQuestion = { text: "", options: [], descriptions: {}, indices: {}, keys: {} };
  const rows: { label: string; index: number; note: string }[] = [];
  let numbered = false;
  for (let row = first; row <= last; row++) {
    const t = lines[row]!;
    if (blank(t)) continue;
    const c = cursor(t), above = rows.at(-1);
    if (c?.glyph === col.glyph || column(t) === col.label) {
      const label = t.slice(c?.label ?? col.label).trim();
      const n = /^(\d+)[.)]\s*(.+)$/.exec(label);
      if (n && !above) numbered = true;
      // Among numbered choices, a line at their column without a number is the rest of a long one, not a choice.
      if (!n && !c && numbered) { above!.label += ` ${label}`; continue; }
      const index = n ? Number(n[1]) : rows.length + 1;
      rows.push({ label: n ? n[2]! : label, index, note: "" });
      if (c) q.selected = index;
    } else if (above) above.note = [above.note, t.trim()].filter(Boolean).join(" ");
  }
  for (const { label: words, index, note } of rows) {
    let label = words.replace(/^[☐☒✔◯◉○● ]+/, "").trim();
    if (!label) continue;
    if (/^type something\.?$/i.test(label)) { q.customIndex = index; continue; }
    if (/chat about this/i.test(label)) continue;
    if (q.indices[label] !== undefined) label += ` (${index})`;
    q.options.push(label);
    q.indices[label] = index;
    if (note) q.descriptions[label] = note;
  }
  if (q.options.length < 2) return null;
  q.text = textAbove(lines, first) || "Claude Code";
  return q;
}

function keysOnly(lines: string[], footer: number): TerminalQuestion | null {
  const t = lines[footer]!;
  const q: TerminalQuestion = { text: "", options: [], descriptions: {}, indices: {}, keys: {} };
  const add = (label: string, keys: string[]) => { if (!q.keys[label]) { q.options.push(label); q.keys[label] = keys; } };
  const cap = (s: string | undefined, or: string) => { const w = (s || "").trim() || or; return w[0]!.toUpperCase() + w.slice(1); };
  if (YES_NO.test(t)) { add("Yes", ["y", "Enter?"]); add("No", ["n", "Enter?"]); }
  for (const m of t.matchAll(new RegExp(`\\b(?:press\\s+)?(?:enter|return)\\b(?:\\s+to\\s+([a-z][a-z ]*?))?${TAIL}`, "gi"))) add(`${cap(m[1], "Continue")} (Enter)`, ["Enter"]);
  for (const m of t.matchAll(new RegExp(`\\besc\\s+to\\s+([a-z][a-z ]*?)${TAIL}`, "gi"))) add(`${cap(m[1], "Cancel")} (Esc)`, ["Escape"]);
  if (!q.options.length) return null;
  const above = textAbove(lines, footer);
  q.text = YES_NO.test(t) ? [above, t.trim()].filter(Boolean).join("\n") : above || t.trim();
  return q;
}

/** The keys that choose `label`, or type `custom` into the form's own field. */
export function keysFor(q: TerminalQuestion, answer: { option?: string; custom?: string }): string[][] | null {
  if (answer.option !== undefined && q.keys[answer.option]) return q.keys[answer.option]!.map((k) => [k]);
  const target = answer.option !== undefined ? q.indices[answer.option] : q.customIndex;
  if (target === undefined || q.selected === undefined) return null;
  const move = target - q.selected;
  const steps = Array.from({ length: Math.abs(move) }, () => [move > 0 ? "Down" : "Up"]);
  if (answer.option !== undefined) return [...steps, ["Enter"]];
  return answer.custom ? [...steps, ["-l", answer.custom.replace(/\s*\n\s*/g, " ")], ["Enter"]] : null;
}
