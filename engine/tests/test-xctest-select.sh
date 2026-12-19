#!/bin/bash
# A review round runs the XCTest classes the change reaches; the whole suite runs once, at the end.
#
# Bulava's own suite is ~1950 tests and seven minutes, and it ran in full before every review round
# — for a one-line change as much as for a new screen — in a DerivedData the round itself had just
# deleted, so each round was also a clean build (7 Dec). What must hold:
#   - a change to one type runs the test classes that name it, and only those;
#   - a change no test refers to runs none in the round, and the whole suite is owed at the end;
#   - a project file, or a selection that would be most of the suite, runs everything;
#   - whenever a round selected, the full suite is registered as a final check, and a round that
#     ran the whole suite and passed retires it;
#   - build products survive from round to round.
set -u
# A round chosen from the base: a fix round (VERIFY_ROUND >= 2) chooses from the previous round's
# snapshot instead (test-cheaper-checks.sh). Not inherited from whoever runs this suite.
unset VERIFY_ROUND VERIFY_FINAL
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export SUPERVISOR_STATE_DIR="$(mktemp -d)"
. "$ROOT/bin/supervisor-lib.sh"
VERIFY="$ROOT/bin/verify.sh"
SELECT="$ROOT/bin/lib/xctest-select.py"

pass=0; fail=0
ok(){ echo "  ✅ $1"; pass=$((pass+1)); }
no(){ echo "  ❌ $1"; fail=$((fail+1)); }
check(){ if eval "$2"; then ok "$1"; else no "$1 [$2]"; fi; }

STUB="$(mktemp -d)"; CALLS="$STUB/calls.log"
REPO="$(mktemp -d)"
trap 'rm -rf "$SUPERVISOR_STATE_DIR" "$STUB" "$REPO"' EXIT
cat > "$STUB/xcodebuild" <<SH
#!/bin/bash
case " \$* " in
  *" -list "*) echo '{"project":{"name":"App","schemes":["App"],"targets":["App","AppTests","AppUITests"]}}' ;;
  *" -showBuildSettings "*) echo '    SDKROOT = macosx' ;;
  *) echo "xcodebuild \$*" >> "$CALLS"; [ -n "\${XC_FAIL:-}" ] && exit 1 ;;
esac
exit 0
SH
chmod +x "$STUB/xcodebuild"

# An app with three types and a test class for each, plus a helper-free fourth test.
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t
  mkdir -p App AppTests App.xcodeproj
  printf 'struct Ledger {\n    func total() -> Int { 1 }\n}\n' > App/Ledger.swift
  printf 'final class Courier {\n    func deliver() {}\n}\n' > App/Courier.swift
  printf 'extension Courier {\n    func retryDelivery() {}\n}\n' > App/Courier+Retry.swift
  printf 'enum Palette { case dark }\n' > App/Palette.swift
  printf '{ "objects": {} }\n' > App.xcodeproj/project.pbxproj
  printf 'import XCTest\nfinal class LedgerTests: XCTestCase { func testTotal() { _ = Ledger().total() } }\n' > AppTests/LedgerTests.swift
  printf 'import XCTest\nnonisolated final class CourierTests: XCTestCase { func testDeliver() { Courier().deliver() } }\n' > AppTests/CourierTests.swift
  printf 'import XCTest\nfinal class RetryTests: XCTestCase { func testRetry() { Courier().retryDelivery() } }\n' > AppTests/RetryTests.swift
  printf 'import XCTest\nfinal class PaletteTests: XCTestCase { func testDark() { _ = Palette.dark } }\n' > AppTests/PaletteTests.swift
  printf 'import XCTest\nfinal class OtherTests: XCTestCase { func testNothing() {} }\n' > AppTests/OtherTests.swift
  git add -A && git commit -qm init )
BASE="$(git -C "$REPO" rev-parse HEAD)"
IDIR="$(instance_dir "$(slug_for "$REPO")")"; mkdir -p "$IDIR"
printf '%s\n' "$(canon_path "$REPO")" > "$IDIR/project"
CHECKS="$IDIR/checks.jsonl"

sel(){ printf '%s\n' "$@" | python3 "$SELECT" "$REPO" "$BASE" AppTests AppUITests; }
round(){ : > "$CALLS"; EV="$(PATH="$STUB:$PATH" "$VERIFY" "$REPO" "$1" "$IDIR" "$BASE" 2>/dev/null)"; }
crit_status(){ jq -r --arg c "$1" '[.criteria[]|select(.criterion|startswith($c))|.status]|first // "absent"' "$EV" 2>/dev/null; }
final_registered(){ jq -e 'select(.engine == true and .final == true)' "$CHECKS" >/dev/null 2>&1; }

