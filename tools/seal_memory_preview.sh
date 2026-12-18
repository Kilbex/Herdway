#!/bin/bash
# Seal an ad-hoc local qualification build. Distribution signing stays in make_dmg.sh.
set -euo pipefail
HERDWAY_PREVIEW_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERDWAY_PREVIEW_APP="${1:?Pass a disposable local Herdway.app build}"
HERDWAY_PREVIEW_INPUTS="${2:?Pass the source receipt captured before compilation}"
# `-dvv`: one `v` prints no Authority lines at all, so this guard never fired. Captured first, so a
# closed pipe cannot fail the check open.
HERDWAY_PREVIEW_SIGNATURE="$(codesign -dvv "$HERDWAY_PREVIEW_APP" 2>&1 || true)"
if grep -q '^Authority=' <<<"$HERDWAY_PREVIEW_SIGNATURE"; then
  echo 'Use make_dmg.sh to preserve Developer ID signing; this helper is only for ad-hoc previews.' >&2
  exit 1
fi
xcrun strip -S -x "$HERDWAY_PREVIEW_APP/Contents/MacOS/Herdway"
xcrun strip -S -x "$HERDWAY_PREVIEW_APP/Contents/MacOS/memopier"
python3 "$HERDWAY_PREVIEW_ROOT/tools/memory_release.py" seal --app "$HERDWAY_PREVIEW_APP" --inputs "$HERDWAY_PREVIEW_INPUTS"
HERDWAY_PREVIEW_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$HERDWAY_PREVIEW_APP/Contents/Info.plist")"
codesign --force --sign - --options runtime --identifier "$HERDWAY_PREVIEW_ID.memopier" "$HERDWAY_PREVIEW_APP/Contents/MacOS/memopier"
codesign --force --sign - "$HERDWAY_PREVIEW_APP/Contents/Resources/MemoPier_MemoPierKit.bundle"
codesign --force --sign - --options runtime --entitlements "$HERDWAY_PREVIEW_ROOT/Herdway/Herdway.entitlements" "$HERDWAY_PREVIEW_APP"
codesign --verify --deep --strict "$HERDWAY_PREVIEW_APP"
