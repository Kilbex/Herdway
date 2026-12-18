import AppKit
import Testing
import Foundation
@testable import Herdway

// MARK: - A spawned Codex child's replayed prefix is its parent's, not its own turns

/// A legacy-mode child opens with its parent's history, counters included — 82 of them, climbing to 214,916 tokens,
/// ahead of one child's own turns on this Mac (`rollout-2026-08-20T10-46-57-01a01fa3-…`). The usage totals already
/// took the replay off (`replayBaseline`); the timeline drew every replayed counter as one of the child's turns, and
/// the index took the parent's first reading as the context the child started at.
@Suite(.sandboxedWrites)
struct SweepFourteenCodexReplayTests {
    private func tokenCount(input: Int, total: Int, at stamp: String) -> String {
        "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"total_token_usage\":{\"input_tokens\":\(total),\"cached_input_tokens\":0,\"output_tokens\":0,\"reasoning_output_tokens\":0,\"total_tokens\":\(total)},\"last_token_usage\":{\"input_tokens\":\(input)},\"model_context_window\":400000},\"rate_limits\":null}}"
    }

    private func rollout(parent: String?) throws -> URL {
        let link = parent.map { ",\"parent_thread_id\":\"\($0)\"" } ?? ""
        let replay = "2026-08-20T14:46:57.700Z", own = "2026-08-20T14:47:30.000Z"
        let lines = [
            "{\"timestamp\":\"2026-08-20T14:46:57.600Z\",\"type\":\"session_meta\",\"payload\":{\"id\":\"child\"\(link),\"cwd\":\"/tmp/p\",\"timestamp\":\"2026-08-20T14:46:57.587Z\"}}",
            tokenCount(input: 24_901, total: 25_000, at: replay),
            tokenCount(input: 214_916, total: 400_000, at: replay),
            "{\"timestamp\":\"\(own)\",\"type\":\"inter_agent_communication_metadata\",\"payload\":{\"trigger_turn\":true}}",
            tokenCount(input: 32_403, total: 433_000, at: own),
            tokenCount(input: 41_000, total: 475_000, at: own),
        ]
        let f = TestSandbox.tempDirectory("codex-replay").appending(path: "rollout-2026-08-20T10-46-57-child.jsonl")
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        return f
    }

    private func record(_ f: URL) -> SessionRecord {
        SessionRecord(agent: .codex, sessionId: "child", projectPath: "/tmp/p", title: "t", firstPrompt: "",
                      startedAt: nil, endedAt: nil, models: ["gpt-5.1-codex"], usage: TokenUsage(), costEstimate: nil,
                      turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                      agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                      contextWindow: nil, transcriptPath: f.path, transcriptBytes: FS.fileSize(f),
                      cliVersion: nil, gitBranch: nil, isSubagent: true, source: nil, resumeCommand: nil)
    }

    @Test func theTimelineDrawsOnlyTheChildsOwnTurns() throws {
        let f = try rollout(parent: "parent")
        #expect(CodexSessions.replayedCounterCount(rollout: f) == 2)
        let t = RequestTimeline.buildCodex(rollout: f, record: record(f))
        #expect(t.points.map(\.context) == [32_403, 41_000])
        #expect(t.points.map(\.index) == [1, 2])
        #expect(t.gaps.isEmpty, "the fall from the parent's context to the child's own is not a compaction")
    }

    @Test func theIndexDatesTheStartingContextToTheChildsOwnFirstRequest() throws {
        let f = try rollout(parent: "parent")
        let thread = CodexSessions.Thread(id: "child", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: 0, model: "gpt-5.6-sol", gitBranch: nil,
                                          cliVersion: "0.150.0", firstUserMessage: "", archived: false, isSubagent: true,
                                          source: "subagent")
        let r = try #require(CodexSessions.record(for: thread))
        #expect(r.firstTurnContextTokens == 32_403)
    }

    /// A thread with no parent replayed nothing: every counter is its own.
    @Test func aTopLevelThreadKeepsEveryCounter() throws {
        let f = try rollout(parent: nil)
        #expect(CodexSessions.replayedCounterCount(rollout: f) == 0)
        let t = RequestTimeline.buildCodex(rollout: f, record: record(f))
        #expect(t.points.count == 4)
    }

