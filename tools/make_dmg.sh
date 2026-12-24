#!/bin/zsh
# Builds Herdway in Release and packages it as a drag-to-install DMG.
#
#   tools/make_dmg.sh                       # build, then package into dist/Herdway-<version>-build<n>.dmg
#   SKIP_BUILD=1 tools/make_dmg.sh          # package the app already in build/DerivedData-dist
#   HERDWAY_CODE_SIGN_IDENTITY="Developer ID Application: …" tools/make_dmg.sh
#   HERDWAY_UPDATE_FEED_URL=https://…/herdway-update.json \
#   HERDWAY_UPDATE_DMG_BASE_URL=https://…/herdway HERDWAY_UPDATE_NOTES="…" tools/make_dmg.sh
#   HERDWAY_RELEASE=1 HERDWAY_NOTARY_PROFILE=herdway-release \
#   HERDWAY_UPDATE_FEED_URL=https://…/herdway-update.json \
#   HERDWAY_UPDATE_DMG_BASE_URL=https://…/herdway tools/make_dmg.sh
#
# Default output is a local preview. HERDWAY_RELEASE=1 requires a clean revision, Developer ID, HTTPS
# destinations and an existing notarytool keychain profile; it notarizes and staples the app and final DMG.
# It prepares a candidate only. Publishing and clean-Mac installation qualification are separate steps.
#
# The build number is the commit count and the source revision the commit hash (tools/revision.sh), both
# written into the app's Info.plist, so About and a diagnostic report say which build a tester has. The matching
# dSYM is zipped beside the image, not into it: it is what turns a tester's crash report into function names.
#
# Preview and signed candidate feeds stay separate from dist/herdway-update.json. Only
# tools/promote_release.py creates a stable feed after acceptance of the final image. A copy
# built with HERDWAY_UPDATE_FEED_URL reads that address on a manual check or after explicit weekly opt-in;
# a copy built without it makes no request and says new builds come from whoever sent it. Publishing is two
# uploads, in this order: the image, to where the feed's "dmg" says (HERDWAY_UPDATE_DMG_BASE_URL/<image name>, or a
# placeholder to replace by hand), then the feed, to the address copies check — so no copy is told about an image
# that is not there yet.
#
# Only tools that ship with macOS and the Xcode command-line tools are used (`hdiutil`, `codesign`, `ditto`,
# `dwarfdump`, `spctl`, `PlistBuddy`), so the script works on a clean machine without Homebrew.
#
# A Developer ID Application certificate is picked up from the keychain automatically when there is one.
# Nothing else is: an Apple Development or Apple Distribution certificate is refused on a Mac that is not
# registered to the team, so signing a public download with one is worse than not signing it. Without a
# Developer ID the app is ad-hoc signed — it installs and runs, but Gatekeeper shows the unidentified-developer
# warning on first launch, and because an ad-hoc signature's designated requirement is the binary's own hash,
# macOS asks for Desktop, Documents and Downloads again after every new version. `tools/install.sh` is the way
# to get a copy on *this* Mac that only asks once.
#
# The build goes to its own DerivedData (build/DerivedData-dist), and its identity goes on the xcodebuild command
# line, which outranks the identity this Mac pins in Config/Signing.local.xcconfig. Both matter: a public image
# must not carry this Mac's development certificate, and a build signed some other way must not land where
# tools/install.sh and the check scripts pick up the locally signed one — launching it here would replace the
# folder answers every locally signed build shares, and the next of those to open would be asked again.
set -e
set -u
set -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORKSPACE_ROOT="${ROOT:h}"
cd "$ROOT"
source tools/signing.sh
source tools/revision.sh
source tools/update_feed.sh
source tools/release_support.sh

DERIVED="${HERDWAY_DERIVED_DATA:-$ROOT/build/DerivedData-dist}"
APP="$DERIVED/Build/Products/Release/Herdway.app"
DIST="${HERDWAY_DIST:-$ROOT/dist}"
RELEASE="${HERDWAY_RELEASE:-0}"
[[ "$RELEASE" == 0 || "$RELEASE" == 1 ]] || { print -u2 "HERDWAY_RELEASE must be 0 or 1"; exit 1; }
STRICT_SOURCE="${HERDWAY_STRICT_SOURCE:-0}"
[[ "$STRICT_SOURCE" == 0 || "$STRICT_SOURCE" == 1 ]] || { print -u2 "HERDWAY_STRICT_SOURCE must be 0 or 1"; exit 1; }
[[ "$RELEASE" != 1 ]] || STRICT_SOURCE=1
CHANNEL=preview
FEED_NAME=herdway-preview.json
ARTIFACT_SUFFIX=-preview
if [[ "$RELEASE" == 1 ]]; then
  CHANNEL=candidate
  FEED_NAME=herdway-candidate.json
  ARTIFACT_SUFFIX=""
fi
RELEASE_SOURCE_COMMIT=""
[[ "$STRICT_SOURCE" != 1 ]] || RELEASE_SOURCE_COMMIT="$(git -C "$ROOT" rev-parse HEAD)"

