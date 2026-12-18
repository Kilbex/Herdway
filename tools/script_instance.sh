# Sourced by the zsh UI probes. Only the instance returned by LaunchServices
# belongs to this invocation, even if other copies use the same executable.
HERDWAY_INSTANCE_TOOLS="${0:A:h}"
HERDWAY_INSTANCE_PID=""
start_herdway_instance() {
  stop_herdway_instance
  HERDWAY_INSTANCE_PID=$(swift "$HERDWAY_INSTANCE_TOOLS/launch_instance.swift" "${APP:A}" "$@") &&
    [[ "$HERDWAY_INSTANCE_PID" == <1-> ]]
}
stop_herdway_instance() {
  if [[ -n "$HERDWAY_INSTANCE_PID" && "$(ps -p "$HERDWAY_INSTANCE_PID" -o comm= 2>/dev/null)" == "${APP:A}/Contents/MacOS/Herdway" ]]; then
    kill -TERM "$HERDWAY_INSTANCE_PID" 2>/dev/null || true
  fi
  HERDWAY_INSTANCE_PID=""
}
trap stop_herdway_instance EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
