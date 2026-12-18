#!/usr/bin/env python3
"""Read-only Antigravity census. Output is limited to counts and known schema fields."""
import argparse
from collections import Counter
from contextlib import closing
import json
import re
from pathlib import Path
from datetime import datetime, timezone
import sqlite3
import time

SURFACES = {"app": "antigravity", "agy": "antigravity-cli", "ide": "antigravity-ide"}
TABLES = {
    "conversation_summaries": ("conversation_id", "status", "last_modified_time", "app_data_dir", "workspace_uris", "not_fully_idle", "killed", "parent_conversation_id"),
    "steps": ("idx", "step_type", "status", "metadata", "error_details", "step_payload"),
    "gen_metadata": ("idx", "data"),
    "trajectory_metadata_blob": ("id", "data"),
}
CACHE_NAMES = ("quota.json", "usage.json", "quota.db", "usage.db", "quota_cache.json", "usage_cache.json")
PLUGINS = ("plugin.json", ".antigravity-plugin/plugin.json", ".gemini-plugin/plugin.json")


def connect(file):
    # Immutable readers would miss uncheckpointed WAL frames. Only use immutable mode on a checkpointed file.
    journal = Path(str(file) + "-wal")
    active = journal.exists() and journal.stat().st_size > 0
    uri = file.resolve().as_uri() + ("?mode=ro" if active else "?mode=ro&immutable=1")
    return sqlite3.connect(uri, uri=True, timeout=0.02)


def fields(data):
    """Read only the protobuf envelope and explicitly requested submessages."""
    data = memoryview(data or b"")
    pos = 0

    def integer():
        nonlocal pos
        n = 0
        for offset in range(0, 70, 7):
            if pos >= len(data):
                raise ValueError
            value = data[pos]
            pos += 1
            n |= (value & 127) << offset
            if value < 128:
                return n
        raise ValueError

    while pos < len(data):
        key = integer()
        number, wire = key >> 3, key & 7
        if not number:
            raise ValueError
        if wire == 0:
            yield number, integer()
            continue
        size = {1: 8, 5: 4}.get(wire)
        if wire == 2:
            size = integer()
        if size is None or size > len(data) - pos:
            raise ValueError
        value = data[pos:pos + size]
        pos += size
        yield number, value


def tool_category(meta):
    if not meta:
        return None
    for field, call in fields(meta):
        if field == 4 and isinstance(call, memoryview):
            for number, name in fields(call):
                if number == 2 and isinstance(name, memoryview) and len(name) <= 100:
                    value = bytes(name)
                    if value == b"run_command":
                        return "commands"
                    if value in (b"write_to_file", b"replace_file_content", b"multi_replace_file_content", b"apply_patch"):
                        return "edit_tool_calls"
                    if value == b"invoke_subagent":
                        return "subagent_calls"
    return None


def schema(db, table):
    present = {row[1] for row in db.execute("PRAGMA table_info(" + table + ")")}
    return [key for key in TABLES[table] if key in present]


def numeric(message, tag):
    return next((v for k, v in fields(message) if k == tag and isinstance(v, int)), 0)


def nested(message, tag):
    return next((v for k, v in fields(message) if k == tag and isinstance(v, memoryview)), b"")


def timestamp(value):
    if not value:
        return 0
    try:
        value = re.sub(r"(\.[0-9]{6})[0-9]+", r"\1", value)
        date = datetime.fromisoformat(value.replace("Z", "+00:00"))
        return (date if date.tzinfo else date.replace(tzinfo=timezone.utc)).timestamp() if date.year > 1 else 0
    except (ValueError, OverflowError):
        return 0


