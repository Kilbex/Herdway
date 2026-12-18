#!/usr/bin/env python3
"""Count the files Claude Code and Codex recorded changing and what git says about them now — as Herdway counts it.

Read-only. Prints counts only: no path, prompt, patch, command, diff or sentence ever leaves this script, so its
output can be pasted into a delivery record or a problem report. The numbers in docs/HANDOFF_PLAN.md §2.2 came from this
script's first version (2026-10-10), written before any app reader of these records existed. This version (2026-10-12)
is a port of the app's own readers for the handoff plan (T98, T99), so the delivery record can restate its numbers and
the app's corpus harness can be held to them record by record.

    python3 -I tools/handoff_probe.py                 # Claude Code: last 60 days; Codex: last 30; git; the two stores
    python3 -I tools/handoff_probe.py --days 30       # both transcript windows 30 days
    python3 -I tools/handoff_probe.py --json          # the same counts as one JSON object
    python3 -I tools/handoff_probe.py --no-git --no-stores --no-quota
    python3 -I tools/handoff_probe.py --protected     # also ask git inside Desktop, Documents and Downloads
    python3 -I tools/handoff_probe.py --home /path/to/synthetic/home
    python3 -I tools/handoff_probe.py --claude-projects DIR --codex-root DIR --now EPOCH   # a frozen copy of the corpus

What it reads, listed as the app lists it:
  - Claude Code: <home>/.claude/projects/<project>/*.jsonl, and each session's spawned runs,
    <project>/<session>/subagents/agent-*.jsonl and .../subagents/workflows/<run>/agent-*.jsonl, modified inside the
    window (ClaudeTranscripts.transcriptFiles and childTranscriptFiles), plus a run's <file>.meta.json sidecar.
    Also <home>/.claude/file-history: folder and file counts only (Claude Code's own checkpoints for /rewind).
  - Codex: <home>/.codex/sessions/**/*.jsonl and archived_sessions/*.jsonl, modified inside the window. The app lists
    threads from Codex's state_5.sqlite by its `updated_at` column; this script never opens that database and uses each
    rollout's modification time instead — for the window, for a thread's dates and for the app's read-in-full rule
    (under 60 MB and updated in the last 14 days, CodexSessions.readsInFull). The app keeps file changes only for a
    rollout it read in full, so Codex is counted twice: every rollout in the window, and the subset the app reads in
    full. One thing the database would change: a tail-read rollout whose last 256 KB hold no counter is read once more
    in full by the app when the database says the thread used tokens; here it stays a tail read, and is counted.
  - Cursor and Antigravity: as the first version read them (their stores, copied; see `read_cursor`, `read_antigravity`).
    These two parts are not a port of anything: the app's readers for them are built in another task.
  - Herdway's own quota history, ~/Library/Application Support/Herdway/Cache/quota-history-v2.json, as the first version.
  - CLAUDE_CONFIG_DIR and CODEX_HOME are honoured as the app honours them, unless --home is given.

What it mirrors (Herdway, the repository's working tree of 2026-10-12, after the review's fixes):
  - Core/Sessions/FileEdits.swift: `EditPlace.of`; `FileEditTally` with `changedAt` and its `+`; `EditLines` (`count`,
    and `unifiedDiff` and `structuredPatch` counted on bytes: a line ends at 0x0A and is told by its first byte);
    `ClaudeEdits` (`result(inLine:)`, `filePath`, `tally`); `CodexEdits` (`isFileChange`, `changes`); `EditPaths.absolute`;
    `FileEditLog` with its 1,000-file cap and its 1,024-byte paths; `EditSummary`; `EditRollup.files` and `sorted`.
  - Core/Sessions/RecordedOutcomes.swift: `noteClaudeEdit`, `noteCodexChanges`, `lastReplyLine`, and through
    tools/record_probe.py (loaded from beside this file) the endings of the record plan.
  - Core/Sessions/SessionIndexer.swift: the call sites in `ClaudeTranscripts.parseWithReadStatus` (a `/branch` copy and
    a fork's copied prefix are skipped; `toolUseNames`, `toolUsePaths`, `multiEditCounts`; a result line's one
    `toolUseResult` goes to the line's only result, or to the first block that names its file; a relative path is
    joined to the record's own `cwd`) and `CodexSessions.indexed` (`inCopiedPrefix`, `inChildReplay`, `turnCwd`; a
    rollout not read in full keeps `fileEdits` nil), each record's dates and parent, `rollUpChildren`'s
    `filesChangedInTree`.
  - Core/Models/Records.swift: `filesChanged`, `lastTurnEnding`. App/RecordedFacts.swift: `RunRoots.map`.
    App/EditFacts.swift: `anchor` (a session's last record), `trees` and `askings`.
  - Core/Sessions/GitState.swift: `GitCommands` (the exact arguments and environment); `GitState.parseStatus`,
    `parseTracked`, `parseLog` and `state`; `GitLocator.locate` with `volume(of:)`, `followingLinks`, `isGuarded`,
    `checkout(above:)` and the whole-home rule; `isLocal`; `GitTool.resolve`; `GitPass.ask` and `run` (four checkouts
    at once, 50 a pass, most recently worked in first, no new checkout after 45 s); `EditsState.of`.
  - Where Python and Swift differ, Swift's rules are kept, as record_probe.py keeps them: strings compare by canonical
    equivalence and by whole Characters (a path as a key, a place, a prefix); the first of a repeated JSON key wins; a
    value with a lone surrogate is unreadable.
  - Counts outside the app's categories (which tool, whether a result carried a patch, Codex's own item statuses) are
    counted at the same call sites, on the records the app reads, and printed apart as "outside the app's categories".
  - Where this script and the app still differ, by design or by what Python can ask:
      · The three folders. The app asks macOS's own answer for each (`FolderAccessProbe`); this script has no such
        probe. Without --protected it reads all three as not granted, with it as all granted — in both cases through
        the app's own walk (`followingLinks`), so a link that leads into one of them is treated as the folder is.
      · Neither the app nor this script guards a linked worktree that sits outside the three folders while its git
        folder lies inside one: git itself reads there.
      · Mounted volumes come from getfsstat(2) here and from FileManager in the app; they list the same `/Volumes/…`.
      · The second `ls-files` asking, for an index that holds names decomposed, spells them in NFD here; the app's
        `Process` spells them in the file system's own decomposition, which leaves a few ranges composed.
      · A pass here always starts from nothing; the app keeps a checkout's answer for five minutes while every file
        still looks as it did. The app's own 150-second wait for a pass is not mirrored.
      · A Codex `changes` map holding two keys equal but for Unicode normalisation keeps one of them in the app and
        both here; no map on this Mac does (0 of 9,435).
  - Checked on 2026-10-12 against a build of the app's own readers (every source file but HerdwayApp.swift's `@main`),
    on a copy of this Mac's corpus frozen with its modification times: 824 Claude Code records and 400 rollouts read
    both ways (1,624 records, 10,963 per-file tallies, 223,318 fields) agreed field for field, as did 95 generated
    records built to exercise the rules that corpus does not (62,738 fields), the tree roll-up and askings of both,
    50,000 generated git answers and file states, 828 generated paths to locate, and — with --protected, from a
    shell that had the grants — the pass over this Mac's own checkouts: 34 of them, 71 git calls, 8,352 session–file
    states, every one the same in the app's pass and in this script's, and no index file's time moved.

What it runs (skipped by --no-git): the three commands of `GitCommands`, read-only, in the checkouts the sessions' files
are in — `status --porcelain=v1 -z --untracked-files=all --no-renames --ignore-submodules=all`;
`--literal-pathspecs ls-files -z -- <paths>`, and once more with `-c core.precomposeunicode=false` for names with a
letter outside ASCII that were not found; `-c log.showSignature=false log -c --since-as-filter=<unix> --no-renames
--name-only --format=%x01%ct -z`, and with `--since=` for a git older than 2.37 — each behind `--no-optional-locks
--no-pager -c core.fsmonitor=false -c core.quotepath=false -c core.precomposeunicode=true`, with GIT_OPTIONAL_LOCKS=0,
GIT_TERMINAL_PROMPT=0, GIT_NO_LAZY_FETCH=1, an empty GIT_ALLOW_PROTOCOL and LC_ALL=C. `/usr/bin/git` itself is never run
(without the Command Line Tools it opens an install dialog): a git elsewhere on PATH, or the one `xcode-select -p`
names. Each checkout's index file, and any shared index beside it (`core.splitIndex`), is stat'ed before and after,
and the pass says whether any modification time moved.
  By default nothing under ~/Desktop, ~/Documents or ~/Downloads is looked for or handed to git — macOS may put a
consent dialog in front of the person for those folders — and such files are counted as "not checked: folder access",
which is what the app says for a folder it was not granted. --protected (off unless given) looks into all three, as
the app does once macOS has granted them: give it only from a terminal that has those grants.

What it copies (skipped by --no-stores): the Cursor and Antigravity SQLite stores, which are in WAL mode, into a
temporary folder of its own, opened read-only and deleted at exit.

What it never does: write into an agent's or project's folder (not even a .pyc), run an agent, run any git command but
those three, or print a record's contents, path, patch or command.
"""
import argparse
import collections
import ctypes
import datetime
import errno
import glob
import importlib.util
import json
import os
import pwd
import re
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time
import unicodedata
from concurrent.futures import ThreadPoolExecutor

sys.dont_write_bytecode = True     # loading record_probe.py from beside this file must leave no __pycache__ behind


def _load_record_probe():
    """tools/record_probe.py as a private module: the JSON, string and date rules, and the endings of the record plan."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "record_probe.py")
    spec = importlib.util.spec_from_file_location("_herdway_record_probe", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rp = _load_record_probe()
C = collections.Counter


class Ending(rp.Ending):
    """`TurnEnding` with its `record`: the transcript line, which `SessionRecord.lastTurnEnding` compares a reply to."""
    __slots__ = ("record",)

    def __init__(self, kind, code=None, sentence=None, window=None):
        super().__init__(kind, code, sentence, window)
        self.record = None


rp.Ending = Ending     # this private copy of record_probe builds endings that carry their line

EDIT_TOOLS = ("Edit", "Write", "MultiEdit", "NotebookEdit")           # ClaudeEdits.tools
CURSOR_EDIT_TOOLS = ("edit_file_v2", "search_replace", "edit_file", "write", "delete_file", "MultiEdit")
AG_EDIT_TOOLS = ("write_to_file", "replace_file_content", "multi_replace_file_content")
LIMIT_CLUSTER_SECONDS = 300          # LimitEvent.build clusters records within QuotaTrend.resetTolerance (5 min)
TEMP_PREFIXES = ("/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/")   # the stores' part, as it was
DISTANT_PAST = float("-inf")


def _n(v):
    return f"{v:,}" if isinstance(v, int) else str(v)


def pct(xs, q):
    if not xs:
        return None
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(q * (len(xs) - 1))))]


def dist(xs):
    return {"n": len(xs), "median": pct(xs, .5), "p90": pct(xs, .9), "max": pct(xs, 1)}


# ─── Core/Sessions/FileEdits.swift ────────────────────────────────────────────────────────────────────────────────────

TEMPORARY_ROOTS = ("/tmp", "/private/tmp", "/var/folders", "/private/var/folders")     # EditPlace.temporaryRoots
PLACES = ("insideProject", "agentHome", "temporary", "home", "elsewhere", "unknown")
FILE_LIMIT = 1_000                                                                      # FileEditLog.limit
LINE_LIMIT = 1 << 32                                                                    # EditLines.limit
LONGEST_PATH = 1_023                                                                    # FileEditLog.longestPath, in bytes: one under PATH_MAX


def agent_homes(home, claude_root=None, codex_root=None, copilot_root=None):
    """`EditPlace.agentHomes()`: every `AgentKind.homeDirectory`, in the enum's order, then ~/.gemini whole."""
    return [claude_root or home + "/.claude", codex_root or home + "/.codex", home + "/.cursor", home + "/.gemini/config",
            home + "/.config/opencode", copilot_root or home + "/.copilot", home + "/.gemini"]


def _is_under(path, root):
    r = rp.gdrop_last(root) if rp.glen(root) > 1 and rp.has_suffix(root, "/") else root
    if rp.glen(r) <= 1:
        return False
    return rp.seq(path, r) or rp.has_prefix(path, r + "/")


def edit_place(path, project, home, homes):
    """`EditPlace.of`: the agent's own folder first, then the session's project, a temporary folder, the home folder."""
    if not rp.has_prefix(path, "/"):
        return "unknown"
    if any(_is_under(path, a) for a in homes):
        return "agentHome"
    if project is not None and _is_under(path, project):
        return "insideProject"
    if any(_is_under(path, t) for t in TEMPORARY_ROOTS):
        return "temporary"
    if _is_under(path, home):
        return "home"
    return "elsewhere"


def is_checked_with_git(place):
    return place not in ("temporary", "agentHome", "unknown")


class Tally:
    """`FileEditTally`: what one session's edit tools did to one file."""
    __slots__ = ("edits", "creates", "deletes", "moves", "lines_added", "lines_removed", "created_lines", "lines_known",
                 "failed", "held", "user_modified", "stale_recovered", "not_in_context", "memory", "last_at", "last_line",
                 "changed_at", "place")

    def __init__(self):
        self.edits = self.creates = self.deletes = self.moves = 0
        self.lines_added = self.lines_removed = self.created_lines = 0
        self.lines_known = True
        self.failed = self.held = 0
        self.user_modified = self.stale_recovered = self.not_in_context = self.memory = 0
        self.last_at = None
        self.last_line = None
        self.changed_at = None       # when the last call that changed it was recorded: what git's "since" is measured from
        self.place = "unknown"

    @property
    def applied(self):
        return self.edits + self.creates + self.deletes + self.moves

    @property
    def was_changed(self):
        return self.applied > 0

    def plus(self, r):
        """`FileEditTally.+`: the later record's line with its time; a record without a time never displaces one that
        has it, and of two without a time the later line is kept; the later change's time; the first place known."""
        o = Tally()
        for k in ("edits", "creates", "deletes", "moves", "lines_added", "lines_removed", "created_lines", "failed", "held",
                  "user_modified", "stale_recovered", "not_in_context", "memory"):
            setattr(o, k, getattr(self, k) + getattr(r, k))
        o.lines_known = self.lines_known and r.lines_known
        o.last_at, o.last_line, o.place, o.changed_at = self.last_at, self.last_line, self.place, self.changed_at
        if r.last_at is not None and (self.last_at is None or r.last_at >= self.last_at):
            o.last_at, o.last_line = r.last_at, r.last_line
        elif self.last_at is None and r.last_at is None and r.last_line is not None:
            o.last_line = r.last_line
        if r.changed_at is not None and (self.changed_at is None or r.changed_at > self.changed_at):
            o.changed_at = r.changed_at
        if self.place == "unknown":
            o.place = r.place
        return o

    def fields(self):
        """The fields a parity check compares, in a fixed order."""
        return (self.edits, self.creates, self.deletes, self.moves, self.lines_added, self.lines_removed, self.created_lines,
                1 if self.lines_known else 0, self.failed, self.held, self.user_modified, self.stale_recovered,
                self.not_in_context, self.memory, self.last_line, self.place)


