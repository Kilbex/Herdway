#!/bin/bash
# Paired synthetic Release measurement. No real-home scan or live MCP execution.
# Usage: tools/scan_option2_probe.sh [source-checkout] [output-directory] [baseline]
set -euo pipefail
HERDWAY_OPTION2_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_OPTION2_SOURCE="${1:-$HERDWAY_OPTION2_ROOT}"
HERDWAY_OPTION2_OUTPUT="${2:-$HERDWAY_OPTION2_ROOT/build/scan-option2/probe}"
HERDWAY_OPTION2_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-option2-probe.XXXXXX")"
trap 'rm -rf "$HERDWAY_OPTION2_WORK"' EXIT
mkdir -p "$HERDWAY_OPTION2_OUTPUT"
HERDWAY_OPTION2_OUTPUT="$(cd "$HERDWAY_OPTION2_OUTPUT" && pwd)"
for directory in Herdway HerdwayTests Config; do
  rsync -a --exclude=.agents "$HERDWAY_OPTION2_SOURCE/$directory" "$HERDWAY_OPTION2_WORK/"
done
cp "$HERDWAY_OPTION2_SOURCE/project.yml" "$HERDWAY_OPTION2_WORK/project.yml"
HERDWAY_OPTION2_SIBLINGS="$HERDWAY_OPTION2_SOURCE/.."
[[ -d "$HERDWAY_OPTION2_SIBLINGS/MemoPier" ]] || HERDWAY_OPTION2_SIBLINGS="$HERDWAY_OPTION2_ROOT/.."
mkdir -p "$HERDWAY_OPTION2_WORK/MemoPier" "$HERDWAY_OPTION2_WORK/MCPTare" "$HERDWAY_OPTION2_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_OPTION2_SIBLINGS/MemoPier/Sources" \
  "$HERDWAY_OPTION2_SIBLINGS/MemoPier/Tests" "$HERDWAY_OPTION2_SIBLINGS/MemoPier/tools" \
  "$HERDWAY_OPTION2_SIBLINGS/MemoPier/Package.swift" "$HERDWAY_OPTION2_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_OPTION2_SIBLINGS/MCPTare/Sources" \
  "$HERDWAY_OPTION2_SIBLINGS/MCPTare/Tests" "$HERDWAY_OPTION2_SIBLINGS/MCPTare/Package.swift" "$HERDWAY_OPTION2_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_OPTION2_SIBLINGS/QuotaPier/Sources" \
  "$HERDWAY_OPTION2_SIBLINGS/QuotaPier/Tests" "$HERDWAY_OPTION2_SIBLINGS/QuotaPier/Package.swift" "$HERDWAY_OPTION2_WORK/QuotaPier/"
cp "$HERDWAY_OPTION2_ROOT/HerdwayTests/ScanInteractionResourceTests.swift" "$HERDWAY_OPTION2_WORK/HerdwayTests/"
cp "$HERDWAY_OPTION2_ROOT/HerdwayTests/ScanNavigationResourceTests.swift" "$HERDWAY_OPTION2_WORK/HerdwayTests/"
python3 - "$HERDWAY_OPTION2_WORK/project.yml" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = (
    path.read_text()
    .replace('../MemoPier', 'MemoPier')
    .replace('../MCPTare', 'MCPTare')
    .replace('../QuotaPier', 'QuotaPier')
)
old = '      - path: HerdwayTests\n'
assert text.count(old) == 1
path.write_text(text.replace(old, '      - path: HerdwayTests/TestSandbox.swift\n'
                                 '      - path: HerdwayTests/TestDefaults.swift\n'
                                 '      - path: HerdwayTests/ScanInteractionResourceTests.swift\n'
                                 '      - path: HerdwayTests/ScanNavigationResourceTests.swift\n'))
PY
xcodegen generate --spec "$HERDWAY_OPTION2_WORK/project.yml" > "$HERDWAY_OPTION2_OUTPUT/generate.log" 2>&1
HERDWAY_OPTION2_BUILD=(-project "$HERDWAY_OPTION2_WORK/Herdway.xcodeproj" -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_OPTION2_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES -parallel-testing-enabled NO
  -only-testing:HerdwayTests/ScanNavigationResourceTests)
if [[ "${3:-}" == baseline ]]; then
  HERDWAY_OPTION2_BUILD+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS=HERDWAY_OPTION2_BASELINE)
fi
xcodebuild "${HERDWAY_OPTION2_BUILD[@]}" build-for-testing > "$HERDWAY_OPTION2_OUTPUT/build.log" 2>&1
for HERDWAY_OPTION2_RUN in 1 2 3; do
  TEST_RUNNER_HERDWAY_OPTION2_PROBE=1 xcodebuild "${HERDWAY_OPTION2_BUILD[@]}" test-without-building \
    > "$HERDWAY_OPTION2_OUTPUT/run-$HERDWAY_OPTION2_RUN.log" 2>&1
done
python3 - "$HERDWAY_OPTION2_OUTPUT" <<'PY'
from pathlib import Path
import json, re, statistics, subprocess, sys
output = Path(sys.argv[1])
runs = []
for path in sorted(output.glob('run-*.log')):
    text = path.read_text()
    assert '** TEST EXECUTE SUCCEEDED **' in text, path
    runs.extend(json.loads(match) for match in re.findall(r'SCAN_OPTION2 (\{[^\n]+\})', text))
assert len(runs) == 3
result = {'runs': runs, 'macOS': subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
          'xcode': subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
          'medianCommandDelaySeconds': statistics.median(value for run in runs for value in run['commandDelaySeconds']),
          'medianPreparationSeconds': statistics.median(value for run in runs for value in run['preparationSeconds']),
          'note': 'Synthetic list preparation and main-actor command scheduling; not end-to-end click-to-display latency. Footprint is one test-process sample, not a peak or leak measurement.'}
(output/'results.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps(result, indent=2))
PY
