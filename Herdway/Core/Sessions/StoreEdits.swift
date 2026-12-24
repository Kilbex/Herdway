import Foundation

// MARK: - What it changed, for the agents whose conversations are database rows (HANDOFF_PLAN T102)
//
// Cursor and Antigravity keep a conversation as rows of a database, not as lines of a transcript, and each writes down
// what its edit tools did: Cursor in the `toolFormerData` of the bubble that carried the call, Antigravity in the step
// the call became. Both are read here into the tallies `FileEdits.swift` defines, through the same `FileEditLog`, so
// the cap and the way two records of one file add up are Claude Code's and Codex's.
//
// What these records do not hold (L35). Cursor's current edit tool records two content ids and no line count. Neither
// agent records a turn's ending that Herdway reads. And a tally here has no transcript line to open — `lastLine` is nil.
//
// As in `FileEdits.swift`, counts, places and times only: no content, no old or new string and no diff leaves the store.

extension FileEditLog {
    /// The tallies of a conversation kept as database rows: there is no transcript line for a row to open on.
    var talliesWithoutLines: [String: FileEditTally] {
        tallies.mapValues { tally in
            var tally = tally
            tally.lastLine = nil
            return tally
        }
    }
}

// MARK: - Cursor

/// Cursor's edit tools, as a bubble's `toolFormerData` records them.
///
/// Read in Cursor 3.20.10's workbench bundle (`workbench.desktop.main.js`; byte offsets in that file) and checked
/// against a copy of this Mac's `state.vscdb` on 2026-10-12 — 137 calls in 16 composers.
///
/// - **The tools.** `aiserver.v1.ClientSideToolV2` (@13309120) numbers them: 7 `EDIT_FILE`, 11 `DELETE_FILE`, 38
///   `EDIT_FILE_V2`. The name is what the model was offered and the number is the record's shape: 3.20.10 writes every
///   edit as `edit_file_v2` (@16542552), while the builds that wrote this Mac's older composers recorded
///   `search_replace` and `write` with number 38 too (21 calls) and `edit_file` and `search_replace` with number 7 (22).
/// - **Whether it happened.** `status` is `loading` until the call ends, then `completed`, `error` — file not found,
///   permission refused, any other failure — or `cancelled`, for an edit that was turned down (@18339576).
///   `userDecision` is `accepted` or `rejected` and nothing else (`acceptToolCall` @29070395, `rejectToolCall`
///   @29071282, which sets `cancelled` with it); it is absent when nobody was asked — all 93 `edit_file_v2` calls here.
/// - **The result.** Number 7 carries `EditFileResult` (@13337287): `diff`, `isApplied`, `applyFailed`, `rejected`,
///   `diffBecameNoOpDueToOnSaveFixes`. Number 38 carries `EditFileV2Result` (@13335314): `fileWasCreated`, `diff`,
///   `rejected`, and as 3.20.10 writes it `beforeContentId` and `afterContentId` — two keys into the store's own
///   copies of the file, and no line count. Number 11 carries `DeleteFileResult` (@13357142): `rejected`, `fileNonExistent`,
///   `fileDeletedSuccessfully`. The store holds each as protobuf JSON, which leaves out a member that is not
///   `optional` while it is false or zero: `isApplied`, `fileWasCreated`, `linesRemoved`.
/// - **Lines.** `diff.chunks[]` is `EditFileResult.FileDiff.ChunkDiff` (@13338830): `diffString`, the two starts and
///   lengths, `linesAdded`, `linesRemoved`. The two counts are Cursor's own and equal the `+` and `-` lines of
///   `diffString` in all 71 chunks here (13 leave `linesRemoved` out: zero), so they are summed and the text is never
///   read out of the store.
/// - **Created or not.** Only `fileWasCreated` on the number-38 result says it per call. None of the 111 such results
///   here carries it and 3.20.10 never sets it by name, so a file Cursor created reads as edited here; the composer's
///   own `newlyCreatedFiles` list (@18339397) is not read.
///
/// What `isApplied: false` means for a completed call is not settled: 3.20.10 defines the field and neither reads nor
/// writes it, and all 20 results that carry it here say true. A number-7 result that does not say `isApplied: true` is
/// booked as a call that changed nothing, which is the reading that claims no change the record does not show.
enum CursorEdits {
    static let tools: Set<String> = ["edit_file_v2", "search_replace", "edit_file", "write", "delete_file"]

