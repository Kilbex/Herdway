import Foundation
import SQLite3

// MARK: - Antigravity's own records
//
// What Antigravity writes for each conversation, read on this Mac on 2026-10-04 against Antigravity 2.18.1 (the app)
// and `agy` 1.2.14, with the message layouts taken from the protocol-buffer descriptors compiled into Antigravity's
// `language_server` (`exa.cortex_pb`, `exa.codeium_common_pb`). Every product keeps a data folder of its own under
// `~/.gemini` (`AntigravityLayout.dataFolderNames`), and each holds the same three things:
//
// - `conversation_summaries.db`: one row per conversation — title, workspace, project id, parent, status, when it
//   last changed. Each product's index also lists conversations another product holds (the CLI's lists the app's), so
//   a conversation is one record however many indexes name it.
// - `conversations/<id>.db`: SQLite since mid-2026, one row per step (`steps`) and one per model request
//   (`gen_metadata`, a `CortexStepGeneratorMetadata`). Older conversations are `conversations/<id>.pb`, which is
//   encrypted (byte entropy 8.00 bits, no protocol-buffer structure) and holds nothing Herdway can read.
// - `brain/<id>/.system_generated/logs/transcript.jsonl` (and `transcript_full.jsonl`): the conversation as plain
//   JSON lines, which is what the agent itself is told to read ("Transcripts are located directly at
//   `<appDataDir>/brain/<conversation-id>/.system_generated/logs/transcript.jsonl`", the system prompt it was sent).
//   Only conversations from the JSONL era have one. Transcript search reads it; it carries no token counts.
//
// Token counts are the request's own `ChatModelMetadata.usage` (`ModelUsageStats`): `input_tokens` is the prompt
// *without* its cached part, `cache_read_tokens` the cached part — their sum grows request by request with the
// conversation (19 of 19 conversations here) — and `output_tokens` includes thinking (`thinking_output_tokens` +
// `response_output_tokens`, 332 + 63 = 395 in the first request read). A request the language server retried after
// a malformed answer carries every attempt in `usage` (the sum of its `retry_infos`, checked on all six such rows
// here), which is what was spent; its prompt size is the last attempt's. A model call Antigravity makes for itself — the
// title it gives a conversation, a compaction of its history — is a `CHECKPOINT` step whose own metadata carries the
// `usage` and that no `gen_metadata` row lists among its `step_indices` (18 such steps in 17 conversations here, 28,955
// input and 260,428 cached tokens); those are added, and every other step's usage is a copy of its request's.

/// A protocol-buffer message read field by field, with no schema: the dozen fields Herdway reads, by number.
struct ProtoMessage {
    struct Field {
        var number: Int
        var wireType: Int
        var varint: UInt64 = 0
        var bytes: ArraySlice<UInt8> = []
    }

    let fields: [Field]

    /// Nil for bytes that are not a well-formed message: a truncated length, a wire type no current encoder writes, a
    /// field number of zero.
    init?(_ bytes: ArraySlice<UInt8>) {
        var out: [Field] = []
        var i = bytes.startIndex
        func varint() -> UInt64? { Self.readVarint(bytes, index: &i) }
        while i < bytes.endIndex {
            guard let key = varint(), key >> 3 > 0, key >> 3 <= UInt64(Int32.max) else { return nil }
            var f = Field(number: Int(key >> 3), wireType: Int(key & 7))
            switch f.wireType {
            case 0:
                guard let v = varint() else { return nil }
                f.varint = v
            case 1, 5:
                let n = f.wireType == 1 ? 8 : 4
                guard bytes.endIndex - i >= n else { return nil }
                f.bytes = bytes[i..<(i + n)]; i += n
            case 2:
                guard let n = varint(), n <= UInt64(bytes.endIndex - i) else { return nil }
                f.bytes = bytes[i..<(i + Int(n))]; i += Int(n)
            default:
                return nil
            }
            out.append(f)
        }
        fields = out
    }

    init?(_ data: Data) { self.init(ArraySlice(Array(data))) }

    /// A UInt64 needs at most ten bytes; only its top bit can be in byte ten.
    /// Shifting larger payloads by 63 silently truncated them into plausible counts
    /// or lengths. The same rule applies to the packed step indices below.
    private static func readVarint(_ bytes: ArraySlice<UInt8>, index: inout Int) -> UInt64? {
        var value: UInt64 = 0, shift: UInt64 = 0
        while index < bytes.endIndex, shift < 64 {
            let byte = bytes[index]; index += 1
            guard shift != 63 || byte <= 1 else { return nil }
            value |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
        }
        return nil
    }

    func varint(_ number: Int) -> UInt64? { fields.last { $0.number == number && $0.wireType == 0 }?.varint }
    /// Proto3 `int32`/`int64` fields encode negative values as 10-byte two's-complement varints; clamping unsigned
    /// values turned `-1` sentinels and exit codes into `Int.max`.
    func int(_ number: Int) -> Int { varint(number).map { Int(Int64(bitPattern: $0)) } ?? 0 }
    /// A token counter, held to `TokenUsage.readableCountLimit` as it is read, as every reader holds one: summed
    /// unchecked, two counters near `Int.max` trap the index pass, and a negative signed varint reads as zero.
    func count(_ number: Int) -> Int { TokenUsage.count(varint(number).map { Int(Int64(bitPattern: $0)) }) }