herdway_strict_source_preflight() {
  local changes current_commit
  changes="$(git -C "$ROOT" status --porcelain --untracked-files=all)" || {
    print -u2 "cannot establish release source status"; return 1
  }
  [[ -z "$changes" ]] || {
    print -u2 "strict source packaging requires a clean, committed working tree (including untracked files)"; return 1
  }
  python3 -B "$ROOT/tools/memory_release.py" check --release || return 1
  [[ "$(git -C "$ROOT" rev-parse --is-shallow-repository 2>/dev/null)" == false ]] || {
    print -u2 "strict source packaging requires a full clone: a shallow one's commit count is not the build number"; return 1
  }
  current_commit="$(git -C "$ROOT" rev-parse HEAD)" || return 1
  [[ -n "$current_commit" && "$current_commit" == "$RELEASE_SOURCE_COMMIT" ]] || {
    print -u2 "the source commit changed during packaging; rebuild before releasing"; return 1
  }
}

# Checked before anything is built: the app refuses an address that is not https before making any request, so a
# build carrying one would ship a check that can never run, and a feed's image link that is not https is dropped.
FEED_URL_IN="${HERDWAY_UPDATE_FEED_URL:-}"
DMG_BASE="${HERDWAY_UPDATE_DMG_BASE_URL:-}"
if [[ -n "$FEED_URL_IN" ]] && ! herdway_feed_url_ok "$FEED_URL_IN"; then
  echo "HERDWAY_UPDATE_FEED_URL must be usable HTTPS without credentials or a fragment" >&2
  exit 1
fi
if [[ -n "$DMG_BASE" ]] && ! herdway_feed_url_ok "$DMG_BASE"; then
  echo "HERDWAY_UPDATE_DMG_BASE_URL must be usable HTTPS without credentials or a fragment" >&2
  exit 1
fi
[[ "$DMG_BASE" != *\?* ]] || { print -u2 "HERDWAY_UPDATE_DMG_BASE_URL must be a folder address without a query"; exit 1; }

IDENTITY_IN="${HERDWAY_CODE_SIGN_IDENTITY:-$(herdway_signing_identity distribution)}"
[[ "$IDENTITY_IN" != - ]] || IDENTITY_IN=""
if [[ -n "$IDENTITY_IN" ]]; then
  [[ "$IDENTITY_IN" == 'Developer ID Application: '* ]] || { print -u2 "distribution packaging only accepts Developer ID Application identities"; exit 1; }
  export HERDWAY_CODE_SIGN_IDENTITY="$IDENTITY_IN"
  echo "==> Signing with Developer ID Application"
elif [[ "${HERDWAY_CODE_SIGN_IDENTITY:-}" == - ]]; then
  echo "==> Ad-hoc signing requested; the app in this image will be ad-hoc signed."
else
  echo "==> No Developer ID in the keychain; the app in this image will be ad-hoc signed."
fi
if [[ "$RELEASE" == 1 ]]; then
  herdway_release_preflight || exit $?
elif [[ "$STRICT_SOURCE" == 1 ]]; then
  herdway_strict_source_preflight || exit $?
fi

