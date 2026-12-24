#!/bin/zsh
# Packages a clean, reproducible macOS universal DMG for a GitHub Release tag.
#
#   tools/package_github_release.sh --tag v2.3.0
#   tools/package_github_release.sh --tag v2.3.0 --out-dir dist/github-release --symbols-dir dist/github-symbols
#
# Enforces a clean, non-shallow checkout whose MARKETING_VERSION matches the v-prefixed tag, runs
# tools/make_dmg.sh with HERDWAY_STRICT_SOURCE=1, stages clean public release assets
# (Herdway-<version>.dmg, SHA256SUMS.txt, release-meta.json) in --out-dir, keeps the matching
# .dSYM.zip separate in --symbols-dir, omits preview suffixes and update feeds, and re-verifies the
# final renamed DMG end-to-end (checksum, hdiutil verify, mounted codesign & plist identity).
set -e
set -u
set -o pipefail

usage() {
  print -u2 "usage: tools/package_github_release.sh --tag vX.Y.Z [--out-dir DIR] [--symbols-dir DIR]"
  exit 2
}

TAG=""
OUT_DIR=""
SYMBOLS_DIR=""
while (( $# > 0 )); do
  case "$1" in
    --tag)
      (( $# >= 2 )) || usage
      TAG="$2"
      shift 2
      ;;
    --out-dir)
      (( $# >= 2 )) || usage
      OUT_DIR="$2"
      shift 2
      ;;
    --symbols-dir)
      (( $# >= 2 )) || usage
      SYMBOLS_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage
      ;;
  esac
done

[[ -n "$TAG" ]] || usage
[[ "$TAG" =~ '^v[0-9]+\.[0-9]+\.[0-9]+$' ]] || {
  print -u2 "release tag must have the form vX.Y.Z (got '$TAG')"
  exit 1
}
TAG_VERSION="${TAG#v}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
source tools/signing.sh

DIST="${HERDWAY_DIST:-$ROOT/dist}"
[[ -n "$OUT_DIR" ]] || OUT_DIR="$DIST/github-release"
[[ -n "$SYMBOLS_DIR" ]] || SYMBOLS_DIR="$DIST/github-symbols"
if [[ "$OUT_DIR" != /* ]]; then OUT_DIR="$ROOT/$OUT_DIR"; fi
if [[ "$SYMBOLS_DIR" != /* ]]; then SYMBOLS_DIR="$ROOT/$SYMBOLS_DIR"; fi

# Validate MARKETING_VERSION before compiling anything.
[[ -f "$ROOT/project.yml" ]] || { print -u2 "missing project.yml in $ROOT"; exit 1; }
PROJECT_VERSION="$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "$ROOT/project.yml" | head -1)"
[[ -n "$PROJECT_VERSION" ]] || { print -u2 "project.yml sets no MARKETING_VERSION"; exit 1; }
[[ "$PROJECT_VERSION" == "$TAG_VERSION" ]] || {
  print -u2 "tag $TAG ($TAG_VERSION) does not match project.yml MARKETING_VERSION ($PROJECT_VERSION)"
  exit 1
}

# Clean, non-shallow repository checks upfront so mistakes fail before xcodebuild starts.
CHANGES="$(git -C "$ROOT" status --porcelain --untracked-files=all)" || {
  print -u2 "cannot establish Git working tree status"
  exit 1
}
[[ -z "$CHANGES" ]] || {
  print -u2 "GitHub release packaging requires a clean, committed working tree (including untracked files)"
  exit 1
}
[[ "$(git -C "$ROOT" rev-parse --is-shallow-repository 2>/dev/null)" == false ]] || {
  print -u2 "GitHub release packaging requires a full clone (fetch-depth: 0) so build numbers are accurate"
  exit 1
}

STAGE=""
WORK_DIST=""
MOUNT=""
MOUNTED=0
cleanup() {
  local result=$? receipt preserve_failed=0
  local -a receipts=()
  trap '' INT TERM HUP
  setopt localoptions noerrexit
  if [[ "$MOUNTED" == 1 ]]; then
    hdiutil detach "$MOUNT" >/dev/null 2>&1 || hdiutil detach "$MOUNT" -force >/dev/null 2>&1 \
      || print -u2 "the verification image is still attached at $MOUNT; detach it with: hdiutil detach -force \"$MOUNT\""
  fi
  [[ -z "$MOUNT" ]] || rmdir "$MOUNT" 2>/dev/null || true
  if [[ "$result" != 0 && -n "$WORK_DIST" && -d "$WORK_DIST" ]]; then
    receipts=("$WORK_DIST"/*-notary.json*(N))
    if (( ${#receipts} > 0 )); then
      mkdir -p "$DIST"
      for receipt in "${receipts[@]}"; do
        if cp -f "$receipt" "$DIST/${receipt:t}"; then
          print -u2 "preserved notary receipt at $DIST/${receipt:t}"
        else
          preserve_failed=1
          print -u2 "could not copy notary receipt $receipt; retaining $WORK_DIST"
        fi
      done
    fi
  fi
  if [[ "$preserve_failed" == 0 ]]; then
    [[ -z "$STAGE" ]] || rm -rf "$STAGE"
  fi
  return "$result"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$DIST"
STAGE="$(mktemp -d "$DIST/.herdway-github-release-XXXXXX")"
WORK_DIST="$STAGE/dist"
mkdir -p "$WORK_DIST" "$STAGE/release" "$STAGE/symbols"

RELEASE_FLAG="${HERDWAY_RELEASE:-0}"
[[ "$RELEASE_FLAG" == 0 || "$RELEASE_FLAG" == 1 ]] || {
  print -u2 "HERDWAY_RELEASE must be 0 or 1"
  exit 1
}

# Ad-hoc GitHub releases intentionally omit HERDWAY_UPDATE_FEED_URL: Herdway refuses HTTP
# redirects (GitHub Releases always 302-redirect) and non-stable feed channels.
echo "==> Packaging Herdway $TAG_VERSION via tools/make_dmg.sh"
HERDWAY_DIST="$WORK_DIST" \
HERDWAY_STRICT_SOURCE=1 \
HERDWAY_RELEASE="$RELEASE_FLAG" \
HERDWAY_UPDATE_FEED_URL="${HERDWAY_UPDATE_FEED_URL:-}" \
HERDWAY_UPDATE_DMG_BASE_URL="${HERDWAY_UPDATE_DMG_BASE_URL:-}" \
  "$ROOT/tools/make_dmg.sh"

# Locate the exact single DMG produced by make_dmg.sh inside the isolated work directory.
typeset -a BUILT_DMGS
BUILT_DMGS=("$WORK_DIST"/Herdway-*.dmg(N))
(( ${#BUILT_DMGS} == 1 )) || {
  print -u2 "expected exactly one DMG in $WORK_DIST, found ${#BUILT_DMGS}"
  exit 1
}
SOURCE_DMG="$BUILT_DMGS[1]"

FINAL_DMG_NAME="Herdway-${TAG_VERSION}.dmg"
FINAL_DMG="$STAGE/release/$FINAL_DMG_NAME"
cp "$SOURCE_DMG" "$FINAL_DMG"
cmp "$SOURCE_DMG" "$FINAL_DMG"

SHA="$(shasum -a 256 "$FINAL_DMG")" || { print -u2 "could not checksum $FINAL_DMG"; exit 1; }
SHA="${SHA%% *}"
[[ "$SHA" =~ '^[0-9a-fA-F]{64}$' ]] || { print -u2 "invalid checksum for $FINAL_DMG"; exit 1; }
print -r -- "$SHA  $FINAL_DMG_NAME" > "$STAGE/release/SHA256SUMS.txt"

echo "==> Verifying final GitHub release DMG ($FINAL_DMG_NAME)"
(cd "$STAGE/release" && shasum -a 256 -c SHA256SUMS.txt >/dev/null)
hdiutil verify "$FINAL_DMG" >/dev/null
MOUNT="$(mktemp -d "${TMPDIR:-/tmp}/herdway-gh-verify-XXXXXX")"
hdiutil attach "$FINAL_DMG" -mountpoint "$MOUNT" -nobrowse -readonly >/dev/null
MOUNTED=1

MOUNTED_APP="$MOUNT/Herdway.app"
[[ -d "$MOUNTED_APP" ]] || { print -u2 "missing Herdway.app inside $FINAL_DMG_NAME"; exit 1; }
codesign --verify --deep --strict "$MOUNTED_APP"

PLIST="$MOUNTED_APP/Contents/Info.plist"
MOUNTED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
MOUNTED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
MOUNTED_MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"
MOUNTED_REVISION="$(/usr/libexec/PlistBuddy -c 'Print :HerdwaySourceRevision' "$PLIST" 2>/dev/null || true)"
[[ "$MOUNTED_VERSION" == "$TAG_VERSION" ]] || {
  print -u2 "mounted app version ($MOUNTED_VERSION) does not match tag $TAG ($TAG_VERSION)"
  exit 1
}
[[ "$MOUNTED_BUILD" == <1-> ]] || {
  print -u2 "mounted app build number ($MOUNTED_BUILD) is invalid"
  exit 1
}
[[ -n "$MOUNTED_REVISION" && "$MOUNTED_REVISION" != *-dirty ]] || {
  print -u2 "mounted app source revision ('$MOUNTED_REVISION') is missing or dirty"
  exit 1
}
[[ -L "$MOUNT/Applications" && "$(readlink "$MOUNT/Applications")" == /Applications && -s "$MOUNT/READ ME FIRST.txt" ]] || {
  print -u2 "final DMG is missing Applications link or READ ME FIRST.txt"
  exit 1
}
[[ ! -f "$ROOT/LICENSE" || -s "$MOUNT/LICENSE" ]] || {
  print -u2 "final DMG is missing LICENSE"
  exit 1
}
[[ ! -f "$ROOT/NOTICE" || -s "$MOUNT/NOTICE" ]] || {
  print -u2 "final DMG is missing NOTICE"
  exit 1
}

AUTHORITY="$(herdway_signing_authority "$MOUNTED_APP")"
SIGNING_KIND="ad-hoc"
[[ -z "$AUTHORITY" ]] || SIGNING_KIND="developer-id"
ASSESSMENT="$(spctl --assess --type execute -vv "$MOUNTED_APP" 2>&1 || true)"
NOTARIZED="false"
if [[ "$ASSESSMENT" == *"source=Notarized Developer ID"* && "$ASSESSMENT" != *"override="* ]]; then
  NOTARIZED="true"
fi

hdiutil detach "$MOUNT" >/dev/null || hdiutil detach "$MOUNT" -force >/dev/null
MOUNTED=0
rmdir "$MOUNT" 2>/dev/null || true
MOUNT=""

# Stage matching dSYM separately for maintainer crash symbolication (never in public release dir).
typeset -a BUILT_DSYMS
BUILT_DSYMS=("$WORK_DIST"/Herdway-*.dSYM.zip(N))
(( ${#BUILT_DSYMS} == 1 )) || {
  print -u2 "expected exactly one matching dSYM archive in $WORK_DIST, found ${#BUILT_DSYMS}"
  exit 1
}
FINAL_DSYM_NAME="Herdway-${TAG_VERSION}-build${MOUNTED_BUILD}.dSYM.zip"
cp "$BUILT_DSYMS[1]" "$STAGE/symbols/$FINAL_DSYM_NAME"

SIZE_BYTES="$(stat -f%z "$FINAL_DMG")"
python3 -B - "$STAGE/release/release-meta.json" \
  "$TAG" "$MOUNTED_VERSION" "$MOUNTED_BUILD" "$MOUNTED_REVISION" \
  "$MOUNTED_MIN_OS" "$FINAL_DMG_NAME" "$SHA" "$SIZE_BYTES" \
  "$SIGNING_KIND" "$NOTARIZED" "$FINAL_DSYM_NAME" <<'PY'
import json
import sys
from pathlib import Path

(
    out_path,
    tag,
    version,
    build,
    revision,
    min_os,
    dmg_name,
    sha256,
    size_bytes,
    signing_kind,
    notarized,
    dsym_name,
) = sys.argv[1:]

meta = {
    "architectures": ["arm64", "x86_64"],
    "build": int(build),
    "dmg": dmg_name,
    "minimumSystemVersion": min_os,
    "notarized": notarized == "true",
    "revision": revision,
    "sha256": sha256,
    "signing": signing_kind,
    "sizeBytes": int(size_bytes),
    "tag": tag,
    "version": version,
}
if dsym_name:
    meta["dsym"] = dsym_name

Path(out_path).write_text(json.dumps(meta, indent=2, sort_keys=True) + "\n")
PY

mkdir -p "$OUT_DIR" "$SYMBOLS_DIR"
# Remove stale release artifacts before moving verified outputs into place.
rm -f "$OUT_DIR"/Herdway-*.dmg(N) "$OUT_DIR"/SHA256SUMS.txt "$OUT_DIR"/release-meta.json
mv "$STAGE/release/$FINAL_DMG_NAME" "$OUT_DIR/$FINAL_DMG_NAME"
mv "$STAGE/release/SHA256SUMS.txt" "$OUT_DIR/SHA256SUMS.txt"
mv "$STAGE/release/release-meta.json" "$OUT_DIR/release-meta.json"

rm -f "$SYMBOLS_DIR"/Herdway-*.dSYM.zip(N)
mv "$STAGE/symbols/$FINAL_DSYM_NAME" "$SYMBOLS_DIR/$FINAL_DSYM_NAME"

echo
echo "==> GitHub Release artifacts ready"
echo "    dmg      $OUT_DIR/$FINAL_DMG_NAME"
echo "    sums     $OUT_DIR/SHA256SUMS.txt"
echo "    meta     $OUT_DIR/release-meta.json"
[[ -z "$FINAL_DSYM_NAME" ]] || echo "    symbols  $SYMBOLS_DIR/$FINAL_DSYM_NAME (keep off public release)"
echo "    sha256   $SHA"
