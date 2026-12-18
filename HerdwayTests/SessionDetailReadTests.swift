import Darwin
import Foundation
import SQLite3
import Testing
@testable import Herdway

/// Controlled event ledgers are the oracle. These fixtures never access the user's agent stores.
@Suite(.sandboxedWrites)
struct SessionDetailReadTests {
    // Synthetic records using the durable shapes in Codex rust-v0.163.0: protocol/src/{protocol,
    // models,items}.rs and ext/items/src/lib.rs. None of these records is an edit or a turn ending.
    // Keep the full world-state snapshot first to reproduce the reported failure at record 5.
    static let contextRecords = [
        #"{"type":"world_state","payload":{"full":true,"state":{"model":"gpt-5.5","agents_md":{},"permissions":{"instructions":"Context only"}}}}"#,
        #"{"type":"world_state","payload":{"full":false,"state":{"agents_md":null}}}"#,
        #"{"type":"token_usage_record","payload":{"thread_id":"parent","turn_id":"turn","session_id":"session","root_turn_id":"turn","response_id":"response","usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100,"reasoning_output_tokens":20,"total_tokens":1100},"turn_token_usage":{"input_tokens":1000,"output_tokens":100},"thread_token_usage":{"input_tokens":1000,"output_tokens":100}}}"#,
        #"{"type":"response_item","payload":{"type":"additional_tools","role":"developer","tools":[{"type":"function","name":"read_file","parameters":{"type":"object"}}]}}"#,
        #"{"type":"response_item","payload":{"type":"agent_message","author":"child","recipient":"parent","content":[{"type":"input_text","text":"Progress update"}]}}"#,
        #"{"type":"event_msg","payload":{"type":"thread_goal_updated","threadId":"parent","goal":{"threadId":"parent","objective":"Finish the task","status":"active","tokensUsed":100,"timeUsedSeconds":5,"createdAt":1,"updatedAt":2}}}"#,
        #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"SubAgentActivity","id":"activity","kind":"started","agent_thread_id":"child","agent_path":"/root/child","model":"gpt-5.5","reasoning_effort":"high"}}}"#,
        #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension","kind":"web.search","id":"search","query":"Swift","action":{"type":"search","query":"Swift"},"results":[]}}}"#,
        #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension","kind":"clock.sleep","id":"sleep","durationMs":1000}}}"#,
        #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension","kind":"image_gen.generation","id":"image","status":"completed","revisedPrompt":"A square","result":"cG5n"}}}"#
    ]

    struct Home {
        let root = TestSandbox.tempDirectory("selected-details")
        var codex: URL { root.appending(path: "codex") }
        var cache: URL { root.appending(path: "cache") }
        var db: URL { codex.appending(path: "state_5.sqlite") }
        var rollout: URL { codex.appending(path: "sessions/parent.jsonl") }

        func indexer(audit: SessionAudit.Policy = .off) -> SessionIndexer {
            TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: root.appending(path: "absent-claude/projects"),
                           codexHome: codex, antigravityRoots: [root.appending(path: "absent-antigravity")],
                           openCodeDatabase: root.appending(path: "absent-open.db"), copilotDatabase: root.appending(path: "absent-copilot.db"),
                           cursorUserDirectory: root.appending(path: "absent-cursor"), audit: audit)
        }

