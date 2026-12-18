import Foundation

// MARK: - What it changed: the files an agent recorded editing (HANDOFF_PLAN T98)
//
// Every agent Herdway reads writes down what its edit tools did. Claude Code puts a `toolUseResult` beside the result
// of each Edit and Write — the file, whether it was created, the patch it applied, and its own notes about the edit.
// Codex writes a `FileChange` item for every patch it applies, file by file, with whether the patch completed. This
// file turns those records into one tally per file and session: how often, how many lines, where the file is, and the
// line of the transcript the last of them sits on.
//
// What it is not. It is the agent's record of what it asked its edit tools to do — a command that wrote a file through
// a shell leaves no such record (L32) — and it says nothing about the file now: whether a change is still there,
// committed or reverted is git's to say (`GitState`), with its own time. The two are never joined into a cause.
//
// The index keeps counts, places and line offsets only. A patch, a file's content, an old or a new string never reach
// the cache (RECORD_PLAN §3 rule 4); the inspector reads them back from the transcript when a row is opened.

/// Where a changed file is, read from its path alone. A class, not a judgement.
///
/// `CommandReview.Place` answers the same question for a command's targets, and the two are kept apart on purpose
/// (HANDOFF_PLAN §11): this one adds the agent's own folder — Claude Code's memory notes, a skill it wrote for itself —
/// and merging them would move a command under `~/.claude` out of a bucket the record plan already ships.
enum EditPlace: String, Codable, Sendable, CaseIterable {
    case insideProject, agentHome, temporary, home, elsewhere, unknown

    /// The folders macOS and the agents use for throwaway files.
    static let temporaryRoots = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"]

    /// Every agent's own folder, so an edit there is not read as an edit to the person's files. `~/.gemini` whole,
    /// not only Antigravity's `config`: its conversations' own artifacts are written beside it.
    static func agentHomes() -> [String] {
        var out = AgentKind.allCases.map(\.homeDirectory.path)
        out.append(FS.home.appending(path: ".gemini").path)
        return out
    }

    private static func isUnder(_ path: String, _ root: String) -> Bool {
        let r = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        guard r.count > 1 else { return false }
        return path == r || path.hasPrefix(r + "/")
    }

    /// The agent's own folder first, then the session's project, then a temporary folder, then the home folder. A
    /// project that itself lives in a temporary folder is still the session's project: a scratch checkout's files
    /// are what the session was working on.
    static func of(_ path: String, project: String?, home: String, agentHomes: [String]) -> EditPlace {
        guard path.hasPrefix("/") else { return .unknown }
        if agentHomes.contains(where: { isUnder(path, $0) }) { return .agentHome }
        if let project, isUnder(path, project) { return .insideProject }
        if temporaryRoots.contains(where: { isUnder(path, $0) }) { return .temporary }
        if isUnder(path, home) { return .home }
        return .elsewhere
    }

    /// Whether git is asked about a file here at all. A temporary folder and an agent's own folder are not checkouts
    /// a person commits from; saying so is truer than "untracked".
    var isCheckedWithGit: Bool { self != .temporary && self != .agentHome && self != .unknown }
}

