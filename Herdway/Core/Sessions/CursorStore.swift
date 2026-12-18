import Foundation
import SQLite3

// Cursor desktop's local composer history. Verified against Cursor 3.20.10 on 2026-10-10:
// `composer.composerData` in each workspace's ItemTable holds `allComposers`; global cursorDiskKV holds
// `composerData:<id>` and `bubbleId:<composer id>:<bubble id>`. Its newer composerHeaders table also maps
// composers to workspace IDs. The installed writer calls its composer key `composerData:${e}` (cTu).
// Header order is conversation order; bubble type 1 is the user and 2 the assistant. Only `text` is speech.
// Most recorded tokenCount objects are zero, and their cache/billing contract is not established: these
// records deliberately have absent usage, no price and no terminal resume command.
enum CursorSessions {
    static var userDirectory: URL { FS.home.appending(path: "Library/Application Support/Cursor/User") }
    static let maximumJSONBytes = 8_000_000
    private static let maximumTranscriptBytes: Int64 = 64_000_000

    struct Message: Sendable {
        var index: Int
        var speaker: TranscriptSearch.Speaker
        var text: String
        var at: Date?
    }

    struct Transcript: Sendable {
        var messages: [Message] = []
        /// Bytes of the agent's message records read, never a timestamp or the whole shared database size.
        var bytesRead: Int64 = 0
        /// Missing, malformed, too large or unsupported records prevent a complete search.
        var skipped = 0
    }

    private struct Store {
        var db: URL
        var projects: [URL]
        var workspaceID: String
        var tables: Set<String> = []
        var references: [String: [String: Any]] = [:]
        var composers: [String: [String: Any]] = [:]
    }

    private struct InlineMessages {
        let records: [[String: Any]]
        let byID: [String: Int]

        init(_ composer: [String: Any]) {
            records = inlineConversation(composer) ?? []
            byID = Dictionary(records.enumerated().compactMap { index, record in
                record.string("bubbleId")?.nonEmpty.map { ($0, index) }
            }, uniquingKeysWith: { first, _ in first })
        }
    }

    static func sourcePath(db: URL, id: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return "db:cursor:\(id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id):\(db.path)"
    }

    static func source(from path: String) -> (db: URL, id: String)? {
        guard path.hasPrefix("db:cursor:") else { return nil }
        let rest = path.dropFirst("db:cursor:".count)
        guard let divider = rest.firstIndex(of: ":"),
              let id = String(rest[..<divider]).removingPercentEncoding, !id.isEmpty, !id.contains("\0") else { return nil }
        let file = String(rest[rest.index(after: divider)...])
        guard file.hasPrefix("/"), !file.contains("\0") else { return nil }
        return (URL(fileURLWithPath: file, isDirectory: false), id)
    }

    /// Project folders Cursor has opened. A multi-root `.code-workspace` resolves its relative folder entries
    /// against that file, while remote workspace URIs are left alone.
    static func projectDirectories(root: URL = userDirectory, expandWorkspaces: Bool = true) -> [URL] {
        let workspace = root.appending(path: "workspaceStorage")
        return Array(Set(FS.children(of: workspace).filter(FS.isDirectory).flatMap { projects(in: $0, expandWorkspaces: expandWorkspaces) }))
            .sorted { $0.path < $1.path }
    }

