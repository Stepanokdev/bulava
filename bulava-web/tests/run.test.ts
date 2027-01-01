import { mkdirSync, mkdtempSync, renameSync, writeFileSync, appendFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { assignJournal, readJournal, type Instance } from "../server/engine.ts";
import { readRun, type StepId } from "../shared/run.ts";
import type { Phase, RunItem } from "../shared/types.ts";
import { noteText } from "../web/src/notes.ts";
import { accepted, checks, lines, prepared, reviewing, row, sentBack, type Row } from "./journal.ts";

const A = "aaaaaaaa-0000-4000-8000-000000000001", B = "bbbbbbbb-0000-4000-8000-000000000002";
const folder = (rows: Row[], raw = "") => {
  const dir = mkdtempSync(join(tmpdir(), "journal-"));
  writeFileSync(join(dir, "run-events.jsonl"), lines(rows) + raw);
  return { dir } as Instance;
};
const about = (rows: Row[], id = A) => assignJournal(readJournal(folder(rows)).lines, [{ id }]).get(id)!;
const run = (rows: Row[], phase: Phase = "working", more: Partial<RunItem> = {}) => readRun({ pipeline: "review-team", review: true, sentAt: 0, events: about(rows), ...more }, phase);
const states = (r: ReturnType<typeof run>) => Object.fromEntries(r.rows.flat().map((s) => [s.id, s.state])) as Record<StepId, string>;
const step = (r: ReturnType<typeof run>, id: StepId) => r.rows.flat().find((s) => s.id === id)!;

describe("the steps of a run", () => {
  it("shows a follow-up as in the Mac app: skipped steps keep their place and say why, Claude works", () => {
    const r = run(prepared(100, A, true));
    expect(r.rows.map((x) => x.map((s) => s.id))).toEqual([["chat"], ["context"], ["peer-claude", "peer-codex"], ["align"], ["compose"], ["deliver"], ["scope"], ["verify"], ["review"]]);
    expect(states(r)).toEqual({ chat: "done", context: "done", "peer-claude": "skipped", "peer-codex": "skipped", align: "skipped", compose: "done", deliver: "running", scope: "queued", verify: "queued", review: "queued" });
    expect(step(r, "align").reason).toBe("followup");
  });

  it("tells two agents side by side apart", () => {
    const rows = prepared(100, A).filter((e) => (e.ms as number) <= 120 && !(e.stage === "peer-codex" && e.state === "done"));
    expect(states(run(rows, "preparing"))).toMatchObject({ "peer-claude": "done", "peer-codex": "running", align: "queued", deliver: "queued" });
  });

  it("counts rounds by what was reviewed, not by lines", () => {
    const rows = [...prepared(100, A), ...checks(1000, A), reviewing(1010, A, 1), sentBack(1100, A, 1, 4), sentBack(1101, A, 1, 4)];
    const back = run(rows);
    expect(states(back)).toMatchObject({ deliver: "running", scope: "queued", verify: "queued", review: "returned" });
    expect(step(back, "review")).toMatchObject({ round: 1, max: 5, findings: 4 });
    rows.push(...checks(2000, A), reviewing(2010, A, 2), row(2020, A, "gate.review", "waiting", { reason: "unreachable", note: "Рецензент недоступний — timeout" }), reviewing(2030, A, 2), sentBack(2100, A, 2, 1), ...checks(3000, A), reviewing(3010, A, 3), reviewing(3011, A, 3));
    const r = run(rows, "reviewing");
    expect(r.rounds.map((x) => [x.round, x.state, x.findings])).toEqual([[1, "returned", 4], [2, "returned", 1], [3, "running", undefined]]);
    expect(states(r)).toMatchObject({ deliver: "done", verify: "done", review: "running" });
    rows.push(...accepted(3100, A));
    const end = run(rows, "done");
    expect(end.outcome?.result).toBe("passed");
    expect(end.rounds.at(-1)).toMatchObject({ round: 3, state: "approved" });
    expect(Object.values(states(end)).filter((s) => s !== "done")).toEqual(["approved"]);
  });

  it("goes on counting where the engine's own number stands still, and invents no limit", () => {
    const r = run([...prepared(100, A), reviewing(1000, A, 1, null), sentBack(1010, A, 1, 2, null), reviewing(2000, A, 1, null)], "reviewing");
    expect(r.rounds.map((x) => [x.round, x.max])).toEqual([[1, undefined], [2, undefined]]);
  });

  it("does not count a verdict told again as another round", () => {
    const one = [...prepared(100, A), ...checks(1000, A), reviewing(1010, A, 1)], yes = (t: number) => row(t, A, "gate.review", "verified", { note: "Прийнято" });
    const list = (rows: Row[], phase: Phase = "done") => run(rows, phase).rounds.map((x) => [x.round, x.state, x.to]);
    expect(list([...one, yes(1100), yes(1101), yes(1102)])).toEqual([[1, "approved", 1100]]);
    // A retry of the reviewer itself, a repeated refusal, then a team in which each says yes.
    const team = [...one, row(1020, A, "gate.review", "waiting", { reason: "unreachable" }), reviewing(1030, A, 1), sentBack(1100, A, 1, 3), sentBack(1101, A, 1, 3), ...checks(2000, A), reviewing(2010, A, 2), yes(2100), yes(2101), yes(2102)];
    expect(list([...team, row(2200, A, "run", "passed")])).toEqual([[1, "returned", 1100], [2, "approved", 2100]]);
    // The engine's number stands still, and the refusal of the second round is told twice.
    expect(list([...one, sentBack(1100, A, 1, 3), reviewing(2000, A, 1), sentBack(2100, A, 1, 1), sentBack(2101, A, 1, 1)], "working")).toEqual([[1, "returned", 1100], [2, "returned", 2100]]);
    // The whole plan is accepted after its last part, with no review of its own.
    expect(list([...one, row(1100, A, "gate.piece", "accepted"), yes(1101)])).toEqual([[1, "approved", 1100]]);
  });

  it("follows the engine's marker when it is ahead of the journal", () => {
    const work = prepared(100, A), of = (rows: Row[], phase: Phase) => { const s = states(run(rows, phase)); return [s.deliver, s.scope, s.verify, s.review]; };
    expect(of(work, "working")).toEqual(["running", "queued", "queued", "queued"]);
    expect(of(work, "verifying")).toEqual(["done", "running", "queued", "queued"]);
    expect(of([...work, ...checks(1000, A).slice(0, 1)], "verifying")).toEqual(["done", "running", "queued", "queued"]);
    expect(of([...work, ...checks(1000, A).slice(0, 3)], "verifying")).toEqual(["done", "done", "running", "queued"]);
    expect(of(work, "reviewing")).toEqual(["done", "noRecord", "noRecord", "running"]);
    const back = [...work, ...checks(1000, A), reviewing(1010, A, 1), sentBack(1020, A, 1, 2)];
    expect(of(back, "reviewing")).toEqual(["running", "queued", "queued", "returned"]);
    expect(of(back, "verifying")).toEqual(["done", "running", "queued", "returned"]);
  });

  it("keeps a report's review apart from the review of the work", () => {
    const r = run([...prepared(100, A), row(900, A, "gate.reportReview", "retrying", { round: 1, max: 3, findings: 1 }), reviewing(1000, A, 1)], "reviewing");
    expect(r.rounds.map((x) => [x.report, x.round])).toEqual([[true, 1], [false, 1]]);
  });

  it("lets the last checks run after the review, and sends the work back when they fail", () => {
    const rows = [...prepared(100, A), ...checks(1000, A), reviewing(1010, A, 1), row(1100, A, "gate.verify", "running", { note: "Рев'ю прийняло роботу — виконую фінальні перевірки" })];
    const r = run(rows, "reviewing");
    expect([r.finalChecks, states(r).verify, states(r).review, r.rounds[0]!.state]).toEqual([true, "running", "approved", "approved"]);
    const back = run([...rows, row(1200, A, "gate.verify", "failed"), sentBack(1201, A, 1, 1)]);
    expect([states(back).deliver, states(back).review, back.rounds.length, back.rounds[0]!.state]).toEqual(["running", "returned", 1, "returned"]);
  });

  it("starts the count again for the next part of a plan", () => {
    const r = run([...prepared(100, A), reviewing(1000, A, 1), sentBack(1010, A, 1, 2), reviewing(1020, A, 2), row(1030, A, "gate.piece", "accepted"), reviewing(2000, A, 1)], "reviewing");
    expect(r.rounds.map((x) => [x.round, x.state])).toEqual([[1, "returned"], [2, "approved"], [1, "running"]]);
  });

  it("does not call unreviewed work reviewed", () => {
    // The end of a real run on the server: nothing changed, so the engine closed it without the checks.
    const end = row(1001, A, "run", "debt", { disposition: "debt", note: "Фінальне ревʼю не проводилось. Без Codex: фінальне ревʼю — заявлено «succeeded_no_change» без змін у коді — рушій прийняв це без рев'ю" });
    const rows = [...prepared(100, A), row(999, A, "outcome", "declared", { result: "succeeded_no_change" }), row(1000, A, "gate", "running"), end];
    expect(states(run(rows, "done"))).toMatchObject({ deliver: "done", scope: "notRun", verify: "notRun", review: "notRun" });
    expect(states(run(rows, "done", { review: false })).review).toBe("skipped");
    expect(noteText(end.note as string)).toBe("There was no final review. Claude changed no code, so there was nothing to review");
  });

  it("stands still when the chat does", () => {
    const work = prepared(100, A), review = [...work, ...checks(1000, A), reviewing(1010, A, 1)];
    for (const phase of ["stopped", "interrupted", "question", "limit", "offline", "needsReview", "done"] as const) for (const rows of [work, review]) {
      const r = run(rows, phase);
      expect([...Object.values(states(r)), ...r.rounds.map((x) => x.state)], phase).not.toContain("running");
    }
    expect(states(run(work, "stopped")).deliver).toBe("stopped");
    expect(states(run(review, "done")).review).toBe("interrupted"); // no verdict was seen, so none is claimed
  });

  it("shows no preparation for a message that had none, and admits what it does not know", () => {
    const direct = { direct: true, deliveredAt: 50, events: [] };
    expect(run([], "working", direct).rows.flat().map((s) => [s.id, s.state])).toEqual([["chat", "done"], ["deliver", "running"], ["scope", "queued"], ["verify", "queued"], ["review", "queued"]]);
    expect(states(run([], "working", { deliveredAt: 50, events: [] })).context).toBe("noRecord");
    const parked = [row(10, A, "deliver", "parked")];
    expect(states(run(parked, "queued")).deliver).toBe("parked");
    expect(states(run(parked, "working", { deliveredAt: 50 })).deliver).toBe("running"); // handed over later, with no line about it
    const limit = [...prepared(100, A), row(500, A, "agent", "waiting", { reason: "claude-limit" })];
    expect([states(run(limit, "limit")).deliver, states(run(limit)).deliver]).toEqual(["waiting", "running"]);
  });
});

describe("the engine's journal", () => {
  it("gives the checks to the message Claude was working on, whatever id they carry", () => {
    const rows = [...prepared(100, A), ...checks(1000, A), ...accepted(1010, A),
      ...checks(3000, A), reviewing(3010, A, 1), // the engine still names the last prepared message
      row(3500, "", "gate", "running")]; // or none at all
    const got = assignJournal(readJournal(folder(rows)).lines, [{ id: A }, { id: B, deliveredAt: 2000 }]);
    expect(Math.max(...got.get(A)!.map((e) => e.ms))).toBe(1011);
    expect(got.get(B)!.map((e) => e.ms)).toEqual([3000, 3001, 3002, 3003, 3010, 3500]);
  });

  it("does not take the checks of running work for those of a message being prepared", () => {
    const next = prepared(900, B).slice(0, 4), rows = [...prepared(100, A), ...next, ...checks(1000, B)];
    const got = assignJournal(readJournal(folder(rows)).lines, [{ id: A }, { id: B }]);
    expect(got.get(B)).toHaveLength(4);
    expect(got.get(A)!.at(-1)).toMatchObject({ stage: "gate.verify", state: "done" });
  });

  it("reads past a half-written line, a rotated file and lines that are not its own", () => {
    const i = folder([row(1, A, "context", "running")], 'null\n{"v":1}\n{"ms":2,"stage":"cont');
    const first = readJournal(i);
    expect(first.lines).toHaveLength(1);
    expect(readJournal(i)).toBe(first); // nothing new, nothing read
    renameSync(join(i.dir, "run-events.jsonl"), join(i.dir, "run-events.jsonl.1"));
    appendFileSync(join(i.dir, "run-events.jsonl"), lines([row(3, A, "context", "done")]));
    expect(readJournal(i).lines.map((l) => l.ms)).toEqual([1, 3]);
    mkdirSync(join(i.dir, "empty"));
    expect(readJournal({ dir: join(i.dir, "empty") } as Instance).lines).toEqual([]);
  });

  it("keeps one line of a check that says every minute it is still running", () => {
    const beat = (n: number) => row(1000 + n, A, "gate.verify", "running", { heartbeat: true, note: `Фінальні перевірки ще йдуть (${n} хв)` });
    const got = about([...prepared(100, A), beat(1), beat(2), beat(3)]);
    expect(got.filter((e) => e.heartbeat).map((e) => noteText(e.note!))).toEqual(["The final checks are still running, 3 min so far"]);
  });
});

it("says the engine's notes in English and leaves other people's words alone", () => {
  expect(noteText("Прийнято — Codex брав участь не в усьому. Без Codex: звірка позицій ×2 — Codex не звірив дві позиції — Claude працює за своєю; і ще 3")).toBe("Accepted. Codex did not take part in everything. Without Codex: comparing the positions ×2: Codex did not compare the positions; and 3 more");
  expect(noteText("codex зараз недоступний — вичерпано вікно, відновлення близько завтра о 09:00")).toBe("codex has reached its limit and is back around tomorrow at 09:00");
  expect(noteText("claude зупинився з помилкою (код 1) через 12с — bad gateway; повний лог: /tmp/x")).toBe("claude stopped with an error (code 1) after 12 s: bad gateway");
  expect(noteText("Зробив усе, що просили")).toBe("Зробив усе, що просили");
});

it("says the notes that came with Bulava 1.22", () => {
  expect(noteText("Прийнято, візуально не перевірено")).toBe("Accepted, but nobody checked how it looks");
  expect(noteText("Прийнято, візуально не перевірено — Codex брав участь не в усьому. Без Codex: підготовка")).toBe("Accepted, but nobody checked how it looks. Codex did not take part in everything. Without Codex: preparation");
  // Written by the gate of 1.22; what matters is that none of them reaches the page in Ukrainian.
  for (const note of [
    "Рецензентові нема на що подивитися — попросив показати кадри",
    "Рецензент не бачив, як це виглядає — попросив показати кадри",
    "Фінальні перевірки не вмістилися в час воріт (165 хв) — повертаю хід, перевірю на наступній зупинці",
    "Перевірки раунду не вмістилися в час воріт (165 хв) — повертаю хід, перевірю на наступній зупинці",
    "Перевірки двічі поспіль не вмістилися в час воріт — потрібна людина",
    "Перевірки двічі поспіль не вмістилися в час воріт — роботу не прийнято й не відхилено: скороти перевірки (важкі — у --final, зайві — прибрати) або виріши, як бути",
    "Передав агентові твоє повідомлення з Busy Chat — рев'ю після його відповіді",
  ]) expect(noteText(note)).not.toMatch(/[а-яіїєґ]/i);
});

it("says the note that came with Bulava 1.24", () => {
  expect(noteText("Ти відповів після питання агента — питаю в нього, чи воно ще стоїть")).toBe("You wrote after Claude asked for you. It was asked whether the question still stands");
});
