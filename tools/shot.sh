#!/bin/zsh
# Usage: tools/shot.sh <section> <output.png> [extra -herdway.* args...]
# Launches the built app, waits for the first scan, takes a real window capture, quits the app.
#
# Two things this does that `-herdway.screenshot` cannot, and one it gives up.
#
#   * The sidebar is in the shot. The in-app path draws the view hierarchy with `cacheDisplay`, which renders
#     an `NSVisualEffectView` as nothing — so the selected sidebar row comes out as a black block and the
#     section you are photographing is the one you cannot see you are on. `screencapture -l` photographs the
#     window the window server actually composited, material and all.
#   * It does not take the keyboard. `screencapture -l <id>` captures a window that is not frontmost, so the
#     launch is `open -g` with `-herdway.background`, and whatever you were typing keeps going where it was
#     going. A capture used to activate Herdway and swallow the next keystrokes — once into the ⌘K field.
#
# What it gives up: it needs a logged-in session with a window server, so it cannot run over SSH or in CI.
# `-herdway.screenshot` still can, and remains the right tool where no sidebar is in question.
set -eu
if (( $# < 2 )); then
  echo "Usage: tools/shot.sh <section> <output.png> [extra -herdway.* args...]" >&2
  exit 2
fi
ROOT="$(cd "${0:A:h}/.." && pwd)"
APP="${HERDWAY_APP:-$ROOT/build/DerivedData/Build/Products/Debug/Herdway.app}"
[[ -d "$APP" ]] || { echo "no app at $APP (build it first, or set HERDWAY_APP)" >&2; exit 1; }
source "${0:A:h}/script_instance.sh"
SECTION="$1"; OUT="$2"; shift 2
READY="$(mktemp -t herdway-ready)"
rm -f "$READY"
cleanup_shot() {
  stop_herdway_instance
  rm -f "$READY"
}
trap cleanup_shot EXIT
start_herdway_instance background -ApplePersistenceIgnoreState YES -herdway.background YES \
  -herdway.launchSection "$SECTION" -herdway.readyFile "$READY" "$@"
# The ready file gets a `first-paint` line as soon as the window is up and a `ready` line when the first
# scan has finished; wait for the second.
for i in {1..300}; do grep -q "^ready " "$READY" 2>/dev/null && break; sleep 1; done
[ -f "$READY" ] && cat "$READY"
sleep 1.5
WID=$(swift "${0:A:h}/window_id.swift" "$HERDWAY_INSTANCE_PID" 2>/dev/null | head -1)
if [ -n "$WID" ]; then
  screencapture -x -o -l "$WID" "$OUT"
  echo "captured $OUT (window $WID)"
else
  echo "no window" >&2
  exit 1
fi