echo "== the selection itself =="
printf 'struct Ledger {\n    func total() -> Int { 2 }\n}\n' > "$REPO/App/Ledger.swift"
check "a change inside a type selects the tests that name it" '[ "$(sel App/Ledger.swift)" = "AppTests/LedgerTests" ]'
git -C "$REPO" checkout -q -- .
printf 'extension Courier {\n    func retryDelivery() { print(1) }\n}\n' > "$REPO/App/Courier+Retry.swift"
check "an extension selects by the member it changes, not the type everybody names" \
  '[ "$(sel "App/Courier+Retry.swift")" = "AppTests/RetryTests" ]'
git -C "$REPO" checkout -q -- .
check "a test file that changed selects its own class" '[ "$(sel AppTests/OtherTests.swift)" = "AppTests/OtherTests" ]'
check "a project file selects everything"              '[ "$(sel App.xcodeproj/project.pbxproj)" = ALL ]'
( cd "$REPO" && printf '{ "objects": {}\n  MARKETING_VERSION = 1.0;\n  CURRENT_PROJECT_VERSION = 1;\n}\n' > App.xcodeproj/project.pbxproj \
  && git commit -qam "version lines" )
VBASE="$(git -C "$REPO" rev-parse HEAD)"
( cd "$REPO" && printf '{ "objects": {}\n  MARKETING_VERSION = 1.1;\n  CURRENT_PROJECT_VERSION = 2;\n}\n' > App.xcodeproj/project.pbxproj )
check "a release's version stamp in the project file selects nothing by itself" \
  '[ "$(printf "%s\n" App.xcodeproj/project.pbxproj | python3 "$SELECT" "$REPO" "$VBASE" AppTests AppUITests)" = UNTOUCHED ]'
check "with a code change beside it, only that change selects" \
  '[ "$( { printf "struct Ledger {\n    func total() -> Int { 9 }\n}\n" > "$REPO/App/Ledger.swift"; printf "%s\n" App.xcodeproj/project.pbxproj App/Ledger.swift | python3 "$SELECT" "$REPO" "$VBASE" AppTests AppUITests; } )" = "AppTests/LedgerTests" ]'
( cd "$REPO" && printf '{ "objects": {}\n  MARKETING_VERSION = 1.1;\n  CURRENT_PROJECT_VERSION = 2;\n  ENABLE_HARDENED_RUNTIME = NO;\n}\n' > App.xcodeproj/project.pbxproj )
check "any other project setting beside the version still selects everything" \
  '[ "$(printf "%s\n" App.xcodeproj/project.pbxproj | python3 "$SELECT" "$REPO" "$VBASE" AppTests AppUITests)" = ALL ]'
git -C "$REPO" reset -q --hard "$BASE"
check "a file outside what the app builds touches no test"  '[ "$(sel scripts/release.sh)" = UNTOUCHED ]'
printf 'struct Hidden {}\n' > "$REPO/App/Hidden.swift"
check "app code no test names selects none, and is not untouched" '[ "$(sel App/Hidden.swift)" = NONE ]'
rm -f "$REPO/App/Hidden.swift"
check "UI test targets are never listed"               '! sel AppTests/OtherTests.swift | grep -q AppUITests'
check "most of the suite is the whole suite"           '[ "$(sel App/Ledger.swift App/Courier.swift App/Palette.swift AppTests/OtherTests.swift)" = ALL ]'

echo "== the folders the project itself lists =="
SYNC="$(mktemp -d)"
( cd "$SYNC" && git init -q && git config user.email t@t && git config user.name t
  mkdir -p App AppTests App.xcodeproj site/demo
  printf 'struct Ledger { func total() -> Int { 1 } }\n' > App/Ledger.swift
  printf 'import XCTest\nfinal class LedgerTests: XCTestCase { func testTotal() { _ = Ledger().total() } }\n' > AppTests/LedgerTests.swift
  printf 'import XCTest\nfinal class PageTests: XCTestCase { func testPage() { _ = "index.html" } }\n' > AppTests/PageTests.swift
  for k in One Two Three; do printf 'import XCTest\nfinal class %sTests: XCTestCase { func testIt() {} }\n' "$k" > "AppTests/${k}Tests.swift"; done
  printf '// a helper script of the website\n' > site/demo/shot.swift
  printf '<p>v1</p>\n' > site/index.html; mkdir -p site/uk; printf '<p>uk</p>\n' > site/uk/index.html
  printf '{\n A = { isa = PBXFileSystemSynchronizedRootGroup; path = App; sourceTree = "<group>"; };\n B = { isa = PBXFileSystemSynchronizedRootGroup; path = AppTests; sourceTree = "<group>"; };\n}\n' > App.xcodeproj/project.pbxproj
  git add -A && git commit -qm init )