    /// The leading bytes of `CortexStep.generic (140) → result (2) → text (1)` from a full or prefix-truncated
    /// `step_payload` blob. Skipping field `140.1` (`args`) structurally avoids matching text inside `CommandLine`,
    /// while prefix tolerance keeps huge command outputs within a small fixed read.
    static func genericResultPrefix(_ data: Data, maxBytes: Int = 64) -> String? {
        let bytes = ArraySlice(Array(data))
        func skipField(wireType: Int, in slice: ArraySlice<UInt8>, index: inout Int) -> Bool {
            switch wireType {
            case 0: return readVarint(slice, index: &index) != nil
            case 1: guard slice.endIndex - index >= 8 else { return false }; index += 8; return true
            case 5: guard slice.endIndex - index >= 4 else { return false }; index += 4; return true
            case 2:
                guard let n = readVarint(slice, index: &index), n <= UInt64(slice.endIndex - index) else { return false }
                index += Int(n); return true
            default: return false
            }
        }
        func enter(_ target: Int, in slice: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
            var i = slice.startIndex
            var found: ArraySlice<UInt8>? = nil
            while i < slice.endIndex {
                guard let key = readVarint(slice, index: &i), key >> 3 > 0, key >> 3 <= UInt64(Int32.max) else { break }
                let number = Int(key >> 3), wire = Int(key & 7)
                if number == target, wire == 2 {
                    guard let n = readVarint(slice, index: &i) else { break }
                    let avail = slice.endIndex - i
                    let end = i + Int(min(n, UInt64(avail)))
                    found = slice[i..<end]
                    if n > UInt64(avail) { break }
                    i = end
                } else if !skipField(wireType: wire, in: slice, index: &i) {
                    break
                }
            }
            return found
        }
        guard let generic = enter(140, in: bytes), let result = enter(2, in: generic), let text = enter(1, in: result) else { return nil }
        return String(decoding: text.prefix(maxBytes), as: UTF8.self)
    }
    func message(_ number: Int) -> ProtoMessage? { fields.last { $0.number == number && $0.wireType == 2 }.flatMap { ProtoMessage($0.bytes) } }
    func messages(_ number: Int) -> [ProtoMessage] { fields.filter { $0.number == number && $0.wireType == 2 }.compactMap { ProtoMessage($0.bytes) } }
    /// A repeated integer field, packed (one length-delimited run, how proto3 writes it) or not.
    func varints(_ number: Int) -> [UInt64]? {
        var out: [UInt64] = []
        for f in fields where f.number == number {
            if f.wireType == 0 { out.append(f.varint); continue }
            guard f.wireType == 2 else { continue }
            var index = f.bytes.startIndex
            while index < f.bytes.endIndex {
                // A truncated packed list is not evidence for a shorter list of steps.
                guard let value = Self.readVarint(f.bytes, index: &index) else { return nil }
                out.append(value)
            }
        }
        return out
    }
    func string(_ number: Int) -> String? {
        fields.last { $0.number == number && $0.wireType == 2 }.map { String(decoding: $0.bytes, as: UTF8.self) }
    }
    /// A `google.protobuf.Timestamp` field. Only one Go's `timestamppb` would write: after 1970 and no later than
    /// 9999-12-31, nanos within a second. A negative int64 is a ten-byte varint above zero, and was a date in 1969.
    func timestamp(_ number: Int) -> Date? {
        guard let t = message(number), let seconds = t.varint(1), Int64(bitPattern: seconds) > 0 else { return nil }
        let nanos = Int64(bitPattern: t.varint(2) ?? 0)
        guard (0..<1_000_000_000).contains(nanos) else { return nil }
        return Date(recordedSeconds: Double(Int64(bitPattern: seconds)) + Double(nanos) / 1e9)
    }
}

/// One generation's numeric evidence. The native cell can include the entire system prompt.
struct AntigravityRequest {
    var model: String?
    var window: Int?
    var usage: TokenUsage?
    var thinking: Int?
    var context: Int?
    var steps: [UInt64]

    init?(_ data: Data) {
        let p = AntigravityProto.self
        guard let gen = ProtoMessage(data), let chat = gen.message(p.chatModel),
              let steps = gen.varints(p.stepIndices) else { return nil }
        self.steps = steps
        model = chat.string(p.modelDisplayName)?.nonEmpty ?? chat.string(p.responseModel)?.nonEmpty
        if let w = chat.message(p.chatStart)?.message(p.contextWindowMetadata)?.int(p.maxContextTokens), w > 0 { window = w }
        guard let measured = chat.message(p.usage) else { return }
        usage = TokenUsage(input: measured.count(p.inputTokens), output: measured.count(p.outputTokens), cacheRead: measured.count(p.cacheReadTokens),
                          cacheWrite5m: measured.count(p.cacheWriteTokens), cacheWrite1h: 0, reasoning: measured.count(p.thinkingTokens))
        if measured.varint(p.thinkingTokens) != nil { thinking = measured.count(p.thinkingTokens) }
        let last = chat.messages(p.retryInfos).compactMap { $0.message(p.retryUsage) }.last ?? measured
        context = last.count(p.inputTokens) + last.count(p.cacheReadTokens) + last.count(p.cacheWriteTokens)
    }
    static func read(_ path: String, tail: Int? = nil, since: Int? = nil, patience: SQLite.Patience = .standard) -> Result<[[String: Any]], SQLite.ReadFailure> {
        let order = tail.map { "DESC LIMIT \(max(0, $0))" } ?? "ASC"
        let filter = since.map { " WHERE idx >= " + String($0) } ?? ""
        return SQLite.projected(path: path, sql: "SELECT idx, data FROM gen_metadata" + filter + " ORDER BY idx " + order, patience: patience) { row in
            var slim: [String: Any] = [:]
            slim["idx"] = row["idx"]
            slim["request"] = (row["data"] as? Data).flatMap(Self.init)
            return slim
        }
    }
}