/// What one session's edit tools did to one file, as the agent recorded it.
///
/// Kept per file rather than per edit: the questions the Files column, the Changed block, the Projects line and the
/// git pass ask are about files, and a per-edit list would hold this Mac's 3,650 Claude Code edit results and 9,231
/// Codex items instead of the files they touched.
struct FileEditTally: Hashable, Sendable {
    /// Changes applied to a file that existed: an Edit, a Write over it, a notebook cell, a Codex update.
    var edits = 0
    /// Times the agent's tool created the file — its own `create`, the file did not exist.
    var creates = 0
    var deletes = 0
    /// Codex updates that also moved the file here (`move_path`).
    var moves = 0
    /// Lines the patches to an existing file added and removed; a deleted file's lines count as removed.
    var linesAdded = 0
    var linesRemoved = 0
    /// Lines of the content a create wrote. Apart from the patches' lines because Claude Code records no patch for a
    /// create — and its own session count adds a created file's every line, which is the whole difference between
    /// its number and the patches' (HANDOFF_PLAN R17).
    var createdLines = 0
    /// False once a change was booked whose lines the record does not hold: a notebook edit, Cursor's `edit_file_v2`,
    /// a result with no patch.
    var linesKnown = true
    /// Calls that changed nothing: a failed Edit, a Codex patch that failed or was declined.
    var failed = 0
    /// Claude Code: held for the machine's owner to review instead of written (`staged`); the file is unchanged.
    var held = 0
    /// Claude Code's own notes on an applied edit, counted: the person edited the proposed content in the permission
    /// dialog; the file had changed on disk since it was read; the result was not in the model's context.
    var userModified = 0
    var staleRecovered = 0
    var contentNotInModelContext = 0
    /// Claude Code: writes into its own memory folder, stamped with its date (`memdirStamped`).
    var memory = 0
    /// The last record of it: when, and the transcript line holding it — for Show in conversation.
    var lastAt: Date? = nil
    var lastLine: Int? = nil
    /// When the last call that changed it was recorded: what git's "since" is measured from. A call refused after
    /// the change is a later record and no later change — measured from it, a commit that holds the change would
    /// read as made before the edit.
    var changedAt: Date? = nil
    var place: EditPlace = .unknown

    /// Changes that were applied. A file whose every call failed was not changed.
    var applied: Int { edits + creates + deletes + moves }
    var wasChanged: Bool { applied > 0 }

    /// Two sessions' records of the same file, or two runs of one session's.
    static func + (l: FileEditTally, r: FileEditTally) -> FileEditTally {
        var out = l
        out.edits += r.edits; out.creates += r.creates; out.deletes += r.deletes; out.moves += r.moves
        out.linesAdded += r.linesAdded; out.linesRemoved += r.linesRemoved; out.createdLines += r.createdLines
        out.linesKnown = l.linesKnown && r.linesKnown
        out.failed += r.failed; out.held += r.held
        out.userModified += r.userModified; out.staleRecovered += r.staleRecovered
        out.contentNotInModelContext += r.contentNotInModelContext; out.memory += r.memory
        // The later record's line, with its time; a record without a time never displaces one that has it.
        if let rAt = r.lastAt, l.lastAt.map({ rAt >= $0 }) ?? true { out.lastAt = rAt; out.lastLine = r.lastLine }
        else if l.lastAt == nil, r.lastAt == nil, let later = r.lastLine { out.lastLine = later }
        if let rAt = r.changedAt, l.changedAt.map({ rAt > $0 }) ?? true { out.changedAt = rAt }
        if l.place == .unknown { out.place = r.place }
        return out
    }
    static func += (l: inout FileEditTally, r: FileEditTally) { l = l + r }
}

