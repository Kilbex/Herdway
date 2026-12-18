#!/bin/zsh
# The update feed, the scripts' half. Sourced by make_dmg.sh and install.sh.
#
# Help ▸ Check for Updates… reads a small JSON file from the address a copy was built with (HERDWAY_UPDATE_FEED_URL,
# written into Info.plist as HerdwayUpdateFeedURL) and compares its build number with its own — only when the person
# asks, and never at all in a copy built without an address. The app's half, and why it is shaped as it is, is in
# Herdway/App/UpdateCheck.swift. This file checks an address before it is baked into a build, and writes the feed
# that describes a disk image, for whoever publishes the image to upload beside it:
#
#   build                 required: the build number (the commit count, tools/revision.sh), compared as a number
#   version               "1.0.0", shown beside the build and never compared
#   revision              the source revision
#   published             when this file was written, ISO 8601 in UTC
#   dmg                   the image's https address; Download opens it in the browser. Anything that is not an
#                         https address — the placeholder written here when none is given — is no link to the app
#   sha256                the image's checksum, shown so a tester can compare it with `shasum -a 256`
#   minimumSystemVersion  the app's LSMinimumSystemVersion
#   notes                 plain text, shown as written
#
# The app ignores keys it does not know, so a later feed can add one without breaking the check in copies already out.
#
# JSON is written by plutil, which ships with macOS, so every value is escaped by something that knows JSON rather
# than by hand.

# True for an address the app would use: https, a host, no spaces, no user name. The app refuses the rest before
# making any request — a feed read over plain HTTP could be rewritten on the way to point at another image, and a
# user name would be sent as a credential — so a build that would carry one is stopped here, before anyone ships it.
herdway_feed_url_ok() {
  local url="$1" authority host port
  # Printable ASCII only, judged byte by byte whatever the caller's locale. As `[[:space:][:cntrl:]]`, a no-break or
  # zero-width space passed in the C locale a launchd job, cron or `env -i` runs in, and U+FEFF passed in UTF-8 too:
  # characters the app refuses (`usableHTTPSURL`), so every copy of that build showed its own address as refused. A
  # host outside ASCII is written in its punycode form.
  local LC_ALL=C
  [[ "${url:l}" == https://* && "$url" != *[^!-~]* && "$url" != *\\* && "$url" != *\#* ]] || return 1
  authority="${${url#*://}%%[/?]*}"
  [[ -n "$authority" && "$authority" != *@* ]] || return 1
  if [[ "$authority" == \[* ]]; then
    [[ "$authority" =~ '^\[[0-9a-fA-F:.]+\](:[0-9]+)?$' ]] || return 1
    host="${authority%%\]*}]"
    port="${authority#$host}"
  else
    host="${authority%%:*}"
    [[ "$host" =~ '^[a-zA-Z0-9]([a-zA-Z0-9._-]*[a-zA-Z0-9])?$' ]] || return 1
    port="${authority#$host}"
  fi
  if [[ -n "$port" ]]; then
    port="${port#:}"
    [[ "$port" == <1-65535> ]] || return 1
  fi
  return 0
}

# herdway_write_update_feed APP DMG OUT [DMG_URL] [NOTES]
#
# Writes OUT describing DMG, with the version, build and revision read from APP — the app that went into the image,
# never a second copy of the numbers. Without DMG_URL the "dmg" field is a placeholder the publisher must replace.
herdway_write_update_feed() {
  local app="$1" dmg="$2" out="$3" url="${4:-}" notes="${5:-}" channel="${6:-preview}"
  [[ "$channel" == preview || "$channel" == candidate ]] || { print -u2 "stable feeds require promote_release.py"; return 1; }
  local plist="$app/Contents/Info.plist" pb=/usr/libexec/PlistBuddy
  local version build revision minimum sha published work rc
  if [[ -n "$url" ]] && ! herdway_feed_url_ok "$url"; then
    print -u2 "the disk-image address must be usable HTTPS without credentials or a fragment"; return 1
  fi
  version="$($pb -c 'Print :CFBundleShortVersionString' "$plist" 2>/dev/null)" || { print -u2 "no version in $plist"; return 1 }
  build="$($pb -c 'Print :CFBundleVersion' "$plist" 2>/dev/null)" || { print -u2 "no build number in $plist"; return 1 }
  # The one field the app compares; a copy built from Xcode says 1, which is a number and would publish as build 1.
  [[ "$build" == <1-> ]] || { print -u2 "the build number '$build' is not a positive whole number"; return 1 }
  revision="$($pb -c 'Print :HerdwaySourceRevision' "$plist" 2>/dev/null)" || revision=""
  minimum="$($pb -c 'Print :LSMinimumSystemVersion' "$plist" 2>/dev/null)" || minimum=""
  [[ -f "$dmg" ]] || { print -u2 "no disk image at $dmg"; return 1 }
  # Keep the hash command's status: a pipeline through cut used to turn an unreadable image into
  # a successful publication with an empty checksum, replacing the last usable feed.
  sha="$(shasum -a 256 "$dmg")" || { print -u2 "could not checksum the disk image"; return 1 }
  sha="${sha%% *}"
  [[ "$sha" =~ '^[0-9a-fA-F]{64}$' ]] || { print -u2 "invalid disk-image checksum"; return 1 }
  published="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  [[ -n "$url" ]] || url="EDIT ME: the https address ${dmg:t} is published at"

  # plutil reads a bare "{}" back as an old-style property list and will not write JSON over it, so the values go
  # into an XML list first and are converted once at the end.
  work="$(mktemp "${TMPDIR:-/tmp}/herdway-feed-XXXXXX")" || return 1
  {
    plutil -create xml1 "$work" &&
    plutil -insert build -integer "$build" "$work" &&
    plutil -insert channel -string "$channel" "$work" &&
    plutil -insert version -string "$version" "$work" &&
    { [[ -z "$revision" ]] || plutil -insert revision -string "$revision" "$work" } &&
    plutil -insert published -string "$published" "$work" &&
    plutil -insert dmg -string "$url" "$work" &&
    plutil -insert sha256 -string "$sha" "$work" &&
    { [[ -z "$minimum" ]] || plutil -insert minimumSystemVersion -string "$minimum" "$work" } &&
    plutil -insert notes -string "$notes" "$work" &&
    plutil -convert json -r -o "$work.json" "$work" &&
    # plutil escapes every "/" as "\/", which is valid JSON and hard to read in a file a publisher may edit by hand.
    # Each "\/" it writes is one escape (a backslash of the text itself is written "\\"), so taking that backslash
    # off leaves the same string. Separate steps rather than a pipe, whose status would be sed's alone.
    sed 's#\\/#/#g' "$work.json" > "$out.partial" &&
    print >> "$out.partial" &&
    mv -f "$out.partial" "$out"
  }
  rc=$?
  rm -f "$work" "$work.json" "$out.partial"
  return $rc
}
