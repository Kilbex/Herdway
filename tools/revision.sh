#!/bin/zsh
# Which source a build came from. Sourced by make_dmg.sh and install.sh, which pass both values to xcodebuild
# as CURRENT_PROJECT_VERSION and HERDWAY_SOURCE_REVISION; project.yml writes them into Info.plist.
#
# Why: every build said "1.0.0 (1)". Two DMGs handed to the same tester a week apart could not be told apart
# from About, and a problem report could not be matched to the commit it was built from.

# The number of commits on HEAD, which only grows along a branch, so a later DMG has a larger build number.
herdway_build_number() {
  git -C "${ROOT:-.}" rev-list --count HEAD 2>/dev/null || print -r -- 1
}

# The short commit hash, with "-dirty" when the files a build compiles differ from that commit — including new
# files git does not track yet, which a build picks up all the same.
herdway_source_revision() {
  local rev
  rev="$(git -C "${ROOT:-.}" rev-parse --short HEAD 2>/dev/null)" || { print -r -- unknown; return 0; }
  if [[ -n "$(git -C "${ROOT:-.}" status --porcelain -- Herdway project.yml Herdway.xcodeproj Config tools 2>/dev/null)" ]]; then
    rev="$rev-dirty"
  fi
  print -r -- "$rev"
}
