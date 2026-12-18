#!/bin/zsh
# Photographs every section of Herdway against the synthetic "showcase" persona, in light and dark.
#
#   tools/showcase_shots.sh                                   # the Debug build in build/DerivedData, into build/showcase
#   tools/showcase_shots.sh path/to/Herdway.app out/dir        # any build, anywhere
#   MODE=app tools/showcase_shots.sh …                        # the app's own renderer instead of a window capture
#   DESTINATIONS="overview doctor" APPEARANCES=dark tools/showcase_shots.sh …   # a subset
#
# What it does, in order:
#   1. Rebuilds the persona (tools/showcase_persona.py) so every date in it is relative to now: the quota readings
#      were "fetched a few minutes ago" and the newest sessions ended within the hour. KEEP_PERSONA=1 skips this.
#   2. Starts stand-in `claude` processes (a renamed /bin/sleep, detached from this shell, with two stand-in MCP
#      children) and writes the session files Claude Code keeps for running sessions, so Live Runtime and the
#      Overview's "Live now" have the persona's own live sessions. LIVE=0 skips this.
#   3. Launches the app once per destination and appearance, in the background (`open -g`, `-herdway.background`,
#      so nobody's keyboard focus moves), with CFFIXED_USER_HOME and HOME pointing at the persona, the automatic MCP
#      bench, quota notifications and the menu bar quota switched off through the argument domain, waits for the
#      ready file, and captures.
#   4. Quits every process it started, and only those: Herdway instances launched from APP (by pid, from each
#      ready file, and a final sweep by executable path) and the stand-ins. An installed /Applications copy that
#      someone has open is never touched.
#
# MODE=window (default) photographs the window the window server composited (`screencapture -l <window id>`),
# which is the only way to get the sidebar's material into the picture; it needs Screen Recording permission for
# whatever runs this script, and a logged-in session. The window is in the background, so its controls draw in
# their inactive state. MODE=app uses `-herdway.screenshot`, which works anywhere but renders the sidebar empty.
#
# Beside each PNG: <name>.ready (the app's own milestones, finding list and verdict topics). The first overview
# launch also writes diagnostic-report.txt. Known limit: Live Runtime lists every agent process on this Mac, so a
# capture taken while you run Claude Code or Codex yourself shows your processes beside the persona's stand-ins.
set -u
zmodload zsh/datetime

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/build/DerivedData/Build/Products/Debug/Herdway.app}"
OUT="${2:-$ROOT/build/showcase}"
PERSONA="${PERSONA:-$HOME/Library/Caches/HerdwayPersonas/showcase}"
MODE="${MODE:-window}"
APPEARANCES=(${=APPEARANCES-light dark})
DESTINATIONS=(${=DESTINATIONS-overview doctor projects sessions runtime inventory subagents mcp rules hooks plugins agents switches})
EXTRAS=(${=EXTRAS-timeline palette})
SIZE="${SIZE:-1440x900}"
TIMELINE_SESSION="${TIMELINE_SESSION:-largest}"
SETTLE="${SETTLE:-1.5}"
READY_TIMEOUT="${READY_TIMEOUT:-180}"
PYTHON="${PYTHON:-python3}"

[[ -d "$APP" ]] || { echo "no app at $APP (build it first, or pass one)" >&2; exit 1; }
[[ "$MODE" == window || "$MODE" == app ]] || { echo "MODE must be window or app" >&2; exit 2; }
APP="$(cd "$APP" && pwd -P)"
EXE="$APP/Contents/MacOS/Herdway"
[[ -x "$EXE" ]] || { echo "no executable at $EXE" >&2; exit 1; }
case "$APP" in
  /Applications/*) echo "refusing to drive $APP: point this at a build, not the installed copy" >&2; exit 1 ;;
esac
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/herdway-showcase.XXXXXX")"
STANDINS=()

# ---- helpers ------------------------------------------------------------------------------------------------------

log() { print -r -- "$(strftime '%H:%M:%S' $EPOCHSECONDS)  $*"; }

stop_pid() {   # stop_pid <pid>: TERM, wait up to 5 s, then KILL — only if it is still one of ours
  local pid="$1"
  [[ -n "$pid" ]] || return 0
  kill -0 "$pid" 2>/dev/null || return 0
  local cmd; cmd="$(ps -o comm= -p "$pid" 2>/dev/null)"
  [[ "$cmd" == "$EXE" || "$cmd" == */sleep || "$cmd" == sleep || "$cmd" == claude* || "$cmd" == npx* || "$cmd" == uvx* ]] || { log "not stopping pid $pid ($cmd): not ours"; return 0; }
  kill -TERM "$pid" 2>/dev/null
  for _ in {1..50}; do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.1; done
  kill -KILL "$pid" 2>/dev/null
}

