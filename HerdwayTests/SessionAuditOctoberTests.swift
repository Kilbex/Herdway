import Testing
import Foundation
import SQLite3
@testable import Herdway

@Suite(.sandboxedWrites)
struct SessionAuditOctoberTests {
    private func execute(_ sql: String, at url: URL) throws {
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { sqlite3_close(database) }
        try #require(opened == SQLITE_OK)
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test func codexMetadataChangesReindexAnUnchangedRollout() async throws {
        let root = TestSandbox.tempDirectory("codex-metadata-invalidation")
        let home = root.appending(path: "codex")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let rollout = home.appending(path: "rollout-metadata.jsonl")
        let now = Int(Date().timeIntervalSince1970)
        let created = now - 21 * 86_400, updated = now - 20 * 86_400
        let newCreated = created - 86_400, newUpdated = updated + 2 * 86_400
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(created)))
        let lines = [
            #"{"type":"session_meta","payload":{"id":"metadata","timestamp":"\#(stamp)","cwd":"/work"}}"#,
            #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":20,"output_tokens":10},"last_token_usage":{"input_tokens":100,"total_tokens":110}}}}"#
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: rollout, atomically: true, encoding: .utf8)
        let fileFingerprint = SessionIndexer.fingerprint(rollout)
        let database = home.appending(path: "state_5.sqlite")
        try execute("""
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, created_at INTEGER, updated_at INTEGER,
                                  cwd TEXT, title TEXT, model TEXT, git_branch TEXT);
            INSERT INTO threads VALUES ('metadata', '\(rollout.path)', \(created), \(updated),
                                        '/work', 'A session', 'gpt-5.5', 'main');
            """, at: database)
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: root.appending(path: "cache"),
                                     claudeProjectsRoot: root.appending(path: "absent-claude/projects"), codexHome: home,
                                     antigravityRoots: [root.appending(path: "absent-antigravity")],
                                     openCodeDatabase: root.appending(path: "absent-opencode.db"),
                                     copilotDatabase: root.appending(path: "absent-copilot.db"),
                                     cursorUserDirectory: root.appending(path: "none-cursor"), audit: .off)
        let first = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        let initial = try #require(first.index.sessions.first { $0.sessionId == "metadata" })
        #expect(initial.gitBranch == "main")
        #expect(initial.startedAt == Date(timeIntervalSince1970: Double(created)))
        #expect(initial.endedAt == Date(timeIntervalSince1970: Double(updated)))
        #expect(!initial.transcriptFullyParsed, "a tail-read thread keeps the row's dates")
        let unchanged = await indexer.pass(previous: first.index, historyDays: 90, progress: { _ in })
        #expect(unchanged.reindexed == 0 && unchanged.reused == 1)

        try execute("UPDATE threads SET git_branch = 'feature/check' WHERE id = 'metadata';", at: database)
        let branchChanged = await indexer.pass(previous: unchanged.index, historyDays: 90, progress: { _ in })
        #expect(branchChanged.reindexed == 1 && branchChanged.reused == 0)
        #expect(branchChanged.index.sessions.first { $0.sessionId == "metadata" }?.gitBranch == "feature/check")

        try execute("UPDATE threads SET created_at = \(newCreated) WHERE id = 'metadata';", at: database)
        let creationChanged = await indexer.pass(previous: branchChanged.index, historyDays: 90, progress: { _ in })
        #expect(creationChanged.reindexed == 1 && creationChanged.reused == 0)
        #expect(creationChanged.index.sessions.first { $0.sessionId == "metadata" }?.startedAt == Date(timeIntervalSince1970: Double(newCreated)))

        try execute("UPDATE threads SET updated_at = \(newUpdated) WHERE id = 'metadata';", at: database)
        let updateChanged = await indexer.pass(previous: creationChanged.index, historyDays: 90, progress: { _ in })
        let refreshed = try #require(updateChanged.index.sessions.first { $0.sessionId == "metadata" })
        #expect(updateChanged.reindexed == 1 && updateChanged.reused == 0)
        #expect(refreshed.startedAt == Date(timeIntervalSince1970: Double(newCreated)))
        #expect(refreshed.endedAt == Date(timeIntervalSince1970: Double(newUpdated)))
        #expect(SessionIndexer.fingerprint(rollout) == fileFingerprint, "only the state row changed")
    }

    @Test func claudeToolInputCannotChangeTheRecordSpeaker() throws {
        let input = #"{"type":"user","tool_use_id":"embedded","value":"payload"}"#
        let assistant = SaidFixtures.claudeReply("Done", tool: (name: "mcp__store__save", input: input))
        let url = SaidFixtures.write([assistant])
        let record = try #require(ClaudeTranscripts.parse(url))
        #expect(record.usage.input == 3)
        #expect(record.usage.cacheRead == 40_000)
        #expect(record.usage.output == 120)
        #expect(record.turns == 1)
        #expect(record.toolCalls["mcp__store__save"] == 1)

        let timeline = RequestTimeline.build(for: record, calibration: ToolTokenCalibration())
        #expect(timeline.points.count == 1)
        #expect(timeline.points.first?.context == 40_003)
    }

    @Test func claudePromptMetadataCannotChangeTheRecordSpeaker() throws {
        let line = #"{"type":"user","sessionId":"s1","timestamp":"2026-09-30T10:00:00.000Z","message":{"role":"user","content":[{"type":"text","text":"Count this prompt","metadata":{"type":"assistant"}}]}}"#
        let url = SaidFixtures.write([line])
        let record = try #require(ClaudeTranscripts.parse(url))
        #expect(record.userMessages == 1)
        #expect(record.firstPrompt == "Count this prompt")
        #expect(record.turns == 0)
    }

    /// Codex carries a tool's JSON arguments as a string. An ASCII-only argument encoder writes \uXXXX
    /// escapes, whose backslashes the rollout encoder escapes again. The raw prefilter must retain every
    /// record whose decoded argument values match, including surrogate pairs and escaped whitespace.
    @Test func codexSearchFindsUnicodeEscapesInsideJSONArguments() throws {
        let cases: [(query: String, text: String)] = [
            ("café", "the café is open"),
            ("ok 🚀", "all ok 🚀 shipped"),
            ("锁文件", "检查锁文件"),
            ("32 GB", "only 32\u{202F}GB left"),
            ("first second", "first\u{2003}second")
        ]
        for (index, fixture) in cases.enumerated() {
            let arguments = "{\"text\":" + SaidFixtures.asciiJS(fixture.text) + "}"
            let line = SaidFixtures.codexCall("write", arguments: arguments)
            let query = try #require(TranscriptSearch.Query(fixture.query, includeTools: true))
            let segments = TranscriptSearch.codexSegments(Data(line.utf8), includeTools: true)
            #expect(segments.contains { TranscriptSearch.find(query, in: $0.text) != nil })
            #expect(query.transcript.matches(Data(line.utf8)), "raw prefilter must retain \(fixture.query)")

            let url = SaidFixtures.write([line], "nested-escape-\(index).jsonl")
            let result = try SaidFixtures.search(url, agent: .codex, for: fixture.query, tools: true)
            #expect(result.total == 1)
            #expect(result.passages.first?.speaker == .toolCall("write"))
        }
    }

    @Test func codexSearchFindsNestedHTMLSafeEscapes() throws {
        let arguments = #"{"text":"x \u003cnode\u003e \u0026 done"}"#
        let line = SaidFixtures.codexCall("write", arguments: arguments)
        let url = SaidFixtures.write([line])
        let result = try SaidFixtures.search(url, agent: .codex, for: "<node> & done", tools: true)
        #expect(result.total == 1)
        #expect(result.passages.first?.snippet.match == "<node> & done")
    }

    @Test func codexSearchFindsUnicodeEscapedASCIIWhitespace() throws {
        for escape in [#"\u0009"#, #"\u000a"#, #"\u000A"#, #"\u0020"#] {
            let arguments = "{\"text\":\"first" + escape + "second\"}"
            let line = SaidFixtures.codexCall("write", arguments: arguments)
            let query = try #require(TranscriptSearch.Query("first second", includeTools: true))
            #expect(query.transcript.matches(Data(line.utf8)), "nested \(escape)")
            let url = SaidFixtures.write([line])
            let result = try SaidFixtures.search(url, agent: .codex, for: "first second", tools: true)
            #expect(result.total == 1, "nested \(escape)")
            #expect(result.passages.first?.snippet.match == "first second")
        }
    }
}