def count_lines(text):
    """`EditLines.count`: lines as an editor counts them — a last line without a newline is still a line."""
    if text == "":
        return 0
    return min(LINE_LIMIT, text.count("\n") + (0 if text.endswith("\n") else 1))


def unified_diff_lines(diff):
    """`EditLines.unifiedDiff`, counted on bytes as the app counts it: a line ends at 0x0A and is told by its first
    byte; from the first line of two `@` on, every line that starts with `+` or `-`. A CR before the LF is part of the
    line, and a line whose text opens with a combining mark still starts with its `+`."""
    added = removed = 0
    in_hunk = False
    for line in diff.encode("utf-8", "surrogatepass").split(b"\n"):
        if not line:
            continue
        if line[:2] == b"@@":
            in_hunk = True
            continue
        if not in_hunk:
            continue
        if line[0] == 0x2B:
            added += 1
        elif line[0] == 0x2D:
            removed += 1
    return min(LINE_LIMIT, added), min(LINE_LIMIT, removed)


def structured_patch_lines(hunks):
    """`EditLines.structuredPatch`: each hunk's `lines`, marked `+`, `-` or a space."""
    added = removed = 0
    for hunk in hunks:
        if not isinstance(hunk, dict):
            continue
        lines = hunk.get("lines")
        for line in lines if isinstance(lines, list) else []:
            if not isinstance(line, str):
                continue
            if line[:1] == "+":                  # the first byte: U+002B and U+002D are one byte each
                added += 1
            elif line[:1] == "-":
                removed += 1
    return min(LINE_LIMIT, added), min(LINE_LIMIT, removed)


# Claude Code: ClaudeEdits

RESULT_KEYS = ("type", "filePath", "structuredPatch", "originalFile", "content", "userModified", "staleRecovered",
               "contentNotInModelContext", "memdirStamped", "staged", "error")
FAILURE = object()        # ClaudeEdits.Result.failure: the string Claude Code writes for a call its tool refused
_ABSENT = object()
_BAD = object()
_UNREAD = object()


class Members:
    """`ClaudeEdits.Result.members`: the few members of a `toolUseResult` the reader looks at, each read on its own."""
    __slots__ = ("m",)

    def __init__(self, m):
        self.m = m

    def is_true(self, k):
        return self.m.get(k, _ABSENT) is True

    def string(self, k):
        v = self.m.get(k, _ABSENT)
        return v if isinstance(v, str) and not rp._SURROGATE.search(v) else None

    def is_null(self, k):
        return k in self.m and self.m[k] is None

    def array(self, k):
        v = self.m.get(k, _ABSENT)
        if not isinstance(v, list) or rp._has_surrogate(v) or rp._too_deep(v):
            return None
        return v


def claude_result(line):
    """`ClaudeEdits.result(inLine:)`: None when the line carries no `toolUseResult` object or string."""
    v = line.value()
    if isinstance(v, dict):
        r = v.get("toolUseResult", _ABSENT)
        if isinstance(r, str):
            return FAILURE
        return Members(r) if isinstance(r, dict) else None
    raws = rp.raw_values(line.b, b"toolUseResult", top_level_only=True, limit=1)   # a line that is not whole JSON
    if not raws:
        return None
    raw = raws[0]
    if raw[:1] == b'"':
        return FAILURE
    if raw[:1] != b"{":
        return None
    m = {}
    for k in RESULT_KEYS:
        found = rp.raw_values(raw, k.encode(), top_level_only=True, limit=1)
        if found:
            value = rp._loads(found[0])
            m[k] = _BAD if value is rp._FAIL else value
    return Members(m)


def claude_file_path(result):
    """`ClaudeEdits.filePath`: the file a result says its tool wrote."""
    return result.string("filePath") if isinstance(result, Members) else None


def claude_tally(tool, result, is_error, input_edits=1):
    """`ClaudeEdits.tally`: one call's contribution to its file's tally."""
    t = Tally()
    if is_error or result is None:
        if is_error:
            t.failed = 1
        else:                                   # a result block alone says only that the call returned
            t.edits = max(1, input_edits)
            t.lines_known = False
        return t
    if result is FAILURE:
        t.failed = 1
        return t
    m = result
    if m.is_true("staged"):                     # held for the machine's owner to review; the file is unchanged
        t.held = 1
        return t
    if rp.seq(tool, "NotebookEdit"):
        if m.string("error"):
            t.failed = 1
            return t
        t.edits = 1
        t.lines_known = False
        return t
    kind = m.string("type")
    creates = rp.seq(tool, "Write") and (rp.is_(kind, "create") if kind is not None else m.is_null("originalFile"))
    hunks = m.array("structuredPatch")
    if creates:
        t.creates = 1
        content = m.string("content")
        if content is not None:
            t.created_lines = count_lines(content)
        else:
            t.lines_known = False
    else:
        t.edits = max(1, input_edits) if rp.seq(tool, "MultiEdit") else 1
        if hunks is not None:
            t.lines_added, t.lines_removed = structured_patch_lines(hunks)
            # A Write over a file that existed, with an empty patch: nothing changed, the diff timed out, or the old
            # content was too large to diff — the record does not say which, so not zero lines.
            if rp.seq(tool, "Write") and not hunks:
                t.lines_known = False
        else:
            t.lines_known = False
    if m.is_true("userModified"):
        t.user_modified = 1
    if m.is_true("staleRecovered"):
        t.stale_recovered = 1
    if m.is_true("contentNotInModelContext"):
        t.not_in_context = 1
    if m.is_true("memdirStamped"):
        t.memory = 1
    return t


# Codex: CodexEdits

def edit_absolute(path, cwd):
    """`EditPaths.absolute`: an absolute path as the record wrote it; a relative one under `cwd`, with `.` and `..`
    resolved and nothing respelled. None for an empty path, or a relative one with no absolute folder to stand in."""
    if path == "":
        return None
    if rp.has_prefix(path, "/"):
        return path
    if cwd is None or not rp.has_prefix(cwd, "/"):
        return None
    parts = []
    for part in rp.gsplit(cwd, "/") + rp.gsplit(path, "/"):
        if rp.seq(part, "."):
            continue
        if rp.seq(part, ".."):
            if parts:
                parts.pop()
            continue
        parts.append(part)
    return "/" + "/".join(parts)


def codex_is_file_change(b):
    head = b[:400]
    return b'"type":"FileChange"' in head and b'"item_completed"' in head


def codex_absolute(path, cwd):
    """`CodexEdits.absolute`."""
    return edit_absolute(path, cwd)


def codex_item(b):
    """The `item` of an `item_completed` line whose head names a `FileChange`, read out of the line on its own."""
    if not codex_is_file_change(b):
        return None
    raws = rp.raw_values(b, b"item", limit=1)
    if not raws:
        return None
    item = rp._loads(raws[0])
    return item if isinstance(item, dict) and rp._valid(item, raws[0]) else None


def codex_changes(item, cwd):
    """`CodexEdits.changes(_:cwd:)`: [(path, Tally)] for a `FileChange` item, or None for anything else."""
    if not rp.is_(rp.sstr(item, "type"), "FileChange") or not isinstance(item.get("changes"), dict):
        return None
    changes = item["changes"]
    completed = rp.is_(rp.sstr(item, "status"), "completed")
    out = []
    for key in sorted(changes, key=rp.canon):
        change = changes[key]
        if not isinstance(change, dict):
            continue
        path = codex_absolute(key, cwd)
        if path is None:
            continue
        t = Tally()
        if not completed:                       # failed, declined, or no status at all
            t.failed = 1
            out.append((path, t))
            continue
        kind = rp.sstr(change, "type")
        if rp.is_(kind, "add"):
            t.creates = 1
            if isinstance(change.get("content"), str):
                t.created_lines = count_lines(change["content"])
            else:
                t.lines_known = False
        elif rp.is_(kind, "delete"):
            t.deletes = 1
            if isinstance(change.get("content"), str):
                t.lines_removed = count_lines(change["content"])
            else:
                t.lines_known = False
        elif rp.is_(kind, "update"):
            # An update whose diff is empty says a patch was applied and holds no line of it.
            if isinstance(change.get("unified_diff"), str) and change["unified_diff"] != "":
                t.lines_added, t.lines_removed = unified_diff_lines(change["unified_diff"])
            else:
                t.lines_known = False
            moved = change.get("move_path")
            destination = codex_absolute(moved, cwd) if isinstance(moved, str) and moved != "" else None
            if destination is not None:         # the file is where the patch moved it
                t.moves = 1
                out.append((destination, t))
                continue
            t.edits = 1
        else:
            continue
        out.append((path, t))
    return out


class EditLog:
    """`FileEditLog`: the files one transcript's walk has seen changed, held to a cap."""

    def __init__(self):
        self.tallies = {}
        self.beyond = 0
        self._dropped = set()

    def add(self, tally, path, place, at, line):
        raw = path.encode("utf-8", "surrogatepass")
        if len(raw) > LONGEST_PATH or b"\0" in raw:      # names no file this Mac can hold: not booked at all
            return
        tally.place, tally.last_at, tally.last_line = place, at, line
        tally.changed_at = at if tally.was_changed else None
        key = rp.canon(path)
        existing = self.tallies.get(key)
        if existing is not None:
            self.tallies[key] = existing.plus(tally)
        elif len(self.tallies) < FILE_LIMIT:
            self.tallies[key] = tally
        elif tally.was_changed and len(self._dropped) < 100_000 and key not in self._dropped:
            self._dropped.add(key)                       # past the cap only files changed are counted
            self.beyond += 1


SUMMARY_FIELDS = ("files", "created", "deleted", "lines_added", "lines_removed", "created_lines", "lines_known",
                  "outside_project", "in_agent_home", "in_memory", "failed_calls", "failed_only", "held")


def edit_summary(edits):
    """`EditSummary.init`: a session's changes in a few numbers."""
    s = dict.fromkeys(SUMMARY_FIELDS, 0)
    s["lines_known"] = True
    for t in edits.values():
        s["failed_calls"] += t.failed
        s["held"] += t.held
        if not t.was_changed:
            if t.failed > 0:
                s["failed_only"] += 1
            continue
        s["files"] += 1
        s["created"] += 1 if t.creates > 0 else 0
        s["deleted"] += 1 if t.deletes > 0 else 0
        s["lines_added"] += t.lines_added
        s["lines_removed"] += t.lines_removed
        s["created_lines"] += t.created_lines
        if not t.lines_known:
            s["lines_known"] = False
        if t.place == "agentHome":
            s["in_agent_home"] += 1
        elif t.place != "insideProject":
            s["outside_project"] += 1
        if t.memory > 0:
            s["in_memory"] += 1
    return s


# ─── Core/Sessions/RecordedOutcomes.swift ─────────────────────────────────────────────────────────────────────────────

class Outcomes(rp.Outcomes):
    """`RecordedOutcomes`, with what the handoff plan added to it: the edit log and the line of the last reply."""

    def __init__(self, home, homes):
        super().__init__(home)
        self.homes = homes
        self.edits = EditLog()
        self.last_reply_line = None
        self.line = 0

    def note_claude_reply(self, line=None):
        super().note_claude_reply()
        if line is not None:
            self.last_reply_line = line

    def note_codex_reply(self, line):
        self.last_reply_line = line

    def note_auto_continue(self, step, content="", at=None):
        before = len(self.endings)
        super().note_auto_continue(step, content, at)
        if len(self.endings) > before:          # an armed notice kept as a limit ending of its own
            self.endings[-1].record = self.line

    def note_claude_edit(self, tool, path, result, is_error, input_edits, cwd, project, at, line):
        """`noteClaudeEdit`: the path the tool's own record names, where it names one; the one the model asked for
        otherwise. Returns (path, tally, place) as booked, or None."""
        named = rp.nonempty(claude_file_path(result))
        if named is None:
            named = rp.nonempty(path) if path is not None else None
        if named is None:
            return None
        absolute = edit_absolute(named, cwd)
        if absolute is None:
            return None
        tally = claude_tally(tool, result, is_error, input_edits)
        place = edit_place(absolute, project, self.home, self.homes)
        self.edits.add(tally, absolute, place, at, line)
        return absolute, tally, place

    def note_codex_changes(self, changes, project, at, line):
        for path, tally in changes:
            self.edits.add(tally, path, edit_place(path, project, self.home, self.homes), at, line)