    /// `home` and `agentHomes` are what an edited file is placed against (`EditPlace.of`); parameters so a test can fix them.
    static func sessions(root: URL = userDirectory, cutoff: Date, home: String = FS.home.path,
                         agentHomes: [String]? = nil) -> (records: [SessionRecord], depth: StoreDepth, failedSources: [String],
                                                          unreadableComposers: Set<String>) {
        var depth = StoreDepth(), failed = Set<String>(), stores: [Store] = []
        // Composers whose own row could not be read while the rest of their database answered: a row past
        // `maximumJSONBytes` — Cursor keeps the original text of every file its agent edited in it — or one that is not
        // JSON. Each is that composer's problem alone. Filed as a failed database, one such row held every cached
        // conversation the database backs at its old title, end and counts, for as long as the row stayed that size.
        var unreadable = Set<String>()
        let global = root.appending(path: "globalStorage/state.vscdb")
        if FS.exists(global) { stores.append(Store(db: global, projects: [], workspaceID: "")) }
        for folder in depth.listedChildren(of: root.appending(path: "workspaceStorage")).sorted(by: { $0.path < $1.path }) where FS.isDirectory(folder) {
            let db = folder.appending(path: "state.vscdb")
            if FS.exists(db) { stores.append(Store(db: db, projects: projects(in: folder), workspaceID: folder.lastPathComponent)) }
        }

        for i in stores.indices {
            switch SQLite.read(path: stores[i].db.path, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") {
            case .failure(let error):
                failed.insert(stores[i].db.path); depth.degraded = "Cursor history \(error.clause)."; continue
            case .success(let rows): stores[i].tables = Set(rows.compactMap { $0["name"] as? String })
            }
            let db = stores[i].db
            if stores[i].tables.contains("ItemTable") {
                switch legacyReferenceRows(db: db, maxBytes: maximumJSONBytes) {
                case .failure(let error): failed.insert(db.path); depth.degraded = "Cursor history \(error.clause)."
                case .success(let rows):
                    for row in rows {
                        guard let value = json(row["value"]), let headers = composerReferences(value) else {
                            failed.insert(db.path); depth.degraded = "Some Cursor history metadata could not be read."; continue
                        }
                        for header in headers {
                            guard let id = header.string("composerId")?.nonEmpty else {
                                failed.insert(db.path); depth.degraded = "Some Cursor history metadata could not be read."; continue
                            }
                            stores[i].references[id] = mergingReference(header, into: stores[i].references[id])
                        }
                    }
                }
            }
            if stores[i].tables.contains("composerHeaders") {
                switch headerRows(db: db) {
                case .failure(let error): failed.insert(db.path); depth.degraded = "Cursor history \(error.clause)."
                case .success(let rows):
                    for row in rows {
                        guard let id = (row["composerId"] as? String)?.nonEmpty, var header = object(row["value"]) else {
                            failed.insert(db.path); depth.degraded = "Some Cursor history metadata could not be read."; continue
                        }
                        for key in ["workspaceId", "createdAt", "lastUpdatedAt", "isArchived", "isSubagent"] where header[key] == nil && row[key] != nil { header[key] = row[key] }
                        header["composerId"] = id
                        stores[i].references[id] = mergingReference(header, into: stores[i].references[id])
                    }
                }
            }
            for table in ["cursorDiskKV", "ItemTable"] where stores[i].tables.contains(table) {
                // Project only metadata and message headers. Rich text, tool output and assistant replies do
                // not travel through the index, which keeps only the bounded first prompt.
                let fields = ["composerId", "name", "createdAt", "lastUpdatedAt", "modelConfig", "fullConversationHeadersOnly", "workspaceIdentifier", "isDraft", "isSubagent", "subagentInfo", "createdOnBranch"]
                let pairs = fields.flatMap { ["'\($0)'", "json_extract(value, '$.\($0)')"] }.joined(separator: ", ")
                let sql = "SELECT key, CASE WHEN length(CAST(value AS BLOB)) <= \(maximumJSONBytes) AND json_valid(value) THEN json_object(\(pairs), 'inlineHeaders', (SELECT json_group_array(json_object('bubbleId', json_extract(j.value, '$.bubbleId'), 'type', json_extract(j.value, '$.type'))) FROM json_each(value, CASE WHEN json_type(value, '$.conversation') = 'array' THEN '$.conversation' ELSE '$.fullConversation' END) j WHERE j.type = 'object')) END AS value FROM \(table) WHERE key LIKE 'composerData:%'"
                switch SQLite.read(path: db.path, sql: sql) {
                case .failure(let error): failed.insert(db.path); depth.degraded = "Cursor history \(error.clause)."
                case .success(let rows):
                    for row in rows {
                        guard let key = row["key"] as? String else {
                            failed.insert(db.path); depth.degraded = "Some Cursor history metadata could not be read."; continue
                        }
                        guard var composer = object(row["value"]) else {
                            let id = String(key.dropFirst("composerData:".count))
                            if id.isEmpty { failed.insert(db.path) } else { unreadable.insert(id) }
                            depth.degraded = "Some Cursor history metadata could not be read."; continue
                        }
                        let id = composer.string("composerId")?.nonEmpty ?? String(key.dropFirst("composerData:".count))
                        guard !id.isEmpty else { continue }
                        composer["composerId"] = id
                        // The transcript reader checks cursorDiskKV before the legacy ItemTable. Keep
                        // that same precedence here when a migrated database retains both copies.
                        if stores[i].composers[id] == nil { stores[i].composers[id] = composer }
                    }
                }
            }
        }

        let projectsByID = Dictionary(stores.filter { !$0.workspaceID.isEmpty }.map { ($0.workspaceID, $0.projects) }, uniquingKeysWith: { a, _ in a })
        var references: [String: (metadata: [String: Any], store: Int)] = [:]
        for i in stores.indices {
            for (id, metadata) in stores[i].references {
                if let previous = references[id] {
                    let previousDate = date(previous.metadata["lastUpdatedAt"]) ?? date(previous.metadata["createdAt"]) ?? .distantPast
                    let incomingDate = date(metadata["lastUpdatedAt"]) ?? date(metadata["createdAt"]) ?? .distantPast
                    if previousDate > incomingDate || previousDate == incomingDate && stores[previous.store].db.path <= stores[i].db.path { continue }
                }
                references[id] = (metadata, i)
            }
        }
        var selected: [String: (record: SessionRecord, updated: Date)] = [:]
        // Where each selected composer's bubbles are, for the edit tools read once the selection is settled (T102).
        // Only a composer whose own row was read: a title kept from a workspace's list names no bubble.
        var editSources: [String: (db: URL, table: String, fallbackTable: String?, headers: [[String: Any]])] = [:]
        for i in stores.indices {
            let store = stores[i]
            var candidates = store.composers
            // Older histories can hold their conversation directly in allComposers. A referenced composer
            // without a backing entry remains useful as a title/date record in that workspace's database.
            for (id, metadata) in store.references where !stores.contains(where: { $0.composers[id] != nil }) { candidates[id] = metadata }
            for (id, composer) in candidates {
                var metadata = references[id]?.metadata ?? [:]
                for (key, value) in composer where !(value is NSNull) { metadata[key] = value }
                let headers = conversationHeaders(composer)
                if flag(metadata["isDraft"]) && headers.isEmpty { continue }
                if headers.isEmpty && metadata.string("name")?.nonEmpty == nil { continue }
                let started = date(metadata["createdAt"])
                let updated = date(metadata["lastUpdatedAt"]) ?? started ?? FS.modificationDate(store.db) ?? .distantPast
                let workspaceID = metadata.string("workspaceId") ?? metadata.dict("workspaceIdentifier")?.string("id") ?? ""
                var project = store.projects.first?.path ?? ""
                if project.isEmpty, let ref = references[id] { project = stores[ref.store].projects.first?.path ?? "" }
                if project.isEmpty { project = projectsByID[workspaceID]?.first?.path ?? "" }
                let path = sourcePath(db: store.db, id: id)
                let firstUser = headers.firstIndex { $0.int("type") == 1 }
                var prompt = ""
                if let firstUser {
                    let read = bubble(db: store.db, id: id, header: headers[firstUser], index: firstUser, tables: store.tables, maxBytes: maximumJSONBytes)
                    if let failure = read.failure { failed.insert(store.db.path); depth.degraded = "Cursor history \(failure.clause)." }
                    if let bubble = read.object {
                        prompt = String((bubble.string("text") ?? "").prefix(500))
                        if project.isEmpty { project = (bubble["workspaceUris"] as? [String])?.compactMap(fileURL).first?.path ?? "" }
                    }
                }
                let title = String((metadata.string("name")?.nonEmpty ?? prompt.nonEmpty ?? "Cursor session").prefix(500))
                var record = SessionRecord(agent: .cursor, sessionId: id, projectPath: project, title: title, firstPrompt: prompt,
                                           startedAt: started, endedAt: date(metadata["lastUpdatedAt"]) ?? started, models: metadata.dict("modelConfig")?.string("modelName")?.nonEmpty.map { [$0] } ?? [],
                                           usage: TokenUsage(), usageAvailability: .absent, costEstimate: nil,
                                           turns: headers.filter { $0.int("type") == 1 }.count, userMessages: headers.filter { $0.int("type") == 1 }.count,
                                           toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                           firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: path,
                                           transcriptBytes: 0, cliVersion: nil, gitBranch: metadata.string("createdOnBranch"),
                                           isSubagent: flag(metadata["isSubagent"]) || metadata.dict("subagentInfo") != nil, source: "Cursor desktop", resumeCommand: nil)
                record.searchRevision = revision(store.db)
                var dependencies = Set([store.db.path])
                if let reference = references[id] { dependencies.insert(stores[reference.store].db.path) }
                if let workspace = stores.first(where: { !$0.workspaceID.isEmpty && $0.workspaceID == workspaceID }) { dependencies.insert(workspace.db.path) }
                record.sourceStorePaths = dependencies.sorted()
                record.parentSessionId = metadata.dict("subagentInfo")?.string("parentComposerId")?.nonEmpty
                record.transcriptFullyParsed = false
                if let previous = selected[id], previous.updated > updated || previous.updated == updated && previous.record.transcriptPath <= path { continue }
                selected[id] = (record, updated)
                editSources[id] = store.composers[id] == nil ? nil
                    : (store.db, store.tables.contains("cursorDiskKV") ? "cursorDiskKV" : "ItemTable",
                       store.tables.contains("cursorDiskKV") && store.tables.contains("ItemTable") ? "ItemTable" : nil, headers)
            }
        }
        var records: [SessionRecord] = []
        var refusedEdits = Set<String>()
        for entry in selected.values {
            depth.note(entry.record.startedAt ?? entry.record.endedAt)
            guard entry.updated >= cutoff else { depth.outsideWindow += 1; continue }
            var record = entry.record
            // What the composer's edit tools changed. Left nil — not read — for a composer with no row of its own,
            // one with a bubble that could not be read, and one whose store did not answer: a store that refuses this
            // read is not asked again for every other composer in it, each waiting out the same lock.
            if let source = editSources[record.sessionId], !refusedEdits.contains(source.db.path) {
                switch CursorEdits.read(db: source.db, table: source.table, fallbackTable: source.fallbackTable,
                                        composer: record.sessionId, headers: source.headers,
                                        workspace: record.projectPath.nonEmpty, home: home, agentHomes: agentHomes) {
                case .success(let reading):
                    record.fileEdits = reading.edits
                    record.fileEditsBeyondCap = reading.beyondCap
                    record.fileEditsUnplaced = reading.unplaced > 0 ? reading.unplaced : nil
                case .failure(let failure):
                    refusedEdits.insert(source.db.path)
                    failed.insert(source.db.path); depth.degraded = CursorEdits.unreadNote(failure)
                }
            }
            records.append(record)
        }
        records.sort { ($0.endedAt ?? .distantPast, $0.sessionId) > ($1.endedAt ?? .distantPast, $1.sessionId) }
        return (records, depth, failed.sorted(), unreadable)
    }