/// Only what differs from an empty tally is written: the cache holds one of these per file an agent changed, and most
/// of them are one edit with two line counts.
extension FileEditTally: Codable {
    private enum CodingKeys: String, CodingKey {
        case edits, creates, deletes, moves, linesAdded, linesRemoved, createdLines, linesKnown, failed, held
        case userModified, staleRecovered, contentNotInModelContext, memory, lastAt, lastLine, changedAt, place
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Held to `EditLines.limit` as well as to zero: these are summed with trapping `+` from here on, and a cache
        // file is a file — one with a count near `Int.max` would otherwise end the app the first time two were added.
        func int(_ k: CodingKeys) throws -> Int { min(EditLines.limit, max(0, try c.decodeIfPresent(Int.self, forKey: k) ?? 0)) }
        self.init()
        edits = try int(.edits); creates = try int(.creates); deletes = try int(.deletes); moves = try int(.moves)
        linesAdded = try int(.linesAdded); linesRemoved = try int(.linesRemoved); createdLines = try int(.createdLines)
        linesKnown = try c.decodeIfPresent(Bool.self, forKey: .linesKnown) ?? true
        failed = try int(.failed); held = try int(.held)
        userModified = try int(.userModified); staleRecovered = try int(.staleRecovered)
        contentNotInModelContext = try int(.contentNotInModelContext); memory = try int(.memory)
        lastAt = try c.decodeIfPresent(Date.self, forKey: .lastAt)
        lastLine = try c.decodeIfPresent(Int.self, forKey: .lastLine)
        // Written only where it is not the last record's time, which for nearly every file it is.
        changedAt = c.contains(.changedAt) ? try c.decodeIfPresent(Date.self, forKey: .changedAt) : (wasChanged ? lastAt : nil)
        // A place a later build names decodes as unknown rather than refusing the cache.
        place = (try c.decodeIfPresent(String.self, forKey: .place)).flatMap(EditPlace.init(rawValue:)) ?? .unknown
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func put(_ v: Int, _ k: CodingKeys) throws { if v != 0 { try c.encode(v, forKey: k) } }
        try put(edits, .edits); try put(creates, .creates); try put(deletes, .deletes); try put(moves, .moves)
        try put(linesAdded, .linesAdded); try put(linesRemoved, .linesRemoved); try put(createdLines, .createdLines)
        if !linesKnown { try c.encode(false, forKey: .linesKnown) }
        try put(failed, .failed); try put(held, .held)
        try put(userModified, .userModified); try put(staleRecovered, .staleRecovered)
        try put(contentNotInModelContext, .contentNotInModelContext); try put(memory, .memory)
        try c.encodeIfPresent(lastAt, forKey: .lastAt)
        try c.encodeIfPresent(lastLine, forKey: .lastLine)
        if changedAt != (wasChanged ? lastAt : nil) {
            if let changedAt { try c.encode(changedAt, forKey: .changedAt) } else { try c.encodeNil(forKey: .changedAt) }
        }
        if place != .unknown { try c.encode(place.rawValue, forKey: .place) }
    }
}

// MARK: - Counting lines

enum EditLines {
    /// The most lines one change can add to a tally: a count read out of an agent's file is summed with trapping `+`
    /// from then on, as `TokenUsage.count` says of tokens.
    static let limit = 1 << 32

    /// Lines of a file's content, as an editor counts them: a last line without a newline is still a line.
    static func count(_ text: String) -> Int {
        var text = text
        guard !text.isEmpty else { return 0 }
        // Contiguous first: a string bridged from `JSONSerialization` is walked through the bridge otherwise.
        text.makeContiguousUTF8()
        var newlines = 0, last: UInt8 = 0
        for b in text.utf8 {
            if b == 0x0A { newlines += 1 }
            last = b
        }
        return min(limit, newlines + (last == 0x0A ? 0 : 1))
    }

    /// The lines a unified diff adds and removes. Lines before the first hunk header are the diff's own headers
    /// (`--- a`, `+++ b`); from the first `@@` on, every line that starts with `+` or `-` is one of the file's — so a
    /// removed line that itself begins with `--` (an SQL comment, a rule in Markdown) is counted, where a test for
    /// `---` would have dropped it. Codex's diffs carry no file header at all (of 9,110 here 9,090 begin with a hunk
    /// header and 20 are empty), and may carry git's `\ No newline at end of file`, which is neither.
    ///
    /// Counted on bytes: a line ends at 0x0A and is told by its first byte. As Characters, the CR LF that ends each
    /// line of a Windows-style file is one Character and never a line break — such a file's diff read as about one
    /// line — and a line whose text opens with a combining mark has no `+` for `hasPrefix` to find.
    static func unifiedDiff(_ diff: String) -> (added: Int, removed: Int) {
        var diff = diff
        diff.makeContiguousUTF8()
        var added = 0, removed = 0, inHunk = false
        var length = 0, first: UInt8 = 0, second: UInt8 = 0
        func endLine() {
            guard length > 0 else { return }
            if first == 0x40, length > 1, second == 0x40 { inHunk = true; return }
            guard inHunk else { return }
            if first == 0x2B { added += 1 } else if first == 0x2D { removed += 1 }
        }
        for byte in diff.utf8 {
            if byte == 0x0A { endLine(); length = 0; continue }
            if length == 0 { first = byte } else if length == 1 { second = byte }
            length += 1
        }
        endLine()
        return (min(limit, added), min(limit, removed))
    }

