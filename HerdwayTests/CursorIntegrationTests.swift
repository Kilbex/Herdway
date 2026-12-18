import Testing
import Foundation
import SQLite3
@testable import Herdway

/// Cursor's real SQLite tables, rooted alongside absent stores for every other agent. The indexer never
/// reaches the test host's home, and its persistent cache stays in this fixture's own sandbox directory.
private struct CursorIntegrationHome {
    let root = TestSandbox.tempDirectory("cursor-integration")
    var user: URL { root.appending(path: "Cursor/User") }
    var global: URL { user.appending(path: "globalStorage/state.vscdb") }
    var cache: URL { root.appending(path: "cache") }

    func indexer() -> SessionIndexer {
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        return TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: root.appending(path: "absent-claude/projects"),
                       codexHome: root.appending(path: "absent-codex"),
                       antigravityRoots: [root.appending(path: "absent-antigravity")],
                       openCodeDatabase: root.appending(path: "absent-opencode.db"),
                       copilotDatabase: root.appending(path: "absent-copilot.db"),
                       cursorUserDirectory: user, audit: .off)
    }

    static func composer(_ id: String, title: String, at: Date, conversation: [[String: Any]]? = nil) -> [String: Any] {
        var value: [String: Any] = ["composerId": id, "name": title,
                                    "createdAt": Int64(at.timeIntervalSince1970 * 1_000),
                                    "lastUpdatedAt": Int64(at.addingTimeInterval(60).timeIntervalSince1970 * 1_000),
                                    "modelConfig": ["modelName": "claude-sonnet-4.6"]]
        if let conversation { value["conversation"] = conversation }
        return value
    }

    static func message(_ id: String, type: Int, text: String, at: Date, extras: [String: Any] = [:]) -> [String: Any] {
        var value: [String: Any] = ["bubbleId": id, "type": type, "text": text,
                                    "createdAt": ISO8601DateFormatter().string(from: at)]
        for (key, extra) in extras { value[key] = extra }
        return value
    }

    @discardableResult
    func workspace(_ id: String, project: String, composers: [[String: Any]]) throws -> URL {
        let folder = user.appending(path: "workspaceStorage/\(id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let metadata = try JSONSerialization.data(withJSONObject: ["folder": URL(fileURLWithPath: project).absoluteString])
        try metadata.write(to: folder.appending(path: "workspace.json"))
        let db = folder.appending(path: "state.vscdb")
        try put(["allComposers": composers], key: "composer.composerData", table: "ItemTable", db: db)
        return db
    }

    func diskComposer(_ composer: [String: Any], messages: [[String: Any]]) throws {
        let id = try #require(composer["composerId"] as? String)
        var payload = composer
        payload["fullConversationHeadersOnly"] = messages.map { message in
            ["bubbleId": message["bubbleId"] ?? "", "type": message["type"] ?? 0]
        }
        try put(payload, key: "composerData:\(id)", table: "cursorDiskKV", db: global)
        for message in messages {
            let bubbleId = try #require(message["bubbleId"] as? String)
            try put(message, key: "bubbleId:\(id):\(bubbleId)", table: "cursorDiskKV", db: global)
        }
    }

    /// Use BLOB values like Cursor, with bound parameters so names and message text can contain quotes,
    /// colons and Unicode without changing the SQL that builds the fixture.
    func put(_ value: [String: Any], key: String, table: String, db: URL) throws {
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        var connection: OpaquePointer?
        try #require(sqlite3_open_v2(db.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        try #require(sqlite3_exec(connection, "CREATE TABLE IF NOT EXISTS \(table) (key TEXT PRIMARY KEY, value BLOB);", nil, nil, nil) == SQLITE_OK)
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(connection, "INSERT OR REPLACE INTO \(table) (key, value) VALUES (?, ?);", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let boundKey = key.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
        try #require(boundKey == SQLITE_OK)
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        let boundValue = data.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
        try #require(boundValue == SQLITE_OK)
        try #require(sqlite3_step(statement) == SQLITE_DONE)
    }

    func removeDiskComposer(_ id: String) throws {
        var connection: OpaquePointer?
        try #require(sqlite3_open_v2(global.path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        var statement: OpaquePointer?
        try #require(sqlite3_prepare_v2(connection, "DELETE FROM cursorDiskKV WHERE key = ? OR substr(key, 1, length(?)) = ?;", -1, &statement, nil) == SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, key) in ["composerData:\(id)", "bubbleId:\(id):", "bubbleId:\(id):"].enumerated() {
            let boundKey = key.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, transient) }
            try #require(boundKey == SQLITE_OK)
        }
        try #require(sqlite3_step(statement) == SQLITE_DONE)
    }
}

