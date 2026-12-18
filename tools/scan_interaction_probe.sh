#!/bin/bash
# Synthetic Release comparison. No live scan, real agent store, or MCP execution.
# Usage: tools/scan_interaction_probe.sh [source-checkout] [output-directory] [baseline]
# Pass baseline only for the pre-fix API. The same fixture is used on both revisions.
set -euo pipefail
HERDWAY_SCAN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_SCAN_SOURCE="${1:-$HERDWAY_SCAN_ROOT}"
HERDWAY_SCAN_OUTPUT="${2:-$HERDWAY_SCAN_ROOT/build/scan-responsiveness/probe}"
HERDWAY_SCAN_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-scan-probe.XXXXXX")"
trap 'rm -rf "$HERDWAY_SCAN_WORK"' EXIT
mkdir -p "$HERDWAY_SCAN_OUTPUT"
HERDWAY_SCAN_OUTPUT="$(cd "$HERDWAY_SCAN_OUTPUT" && pwd)"
rsync -a --exclude=.git --exclude=.agents --exclude=.claude --exclude=build --exclude=DerivedData \
  --exclude=dist --exclude=github --exclude=output "$HERDWAY_SCAN_SOURCE/" "$HERDWAY_SCAN_WORK/"
HERDWAY_SCAN_SIBLINGS="$HERDWAY_SCAN_SOURCE/.."
[[ -d "$HERDWAY_SCAN_SIBLINGS/MemoPier" ]] || HERDWAY_SCAN_SIBLINGS="$HERDWAY_SCAN_ROOT/.."
mkdir -p "$HERDWAY_SCAN_WORK/MemoPier" "$HERDWAY_SCAN_WORK/MCPTare" "$HERDWAY_SCAN_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_SCAN_SIBLINGS/MemoPier/Sources" \
  "$HERDWAY_SCAN_SIBLINGS/MemoPier/Tests" "$HERDWAY_SCAN_SIBLINGS/MemoPier/tools" \
  "$HERDWAY_SCAN_SIBLINGS/MemoPier/Package.swift" "$HERDWAY_SCAN_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_SCAN_SIBLINGS/MCPTare/Sources" \
  "$HERDWAY_SCAN_SIBLINGS/MCPTare/Tests" "$HERDWAY_SCAN_SIBLINGS/MCPTare/Package.swift" "$HERDWAY_SCAN_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_SCAN_SIBLINGS/QuotaPier/Sources" \
  "$HERDWAY_SCAN_SIBLINGS/QuotaPier/Tests" "$HERDWAY_SCAN_SIBLINGS/QuotaPier/Package.swift" "$HERDWAY_SCAN_WORK/QuotaPier/"
cp "$HERDWAY_SCAN_ROOT/HerdwayTests/ScanInteractionResourceTests.swift" "$HERDWAY_SCAN_WORK/HerdwayTests/"
python3 - "$HERDWAY_SCAN_WORK/project.yml" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
source = (
    path.read_text()
    .replace('../MemoPier', 'MemoPier')
    .replace('../MCPTare', 'MCPTare')
    .replace('../QuotaPier', 'QuotaPier')
)
old = "      - path: HerdwayTests\n"
new = ("      - path: HerdwayTests/TestSandbox.swift\n"
       "      - path: HerdwayTests/TestDefaults.swift\n"
       "      - path: HerdwayTests/ScanInteractionResourceTests.swift\n")
if source.count(old) != 1:
    raise SystemExit("Test source configuration changed; update this probe.")
path.write_text(source.replace(old, new))
PY
cd "$HERDWAY_SCAN_WORK"
xcodegen generate > "$HERDWAY_SCAN_OUTPUT/generate.log" 2>&1
HERDWAY_SCAN_BUILD=(-project Herdway.xcodeproj -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_SCAN_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES
  -only-testing:HerdwayTests/ScanInteractionResourceTests)
if [[ "${3:-}" == baseline ]]; then
  HERDWAY_SCAN_BUILD+=(SWIFT_ACTIVE_COMPILATION_CONDITIONS=HERDWAY_SCAN_BASELINE)
fi
xcodebuild "${HERDWAY_SCAN_BUILD[@]}" build-for-testing > "$HERDWAY_SCAN_OUTPUT/build.log" 2>&1
for HERDWAY_SCAN_RUN in 1 2 3; do
  TEST_RUNNER_HERDWAY_SCAN_RESOURCE_PROBE=1 xcodebuild "${HERDWAY_SCAN_BUILD[@]}" test-without-building \
    > "$HERDWAY_SCAN_OUTPUT/run-$HERDWAY_SCAN_RUN.log" 2>&1
done
python3 - "$HERDWAY_SCAN_OUTPUT" <<'PY'
from pathlib import Path
import json, re, statistics, subprocess, sys
folder = Path(sys.argv[1])
runs = []
for path in sorted(folder.glob('run-*.log')):
    text = path.read_text()
    if not re.search(r'\*\* TEST (?:EXECUTE )?SUCCEEDED \*\*', text):
        raise SystemExit(f'Test failed: {path}')
    for payload in re.findall(r'SCAN_INTERACTION (\{[^\n]+\})', text):
        runs.append(dict(run=path.stem, **json.loads(payload)))
if len(runs) != 3:
    raise SystemExit(f'Expected three measurements, found {len(runs)}')
result = dict(runs=runs, medians={key: statistics.median(row[key] for row in runs) for key in runs[0] if key != 'run'},
              macOS=subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
              xcode=subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
              note='Main-actor command scheduling during synthetic session publication, not end-to-end click-to-display latency. Run without other compilation or tests.')
(folder/'results.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps(result['medians'], indent=2))
PY