    /// `ClientSideToolV2`'s number for the tool whose result carries `isApplied`.
    static let editFile = 7

    /// What an edit tool's `result` says, as the few members this reader looks at.
    struct Outcome: Equatable, Sendable {
        var isApplied: Bool?
        var applyFailed: Bool?
        var rejected: Bool?
        var becameNoOp: Bool?
        var deleted: Bool?
        var created: Bool?
        /// The sums of `diff.chunks[].linesAdded` and `linesRemoved`; nil when the result carries no chunk list.
        var lines: Lines?

        struct Lines: Equatable, Sendable {
            var added: Int
            var removed: Int
        }
    }

    /// One edit-tool bubble.
    struct Call: Equatable, Sendable {
        var name: String
        /// `toolFormerData.tool`, the `ClientSideToolV2` number.
        var tool: Int?
        var status: String?
        var userDecision: String?
        /// The file as the call names it: `params.relativeWorkspacePath`, then `rawArgs.target_file` and `file_path`.
        /// The three agree in all 43 calls here that carry more than one.
        var paths: [String] = []
        var at: Date?
        var result: Outcome?
    }

    /// One call's contribution to its file's tally, or nil for a call with no outcome yet (`loading`): neither a
    /// change nor a failure is recorded for it.
    static func tally(_ call: Call) -> FileEditTally? {
        guard tools.contains(call.name), call.status != "loading" else { return nil }
        var t = FileEditTally()
        let result = call.result
        guard call.status == "completed", call.userDecision.map({ $0 == "accepted" }) ?? true, result?.rejected != true else {
            // An error, the person's refusal, or a status this reader does not know: not a change it can vouch for.
            t.failed = 1
            return t
        }
        if call.name == "delete_file" {
            // `fileNonExistent`, `rejected` or none of the three: Cursor's own reading is "Failed to delete file".
            guard result?.deleted == true else { t.failed = 1; return t }
            t.deletes = 1
            t.linesKnown = false
            return t
        }
        let carriesIsApplied = call.tool == editFile || (call.tool == nil && call.name == "edit_file")
        if carriesIsApplied, result?.isApplied != true || result?.applyFailed == true || result?.becameNoOp == true {
            t.failed = 1
            return t
        }
        if result?.created == true {
            t.creates = 1
            if let lines = result?.lines { t.createdLines = lines.added } else { t.linesKnown = false }
        } else {
            t.edits = 1
            if let lines = result?.lines {
                t.linesAdded = lines.added
                t.linesRemoved = lines.removed
            } else {
                t.linesKnown = false
            }
        }
        return t
    }

    /// The absolute path a call names. 91 of 137 here are absolute as written — in `relativeWorkspacePath` itself,
    /// whatever its name says — and the rest are relative to the folder the composer's workspace opened.
    static func path(_ call: Call, workspace: String?) -> String? {
        let named = call.paths.filter { !$0.isEmpty }
        if let absolute = named.first(where: { $0.hasPrefix("/") }) { return EditPaths.absolute(absolute, cwd: workspace) }
        guard let relative = named.first else { return nil }
        return EditPaths.absolute(relative, cwd: workspace)
    }