/// The parts of Antigravity's messages Herdway reads, by field number, so the readers below say what they mean.
enum AntigravityProto {
    // CortexStepGeneratorMetadata (a `gen_metadata` row): ChatModelMetadata, and the steps it generated.
    static let chatModel = 1, stepIndices = 2
    // ChatModelMetadata
    static let usage = 4, chatStart = 9, retryInfos = 17, responseModel = 19, modelDisplayName = 21
    // ChatStartMetadata → ContextWindowMetadata
    static let contextWindowMetadata = 10, maxContextTokens = 4
    // RetryInfo
    static let retryUsage = 2
    // ModelUsageStats
    static let inputTokens = 2, outputTokens = 3, cacheWriteTokens = 4, cacheReadTokens = 5, thinkingTokens = 9
    // CortexStepMetadata (a `steps.metadata` cell)
    static let stepCreatedAt = 1, stepToolCall = 4, stepCompletedAt = 8, stepModelUsage = 9
    // ChatToolCall
    static let toolName = 2, toolArguments = 3
    // CortexStep (a `steps.step_payload` cell) → CortexStepUserInput, and its `items` → each item's text
    static let userInput = 19, userQuery = 1, userResponse = 2, inputItems = 3, itemText = 1
    // CortexTrajectoryMetadata (`trajectory_metadata_blob`)
    static let workspaces = 1, trajectoryCreatedAt = 2, parentConversation = 5, workspaceURIs = 7, projectId = 18
    // CortexWorkspaceMetadata
    static let workspaceFolder = 1, branchName = 4
    // CortexStepType
    static let codeActionStep = 5, userInputStep = 14, plannerResponseStep = 15
    // CortexStepStatus (the `steps.status` column)
    static let stepDone = 3, stepInvalid = 4, stepCleared = 5, stepCanceled = 6, stepError = 7, stepInterrupted = 12
    // The step payload again (`gemini_coder.Step`) → CortexStepCodeAction → ActionResult → ActionResultEdit
    static let codeAction = 10, actionResult = 2, acknowledgement = 5, resultEdit = 1, editDiff = 2, editCreatedFile = 11
    // AcknowledgementType
    static let acknowledgementReject = 2
    // DiffBlock → UnifiedDiff → UnifiedDiffLine, and UnifiedDiffLineType
    static let unifiedDiff = 3, diffLines = 3, diffLineType = 2, lineInserted = 1, lineDeleted = 2

    /// What a `CortexStepUserInput` says was typed: `user_response`, else `user_query`, else the text of its `items` in
    /// order. agy writes the items on every input and leaves `user_response` out of a few: on this Mac the first input
    /// of 2 of the 68 conversations with one, and one later input. Their first prompt read as nothing, and the last
    /// request fell back to an earlier one.
    static func typedInput(_ input: ProtoMessage?) -> String? {
        guard let input else { return nil }
        if let typed = input.string(userResponse)?.nonEmpty ?? input.string(userQuery)?.nonEmpty { return typed }
        return input.messages(inputItems).compactMap { $0.string(itemText) }.joined().nonEmpty
    }
}

/// One row of a product's `conversation_summaries.db`.
struct AntigravitySummary: Sendable, Equatable {
    var id: String
    var title = ""
    var preview = ""
    var stepCount = 0
    var lastModified: Date?
    var workspaces: [String] = []
    var status = ""
    var notFullyIdle = false
    var dataFolder = ""
    var killed = false
    var projectId = ""
    var parentId = ""
    var lastUserInput: Date?

    /// What the summary would name the conversation by: its title, else the preview the CLI keeps in its place.
    var name: String? { title.nonEmpty ?? preview.nonEmpty }
}

enum AntigravitySummaries {
    /// Every row of one index, or why there are none. See `SQLite.ReadFailure`.
    static func read(_ db: URL, liveLockIDs: [String]? = nil, sessionIDs: [String]? = nil, limit: Int? = nil, patience: SQLite.Patience = .standard) -> Result<[AntigravitySummary], SQLite.ReadFailure> {
        var wanted = ["conversation_id", "title", "preview", "step_count", "last_modified_time", "workspace_uris", "status", "project_id",
                      "parent_conversation_id", "last_user_input_time", "not_fully_idle", "app_data_dir", "killed"]
        if liveLockIDs != nil {
            wanted.removeAll { ["preview", "step_count", "project_id"].contains($0) }
        }
        return SQLite.answer(columns: wanted, required: ["conversation_id"], from: "conversation_summaries", path: db.path, tail: { present in
            var clause = ""
            if let ids = sessionIDs {
                clause = "WHERE conversation_id IN (" + Array(repeating: "?", count: ids.count).joined(separator: ",") + ")"
            } else if let ids = liveLockIDs {
                var conditions: [String] = []
                if present.contains("status") { conditions.append("status = 'CASCADE_RUN_STATUS_RUNNING'") }
                if present.contains("not_fully_idle") { conditions.append("not_fully_idle <> 0") }
                if !ids.isEmpty {
                    let parameters = Array(repeating: "?", count: ids.count).joined(separator: ",")
                    conditions.append("conversation_id IN (\(parameters))")
                }
                clause = conditions.isEmpty ? "WHERE 0" : "WHERE " + conditions.joined(separator: " OR ")
            }
            if let limit {
                if present.contains("last_modified_time") { clause += " ORDER BY last_modified_time DESC" }
                clause += " LIMIT \(max(1, min(64, limit)))"
            }
            return clause
        }, binds: sessionIDs ?? liveLockIDs ?? [], patience: patience).result.map { rows in
            rows.compactMap { r -> AntigravitySummary? in
                guard let id = (r["conversation_id"] as? String)?.nonEmpty else { return nil }
                var s = AntigravitySummary(id: id)
                s.title = (r["title"] as? String) ?? ""
                s.preview = (r["preview"] as? String) ?? ""
                s.stepCount = (r["step_count"] as? Int) ?? 0
                s.lastModified = date(r["last_modified_time"])
                s.workspaces = workspaceList(r["workspace_uris"] as? String)
                s.status = (r["status"] as? String) ?? ""
                s.dataFolder = (r["app_data_dir"] as? String) ?? ""
                s.killed = (r["killed"] as? Int ?? 0) != 0
                s.notFullyIdle = (r["not_fully_idle"] as? Int ?? 0) != 0
                s.projectId = (r["project_id"] as? String) ?? ""
                s.parentId = (r["parent_conversation_id"] as? String) ?? ""
                s.lastUserInput = date(r["last_user_input_time"])
                return s
            }
        }
    }

