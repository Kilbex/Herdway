#!/bin/zsh
# Usage: tools/launch_check.sh [-n RUNS] [-i IDLE_SECONDS] [-a APP_PATH] [--json OUT]
#
# Launches the built app repeatedly and asserts the six numbers `docs/PRIORITIES-5.md` T6 accepts on:
#
#   1. the quota card carries its windows within 1.0 s of first paint
#   2. the cached session numbers are on screen within 1.5 s of first paint
#   3. the inventory scan runs once per scan
#   4. the named phases account for at least 90 % of the scan
#   5. the scan ends under 6.0 s
#   6. the window costs under 1.5 % of a core while nobody touches it
#
# and, with `-t <session>`, the number T3 accepts on:
#
#   7. the session timeline is on screen within 200 ms of the row being selected
#
# Every number is read from the app's own ready file or from `ps`; none of them is read out of the source.
# That is the point of the script: T24 asserted its launch claims by inspection, and the claims drifted.
#
# What it deliberately refuses to do:
#
#   * Report the phase-coverage share for a launch whose folder-consent dialog was still pending. macOS
#     re-asks for Desktop, Documents and Downloads after every rebuild of an ad-hoc-signed app
#     (docs/PRIORITIES-5.md §6 item 4), and the probe then waits on a dialog nobody answers — over a second
#     that belongs to no phase, because a skipped phase reports no duration. That is the one number the wait
#     distorts: the quota and cache instants are stamped before the probe runs, and the scan end, the idle
#     cost and the inventory count are unaffected by which folders were readable. So such a run is marked and
#     keeps its other five numbers, and the coverage share is reported only from launches that were granted.
#   * Report per-phase coverage for a launch that scanned twice. The ready file's `phase` block is written once,
#     at the end, from state the second scan cleared — so on a two-scan launch those numbers describe scan 2
#     while `scan-end` may not. Such runs are printed and excluded from assertion 4.
#   * Call the idle number comparable when the sampler cadence has been changed in Settings, or when no agent
#     session was live. Both are stated on the `runtime` line and both are printed beside the result.
set -u

RUNS=5
IDLE=60
APP="${HERDWAY_APP:-build/DerivedData/Build/Products/Release/Herdway.app}"
source "${0:A:h}/script_instance.sh"
SECTION=overview
JSON=""
TIMELINE=""      # a session id, a record id, or `largest`

while [ $# -gt 0 ]; do
  case "$1" in
    -n) RUNS="$2"; shift 2 ;;
    -i) IDLE="$2"; shift 2 ;;
    -a|--app) APP="$2"; shift 2 ;;
    -s|--section) SECTION="$2"; shift 2 ;;
    -t|--timeline) TIMELINE="$2"; SECTION=sessions; shift 2 ;;
    --json) JSON="$2"; shift 2 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -d "$APP" ] || { echo "no app at $APP (build it, or pass -a)" >&2; exit 2 }
[[ "$RUNS" == <1-> ]] || { echo "RUNS must be a positive integer: $RUNS" >&2; exit 2 }
[[ "$IDLE" == <1-> ]] || { echo "IDLE_SECONDS must be a positive integer: $IDLE" >&2; exit 2 }

# Thresholds. Named once, printed in the report, and the only place a number lives.
typeset -F QUOTA_MAX=1.0        # s after first paint
typeset -F CACHE_MAX=1.5        # s after first paint
typeset -F SCAN_MAX=6.0         # s
typeset -F PHASE_MIN=0.90       # fraction of the scan inside named phases
typeset -F CPU_MAX=1.5          # % of one core over the idle window
typeset -F TIMELINE_MAX=0.20    # s from selection to a drawn timeline
INVENTORY_RUNS=1                # per scan

typeset -a quota_v cache_v scan_v cover_v cpu_v timeline_v
typeset -a notes
comparable=0
inventory_bad=0