    /// Read only the selected composer's speech when searching. SQL checks each message's size before
    /// returning its body. Neither thoughts nor system/context fields become passages.
    static func messages(path: String, maxMessageBytes: Int = maximumJSONBytes, isCancelled: () -> Bool = { false }) -> Result<Transcript, SQLite.ReadFailure> {
        guard let source = source(from: path) else { return .failure(.missing) }
        let cap = max(1, min(maxMessageBytes, maximumJSONBytes))
        let tables: Set<String>
        switch SQLite.read(path: source.db.path, sql: "SELECT name FROM sqlite_master WHERE type = 'table'") {
        case .failure(let error): return .failure(error)
        case .success(let rows): tables = Set(rows.compactMap { $0["name"] as? String })
        }
        let composer: [String: Any]
        switch storedComposer(db: source.db, id: source.id, tables: tables, maxBytes: cap) {
        case .failure(let error): return .failure(error)
        case .success(let value):
            guard let value else { return .success(Transcript(skipped: 1)) }
            composer = value
        }
        var transcript = Transcript()
        let headers = conversationHeaders(composer)
        // Resolve ids once; searching a long inline history must not scan the whole array per message.
        let inline = InlineMessages(composer)
        let hasConversation = composer["fullConversationHeadersOnly"] is [[String: Any]] || inlineConversation(composer) != nil
        if !hasConversation || headers.isEmpty && composer.string("conversationState")?.nonEmpty != nil {
            transcript.skipped += 1
        }
        for (index, header) in headers.enumerated() {
            let remaining = maximumTranscriptBytes - transcript.bytesRead
            if isCancelled() || remaining <= 0 { transcript.skipped += headers.count - index; break }
            let recordCap = min(cap, Int(remaining))
            let read = bubble(db: source.db, id: source.id, header: header, index: index, tables: tables, maxBytes: recordCap, inline: inline)
            if let failure = read.failure { return .failure(failure) }
            if read.bytes > remaining { transcript.skipped += headers.count - index; break }
            // An oversize value was not returned by SQLite. A malformed value below the cap was read,
            // even though it cannot yield a passage, and still consumes the scan's byte budget.
            if read.bytes <= recordCap { transcript.bytesRead += read.bytes }
            guard let object = read.object else { transcript.skipped += 1; continue }
            let at = date(object["createdAt"])
            let kind = object.int("type") ?? header.int("type")
            let text = object.string("text") ?? ""
            if (kind == 1 || kind == 2) && !(object["text"] is String) { transcript.skipped += 1 }
            if (kind == 1 || kind == 2), !text.isEmpty {
                transcript.messages.append(Message(index: index * 3 + 1, speaker: kind == 1 ? .you : .agent, text: text, at: at))
            } else if kind != 1 && kind != 2 { transcript.skipped += 1 }
            if let tool = object.dict("toolFormerData"), let name = tool.string("name")?.nonEmpty {
                if let args = tool.string("params")?.nonEmpty ?? tool.string("rawArgs")?.nonEmpty {
                    transcript.messages.append(Message(index: index * 3 + 2, speaker: .toolCall(name), text: args, at: at))
                }
                if let result = tool.string("result")?.nonEmpty {
                    transcript.messages.append(Message(index: index * 3 + 3, speaker: .toolOutput(name), text: result, at: at))
                }
            }
        }
        return .success(transcript)
    }