cleanup() {
  # Children before parents: a stand-in MCP server whose `claude` has gone is re-parented to launchd, which is
  # exactly what Herdway's orphan finding looks for — including in a copy of Herdway someone else has open.
  for pid in $STANDINS; do pkill -TERM -P "$pid" 2>/dev/null; done
  sleep 0.2
  for pid in $STANDINS; do stop_pid "$pid"; done
  for pid in $(pgrep -f "^$EXE" 2>/dev/null); do stop_pid "$pid"; done
  rm -rf "$PERSONA/.claude/sessions" "$WORK"
}
trap cleanup EXIT INT TERM

# The window-id helper, compiled once: `swift file.swift` recompiles on every call.
WINDOW_ID="$WORK/window_id"
if [[ "$MODE" == window ]]; then
  swiftc -O -o "$WINDOW_ID" "$ROOT/tools/window_id.swift" 2>/dev/null || WINDOW_ID=""
fi
window_of() {   # window_of <pid>: the main window's number, or nothing
  if [[ -n "$WINDOW_ID" ]]; then "$WINDOW_ID" "$1" | head -1; else swift "$ROOT/tools/window_id.swift" "$1" 2>/dev/null | head -1; fi
}

# Automatic bench off (it would start the persona's MCP servers), quota notices off, the menu bar item without its
# quota text, the welcome already answered. The argument domain is read and never written.
PREFS_HEX=$(printf '%s' '{"showMenuBarExtra":false,"showMenuBarQuota":false,"autoBenchStdio":false,"firstLaunchDone":true,"notifyQuota":false}' | xxd -p | tr -d '\n')

# ---- 1. the persona -----------------------------------------------------------------------------------------------

if [[ "${KEEP_PERSONA:-0}" != 1 || ! -f "$PERSONA/.showcase-persona.json" ]]; then
  "$PYTHON" "$ROOT/tools/showcase_persona.py" --home "$PERSONA" || { echo "persona generation failed" >&2; exit 1; }
fi

# ---- 2. stand-in live sessions ------------------------------------------------------------------------------------

if [[ "${LIVE:-1}" == 1 ]]; then
  # Each stand-in forks its "MCP servers" first and then becomes `claude` (exec keeps the pid, so the children's
  # parent is the stand-in), all inside a subshell that exits at once — re-parenting the stand-in to launchd, so
  # it is a root of its own and not a child of whatever runs this script. Every process ends by itself after
  # 20 minutes if this script is interrupted; the children end ten seconds before their parent.
  start_standin() {   # start_standin <mcp argv0>...
    local pidfile="$WORK/standin.$RANDOM"
    (
      (
        for child in "$@"; do (exec -a "$child" /bin/sleep 1190) </dev/null >/dev/null 2>&1 & done
        exec -a claude /bin/sleep 1200
      ) </dev/null >/dev/null 2>&1 &
      print -r -- $! > "$pidfile"
    )
    sleep 0.3
    cat "$pidfile"
  }
  STANDINS+=("$(start_standin "npx -y @upstash/context7-mcp" "npx @playwright/mcp@latest --headless")")
  STANDINS+=("$(start_standin "uvx postgres-mcp --access-mode=restricted")")
  sleep 1
  "$PYTHON" "$ROOT/tools/showcase_persona.py" --home "$PERSONA" --live $STANDINS || { echo "live stand-in setup failed" >&2; exit 1; }
  log "stand-in claude processes: $STANDINS"
fi

# ---- 3. captures --------------------------------------------------------------------------------------------------