@Suite(.sandboxedWrites)
struct ClaudeTranscriptEnvelopeTests {
    private func spaced(_ line: String) -> String {
        line.replacingOccurrences(of: "\":", with: "\" : ")
    }

    @Test func whitespaceDoesNotDiscardRequestsPromptsResultsOrTitles() throws {
        let lines = [SaidFixtures.claudePrompt("Read the file"),
                     SaidFixtures.claudeReply("Reading", tool: (name: "Read", input: #"{"file_path":"/w/flock-notes/a.swift"}"#)),
                     SaidFixtures.claudeToolResult("file contents"),
                     SaidFixtures.claudeBookkeeping("ai-title", "aiTitle", "The recorded title")].map(spaced)
        let record = try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines)))
        #expect(record.userMessages == 1 && record.firstPrompt == "Read the file")
        #expect(record.turns == 1 && record.usage.input == 3 && record.usage.output == 120)
        #expect(record.toolCalls["Read"] == 1 && record.toolResultChars["Read"] == 13)
        #expect(record.title == "The recorded title")
        #expect(record.endedAt == SaidFixtures.date(2))
        let timeline = RequestTimeline.build(for: record, calibration: ToolTokenCalibration())
        #expect(timeline.points.map(\.context) == [40_003])
    }

    @Test func nestedRecordKindsCannotTurnBookkeepingIntoABilledRequest() throws {
        let example = SaidFixtures.claudeReply("An example")
            .replacingOccurrences(of: #""type":"assistant","uuid""#, with: #""type":"progress","example":{"type":"assistant"},"uuid""#)
        let record = try #require(ClaudeTranscripts.parse(SaidFixtures.write([example])))
        #expect(record.turns == 0 && record.usage.total == 0)
    }

    @Test func nestedToolResultIdentifiersCannotDiscardAHumanPrompt() throws {
        let line = #"{"type":"user","sessionId":"s1","message":{"role":"user","content":[{"type":"text","text":"Count this prompt","metadata":{"tool_use_id":"example"}}]}}"#
        let record = try #require(ClaudeTranscripts.parse(SaidFixtures.write([line])))
        #expect(record.userMessages == 1 && record.firstPrompt == "Count this prompt")
    }

    @Test func branchMetadataMustBelongToTheEnvelopeAndAcceptWhitespace() throws {
        #expect(ClaudeTranscripts.isCopiedBranchRecord(Data(#"{"forkedFrom":{"sessionId":"legacy-source"}}"#.utf8)))
        #expect(!ClaudeTranscripts.isCopiedBranchRecord(Data(#"{"forkedFrom":null}"#.utf8)))
        let call = SaidFixtures.claudeReply("Writing", tool: (name: "Write", input:
            #"{"file_path":"/w/flock-notes/a.swift","content":"hello","example":{"forkedFrom":{"sessionId":"old","messageUuid":"m"}}}"#))
        let result = SaidFixtures.claudeToolResult("File created")
            .replacingOccurrences(of: #""toolUseResult":{"stdout":"File created","stderr":"","interrupted":false}"#,
                                  with: #""toolUseResult":{"type":"create","filePath":"/w/flock-notes/a.swift","content":"hello\n"}"#)
        for addWhitespace in [false, true] {
            let own = [call, result].map { addWhitespace ? spaced($0) : $0 }
            let record = try #require(ClaudeTranscripts.parse(SaidFixtures.write(own)))
            #expect(record.turns == 1 && record.toolCalls["Write"] == 1)
            #expect(record.fileEdits?["/w/flock-notes/a.swift"]?.creates == 1)
            let details = EditRecords.load(path: "/w/flock-notes/a.swift", sessions: [record])
            #expect(details.records.count == 1)

            let copied = [call, result].map {
                let marked = "{\"forkedFrom\":{\"sessionId\":\"source\",\"messageUuid\":\"m\"}," + $0.dropFirst()
                return addWhitespace ? spaced(marked) : marked
            }
            let branch = try #require(ClaudeTranscripts.parse(SaidFixtures.write(copied)))
            #expect(branch.turns == 0 && branch.usage.total == 0)
            #expect(branch.fileEdits?.isEmpty == true)
            #expect(EditRecords.load(path: "/w/flock-notes/a.swift", sessions: [branch]).records.isEmpty)
            #expect(branch.startedAt == SaidFixtures.date(2))
        }
    }

    @Test func toolResultDatesComeFromTheEnvelope() throws {
        let result = SaidFixtures.claudeToolResult("done")
            .replacingOccurrences(of: #""type":"tool_result""#,
                                  with: #""timestamp":"2099-01-01T00:00:00.000Z","type":"tool_result""#)
        for addWhitespace in [false, true] {
            let line = addWhitespace ? spaced(result) : result
            #expect(ClaudeTranscripts.timestamp(in: Data(line.utf8)) == SaidFixtures.date(2))
            let record = try #require(ClaudeTranscripts.parse(SaidFixtures.write([
                SaidFixtures.claudeReply("Working", tool: (name: "Read", input: "{}")), line
            ])))
            #expect(record.endedAt == SaidFixtures.date(2))
        }
    }

    @Test func forkBoundaryRequiresTheActualToolUseIdentifier() throws {
        let unrelated = SaidFixtures.claudeReply("Before the fork", tool: (name: "Write", input: #"{"id":"toolu_flock2"}"#))
        let spawn = SaidFixtures.claudeReply("Spawn", tool: (name: "Agent", input: "{}"), minute: 2)
        let own = SaidFixtures.claudeReply("The child's request", minute: 3)
        for addWhitespace in [false, true] {
            let lines = [unrelated, spawn, own].map { addWhitespace ? spaced($0) : $0 }
            let url = SaidFixtures.write(lines, "agent-child.jsonl", in: TestSandbox.tempDirectory("fork-envelope"))
            try #"{"agentType":"fork","isFork":true,"toolUseId":"toolu_flock2"}"#
                .write(to: url.deletingPathExtension().appendingPathExtension("meta.json"), atomically: true, encoding: .utf8)
            #expect(ClaudeTranscripts.forkSpawnRecord(in: url, toolUseId: "toolu_flock2") == 2)
            let record = try #require(ClaudeTranscripts.parse(url, child: .init(parentSessionId: "s1", workflowRunId: nil)))
            #expect(record.turns == 1 && record.usage.output == 120)
            #expect(record.startedAt == SaidFixtures.date(3))
        }
    }

    @Test func conversationAndTransientMarkersMustBelongToTheirRecords() {
        #expect(!ClaudeTranscripts.joinsConversation(Data(#"{"type":"progress","data":{"parentUuid":"example"}}"#.utf8)))
        #expect(ClaudeTranscripts.joinsConversation(Data(#"{"type":"system","parentUuid":null}"#.utf8)))
        let real = #"{"type" : "attachment","attachment" : {"type" : "total_tokens_reminder"}}"#
        #expect(ClaudeTranscripts.isTransientAttachment(Data(real.utf8)))
        let example = #"{"type":"attachment","attachment":{"type":"edited_text_file","example":{"type":"total_tokens_reminder"}}}"#
        #expect(!ClaudeTranscripts.isTransientAttachment(Data(example.utf8)))
    }

    @Test func timelineKeepsSpacedSystemNotesAndRealAttachmentsWithNestedExamples() throws {
        let system = spaced(#"{"type":"system","parentUuid":"p","content":"Remember the changed environment settings."}"#)
        let attachment = #"{"type":"attachment","parentUuid":"p","attachment":{"type":"edited_text_file","snippet":"The file was updated by the user.","example":{"type":"total_tokens_reminder"}}}"#
        let later = SaidFixtures.claudeReply("Following up", minute: 3)
            .replacingOccurrences(of: #""input_tokens":3"#, with: #""input_tokens":1003"#)
        let record = try #require(ClaudeTranscripts.parse(SaidFixtures.write([
            SaidFixtures.claudeReply("Started"), system, attachment, later
        ])))
        let timeline = RequestTimeline.build(for: record, calibration: ToolTokenCalibration())
        let point = try #require(timeline.points.last)
        #expect(point.parts.contains { $0.kind == .injected && $0.label == "system" && $0.tokens > 0 })
        #expect(point.parts.contains { $0.kind == .injected && $0.label == "edited_text_file" && $0.tokens > 0 })
    }
}