    /// The lines Claude Code's `structuredPatch` adds and removes: each hunk's `lines`, marked `+`, `-` or a space —
    /// told by the first byte, for the reason `unifiedDiff` gives.
    static func structuredPatch(_ hunks: [Any]) -> (added: Int, removed: Int) {
        var added = 0, removed = 0
        for case let hunk as [String: Any] in hunks {
            for case let line as String in (hunk["lines"] as? [Any]) ?? [] {
                switch line.utf8.first {
                case 0x2B: added += 1
                case 0x2D: removed += 1
                default: break
                }
            }
        }
        return (min(limit, added), min(limit, removed))
    }
}

// MARK: - Claude Code

/// Claude Code's edit tools and what the record beside each result says the tool did.
///
/// Read in the 2.1.294 binary. Edit's result (`AIe`/`qFr`): `filePath`, `oldString`, `newString`, `originalFile`,
/// `structuredPatch`, `userModified`, `replaceAll`, and where they apply `staleRecovered`, `contentNotInModelContext`,
/// `memdirStamped`, `staged`. Write's (`bEt`/`Meo`): `type` (`create` | `update`), `filePath`, `content`,
/// `structuredPatch` — empty for a create — `originalFile`, `userModified`, `memdirStamped`, `staged`. NotebookEdit's
/// (`ZFr`): `notebook_path`, `edit_mode`, `error` when it failed, and no patch. A call the tool refused carries a
/// string there instead and `is_error` on its block. `MultiEdit` is no longer a tool in 2.1.294 — its name survives
/// only in permission rules and hook matchers — so a call of it from an older build is counted by the edits its input
/// lists, with its lines when the result carries a patch.
enum ClaudeEdits {
    static let tools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]
    /// The members of a `toolUseResult` this reader looks at. `originalFile` only for whether it is null.
    static let resultKeys: Set<String> = ["type", "filePath", "structuredPatch", "originalFile", "content", "userModified",
                                          "staleRecovered", "contentNotInModelContext", "memdirStamped", "staged", "error"]

    /// The line's `toolUseResult`, as its few members' raw values: nil when the line carries none, `failure` when the
    /// value is the string Claude Code writes for a call its tool refused.
    enum Result {
        case members([String: Data])
        case failure
    }

    static func result(inLine line: Data) -> Result? {
        guard let raw = JSONL.rawValue(line, topLevelKey: "toolUseResult"), let first = raw.first else { return nil }
        if first == UInt8(ascii: "\"") { return .failure }
        guard first == UInt8(ascii: "{") else { return nil }
        return .members(JSONL.topLevelValues(raw, keys: resultKeys))
    }

    private static func isTrue(_ raw: Data?) -> Bool { raw.map { $0.elementsEqual("true".utf8) } ?? false }
    private static func string(_ raw: Data?) -> String? {
        raw.flatMap { (try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed])) as? String }
    }

    /// The file a result says its tool wrote, for telling whose result a line with several blocks carries.
    static func filePath(_ result: Result?) -> String? {
        guard case .members(let m)? = result else { return nil }
        return string(m["filePath"])
    }

    /// One call's contribution to its file's tally.
    ///
    /// - Parameters:
    ///   - result: the `toolUseResult` beside the call's result, or nil when the line holds none that is this call's.
    ///   - isError: the result block's own `is_error`.
    ///   - inputEdits: how many edits a MultiEdit's input listed.
    static func tally(tool: String, result: Result?, isError: Bool, inputEdits: Int = 1) -> FileEditTally {
        var t = FileEditTally()
        guard !isError, let result else {
            // Refused, or no record of what it did: a result block alone says only that the call returned.
            if isError { t.failed = 1 } else { t.edits = max(1, inputEdits); t.linesKnown = false }
            return t
        }
        guard case .members(let m) = result else { t.failed = 1; return t }
        // Held for the machine's owner to review: "the file is unchanged", in the schema's own words.
        if isTrue(m["staged"]) { t.held = 1; return t }
        if tool == "NotebookEdit" {
            if let error = string(m["error"]), !error.isEmpty { t.failed = 1; return t }
            t.edits = 1
            t.linesKnown = false
            return t
        }
        // A Write whose `type` an older build left out is a create when there was no file before it.
        let creates = tool == "Write" && (string(m["type"]).map { $0 == "create" }
                                          ?? (m["originalFile"].map { $0.elementsEqual("null".utf8) } ?? false))
        let hunks = m["structuredPatch"].flatMap { raw -> [Any]? in
            guard !JSONC.nestsTooDeep(raw) else { return nil }
            return (try? JSONSerialization.jsonObject(with: raw, options: [])) as? [Any]
        }
        if creates {
            t.creates = 1
            if let content = string(m["content"]) { t.createdLines = EditLines.count(content) } else { t.linesKnown = false }
        } else {
            t.edits = tool == "MultiEdit" ? max(1, inputEdits) : 1
            if let hunks {
                let lines = EditLines.structuredPatch(hunks)
                t.linesAdded = lines.added
                t.linesRemoved = lines.removed
                // A Write over a file that existed, with an empty patch: the 2.1.294 schema says it is "empty when
                // nothing changed, the diff timed out, or — with originalFile null on an update — the previous
                // content was too large to diff". Which of the three, the record does not say: not zero lines.
                if tool == "Write", hunks.isEmpty { t.linesKnown = false }
            } else {
                t.linesKnown = false
            }
        }
        if isTrue(m["userModified"]) { t.userModified = 1 }
        if isTrue(m["staleRecovered"]) { t.staleRecovered = 1 }
        if isTrue(m["contentNotInModelContext"]) { t.contentNotInModelContext = 1 }
        if isTrue(m["memdirStamped"]) { t.memory = 1 }
        return t
    }
}

