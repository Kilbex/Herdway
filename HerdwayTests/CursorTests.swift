import Testing
import Foundation
import SQLite3
@testable import Herdway

@Suite(.sandboxedWrites)
struct CursorStoreTests {
    private let created: Int64 = 1_791_000_000_000

    private func database(_ root: URL, _ relative: String, rows: [String: Any], table: String = "cursorDiskKV") throws -> URL {
        let url = root.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS \(table) (key TEXT UNIQUE, value BLOB)", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        for (key, value) in rows {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO \(table) (key,value) VALUES (?,?)", -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, key, -1, transient)
            data.withUnsafeBytes { _ = sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
            let result = sqlite3_step(statement)
            sqlite3_finalize(statement)
            guard result == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
        return url
    }

    private func composer(_ id: String = "c1", updated: Int64? = nil) -> [String: Any] {
        ["composerId": id, "name": "Repair parser", "createdAt": created, "lastUpdatedAt": updated ?? created + 5_000,
         "modelConfig": ["modelName": "test-model"],
         "fullConversationHeadersOnly": [["bubbleId": "b1", "type": 1], ["bubbleId": "b2", "type": 2]]]
    }

    private func rows(_ id: String = "c1", updated: Int64? = nil) -> [String: Any] {
        ["composerData:\(id)": composer(id, updated: updated),
         "bubbleId:\(id):b1": ["bubbleId": "b1", "type": 1, "text": "Please repair the parser", "createdAt": "2026-10-03T12:00:00.000Z"],
         "bubbleId:\(id):b2": ["bubbleId": "b2", "type": 2, "text": "The parser now accepts comments", "createdAt": "2026-10-03T12:00:01.000Z",
                              "thinking": ["text": "private thought"], "tokenCount": ["inputTokens": 800, "outputTokens": 40]]]
    }

    @Test func desktopMetadataMapsTheWorkspaceAndDoesNotInventUsage() throws {
        let root = TestSandbox.tempDirectory("cursor-metadata")
        let db = try database(root, "globalStorage/state.vscdb", rows: rows())
        let folder = root.appending(path: "workspaceStorage/ws")
        _ = try database(root, "workspaceStorage/ws/state.vscdb", rows: ["composer.composerData": ["allComposers": [["composerId": "c1", "createdAt": created]]]], table: "ItemTable")
        try Data(#"{"folder":"file:///work/space%20name"}"#.utf8).write(to: folder.appending(path: "workspace.json"))
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast)
        let record = try #require(read.records.first)
        #expect(read.records.count == 1 && read.failedSources.isEmpty && !read.depth.listingIncomplete)
        #expect(record.projectPath == "/work/space name" && record.title == "Repair parser")
        #expect(record.firstPrompt == "Please repair the parser")
        #expect(record.models == ["test-model"] && record.userMessages == 1 && record.turns == 1)
        #expect(record.usageAvailability == .absent && record.usage.total == 0 && record.costEstimate == nil)
        #expect(record.firstTurnContextTokens == nil && record.lastContextTokens == nil && record.contextWindow == nil && record.resumeCommand == nil)
        #expect(CursorSessions.source(from: record.transcriptPath)?.db == db)
        #expect(record.searchRevision != nil && record.transcriptBytes == 0)
        #expect(CursorSessions.projectDirectories(root: root).map(\.path) == ["/work/space name"])
        #expect(record.startedAt == Date(timeIntervalSince1970: Double(created) / 1_000))
    }

    @Test func messagesReadSpeechOnlyAndToolsHaveTheirOwnSpeakers() throws {
        let root = TestSandbox.tempDirectory("cursor-messages")
        var values = rows()
        var reply = try #require(values["bubbleId:c1:b2"] as? [String: Any])
        reply["toolFormerData"] = ["name": "read_file", "params": "{\"path\":\"parser.swift\"}", "result": "file content"]
        values["bubbleId:c1:b2"] = reply
        let db = try database(root, "globalStorage/state.vscdb", rows: values)
        let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1")).get()
        #expect(transcript.messages.map(\.speaker) == [.you, .agent, .toolCall("read_file"), .toolOutput("read_file")])
        #expect(transcript.messages.map(\.index) == [1, 4, 5, 6])
        #expect(!transcript.messages.contains { $0.text.contains("private thought") })
        #expect(transcript.messages.first?.at != nil && transcript.bytesRead > 0 && transcript.skipped == 0)
        let cancelled = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1"), isCancelled: { true }).get()
        #expect(cancelled.messages.isEmpty && cancelled.bytesRead == 0 && cancelled.skipped == 2)
    }

