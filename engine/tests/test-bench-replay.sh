#!/bin/bash
# The review bench (engine/bench) on a made-up session, so the bench itself is pinned without the real
# cases, which stay private:
#   • build-cases separates the reviewer's answer from the gate's wrapper, splits a team's answer back
#     into its members, and stops a case before a round the gate wrote itself (final checks)
#   • replay-case drives the real gate with those answers: the team reads first, then a fix check
#   • compare finds no divergence between an engine and itself, and calls a known blocker the candidate
#     passes "lost", one it parks "kept"
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }
W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT

mkdir -p "$W/projects/-p-demo"
fb() { jq -nc --arg t "$1" --arg ts "$2" '{type:"user",timestamp:$ts,message:{role:"user",content:$t}}'; }
{
  jq -nc '{type:"user",timestamp:"2026-12-01T10:00:00Z",message:{role:"user",content:"Додай експорт у CSV для звіту."}}'
  fb "Stop hook feedback:
🌙 Codex-супервізор НЕ приймає роботу (раунд 1, ще 19 можливих):

STATE: COMPLETE
VERDICT: FAIL
REVIEW TEAM: 3 of 3 reviewers answered (Contract and business logic, Security and data integrity, State transitions and integrations).

— Contract and business logic: FAIL —
1. [acceptance_failure] src/export.ts — порожній звіт дає файл без заголовка REACH: ordinary

— Security and data integrity: FAIL —
1. [acceptance_failure] src/export.ts — коми в назвах ламають колонки REACH: data-loss

— State transitions and integrations: PASS —

Виправ усі пункти повністю — без заглушок." "2026-12-01T10:10:00Z"
  fb "Stop hook feedback:
🌙 Codex-супервізор НЕ приймає роботу (раунд 2, зупинюсь, якщо 2 раунди поспіль жоден пункт не закриється; стеля — 20):

STATE: COMPLETE
VERDICT: FAIL
DUPLICATES: NONE
T1: FIXED
T2: OPEN — коми досі ламають колонки

STILL OPEN FROM THE REVIEW (not confirmed fixed; ids are stable):
T2: [acceptance_failure] коми в назвах ламають колонки REACH: data-loss

Виправ усі пункти повністю." "2026-12-01T10:20:00Z"
  fb "Stop hook feedback:
🌙 Фінальні перевірки (add-check --final) не пройшли — роботу не прийнято:
[FINAL CHECKS] 1. [acceptance_failure] Final check not passed" "2026-12-01T10:30:00Z"
} > "$W/projects/-p-demo/s1.jsonl"

echo "===== build-cases ====="
python3 "$ROOT/bench/build-cases.py" "$W/cases" --projects "$W/projects" --since 2000-01-01 > "$W/build.out"
C="$(ls -d "$W"/cases/*/ | head -1)"; C="${C%/}"
check "one case, two reviewer rounds, stopped before the final checks" '[ "$(ls -d "$W"/cases/* | wc -l | tr -d " ")" = 1 ] && [ "$(jq ".rounds|length" "$C/meta.json")" = 2 ] && grep -q "1 cases cut" "$W/build.out"'
check "the case says where and why it was cut, and the fake Codex has no answer for it" '[ "$(jq -c "[.cut.at, .cut.kind]" "$C/meta.json")" = "[3,\"final-checks\"]" ] && [ ! -e "$C/round-3" ]'
check "the gate's wrapper is not in the answer"   '! grep -q "Виправ усі пункти\|STILL OPEN\|НЕ приймає" "$C/round-2/single.txt" && head -1 "$C/round-2/single.txt" | grep -q "^STATE: COMPLETE"'
check "the team is split into its members"        '[ -f "$C/round-1/contract.txt" ] && [ -f "$C/round-1/security.txt" ] && grep -q "VERDICT: PASS" "$C/round-1/state.txt" && grep -q "коми в назвах" "$C/round-1/security.txt" && ! grep -q "коми" "$C/round-1/contract.txt"'
check "the task is the human turn"                '[ "$(jq -r .task "$C/meta.json")" = "Додай експорт у CSV для звіту." ]'