    @Test func wholeSecondTimestampsStillExcludeTheParentsReplayedUsage() throws {
        let f = try rollout(parent: "parent")
        let text = try String(contentsOf: f, encoding: .utf8)
            .replacingOccurrences(of: #"\.\d{3}Z"#, with: "Z", options: .regularExpression)
        try text.write(to: f, atomically: true, encoding: .utf8)
        #expect(CodexSessions.replayedCounterCount(rollout: f) == 2)
        let timeline = RequestTimeline.buildCodex(rollout: f, record: record(f))
        #expect(timeline.points.map(\.context) == [32_403, 41_000])
        let thread = CodexSessions.Thread(id: "child", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: 0, model: "gpt-5.6-sol", gitBranch: nil,
                                          cliVersion: "0.150.0", firstUserMessage: "", archived: false,
                                          isSubagent: true, source: "subagent")
        let indexed = try #require(CodexSessions.record(for: thread))
        #expect(indexed.usage.input == 75_000)
        #expect(indexed.firstTurnContextTokens == 32_403)
        #expect(CodexSessions.replayLimit(firstLine: JSONL.firstLine(of: f)) == ClaudeTranscripts.date("2026-08-20T14:46:59Z"))
    }
}

// MARK: - Claude's post-compaction summary is not a prompt

@Suite(.sandboxedWrites)
struct SweepFourteenCompactSummaryTests {
    @Test func theSummaryAfterACompactionIsNotCountedAsAPrompt() throws {
        let dir = TestSandbox.tempDirectory("compact-summary").appending(path: "projects/-tmp-p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "s1.jsonl")
        let lines = [
            #"{"type":"user","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","uuid":"u1","message":{"role":"user","content":"Build the importer"}}"#,
            #"{"type":"assistant","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:05.000Z","uuid":"a1","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":10,"cache_read_input_tokens":40000,"output_tokens":20},"content":[{"type":"text","text":"Done"}]}}"#,
            #"{"type":"user","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T11:00:00.000Z","uuid":"u2","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context."}}"#,
            #"{"type":"assistant","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T11:00:05.000Z","uuid":"a2","requestId":"r2","message":{"id":"m2","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":5,"cache_read_input_tokens":9000,"output_tokens":20},"content":[{"type":"text","text":"Continuing"}]}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.userMessages == 1, "\(r.userMessages)")
        #expect(r.firstPrompt == "Build the importer")
    }

    /// Bug check 2026-12-05: an idle session's compaction summary and a task notice written as it is quit moved
    /// its end, which work notes pass on as "last record" — a note ten hours old read as two minutes old.
    @Test func recordsWrittenWithNobodyAtWorkDoNotMoveTheEnd() throws {
        let dir = TestSandbox.tempDirectory("idle-records").appending(path: "projects/-tmp-p")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appending(path: "s2.jsonl")
        let lines = [
            #"{"type":"user","sessionId":"s2","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","uuid":"u1","message":{"role":"user","content":"Build the importer"}}"#,
            #"{"type":"assistant","sessionId":"s2","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:05.000Z","uuid":"a1","requestId":"r1","message":{"id":"m1","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":20},"content":[{"type":"text","text":"Done"}]}}"#,
            #"{"type":"user","sessionId":"s2","cwd":"/tmp/p","timestamp":"2026-09-01T11:00:00.000Z","uuid":"u2","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context."}}"#,
            #"{"type":"user","sessionId":"s2","cwd":"/tmp/p","timestamp":"2026-09-01T20:00:00.000Z","uuid":"u3","origin":{"kind":"task-notification","producer":"session-task"},"promptSource":"system","message":{"role":"user","content":"<task-notification>\n<status>completed</status>\n</task-notification>"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let r = try #require(ClaudeTranscripts.parse(f))
        #expect(r.endedAt == ClaudeTranscripts.date("2026-09-01T10:00:05.000Z"), "\(String(describing: r.endedAt))")
        // A reply to the notice is work, and ends the session later.
        let reply = #"{"type":"assistant","sessionId":"s2","cwd":"/tmp/p","timestamp":"2026-09-01T20:00:04.000Z","uuid":"a2","requestId":"r2","message":{"id":"m2","model":"claude-opus-5","stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":20},"content":[{"type":"text","text":"Noted"}]}}"#
        try (lines + [reply]).joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        #expect(try #require(ClaudeTranscripts.parse(f)).endedAt == ClaudeTranscripts.date("2026-09-01T20:00:04.000Z"))
    }
}

// MARK: - A Codex thread run on a goal has the goal as its prompt

/// Bug check 2026-12-05: `/goal` writes the person's request only as a `user_goal` block, which was taken off as an
/// injected envelope — 0 prompts beside 33 turns, so no work note and no Continue button for the Argos goal threads.
@Suite(.sandboxedWrites)
struct CodexGoalPromptTests {
    @Test func aGoalIsThePromptAndItsContinuationsAndStatusChangesAreNot() throws {
        let file = TestSandbox.tempDirectory("codex-goal").appending(path: "rollout.jsonl")
        func user(_ at: String, _ text: String) -> String {
            #"{"timestamp":"2026-10-19T12:\#(at)Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(text)"}]}}"#
        }
        let lines = [
            #"{"type":"session_meta","payload":{"id":"goal-test","timestamp":"2026-10-19T12:00:00Z","cwd":"/work/app"}}"#,
            user("00:01", #"<codex_internal_context source=\"user_goal\">\nUser set the goal: \"Finish the roadmap in PLAN.md.\\nVerify each step.\"\nUser set goal status: \"active\".\n</codex_internal_context>"#),
            user("00:02", #"<environment_context>\n  <cwd>/work/app</cwd>\n</environment_context>"#),
            user("00:03", #"<codex_internal_context source=\"goal\">\nContinue working toward the active thread goal.\n</codex_internal_context>"#),
            #"{"timestamp":"2026-10-19T12:00:30Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Step one is done."}]}}"#,
            user("05:00", #"<codex_internal_context source=\"user_goal\">\nUser set goal status: \"paused\".\n</codex_internal_context>"#),
        ]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "goal-test", rolloutPath: file.path, createdAt: Date(), updatedAt: Date(timeIntervalSince1970: 0),
                                          cwd: "/work/app", title: "", tokensUsed: 0, model: "gpt-6",
                                          gitBranch: nil, cliVersion: nil, firstUserMessage: "", archived: false,
                                          isSubagent: false, source: "cli")
        let record = try #require(CodexSessions.indexed(thread, readInFull: true).record)
        #expect(record.userMessages == 1)
        #expect(record.firstPrompt == "Finish the roadmap in PLAN.md.\nVerify each step.")
        #expect(record.lastPromptAt == ClaudeTranscripts.date("2026-10-19T12:00:01Z"))
        #expect(LastWordsReader.read(record).prompt?.text == "Finish the roadmap in PLAN.md.\nVerify each step.")
        #expect(CodexSessions.userGoal(#"<codex_internal_context source="user_goal">"# + "\nUser set the goal: [objective omitted; exceeds the evidence limit].\n</codex_internal_context>") == "")
    }
}

// MARK: - A wider tail that reaches back past the held series is not appended again

/// The live card reads 64 KB of a transcript and widens to 512 KB when the newest record is one tool result larger
/// than that. The wider read starts with requests older than anything held, which matched no suffix/prefix overlap,
/// so the held run was kept and the tail appended whole: `X, Y, Z` drawn twice.
@Suite
struct SweepFourteenLiveSeriesTests {
    private func s(_ key: String, _ tokens: Int) -> ProcessMonitor.ContextSample { .init(key: key, tokens: tokens) }

    @Test func aTailThatReachesBackPastTheHeldRunReplacesIt() {
        let held = [s("x", 70), s("y", 80), s("z", 90)]
        let tail = [s("p", 10), s("q", 20), s("x", 70), s("y", 80), s("z", 90)]
        #expect(ProcessMonitor.appending(tail, to: held, limit: 240, id: { $0.key }).map(\.key) == ["p", "q", "x", "y", "z"])
    }

    @Test func andCarriesWhatIsNewAfterIt() {
        let held = [s("x", 70), s("y", 80), s("z", 90)]
        let tail = [s("p", 10), s("x", 70), s("y", 80), s("z", 95), s("n", 120)]
        let merged = ProcessMonitor.appending(tail, to: held, limit: 240, id: { $0.key })
        #expect(merged.map(\.key) == ["p", "x", "y", "z", "n"])
        #expect(merged.last(where: { $0.key == "z" })?.tokens == 95)
    }

    /// Two runs with nothing in common still keep both: a break where a break happened.
    @Test func disjointRunsStillKeepBoth() {
        let held = [s("a", 1), s("b", 2)]
        let tail = [s("c", 3), s("d", 4)]
        #expect(ProcessMonitor.appending(tail, to: held, limit: 240, id: { $0.key }).map(\.key) == ["a", "b", "c", "d"])
    }
}

// MARK: - A relative link under a linked folder is resolved where the kernel resolves it

@Suite
struct SweepFourteenSymlinkTests {
    @Test func aRelativeLinkInsideALinkedFolderResolvesFromItsRealFolder() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "herdway-symlink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let real = root.appending(path: "dotfiles/claude"), shared = root.appending(path: "dotfiles/shared")
        let home = root.appending(path: "home")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try "{}".write(to: shared.appending(path: "settings.json"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: home.appending(path: ".claude").path, withDestinationPath: real.path)
        try fm.createSymbolicLink(atPath: real.appending(path: "settings.json").path, withDestinationPath: "../shared/settings.json")

        let resolved = AtomicWriter.resolvingSymlinks(home.appending(path: ".claude/settings.json"))
        #expect(resolved.resolvingSymlinksInPath().path == shared.appending(path: "settings.json").resolvingSymlinksInPath().path,
                "\(resolved.path)")
        #expect(FS.exists(resolved))
    }
}

// MARK: - Small ones

@Suite
struct SweepFourteenParsingTests {
    /// TOML forbids raw control characters and Codex refuses the whole file over one.
    @Test func aQuotedTOMLStringEscapesControlCharactersAndReadsBack() {
        let raw = "/Users/x/skills/a\u{1}b\tc\u{7F}/SKILL.md"
        let quoted = TOMLEditor.quote(raw)
        #expect(!quoted.unicodeScalars.contains { ($0.value < 0x20) || $0.value == 0x7F }, "\(quoted.debugDescription)")
        #expect(quoted.contains("\\u0001") && quoted.contains("\\t") && quoted.contains("\\u007F"))
        let doc = TOMLParser.parse("path = \(quoted)\n")
        #expect(doc["path"]?.string == raw)
    }

    @Test func aSurrogatePairEscapeInFrontMatterIsOneCharacter() {
        let fm = FrontMatter.parse("---\nname: smile\ndescription: \"\\uD83D\\uDE00 smile\"\n---\n")
        #expect(fm.string("description") == "😀 smile")
    }

    @Test func oneFindingIsOneFinding() {
        var input = DiagnosticReportInput()
        input.findingsBySeverity = [(severity: "medium", count: 1)]
        let text = DiagnosticReport.render(input)
        #expect(text.contains("1 finding · 1 medium"), "\(text)")
        #expect(!text.contains("1 findings"))
    }
}

@Suite
@MainActor
struct SweepFourteenMenuBarRingTests {
    /// The cache key and the description round the same way, so a reading never reads back another's number.
    @Test func theRingsDescriptionFollowsTheReadingNotTheCache() {
        _ = MenuBarRing.image(remaining: 67.6, severity: .info)
        let later = MenuBarRing.image(remaining: 68.2, severity: .info)
        #expect(later.accessibilityDescription?.hasPrefix("68%") == true, "\(later.accessibilityDescription ?? "")")
        let sliver = MenuBarRing.image(remaining: 0.2, severity: .info)
        let empty = MenuBarRing.image(remaining: 0, severity: .info)
        #expect(sliver !== empty, "an empty window reused a ring with an arc drawn")
    }
}

// MARK: - The refresh queue and the error line

@Suite
@MainActor
struct SweepFourteenRefreshTests {
    /// A granted folder queued behind a waiting `.manual` must not take its place: `.manual` forces the disk audit.
    @Test func aPermissionRescanDoesNotReplaceAManualRequest() async {
        let m = AppModel()
        m.isRefreshing = true
        await m.refreshAll(reason: .manual)
        await m.refreshAll(reason: .permissionGranted)
        #expect(m.pendingRefresh == .manual)
    }

    @Test func aPermissionRescanStillReplacesAFileChange() async {
        let m = AppModel()
        m.isRefreshing = true
        await m.refreshAll(reason: .fileChange)
        await m.refreshAll(reason: .permissionGranted)
        #expect(m.pendingRefresh == .permissionGranted)
    }
}