def record(file, totals, columns):
    with closing(connect(file)) as db:
        available = schema(db, "steps")
        for table in ("steps", "gen_metadata", "trajectory_metadata_blob"):
            columns[table].update(schema(db, table))
        if not {"idx", "step_type", "status", "metadata"}.issubset(available):
            totals["schema_gaps"] += 1
            return False, 0
        prompts, generations = 0, 0
        last = None
        last_step_time = 0
        if "data" in schema(db, "gen_metadata"):
            generations = db.execute("SELECT count(*) FROM gen_metadata").fetchone()[0]
        totals["generation_rows"] += generations
        query = "SELECT step_type, status, CASE WHEN length(metadata) <= 524288 THEN metadata END, CASE WHEN step_type=21 AND length(step_payload) <= 524288 THEN step_payload END FROM steps ORDER BY idx"
        if "step_payload" not in available:
            query = query.replace("CASE WHEN step_type=21 AND length(step_payload) <= 524288 THEN step_payload END", "NULL")
        for kind, status, meta, payload in db.execute(query):
            if kind == 14:
                prompts += 1
            try:
                made = numeric(nested(meta, 1), 1)
                if made and made < 253402300800:
                    last_step_time = made
                category = tool_category(meta)
            except ValueError:
                totals["malformed_metadata"] += 1
                category = None
            if category and kind not in (14, 15):
                if status == 3:
                    totals[category + "_done"] += 1
                if status == 7:
                    totals[category + "_error"] += 1
                if category == "commands" and status in (3, 7):
                    try:
                        command = nested(payload, 28)
                        if numeric(command, 14) != 1:
                            totals["executed"] += 1
                            if status == 7 or numeric(command, 6):
                                totals["executed_failed"] += 1
                    except ValueError:
                        totals["malformed_command_results"] += 1
            if kind not in (23, 101):
                last = (kind, status)
        if last is not None:
            if last[0] == 17 or last == (15, 7):
                totals["last_step_error"] += 1
            elif last[0] == 15 and last[1] in (6, 12):
                totals["last_step_interrupted"] += 1
            elif last == (15, 3):
                totals["last_step_completed_planner"] += 1
        return prompts > 0 or generations > 0, last_step_time


