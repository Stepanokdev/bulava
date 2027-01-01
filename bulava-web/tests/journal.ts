/** Lines as the engine writes them to run-events.jsonl. The names and notes are copied from its journals (Bulava 1.21.1). */
export type Row = Record<string, unknown>;
export const row = (ms: number, id: string, stage: string, state: string, more: Row = {}): Row => ({ v: 1, at: new Date(ms).toISOString(), ms, run_id: "R", dispatch_id: "D", message_id: id.toUpperCase(), pipeline: "review-team", stage, state, ...more });
export const lines = (rows: Row[]) => rows.map((r) => `${JSON.stringify(r)}\n`).join("");

const FOLLOWUP = { note: "Продовження відкритої задачі", reason: "followup" };
/** Preparation up to Claude holding the brief. `t` is when it begins. */
export const prepared = (t: number, id: string, followup = false): Row[] => {
  const step = (n: number, s: string): Row[] => (followup ? [row(t + n, id, s, "skipped", { node: s, ...FOLLOWUP })] : [row(t + n, id, s, "running", { node: s }), row(t + n + 5, id, s, "done", { node: s })]);
  return [
    row(t, id, "pipeline", "running", { kind: "legacy", stages: [] }), row(t + 1, id, "context", "running", { node: "context" }), row(t + 2, id, "context", "done", { node: "context" }),
    ...step(10, "peer-claude"), ...step(20, "peer-codex"), ...step(30, "align"), row(t + 40, id, "compose", "running", { node: "compose" }), row(t + 41, id, "compose", "done", { node: "compose" }),
    row(t + 50, id, "deliver", "running", { node: "deliver" }), row(t + 51, id, "deliver", "delivered", { note: "Сесія підтвердила, що отримала бриф", node_role: "agent" }),
    row(t + 52, id, "deliver", "done", { node: "deliver" }), row(t + 53, id, "pipeline", "done", { note: "Підготовку завершено" }),
  ];
};
export const checks = (t: number, id: string): Row[] => [
  row(t, id, "gate", "running", { note: "Виконавець зупинився — ворота перевіряють" }), row(t + 1, id, "gate.scope", "done"), row(t + 2, id, "gate.verify", "running"),
  row(t + 3, id, "gate.verify", "done", { note: "Збірка й перевірки пройшли" }),
];
export const reviewing = (t: number, id: string, round: number, max: number | null = 5) => row(t, id, "gate.review", "running", { round, max });
export const sentBack = (t: number, id: string, round: number, findings: number, max: number | null = 5) => row(t, id, "gate.review", "retrying", { round, max, findings, note: `Повернуто на доопрацювання · зауважень: ${findings}` });
export const accepted = (t: number, id: string): Row[] => [row(t, id, "gate.review", "verified", { note: "Прийнято" }), row(t + 1, id, "run", "passed", { disposition: "passed" })];