SBASE="$(git -C "$SYNC" rev-parse HEAD)"
printf '<p>v2</p>\n' > "$SYNC/site/index.html"
check "a generated web page is outside what the project builds, even beside Swift helpers" \
  '[ "$(printf "%s\n" site/index.html | python3 "$SELECT" "$SYNC" "$SBASE" AppTests)" = UNTOUCHED ]'
printf 'struct Ledger { func total() -> Int { 2 } }\n' > "$SYNC/App/Ledger.swift"
check "and a change in a listed folder still selects" \
  '[ "$(printf "%s\n" App/Ledger.swift site/index.html | python3 "$SELECT" "$SYNC" "$SBASE" AppTests)" = "AppTests/LedgerTests" ]'
mkdir -p "$SYNC/engine/bin"; printf 'print(1)\n' > "$SYNC/engine/bin/tool.py"
printf 'import XCTest\nfinal class ToolTests: XCTestCase { func testTool() { _ = "engine/bin/tool.py" } }\n' > "$SYNC/AppTests/ToolTests.swift"
printf 'import XCTest\nfinal class ShareTests: XCTestCase { func testShare() { _ = "artifacts/site/index.html" } }\n' > "$SYNC/AppTests/ShareTests.swift"
git -C "$SYNC" add -A && git -C "$SYNC" commit -qm tools
SBASE2="$(git -C "$SYNC" rev-parse HEAD)"
printf 'print(2)\n' > "$SYNC/engine/bin/tool.py"; printf '<p>v3</p>\n' > "$SYNC/site/index.html"
check "a file outside the app that a test runs by its path selects that test" \
  '[ "$(printf "%s\n" engine/bin/tool.py | python3 "$SELECT" "$SYNC" "$SBASE2" AppTests | tr "\n" " ")" = "OUTSIDE AppTests/ToolTests " ]'
mkdir -p "$SYNC/engine/tests"; printf 'true\n' > "$SYNC/engine/tests/test-artifact.sh"
printf 'import XCTest\nfinal class EngineTests: XCTestCase { func run(_ s: String) {} ; func testIt() { run("test-artifact.sh") } }\n' > "$SYNC/AppTests/EngineTests.swift"
git -C "$SYNC" add -A && git -C "$SYNC" commit -qm engine-tests
SBASE3="$(git -C "$SYNC" rev-parse HEAD)"
printf 'false\n' > "$SYNC/engine/tests/test-artifact.sh"
check "a script a test names only by its file name, the only file of that name, selects that test" \
  '[ "$(printf "%s\n" engine/tests/test-artifact.sh | python3 "$SELECT" "$SYNC" "$SBASE3" AppTests | tr "\n" " ")" = "OUTSIDE AppTests/EngineTests " ]'
check "a page whose name many files share is not taken for one a test names" \
  '[ "$(printf "%s\n" site/index.html | python3 "$SELECT" "$SYNC" "$SBASE3" AppTests)" = UNTOUCHED ]'
check "a path a test merely contains inside a longer one does not" \
  '[ "$(printf "%s\n" site/index.html | python3 "$SELECT" "$SYNC" "$SBASE2" AppTests)" = UNTOUCHED ]'
printf '// a helper script of the website, changed\n' > "$SYNC/site/demo/shot.swift"
check "a Swift script of the website is outside what the project builds" \
  '[ "$(printf "%s\n" site/demo/shot.swift | python3 "$SELECT" "$SYNC" "$SBASE3" AppTests)" = UNTOUCHED ]'
check "and builds nothing"                         '[ "$(printf "%s\n" site/demo/shot.swift | python3 "$SELECT" --builds "$SYNC")" = no ]'
check "a Swift file of the app builds it"          '[ "$(printf "%s\n" App/Ledger.swift | python3 "$SELECT" --builds "$SYNC")" = yes ]'
SI="$(instance_dir "$(slug_for "$SYNC")")"; mkdir -p "$SI"; printf '%s\n' "$(canon_path "$SYNC")" > "$SI/project"
git -C "$SYNC" checkout -q -- App engine site/index.html 2>/dev/null; git -C "$SYNC" status --porcelain > /dev/null
: > "$CALLS"; EV="$(PATH="$STUB:$PATH" "$VERIFY" "$SYNC" site-1 "$SI" "$SBASE3" 2>/dev/null)"
check "the verifier: a change only to the website's Swift builds no app and runs no XCTest" '! grep -q xcodebuild "$CALLS"'
check "and owes no full suite"                     '! jq -e "select(.engine == true)" "$SI/checks.jsonl" >/dev/null 2>&1'
rm -rf "$SYNC"

