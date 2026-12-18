import Testing
import Foundation
import SQLite3
@testable import Herdway

// Round 9: a measurement Herdway could not take is not a measurement.
//
// The round's own evidence, for the record. Herdway's cache on 2026-09-20 held 1,686 Codex records; 132 of them
// carried a project path, none carried a model, none carried a CLI version, and every one said `source: "cli"`
// — the exact shape `CodexSessions.threads`' folder walk builds. Codex's own `state_5.sqlite` held a `cwd` for
// all 2,414 of its threads. Re-indexing the same machine from the same files: 1,710 of 1,710 with a project,
// 1,706 with a model, 1,649 priced, and Codex spend of $16,255 where the app had been showing $1,980. The
// Overview's third headline sentence had been reading "the largest share went to /".
//
// Nothing on screen had said a word about any of it, because `SQLite.query` returned `[]` for a database that
// could not be read and `[]` for one with nothing in it, and the caller could not tell them apart.

// MARK: - Helpers

/// A database with a `threads` table, built with the system sqlite3 so the fixture is a real file.
private func makeThreadsDatabase(at url: URL, rows: [(id: String, path: String, cwd: String, updated: Int)]) throws {
    var db: OpaquePointer?
    #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let schema = """
    CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
      updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
      tokens_used INTEGER NOT NULL DEFAULT 0, model TEXT, cli_version TEXT NOT NULL DEFAULT '');
    """
    #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
    for r in rows {
        let sql = "INSERT INTO threads (id, rollout_path, created_at, updated_at, source, cwd, title, model, cli_version) VALUES ('\(r.id)', '\(r.path)', \(r.updated), \(r.updated), 'vscode', '\(r.cwd)', 'A thread', 'gpt-6-astra', '0.148.0');"
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
}

@Suite(.sandboxedWrites)
struct TokenCounterAvailabilityTests {
    @Test func recordedZeroMissingColumnsAndMetadataOnlySessionsSurviveTotalsAndCache() throws {
        let dir = TestSandbox.tempDirectory("counter-availability")
        let openCode = dir.appending(path: "opencode.db")
        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(openCode.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let now = Int(Date().timeIntervalSince1970 * 1000)
        #expect(sqlite3_exec(handle, "CREATE TABLE session (id TEXT, time_created INTEGER, time_updated INTEGER, directory TEXT, title TEXT, tokens_input INTEGER, tokens_output INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "INSERT INTO session VALUES ('zero', \(now), \(now), '/work/p', 'Measured zero', 0, 0, 0, 0);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "INSERT INTO session VALUES ('partial', \(now), \(now), '/work/p', 'Partial', 12, 3, NULL, NULL);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)

        let rows = OpenCodeSessionsReader.sessions(db: openCode, cutoff: Date().addingTimeInterval(-3600)).rows
        let zero = try #require(rows.first { $0.sessionId == "zero" })
        let partial = try #require(rows.first { $0.sessionId == "partial" })
        #expect(zero.usageTotalText == "0")
        #expect(zero.effectiveUsageAvailability.isComplete)
        #expect(partial.usageTotalText.contains("partial"))
        #expect(!partial.effectiveUsageAvailability.has(.cacheRead))

        let copilot = dir.appending(path: "copilot.db")
        handle = nil
        #expect(sqlite3_open_v2(copilot.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "CREATE TABLE sessions (id TEXT, cwd TEXT, summary TEXT, created_at TEXT, updated_at TEXT);", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "INSERT INTO sessions VALUES ('meta', '/work/p', 'Metadata only', '2026-09-28T00:00:00.000Z', '2026-09-28T00:01:00.000Z');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let metadata = try #require(CopilotSessions.sessions(db: copilot, cutoff: Date(timeIntervalSince1970: 0)).inWindow.first)
        #expect(metadata.usageTotalText == "not recorded")
        #expect(!metadata.isEmptyRun)

        var child = partial
        child.parentSessionId = zero.sessionId
        let rolled = SessionIndexer.rollUpChildren([zero, child, metadata])
        let parent = try #require(rolled.first { $0.sessionId == "zero" })
        #expect(parent.usageWithChildrenText.contains("recorded subset"))
        #expect(parent.childUsagePartial == 1)
        let totals = ComparableTotals.build(sessions: rolled, since: Date(timeIntervalSince1970: 0))
        #expect(totals.usageUnrecorded == 1)
        #expect(totals.usagePartial == 1)
        #expect(totals.usageRecorded == 2)

        let encoded = try JSONEncoder().encode(rolled)
        let restored = try JSONDecoder().decode([SessionRecord].self, from: encoded)
        #expect(restored.first { $0.sessionId == "meta" }?.usageTotalText == "not recorded")
        #expect(restored.first { $0.sessionId == "zero" }?.usageWithChildrenText == parent.usageWithChildrenText)
    }
}

// A transcript that yields useful lines and then refuses is still an incomplete source. Keep the record
// visible for this scan, but leave it eligible for a retry even when its size and mtime have not changed.
@Suite(.sandboxedWrites)
struct SessionReadRecoveryTests {
    @Test func anUnreadableCodexRolloutKeepsTheLastCompleteRecordUntilItCanBeReadAgain() async throws {
        let root = TestSandbox.tempDirectory("codex-rollout-recovery")
        let home = root.appending(path: "codex")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let rollout = home.appending(path: "blocked.jsonl")
        try FileManager.default.createDirectory(at: rollout, withIntermediateDirectories: true)
        let now = Date()
        try makeThreadsDatabase(at: home.appending(path: "state_5.sqlite"),
                                rows: [("thread-1", rollout.path, "/work", Int(now.timeIntervalSince1970))])
        var cached = SessionRecord(agent: .codex, sessionId: "thread-1", projectPath: "/work", title: "Cached complete", firstPrompt: "",
                                   startedAt: now, endedAt: now, models: ["gpt-6-astra"],
                                   usage: TokenUsage(input: 500, output: 50), costEstimate: 1,
                                   turns: 4, userMessages: 1, toolCalls: ["exec": 2], toolResultChars: [:],
                                   skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                   firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                                   transcriptPath: rollout.path, transcriptBytes: 100, cliVersion: nil,
                                   gitBranch: nil, isSubagent: false, source: "cli", resumeCommand: nil)
        cached.transcriptFullyParsed = true
        var previous = SessionIndex()
        previous.sessions = [cached]
        previous.fileFingerprints[rollout.path] = "previous-fingerprint"
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: root.appending(path: "cache"), codexHome: home,
                                     cursorUserDirectory: root.appending(path: "none-cursor"))

        let failed = await indexer.pass(previous: previous, historyDays: 1, progress: { _ in })
        let held = try #require(failed.index.sessions.first { $0.id == cached.id })
        #expect(held.title == "Cached complete")
        #expect(held.usage.input == 500)
        #expect(failed.index.fileFingerprints[rollout.path] == nil)
        #expect(failed.index.coverage[.codex]?.sourceReadIncomplete == true)

        try FileManager.default.removeItem(at: rollout)
        try #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"output_tokens":2,"total_tokens":12}}}}"#
            .write(to: rollout, atomically: true, encoding: .utf8)
        GuardedIO.state.beginScan()
        let recovered = await indexer.pass(previous: failed.index, historyDays: 1, progress: { _ in })
        let fresh = try #require(recovered.index.sessions.first { $0.id == cached.id })
        #expect(fresh.title != "Cached complete")
        #expect(fresh.usage.input == 10)
        #expect(recovered.index.fileFingerprints[rollout.path] != nil)
        #expect(recovered.index.coverage[.codex]?.sourceReadIncomplete != true)
    }

    @Test func aRewrittenTranscriptWithANewSessionIDDoesNotCountTwice() async throws {
        let root = TestSandbox.tempDirectory("session-identity-rewrite")
        let data = root.appending(path: "gemini/antigravity")
        let transcript = try AntigravityFixture.conversation("new-id", in: data, requests: [.init(input: 100, output: 10)])
        let now = Date()
        let old = SessionRecord(agent: .antigravity, sessionId: "old-id", projectPath: "/work", title: "Old", firstPrompt: "",
                                startedAt: now, endedAt: now, models: [], usage: TokenUsage(), costEstimate: nil,
                                turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                                agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                                lastContextTokens: nil, contextWindow: nil, transcriptPath: transcript.path,
                                transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                                source: nil, resumeCommand: nil)
        var previous = SessionIndex()
        previous.sessions = [old]
        previous.fileFingerprints[transcript.path] = "previous-fingerprint"
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: root.appending(path: "cache"), antigravityRoots: [data],
                                     cursorUserDirectory: root.appending(path: "none-cursor"))
        let result = await indexer.pass(previous: previous, historyDays: 1, progress: { _ in })
        let records = result.index.sessions.filter { $0.transcriptPath == transcript.path }
        #expect(records.count == 1)
        #expect(records.first?.sessionId == "new-id")
    }

    @Test func unreadableFilesKeepCachedMeasurementsAndRetryWithoutKeepingEmptyOrMalformedFiles() async throws {
        let root = TestSandbox.tempDirectory("session-file-recovery")
        let projects = root.appending(path: "claude/projects")
        let claudeDir = projects.appending(path: "project")
        let data = root.appending(path: "gemini/antigravity")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let claudeBlocked = claudeDir.appending(path: "blocked.jsonl")
        let claudeEmpty = claudeDir.appending(path: "empty.jsonl")
        let agBlocked = try AntigravityFixture.conversation("blocked-g", in: data, requests: [.init(input: 100, output: 10)],
                                                            created: Date().addingTimeInterval(-600))
        let agMalformed = data.appending(path: "conversations/malformed.db")
        let freshTimestamp = ISO8601DateFormatter().string(from: Date())
        try "{\"type\":\"user\",\"timestamp\":\"\(freshTimestamp)\",\"message\":{\"role\":\"user\",\"content\":\"Recovered\"}}"
            .write(to: claudeBlocked, atomically: true, encoding: .utf8)
        try "".write(to: claudeEmpty, atomically: true, encoding: .utf8)
        try "{bad-json".write(to: agMalformed, atomically: true, encoding: .utf8)

        func cached(_ agent: AgentKind, _ id: String, _ url: URL) -> SessionRecord {
            SessionRecord(agent: agent, sessionId: id, projectPath: "/p", title: "Cached", firstPrompt: "",
                          startedAt: Date(), endedAt: Date(), models: [], usage: TokenUsage(), costEstimate: nil,
                          turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                          agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                          contextWindow: nil, transcriptPath: url.path, transcriptBytes: 0, cliVersion: nil,
                          gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        }
        let oldRecords = [cached(.claude, "blocked", claudeBlocked), cached(.claude, "empty", claudeEmpty),
                          cached(.antigravity, "blocked-g", agBlocked), cached(.antigravity, "malformed", agMalformed)]
        var old = SessionIndex()
        old.sessions = oldRecords
        old.fileFingerprints = Dictionary(uniqueKeysWithValues: oldRecords.map { ($0.transcriptPath, "old") })

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: claudeBlocked.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: agBlocked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: claudeBlocked.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agBlocked.path)
        }
        let cache = root.appending(path: "cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: projects, antigravityRoots: [data],
                                     cursorUserDirectory: root.appending(path: "none-cursor"))
        let incomplete = await indexer.pass(previous: old, historyDays: 1, progress: { _ in })
        #expect(incomplete.index.sessions.contains { $0.id == oldRecords[0].id && $0.title == "Cached" })
        #expect(incomplete.index.sessions.contains { $0.id == oldRecords[2].id && $0.title == "Cached" })
        #expect(!incomplete.index.sessions.contains { $0.id == oldRecords[1].id })
        #expect(!incomplete.index.sessions.contains { $0.id == oldRecords[3].id })
        #expect(incomplete.index.fileFingerprints[claudeBlocked.path] == nil)
        #expect(incomplete.index.fileFingerprints[agBlocked.path] == nil)
        #expect(incomplete.index.coverage[.claude]?.sourceReadIncomplete == true)
        #expect(incomplete.index.coverage[.antigravity]?.sourceReadIncomplete == true)
        #expect(incomplete.detail.contains("transcript files could not all be read"))
        let saved = try #require(SessionIndexer.adoptableCache(Data(contentsOf: cache.appending(path: SessionIndexer.cacheFileName))))
        #expect(saved.fileFingerprints[claudeBlocked.path] == nil)
        #expect(saved.fileFingerprints[agBlocked.path] == nil)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: claudeBlocked.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agBlocked.path)
        GuardedIO.state.beginScan()
        let restarted = TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: projects, antigravityRoots: [data],
                                       cursorUserDirectory: root.appending(path: "none-cursor"))
        let recovered = await restarted.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(recovered.index.sessions.contains { $0.id == oldRecords[0].id && $0.title != "Cached" })
        #expect(recovered.index.sessions.contains { $0.id == oldRecords[2].id && $0.title != "Cached" })
        #expect(recovered.index.fileFingerprints[claudeBlocked.path] != nil)
        #expect(recovered.index.fileFingerprints[agBlocked.path] != nil)
        #expect(recovered.index.coverage[.claude]?.sourceReadIncomplete != true)
        #expect(recovered.index.coverage[.antigravity]?.sourceReadIncomplete != true)
    }

    @Test func aFailedAntigravityListingIsDistinctFromAnAbsentConversationsFolder() throws {
        let root = TestSandbox.tempDirectory("antigravity-list-status")
        let blocked = root.appending(path: "antigravity/conversations")
        let absent = root.appending(path: "antigravity-cli")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: absent, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }

        let result = AntigravityConversations.listing(cutoff: .distantPast, roots: [blocked.deletingLastPathComponent(), absent])
        #expect(result.sources.isEmpty)
        #expect(result.depth.unlistedDirectories == [blocked.path])
    }

    @Test func anUnreadableClaudeFolderKeepsCachedSessionsUntilACompleteRescan() async throws {
        let root = TestSandbox.tempDirectory("claude-list-recovery")
        let projects = root.appending(path: "projects")
        let blocked = projects.appending(path: "blocked-project")
        let visible = projects.appending(path: "visible-project")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: visible, withIntermediateDirectories: true)
        let missingTranscript = blocked.appending(path: "old-session.jsonl")
        var old = SessionIndex()
        let record = SessionRecord(agent: .claude, sessionId: "old-session", projectPath: "/p", title: "Old session", firstPrompt: "",
                                   startedAt: Date(), endedAt: Date(), models: [], usage: TokenUsage(), costEstimate: nil,
                                   turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                                   agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                   contextWindow: nil, transcriptPath: missingTranscript.path, transcriptBytes: 0,
                                   cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        var visibleRecord = record
        visibleRecord.sessionId = "deleted-session"
        visibleRecord.transcriptPath = visible.appending(path: "deleted-session.jsonl").path
        old.sessions = [record, visibleRecord]
        old.fileFingerprints[missingTranscript.path] = "old-fingerprint"
        old.fileFingerprints[visibleRecord.transcriptPath] = "deleted-fingerprint"

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: root.appending(path: "cache"), claudeProjectsRoot: projects,
                                     cursorUserDirectory: root.appending(path: "none-cursor"))
        let incomplete = await indexer.pass(previous: old, historyDays: 1, progress: { _ in })
        #expect(incomplete.index.sessions.contains { $0.id == record.id })
        #expect(!incomplete.index.sessions.contains { $0.id == visibleRecord.id }, "a completed folder still confirms deletions")
        #expect(incomplete.index.fileFingerprints[missingTranscript.path] == "old-fingerprint")
        #expect(incomplete.index.fileFingerprints[visibleRecord.transcriptPath] == nil)
        #expect(incomplete.index.coverage[.claude]?.sourceListingIncomplete == true)
        #expect(incomplete.detail.contains("transcript folders could not all be listed"))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path)
        GuardedIO.state.beginScan()
        let complete = await indexer.pass(previous: incomplete.index, historyDays: 1, progress: { _ in })
        #expect(!complete.index.sessions.contains { $0.id == record.id })
        #expect(complete.index.fileFingerprints[missingTranscript.path] == nil)
        #expect(complete.index.coverage[.claude]?.sourceListingIncomplete != true)
    }

    @Test func aStreamThatFailsAfterOneLineDoesNotReportEndOfFile() throws {
        let file = TestSandbox.tempDirectory("stream-failure").appending(path: "session.jsonl")
        try "one\nsecond\n".write(to: file, atomically: true, encoding: .utf8)

        var completeLines: [String] = []
        let complete = JSONL.forEachLine(at: file, chunkSize: 4) { line in
            completeLines.append(String(decoding: line, as: UTF8.self))
            return true
        }
        #expect(complete)
        #expect(completeLines == ["one", "second"])

        let handle = try FileHandle(forReadingFrom: file)
        var partialLines: [String] = []
        let partial = JSONL.forEachLine(handle: handle, chunkSize: 4) { line in
            partialLines.append(String(decoding: line, as: UTF8.self))
            try? handle.close()
            return true
        }
        #expect(!partial, "a read error after valid records must not be treated as EOF")
        #expect(partialLines == ["one"])
    }

    @Test func aFailedCodexReadIsRetryableButAnIntentionalTailIsReusable() throws {
        let root = TestSandbox.tempDirectory("codex-read-status")
        func thread(_ path: String, updatedAt: Date) -> CodexSessions.Thread {
            CodexSessions.Thread(id: UUID().uuidString, rolloutPath: path, createdAt: updatedAt,
                                 updatedAt: updatedAt, cwd: "/work", title: "A thread", tokensUsed: 0,
                                 model: "gpt-6-astra", gitBranch: nil, cliVersion: nil,
                                 firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
        }

        // A directory is visible to metadata lookup but cannot be opened as a rollout. The database row
        // still produces a record, so the read failure must ride beside it instead of being cached as empty.
        let failed = CodexSessions.indexed(thread(root.path, updatedAt: Date()))
        #expect(failed.record != nil)
        #expect(failed.readFailed)
        #expect(failed.record?.transcriptFullyParsed == false)

        let rollout = root.appending(path: "old.jsonl")
        try #"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"output_tokens":2,"total_tokens":12}}}}"#
            .write(to: rollout, atomically: true, encoding: .utf8)
        let old = CodexSessions.indexed(thread(rollout.path, updatedAt: Date().addingTimeInterval(-20 * 86_400)))
        #expect(old.record != nil)
        #expect(!old.readFailed, "reading a bounded tail is deliberate, not a failed read")
        #expect(old.record?.transcriptFullyParsed == false)
    }

    @Test func aReplayPrefixStopsDeliberatelyButReportsAReadFailure() throws {
        let root = TestSandbox.tempDirectory("replay-prefix-read-status")
        let failed = CodexSessions.replayBaseline(rollout: root, metaTimestamp: Date())
        #expect(failed.readFailed)

        let rollout = root.appending(path: "child.jsonl")
        try [
            #"{"timestamp":"2026-09-24T00:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"output_tokens":10}}}}"#,
            #"{"type":"inter_agent_communication_metadata"}"#,
        ].joined(separator: "\n").write(to: rollout, atomically: true, encoding: .utf8)
        let stamp = try #require(ClaudeTranscripts.date("2026-09-24T00:00:00.000Z"))
        let stopped = CodexSessions.replayBaseline(rollout: rollout, metaTimestamp: stamp)
        #expect(!stopped.readFailed, "a prefix boundary is not an I/O error")
        #expect(stopped.events == 1)
        #expect(stopped.input == 100)
    }

    @Test func theScanLineDoesNotHideSessionReadErrors() {
        var index = SessionIndex()
        var coverage = SessionCoverage()
        coverage.errors = 2
        index.coverage[.claude] = coverage
        let detail = SessionIndexer.Pass(index: index).detail
        #expect(detail.contains("2 session records could not be fully indexed"))
    }
}

// MARK: - SQLite tells failure from emptiness

@Suite struct SQLiteReadFailureTests {
    @Test func anEmptyTableIsNotAFailure() throws {
        let dir = TestSandbox.tempDirectory("sqlite-empty")
        let db = dir.appending(path: "state.sqlite")
        try makeThreadsDatabase(at: db, rows: [])
        let result = SQLite.read(path: db.path, sql: "SELECT id FROM threads")
        #expect(try result.get().isEmpty, "a table with no rows answered, and the answer is no rows")
    }

    @Test func aFileThatIsNotADatabaseIsAFailure() throws {
        let dir = TestSandbox.tempDirectory("sqlite-garbage")
        let db = dir.appending(path: "state.sqlite")
        try Data("this is not a database, it is a sentence".utf8).write(to: db)
        switch SQLite.read(path: db.path, sql: "SELECT id FROM threads") {
        case .success(let rows): Issue.record("a text file answered a query with \(rows.count) rows")
        case .failure(let f):
            #expect(f != .missing)
            #expect(!f.clause.isEmpty)
            // Never the path: a report carries this clause, and a path is the one thing in a report that can
            // carry a client's name.
            #expect(!f.clause.contains(db.path))
        }
    }

    @Test func anAbsentFileIsItsOwnFailure() {
        let missing = TestSandbox.tempDirectory("sqlite-missing").appending(path: "nothing.sqlite")
        switch SQLite.read(path: missing.path, sql: "SELECT 1") {
        case .success: Issue.record("a path with no file answered a query")
        case .failure(let f): #expect(f == .missing)
        }
    }

    @Test func aQueryTheSchemaRefusesIsAFailureNotAnEmptyTable() throws {
        let dir = TestSandbox.tempDirectory("sqlite-missing-column")
        let db = dir.appending(path: "state.sqlite")
        try makeThreadsDatabase(at: db, rows: [(id: "a", path: "/tmp/a.jsonl", cwd: "/work/a", updated: 1)])
        switch SQLite.read(path: db.path, sql: "SELECT no_such_column FROM threads") {
        case .success: Issue.record("a query naming a column the table has not was answered with rows")
        case .failure(let f):
            if case .cannotPrepare = f {} else { Issue.record("expected a prepare failure, got \(f)") }
        }
    }

    /// `query` is the convenience the rest of the app keeps using, and it must behave exactly as it always did.
    @Test func queryStillReadsEveryFailureAsNoRows() {
        let missing = TestSandbox.tempDirectory("sqlite-query").appending(path: "nothing.sqlite")
        #expect(SQLite.query(path: missing.path, sql: "SELECT 1").isEmpty)
    }
}

// MARK: - The Codex fallback says when it is standing in for something

@Suite struct CodexDegradedReadTests {
    /// The shape of the defect, at the level the code can be held to: a database that refuses is reported, and
    /// one that answers with nothing is not.
    @Test func aDatabaseThatRefusesIsReportedAndOneThatIsEmptyIsNot() throws {
        let dir = TestSandbox.tempDirectory("codex-threads")
        let good = dir.appending(path: "good.sqlite")
        try makeThreadsDatabase(at: good, rows: [(id: "01a0", path: "/tmp/01a0.jsonl", cwd: "/work/SampleApp", updated: Int(Date().timeIntervalSince1970))])
        let rows = try CodexSessions.threadRows(db: good.path, cutoff: Date(timeIntervalSince1970: 0)).get()
        #expect(rows.count == 1)
        #expect(rows.first?["cwd"] as? String == "/work/SampleApp", "the database's own cwd is what the reader takes")

        let empty = dir.appending(path: "empty.sqlite")
        try makeThreadsDatabase(at: empty, rows: [])
        #expect(try CodexSessions.threadRows(db: empty.path, cutoff: Date(timeIntervalSince1970: 0)).get().isEmpty)

        let broken = dir.appending(path: "broken.sqlite")
        try Data(repeating: 0x41, count: 4096).write(to: broken)
        switch CodexSessions.threadRows(db: broken.path, cutoff: Date(timeIntervalSince1970: 0)) {
        case .success: Issue.record("a database of 4 KB of 'A' answered the thread query")
        case .failure: break
        }
    }

    /// What the note says, and what it refuses to say. It names the fields the walk cannot recover — which is
    /// the whole of why the numbers beside it are not what they look like — and never a path.
    @Test func theNoteNamesWhatIsMissingAndNoPath() {
        let note = CodexSessions.degradedNote(.cannotOpen(code: 14, message: "unable to open database file"), threads: 1_686)
        #expect(note.contains("1,686"))
        #expect(note.contains("model"))
        #expect(note.contains("project"))
        #expect(note.contains("SQLite 14"))
        #expect(!note.contains("/Users"))
        #expect(note.contains("rescan"), "the note has to say what the person can do about it")

        let one = CodexSessions.degradedNote(.missing, threads: 1)
        #expect(one.contains("1 thread was read"), "one thread is not 'threads were read': \(one)")

        // The walk found nothing either. "Codex has no sessions" would be Herdway's own failure printed as
        // the agent's, so the note says what actually happened.
        let none = CodexSessions.degradedNote(.cannotOpen(code: 14, message: "unable to open database file"), threads: 0)
        #expect(none.contains("no Codex session could be read at all"))
        #expect(!none.contains("0 threads"))
    }

    /// An absent database is not a degraded read. A Codex old enough to keep no state database has rollouts
    /// and nothing else, and the walk is the whole of what that store offers.
    @Test func anAbsentDatabaseIsNotCalledDegraded() {
        #expect(SQLite.ReadFailure.missing.clause.contains("no database"))
    }

    @Test func anEmptyReadableDatabaseWithRecentRolloutDatesIsNamedAsPartial() throws {
        let home = TestSandbox.tempDirectory("codex-empty-db-with-rollout")
        try makeThreadsDatabase(at: home.appending(path: "state_5.sqlite"), rows: [])
        let sessions = home.appending(path: "sessions/2026/09/24")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let rollout = sessions.appending(path: "rollout-2026-09-24T00-00-00-\(UUID().uuidString).jsonl")
        try Data("{}\n".utf8).write(to: rollout)

        let found = CodexSessions.threads(cutoff: Date().addingTimeInterval(-86_400), home: home)
        #expect(found.threads.count == 1)
        #expect(found.depth.degraded == nil, "SQLite answered successfully")
        #expect(found.depth.windowMismatch?.contains("1 rollout file") == true)
        #expect(found.depth.windowMismatch?.contains("modification dates") == true)
        #expect(found.depth.windowMismatch?.contains("cost") == true)

        try FileManager.default.removeItem(at: rollout)
        let empty = CodexSessions.threads(cutoff: Date().addingTimeInterval(-86_400), home: home)
        #expect(empty.threads.isEmpty)
        #expect(empty.depth.windowMismatch == nil, "a genuinely empty store is not a warning")

        let normal = TestSandbox.tempDirectory("codex-db-with-rollout")
        let normalRollout = normal.appending(path: "sessions/rollout-\(UUID().uuidString).jsonl")
        try FileManager.default.createDirectory(at: normalRollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: normalRollout)
        try makeThreadsDatabase(at: normal.appending(path: "state_5.sqlite"),
                                rows: [(id: UUID().uuidString, path: normalRollout.path, cwd: "/work", updated: Int(Date().timeIntervalSince1970))])
        let matched = CodexSessions.threads(cutoff: Date().addingTimeInterval(-86_400), home: normal)
        #expect(matched.threads.count == 1)
        #expect(matched.depth.windowMismatch == nil, "a database row matching the rollout is the complete source")
    }
}

// MARK: - Copilot's rows are read the way its schema is

/// A Copilot store whose `sessions` table cannot be read while its schema still can.
///
/// Reading the schema and reading the rows are two acts: two opens, two locks, two chances to meet a busy
/// writer or a damaged page. The fixture makes that split without pretending about how: pages 1 and 2 hold
/// the schema and the table root and are left alone; everything after them is zeroed in place, so the file
/// keeps its length and its header while the table's own b-tree is gone.
private func makeCopilotStoreWithUnreadableRows(at url: URL) throws {
    var db: OpaquePointer?
    #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
    let schema = "CREATE TABLE sessions (id TEXT, cwd TEXT, summary TEXT, created_at TEXT, updated_at TEXT);"
    #expect(sqlite3_exec(db, "PRAGMA journal_mode=DELETE;", nil, nil, nil) == SQLITE_OK)
    #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
    #expect(sqlite3_exec(db, """
        WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 4000)
        INSERT INTO sessions SELECT 's' || n, '/work/p' || n, 'A session', '2026-09-20T00:00:00.000Z', '2026-09-21T00:00:00.000Z' FROM c;
        """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    let pageSize = 4_096
    var bytes = try Data(contentsOf: url)
    #expect(bytes.count > pageSize * 4, "the fixture needs a table larger than its root page")
    for i in (pageSize * 2)..<bytes.count { bytes[i] = 0 }
    try bytes.write(to: url)
}

@Suite struct CopilotDegradedReadTests {
    /// The row read used `SQLite.query`, which answers a read that stopped part-way exactly as it answers an
    /// empty table. Since the prune stopped exempting `db:` paths (round 13, T59), that emptiness is no longer
    /// only a smaller number: every cached Copilot session leaves the index *and* the saved cache, under a
    /// coverage note describing the store ("Store present but no readable sessions") rather than the failure.
    @Test func aRowReadThatFailsIsReportedRatherThanReadAsAnEmptyStore() throws {
        let dir = TestSandbox.tempDirectory("copilot-unreadable-rows")
        let db = dir.appending(path: "session-store.db")
        try makeCopilotStoreWithUnreadableRows(at: db)

        // The split the fixture exists to make: the schema answers, the rows do not.
        #expect(try SQLite.read(path: db.path, sql: "SELECT name FROM sqlite_master WHERE type='table'").get()
            .contains { $0["name"] as? String == "sessions" })
        if case .success = SQLite.read(path: db.path, sql: "SELECT * FROM sessions LIMIT 5000") {
            Issue.record("the fixture's rows are readable, so this test cannot see the defect")
        }

        let result = CopilotSessions.sessions(db: db, cutoff: Date(timeIntervalSince1970: 0))
        #expect(result.inWindow.isEmpty)
        let note = try #require(result.depth.degraded,
                                "a Copilot store that would not answer was reported as a store with nothing in it")
        #expect(note.contains("Copilot"))
        #expect(note.contains("rescan"), "the note has to say what the person can do about it")
        #expect(!note.contains(db.path), "a note carries no path")
    }

    /// And a store that answers with nothing is still not a failure — the distinction the whole type is for.
    @Test func anEmptyStoreIsNotCalledDegraded() throws {
        let dir = TestSandbox.tempDirectory("copilot-empty-rows")
        let db = dir.appending(path: "session-store.db")
        var handle: OpaquePointer?
        #expect(sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        #expect(sqlite3_exec(handle, "CREATE TABLE sessions (id TEXT, cwd TEXT, updated_at TEXT);", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let result = CopilotSessions.sessions(db: db, cutoff: Date(timeIntervalSince1970: 0))
        #expect(result.inWindow.isEmpty)
        #expect(result.depth.degraded == nil)
    }
}

/// An unreadable store cannot tell Herdway which rows were deleted. A successful empty query can.
@Suite(.sandboxedWrites)
struct DatabaseSessionRecoveryTests {
    private func cached(_ agent: AgentKind, _ name: String, at date: Date?) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: name, projectPath: "/work", title: name,
                      firstPrompt: "", startedAt: date, endedAt: date, models: [],
                      usage: TokenUsage(input: 1_000), costEstimate: 4, turns: 1, userMessages: 1,
                      toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                      commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                      contextWindow: nil, transcriptPath: "db:\(agent.rawValue):\(name)", transcriptBytes: 0,
                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    private func replaceWithEmptyStore(_ url: URL, schema: String) throws {
        try FileManager.default.removeItem(at: url)
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
    }

    @Test func failedDatabaseReadsKeepCachedRowsUntilACompleteEmptyRead() async throws {
        let dir = TestSandbox.tempDirectory("unreadable-database-recovery")
        let openCode = dir.appending(path: "opencode.db")
        let copilot = dir.appending(path: "session-store.db")
        try Data("not a SQLite database".utf8).write(to: openCode)
        try Data("not a SQLite database".utf8).write(to: copilot)
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86_400)
        var previous = SessionIndex()
        previous.sessions = [cached(.opencode, "oc-recent", at: now),
                             cached(.opencode, "oc-old", at: old),
                             cached(.copilot, "cp-undated", at: nil),
                             cached(.copilot, "cp-recent", at: now)]
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: dir,
                                     claudeProjectsRoot: dir.appending(path: "absent-claude/projects"),
                                     antigravityRoots: [dir.appending(path: "absent-antigravity")],
                                     openCodeDatabase: openCode, copilotDatabase: copilot,
                                     cursorUserDirectory: dir.appending(path: "none-cursor"))

        let failed = await indexer.pass(previous: previous, historyDays: 7, progress: { _ in })
        let held = Set(failed.index.sessions.filter { $0.agent == .opencode || $0.agent == .copilot }.map(\.sessionId))
        #expect(held == ["oc-recent", "cp-undated", "cp-recent"])
        #expect(failed.index.coverage[.opencode]?.storeUnreadable == true)
        #expect(failed.index.coverage[.copilot]?.storeUnreadable == true)
        #expect(failed.index.coverage[.opencode]?.note?.contains("1 previously indexed session was kept") == true)
        #expect(failed.index.coverage[.copilot]?.note?.contains("2 previously indexed sessions were kept") == true)
        let saved = try #require(await TestSandbox.sessionIndexer(cacheDirectory: dir).loadCache())
        #expect(Set(saved.sessions.filter { $0.agent == .opencode || $0.agent == .copilot }.map(\.sessionId)) == held)

        try replaceWithEmptyStore(openCode, schema: "CREATE TABLE session (id TEXT, time_created INTEGER, time_updated INTEGER);")
        try replaceWithEmptyStore(copilot, schema: "CREATE TABLE sessions (id TEXT, updated_at TEXT);")
        let recovered = await indexer.pass(previous: failed.index, historyDays: 7, progress: { _ in })
        #expect(recovered.index.sessions.allSatisfy { $0.agent != .opencode && $0.agent != .copilot },
                "a successful empty query must remove the stale rows")
        #expect(recovered.index.coverage[.opencode]?.storeUnreadable == false)
        #expect(recovered.index.coverage[.copilot]?.storeUnreadable == false)
        let savedAfterRecovery = try #require(await TestSandbox.sessionIndexer(cacheDirectory: dir).loadCache())
        #expect(savedAfterRecovery.sessions.allSatisfy { $0.agent != .opencode && $0.agent != .copilot })
    }
}

// MARK: - The Doctor and the phase line carry it through

@MainActor
@Suite(.sandboxedWrites) struct DegradedStoreReportingTests {
    private func indexWithUnreadableCodex() -> SessionIndex {
        var idx = SessionIndex()
        var cov = SessionCoverage()
        cov.filesIndexed = 1_686
        cov.storeUnreadable = true
        cov.note = CodexSessions.degradedNote(.cannotOpen(code: 14, message: "unable to open database file"), threads: 1_686)
        idx.coverage[.codex] = cov
        return idx
    }

    @Test func theDoctorRaisesItHighAndSaysWhatItCosts() async {
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: indexWithUnreadableCodex(),
                                                     forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        guard let f = findings.first(where: { $0.id == "sessions.store.unreadable.codex" }) else {
            Issue.record("no finding for a store that could not be read; ids: \(findings.map(\.id))")
            return
        }
        #expect(f.severity >= .high)
        #expect(f.agent == .codex)
        #expect(f.detail.contains("cost"), "the finding has to say that cost is among what is missing")
        // No button: Herdway does not reach into another program's database.
        #expect(f.fixes.allSatisfy { !$0.kind.changesLocalState })
    }

    @Test func aReadableStoreRaisesNothing() async {
        var idx = SessionIndex()
        var cov = SessionCoverage()
        cov.filesIndexed = 1_710
        idx.coverage[.codex] = cov
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx, forecasts: [:], bench: [:],
                                                     disk: DiskReport(), environment: [:])
        #expect(!findings.contains { $0.id.hasPrefix("sessions.store.unreadable") })
    }

    @Test func readableIndexAndRecentRolloutDatesRaiseADistinctFinding() async throws {
        var idx = SessionIndex()
        var cov = SessionCoverage()
        cov.filesIndexed = 1
        cov.storeWindowMismatch = true
        cov.note = "Codex's database returned no threads in the window, but 1 rollout file had a recent modification date."
        idx.coverage[.codex] = cov
        idx.priceTableVersion = Pricing.tableVersion

        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx,
                                                     forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        let finding = try #require(findings.first { $0.id == "sessions.store.window-mismatch.codex" })
        #expect(finding.severity >= .high)
        #expect(finding.detail.contains("per-project attribution"))
        #expect(finding.detail.contains("older work"))
        #expect(!findings.contains { $0.id == "sessions.store.unreadable.codex" })
        #expect(SessionIndexer.Pass(index: idx).detail.contains("Codex's database and rollout dates disagree"))
        let model = AppModel()
        model.sessions = idx
        let note = try #require(cov.note)
        #expect(model.diagnosticReportInput(crashes: []).degradedStores == [note])
        let encoded = try #require(SessionIndexer.encodeCache(idx))
        #expect(SessionIndexer.adoptableCache(encoded)?.coverage[.codex]?.storeWindowMismatch == true)

        // A previous build's cache must still decode far enough for builtBy to explain its refusal.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(cov)) as? [String: Any])
        object.removeValue(forKey: "storeWindowMismatch")
        let older = try JSONDecoder().decode(SessionCoverage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.storeWindowMismatch == nil)
    }

    @Test func anIncompleteClaudeWalkRaisesAFindingAndSurvivesTheCache() async throws {
        var idx = SessionIndex()
        var cov = SessionCoverage()
        cov.sourceListingIncomplete = true
        cov.note = "Some Claude Code transcript folders could not be listed. Previously indexed records were kept where available; session, token, cost and project totals may be incomplete or stale. Rescan after folder access returns."
        idx.coverage[.claude] = cov
        idx.priceTableVersion = Pricing.tableVersion

        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx,
                                                     forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        let finding = try #require(findings.first { $0.id == "sessions.source.listing-incomplete.claude" })
        #expect(finding.severity >= .high)
        #expect(finding.detail.contains("stale"))
        #expect(finding.fixes.isEmpty)
        let model = AppModel()
        model.sessions = idx
        #expect(model.diagnosticReportInput(crashes: []).degradedStores == [cov.note])
        let encoded = try #require(SessionIndexer.encodeCache(idx))
        #expect(SessionIndexer.adoptableCache(encoded)?.coverage[.claude]?.sourceListingIncomplete == true)

        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(cov)) as? [String: Any])
        object.removeValue(forKey: "sourceListingIncomplete")
        let older = try JSONDecoder().decode(SessionCoverage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.sourceListingIncomplete == nil)
    }

    @Test func anUnreadableTranscriptRaisesAFindingAndIsIncludedInDiagnostics() async throws {
        var idx = SessionIndex()
        var cov = SessionCoverage()
        cov.sourceReadIncomplete = true
        cov.errors = 1
        cov.note = "1 Claude Code transcript file could not be fully read. Previously indexed records were kept where available; totals may be incomplete or stale."
        idx.coverage[.claude] = cov
        idx.priceTableVersion = Pricing.tableVersion
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: idx,
                                                     forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        let finding = try #require(findings.first { $0.id == "sessions.source.read-incomplete.claude" })
        #expect(finding.severity >= .high)
        #expect(finding.detail.contains("stale"))
        let model = AppModel()
        model.sessions = idx
        #expect(model.diagnosticReportInput(crashes: []).degradedStores == [cov.note])
        let encoded = try #require(SessionIndexer.encodeCache(idx))
        #expect(SessionIndexer.adoptableCache(encoded)?.coverage[.claude]?.sourceReadIncomplete == true)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(cov)) as? [String: Any])
        object.removeValue(forKey: "sourceReadIncomplete")
        let older = try JSONDecoder().decode(SessionCoverage.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.sourceReadIncomplete == nil)
    }

    /// The phase line is what the ready file, `tools/launch_check.sh` and Settings ▸ Diagnostics all read, so
    /// it is where a scan that measured less than it looks like has to say so.
    @Test func thePhaseLineNamesTheStoreItCouldNotRead() {
        let pass = SessionIndexer.Pass(index: indexWithUnreadableCodex(), reindexed: 0, reused: 1_686)
        #expect(pass.detail.contains("Codex"))
        #expect(pass.detail.contains("could not be read"))

        var clean = SessionIndex()
        clean.coverage[.codex] = SessionCoverage()
        #expect(!SessionIndexer.Pass(index: clean, reindexed: 0, reused: 3).detail.contains("could not be read"))
    }
}

// MARK: - A path that names no project is never printed as one

@Suite struct ProjectNameTests {
    /// An empty path resolves against the process's working directory, which for a Finder launch is `/` —
    /// and `/` is what the Overview printed for a machine where 92 % of Codex sessions had reached the cache
    /// with no project path. `"//"` is here because it is the case the emptiness check cannot catch and the
    /// root check must: without the second, a mutation that returned the bare component survived this suite.
    @Test func anEmptyPathHasNoName() {
        #expect(Format.projectName("") == nil)
        #expect(Format.projectName("   ") == nil)
        #expect(Format.projectName("/") == nil)
        #expect(Format.projectName("//") == nil)
        #expect(Format.projectName("///") == nil)
        #expect(Format.projectName("/", fallback: "—") == "—")
    }

    @Test func aRealPathKeepsItsName() {
        #expect(Format.projectName("/Users/you/Desktop/project/SampleApp") == "SampleApp")
        #expect(Format.projectName("/Users/you/Desktop/project/SampleApp/") == "SampleApp")
        #expect(Format.projectName("relative/thing") == "thing")
    }

    /// The sentence keeps its measured share either way; only the name changes.
    @Test func theQuotaSentenceNamesSomethingTrue() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func sentence(project: String?, session: String?) -> String {
            let window = QuotaWindow(agent: .codex, label: "Weekly", usedPercent: 70,
                                     resetsAt: now.addingTimeInterval(3 * 86400), windowSeconds: 604_800,
                                     fetchedAt: now.addingTimeInterval(-240), plan: nil,
                                     source: "~/fixture/quota-cache", note: nil, key: "Weekly")
            let spender = OverviewVerdict.QuotaSpender(project: project, session: session, share: 0.42,
                                                       basis: "the window's tokens")
            let v = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil, contextWindow: 0,
                                          totals: ComparableTotals(), commonDays: 30,
                                          quota: QuotaSnapshot(windows: [window], readAt: now),
                                          spender: spender, now: now)
            return v.sentence(.quota)?.text ?? ""
        }
        let named = sentence(project: "SampleApp", session: "some title")
        #expect(named.contains("went to a session in SampleApp"))
        #expect(named.contains("42%"))

        let byTitle = sentence(project: nil, session: "Audit the feature scripts")
        #expect(!byTitle.contains(" to / "), "the bare root is not a place: \(byTitle)")
        #expect(byTitle.contains("Audit the feature scripts"))
        #expect(byTitle.contains("42%"), "the measured share survives a missing name")

        let anonymous = sentence(project: nil, session: nil)
        #expect(!anonymous.contains(" to / "))
        #expect(anonymous.contains("no project folder recorded"))
        #expect(anonymous.contains("42%"))
    }
}
