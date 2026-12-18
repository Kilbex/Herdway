#!/bin/bash
# Reproducible Release microbenchmarks. All data is synthetic; the test host does not scan agent stores.
# Usage: tools/ui_performance_probe.sh [source-checkout] [output-directory]
# The current fixture is copied into the chosen checkout, so a before/after comparison uses identical work.
set -euo pipefail

HERDWAY_UI_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_UI_SOURCE="${1:-$HERDWAY_UI_ROOT}"
HERDWAY_UI_OUTPUT="${2:-$HERDWAY_UI_ROOT/build/ui-performance-review/probe}"
HERDWAY_UI_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-ui-probe.XXXXXX")"
trap 'rm -rf "$HERDWAY_UI_WORK"' EXIT

for HERDWAY_UI_TOOL in xcodegen xcodebuild rsync python3; do
  command -v "$HERDWAY_UI_TOOL" >/dev/null || { echo "Missing required tool: $HERDWAY_UI_TOOL" >&2; exit 1; }
done
mkdir -p "$HERDWAY_UI_OUTPUT"
HERDWAY_UI_OUTPUT="$(cd "$HERDWAY_UI_OUTPUT" && pwd)"
rsync -a --exclude=.git --exclude=.agents --exclude=.claude --exclude=build --exclude=DerivedData \
  --exclude=dist --exclude=github --exclude=output "$HERDWAY_UI_SOURCE/" "$HERDWAY_UI_WORK/"
HERDWAY_UI_SIBLINGS="$HERDWAY_UI_SOURCE/.."
[[ -d "$HERDWAY_UI_SIBLINGS/MemoPier" ]] || HERDWAY_UI_SIBLINGS="$HERDWAY_UI_ROOT/.."
mkdir -p "$HERDWAY_UI_WORK/MemoPier" "$HERDWAY_UI_WORK/MCPTare" "$HERDWAY_UI_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_UI_SIBLINGS/MemoPier/Sources" \
  "$HERDWAY_UI_SIBLINGS/MemoPier/Tests" "$HERDWAY_UI_SIBLINGS/MemoPier/tools" \
  "$HERDWAY_UI_SIBLINGS/MemoPier/Package.swift" "$HERDWAY_UI_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_UI_SIBLINGS/MCPTare/Sources" \
  "$HERDWAY_UI_SIBLINGS/MCPTare/Tests" "$HERDWAY_UI_SIBLINGS/MCPTare/Package.swift" "$HERDWAY_UI_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_UI_SIBLINGS/QuotaPier/Sources" \
  "$HERDWAY_UI_SIBLINGS/QuotaPier/Tests" "$HERDWAY_UI_SIBLINGS/QuotaPier/Package.swift" "$HERDWAY_UI_WORK/QuotaPier/"
cp "$HERDWAY_UI_ROOT/HerdwayTests/UIOptimizationResourceTests.swift" "$HERDWAY_UI_WORK/HerdwayTests/"
python3 - "$HERDWAY_UI_WORK/project.yml" <<'PY'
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
       "      - path: HerdwayTests/UIOptimizationResourceTests.swift\n")
if source.count(old) != 1:
    raise SystemExit("Test source configuration changed; update this probe before running it.")
path.write_text(source.replace(old, new))
PY

cd "$HERDWAY_UI_WORK"
xcodegen generate > "$HERDWAY_UI_OUTPUT/generate.log" 2>&1
HERDWAY_UI_BUILD=(-project Herdway.xcodeproj -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_UI_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO
  -only-testing:HerdwayTests/UIOptimizationResourceTests)
xcodebuild "${HERDWAY_UI_BUILD[@]}" build-for-testing > "$HERDWAY_UI_OUTPUT/build.log" 2>&1
for HERDWAY_UI_RUN in 1 2 3; do
  TEST_RUNNER_HERDWAY_UI_RESOURCE_PROBE=1 xcodebuild "${HERDWAY_UI_BUILD[@]}" test-without-building \
    > "$HERDWAY_UI_OUTPUT/run-$HERDWAY_UI_RUN.log" 2>&1
done
python3 - "$HERDWAY_UI_OUTPUT" <<'PY'
from pathlib import Path
import json, re, statistics, subprocess, sys
folder = Path(sys.argv[1])
runs = []
for path in sorted(folder.glob("run-*.log")):
    text = path.read_text()
    if not re.search(r"\*\* TEST (?:EXECUTE )?SUCCEEDED \*\*", text):
        raise SystemExit(f"Test failed: {path}")
    for name, payload in re.findall(r"UI_PERFORMANCE ([\w-]+) (\{[^\n]+\})", text):
        runs.append(dict(run=path.stem, probe=name, **json.loads(payload)))
if len(runs) != 9:
    raise SystemExit(f"Expected 3 probes in each of 3 runs, found {len(runs)}")
summary = {}
for name in sorted({r['probe'] for r in runs}):
    rows = [r for r in runs if r['probe'] == name]
    summary[name] = {key: statistics.median(r[key] for r in rows) for key in rows[0] if key not in ('run', 'probe')}
result = dict(medians=summary, runs=runs,
              macOS=subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
              xcode=subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
              note='Synthetic path measurements, not whole-app memory or input-to-display latency. Run comparison builds without other compilation.')
(folder/'results.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps(summary, indent=2))
PY
echo "Results and raw logs: $HERDWAY_UI_OUTPUT"
