#!/bin/zsh
# Shared fail-closed checks for the explicit HERDWAY_RELEASE=1 packaging path.
# Sourced by make_dmg.sh; credentials stay in an existing notarytool keychain profile.

herdway_release_preflight() {
  local changes current_commit
  changes="$(git -C "$ROOT" status --porcelain --untracked-files=all)" || {
    print -u2 "cannot establish release source status"; return 1
  }
  [[ -z "$changes" ]] || {
    print -u2 "release packaging requires a clean, committed working tree (including untracked files)"; return 1
  }
  python3 "$ROOT/tools/memory_release.py" check --release || return 1
  # The build number is the commit count (tools/revision.sh), and a shallow clone counts only the commits it
  # fetched: a candidate built from one published "build": 1, and every copy already out read itself as newer
  # than the feed and was never offered the update.
  [[ "$(git -C "$ROOT" rev-parse --is-shallow-repository 2>/dev/null)" == false ]] || {
    print -u2 "release packaging requires a full clone: a shallow one's commit count is not the build number"; return 1
  }
  current_commit="$(git -C "$ROOT" rev-parse HEAD)" || return 1
  [[ -n "$current_commit" && "$current_commit" == "$RELEASE_SOURCE_COMMIT" ]] || {
    print -u2 "the source commit changed during packaging; rebuild the candidate"; return 1
  }
  [[ "${IDENTITY_IN:-}" == 'Developer ID Application: '* ]] || {
    print -u2 "release packaging requires a Developer ID Application identity"; return 1
  }
  herdway_identity_in_keychain "$IDENTITY_IN" || {
    print -u2 "the requested Developer ID Application identity is unavailable"; return 1
  }
  [[ -n "${HERDWAY_NOTARY_PROFILE:-}" ]] || {
    print -u2 "set HERDWAY_NOTARY_PROFILE to an existing notarytool keychain profile"; return 1
  }
  [[ -n "$FEED_URL_IN" && -n "$DMG_BASE" ]] || {
    print -u2 "release packaging requires HTTPS feed and disk-image destination addresses"; return 1
  }
  xcrun --find notarytool >/dev/null 2>&1 && xcrun --find stapler >/dev/null 2>&1 || {
    print -u2 "notarytool and stapler are required for release packaging"; return 1
  }
  [[ "$(spctl --status 2>/dev/null)" == 'assessments enabled' ]] || {
    print -u2 "enable Gatekeeper before qualifying a release candidate"; return 1
  }
}

# Accepted is mandatory even if the command itself exits successfully. Keep the response for diagnosis;
# never print the profile name or credential-bearing CLI output into a shared build log.
herdway_notarize() {
  local artifact="$1" receipt="$2" accepted
  if ! xcrun notarytool submit "$artifact" --keychain-profile "$HERDWAY_NOTARY_PROFILE" \
      --wait --timeout "${HERDWAY_NOTARY_TIMEOUT:-20m}" --output-format json > "$receipt" 2> "$receipt.stderr"; then
    print -u2 "notarization failed or timed out; inspect the local receipt at $receipt"; return 1
  fi
  accepted="$(plutil -extract status raw -o - "$receipt" 2>/dev/null)" || return 1
  [[ "$accepted" == Accepted ]] || {
    print -u2 "notarization was not Accepted; inspect the local receipt at $receipt"; return 1
  }
}

herdway_notarized_assessment() {
  local artifact="$1" kind="${2:-execute}" result
  local -a context=()
  [[ "$kind" == open ]] && context=(--context context:primary-signature)
  result="$(spctl --assess --type "$kind" "${context[@]}" -vv "$artifact" 2>&1)" || {
    print -u2 "Gatekeeper rejected the final $kind artifact"; return 1
  }
  [[ "$result" == *'source=Notarized Developer ID'* && "$result" != *'override='* ]] || {
    print -u2 "Gatekeeper did not establish a notarized Developer ID artifact"; return 1
  }
}