@Suite(.sandboxedWrites)
struct CursorIntegrationTests {
    @Test func anUnsupportedMetadataShapeKeepsCachedHistoryUntilAReadableRescan() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let composer = CursorIntegrationHome.composer("held", title: "Keep this conversation", at: at)
        let db = try home.workspace("workspace", project: "/work/project", composers: [composer])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(first.index.sessions.count == 1)

        try home.put(["allComposers": "unsupported format"], key: "composer.composerData", table: "ItemTable", db: db)
        let second = await indexer.pass(previous: first.index, historyDays: 1, progress: { _ in })
        #expect(second.index.sessions.map(\.id) == first.index.sessions.map(\.id))
        #expect(second.index.coverage[.cursor]?.storeUnreadable == true)
        #expect(second.index.coverage[.cursor]?.note?.contains("stale") == true)

        try home.workspace("workspace", project: "/work/project", composers: [])
        let third = await indexer.pass(previous: second.index, historyDays: 1, progress: { _ in })
        #expect(third.index.sessions.isEmpty)
        #expect(third.index.coverage[.cursor]?.storeUnreadable == false)
    }

    /// Cursor 3.20.10 keeps a workspace's conversation list in the global composerHeaders table and leaves only
    /// the selection under `composer.composerData`. Read as a failure, that container made the workspace's
    /// database "unreadable" on every scan, so its conversations were held at their first indexed state.
    @Test func aConversationInAMigratedWorkspaceIsRefreshedByTheNextPass() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-3_600)
        let folder = home.user.appending(path: "workspaceStorage/ws")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["folder": URL(fileURLWithPath: "/work/app").absoluteString]).write(to: folder.appending(path: "workspace.json"))
        try home.put(["selectedComposerIds": ["live"], "lastFocusedComposerIds": ["live"], "hasMigratedComposerData": true, "hasMigratedMultipleComposers": true],
                     key: "composer.composerData", table: "ItemTable", db: folder.appending(path: "state.vscdb"))
        var composer = CursorIntegrationHome.composer("live", title: "First title", at: at)
        composer["workspaceIdentifier"] = ["id": "ws"]
        try home.diskComposer(composer, messages: [CursorIntegrationHome.message("u1", type: 1, text: "Start the work", at: at)])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(first.index.sessions.map(\.title) == ["First title"])
        #expect(first.index.sessions.first?.projectPath == "/work/app")
        #expect(first.index.coverage[.cursor]?.storeUnreadable == false)
        #expect(first.index.coverage[.cursor]?.note?.contains("could not be read") == false)

        var later = CursorIntegrationHome.composer("live", title: "Renamed by Cursor", at: at.addingTimeInterval(600))
        later["workspaceIdentifier"] = ["id": "ws"]
        try home.diskComposer(later, messages: [
            CursorIntegrationHome.message("u1", type: 1, text: "Start the work", at: at),
            CursorIntegrationHome.message("a1", type: 2, text: "Done", at: at.addingTimeInterval(30)),
            CursorIntegrationHome.message("u2", type: 1, text: "One more thing", at: at.addingTimeInterval(600))
        ])
        let second = await indexer.pass(previous: first.index, historyDays: 7, progress: { _ in })
        #expect(second.index.sessions.map(\.title) == ["Renamed by Cursor"])
        #expect(second.index.sessions.first?.turns == 2)
        #expect(second.index.coverage[.cursor]?.storeUnreadable == false)
    }

    @Test func indexPassesRefreshChangedConversationsAddNewOnesAndRemoveDeletedOnes() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-3_600)
        let active = CursorIntegrationHome.composer("active:会話%1", title: "Initial title", at: at)
        let removed = CursorIntegrationHome.composer("deleted", title: "Deleted conversation", at: at)
        try home.workspace("workspace", project: "/work/用户:app", composers: [active, removed])
        try home.diskComposer(active, messages: [
            CursorIntegrationHome.message("u1", type: 1, text: "Please revise the café page", at: at),
            CursorIntegrationHome.message("a1", type: 2, text: "The first reply", at: at.addingTimeInterval(10))
        ])
        try home.diskComposer(removed, messages: [
            CursorIntegrationHome.message("u2", type: 1, text: "A conversation to remove", at: at)
        ])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 7, progress: { _ in })
        #expect(first.index.sessions.count == 2)
        #expect(first.index.sessions.allSatisfy { $0.agent == .cursor })
        let original = try #require(first.index.sessions.first { $0.title == "Initial title" })
        #expect(original.projectPath == "/work/用户:app")
        #expect(original.firstPrompt == "Please revise the café page")
        #expect(original.usageTotalText == "not recorded")
        #expect(!original.effectiveUsageAvailability.hasAny)
        #expect(original.costEstimate == nil)
        #expect(original.resumeCommand == nil)
        #expect(first.index.coverage[.cursor]?.filesIndexed == 2)
        #expect(first.index.coverage[.cursor]?.storeUnreadable == false)

        let revised = CursorIntegrationHome.composer("active:会話%1", title: "Revised title", at: at.addingTimeInterval(60))
        let added = CursorIntegrationHome.composer("added", title: "New conversation", at: at)
        try home.workspace("workspace", project: "/work/用户:app", composers: [revised, added])
        try home.diskComposer(revised, messages: [
            CursorIntegrationHome.message("u1", type: 1, text: "Please revise the café page", at: at),
            CursorIntegrationHome.message("a1", type: 2, text: "The updated reply", at: at.addingTimeInterval(90))
        ])
        try home.diskComposer(added, messages: [
            CursorIntegrationHome.message("u3", type: 1, text: "A newly recorded prompt", at: at)
        ])
        try home.removeDiskComposer("deleted")
        let second = await indexer.pass(previous: first.index, historyDays: 7, progress: { _ in })
        #expect(second.index.sessions.count == 2)
        #expect(Set(second.index.sessions.map(\.title)) == ["Revised title", "New conversation"])
        let fresh = try #require(second.index.sessions.first { $0.title == "Revised title" })
        #expect(fresh.id == original.id)
        #expect(fresh.transcriptPath == original.transcriptPath)
        #expect(fresh.endedAt != original.endedAt)
        #expect(second.index.coverage[.cursor]?.filesIndexed == 2)
        #expect(second.index.fileFingerprints.count == 2)
        let restored = try #require(SessionIndexer.adoptableCache(Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName))))
        #expect(Set(restored.sessions.map(\.title)) == ["Revised title", "New conversation"])
    }

    @Test func anUnreadableWorkspacePreservesOnlyItsOwnCachedConversations() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let held = CursorIntegrationHome.composer("held", title: "Last readable record", at: at)
        let deleted = CursorIntegrationHome.composer("deleted", title: "Readable workspace record", at: at)
        let blockedDB = try home.workspace("blocked", project: "/work/blocked", composers: [held])
        try home.workspace("readable", project: "/work/readable", composers: [deleted])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(first.index.sessions.count == 2)
        let previous = try #require(first.index.sessions.first { $0.title == "Last readable record" })

        try Data("this is not a SQLite database".utf8).write(to: blockedDB)
        try home.workspace("readable", project: "/work/readable", composers: [])
        let second = await indexer.pass(previous: first.index, historyDays: 1, progress: { _ in })
        #expect(second.index.sessions.count == 1)
        #expect(second.index.sessions.first?.id == previous.id)
        #expect(second.index.sessions.first?.title == "Last readable record")
        #expect(second.index.coverage[.cursor]?.storeUnreadable == true)
        #expect(second.index.coverage[.cursor]?.note?.contains("stale") == true)
        #expect(second.detail.contains("Cursor's own index could not be read"))

        // A successful empty rescan proves the held row was provisional, rather than permanently restored.
        try FileManager.default.removeItem(at: blockedDB)
        try home.workspace("blocked", project: "/work/blocked", composers: [])
        GuardedIO.state.beginScan()
        let recovered = await indexer.pass(previous: second.index, historyDays: 1, progress: { _ in })
        #expect(recovered.index.sessions.isEmpty)
        #expect(recovered.index.coverage[.cursor]?.storeUnreadable == false)
    }

    @Test func unreadableWorkspaceReferencesPreserveItsGlobalBackedConversationWithoutKeepingReadableDeletions() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let held = CursorIntegrationHome.composer("global-held", title: "Global record for blocked workspace", at: at)
        let deleted = CursorIntegrationHome.composer("global-deleted", title: "Global record for readable workspace", at: at)
        let blockedDB = try home.workspace("blocked", project: "/work/blocked", composers: [held])
        try home.workspace("readable", project: "/work/readable", composers: [deleted])
        try home.diskComposer(held, messages: [
            CursorIntegrationHome.message("u-held", type: 1, text: "Keep my last readable conversation", at: at)
        ])
        try home.diskComposer(deleted, messages: [
            CursorIntegrationHome.message("u-deleted", type: 1, text: "Remove my readable deleted conversation", at: at)
        ])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(first.index.sessions.count == 2)
        let previous = try #require(first.index.sessions.first { $0.title == "Global record for blocked workspace" })
        #expect(CursorSessions.source(from: previous.transcriptPath)?.db.path == home.global.path)
        #expect(previous.projectPath == "/work/blocked")

        try Data("this is not a SQLite database".utf8).write(to: blockedDB)
        try home.workspace("readable", project: "/work/readable", composers: [])
        try home.removeDiskComposer("global-deleted")
        let second = await indexer.pass(previous: first.index, historyDays: 1, progress: { _ in })
        #expect(second.index.sessions.count == 1)
        #expect(second.index.sessions.first?.id == previous.id)
        #expect(second.index.sessions.first?.projectPath == "/work/blocked")
        #expect(second.index.coverage[.cursor]?.storeUnreadable == true)
        #expect(second.index.coverage[.cursor]?.note?.contains("stale") == true)
    }

    @Test func anUnreadableGlobalStoreKeepsTheLastSpeechAndSourceRatherThanReplacingItWithWorkspaceMetadata() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let composer = CursorIntegrationHome.composer("global-refusal", title: "Last complete conversation", at: at)
        try home.workspace("workspace", project: "/work/global-refusal", composers: [composer])
        try home.diskComposer(composer, messages: [
            CursorIntegrationHome.message("u", type: 1, text: "Preserve the recorded first prompt", at: at)
        ])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        let previous = try #require(first.index.sessions.first)
        #expect(previous.firstPrompt == "Preserve the recorded first prompt")
        #expect(CursorSessions.source(from: previous.transcriptPath)?.db.path == home.global.path)

        try Data("this is not a SQLite database".utf8).write(to: home.global)
        let second = await indexer.pass(previous: first.index, historyDays: 1, progress: { _ in })
        let kept = try #require(second.index.sessions.first)
        #expect(second.index.sessions.count == 1)
        #expect(kept.id == previous.id)
        #expect(kept.transcriptPath == previous.transcriptPath)
        #expect(kept.firstPrompt == previous.firstPrompt)
        #expect(kept.models == previous.models)
        #expect(kept.projectPath == previous.projectPath)
        #expect(second.index.coverage[.cursor]?.storeUnreadable == true)
        #expect(second.index.coverage[.cursor]?.note?.contains("stale") == true)
    }

    @Test func searchReadsPromptsAndRepliesOnDemandWithoutThinkingSystemOrContextText() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let composer = CursorIntegrationHome.composer("search:会話", title: "Searchable conversation", at: at)
        try home.workspace("workspace", project: "/work/search", composers: [composer])
        try home.diskComposer(composer, messages: [
            CursorIntegrationHome.message("u", type: 1, text: "Find the café passage in my request", at: at,
                                           extras: ["context": ["text": "context-secret"]]),
            CursorIntegrationHome.message("a", type: 2, text: "The CAFÉ passage is in my reply", at: at.addingTimeInterval(10),
                                           extras: ["thinking": ["text": "thinking-secret"], "systemPrompt": "system-secret"]),
            CursorIntegrationHome.message("s", type: 3, text: "system-secret context-secret thinking-secret", at: at)
        ])
        let indexed = await home.indexer().pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        let record = try #require(indexed.index.sessions.first)
        let query = try #require(TranscriptSearch.Query("café passage"))
        guard case .searched(let found) = TranscriptSearch.search(path: record.transcriptPath, agent: .cursor, query: query) else {
            Issue.record("Cursor's database-backed conversation was not searched")
            return
        }
        #expect(found.total == 2)
        #expect(found.passages.map(\.speaker) == [.you, .agent])
        #expect(found.passages.allSatisfy { $0.at != nil })
        #expect(found.bytesRead > 0)
        for text in ["thinking-secret", "system-secret", "context-secret"] {
            for includeTools in [false, true] {
                let hidden = try #require(TranscriptSearch.Query(text, includeTools: includeTools))
                guard case .searched(let result) = TranscriptSearch.search(path: record.transcriptPath, agent: .cursor, query: hidden) else {
                    Issue.record("Cursor conversation could not be searched for \(text)")
                    continue
                }
                #expect(result.total == 0)
                #expect(result.passages.isEmpty)
            }
        }

        // The same indexed record sees later speech: searching does not copy text into the session cache.
        try home.put(CursorIntegrationHome.message("a", type: 2, text: "A later on-demand answer", at: at.addingTimeInterval(20)),
                     key: "bubbleId:search:会話:a", table: "cursorDiskKV", db: home.global)
        let later = try #require(TranscriptSearch.Query("on-demand answer"))
        guard case .searched(let refreshed) = TranscriptSearch.search(path: record.transcriptPath, agent: .cursor, query: later) else {
            Issue.record("The later Cursor reply could not be searched")
            return
        }
        #expect(refreshed.total == 1)
        #expect(refreshed.passages.first?.speaker == .agent)
    }

    @Test func databaseSourcePathsKeepStoreAndConversationIdentityForFinder() throws {
        let root = TestSandbox.tempDirectory("cursor-source-用户:percent%")
        let firstDB = root.appending(path: "workspaceStorage/one:会話/state.vscdb")
        let secondDB = root.appending(path: "workspaceStorage/two/state.vscdb")
        let id = "composer:用户%3A"
        let first = CursorSessions.sourcePath(db: firstDB, id: id)
        #expect(first == CursorSessions.sourcePath(db: firstDB, id: id))
        #expect(first != CursorSessions.sourcePath(db: secondDB, id: id))
        #expect(first != CursorSessions.sourcePath(db: firstDB, id: "composer:用户%3B"))
        let source = try #require(CursorSessions.source(from: first))
        #expect(source.db.path == firstDB.path)
        #expect(source.id == id)
        let record = FinderFixtures.session(id, agent: .cursor, project: "/work/app", transcript: first)
        let location = try #require(DiskLocation.transcript(of: record))
        #expect(location.kind == .sessionStore(.cursor))
        #expect(location.path == firstDB.path)
        #expect(!location.opensInEditor)
        #expect(location.menuSubtitle.hasPrefix("Cursor’s session database"))
    }

    @MainActor @Test func replacingSameSizeSpeechInvalidatesTheSearchResultAndItsTableRow() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let composer = CursorIntegrationHome.composer("revision", title: "Search revision", at: at)
        try home.workspace("workspace", project: "/work/revision", composers: [composer])
        try home.diskComposer(composer, messages: [
            CursorIntegrationHome.message("u", type: 1, text: "An old-marker passage", at: at)
        ])
        let indexer = home.indexer()
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        let original = try #require(first.index.sessions.first)
        let query = try #require(TranscriptSearch.Query("old-marker"))
        let controller = TranscriptSearchController()
        controller.start(query, scope: [original])
        await controller.settled()
        #expect(controller.result(for: original)?.total == 1)
        let sortOrder = [KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]
        let before = SessionsView.rowSet([original], search: "", agent: .cursor, hideChildRuns: true,
                                         showEmpty: true, sortOrder: sortOrder)
        #expect(SessionsView.rows(found: controller.findings, in: before).rows.count == 1)

        try home.put(CursorIntegrationHome.message("u", type: 1, text: "An new-marker passage", at: at),
                     key: "bubbleId:revision:u", table: "cursorDiskKV", db: home.global)
        let second = await indexer.pass(previous: first.index, historyDays: 1, progress: { _ in })
        let revised = try #require(second.index.sessions.first)
        #expect(revised.id == original.id)
        #expect(revised.searchBytes == original.searchBytes, "the changed speech is the same number of bytes")
        #expect(revised.searchRevision != nil)
        #expect(revised.searchRevision != original.searchRevision)
        #expect(controller.result(for: revised) == nil)
        let pending = TranscriptSearch.pending(in: [revised], findings: controller.findings)
        #expect(pending.map(\.id) == [revised.id])
        #expect(pending.first?.revision == revised.searchRevision)
        let stale = TranscriptSearch.summary(scope: [revised], findings: controller.findings)
        #expect(stale.pending == 1 && stale.sessionsMatched == 0 && !stale.coveredEverything)
        let after = SessionsView.rowSet([revised], search: "", agent: .cursor, hideChildRuns: true,
                                        showEmpty: true, sortOrder: sortOrder)
        #expect(SessionsView.rows(found: controller.findings, in: after).rows.isEmpty)
        controller.rescope([revised])
        await controller.settled()
        #expect(controller.result(for: revised)?.total == 0)
        #expect(controller.findings[revised.id]?.revision == revised.searchRevision)
        #expect(TranscriptSearch.pending(in: [revised], findings: controller.findings).isEmpty)
    }

    @Test func aMissingStoredMessageMakesTheSearchSummaryExplicitlyIncomplete() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let composer = CursorIntegrationHome.composer("missing-message", title: "Incomplete conversation", at: at)
        try home.workspace("workspace", project: "/work/gaps", composers: [composer])
        try home.diskComposer(composer, messages: [
            CursorIntegrationHome.message("present", type: 1, text: "The searchable passage", at: at)
        ])
        var incomplete = composer
        incomplete["fullConversationHeadersOnly"] = [
            ["bubbleId": "present", "type": 1], ["bubbleId": "missing", "type": 2]
        ]
        try home.put(incomplete, key: "composerData:missing-message", table: "cursorDiskKV", db: home.global)
        let indexed = await home.indexer().pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        let record = try #require(indexed.index.sessions.first)
        let query = try #require(TranscriptSearch.Query("searchable passage"))
        let outcome = TranscriptSearch.search(path: record.transcriptPath, agent: .cursor, query: query)
        guard case .searched(let result) = outcome else {
            Issue.record("Available Cursor messages were not searched")
            return
        }
        #expect(result.total == 1)
        #expect(result.unavailableRecords == 1)
        let finding = TranscriptSearch.Finding(id: record.id, bytes: record.searchBytes, outcome: outcome,
                                               revision: record.searchRevision)
        let summary = TranscriptSearch.summary(scope: [record], findings: [record.id: finding])
        #expect(summary.transcripts == 1 && summary.searched == 1 && summary.pending == 0)
        #expect(summary.sessionsMatched == 1 && summary.passages == 1)
        #expect(summary.database.isEmpty)
        #expect(summary.unavailableRecords == 1 && !summary.coveredEverything)
        #expect(TranscriptSearchCopy.gaps(summary, phase: .finished) == "1 conversation record unavailable")
        #expect(TranscriptSearchCopy.explanation(summary, query: query, phase: .finished)
            .contains { $0.contains("1 conversation record could not be searched") })
    }

    @Test func absentConversationBodiesAndAbsentSpeechFieldsCannotClaimACompleteSearch() async throws {
        let home = CursorIntegrationHome()
        let at = Date().addingTimeInterval(-600)
        let metadataOnly = CursorIntegrationHome.composer("metadata-only", title: "Metadata only", at: at)
        let absentText = CursorIntegrationHome.composer("absent-text", title: "Missing speech field", at: at)
        try home.workspace("workspace", project: "/work/incomplete", composers: [metadataOnly, absentText])
        var message = CursorIntegrationHome.message("body", type: 1, text: "", at: at)
        message.removeValue(forKey: "text")
        message["context"] = ["text": "a stored attachment is not the missing speech"]
        try home.diskComposer(absentText, messages: [message])
        let indexed = await home.indexer().pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(indexed.index.sessions.count == 2)
        let query = try #require(TranscriptSearch.Query("needle"))
        for record in indexed.index.sessions {
            let outcome = TranscriptSearch.search(path: record.transcriptPath, agent: .cursor, query: query)
            guard case .searched(let result) = outcome else {
                Issue.record("Cursor's absent bodies should produce an explicit incomplete search")
                continue
            }
            #expect(result.total == 0)
            #expect(result.unavailableRecords > 0, "\(record.title) did not provide its speech")
            let finding = TranscriptSearch.Finding(id: record.id, bytes: record.searchBytes, outcome: outcome,
                                                   revision: record.searchRevision)
            let summary = TranscriptSearch.summary(scope: [record], findings: [record.id: finding])
            #expect(!summary.coveredEverything)
            #expect(TranscriptSearchCopy.gaps(summary, phase: .finished)?.contains("unavailable") == true)
        }
    }
}