    /// The bubbles a composer's headers name, joined to their rows by key, with each edit tool's few facts taken
    /// inside SQLite: a bubble is 9 KB here on average and one tool's `params` can be the whole file it wrote.
    ///
    /// `?1` is the headers as `[{"i": bubble id, "t": type}]`, `?2` the composer's key prefix. A row comes back for
    /// each edit-tool bubble and for each bubble that is not the person's and could not be read — no row, larger than
    /// the cap, or not JSON.
    static func sql(table: String, fallbackTable: String? = nil, maxBytes: Int) -> String {
        // A migration can leave individual bubbles in ItemTable while newer ones live in cursorDiskKV.
        // Resolve each key in the same order as CursorSessions.bubble. Presence, not valid content, wins:
        // a malformed or oversized current row must remain unread rather than reviving its stale legacy copy.
        let fallback = fallbackTable.map { "LEFT JOIN \($0) old ON b.key IS NULL AND old.key = ?2 || json_extract(h.value, '$.i')" } ?? ""
        let value = fallbackTable == nil ? "b.value" : "CASE WHEN b.key IS NOT NULL THEN b.value ELSE old.value END"
        return """
        WITH source AS (
          SELECT h.key AS position, json_extract(h.value, '$.t') AS type, \(value) AS raw
          FROM json_each(?1) h LEFT JOIN \(table) b ON b.key = ?2 || json_extract(h.value, '$.i')
          \(fallback)
        ), named AS (
          SELECT position, type,
                 CASE WHEN length(CAST(raw AS BLOB)) <= \(maxBytes) AND json_valid(raw) THEN raw END AS value
          FROM source
        ), tool AS (
          SELECT position, type, value IS NULL AS unread,
                 json_extract(value, '$.createdAt') AS at,
                 json_extract(value, '$.toolFormerData.name') AS name,
                 json_extract(value, '$.toolFormerData.tool') AS tool,
                 json_extract(value, '$.toolFormerData.status') AS status,
                 json_extract(value, '$.toolFormerData.userDecision') AS decision,
                 json_extract(value, '$.toolFormerData.params') AS params,
                 json_extract(value, '$.toolFormerData.rawArgs') AS args,
                 json_extract(value, '$.toolFormerData.result') AS result
          FROM named
        )
        SELECT position, unread, at, name, tool, status, decision,
               CASE WHEN json_valid(params) THEN json_extract(params, '$.relativeWorkspacePath') END AS path,
               CASE WHEN json_valid(args) THEN json_extract(args, '$.target_file') END AS targetFile,
               CASE WHEN json_valid(args) THEN json_extract(args, '$.file_path') END AS filePath,
               CASE WHEN json_valid(result) AND json_type(result) = 'object' THEN json_object(
                    'isApplied', json_extract(result, '$.isApplied'),
                    'applyFailed', json_extract(result, '$.applyFailed'),
                    'rejected', json_extract(result, '$.rejected'),
                    'noOp', json_extract(result, '$.diffBecameNoOpDueToOnSaveFixes'),
                    'deleted', json_extract(result, '$.fileDeletedSuccessfully'),
                    'created', json_extract(result, '$.fileWasCreated'),
                    'chunks', CASE WHEN json_type(result, '$.diff.chunks') = 'array' THEN json_array_length(result, '$.diff.chunks') END,
                    'added', (SELECT sum(json_extract(c.value, '$.linesAdded')) FROM json_each(result, '$.diff.chunks') c
                              WHERE json_type(result, '$.diff.chunks') = 'array'),
                    'removed', (SELECT sum(json_extract(c.value, '$.linesRemoved')) FROM json_each(result, '$.diff.chunks') c
                                WHERE json_type(result, '$.diff.chunks') = 'array')) END AS facts
        FROM tool
        WHERE name IN (\(tools.sorted().map { "'\($0)'" }.joined(separator: ", "))) OR (unread AND type IS NOT 1)
        """
    }

    /// One row of `sql` as a call, or nil for a row that is not an edit tool's.
    static func call(_ row: [String: Any]) -> Call? {
        guard let name = row["name"] as? String, tools.contains(name) else { return nil }
        var call = Call(name: name, tool: row["tool"] as? Int, status: row["status"] as? String, userDecision: row["decision"] as? String)
        call.paths = ["path", "targetFile", "filePath"].compactMap { row[$0] as? String }
        call.at = CursorSessions.date(row["at"])
        if let text = row["facts"] as? String, let facts = JSONL.object(Data(text.utf8)) {
            // SQLite hands a JSON true back as 1; a flag the result leaves out stays nil.
            func flag(_ key: String) -> Bool? { (facts[key] as? NSNumber).map { $0.intValue != 0 } }
            func count(_ key: String) -> Int { min(EditLines.limit, max(0, (facts[key] as? NSNumber)?.intValue ?? 0)) }
            var outcome = Outcome(isApplied: flag("isApplied"), applyFailed: flag("applyFailed"), rejected: flag("rejected"),
                                  becameNoOp: flag("noOp"), deleted: flag("deleted"), created: flag("created"))
            if facts["chunks"] is NSNumber { outcome.lines = Outcome.Lines(added: count("added"), removed: count("removed")) }
            call.result = outcome
        }
        return call
    }

