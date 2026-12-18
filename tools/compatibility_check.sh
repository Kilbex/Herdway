#!/bin/zsh
# Check the actual universal app, including SKIP_BUILD inputs, before it is packaged.
# Usage: tools/compatibility_check.sh path/to/Herdway.app
set -e
set -u
set -o pipefail

APP="${1:?pass the path to Herdway.app}"
PLIST="$APP/Contents/Info.plist"
MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"
EXECUTABLE="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$PLIST")"
# The floor is project.yml's deployment target; a bundle that asks for more has dropped supported Macs.
EXPECTED_MINIMUM="14.5"
[[ "$MINIMUM" == "$EXPECTED_MINIMUM" ]] || { print -u2 "Herdway must support macOS $EXPECTED_MINIMUM; bundle requires $MINIMUM"; exit 1; }
for NAME in "$EXECUTABLE" memopier; do
  BINARY="$APP/Contents/MacOS/$NAME"
  [[ -f "$BINARY" ]] || { print -u2 "missing bundled executable: $NAME"; exit 1; }
  ARCHS="$(xcrun lipo -archs "$BINARY")"
  for ARCH in x86_64 arm64; do
  [[ " $ARCHS " == *" $ARCH "* ]] || { print -u2 "missing $ARCH architecture: $ARCHS"; exit 1; }
  LOADS="$(xcrun otool -arch "$ARCH" -l "$BINARY")"
  BINARY_MINIMUM="$(print -r -- "$LOADS" | awk '$1 == "minos" { print $2 } $1 == "cmd" && $2 == "LC_VERSION_MIN_MACOSX" { legacy = 1 } legacy && $1 == "version" { print $2; legacy = 0 }')"
  [[ "$BINARY_MINIMUM" == "$MINIMUM" ]] || { print -u2 "$ARCH executable requires $BINARY_MINIMUM, bundle says $MINIMUM"; exit 1; }
    print -- "$NAME $ARCH: macOS $BINARY_MINIMUM"
  done
done
print -- "Bundle and helper: macOS $MINIMUM; universal architectures verified"