echo "== a round with a selection =="
printf 'struct Ledger {\n    func total() -> Int { 3 }\n}\n' > "$REPO/App/Ledger.swift"
round sel-1
check "only the reached class ran"                  'grep -q -- "-only-testing:AppTests/LedgerTests" "$CALLS" && ! grep -q "CourierTests" "$CALLS"'
check "the criterion says it was a selection"      '[ "$(crit_status "unit tests pass (1 classes")" = pass ]'
check "the whole suite is owed as a final check"   'final_registered'
check "it is the engine own check, outside the worker ten" \
  '[ "$(jq -c "select(.engine != true)" "$CHECKS" 2>/dev/null | grep -c .)" = 0 ]'
check "build products are kept outside the round's evidence" 'grep -q -- "-derivedDataPath $IDIR/DerivedData" "$CALLS"'
check "the final check runs the whole suite in the same place" \
  '[ "$(jq -r "select(.engine == true) | .argv | join(\" \")" "$CHECKS")" = "xcodebuild test -scheme App -destination platform=macOS -derivedDataPath $IDIR/DerivedData CODE_SIGNING_ALLOWED=NO" ]'

echo "== the engine's check is run even behind ten of the worker's =="
for i in 1 2 3 4 5 6 7 8 9 10; do
  jq -nc --arg c "worker check $i" --arg cwd "$REPO" '{criterion:$c, argv:["true"], cwd:$cwd, final:true}' >> "$CHECKS"
done
# The engine's line last, as it is when it was registered after the worker's.
jq -c 'select(.engine == true)' "$CHECKS" > "$CHECKS.e"; jq -c 'select(.engine != true)' "$CHECKS" > "$CHECKS.w"
cat "$CHECKS.w" "$CHECKS.e" > "$CHECKS"; rm -f "$CHECKS.e" "$CHECKS.w"
: > "$CALLS"
EV="$(PATH="$STUB:$PATH" VERIFY_FINAL=1 "$VERIFY" "$REPO" final-cap "$IDIR" "$BASE" 2>/dev/null)"
check "the full suite ran as the eleventh line"    '[ "$(crit_status "повний набір XCTest")" = pass ]'
jq -c 'select(.engine == true)' "$CHECKS" > "$CHECKS.e"; mv "$CHECKS.e" "$CHECKS"

echo "== a round that touches nothing the app builds (a version stamp, a script) =="
git -C "$REPO" checkout -q -- .
mkdir -p "$REPO/scripts"; printf 'echo hi\n' > "$REPO/scripts/release.sh"
rm -f "$CHECKS"
round untouched-1
check "no xcodebuild test in the round"            '! grep -q "xcodebuild test" "$CALLS"'
check "skipped, with why"                          '[ "$(crit_status "unit tests pass")" = skipped ]'
check "and nothing is owed at the end"             '! final_registered'
rm -f "$REPO/scripts/release.sh"; rmdir "$REPO/scripts"

echo "== a round no test can see =="
printf 'struct Hidden {}\n' > "$REPO/App/Hidden.swift"
rm -f "$CHECKS"
round none-1
check "no xcodebuild test in the round"            '! grep -q "xcodebuild test" "$CALLS"'
check "the tests are recorded as skipped, with why" '[ "$(crit_status "unit tests pass")" = skipped ]'
check "and the whole suite is owed at the end"     'final_registered'

echo "== the final pass runs the whole suite =="
: > "$CALLS"
EV="$(PATH="$STUB:$PATH" VERIFY_FINAL=1 "$VERIFY" "$REPO" final-1 "$IDIR" "$BASE" 2>/dev/null)"
check "xcodebuild test ran with no selection"      'grep -q "xcodebuild test -scheme App" "$CALLS" && ! grep -q -- "-only-testing" "$CALLS"'
check "and it is in the evidence as passed"        '[ "$(crit_status "повний набір XCTest")" = pass ]'

echo "== a round that ran everything and passed retires the debt =="
rm -f "$REPO/App/Hidden.swift"
printf '{ "objects": { } }\n' > "$REPO/App.xcodeproj/project.pbxproj"
XC_FAIL=1 round all-fail
check "a red full run leaves the debt in place"     'final_registered'
round all-1
check "everything ran"                              'grep -q "xcodebuild test -scheme App" "$CALLS" && ! grep -q -- "-only-testing" "$CALLS"'
check "a green full run retires it"                 '! final_registered'

