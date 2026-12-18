#!/bin/bash
# Real native windows with synthetic scan publications. No scanner, real agent store or MCP execution.
# Usage: tools/navigation_stress.sh [source-checkout] [output-directory] [record-count]
set -euo pipefail
HERDWAY_NAV_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_NAV_SOURCE="${1:-$HERDWAY_NAV_ROOT}"
HERDWAY_NAV_OUTPUT="${2:-$HERDWAY_NAV_ROOT/build/navigation-crashes/release}"
HERDWAY_NAV_RECORDS="${3:-12000}"
HERDWAY_NAV_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-navigation-probe.XXXXXX")"
trap 'HERDWAY_NAV_STATUS=$?; if [[ "$HERDWAY_NAV_STATUS" == 0 ]]; then rm -rf "$HERDWAY_NAV_WORK"; else echo "Failed build/test copy retained at $HERDWAY_NAV_WORK" >&2; fi' EXIT
mkdir -p "$HERDWAY_NAV_OUTPUT"
HERDWAY_NAV_OUTPUT="$(cd "$HERDWAY_NAV_OUTPUT" && pwd)"
if [[ -e "$HERDWAY_NAV_OUTPUT/stress.xcresult" ]]; then
  echo "Choose a fresh output directory; $HERDWAY_NAV_OUTPUT/stress.xcresult already exists." >&2
  exit 2
fi
printf '%s\n' "$HERDWAY_NAV_WORK" > "$HERDWAY_NAV_OUTPUT/source-copy.txt"
rsync -a --exclude=.git --exclude=.agents --exclude=.claude --exclude=build --exclude=DerivedData \
  --exclude=dist --exclude=github --exclude=output "$HERDWAY_NAV_SOURCE/" "$HERDWAY_NAV_WORK/"
cp "$HERDWAY_NAV_ROOT/HerdwayTests/NavigationCrashTests.swift" "$HERDWAY_NAV_WORK/HerdwayTests/"
# Integrated builds need the pinned engine and its resource-sealing tools in the isolated copy.
HERDWAY_NAV_SIBLINGS="$HERDWAY_NAV_SOURCE/.."
[[ -d "$HERDWAY_NAV_SIBLINGS/MemoPier" ]] || HERDWAY_NAV_SIBLINGS="$HERDWAY_NAV_ROOT/.."
mkdir -p "$HERDWAY_NAV_WORK/MemoPier" "$HERDWAY_NAV_WORK/MCPTare" "$HERDWAY_NAV_WORK/QuotaPier"
rsync -a --delete --exclude=__pycache__ \
  "$HERDWAY_NAV_SIBLINGS/MemoPier/Sources" "$HERDWAY_NAV_SIBLINGS/MemoPier/Tests" "$HERDWAY_NAV_SIBLINGS/MemoPier/tools" \
  "$HERDWAY_NAV_SIBLINGS/MemoPier/Package.swift" "$HERDWAY_NAV_WORK/MemoPier/"
rsync -a --delete --exclude=__pycache__ \
  "$HERDWAY_NAV_SIBLINGS/MCPTare/Sources" "$HERDWAY_NAV_SIBLINGS/MCPTare/Tests" \
  "$HERDWAY_NAV_SIBLINGS/MCPTare/Package.swift" "$HERDWAY_NAV_WORK/MCPTare/"
rsync -a --delete --exclude=__pycache__ \
  "$HERDWAY_NAV_SIBLINGS/QuotaPier/Sources" "$HERDWAY_NAV_SIBLINGS/QuotaPier/Tests" \
  "$HERDWAY_NAV_SIBLINGS/QuotaPier/Package.swift" "$HERDWAY_NAV_WORK/QuotaPier/"
# Keep the application optimized and the driver quick to compile. The unrelated scene-shape reflection
# fixture references a missing SwiftUI opaque descriptor when linked against an optimized Xcode 27.1 app.
# It is covered by the full Debug fixture run, and is never part of this navigation-only probe.
python3 - "$HERDWAY_NAV_WORK/project.yml" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
source = path.read_text().replace('../MemoPier', 'MemoPier').replace('../MCPTare', 'MCPTare').replace('../QuotaPier', 'QuotaPier')
test_sources = "      - path: HerdwayTests\n"
if source.count(test_sources) != 1:
    raise SystemExit('Test source configuration changed; update this probe.')
source = source.replace(test_sources, test_sources + "        excludes:\n          - SweepTenAppTests.swift\n")
old = "        GENERATE_INFOPLIST_FILE: YES\n"
if source.count(old) != 1:
    raise SystemExit('Test target configuration changed; update this probe.')
path.write_text(source.replace(old, old + "        SWIFT_OPTIMIZATION_LEVEL: -Onone\n        SWIFT_COMPILATION_MODE: incremental\n"))
PY
cd "$HERDWAY_NAV_WORK"
xcodegen generate > "$HERDWAY_NAV_OUTPUT/generate.log" 2>&1
HERDWAY_NAV_BUILD=(-project Herdway.xcodeproj -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_NAV_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES -only-testing:HerdwayTests/NavigationCrashTests)
if ! grep -q 'struct WorkspaceDetail' Herdway/App/ContentView.swift; then
  HERDWAY_NAV_BUILD+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS=HERDWAY_NAVIGATION_BASELINE)
fi
xcodebuild "${HERDWAY_NAV_BUILD[@]}" build-for-testing > "$HERDWAY_NAV_OUTPUT/build.log" 2>&1
HERDWAY_NAV_SCREENSHOTS="$HERDWAY_NAV_WORK/screenshots"
rm -rf "$HERDWAY_NAV_SCREENSHOTS"
mkdir -p "$HERDWAY_NAV_SCREENSHOTS"
TEST_RUNNER_HERDWAY_NAVIGATION_RECORDS="$HERDWAY_NAV_RECORDS" \
TEST_RUNNER_HERDWAY_NAVIGATION_REVIEW_DIR="$HERDWAY_NAV_SCREENSHOTS" \
  xcodebuild "${HERDWAY_NAV_BUILD[@]}" test-without-building \
    -resultBundlePath "$HERDWAY_NAV_OUTPUT/stress.xcresult" > "$HERDWAY_NAV_OUTPUT/stress.log" 2>&1
mkdir -p "$HERDWAY_NAV_OUTPUT/screenshots"
rsync -a "$HERDWAY_NAV_SCREENSHOTS/" "$HERDWAY_NAV_OUTPUT/screenshots/"
python3 - "$HERDWAY_NAV_OUTPUT" <<'PY'
import json, pathlib, re, subprocess, sys
folder = pathlib.Path(sys.argv[1])
log = (folder / 'stress.log').read_text()
match = re.search(r'NAVIGATION_STRESS (.+)', log)
if not match or '** TEST EXECUTE SUCCEEDED **' not in log:
    raise SystemExit('Stress test did not complete; inspect stress.log')
result = {key: int(value) for key, value in re.findall(r'(\w+)=(\d+)', match[1])}
result['macOS'] = subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip()
result['xcode'] = subprocess.check_output(['xcodebuild', '-version'], text=True).strip()
result['note'] = 'Synthetic native-window stress test. Physical footprint is sampled once per round; not a leak diagnosis, allocation high-water mark, or click-to-display benchmark.'
(folder / 'results.json').write_text(json.dumps(result, indent=2) + '\n')
print(json.dumps(result, indent=2))
PY
