import Foundation

/// One recorded change to one file, read back from the transcript when a row's Show in conversation is pressed
/// (HANDOFF_PLAN T98).
///
/// The index keeps how often a file was changed and by how many lines, never the change (RECORD_PLAN §3 rule 4). This
/// is the other half: the tool call's own words — what an Edit replaced and with what, what a Write wrote, the diff
/// Codex recorded — and the agent's confirmation or its error, read from the agent's file now and kept nowhere.
struct EditRecord: Identifiable, Hashable, Sendable {
    var id: String { "\(source)|\(line)|\(ordinal)" }
    /// The record id of the session or run whose transcript holds it.
    var source: String
    /// The transcript line the result sits on, 1-based as `JSONL.forEachLine` counts.
    var line: Int
    var ordinal: Int
    var at: Date?
    /// The agent's own name for the tool: `Edit`, `Write`, `MultiEdit`, `NotebookEdit`; Codex's is `apply_patch`.
    var tool: String
    /// What this one call did, counted the way the index counted it.
    var tally: FileEditTally
    /// The record's own text, each cut at `EditRecords.excerptLimit`: what was replaced, and what it was replaced with —
    /// or the content a create wrote, or the diff Codex recorded.
    var before: String?
    var after: String?
    /// Whether either side or the agent's result text was cut.
    var cut = false
    /// The agent's own words about the call: Claude Code's confirmation or its error, what Codex's patch tool printed.
    var said: String?
    /// Codex's own word for how the patch went (`completed`, `failed`, `declined`), and where a moved file came from.
    /// Fields of the record, said by Herdway — never quoted as the agent's words.
    var status: String?
    var movedFrom: String?
}

enum EditRecords {
    /// The most characters of a record's own text one side shows.
    static let excerptLimit = 2_000
    /// The most records one file's pane lists; a file edited more often than this says so.
    static let limit = 200

    struct Loaded: Sendable, Equatable {
        var records: [EditRecord] = []
        /// A transcript that could not be read, or was a database row rather than a file.
        var unreadable = false
        var beyondLimit = false
    }

    /// The path as a transcript writes it inside a JSON string: quotes and backslashes escaped, the solidus not —
    /// `JSON.stringify` and `serde_json` both leave it alone.
    static func needle(_ path: String) -> [UInt8] {
        guard let data = try? JSONSerialization.data(withJSONObject: path, options: [.fragmentsAllowed, .withoutEscapingSlashes]), data.count >= 2 else {
            return Array(path.utf8)
        }
        return Array(data.dropFirst().dropLast())
    }

    /// The same path from a writer that escapes the solidus too, which JSON also allows. A line is read when it holds
    /// either spelling; whether it names this file is then settled on the parsed value, not on bytes.
    static func escapedNeedle(_ path: String) -> [UInt8] {
        Array(String(decoding: needle(path), as: UTF8.self).replacingOccurrences(of: "/", with: "\\/").utf8)
    }

    private static func names(_ line: Data, _ needles: [[UInt8]]) -> Bool { needles.contains { JSONL.contains(line, $0) } }

    private static func excerpt(_ text: String?) -> (text: String?, cut: Bool) {
        guard let text, !text.isEmpty else { return (nil, false) }
        return text.count > excerptLimit ? (String(text.prefix(excerptLimit)), true) : (text, false)
    }

    /// Every recorded change to `path` in the transcripts of `sessions`, oldest first within each.
    static func load(path: String, sessions: [SessionRecord]) -> Loaded {
        var out = Loaded()
        for session in sessions {
            guard !Task.isCancelled else { break }
            guard !session.transcriptPath.hasPrefix("db:") else { out.unreadable = true; continue }
            let url = URL(fileURLWithPath: session.transcriptPath)
            let found: [EditRecord]?
            switch session.agent {
            case .claude: found = claude(url, path: path, source: session.id, cwd: session.projectPath.nonEmpty)
            case .codex: found = codex(url, path: path, source: session.id, cwd: session.projectPath)
            default: found = nil
            }
            guard let found else { out.unreadable = true; continue }
            out.records += found
        }
        if out.records.count > limit {
            out.records = newest(out.records, limit: limit)
            out.beyondLimit = true
        }
        return out
    }