    /// The coverage note for a store that refused the read of a composer's edit tools: the sentence the reader already
    /// uses for any other read of Cursor's store that did not answer.
    static func unreadNote(_ failure: SQLite.ReadFailure) -> String { "Cursor history \(failure.clause)." }

    /// What one composer's edit tools changed.
    struct Reading: Sendable {
        /// Nil when a bubble that is not the person's could not be read, so a change may be missing: not read, which
        /// is not the same as nothing changed.
        var edits: [String: FileEditTally]?
        var beyondCap: Int?
        /// Applied calls that name a relative path in a composer whose working folder is not known.
        var unplaced = 0
    }

    /// The edit tools of the bubbles `headers` name, in the composer's own order.
    ///
    /// The headers are the conversation as Cursor holds it now: a bubble row no header names is not read (1 of the 137
    /// edit-tool rows here). A composer whose messages sit inline in its own row, as builds before the bubble rows
    /// kept them, has no row to join and reads as not read.
    static func read(db: URL, table: String, fallbackTable: String? = nil, composer: String, headers: [[String: Any]], workspace: String?,
                     home: String = FS.home.path, agentHomes: [String]? = nil,
                     maxBytes: Int = CursorSessions.maximumJSONBytes) -> Result<Reading, SQLite.ReadFailure> {
        guard !headers.isEmpty else { return .success(Reading(edits: [:])) }
        let named: [[String: Any]] = headers.map { header in
            var entry: [String: Any] = [:]
            if let id = header.string("bubbleId")?.nonEmpty { entry["i"] = id }
            if let type = header.int("type") { entry["t"] = type }
            return entry
        }
        guard let json = try? JSONSerialization.data(withJSONObject: named) else { return .success(Reading(edits: nil)) }
        let rows: [[String: Any]]
        switch SQLite.read(path: db.path, sql: sql(table: table, fallbackTable: fallbackTable, maxBytes: maxBytes),
                           binds: [String(decoding: json, as: UTF8.self), "bubbleId:\(composer):"]) {
        case .failure(let failure): return .failure(failure)
        case .success(let found): rows = found.sorted { ($0["position"] as? Int ?? 0) < ($1["position"] as? Int ?? 0) }
        }
        let homes = agentHomes ?? EditPlace.agentHomes()
        var log = FileEditLog()
        var reading = Reading()
        var complete = true
        for row in rows {
            if (row["unread"] as? Int ?? 0) != 0 { complete = false; continue }
            guard let call = call(row), let tally = tally(call) else { continue }
            guard let path = path(call, workspace: workspace) else {
                if tally.wasChanged { reading.unplaced += 1 }
                continue
            }
            log.add(tally, path: path, place: EditPlace.of(path, project: workspace?.nonEmpty, home: home, agentHomes: homes), at: call.at, line: 0)
        }
        if complete {
            reading.edits = log.talliesWithoutLines
            reading.beyondCap = log.beyondCap > 0 ? log.beyondCap : nil
        }
        return .success(reading)
    }
}

// MARK: - Antigravity