        func sql(_ text: String, at database: URL? = nil) throws {
            var handle: OpaquePointer?
            guard sqlite3_open_v2((database ?? db).path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            defer { sqlite3_close(handle) }
            guard sqlite3_exec(handle, text, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        }

        func write(extra: Data? = nil, paddingBytes: Int = 300_000, ageDays: Int = 21, paddingRecordBytes: Int = 300_000,
                   beforeCommand: [String] = []) throws {
            try FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            // The thread was last updated `ageDays` ago and its transcript starts when the row says it was created.
            // A full read dates the session from the transcript, and a fixed date there aged out of the 60-day
            // command count on 21 November 2026.
            let updated = Int(Date().addingTimeInterval(-Double(ageDays) * 86400).timeIntervalSince1970)
            let started = Date(timeIntervalSince1970: TimeInterval(updated - 600)).ISO8601Format(.init(includingFractionalSeconds: true))
            // Event ledger: two changed files, one declined edit, one force-push, one user interruption.
            // Facts precede the tail; a usable final counter prevents automatic fallback from hiding the gap.
            var lines = [
                #"{"type":"session_meta","payload":{"id":"parent","cwd":"/work/app","timestamp":""# + started + #""}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"add-a","type":"FileChange","status":"completed","changes":{"Sources/A.swift":{"type":"add","content":"a\nb\n"}}}}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"update-b","type":"FileChange","status":"completed","changes":{"Sources/B.swift":{"type":"update","unified_diff":"@@ -1 +1,2 @@\n-old\n+new\n+second\n"}}}}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"denied","type":"FileChange","status":"declined","changes":{"denied.swift":{"type":"update","unified_diff":""}}}}}"#,
                #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"push","type":"CommandExecution","status":"completed","command":["git","push","--force"],"cwd":"file:///work/app"}}}"#,
                #"{"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#
            ]
            lines.insert(contentsOf: beforeCommand, at: 4)
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: rollout)
            let handle = try FileHandle(forWritingTo: rollout)
            defer { try? handle.close() }
            try handle.seekToEnd()
            if let extra { try handle.write(contentsOf: extra); try handle.write(contentsOf: Data([10])) }
            var remaining = paddingBytes
            while remaining > 0 {
                let n = min(remaining, paddingRecordBytes)
                try handle.write(contentsOf: Data((#"{"type":"response_item","payload":{"type":"reasoning","text":""# + String(repeating: "x", count: n) + #""}}"# + "\n").utf8))
                remaining -= n
            }
            try handle.write(contentsOf: Data(#"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100,"reasoning_output_tokens":20,"total_tokens":1100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100,"total_tokens":1100}}}}"#.utf8))
            try sql("""
                CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, created_at INTEGER, updated_at INTEGER,
                  cwd TEXT, title TEXT, tokens_used INTEGER, model TEXT, source TEXT, cli_version TEXT, thread_source TEXT);
                INSERT INTO threads VALUES ('parent', '\(rollout.path)', \(updated - 600), \(updated), '/work/app', 'Recover my change',
                  1100, 'gpt-5.5', 'cli', '0.150.0', 'user');
                """)
        }

        /// A Zstandard frame with raw blocks, so the same ledger can exercise archived rollouts
        /// without requiring a compressor in the test environment. The database keeps its .jsonl path.
        func archiveRollout() throws {
            let content = try Data(contentsOf: rollout)
            var frame = Data([0x28, 0xB5, 0x2F, 0xFD, 0xA0]) // Single segment, 4-byte content size.
            var size = UInt32(content.count).littleEndian
            withUnsafeBytes(of: &size) { frame.append(contentsOf: $0) }
            for start in stride(from: 0, to: content.count, by: 128 << 10) {
                let end = min(start + (128 << 10), content.count)
                let header = ((end - start) << 3) | (end == content.count ? 1 : 0)
                frame.append(contentsOf: [UInt8(truncatingIfNeeded: header), UInt8(truncatingIfNeeded: header >> 8), UInt8(truncatingIfNeeded: header >> 16)])
                frame.append(content[start..<end])
            }
            try frame.write(to: rollout.appendingPathExtension("zst"))
            try FileManager.default.removeItem(at: rollout)
        }
    }

    private final class Switch: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    @MainActor @Test func aSameSizeTranscriptRewriteInvalidatesAnActiveSearch() async throws {
        let home = Home()
        let prompt = #"{"type":"event_msg","payload":{"type":"user_message","message":"needle"}}"#
        try home.write(extra: Data(prompt.utf8))
        let indexer = home.indexer()
        let first = await indexer.index(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        let before = try #require(first.sessions.first)
        let controller = TranscriptSearchController()
        controller.start(try #require(TranscriptSearch.Query("needle")), scope: first.sessions)
        await controller.settled()
        #expect(controller.result(for: before)?.total == 1)

        let modified = try #require(FS.modificationDate(home.rollout))
        let rewritten = try String(contentsOf: home.rollout, encoding: .utf8).replacingOccurrences(of: "needle", with: "absent")
        try rewritten.write(to: home.rollout, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified.addingTimeInterval(2)], ofItemAtPath: home.rollout.path)
        let second = await indexer.index(previous: first, historyDays: 90, progress: { _ in })
        let after = try #require(second.sessions.first)
        #expect(before.searchBytes == after.searchBytes)
        controller.rescope(second.sessions)
        await controller.settled()
        #expect(controller.result(for: after)?.total == 0)
    }

    @Test(arguments: ["token_count", "task_complete", "turn_aborted"])
    func eventNamesInsidePayloadsDoNotHideRecordedOutcomes(_ name: String) throws {
        let home = Home()
        let extra = [
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"extra-file","type":"FileChange","status":"completed","changes":{"\#(name)":{"type":"add","content":"\#(name)"}}}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_completed","item":{"id":"extra-command","type":"CommandExecution","status":"completed","command":["git","push","--force","\#(name)"],"cwd":"file:///work/app"}}}"#,
            #"{"type":"event_msg","payload":{"type":"task_complete","error":{"codex_error_info":"server_overloaded","message":"\#(name)"}}}"#
        ].joined(separator: "\n")
        try home.write(extra: Data(extra.utf8), paddingBytes: 0)
        let thread = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        for bounded in [false, true] {
            let result = CodexSessions.indexed(thread, readInFull: true,
                detailControl: bounded ? .init(length: UInt64(FS.fileSize(home.rollout))) : nil)
            let record = try #require(result.record)
            #expect(result.detailFailure == nil && !result.readFailed)
            #expect(record.transcriptFullyParsed)
            #expect(record.filesChanged == 3)
            #expect(record.fileEdits?["/work/app/\(name)"]?.creates == 1)
            #expect(record.commandCounts?["gitPushForce"] == 2)
            #expect(record.endings?.map(\.kind) == [.stoppedByYou, .overloaded])
        }
    }

    @Test(arguments: ["token_count", "session_meta", "turn_context"])
    func eventNamesInToolOutputAndRepliesRemainContent(_ name: String) throws {
        let home = Home()
        let lines = [
            #"{"type":"session_meta","payload":{"id":"parent","cwd":"/work/app"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"read_file","call_id":"read","arguments":"{}"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call_output","call_id":"read","output":"\#(name)"}}"#,
            #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"\#(name)"}]}}"#
        ]
        try home.write(paddingBytes: 0)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: home.rollout)
        let thread = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        for bounded in [false, true] {
            let result = CodexSessions.indexed(thread, readInFull: true,
                detailControl: bounded ? .init(length: UInt64(FS.fileSize(home.rollout))) : nil)
            let record = try #require(result.record)
            #expect(result.detailFailure == nil && !result.readFailed)
            #expect(record.toolResultChars["read_file"] == name.count)
            #expect(record.turns == 1 && record.lastReplyLine == 4)
        }
    }

    @Test func startedItemsAreNotCompletedChangesOrExecutions() throws {
        let home = Home()
        let extra = [
            #"{"type":"event_msg","payload":{"type":"item_started","item":{"id":"pending-file","type":"FileChange","auto_approved":true,"changes":{"Pending.swift":{"type":"add","content":"pending"}}}}}"#,
            #"{"type":"event_msg","payload":{"type":"item_started","item":{"id":"pending-command","type":"CommandExecution","status":"in_progress","command":["rm","-rf","dist"],"cwd":"file:///work/app"}}}"#
        ].joined(separator: "\n")
        try home.write(extra: Data(extra.utf8), paddingBytes: 0)
        let thread = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        let result = CodexSessions.indexed(thread, readInFull: true,
            detailControl: .init(length: UInt64(FS.fileSize(home.rollout))))
        let record = try #require(result.record)
        #expect(result.detailFailure == nil && !result.readFailed)
        #expect(record.fileEdits?["/work/app/Pending.swift"] == nil)
        #expect(record.commandCounts == ["gitPushForce": 1])
        #expect(record.commandNotes?.contains { $0.kind == .recursiveDelete } == false)
    }

    @Test func legacyCommandsUseTheTurnFolderUnlessTheCallOverridesIt() throws {
        let home = Home()
        let lines = [
            #"{"type":"session_meta","payload":{"id":"parent","cwd":"/work/app"}}"#,
            #"{"type":"turn_context","payload":{"cwd":"/tmp/build"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"direct","arguments":"{\"cmd\":\"rm -rf dist\"}"}}"#,
            #"{"type":"response_item","payload":{"type":"custom_tool_call","name":"exec","call_id":"named","input":"await tools.exec_command({cmd: 'rm -rf dist'})"}}"#,
            #"{"type":"response_item","payload":{"type":"function_call","name":"exec_command","call_id":"override","arguments":"{\"cmd\":\"rm -rf dist\",\"workdir\":\"/work/app\"}"}}"#
        ]
        try home.write(paddingBytes: 0)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: home.rollout)
        let thread = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        for bounded in [false, true] {
            let result = CodexSessions.indexed(thread, readInFull: true,
                detailControl: bounded ? .init(length: UInt64(FS.fileSize(home.rollout))) : nil)
            let record = try #require(result.record)
            #expect(result.detailFailure == nil && !result.readFailed)
            #expect(record.commandNotes?.map(\.places) == [[.temporary], [.temporary], [.insideProject]])
            #expect(record.commandNotes?.map(\.named) == [false, true, false])
        }
    }

    @Test(arguments: [false, true], [false, true])
    func oldSessionRecoversTheDeclaredFactsAndSurvivesScanAndRelaunch(withContextRecords: Bool, compressed: Bool) async throws {
        let home = Home(); try home.write(beforeCommand: withContextRecords ? Self.contextRecords : [])
        if compressed { try home.archiveRollout() }
        let indexer = home.indexer()
        let original = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        let selected = try #require(original.index.record(id: "codex|parent"))
        #expect(!selected.transcriptFullyParsed && selected.fileEdits == nil && selected.endings == nil)
        let result = await indexer.loadDetails(for: selected, previous: original.index, progress: { _ in })
        guard case .loaded(let enriched, let revision, let readAt) = result else { Issue.record("Expected full details: \(result)"); return }
        let r = try #require(enriched.record(id: selected.id))
        #expect(revision > original.revision)
        #expect(r.transcriptFullyParsed && r.detailsReadAt == readAt)
        #expect(r.usage.input == 600 && r.usage.cacheRead == 400 && r.usage.output == 100 && r.usage.reasoning == 20)
        #expect(r.filesChanged == 2 && r.fileEdits?.count == 3)
        #expect(r.fileEdits?["/work/app/Sources/A.swift"]?.createdLines == 2)
        #expect(r.fileEdits?["/work/app/Sources/B.swift"]?.linesAdded == 2)
        #expect(r.fileEdits?["/work/app/Sources/B.swift"]?.linesRemoved == 1)
        #expect(r.fileEdits?["/work/app/denied.swift"]?.failed == 1)
        #expect(r.endings?.map(\.kind) == [.stoppedByYou])
        #expect(r.commandCounts == ["gitPushForce": 1])
        #expect(enriched.coverage[.codex]?.recordsPartiallyRead == 0)
        #expect(enriched.indexedAt == original.index.indexedAt, "reading one session does not certify another whole-index scan")
        // Deliberately hand the actor the older snapshot: its accepted revision must win.
        let scan = await indexer.pass(previous: original.index, historyDays: 90, progress: { _ in })
        #expect(scan.index.record(id: selected.id)?.fileEdits == r.fileEdits)
        #expect(scan.index.record(id: selected.id)?.detailsReadAt == readAt)
        let relaunched = home.indexer(audit: .standard)
        let cached = try #require(await relaunched.loadCache())
        #expect(cached.record(id: selected.id)?.detailsReadAt == readAt)
        let audited = await relaunched.pass(previous: cached, historyDays: 90, progress: { _ in })
        #expect(audited.index.record(id: selected.id)?.fileEdits == r.fileEdits)
        #expect(audited.index.record(id: selected.id)?.transcriptFullyParsed == true)
    }

    @Test(arguments: contextRecords)
    func contextRecordsDoNotHideOutcomesOrDuplicateUsage(_ context: String) throws {
        let home = Home(); try home.write(paddingBytes: 0, beforeCommand: [context])
        let thread = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        // The same ledger must be recovered by both the background scan and the selected detail read.
        for bounded in [false, true] {
            let result = CodexSessions.indexed(thread, readInFull: true,
                detailControl: bounded ? .init(length: UInt64(FS.fileSize(home.rollout))) : nil)
            #expect(result.detailFailure == nil && !result.readFailed)
            let record = try #require(result.record)
            #expect(record.transcriptFullyParsed)
            #expect(record.filesChanged == 2 && record.fileEdits?.count == 3)
            #expect(record.commandCounts == ["gitPushForce": 1])
            #expect(record.commandNotes?.map(\.record) == [6])
            #expect(record.endings?.map(\.kind) == [.stoppedByYou])
            #expect(record.endings?.map(\.record) == [7])
            #expect(record.usage.input == 600 && record.usage.cacheRead == 400 && record.usage.output == 100 && record.usage.reasoning == 20)
            #expect(record.turns == 0 && record.userMessages == 0 && record.toolCalls.isEmpty)
        }
    }

    @Test func recentLargeSessionNeedsTheExplicitFullReadToo() async throws {
        let home = Home(); try home.write(paddingBytes: 60_100_000, ageDays: 1)
        let t = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        let partial = try #require(CodexSessions.indexed(t).record)
        #expect(!partial.transcriptFullyParsed && partial.fileEdits == nil)
        let built = CodexSessions.indexed(t, readInFull: true, detailControl: .init(length: UInt64(FS.fileSize(home.rollout))))
        #expect(!built.readFailed && built.detailFailure == nil)
        #expect(built.record?.filesChanged == 2 && built.record?.commandCounts == ["gitPushForce": 1])
    }

    @Test func childAndForkReplayAndDuplicateCompletedItemsDoNotBecomeOwnEdits() throws {
        for fork in [false, true] {
            let root = TestSandbox.tempDirectory("detail-replay")
            let url = root.appending(path: "child.jsonl")
            let parentKey = fork ? "forked_from_id" : "parent_thread_id"
            let inherited = #"{"timestamp":"2026-09-22T10:00:00.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"id":"inherited","type":"FileChange","status":"completed","changes":{"Parent.swift":{"type":"add","content":"parent\n"}}}}}"#
            let own = #"{"timestamp":"2026-09-22T10:00:04.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"id":"own","type":"FileChange","status":"completed","changes":{"Child.swift":{"type":"add","content":"child\n"}}}}}"#
            let lines = [
                #"{"timestamp":"2026-09-22T10:00:00.000Z","type":"session_meta","payload":{"id":"child","cwd":"/work/app","timestamp":"2026-09-22T10:00:00.000Z","\#(parentKey)":"parent"}}"#,
                inherited,
                #"{"timestamp":"2026-09-22T10:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100,"total_tokens":1100},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400,"output_tokens":100}}}}"#,
                #"{"type":"inter_agent_communication_metadata"}"#,
                own, own,
                #"{"timestamp":"2026-09-22T10:00:05.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1100,"cached_input_tokens":440,"output_tokens":110,"total_tokens":1210},"last_token_usage":{"input_tokens":100,"cached_input_tokens":40,"output_tokens":10}}}}"#
            ]
            let text = (lines.joined(separator: "\n") + "\n")
                .replacingOccurrences(of: "\"timestamp\":\"", with: "\"timestamp\" : \"")
            try Data(text.utf8).write(to: url)
            let t = CodexSessions.Thread(id: "child", rolloutPath: url.path, createdAt: Date(), updatedAt: Date(), cwd: "/work/app", title: "child", tokensUsed: 1210,
                                         model: nil, gitBranch: nil, cliVersion: nil, firstUserMessage: "", archived: false, isSubagent: !fork, source: "cli")
            let built = CodexSessions.indexed(t, readInFull: true, detailControl: .init(length: UInt64(FS.fileSize(url))))
            let r = try #require(built.record)
            #expect(built.detailFailure == nil && !built.readFailed)
            #expect(r.fileEdits?.keys.sorted() == ["/work/app/Child.swift"])
            #expect(r.fileEdits?["/work/app/Child.swift"]?.creates == 1)
            #expect(r.usage.input == 60 && r.usage.cacheRead == 40 && r.usage.output == 10)
        }
    }

    @Test func boundedReaderHonorsExactRecordCeilingAndCapturedLength() throws {
        let root = TestSandbox.tempDirectory("bounded-records")
        let url = root.appending(path: "lines.jsonl")
        for n in [7, 8, 9] {
            try Data((String(repeating: "x", count: n) + "\nnext\n").utf8).write(to: url)
            var lines: [Data] = []
            let result = JSONL.boundedLines(at: url, control: .init(length: UInt64(FS.fileSize(url)), maxRecordBytes: 8, chunkSize: 3)) { lines.append($0); return true }
            #expect(result == (n <= 8 ? .complete : .oversizedRecord))
            #expect(lines.count == (n <= 8 ? 2 : 0))
        }
        try Data("first\nsecond\n".utf8).write(to: url)
        var seen: [String] = []
        let captured = JSONL.boundedLines(at: url, control: .init(length: 6, chunkSize: 2)) { seen.append(String(decoding: $0, as: UTF8.self)); return true }
        #expect(captured == .complete && seen == ["first"])
        let short = JSONL.boundedLines(at: url, control: .init(length: 50)) { _ in true }
        #expect(short == .readFailed)
    }

    @Test func boundedCancellationStopsBeforeDeliveringAnotherRecord() throws {
        let url = TestSandbox.tempDirectory("cancel-read").appending(path: "read.jsonl")
        try Data("one\ntwo\nthree\n".utf8).write(to: url)
        let cancelled = Switch()
        var seen = 0
        let result = JSONL.boundedLines(at: url, control: .init(length: UInt64(FS.fileSize(url)), chunkSize: 4, isCancelled: { cancelled.get() })) { _ in
            seen += 1; cancelled.set(); return true
        }
        #expect(result == .cancelled && seen == 1)
    }

    @Test func productionRecordBoundaryAndEmptyTranscriptStayTruthful() throws {
        let url = TestSandbox.tempDirectory("record-ceiling").appending(path: "read.jsonl")
        let ceiling = 32 << 20
        for count in [ceiling - 1, ceiling, ceiling + 1] {
            try Data(repeating: 0x78, count: count).write(to: url)
            var delivered = 0
            let result = JSONL.boundedLines(at: url, control: .init(length: UInt64(count))) { _ in delivered += 1; return true }
            #expect(result == (count <= ceiling ? .complete : .oversizedRecord))
            #expect(delivered == (count <= ceiling ? 1 : 0))
        }
        try Data().write(to: url)
        let t = CodexSessions.Thread(id: "empty", rolloutPath: url.path, createdAt: Date(), updatedAt: Date(), cwd: "/work/app", title: "empty", tokensUsed: 0,
                                     model: nil, gitBranch: nil, cliVersion: nil, firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
        let built = CodexSessions.indexed(t, readInFull: true, detailControl: .init(length: 0))
        #expect(built.detailFailure == .malformedRecord(1) && built.record?.transcriptFullyParsed == false)
    }

    @Test func identifiersHaveAnExplicitAggregateLimit() throws {
        let home = Home()
        let name = String(repeating: "n", count: 4096)
        let call = #"{"type":"response_item","payload":{"type":"function_call","name":""# + name + #"","call_id":"c","arguments":"{}"}}"#
        try home.write(extra: Data(Array(repeating: call, count: 4096).joined(separator: "\n").utf8))
        let t = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
        let built = CodexSessions.indexed(t, readInFull: true, detailControl: .init(length: UInt64(FS.fileSize(home.rollout))))
        #expect(built.detailFailure == .recordLimit && built.record?.transcriptFullyParsed == false)
    }

    @Test func hostileSemanticKeysAndWideJsonCannotClaimCompleteness() throws {
        let cases: [(String, SessionDetailRead.Failure)] = [
            (#"{"type":"turn_context","payload":{"effort":""# + String(repeating: "e", count: 129) + #""}}"#, .recordLimit),
            (#"{"type":"event_msg","payload":{"type":"turn_aborted","reason":""# + String(repeating: "r", count: 257) + #""}}"#, .recordLimit),
            (#"{"type":"response_item","payload":{"type":"reasoning","wide":["# + Array(repeating: "0", count: 100_001).joined(separator: ",") + "]}}", .complexRecord),
            (#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","status":"completed","changes":{"relative":{"type":"update","move_path":"/"# + String(repeating: "x", count: 1024) + #""}}}}}"#, .unsupportedRecord(7)),
            (#"{"type":"session_meta","payload":{"id":"another-session"}}"#, .unsupportedRecord(7))
        ]
        for (extra, expected) in cases {
            let home = Home(); try home.write(extra: Data(extra.utf8))
            let t = try #require(CodexSessions.threads(cutoff: .distantPast, home: home.codex).threads.first)
            let result = CodexSessions.indexed(t, readInFull: true, detailControl: .init(length: UInt64(FS.fileSize(home.rollout))))
            #expect(result.detailFailure == expected && result.record?.transcriptFullyParsed == false)
        }
    }

    @Test func malformedUnknownAndOversizedRecordsCannotReplaceThePreviousCache() async throws {
        let line = 7 + Self.contextRecords.count
        let examples: [(Data, SessionDetailRead.Failure)] = [
            (Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange"}}"#.utf8), .malformedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","status":"completed","changes":{"x":{"type":"future_edit"}}}}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"future_outcome"}}"#.utf8), .unsupportedRecord(line)),
            (Data([0xFF, 0xFE]), .malformedRecord(line)),
            (Data(repeating: 0x78, count: (32 << 20) + 1), .oversizedRecord),
            (Data(#"{"type":"future_record","payload":{}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"response_item","payload":{"type":"future_response"}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"FutureItem"}}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension","kind":"future.edit","id":"extension"}}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"Extension","id":"extension"}}}"#.utf8), .malformedRecord(line)),
            (Data(#"{"type":"world_state","payload":null}"#.utf8), .malformedRecord(line)),
            (Data(#"{"type":"token_usage_record","payload":[]}"#.utf8), .malformedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"error","message":"Unknown failure"}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"event_msg","payload":{"type":"context_compacted"}}"#.utf8), .unsupportedRecord(line)),
            (Data(#"{"type":"response_item","payload":{"type":"local_shell_call","action":{"type":"exec","command":["git","push","--force"]}}}"#.utf8), .unsupportedRecord(line))
        ]
        for (i, example) in examples.enumerated() {
            let (extra, expected) = example
            let home = Home(); try home.write(extra: extra, beforeCommand: Self.contextRecords)
            let indexer = home.indexer()
            let before = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
            let selected = try #require(before.index.sessions.first)
            let cacheURL = home.cache.appending(path: SessionIndexer.cacheFileName)
            let saved = try Data(contentsOf: cacheURL)
            let result = await indexer.loadDetails(for: selected, previous: before.index, progress: { _ in })
            guard case .failed(let failure) = result else { Issue.record("Fixture \(i) should fail"); continue }
            #expect(failure == expected)
            #expect(try Data(contentsOf: cacheURL) == saved)
            #expect(!selected.transcriptFullyParsed && selected.fileEdits == nil)
        }
    }

    @Test func sourceMutationAndDatabaseRowChangesRefusePublication() async throws {
        for mode in 0..<4 {
            let home = Home(); try home.write()
            let indexer = home.indexer()
            let before = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
            let selected = try #require(before.index.sessions.first)
            let saved = try Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName))
            let once = Switch()
            let result = await indexer.loadDetails(for: selected, previous: before.index, progress: { p in
                guard p.bytesRead == 0, !once.get() else { return }; once.set()
                switch mode {
                case 0:
                    let handle = try? FileHandle(forWritingTo: home.rollout)
                    _ = try? handle?.seekToEnd(); try? handle?.write(contentsOf: Data("\n".utf8)); try? handle?.close()
                case 1:
                    let handle = try? FileHandle(forWritingTo: home.rollout)
                    try? handle?.truncate(atOffset: 10); try? handle?.close()
                case 2:
                    // Atomic replacement with the same length and restored modification time.
                    let date = FS.modificationDate(home.rollout)
                    if let bytes = try? Data(contentsOf: home.rollout) { try? bytes.write(to: home.rollout, options: .atomic) }
                    if let date { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: home.rollout.path) }
                default: try? home.sql("UPDATE threads SET title = 'renamed' WHERE id = 'parent'")
                }
            })
            guard case .failed(.sourceChanged) = result else { Issue.record("Mutation \(mode) must refuse publication: \(result)"); continue }
            #expect(try Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName)) == saved)
        }
    }

    @Test func cancelledReadKeepsTheCacheAndQueuedScanUsesTheAcceptedRevision() async throws {
        let home = Home(); try home.write()
        let indexer = home.indexer()
        let before = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        let selected = try #require(before.index.sessions.first)
        let saved = try Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName))
        let started = Switch()
        let task = Task { await indexer.loadDetails(for: selected, previous: before.index, progress: { p in
            if p.bytesRead == 0 { started.set() }
        }) }
        task.cancel()
        guard case .cancelled = await task.value else { Issue.record("Cancellation must not publish"); return }
        #expect(try Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName)) == saved)
        let load = Task { await indexer.loadDetails(for: selected, previous: before.index, progress: { _ in }) }
        let scan = Task { await indexer.pass(previous: before.index, historyDays: 90, progress: { _ in }) }
        guard case .loaded(let details, _, _) = await load.value else { Issue.record("Expected load"); return }
        let pass = await scan.value
        // Either serialized ordering is valid. A scan after the read must retain the deeper record.
        let final = await indexer.pass(previous: pass.index, historyDays: 90, progress: { _ in })
        #expect(final.index.record(id: selected.id)?.fileEdits == details.record(id: selected.id)?.fileEdits)
        #expect(final.index.sessions.count == 1)
    }
}

/// Opt-in Release probe, excluded from ordinary tests. Run with
/// TEST_RUNNER_HERDWAY_SESSION_DETAIL_PERF=1 TEST_RUNNER_HERDWAY_SESSION_DETAIL_PERF_OUTPUT=/tmp/details.json
/// xcodebuild ... -configuration Release test -only-testing:HerdwayTests/SessionDetailReadResourceTests
@Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_SESSION_DETAIL_PERF"] == "1"))
struct SessionDetailReadResourceTests {
    private static func waitForProgress(_ semaphore: DispatchSemaphore) { semaphore.wait() }
    private final class Sampler: @unchecked Sendable {
        private let lock = NSLock()
        private var running = true
        private var peakRSS: UInt64 = 0
        private var peakFootprint: UInt64 = 0
        let baselineRSS: UInt64
        let baselineFootprint: UInt64

        static func rss() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { p in
                p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            return status == KERN_SUCCESS ? info.resident_size : 0
        }

        init() {
            baselineRSS = Self.rss(); baselineFootprint = Memory.physicalFootprint()
            peakRSS = baselineRSS; peakFootprint = baselineFootprint
            Thread { [self] in
                while true {
                    lock.lock(); let keepGoing = running; lock.unlock()
                    if !keepGoing { break }
                    let rss = Self.rss(), footprint = Memory.physicalFootprint()
                    lock.lock()
                    if running { peakRSS = max(peakRSS, rss); peakFootprint = max(peakFootprint, footprint) }
                    lock.unlock()
                    Thread.sleep(forTimeInterval: 0.002)
                }
            }.start()
        }

        func stop() -> (UInt64, UInt64) {
            lock.lock(); defer { lock.unlock() }
            running = false
            return (peakRSS > baselineRSS ? peakRSS - baselineRSS : 0,
                    peakFootprint > baselineFootprint ? peakFootprint - baselineFootprint : 0)
        }
    }

    struct Measurement: Codable {
        var shape: String; var requestedMB: Int; var fileBytes: Int64; var repetitions: Int
        var seconds: [Double]; var additionalRSSBytes: [UInt64]; var additionalFootprintBytes: [UInt64]
        var p95Seconds: Double; var maximumSeconds: Double
    }

    @Test func releaseReadEnvelope() async throws {
        var receipts: [Measurement] = []
        for recordBytes in [4096, 300_000] {
            for mb in [1, 25, 100, 500] {
                let home = SessionDetailReadTests.Home()
                try home.write(paddingBytes: mb * 1_000_000, paddingRecordBytes: recordBytes)
                let indexer = home.indexer()
                let before = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
                let selected = try #require(before.index.sessions.first)
                let repetitions = mb == 500 ? 5 : 20
                var seconds: [Double] = [], rss: [UInt64] = [], footprint: [UInt64] = []
                for _ in 0..<repetitions {
                    let sampler = Sampler(), start = Date()
                    let result = await indexer.loadDetails(for: selected, previous: before.index, progress: { _ in })
                    let elapsed = Date().timeIntervalSince(start)
                    let (peakRSS, peakFootprint) = sampler.stop()
                    guard case .loaded(let idx, _, _) = result else { Issue.record("Resource fixture must load: \(result)"); return }
                    #expect(idx.record(id: selected.id)?.filesChanged == 2)
                    seconds.append(elapsed); rss.append(peakRSS); footprint.append(peakFootprint)
                }
                let sorted = seconds.sorted()
                let receipt = Measurement(shape: "reasoning-\(recordBytes)-byte-payloads", requestedMB: mb,
                    fileBytes: FS.fileSize(home.rollout), repetitions: repetitions, seconds: seconds,
                    additionalRSSBytes: rss, additionalFootprintBytes: footprint,
                    p95Seconds: sorted[max(0, Int(ceil(Double(sorted.count) * 0.95)) - 1)], maximumSeconds: sorted.last ?? 0)
                receipts.append(receipt)
                print("DETAIL-RESOURCE \(String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self))")
            }
        }
        // One record close to the ceiling exercises record-buffer + Foundation decode memory together.
        let lineHome = SessionDetailReadTests.Home()
        try lineHome.write(paddingBytes: (32 << 20) - 256, paddingRecordBytes: (32 << 20) - 256)
        let indexer = lineHome.indexer()
        let before = await indexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        let selected = try #require(before.index.sessions.first)
        let sampler = Sampler(), start = Date()
        let result = await indexer.loadDetails(for: selected, previous: before.index, progress: { _ in })
        let elapsed = Date().timeIntervalSince(start), peaks = sampler.stop()
        guard case .loaded = result else { Issue.record("Near-ceiling line must load"); return }
        receipts.append(.init(shape: "one-near-32-MiB-record", requestedMB: 32, fileBytes: FS.fileSize(lineHome.rollout), repetitions: 1,
            seconds: [elapsed], additionalRSSBytes: [peaks.0], additionalFootprintBytes: [peaks.1], p95Seconds: elapsed, maximumSeconds: elapsed))
        let firstProgress = DispatchSemaphore(value: 0)
        let cancelled = Task { await indexer.loadDetails(for: selected, previous: before.index, progress: { p in
            if p.bytesRead == 0 { firstProgress.signal() }
        }) }
        await Task.detached { Self.waitForProgress(firstProgress) }.value
        let cancelStart = Date()
        cancelled.cancel()
        guard case .cancelled = await cancelled.value else { Issue.record("Active cancellation must not publish"); return }
        let cancelSeconds = Date().timeIntervalSince(cancelStart)
        receipts.append(.init(shape: "cancel-at-first-progress-near-32-MiB-record", requestedMB: 32, fileBytes: FS.fileSize(lineHome.rollout), repetitions: 1,
            seconds: [cancelSeconds], additionalRSSBytes: [], additionalFootprintBytes: [], p95Seconds: cancelSeconds, maximumSeconds: cancelSeconds))
        if let output = ProcessInfo.processInfo.environment["HERDWAY_SESSION_DETAIL_PERF_OUTPUT"] {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(receipts).write(to: URL(fileURLWithPath: output), options: .atomic)
        }
    }
}
