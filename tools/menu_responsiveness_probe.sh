#!/bin/bash
# Paired Release probe of Doctor publication and MCP context resolution. Synthetic data only.
# Usage: tools/menu_responsiveness_probe.sh [source-checkout] [output-directory]
set -euo pipefail
HERDWAY_MENU_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_MENU_SOURCE="${1:-$HERDWAY_MENU_ROOT}"
HERDWAY_MENU_OUTPUT="${2:-$HERDWAY_MENU_ROOT/build/menu-bar-investigation/probe}"
HERDWAY_MENU_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-menu-probe.XXXXXX")"
trap 'HERDWAY_MENU_STATUS=$?; if [[ "$HERDWAY_MENU_STATUS" == 0 ]]; then rm -rf "$HERDWAY_MENU_WORK"; else echo "Failed probe copy retained at $HERDWAY_MENU_WORK" >&2; fi' EXIT
mkdir -p "$HERDWAY_MENU_OUTPUT"
HERDWAY_MENU_OUTPUT="$(cd "$HERDWAY_MENU_OUTPUT" && pwd)"
rsync -a --exclude=.git --exclude=.agents --exclude=.claude --exclude=build --exclude=DerivedData \
  --exclude=dist --exclude=github --exclude=output "$HERDWAY_MENU_SOURCE/" "$HERDWAY_MENU_WORK/"
mkdir -p "$HERDWAY_MENU_WORK/MemoPier" "$HERDWAY_MENU_WORK/MCPTare" "$HERDWAY_MENU_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_MENU_ROOT/../MemoPier/Sources" \
  "$HERDWAY_MENU_ROOT/../MemoPier/Tests" "$HERDWAY_MENU_ROOT/../MemoPier/tools" \
  "$HERDWAY_MENU_ROOT/../MemoPier/Package.swift" "$HERDWAY_MENU_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_MENU_ROOT/../MCPTare/Sources" \
  "$HERDWAY_MENU_ROOT/../MCPTare/Tests" "$HERDWAY_MENU_ROOT/../MCPTare/Package.swift" "$HERDWAY_MENU_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_MENU_ROOT/../QuotaPier/Sources" \
  "$HERDWAY_MENU_ROOT/../QuotaPier/Tests" "$HERDWAY_MENU_ROOT/../QuotaPier/Package.swift" "$HERDWAY_MENU_WORK/QuotaPier/"
cp "$HERDWAY_MENU_ROOT/HerdwayTests/MenuBarResponsivenessResourceTests.swift" "$HERDWAY_MENU_WORK/HerdwayTests/"
python3 - "$HERDWAY_MENU_WORK/project.yml" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
source = path.read_text().replace('../MemoPier', 'MemoPier').replace('../MCPTare', 'MCPTare').replace('../QuotaPier', 'QuotaPier')
old = '      - path: HerdwayTests\n'
if source.count(old) != 1:
    raise SystemExit('Test source configuration changed; update this probe.')
source = source.replace(old, '      - path: HerdwayTests/TestSandbox.swift\n'
                            '      - path: HerdwayTests/TestDefaults.swift\n'
                            '      - path: HerdwayTests/MenuBarResponsivenessResourceTests.swift\n')
path.write_text(source)
PY
cd "$HERDWAY_MENU_WORK"
xcodegen generate > "$HERDWAY_MENU_OUTPUT/generate.log" 2>&1
HERDWAY_MENU_BUILD=(-project Herdway.xcodeproj -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_MENU_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO
  -only-testing:HerdwayTests/MenuBarResponsivenessResourceTests)
xcodebuild "${HERDWAY_MENU_BUILD[@]}" build-for-testing > "$HERDWAY_MENU_OUTPUT/build.log" 2>&1
for HERDWAY_MENU_RUN in 1 2 3; do
  TEST_RUNNER_HERDWAY_MENU_RESPONSIVENESS_PROBE=1 xcodebuild "${HERDWAY_MENU_BUILD[@]}" test-without-building \
    > "$HERDWAY_MENU_OUTPUT/run-$HERDWAY_MENU_RUN.log" 2>&1
done
python3 - "$HERDWAY_MENU_OUTPUT" <<'PY'
from pathlib import Path
import json, re, statistics, subprocess, sys
folder = Path(sys.argv[1])
runs = []
for path in sorted(folder.glob('run-*.log')):
    log = path.read_text()
    if not re.search(r'\*\* TEST (?:EXECUTE )?SUCCEEDED \*\*', log):
        raise SystemExit(f'Failed run: {path}')
    runs.extend(json.loads(row) for row in re.findall(r'MENU_RESPONSIVENESS (\{[^\n]+\})', log))
if len(runs) != 3:
    raise SystemExit(f'Expected three results; found {len(runs)}')
result = dict(runs=runs,
              resolutionSecondsMedian=statistics.median(row['resolutionSeconds'] for row in runs),
              publicationSecondsMedian=statistics.median(x for row in runs for x in row['publicationSeconds']),
              schedulingSecondsMedian=statistics.median(x for row in runs for x in row['schedulingSeconds']),
              macOS=subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
              xcode=subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
              note='Synthetic synchronous publication and main-actor scheduling; not click-to-display latency.')
(folder/'results.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps({key: value for key, value in result.items() if key != 'runs'}, indent=2))
PY