class Rec:
    """The handoff-plan fields of one `SessionRecord`; None is "not read", as the app keeps it."""
    __slots__ = ("agent", "session_id", "path", "parent", "started", "ended", "project", "full", "edits", "beyond",
                 "endings", "last_reply", "lines_added", "lines_removed", "version", "is_run", "raw", "lines", "in_full_rule",
                 "tail_without_counter")

    def __init__(self, agent, session_id, path):
        self.agent, self.session_id, self.path = agent, session_id, path
        self.parent = self.started = self.ended = None
        self.project = ""
        self.full = False
        self.edits = self.beyond = self.endings = self.last_reply = None
        self.lines_added = self.lines_removed = self.version = None
        self.is_run = False
        self.raw = C()
        self.lines = 0
        self.in_full_rule = None
        self.tail_without_counter = False

    @property
    def id(self):
        return "%s|%s" % (self.agent, self.session_id)

    @property
    def files_changed(self):
        """`SessionRecord.filesChanged`."""
        if self.edits is None:
            return None
        return sum(1 for t in self.edits.values() if t.was_changed) + (self.beyond or 0)

    @property
    def last_turn_ending(self):
        """`SessionRecord.lastTurnEnding`: the newest ending, when no reply of the model's follows it."""
        if not self.endings:
            return None
        last = self.endings[-1]
        if self.last_reply is not None and self.last_reply > last.record:
            return None
        return last


class Env:
    """Where the readers look, and what a path is placed against."""

    def __init__(self, home, claude_root=None, codex_root=None, copilot_root=None):
        self.home = home
        self.homes = agent_homes(home, claude_root, codex_root, copilot_root)


# ─── Claude Code: ClaudeTranscripts.parseWithReadStatus ───────────────────────────────────────────────────────────────

_TOOL_USE_ID = re.compile(rb'"tool_use_id"\s*:\s*"((?:[^"\\]|\\.)*)"')


def child_metadata(path):
    """`ClaudeTranscripts.childMetadata`: what Claude Code recorded next to a spawned run's transcript."""
    try:
        with open(path[:-len(".jsonl")] + ".meta.json", "rb") as f:
            d = rp.jsonc_object(f.read())
    except OSError:
        return {}
    if d is None:
        return {}
    is_fork = rp.sbool(d, "isFork") is True or rp.is_(rp.sstr(d, "agentType"), "fork")
    return {"fork": rp.nonempty(rp.sstr(d, "toolUseId")) if is_fork else None, "parentAgentId": rp.sstr(d, "parentAgentId"),
            "worktreePath": rp.sstr(d, "worktreePath")}


def _names_edit_tool(b, names):
    """Whether a result line answers a call of an edit tool: the only result lines the edit reader opens."""
    for m in _TOOL_USE_ID.finditer(b):
        raw = m.group(1)
        if b"\\" in raw:
            tid = rp._loads(b'"' + raw + b'"')
            if not isinstance(tid, str):
                return True                     # unreadable id: let the reader decide
        else:
            tid = raw.decode("utf-8", "replace")
        name = names.get(tid)
        if name is not None and rp.canon(name) in EDIT_TOOLS:
            return True
    return False


def _note_tool_uses(blocks, names):
    for x in blocks or []:
        if rp.is_(rp.sstr(x, "type"), "tool_use"):
            tid = rp.sstr(x, "id")
            if tid is not None:
                name = rp.sstr(x, "name")
                names[tid] = name if name is not None else "?"


def _count_claude_call(raw, tool, own, is_error, booked):
    """Counts outside the app's categories, for the plan's R-numbers: one row per result of an edit tool."""
    raw["results of " + tool] += 1
    if booked is None:
        raw["results not booked (no path)"] += 1
        return
    _, t, place = booked
    raw["calls placed " + place] += 1
    if t.failed:
        raw["failed: string result" if own is FAILURE and not is_error else
            "failed: is_error" + (", string result" if own is FAILURE else ", no toolUseResult" if own is None else ", object result")] += 1
        return
    if t.held:
        raw["held (staged)"] += 1
        return
    if not isinstance(own, Members):
        raw["no toolUseResult of its own"] += 1
        return
    hunks = own.array("structuredPatch")
    patch = "no structuredPatch" if hunks is None else "an empty structuredPatch" if not hunks else "a structuredPatch"
    if t.creates:
        raw["creates"] += 1
        raw["creates with " + patch] += 1
    else:
        raw["whole-file updates (Write)" if rp.seq(tool, "Write") else "edits (%s)" % tool] += 1
        raw["non-creates with " + patch] += 1
    for flag in ("userModified", "staleRecovered", "contentNotInModelContext", "memdirStamped"):
        if flag in own.m:
            raw["results carrying the key " + flag] += 1


def read_claude(path, parent, env, stats):
    """One transcript or spawned run, walked the way `parseWithReadStatus` walks it. None when it holds no line."""
    stem = os.path.basename(path)[:-len(".jsonl")]
    session_id = stem if parent is None else "%s:%s" % (parent, stem)
    meta = child_metadata(path) if parent is not None else {}
    fork = meta.get("fork")
    copied_through = rp.fork_spawn_record(path, fork) if fork else 0
    out = Outcomes(env.home, env.homes)
    cwd = version = None
    title = ""
    fork_open = False
    lines = 0
    started = ended = copied_until = None
    names, paths, multi = {}, {}, {}      # tool_use id → its tool, the file its input named, a MultiEdit's edit count
    raw = C()
    unused = C()

    def seen(ts):
        nonlocal started, ended
        if ts is not None:
            started = ts if started is None else min(started, ts)
            ended = ts if ended is None else max(ended, ts)

    try:
        for b in rp.lines_of(path):
            lines += 1
            out.line = lines
            line = rp.Line(b)
            if lines <= copied_through:           # a fork's copy of its spawner's history
                if rp.N_ASSISTANT in b or cwd is None or version is None:
                    d = line.obj()
                    if d is not None:
                        if cwd is None:
                            cwd = rp.sstr(d, "cwd")
                        if version is None:
                            version = rp.sstr(d, "version")
                        message = d.get("message")
                        _note_tool_uses(rp.dict_list(message.get("content")) if isinstance(message, dict) else None, names)
                continue
            if rp.N_FORKED_FROM in b:             # a `/branch` copy of the conversation it branched from
                ts = rp.timestamp_in(b)
                if ts is not None:
                    copied_until = ts if copied_until is None else max(copied_until, ts)
                if cwd is None or version is None:
                    d = line.obj()
                    if d is not None:
                        if cwd is None:
                            cwd = rp.sstr(d, "cwd")
                        if version is None:
                            version = rp.sstr(d, "version")
                continue
            is_a, is_u = rp.N_ASSISTANT in b, rp.N_USER in b
            if is_a and is_u:
                k = line.top_string("type")
                is_a, is_u = rp.is_(k, "assistant"), rp.is_(k, "user")
            if is_u:
                fork_open = False
            if not is_a and not is_u:
                fork_open, title = rp._claude_other(line, out, fork_open, title, unused)
                continue
            if is_u and rp.N_TOOL_USE_ID in b:    # tool results
                at = rp.timestamp_in(b)
                seen(at)
                if not _names_edit_tool(b, names):
                    continue                      # nothing below can book anything
                message = line.top_object("message")
                blocks = rp.dict_list(message.get("content")) if message is not None else None
                if blocks is None:
                    continue
                results = sum(1 for x in blocks if rp.is_(rp.sstr(x, "type"), "tool_result"))
                if results > 1:
                    raw["edit-result lines with more than one tool_result"] += 1
                result = _UNREAD
                given = False
                for x in blocks:
                    if not rp.is_(rp.sstr(x, "type"), "tool_result"):
                        continue
                    use = rp.sstr(x, "tool_use_id")
                    name = names.get(use, "unknown") if use is not None else "unknown"
                    asked = paths.get(use) if use is not None else None
                    if rp.canon(name) not in EDIT_TOOLS:
                        continue
                    if result is _UNREAD:
                        result = claude_result(line)
                    # A line holds one `toolUseResult`: this block's when it is the line's only result, or when it
                    # names the file this call asked for — and then the first such block's alone.
                    named = results == 1 or (asked is not None and not given and rp.seq(claude_file_path(result), asked))
                    own = result if named else None
                    if named:
                        given = True
                    # The path that is booked is the record's own `filePath` where it has one, the asked path
                    # otherwise: either may be the relative one, and a relative one is relative to the folder this
                    # record names. A record whose own folder is not absolute leaves the session's in place.
                    folder = cwd
                    booked_path = claude_file_path(own) or asked
                    if booked_path is not None and not rp.has_prefix(booked_path, "/"):
                        record_cwd = line.top_string("cwd")
                        if record_cwd is not None and rp.has_prefix(record_cwd, "/"):
                            folder = record_cwd
                    is_error = rp.sbool(x, "is_error") is True
                    count = multi.pop(use, 1) if use is not None else 1
                    booked = out.note_claude_edit(name, asked, own, is_error, count, folder, cwd, at, lines)
                    _count_claude_call(raw, name, own, is_error, booked)
                continue
            d = line.obj()
            if d is None:
                continue
            if cwd is None and rp.sstr(d, "cwd") is not None:
                cwd = d["cwd"]
            if version is None:
                version = rp.sstr(d, "version")
            message = d.get("message")
            if is_a and fork_open and isinstance(message, dict):
                blocks = rp.dict_list(message.get("content"))
                if blocks is not None and any(rp.is_(rp.sstr(x, "type"), "tool_use")
                                              and (rp.is_(rp.sstr(x, "name"), "Agent") or rp.is_(rp.sstr(x, "name"), "Task")) for x in blocks):
                    _note_tool_uses(blocks, names)
                    continue                      # the copy of the turn that spawned this fork
            if parent is None:
                sid = rp.sstr(d, "sessionId")
                if sid is not None and not rp.has_prefix(session_id, "agent-"):
                    session_id = sid
            ts = rp.claude_date(rp.sstr(d, "timestamp"))
            seen(ts)
            if not isinstance(message, dict):
                continue
            if is_a:
                if rp.sbool(d, "isApiErrorMessage") is True:
                    e = rp.claude_api_error(d, rp.claude_text(d))
                    e.record = lines
                    out.note_claude_api_error(e)
                elif not rp.is_(rp.sstr(message, "model"), "<synthetic>") and isinstance(message.get("usage"), dict):
                    out.note_claude_reply(lines)
                if isinstance(message.get("usage"), dict):
                    out.wants_deferred = False
                for x in rp.dict_list(message.get("content")) or []:
                    if not rp.is_(rp.sstr(x, "type"), "tool_use"):
                        continue
                    name = rp.sstr(x, "name")
                    name = name if name is not None else "?"
                    inp = rp.sdict(x, "input") or {}
                    tid = rp.sstr(x, "id")
                    if tid is not None:
                        names[tid] = name
                        asked = rp.sstr(inp, "file_path")
                        if asked is None:
                            asked = rp.sstr(inp, "notebook_path")
                        if asked is not None:
                            paths[tid] = asked
                        if rp.is_(name, "MultiEdit") and isinstance(inp.get("edits"), list):
                            multi[tid] = len(inp["edits"])
                    if rp.canon(name) in EDIT_TOOLS:
                        raw["tool_use " + rp.canon(name)] += 1
                        asked = rp.sstr(inp, "file_path") or rp.sstr(inp, "notebook_path")
                        if asked is not None and not asked.startswith("/"):
                            raw["tool_use inputs naming a relative path"] += 1
                    elif rp.is_(name, "Bash"):
                        command = rp.sstr(inp, "command")
                        if command is not None:
                            raw["Bash calls"] += 1
                            if " > " in command or " >> " in command or "sed -i" in command or "tee " in command:
                                raw["Bash calls with a redirect, sed -i or tee"] += 1
            else:
                out.note_claude_input()
                if rp.sbool(d, "isMeta") is True or rp.sbool(d, "isCompactSummary") is True:
                    continue
                content = message.get("content")
                if isinstance(content, str):
                    text = content
                else:
                    blocks = rp.dict_list(content)
                    text = "\n".join(x["text"] for x in blocks if isinstance(x.get("text"), str)) if blocks is not None else ""
                if text == "" or rp.has_prefix(text, "<command-name>"):
                    continue
                e = rp.claude_interruption(text)
                if e is not None:
                    e.at = ts
                    e.record = lines
                    out.endings.append(e)
    except OSError:
        stats["unreadable files"] += 1
    stats["lines"] += lines
    if lines == 0:
        return None
    if started is None and copied_until is not None:   # a branch that has done nothing yet is dated where it branched
        started = ended = copied_until
    rec = Rec("claude", session_id, path)
    rec.lines = lines
    rec.is_run = parent is not None
    if parent is not None:
        spawner = meta.get("parentAgentId")
        rec.parent = parent if spawner is None else "%s:%s" % (parent, spawner if rp.has_prefix(spawner, "agent-") else "agent-" + spawner)
    worktree = meta.get("worktreePath")
    in_worktree = worktree is not None and cwd is not None and (rp.seq(cwd, worktree) or rp.has_prefix(cwd, worktree + "/"))
    if cwd is not None and not in_worktree:
        rec.project = cwd
    else:
        rec.project = os.path.basename(os.path.dirname(path)).replace("-", "/") if parent is None else ""
    rec.started, rec.ended = started, ended
    rec.full = True
    rec.edits = out.edits.tallies
    rec.beyond = out.edits.beyond if out.edits.beyond > 0 else None
    rec.endings = out.endings
    rec.last_reply = out.last_reply_line
    rec.lines_added, rec.lines_removed = out.lines_added, out.lines_removed
    rec.version = version
    rec.raw = raw
    return rec


def file_history_counts(claude_root):
    root = os.path.join(claude_root, "file-history")
    if not os.path.isdir(root):
        return {"present": False}
    folders = files = 0
    for name in os.listdir(root):
        p = os.path.join(root, name)
        if os.path.isdir(p):
            folders += 1
            for _, _, fn in os.walk(p):
                files += len(fn)
    return {"present": True, "session_folders": folders, "files": files}


# ─── Codex: CodexSessions.indexed ─────────────────────────────────────────────────────────────────────────────────────

REPLAY_WINDOW = 2.0
FULL_READ_BYTES = 60_000_000
FULL_READ_DAYS = 14
TAIL_BYTES = 256 * 1024
_ROLE_ASSISTANT = re.compile(rb'"role"\s*:\s*"assistant"')
N_IAC = b'"inter_agent_communication_metadata"'


def reads_in_full(size, updated_at, now):
    """`CodexSessions.readsInFull`."""
    return size < FULL_READ_BYTES and updated_at > now - FULL_READ_DAYS * 86_400


