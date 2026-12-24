#!/bin/zsh
# Usage: tools/timeline_probe.sh APP PERSONA SESSION_ID RUNS OUT_DIR
# Measures the app's own selection-to-build-completion stamp on one fixed, synthetic home.
# The stamp precedes the chart's draw; use a window capture to verify that separately.
# Stops only the processes it starts. The caller creates the persona and controls its transcript sizes.
# Since T79 a timeline is kept on disk in the persona's own Application Support, so the first run of a build is a
# first open and the later runs reopen; each ready file's `timeline` line ends with where the timeline came from
# (`built (…)`, `disk`, `unchanged`, `memory`). Delete <persona>/Library/Application Support/Herdway/Cache/timelines
# between runs to time first opens only.
set -euo pipefail

APP="${1:?app path required}"
PERSONA="${2:?synthetic home required}"
SESSION="${3:?session id required}"
RUNS="${4:?run count required}"
OUT="${5:?output directory required}"
[[ "$RUNS" == <1-> ]] || { print -u2 "RUNS must be a positive integer"; exit 2; }
[[ -d "$APP" && -d "$PERSONA" ]] || { print -u2 "app or persona is missing"; exit 2; }
APP="$(cd "$APP" && pwd -P)"
EXE="$APP/Contents/MacOS/Herdway"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd -P)"
PREFS_HEX=$(printf '%s' '{"showMenuBarExtra":false,"showMenuBarQuota":false,"autoBenchStdio":false,"firstLaunchDone":true,"notifyQuota":false}' | xxd -p | tr -d '\n')
PIDS=()

stop_ours() {
  setopt localoptions noerrexit
  local pid cmd i
  for pid in $PIDS; do
    kill -0 "$pid" 2>/dev/null || continue
    cmd="$(ps -o comm= -p "$pid" 2>/dev/null)" || continue
    [[ "$cmd" == "$EXE" ]] || continue
    kill -TERM "$pid" 2>/dev/null || true
    for i in {1..50}; do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$pid" 2>/dev/null && [[ "$(ps -o comm= -p "$pid" 2>/dev/null || true)" == "$EXE" ]]; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done
}
trap stop_ours EXIT
trap 'stop_ours; exit 130' INT TERM

TIMES="$OUT/times-$SESSION.txt"
: > "$TIMES"
for run in $(seq 1 "$RUNS"); do
  READY="$OUT/ready-$SESSION-$run.txt"
  rm -f "$READY"
  open -g -n "$APP" --env CFFIXED_USER_HOME="$PERSONA" --env HOME="$PERSONA" --args \
    -ApplePersistenceIgnoreState YES -herdway.background YES -herdway.launchSection sessions \
    -herdway.launchSession "$SESSION" -herdway.readyFile "$READY" -herdway.windowSize 1100x760 \
    -herdway.preferences.v1 "<$PREFS_HEX>"
  pid=""
  measured=""
  for i in {1..120}; do
    if [[ -f "$READY" ]]; then
      [[ -n "$pid" ]] || pid="$(awk '/^pid /{print $2; exit}' "$READY")"
      measured="$(awk '/^timeline /{print $2; exit}' "$READY")"
      [[ -n "$measured" ]] && break
    fi
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 0.25
  done
  [[ -n "$pid" ]] && PIDS+=("$pid")
  if [[ -z "$measured" ]]; then
    print -u2 "run $run: no timeline stamp (pid ${pid:-none}); see $READY"
    exit 1
  fi
  print -r -- "$measured" >> "$TIMES"
  print -r -- "run $run: $measured s"
  stop_ours
  PIDS=()
done

SORTED="$OUT/sorted-$SESSION.txt"
sort -n "$TIMES" > "$SORTED"
rank=$(( (95 * RUNS + 99) / 100 ))
p95="$(sed -n "${rank}p" "$SORTED")"
maximum="$(tail -n 1 "$SORTED")"
print -r -- "session $SESSION · $RUNS runs · nearest-rank p95 $p95 s · max $maximum s"
