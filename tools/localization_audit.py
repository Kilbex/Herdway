#!/usr/bin/env python3
"""Source-only localization inventory. No home reads, extraction setting changes, or translations.

Counts are occurrences, not unique catalog keys. Lexical candidates deliberately remain reviewable:
the compiler and a person must decide which custom-view/model strings are actually displayed.
"""
import argparse
import collections
import csv
import hashlib
import json
from pathlib import Path
import re

SWIFTUI = re.compile(r"\b(Text|Button|Label|Toggle|Picker|Section|Menu|TextField|SecureField|"
                     r"LabeledContent|TableColumn|Link|ContentUnavailableView|navigationTitle|"
                     r"help|accessibilityLabel|accessibilityHint)\s*\(\s*$")
TASK_SCREENS = {
    "task_1_install": {"WelcomeSheet.swift", "ScanActivity.swift", "ScanState.swift", "ContentView.swift", "HerdwayApp.swift", "HelpGuide.swift"},
    "task_2_recovery": {"SessionsView.swift", "SessionQuery.swift", "SessionRelationshipLinks.swift", "SessionResume.swift", "SessionTerminal.swift", "ResumeLocations.swift", "SessionDetails.swift", "SessionPresentation.swift", "SessionFilters.swift", "SessionRecovery.swift", "TranscriptSearchViews.swift", "ProjectsView.swift", "OverviewRightNow.swift", "CommandPalette.swift"},
    "task_3_setup": {"DoctorView.swift", "DoctorEngine.swift", "DoctorTriage.swift", "SkillsView.swift", "AgentsView.swift", "CapabilityState.swift", "CapabilityBrowser.swift", "CapabilityManagementActions.swift", "ChangePreviewSheet.swift"},
}


def literals(source):
    """Walk Swift comments, raw/multiline strings and balanced interpolation expressions.

    Interpolated strings yield once, and literals inside their expressions yield separately.
    This is a lexer, not Swift type checking or a claim that a sentence reaches the interface.
    """
    found, masked = [], []

    def code(i, interpolation=False):
        depth = 1
        while i < len(source):
            if source.startswith("//", i):
                end = source.find("\n", i)
                next_i = len(source) if end < 0 else end + 1
                masked.append((i, next_i))
                i = next_i
            elif source.startswith("/*", i):
                comment_start = i
                nesting = 1
                i += 2
                while i < len(source) and nesting:
                    if source.startswith("/*", i): nesting += 1; i += 2
                    elif source.startswith("*/", i): nesting -= 1; i += 2
                    else: i += 1
                masked.append((comment_start, i))
            else:
                match = re.match(r'(#{0,})("""|")', source[i:]) if source[i] in '#"' else None
                if match:
                    start = i
                    hashes, quote = match.groups()
                    i += len(match[0])
                    begin = i
                    segment = start
                    closing = quote + hashes
                    escape = "\\" + hashes
                    while i < len(source):
                        if source.startswith(closing, i):
                            found.append((start, source[begin:i]))
                            i += len(closing)
                            masked.append((segment, i))
                            break
                        if source.startswith(escape + "(", i):
                            masked.append((segment, i + len(escape) + 1))
                            i = code(i + len(escape) + 1, True)
                            segment = i - 1
                        elif source.startswith(escape, i): i += len(escape) + 1
                        else: i += 1
                elif interpolation and source[i] == "(": depth += 1; i += 1
                elif interpolation and source[i] == ")":
                    depth -= 1
                    i += 1
                    if depth == 0: return i
                else: i += 1
        return i

    code(0)
    code_only = list(source)
    for start, end in masked:
        code_only[start:end] = ["\n" if c == "\n" else " " for c in source[start:end]]
    return sorted(found), "".join(code_only)