def tail_of(path, n=TAIL_BYTES):
    """`JSONL.tail(of:bytes:)`: the last `n` bytes, from the first whole line in them."""
    with open(path, "rb") as f:
        size = f.seek(0, 2)
        start = size - n if size > n else 0
        f.seek(start - 1 if start > 0 else 0)
        data = f.read((size - start) + (1 if start > 0 else 0))
    if start == 0:
        return data
    k = data.find(b"\n")
    return b"" if k < 0 else data[k + 1:]


def read_codex(path, env, in_full, stats):
    """One rollout, walked the way `CodexSessions.indexed(_:readInFull:)` walks a thread listed by its file."""
    tid = os.path.basename(path)[:-len(".jsonl")][-36:]
    rec = Rec("codex", tid, path)
    try:
        st = os.stat(path)
    except OSError:
        return rec
    mtime = st.st_mtime_ns / 1e9
    started = ended = mtime                        # the thread's `created_at` and `updated_at`, which this script does not read
    parent = forked = meta = None
    head = rp.first_line(path)
    if head is not None:
        d = rp.Line(head).obj()
        p = rp.sdict(d, "payload") if d is not None else None
        if p is not None:
            pid, fid = rp.sstr(p, "parent_thread_id"), rp.sstr(p, "forked_from_id")
            parent = pid if pid is not None and not rp.seq(pid, tid) else None
            forked = fid if fid is not None and not rp.seq(fid, tid) else None
            meta = rp.iso_fractional(rp.sstr(p, "timestamp") or "")
    out = Outcomes(env.home, env.homes)
    cwd = ""                                       # the database's cwd; `session_meta`'s replaces it in a full read
    in_copied = forked is not None and parent is None and meta is not None
    limit = meta + REPLAY_WINDOW if meta is not None else None
    in_replay = parent is not None and meta is not None
    turn_cwd = None
    saw_meta = False
    last_counter = None                            # the timestamp string of the last `token_count` that carries `info`
    saw_counter = False
    index = 0
    raw = C()
    complete = True

    def leaves(d):
        nonlocal in_copied
        if in_copied and limit is not None:
            ts = rp.iso_fractional(rp.sstr(d, "timestamp") or "")
            if ts is not None and ts > limit:
                in_copied = False

    def payload_of(b):
        d = rp.Line(b).obj()
        p = rp.sdict(d, "payload") if d is not None else None
        return d, p

    def walk(source):
        nonlocal index, in_copied, in_replay, turn_cwd, saw_meta, last_counter, saw_counter, cwd, started, ended
        for b in source:
            index += 1
            if in_replay and index > 1:
                if N_IAC in b and rp.is_(rp.sstr(rp.Line(b).obj() or {}, "type"), "inter_agent_communication_metadata"):
                    in_replay = False
                elif limit is not None:
                    ts = rp.timestamp_in(b)
                    if ts is not None and ts > limit:
                        in_replay = False
            if b'"token_count"' in b:
                d, p = payload_of(b)
                if p is not None and isinstance(p.get("info"), dict):
                    saw_counter = saw_counter or isinstance(p["info"].get("total_token_usage"), dict)
                    last_counter = rp.sstr(d, "timestamp")
                    leaves(d)
                continue
            if not in_full:
                continue
            head120 = b[:120]
            is_event = b'"type":"event_msg"' in head120
            if is_event and (b'"task_complete"' in b or b'"turn_aborted"' in b):
                d, p = payload_of(b)
                if p is not None:
                    leaves(d)
                    if not in_copied and not in_replay:
                        at = rp.iso_fractional(rp.sstr(d, "timestamp") or "")
                        e = rp.codex_complete(p, at) or rp.codex_aborted(p)
                        if e is not None:
                            e.at = at
                            e.record = index
                            out.endings.append(e)
                    continue
            if b'"type":"compacted"' in head120:
                if in_copied:
                    d, p = payload_of(b)
                    if p is not None:
                        leaves(d)
                        continue
                else:
                    continue                       # a compaction: nothing this script counts
            if is_event and codex_is_file_change(b):    # a patch Codex applied, declined or failed
                at = rp.timestamp_in(b)
                if in_copied and limit is not None and at is not None and at > limit:
                    in_copied = False
                if in_copied or in_replay:
                    raw["FileChange items not the thread's own (copied or replayed)"] += 1
                    continue
                item = codex_item(b)
                changes = codex_changes(item, turn_cwd if turn_cwd is not None else cwd) if item is not None else None
                if changes is not None:
                    out.note_codex_changes(changes, cwd, at, index)
                _count_codex_item(raw, item, changes, at, turn_cwd, cwd)
                continue
            if is_event:
                executed = rp.codex_executed_line(b)
                if executed is not None:
                    at = rp.timestamp_in(b)
                    if in_copied and limit is not None and at is not None and at > limit:
                        in_copied = False
                    if not in_copied and not in_replay:
                        raw["CommandExecution items"] += 1
                        text = executed[0]
                        if " > " in text or " >> " in text or "sed -i" in text or "tee " in text:
                            raw["CommandExecution items with a redirect, sed -i or tee"] += 1
                    continue
            if b'"session_meta"' in b:
                d, p = payload_of(b)
                if p is not None:
                    if not saw_meta:
                        saw_meta = True
                        c = rp.sstr(p, "cwd")
                        if c:
                            cwd = c
                        ts = rp.sstr(p, "timestamp")
                        dt = rp.iso_fractional(ts) if ts is not None else None
                        if dt is not None:
                            started = dt
                        rec.version = rp.sstr(p, "cli_version")
                    continue
            if b'"turn_context"' in b:
                d, p = payload_of(b)
                if p is not None:
                    leaves(d)
                    if not in_copied:
                        c = rp.nonempty(rp.sstr(p, "cwd"))
                        if c is not None:
                            turn_cwd = c
                    continue
            if b'"response_item"' in b:
                patchy = b"apply_patch" in b
                if not in_copied and not patchy and _ROLE_ASSISTANT.search(b) is None:
                    continue                       # only a reply, or the prefix's end, changes anything below
                d, p = payload_of(b)
                if p is not None:
                    leaves(d)
                    if in_copied:
                        continue
                    kind = rp.sstr(p, "type")
                    if rp.is_(kind, "message"):
                        if rp.is_(rp.sstr(p, "role"), "assistant") and not in_replay:
                            out.note_codex_reply(index)
                    elif patchy and not in_replay and (rp.is_(kind, "custom_tool_call") or rp.is_(kind, "function_call")):
                        if rp.is_(rp.sstr(p, "name"), "apply_patch"):
                            raw["calls of a patch tool"] += 1
                        elif rp.is_(rp.sstr(p, "name"), "exec") and "apply_patch" in (rp.sstr(p, "input") or ""):
                            raw["exec inputs mentioning apply_patch"] += 1
                    continue
            if b'"user_message"' in b:
                d, p = payload_of(b)
                if p is not None and rp.is_(rp.sstr(p, "type"), "user_message"):
                    leaves(d)
                    if in_copied:
                        continue
                    dt = rp.iso_fractional(rp.sstr(d, "timestamp") or "")
                    if dt is not None:
                        ended = max(ended, dt)
                    continue
            if b'"UserMessage"' in b:
                d, p = payload_of(b)
                if (p is not None and rp.is_(rp.sstr(d, "type"), "event_msg") and rp.is_(rp.sstr(p, "type"), "item_completed")
                        and rp.is_(rp.sstr(rp.sdict(p, "item") or {}, "type"), "UserMessage")):
                    leaves(d)
                    if in_copied:
                        continue
                    dt = rp.iso_fractional(rp.sstr(d, "timestamp") or "")
                    if dt is not None:
                        ended = max(ended, dt)
                    continue

    try:
        if in_full:
            walk(rp.lines_of(path))
        else:
            walk(x for x in tail_of(path).split(b"\n") if x)
    except OSError:
        complete = False
        stats["unreadable files"] += 1
    stats["lines"] += index
    if last_counter is not None:
        dt = rp.iso_fractional(last_counter)
        if dt is not None:
            ended = max(ended, dt)
    rec.lines = index
    rec.parent = parent
    rec.project = cwd
    rec.started, rec.ended = started, ended
    rec.raw = raw
    rec.full = in_full and complete
    rec.tail_without_counter = not in_full and not saw_counter
    if rec.full:                                   # a rollout read from its tail carries no account of its edits
        rec.edits = out.edits.tallies
        rec.beyond = out.edits.beyond if out.edits.beyond > 0 else None
        rec.endings = out.endings
        rec.last_reply = out.last_reply_line
    return rec


def _count_codex_item(raw, item, changes, at, turn_cwd, cwd):
    """Counts outside the app's categories, for the plan's R-numbers: one row per `FileChange` item of the thread's own."""
    raw["FileChange items"] += 1
    if item is None:
        raw["FileChange items unreadable"] += 1
        return
    status = item.get("status", _ABSENT)
    raw["status " + (status if isinstance(status, str) and status in ("completed", "failed", "declined") else
                     "absent" if status is _ABSENT else "other")] += 1
    if at is None:
        raw["FileChange items without a time"] += 1
    m = item.get("changes")
    if not isinstance(m, dict):
        raw["FileChange items whose changes are not a map"] += 1
        return
    for key, change in m.items():
        kind = change.get("type") if isinstance(change, dict) else None
        raw["change " + (kind if kind in ("add", "delete", "update") else "of another type")] += 1
        if isinstance(change, dict) and isinstance(change.get("move_path"), str) and change["move_path"]:
            raw["updates with a move_path"] += 1
        if key.startswith("/"):
            raw["change paths absolute"] += 1
        else:
            raw["change paths relative"] += 1
            raw["change paths relative, turn_context.cwd " + ("known" if turn_cwd else "unknown, thread cwd " + ("known" if cwd else "unknown"))] += 1


# ─── Listing ──────────────────────────────────────────────────────────────────────────────────────────────────────────

def read_all_claude(projects_root, cutoff, env, stats):
    top, kids = rp.claude_files(projects_root, cutoff)
    records = []
    for path, parent in top + kids:
        r = read_claude(path, parent, env, stats)
        if r is not None:
            records.append(r)
    return records, len(top), len(kids)


def read_all_codex(codex_root, cutoff, env, now, stats):
    """Every rollout twice, as the app can read it: (read in full, read by the app's own rule)."""
    every, app = [], []
    for path, _ in rp.codex_files(codex_root, cutoff):
        try:
            st = os.stat(path)
        except OSError:
            continue
        rule = reads_in_full(st.st_size, st.st_mtime_ns / 1e9, now)
        full = read_codex(path, env, True, stats)
        full.in_full_rule = rule
        every.append(full)
        if rule:
            app.append(full)
        else:
            tail = read_codex(path, env, False, C())
            tail.in_full_rule = False
            tail.version = full.version
            app.append(tail)
    return every, app


# ─── The tree: SessionIndexer.rollUpChildren, RunRoots.map, EditFacts.trees and askings, EditRollup.files ─────────────

def first_of_each(records):
    """Duplicate identities keep their first record, as `rollUpChildren` and `RunRoots.map` keep it."""
    seen, out = set(), []
    for r in records:
        if r.id not in seen:
            seen.add(r.id)
            out.append(r)
    return out


def files_changed_in_tree(records):
    """`rollUpChildren`'s `filesChangedInTree`: record id → distinct files it and everything under it changed."""
    by_id = {r.id: r for r in records}
    child_ids = collections.defaultdict(list)
    for r in records:
        if r.parent is not None:
            child_ids["%s|%s" % (r.agent, r.parent)].append(r.id)
    out = {r.id: r.files_changed for r in records}
    for rid in child_ids:
        r = by_id.get(rid)
        if r is None or r.edits is None:
            continue
        paths = {p for p, t in r.edits.items() if t.was_changed}
        beyond = r.beyond or 0
        stack, seen = list(child_ids[rid]), {rid}
        while stack:
            cid = stack.pop()
            child = by_id.get(cid)
            if cid in seen or child is None:
                continue
            seen.add(cid)
            paths.update(p for p, t in (child.edits or {}).items() if t.was_changed)
            beyond += child.beyond or 0
            stack.extend(child_ids.get(cid, []))
        out[rid] = len(paths) + beyond
    return out


def run_roots(records):
    """`RunRoots.map`: record id → its top-level session's record id."""
    by_id = {}
    for r in records:
        by_id.setdefault(r.id, r)
    out = {}
    for r in records:
        if r.id in out:
            continue
        current, path, positions = r.id, [], {}
        while True:
            if current in out:
                for i in path:
                    out[i] = out[current]
                break
            if current in positions:
                cycle = positions[current]
                for i in path[cycle:]:
                    out[i] = i
                for i in path[:cycle]:
                    out[i] = current
                break
            positions[current] = len(path)
            path.append(current)
            rec = by_id.get(current)
            up = by_id.get("%s|%s" % (rec.agent, rec.parent)) if rec is not None and rec.parent is not None else None
            if up is None:
                for i in path:
                    out[i] = current
                break
            current = up.id
    return out


def trees(records, roots):
    """`EditFacts.trees`: each top-level session with every record under it."""
    members = collections.defaultdict(list)
    order = []
    for r in records:
        root = roots.get(r.id, r.id)
        if root == r.id:
            order.append(r)
        members[root].append(r)
    return [(r, members.get(r.id) or [r]) for r in order]


def rollup_files(root, members):
    """`EditRollup.files`: path → [tally, the records holding an edit of it], or None when none was read for edits."""
    by_path = {}
    any_read = False
    others = sorted((m for m in members if m.id != root.id),
                    key=lambda m: (m.started if m.started is not None else DISTANT_PAST, m.id))
    for rec in [root] + others:
        if rec.edits is None:
            continue
        any_read = True
        for path, tally in rec.edits.items():
            f = by_path.get(path)
            if f is not None:
                f[0] = f[0].plus(tally)
                if rec.id not in f[1]:
                    f[1].append(rec.id)
            else:
                by_path[path] = [tally, [rec.id]]
    return by_path if any_read else None