    @Test func missingMalformedAndTooLargeMessagesMakeTheReadIncomplete() throws {
        let root = TestSandbox.tempDirectory("cursor-bounds")
        var values = rows()
        values.removeValue(forKey: "bubbleId:c1:b1")
        values["bubbleId:c1:b2"] = ["type": 2, "text": String(repeating: "x", count: 2_000)]
        let db = try database(root, "globalStorage/state.vscdb", rows: values)
        // The composer itself fits this cap, while the assistant message does not. Bind affinity must
        // not turn `length(value) <= a text parameter` into an unconditional true comparison.
        let result = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1"), maxMessageBytes: 1_000).get()
        #expect(result.messages.isEmpty && result.skipped == 2 && result.bytesRead == 0)
        let deleted = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "deleted")).get()
        #expect(deleted.messages.isEmpty && deleted.skipped > 0)
    }

    @Test func duplicateComposersChooseTheLatestStoreAndCutoffCountsOnce() throws {
        let root = TestSandbox.tempDirectory("cursor-duplicates")
        _ = try database(root, "globalStorage/state.vscdb", rows: rows())
        let latest = try database(root, "workspaceStorage/ws/state.vscdb", rows: rows(updated: created + 10_000))
        let read = CursorSessions.sessions(root: root, cutoff: Date(timeIntervalSince1970: Double(created + 20_000) / 1_000))
        #expect(read.records.isEmpty && read.depth.outsideWindow == 1)
        let all = CursorSessions.sessions(root: root, cutoff: .distantPast)
        #expect(all.records.count == 1)
        #expect(CursorSessions.source(from: try #require(all.records.first).transcriptPath)?.db == latest)
    }

    @Test func deletingTheBackingComposerDoesNotResurrectItFromOtherBubbles() throws {
        let root = TestSandbox.tempDirectory("cursor-deletion")
        var values = rows()
        values.removeValue(forKey: "composerData:c1")
        _ = try database(root, "globalStorage/state.vscdb", rows: values)
        _ = try database(root, "workspaceStorage/ws/state.vscdb", rows: ["composer.composerData": ["allComposers": []]], table: "ItemTable")
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast)
        #expect(read.records.isEmpty && read.failedSources.isEmpty)
    }

    @Test func oneWorkspaceIndexDoesNotHideAnotherGlobalConversation() throws {
        let root = TestSandbox.tempDirectory("cursor-independent-index")
        var values = rows()
        values.merge(rows("c2")) { _, b in b }
        _ = try database(root, "globalStorage/state.vscdb", rows: values)
        _ = try database(root, "workspaceStorage/ws/state.vscdb", rows: ["composer.composerData": ["allComposers": [["composerId": "c1", "createdAt": created]]]], table: "ItemTable")
        #expect(CursorSessions.sessions(root: root, cutoff: .distantPast).records.count == 2)
    }

    @Test func inlineLegacyConversationsAndMetadataOnlyTitlesRemainReadable() throws {
        let root = TestSandbox.tempDirectory("cursor-inline")
        let inline: [String: Any] = ["composerId": "old", "name": "Legacy conversation", "createdAt": created,
                                     "fullConversation": [["type": 1, "text": "inline prompt"], ["type": 2, "text": "inline reply"]]]
        let metadata: [String: Any] = ["composerId": "title-only", "name": "Older title", "createdAt": created]
        let db = try database(root, "workspaceStorage/ws/state.vscdb", rows: ["composer.composerData": ["allComposers": [inline, metadata]]], table: "ItemTable")
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast)
        #expect(read.records.count == 2)
        let legacy = try #require(read.records.first { $0.sessionId == "old" })
        #expect(legacy.firstPrompt == "inline prompt" && legacy.userMessages == 1)
        let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "old")).get()
        #expect(transcript.messages.map(\.text) == ["inline prompt", "inline reply"])
    }

    @Test func everyIndexedLegacyContainerAlsoSuppliesItsFirstPromptAndSearchableSpeech() throws {
        let inline: [String: Any] = ["composerId": "old", "name": "Legacy conversation", "createdAt": created,
                                     "conversation": [["type": 1, "text": "inline prompt"], ["type": 2, "text": "inline reply"]]]
        let containers: [Any] = [["allComposers": [inline]], ["composers": [inline]], [inline]]
        for key in ["composer.composerData", "composer.composerHeaders"] {
            for container in containers {
                let root = TestSandbox.tempDirectory("cursor-legacy-containers")
                let db = try database(root, "workspaceStorage/ws/state.vscdb", rows: [key: container], table: "ItemTable")
                let record = try #require(CursorSessions.sessions(root: root, cutoff: .distantPast).records.first)
                #expect(record.firstPrompt == "inline prompt")
                #expect(record.userMessages == 1)
                let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "old")).get()
                #expect(transcript.messages.map(\.text) == ["inline prompt", "inline reply"])
                #expect(transcript.skipped == 0)
            }
        }
    }

    @Test func migratedDatabasesUseTheSameComposerCopyForIndexingAndSearch() throws {
        let root = TestSandbox.tempDirectory("cursor-migrated-duplicates")
        let db = try database(root, "globalStorage/state.vscdb", rows: rows())
        var legacy: [String: Any] = composer(updated: created - 10_000)
        legacy["name"] = "Stale legacy title"
        legacy["fullConversationHeadersOnly"] = [["bubbleId": "legacy", "type": 1]]
        _ = try database(root, "globalStorage/state.vscdb", rows: [
            "composerData:c1": legacy,
            "bubbleId:c1:legacy": ["type": 1, "text": "Stale legacy prompt"]
        ], table: "ItemTable")
        let record = try #require(CursorSessions.sessions(root: root, cutoff: .distantPast).records.first)
        #expect(record.title == "Repair parser")
        #expect(record.firstPrompt == "Please repair the parser")
        #expect(record.endedAt == Date(timeIntervalSince1970: Double(created + 5_000) / 1_000))
        let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1")).get()
        #expect(transcript.messages.map(\.text) == ["Please repair the parser", "The parser now accepts comments"])
    }

    @Test func legacyConversationBodiesSurviveASeparateHeaderListing() throws {
        let root = TestSandbox.tempDirectory("cursor-legacy-with-headers")
        let inline: [String: Any] = ["composerId": "old", "name": "Legacy conversation", "createdAt": created,
                                    "conversation": [["type": 1, "text": "Keep this prompt"], ["type": 2, "text": "Keep this reply"]]]
        let header: [String: Any] = ["composerId": "old", "name": "Legacy conversation", "createdAt": created]
        let db = try database(root, "workspaceStorage/ws/state.vscdb", rows: [
            "composer.composerData": ["allComposers": [inline]],
            "composer.composerHeaders": ["allComposers": [header]]
        ], table: "ItemTable")
        let record = try #require(CursorSessions.sessions(root: root, cutoff: .distantPast).records.first)
        #expect(record.firstPrompt == "Keep this prompt")
        #expect(record.userMessages == 1 && record.turns == 1)
        let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "old")).get()
        #expect(transcript.messages.map(\.text) == ["Keep this prompt", "Keep this reply"])
    }

    @Test(arguments: [#"{"allComposers":"unsupported format"}"#,
                      #"{"allComposers":[{"name":"Missing composer ID"}]}"#,
                      #"{"allComposers":[null]}"#])
    func unsupportedMetadataContainersAreReportedAsUnreadable(_ text: String) throws {
        let root = TestSandbox.tempDirectory("cursor-unsupported-metadata")
        let value = try JSONSerialization.jsonObject(with: Data(text.utf8))
        let db = try database(root, "workspaceStorage/ws/state.vscdb", rows: [
            "composer.composerData": value
        ], table: "ItemTable")
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast)
        #expect(read.records.isEmpty)
        #expect(read.failedSources == [db.path])
        #expect(read.depth.degraded != nil)
    }

    @Test func separateBubblesTakePrecedenceOverStaleInlineMessages() throws {
        let root = TestSandbox.tempDirectory("cursor-stale-inline-messages")
        var values = rows()
        var metadata = composer()
        metadata["conversation"] = [["bubbleId": "b2", "type": 2, "text": "Stale inline reply"]]
        values["composerData:c1"] = metadata
        let db = try database(root, "globalStorage/state.vscdb", rows: values)
        let record = try #require(CursorSessions.sessions(root: root, cutoff: .distantPast).records.first)
        #expect(record.firstPrompt == "Please repair the parser")
        let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1")).get()
        #expect(transcript.messages.map(\.speaker) == [.you, .agent])
        #expect(transcript.messages.map(\.text) == ["Please repair the parser", "The parser now accepts comments"])
    }

    @Test func inlineFallbackMatchesNamedHeadersInsteadOfArrayPositions() throws {
        let root = TestSandbox.tempDirectory("cursor-reordered-inline-messages")
        var metadata = composer()
        metadata["fullConversationHeadersOnly"] = [["bubbleId": "b1", "type": 1], ["bubbleId": "b2", "type": 2], ["bubbleId": "missing", "type": 1]]
        metadata["conversation"] = [["bubbleId": "b2", "type": 2, "text": "Inline reply"],
                                    ["bubbleId": "b1", "type": 1, "text": "Inline prompt"]]
        let db = try database(root, "globalStorage/state.vscdb", rows: ["composerData:c1": metadata])
        let record = try #require(CursorSessions.sessions(root: root, cutoff: .distantPast).records.first)
        #expect(record.firstPrompt == "Inline prompt")
        let transcript = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1")).get()
        #expect(transcript.messages.map(\.text) == ["Inline prompt", "Inline reply"])
        #expect(transcript.messages.map(\.speaker) == [.you, .agent])
        #expect(transcript.skipped == 1)
    }

    @Test func aFailedDatabaseIsReportedByItsOwnPath() throws {
        let root = TestSandbox.tempDirectory("cursor-refusal")
        let good = try database(root, "workspaceStorage/good/state.vscdb", rows: rows())
        let bad = root.appending(path: "workspaceStorage/bad/state.vscdb")
        try FileManager.default.createDirectory(at: bad.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not sqlite".utf8).write(to: bad)
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast)
        #expect(read.records.count == 1 && read.failedSources == [bad.path] && read.depth.degraded != nil)
        #expect(CursorSessions.source(from: try #require(read.records.first).transcriptPath)?.db == good)
    }

    @Test func virtualSourceIDsRoundTripReservedCharacters() {
        let db = URL(fileURLWithPath: "/tmp/project:with percent%/state.vscdb")
        let path = CursorSessions.sourcePath(db: db, id: "chat:with/percent% and 中文")
        #expect(CursorSessions.source(from: path)?.db == db)
        #expect(CursorSessions.source(from: path)?.id == "chat:with/percent% and 中文")
        #expect(CursorSessions.source(from: "db:cursor:chat:relative.db") == nil)
        #expect(CursorSessions.source(from: "db:cursor:%ZZ:/tmp/db") == nil)
    }

    @Test func folderAccessPreflightNamesWorkspaceFilesWithoutOpeningThem() throws {
        let root = TestSandbox.tempDirectory("cursor-workspace-preflight")
        let folder = root.appending(path: "workspaceStorage/ws")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let workspace = root.appending(path: "not-yet-readable.code-workspace")
        let metadata = try JSONSerialization.data(withJSONObject: ["workspace": workspace.absoluteString])
        try metadata.write(to: folder.appending(path: "workspace.json"))
        // The referenced file is absent: preflight can name its protected root without reading it.
        #expect(CursorSessions.projectDirectories(root: root, expandWorkspaces: false) == [workspace])
        #expect(CursorSessions.projectDirectories(root: root).isEmpty)
    }

    /// The composerHeaders table as Cursor 3.20.10 creates it and fills it (`N4t` in its workbench): typed
    /// columns beside the header's own JSON, a 0/1 integer for `isSubagent`, and no `lastUpdatedAt` for a
    /// conversation that has only been created.
    private func headerTable(_ db: URL, rows: [(id: String, workspace: String, subagent: Bool, value: [String: Any])]) throws {
        var connection: OpaquePointer?
        guard sqlite3_open(db.path, &connection) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_close(connection) }
        let schema = "CREATE TABLE IF NOT EXISTS composerHeaders (composerId TEXT PRIMARY KEY, workspaceId TEXT, createdAt INTEGER, lastUpdatedAt INTEGER, isArchived INTEGER, isSubagent INTEGER, recency INTEGER, checkpointAt INTEGER, subagentTypeName TEXT, value TEXT)"
        guard sqlite3_exec(connection, schema, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(connection, "INSERT OR REPLACE INTO composerHeaders (composerId, workspaceId, createdAt, isArchived, isSubagent, recency, subagentTypeName, value) VALUES (?,?,?,0,?,?,'',?)", -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
            defer { sqlite3_finalize(statement) }
            let value = String(decoding: try JSONSerialization.data(withJSONObject: row.value, options: [.sortedKeys]), as: UTF8.self)
            sqlite3_bind_text(statement, 1, row.id, -1, transient)
            sqlite3_bind_text(statement, 2, row.workspace, -1, transient)
            sqlite3_bind_int64(statement, 3, created)
            sqlite3_bind_int64(statement, 4, row.subagent ? 1 : 0)
            sqlite3_bind_int64(statement, 5, created)
            sqlite3_bind_text(statement, 6, value, -1, transient)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// What 3.20.10 leaves under `composer.composerData` once the list has moved to the header table.
    private let migratedContainer: [String: Any] = ["selectedComposerIds": ["c1"], "lastFocusedComposerIds": ["c1"],
                                                    "hasMigratedComposerData": true, "hasMigratedMultipleComposers": true]

    @Test func aWorkspaceWhoseListMovedToTheHeaderTableIsAReadableStore() throws {
        let root = TestSandbox.tempDirectory("cursor-migrated-container")
        let global = try database(root, "globalStorage/state.vscdb", rows: rows())
        try headerTable(global, rows: [(id: "c1", workspace: "ws", subagent: false,
                                        value: ["type": "head", "composerId": "c1", "createdAt": created, "workspaceIdentifier": ["id": "ws"]])])
        let workspace = try database(root, "workspaceStorage/ws/state.vscdb", rows: ["composer.composerData": migratedContainer], table: "ItemTable")
        try Data(#"{"folder":"file:///work/app"}"#.utf8).write(to: root.appending(path: "workspaceStorage/ws/workspace.json"))
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast)
        #expect(read.failedSources.isEmpty)
        #expect(read.depth.degraded == nil)
        let record = try #require(read.records.first)
        #expect(read.records.count == 1 && record.projectPath == "/work/app" && record.title == "Repair parser")
        #expect(record.sourceStorePaths == [global.path, workspace.path].sorted())
        // The same container is no conversation list for search either, and is not an error there.
        let transcript = try CursorSessions.messages(path: record.transcriptPath).get()
        #expect(transcript.messages.count == 2 && transcript.skipped == 0)
    }

    @Test func theHeaderTablesIntegerColumnMarksASpawnedRun() throws {
        let root = TestSandbox.tempDirectory("cursor-header-subagent")
        var values = rows("task-1")
        values.merge(rows("c1")) { first, _ in first }
        let global = try database(root, "globalStorage/state.vscdb", rows: values)
        // Cursor's own rule (`Lff`): a composer whose id starts `task-` is a subagent, and only the column says so.
        try headerTable(global, rows: [
            (id: "task-1", workspace: "ws", subagent: true, value: ["type": "head", "composerId": "task-1", "createdAt": created]),
            (id: "c1", workspace: "ws", subagent: false, value: ["type": "head", "composerId": "c1", "createdAt": created])
        ])
        let records = CursorSessions.sessions(root: root, cutoff: .distantPast).records
        #expect(records.first { $0.sessionId == "task-1" }?.isSubagent == true)
        #expect(records.first { $0.sessionId == "c1" }?.isSubagent == false)
    }
}