    private static func storedComposer(db: URL, id: String, tables: Set<String>, maxBytes: Int) -> Result<[String: Any]?, SQLite.ReadFailure> {
        for table in ["cursorDiskKV", "ItemTable"] where tables.contains(table) {
            switch SQLite.read(path: db.path, sql: "SELECT CASE WHEN length(CAST(value AS BLOB)) <= CAST(? AS INTEGER) THEN value END AS value FROM \(table) WHERE key = ?", binds: [String(maxBytes), "composerData:\(id)"]) {
            case .failure(let error): return .failure(error)
            case .success(let rows): if let row = rows.first { return .success(object(row["value"])) }
            }
        }
        if tables.contains("ItemTable") {
            switch legacyReferenceRows(db: db, maxBytes: maxBytes) {
            case .failure(let error): return .failure(error)
            case .success(let rows):
                var composer: [String: Any]?
                for row in rows {
                    if let value = json(row["value"]), let found = composerReferences(value)?.first(where: { $0.string("composerId") == id }) {
                        composer = mergingReference(found, into: composer)
                    }
                }
                return .success(composer)
            }
        }
        return .success(nil)
    }

    private static func bubble(db: URL, id: String, header: [String: Any], index: Int, tables: Set<String>, maxBytes: Int,
                               inline cachedInline: InlineMessages? = nil) -> (object: [String: Any]?, bytes: Int64, failure: SQLite.ReadFailure?) {
        // Indexing and search must prefer the same current bubble. Migrated composers can retain a
        // stale inline conversation alongside the separate message records their headers now name.
        if let bubbleID = header.string("bubbleId")?.nonEmpty {
            for table in ["cursorDiskKV", "ItemTable"] where tables.contains(table) {
                switch SQLite.read(path: db.path, sql: "SELECT length(CAST(value AS BLOB)) AS bytes, CASE WHEN length(CAST(value AS BLOB)) <= CAST(? AS INTEGER) THEN value END AS value FROM \(table) WHERE key = ?", binds: [String(maxBytes), "bubbleId:\(id):\(bubbleID)"]) {
                case .failure(let error): return (nil, 0, error)
                case .success(let rows):
                    if let row = rows.first { return (object(row["value"]), Int64(row["bytes"] as? Int ?? 0), nil) }
                }
            }
        }
        // Without a separate bubble, fall back to the legacy body. Named headers must match by id:
        // a partial or reordered inline array cannot supply another message merely by position.
        let inline: InlineMessages?
        if let cachedInline { inline = cachedInline }
        else {
            switch storedComposer(db: db, id: id, tables: tables, maxBytes: maxBytes) {
            case .failure(let error): return (nil, 0, error)
            case .success(let value): inline = value.map(InlineMessages.init)
            }
        }
        if let inline {
            let value: [String: Any]?
            if let bubbleID = header.string("bubbleId")?.nonEmpty {
                value = inline.byID[bubbleID].map { inline.records[$0] }
            } else {
                value = inline.records.indices.contains(index) ? inline.records[index] : nil
            }
            if let value {
                let bytes = Int64((try? JSONSerialization.data(withJSONObject: value).count) ?? 0)
                return (bytes <= maxBytes ? value : nil, bytes, nil)
            }
        }
        return (nil, 0, nil)
    }