class Asking:
    """`GitPass.Asking`: one session's files, the session and its runs folded together."""
    __slots__ = ("session", "at", "files", "root")

    def __init__(self, session, at, files, root):
        self.session, self.at, self.files, self.root = session, at, files, root


def askings(records, roots, now, days):
    """`EditFacts.askings`: every top-level session inside the window that changed a file."""
    since = now - days * 86_400
    out = []
    for root, members in trees(records, roots):
        anchor = root.ended if root.ended is not None else root.started      # `EditFacts.anchor`: its last record
        if anchor is None or anchor < since:
            continue
        files = rollup_files(root, members)
        if files is None or not any(f[0].was_changed for f in files.values()):
            continue
        out.append(Asking(root.id, anchor, {p: f[0] for p, f in files.items()}, root))
    return out


# ─── Core/Sessions/GitState.swift ─────────────────────────────────────────────────────────────────────────────────────

GIT_GLOBAL = ["--no-optional-locks", "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.quotepath=false",
              "-c", "core.precomposeunicode=true"]
GIT_STATUS = GIT_GLOBAL + ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=all"]
GIT_SUBCOMMANDS = ("status", "ls-files", "log")
STATUS_TIMEOUT, TRACKED_TIMEOUT, LOG_TIMEOUT = 10, 10, 60
TRACKED_BATCH = 200
CHECKOUT_LIMIT = 50
CONCURRENCY = 4
LOG_REACH = 400 * 86_400
COMMIT_SLACK = 2
PASS_BUDGET = 45                       # GitPass.budget: seconds after which no further checkout is started
PROTECTED_NAMES = ("Desktop", "Documents", "Downloads")       # ProtectedFolder.displayName
GUARDED_LIBRARY = ("Library/CloudStorage", "Library/Mobile Documents", "Library/Containers", "Library/Group Containers")


def git_tracked(paths, decomposed=False):
    """`GitCommands.tracked`. The app's `Process` hands git its arguments decomposed, and `core.precomposeunicode=true`
    has git put them back together; this script hands them over composed, which comes to the same. For an index whose
    own names are decomposed the app asks once more with that switched off — and here the names are decomposed first
    (NFD, where the app's are the file system's own decomposition, which leaves a few ranges alone)."""
    if decomposed:
        return (GIT_GLOBAL + ["-c", "core.precomposeunicode=false", "--literal-pathspecs", "ls-files", "-z", "--"]
                + [unicodedata.normalize("NFD", p) for p in paths])
    return GIT_GLOBAL + ["--literal-pathspecs", "ls-files", "-z", "--"] + list(paths)


def git_log(since, as_filter=True):
    """`GitCommands.log`: `-c` so a merge lists what it changed; `--since-as-filter` (git 2.37) so one commit stamped by
    a slow clock hides nothing newer, `--since` for an older git."""
    return GIT_GLOBAL + ["-c", "log.showSignature=false", "log", "-c", "--since%s=%d" % ("-as-filter" if as_filter else "", int(since)),
                         "--no-renames", "--name-only", "--format=%x01%ct", "-z"]


def git_environment(base):
    """`GitCommands.environment`: no optional locks, no prompt, plain words — and no remote reached."""
    env = dict(base)
    env["GIT_OPTIONAL_LOCKS"] = "0"
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GIT_NO_LAZY_FETCH"] = "1"
    env["GIT_ALLOW_PROTOCOL"] = ""
    env["LC_ALL"] = "C"
    return env


def _nfc(b):
    return unicodedata.normalize("NFC", b.decode("utf-8", "replace"))


def parse_status(data, wanted=None):
    """`GitState.parseStatus`: `XY path` entries, NUL-separated; a rename or copy is followed by the path it came from."""
    out = {}
    parts = data.split(b"\0")
    i = 0
    while i < len(parts):
        entry = parts[i]
        i += 1
        if len(entry) < 4:
            continue
        code = entry[:2].decode("utf-8", "replace")
        path = _nfc(entry[3:])
        if "R" in code or "C" in code:
            i += 1
        if wanted is None or path in wanted:
            out[path] = code
    return out


def parse_tracked(data):
    """`GitState.parseTracked`."""
    return {_nfc(x) for x in data.split(b"\0") if x}


def parse_log(data, wanted=None):
    """`GitState.parseLog`: a `\\x01<seconds>` token per commit — the separator and one to nineteen digits, nothing
    else — then its paths. The first is behind a newline that is git's; under a merge's combined diff it is behind an
    empty token instead. The newest commit touching each wanted path."""
    out = {}
    at = None
    first = False
    for token in data.split(b"\0"):
        if token[:1] == b"\x01" and 1 < len(token) <= 20 and token[1:].isdigit() and token[1:].isascii():
            v = float(int(token[1:]))
            at = v if v > 0 else None
            first = True
            continue
        if not token:
            first = False
            continue
        if at is None:
            continue
        name = token
        if first and name[:1] == b"\n":
            name = name[1:]
        first = False
        if not name:
            continue
        path = _nfc(name)
        if wanted is not None and path not in wanted:
            continue
        if path not in out or out[path] < at:
            out[path] = at
    return out


class Checkout:
    """`GitCheckout`: what git said in one checkout, about the files it was asked for."""

    def __init__(self, root, checked_at, log_since):
        self.root, self.checked_at, self.log_since = root, checked_at, log_since
        self.status, self.asked, self.tracked, self.last_commit = {}, set(), set(), {}
        self.log_read = False
        self.failure = self.list_failure = self.log_failure = None


class Snapshot:
    """`GitSnapshot`."""

    def __init__(self):
        self.locations = {}          # path → (location, when the file system was asked)
        self.checkouts = {}
        self.unavailable = None


def checkout_state(relative, exists, folder_exists, edited_at, co):
    """`GitState.state(relative:exists:folderExists:editedAt:checkout:)`."""
    if co.failure is not None:
        return "notChecked:" + co.failure
    if relative == ".git" or relative.startswith(".git/"):
        return "notChecked:gitFolder"
    code = co.status.get(relative)
    if code is not None:
        return "untracked" if code == "??" else ("modified" if exists else "modified(deleted)")
    if not exists:
        return "fileGone" if folder_exists else "folderGone"
    if relative not in co.asked:
        return "notChecked:" + (co.list_failure or "notAsked")
    if relative not in co.tracked:
        return "ignored"
    if not co.log_read:
        return "notChecked:" + (co.log_failure or "failed")
    if edited_at is None:
        return "notChecked:undated"
    commit = co.last_commit.get(relative)
    if commit is not None and commit >= edited_at - COMMIT_SLACK:
        return "committedSince"
    if not edited_at >= co.log_since:
        return "notChecked:notAsked"
    return "cleanNoCommitSince"


def file_state(path, tally, snap):
    """`GitSnapshot.state(of:tally:)`: (state, the time it was read or None). "Since" is measured from the last record
    that changed the file (`changedAt`), not from a call refused after it."""
    if tally.place == "temporary":
        return "temporary", None
    if tally.place == "agentHome":
        return "agentHome", None
    if tally.place == "unknown":
        return "notChecked:notAsked", None
    if snap.unavailable is not None:
        return "notChecked:" + snap.unavailable, None
    located = snap.locations.get(path)
    if located is None:
        return "notChecked:notAsked", None
    loc, at = located
    if loc[0] == "gone":
        return ("fileGone" if loc[1] else "folderGone"), at
    if loc[0] == "outside":
        return "outsideCheckout", at
    if loc[0] == "notChecked":
        return "notChecked:" + loc[1], None
    _, root, relative, exists, folder_exists = loc
    co = snap.checkouts.get(rp.canon(root))
    if co is None:
        return "notChecked:notAsked", None
    return checkout_state(relative, exists, folder_exists, tally.changed_at, co), co.checked_at


UNCOMMITTED = ("modified", "modified(deleted)", "untracked")


def rollup_sorted(files):
    """`EditRollup.sorted`: most lines changed first, then by path — the order the Changed block lists them in."""
    return sorted(files.items(), key=lambda kv: (-(kv[1].lines_added + kv[1].lines_removed + kv[1].created_lines), rp.canon(kv[0])))


def edits_state(files, snap):
    """`EditsState.of`: what git says about the files one session (and the runs it spawned) changed. When several
    files went unasked for different reasons, the reason said is the first file's, in the block's order."""
    uncommitted = committed = clean = ignored = 0
    unanswered = None
    for path, tally in rollup_sorted(files):
        if not tally.was_changed:
            continue
        state = file_state(path, tally, snap)[0]
        if state in UNCOMMITTED:
            uncommitted += 1
        elif state == "committedSince":
            committed += 1
        elif state == "cleanNoCommitSince":
            clean += 1
        elif state == "ignored":
            ignored += 1
        elif state.startswith("notChecked:") and unanswered is None:
            unanswered = state
    if uncommitted > 0:
        return "someUncommitted", uncommitted
    if unanswered is not None:
        return unanswered, 0
    if committed + clean == 0:
        return ("onlyIgnored" if ignored > 0 else "nothingToCheck"), 0
    return ("everyCommitted" if clean == 0 else "noneUncommitted"), 0


# Finding the checkout a path is in: GitLocator

try:
    _libc = ctypes.CDLL(None, use_errno=True)
    _libc.realpath.restype = ctypes.c_void_p
    _libc.realpath.argtypes = [ctypes.c_char_p, ctypes.c_void_p]
    _libc.free.argtypes = [ctypes.c_void_p]
except (OSError, AttributeError):
    _libc = None


def real(path):
    """`GitLocator.real`: realpath(3) — symlinks resolved and each name as the disk has it — or None."""
    if _libc is None:
        try:
            return os.path.realpath(path, strict=True)
        except OSError:
            return None
    try:
        raw = path.encode("utf-8")
    except UnicodeEncodeError:
        return None
    p = _libc.realpath(raw, None)
    if not p:
        return None
    try:
        return ctypes.string_at(p).decode("utf-8", "replace")
    finally:
        _libc.free(p)


def _ns_parent(p):
    """`NSString.deletingLastPathComponent`, for the paths this walk builds."""
    q = p.rstrip("/")
    if q == "":
        return "/" if p.startswith("/") else ""
    k = q.rfind("/")
    if k < 0:
        return ""
    return q[:k].rstrip("/") or "/"


def _ns_leaf(p):
    """`NSString.lastPathComponent`."""
    q = p.rstrip("/")
    if q == "":
        return "/" if p.startswith("/") else ""
    return q[q.rfind("/") + 1:]


class _Statfs(ctypes.Structure):
    _fields_ = [("f_bsize", ctypes.c_uint32), ("f_iosize", ctypes.c_int32), ("f_blocks", ctypes.c_uint64),
                ("f_bfree", ctypes.c_uint64), ("f_bavail", ctypes.c_uint64), ("f_files", ctypes.c_uint64),
                ("f_ffree", ctypes.c_uint64), ("f_fsid", ctypes.c_int32 * 2), ("f_owner", ctypes.c_uint32),
                ("f_type", ctypes.c_uint32), ("f_flags", ctypes.c_uint32), ("f_fssubtype", ctypes.c_uint32),
                ("f_fstypename", ctypes.c_char * 16), ("f_mntonname", ctypes.c_char * 1024),
                ("f_mntfromname", ctypes.c_char * 1024), ("f_flags_ext", ctypes.c_uint32), ("f_reserved", ctypes.c_uint32 * 7)]


def mounted_volumes():
    """`GitLocator.mountedVolumes`: where volumes are mounted now, from the system's own table — no file on any of them
    is touched. The app asks FileManager; this asks getfsstat(2), which lists the same `/Volumes/…` entries."""
    out = set()
    if _libc is not None and sys.platform == "darwin":
        try:
            n = _libc.getfsstat(None, 0, 2)
            if n > 0:
                buf = (_Statfs * n)()
                n = _libc.getfsstat(buf, ctypes.sizeof(buf), 2)
                for i in range(max(n, 0)):
                    out.add(rp.canon(buf[i].f_mntonname.decode("utf-8", "replace")))
                return out
        except Exception:
            out = set()
    try:
        for line in subprocess.run(["/sbin/mount"], capture_output=True, timeout=5).stdout.decode("utf-8", "replace").splitlines():
            if " on " in line and " (" in line:
                out.add(rp.canon(line.split(" on ", 1)[1].rsplit(" (", 1)[0]))
    except (OSError, subprocess.SubprocessError):
        pass
    return out


def is_local(root):
    """`GitLocator.isLocal`: whether the checkout's volume is local (MNT_LOCAL); true when that cannot be read."""
    if _libc is None or sys.platform != "darwin":
        return True
    try:
        buf = _Statfs()
        if _libc.statfs(root.encode("utf-8"), ctypes.byref(buf)) != 0:
            return True
        return bool(buf.f_flags & 0x00001000)
    except Exception:
        return True


def account_home():
    """`GitLocator.accountHome`: the account's own home folder, whatever HOME says."""
    try:
        return pwd.getpwuid(os.getuid()).pw_dir
    except (KeyError, OSError):
        return os.path.expanduser("~")


def _under(path, root):
    return rp.seq(path, root) or rp.has_prefix(path, root + "/")


def volume_of(path):
    """`GitLocator.volume(of:)`: `/Volumes/<name>` for a path on such a volume."""
    if not rp.has_prefix(path, "/Volumes/"):
        return None
    name = path[len("/Volumes/"):].split("/", 1)[0]
    return "/Volumes/" + name if name else None


def is_guarded(path, inside_project, home, account):
    """`GitLocator.isGuarded`: whether looking for `path` could be the first thing that makes macOS ask a person
    something — outside the session's project, a removable or network volume, a cloud folder, another app's container;
    and the account's own three folders from a copy running with another home."""
    if account != home and any(_under(path, account + "/" + n) for n in PROTECTED_NAMES):
        return True
    if inside_project:
        return False
    if _under(path, "/Volumes") or _under(path, "/Network"):
        return True
    return any(_under(path, base + "/" + g) for base in {home, account} for g in GUARDED_LIBRARY)