def inspect(home, days, index=None):
    cutoff = time.time() - days * 86400
    root = home / ".gemini"
    surfaces = {}
    chosen = {}
    summary_times = {}
    observed_files = []
    window_ids = set()
    commands_by_session = {}
    for label, folder in SURFACES.items():
        data = root / folder
        counts = Counter()
        columns = {table: set() for table in TABLES}
        summary = data / "conversation_summaries.db"
        if summary.is_file():
            try:
                with closing(connect(summary)) as db:
                    columns["conversation_summaries"].update(schema(db, "conversation_summaries"))
                    counts["summary_rows"] = db.execute("SELECT count(*) FROM conversation_summaries").fetchone()[0]
                    if {"conversation_id", "last_modified_time"}.issubset(columns["conversation_summaries"]):
                        for ident, written in db.execute("SELECT conversation_id,last_modified_time FROM conversation_summaries"):
                            summary_times[ident] = max(summary_times.get(ident, 0), timestamp(written))
                    if "status" in columns["conversation_summaries"]:
                        for state, n in db.execute("SELECT status,count(*) FROM conversation_summaries GROUP BY status"):
                            key = {"CASCADE_RUN_STATUS_RUNNING": "running", "CASCADE_RUN_STATUS_IDLE": "idle"}.get(state, "other")
                            counts["summary_" + key] += n
            except (sqlite3.Error, OSError):
                counts["unreadable_indexes"] += 1
        for file in (data / "conversations").glob("*"):
            if file.suffix not in (".pb", ".db") or not file.is_file():
                continue
            try:
                wal = Path(str(file) + "-wal")
                modified = max(file.stat().st_mtime, wal.stat().st_mtime if wal.exists() else 0)
                observed_files.append((label, file, modified))
                previous = chosen.get(file.stem)
                rank = (file.suffix == ".db", modified)
                if previous is None or rank > previous[0]:
                    chosen[file.stem] = (rank, label, file)
            except OSError:
                counts["unreadable_files"] += 1
        surfaces[label] = {"counts": counts, "schema": columns}
    for label, file, modified in observed_files:
        if max(modified, summary_times.get(file.stem, 0)) >= cutoff:
            surfaces[label]["counts"]["database_files" if file.suffix == ".db" else "encrypted_files"] += 1
    inspected = 0
    for (_, modified), label, file in chosen.values():
        summary_time = summary_times.get(file.stem, 0)
        if max(modified, summary_time) < cutoff:
            continue
        inspected += 1
        entry = surfaces[label]
        try:
            if file.suffix == ".db":
                metrics = Counter()
                eligible, last_step = record(file, metrics, entry["schema"])
                entry["counts"].update(metrics)
                if eligible:
                    entry["counts"]["indexable_databases"] += 1
                    # The file walk also sees old sessions touched by maintenance. Herdway retains a row by its last recorded activity.
                    if (max(summary_time, last_step) or file.stat().st_mtime) >= cutoff:
                        window_ids.add(file.stem)
                        commands_by_session[file.stem] = (metrics["executed"], metrics["executed_failed"], modified)
                        entry["counts"]["in_window_sessions"] += 1
                        for name in ("executed", "executed_failed"):
                            entry["counts"]["in_window_" + name] += metrics[name]
            else:
                entry["counts"]["unique_encrypted_files"] += 1
                if summary_time >= cutoff:
                    window_ids.add(file.stem)
                    entry["counts"]["in_window_sessions"] += 1
        except (sqlite3.Error, OSError):
            entry["counts"]["unreadable_files"] += 1
    for entry in surfaces.values():
        entry["schema"] = {k: sorted(v) for k, v in entry["schema"].items() if v}
    config = root / "config"
    def count(folder, markers):
        return sum(1 for child in folder.glob("*") if any((child / name).is_file() for name in markers))
    inventory = {"shared_plugins": count(config / "plugins", PLUGINS), "ide_plugins": count(root / "antigravity-ide/plugins", PLUGINS),
                 "shared_skills": count(config / "skills", ("SKILL.md",)), "shared_sidecars": count(config / "sidecars", ("sidecar.json",)),
                 "global_agents": sum(1 for f in (config / "agents").glob("*.md") if f.is_file()),
                 "declaration_files": sum((config / name).is_file() for name in ("skills.json", "plugins.json"))}
    roots = [config] + [root / folder for folder in SURFACES.values()]
    state_files = binary_settings = nonempty_settings = named_fields = quota_tables = 0
    for folder in roots:
        for name in ("antigravity_state.pbtxt", "jetski_state.pbtxt"):
            state = folder / name
            if state.is_file():
                state_files += 1
                with state.open("rb") as stream:
                    for line in stream:
                        field = re.match(rb"^\s*([A-Za-z_][A-Za-z_0-9]*)\s*[:{]", line)
                        if field and any(key in field[1].lower() for key in (b"quota", b"rate_limit", b"usage_window", b"reset_time")):
                            named_fields += 1
        settings = folder / "user_settings.pb"
        if settings.is_file():
            binary_settings += 1
            nonempty_settings += int(settings.stat().st_size > 0)
        summaries = folder / "conversation_summaries.db"
        if summaries.is_file():
            try:
                with closing(connect(summaries)) as db:
                    quota_tables += db.execute("SELECT count(*) FROM sqlite_master WHERE type='table' AND (lower(name) LIKE '%quota%' OR lower(name) LIKE '%rate_limit%' OR lower(name) LIKE '%usage_window%')").fetchone()[0]
            except sqlite3.Error:
                pass
    comparison = {}
    if index is not None:
        saved = json.loads(index.read_bytes())
        entries = [s for s in saved["sessions"] if s.get("agent") == "antigravity"]
        ids = {s["sessionId"] for s in entries}
        # Foundation Codable dates use 2001-01-01. Compare mutable sessions only when the native file
        # and its WAL were last written before Herdway indexed that snapshot.
        indexed = saved.get("indexedAt", 0) + 978307200
        stable = [(s, commands_by_session[s["sessionId"]]) for s in entries if s["sessionId"] in commands_by_session
                  and commands_by_session[s["sessionId"]][2] <= indexed]
        comparison = {"index_comparison": {
            "stable_sqlite_sessions": len(stable),
            "stable_command_mismatches": sum(((s.get("commandExecutions") or {}).get("run", 0), (s.get("commandExecutions") or {}).get("failed", 0)) != pair[:2] for s, pair in stable),
            "requested_history_days": saved.get("requestedHistoryDays"), "probe_sessions": len(window_ids), "herdway_sessions": len(ids),
            "only_in_probe": len(window_ids - ids), "only_in_herdway": len(ids - window_ids),
            "herdway_executed": sum((s.get("commandExecutions") or {}).get("run", 0) for s in entries),
            "herdway_executed_failed": sum((s.get("commandExecutions") or {}).get("failed", 0) for s in entries)}}
    return {**comparison, "quota_evidence": {"state_text_files": state_files, "named_quota_fields": named_fields,
                               "binary_settings_files": binary_settings, "nonempty_binary_settings": nonempty_settings,
                               "recognized_summary_quota_tables": quota_tables},
            "days": days, "unique_conversation_files": inspected, "surfaces": surfaces, "inventory": inventory,
            "recognized_quota_cache_files": sum((folder / name).is_file() for folder in roots for name in CACHE_NAMES)}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path, default=Path.home())
    parser.add_argument("--days", type=int, default=90)
    parser.add_argument("--index", type=Path, help="Optional Herdway session cache for a counts-only comparison")
    args = parser.parse_args()
    if not 1 <= args.days <= 36500:
        parser.error("--days must be between 1 and 36500")
    print(json.dumps(inspect(args.home, args.days, args.index), indent=2, sort_keys=True))
