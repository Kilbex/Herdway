#!/bin/bash
# Identical synthetic work against any source checkout, with each probe in a fresh Release test host.
# Usage: tools/performance_memory_probe.sh [source-checkout] [output-directory]
set -euo pipefail
HERDWAY_PERF_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_PERF_SOURCE="${1:-$HERDWAY_PERF_ROOT}"
HERDWAY_PERF_OUTPUT="${2:-$HERDWAY_PERF_ROOT/build/performance-memory-2026-11-16/probe}"
HERDWAY_PERF_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-performance-memory.XXXXXX")"
trap 'HERDWAY_PERF_STATUS=$?; if [[ "$HERDWAY_PERF_STATUS" == 0 ]]; then rm -rf "$HERDWAY_PERF_WORK"; else echo "Failed probe copy retained at $HERDWAY_PERF_WORK" >&2; fi' EXIT
mkdir -p "$HERDWAY_PERF_OUTPUT"
HERDWAY_PERF_OUTPUT="$(cd "$HERDWAY_PERF_OUTPUT" && pwd)"
for HERDWAY_PERF_DIRECTORY in Herdway HerdwayTests Config; do
  rsync -a --exclude=.agents "$HERDWAY_PERF_SOURCE/$HERDWAY_PERF_DIRECTORY/" "$HERDWAY_PERF_WORK/$HERDWAY_PERF_DIRECTORY/"
done
cp "$HERDWAY_PERF_SOURCE/project.yml" "$HERDWAY_PERF_WORK/project.yml"
mkdir -p "$HERDWAY_PERF_WORK/MemoPier" "$HERDWAY_PERF_WORK/MCPTare" "$HERDWAY_PERF_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_PERF_ROOT/../MemoPier/Sources" \
  "$HERDWAY_PERF_ROOT/../MemoPier/Tests" "$HERDWAY_PERF_ROOT/../MemoPier/tools" \
  "$HERDWAY_PERF_ROOT/../MemoPier/Package.swift" "$HERDWAY_PERF_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_PERF_ROOT/../MCPTare/Sources" \
  "$HERDWAY_PERF_ROOT/../MCPTare/Tests" "$HERDWAY_PERF_ROOT/../MCPTare/Package.swift" "$HERDWAY_PERF_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_PERF_ROOT/../QuotaPier/Sources" \
  "$HERDWAY_PERF_ROOT/../QuotaPier/Tests" "$HERDWAY_PERF_ROOT/../QuotaPier/Package.swift" "$HERDWAY_PERF_WORK/QuotaPier/"
cp "$HERDWAY_PERF_ROOT/HerdwayTests/PerformanceMemoryTests.swift" "$HERDWAY_PERF_WORK/HerdwayTests/"
python3 - "$HERDWAY_PERF_WORK/project.yml" "$HERDWAY_PERF_SOURCE" "$HERDWAY_PERF_OUTPUT" <<'PY'
from pathlib import Path
import hashlib, json, sys
path = Path(sys.argv[1])
source = path.read_text().replace('../MemoPier', 'MemoPier').replace('../MCPTare', 'MCPTare').replace('../QuotaPier', 'QuotaPier')
old = '      - path: HerdwayTests\n'
if source.count(old) != 1:
    raise SystemExit('Test source configuration changed; update this probe.')
source = source.replace(old, '      - path: HerdwayTests/TestSandbox.swift\n'
                            '      - path: HerdwayTests/TestDefaults.swift\n'
                            '      - path: HerdwayTests/PerformanceMemoryTests.swift\n')
path.write_text(source)
roots = [path.parent/'Herdway', path.parent/'MemoPier'/'Sources', path.parent/'MCPTare'/'Sources', path.parent/'QuotaPier'/'Sources']
files = {str(p.relative_to(path.parent)): hashlib.sha256(p.read_bytes()).hexdigest()
         for root in roots for p in sorted(root.rglob('*.swift'))}
receipt = dict(source=str(Path(sys.argv[2]).resolve()), files=files,
               fixtureSHA256=hashlib.sha256((path.parent/'HerdwayTests'/'PerformanceMemoryTests.swift').read_bytes()).hexdigest())
(Path(sys.argv[3])/'source-hashes.json').write_text(json.dumps(receipt, indent=2)+'\n')
PY
cd "$HERDWAY_PERF_WORK"
xcodegen generate > "$HERDWAY_PERF_OUTPUT/generate.log" 2>&1
HERDWAY_PERF_BUILD=(-project Herdway.xcodeproj -scheme Herdway -configuration Release
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_PERF_WORK/DerivedData"
  ONLY_ACTIVE_ARCH=YES ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO -parallel-testing-enabled NO)
xcodebuild "${HERDWAY_PERF_BUILD[@]}" build-for-testing > "$HERDWAY_PERF_OUTPUT/build.log" 2>&1
for HERDWAY_PERF_RUN in 1 2 3; do
  for HERDWAY_PERF_PROBE in tokenEstimation scanManyFiles scanSharedSkills; do
    TEST_RUNNER_HERDWAY_PERFORMANCE_MEMORY_PROBE=1 xcodebuild "${HERDWAY_PERF_BUILD[@]}" \
      "-only-testing:HerdwayTests/PerformanceMemoryResourceTests/$HERDWAY_PERF_PROBE()" test-without-building \
      > "$HERDWAY_PERF_OUTPUT/$HERDWAY_PERF_PROBE-$HERDWAY_PERF_RUN.log" 2>&1
  done
done
python3 - "$HERDWAY_PERF_OUTPUT" <<'PY'
from pathlib import Path
import json, re, statistics, subprocess, sys
folder = Path(sys.argv[1])
runs = []
for path in sorted(folder.glob('*-[123].log')):
    log = path.read_text()
    if not re.search(r'\*\* TEST (?:EXECUTE )?SUCCEEDED \*\*', log) or 'Restarting after unexpected exit' in log:
        raise SystemExit(f'Failed run: {path}')
    values = re.findall(r'PERFORMANCE_MEMORY (\{[^\n]+\})', log)
    if len(values) != 1:
        raise SystemExit(f'Expected one result in {path}, found {len(values)}')
    runs.append(dict(run=path.stem, **json.loads(values[0])))
if len(runs) != 9:
    raise SystemExit(f'Expected nine fresh test processes, found {len(runs)}')
medians = {}
for name in sorted({r['probe'] for r in runs}):
    rows = [r for r in runs if r['probe'] == name]
    medians[name] = {key: statistics.median(r[key] for r in rows)
                     for key in rows[0] if key not in ('run', 'probe')}
result = dict(medians=medians, runs=runs,
              macOS=subprocess.check_output(['sw_vers', '-productVersion'], text=True).strip(),
              xcode=subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
              note='Synthetic operation costs; physical footprint sampled every millisecond. Not whole-app idle memory or UI latency.')
(folder/'results.json').write_text(json.dumps(result, indent=2)+'\n')
print(json.dumps(medians, indent=2))
PY
