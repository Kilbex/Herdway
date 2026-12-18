#!/usr/bin/env python3
"""Read-only, counts-only seven-day file-reader verification from Herdway's index.

Run before and after an agent reader change. A version must not be marked verified
for edits if edits_unread is true. No paths, prompts, replies or file contents print.
"""
import argparse
import datetime
import json
from pathlib import Path

APPLE_EPOCH = 978307200
AGENTS = ("claude", "codex", "cursor", "antigravity")
ORDINARY = {"claudeTerminal", "claudeDesktop", "codexTerminal", "codexDesktop",
            "antigravityCLI", "antigravityApp", "antigravityIDE"}


def coverage(records, now):
    result = {agent: dict(sessions=0, sessions_with_changed_files=0,
                         substantial_sessions=0, substantial_sessions_with_changed_files=0,
                         unverified_tools=set()) for agent in AGENTS}
    seen = set()
    for row in records:
        agent = row.get("agent")
        identity = (agent, row.get("sessionId"))
        if identity in seen:
            continue
        seen.add(identity)
        if agent not in result or row.get("isSubagent") or row.get("parentSessionId") is not None:
            continue
        if row.get("hostSurface") not in ORDINARY and agent != "cursor":
            continue
        ended = row.get("endedAt")
        if not isinstance(ended, (int, float)) or not now - 7 * 86400 <= ended + APPLE_EPOCH <= now:
            continue
        changed = any(any(t.get(k, 0) > 0 for k in ("edits", "creates", "deletes", "moves"))
                      for t in (row.get("fileEdits") or {}).values())
        changed |= row.get("fileEditsBeyondCap", 0) > 0 or row.get("fileEditsUnplaced", 0) > 0
        value = result[agent]
        value["sessions"] += 1
        value["sessions_with_changed_files"] += int(changed)
        if sum(max(0, n) for n in (row.get("toolCalls") or {}).values()) >= 20:
            value["substantial_sessions"] += 1
            value["substantial_sessions_with_changed_files"] += int(changed)
        value["unverified_tools"].update(row.get("unverifiedFileTools") or [])
    for value in result.values():
        value["unverified_tools"] = sorted(value["unverified_tools"])
        value["edits_unread"] = value["substantial_sessions"] >= 10 and value["substantial_sessions_with_changed_files"] == 0
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache", type=Path, default=Path.home() / "Library/Application Support/Herdway/Cache/sessions-v19.json")
    args = parser.parse_args()
    now = datetime.datetime.now(datetime.timezone.utc)
    cache = json.loads(args.cache.read_text())
    print(json.dumps(dict(observed_at=now.isoformat(), built_by=cache.get("builtBy"),
                          agents=coverage(cache.get("sessions", []), now.timestamp())), indent=2))


if __name__ == "__main__":
    main()
