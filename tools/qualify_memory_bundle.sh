#!/bin/bash
# CI/local qualification for an already checked-out Herdway + sibling MemoPier pair.
# CI must check out the engine commit named in the candidate's source-selection.json (written by
# build/release-2.1.1/prepare-candidate.sh): Config/MemoPier.lock.json's commit, or a later clean commit
# holding the pinned sources and resources, which the release check accepts.
# HERDWAY_CI_RELEASE=1 additionally requires clean, committed paired inputs.
set -euo pipefail
HERDWAY_QUALIFY_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_QUALIFY_ENGINE="$HERDWAY_QUALIFY_ROOT/../MemoPier"
HERDWAY_QUALIFY_PYTHON="${HERDWAY_PYTHON:-python3}"
HERDWAY_QUALIFY_OUTPUT="$HERDWAY_QUALIFY_ROOT/build/release-hardening"
mkdir -p "$HERDWAY_QUALIFY_OUTPUT"
cd "$HERDWAY_QUALIFY_ROOT"
"$HERDWAY_QUALIFY_PYTHON" "$HERDWAY_QUALIFY_ENGINE/tools/prepare-build.py"
if [[ "${HERDWAY_CI_RELEASE:-0}" == 1 ]]; then
  "$HERDWAY_QUALIFY_PYTHON" tools/memory_release.py check --release
else
  "$HERDWAY_QUALIFY_PYTHON" tools/memory_release.py check
fi
(cd "$HERDWAY_QUALIFY_ENGINE" && swift test) > "$HERDWAY_QUALIFY_OUTPUT/memopier-swift-tests.log" 2>&1
(cd "$HERDWAY_QUALIFY_ENGINE" && sh tools/build.sh) > "$HERDWAY_QUALIFY_OUTPUT/memopier-release-build.log" 2>&1
(cd "$HERDWAY_QUALIFY_ENGINE" && "$HERDWAY_QUALIFY_PYTHON" -m unittest discover -s qualification) > "$HERDWAY_QUALIFY_OUTPUT/memopier-python-tests.log" 2>&1
"$HERDWAY_QUALIFY_PYTHON" tools/distribution_check.py > "$HERDWAY_QUALIFY_OUTPUT/distribution-tests.log" 2>&1
"$HERDWAY_QUALIFY_PYTHON" -m unittest discover -s tools -p 'test_*release.py' > "$HERDWAY_QUALIFY_OUTPUT/memory-release-tests.log" 2>&1
bash tools/fixture_tests.sh
xcodegen generate
HERDWAY_QUALIFY_BUILD="$(/bin/zsh -c 'source tools/revision.sh; herdway_build_number')"
HERDWAY_QUALIFY_REVISION="$(/bin/zsh -c 'source tools/revision.sh; herdway_source_revision')"
"$HERDWAY_QUALIFY_PYTHON" tools/memory_release.py snapshot --inputs "$HERDWAY_QUALIFY_OUTPUT/DerivedData/HerdwayBuildInputs.json"
HERDWAY_QUALIFY_WORKSPACE="$(dirname "$HERDWAY_QUALIFY_ROOT")"
xcodebuild -project Herdway.xcodeproj -scheme Herdway -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$HERDWAY_QUALIFY_OUTPUT/DerivedData" \
  build -quiet HERDWAY_CODE_SIGN_IDENTITY=- CURRENT_PROJECT_VERSION="$HERDWAY_QUALIFY_BUILD" \
  HERDWAY_SOURCE_REVISION="$HERDWAY_QUALIFY_REVISION" \
  "OTHER_SWIFT_FLAGS=\$(inherited) -file-prefix-map \"$HERDWAY_QUALIFY_WORKSPACE=/HerdwayRelease\" -debug-prefix-map \"$HERDWAY_QUALIFY_WORKSPACE=/HerdwayRelease\"" \
  > "$HERDWAY_QUALIFY_OUTPUT/release-build.log" 2>&1
HERDWAY_QUALIFY_APP="$HERDWAY_QUALIFY_OUTPUT/DerivedData/Build/Products/Release/Herdway.app"
bash tools/seal_memory_preview.sh "$HERDWAY_QUALIFY_APP" "$HERDWAY_QUALIFY_OUTPUT/DerivedData/HerdwayBuildInputs.json"
if [[ "${HERDWAY_CI_RELEASE:-0}" == 1 ]]; then
  "$HERDWAY_QUALIFY_PYTHON" tools/memory_release.py audit --app "$HERDWAY_QUALIFY_APP" --release
else
  "$HERDWAY_QUALIFY_PYTHON" tools/memory_release.py audit --app "$HERDWAY_QUALIFY_APP"
fi
tools/compatibility_check.sh "$HERDWAY_QUALIFY_APP"
codesign --verify --deep --strict "$HERDWAY_QUALIFY_APP"
"$HERDWAY_QUALIFY_PYTHON" "$HERDWAY_QUALIFY_ENGINE/qualification/project_memory_auto.py" \
  --binary "$HERDWAY_QUALIFY_APP/Contents/MacOS/memopier" --out "$HERDWAY_QUALIFY_OUTPUT/host-transport.json"
"$HERDWAY_QUALIFY_PYTHON" "$HERDWAY_QUALIFY_ENGINE/qualification/project_recovery.py" \
  --binary "$HERDWAY_QUALIFY_APP/Contents/MacOS/memopier" --out "$HERDWAY_QUALIFY_OUTPUT/recovery.json"
echo "Local engineering checks passed. Signing, Desktop, real-task benefit and independent acceptance are separate gates."
