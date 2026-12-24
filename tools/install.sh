#!/bin/zsh
# Builds Herdway in Release with a stable code identity and installs it to /Applications.
#
#   tools/install.sh --restart                          # quit cleanly, install, reopen
#   tools/install.sh                                    # pick an identity out of the keychain
#   HERDWAY_CODE_SIGN_IDENTITY="Developer ID Application: …" tools/install.sh
#   HERDWAY_INSTALL_DIR=~/Applications tools/install.sh
#   HERDWAY_UPDATE_FEED_URL=https://example.org/herdway-update.json tools/install.sh
#   SKIP_BUILD=1 tools/install.sh                       # install what is already in build/DerivedData
#
# Why this exists rather than "drag it out of the DMG": the DMG is ad-hoc signed, and an ad-hoc signature's
# designated requirement is the binary's own hash. macOS stores your Desktop/Documents/Downloads answers
# against that requirement, so every new build is a different application to it and it asks again — which is
# what "it asks every time I open it" actually is. Signing with a certificate from your keychain makes the
# requirement name the certificate instead, and it is then the same for every later build: asked once, kept.
#
# The identity it installs with is also pinned for every other build on this Mac (see tools/signing.sh), because
# macOS keeps one answer per bundle id: a test run or a Debug launch signed any other way would replace the
# answer this copy relies on, and it would be asked again the next time it opened.
set -e
set -u
set -o pipefail

RESTART_REQUESTED=0
case "${1:-}" in
  --restart) RESTART_REQUESTED=1 ;;
  "") ;;
  *) print -u2 "usage: tools/install.sh [--restart]"; exit 2 ;;