    /// The `limit` most recent of `records`, in the order given. Read source by source — the session, then each run —
    /// the suffix was the runs' changes whenever they made 200, and a session that edited the file after them lost its
    /// newest under a header that says "the last 200". Sources are interleaved by time; within one, the order it was
    /// written in stands — a change with no time, or a clock that went back, is as recent as the one before it there.
    static func newest(_ records: [EditRecord], limit: Int) -> [EditRecord] {
        guard records.count > limit else { return records }
        var latest: [String: Date] = [:]
        let keyed = records.enumerated().map { offset, record -> (at: Date, offset: Int) in
            let previous = latest[record.source] ?? .distantPast
            let at = max(previous, record.at ?? previous)
            latest[record.source] = at
            return (at, offset)
        }
        let kept = Set(keyed.sorted { ($0.at, $0.offset) < ($1.at, $1.offset) }.suffix(limit).map(\.offset))
        return records.enumerated().filter { kept.contains($0.offset) }.map(\.element)
    }

    /// Claude Code: each Edit, Write or notebook call that names the path, with the record beside its result. Nil when
    /// the transcript could not be read to its end.
    static func claude(_ url: URL, path: String, source: String, cwd: String? = nil) -> [EditRecord]? {
        let toolNeedles = ClaudeEdits.tools.map(needle)
        var pending: [String: (tool: String, path: String?, edits: Int)] = [:]
        var out: [EditRecord] = []
        var index = 0
        var sessionCwd = cwd
        func folder(in line: Data) -> String? {
            guard let raw = JSONL.rawValue(line, topLevelKey: "cwd"),
                  let folder = (try? JSONSerialization.jsonObject(with: raw, options: [.fragmentsAllowed])) as? String,
                  folder.hasPrefix("/") else { return nil }
            return folder
        }
        // A fork's copy of its spawner's history is the spawner's, as the index reads it (`forkSpawnRecord`): a run
        // spawned by another run opens with that run's records verbatim, its Edit calls among them, and they were
        // listed again as this run's own, at lines inside the copy.
        let copiedThrough = ClaudeTranscripts.childMetadata(for: url).forkToolUseId
            .flatMap { ClaudeTranscripts.forkSpawnRecord(in: url, toolUseId: $0) } ?? 0
        let complete = JSONL.forEachLine(at: url) { line in
            guard !Task.isCancelled else { return false }
            index += 1
            if index <= copiedThrough { return true }
            // A branch's copy of another session's records is that session's, as the index reads it.
            if ClaudeTranscripts.isCopiedBranchRecord(line) { return true }
            if sessionCwd == nil { sessionCwd = folder(in: line) }
            guard let rawType = JSONL.rawValue(line, topLevelKey: "type"),
                  let type = (try? JSONSerialization.jsonObject(with: rawType, options: [.fragmentsAllowed])) as? String else { return true }
            if type == "assistant" {
                guard JSONL.contains(line, "\"tool_use\""), names(line, toolNeedles),
                      let raw = JSONL.rawValue(line, topLevelKey: "message"), let message = JSONL.object(raw) else { return true }
                for block in (message["content"] as? [[String: Any]]) ?? [] where block.string("type") == "tool_use" {
                    guard let id = block.string("id"), let name = block.string("name"), ClaudeEdits.tools.contains(name) else { continue }
                    let input = block.dict("input")
                    // Match after the result arrives: its own filePath and cwd are the paths the index books.
                    // An absolute-path byte filter drops calls whose input or result names the file relatively.
                    pending[id] = (name, input?.string("file_path") ?? input?.string("notebook_path"), (input?["edits"] as? [Any])?.count ?? 1)
                }
                return true
            }
            guard type == "user", !pending.isEmpty, JSONL.contains(line, "\"tool_use_id\""),
                  let raw = JSONL.rawValue(line, topLevelKey: "message"), let message = JSONL.object(raw),
                  let blocks = message["content"] as? [[String: Any]] else { return true }
            let results = blocks.filter { $0.string("type") == "tool_result" }
            var record: ClaudeEdits.Result? = nil
            var texts: [String: Data] = [:]
            if let whole = JSONL.rawValue(line, topLevelKey: "toolUseResult") {
                record = ClaudeEdits.result(inLine: line)
                texts = JSONL.topLevelValues(whole, keys: ["oldString", "newString", "content", "new_source", "old_source"])
            }
            var given = false
            let resultCwd = folder(in: line) ?? sessionCwd
            for block in results {
                guard let id = block.string("tool_use_id"), let call = pending.removeValue(forKey: id) else { continue }
                // The line's one record is this call's when it is the line's only result, or names this file — and
                // then the first such call's alone, as the index books it.
                let named = results.count == 1 || (!given && call.path != nil && ClaudeEdits.filePath(record) == call.path)
                let own = named ? record : nil
                if named { given = true }
                guard let booked = ClaudeEdits.filePath(own)?.nonEmpty ?? call.path,
                      absolute(booked, cwd: resultCwd) == path else { continue }
                let failed = block.bool("is_error") == true
                func text(_ key: String) -> String? {
                    guard own != nil else { return nil }
                    return texts[key].flatMap { (try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed])) as? String }
                }
                let before = excerpt(text("oldString") ?? text("old_source"))
                let after = excerpt(text("newString") ?? text("content") ?? text("new_source"))
                let said = (block["content"] as? String) ?? ((block["content"] as? [[String: Any]])?.compactMap { $0.string("text") }.joined(separator: "\n"))
                let spoken = excerpt(said?.trimmingCharacters(in: .whitespacesAndNewlines))
                out.append(EditRecord(source: source, line: index, ordinal: out.count, at: ClaudeTranscripts.timestamp(in: line), tool: call.tool,
                                      tally: ClaudeEdits.tally(tool: call.tool, result: own, isError: failed, inputEdits: call.edits),
                                      before: before.text, after: after.text, cut: before.cut || after.cut || spoken.cut,
                                      said: spoken.text))
            }
            return true
        }
        return complete ? out : nil
    }

    /// Codex: each `FileChange` item that names the path, or moved a file to it.
    static func codex(_ url: URL, path: String, source: String, cwd: String?) -> [EditRecord]? {
        var out: [EditRecord] = []
        var index = 0
        var turnCwd = cwd
        var replayLimit: Date?
        var spawned = false
        var completedIDs = Set<String>()
        let complete = JSONL.forEachLine(at: url) { line in
            guard !Task.isCancelled else { return false }
            index += 1
            if index == 1, let d = JSONL.object(line), d.string("type") == "session_meta", let p = d["payload"] as? [String: Any] {
                spawned = p.string("parent_thread_id")?.nonEmpty != nil
                if spawned || p.string("forked_from_id")?.nonEmpty != nil {
                    replayLimit = ClaudeTranscripts.date(p.string("timestamp"))?.addingTimeInterval(CodexSessions.replayWindow)
                }
            } else if let limit = replayLimit {
                // The same boundary the index uses: a fork's copied prefix, or a parent's history replayed into
                // its spawned run, is not a change this session made.
                if spawned, JSONL.contains(line, "\"inter_agent_communication_metadata\""),
                   JSONL.object(line)?.string("type") == "inter_agent_communication_metadata" {
                    replayLimit = nil
                } else if let at = ClaudeTranscripts.timestamp(in: line), at > limit {
                    replayLimit = nil
                } else {
                    return true
                }
            }
            if JSONL.string(line, topLevelKey: "type") == "turn_context", let d = JSONL.object(line),
               let folder = (d["payload"] as? [String: Any])?.string("cwd")?.nonEmpty { turnCwd = folder }
            guard let raw = CodexEvents.completedItem(in: line), JSONL.string(raw, topLevelKey: "type") == "FileChange",
                  let item = JSONL.object(raw),
                  let map = item["changes"] as? [String: Any], let changes = CodexEdits.changes(item, cwd: turnCwd) else { return true }
            if let id = item.string("id"), !id.isEmpty, !completedIDs.insert(id).inserted { return true }
            let status = item.string("status")
            for key in map.keys.sorted() {
                guard let change = map[key] as? [String: Any] else { continue }
                let from = CodexEdits.absolute(key, cwd: turnCwd)
                // A failed or declined move left the source in place. Its intended destination is not a file
                // this call changed, and "moved from" would describe something the record says did not happen.
                let to = status == "completed" ? (change["move_path"] as? String)?.nonEmpty.flatMap { CodexEdits.absolute($0, cwd: turnCwd) } : nil
                guard from == path || to == path, let tally = changes.first(where: { $0.path == (to ?? from) })?.tally else { continue }
                var before: (text: String?, cut: Bool) = (nil, false), after: (text: String?, cut: Bool) = (nil, false)
                switch change.string("type") {
                case "add": after = excerpt(change["content"] as? String)
                case "delete": before = excerpt(change["content"] as? String)
                default: after = excerpt(change["unified_diff"] as? String)
                }
                // What the patch tool printed is Codex's; the item's status and where a file came from are fields of
                // its record, which Herdway reads out and does not put in Codex's mouth.
                let printed = [item.string("stdout"), item.string("stderr")].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty }.first
                let spoken = excerpt(printed)
                out.append(EditRecord(source: source, line: index, ordinal: out.count, at: ClaudeTranscripts.timestamp(in: line), tool: "apply_patch",
                                      tally: tally, before: before.text, after: after.text, cut: before.cut || after.cut || spoken.cut,
                                      said: spoken.text, status: status,
                                      movedFrom: (to != nil && from != to) ? FS.abbreviate(from ?? key) : nil))
            }
            return true
        }
        return complete ? out : nil
    }

    private static func absolute(_ path: String, cwd: String?) -> String? { EditPaths.absolute(path, cwd: cwd) }
}