/// Antigravity's edit tools, as the step each call became records them.
///
/// Read in the protocol-buffer descriptors compiled into Antigravity 2.19.1's `language_server` (`exa.cortex_pb`,
/// `exa.codeium_common_pb`, `exa.diff_action_pb`, and `gemini_coder.Step` for the step itself) and checked against
/// copies of this Mac's 25 conversation databases on 2026-10-12 — 77 calls in 10 conversations.
///
/// - **The call.** `CortexStepMetadata.tool_call` (4) is a `ChatToolCall`: `name` (2) and `arguments_json` (3), the
///   arguments as the model sent them. The tool definitions Antigravity sends with each request
///   (`ChatModelMetadata` field 8, `ChatToolDefinition.json_schema_string`) give their shape: `write_to_file`
///   requires `TargetFile`, `Overwrite`, `CodeContent`; `replace_file_content` requires `TargetFile`, `StartLine`,
///   `EndLine`, `TargetContent`, `ReplacementContent`; `multi_replace_file_content` — defined in 17 requests here and
///   called in none — requires `TargetFile` and `ReplacementChunks[]` of the same four members. `TargetFile` "must be
///   an absolute path", and is in all 77.
/// - **Whether it happened.** The step's own `status` (`CortexStepStatus`, the `steps.status` column and field 4 of
///   the payload): 3 `DONE` in 75 of the 77, 7 `ERROR` in 2 — both `replace_file_content`, each with an
///   `error_details` cell and no result. The other statuses a call can end in without a change — 6 `CANCELED`,
///   4 `INVALID`, 12 `INTERRUPTED` — are read as `ERROR` is; none occurs here.
/// - **What it did.** A step of type 5 (`CODE_ACTION`) carries a `CortexStepCodeAction` (payload field 10) whose
///   `action_result.edit` (`ActionResultEdit`) holds `absolute_uri`, `create_file` (11) and `diff` (2), a `DiffBlock`
///   of lines typed insert, delete or unchanged. That result, not the arguments, says what happened: all 68
///   `write_to_file` calls here ask for `Overwrite: true` and the result says 63 of them created the file; and the
///   diff's own inserted and deleted lines differ from the lines of `ReplacementContent` and `TargetContent` in 5 of
///   the 7 replacements — a diff leaves a line both hold unchanged. Where a `diff_stats` (28) is present its two
///   numbers are the diff's (4 of 4).
/// - **A created file's lines** are counted from `CodeContent`, as every other reader counts a file's content: the
///   diff lists one more line, the empty one after the last newline (63 of 63).
///
/// One call here (the app's, not `agy`'s) became a step of type 132 (`GENERIC`) with no code action. For such a step
/// the arguments are all there is: the tool "will error if TargetFile already exists" unless `Overwrite` is true (its
/// own description), so a completed `Overwrite: false` created the file, and anything else is a change whose lines
/// the record does not hold.
///
/// Plan 31 (2026-12-02): current `edit_file` and `write_file` calls use `Path` and generic steps. The installed
/// descriptors identify status 5 as CLEARED, and generic result payloads as `exa.cortex.core.tools.FileEdit`.
/// Its kind and typed diff agree with its DiffStats in 50/50 completed calls checked. Without that result,
/// edits keep unknown line counts; a write creates only when explicit Overwrite=false and Append is not true.
enum AntigravityEdits {
    static let tools: Set<String> = ["write_to_file", "replace_file_content", "multi_replace_file_content", "edit_file", "write_file"]

    /// A new name can still describe a file edit (T199). Never infer local edits from an MCP dispatch,
    /// a reader, a search or a shell command: their arguments do not establish that a file was changed.
    private static func inferredTarget(tool: String, args: [String: Any]) -> String? {
        guard tool != "call_mcp_tool", !tool.hasPrefix("mcp_"), !tool.hasPrefix("mcp:"),
              !["read_file", "view_file", "run_command", "command_status", "send_command_input",
                "grep_search", "find_by_name", "list_dir", "search_web"].contains(tool),
              ["Content", "CodeContent", "Replacement", "ReplacementContent", "ReplacementChunks", "Edits", "Patch", "Diff"]
                .contains(where: { args[$0] != nil }) else { return nil }
        return ["Path", "TargetFile", "AbsolutePath", "FilePath", "file_path", "path"]
            .compactMap { args[$0] as? String }.first { $0.hasPrefix("/") }
    }

    /// What a code-action step's payload says its edit did.
    struct Outcome: Equatable, Sendable {
        /// `action_result.edit` is there: the edit was applied and described.
        var applied = false
        var created = false
        /// The diff's inserted and deleted lines; nil when the result carries no diff — Antigravity's own note for
        /// that is "the edit was applied, but its diff exceeded the storage limit and was not stored".
        var lines: Lines?
        /// `acknowledgement_type` is `REJECT`: the person turned the edit down. From the descriptor; 0 of 76 here.
        var rejected = false

