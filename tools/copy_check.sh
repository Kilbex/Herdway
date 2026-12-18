#!/bin/zsh
# Usage: tools/copy_check.sh [-a APP_PATH] [-o OUT_DIR] [-t "3 6"]
#
# Asserts the half of `docs/PRIORITIES-5.md` T26 that is about what the window SAYS, by photographing it while
# the scan is still running and reading the photograph back:
#
#   * a capture at 3 s and at 6 s after launch contains neither "will appear here" nor "No sessions indexed"
#     (nor any other phrase on `ScanCopy.emptyClaims`);
#   * the first lines of content on the Overview are the verdict — checked as "the capture at ready contains
#     no tagline", the constant sentence T26 removed.
#
# That second check is about the body's *order*, not about the viewport: a window can lead with the verdict
# and still open scrolled past it, which is what one launch in three did (round 7, T33). Whether the verdict
# is on the glass when the window appears is `tools/first_screen_check.sh`; run both.
#
# The rule it enforces, from the plan's §3: *a screen that says it holds nothing while a scan is still running
# is a must-have defect*. Reading it out of the source would prove only that the source says so; this reads
# the window.
#
# Requires Screen Recording permission for the terminal running it — the same permission `tools/shot.sh` needs.
set -u

APP="${HERDWAY_APP:-build/DerivedData/Build/Products/Release/Herdway.app}"
source "${0:A:h}/script_instance.sh"
OUT="${TMPDIR:-/tmp}/herdway-copy-check"
TIMES=(3 6)
SECTION=overview

while [ $# -gt 0 ]; do
  case "$1" in
    -a|--app) APP="$2"; shift 2 ;;
    -o|--out) OUT="$2"; shift 2 ;;
    -t|--times) TIMES=(${=2}); shift 2 ;;
    -s|--section) SECTION="$2"; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -d "$APP" ] || { echo "no app at $APP" >&2; exit 2 }
mkdir -p "$OUT"
HERE=$(dirname "$0")

# Every phrase that may only appear once a phase has reported and found nothing. Kept in step with
# `ScanCopy.emptyClaims` in Herdway/App/ScanState.swift — if you add one there, add it here.
FORBIDDEN=(
  "will appear here"
  "No sessions indexed"
  "Sessions appear after the first scan"
  "No quota cached yet"
  "No tool results indexed yet"
  "No projects found"
  "No hooks configured"
  "No switches read yet"
)
# The tagline T26 deleted. Its return would be a silent regression: nothing else on the screen changes.
REMOVED=(
  "More clarity"
  "Fewer interruptions"
  "YOUR WORKSPACE"
  "A little care goes a long way"
  "The big picture"
)

READY="$OUT/ready"
rm -f "$READY" "$OUT"/*.png(N) "$OUT"/*.txt(N)
start_herdway_instance foreground -ApplePersistenceIgnoreState YES -herdway.launchSection "$SECTION" -herdway.readyFile "$READY" || exit 1

# Wait for the window, then capture at each requested second after launch. `first-paint` is the app's own
# stamp for "there is a window", so the offsets below are measured from a moment the app agrees with.
for _ in $(seq 1 60); do grep -q '^first-paint ' "$READY" 2>/dev/null && break; sleep 0.2; done
PAINT_AT=$(date +%s.%N)
WID=$(swift "$HERE/window_id.swift" "$HERDWAY_INSTANCE_PID" 2>/dev/null | head -1)
[ -n "$WID" ] || { echo "no Herdway window" >&2; stop_herdway_instance; exit 1 }

for t in $TIMES; do
  now=$(date +%s.%N)
  wait=$(( t - (now - PAINT_AT) ))
  (( wait > 0 )) && sleep $wait
  screencapture -x -o -l "$WID" "$OUT/at-${t}s.png"
  # A capture that did not happen makes every assertion about that instant vacuous, and this script exists to
  # assert something. `screencapture` exits 0 while writing nothing when Screen Recording is not granted, so
  # the file itself is the test.
  if [ ! -s "$OUT/at-${t}s.png" ]; then
    echo "FAIL  no capture at ${t}s — is Screen Recording granted to this terminal?" >&2
    stop_herdway_instance; exit 1
  fi
done

# And one after the scan has settled, for the "what it says when it is finished" half.
for _ in $(seq 1 120); do grep -q '^ready ' "$READY" 2>/dev/null && break; sleep 0.5; done
WID=$(swift "$HERE/window_id.swift" "$HERDWAY_INSTANCE_PID" 2>/dev/null | head -1)
[ -n "$WID" ] && screencapture -x -o -l "$WID" "$OUT/at-ready.png"
stop_herdway_instance
[ -s "$OUT/at-ready.png" ] || { echo "FAIL  no capture after the scan settled" >&2; exit 1 }

echo "captures in $OUT"
swift "$HERE/ocr.swift" "$OUT"/*.png > "$OUT/text.txt" || { echo "OCR failed" >&2; exit 1 }
echo "read $(wc -l < "$OUT/text.txt" | tr -d ' ') lines of on-screen text"

fail=0

# The canary, per capture. If Vision has stopped reading this window at all, every assertion below passes
# vacuously, and a check that cannot fail is worse than no check. "Quota" is the one card title on screen at
# every instant this script captures — and it must be found in EACH capture, not merely somewhere in the file:
# a whole-file grep would let the settled capture vouch for two mid-scan ones that read as nothing.
for shot in $TIMES ready; do
  name=$( [ "$shot" = ready ] && echo "at-ready.png" || echo "at-${shot}s.png" )
  if grep -i "^$name" "$OUT/text.txt" | grep -qi "quota"; then
    echo "PASS  $name is readable (found the quota card's own title)"
  else
    echo "FAIL  read nothing recognisable from $name — every result about it below is vacuous"
    fail=1
  fi
done

claims=0
for t in $TIMES; do
  for phrase in $FORBIDDEN; do
    if grep -i "^at-${t}s.png" "$OUT/text.txt" | grep -qi "$phrase"; then
      echo "FAIL  at ${t}s the window said \"$phrase\" while the scan was running"
      claims=1; fail=1
    fi
  done
done
(( claims )) || echo "PASS  no emptiness claim at ${TIMES} s"

removed=0
for phrase in $REMOVED; do
  if grep -qi "$phrase" "$OUT/text.txt"; then
    echo "FAIL  the window still says \"$phrase\" — T26 removed it"
    removed=1; fail=1
  fi
done
(( removed )) || echo "PASS  none of the constant copy T26 removed is back"

exit $fail