echo "===== replay through the real gate ====="
"$ROOT/bench/replay-case.sh" "$ROOT" "$C" "$W/r.jsonl"
check "round 1: the team read it and sent it back" '[ "$(sed -n 1p "$W/r.jsonl" | jq -r .decision)" = sent_back ] && sed -n 1p "$W/r.jsonl" | jq -r .asked | grep -q "security/first"'
check "the ledger holds both items"                '[ "$(sed -n 1p "$W/r.jsonl" | jq -c .open)" = "[\"T1\",\"T2\"]" ]'
check "round 2: a fix check by one reviewer, T2 still open" '[ "$(sed -n 2p "$W/r.jsonl" | jq -r .asked)" = "single/fixcheck " ] && [ "$(sed -n 2p "$W/r.jsonl" | jq -c .open)" = "[\"T2\"]" ]'

echo "===== a gate that fails decides nothing ====="
BROKEN="$W/broken-engine"; mkdir -p "$BROKEN/hooks"; ln -s "$ROOT/bin" "$BROKEN/bin"
printf '#!/bin/bash\necho "boom" >&2\nexit 2\n' > "$BROKEN/hooks/review-gate.sh"; chmod +x "$BROKEN/hooks/review-gate.sh"
"$ROOT/bench/replay-case.sh" "$BROKEN" "$C" "$W/broken.jsonl"; brc=$?
check "the replay exits non-zero and says the gate failed" '[ "$brc" != 0 ] && [ "$(jq -r .decision "$W/broken.jsonl")" = gate-failed ] && jq -r .why "$W/broken.jsonl" | grep -q "exit 2"'
mkdir -p "$W/brokenrun"; cp "$W/broken.jsonl" "$W/brokenrun/$(basename "$C").jsonl"; echo "$brc" > "$W/brokenrun/$(basename "$C").jsonl.rc"
python3 - "$ROOT/bench" "$W/brokenrun" "$(basename "$C")" > "$W/broken.why" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); from run import problem
print(problem(sys.argv[2], sys.argv[3], 2))
PY
check "run.py calls that replay unusable"          'grep -q "replay exit 5" "$W/broken.why"'
printf '{"round":1,"decision":"none","asked":"","done":"","open":[],"secs":0,"why":"","reason":""}\n' > "$W/brokenrun/$(basename "$C").jsonl"; echo 0 > "$W/brokenrun/$(basename "$C").jsonl.rc"
python3 - "$ROOT/bench" "$W/brokenrun" "$(basename "$C")" > "$W/none.why" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); from run import problem
print(problem(sys.argv[2], sys.argv[3], 2))
PY
check "and a round with no decision is not an ending" 'grep -q "ended on none" "$W/none.why"'