    /// `workspace_uris` is a JSON array of file URIs, or empty. Returned as folder paths.
    static func workspaceList(_ text: String?) -> [String] {
        guard let text, let data = text.data(using: .utf8), !JSONC.nestsTooDeep(data), let list = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return [] }
        return list.compactMap { ($0 as? String).flatMap(AntigravityConfig.path(fromFileURI:)) }
    }

    /// The datetime Go's SQLite driver writes: `2026-09-30 23:42:10.003091+00:00`, the fraction any length or absent.
    /// The zero time (`0001-01-01 00:00:00+00:00`, written for a conversation that never ran) is no date.
    static func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        let pattern = #"^(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)(?:\.(\d+))?(Z|[+-]\d\d:?\d\d)?$"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        func group(_ i: Int) -> String? { Range(m.range(at: i), in: s).map { String(s[$0]) } }
        guard let year = group(1).flatMap(Int.init), year > 1 else { return nil }
        var c = DateComponents()
        c.year = year; c.month = group(2).flatMap(Int.init); c.day = group(3).flatMap(Int.init)
        c.hour = group(4).flatMap(Int.init); c.minute = group(5).flatMap(Int.init); c.second = group(6).flatMap(Int.init)
        var offset = 0
        if let z = group(8), z != "Z" {
            let digits = z.dropFirst().replacingOccurrences(of: ":", with: "")
            let h = Int(digits.prefix(2)) ?? 0, mi = Int(digits.suffix(2)) ?? 0
            offset = (h * 3600 + mi * 60) * (z.hasPrefix("-") ? -1 : 1)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let base = calendar.date(from: c) else { return nil }
        let fraction = group(7).map { Double("0." + $0) ?? 0 } ?? 0
        return base.addingTimeInterval(fraction - Double(offset))
    }
}

/// Antigravity's conversations, as the session index reads them.
enum AntigravityConversations {
    /// One conversation file and what the indexes say about it.
    struct Source: Sendable {
        var file: URL
        /// The data folder the file is in (`antigravity`, `antigravity-cli`, `antigravity-ide`).
        var product: String
        var summary: AntigravitySummary?
        /// Encrypted (`.pb`): listed from its summary, with no token record.
        var isEncrypted: Bool { file.pathExtension == "pb" }
        var id: String { file.deletingPathExtension().lastPathComponent }
    }

    /// What one listing found: the conversations inside the window, and what kept the listing from being whole.
    struct Listing: Sendable {
        var sources: [Source] = []
        var depth = StoreDepth()
        /// Indexes that exist and did not answer, with why.
        var unreadableIndexes: [(path: String, failure: SQLite.ReadFailure)] = []
    }

    /// Every conversation file under `roots` modified inside the window, one per conversation id.
    ///
    /// The same id can sit in two folders — the IDE's folder kept copies of the app's `.pb` conversations here — and a
    /// conversation that moved to SQLite leaves no `.pb` behind, so a readable `.db` is taken over an encrypted copy and,
    /// between two of a kind, the one written last.
    static func listing(cutoff: Date, roots: [URL] = AgentKind.antigravity.dataDirectories) -> Listing {
        var out = Listing()
        var summaries: [String: AntigravitySummary] = [:]
        for root in roots {
            let db = root.appending(path: "conversation_summaries.db")
            guard FS.exists(db) else { continue }
            let wal = URL(fileURLWithPath: db.path + "-wal")
            if FS.fileSize(db) == 0 && FS.fileSize(wal) == 0 { continue }
            switch AntigravitySummaries.read(db) {
            case .success(let rows):
                for r in rows {
                    // The row written last wins: each product's index may hold a stale copy of another's.
                    if let held = summaries[r.id], (held.lastModified ?? .distantPast) >= (r.lastModified ?? .distantPast) { continue }
                    summaries[r.id] = r
                }
            case .failure(let f) where f != .missing:
                out.unreadableIndexes.append((db.path, f))
            case .failure:
                break
            }
        }
        var chosen: [String: (url: URL, product: String, modified: Date)] = [:]
        for root in roots {
            for f in out.depth.listedChildren(of: root.appending(path: "conversations")) where ["db", "pb"].contains(f.pathExtension) {
                guard let m = lastWritten(f) else { continue }
                let id = f.deletingPathExtension().lastPathComponent
                if let held = chosen[id] {
                    let heldReadable = held.url.pathExtension == "db", readable = f.pathExtension == "db"
                    if heldReadable && !readable { continue }
                    if heldReadable == readable && held.modified >= m { continue }
                }
                chosen[id] = (f, root.lastPathComponent, m)
            }
        }
        for (id, c) in chosen.sorted(by: { $0.key < $1.key }) {
            let anchor = max(c.modified, summaries[id]?.lastModified ?? .distantPast)
            out.depth.note(anchor)
            if anchor >= cutoff { out.sources.append(Source(file: c.url, product: c.product, summary: summaries[id])) }
            else { out.depth.outsideWindow += 1 }
        }
        return out
    }