def following_links(path, inside_project, can_read, home, account):
    """`GitLocator.followingLinks`: `path` with every link among its folders followed, one name at a time, each folder
    asked about before it is looked into; the last name is the file itself and is not followed. (resolved, None) or
    (None, why)."""
    pending = rp.gsplit(path, "/")
    current = ""
    hops = 0
    while pending:
        name = pending.pop(0)
        if rp.seq(name, "."):
            continue
        if rp.seq(name, ".."):
            current = _ns_parent(current)
            if current == "/":
                current = ""
            continue
        candidate = current + "/" + name
        why = can_read(candidate)
        if why is not None:
            return None, why
        if is_guarded(candidate, inside_project, home, account):
            return None, "guarded"
        if not pending:
            current = candidate
            break
        try:
            st = os.lstat(candidate)
        except OSError:               # not there, or not to be looked at: nothing below it leads anywhere else
            current = "/".join([candidate] + pending)
            break
        if stat.S_ISLNK(st.st_mode):
            hops += 1
            try:
                target = os.readlink(candidate) if hops <= 40 else None
            except OSError:
                target = None
            if target is None:
                return None, "failed"
            if target.startswith("/"):
                current = ""
            pending = rp.gsplit(target, "/") + pending
            continue
        current = candidate
    return (current if current else "/"), None


def checkout_above(folder):
    """`GitLocator.checkout(above:)`: the folder of the nearest checkout at or above `folder` — one holding a `.git`
    that git itself would take for one: a folder with a `HEAD` in it, or a file that starts `gitdir:`."""
    d = folder
    for _ in range(64):
        dot = "/.git" if d == "/" else d + "/.git"
        try:
            st = os.stat(dot)
        except OSError:
            st = None
        if st is not None:
            if stat.S_ISDIR(st.st_mode):
                if os.path.exists(dot + "/HEAD"):
                    return d
            else:
                try:
                    with open(dot, "rb") as f:
                        text = f.read(4096).decode("utf-8", "replace")
                except OSError:
                    text = None
                if text is not None and rp.has_prefix(text, "gitdir:"):
                    return d
        up = _ns_parent(d)
        if up == d or up == "":
            return None
        d = up
    return None


def _look(p, follow):
    """(found, mode, refused): an answer other than "no such file" is not "gone"."""
    try:
        st = os.stat(p) if follow else os.lstat(p)
        return True, st.st_mode, False
    except OSError as e:
        return False, 0, e.errno not in (errno.ENOENT, errno.ENOTDIR)


# Where Swift ends a line (`Character.isNewline`). Python's `splitlines` also ends one at U+001C, U+001D and U+001E.
_SWIFT_NEWLINES = re.compile("\r\n|[\n\r\x0b\x0c\x85\u2028\u2029]")


def git_folder_of(root):
    """`GitLocator.gitFolder(of:)`: where a checkout whose `.git` is a file keeps its git folder (`gitdir: <path>`), or
    None for one that holds its own."""
    dot = "/.git" if root == "/" else root + "/.git"
    try:
        st = os.stat(dot)           # followed, as `checkout_above` looks: a `.git` that is a link to such a file is one too
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode):
        return None
    try:
        with open(dot, "rb") as f:
            text = f.read(4096).decode("utf-8", "replace")
    except OSError:
        return None
    if not rp.has_prefix(text, "gitdir:"):
        return None
    line = next((part for part in _SWIFT_NEWLINES.split(text) if part), "")     # the first line, as `Character.isNewline` ends one
    named = line[len("gitdir:"):].strip(rp._WS)                                 # Foundation's `.whitespaces`: tab and every space separator
    if named == "":
        return None
    return named if rp.has_prefix(named, "/") else edit_absolute(named, root)


def locate(spelled, inside_project=True, can_read=lambda p: None, mounted=mounted_volumes, home=None, account=None):
    """`GitLocator.locate`: ("checkout", root, relative, exists, folderExists), ("gone", folderExists), ("outside",) or
    ("notChecked", why)."""
    home = home if home is not None else os.path.expanduser("~")
    account = account if account is not None else account_home()
    if not rp.has_prefix(spelled, "/"):
        return ("notChecked", "notAsked")
    volume = volume_of(spelled)
    if volume is not None and rp.canon(volume) not in mounted():     # a disk that is not connected: not *gone*
        return ("notChecked", "volumeGone")
    path, why = following_links(spelled, inside_project, can_read, home, account)
    if why is not None:
        return ("notChecked", why)
    folder, leaf = _ns_parent(path), _ns_leaf(path)
    found, mode, refused = _look(path, False)
    if refused:
        return ("notChecked", "failed")
    exists = found
    parent_found, parent_mode, refused = _look(folder, True)
    if refused:
        return ("notChecked", "failed")
    folder_exists = parent_found and stat.S_ISDIR(parent_mode)
    anchor = folder
    missing = [leaf]
    if not folder_exists:
        current = folder
        for _ in range(64):
            here_found, here_mode, refused = _look(current, True)
            if refused:
                return ("notChecked", "failed")
            if here_found and stat.S_ISDIR(here_mode):
                break
            missing.insert(0, _ns_leaf(current))
            up = _ns_parent(current)
            if up == current or up == "":
                break
            current = up
        anchor = current
    real_anchor = real(anchor)
    if real_anchor is None:
        return ("gone", False)
    repository = checkout_above(real_anchor)
    root = real(repository) if repository is not None else None
    if root is None:
        return ("outside",) if exists else ("gone", folder_exists)
    # A linked worktree keeps its git folder in the checkout it was made from, and git reads there: one whose git
    # folder is somewhere that may not be read is not asked.
    elsewhere = git_folder_of(root)
    if elsewhere is not None:
        _, why = following_links(elsewhere + "/HEAD", True, can_read, home, account)
        if why is not None:
            return ("notChecked", why)
    for base in {home, account}:        # a checkout that is the home folder, or holds it
        if root == "/" or rp.seq(root, base) or rp.has_prefix(base, root + "/"):
            return ("notChecked", "wholeHome")
    is_link = exists and stat.S_ISLNK(mode)
    full = (real(path) if exists and not is_link else None) or "/".join([real_anchor] + missing).replace("//", "/")
    full_c, root_c = unicodedata.normalize("NFC", full), unicodedata.normalize("NFC", root)
    if not (full_c == root_c or full_c.startswith("/" if root_c == "/" else root_c + "/")):
        return ("outside",) if exists else ("gone", folder_exists)
    relative = full_c[(1 if root_c == "/" else len(root_c) + 1):]
    if relative == "":
        return ("outside",)
    return ("checkout", root, relative, exists, folder_exists)


# Running git: GitTool, GitPass

def resolve_git(path_env=None):
    """`GitTool.resolve`: never the `/usr/bin/git` shim itself — a git elsewhere on PATH, or the developer folder's."""
    found = shutil.which("git", path=path_env)
    if found and found != "/usr/bin/git" and os.access(found, os.X_OK):
        return found
    try:
        r = subprocess.run(["/usr/bin/xcode-select", "-p"], capture_output=True, timeout=5)
        developer = r.stdout.decode("utf-8", "replace").strip() if r.returncode == 0 else ""
    except (OSError, subprocess.SubprocessError):
        developer = ""
    if developer:
        inside = developer + "/usr/bin/git"
        if os.access(inside, os.X_OK):
            return inside
    return None