def inventory(root):
    entries, fingerprints = [], {}
    for path in sorted((root / "Herdway").rglob("*.swift")):
        if ".agents" in path.parts: continue
        source = path.read_text()
        relative = path.relative_to(root).as_posix()
        fingerprints[relative] = hashlib.sha256(source.encode()).hexdigest()
        tokens, code_only = literals(source)
        # Reviewed output boundaries, not a filename-wide exemption: these same files also contain UI.
        contracts = {
            "HandoffNote.swift": ("enum HandoffNote {", "\nextension AppModel"),
            "SessionResume.swift": ("    static func line(projectPath:", "    /// The line for `session`"),
            "SessionTerminal.swift": ("    static func script(", "    static func prepare("),
        }
        contract = contracts.get(path.name)
        contract_range = None
        if contract:
            start = source.index(contract[0])
            end = source.find(contract[1], start)
            contract_range = (start, end if end >= 0 else len(source))
        tasks = ";".join(task for task, files in TASK_SCREENS.items() if path.name in files)
        for offset, value in tokens:
            prefix = code_only[max(0, offset - 200):offset]
            if not value.strip(): continue
            if contract_range and contract_range[0] <= offset < contract_range[1]: category = "machine_facing_literal"
            elif SWIFTUI.search(prefix): category = "swiftui_literal"
            elif re.search(r"\bString\s*\(\s*format\s*:\s*$", prefix): category = "format_string"
            elif re.search(r"[A-Za-z]{2,}", value) and (re.search(r"\s", value) or "\\(" in value):
                category = "composed_copy_candidate"
            else: category = "identifier_or_short_label_review"
            boundary = ""
            if path.name in {"HandoffNote.swift", "SessionTerminal.swift", "SessionResume.swift"}:
                boundary = "mixed UI and handoff/resume output: review each string; preserve pasted contract"
            elif path.name in {"TranscriptRecords.swift", "LastWords.swift", "RecapReader.swift", "RecordCopy.swift"}:
                boundary = "translate Herdway labels only; never translate quoted agent/user words"
            entries.append(dict(file=relative, line=source.count("\n", 0, offset) + 1,
                                category=category, tasks=tasks, boundary=boundary, text=value))
        # One entry per call occurrence, independently of literal classification. Calls with variable
        # arguments still require plural/number review and must not disappear from this inventory.
        for pattern, category in [(r"\bFormat\.count\s*\(", "plural_call"), (r"\bString\s*\(\s*format\s*:", "number_format_call")]:
            for match in re.finditer(pattern, code_only):
                start = source.rfind("\n", 0, match.start()) + 1
                end = source.find("\n", match.start())
                line = source[start:end if end >= 0 else len(source)]
                entries.append(dict(file=relative, line=source.count("\n", 0, match.start()) + 1,
                                    category=category, tasks=tasks, boundary="", text=line.strip()))
    return entries, fingerprints


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    root = args.root.resolve()
    output = args.output or root / "build/reference-lessons/localization"
    output.mkdir(parents=True, exist_ok=True)
    entries, fingerprints = inventory(root)
    counts = collections.Counter(entry["category"] for entry in entries)
    task_counts = {task: dict(collections.Counter(entry["category"] for entry in entries if task in entry["tasks"].split(";"))) for task in TASK_SCREENS}
    summary = dict(method="Lexical source occurrences; candidates need semantic review. Categories overlap only for call sites, so do not sum them as translation keys.",
                   scope="Herdway/**/*.swift excluding .agents; task map is explicit, screens may share components",
                   files=len(fingerprints), counts=dict(counts), task_counts=task_counts,
                   task_files={task: sorted(files) for task, files in TASK_SCREENS.items()},
                   source_sha256=fingerprints)
    (output / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    with (output / "occurrences.csv").open("w", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=["file", "line", "category", "tasks", "boundary", "text"])
        writer.writeheader(); writer.writerows(entries)
    print(json.dumps({"files": len(fingerprints), "counts": dict(counts), "task_counts": task_counts}, indent=2))


if __name__ == "__main__": main()
