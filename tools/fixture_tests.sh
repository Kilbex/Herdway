#!/bin/bash
# Full integrated fixture suite outside Desktop. No real-home smoke tests or live MCP.
set -euo pipefail
HERDWAY_FIXTURE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_FIXTURE_OUTPUT="$HERDWAY_FIXTURE_ROOT/build/release-hardening"
mkdir -p "$HERDWAY_FIXTURE_OUTPUT"
# Each guard fails on a match, and on a search that did not run. `if rg …` read rg's "command not found" as no match,
# and rg is not on the PATH a plain `bash` gets on this Mac, so both guards passed without searching.
forbid() {  # the message, then grep's arguments
  local message="$1" status=0
  shift
  /usr/bin/grep -rEn "$@" || status=$?
  if [ "$status" -eq 0 ]; then echo "$message" >&2; exit 1; fi
  if [ "$status" -ne 1 ]; then echo "A guard's search failed (grep exit $status)." >&2; exit 1; fi
}
forbid "Use TestDefaults for disk-backed preference suites so teardown also removes the plist." \
  --include='*.swift' --exclude=TestDefaults.swift 'UserDefaults[[:space:]]*\([[:space:]]*suiteName[[:space:]]*:' "$HERDWAY_FIXTURE_ROOT/HerdwayTests"
# With any options in front of the name: `killall -9 Herdway` and `pkill Herdway` passed.
forbid "A tool can stop the installed app by name. Stop the process the tool launched." --exclude-dir=__pycache__ \
  "(pkill|killall)([[:space:]]+-[[:alnum:]]+)*[[:space:]]+[\"']?Herdway([\"']|[[:space:];]|\$)" "$HERDWAY_FIXTURE_ROOT/tools"
# The work copy the layout test prepares, held across both runs.
source "$HERDWAY_FIXTURE_ROOT/tools/work_copy.sh"
herdway_lock_work_copy "$(herdway_work_copy "$HERDWAY_FIXTURE_ROOT")"
# The standalone LaunchServices helper is outside the Xcode app target.
xcrun swiftc -typecheck "$HERDWAY_FIXTURE_ROOT/tools/launch_instance.swift"
# Runs the required focused layout regression and prepares a reusable, isolated source copy.
"$HERDWAY_FIXTURE_ROOT/tools/projects_layout_test.sh"
HERDWAY_FIXTURE_WORK="$(cat "$HERDWAY_FIXTURE_ROOT/build/projects-layout/source-copy.txt")"
python3 - "$HERDWAY_FIXTURE_ROOT/project.yml" "$HERDWAY_FIXTURE_WORK/project.yml" <<'PY'
from pathlib import Path
import sys
Path(sys.argv[2]).write_text(
    Path(sys.argv[1]).read_text()
    .replace('../MemoPier', 'MemoPier')
    .replace('../MCPTare', 'MCPTare')
    .replace('../QuotaPier', 'QuotaPier')
)
PY
xcodegen generate --spec "$HERDWAY_FIXTURE_WORK/project.yml" > "$HERDWAY_FIXTURE_OUTPUT/fixture-generate.log" 2>&1
HERDWAY_FIXTURE_SCREENSHOTS="$HERDWAY_FIXTURE_WORK/screenshots"
rm -rf "$HERDWAY_FIXTURE_SCREENSHOTS"
mkdir -p "$HERDWAY_FIXTURE_SCREENSHOTS"
TEST_RUNNER_HERDWAY_MEMORY_LOAD_PROBE=1 \
TEST_RUNNER_HERDWAY_PROJECT_MEMORY_REVIEW_DIR="$HERDWAY_FIXTURE_SCREENSHOTS" \
  xcodebuild -project "$HERDWAY_FIXTURE_WORK/Herdway.xcodeproj" -scheme Herdway \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$HERDWAY_FIXTURE_WORK/DerivedData" -parallel-testing-enabled NO \
  -skip-testing:HerdwayTests/SmokeTests -skip-testing:HerdwayTests/BenchTests test \
  > "$HERDWAY_FIXTURE_OUTPUT/herdway-fixture-tests.log" 2>&1
mkdir -p "$HERDWAY_FIXTURE_OUTPUT/screenshots"
rsync -a "$HERDWAY_FIXTURE_SCREENSHOTS/" "$HERDWAY_FIXTURE_OUTPUT/screenshots/"
grep -E 'PROJECT_MEMORY_LOAD|Test run with' "$HERDWAY_FIXTURE_OUTPUT/herdway-fixture-tests.log"