    private static func conversationHeaders(_ composer: [String: Any]) -> [[String: Any]] {
        if let headers = composer["fullConversationHeadersOnly"] as? [[String: Any]], !headers.isEmpty { return headers }
        if let headers = composer["inlineHeaders"] as? [[String: Any]], !headers.isEmpty { return headers }
        return inlineConversation(composer) ?? []
    }

    private static func inlineConversation(_ composer: [String: Any]) -> [[String: Any]]? {
        (composer["conversation"] as? [[String: Any]]) ?? (composer["fullConversation"] as? [[String: Any]])
    }

    /// The composers a workspace's legacy container lists, or nil when it is not a container this reader knows.
    /// Since Cursor moved the list to the composerHeaders table, `composer.composerData` keeps only
    /// `selectedComposerIds`, `lastFocusedComposerIds` and the two migration flags (3.20.10 writes exactly
    /// that, and reads a container without `allComposers` as an empty list). That is a readable store with
    /// nothing listed here, not a failure: calling it one froze every conversation of that workspace in the cache.
    private static func composerReferences(_ value: Any) -> [[String: Any]]? {
        if let object = value as? [String: Any] {
            if object["allComposers"] == nil, object["composers"] == nil { return [] }
            return (object["allComposers"] as? [[String: Any]]) ?? (object["composers"] as? [[String: Any]])
        }
        return value as? [[String: Any]]
    }

