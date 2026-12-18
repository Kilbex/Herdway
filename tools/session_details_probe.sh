#!/bin/bash
# Release measurements against isolated synthetic Codex stores. No user agent store is indexed.
# Usage: tools/session_details_probe.sh [/absolute/path/to/resource-results.json]
set -euo pipefail

HERDWAY_PROBE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_PROBE_OUTPUT="${1:-${TMPDIR:-/tmp}/herdway-session-details-resource.json}"
HERDWAY_PROBE_WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-detail-probe.XXXXXX")"
trap 'rm -rf "$HERDWAY_PROBE_WORK"' EXIT

for HERDWAY_PROBE_TOOL in xcodegen xcodebuild rsync python3; do
  command -v "$HERDWAY_PROBE_TOOL" >/dev/null || { echo "Missing required tool: $HERDWAY_PROBE_TOOL" >&2; exit 1; }
done

rsync -a --exclude=.git --exclude=.agents --exclude=.claude --exclude=.build --exclude=build \
  --exclude=DerivedData --exclude=dist --exclude=github --exclude=output \
  "$HERDWAY_PROBE_ROOT/" "$HERDWAY_PROBE_WORK/"
mkdir -p "$HERDWAY_PROBE_WORK/MemoPier" "$HERDWAY_PROBE_WORK/MCPTare" "$HERDWAY_PROBE_WORK/QuotaPier"
rsync -a --exclude=__pycache__ "$HERDWAY_PROBE_ROOT/../MemoPier/Sources" \
  "$HERDWAY_PROBE_ROOT/../MemoPier/Tests" "$HERDWAY_PROBE_ROOT/../MemoPier/tools" \
  "$HERDWAY_PROBE_ROOT/../MemoPier/Package.swift" "$HERDWAY_PROBE_WORK/MemoPier/"
rsync -a --exclude=__pycache__ "$HERDWAY_PROBE_ROOT/../MCPTare/Sources" \
  "$HERDWAY_PROBE_ROOT/../MCPTare/Tests" "$HERDWAY_PROBE_ROOT/../MCPTare/Package.swift" "$HERDWAY_PROBE_WORK/MCPTare/"
rsync -a --exclude=__pycache__ "$HERDWAY_PROBE_ROOT/../QuotaPier/Sources" \
  "$HERDWAY_PROBE_ROOT/../QuotaPier/Tests" "$HERDWAY_PROBE_ROOT/../QuotaPier/Package.swift" "$HERDWAY_PROBE_WORK/QuotaPier/"

# Release optimization changes some opaque SwiftUI types. Compile only the fixture and its sandbox;
# unrelated UI tests are covered by the normal Debug suite. The application remains the real Release app.
python3 - "$HERDWAY_PROBE_WORK/project.yml" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
source = (
    p.read_text()
    .replace('../MemoPier', 'MemoPier')
    .replace('../MCPTare', 'MCPTare')
    .replace('../QuotaPier', 'QuotaPier')
)
old = "      - path: HerdwayTests\n"
new = ("      - path: HerdwayTests/TestSandbox.swift\n"
       "      - path: HerdwayTests/TestDefaults.swift\n"
       "      - path: HerdwayTests/SessionDetailReadTests.swift\n")
if source.count(old) != 1:
    raise SystemExit("Test source configuration changed; update this probe before running it.")
p.write_text(source.replace(old, new))
PY

cd "$HERDWAY_PROBE_WORK"
xcodegen generate
TEST_RUNNER_HERDWAY_SESSION_DETAIL_PERF=1 \
TEST_RUNNER_HERDWAY_SESSION_DETAIL_PERF_OUTPUT="$HERDWAY_PROBE_OUTPUT" \
xcodebuild -project Herdway.xcodeproj -scheme Herdway -configuration Release \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$HERDWAY_PROBE_WORK/derived" \
  test ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES "ARCHS=$(uname -m)" \
  -only-testing:HerdwayTests/SessionDetailReadResourceTests -quiet
echo "Resource results: $HERDWAY_PROBE_OUTPUT"