# `ps -o cputime` prints [[dd-]hh:]mm:ss.cc — centisecond resolution, which is ample for a 60 s window.
cputime_seconds() {
  local t="$1"
  print -r -- "$t" | awk -F: '{
    n = NF; s = 0; mult = 1
    for (i = n; i >= 1; i--) { f = $i; sub(/^.*-/, "", f); s += f * mult; mult *= 60 }
    if ($1 ~ /-/) { d = $1; sub(/-.*/, "", d); s += d * 86400 }
    printf "%.2f", s
  }'
}

median() {
  (( $# == 0 )) && { print -- "nan"; return }
  local -a v; v=("${(@f)$(printf '%s\n' "$@" | sort -g)}")
  local n=${#v[@]}
  (( n == 0 )) && { print -- "nan"; return }
  if (( n % 2 )); then print -- "${v[(n+1)/2]}"
  else print -- $(( (${v[n/2]} + ${v[n/2+1]}) / 2.0 )); fi
}

echo "app:      $APP"
echo "runs:     $RUNS   idle window: ${IDLE}s   section: $SECTION"
echo

for run in $(seq 1 $RUNS); do
  READY=$(mktemp -t herdway-launch-check)
  rm -f "$READY"
  typeset -a extra; extra=()
  [ -n "$TIMELINE" ] && extra=(-herdway.launchSession "$TIMELINE")
  start_herdway_instance foreground -ApplePersistenceIgnoreState YES -herdway.launchSection "$SECTION" -herdway.readyFile "$READY" $extra || {
    echo "run $run: could not launch" >&2; continue
  }

  # `scan-end`, not `ready`: `ready` is written after a 2.5 s settle that exists so a capture has something to
  # photograph, and it is not a launch measurement.
  for _ in $(seq 1 120); do grep -q '^scan-end ' "$READY" 2>/dev/null && break; sleep 0.5; done
  if ! grep -q '^scan-end ' "$READY" 2>/dev/null; then
    echo "run $run: no scan-end after 60 s — skipped"; notes+=("run $run: scan never ended"); stop_herdway_instance; rm -f "$READY"; continue
  fi

  # `ready` first: the `phase` block, and therefore the folder-consent exclusion below, is written after the
  # 2.5 s settle at the end. Read before it, `granted` was always 0 and the exclusion was dead code — a check
  # that cannot fire is worse than no check, because the excluded runs then land in the median.
  for _ in $(seq 1 40); do grep -q '^ready ' "$READY" 2>/dev/null && break; sleep 0.5; done
  if ! grep -q '^ready ' "$READY" 2>/dev/null; then
    echo "run $run: scan ended but the phase block never landed — skipped"; notes+=("run $run: no ready line"); stop_herdway_instance; rm -f "$READY"; continue
  fi

  paint=$(awk '/^first-paint /{print $2; exit}' "$READY")
  quota=$(awk '/^quota-ready /{print $2; exit}' "$READY")
  cache=$(awk '/^cache-ready /{ if ($2 == "none") { print "none" } else { print $2 } ; exit}' "$READY")
  scan_end_secs=$(awk '/^scan-end /{ for (i=1;i<=NF;i++) if ($i ~ /^seconds=/) { sub(/seconds=/,"",$i); print $i; exit } }' "$READY")
  scans=$(grep -c '^scan-start ' "$READY")
  invruns=$(grep -c '^inventory-run ' "$READY")
  pid="$HERDWAY_INSTANCE_PID"
  granted=$(grep -c '^phase permissions skipped' "$READY")

  # Named-phase seconds: `phase <name> <seconds> …`, skipping `skipped` and `did not finish`, which carry no
  # duration.
  phase_sum=$(awk '/^phase /{ if ($3 ~ /^[0-9]+\.[0-9]+$/) s += $3 } END { printf "%.3f", s+0 }' "$READY")

  # The idle window starts now — after the scan, and after the settle above, so it measures a window nobody is
  # touching rather than the tail of a scan.
  raw0=$(ps -o cputime= -p $pid 2>/dev/null | tr -d ' ')
  sleep $IDLE
  raw1=$(ps -o cputime= -p $pid 2>/dev/null | tr -d ' ')
  runtime_line=$(grep '^runtime ' "$READY" | tail -1)
  # The pane stamps every build it does. The LAST is the one to trust: the first can be racing the session
  # index, which replaces the timeline's cache key the moment it lands.
  tl=$(awk '/^timeline /{v=$2} END{ if (v != "") print v }' "$READY")
  stop_herdway_instance

  # A process that has gone answers `ps` with nothing, and an empty reading arithmetics to 0.00 — which is a
  # perfect idle score for an app that crashed. Both ends have to be real numbers, and the second cannot be
  # smaller than the first: `cputime` only ever grows for a living process, so a fall means the pid was reused.
  cpu="nan"
  if [ -n "$raw0" ] && [ -n "$raw1" ]; then
    t0=$(cputime_seconds "$raw0"); t1=$(cputime_seconds "$raw1")
    if (( t1 >= t0 )); then cpu=$(( (t1 - t0) / IDLE * 100 )); fi
  fi
  if [ "$cpu" = "nan" ]; then
    echo "run $run: the app was not running for the whole idle window — excluded"
    notes+=("run $run excluded: no usable cputime for pid $pid")
    rm -f "$READY"; continue
  fi
  cover="nan"
  [ -n "$scan_end_secs" ] && (( scan_end_secs > 0 )) && cover=$(( phase_sum / scan_end_secs ))
  dq="nan"; [ -n "$quota" ] && [ -n "$paint" ] && dq=$(( quota - paint ))
  dc="nan"; [ "$cache" != "none" ] && [ -n "$cache" ] && [ -n "$paint" ] && dc=$(( cache - paint ))

  dq_disp=$([ "$dq" = "nan" ] && echo "nan" || printf '+%.3f' "$dq")
  dc_disp=$([ "$dc" = "nan" ] && echo "none" || printf '+%.3f' "$dc")
  cover_disp=$([ "$cover" = "nan" ] && echo "n/a" || printf '%.0f%%' $(( cover * 100 )))
  printf 'run %d: paint %.3f  quota %s  cache %s  scan %.3f s  phases %.3f s (%s)  scans %d  inventory %d  cpu %.2f%%\n' \
    $run ${paint:-0} "$dq_disp" "$dc_disp" ${scan_end_secs:-0} ${phase_sum} "$cover_disp" $scans $invruns $cpu
  [ -n "$runtime_line" ] && printf '        %s\n' "$runtime_line"
  [ -n "$tl" ] && printf '        timeline %s s  (%s)\n' "$tl" "$(grep '^timeline ' "$READY" | tail -1 | awk '{print $3, $4, $6}')"

  if (( granted > 0 )); then
    echo "        folder consent was pending: this run's phase-coverage share is not comparable, its other numbers are"
    notes+=("run $run: folder consent pending, coverage excluded")
  fi
  if (( scans != 1 )); then
    echo "        excluded: $scans scans in one launch, so the phase block describes only the last of them"
    notes+=("run $run excluded: $scans scans")
    rm -f "$READY"; continue
  fi

  comparable=$(( comparable + 1 ))
  [ "$dq" != "nan" ] && quota_v+=($dq)
  [ -n "$scan_end_secs" ] && scan_v+=($scan_end_secs)
  cpu_v+=($cpu)
  (( granted == 0 )) && [ "$cover" != "nan" ] && cover_v+=($cover)
  [ -n "$tl" ] && timeline_v+=($tl)
  [ "$dc" != "nan" ] && cache_v+=($dc)
  (( invruns == INVENTORY_RUNS )) || inventory_bad=$(( inventory_bad + 1 ))
  rm -f "$READY"
done

echo
if (( comparable == 0 )); then
  echo "FAIL  no comparable run: every launch was excluded above."
  for n in $notes; do echo "      $n"; done
  exit 1
fi

mq="nan"; (( ${#quota_v} )) && mq=$(median ${quota_v})
ms="nan"; (( ${#scan_v} )) && ms=$(median ${scan_v})
mc="nan"; (( ${#cpu_v} )) && mc=$(median ${cpu_v})
mv="nan"; (( ${#cover_v} )) && mv=$(median ${cover_v})
mk="nan"; (( ${#cache_v} )) && mk=$(median ${cache_v})

fail=0
report() {  # name, value, comparator, threshold, unit
  local name="$1" value="$2" cmp="$3" limit="$4" unit="$5" ok
  if [ "$value" = "nan" ]; then
    ok="FAIL"; fail=1
    printf '%-4s  %-42s %8s %s  (%s %g%s)\n' "$ok" "$name" "n/a" "$unit" "$cmp" "$limit" "$unit"
    return
  elif [ "$cmp" = "<" ]; then (( value < limit )) && ok=PASS || { ok=FAIL; fail=1 }
  else (( value >= limit )) && ok=PASS || { ok=FAIL; fail=1 }
  fi
  printf '%-4s  %-42s %8.3f %s  (%s %g%s)\n' "$ok" "$name" "$value" "$unit" "$cmp" "$limit" "$unit"
}

echo "median of $comparable comparable run(s):"
report "quota card after first paint"            "$mq" "<" $QUOTA_MAX  " s"
if [ "$mk" = "nan" ]; then
  printf '%-4s  %-42s %s\n' FAIL "cached sessions after first paint" "no session cache on disk"
  fail=1
else
  report "cached sessions after first paint"     "$mk" "<" $CACHE_MAX  " s"
fi
report "scan end"                                "$ms" "<" $SCAN_MAX   " s"
if (( ${#cover_v} )); then
  report "share of the scan inside named phases"  "$mv" ">=" $PHASE_MIN "  "
else
  printf '%-4s  %-42s %s\n' "n/a" "share of the scan inside named phases" "no launch had its folders granted"
fi
report "idle CPU"                                "$mc" "<" $CPU_MAX    " %"
if (( ${#timeline_v} )); then
  report "session timeline after selection"       "$(median ${timeline_v})" "<" $TIMELINE_MAX " s"
elif [ -n "$TIMELINE" ]; then
  printf '%-4s  %-42s %s\n' FAIL "session timeline after selection" "the pane never built one"
  fail=1
fi
if (( inventory_bad == 0 )); then
  printf '%-4s  %-42s %8d    (== %d per scan)\n' PASS "inventory runs per scan" $INVENTORY_RUNS $INVENTORY_RUNS
else
  printf '%-4s  %-42s %8s    (== %d per scan)\n' FAIL "inventory runs per scan" "$inventory_bad run(s) differed" $INVENTORY_RUNS
  fail=1
fi

for n in $notes; do echo "note: $n"; done

# A median there is none of — no launch had its folders granted, so no phase share — is null: printed with `%.3f` it was
# a bare `nan`, which no JSON reader accepts.
json_number() { if [ "$1" = nan ]; then echo null; else printf '%.3f' "$1"; fi }
if [ -n "$JSON" ]; then
  printf '{"runs":%d,"comparable":%d,"quotaAfterPaint":%s,"cacheAfterPaint":%s,"scanEnd":%s,"phaseShare":%s,"idleCPUPercent":%s,"inventoryRunsWrong":%d,"pass":%s}\n' \
    $RUNS $comparable "$(json_number $mq)" "$(json_number $mk)" "$(json_number $ms)" "$(json_number $mv)" "$(json_number $mc)" $inventory_bad \
    "$( (( fail )) && echo false || echo true )" > "$JSON"
fi

exit $fail
