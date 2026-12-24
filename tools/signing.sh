#!/bin/zsh
# Picks the code-signing identity to build Herdway with. Sourced by the other scripts; running it prints what
# it would choose and why.
#
#   tools/signing.sh                      # show what each scope would use
#   tools/signing.sh pin                  # sign every build on this Mac with the keychain's certificate
#   tools/signing.sh pin "Apple Development: …"
#
# This exists because of one macOS rule: a Desktop/Documents/Downloads grant is stored against the app's
# designated requirement, and an ad-hoc signature's requirement is the binary's own hash —
#
#     designated => cdhash H"217559…" or cdhash H"21eba4…"
#
# — which changes with every build. So an ad-hoc build asks for those folders again after every build, which
# from the outside looks like an app that asks every time you open it. A certificate makes the requirement
#
#     designated => identifier "com.github.Kilbex.herdway" and anchor apple generic
#                   and certificate leaf[subject.CN] = "Apple Development: …"
#
# which is identical for every build that certificate signs, so the answer is given once and kept.
#
# macOS keeps one answer per bundle id, not one per build: answering a test host or a Debug build replaces the
# requirement the installed copy was answered under, and that copy is asked again when it next opens. So the
# certificate has to be behind every build on this Mac, not only the installed one. `pin` writes it into
# Config/Signing.local.xcconfig (ignored by git), which Config/Signing.xcconfig includes, so Xcode, xcodebuild,
# the test host and tools/install.sh all sign with the same identity.
#
# Two scopes, because the right certificate differs:
#   local         — this Mac. The pinned identity if there is one; otherwise Developer ID if there is one,
#                   otherwise Apple Development, which is valid here and on the devices registered to the team.
#   distribution  — a DMG for other people. Developer ID only: an Apple Development signature is refused on a
#                   Mac that is not registered to the team, which is worse for a stranger than ad-hoc. Never
#                   the pinned identity.

# `%x` is this file whether it is run or sourced, so the pin is found from any working directory.
HERDWAY_SIGNING_PIN="${${(%):-%x}:A:h:h}/Config/Signing.local.xcconfig"