class GitRunner:
    """`GitPass.runner(git:)`: one command in one folder, counted."""

    def __init__(self, git):
        self.git = git
        self.env = git_environment(os.environ)
        self.calls = C()
        self.seconds = 0.0

    def __call__(self, arguments, folder, timeout):
        sub = next((a for a in arguments if a in GIT_SUBCOMMANDS), "?")
        assert sub in GIT_SUBCOMMANDS, "only status, ls-files and log are ever run"
        self.calls[sub] += 1
        t0 = time.time()
        try:
            r = subprocess.run([self.git] + arguments, cwd=folder if os.path.isdir(folder) else None, env=self.env,
                               stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
            return (r.returncode, r.stdout, r.stderr, False)
        except subprocess.TimeoutExpired:
            return (-1, b"", b"", True)
        except OSError:
            return None
        finally:
            self.seconds += time.time() - t0


def _succeeded(result):
    return result is not None and result[0] == 0 and not result[3]


def git_reason(result):
    """`GitPass.reason`, as its kind: git's own first line is counted, never printed."""
    if result is None:
        return "failed"
    return "timedOut" if result[3] else "failed"


def git_ask(root, relatives, since, run, now):
    """`GitPass.ask`: three calls, or one when the first fails; a fourth for names an index may hold decomposed, and
    the log once more with `--since` for a git that does not know `--since-as-filter`."""
    co = Checkout(root, now, since)
    if not os.path.exists(root):
        co.failure = "failed"
        return co
    status = run(GIT_STATUS, root, STATUS_TIMEOUT)
    if not _succeeded(status):
        co.failure = git_reason(status)
        return co
    co.status = parse_status(status[1], relatives)
    quiet = sorted(relatives - set(co.status))          # only the files `git status` did not name
    for i in range(0, len(quiet), TRACKED_BATCH):
        batch = quiet[i:i + TRACKED_BATCH]
        listed = run(git_tracked(batch), root, TRACKED_TIMEOUT)
        if not _succeeded(listed):
            co.list_failure = git_reason(listed)
            continue
        co.asked.update(batch)
        found = parse_tracked(listed[1])
        unmatched = [p for p in batch if p not in found and not p.isascii()]
        if unmatched:
            again = run(git_tracked(unmatched, decomposed=True), root, TRACKED_TIMEOUT)
            if _succeeded(again):
                found |= parse_tracked(again[1])
        co.tracked.update(found)
    if co.tracked:                                      # the log only when a tracked, unchanged file needs "since"
        log = run(git_log(since), root, LOG_TIMEOUT)
        if log is not None and not _succeeded(log) and not log[3] and b"since-as-filter" in log[2]:
            log = run(git_log(since, as_filter=False), root, LOG_TIMEOUT)
        if _succeeded(log):
            co.last_commit = parse_log(log[1], co.tracked)
            co.log_read = True
        else:
            co.log_failure = git_reason(log)
    else:
        co.log_read = True
    return co


class _Need:
    def __init__(self):
        self.relatives, self.paths, self.sessions = set(), set(), set()
        self.oldest = self.newest = None
        self.last_session = DISTANT_PAST
        self.root = None


def git_pass(asks, run, now, locate_path, local=is_local, limit=CHECKOUT_LIMIT, budget=PASS_BUDGET):
    """`GitPass.run` from an empty snapshot: where each file is, then git's answers for the checkouts that need asking.
    `locate_path(path, inside its session's project)`. Returns (snapshot, checkouts asked, the roots asked)."""
    snap = Snapshot()
    needs = {}
    for a in asks:
        for path, tally in a.files.items():
            if not (is_checked_with_git(tally.place) and tally.was_changed):
                continue
            if path not in snap.locations:
                snap.locations[path] = (locate_path(path, tally.place == "insideProject"), now)
            loc = snap.locations[path][0]
            if loc[0] != "checkout":
                continue
            key = rp.canon(loc[1])
            need = needs.get(key)
            if need is None:
                need = needs[key] = _Need()
                need.root = loc[1]
            need.relatives.add(loc[2])
            need.paths.add(path)
            need.sessions.add(a.session)
            if tally.changed_at is not None:
                need.oldest = tally.changed_at if need.oldest is None else min(need.oldest, tally.changed_at)
                need.newest = tally.changed_at if need.newest is None else max(need.newest, tally.changed_at)
            need.last_session = max(need.last_session, a.at)
    ordered = sorted(needs.items(), key=lambda kv: (kv[1].last_session, kv[0]), reverse=True)   # most recently worked in first
    to_ask = []
    for index, (key, need) in enumerate(ordered):
        if index >= limit:
            skipped = Checkout(need.root, now, now)
            skipped.failure = "notAsked"
            snap.checkouts[key] = skipped
            continue
        to_ask.append((key, need))
    started = time.time()
    launched = []

    def one(item):
        key, need = item
        if time.time() - started >= budget:             # out of time: said to be unanswered, not left looking asked
            late = Checkout(need.root, now, now)
            late.failure = "timedOut"
            return key, late
        launched.append(need.root)
        if not local(need.root):
            remote = Checkout(need.root, now, now)
            remote.failure = "notLocal"
            return key, remote
        since = max(now - LOG_REACH, (need.oldest if need.oldest is not None else now) - 86_400)
        return key, git_ask(need.root, need.relatives, since, run, now)

    with ThreadPoolExecutor(max_workers=CONCURRENCY) as pool:
        for key, co in pool.map(one, to_ask):
            snap.checkouts[key] = co
    return snap, len(launched), list(launched)


def index_files(root):
    """The index git keeps for a checkout — `.git/index`, or the one in a linked worktree's own git folder — and any
    shared index beside it (`core.splitIndex`), whose modification time git itself refreshes when it reads."""
    g = os.path.join(root, ".git")
    try:
        if os.path.isdir(g):
            folder = g
        else:
            with open(g, "rb") as f:
                first = f.read(4096).split(b"\n")[0].decode("utf-8", "replace")
            if not first.startswith("gitdir:"):
                return None, []
            gitdir = first[len("gitdir:"):].strip()
            folder = gitdir if gitdir.startswith("/") else os.path.normpath(os.path.join(root, gitdir))
    except OSError:
        return None, []
    return os.path.join(folder, "index"), sorted(glob.glob(os.path.join(glob.escape(folder), "sharedindex.*")))


def index_stamps(roots):
    def stamp(f):
        try:
            st = os.stat(f)
            return (st.st_mtime_ns, st.st_size)
        except OSError:
            return None
    out = {}
    for root in roots:
        index, shared = index_files(root)
        out[root] = (stamp(index) if index is not None else None, tuple(stamp(f) for f in shared))
    return out


def run_git(asks, now, home, ask_protected, limit=CHECKOUT_LIMIT):
    """One pass over `asks` and what it found, counts only. Returns (snapshot, facts about the pass)."""
    tool = resolve_git()
    info = {"git": "found" if tool else "not installed (the /usr/bin/git shim is never run)"}
    snap = Snapshot()
    if tool is None:
        snap.unavailable = "gitMissing"
        return snap, info
    account = account_home()
    three = [home + "/" + n for n in PROTECTED_NAMES]
    mounts = mounted_volumes()

    def can_read(candidate):
        """The app's `GitLocator.folderAccess` with none of the three folders granted — or, asked to, with all three."""
        if not ask_protected and any(_under(candidate, r) for r in three):
            return "folderAccess"
        return None

    def locate_path(path, inside_project):
        return locate(path, inside_project, can_read, lambda: mounts, home, account)

    # Where the checkouts are, before anything is run: so each index can be stat'ed before and after.
    found_roots = set()
    for a in asks:
        for path, tally in a.files.items():
            if is_checked_with_git(tally.place) and tally.was_changed:
                loc = locate_path(path, tally.place == "insideProject")
                if loc[0] == "checkout":
                    found_roots.add(loc[1])
    before = index_stamps(found_roots)
    runner = GitRunner(tool)
    t0 = time.time()
    snap, asked, asked_roots = git_pass(asks, runner, now, locate_path, is_local, limit)
    wall = time.time() - t0
    after = index_stamps(found_roots)
    with_index = [r for r in asked_roots if before.get(r) is not None and before[r][0] is not None]
    with_shared = [r for r in with_index if before[r][1]]
    not_looked_for = C(loc[1] for loc, _ in snap.locations.values() if loc[0] == "notChecked")
    info.update({"checkouts_found": len(found_roots), "checkouts_asked": asked,
                 "checkouts_past_the_cap": sum(1 for c in snap.checkouts.values() if c.failure == "notAsked"),
                 "checkouts_that_failed": sum(1 for c in snap.checkouts.values() if c.failure not in (None, "notAsked")),
                 "checkouts_whose_ls_files_failed": sum(1 for c in snap.checkouts.values() if c.list_failure),
                 "checkouts_whose_log_failed": sum(1 for c in snap.checkouts.values() if c.log_failure),
                 "calls": sum(runner.calls.values()), "calls_by_command": dict(sorted(runner.calls.items())),
                 "seconds_in_git": round(runner.seconds, 2), "wall_seconds": round(wall, 2),
                 "files_located": len(snap.locations),
                 "files_not_looked_for_by_reason": dict(sorted(not_looked_for.items())),
                 "index_files_checked": len(with_index),
                 "index_files_whose_modification_time_moved": sum(1 for r in with_index if before[r][0] != after[r][0]),
                 "checkouts_with_a_shared_index": len(with_shared),
                 "shared_index_files_whose_modification_time_moved": sum(1 for r in with_shared if before[r][1] != after[r][1])})
    return snap, info


def classify_against_git(asks, snap):
    """Counts only: files by git's word, sessions by `EditsState`, and how the sessions with uncommitted files ended."""
    files, sessions, endings = C(), C(), C()
    uncommitted_files = 0
    for a in asks:
        for path, tally in a.files.items():
            if tally.was_changed:
                files[file_state(path, tally, snap)[0]] += 1
        state, n = edits_state(a.files, snap)
        sessions[state] += 1
        if state == "someUncommitted":
            uncommitted_files += n
            last = a.root.last_turn_ending
            endings["last turn finished" if last is None else "last turn ended on: " + last.kind] += 1
    return {"sessions_asked_about": len(asks), "files_by_state": dict(sorted(files.items())),
            "sessions_by_state": dict(sorted(sessions.items())), "uncommitted_files_in_those_sessions": uncommitted_files,
            "sessions_with_uncommitted_files_by_last_turn": dict(sorted(endings.items()))}


# ─── Counting ─────────────────────────────────────────────────────────────────────────────────────────────────────────

ENDING_WORDS = {"limit": "limit", "stoppedByYou": "stopped by the person"}


def _ending_word(kind):
    return ENDING_WORDS.get(kind, "error (%s)" % kind)


def aggregate(records, tree_counts=None):
    """Counts over one set of records — every transcript and spawned run, or every rollout."""
    agg = {"records": len(records), "top_level": sum(1 for r in records if r.parent is None),
           "spawned": sum(1 for r in records if r.parent is not None),
           "read_for_edits": sum(1 for r in records if r.edits is not None),
           "top_level_with_changes": 0, "spawned_with_changes": 0, "records_with_an_edit_record": 0,
           "records_past_the_cap": sum(1 for r in records if r.beyond), "files_past_the_cap": sum(r.beyond or 0 for r in records)}
    totals = C()
    places = C()
    files_per, applied_per = [], []
    seen = collections.defaultdict(set)
    failed_only = set()
    outside = 0
    versions = C()
    last, last_with = C(), C()
    for r in records:
        if r.parent is None:
            e = r.last_turn_ending
            if e is not None:
                last[_ending_word(e.kind)] += 1
                if r.files_changed:
                    last_with[_ending_word(e.kind)] += 1
        if not r.edits:
            continue
        agg["records_with_an_edit_record"] += 1
        s = edit_summary(r.edits)
        if s["files"] == 0:
            failed_only.update(p for p, t in r.edits.items() if not t.was_changed)
            continue
        agg["spawned_with_changes" if r.parent is not None else "top_level_with_changes"] += 1
        versions[str(r.version)] += 1
        files_per.append(s["files"])
        applied_per.append(sum(t.applied for t in r.edits.values()))
        if s["outside_project"] + s["in_agent_home"] > 0:
            outside += 1
        for p, t in r.edits.items():
            for k in ("edits", "creates", "deletes", "moves", "lines_added", "lines_removed", "created_lines", "failed", "held",
                      "user_modified", "stale_recovered", "not_in_context", "memory"):
                totals[k] += getattr(t, k)
            if not t.lines_known:
                totals["files_whose_lines_are_not_all_recorded"] += 1
            if t.was_changed:
                places[t.place] += 1
                seen[p].add(r.id.split(":")[0] if r.agent == "claude" else r.id)
            else:
                failed_only.add(p)
    agg["tally_totals"] = dict(sorted(totals.items()))
    agg["changed_files_by_place"] = dict(sorted(places.items()))
    agg["distinct_files_changed"] = len(seen)
    agg["files_changed_by_two_or_more_sessions"] = sum(1 for s in seen.values() if len(s) >= 2)
    agg["distinct_files_no_call_changed"] = len(failed_only - set(seen))
    agg["files_per_record"] = dist(files_per)
    agg["applied_changes_per_record"] = dist(applied_per)
    agg["records_with_a_changed_file_outside_the_project"] = outside
    agg["builds_of_records_with_changes"] = dict(sorted(versions.items()))
    agg["last_turn_ended"] = dict(sorted(last.items()))
    agg["last_turn_ended_with_changes"] = dict(sorted(last_with.items()))
    cost = [r for r in records if r.parent is None and r.lines_added is not None]
    agg["cost_state"] = {"sessions": len(cost), "totalLinesAdded": sum(r.lines_added for r in cost),
                         "totalLinesRemoved": sum(r.lines_removed or 0 for r in cost)}
    raw = C()
    raw_records = C()
    for r in records:
        for k, v in r.raw.items():
            raw[k] += v
            raw_records[k] += 1
    agg["outside_categories"] = {k: {"count": v, "records": raw_records[k]} for k, v in sorted(raw.items())}
    if tree_counts is not None:
        agg["top_level_sessions_whose_tree_changed_files"] = sum(1 for r in records if r.parent is None and (tree_counts.get(r.id) or 0) > 0)
    return agg


# ─── Cursor and Antigravity stores (copied, read-only) — as the plan's first version read them, not a port ────────────

class Places:
    def __init__(self, home, agent_homes):
        self.home = home.rstrip("/")
        self.agent_homes = [a.rstrip("/") for a in agent_homes if a]
        tmp = os.environ.get("TMPDIR")
        self.temp = list(TEMP_PREFIXES) + ([tmp.rstrip("/") + "/"] if tmp else [])

    def classify(self, path, project):
        if not path.startswith("/"):
            return "relative"
        for a in self.agent_homes:
            if path == a or path.startswith(a + "/"):
                return "agentHome"
        if project and (path == project.rstrip("/") or path.startswith(project.rstrip("/") + "/")):
            return "insideProject"
        if any(path.startswith(t) for t in self.temp):
            return "temporary"
        if path.startswith(self.home + "/"):
            return "home"
        return "elsewhere"


def copy_store(src, tmp, tag):
    dst = os.path.join(tmp, tag + "-" + os.path.basename(src))
    for suf in ("", "-wal", "-shm"):
        if os.path.exists(src + suf):
            shutil.copy2(src + suf, dst + suf)
    return dst


def read_cursor(tmp, out):
    src = os.path.expanduser("~/Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    if not os.path.isfile(src):
        return {"present": False}
    try:
        db = copy_store(src, tmp, "cursor")
        con = sqlite3.connect("file:" + db + "?mode=ro", uri=True)
        rows = con.execute("SELECT key, value FROM cursorDiskKV WHERE key LIKE 'bubbleId:%'")
    except Exception as e:
        return {"present": True, "unreadable": type(e).__name__}
    agg = {"present": True, "bubbles": 0, "unreadable_bubbles": 0, "composers": 0, "composers_with_edit_tool": 0, "edit_tool_calls": C(),
           "status": C(), "userDecision": C(), "isApplied": C(), "paths_relative_to_workspace": 0, "paths_absolute": 0,
           "results_with_diff_chunks": 0, "edit_file_v2_with_content_ids": 0, "bubbles_with_checkpointId": 0}
    composers, with_edit = set(), set()
    for key, value in rows:
        agg["bubbles"] += 1
        try:
            obj = json.loads(value if isinstance(value, str) else bytes(value).decode("utf-8", "replace"))
        except Exception:
            agg["unreadable_bubbles"] += 1
            continue
        if not isinstance(obj, dict):
            agg["unreadable_bubbles"] += 1
            continue
        comp = key.split(":")[1] if key.count(":") >= 2 else "?"
        composers.add(comp)
        if "checkpointId" in obj:
            agg["bubbles_with_checkpointId"] += 1
        tf = obj.get("toolFormerData")
        if not isinstance(tf, dict):
            continue
        name = str(tf.get("name"))
        if name not in CURSOR_EDIT_TOOLS:
            continue
        with_edit.add(comp)
        agg["edit_tool_calls"][name] += 1
        agg["status"][str(tf.get("status"))] += 1
        if "userDecision" in tf:
            agg["userDecision"][str(tf.get("userDecision"))] += 1
        path = None
        for src_key in ("params", "rawArgs"):
            v = tf.get(src_key)
            if isinstance(v, str):
                try:
                    pj = json.loads(v)
                except Exception:
                    continue
                if isinstance(pj, dict):
                    path = path or pj.get("relativeWorkspacePath") or pj.get("target_file") or pj.get("file_path")
        if isinstance(path, str):
            if path.startswith("/"):
                agg["paths_absolute"] += 1
            else:
                agg["paths_relative_to_workspace"] += 1
        r = tf.get("result")
        if isinstance(r, str):
            try:
                rj = json.loads(r)
            except Exception:
                rj = None
            if isinstance(rj, dict):
                if "isApplied" in rj:
                    agg["isApplied"][str(rj.get("isApplied"))] += 1
                if isinstance(rj.get("diff"), dict) and isinstance(rj["diff"].get("chunks"), list):
                    agg["results_with_diff_chunks"] += 1
                if "beforeContentId" in rj and "afterContentId" in rj:
                    agg["edit_file_v2_with_content_ids"] += 1
    agg["composers"] = len(composers)
    agg["composers_with_edit_tool"] = len(with_edit)
    for k in ("edit_tool_calls", "status", "userDecision", "isApplied"):
        agg[k] = dict(sorted(agg[k].items()))
    return agg


def _varint(b, i):
    r = s = 0
    while True:
        c = b[i]
        i += 1
        r |= (c & 0x7F) << s
        s += 7
        if c < 0x80:
            return r, i


def _fields(b):
    i, out = 0, []
    while i < len(b):
        try:
            tag, i = _varint(b, i)
            f, wt = tag >> 3, tag & 7
            if wt == 0:
                v, i = _varint(b, i)
                out.append((f, wt, v))
            elif wt == 1:
                out.append((f, wt, b[i:i + 8]))
                i += 8
            elif wt == 2:
                ln, i = _varint(b, i)
                out.append((f, wt, b[i:i + ln]))
                i += ln
            elif wt == 5:
                out.append((f, wt, b[i:i + 4]))
                i += 4
            else:
                return out
        except Exception:
            return out
    return out


def read_antigravity(tmp, places, out):
    agg = {"stores": C(), "conversations": 0, "steps": 0, "conversations_with_edit_tool": 0, "edit_tool_calls": C(),
           "target_paths_absolute": 0, "target_paths_relative": 0, "places": C(), "args_field_is_json": 0, "args_unreadable": 0}
    home = os.path.expanduser("~")
    for store in ("antigravity", "antigravity-cli", "antigravity-ide"):
        for db in sorted(glob.glob(os.path.join(home, ".gemini", store, "conversations", "*.db"))):
            try:
                tgt = copy_store(db, tmp, store)
                con = sqlite3.connect("file:" + tgt + "?mode=ro", uri=True)
                rows = list(con.execute("SELECT step_type, metadata FROM steps ORDER BY idx"))
            except Exception:
                agg["stores"][store + " (unreadable)"] += 1
                continue
            agg["stores"][store] += 1
            agg["conversations"] += 1
            has_edit = False
            for _, meta in rows:
                agg["steps"] += 1
                if not isinstance(meta, (bytes, bytearray)):
                    continue
                for f, wt, v in _fields(bytes(meta)):
                    if f != 4 or wt != 2:
                        continue
                    sub = _fields(v)
                    name = None
                    args = None
                    for f2, wt2, v2 in sub:
                        if wt2 != 2:
                            continue
                        if f2 == 2:
                            try:
                                name = v2.decode("utf-8")
                            except Exception:
                                pass
                        elif f2 == 3:
                            args = v2
                    if name not in AG_EDIT_TOOLS:
                        continue
                    has_edit = True
                    agg["edit_tool_calls"][name] += 1
                    try:
                        j = json.loads(args.decode("utf-8")) if args else None
                    except Exception:
                        j = None
                    if isinstance(j, dict):
                        agg["args_field_is_json"] += 1
                        target = j.get("TargetFile")
                        if isinstance(target, str):
                            if target.startswith("/"):
                                agg["target_paths_absolute"] += 1
                                agg["places"][places.classify(target, None)] += 1
                            else:
                                agg["target_paths_relative"] += 1
                    else:
                        agg["args_unreadable"] += 1
            agg["conversations_with_edit_tool"] += has_edit
    for k in ("stores", "edit_tool_calls", "places"):
        agg[k] = dict(sorted(agg[k].items()))
    return agg


# ─── Quota history: how fresh was the other agent's reading at each limit? — as the plan's first version ──────────────

def cluster(times):
    out = []
    for t in sorted(times):
        if out and t - out[-1][-1] <= LIMIT_CLUSTER_SECONDS:
            out[-1].append(t)
        else:
            out.append([t])
    return [c[0] for c in out]


def quota_at_limits(quota_file, claude_limit_times, codex_limit_times):
    if not os.path.isfile(quota_file):
        return {"present": False}
    try:
        qh = json.load(open(quota_file))
    except Exception as e:
        return {"present": True, "unreadable": type(e).__name__}
    samples = collections.defaultdict(list)   # agent -> [(t, used, window, weekly?)]
    windows = collections.defaultdict(set)
    for s in qh.get("samples") or []:
        if not isinstance(s, dict):
            continue
        w, t, u = s.get("w"), s.get("t"), s.get("u")
        if not isinstance(w, str) or not isinstance(t, (int, float)) or not isinstance(u, (int, float)):
            continue
        agent = w.split("|")[0]
        weekly = "weekly" in w or "|10080" in w
        samples[agent].append((float(t), float(u), w, weekly))
        windows[agent].add(w)
    for a in samples:
        samples[a].sort()

    def bucket(mins):
        return "under 30 min" if mins < 30 else "under 2 h" if mins < 120 else "under 24 h" if mins < 1440 else "24 h or older"

    def latest_before(agent, t, weekly_only=False):
        best = None
        for st, u, w, weekly in samples.get(agent, []):
            if st > t:
                break
            if weekly_only and not weekly:
                continue
            best = (st, u, w)
        return best

    res = {"present": True, "windows_in_history": {a: len(ws) for a, ws in windows.items()},
           "samples": {a: len(v) for a, v in samples.items()}, "events": {}, "other_agent_reading_age": {}, "other_agent_weekly_percent_left_decile": {}}
    for agent, other, times in (("claude", "codex", claude_limit_times), ("codex", "claude", codex_limit_times)):
        ev = cluster(times)
        res["events"][agent] = {"records": len(times), "events": len(ev)}
        ages = C()
        deciles = C()
        for t in ev:
            b = latest_before(other, t)
            if b is None:
                ages["no reading before it"] += 1
                continue
            ages[bucket((t - b[0]) / 60)] += 1
            wk = latest_before(other, t, weekly_only=True)
            if wk is not None and (t - wk[0]) < 86400:
                left = max(0.0, 100.0 - wk[1])
                deciles[f"{int(left // 10) * 10}–{int(left // 10) * 10 + 9}%"] += 1
            else:
                deciles["no weekly reading within 24 h"] += 1
        res["other_agent_reading_age"][f"{agent} limit → {other} reading"] = dict(sorted(ages.items()))
        res["other_agent_weekly_percent_left_decile"][f"{agent} limit → {other} weekly"] = dict(sorted(deciles.items()))
    return res


# ─── main ─────────────────────────────────────────────────────────────────────────────────────────────────────────────

def _flat(d):
    return " · ".join("%s %s" % (k, _n(v)) for k, v in d.items()) or "none"


def _report(a, noun, runs):
    t = a["tally_totals"]
    print("  %s that changed a file %s · %s that did %s · records with an edit record at all %s · read for edits %s of %s"
          % (noun, _n(a["top_level_with_changes"]), "spawned runs" if runs else "threads another thread spawned",
             _n(a["spawned_with_changes"]), _n(a["records_with_an_edit_record"]), _n(a["read_for_edits"]), _n(a["records"])))
    print("  Applied: edits %s · creates %s · deletes %s · moves %s · calls that changed nothing: failed %s, held %s"
          % tuple(_n(t.get(k, 0)) for k in ("edits", "creates", "deletes", "moves", "failed", "held")))
    print("  Lines: the patches +%s / −%s · created files %s · files whose lines are not all recorded %s"
          % tuple(_n(t.get(k, 0)) for k in ("lines_added", "lines_removed", "created_lines", "files_whose_lines_are_not_all_recorded")))
    print("  Claude Code's notes, counted per call: the person edited the proposal %s · changed on disk since read %s · not in the model's context %s · memory folder %s"
          % tuple(_n(t.get(k, 0)) for k in ("user_modified", "stale_recovered", "not_in_context", "memory")))
    print("  Distinct files changed %s · by two or more sessions %s · no call changed %s · per record %s · applied changes per record %s"
          % (_n(a["distinct_files_changed"]), _n(a["files_changed_by_two_or_more_sessions"]), _n(a["distinct_files_no_call_changed"]),
             a["files_per_record"], a["applied_changes_per_record"]))
    print("  Changed files by place: %s · records with one outside the project %s · past the 1,000-file cap: %s files in %s records"
          % (_flat(a["changed_files_by_place"]), _n(a["records_with_a_changed_file_outside_the_project"]),
             _n(a["files_past_the_cap"]), _n(a["records_past_the_cap"])))
    print("  Last turn of a top-level record ended on: %s · of those that changed a file: %s"
          % (_flat(a["last_turn_ended"]), _flat(a["last_turn_ended_with_changes"])))
    if a["cost_state"]["sessions"]:
        print("  Claude Code's own cost-state over %s sessions: +%s / −%s"
              % (_n(a["cost_state"]["sessions"]), _n(a["cost_state"]["totalLinesAdded"]), _n(a["cost_state"]["totalLinesRemoved"])))
    print("  Builds of the records that changed a file: %s" % _flat(a["builds_of_records_with_changes"]))
    print("  Outside the app's categories: " + (" · ".join("%s %s in %s" % (k, _n(v["count"]), _n(v["records"]))
                                                             for k, v in a["outside_categories"].items()) or "nothing"))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--home", help="read <home>/.claude and <home>/.codex, and place paths against <home> (default: CLAUDE_CONFIG_DIR, CODEX_HOME, ~)")
    ap.add_argument("--claude-projects", help="read Claude Code's transcripts from this folder instead (a frozen copy); paths are still placed against the real home")
    ap.add_argument("--codex-root", help="read Codex's sessions/ and archived_sessions/ from this folder instead (a frozen copy)")
    ap.add_argument("--now", type=float, default=None, help="the clock, as seconds since 1970 (default: now) — for a frozen copy")
    ap.add_argument("--days", type=int, default=None, help="window for both agents (default: Claude Code 60, Codex 30)")
    ap.add_argument("--json", action="store_true", help="print the counts as one JSON object")
    ap.add_argument("--no-git", action="store_true", help="do not run git in the sessions' checkouts")
    ap.add_argument("--git-days", type=int, default=30, help="how far back git is asked about a session's files (EditFacts.days, 30)")
    ap.add_argument("--git-codex", choices=("app", "every"), default="app",
                    help="which Codex records git is asked about: the ones the app reads in full, or every rollout")
    ap.add_argument("--git-checkouts", type=int, default=CHECKOUT_LIMIT, help="checkouts one pass asks (GitPass.checkoutLimit, 50)")
    ap.add_argument("--protected", action="store_true", help="also stat and ask git inside ~/Desktop, ~/Documents and ~/Downloads")
    ap.add_argument("--no-stores", action="store_true", help="do not copy and read the Cursor and Antigravity stores")
    ap.add_argument("--no-quota", action="store_true", help="do not read Herdway's quota history")
    ap.add_argument("--quota-file", default=os.path.expanduser("~/Library/Application Support/Herdway/Cache/quota-history-v2.json"))
    args = ap.parse_args()
    if args.home:
        home = args.home.rstrip("/") or "/"
        claude_root, codex_root = os.path.join(home, ".claude"), os.path.join(home, ".codex")
        env = Env(home, claude_root, codex_root)
    else:
        home = os.path.expanduser("~")
        claude_root = os.path.expanduser(os.environ.get("CLAUDE_CONFIG_DIR") or "~/.claude").rstrip("/")
        codex_root = os.path.expanduser(os.environ.get("CODEX_HOME") or "~/.codex").rstrip("/")
        copilot = os.environ.get("COPILOT_HOME")
        env = Env(home, claude_root, codex_root, os.path.expanduser(copilot).rstrip("/") if copilot else None)
    claude_days = max(1, args.days) if args.days is not None else 60
    codex_days = max(1, args.days) if args.days is not None else 30
    now = args.now if args.now is not None else time.time()

    stats = C()
    claude, n_top, n_kids = read_all_claude(args.claude_projects or os.path.join(claude_root, "projects"), now - claude_days * 86_400, env, stats)
    claude = first_of_each(claude)
    claude_out = {"days": claude_days, "transcripts": n_top, "spawned_runs": n_kids, "lines": stats["lines"],
                  "unreadable_files": stats["unreadable files"], "counts": aggregate(claude, files_changed_in_tree(claude)),
                  "file_history": file_history_counts(claude_root)}

    cstats = C()
    every, app = read_all_codex(args.codex_root or codex_root, now - codex_days * 86_400, env, now, cstats)
    codex_out = {"days": codex_days, "rollouts": len(every), "lines": cstats["lines"], "unreadable_files": cstats["unreadable files"],
                 "read_in_full": sum(1 for r in app if r.edits is not None),
                 "read_in_full_rule": {"under_bytes": FULL_READ_BYTES, "modified_within_days": FULL_READ_DAYS},
                 "tail_reads_with_no_counter_in_the_tail": sum(1 for r in app if r.tail_without_counter),
                 "every_rollout": aggregate(every), "app": aggregate(app)}

    git_out = None
    if not args.no_git:
        codex_for_git = first_of_each(app if args.git_codex == "app" else every)
        git_now = time.time() if args.now is None else now
        claude_asks = askings(claude, run_roots(claude), git_now, args.git_days)
        codex_asks = askings(codex_for_git, run_roots(codex_for_git), git_now, args.git_days)
        snap, info = run_git(claude_asks + codex_asks, time.time(), home, args.protected, args.git_checkouts)
        git_out = {"days": args.git_days, "codex_records": args.git_codex, "pass": info,
                   "claude": classify_against_git(claude_asks, snap), "codex": classify_against_git(codex_asks, snap)}

    stores_out = None
    if not args.no_stores:
        tmp = tempfile.mkdtemp(prefix="herdway-handoff-probe-")
        try:
            places = Places(os.path.expanduser("~"), [claude_root, codex_root])
            stores_out = {"cursor": read_cursor(tmp, stats), "antigravity": read_antigravity(tmp, places, stats)}
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    quota_out = None
    if not args.no_quota:
        def limits(records):
            out = []
            for r in records:
                e = r.last_turn_ending
                if e is not None and e.kind == "limit" and e.at is not None:
                    out.append(e.at)
            return out
        quota_out = quota_at_limits(args.quota_file, limits(claude), limits(every))

    result = {"probe": "tools/handoff_probe.py", "mirrors": "Herdway readers of 2026-10-12", "claude": claude_out, "codex": codex_out,
              "git": git_out, "stores": stores_out, "quota_at_limits": quota_out}
    if args.json:
        json.dump(result, sys.stdout, indent=1)
        print()
        return

    print("Claude Code · last %d days · %s transcripts and %s spawned runs · %s lines (%s files unreadable)"
          % (claude_days, _n(n_top), _n(n_kids), _n(stats["lines"]), _n(stats["unreadable files"])))
    _report(claude_out["counts"], "Sessions", True)
    print("  Sessions whose tree (the session and its runs) changed a file: %s" % _n(claude_out["counts"].get("top_level_sessions_whose_tree_changed_files", 0)))
    print("  file-history (Claude Code's checkpoints): %s" % claude_out["file_history"])
    print()
    print("Codex · last %d days · %s rollouts · %s lines (%s files unreadable)"
          % (codex_days, _n(len(every)), _n(cstats["lines"]), _n(cstats["unreadable files"])))
    print("  Every rollout in the window, each read in full:")
    _report(codex_out["every_rollout"], "Threads", False)
    print("  The app's own counts — the %s rollouts it reads in full (under 60 MB, modified in the last 14 days; the app asks"
          " Codex's database when a thread was updated, this script the file's modification time; %s tail reads hold no counter"
          " in their last 256 KB, which the app reads once more in full when the database says the thread used tokens):"
          % (_n(codex_out["read_in_full"]), _n(codex_out["tail_reads_with_no_counter_in_the_tail"])))
    _report(codex_out["app"], "Threads", False)
    print()
    if git_out:
        p = git_out["pass"]
        print("git · sessions of the last %d days · Codex records: %s · %s" % (git_out["days"], git_out["codex_records"], _flat(
            {k: v for k, v in p.items() if not isinstance(v, dict)})))
        if "calls_by_command" in p:
            print("  calls by command: %s · files not looked for, by reason: %s"
                  % (_flat(p["calls_by_command"]), _flat(p["files_not_looked_for_by_reason"])))
        for a in ("claude", "codex"):
            g = git_out[a]
            print("  %s · %s sessions asked about · files by git's word: %s" % (a, _n(g["sessions_asked_about"]), _flat(g["files_by_state"])))
            print("    sessions: %s · uncommitted files in them %s · those sessions' last turn: %s"
                  % (_flat(g["sessions_by_state"]), _n(g["uncommitted_files_in_those_sessions"]), _flat(g["sessions_with_uncommitted_files_by_last_turn"])))
        print()
    if stores_out:
        print("Cursor · %s" % stores_out["cursor"])
        print("Antigravity · %s" % stores_out["antigravity"])
        print()
    if quota_out:
        print("Quota at limits · %s" % quota_out)


if __name__ == "__main__":
    main()
