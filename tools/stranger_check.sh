#!/bin/zsh
# Opens Herdway the way someone who did not build it first meets it: against synthetic home folders with nothing
# installed, with a Claude Code newcomer's few sessions, and with Cursor alone.
#
#   tools/stranger_check.sh                      # the Debug build in build/DerivedData
#   tools/stranger_check.sh path/to/Herdway.app   # any other build
#   OUT=/some/folder tools/stranger_check.sh     # where the captures go (default: build/stranger-check)
#
# Each persona is launched in the background (`open -g`, `-herdway.background YES`), so a capture taken while
# someone is typing does not take their keyboard, with `CFFIXED_USER_HOME` and `HOME` pointing at the persona's
# folder: agent folders, Application Support and the crash-report folder are the persona's. Three things are
# still this Mac's and are worth remembering when reading the result: the PATH (so every CLI installed here is
# "installed"), the running processes, and the preferences domain — which is why the automatic bench and the
# menu bar extra are switched off for the run through the argument domain rather than by writing a setting.
#
# The personas live under ~/Library/Caches/HerdwayPersonas, not in a temporary folder: Herdway treats a project
# under /tmp as temporary and skips its forecast, which would hide exactly the screen a newcomer looks at first.
# The Claude persona copies up to three of this Mac's own transcripts from each of two projects, with the
# project paths rewritten; they stay on this Mac.
#
# Writes <persona>-overview.png, <persona>-sessions.png, <persona>.ready and <persona>-report.txt per persona, and
# prints each run's scan line and the report's Doctor line.
set -e
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${1:-$ROOT/build/DerivedData/Build/Products/Debug/Herdway.app}"
OUT="${OUT:-$ROOT/build/stranger-check}"
PERSONAS="$HOME/Library/Caches/HerdwayPersonas"
[[ -d "$APP" ]] || { echo "no app at $APP (build it first, or pass one)" >&2; exit 1; }
mkdir -p "$OUT"

python3 - "$PERSONAS" <<'PY'
import glob, json, os, shutil, sys
root = sys.argv[1]
real = os.path.expanduser("~")

def enc(path):
    return "".join(c if c.isascii() and c.isalnum() else "-" for c in path)

def fresh(name):
    h = os.path.join(root, name)
    shutil.rmtree(h, ignore_errors=True)
    for d in ["Desktop", "Documents", "Downloads", "Library/Application Support"]:
        os.makedirs(os.path.join(h, d), exist_ok=True)
    return h

fresh("empty")

h = fresh("claude")
state_path = os.path.join(real, ".claude.json")
real_state = json.load(open(state_path)) if os.path.exists(state_path) else {}
state = {"numStartups": 14, "hasCompletedOnboarding": True, "projects": {},
         "cachedUsageUtilization": real_state.get("cachedUsageUtilization")}
projects_root = os.path.join(real, ".claude/projects")
# The two real projects with the most small transcripts, whatever this Mac calls them.
candidates = []
for d in glob.glob(os.path.join(projects_root, "*")):
    files = [f for f in glob.glob(os.path.join(d, "*.jsonl")) if 30_000 < os.path.getsize(f) < 3_000_000]
    cwd = None
    for f in files:
        for line in open(f, errors="replace"):
            try:
                cwd = json.loads(line).get("cwd")
            except Exception:
                continue
            if cwd:
                break
        if cwd:
            break
    if cwd and files:
        candidates.append((len(files), cwd, d, sorted(files, key=os.path.getsize)[:3]))
candidates.sort(reverse=True)
targets = [os.path.join(h, "code/app-one"), os.path.join(h, "Documents/app-two")]
for (count, cwd, src, files), fake in zip(candidates[:2], targets):
    os.makedirs(fake, exist_ok=True)
    entry = dict(real_state.get("projects", {}).get(cwd, {}))
    entry["mcpServers"] = {}
    state["projects"][fake] = entry
    dst = os.path.join(h, ".claude/projects", enc(fake))
    os.makedirs(dst, exist_ok=True)
    for f in files:
        with open(f, errors="replace") as i, open(os.path.join(dst, os.path.basename(f)), "w") as o:
            for line in i:
                o.write(line.replace(cwd, fake))
