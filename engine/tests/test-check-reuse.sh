#!/bin/bash
# A registered check that passed is not run again while nothing it reads has changed.
#
# A server task (1 Dec 2026) touched three repositories of one workspace. Each review round, the
# checks about the two the round had not touched ran in full again: 25–31 minutes of "build and
# checks" before every round while a round changed a few lines. This lays out the factory's own
# shape — a workspace that is a repository, the task's repositories nested in it — and holds the
# rules: a check about an untouched repository is taken from the round it passed in, with its log;
# everything else that could make that pass untrue runs it again.
set -u
# What this suite pins is a pass taken on the very tree it ran on. A fix round also carries a pass
# across a change (owed before acceptance) — pinned in test-cheaper-checks.sh, off here.
export SUPERVISOR_FIX_ROUND_CARRY=0
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"

pass=0; fail=0
ok(){ printf '  \xe2\x9c\x85 %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  \xe2\x9d\x8c %s\n' "$1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

W="$(canon_path "$(mktemp -d)")"; COUNT="$(mktemp -d)"
trap 'rm -rf "$SUPERVISOR_STATE_DIR" "$W" "$COUNT"' EXIT
mkrepo(){ git -C "$1" init -q; git -C "$1" config user.email t@t; git -C "$1" config user.name t; }
mkrepo "$W"; printf 'A/\nB/\n' > "$W/.gitignore"; echo ws > "$W/README"; git -C "$W" add -A; git -C "$W" commit -qm base
for r in A B; do mkdir -p "$W/$r"; mkrepo "$W/$r"; echo "$r" > "$W/$r/code.txt"; git -C "$W/$r" add -A; git -C "$W/$r" commit -qm base; done
IDIR="$(instance_dir "$(slug_for "$W")")"; mkdir -p "$IDIR"
printf '%s\n' "$W" > "$IDIR/project"
printf '%s\037%s\037d\0370\n' "$W/A" "$(git -C "$W/A" rev-parse HEAD)" "$W/B" "$(git -C "$W/B" rev-parse HEAD)" > "$IDIR/extra-repos"
BASE="$(git -C "$W" rev-parse HEAD)"
ADD="$ROOT/bin/add-check.sh"

# Each check counts its runs in a file outside every repository, so counting does not change a tree.
reg(){ (cd "$W" && IDIR="$IDIR" bash "$ADD" "$@" >/dev/null 2>&1); }
reg "A: slow" -- bash -c "cd '$W/A' && echo x >> '$COUNT/A'"
reg "B: slow" -- bash -c "cd '$W/B' && test ! -e '$COUNT/B.fail' && echo x >> '$COUNT/B'"
runs(){ [ -f "$COUNT/$1" ] && wc -l < "$COUNT/$1" | tr -d ' ' || echo 0; }
R=0
verify(){ R=$((R + 1)); VERIFY_ROUND="$R" bash "$ROOT/bin/verify.sh" "$W" "sid" "$IDIR" "$BASE" >/dev/null 2>&1; EV="$IDIR/evidence/sid/evidence.json"; }
crit(){ jq -c --arg c "$1" '.criteria[] | select(.criterion == $c)' "$EV"; }

echo "===== round 1: both run, and each says how long it took ====="
echo one >> "$W/A/code.txt"; echo one >> "$W/B/code.txt"
verify
check "A ran"                                   '[ "$(runs A)" = 1 ]'
check "B ran"                                   '[ "$(runs B)" = 1 ]'
check "both passed"                             '[ "$(crit "B: slow" | jq -r .status)" = pass ]'
check "each criterion has duration_ms"          '[ "$(jq "[.criteria[] | select(.criterion|endswith(\": slow\")) | has(\"duration_ms\")] | all" "$EV")" = true ]'

echo
echo "===== round 2: only A changed — B is taken from round 1 ====="
echo two >> "$W/A/code.txt"
verify
check "A ran again"                             '[ "$(runs A)" = 2 ]'
check "B did not run"                           '[ "$(runs B)" = 1 ]'
check "B is a pass with exit 0"                 '[ "$(crit "B: slow" | jq -r "(.status + \" \" + (.exit_code|tostring))")" = "pass 0" ]'
check "B says the round it passed in"           '[ "$(crit "B: slow" | jq -r .reused.round)" = 1 ]'
check "B names what it read: B and the folder it runs in" 'crit "B: slow" | jq -e ".reused.inputs | keys == [\"'"$W"'\",\"'"$W/B"'\"]" >/dev/null'
check "B points at a log that is there"         '[ -f "$(crit "B: slow" | jq -r .artifact)" ]'
check "the note says it was not re-run"         'crit "B: slow" | jq -r .note | grep -q "not re-run: passed in round 1"'
check "A is not marked reused"                  '[ "$(crit "A: slow" | jq -r "has(\"reused\")")" = false ]'
check "the whole run is still a pass"           '[ "$(jq -r .overall_status "$EV")" = pass ]'

echo
echo "===== round 3: a change in B runs B ====="
echo three >> "$W/B/code.txt"
verify
check "B ran"                                   '[ "$(runs B)" = 2 ]'
echo "untracked" > "$W/B/new.txt"
verify
check "a new untracked file in B runs B"        '[ "$(runs B)" = 3 ]'

echo
echo "===== a failure forgets the pass ====="
touch "$COUNT/B.fail"; echo four >> "$W/B/code.txt"
verify
check "B failed"                                '[ "$(crit "B: slow" | jq -r .status)" = fail ]'
rm -f "$COUNT/B.fail"
verify; verify
check "after a failure B runs, then stands"     '[ "$(runs B)" = 4 ] && [ "$(crit "B: slow" | jq -r .reused.round)" = "$((R - 1))" ]'

echo
echo "===== the check itself changed ====="
reg "B: slow" -- bash -c "cd '$W/B' && test ! -e '$COUNT/B.fail' && echo x >> '$COUNT/B' && true"
verify
check "a new command under the same name runs"  '[ "$(runs B)" = 5 ]'
(cd "$W" && IDIR="$IDIR" bash "$ADD" --remove "B: slow" >/dev/null 2>&1)
check "removing a check drops its kept pass"    '! ls "$IDIR/check-passes/"*.json 2>/dev/null | xargs -n1 jq -r .criterion 2>/dev/null | grep -qx "B: slow"'
reg "B: slow" -- bash -c "cd '$W/B' && test ! -e '$COUNT/B.fail' && echo x >> '$COUNT/B' && true"
verify
check "registered again, it runs first"         '[ "$(runs B)" = 6 ]'

echo
echo "===== what is never taken from before ====="
SUPERVISOR_CHECK_REUSE=0 verify
check "SUPERVISOR_CHECK_REUSE=0 runs it"        '[ "$(runs B)" = 7 ]'
verify; b="$(runs B)"
for f in "$IDIR"/check-passes/*.json; do jq '.at -= 100' "$f" > "$f.t" && mv "$f.t" "$f"; done
SUPERVISOR_CHECK_REUSE_MAX_AGE=50 verify
check "a pass older than the limit runs again"  '[ "$(runs B)" = $((b + 1)) ]'
verify; b="$(runs B)"
for f in "$IDIR"/check-passes/*.log; do rm -f "$f"; done
verify
check "a pass whose log is gone runs again"     '[ "$(runs B)" = $((b + 1)) ]'
verify; b="$(runs B)"
VERIFY_ROUND=9 bash "$ROOT/bin/verify.sh" "$W" "sid" "$IDIR" "$(git -C "$W/A" rev-parse HEAD)" >/dev/null 2>&1
check "another base commit runs it"             '[ "$(runs B)" = $((b + 1)) ]'
reg --always "C: live" -- bash -c "echo x >> '$COUNT/C'"
verify; verify
check "--always runs every round"               '[ "$(runs C)" = 2 ]'
check "--always is recorded"                    '[ "$(jq -r "select(.criterion == \"C: live\") | .always" "$IDIR/checks.jsonl")" = true ]'

echo
echo "===== a command that names no repository reads all of them ====="
reg "D: all" -- bash -c "echo x >> '$COUNT/D'"
verify; verify
check "unchanged everywhere: taken"             '[ "$(runs D)" = 1 ]'
echo five >> "$W/A/code.txt"
verify
check "a change in any repository runs it"      '[ "$(runs D)" = 2 ]'

echo
echo "===== the final pass always runs ====="
reg --final "F: heavy" -- bash -c "cd '$W/B' && echo x >> '$COUNT/F'"
VERIFY_FINAL=1 bash "$ROOT/bin/verify.sh" "$W" "sid-final" "$IDIR" "$BASE" >/dev/null 2>&1
VERIFY_FINAL=1 bash "$ROOT/bin/verify.sh" "$W" "sid-final" "$IDIR" "$BASE" >/dev/null 2>&1
check "a --final check ran both times"          '[ "$(runs F)" = 2 ]'

echo
echo "===== a folder with no git ====="
P="$(canon_path "$(mktemp -d)")"; PI="$(instance_dir "$(slug_for "$P")")"; mkdir -p "$PI"; printf '%s\n' "$P" > "$PI/project"
(cd "$P" && IDIR="$PI" bash "$ADD" "P: any" -- bash -c "echo x >> '$COUNT/P'" >/dev/null 2>&1)
bash "$ROOT/bin/verify.sh" "$P" "sp" "$PI" "plain" >/dev/null 2>&1
bash "$ROOT/bin/verify.sh" "$P" "sp" "$PI" "plain" >/dev/null 2>&1
check "it runs every round"                     '[ "$(runs P)" = 2 ]'
rm -rf "$P"

echo
echo "===== which repository a command reads ====="
. "$ROOT/bin/lib/check-reuse.sh"
inputs_of(){ check_reuse_inputs "$(jq -nc --argjson a "$1" '{argv:$a}')" "$W" "$IDIR" "${2:-$W}" | tr '\n' ' '; }
check "make -C <ws>/A: A, and the workspace it runs in" '[ "$(inputs_of "[\"make\",\"-C\",\"$W/A\",\"verify\"]")" = "$W $W/A " ]'
check "a docker mount names B"                         '[ "$(inputs_of "[\"docker\",\"run\",\"-v\",\"$W/B:$W/B\",\"img\"]")" = "$W $W/B " ]'
check "a deeper path counts for its repository"        '[ "$(inputs_of "[\"cat\",\"$W/A/e2e/x.ts\"]")" = "$W $W/A " ]'
check "a sibling with a longer name is not A"          '[ "$(inputs_of "[\"ls\",\"${W}/AB\"]")" = "$W " ]'
check "nothing named, in the project: every repository" '[ "$(inputs_of "[\"make\",\"test\"]")" = "$W $W/A $W/B " ]'
check "run in B, naming nothing: B"                    '[ "$(inputs_of "[\"make\",\"verify\"]" "$W/B")" = "$W/B " ]'
check "run in B, naming A: B and A"                    '[ "$(inputs_of "[\"cat\",\"$W/A/x\"]" "$W/B")" = "$W/B $W/A " ]'
check "the run folder: a nested repository it was registered in" '[ "$(check_run_dir "{\"cwd\":\"$W/B\"}" "$W" "$IDIR")" = "$W/B" ]'
check "the run folder: anywhere else is the project"   '[ "$(check_run_dir "{\"cwd\":\"/tmp\"}" "$W" "$IDIR")" = "$W" ]'

echo
echo "===== registered from a nested repository, with a relative command ====="
R=$((R)); : > "$COUNT/N"
(cd "$W/B" && IDIR="$IDIR" bash "$ADD" "N: rel" -- bash -c "test -f code.txt && echo x >> '$COUNT/N'" >/dev/null 2>&1)
verify
check "it runs in B (its relative path resolves there)" '[ "$(crit "N: rel" | jq -r .status)" = pass ] && [ "$(runs N)" = 1 ]'
verify
check "unchanged B: taken from before"                 '[ "$(runs N)" = 1 ]'
echo six >> "$W/B/code.txt"
verify
check "a change in the repository it runs in runs it"  '[ "$(runs N)" = 2 ]'
echo seven >> "$W/A/code.txt"
verify
check "a change elsewhere does not"                    '[ "$(runs N)" = 2 ]'
(cd "$W/B" && IDIR="$IDIR" bash "$ADD" --remove "N: rel" >/dev/null 2>&1)

echo
echo "===== a new run on the same base starts with nothing taken ====="
verify; b="$(runs B)"
echo "another-run" > "$IDIR/run-id"
verify
check "a new run id runs it"                           '[ "$(runs B)" = $((b + 1)) ]'

echo
echo "===== each pass keeps its own log ====="
first="$(jq -r .log "$IDIR"/check-passes/*.json | head -1)"
echo eight >> "$W/A/code.txt"; echo eight >> "$W/B/code.txt"
verify
check "the earlier pass's log is still there"          '[ -f "$first" ]'
check "the new pass has a log of its own"              '[ "$(ls "$IDIR"/check-passes/*.log | wc -l | tr -d " ")" -gt 2 ]'

echo
echo "===== a tree that moves while the check runs ====="
reg "M: moves once" -- bash -c "echo x >> '$COUNT/M'; [ \$(wc -l < '$COUNT/M') -gt 1 ] || echo moved >> '$W/B/code.txt'"
verify
check "moved once: it ran again"                        '[ "$(runs M)" = 2 ]'
check "and the second result stands"                   '[ "$(crit "M: moves once" | jq -r .status)" = pass ]'
check "only one entry for it"                          '[ "$(jq "[.criteria[] | select(.criterion == \"M: moves once\")] | length" "$EV")" = 1 ]'
(cd "$W" && IDIR="$IDIR" bash "$ADD" --remove "M: moves once" >/dev/null 2>&1)
reg "K: keeps moving" -- bash -c "echo x >> '$COUNT/K'; echo again >> '$W/B/code.txt'"
verify
check "moved twice: inconclusive, not a pass"          '[ "$(crit "K: keeps moving" | jq -r .status)" = inconclusive ]'
check "and no pass kept for it"                        '! jq -r .criterion "$IDIR"/check-passes/*.json | grep -qx "K: keeps moving"'
(cd "$W" && IDIR="$IDIR" bash "$ADD" --remove "K: keeps moving" >/dev/null 2>&1)

echo
echo "===== the whole pass says how long it took ====="
check "evidence.json has a total duration_ms"          '[ "$(jq ".duration_ms | type" "$EV")" = "\"number\"" ]'

echo
if [ "$fail" -eq 0 ]; then echo "✅ check reuse: all $pass passed"; exit 0; fi
echo "❌ check reuse: $fail failed, $pass passed"; exit 1
