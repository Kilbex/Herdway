#!/bin/zsh
# Usage: tools/first_screen_check.sh [-a APP_PATH] [-n LAUNCHES] [-o OUT_DIR]
#
# Asserts the half of `docs/PRIORITIES-7.md` T33 that the body order cannot: that the verdict strip is on the
# glass — inside the top 300 points of the viewport — when the window appears, on every launch, with the
# window *key*. One launch in three opened ≈600 pt down with the window key, because a key window hands
# initial focus to its first focusable view and the ScrollView scrolls to reveal it. Reading the code proves
# only that the strip is first in the body; this photographs the window and reads the top of it back.
#
# Each launch: open with a ready file, wait for `ready`, activate Herdway so the window is key, capture, OCR
# the top 300 points (600 px at 2×) and look for the opening words of a verdict headline. Requires Screen
# Recording permission for the terminal, as `tools/shot.sh` does.
set -u
APP="${HERDWAY_APP:-build/DerivedData/Build/Products/Debug/Herdway.app}"
source "${0:A:h}/script_instance.sh"
N=5
OUT="${TMPDIR:-/tmp}/herdway-first-screen"
while [ $# -gt 0 ]; do
  case "$1" in
    -a|--app) APP="$2"; shift 2 ;;
    -n|--launches) N="$2"; shift 2 ;;
    -o|--out) OUT="$2"; shift 2 ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -d "$APP" ] || { echo "no app at $APP" >&2; exit 2 }
HERE=$(dirname "$0")
mkdir -p "$OUT"; rm -f "$OUT"/*.png(N) "$OUT"/*.txt(N)

# The live conclusions lead; the longer measured sentences are one disclosure away.
OPENERS=("Setup overhead" "model.s own thinking" "Your own commands" "No model time" "Nothing to judge yet" "Your setup" "Startup context" "Each session starts" "cache reads")
# What the scrolled capture showed at its top instead: the bottom of the quota card.
SCROLLED=("Session breakdown" "Cached .* ago" "Resets in")

fail=0
for i in $(seq 1 $N); do
  READY="$OUT/ready-$i"; rm -f "$READY"
  start_herdway_instance foreground -ApplePersistenceIgnoreState YES -herdway.launchSection overview -herdway.readyFile "$READY" -herdway.windowSize 1440x900 || exit 1
  for _ in $(seq 1 240); do grep -q '^ready ' "$READY" 2>/dev/null && break; sleep 0.5; done
  swift -e 'import AppKit; NSRunningApplication(processIdentifier: Int32(CommandLine.arguments[1])!)?.activate()' "$HERDWAY_INSTANCE_PID" >/dev/null
  sleep 1.2
  WID=$(swift "$HERE/window_id.swift" "$HERDWAY_INSTANCE_PID" 2>/dev/null | head -1)
  [ -n "$WID" ] || { echo "FAIL  launch $i: no Herdway window"; fail=1; continue }
  screencapture -x -o -l "$WID" "$OUT/launch-$i.png"
  stop_herdway_instance
  [ -s "$OUT/launch-$i.png" ] || { echo "FAIL  launch $i: no capture — is Screen Recording granted?"; fail=1; continue }
  swift "$HERE/ocr.swift" --top 600 "$OUT/launch-$i.png" > "$OUT/top-$i.txt" 2>/dev/null
  if [ ! -s "$OUT/top-$i.txt" ]; then echo "FAIL  launch $i: read nothing from the top of the window"; fail=1; continue; fi
  found=0
  for o in $OPENERS; do grep -qiE "$o" "$OUT/top-$i.txt" && found=1; done
  if (( found )); then
    echo "PASS  launch $i: a verdict headline is in the top 300 pt"
  else
    why=""
    for s in $SCROLLED; do grep -qiE "$s" "$OUT/top-$i.txt" && why=" — the top of the window reads \"$s\": scrolled"; done
    echo "FAIL  launch $i: no verdict headline in the top 300 pt$why"
    fail=1
  fi
done
exit $fail
