#!/usr/bin/env python3
"""Expand a showcase Claude transcript into fixed timeline parser workloads.

Usage: tools/timeline_corpus.py --home ~/Library/Caches/HerdwayPersonas/showcase [--codex-out DIR]

The home must already contain `.showcase-persona.json` from showcase_persona.py.
Only that synthetic home is changed. Existing perf-*.jsonl files are replaced.
The copies repeat the same authored fixture, not independent accuracy cases.

`--codex-out` also writes four Codex rollouts of about 0.8, 3.9, 23 and 70 MB into DIR (outside the home, so a
launched app does not index them): the persona's largest rollout repeated after its `session_meta`, with every
cumulative `total_token_usage` raised by the previous copies' totals so the counters keep climbing. The 70 MB one
is above `RequestTimeline.fullScanBytes` and is read from its tail on purpose. `TimelineReopenMeasurement` reads a
folder holding these and copies of the Claude files (T79, docs/TIMELINE_PERF_RECEIPT.md).
"""

import argparse
import copy
import json
from pathlib import Path


IDS = {"id", "uuid", "parentUuid", "leafUuid", "requestId", "tool_use_id"}


def remap(value, session_id: str, repetition: int):
    if isinstance(value, list):
        return [remap(item, session_id, repetition) for item in value]
    if not isinstance(value, dict):
        return value
    out = {}
    for key, item in value.items():
        if key == "sessionId" and isinstance(item, str):
            out[key] = session_id
        elif key in IDS and isinstance(item, str):
            out[key] = f"{item}-r{repetition}"
        else:
            out[key] = remap(item, session_id, repetition)
    return out


def write_copy(source: list[dict], path: Path, session_id: str, repetitions: int, prefix: int = 0):
    with path.open("w", encoding="utf-8") as handle:
        for repetition in range(repetitions):
            for record in source:
                handle.write(json.dumps(remap(record, session_id, repetition), separators=(",", ":"), ensure_ascii=False))
                handle.write("\n")
        if prefix:
            for record in source[:prefix]:
                handle.write(json.dumps(remap(record, session_id, repetitions), separators=(",", ":"), ensure_ascii=False))
                handle.write("\n")
    print(f"{path.name}: {path.stat().st_size:,} bytes")


COUNTERS = ["input_tokens", "cached_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"]


def write_codex_copies(home: Path, out: Path):
    rollouts = sorted((home / ".codex" / "sessions").rglob("rollout-*.jsonl"), key=lambda path: path.stat().st_size)
    if not rollouts:
        raise SystemExit("the synthetic home has no Codex rollout")
    source_path = rollouts[-1]
    records = [json.loads(line) for line in source_path.read_text(encoding="utf-8").splitlines() if line]
    meta, body = records[0], records[1:]
    last = None
    for record in body:
        payload = record.get("payload") or {}
        if payload.get("type") == "token_count" and payload.get("info"):
            last = payload["info"].get("total_token_usage")
    if not last:
        raise SystemExit("the largest synthetic rollout has no cumulative counter")
    out.mkdir(parents=True, exist_ok=True)
    print(f"codex source: {source_path.name} ({source_path.stat().st_size:,} bytes, {len(records)} records)")
    for name, target in [("codex-0.8", 800_000), ("codex-3.9", 3_900_000), ("codex-23", 23_000_000), ("codex-70", 70_000_000)]:
        path = out / f"rollout-perf-{name}.jsonl"
        with path.open("w", encoding="utf-8") as handle:
            handle.write(json.dumps(meta, separators=(",", ":"), ensure_ascii=False) + "\n")
            size, repetition = 0, 0
            while size < target:
                for record in body:
                    record = copy.deepcopy(record)
                    payload = record.get("payload") or {}
                    if payload.get("type") == "token_count" and payload.get("info"):
                        total = payload["info"].get("total_token_usage") or {}
                        for key in COUNTERS:
                            if key in total and key in last:
                                total[key] += repetition * last[key]
                    line = json.dumps(record, separators=(",", ":"), ensure_ascii=False) + "\n"
                    handle.write(line)
                    size += len(line.encode("utf-8"))
                    if size >= target:
                        break
                repetition += 1
        print(f"{path.name}: {path.stat().st_size:,} bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path, required=True, help="synthetic showcase home")
    parser.add_argument("--codex-out", type=Path, help="also write synthetic Codex rollouts here (T79)")
    args = parser.parse_args()
    home = args.home.expanduser().resolve()
    if not (home / ".showcase-persona.json").is_file():
        parser.error("--home must contain .showcase-persona.json from showcase_persona.py")
    candidates = [path for path in (home / ".claude" / "projects").rglob("*.jsonl")
                  if not path.name.startswith(("agent-", "perf-"))]
    if not candidates:
        parser.error("the synthetic home has no Claude transcript")
    source_path = max(candidates, key=lambda path: path.stat().st_size)
    source = [json.loads(line) for line in source_path.read_text(encoding="utf-8").splitlines() if line]
    if len(source) < 20:
        parser.error("the largest synthetic transcript has fewer than 20 records")
    print(f"source: {source_path.name} ({source_path.stat().st_size:,} bytes, {len(source)} records)")
    for session_id, repetitions, prefix in [("perf-one", 1, 20), ("perf-medium", 5, 0),
                                            ("perf-large", 30, 0), ("perf-xl", 90, 0)]:
        write_copy(source, source_path.with_name(session_id + ".jsonl"), session_id, repetitions, prefix)
    if args.codex_out:
        write_codex_copies(home, args.codex_out.expanduser().resolve())


if __name__ == "__main__":
    main()