        struct Lines: Equatable, Sendable {
            var added: Int
            var removed: Int
        }
    }

    /// What the database says of a conversation's steps beyond their metadata: every step's status, and the outcome
    /// of each code action or current generic file tool.
    struct StepFacts: Equatable, Sendable {
        var status: [Int: Int] = [:]
        var outcomes: [Int: Outcome] = [:]
    }

    static func outcome(payload: Data) -> Outcome? {
        let P = AntigravityProto.self
        guard let step = ProtoMessage(payload) else { return nil }
        if let any = step.message(140)?.message(2)?.message(6),
           any.string(1) == "type.googleapis.com/exa.cortex.core.tools.FileEdit", let edit = any.message(2) {
            // Q148, 2026-12-02: the installed descriptors name FileEdit.kind, diff and diff_stats.
            // The first 50 completed current-tool calls agree: DiffStats == the typed diff-line counts.
            let kind = edit.int(1)
            guard [1, 2, 3].contains(kind) else { return nil }
            var out = Outcome(applied: true, created: kind == 1, rejected: edit.int(7) == P.acknowledgementReject)
            if let diff = edit.message(3)?.message(P.unifiedDiff) {
                guard diff.fields.filter({ $0.number == P.diffLines }).allSatisfy({ field in
                    field.wireType == 2 && ProtoMessage(field.bytes).map { [P.lineInserted, P.lineDeleted, 3].contains($0.int(P.diffLineType)) } == true
                }) else { return out }
                let lines = diffLines(diff)
                // Conflicting facts do not justify a line count; the completed call still names its file.
                if let stats = edit.message(4), stats.int(1) != lines.added || stats.int(2) != lines.removed { return out }
                out.lines = lines
            }
            return out
        }
        guard let action = step.message(P.codeAction) else { return nil }
        var out = Outcome()
        out.rejected = action.int(P.acknowledgement) == P.acknowledgementReject
        guard let edit = action.message(P.actionResult)?.message(P.resultEdit) else { return out }
        out.applied = true
        out.created = edit.int(P.editCreatedFile) != 0
        if let diff = edit.message(P.editDiff)?.message(P.unifiedDiff) {
            out.lines = diffLines(diff)
        }
        return out
    }

    private static func diffLines(_ diff: ProtoMessage) -> Outcome.Lines {
        let P = AntigravityProto.self
        var lines = Outcome.Lines(added: 0, removed: 0)
        for field in diff.fields where field.number == P.diffLines && field.wireType == 2 {
            let type = ProtoMessage(field.bytes)?.int(P.diffLineType) ?? 0
            if type == P.lineInserted { lines.added += 1 } else if type == P.lineDeleted { lines.removed += 1 }
        }
        return Outcome.Lines(added: min(EditLines.limit, lines.added), removed: min(EditLines.limit, lines.removed))
    }

    /// The statuses and code-action outcomes of one conversation database, or nil for a `steps` table without the
    /// columns they are in — a conversation whose edits are not read, not one that changed nothing.
    ///
    /// Payloads are read a few at a time and reduced to their outcome as they come: one holds the file as it was and
    /// the diff, so a conversation's worth held at once would be several times the files it wrote.
    static func stepFacts(path: String, batch: Int = 16, maxPayloadBytes: Int = 8_000_000) -> Result<StepFacts?, SQLite.ReadFailure> {
        func schemaGap(_ failure: SQLite.ReadFailure) -> Bool {
            if case .cannotPrepare(_, let message) = failure { return message.contains("no such column") || message.contains("no such table") }
            return false
        }
        var facts = StepFacts()
        switch SQLite.read(path: path, sql: "SELECT idx, status FROM steps") {
        case .failure(let failure): return schemaGap(failure) ? .success(nil) : .failure(failure)
        case .success(let rows):
            for row in rows {
                if let index = row["idx"] as? Int, let status = row["status"] as? Int { facts.status[index] = status }
            }
        }
        var after = -1
        while true {
            let sql = """
            SELECT idx, CASE WHEN length(step_payload) <= \(maxPayloadBytes) THEN step_payload END AS step_payload FROM steps
            WHERE (step_type = \(AntigravityProto.codeActionStep) OR
                   (step_type = 132 AND (instr(metadata, CAST('edit_file' AS BLOB)) > 0 OR instr(metadata, CAST('write_file' AS BLOB)) > 0)))
              AND idx > CAST(? AS INTEGER) ORDER BY idx LIMIT \(max(1, batch))
            """
            switch SQLite.read(path: path, sql: sql, binds: [String(after)]) {
            case .failure(let failure): return schemaGap(failure) ? .success(nil) : .failure(failure)
            case .success(let rows):
                var last = after
                for row in rows {
                    guard let index = row["idx"] as? Int else { continue }
                    last = max(last, index)
                    if let payload = row["step_payload"] as? Data, let outcome = outcome(payload: payload) { facts.outcomes[index] = outcome }
                }
                if rows.count < max(1, batch) || last == after { return .success(facts) }
                after = last
            }
        }
    }