echo "===== compare ====="
id="$(basename "$C")"
mkset(){ mkdir -p "$W/$1"; cat > "$W/$1/$id.jsonl"; echo 0 > "$W/$1/$id.jsonl.rc"; }
mkset base < "$W/r.jsonl"
mkset same < "$W/r.jsonl"
sed -n 1p "$W/r.jsonl" | jq -c '.decision="passed" | .reason="" | .open=[]' | mkset passes
sed -n 1p "$W/r.jsonl" | jq -c '.decision="debt" | .reason="" | .open=[]' | mkset debts
sed -n 1p "$W/r.jsonl" | jq -c '.decision="needs-user" | .reason=""' | mkset parks
sed -n 1p "$W/r.jsonl" | mkset cut     # sent back at round 1, then nothing: an incomplete replay
# The candidate restates an open item besides what the base sent: the same work, no divergence.
jq -c 'if .round == 1 then .reason += "\nT9: [acceptance_failure] an open item restated REACH: ordinary" else . end' "$W/r.jsonl" | mkset superset
# The candidate sends round 1 back without the data-loss item: demoted, a divergence.
jq -c 'if .round == 1 then .reason = (.reason | split("\n") | map(select(test("коми") | not)) | join("\n")) else . end' "$W/r.jsonl" | mkset drops
cmp_(){ python3 "$ROOT/bench/compare.py" "$W/cases" "$W/base" "$W/$1" --json "$W/c-$1.json" >/dev/null 2>&1; crc=$?; }
cmp_ same
check "a complete comparison exits 0"            '[ "$crc" = 0 ]'
check "an engine against itself: no divergence"    '[ "$(jq .summary.diverged "$W/c-same.json")" = 0 ] && [ "$(jq .summary.known_blockers_lost "$W/c-same.json")" = 0 ] && [ "$(jq .summary.known_blockers_kept "$W/c-same.json")" -ge 1 ]'
cmp_ superset
check "restating the open list is the same work: no divergence" '[ "$crc" = 0 ] && [ "$(jq .summary.diverged "$W/c-superset.json")" = 0 ]'
cmp_ drops
check "dropping a blocking item while sending back: demoted, and the data-loss blocker lost" '[ "$(jq .summary.demoted "$W/c-drops.json")" -ge 1 ] && [ "$(jq .summary.known_blockers_lost "$W/c-drops.json")" -ge 1 ]'
cmp_ passes
check "passing a data-loss blocker is a loss"      '[ "$(jq .summary.known_blockers_lost "$W/c-passes.json")" -ge 1 ] && [ "$(jq -r ".summary.cand_at_divergence.passed" "$W/c-passes.json")" = 1 ]'
cmp_ debts
check "accepting it with notes (debt) is a loss too" '[ "$(jq .summary.known_blockers_lost "$W/c-debts.json")" -ge 1 ]'
cmp_ parks
check "parking it for a person is not, and its items are parked, not demoted" '[ "$(jq .summary.known_blockers_lost "$W/c-parks.json")" = 0 ] && [ "$(jq .summary.known_blockers_parked "$W/c-parks.json")" -ge 1 ] && [ "$(jq .summary.demoted "$W/c-parks.json")" = 0 ] && [ "$(jq .summary.parked_items "$W/c-parks.json")" -ge 1 ]'
check "what the base raised only after that park is named as not reached" '[ "$(jq .summary.known_blockers_not_reached "$W/c-parks.json")" -ge 1 ]'
check "every known blocker is in exactly one place" '( for c in same passes debts parks; do jq -e ".summary | .known_blockers_total == .known_blockers_kept + .known_blockers_lost + .known_blockers_parked + .known_blockers_not_reached + .known_blockers_not_comparable" "$W/c-$c.json" >/dev/null || exit 1; done )'
cmp_ cut
check "an incomplete comparison exits non-zero"  '[ "$crc" != 0 ]'
cmp_ missing-dir
check "a candidate with no results at all: non-zero, every case listed" '[ "$crc" != 0 ] && [ "$(jq .summary.unusable "$W/c-missing-dir.json")" = 1 ] && [ "$(jq .summary.cases "$W/c-missing-dir.json")" = 0 ]'
cmp_ cut
check "an incomplete replay is not compared, and says so" '[ "$(jq .summary.unusable "$W/c-cut.json")" = 1 ] && [ "$(jq .summary.cases "$W/c-cut.json")" = 0 ] && jq -r ".unusable[0].why" "$W/c-cut.json" | grep -q "stopped at round 1 of 2"'

echo "===== reading what the gate sent back ====="
long="$(printf 'x%.0s' $(seq 1 450))"
python3 - "$ROOT/bench" "$long" > "$W/items.out" <<'PY'
import sys; sys.path.insert(0, sys.argv[1]); from compare import items
long = sys.argv[2]
reason = "\n".join([
  "1. [acceptance_failure] " + long + " REACH: data-loss",
  "T1: FIXED", "T3: SAME AS T1", "T2: OPEN — still broken",
  "T2: [acceptance_failure] the list loses rows REACH: ordinary",
  "2. [related_improvement] polish"])
it = items(reason)
print(sum(1 for t, b in it.items() if b and "REACH: data-loss" in t), sum(1 for t in it if t.startswith(("T1:", "T3:", "T2: OPEN"))), sum(1 for t, b in it.items() if b), len(it))
PY
check "a long data-loss item keeps its tag; statuses are not items" '[ "$(cat "$W/items.out")" = "1 0 2 3" ]'

echo; echo "passed: $pass, failed: $fail"
[ "$fail" = 0 ]