# The bundle identifier, read from the one line that sets it (HERDWAY_BUNDLE_IDENTIFIER in project.yml), and the
# ones earlier releases shipped under. A copy under an earlier one is still Herdway: install.sh replaces it, and the
# app brings its settings across on its first launch (EarlierSettings, Preferences.swift).
HERDWAY_BUNDLE_ID="$(sed -n 's/^[[:space:]]*HERDWAY_BUNDLE_IDENTIFIER:[[:space:]]*"\{0,1\}\([^"[:space:]]*\)"\{0,1\}[[:space:]]*$/\1/p' "${${(%):-%x}:A:h:h}/project.yml" 2>/dev/null || true)"
HERDWAY_EARLIER_BUNDLE_IDS=(github.Kilbex.herdway)

# Echoes the identity pinned for this Mac, or nothing.
herdway_pinned_identity() {
  [[ -f "$HERDWAY_SIGNING_PIN" ]] || return 0
  sed -n 's/^[[:space:]]*HERDWAY_CODE_SIGN_IDENTITY[[:space:]]*=[[:space:]]*\(.*[^[:space:]]\)[[:space:]]*$/\1/p' "$HERDWAY_SIGNING_PIN" | tail -1
}

# Echoes the best valid code-signing identity in the keychain, ignoring any pinned identity.
# $1 is "local" (default) or "distribution".
herdway_keychain_identity() {
  local scope="${1:-local}" list devid appledev
  list="$(security find-identity -v -p codesigning 2>/dev/null)" || return 0
  devid="$(print -r -- "$list" | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
  if [[ -n "$devid" ]]; then print -r -- "$devid"; return 0; fi
  [[ "$scope" == "distribution" ]] && return 0
  appledev="$(print -r -- "$list" | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1)"
  [[ -n "$appledev" ]] && print -r -- "$appledev"
  return 0
}

# Echoes the identity to sign with, or nothing. $1 is "local" (default) or "distribution".
herdway_signing_identity() {
  local scope="${1:-local}" pinned
  if [[ "$scope" == "local" ]]; then
    pinned="$(herdway_pinned_identity)"
    if [[ -n "$pinned" ]]; then print -r -- "$pinned"; return 0; fi
  fi
  herdway_keychain_identity "$scope"
}

# True when the keychain holds a valid code-signing identity with exactly this name.
herdway_identity_in_keychain() {
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null)" || return 1
  [[ "$identities" == *"\"$1\""* ]]
}

# Makes $1 the identity every build on this Mac is signed with. Returns 1 when it is not in the keychain, since
# a pin naming a certificate that is not there fails every build rather than falling back to ad-hoc.
herdway_pin_identity() {
  local identity="$1"
  if [[ -z "$identity" || "$identity" == "-" ]]; then
    print -r -- "no identity to pin" >&2
    return 1
  fi
  if ! herdway_identity_in_keychain "$identity"; then
    print -r -- "\"$identity\" is not a valid code-signing identity in the keychain" >&2
    return 1
  fi
  mkdir -p "${HERDWAY_SIGNING_PIN:h}"
  {
    print -r -- "// Written by tools/signing.sh pin. Every build of Herdway on this Mac is signed with this identity, so"
    print -r -- "// macOS keeps one Desktop/Documents/Downloads answer for all of them. Delete the file to build ad-hoc."
    print -r -- "HERDWAY_CODE_SIGN_IDENTITY = $identity"
  } > "$HERDWAY_SIGNING_PIN"
}

# Prints the designated requirement of an app bundle — the thing macOS actually stores a folder grant against.
herdway_print_requirement() {
  codesign -d -r- "$1" 2>&1 | sed -n 's/^designated => /    /p;s/^# designated => /    /p'
}

# Echoes the leaf certificate a bundle is signed with, or nothing when it is ad-hoc.
#
# awk reads codesign's whole report. Stopping at the first `Authority=` closed the pipe while codesign was still
# writing the rest of the chain to it a line at a time; codesign died of SIGPIPE, and under the callers'
# `pipefail` that 141 failed the assignment, so `set -e` ended install.sh and make_dmg.sh without a word for
# every certificate-signed app — the only kind that names an authority at all.
herdway_signing_authority() {
  codesign -dvv "$1" 2>&1 | awk '/^Authority=/ && !found { sub(/^Authority=/, ""); print; found = 1 }'
}

# Says whether a bundle's identity survives a rebuild, and returns 1 when it does not.
herdway_report_identity() {
  local app="$1" authority
  authority="$(herdway_signing_authority "$app")"
  if [[ -n "$authority" ]]; then
    print -r -- "    signed by: $authority"
    print -r -- "    designated requirement (macOS stores your folder answers against this):"
    herdway_print_requirement "$app"
    print -r -- "    it names the certificate, not the binary, so it is the same in the next build: macOS asks once."
    return 0
  fi
  print -r -- "    ad-hoc signed (no certificate)"
  print -r -- "    designated requirement (macOS stores your folder answers against this):"
  herdway_print_requirement "$app"
  print -r -- "    it is this binary's hash, so the next build is a different app to macOS and it asks for"
  print -r -- "    Desktop, Documents and Downloads again."
  return 1
}

# Running the file directly reports what it would pick, or pins an identity.
if [[ "${ZSH_EVAL_CONTEXT:-}" == "toplevel" ]]; then
  case "${1:-}" in
    pin)
      identity="${2:-$(herdway_keychain_identity local)}"
      if [[ -z "$identity" ]]; then
        print -r -- "No code-signing certificate in the keychain; builds stay ad-hoc and macOS asks after each one." >&2
        exit 1
      fi
      previous="$(herdway_pinned_identity)"
      herdway_pin_identity "$identity" || exit 1
      print -r -- "Pinned: $identity"
      print -r -- "    in $HERDWAY_SIGNING_PIN"
      print -r -- "    Every build on this Mac — Xcode, xcodebuild, the test host, tools/install.sh — now signs with it."
      if [[ "$previous" != "$identity" ]]; then
        print -r -- "    macOS asks for the folders once more, the next time a copy signed this way opens; after that no"
        print -r -- "    build signed this way is asked. Run tools/install.sh so the copy in /Applications carries it too."
      fi
      ;;
    "")
      print -r -- "pinned:       ${$(herdway_pinned_identity):-none (Xcode and xcodebuild build ad-hoc; run: tools/signing.sh pin)}"
      print -r -- "local:        ${$(herdway_signing_identity local):-none found (builds will be ad-hoc)}"
      print -r -- "distribution: ${$(herdway_signing_identity distribution):-none found (the DMG stays ad-hoc)}"
      ;;
    *)
      print -r -- "usage: tools/signing.sh [pin [identity]]" >&2
      exit 2
      ;;
  esac
fi