// MARK: - Codex

/// A patch Codex applied, declined or failed, file by file: the `FileChange` item of an `item_completed` event.
///
/// codex-rs `protocol/src/items.rs` (`FileChangeItem`) and `protocol.rs` (`FileChange`, `PatchApplyStatus`) at
/// `rust-v0.160.1`: `changes` maps a path to `{type: "add", content}`, `{type: "delete", content}` or
/// `{type: "update", unified_diff, move_path}`, and `status` is `completed`, `failed` or `declined`. Only the
/// completed item carries a status — the started one carries `auto_approved` instead (`core/src/tools/events.rs`) and
/// is not kept in a rollout — so this reads `item_completed` alone, and an item with no status is not a change it can
/// vouch for. Written whether the model called the patch tool or its JavaScript `exec` tool did.
enum CodexEdits {
    struct Change: Hashable, Sendable {
        var path: String
        var tally: FileEditTally
    }

    /// Check the actual completion envelope, independent of field order or whitespace.
    static func isFileChange(_ line: Data) -> Bool {
        guard let item = CodexEvents.completedItem(in: line) else { return false }
        return JSONL.string(item, topLevelKey: "type") == "FileChange"
    }

    /// The changes of the `FileChange` item on `line`, each as one file's tally, or nil for any other line.
    static func changes(line: Data, cwd: String?) -> [Change]? {
        guard let raw = CodexEvents.completedItem(in: line),
              let item = JSONL.object(raw) else { return nil }
        return changes(item, cwd: cwd)
    }

    static func changes(_ item: [String: Any], cwd: String?) -> [Change]? {
        guard item.string("type") == "FileChange", let map = item["changes"] as? [String: Any] else { return nil }
        let status = item.string("status")
        // Sorted, so two reads of one item book its files in one order whatever the dictionary's hashing did.
        return map.keys.sorted().compactMap { key -> Change? in
            guard let change = map[key] as? [String: Any], let path = absolute(key, cwd: cwd) else { return nil }
            var t = FileEditTally()
            guard status == "completed" else {
                // `failed`, `declined`, or no status at all: asked for, and not a change this record vouches for.
                t.failed = 1
                return Change(path: path, tally: t)
            }
            switch change.string("type") {
            case "add":
                t.creates = 1
                if let content = change["content"] as? String { t.createdLines = EditLines.count(content) } else { t.linesKnown = false }
            case "delete":
                t.deletes = 1
                if let content = change["content"] as? String { t.linesRemoved = EditLines.count(content) } else { t.linesKnown = false }
            case "update":
                // An update whose diff is empty (20 of 9,110 here) says a patch was applied and holds no line of it.
                if let diff = change["unified_diff"] as? String, !diff.isEmpty {
                    let lines = EditLines.unifiedDiff(diff)
                    t.linesAdded = lines.added
                    t.linesRemoved = lines.removed
                } else {
                    t.linesKnown = false
                }
                // The file is where the patch moved it: that is the path git can be asked about afterwards.
                if let moved = (change["move_path"] as? String)?.nonEmpty, let destination = absolute(moved, cwd: cwd) {
                    t.moves = 1
                    return Change(path: destination, tally: t)
                }
                t.edits = 1
            default:
                return nil
            }
            return Change(path: path, tally: t)
        }
    }