    private static func legacyReferenceRows(db: URL, maxBytes: Int) -> Result<[[String: Any]], SQLite.ReadFailure> {
        SQLite.read(path: db.path, sql: "SELECT CASE WHEN length(CAST(value AS BLOB)) <= CAST(? AS INTEGER) THEN value END AS value FROM ItemTable WHERE key IN ('composer.composerData', 'composer.composerHeaders') ORDER BY CASE key WHEN 'composer.composerData' THEN 0 ELSE 1 END", binds: [String(maxBytes)])
    }

    /// A newer header can update metadata without erasing the conversation kept by an older container.
    /// Use the same merge for indexing and search, in the explicit order returned above.
    private static func mergingReference(_ header: [String: Any], into previous: [String: Any]?) -> [String: Any] {
        var merged = previous ?? [:]
        for (key, value) in header where !(value is NSNull) { merged[key] = value }
        return merged
    }

    private static func json(_ raw: Any?) -> Any? {
        let data: Data
        if let value = raw as? Data { data = value }
        else if let value = raw as? String { data = Data(value.utf8) }
        else { return nil }
        guard data.count <= maximumJSONBytes else { return nil }
        guard !JSONC.nestsTooDeep(data) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private static func object(_ raw: Any?) -> [String: Any]? { json(raw) as? [String: Any] }

    /// Newer builds put header metadata in its own table. Bound the serialized value before SQLite
    /// returns it; optional columns introduced by a newer build do not prevent reading older headers.
    private static func headerRows(db: URL) -> Result<[[String: Any]], SQLite.ReadFailure> {
        let columns: Set<String>
        switch SQLite.read(path: db.path, sql: "SELECT name FROM pragma_table_info('composerHeaders')") {
        case .failure(let error): return .failure(error)
        case .success(let rows): columns = Set(rows.compactMap { $0["name"] as? String })
        }
        guard columns.contains("composerId"), columns.contains("value") else {
            return .failure(.cannotPrepare(code: SQLITE_ERROR, message: "missing required Cursor composer header columns"))
        }
        let optional = ["workspaceId", "createdAt", "lastUpdatedAt", "isArchived", "isSubagent"]
            .map { columns.contains($0) ? $0 : "NULL AS \($0)" }.joined(separator: ", ")
        return SQLite.read(path: db.path, sql: "SELECT composerId, \(optional), CASE WHEN length(CAST(value AS BLOB)) <= \(maximumJSONBytes) THEN value END AS value FROM composerHeaders")
    }

    /// A JSON boolean, or the 0/1 integer the composerHeaders table keeps in its `isSubagent` column. A
    /// column value arrives as a Swift `Int`, which `as? Bool` never matches.
    private static func flag(_ raw: Any?) -> Bool {
        if let value = raw as? Bool { return value }
        if let value = raw as? Int { return value != 0 }
        return false
    }

    static func date(_ raw: Any?) -> Date? {
        if let value = raw as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() {
            let number = value.doubleValue
            return Date(recordedSeconds: number > 100_000_000_000 ? number / 1_000 : number)
        }
        if let value = raw as? String { return AntigravitySummaries.date(value) }
        return nil
    }

    private static func projects(in folder: URL, expandWorkspaces: Bool = true) -> [URL] {
        guard let text = FS.readString(folder.appending(path: "workspace.json"), maxBytes: 1_000_000),
              let json = JSONL.object(Data(text.utf8)) else { return [] }
        if let uri = json.string("folder"), let url = fileURL(uri) { return [url] }
        guard let uri = json.string("workspace"), let workspace = fileURL(uri) else { return [] }
        // Before the welcome, name the file for the folder-access probe without opening it. Its own
        // folders are discovered only after that probe, when protected reads can no longer precede consent.
        guard expandWorkspaces else { return [workspace] }
        guard let text = FS.readString(workspace, maxBytes: 1_000_000),
              let data = JSONC.parse(Data(text.utf8)) as? [String: Any] else { return [] }
        return (data["folders"] as? [[String: Any]] ?? []).compactMap { entry in
            if let uri = entry.string("uri") { return fileURL(uri) }
            guard let path = entry.string("path")?.nonEmpty else { return nil }
            return path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL : workspace.deletingLastPathComponent().appending(path: path).standardizedFileURL
        }
    }

    private static func fileURL(_ uri: String) -> URL? {
        guard let url = URL(string: uri), url.isFileURL,
              url.host == nil || url.host == "" || url.host?.lowercased() == "localhost",
              url.path.hasPrefix("/") else { return nil }
        return url.standardizedFileURL
    }

    private static func revision(_ db: URL) -> String {
        [db, URL(fileURLWithPath: db.path + "-wal")].map { "\(FS.fileSize($0)):\(FS.modificationDate($0)?.timeIntervalSince1970 ?? 0)" }.joined(separator: "|")
    }
}
