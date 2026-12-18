import Testing
import Foundation
@testable import Herdway

/// Regressions for the live half of T3 (`docs/PRIORITIES-5.md` §5): the context series a running session's
/// card draws, and the Doctor finding that names the files read again and again.
///
/// Every fixture is written under `TestSandbox.tempDirectory(_:)`. Nothing here reads the user's home, the
/// agents' folders or the repository's own sources: an unguarded read of any of them stalls the whole suite
/// behind a macOS folder-consent dialog nobody is there to answer.
@Suite(.sandboxedWrites)
struct TimelineLiveTests {

    // MARK: Fixtures

    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: []), as: UTF8.self)
    }

    private func write(_ records: [String], name: String = "live") throws -> URL {
        let url = TestSandbox.tempDirectory(name).appending(path: "\(UUID().uuidString).jsonl")
        try records.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// One assistant record. `ctx` is what the counter reports for the request, `output` what this record
    /// claims to have written — the two values the streaming-placeholder rule is decided on.
    private func assistant(_ id: String, ctx: Int, output: Int, model: String = "claude-opus-5") throws -> String {
        try line(["type": "assistant", "sessionId": "s1", "requestId": id,
                  "timestamp": "2026-09-08T10:00:00.000Z",
                  "message": ["id": "m-\(id)", "model": model,
                              "usage": ["input_tokens": 0, "cache_read_input_tokens": ctx,
                                        "cache_creation_input_tokens": 0, "output_tokens": output],
                              "content": [["type": "text", "text": "ok"]]]])
    }

    private func userText(_ text: String) throws -> String {
        try line(["type": "user", "sessionId": "s1", "timestamp": "2026-09-08T10:00:01.000Z",
                  "message": ["role": "user", "content": text]])
    }

    private func sample(_ key: String, _ tokens: Int) -> ProcessMonitor.ContextSample {
        ProcessMonitor.ContextSample(key: key, tokens: tokens)
    }

    // MARK: The tail reader

    /// The card draws a shape, so the reader returns every request in the window rather than the newest one.
    @Test func theTailYieldsOneEntryPerRequestOldestFirst() throws {
        let f = try write([try assistant("r1", ctx: 10_000, output: 300),
                           try userText("next"),
                           try assistant("r2", ctx: 25_000, output: 900),
                           try userText("next"),
                           try assistant("r3", ctx: 41_000, output: 120)])
        let read = ProcessMonitor.assistantSeries(in: f, bytes: 64 * 1024)
        #expect(read.series.map(\.key) == ["r1", "r2", "r3"])
        #expect(read.series.map(\.tokens) == [10_000, 25_000, 41_000])
        #expect(read.model == "claude-opus-5")
    }

    /// A streamed request writes several assistant records under one `requestId`, and only the last carries
    /// the real totals. One bar, at the final reading — the indexer's own rule, applied to the same records.
    @Test func aStreamedRequestIsOneBarAtItsFinalReading() throws {
        let f = try write([try assistant("r1", ctx: 9_000, output: 6),
                           try assistant("r1", ctx: 12_000, output: 500),
                           try assistant("r1", ctx: 12_000, output: 500)])
        let read = ProcessMonitor.assistantSeries(in: f, bytes: 64 * 1024)
        #expect(read.series.count == 1, "three records of one request are one bar")
        #expect(read.series.first?.tokens == 12_000, "the record reporting the most output wins")
    }

    /// A record with no usage block, and one whose counter is zero, are not requests the card can draw. The
    /// zero is the case that matters: it is a reading Herdway failed to take, not a request sent with nothing.
    @Test func aRecordWithoutAContextCounterIsNotABar() throws {
        let noUsage = try line(["type": "assistant", "sessionId": "s1", "requestId": "r0",
                                "message": ["id": "m0", "model": "claude-opus-5", "content": []]])
        let f = try write([noUsage,
                           try assistant("r1", ctx: 0, output: 40),
                           try assistant("r2", ctx: 7_000, output: 40)])
        let read = ProcessMonitor.assistantSeries(in: f, bytes: 64 * 1024)
        #expect(read.series.map(\.tokens) == [7_000])
    }

    /// A transcript that is not there yet — the session file is written before the first turn — reads as
    /// nothing rather than failing the sample that found it.
    @Test func anAbsentTranscriptReadsAsAnEmptySeries() throws {
        let missing = TestSandbox.tempDirectory("live-missing").appending(path: "absent.jsonl")
        let read = ProcessMonitor.assistantSeries(in: missing, bytes: 64 * 1024)
        #expect(read.series.isEmpty)
        #expect(read.model == nil)
    }

    // MARK: Seed, then append

    /// The mtime cache means an unchanged transcript hands back the same tail. Merging it must be a no-op, or
    /// an idle session would grow a bar every two seconds without sending a request.
    @Test func rereadingTheSameTailChangesNothing() {
        let held = [sample("a", 10), sample("b", 20), sample("c", 30)]
        #expect(ProcessMonitor.appending(held, to: held, limit: 240, id: { $0.key }) == held)
    }

    /// The window slides forward as the file grows: the run the two reads share is recognised, and only what
    /// is past it is added.
    @Test func aNewerTailAppendsOnlyItsNewRequests() {
        let held = [sample("a", 10), sample("b", 20), sample("c", 30)]
        let tail = [sample("b", 20), sample("c", 30), sample("d", 44)]
        let merged = ProcessMonitor.appending(tail, to: held, limit: 240, id: { $0.key })
        #expect(merged.map(\.key) == ["a", "b", "c", "d"])
        #expect(merged.map(\.tokens) == [10, 20, 30, 44])
    }

    /// The reason the overlap is found by request id and not by value: a request read while it was still
    /// streaming was stored at its placeholder reading, and the next sample carries its real one. It is the
    /// same request, so it is corrected where it stands — never appended as a second bar.
    @Test func aRequestStillStreamingIsCorrectedNotDrawnTwice() {
        let held = [sample("a", 10), sample("b", 100)]
        let tail = [sample("b", 180), sample("c", 200)]
        let merged = ProcessMonitor.appending(tail, to: held, limit: 240, id: { $0.key })
        #expect(merged.map(\.key) == ["a", "b", "c"])
        #expect(merged.map(\.tokens) == [10, 180, 200])
    }

    /// A session that wrote more than a window between two samples shares nothing with what is held. Both
    /// runs stay: the series is missing requests in the middle, which is what happened, and inventing a join
    /// between them would draw a growth nobody measured.
    @Test func aMissedWindowKeepsBothRunsRatherThanJoiningThem() {
        let held = [sample("a", 10), sample("b", 20)]
        let tail = [sample("y", 900), sample("z", 950)]
        let merged = ProcessMonitor.appending(tail, to: held, limit: 240, id: { $0.key })
        #expect(merged.map(\.key) == ["a", "b", "y", "z"])
    }

    /// The bound is on the front, so a long session keeps its most recent requests rather than its first.
    @Test func theSeriesIsBoundedAndDropsItsOldestEntries() {
        let held = [sample("a", 10), sample("b", 20), sample("c", 30)]
        let merged = ProcessMonitor.appending([sample("d", 40)], to: held, limit: 3, id: { $0.key })
        #expect(merged.map(\.key) == ["b", "c", "d"])
        // A seed longer than the limit is capped the same way.
        let seeded = ProcessMonitor.appending([1, 2, 3, 4], to: [], limit: 3, id: { $0 })
        #expect(seeded == [2, 3, 4])
    }

    // MARK: Codex

    /// Codex writes a `token_count` event for a rate-limit refresh too, with `info: null`. It is not a turn:
    /// drawing one would put a bar at no context, and letting one displace the last real reading is the bug
    /// `CodexSessions.liveContext` already documents. A zeroed counter with a total is kept and marked, since
    /// that number is the history Codex retained.
    @Test func aRateLimitRefreshIsNotATurnInTheLiveSeries() throws {
        func counter(input: Int, total: Int) throws -> String {
            try line(["payload": ["type": "token_count",
                                  "info": ["last_token_usage": ["input_tokens": input, "total_tokens": total],
                                           "model_context_window": 272_000]]])
        }
        let f = try write([try counter(input: 1_000, total: 1_400),
                           try line(["payload": ["type": "token_count", "info": NSNull()]]),
                           try counter(input: 4_000, total: 4_800),
                           try counter(input: 0, total: 2_500)], name: "live-codex")
        let series = CodexSessions.liveContextSeries(rollout: f, bytes: 256 * 1024)
        #expect(series.map(\.tokens) == [1_000, 4_000, 2_500])
        #expect(series.map(\.justCompacted) == [false, false, true])
    }

    // MARK: The card

    /// Within a session the counter only rises, so a fall is a reset: a compaction, or a `/model` switch that
    /// drops the cached prefix. There were 13 of them in this Mac's 49,545 consecutive Claude request pairs
    /// and the smallest was 3,812 tokens, so a fall is never noise and every one is drawn as a break.
    @Test func aFallInTheCounterIsDrawnAsABreak() {
        #expect(LiveSessionCard.contextBreaks(in: [10_000, 24_000, 51_000, 12_000, 19_000]) == [3])
        #expect(LiveSessionCard.contextBreaks(in: [10_000, 24_000, 51_000]).isEmpty)
        #expect(LiveSessionCard.contextBreaks(in: [42_000]).isEmpty)
        #expect(LiveSessionCard.contextBreaks(in: []).isEmpty)
    }

    // MARK: The Doctor finding

    private func record(_ id: String, reads: [String: FileReadTally], parent: String? = nil,
                        first: Int = 30_000, last: Int = 280_000) -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: id, projectPath: "/tmp/p", title: id, firstPrompt: "",
                              startedAt: Date(), endedAt: Date(), models: ["claude-opus-5"], usage: TokenUsage(),
                              costEstimate: nil, turns: 4, userMessages: 2, toolCalls: ["Read": 4],
                              toolResultChars: ["Read": 200_000], skillsInvoked: [:], agentsSpawned: [:],
                              commandsInvoked: [:], firstTurnContextTokens: first, lastContextTokens: last,
                              contextWindow: 1_000_000, transcriptPath: "/tmp/p/\(id).jsonl", transcriptBytes: 1_000,
                              cliVersion: "2.1.257", gitBranch: nil, isSubagent: parent != nil, source: nil,
                              resumeCommand: nil)
        r.fileReads = reads
        r.parentSessionId = parent
        return r
    }

    private static let pinnedRead: ToolTokenCalibration = {
        var c = ToolTokenCalibration()
        c.perTool = ["Read": 2.5]
        c.pairs = ["Read": 100]
        c.totalPairs = 100
        c.overallCharsPerToken = 2.1
        c.isMeasured = true
        return c
    }()

    private func findings(_ records: [SessionRecord]) async -> [DoctorFinding] {
        var index = SessionIndex()
        index.sessions = records
        index.toolCalibration = Self.pinnedRead
        return await DoctorEngine().diagnose(inventory: Inventory(), sessions: index, forecasts: [:],
                                             bench: [:], disk: DiskReport())
    }

    /// Below any one of the three thresholds there is no finding. A file large enough to matter but read in
    /// one session is not a re-read, and neither is a pair of reads that never add up to a large file.
    @Test func theRereadFindingIsSilentBelowItsThresholds() async {
        let small = [record("s1", reads: ["/tmp/p/a.md": FileReadTally(reads: 2, chars: 90_000)]),
                     record("s2", reads: ["/tmp/p/a.md": FileReadTally(reads: 2, chars: 90_000)])]
        let underChars = await findings(small)
        #expect(underChars.allSatisfy { $0.id != "context.reread" }, "180,000 chars is under the floor")

        let oneSession = [record("s1", reads: ["/tmp/p/b.md": FileReadTally(reads: 5, chars: 400_000)])]
        let inOneSession = await findings(oneSession)
        #expect(inOneSession.allSatisfy { $0.id != "context.reread" }, "one session is not a repeat")
    }

    /// A spawned run reads what its parent told it to read. Counting the parent and the run charges one
    /// decision twice, and would report a second "session" that is the same session.
    @Test func aSpawnedRunsReadsAreNotCountedAsASecondSession() async {
        let path = "/tmp/p/plan.md"
        let records = [record("parent", reads: [path: FileReadTally(reads: 2, chars: 100_000)]),
                       record("run", reads: [path: FileReadTally(reads: 5, chars: 500_000)], parent: "parent")]
        let out = await findings(records)
        #expect(out.allSatisfy { $0.id != "context.reread" },
                "600,000 chars over two records is one session's reading")
    }

    /// The share is measured against what these sessions' own context grew by, so the sentence is about the
    /// machine it is printed on rather than about the one the threshold was swept on.
    @Test func theRereadFindingStatesItsShareOfMeasuredGrowth() async throws {
        let path = "/tmp/p/docs/plan.md"
        let tally = FileReadTally(reads: 2, chars: 150_000)
        let records = [record("s1", reads: [path: tally], first: 30_000, last: 280_000),
                       record("s2", reads: [path: tally], first: 30_000, last: 280_000)]
        let out = await findings(records)
        let f = try #require(out.first { $0.id == "context.reread" })
        #expect(f.severity == .info)
        #expect(f.agent == .claude)
        #expect(f.category == .context)
        // 300,000 chars at the pinned 2.5 per token, plus 30 tokens of framing per result, against 500,000
        // tokens of growth over the two sessions.
        #expect(f.title.contains("120K"))
        #expect(f.title.contains("4 reads"))
        #expect(f.detail.contains("24%"))
        #expect(f.detail.contains("500K"))
        #expect(f.evidence.count == 1)
        #expect(f.evidence[0].contains("2 sessions"))
        #expect(f.paths == [path])
        #expect(f.reclaimBytes == nil, "nothing here is reclaimable; a re-read costs tokens, not disk")
        #expect(f.metrics.isEmpty, "no fix changes a re-read, so there is nothing to re-measure")
    }
}