esac
(( $# <= 1 )) || { print -u2 "usage: tools/install.sh [--restart]"; exit 2; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
source tools/signing.sh
source tools/revision.sh
source tools/update_feed.sh

# One installation at a time from this checkout. A second run wrote its pre-build snapshot over the first one's and
# built over its app, so the first could seal a binary compiled before the second one's edits with the hash of the
# sources after them, and report as installed a change that was never compiled. The lock is a symbolic link to the
# holder's process id, made in one step; one whose process has gone is taken over.
INSTALL_LOCK="$ROOT/build/.herdway-install.lock"
mkdir -p "$ROOT/build"
until ln -sn "$$" "$INSTALL_LOCK" 2>/dev/null; do
  LOCK_HOLDER="$(readlink "$INSTALL_LOCK" 2>/dev/null || true)"
  if [[ -n "$LOCK_HOLDER" ]] && ! kill -0 "$LOCK_HOLDER" 2>/dev/null; then rm -f "$INSTALL_LOCK"; continue; fi
  [[ -n "${LOCK_WAITING:-}" ]] || { echo "==> Waiting for the installation in process ${LOCK_HOLDER:-?} to finish"; LOCK_WAITING=1; }
  sleep 2
done
release_install_lock() { [[ "$(readlink "$INSTALL_LOCK" 2>/dev/null)" != "$$" ]] || rm -f "$INSTALL_LOCK"; }
trap release_install_lock EXIT
# zsh skips EXIT traps on INT/TERM/HUP unless those signals exit cleanly through a trap.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

DERIVED="${HERDWAY_DERIVED_DATA:-$ROOT/build/DerivedData}"
APP="$DERIVED/Build/Products/Release/Herdway.app"
INSTALL_DIR="${HERDWAY_INSTALL_DIR:-/Applications}"
TARGET="$INSTALL_DIR/Herdway.app"

# Use the same address contract as packaging, before building or changing the pinned identity.
FEED_URL_IN="${HERDWAY_UPDATE_FEED_URL:-}"
if [[ -n "$FEED_URL_IN" ]] && ! herdway_feed_url_ok "$FEED_URL_IN"; then
  print -u2 "HERDWAY_UPDATE_FEED_URL must be usable HTTPS without credentials or a fragment"
  exit 1
fi

IDENTITY="${HERDWAY_CODE_SIGN_IDENTITY:-$(herdway_signing_identity local)}"
# "-" is ad-hoc, as make_dmg.sh reads it; it is not a certificate to pin.
[[ "$IDENTITY" != "-" ]] || IDENTITY=""
if [[ -n "$IDENTITY" ]]; then
  echo "==> Signing identity: $IDENTITY"
  # Pinned before the build rather than after it: the copy installed here and every other build on this Mac
  # have to carry the same identity, or answering one of them un-answers the others.
  if ! herdway_identity_in_keychain "$IDENTITY"; then
    print -u2 "\"$IDENTITY\" is not a valid code-signing identity in the keychain"
    if [[ "$(herdway_pinned_identity)" == "$IDENTITY" ]]; then
      print -u2 "    refresh the stale pin with: tools/signing.sh pin (or delete $HERDWAY_SIGNING_PIN to build ad-hoc)"
    fi
    exit 1
  fi
  if [[ "$(herdway_pinned_identity)" != "$IDENTITY" ]]; then
    herdway_pin_identity "$IDENTITY" || exit 1
    echo "    pinned in Config/Signing.local.xcconfig, so Xcode, xcodebuild and the test host sign with it too"
  fi
else
  echo "==> No signing certificate in the keychain; this build will be ad-hoc."
  echo "    macOS will ask for Desktop, Documents and Downloads again after the next build."
fi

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
  python3 "$ROOT/../MemoPier/tools/prepare-build.py"
  python3 "$ROOT/tools/memory_release.py" check
  mkdir -p "$DERIVED"
  python3 "$ROOT/tools/memory_release.py" snapshot --inputs "$DERIVED/HerdwayBuildInputs.json"
  BUILD_NUMBER="$(herdway_build_number)"
  REVISION="$(herdway_source_revision)"
  echo "==> Building Release (build $BUILD_NUMBER, source $REVISION)"
  # 'generic/platform=macOS' is the universal destination; without it xcodebuild silently picks one arch.
  # The identity goes on the command line, which outranks every xcconfig, so what is built is what was printed.
  # The build number and revision are the ones a DMG of the same commit carries (tools/revision.sh).
  WORKSPACE_ROOT="${ROOT:h}"
  xcodebuild -project Herdway.xcodeproj -scheme Herdway -configuration Release \
    -destination 'generic/platform=macOS' \
    -derivedDataPath "$DERIVED" build -quiet \
    HERDWAY_CODE_SIGN_IDENTITY="${IDENTITY:--}" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" HERDWAY_SOURCE_REVISION="$REVISION" \
    HERDWAY_UPDATE_FEED_URL="$FEED_URL_IN" \
    "OTHER_SWIFT_FLAGS=\$(inherited) -file-prefix-map \"$WORKSPACE_ROOT=/HerdwayRelease\" -debug-prefix-map \"$WORKSPACE_ROOT=/HerdwayRelease\""
  [[ -d "$APP" ]] || { echo "no app at $APP" >&2; exit 1; }
  # Part of the build, not of the installation: SKIP_BUILD installs a bundle that is already
  # built, sealed and signed, exactly as it is, and must not strip or re-sign it.
  # The local installation carries the same engine/resource receipt as a packaged
  # preview. Seal before signing, so the live check can identify this exact build.
  xcrun strip -S -x "$APP/Contents/MacOS/Herdway"
  xcrun strip -S -x "$APP/Contents/MacOS/memopier"
  python3 "$ROOT/tools/memory_release.py" seal --app "$APP" --inputs "$DERIVED/HerdwayBuildInputs.json"
  codesign --force --sign "${IDENTITY:--}" --options runtime \
    --identifier "$HERDWAY_BUNDLE_ID.memopier" "$APP/Contents/MacOS/memopier"
  codesign --force --sign "${IDENTITY:--}" "$APP/Contents/Resources/MemoPier_MemoPierKit.bundle"
  codesign --force --sign "${IDENTITY:--}" --options runtime \
    --entitlements "$ROOT/Herdway/Herdway.entitlements" "$APP"
  python3 "$ROOT/tools/memory_release.py" audit --app "$APP"
fi

[[ -d "$APP" ]] || { echo "no app at $APP" >&2; exit 1; }

# With SKIP_BUILD, a requested address cannot change the already signed bundle. Refuse a mismatch
# rather than install a copy whose Check for Updates uses a different address or is unavailable.
FEED_URL_IN_APP="$(/usr/libexec/PlistBuddy -c 'Print :HerdwayUpdateFeedURL' "$APP/Contents/Info.plist" 2>/dev/null || true)"
if [[ -n "$FEED_URL_IN_APP" ]] && ! herdway_feed_url_ok "$FEED_URL_IN_APP"; then
  print -u2 "the built app contains an unusable update address; rebuild before installing"; exit 1
fi
if [[ -n "$FEED_URL_IN" && "$FEED_URL_IN" != "$FEED_URL_IN_APP" ]]; then
  print -u2 "the built app carries a different update address; run again without SKIP_BUILD"; exit 1
fi

echo "==> Verifying the signature"
codesign --verify --deep --strict "$APP"
herdway_report_identity "$APP" || true
# The identity asked for, not merely a valid signature. With SKIP_BUILD=1 this installs whatever the last build
# left in DerivedData, and an ad-hoc one used to go in cleanly while the lines above promised a certificate.
AUTHORITY="$(herdway_signing_authority "$APP")"
if [[ -n "$IDENTITY" && "$AUTHORITY" != "$IDENTITY" && "$AUTHORITY" != "$IDENTITY:"* ]]; then
  echo "$APP is signed by '${AUTHORITY:-nothing (ad-hoc)}', not '$IDENTITY'; run again without SKIP_BUILD" >&2
  exit 1
fi

# Only ever replace a Herdway. A typo in HERDWAY_INSTALL_DIR should not cost somebody another application.
[[ ! -L "$TARGET" ]] || { print -u2 "$TARGET is a symbolic link; refusing to replace it"; exit 1; }
[[ -n "$HERDWAY_BUNDLE_ID" ]] || { print -u2 "project.yml sets no HERDWAY_BUNDLE_IDENTIFIER; refusing to install"; exit 1; }
SOURCE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist" 2>/dev/null || true)"
[[ "$SOURCE_ID" == "$HERDWAY_BUNDLE_ID" ]] || { print -u2 "the source bundle is not Herdway; refusing to install it"; exit 1; }
if [[ -e "$TARGET" ]]; then
  EXISTING="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$TARGET/Contents/Info.plist" 2>/dev/null || true)"
  # A copy from a release that shipped under an earlier identifier is Herdway too, and the one to replace.
  KNOWN_IDS=("$HERDWAY_BUNDLE_ID" "${HERDWAY_EARLIER_BUNDLE_IDS[@]}")
  (( ${KNOWN_IDS[(Ie)$EXISTING]} )) || {
    echo "$TARGET exists and is not Herdway (bundle id '${EXISTING:-none}'); refusing to replace it" >&2
    exit 1
  }
  # Read for the note at the end only. A copy with no readable signature — unsigned, or half-copied with its
  # executable missing — fails `codesign -d`, and under `pipefail` that failure ended the script here, silently,
  # before the trap was set: the one copy that most needs replacing could not be replaced.
  OLD_REQUIREMENT="$( { codesign -d -r- "$TARGET" 2>&1 || true; } | sed -n 's/^.*designated => //p')"
fi

echo "==> Installing to $TARGET"
mkdir -p "$INSTALL_DIR"
# Test hosts and previews have the same executable name and bundle identifier.
# Only processes executing the destination bundle participate in replacement.
target_pids() {
  local process executable holders holder binary="${TARGET:A}/Contents/MacOS/Herdway"
  for process in ${(f)"$(pgrep -x Herdway 2>/dev/null)"}; do
    [[ "$process" == <1-> ]] || continue
    executable="$(ps -ww -p "$process" -o comm= 2>/dev/null)" || continue
    if [[ "$executable" == /* ]]; then
      [[ "${executable:A}" == "$binary" ]] && print -r -- "$process"
    elif [[ -f "$binary" ]]; then
      # A directly invoked binary may have a relative command name. Compare
      # the PIDs using the destination's executable vnode in that case.
      holders="$(fuser "$binary" 2>/dev/null)" || true
      for holder in ${=holders}; do
        if [[ "$holder" == "$process" ]]; then
          print -r -- "$process"
          break
        fi
      done
    fi
  done
  return 0
}
target_running() { [[ -n "$(target_pids)" ]]; }
request_target_quit() {
  swift "$ROOT/tools/launch_instance.swift" "${TARGET:A}" quit || ! target_running
}
# A running copy holds its executable open; replacing it under itself is how a half-written bundle happens.
WAS_RUNNING=0
if target_running; then
  WAS_RUNNING=1
  if [[ "$RESTART_REQUESTED" != 1 ]]; then
    echo "    Herdway is running — quit it first, then run this again, or run again with --restart." >&2
    exit 1
  fi
fi
# Prepare a complete, verified copy on the destination filesystem before touching the installed app. Keep the
# previous copy until the replacement verifies too; a copy failure or interruption restores it. A rename within
# this directory is atomic, although the pair of renames is not a filesystem transaction.
STAGE="$(mktemp -d "$INSTALL_DIR/.herdway-install-XXXXXX")"
READY_TO_REPLACE=0
COMMITTED=0
typeset -a marker_domains marker_keys
marker_value="install:${STAGE:t}"
mark_install_quit() {
  local domain="$1" process key
  for process in ${(f)"$(target_pids)"}; do
    [[ "$process" == <1-> ]] || continue
    key="herdway.availability.quitMarker.$process"
    defaults write "$domain" "$key" -string "$marker_value" || return 1
    marker_domains+=("$domain")
    marker_keys+=("$key")
  done
}
clear_install_markers() {
  local index
  for ((index=1; index<=${#marker_keys}; index++)); do
    if [[ "$(defaults read "$marker_domains[$index]" "$marker_keys[$index]" 2>/dev/null)" == "$marker_value" ]]; then
      defaults delete "$marker_domains[$index]" "$marker_keys[$index]" >/dev/null 2>&1 || true
    fi
  done
}
cleanup() {
  local result=$?
  # Nothing interrupts the clean-up: a second ^C reached its `rm` mid-delete, errexit ended it there, and a
  # half-deleted copy was left in place of the one it was restoring. Ignored here, the signals are ignored by
  # the commands below as well, and each step's failure is checked where it matters rather than by errexit.
  trap '' INT TERM HUP
  setopt localoptions noerrexit
  if [[ "$COMMITTED" != 1 ]]; then
    if [[ "$READY_TO_REPLACE" == 1 && ! -e "$STAGE/Herdway.app" ]]; then
      # An interruption may arrive after open has started the replacement. Never
      # remove a running bundle to roll back; preserve the backup if it will not quit.
      if target_running; then
        mark_install_quit "$HERDWAY_BUNDLE_ID"
        request_target_quit
        for attempt in {1..100}; do
          target_running || break
          sleep 0.1
        done
        if target_running; then
          print -u2 "Herdway is still running; the previous app remains at $STAGE/Previous.app"
          clear_install_markers
          release_install_lock
          return 1
        fi
      fi
      rm -rf "$TARGET"
    fi
    if [[ -e "$STAGE/Previous.app" ]]; then
      if [[ -e "$TARGET" ]] || ! mv "$STAGE/Previous.app" "$TARGET"; then
        print -u2 "could not restore the previous app; it remains at $STAGE/Previous.app"
        clear_install_markers
        release_install_lock
        return 1
      fi
    fi
  fi
  clear_install_markers
  rm -rf "$STAGE"
  # Restore the owner's running app even when a copy or signature check failed.
  # Never reopen on failure when the app was not running before this installation.
  if [[ "$result" != 0 && "$WAS_RUNNING" == 1 && -d "$TARGET" ]] && ! target_running; then
    # Activate the restored window too: bootstrap runs in its SwiftUI task, and a background launch
    # can leave a live process with no indexing or notices until the owner activates it.
    open -n "$TARGET" || print -u2 "could not reopen the previous Herdway at $TARGET"
    for attempt in {1..50}; do
      target_running && break
      sleep 0.1
    done
  fi
  if target_running; then
    echo "Herdway is running."
  else
    echo "Herdway is not running."
  fi
  release_install_lock
  return "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# Stage and verify while the installed copy can still write notes and show notices.
ditto "$APP" "$STAGE/Herdway.app"
codesign --verify --deep --strict "$STAGE/Herdway.app"
if [[ "$WAS_RUNNING" == 1 ]]; then
  echo "==> Asking Herdway to quit"
  # Guarded, as a function called after the trap has to be: zsh 5.9 does not run the EXIT trap when errexit ends the
  # script on a function's failure, and a failed `defaults write` here left the staged copy behind and the earlier
  # markers set, so the owner's next Quit of that process read "closed for installation".
  mark_install_quit "${EXISTING:-$HERDWAY_BUNDLE_ID}" || {
    print -u2 "Could not mark Herdway's quit as an installation; the installed app was not replaced."; exit 1
  }
  request_target_quit || {
    print -u2 "Herdway did not accept the quit request; the installed app was not replaced."; exit 1
  }
  for attempt in {1..100}; do
    target_running || break
    sleep 0.1
  done
  if target_running; then
    print -u2 "Herdway is still running after 10 seconds; quit it first, then run again with --restart."; exit 1
  fi
fi
# Recheck after a potentially slow copy, before the brief replacement interval.
if target_running; then
  print -u2 "Herdway started during the copy; quit it and try again"; exit 1
fi
READY_TO_REPLACE=1
if [[ -e "$TARGET" ]]; then
  mv "$TARGET" "$STAGE/Previous.app"
fi
mv "$STAGE/Herdway.app" "$TARGET"
codesign --verify --deep --strict "$TARGET"

NEW_REQUIREMENT="$(codesign -d -r- "$TARGET" 2>&1 | sed -n 's/^.*designated => //p')"
echo
echo "$TARGET"
echo "    version  $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist") (build $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$TARGET/Contents/Info.plist"))"
echo "    identity $NEW_REQUIREMENT"
if [[ -n "${OLD_REQUIREMENT:-}" && "$OLD_REQUIREMENT" != "$NEW_REQUIREMENT" ]]; then
  echo
  echo "    The identity changed, so macOS asks for Desktop, Documents and Downloads once more."
  echo "    Was: $OLD_REQUIREMENT"
fi
if [[ -n "$IDENTITY" ]]; then
  echo "    After that it stops asking: this requirement names the certificate, not the binary, so every later"
  echo "    build on this Mac — this script's, Xcode's, the test host's — is the same application to macOS."
fi

if [[ "$WAS_RUNNING" == 1 || "$RESTART_REQUESTED" == 1 ]]; then
  echo "==> Reopening Herdway"
  # Intentionally foreground the window: its SwiftUI task starts bootstrap. `open -g` can create a
  # process without starting indexing/notices, so PID existence alone does not establish readiness.
  open -n "$TARGET"
  for attempt in {1..50}; do
    target_running && break
    sleep 0.1
  done
  if ! target_running; then
    print -u2 "The installed Herdway has not started; restoring the previous copy."
    exit 1
  fi
fi
# Keep the previous copy until the requested reopen has actually succeeded.
COMMITTED=1