    /// Every path of every item here is absolute; a relative one is joined to the folder the thread runs in.
    static func absolute(_ path: String, cwd: String?) -> String? { EditPaths.absolute(path, cwd: cwd) }
}

/// The path an edit record names, as one key.
enum EditPaths {
    /// An absolute path as the record wrote it; a relative one under `cwd`, with `.` and `..` resolved and nothing
    /// respelled. `CommandReview.normalized` would write `/private/tmp` as `/tmp`, which is right for showing a
    /// command's target and wrong for a key: the same file named absolutely keeps the spelling the agent used, and a
    /// project under `/private/tmp` would find its own file outside itself.
    static func absolute(_ path: String, cwd: String?) -> String? {
        guard !path.isEmpty else { return nil }
        // An absolute path keeps its spelling unless it climbs: `/proj/../.ssh/authorized_keys` begins with the
        // project's path and is not in the project. Left as written it was filed *inside the project*, which is
        // also what excuses a path from the iCloud Drive and volume guard before git is asked about it.
        let climbs = path.hasPrefix("/") && path.split(separator: "/").contains { $0 == ".." || $0 == "." }
        if path.hasPrefix("/"), !climbs { return path }
        guard climbs || cwd?.hasPrefix("/") == true else { return nil }
        var parts: [Substring] = []
        for part in (climbs ? [] : cwd!.split(separator: "/", omittingEmptySubsequences: true)) + path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }
}

// MARK: - One transcript's log

/// The files one transcript's walk has seen changed, held to a cap.
struct FileEditLog {
    /// The most files one session keeps. The largest here changed 236; past the cap the count goes on and the rows stop.
    static let limit = 1_000

    private(set) var tallies: [String: FileEditTally] = [:]
    private(set) var beyondCap = 0
    private var dropped = Set<String>()

    /// The longest path kept, in bytes: one under macOS's own `PATH_MAX` of 1,024, which counts the byte that ends the
    /// string. A longer one names no file this Mac can hold, and a record is not trusted to be short — one of a
    /// million characters would be written to the cache whole and, handed to `git ls-files` with the real files
    /// beside it, keep git from starting at all.
    static let longestPath = 1_023

    mutating func add(_ tally: FileEditTally, path: String, place: EditPlace, at: Date?, line: Int) {
        guard path.utf8.count <= Self.longestPath, !path.utf8.contains(0) else { return }
        var tally = tally
        tally.place = place
        tally.lastAt = at
        tally.lastLine = line
        tally.changedAt = tally.wasChanged ? at : nil
        if let existing = tallies[path] {
            tallies[path] = existing + tally
        } else if tallies.count < Self.limit {
            tallies[path] = tally
        } else if tally.wasChanged, dropped.count < 100_000, dropped.insert(path).inserted {
            // Past the cap only the count goes on, and it is a count of files changed: a path whose call failed is not one.
            beyondCap += 1
        }
    }
}

// MARK: - Derived

/// A session's changes in a few numbers, for the Files column, the block's header and the lines that count sessions.
struct EditSummary: Hashable, Sendable {
    /// Files with at least one applied change.
    var files = 0
    var created = 0
    var deleted = 0
    var linesAdded = 0
    var linesRemoved = 0
    var createdLines = 0
    /// Whether every changed file's lines are in the record.
    var linesKnown = true
    /// Changed files outside the session's project, the agent's own folder not among them.
    var outsideProject = 0
    var inAgentHome = 0
    var inMemory = 0
    /// Calls that changed nothing, over every file, and files none of whose calls did.
    var failedCalls = 0
    var failedOnly = 0
    var held = 0

