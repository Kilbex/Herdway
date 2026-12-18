# Sourced by projects_layout_test.sh and fixture_tests.sh: the work copy outside Desktop/Documents both build in,
# and the lock that keeps one run at a time in it.

# The work copy for the checkout at $1, reused across runs so repeat builds are incremental.
herdway_work_copy() {
  printf '%s/herdway-projects-layout-%s\n' "${TMPDIR:-/tmp}" "$(printf '%s' "$1" | shasum -a 256 | cut -c 1-12)"
}

# Waits for, then holds until this script exits, the lock on work copy $1. Without it a second run rewrote the
# sources and project under the first and shared its DerivedData ("database is locked"), and a full run could build
# the layout test's narrowed project and report its one test passed. A run started by the holder does not wait for
# it (the export below); a lock whose process has gone is taken over.
herdway_lock_work_copy() {
  local lock="$1.lock" holder waiting=""
  [ "${HERDWAY_WORK_LOCK_HELD:-}" = "$1" ] && return 0
  # A symbolic link to the holder's process id: made in one step, and `-n` keeps an existing link from being
  # followed into a folder of that name.
  until ln -sn "$$" "$lock" 2>/dev/null; do
    holder="$(readlink "$lock" 2>/dev/null || true)"
    if [ -n "$holder" ] && ! kill -0 "$holder" 2>/dev/null; then rm -f "$lock"; continue; fi
    [ -n "$waiting" ] || { echo "Waiting for the test run in process ${holder:-?} to finish with $1…" >&2; waiting=1; }
    sleep 5
  done
  export HERDWAY_WORK_LOCK_HELD="$1"
  HERDWAY_WORK_LOCK_PATH="$lock"
  herdway_release_work_lock() {
    [ -n "${HERDWAY_WORK_LOCK_PATH:-}" ] && [ "$(readlink "$HERDWAY_WORK_LOCK_PATH" 2>/dev/null || true)" = "$$" ] && rm -f "$HERDWAY_WORK_LOCK_PATH"
  }
  trap herdway_release_work_lock EXIT
  trap 'herdway_release_work_lock; exit 130' INT
  trap 'herdway_release_work_lock; exit 143' TERM HUP
}