echo "== switched off =="
git -C "$REPO" checkout -q -- .
printf 'struct Ledger {\n    func total() -> Int { 4 }\n}\n' > "$REPO/App/Ledger.swift"
: > "$CALLS"
EV="$(PATH="$STUB:$PATH" SUPERVISOR_XCTEST_SELECT=0 "$VERIFY" "$REPO" off-1 "$IDIR" "$BASE" 2>/dev/null)"
check "SUPERVISOR_XCTEST_SELECT=0 runs the whole suite" '! grep -q -- "-only-testing" "$CALLS" && grep -q "xcodebuild test" "$CALLS"'

echo "== only files outside the app changed: the tests that read them run once, at the end =="
# Night Shift, 8–19 Dec: a change to the engine's scripts built the app and ran its tests each round,
# because a few test classes read the scripts. Those classes are owed once before acceptance.
git -C "$REPO" checkout -q -- .; git -C "$REPO" clean -qfd
jq -c 'select(.engine != true)' "$CHECKS" > "$CHECKS.tmp" 2>/dev/null; mv -f "$CHECKS.tmp" "$CHECKS"
( cd "$REPO" && mkdir -p engine && printf '#!/bin/bash\necho run\n' > engine/run.sh && printf '#!/bin/bash\necho other\n' > engine/other.sh \
  && printf 'import XCTest\nfinal class EngineWordsTests: XCTestCase { func testWords() { _ = "engine/run.sh" } }\n' > AppTests/EngineWordsTests.swift \
  && printf 'import XCTest\nfinal class EngineOtherTests: XCTestCase { func testOther() { _ = "engine/other.sh" } }\n' > AppTests/EngineOtherTests.swift \
  && git add -A && git commit -qm engine )
BASE="$(git -C "$REPO" rev-parse HEAD)"
outside_line(){ jq -c 'select(.criterion | startswith("класи XCTest, що читають змінені файли поза застосунком"))' "$CHECKS" 2>/dev/null; }
echo '# one' >> "$REPO/engine/run.sh"
check "the selection says OUTSIDE and names the class"  '[ "$(sel engine/run.sh | head -1)" = OUTSIDE ] && sel engine/run.sh | grep -qx "AppTests/EngineWordsTests"'
round out-1
check "the round builds no app and runs no XCTest"      '! grep -q "xcodebuild" "$CALLS"'
check "the evidence says why, and names the class"      'jq -r ".criteria[] | select(.criterion == \"unit tests pass\") | .note" "$EV" | grep -q "run once before acceptance — no app build in this round" && jq -r ".criteria[] | select(.criterion == \"unit tests pass\") | .note" "$EV" | grep -q EngineWordsTests'
check "one final check of that class"               '[ -n "$(outside_line)" ] && outside_line | jq -e ".final == true and .engine == true and (.argv | index(\"-only-testing:AppTests/EngineWordsTests\") != null)" >/dev/null'
check "and not the full suite"                      '! jq -e "select(.criterion == \"повний набір XCTest — один раз, перед прийняттям (рушій)\")" "$CHECKS" >/dev/null 2>&1'
echo '# one' >> "$REPO/engine/other.sh"
round out-2
check "a later round adds its class to the same check"  '[ "$(outside_line | jq -c "[.argv[] | select(startswith(\"-only-testing:\"))]")" = "[\"-only-testing:AppTests/EngineOtherTests\",\"-only-testing:AppTests/EngineWordsTests\"]" ]'
: > "$CALLS"
EV="$(PATH="$STUB:$PATH" VERIFY_FINAL=1 "$VERIFY" "$REPO" out-final "$IDIR" "$BASE" 2>/dev/null)"
check "the final pass runs exactly those classes"      'grep -q -- "-only-testing:AppTests/EngineWordsTests" "$CALLS" && grep -q -- "-only-testing:AppTests/EngineOtherTests" "$CALLS" && [ "$(grep -c "xcodebuild test" "$CALLS")" = 1 ]'
printf 'struct Ledger {\n    func total() -> Int { 9 }\n}\n' > "$REPO/App/Ledger.swift"
round out-3
check "a change in the app: tested in the round as before, the full suite owed covers the rest" 'grep -q "only-testing:AppTests/LedgerTests" "$CALLS" && jq -e "select(.criterion == \"повний набір XCTest — один раз, перед прийняттям (рушій)\")" "$CHECKS" >/dev/null && [ -z "$(outside_line)" ]'

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