    init(_ edits: [String: FileEditTally]) {
        for t in edits.values {
            failedCalls += t.failed
            held += t.held
            guard t.wasChanged else {
                if t.failed > 0 { failedOnly += 1 }
                continue
            }
            files += 1
            if t.creates > 0 { created += 1 }
            if t.deletes > 0 { deleted += 1 }
            linesAdded += t.linesAdded; linesRemoved += t.linesRemoved; createdLines += t.createdLines
            if !t.linesKnown { linesKnown = false }
            switch t.place {
            case .agentHome: inAgentHome += 1
            case .insideProject: break
            default: outsideProject += 1
            }
            if t.memory > 0 { inMemory += 1 }
        }
    }
}

/// One file of a session's Changed block: the session's own record of it summed with the runs it spawned.
struct ChangedFile: Identifiable, Hashable, Sendable {
    var id: String { path }
    let path: String
    var tally: FileEditTally
    /// The records whose transcripts hold an edit of it, the session's own first — where Show in conversation reads.
    var sources: [String]
}

/// A session and everything it spawned, as one list of files.
///
/// A Claude Code session hands much of its editing to the runs it spawns — 133 spawned runs made an edit here against
/// 105 sessions — and the person asks what *the session* changed. So the block, the Files cell of a table that hides
/// spawned runs, the git pass and the Doctor's card all read the session with its runs folded in.
enum EditRollup {
    /// The files `root` and the runs under it changed. `members` are the records of its tree, any order; nil when
    /// `root` itself was not read for edits.
    ///
    /// A parent read from its tail says "not read", whatever its runs hold, as `filesChangedInTree` does: given its runs'
    /// files as the session's, the inspector said "Changed 1 file" beside a Files cell saying "not read in full", git
    /// was asked about that one file, and the session could read as every change committed.
    static func files(of root: SessionRecord, members: [SessionRecord]) -> [ChangedFile]? {
        guard root.fileEdits != nil, root.fileEditsUnread != true else { return nil }
        var byPath: [String: ChangedFile] = [:]
        // The session's own record first, so its line is the one a row opens on when both edited the file at once.
        let ordered = [root] + members.filter { $0.id != root.id }.sorted { ($0.startedAt ?? .distantPast, $0.id) < ($1.startedAt ?? .distantPast, $1.id) }
        for record in ordered {
            guard record.fileEditsUnread != true, let edits = record.fileEdits else { continue }
            for (path, tally) in edits {
                if var file = byPath[path] {
                    file.tally += tally
                    if !file.sources.contains(record.id) { file.sources.append(record.id) }
                    byPath[path] = file
                } else {
                    byPath[path] = ChangedFile(path: path, tally: tally, sources: [record.id])
                }
            }
        }
        return sorted(Array(byPath.values))
    }

    /// Most lines changed first, then by path: the order the block lists them in.
    static func sorted(_ files: [ChangedFile]) -> [ChangedFile] {
        files.sorted { a, b in
            let la = a.tally.linesAdded + a.tally.linesRemoved + a.tally.createdLines
            let lb = b.tally.linesAdded + b.tally.linesRemoved + b.tally.createdLines
            return la != lb ? la > lb : a.path < b.path
        }
    }

    /// Runs spawned by a session whose records were not read for edits, among `members`.
    static func unreadRuns(of root: SessionRecord, members: [SessionRecord]) -> Int {
        members.filter { $0.id != root.id && ($0.fileEdits == nil || $0.fileEditsUnread == true) }.count
    }
}

/// Which agents' edit records Herdway reads.
enum FileEditCoverage {
    static func isIncomplete(_ records: [SessionRecord]) -> Bool {
        records.contains { $0.fileEditsUnread == true || $0.fileEdits == nil || ($0.fileEditsUnplaced ?? 0) > 0 || ($0.fileEditsBeyondCap ?? 0) > 0 }
    }

