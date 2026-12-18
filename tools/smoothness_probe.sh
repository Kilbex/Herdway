#!/bin/bash
# Identical synthetic workload on a chosen checkout; optimized application, native-window test driver.
# Usage: tools/smoothness_probe.sh [source-checkout] [fresh-output-directory]
set -euo pipefail
HERDWAY_SMOOTH_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_SMOOTH_SOURCE="${1:-$HERDWAY_SMOOTH_ROOT}"
HERDWAY_SMOOTH_OUTPUT="${2:-$HERDWAY_SMOOTH_ROOT/build/smoothness/after}"
HERDWAY_SMOOTH_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-smoothness-probe.XXXXXX")"
trap 'HERDWAY_SMOOTH_STATUS=$?; if [[ "$HERDWAY_SMOOTH_STATUS" == 0 ]]; then rm -rf "$HERDWAY_SMOOTH_WORK"; else echo "Failed probe copy retained at $HERDWAY_SMOOTH_WORK" >&2; fi' EXIT
mkdir -p "$HERDWAY_SMOOTH_OUTPUT"
HERDWAY_SMOOTH_OUTPUT="$(cd "$HERDWAY_SMOOTH_OUTPUT" && pwd)"
rsync -a --exclude=.git --exclude=.agents --exclude=.claude --exclude=build --exclude=DerivedData \
  --exclude=dist --exclude=github --exclude=output "$HERDWAY_SMOOTH_SOURCE/" "$HERDWAY_SMOOTH_WORK/"
HERDWAY_SMOOTH_SIBLINGS="$HERDWAY_SMOOTH_SOURCE/.."
[[ -d "$HERDWAY_SMOOTH_SIBLINGS/MemoPier" ]] || HERDWAY_SMOOTH_SIBLINGS="$HERDWAY_SMOOTH_ROOT/.."
mkdir -p "$HERDWAY_SMOOTH_WORK/MemoPier" "$HERDWAY_SMOOTH_WORK/MCPTare" "$HERDWAY_SMOOTH_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_SMOOTH_SIBLINGS/MemoPier/Sources" \
  "$HERDWAY_SMOOTH_SIBLINGS/MemoPier/Tests" "$HERDWAY_SMOOTH_SIBLINGS/MemoPier/tools" \
  "$HERDWAY_SMOOTH_SIBLINGS/MemoPier/Package.swift" "$HERDWAY_SMOOTH_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_SMOOTH_SIBLINGS/MCPTare/Sources" \
  "$HERDWAY_SMOOTH_SIBLINGS/MCPTare/Tests" "$HERDWAY_SMOOTH_SIBLINGS/MCPTare/Package.swift" "$HERDWAY_SMOOTH_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_SMOOTH_SIBLINGS/QuotaPier/Sources" \
  "$HERDWAY_SMOOTH_SIBLINGS/QuotaPier/Tests" "$HERDWAY_SMOOTH_SIBLINGS/QuotaPier/Package.swift" "$HERDWAY_SMOOTH_WORK/QuotaPier/"
cp "$HERDWAY_SMOOTH_ROOT/HerdwayTests/SmoothnessResourceTests.swift" "$HERDWAY_SMOOTH_WORK/HerdwayTests/"
cp "$HERDWAY_SMOOTH_ROOT/HerdwayTests/ScanInteractionResourceTests.swift" "$HERDWAY_SMOOTH_WORK/HerdwayTests/"
python3 - "$HERDWAY_SMOOTH_WORK/project.yml" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
source = path.read_text().replace('../MemoPier', 'MemoPier').replace('../MCPTare', 'MCPTare').replace('../QuotaPier', 'QuotaPier')
old = '      - path: HerdwayTests\n'
if source.count(old) != 1:
    raise SystemExit('Test source configuration changed; update this probe.')
source = source.replace(old, '      - path: HerdwayTests/TestSandbox.swift\n'
                            '      - path: HerdwayTests/TestDefaults.swift\n'
                            '      - path: HerdwayTests/ScanInteractionResourceTests.swift\n'
                            '      - path: HerdwayTests/SmoothnessResourceTests.swift\n')
path.write_text(source)
PY
cd "$HERDWAY_SMOOTH_WORK"
xcodegen generate > "$HERDWAY_SMOOTH_OUTPUT/generate.log" 2>&1
HERDWAY_SMOOTH_BUILD=(-project Herdway.xcodeproj -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_SMOOTH_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO
  -only-testing:HerdwayTests/SmoothnessResourceTests)
xcodebuild "${HERDWAY_SMOOTH_BUILD[@]}" build-for-testing > "$HERDWAY_SMOOTH_OUTPUT/build.log" 2>&1
for HERDWAY_SMOOTH_RUN in 1 2 3; do
  TEST_RUNNER_HERDWAY_SMOOTHNESS_PROBE=1 xcodebuild "${HERDWAY_SMOOTH_BUILD[@]}" test-without-building \
    > "$HERDWAY_SMOOTH_OUTPUT/run-$HERDWAY_SMOOTH_RUN.log" 2>&1
done
python3 - "$HERDWAY_SMOOTH_OUTPUT" <<'PY'
from pathlib import Path
import json, re, statistics, subprocess, sys
folder = Path(sys.argv[1])
runs = []
for path in sorted(folder.glob('run-*.log')):
    log = path.read_text()
    if '** TEST EXECUTE SUCCEEDED **' not in log:
        raise SystemExit(f'Failed run: {path}')
    runs.extend(json.loads(row) for row in re.findall(r'SMOOTHNESS (\{[^\n]+\})', log))
if len(runs) != 3:
    raise SystemExit(f'Expected three results; found {len(runs)}')
result = dict(runs=runs, macOS=subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
              xcode=subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
              attributionSecondsMedian=statistics.median(row['attributionSeconds'] for row in runs),
              note='Synthetic attribution and native body evaluations, not frame rate or input-to-display latency. Settles are included in update time. Footprint is the whole test host at one point, not a peak or leak measurement.')
(folder/'results.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps(result, indent=2))
PY