typeset -i failures=0 launches=0
REPORT_WRITTEN=0

capture() {   # capture <name> <appearance> <section> [extra -herdway args...]
  local name="$1" appearance="$2" section="$3"; shift 3
  local png="$OUT/$name.png" ready="$OUT/$name.ready"
  rm -f "$png" "$ready"
  local args=(-ApplePersistenceIgnoreState YES -herdway.background YES -herdway.launchSection "$section"
              -herdway.appearance "$appearance" -herdway.readyFile "$ready" -herdway.windowSize "$SIZE"
              -herdway.preferences.v1 "<$PREFS_HEX>" "$@")
  [[ "$MODE" == app ]] && args+=(-herdway.screenshot "$png")
  if (( REPORT_WRITTEN == 0 )); then args+=(-herdway.diagnosticReport "$OUT/diagnostic-report.txt"); REPORT_WRITTEN=1; fi
  launches+=1
  open -g -n "$APP" --env CFFIXED_USER_HOME="$PERSONA" --env HOME="$PERSONA" --args "${args[@]}" || { log "$name: open failed"; failures+=1; return; }
  local waited=0 timed_out=0
  while ! grep -q '^ready ' "$ready" 2>/dev/null; do
    sleep 0.25; waited=$(( waited + 1 ))
    if (( waited > READY_TIMEOUT * 4 )); then log "$name: no ready line after ${READY_TIMEOUT}s"; failures+=1; timed_out=1; break; fi
  done
  local pid; pid="$(awk '/^pid /{print $2; exit}' "$ready" 2>/dev/null)"
  if (( timed_out )); then
    if [[ -n "$pid" ]]; then
      stop_pid "$pid"
    else
      for p in $(pgrep -f "^$EXE" 2>/dev/null); do stop_pid "$p"; done
    fi
    return
  fi
  if [[ " $* " == *" -herdway.launchSession "* ]]; then
    # The timeline pane builds after the row is selected, which is after `ready`; it stamps a `timeline` line.
    for _ in {1..60}; do grep -q '^timeline ' "$ready" 2>/dev/null && break; sleep 0.25; done
  fi
  if [[ "$MODE" == window ]]; then
    sleep "$SETTLE"
    local wid; wid="$(window_of "$pid")"
    if [[ -n "$wid" ]]; then
      screencapture -x -o -l "$wid" "$png" || { log "$name: screencapture failed (Screen Recording permission?)"; failures+=1; }
    else
      log "$name: no window for pid $pid"; failures+=1
    fi
    stop_pid "$pid"
  else
    for _ in {1..80}; do [[ -f "$png" ]] && ([[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null) && break; sleep 0.25; done
    [[ -f "$png" ]] || { log "$name: the app wrote no screenshot"; failures+=1; }
    stop_pid "$pid"   # screenshot mode quits by itself; this only catches one that did not
  fi
  [[ -s "$png" ]] && log "$name  $(sips -g pixelWidth -g pixelHeight "$png" 2>/dev/null | awk '/pixel/{printf "%s ", $2}')  $(grep -c '^  finding ' "$ready" 2>/dev/null || true) findings  $(awk '/^scan-end /{print $3}' "$ready")"
}

for appearance in $APPEARANCES; do
  for dest in $DESTINATIONS; do
    capture "$dest-$appearance" "$appearance" "$dest"
  done
  for extra in $EXTRAS; do
    case "$extra" in
      timeline) capture "sessions-timeline-$appearance" "$appearance" sessions -herdway.launchSession "$TIMELINE_SESSION" ;;
      palette)  capture "palette-$appearance" "$appearance" overview -herdway.palette "" ;;
      *) log "unknown extra: $extra" ;;
    esac
  done
done

# ---- 4. nothing of ours may outlive the run -----------------------------------------------------------------------

cleanup
trap - EXIT INT TERM
leftover="$(pgrep -fl "^$EXE" 2>/dev/null)"
if [[ -n "$leftover" ]]; then log "still running from $APP:"; print -r -- "$leftover"; failures+=1; fi
print
log "$launches launches, $failures problem(s); captures in $OUT"
(( failures == 0 ))
