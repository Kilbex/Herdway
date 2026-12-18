#!/bin/bash
# Focused native layout regression. Reuses a build outside Desktop/Documents so repeat runs are quick.
# Usage: tools/projects_layout_test.sh
set -euo pipefail
HERDWAY_LAYOUT_STARTED=$SECONDS
HERDWAY_LAYOUT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$HERDWAY_LAYOUT_ROOT/tools/work_copy.sh"
HERDWAY_LAYOUT_WORK="$(herdway_work_copy "$HERDWAY_LAYOUT_ROOT")"
HERDWAY_LAYOUT_OUTPUT="$HERDWAY_LAYOUT_ROOT/build/projects-layout"
mkdir -p "$HERDWAY_LAYOUT_WORK" "$HERDWAY_LAYOUT_OUTPUT"
herdway_lock_work_copy "$HERDWAY_LAYOUT_WORK"

# Only source and build configuration; no real agent data or bundled development skills.
for directory in Herdway HerdwayTests Config tools; do
  mkdir -p "$HERDWAY_LAYOUT_WORK/$directory"
  rsync -a --delete --exclude=.agents "$HERDWAY_LAYOUT_ROOT/$directory/" "$HERDWAY_LAYOUT_WORK/$directory/"
done
cp "$HERDWAY_LAYOUT_ROOT/project.yml" "$HERDWAY_LAYOUT_WORK/project.yml"
# Keep local sibling package dependencies in this isolated source copy as well.
mkdir -p "$HERDWAY_LAYOUT_WORK/MemoPier" "$HERDWAY_LAYOUT_WORK/MCPTare" "$HERDWAY_LAYOUT_WORK/QuotaPier"
rsync -a --delete --exclude=.build --exclude=.git --exclude=.local --exclude=__pycache__ \
  "$HERDWAY_LAYOUT_ROOT/../MemoPier/Sources" "$HERDWAY_LAYOUT_ROOT/../MemoPier/Tests" "$HERDWAY_LAYOUT_ROOT/../MemoPier/tools" "$HERDWAY_LAYOUT_ROOT/../MemoPier/Package.swift" \
  "$HERDWAY_LAYOUT_WORK/MemoPier/"
rsync -a --delete --exclude=.build --exclude=.git --exclude=.local --exclude=__pycache__ \
  "$HERDWAY_LAYOUT_ROOT/../MCPTare/Sources" "$HERDWAY_LAYOUT_ROOT/../MCPTare/Tests" "$HERDWAY_LAYOUT_ROOT/../MCPTare/Package.swift" \
  "$HERDWAY_LAYOUT_WORK/MCPTare/"
rsync -a --delete --exclude=.build --exclude=.git --exclude=.local --exclude=__pycache__ \
  "$HERDWAY_LAYOUT_ROOT/../QuotaPier/Sources" "$HERDWAY_LAYOUT_ROOT/../QuotaPier/Tests" "$HERDWAY_LAYOUT_ROOT/../QuotaPier/Package.swift" \
  "$HERDWAY_LAYOUT_WORK/QuotaPier/"
# Build just this fixture and its sandbox support, not the thousands of unrelated tests. The
# normal Herdway scheme still includes this file in the complete suite; only this copy is narrowed.
python3 - "$HERDWAY_LAYOUT_WORK/project.yml" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
source = (
    path.read_text()
    .replace('../MemoPier', 'MemoPier')
    .replace('../MCPTare', 'MCPTare')
    .replace('../QuotaPier', 'QuotaPier')
)
old = "      - path: HerdwayTests\n"
if source.count(old) != 1:
    raise SystemExit("Test source configuration changed; update projects_layout_test.sh.")
path.write_text(source.replace(old, "      - path: HerdwayTests/ProjectsLayoutTests.swift\n"
                                    "      - path: HerdwayTests/TestSandbox.swift\n"
                                    "      - path: HerdwayTests/TestDefaults.swift\n"))
PY
printf '%s\n' "$HERDWAY_LAYOUT_WORK" > "$HERDWAY_LAYOUT_OUTPUT/source-copy.txt"
# The full fixture run replaces this project in place. Regenerate even when the focused spec is unchanged.
xcodegen generate --spec "$HERDWAY_LAYOUT_WORK/project.yml" > "$HERDWAY_LAYOUT_OUTPUT/generate.log" 2>&1

echo "Checking Projects row alignment at 1040 and 1360 points (first build takes longer)…"
if xcodebuild -project "$HERDWAY_LAYOUT_WORK/Herdway.xcodeproj" -scheme Herdway \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath "$HERDWAY_LAYOUT_WORK/DerivedData" -parallel-testing-enabled NO \
  -only-testing:HerdwayTests/ProjectsLayoutTests test > "$HERDWAY_LAYOUT_OUTPUT/test.log" 2>&1; then
  if ! grep -q 'Test run with 1 test in 1 suite passed' "$HERDWAY_LAYOUT_OUTPUT/test.log"; then
    echo "No passing Projects layout test was reported; inspect $HERDWAY_LAYOUT_OUTPUT/test.log" >&2
    exit 1
  fi
  grep -E 'PROJECTS_LAYOUT|Test run with' "$HERDWAY_LAYOUT_OUTPUT/test.log"
  echo "PASS — $((SECONDS - HERDWAY_LAYOUT_STARTED))s including incremental build and test-host startup."
else
  tail -60 "$HERDWAY_LAYOUT_OUTPUT/test.log" >&2
  echo "FAIL — full log: $HERDWAY_LAYOUT_OUTPUT/test.log" >&2
  exit 1
fi