state["mcpServers"] = {"filesystem": {"type": "stdio", "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", h]}}
os.makedirs(os.path.join(h, ".claude"), exist_ok=True)
json.dump(state, open(os.path.join(h, ".claude.json"), "w"), indent=2)
json.dump({"model": "opus"}, open(os.path.join(h, ".claude/settings.json"), "w"), indent=2)
one = targets[0]
os.makedirs(one, exist_ok=True)
open(os.path.join(one, "CLAUDE.md"), "w").write("# app-one\n\n" + "\n".join(f"- Rule {i}: keep changes small and tested." for i in range(1, 60)) + "\n")
json.dump({"mcpServers": {"postgres": {"command": "mcp-server-postgres", "args": ["postgresql://localhost/dev"]}}},
          open(os.path.join(one, ".mcp.json"), "w"), indent=2)
skill = os.path.join(h, ".claude/skills/release-notes")
os.makedirs(skill, exist_ok=True)
open(os.path.join(skill, "SKILL.md"), "w").write("---\nname: release-notes\ndescription: Drafts release notes from the git log since the last tag.\n---\n\nGroup the commits since the last tag by area.\n")

h = fresh("cursor")
os.makedirs(os.path.join(h, ".cursor"), exist_ok=True)
json.dump({"mcpServers": {"github": {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-github"],
                                     "env": {"GITHUB_PERSONAL_ACCESS_TOKEN": "${GITHUB_TOKEN}"}},
                          "linear": {"url": "https://mcp.linear.app/sse"}}},
          open(os.path.join(h, ".cursor/mcp.json"), "w"), indent=2)
PY

# Automatic bench off (it would start the personas' servers) and the menu bar extra off (a second one would sit
# beside the installed copy's), for this run only: the argument domain is read and never written.
PREFS_HEX=$(printf '%s' '{"showMenuBarExtra":false,"autoBenchStdio":false,"firstLaunchDone":true}' | xxd -p | tr -d '\n')

APP="$(cd "$APP" && pwd -P)"
EXE="$APP/Contents/MacOS/Herdway"
stop_timed_out_run() {
  local ready="$1" pid cmd
  [[ -f "$ready" ]] || return 0
  pid="$(awk '/^pid /{print $2; exit}' "$ready" 2>/dev/null || true)"
  [[ -n "$pid" && "$pid" == <1-> ]] || return 0
  cmd="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
  [[ "$cmd" == "$EXE" ]] || return 0
  kill -TERM "$pid" 2>/dev/null || true
}

run() {
  local persona="$1" section="$2" shot="$OUT/$1-$2" extra=("${@:3}")
  rm -f "$shot.png" "$OUT/$persona.ready"
  open -g -n "$APP" --env CFFIXED_USER_HOME="$PERSONAS/$persona" --env HOME="$PERSONAS/$persona" \
    --args -ApplePersistenceIgnoreState YES -herdway.background YES -herdway.launchSection "$section" \
    -herdway.readyFile "$OUT/$persona.ready" -herdway.screenshot "$shot.png" -herdway.windowSize 1440x900 \
    -herdway.preferences.v1 "<$PREFS_HEX>" "${extra[@]}"
  for _ in {1..120}; do [[ -f "$shot.png" ]] && break; sleep 1; done
  if [[ ! -f "$shot.png" ]]; then
    stop_timed_out_run "$OUT/$persona.ready"
    echo "$persona/$section: no capture after 120 s" >&2
    return 1
  fi
}

for persona in empty claude cursor; do
  run "$persona" sessions
  run "$persona" overview -herdway.diagnosticReport "$OUT/$persona-report.txt"
  echo "== $persona"
  (grep -E "^scan-end|^verdict" "$OUT/$persona.ready" || true) | sed 's/^/   /'
  (grep -E "^Doctor" "$OUT/$persona-report.txt" || true) | sed 's/^/   /'
done
echo
echo "captures and reports in $OUT"
