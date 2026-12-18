#!/usr/bin/env python3
"""Read-only, aggregate audit of Codex project association versus working folders.

No transcript bodies, conversation names, IDs, or user paths appear in the output.
This investigates local evidence; it is not Herdway's production classifier.
"""

import argparse
from collections import Counter, defaultdict
from datetime import datetime, timezone
import json
from pathlib import Path
import sqlite3


def read_json(path):
    with path.open(encoding="utf-8") as stream:
        return json.load(stream)


OUTPUT_KEY = "thread-projectless-output-directories"
OWNER_OUTPUT_PREFIX = f"electron-owner-value:{OUTPUT_KEY}:"


def organization_state(codex_home):
    store = codex_home / ".codex-global-state.sqlite"
    if not store.exists():
        return read_json(codex_home / ".codex-global-state.json"), "JSON"
    with sqlite3.connect(store.resolve().as_uri() + "?mode=ro", uri=True, timeout=2) as db:
        rows = db.execute("""SELECT key, value FROM settings WHERE scope = 'global' AND
                              (key IN ('projectless-thread-ids','thread-project-assignments',?) OR key GLOB ?)""",
                          (OUTPUT_KEY, OWNER_OUTPUT_PREFIX + "?*"))
        return {key: json.loads(value) for key, value in rows}, "SQLite"


def audit(codex_home, cache_path):
    state, source = organization_state(codex_home)
    # The schema qualified for this investigation, rather than silently choosing
    # another database if the provider changes its storage contract.
    with sqlite3.connect((codex_home / "state_5.sqlite").resolve().as_uri() + "?mode=ro", uri=True, timeout=2) as db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA query_only = ON")
        db.execute("BEGIN")
        rows = [dict(row) for row in db.execute(
            "SELECT id, cwd, project_id, length(name) > 0 AS has_name, length(title) > 0 AS has_title, "
            "thread_source, cli_version, updated_at FROM threads"
        )]
        registered_roots = {row[0] for row in db.execute("SELECT path FROM project_roots")}
        projects = db.execute("SELECT count(*) FROM projects").fetchone()[0]

    ids = set(state.get("projectless-thread-ids", []))
    assignments = state.get("thread-project-assignments", {})
    outputs = defaultdict(set)
    for key, mappings in state.items():
        if key == OUTPUT_KEY or (key.startswith(OWNER_OUTPUT_PREFIX) and key != OWNER_OUTPUT_PREFIX):
            for thread_id, output in mappings.items():
                outputs[thread_id].add(output)
    storage = {str(Path(output).parent) for paths in outputs.values() for output in paths
               if Path(output).is_absolute() and Path(output).name == "outputs"}
    known_ids = {row["id"] for row in rows}
    projectless = [row for row in rows if row["id"] in ids]

    def output_matches(thread_id, cwd):
        # A corroborated mapping, not a guessed /Documents/Codex path rule.
        return bool(cwd) and cwd.rstrip("/") + "/outputs" in outputs.get(thread_id, ())

    generated = [row for row in projectless if output_matches(row["id"], row["cwd"])]
    generated_paths = {row["cwd"] for row in generated}
    outside_marker_paths = {row["cwd"] for row in rows if row["id"] not in ids}
    latest_versions = sorted(rows, key=lambda row: row["updated_at"], reverse=True)
    versions = list(dict.fromkeys(row["cli_version"] for row in latest_versions))[:4]
    report = {
        "observed_at_utc": datetime.now(timezone.utc).isoformat(),
        "scope": "One Mac; local Codex metadata and Herdway's saved cache. Not account-wide ChatGPT history or a user study.",
        "source_consistency": "The thread database, global settings and Herdway cache are read separately.",
        "codex": {
            "organization_store": source,
            "thread_rows": len(rows),
            "recent_writer_versions": versions,
            "registered_projects": projects,
            "registered_root_paths": len(registered_roots),
            "threads_with_database_project_id": sum(bool(row["project_id"]) for row in rows),
            "legacy_assignments": len(assignments),
            "legacy_assignments_matching_threads": len(set(assignments) & known_ids),
            "projectless_markers": len(ids),
            "projectless_matching_threads": len(projectless),
            "projectless_markers_without_thread_row": len(ids - known_ids),
            "projectless_with_stored_name": sum(bool(row["has_name"]) for row in projectless),
            "projectless_with_stored_title": sum(bool(row["has_title"]) for row in projectless),
            "projectless_distinct_working_folders": len({row["cwd"] for row in projectless}),
            "projectless_also_has_legacy_assignment": len(ids & set(assignments)),
            "projectless_cwd_is_registered_project_root": sum(row["cwd"] in registered_roots for row in projectless),
            "output_directory_mappings": len(outputs),
            "distinct_mapped_storage_paths": len(storage),
            "output_mappings_matching_threads": len(set(outputs) & known_ids),
            "output_mappings_without_projectless_marker": len(set(outputs) - ids),
            "corroborated_output_workspace_threads": len(generated),
            "corroborated_output_workspace_distinct_paths": len(generated_paths),
            "corroborated_output_paths_also_registered_roots": len(generated_paths & registered_roots),
            "corroborated_output_paths_used_by_unmarked_threads": len(generated_paths & outside_marker_paths),
            "projectless_thread_sources": dict(Counter(row["thread_source"] or "not recorded" for row in projectless)),
        },
    }
    if cache_path is not None:
        cache = read_json(cache_path)
        sessions = cache["sessions"]
        codex = [session for session in sessions if session["agent"] == "codex"]
        matched = [session for session in codex if session["sessionId"] in ids]
        paths = {session["projectPath"] for session in matched
                 if output_matches(session["sessionId"], session["projectPath"])}
        cache_managed = set(cache.get("managedProjectPaths", []))
        report["herdway_cache"] = {
            "indexed_at_utc": datetime.fromtimestamp(cache["indexedAt"] + 978307200, timezone.utc).isoformat(),
            "requested_history_days": cache["requestedHistoryDays"],
            "sessions": len(sessions),
            "codex_sessions": len(codex),
            "projectless_matching_sessions": len(matched),
            "matching_sessions_classified_no_project": sum(
                "noProject" in (session.get("projectAssociation") or {}).get("location", {}) for session in matched),
            "mapped_storage_paths_in_cache": len(storage & cache_managed),
            "unregistered_mapped_storage_paths_missing_from_cache": len(storage - registered_roots - cache_managed),
            "projectless_with_nonempty_cached_title": sum(bool(session["title"]) for session in matched),
            "projectless_distinct_working_folders": len({session["projectPath"] for session in matched}),
            "corroborated_output_workspace_distinct_paths": len(paths),
            "corroborated_output_workspace_paths_existing_on_disk": sum(Path(path).is_dir() for path in paths),
            "note": "Existing directories are eligible to survive Projects' Hide missing filter; this is not a captured live row count.",
        }
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--codex-home", type=Path, default=Path.home() / ".codex")
    parser.add_argument("--herdway-cache", type=Path, help="Optional Herdway session index to compare with the local metadata")
    args = parser.parse_args()
    print(json.dumps(audit(args.codex_home, args.herdway_cache), indent=2, ensure_ascii=False))