# All work stays private until the app, image and symbols have passed. A failed run preserves the previous
# candidate and feed. The lock prevents two packagers from racing on one output folder.
mkdir -p "$DIST"
LOCK="$DIST/.herdway-packaging.lock"
mkdir "$LOCK" 2>/dev/null || { print -u2 "another packaging run owns $LOCK; if it stopped, remove that empty lock directory"; exit 1; }
STAGE=""
MOUNT=""
MOUNTED=0
PUBLISHING=0
COMMITTED=0
typeset -a PUBLISH_NAMES=()
cleanup() {
  local result=$? name rollback_failed=0
  # Nothing interrupts the clean-up: a second ^C reached its `rm` mid-delete, errexit ended it there, and a
  # half-deleted copy was left in place of the one it was restoring. Ignored here, the signals are ignored by
  # the commands below as well, and each step's failure is checked where it matters rather than by errexit.
  trap '' INT TERM HUP
  setopt localoptions noerrexit
  # A busy image is detached by force, and one that still will not go is named: attached with -nobrowse, it is a
  # mount Finder never shows.
  if [[ "$MOUNTED" == 1 ]]; then
    hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 \
      || print -u2 "the verification image is still attached at $MOUNT; detach it with: hdiutil detach -force \"$MOUNT\""
  fi
  [[ -z "$MOUNT" ]] || rmdir "$MOUNT" 2>/dev/null || true
  # Roll back ordinary move failures and handled interruptions across the output set. Intent is recorded
  # before each rename, so a signal between a move and the next shell statement is recoverable too.
  if [[ "$PUBLISHING" == 1 && "$COMMITTED" != 1 ]]; then
    for name in "${PUBLISH_NAMES[@]}"; do
      if [[ -e "$STAGE/previous/$name" ]]; then
        mv -f "$STAGE/previous/$name" "$DIST/$name" || rollback_failed=1
      elif [[ ! -e "$STAGE/$name" ]]; then
        rm -f "$DIST/$name" || rollback_failed=1
      fi
    done
  fi
  if [[ "$rollback_failed" == 1 ]]; then
    print -u2 "could not restore all previous outputs; retained backups and packaging lock at $STAGE"
    return 1
  fi
  [[ -z "$STAGE" ]] || rm -rf "$STAGE"
  rmdir "$LOCK" 2>/dev/null || true
  return "$result"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# Handle helper failures at the call site: zsh's errexit inside a function can bypass this script's
# EXIT trap, leaving the mount, staging folder and packaging lock behind.
STAGE="$(mktemp -d "$DIST/.herdway-package-XXXXXX")"
BUILD_NUMBER="$(herdway_build_number)"
REVISION="$(herdway_source_revision)"

if [[ "${SKIP_BUILD:-0}" != "1" ]]; then
  [[ -f "$ROOT/../MemoPier/Package.swift" ]] || {
    print -u2 "Herdway builds with the MemoPier package checked out beside it: expected $ROOT:h/MemoPier"; exit 1
  }
  [[ -f "$ROOT/../MCPTare/Package.swift" ]] || {
    print -u2 "Herdway builds with the MCPTare package checked out beside it: expected $ROOT:h/MCPTare"; exit 1
  }
  [[ -f "$ROOT/../QuotaPier/Package.swift" ]] || {
    print -u2 "Herdway builds with the QuotaPier package checked out beside it: expected $ROOT:h/QuotaPier"; exit 1
  }
  python3 -B "$ROOT/../MemoPier/tools/prepare-build.py"
  MEMORY_CHECK_FLAGS=()
  [[ "$STRICT_SOURCE" != 1 ]] || MEMORY_CHECK_FLAGS=(--release)
  python3 -B "$ROOT/tools/memory_release.py" check "${MEMORY_CHECK_FLAGS[@]}"
  python3 -B "$ROOT/tools/memory_release.py" snapshot --inputs "$DERIVED/HerdwayBuildInputs.json"
  echo "==> Building Release (build $BUILD_NUMBER, source $REVISION)"
  # A tester's report names this revision; one that ends in -dirty came from a tree nobody can check out again.
  [[ "$REVISION" == *-dirty ]] && echo "    the working tree has uncommitted changes; commit first for a build that can be traced"
  # 'generic/platform=macOS' is the universal (x86_64 + arm64) destination. Without it xcodebuild sees
  # three matching destinations, prints a warning, and silently picks the first — this machine's arm64.
  # "-" is ad-hoc, spelled out so that a pinned development certificate cannot fill the gap. The update address is
  # spelled out for the same reason, empty included: the image carries the one this command was given, never one
  # a local .xcconfig happens to set.
  xcodebuild -project Herdway.xcodeproj -scheme Herdway -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$DERIVED" build -quiet \
    HERDWAY_CODE_SIGN_IDENTITY="${IDENTITY_IN:--}" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" HERDWAY_SOURCE_REVISION="$REVISION" \
    HERDWAY_UPDATE_FEED_URL="$FEED_URL_IN" \
    "OTHER_SWIFT_FLAGS=\$(inherited) -file-prefix-map \"$WORKSPACE_ROOT=/HerdwayRelease\" -debug-prefix-map \"$WORKSPACE_ROOT=/HerdwayRelease\""
fi

[[ -d "$APP" ]] || { echo "no app at $APP" >&2; exit 1; }

echo "==> Checking the macOS floor and architectures"
tools/compatibility_check.sh "$APP"

# Version and build number come from the app that was actually built, never from a second copy of the
# number in this script: a DMG named after a version the bundle does not carry is worse than an unnamed one.
PLIST="$APP/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
MINIMUM="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"
# So is the bundle identifier, which names the settings file the READ ME points to.
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
REVISION_IN_APP="$(/usr/libexec/PlistBuddy -c 'Print :HerdwaySourceRevision' "$PLIST" 2>/dev/null || true)"
[[ "$VERSION" =~ '^[0-9]+(\.[0-9]+){0,2}$' && "$BUILD" == <1-> ]] || { print -u2 "invalid bundle version/build for packaging"; exit 1; }
# The address the app inside actually carries. With SKIP_BUILD the environment cannot change it — editing the
# Info.plist of a signed app breaks its signature — so a different one asked for is an error, not a silent no-op.
FEED_URL_IN_APP="$(/usr/libexec/PlistBuddy -c 'Print :HerdwayUpdateFeedURL' "$PLIST" 2>/dev/null || true)"
if [[ -n "$FEED_URL_IN_APP" ]] && ! herdway_feed_url_ok "$FEED_URL_IN_APP"; then
  print -u2 "the built app contains an unusable update address; rebuild before packaging"; exit 1
fi
if [[ -n "$FEED_URL_IN" && "$FEED_URL_IN" != "$FEED_URL_IN_APP" ]]; then
  echo "the built app carries a different update address; run again without SKIP_BUILD" >&2
  exit 1
fi
if [[ "$STRICT_SOURCE" == 1 ]]; then
  [[ "$BUILD" == "$BUILD_NUMBER" && "$REVISION_IN_APP" == "$REVISION" ]] || { print -u2 "the app does not identify the current clean revision/build; rebuild before releasing"; exit 1; }
  if [[ "$RELEASE" == 1 ]]; then
    herdway_release_preflight || exit $?
  else
    herdway_strict_source_preflight || exit $?
  fi
fi
# The server's name alone, for the image's README: scheme, path, query and port taken off. A bracketed IPv6 address
# is kept whole: cut at its first colon, `https://[2001:db8::1]/…` named the server "[2001".
FEED_AUTHORITY="${${FEED_URL_IN_APP#*://}%%[/?#]*}"
if [[ "$FEED_AUTHORITY" == \[* ]]; then FEED_HOST="${FEED_AUTHORITY%%\]*}]"; else FEED_HOST="${FEED_AUTHORITY%%:*}"; fi
NAME="Herdway"
VOLNAME="$NAME $VERSION"
# The build number is in the file name because a tester keeps downloads side by side, and two files both called
# Herdway-1.0.0.dmg do not say which is newer.
DMG="$DIST/$NAME-$VERSION-build$BUILD$ARTIFACT_SUFFIX.dmg"
WORK_DMG="$STAGE/${DMG:t}"
DSYM="$DERIVED/Build/Products/Release/$NAME.app.dSYM"
DSYM_ZIP="$DIST/$NAME-$VERSION-build$BUILD$ARTIFACT_SUFFIX.dSYM.zip"

echo "==> Packaging $NAME $VERSION (build $BUILD)"

# The signature has to be valid before it is sealed into a read-only image; a broken one is unfixable
# afterwards without rebuilding the DMG.
echo "==> Verifying the app signature"
codesign --verify --deep --strict --verbose=1 "$APP" 2>&1 | sed 's/^/    /'
# `set -e` judges a pipeline by its last command, which here is `sed`: a signature that did not verify used to
# be indented, printed, and packaged anyway, and was only caught after the image had been built and signed.
IDENTITY="$(herdway_signing_authority "$APP")"
if [[ "$IDENTITY" != "$IDENTITY_IN" ]]; then
  if [[ "$RELEASE" == 1 ]]; then
    print -u2 "the built app is not signed with the requested Developer ID; rebuild before releasing"
  elif [[ "${SKIP_BUILD:-0}" == "1" ]]; then
    print -u2 "$APP is signed by '${IDENTITY:-nothing (ad-hoc)}', not '${IDENTITY_IN:-nothing (ad-hoc)}'; run again without SKIP_BUILD"
  else
    print -u2 "$APP is signed by '${IDENTITY:-nothing (ad-hoc)}', not '${IDENTITY_IN:-nothing (ad-hoc)}'; rebuild before packaging"
  fi
  exit 1
fi
mkdir -p "$STAGE/$VOLNAME"

echo "==> Staging"
# Keep the build and its matching dSYM private and untouched. Distribution gets a
# separate copy without Finder metadata, debug symbols or absolute build paths.
STAGED_APP="$STAGE/$VOLNAME/$NAME.app"
ditto --noextattr --norsrc "$APP" "$STAGED_APP"
xcrun strip -S -x "$STAGED_APP/Contents/MacOS/$NAME"
xcrun strip -S -x "$STAGED_APP/Contents/MacOS/memopier"
# Stripping invalidates the Mach-O signature; Apple Silicon kills an arm64 binary with an invalidated
# signature (SIGKILL) when memory_release.py audit runs `memopier --version`. Re-sign memopier before
# auditing; final distribution signing runs after metadata scrubbing below.
codesign --force --sign - --options runtime \
  --identifier "$BUNDLE_ID.memopier" "$STAGED_APP/Contents/MacOS/memopier"
# Seal the private staging copy, before signing. The Xcode product and dSYM stay
# untouched; Xcode's user-script sandbox remains enabled.
python3 -B "$ROOT/tools/memory_release.py" seal --app "$STAGED_APP" --inputs "$DERIVED/HerdwayBuildInputs.json"
MEMORY_AUDIT_FLAGS=()
[[ "$STRICT_SOURCE" != 1 ]] || MEMORY_AUDIT_FLAGS=(--release)
python3 -B "$ROOT/tools/memory_release.py" audit --app "$STAGED_APP" "${MEMORY_AUDIT_FLAGS[@]}"
# Keep the build receipt out of the public image, drop private commit/builder metadata,
# and clear extended attributes before the final distribution signature.
if [[ -f "$STAGED_APP/Contents/Resources/HerdwayBuild.json" ]]; then
  mv "$STAGED_APP/Contents/Resources/HerdwayBuild.json" "$STAGE/HerdwayBuild.sealed.json"
fi
python3 -B - "$STAGED_APP" <<'PY'
import json
import plistlib
import sys
from pathlib import Path

contents = Path(sys.argv[1]) / "Contents"
engine = contents / "Resources/MemoPier_MemoPierKit.bundle/Contents/Resources/build-info.json"
if engine.is_file():
    identity = json.loads(engine.read_text())
    identity.pop("commit", None)
    engine.write_text(json.dumps(identity, sort_keys=True) + "\n")

for plist in (contents / "Info.plist", engine.parents[1] / "Info.plist"):
    if plist.is_file():
        info = plistlib.loads(plist.read_bytes())
        if "BuildMachineOSBuild" in info:
            info.pop("BuildMachineOSBuild", None)
            plist.write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
PY
/usr/bin/xattr -cr "$STAGED_APP"
# The strings go to a file before they are searched. Piped, a grep that stops at its first match — GNU grep does,
# writing to /dev/null — ends `strings` with SIGPIPE, pipefail makes the condition false, and the refusal this check
# exists for could never trigger.
LC_ALL=C strings -a "$STAGED_APP/Contents/MacOS/$NAME" >"$STAGE/executable-strings.txt"
LOCAL_PATH_MARKERS=("$ROOT")
if [[ "$WORKSPACE_ROOT" != "/" && "$WORKSPACE_ROOT" != "/tmp" && "$WORKSPACE_ROOT" != "/private/tmp" && "$WORKSPACE_ROOT" != "/var" && "$WORKSPACE_ROOT" != "/private/var" && "$WORKSPACE_ROOT" != "/Volumes" && "$WORKSPACE_ROOT" != "/Users" ]]; then
  LOCAL_PATH_MARKERS+=("$WORKSPACE_ROOT")
fi
if [[ "$ROOT" == /Volumes/*/* ]]; then
  LOCAL_PATH_MARKERS+=("/Volumes/${${ROOT#/Volumes/}%%/*}/")
fi
if LC_ALL=C grep -qE '/(Users|home)/' "$STAGE/executable-strings.txt"; then
  echo "absolute home-directory paths remain in the distribution executable; not packaging it" >&2
  exit 1
fi
if LC_ALL=C grep -qF -f <(printf '%s\n' "${LOCAL_PATH_MARKERS[@]}") "$STAGE/executable-strings.txt"; then
  echo "absolute local checkout paths remain in the distribution executable; not packaging it" >&2
  exit 1
fi
# Stripping invalidates the old signature. Re-sign with distribution entitlements;
# Xcode's local get-task-allow setting must never reach a public download.
if [[ -n "$IDENTITY" && "$IDENTITY" != 'Developer ID Application: '* ]]; then
  echo "the app is not signed with a Developer ID; not packaging it" >&2
  exit 1
fi
# A secure timestamp with a real identity: notarization refuses a Developer ID signature without one ("The
# signature does not include a secure timestamp"). An ad-hoc signature cannot carry one, so it gets none.
TIMESTAMP=()
[[ -n "${IDENTITY:-}" ]] && TIMESTAMP=(--timestamp)
codesign --force --sign "${IDENTITY:--}" --options runtime "${TIMESTAMP[@]}" \
  --identifier "$BUNDLE_ID.memopier" "$STAGED_APP/Contents/MacOS/memopier"
codesign --force --sign "${IDENTITY:--}" "${TIMESTAMP[@]}" \
  "$STAGED_APP/Contents/Resources/MemoPier_MemoPierKit.bundle"
codesign --force --sign "${IDENTITY:--}" --options runtime "${TIMESTAMP[@]}" \
  --entitlements "$ROOT/Herdway/Herdway.entitlements" "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP"
if [[ "$RELEASE" == 1 ]]; then
  echo "==> Notarizing and stapling the app"
  ditto -c -k --keepParent "$STAGED_APP" "$STAGE/notary-app.zip"
  # Notary receipts survive failed submissions, outside the disposable staging folder.
  herdway_notarize "$STAGE/notary-app.zip" "$DIST/${DMG:t:r}.app-notary.json" || exit $?
  xcrun stapler staple "$STAGED_APP"
  xcrun stapler validate "$STAGED_APP"
  herdway_notarized_assessment "$STAGED_APP" || exit $?
fi
ln -s /Applications "$STAGE/$VOLNAME/Applications"
[[ ! -f "$ROOT/LICENSE" ]] || cp "$ROOT/LICENSE" "$STAGE/$VOLNAME/LICENSE"
[[ ! -f "$ROOT/NOTICE" ]] || cp "$ROOT/NOTICE" "$STAGE/$VOLNAME/NOTICE"

# The README beside the app. Every image gets one, because what Herdway reads and how to remove it are true of
# every build; the Gatekeeper steps are there unless macOS would open the app without asking.
#
# Those steps used to say "Control-click ▸ Open". Apple removed that override in macOS 15 ("In macOS Sequoia,
# users will no longer be able to Control-click to override Gatekeeper", developer news, 2024-08-06).
# Open Anyway in System Settings ▸ Privacy & Security works across supported releases (Apple support 102445).
# The steps are dropped only for an app Gatekeeper accepts as notarized. `spctl`'s exit status is not that test: on a
# Mac with Gatekeeper switched off it accepts everything ("override=security disabled"), and an image built there
# would have reached every tester with no way past the block in it.
ASSESSMENT="$(spctl --assess --type execute -vv "$STAGED_APP" 2>&1 || true)"
if [[ "$ASSESSMENT" == *"source=Notarized Developer ID"* && "$ASSESSMENT" != *"override="* ]]; then
  GATEKEEPER=""
else
  GATEKEEPER="
THE FIRST TIME YOU OPEN IT

This copy is not notarized by Apple, so macOS stops it the first time and
says it could not verify the app. Click Done, then:

  1. Open System Settings ▸ Privacy & Security.
  2. Scroll down to Security, where macOS names $NAME, and click Open Anyway.
  3. Confirm with your password or Touch ID, and click Open Anyway (or Open)
     when the warning appears once more.

macOS remembers the answer for this copy. Control-click ▸ Open no longer
does this on macOS 15 and later; the button in Privacy & Security does.

If you would rather use Terminal, this clears the download flag on the
installed copy, which has the same effect:

  xattr -dr com.apple.quarantine /Applications/$NAME.app
"
fi
# Wrapped by hand at the README's 76 columns: TextEdit shows a .txt as it is.
if [[ -z "${IDENTITY:-}" ]]; then
  CONSENT="- This build is not signed with a certificate, so to macOS each new
  version is a new app, and it asks about those folders once more."
else
  CONSENT="- macOS keeps those answers for later versions signed the same way."
fi
# How this tester hears of the next build, said in the first thing they read. The server on a line of its own,
# because its length is not known here and the rest is wrapped by hand.
if [[ -n "$FEED_URL_IN_APP" ]]; then
  UPDATES="Help ▸ Check for Updates… asks this server whether a newer build is out:

  $FEED_HOST

It asks when you choose it, or weekly after you opt in, with one request that carries no version,
identifier or cookie, and it installs nothing: a newer image opens in your
browser, and you replace the app the way you installed this one."
else
  UPDATES="This copy never checks for newer builds. Look for new releases at:

  https://github.com/Kilbex/Herdway/releases

or from whoever sent you this image. Help ▸ Check for Updates… shows which
build you have."
fi
cat > "$STAGE/$VOLNAME/READ ME FIRST.txt" <<EOF
$NAME $VERSION (build $BUILD)

See what your coding agents load, spend and run, and change it with edits
you can undo: Claude Code, Codex, Cursor, Antigravity, OpenCode and Copilot
CLI. Requires macOS $MINIMUM or later, on Apple silicon or Intel.

INSTALL

Drag $NAME onto the Applications folder in this window, then open it from
Applications.
$GATEKEEPER
WHAT HERDWAY DOES ON YOUR MAC

- Reads the folders your agents keep (~/.claude, ~/.codex, ~/.cursor,
  Cursor's ~/Library/Application Support/Cursor/User,
  Antigravity's ~/.gemini/config and ~/.gemini/antigravity*,
  ~/.config/opencode, ~/.copilot, ~/.agents) and the projects those agents
  have opened.
- macOS guards Desktop, Documents and Downloads. $NAME asks only for the
  ones your agents' projects are in, so you may see up to three questions
  the first time.
$CONSENT
- Changes nothing until you press a button, and every button that changes a
  file shows you the exact lines first. Each edit is backed up and can be
  undone from the app.
- Can time your MCP servers by starting each one briefly, the way your agent
  does when a session starts. The welcome screen asks whether it may do that
  on its own; Settings ▸ MCPTare changes the answer.
- Keeps session data on this Mac. There is no Herdway account or telemetry.
  MCP servers you choose to benchmark may make their own network requests.

NEWER BUILDS

$UPDATES

REPORTING A PROBLEM

Help ▸ Diagnostic Report shows the versions, timings and errors a report
needs, as plain text you can read before you copy it.

UNINSTALL

Quit $NAME and move it to the Trash. Its own data is in
~/Library/Application Support/Herdway: the session index, and backups of any
file $NAME changed (keep those if you may want to undo a change by hand).
Its settings are in ~/Library/Preferences/$BUNDLE_ID.plist.
Your agents' own files are left as they are.
EOF

echo "==> Building the disk image"
# UDZO with maximum zlib: the app is mostly a single large binary and compresses well.
# macOS runners can briefly report "Resource busy" while indexing or flushing the staging tree;
# retry that transient error with a bounded delay while preserving stderr on final failure.
HDIUTIL_ATTEMPTS=3
HDIUTIL_DELAY="${HERDWAY_HDIUTIL_RETRY_DELAY:-2}"
HDIUTIL_STDERR="$STAGE/hdiutil-create.stderr"
for ((attempt=1; attempt<=HDIUTIL_ATTEMPTS; attempt++)); do
  rm -f "$WORK_DMG" "$HDIUTIL_STDERR"
  if hdiutil create \
    -volname "$VOLNAME" \
    -srcfolder "$STAGE/$VOLNAME" \
    -fs HFS+ \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    "$WORK_DMG" >/dev/null 2>"$HDIUTIL_STDERR"; then
    break
  else
    HDIUTIL_RC=$?
    if (( attempt < HDIUTIL_ATTEMPTS )) && grep -qi 'Resource busy' "$HDIUTIL_STDERR" 2>/dev/null; then
      print -u2 "    hdiutil create reported Resource busy (attempt $attempt/$HDIUTIL_ATTEMPTS); retrying..."
      sleep "$HDIUTIL_DELAY"
      continue
    fi
    cat "$HDIUTIL_STDERR" >&2
    exit "$HDIUTIL_RC"
  fi
done

# Sign the image itself where there is an identity to sign it with, so the download carries one signature
# rather than only the app inside it.
if [[ -n "$IDENTITY" ]]; then
  echo "==> Signing the disk image"
  codesign --force --sign "$IDENTITY" --timestamp "$WORK_DMG"
  codesign --verify --strict "$WORK_DMG"
fi
if [[ "$RELEASE" == 1 ]]; then
  echo "==> Notarizing and stapling the disk image"
  herdway_notarize "$WORK_DMG" "$DIST/${DMG:t:r}.dmg-notary.json" || exit $?
  xcrun stapler staple "$WORK_DMG"
  xcrun stapler validate "$WORK_DMG"
  codesign --verify --strict "$WORK_DMG"
  herdway_notarized_assessment "$WORK_DMG" open || exit $?
fi

echo "==> Verifying the disk image"
# Not `-quiet`, which closes hdiutil's stderr as well as its stdout: a create, verify, attach or detach that failed
# stopped packaging with an exit status and no reason.
hdiutil verify "$WORK_DMG" >/dev/null
MOUNT="$(mktemp -d "${TMPDIR:-/tmp}/herdway-verify-XXXXXX")"
hdiutil attach "$WORK_DMG" -mountpoint "$MOUNT" -nobrowse -readonly >/dev/null
MOUNTED=1
# Prove the app inside the image is the one that was built and that its signature survived the round trip;
# a DMG that mounts but holds a broken bundle is exactly the failure this check exists for.
codesign --verify --deep --strict "$MOUNT/$NAME.app"
MOUNTED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNT/$NAME.app/Contents/Info.plist")"
MOUNTED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$MOUNT/$NAME.app/Contents/Info.plist")"
MOUNTED_REVISION="$(/usr/libexec/PlistBuddy -c 'Print :HerdwaySourceRevision' "$MOUNT/$NAME.app/Contents/Info.plist" 2>/dev/null || true)"
MOUNTED_FEED="$(/usr/libexec/PlistBuddy -c 'Print :HerdwayUpdateFeedURL' "$MOUNT/$NAME.app/Contents/Info.plist" 2>/dev/null || true)"
cmp "$STAGED_APP/Contents/MacOS/$NAME" "$MOUNT/$NAME.app/Contents/MacOS/$NAME"
[[ -L "$MOUNT/Applications" && "$(readlink "$MOUNT/Applications")" == /Applications && -s "$MOUNT/READ ME FIRST.txt" ]] || { print -u2 "the image is missing its installation instructions or Applications link"; exit 1; }
[[ ! -f "$ROOT/LICENSE" || -s "$MOUNT/LICENSE" ]] || { print -u2 "the image is missing LICENSE"; exit 1; }
[[ ! -f "$ROOT/NOTICE" || -s "$MOUNT/NOTICE" ]] || { print -u2 "the image is missing NOTICE"; exit 1; }
if [[ "$RELEASE" == 1 ]]; then
  xcrun stapler validate "$MOUNT/$NAME.app"
  herdway_notarized_assessment "$MOUNT/$NAME.app" || exit $?
fi
hdiutil detach "$MOUNT" >/dev/null || hdiutil detach "$MOUNT" -force >/dev/null
MOUNTED=0
rmdir "$MOUNT" 2>/dev/null || true
MOUNT=""
[[ "$MOUNTED_VERSION" == "$VERSION" && "$MOUNTED_BUILD" == "$BUILD" && "$MOUNTED_REVISION" == "$REVISION_IN_APP" && "$MOUNTED_FEED" == "$FEED_URL_IN_APP" ]] || { echo "source/build/update identity mismatch inside the image" >&2; exit 1; }

# The symbols for this exact binary, beside the image rather than in it. A crash report a tester sends names
# addresses in this build's UUIDs, and without the matching dSYM they cannot be turned into function names. The
# UUIDs are compared first: with SKIP_BUILD the dSYM on disk can belong to an earlier build than the app.
ARCHIVED_SYMBOLS=""
if [[ -d "$DSYM" ]]; then
  APP_UUIDS="$(dwarfdump --uuid "$APP/Contents/MacOS/$NAME" | awk '{print $2}' | sort | tr '\n' ' ')"
  DSYM_UUIDS="$(dwarfdump --uuid "$DSYM" | awk '{print $2}' | sort | tr '\n' ' ')"
  if [[ -n "$APP_UUIDS" && "$APP_UUIDS" == "$DSYM_UUIDS" ]]; then
    ditto -c -k --keepParent "$DSYM" "$STAGE/${DSYM_ZIP:t}"
    ARCHIVED_SYMBOLS="$DSYM_ZIP"
  else
    echo "    the dSYM beside the app belongs to another build; not archiving it" >&2
  fi
fi
if [[ "$RELEASE" == 1 && -z "$ARCHIVED_SYMBOLS" ]]; then
  print -u2 "a release candidate requires the matching dSYM for every architecture"; exit 1
fi

# The feed that tells copies already out about this image. Written last, from the image as sealed and signed, so its
# sha256 is the file that gets uploaded; one file per dist folder, since it only ever describes the newest image.
FEED_FILE="$DIST/$FEED_NAME"
DMG_URL=""
[[ -n "$DMG_BASE" ]] && DMG_URL="${DMG_BASE%/}/${DMG:t}"
herdway_write_update_feed "$STAGED_APP" "$WORK_DMG" "$STAGE/$FEED_NAME" "$DMG_URL" "${HERDWAY_UPDATE_NOTES:-}" "$CHANNEL" \
  || { echo "could not write $FEED_FILE" >&2; exit 1; }
# A final clean-source check catches edits made while xcodebuild/notarytool were working. The checksum and
# feed describe the stapled bytes, never the earlier notarization upload. Nothing is uploaded by this script.
if [[ "$RELEASE" == 1 ]]; then
  herdway_release_preflight || exit $?
elif [[ "$STRICT_SOURCE" == 1 ]]; then
  herdway_strict_source_preflight || exit $?
fi
SHA="$(shasum -a 256 "$WORK_DMG" | cut -d' ' -f1)"
print -r -- "$SHA  ${DMG:t}" > "$STAGE/${DMG:t}.sha256"
PUBLISH_NAMES=("${DMG:t}" "${DMG:t}.sha256" "$FEED_NAME")
[[ -z "$ARCHIVED_SYMBOLS" ]] || PUBLISH_NAMES+=("${DSYM_ZIP:t}")
# Refuse directories and links before replacing any output. Keep every prior file until the entire set is
# installed. This is handled-error recovery, not a power-loss-atomic multi-file filesystem transaction.
for name in "${PUBLISH_NAMES[@]}"; do
  [[ ! -L "$DIST/$name" && ( ! -e "$DIST/$name" || -f "$DIST/$name" ) ]] || {
    print -u2 "refusing to replace a non-file packaging output: $DIST/$name"; exit 1
  }
done
mkdir "$STAGE/previous"
PUBLISHING=1
for name in "${PUBLISH_NAMES[@]}"; do
  [[ ! -e "$DIST/$name" ]] || mv "$DIST/$name" "$STAGE/previous/$name"
  mv "$STAGE/$name" "$DIST/$name"
done
COMMITTED=1

SIZE="$(du -h "$DMG" | cut -f1 | tr -d ' ')"
echo
echo "$DMG"
echo "    volume   $VOLNAME"
echo "    version  $VERSION (build $BUILD)"
echo "    source   ${REVISION_IN_APP:-not recorded}"
echo "    size     $SIZE"
echo "    sha256   $SHA"
if [[ "$RELEASE" == 1 ]]; then
  echo "    status   signed, notarized and stapled candidate; clean-Mac installation and hosted-feed checks still required"
else
  echo "    status   local preview; public-release qualification was not run"
fi
if [[ -n "$ARCHIVED_SYMBOLS" ]]; then
  echo "    symbols  $ARCHIVED_SYMBOLS  (keep it: it reads this build's crash reports; do not send it out)"
fi
if [[ -n "$FEED_URL_IN_APP" ]]; then
  echo "    updates  configured HTTPS address; manual checks or explicit weekly opt-in"
else
  echo "    updates  none built in: Check for Updates makes no request and says who sends new builds"
fi
echo
echo "$FEED_FILE"
echo "    $CHANNEL feed for build $BUILD; do not upload it to the stable update address"
echo "    stable promotion requires tools/promote_release.py and completed acceptance evidence"
if [[ -z "$DMG_URL" ]]; then
  echo "    its \"dmg\" is a placeholder: replace it with the image's https address before uploading,"
  echo "    or set HERDWAY_UPDATE_DMG_BASE_URL to the folder the image is uploaded to"
fi
PINNED="$(herdway_pinned_identity)"
if [[ -n "$PINNED" && "${IDENTITY:-}" != "$PINNED" ]]; then
  echo
  echo "    Not signed like the builds pinned on this Mac."
  echo "    Installed here it would make them all ask for their folders again; tools/install.sh is the copy"
  echo "    for this Mac."
fi