    /// One call's file and its contribution to that file's tally. Nil for a step still on its way (generating,
    /// queued, pending, running, waiting for the person) or in a state this reader does not know, and for a call
    /// that names no file.
    ///
    /// - Parameters:
    ///   - arguments: `ChatToolCall.arguments_json`.
    ///   - status: the step's `CortexStepStatus`; nil when the database did not give one.
    ///   - outcome: the step's code action, where its payload carried one.
    static func change(tool: String, arguments: String?, status: Int?, outcome: Outcome?) -> (target: String, tally: FileEditTally)? {
        let P = AntigravityProto.self
        guard let status, let arguments, let data = arguments.data(using: .utf8), !JSONC.nestsTooDeep(data),
              let args = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let known = tools.contains(tool)
        let modern = tool == "edit_file" || tool == "write_file"
        guard let target = known ? (args[modern ? "Path" : "TargetFile"] as? String)?.nonEmpty
            : inferredTarget(tool: tool, args: args) else { return nil }
        var t = FileEditTally()
        if !known {
            guard status == P.stepDone, outcome?.rejected != true else { return nil }
            t.edits = 1
            t.linesKnown = false
            return (target, t)
        }
        switch status {
        case P.stepDone: break
        case P.stepError, P.stepCanceled, P.stepInvalid, P.stepInterrupted:
            t.failed = 1
            return (target, t)
        default:
            return nil
        }
        if outcome?.rejected == true {
            t.failed = 1
            return (target, t)
        }
        let content = args[modern ? "Content" : "CodeContent"] as? String
        // One call of the multi tool makes each of its chunks' replacements, as a Claude Code MultiEdit makes each of its edits.
        let replacements: Int
        switch tool {
        case "multi_replace_file_content": replacements = max(1, (args["ReplacementChunks"] as? [Any])?.count ?? 1)
        case "edit_file": replacements = max(1, (args["Edits"] as? [Any])?.count ?? 1)
        default: replacements = 1
        }
        if let outcome, outcome.applied {
            if outcome.created {
                t.creates = 1
                if let content { t.createdLines = EditLines.count(content) } else { t.linesKnown = false }
            } else {
                t.edits = replacements
                if let lines = outcome.lines {
                    t.linesAdded = lines.added
                    t.linesRemoved = lines.removed
                } else {
                    t.linesKnown = false
                }
            }
        } else if modern {
            // Q147: the current definition fails on an existing file unless Overwrite OR Append is true.
            // No verified result was recorded for this call; never infer a diff from the arguments.
            if tool == "write_file", args.bool("Overwrite") == false,
               (args["Append"] == nil || args.bool("Append") == false), let content {
                t.creates = 1
                t.createdLines = EditLines.count(content)
            } else {
                t.edits = replacements
                t.linesKnown = false
            }
        } else if tool == "write_to_file", (args["Overwrite"] as? Bool) == false, let content {
            t.creates = 1
            t.createdLines = EditLines.count(content)
        } else {
            t.edits = replacements
            t.linesKnown = false
        }
        return (target, t)
    }
}