    struct Reading {
        var sessions = 0
        var sessionsWithChanges = 0
        var substantialSessions = 0
        var substantialSessionsWithChanges = 0
        var unverifiedTools = Set<String>()
        var unread: Bool { substantialSessions >= 10 && substantialSessionsWithChanges == 0 }
    }

    /// Read the raw maps, not derived counts: one newly readable session must clear the unread stamp.
    static func readings(_ records: [SessionRecord], now: Date = Date()) -> [AgentKind: Reading] {
        let cutoff = now.addingTimeInterval(-7 * 86400)
        var result: [AgentKind: Reading] = [:]
        // The index rollup keeps the first record of each identity; coverage must count the same sessions.
        var seen = Set<String>()
        for record in records where seen.insert(record.id).inserted {
            guard agents.contains(record.agent), !record.isSubagent, !record.isChild,
                  record.hostSurface?.ordinary == true || record.agent == .cursor,
                  let ended = record.endedAt, ended >= cutoff, ended <= now else { continue }
            var reading = result[record.agent] ?? Reading()
            let changed = record.fileEdits?.values.contains(where: \.wasChanged) == true
                || (record.fileEditsBeyondCap ?? 0) > 0 || (record.fileEditsUnplaced ?? 0) > 0
            reading.sessions += 1
            if changed { reading.sessionsWithChanges += 1 }
            // Saturate at the only threshold needed; vendor counts cannot overflow a sum.
            if record.toolCalls.values.reduce(0, { min(20, $0 + min(20, max(0, $1))) }) >= 20 {
                reading.substantialSessions += 1
                if changed { reading.substantialSessionsWithChanges += 1 }
            }
            reading.unverifiedTools.formUnion(record.unverifiedFileTools ?? [])
            result[record.agent] = reading
        }
        return result
    }

    static func findings(_ records: [SessionRecord], now: Date = Date()) -> [DoctorFinding] {
        let recent = readings(records, now: now)
        // A completed inferred edit is evidence even while its session is working,
        // inside a child run, or outside the unread alarm's seven-day window.
        var unverified: [AgentKind: Set<String>] = [:]
        var seen = Set<String>()
        for record in records where seen.insert(record.id).inserted && agents.contains(record.agent) {
            guard let names = record.unverifiedFileTools, !names.isEmpty else { continue }
            unverified[record.agent, default: []].formUnion(names)
        }
        return Set(recent.keys).union(unverified.keys).sorted { $0.rawValue < $1.rawValue }.flatMap { agent in
            let reading = recent[agent] ?? Reading()
            var result: [DoctorFinding] = []
            if reading.unread {
                result.append(DoctorFinding(id: "files.unread.\(agent.rawValue)", severity: .info, category: .config, agent: agent,
                    title: "\(agent.displayName)'s changed files were not read",
                    detail: "Herdway read no changed files from the last \(reading.substantialSessions) \(agent.displayName) sessions. The agent may record edits in a new way; notes for its sessions say their files were not read.",
                    evidence: [], paths: [], fixes: [], reclaimBytes: nil, limitation: .vendorFormat))
            }
            if let tools = unverified[agent], !tools.isEmpty {
                result.append(DoctorFinding(id: "files.unverified.\(agent.rawValue)", severity: .info, category: .config, agent: agent,
                    title: "\(agent.displayName) used a file tool Herdway has not verified",
                    detail: "\(agent.displayName) used a file tool Herdway has not verified: \(tools.sorted().joined(separator: ", ")). Its files are listed; line counts are not.",
                    evidence: [], paths: [], fixes: [], reclaimBytes: nil, limitation: .vendorFormat))
            }
            return result
        }
    }

    /// Claude Code's `toolUseResult` and Codex's `FileChange` items (T98); the edit tools of a Cursor bubble's
    /// `toolFormerData` and Antigravity's `edit_file`, `write_file`, `write_to_file`, `replace_file_content` and `multi_replace_file_content`
    /// steps (T102, `StoreEdits.swift`). OpenCode and Copilot CLI: no edit record examined (L30).
    static let agents: Set<AgentKind> = [.claude, .codex, .cursor, .antigravity]
}