    /// Stable digest of the registered Antigravity project map, appended to conversation fingerprints in every
    /// indexing pass so background refreshes and full scans agree on cache keys.
    static func projectStamp(for projects: [String: String]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(projects)).map(FS.sha256) ?? "-"
    }

    /// What decides whether a cached record still stands: the file, and the summary fields the record shows.
    static func fingerprint(_ source: Source) -> String {
        let s = source.summary
        let described = [s?.title, s?.preview, s?.parentId, s?.projectId, s?.stepCount.description, s?.workspaces.joined(separator: ","),
                         s?.lastModified.map { String($0.timeIntervalSince1970) }].map { $0 ?? "" }.joined(separator: "\u{1F}")
        return sourceStamp(source.file) + "|diagnostics3-edits2|\(s?.status ?? "")|\(s?.notFullyIdle ?? false)|" + SessionIndexer.stableHash(described)
    }

    /// The conversation's files as a record of it depends on them: the database with its log, and the transcript
    /// beside it — an encrypted conversation's facts come from there, and so does what search reads of any of them
    /// (`SessionRecord.searchedFileBytes`), so the transcript moving re-reads the record too.
    static func sourceStamp(_ file: URL) -> String {
        stamp(file) + "|" + (transcript(forConversation: file.path).map(SessionIndexer.fingerprint) ?? "-")
    }

    /// The file's size and mtime, with its write-ahead log's. Antigravity's databases are in WAL mode: until SQLite
    /// checkpoints — when the product lets go of the file, or the log reaches a thousand pages — every write lands in
    /// `<id>.db-wal` and the database file itself keeps its size and mtime, so a conversation still running would keep
    /// the record of its first read.
    static func stamp(_ file: URL) -> String {
        let wal = URL(fileURLWithPath: file.path + "-wal")
        return SessionIndexer.fingerprint(file) + (FS.exists(wal) ? "+" + SessionIndexer.fingerprint(wal) : "")
    }

    /// When the conversation was last written: the database's mtime or, for one still being written, its log's.
    static func lastWritten(_ file: URL) -> Date? {
        let companion = file.pathExtension == "pb" ? transcript(forConversation: file.path) : URL(fileURLWithPath: file.path + "-wal")
        return [FS.modificationDate(file), companion.flatMap(FS.modificationDate)].compactMap { $0 }.max()
    }

    /// A conversation file that is no SQLite database: not one Antigravity wrote, so not a conversation — and not a
    /// silent one either, as the indexer counts it.
    static func isNotADatabase(_ url: URL) -> Bool {
        guard url.pathExtension == "db", let head = GuardedIO.readData(url, maxBytes: 16).data else { return false }
        return head.count < 16 || head.prefix(16) != Data("SQLite format 3\u{0}".utf8)
    }

    /// `projects` is `AntigravityConfig.projects`: a project id to its folder.
    static func parse(_ source: Source, projects: [String: String]) -> (record: SessionRecord?, readFailed: Bool) {
        if source.isEncrypted {
            let log = transcript(forConversation: source.file.path).map(TranscriptFacts.read)
            return (summaryRecord(source, projects: projects, log: log?.facts), log?.readFailed ?? false)
        }
        return parseDatabase(source, projects: projects)
    }

    /// Prefer a conversation's own workspace metadata. Multiple candidates at the same level do not identify its working directory.
    static func location(_ source: Source, trajectory: ProtoMessage? = nil, projects: [String: String]) -> (path: String, association: ProjectAssociation?) {
        let fields = trajectory?.messages(AntigravityProto.workspaces).compactMap {
            $0.string(AntigravityProto.workspaceFolder).flatMap(AntigravityConfig.path(fromFileURI:))
        } ?? []
        let uris = trajectory?.fields.filter { $0.number == AntigravityProto.workspaceURIs && $0.wireType == 2 }.compactMap {
            String(bytes: $0.bytes, encoding: .utf8).flatMap(AntigravityConfig.path(fromFileURI:))
        } ?? []
        let id = trajectory?.string(AntigravityProto.projectId)?.nonEmpty ?? source.summary?.projectId.nonEmpty
        let candidates = [fields, uris, source.summary?.workspaces ?? [], id.flatMap { projects[$0] }.map { [$0] } ?? []]
        let roots = Set(candidates.first { !$0.isEmpty } ?? [])
        guard roots.count == 1, let path = roots.first else {
            if !roots.isEmpty || id != nil { return ("", .init(location: .unknown, evidence: .unavailable)) }
            return ("", .init(location: .noProject, evidence: .projectless))
        }
        let playground = source.file.deletingLastPathComponent().deletingLastPathComponent().appending(path: "playground").standardizedFileURL.path
        if path == playground || path.hasPrefix(playground + "/") { return (path, .init(location: .noProject, evidence: .projectless)) }
        return (path, nil)
    }

    /// A conversation Antigravity stores encrypted: what its index row says, what its plain-text transcript says where
    /// Antigravity wrote one (7 of the 22 here), and no token count.
    static func summaryRecord(_ source: Source, projects: [String: String], log: TranscriptFacts?) -> SessionRecord? {
        let summary = source.summary
        guard log != nil || (summary?.stepCount ?? 0) > 0 || summary?.name != nil else { return nil }
        let (project, association) = summary == nil
            ? ("", ProjectAssociation(location: .unknown, evidence: .unavailable))
            : location(source, projects: projects)
        let ended = [summary?.lastModified, log?.last].compactMap { $0 }.max() ?? FS.modificationDate(source.file)
        let prompt = log?.firstPrompt ?? ""
        let title = summary?.name ?? prompt.split(separator: "\n").first.map(String.init) ?? ""
        let parent = summary?.parentId.nonEmpty
        var record = SessionRecord(agent: .antigravity, sessionId: source.id, projectPath: project, title: String(title.prefix(80)),
                                   firstPrompt: String(prompt.prefix(300)), startedAt: log?.first, endedAt: ended, models: [], usage: TokenUsage(),
                                   costEstimate: nil, turns: log?.replies ?? 0, userMessages: log?.prompts ?? 0, toolCalls: log?.tools ?? [:],
                                   toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                   firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: source.file.path,
                                   transcriptBytes: FS.fileSize(source.file), cliVersion: nil, gitBranch: nil, isSubagent: parent != nil,
                                   source: productLabel(source.product), resumeCommand: summary == nil ? nil : resumeCommand(source, isChild: parent != nil))
        record.hostSurfaceRaw = productLabel(source.product)
        record.hostSurface = MemoryHostSurface.parse(record.hostSurfaceRaw, agent: .antigravity)
        record.firstPromptCharacters = prompt.isEmpty ? nil : prompt.count
        record.projectAssociation = association
        record.resumeDirectorySource = project.isEmpty ? nil : .recorded
        record.usageAvailability = .absent
        record.parentSessionId = parent
        record.searchedFileBytes = transcript(forConversation: source.file.path).map(FS.fileSize)
        return record
    }

    /// What a conversation's plain-text transcript says about it: when it started and last moved, what was asked first,
    /// how many prompts and replies, and which tools the replies called. No token counts — the transcript has none.
    struct TranscriptFacts: Equatable {
        var first: Date?, last: Date?
        var firstPrompt: String?
        var prompts = 0, replies = 0
        var tools: [String: Int] = [:]

        /// A log that refuses a read is retried, like a conversation database. A fully read empty or malformed log
        /// supplies no facts; it is not a reason to keep the old prompt and counts.
        static func read(_ url: URL) -> (facts: TranscriptFacts?, readFailed: Bool) {
            var facts = TranscriptFacts()
            var seenStep = false
            var counted = Set<Int>()
            let complete = JSONL.forEachLine(at: url) { line in
                guard let step = JSONL.object(line) else { return true }
                // Antigravity sometimes writes the log again from step 0 into the same file, each step repeated as it
                // was (5 of the 7 transcripts here): a step is counted once, by its index.
                if let index = step["step_index"] as? Int, !counted.insert(index).inserted { return true }
                if let at = ClaudeTranscripts.date(step.string("created_at")) {
                    // The start only from the conversation's own first step: a log that begins later says nothing of it.
                    if !seenStep, (step["step_index"] as? Int) == 0 { facts.first = at }
                    facts.last = max(facts.last ?? at, at)
                }
                seenStep = true
                switch step.string("type") {
                case "USER_INPUT":
                    facts.prompts += 1
                    if facts.firstPrompt == nil { facts.firstPrompt = AntigravityConversations.typedText(step.string("content") ?? "").nonEmpty }
                case "PLANNER_RESPONSE":
                    facts.replies += 1
                    for call in (step["tool_calls"] as? [[String: Any]]) ?? [] {
                        if let name = call.string("name")?.nonEmpty {
                            let key = AntigravityDiagnostics.toolKey(name, arguments: call.dict("args") ?? [:])
                            facts.tools[key, default: 0] += 1
                        }
                    }
                default: break
                }
                return true
            }
            return (complete && (facts.prompts > 0 || facts.replies > 0) ? facts : nil, !complete)
        }
    }

    /// A conversation in SQLite. `readFailed` is true when the file is there and would not answer.
    static func parseDatabase(_ source: Source, projects: [String: String]) -> (record: SessionRecord?, readFailed: Bool) {
        let path = source.file.path
        // A table that is not there yet is a conversation that has not got that far; a file that is no database is no
        // conversation, and is dropped as a malformed transcript is; anything else is a read that did not answer, and
        // the last record of it is kept until one does.
        func noTable(_ f: SQLite.ReadFailure) -> Bool {
            if case .cannotPrepare(_, let message) = f { return message.contains("no such table") }
            return false
        }
        let generations: [[String: Any]]
        switch AntigravityRequest.read(path) {
        case .success(let rows): generations = rows
        case .failure(let f) where noTable(f): generations = []
        case .failure(let f) where f == .missing || f.code == SQLITE_NOTADB: return (nil, false)
        case .failure: return (nil, true)
        }
        let steps: [[String: Any]]
        // Pull payloads only for the step kinds with diagnostic fields, under a per-step ceiling.
        // Older tables may carry metadata alone and remain readable with their original coverage.
        let detailSQL = """
            SELECT idx, step_type, metadata, substr(error_details, 1, 65536) AS step_error,
              CASE WHEN (step_type IN (17,21,38,101) OR idx = (SELECT MAX(idx) FROM steps WHERE step_type = 15)
                  OR (step_type NOT IN (14,15) AND instr(metadata, CAST('memopier' AS BLOB)) > 0)) AND length(step_payload) <= 524288 THEN step_payload END AS diagnostic_payload,
              CASE WHEN step_type = 132 AND instr(metadata, CAST('run_command' AS BLOB)) > 0
                THEN substr(step_payload, 1, 65536) END AS command_payload
            FROM steps ORDER BY idx
            """
        var stepRows = SQLite.read(path: path, sql: detailSQL)
        if case .failure(let reason) = stepRows, reason.isSchemaAnswer {
            stepRows = SQLite.read(path: path, sql: "SELECT idx, step_type, metadata FROM steps ORDER BY idx")
        }
        switch stepRows {
        case .success(let rows): steps = rows
        case .failure(let f) where noTable(f): steps = []
        case .failure(let f) where f == .missing || f.code == SQLITE_NOTADB: return (nil, false)
        case .failure: return (nil, true)
        }
        let trajectory = SQLite.query(path: path, sql: "SELECT data FROM trajectory_metadata_blob LIMIT 1").first?["data"] as? Data
        let firstInput = SQLite.query(path: path, sql: "SELECT step_payload FROM steps WHERE step_type = \(AntigravityProto.userInputStep) ORDER BY idx LIMIT 1")
            .first?["step_payload"] as? Data
        // What the steps' edit tools did (T102): a read that did not answer is retried like the reads above.
        let stepFacts: AntigravityEdits.StepFacts?
        switch AntigravityEdits.stepFacts(path: path) {
        case .success(let facts): stepFacts = facts
        case .failure(let f) where f == .missing || f.code == SQLITE_NOTADB: return (nil, false)
        case .failure: return (nil, true)
        }
        return (record(source, generations: [], measured: generations.compactMap { $0["request"] as? AntigravityRequest }, steps: steps, trajectory: trajectory,
                       firstInput: firstInput, projects: projects, stepFacts: stepFacts), false)
    }

    /// Builds the record from the rows themselves; the database reads are in `parseDatabase`. Nil for a conversation in
    /// which nothing was asked and nothing was done.
    ///
    /// `stepFacts` is what `AntigravityEdits.stepFacts` read beside the rows; without it the record's file changes are
    /// not read (`fileEdits` nil), which is not the same as none.
    static func record(_ source: Source, generations: [Data], measured: [AntigravityRequest]? = nil, steps: [[String: Any]], trajectory: Data?, firstInput: Data?,
                       projects: [String: String], stepFacts: AntigravityEdits.StepFacts? = nil,
                       home: String = FS.home.path, agentHomes: [String]? = nil) -> SessionRecord? {
        let P = AntigravityProto.self
        var usage = TokenUsage()
        var models: [String: Int] = [:]
        var requests = 0, recorded = 0
        var firstContext: Int?, lastContext: Int?, window: Int?
        let readings = measured ?? generations.compactMap(AntigravityRequest.init)
        for reading in readings {
            requests += 1
            if let model = reading.model { models[model, default: 0] += 1 }
            window = reading.window ?? window
            guard let amount = reading.usage else { continue }
            usage += amount
            recorded += 1
            if let prompt = reading.context, prompt > 0 { firstContext = firstContext ?? prompt; lastContext = prompt }
        }
        let generated = Set(readings.flatMap(\.steps))
        var tools: [String: Int] = [:]
        var userMessages = 0
        var firstStep: Date?, lastStep: Date?
        var changes: [(target: String, tally: FileEditTally, at: Date?)] = []
        var unverifiedFileTools: Set<String> = []
        for row in steps {
            let type = (row["step_type"] as? Int) ?? 0
            if type == P.userInputStep { userMessages += 1 }
            guard let meta = (row["metadata"] as? Data).flatMap(ProtoMessage.init) else { continue }
            let stepCreated = meta.timestamp(P.stepCreatedAt)
            let stepCompleted = meta.timestamp(P.stepCompletedAt)
            if let at = stepCreated, firstStep == nil { firstStep = at }
            if let endAt = [stepCreated, stepCompleted].compactMap({ $0 }).max() {
                lastStep = lastStep.map { max($0, endAt) } ?? endAt
            }
            if let index = row["idx"] as? Int, index >= 0, !generated.contains(UInt64(index)), let u = meta.message(P.stepModelUsage) {
                usage += TokenUsage(input: u.count(P.inputTokens), output: u.count(P.outputTokens), cacheRead: u.count(P.cacheReadTokens),
                                    cacheWrite5m: u.count(P.cacheWriteTokens), cacheWrite1h: 0, reasoning: u.count(P.thinkingTokens))
                recorded += 1
            }
            if type != P.userInputStep, type != P.plannerResponseStep, let call = meta.message(P.stepToolCall), let name = call.string(P.toolName)?.nonEmpty {
                let key = AntigravityDiagnostics.toolKey(name, arguments: AntigravityDiagnostics.arguments(call))
                tools[key, default: 0] += 1
                // An edit tool's call (T102), kept until the conversation's folder is known. Its time is when the step
                // finished — a step can wait on the person between being made and being run — else when it was made.
                if let stepFacts, let index = row["idx"] as? Int,
                   let change = AntigravityEdits.change(tool: name, arguments: call.string(P.toolArguments), status: stepFacts.status[index],
                                                        outcome: stepFacts.outcomes[index]) {
                    changes.append((change.target, change.tally, meta.timestamp(P.stepCompletedAt) ?? meta.timestamp(P.stepCreatedAt)))
                    if !AntigravityEdits.tools.contains(name) { unverifiedFileTools.insert(name) }
                }
            }
        }
        guard requests > 0 || userMessages > 0 else { return nil }

        let meta = trajectory.flatMap(ProtoMessage.init)
        let workspace = meta?.messages(P.workspaces).first
        let summary = source.summary
        let parent = (meta?.string(P.parentConversation)?.nonEmpty ?? summary?.parentId.nonEmpty)
        let (project, association) = location(source, trajectory: meta, projects: projects)
        let prompt = P.typedInput(firstInput.flatMap(ProtoMessage.init)?.message(P.userInput)).map(Self.typedText) ?? ""
        let started = meta?.timestamp(P.trajectoryCreatedAt) ?? firstStep ?? FS.modificationDate(source.file)
        let ended = [lastStep, summary?.lastModified].compactMap { $0 }.max() ?? FS.modificationDate(source.file)
        let title = summary?.name ?? prompt.split(separator: "\n").first.map(String.init) ?? ""
        var record = SessionRecord(agent: .antigravity, sessionId: source.id, projectPath: project, title: String(title.prefix(80)),
                                   firstPrompt: String(prompt.prefix(300)), startedAt: started, endedAt: ended, models: ModelRanking.ranked(models),
                                   usage: usage, costEstimate: nil, turns: requests, userMessages: userMessages, toolCalls: tools, toolResultChars: [:],
                                   skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: firstContext,
                                   lastContextTokens: lastContext, contextWindow: window ?? AgentKind.antigravity.defaultContextWindow,
                                   transcriptPath: source.file.path, transcriptBytes: FS.fileSize(source.file), cliVersion: nil,
                                   gitBranch: workspace?.string(P.branchName)?.nonEmpty, isSubagent: parent != nil, source: productLabel(source.product),
                                   resumeCommand: resumeCommand(source, isChild: parent != nil))
        // Every request that reached a model carries a `ModelUsageStats`, whose counters are proto3 scalars: a zero is
        // written as nothing, so a field's absence is a zero, not a gap.
        record.hostSurfaceRaw = productLabel(source.product)
        record.hostSurface = MemoryHostSurface.parse(record.hostSurfaceRaw, agent: .antigravity)
        record.firstPromptCharacters = prompt.isEmpty ? nil : prompt.count
        record.unverifiedFileTools = unverifiedFileTools.isEmpty ? nil : unverifiedFileTools.sorted()
        record.projectAssociation = association
        record.resumeDirectorySource = .recorded
        record.usageAvailability = recorded > 0 ? UsageAvailability(observed: [.input, .output, .cacheRead, .cacheWrite, .reasoning], required: [.input, .output])
            : .absent
        record.parentSessionId = parent
        record.searchedFileBytes = transcript(forConversation: source.file.path).map(FS.fileSize)
        if let stepFacts {
            AntigravityDiagnostics.apply(steps, facts: stepFacts, record: &record, summary: summary, home: home)
            // Read, so an empty map says nothing changed. Every `TargetFile` here is absolute, as the tool requires;
            // a relative one is joined to the conversation's folder, and dropped where there is none.
            var edits = FileEditLog()
            let homes = changes.isEmpty ? [] : (agentHomes ?? EditPlace.agentHomes())
            for change in changes {
                guard let path = CodexEdits.absolute(change.target, cwd: project.nonEmpty) else { continue }
                edits.add(change.tally, path: path, place: EditPlace.of(path, project: project.nonEmpty, home: home, agentHomes: homes),
                          at: change.at, line: 0)
            }
            record.fileEdits = edits.talliesWithoutLines
            record.fileEditsBeyondCap = edits.beyondCap > 0 ? edits.beyondCap : nil
        }
        return record
    }

    /// What the person typed, without the blocks Antigravity wraps around it in the transcript (`<USER_REQUEST>`); the
    /// database's own `user_response` is already bare.
    static func typedText(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = text.range(of: "<USER_REQUEST>"), let close = text.range(of: "</USER_REQUEST>", range: open.upperBound..<text.endIndex) else { return text }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Which product ran it, by its data folder: the app, `agy` or the IDE.
    static func productLabel(_ folder: String) -> String {
        switch folder {
        case "antigravity-cli": "agy"
        case "antigravity-ide": "IDE"
        default: "app"
        }
    }

    /// `agy --conversation=<id>` reopens a conversation `agy` holds (the CLI prints exactly that as its way back). The
    /// app's and the IDE's are opened from their own windows, and a sub-agent's from its parent, so they get none.
    static func resumeCommand(_ source: Source, isChild: Bool) -> String? {
        guard source.product == "antigravity-cli", !isChild else { return nil }
        return "agy --conversation=\(Shell.quote(source.id))"
    }

    /// The plain-text transcript beside a conversation file, for search: `transcript_full.jsonl` (nothing truncated)
    /// when it is there, else `transcript.jsonl`, else nil.
    static func transcript(forConversation path: String) -> URL? {
        let file = URL(fileURLWithPath: path)
        let conversations = file.deletingLastPathComponent()
        guard conversations.lastPathComponent == "conversations" else { return nil }
        let logs = conversations.deletingLastPathComponent().appending(path: "brain/\(file.deletingPathExtension().lastPathComponent)/.system_generated/logs")
        return ["transcript_full.jsonl", "transcript.jsonl"].lazy.map { logs.appending(path: $0) }.first { FS.exists($0) }
    }
}
