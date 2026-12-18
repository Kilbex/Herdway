import Testing
import Foundation
@testable import Herdway

/// T79 of `docs/EXPERIENCE_PLAN.md`: a timeline someone has opened reopens without its transcript being read again.
///
/// Two stores: `TimelineStore`, which `AppModel` owns so a timeline outlives the pane that drew it, and
/// `TimelineCache`, which keeps built timelines on disk keyed by the transcript's path, size and modification time,
/// the build fingerprint, the parser version and every other input the build reads. What either serves must be what
/// a fresh build returns — T65's accuracy behaviour is the builder's and nothing here may move it — so the fixtures
/// below compare a kept timeline with a fresh build field for field, and pin every rule that turns a hit into a miss.
///
/// Every fixture is synthetic and written under `TestSandbox.tempDirectory(_:)`, and every cache below is handed a
/// folder of its own, so suites running in parallel cannot evict one another's entries.
@Suite(.sandboxedWrites)
@MainActor
struct TimelineCacheTests {

    // MARK: Fixtures

    /// The pinned ratios `TimelineTests` uses, with Monitor's definition sized so a ToolSearch load is priced and
    /// WebSearch left unsized so one is named.
    static let calibration: ToolTokenCalibration = {
        var c = ToolTokenCalibration()
        c.perTool = ["Bash": 2.0, "Read": 2.5]
        c.pairs = ["Bash": 100, "Read": 100]
        c.totalPairs = 200
        c.overallCharsPerToken = 2.1
        c.isMeasured = true
        c.definitionTokens = ["Monitor": 2_938]
        c.definitionLoads = ["Monitor": 85]
        return c
    }()

    /// A clock that moves one second per reading, so least-recently-used order never depends on how fast the
    /// file system stamps two writes in a row.
    final class Ticker: @unchecked Sendable {
        private let lock = NSLock()
        private var now = Date(timeIntervalSince1970: 1_800_000_000)
        func next() -> Date {
            lock.lock(); defer { lock.unlock() }
            now = now.addingTimeInterval(1)
            return now
        }
    }

    private func cache(maxEntries: Int = TimelineCache.standardMaxEntries,
                       maxBytes: Int64 = TimelineCache.standardMaxBytes, ticker: Ticker? = nil) -> TimelineCache {
        var c = TimelineCache(directory: TestSandbox.tempDirectory("timeline-cache-entries"),
                              maxEntries: maxEntries, maxBytes: maxBytes)
        if let ticker { c.clock = { ticker.next() } }
        return c
    }

    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: []), as: UTF8.self)
    }

    private func write(_ records: [String], ext: String = "jsonl") throws -> URL {
        let url = TestSandbox.tempDirectory("timeline-cache-transcripts").appending(path: "\(UUID().uuidString).\(ext)")
        try (records.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func append(_ records: [String], to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((records.joined(separator: "\n") + "\n").utf8))
    }

    /// Distinct, fractional timestamps, so a kept `at` has to survive the round trip to the millisecond.
    private func stamp(_ second: Int) -> String {
        String(format: "2026-09-08T%02d:%02d:%02d.%03dZ", 10 + second / 3_600, second / 60 % 60, second % 60, (100 + second) % 1_000)
    }

    private func assistant(_ id: String, ctx: Int, output: Int, thinking: Int? = nil, text: String = "",
                           toolUse: [[String: Any]] = [], effort: String? = nil, stop: String? = "end_turn", at second: Int) throws -> String {
        var usage: [String: Any] = ["input_tokens": 0, "cache_read_input_tokens": ctx,
                                    "cache_creation_input_tokens": 0, "output_tokens": output]
        if let thinking { usage["output_tokens_details"] = ["thinking_tokens": thinking] }
        var content: [[String: Any]] = []
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        content.append(contentsOf: toolUse)
        var message: [String: Any] = ["id": "m-\(id)", "model": "claude-opus-5", "usage": usage, "content": content]
        if let stop { message["stop_reason"] = stop }
        var record: [String: Any] = ["type": "assistant", "parentUuid": "p", "sessionId": "s1", "cwd": "/tmp/p",
                                     "version": "2.1.280", "timestamp": stamp(second), "requestId": id, "message": message]
        if let effort { record["effort"] = effort }
        return try line(record)
    }

    private func call(_ id: String, _ name: String, _ input: [String: Any] = [:]) -> [String: Any] {
        ["type": "tool_use", "id": id, "name": name, "input": input]
    }

    private func toolResult(_ id: String, text: String, at second: Int) throws -> String {
        try line(["type": "user", "parentUuid": "p", "sessionId": "s1", "timestamp": stamp(second),
                  "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": text]]]])
    }

    private func referenceResult(_ id: String, _ names: [String], at second: Int) throws -> String {
        let block: [String: Any] = ["type": "tool_result", "tool_use_id": id,
                                    "content": names.map { ["type": "tool_reference", "tool_name": $0] }]
        return try line(["type": "user", "parentUuid": "p", "sessionId": "s1", "timestamp": stamp(second),
                         "message": ["role": "user", "content": [block]]])
    }

    private func userText(_ text: String, isMeta: Bool = false, at second: Int) throws -> String {
        var record: [String: Any] = ["type": "user", "parentUuid": "p", "sessionId": "s1", "timestamp": stamp(second),
                                     "message": ["role": "user", "content": text]]
        if isMeta { record["isMeta"] = true }
        return try line(record)
    }

    private func attachment(_ type: String, snippet: String) throws -> String {
        try line(["type": "attachment", "parentUuid": "p", "attachment": ["type": type, "snippet": snippet]])
    }

    private func delta(_ uuid: String, _ names: [String]) throws -> String {
        try line(["parentUuid": "p", "type": "attachment", "uuid": uuid,
                  "attachment": ["type": "deferred_tools_delta", "addedNames": names, "surfacedNames": names]])
    }

    private func compactBoundary(pre: Int, post: Int) throws -> String {
        try line(["type": "system", "parentUuid": "p", "subtype": "compact_boundary", "content": "Conversation compacted",
                  "compactMetadata": ["trigger": "auto", "preTokens": pre, "postTokens": post, "cumulativeDroppedTokens": pre - post]])
    }

    /// One transcript that reaches every part of the split: reasoning, said and wrote, Bash and Read results with
    /// a path, an `isMeta` reminder, an attachment, a deferred-tools delta, a priced and an unsized ToolSearch load,
    /// a prompt, a `/model` reset and a compaction — so an equality over it is an equality over every field.
    private func richTranscript() throws -> [String] {
        [
            try assistant("r1", ctx: 20_000, output: 400, thinking: 120, text: String(repeating: "plan ", count: 40),
                          toolUse: [call("t1", "Bash", ["command": "ls -la"]), call("t2", "Read", ["file_path": "/p/README.md"])],
                          effort: "high", stop: "tool_use", at: 1),
            try toolResult("t1", text: String(repeating: "x", count: 2_400), at: 2),
            try toolResult("t2", text: String(repeating: "y", count: 5_000), at: 3),
            try userText("<system-reminder>Mind the tests.</system-reminder>", isMeta: true, at: 4),
            try attachment("edited_text_file", snippet: String(repeating: "edit ", count: 120)),
            try delta("delta-1", ["mcp__docs__batch"]),
            try assistant("r2", ctx: 26_900, output: 200, thinking: 50, text: "Done.", at: 5),
            try userText("Please continue with the next step.", at: 6),
            try assistant("r3", ctx: 27_400, output: 100, toolUse: [call("t3", "ToolSearch", ["query": "select:Monitor"])],
                          effort: "max", stop: "tool_use", at: 7),
            try referenceResult("t3", ["Monitor", "WebSearch"], at: 8),
            try assistant("r4", ctx: 31_000, output: 50, at: 9),
            try userText("<command-name>/model</command-name>", at: 10),
            try assistant("r5", ctx: 12_000, output: 80, at: 11),
            try compactBoundary(pre: 12_100, post: 4_000),
            try assistant("r6", ctx: 4_500, output: 60, at: 12),
            try userText("And one more.", at: 13),
            try assistant("r7", ctx: 5_200, output: 40, at: 14),
        ]
    }

    /// `requests` tool calls and their results, each request growing the context.
    private func longTranscript(requests: Int) throws -> [String] {
        var records: [String] = []
        for i in 0..<requests {
            let id = "t\(i)"
            records.append(try assistant("q\(i)", ctx: 20_000 + 900 * i, output: 120, thinking: 30, text: "Step \(i).",
                                         toolUse: [call(id, i % 2 == 0 ? "Bash" : "Read", ["file_path": "/p/f\(i % 7).swift"])],
                                         stop: "tool_use", at: 2 * i))
            records.append(try toolResult(id, text: String(repeating: "r", count: 800), at: 2 * i + 1))
        }
        return records
    }

    private func claudeRecord(_ url: URL) throws -> SessionRecord {
        try #require(ClaudeTranscripts.parse(url))
    }

    private func codexRecord(_ url: URL, model: String = "gpt-5.1-codex") -> SessionRecord {
        SessionRecord(agent: .codex, sessionId: url.deletingPathExtension().lastPathComponent, projectPath: "/p", title: "t",
                      firstPrompt: "", startedAt: nil, endedAt: nil, models: [model], usage: TokenUsage(), costEstimate: nil,
                      turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                      agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                      contextWindow: nil, transcriptPath: url.path, transcriptBytes: FS.fileSize(url),
                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    private func tokenCount(input: Int, total: Int, cumulative: Int, window: Int? = nil, at second: Int) throws -> String {
        var info: [String: Any] = ["last_token_usage": ["input_tokens": input, "total_tokens": total],
                                   "total_token_usage": ["input_tokens": cumulative, "cached_input_tokens": cumulative / 2,
                                                         "output_tokens": cumulative / 10, "reasoning_output_tokens": 0,
                                                         "total_tokens": cumulative + cumulative / 10]]
        if let window { info["model_context_window"] = window }
        return try line(["timestamp": stamp(second), "type": "event_msg", "payload": ["type": "token_count", "info": info]])
    }

    private func codexRollout() throws -> [String] {
        [
            try tokenCount(input: 9_000, total: 9_400, cumulative: 9_000, window: 272_000, at: 1),
            try tokenCount(input: 14_000, total: 14_600, cumulative: 23_000, at: 2),
            try tokenCount(input: 0, total: 3_000, cumulative: 26_000, at: 3),
            try tokenCount(input: 6_500, total: 7_000, cumulative: 32_500, at: 4),
        ]
    }

    /// A built timeline of `requests` points with `parts` parts each, for the memory bound.
    private func synthetic(_ recordID: String, requests: Int, parts: Int = 1) -> SessionTimeline {
        var t = SessionTimeline(recordID: recordID, agent: .claude)
        t.points = (0..<requests).map { i in
            RequestPoint(index: i + 1, requestKey: "r\(i)", context: 1_000 * (i + 1),
                         parts: (0..<parts).map { _ in RequestPart(kind: .toolResult, tokens: 10, label: "Bash") })
        }
        return t
    }

    // MARK: A kept timeline is the fresh one

    /// The property every other rule here protects: what comes back from disk equals a fresh build, field for field.
    @Test func aKeptClaudeTimelineEqualsAFreshBuild() throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let fresh = RequestTimeline.build(for: record, calibration: Self.calibration)
        // The fixture reaches what it says it does, or the equality below would be over less than it claims.
        #expect(fresh.points.count == 7)
        #expect(fresh.gaps.count == 2)
        #expect(fresh.gaps.contains { $0.cause == .command("model") })
        #expect(fresh.gaps.contains { if case .compaction = $0.cause { true } else { false } })
        let kinds = Set(fresh.points.flatMap(\.parts).map(\.kind))
        for kind in [RequestPart.Kind.baseline, .reasoning, .said, .wrote, .toolResult, .toolDefinitions, .injected, .prompt] {
            #expect(kinds.contains(kind), "the fixture draws no \(kind.label) band")
        }
        #expect(fresh.points.contains { !$0.unsizedDefinitionNames.isEmpty })
        #expect(fresh.points.contains { !$0.surfacedToolNames.isEmpty })
        #expect(fresh.deferredToolNameMentions == 1)
        #expect(fresh.points.contains { $0.parts.contains { $0.path == "/p/README.md" } })
        #expect(fresh.points.contains { $0.effort == "max" })
        #expect(fresh.points.allSatisfy { $0.at != nil })
        #expect(fresh.measuredGrowth > 0 && fresh.attributedGrowth > 0)

        let disk = cache()
        let key = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        #expect(disk.write(fresh, key: key))
        #expect(disk.read(key) == .hit(fresh))
    }

    @Test func aKeptCodexTimelineEqualsAFreshBuildAndSoDoesADeliberateTail() throws {
        let url = try write(try codexRollout())
        let record = codexRecord(url)
        let fresh = RequestTimeline.build(for: record, calibration: Self.calibration)
        #expect(fresh.points.count == 4)
        #expect(fresh.gaps.count == 1)
        #expect(fresh.contextWindow == 272_000)
        let disk = cache()
        let key = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        #expect(key.model == "gpt-5.1-codex")
        #expect(disk.write(fresh, key: key))
        #expect(disk.read(key) == .hit(fresh))

        // Over the size cap a rollout is read from its tail on purpose. The same bytes give the same tail, so it is
        // kept like a whole read — and says it is a tail, which the kept copy says too.
        let tail = RequestTimeline.buildCodex(rollout: url, record: record, fullScanBytes: 64)
        #expect(!tail.isComplete)
        #expect(!tail.readStoppedEarly)
        let after = TimelineCache.stamp(of: url)
        let kept = try #require(TimelineCache.keyToStore(tail, before: key, after: after))
        #expect(disk.write(tail, key: kept))
        #expect(disk.read(key) == .hit(tail))
    }

    /// The path a selection takes: built and kept by one store, then read back by a store with nothing in memory —
    /// a relaunch — and equal to a fresh build.
    @Test func aRelaunchReopensFromDiskAndDrawsWhatAFreshBuildDraws() async throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let disk = cache()
        let first = TimelineStore(disk: disk)
        let built = try await first.load(record, key: "\(record.id)|100", calibration: Self.calibration)
        #expect(built.source == .built)
        #expect(built.miss == .absent)
        #expect(built.key != nil)
        await first.settle()

        let relaunched = TimelineStore(disk: disk)
        #expect(relaunched.drawn(key: "\(record.id)|200", recordID: record.id) == nil, "a new process starts empty")
        let reopened = try await relaunched.load(record, key: "\(record.id)|200", calibration: Self.calibration)
        #expect(reopened.source == .disk)
        #expect(reopened.timeline == RequestTimeline.build(for: record, calibration: Self.calibration))
        #expect(relaunched.drawn(key: "\(record.id)|200", recordID: record.id) == reopened.timeline)
    }

    // MARK: Survives navigation

    /// The store belongs to the model, not to the pane: a pane created after the first one was torn down — Sessions
    /// left and opened again — finds the timeline in its first frame, with no walk and no disk read.
    @Test func theModelKeepsTimelinesAfterThePaneThatDrewThemIsGone() async throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let model = AppModel()
        let key = "\(record.id)|1"
        let first = try await model.timelines.load(record, key: key, calibration: Self.calibration)
        #expect(first.source == .built)
        await model.timelines.settle()
        // What the next pane's body asks before its task has even started.
        #expect(model.timelines.drawn(key: key, recordID: record.id) == first.timeline)
        let again = try await model.timelines.load(record, key: key, calibration: Self.calibration)
        #expect(again.source == .memory)
    }

    /// Every scan re-stamps the index and so re-keys the pane. A rescan that changed nothing this timeline was
    /// built from keeps it, without reading the disk or the transcript; one that changed the transcript does not.
    @Test func aRescanThatChangedNothingKeepsTheTimelineAndAnEditRebuildsIt() async throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let store = TimelineStore(disk: cache())
        let first = try await store.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        #expect(first.source == .built)
        let rescanned = try await store.load(record, key: "\(record.id)|2", calibration: Self.calibration)
        #expect(rescanned.source == .unchanged)
        #expect(rescanned.timeline == first.timeline)
        #expect(store.order == ["\(record.id)|2"], "the older key for the same session is dropped, as before")

        try append([try userText("Another question.", at: 20), try assistant("r8", ctx: 5_900, output: 30, at: 21)], to: url)
        let grown = try await store.load(record, key: "\(record.id)|3", calibration: Self.calibration)
        #expect(grown.source == .built)
        #expect(grown.timeline.points.count == first.timeline.points.count + 1)
        #expect(grown.timeline == RequestTimeline.build(for: record, calibration: Self.calibration))
    }

    /// A walk cannot be stopped, so a rescan that re-keys the pane while one runs used to start a second walk of the
    /// same file beside it. Now it waits, and the file that did not change resolves without another read.
    @Test func aRescanDuringAWalkWaitsForItInsteadOfWalkingAgain() async throws {
        // Long enough that the second load is certainly asked while the first walk runs: without the wait it
        // would find nothing in memory or on disk yet and walk the file itself, and say `built`.
        let url = try write(try longTranscript(requests: 600))
        let record = try claudeRecord(url)
        let store = TimelineStore(disk: cache())
        async let one = store.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        async let two = store.load(record, key: "\(record.id)|2", calibration: Self.calibration)
        let (a, b) = try await (one, two)
        #expect(Set([a.source, b.source]) == [.built, .unchanged], "one walk, then a key that found nothing changed")
        #expect(a.timeline == b.timeline)
        #expect(store.order.count == 1)

        // Asked twice under the same key — Sessions left and opened again mid-walk — both get the one result.
        let fresh = TimelineStore(disk: cache())
        async let three = fresh.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        async let four = fresh.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        let (c, d) = try await (three, four)
        #expect(c.timeline == d.timeline)
        #expect(c.source == .built && d.source == .built, "the second caller shares the first one's walk")
    }

    // MARK: Invalidation

    /// Any write to the transcript changes the key — its size, or only its modification time — and so does a new
    /// calibration for a Claude split. A Codex thread has no split, so its key ignores the calibration.
    @Test func anEditOrANewCalibrationIsAMiss() throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let disk = cache()
        let original = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        #expect(disk.write(RequestTimeline.build(for: record, calibration: Self.calibration), key: original))
        #expect(disk.read(original).isHit)

        // Appended to: a longer file.
        try append([try userText("More.", at: 30), try assistant("r9", ctx: 6_400, output: 20, at: 31)], to: url)
        let grown = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        #expect(grown.size > original.size)
        #expect(disk.read(grown) == .changed)

        // Rewritten to the same length: only the time moves, and that is enough.
        let sameLength = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        #expect(disk.write(RequestTimeline.build(for: record, calibration: Self.calibration), key: sameLength))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: url.path)
        let touched = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        #expect(touched.size == sameLength.size)
        #expect(touched.modified != sameLength.modified)
        #expect(disk.read(touched) == .changed)

        // A calibration rebuilt by the next index pass prices the same parts differently.
        var recalibrated = Self.calibration
        recalibrated.perTool["Bash"] = 2.2
        let repriced = try #require(TimelineCache.key(for: record, calibration: recalibrated))
        #expect(repriced.calibration != touched.calibration)
        #expect(disk.read(repriced) == .changed)

        // Codex: no split, so a new calibration does not cost a rebuild.
        let rollout = try write(try codexRollout())
        let codex = codexRecord(rollout)
        let codexKey = try #require(TimelineCache.key(for: codex, calibration: Self.calibration))
        #expect(codexKey.calibration.isEmpty)
        #expect(disk.write(RequestTimeline.build(for: codex, calibration: Self.calibration), key: codexKey))
        #expect(disk.read(try #require(TimelineCache.key(for: codex, calibration: recalibrated))).isHit)
        // But the model its turns are stamped with is an input.
        #expect(disk.read(try #require(TimelineCache.key(for: codexRecord(rollout, model: "gpt-5.2"), calibration: Self.calibration))) == .changed)
    }

    /// A transcript an agent is still writing grows during the walk. A build whose file moved at all between the
    /// stamp taken before it and the one taken after is drawn and never kept; nor is one whose read stopped early.
    @Test func aBuildWhoseFileMovedOrWhoseReadStoppedIsNotKept() throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let before = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        let timeline = RequestTimeline.build(for: record, calibration: Self.calibration)
        let same = TimelineCache.Stamp(size: before.size, modified: before.modified)
        #expect(TimelineCache.keyToStore(timeline, before: before, after: same) == before)
        #expect(TimelineCache.keyToStore(timeline, before: before, after: .init(size: before.size + 120, modified: before.modified)) == nil)
        #expect(TimelineCache.keyToStore(timeline, before: before, after: .init(size: before.size, modified: before.modified + 0.001)) == nil)
        #expect(TimelineCache.keyToStore(timeline, before: before, after: nil) == nil, "the file went while it was read")
        #expect(TimelineCache.keyToStore(timeline, before: nil, after: same) == nil)
        var stopped = timeline
        stopped.readStoppedEarly = true
        #expect(TimelineCache.keyToStore(stopped, before: before, after: same) == nil)
        var someoneElse = timeline
        someoneElse.recordID = "claude|another"
        #expect(TimelineCache.keyToStore(someoneElse, before: before, after: same) == nil)
    }

    /// A read the file system refused is one attempt, not the file: it is drawn with its sentence and not kept, so
    /// the next selection tries again. A directory stands in for the refusal, as `TimelineTests` does.
    @Test func aRefusedReadIsDrawnButNotKept() async throws {
        let refused = TestSandbox.tempDirectory("timeline-cache-refused")
        let record = codexRecord(refused)
        let disk = cache()
        let store = TimelineStore(disk: disk)
        let first = try await store.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        #expect(first.source == .built)
        #expect(first.timeline.readStoppedEarly)
        #expect(first.key == nil)
        await store.settle()
        #expect(disk.entries().isEmpty)

        // Nor is anything kept for a transcript that is gone, or for a session that lives in a database.
        let gone = codexRecord(refused.appending(path: "gone.jsonl"))
        #expect(TimelineCache.key(for: gone, calibration: Self.calibration) == nil)
        let missing = try await store.load(gone, key: "\(gone.id)|1", calibration: Self.calibration)
        #expect(missing.timeline.truncationReason == "this rollout is no longer on disk")
        var database = gone
        database.agent = .opencode
        database.transcriptPath = "db:/tmp/opencode.db#ses_1"
        #expect(!TimelineCache.keeps(database))
        await store.settle()
        #expect(disk.entries().isEmpty)
    }

    // MARK: Another build's cache

    /// The session cache's rule, applied here: a timeline another build of Herdway wrote is never adopted, whatever
    /// else about it matches. The build is checked first, as `SessionIndexer.classifyCache` checks it.
    @Test func anotherBuildsTimelineIsRefusedAndReplaced() async throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let disk = cache()
        let key = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        let timeline = RequestTimeline.build(for: record, calibration: Self.calibration)

        var foreign = key
        foreign.builtBy = "cd:0123456789abcdef-another-build"
        #expect(disk.write(timeline, key: foreign))
        #expect(disk.read(key) == .otherBuild)
        // Another build that also read another version of the file is still refused for being another build.
        foreign.size += 1
        #expect(disk.write(timeline, key: foreign))
        #expect(disk.read(key) == .otherBuild)

        var olderParser = key
        olderParser.parserVersion = RequestTimeline.parserVersion - 1
        #expect(disk.write(timeline, key: olderParser))
        #expect(disk.read(key) == .otherParser)

        // The selection then builds, says why, and its own entry replaces the refused one.
        #expect(disk.write(timeline, key: foreign))
        let store = TimelineStore(disk: disk)
        let rebuilt = try await store.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        #expect(rebuilt.source == .built)
        #expect(rebuilt.miss == .otherBuild)
        #expect(TimelinePaneCopy.stampSource(rebuilt) == "built (kept by another build)")
        await store.settle()
        #expect(disk.read(key) == .hit(timeline))
        #expect(disk.entries().count == 1, "one file per transcript: the refused entry was replaced, not joined")
    }

    // MARK: A corrupt file

    /// An entry that will not decode is moved aside under a name that says so — never adopted, never a crash — and
    /// the next build writes a good one in its place.
    @Test func aCorruptEntryIsSetAsideAndNeverAdopted() async throws {
        let url = try write(try richTranscript())
        let record = try claudeRecord(url)
        let disk = cache()
        let key = try #require(TimelineCache.key(for: record, calibration: Self.calibration))
        let timeline = RequestTimeline.build(for: record, calibration: Self.calibration)
        let entry = disk.folder.appending(path: TimelineCache.fileName(for: key))
        let aside = entry.deletingPathExtension().appendingPathExtension(TimelineCache.setAsideExtension)
        let good = try #require(TimelineCache.encode(timeline, key: key))
        let header = good.prefix { $0 != 0x0A }

        var otherSession = timeline
        otherSession.recordID = "claude|someone-else"
        let damaged: [(String, Data)] = [
            ("garbage", Data("not a timeline at all".utf8)),
            ("empty", Data()),
            ("a key with no body", header + Data([0x0A])),
            ("a body cut short", good.prefix(good.count - 40)),
            ("a header cut short", good.prefix(header.count / 2)),
            ("another session's body under this key", try #require(TimelineCache.encode(otherSession, key: key))),
        ]
        for (what, bytes) in damaged {
            try FileManager.default.createDirectory(at: disk.folder, withIntermediateDirectories: true)
            try bytes.write(to: entry)
            #expect(disk.read(key) == .unreadable, "\(what) was adopted")
            #expect(!FS.exists(entry), "\(what) was left where the next read would find it")
            #expect(FS.exists(aside), "\(what) was not set aside")
            #expect(disk.read(key) == .absent)
        }

        try Data("{\"broken\":".utf8).write(to: entry)
        let store = TimelineStore(disk: disk)
        let rebuilt = try await store.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        #expect(rebuilt.source == .built)
        #expect(rebuilt.miss == .unreadable)
        #expect(rebuilt.timeline == timeline)
        await store.settle()
        #expect(disk.read(key) == .hit(timeline))
    }

    // MARK: Bounds

    /// The folder holds at most `maxEntries` files and `maxBytes` bytes, least recently used out first; a hit is a
    /// use. A set-aside file counts like any entry, and an entry larger than the whole byte bound is not kept.
    @Test func theDiskIsBoundedInEntriesAndBytes() throws {
        let rollouts = try (0..<5).map { _ in try write(try codexRollout()) }
        let records = rollouts.map { codexRecord($0) }
        let keys = try records.map { try #require(TimelineCache.key(for: $0, calibration: Self.calibration)) }
        let timelines = records.map { RequestTimeline.build(for: $0, calibration: Self.calibration) }

        let ticker = Ticker()
        let byCount = cache(maxEntries: 3, ticker: ticker)
        for i in 0..<3 { #expect(byCount.write(timelines[i], key: keys[i])) }
        #expect(byCount.read(keys[0]).isHit, "a use renews the oldest entry")
        #expect(byCount.write(timelines[3], key: keys[3]))
        #expect(byCount.entries().count == 3)
        #expect(byCount.read(keys[1]) == .absent, "the least recently used entry left first")
        #expect(byCount.read(keys[0]).isHit)
        #expect(byCount.read(keys[2]).isHit)
        #expect(byCount.read(keys[3]).isHit)

        let size = Int64(try #require(TimelineCache.encode(timelines[0], key: keys[0])).count)
        let byBytes = cache(maxBytes: size * 2 + size / 2, ticker: ticker)
        for i in 0..<4 { #expect(byBytes.write(timelines[i], key: keys[i])) }
        let held = byBytes.entries()
        #expect(held.count == 2)
        #expect(held.reduce(0) { $0 + $1.bytes } <= byBytes.maxBytes)
        #expect(byBytes.read(keys[3]).isHit)
        #expect(byBytes.read(keys[2]).isHit)

        // One timeline larger than the whole bound is not kept, and nothing is evicted to make room for it. The bound is
        // a byte under *this* timeline's encoding: each fixture rollout carries its own random ids, so two of them encode
        // a few bytes apart, and a bound taken from the first passed or failed by chance (2026-10-02).
        let fourth = Int64(try #require(TimelineCache.encode(timelines[4], key: keys[4])).count)
        let tight = cache(maxBytes: fourth - 1, ticker: ticker)
        #expect(!tight.write(timelines[4], key: keys[4]))
        #expect(tight.entries().isEmpty)

        // A set-aside file is still bytes on disk, and leaves with the oldest.
        let withAside = cache(maxEntries: 2, ticker: ticker)
        #expect(withAside.write(timelines[0], key: keys[0]))
        let damaged = withAside.folder.appending(path: TimelineCache.fileName(for: keys[0]))
        try Data("damaged".utf8).write(to: damaged)
        try FileManager.default.setAttributes([.modificationDate: ticker.next()], ofItemAtPath: damaged.path)
        #expect(withAside.read(keys[0]) == .unreadable)
        #expect(withAside.entries().map { $0.url.pathExtension } == [TimelineCache.setAsideExtension])
        #expect(withAside.write(timelines[1], key: keys[1]))
        #expect(withAside.write(timelines[2], key: keys[2]))
        #expect(withAside.entries().map { $0.url.pathExtension } == [TimelineCache.entryExtension, TimelineCache.entryExtension])
    }

    /// Memory keeps the pane's eight, least recently used out first, and a second bound in points and parts so a
    /// few very long sessions cannot hold more than the store's budget. The newest entry is never evicted for it.
    @Test func theMemoryIsBoundedInEntriesAndWeight() {
        let store = TimelineStore(disk: cache())
        #expect(store.memoryLimit == 8)
        for i in 0..<8 {
            store.store(.init(timeline: synthetic("claude|s\(i)", requests: 3), source: .built), for: "claude|s\(i)|1", recordID: "claude|s\(i)")
        }
        store.touch("claude|s0|1")
        store.store(.init(timeline: synthetic("claude|s8", requests: 3), source: .built), for: "claude|s8|1", recordID: "claude|s8")
        #expect(store.order.count == 8)
        #expect(store.drawn(key: "claude|s1|1", recordID: "claude|s1") == nil, "the least recently used left")
        #expect(store.drawn(key: "claude|s0|1", recordID: "claude|s0") != nil, "a touched entry stays")
        #expect(store.drawn(key: "claude|s8|1", recordID: "claude|s8") != nil)

        // Weight: 100 points of 4 parts weigh 500.
        let heavy = synthetic("claude|h0", requests: 100, parts: 4)
        #expect(TimelineStore.weight(heavy) == 500)
        let light = TimelineStore(disk: cache(), memoryWeight: 1_200)
        for i in 0..<3 {
            light.store(.init(timeline: synthetic("claude|h\(i)", requests: 100, parts: 4), source: .built), for: "claude|h\(i)|1", recordID: "claude|h\(i)")
        }
        #expect(light.order == ["claude|h1|1", "claude|h2|1"])
        #expect(light.heldWeight == 1_000)
        let huge = synthetic("claude|huge", requests: 1_000, parts: 4)
        light.store(.init(timeline: huge, source: .built), for: "claude|huge|1", recordID: "claude|huge")
        #expect(light.order == ["claude|huge|1"], "the newest stays even alone over the budget")
        #expect(light.drawn(key: "claude|huge|1", recordID: "claude|huge") == huge)
    }

    // MARK: Speed

    /// A timing check that runs with the suite: reopening a 600-request timeline from disk stays far inside the
    /// 200 ms budget even in a Debug test host. The Release measurement at 0.8–70 MB is `TimelineReopenMeasurement`
    /// below and `tools/timeline_probe.sh`; see docs/TIMELINE_PERF_RECEIPT.md.
    @Test func reopeningFromDiskIsFastInADebugBuild() async throws {
        let url = try write(try longTranscript(requests: 600))
        let record = try claudeRecord(url)
        let disk = cache()
        let first = TimelineStore(disk: disk)
        let built = try await first.load(record, key: "\(record.id)|1", calibration: Self.calibration)
        #expect(built.source == .built)
        #expect(built.timeline.points.count == 600)
        await first.settle()
        var times: [Double] = []
        for run in 0..<5 {
            let relaunched = TimelineStore(disk: disk)
            let started = ContinuousClock.now
            let reopened = try await relaunched.load(record, key: "\(record.id)|\(run + 2)", calibration: Self.calibration)
            let d = ContinuousClock.now - started
            times.append(Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
            #expect(reopened.source == .disk)
            #expect(reopened.timeline == built.timeline)
        }
        let median = times.sorted()[times.count / 2]
        print(String(format: "TIMELINE-CACHE debug reopen of %d points: median %.1f ms, max %.1f ms",
                     built.timeline.points.count, median * 1_000, (times.max() ?? 0) * 1_000))
        #expect(median < 0.2)
    }
}

/// T79's acceptance, measured in process through the path a selection takes (`TimelineStore.load`): the first open
/// against an empty cache beside the pane's previous detached build, alternated, then 20 reopens each with nothing
/// in memory — a relaunch — from the kept file. Off unless `HERDWAY_TIMELINE_CORPUS` names a folder of synthetic
/// transcripts (`tools/timeline_corpus.py`, with `--codex-out` for rollouts). The numbers only mean something from
/// an optimized build, in a mirror outside ~/Desktop whose test target holds just `TestSandbox.swift` and this file
/// (a Release test bundle does not link with `SweepTenAppTests`):
///
///     TEST_RUNNER_HERDWAY_TIMELINE_CORPUS=<folder> xcodebuild -project Herdway.xcodeproj -scheme Herdway \
///         -configuration Release ENABLE_TESTABILITY=YES -only-testing:HerdwayTests/TimelineReopenMeasurement test
///
/// xcodebuild hands its own `TEST_RUNNER_`-prefixed environment to the test process without the prefix;
/// `HERDWAY_TIMELINE_RUNS` and `HERDWAY_TIMELINE_FIRST_RUNS` change the counts. The folder's `.jsonl` files are read as
/// Claude transcripts, and `*rollout*.jsonl` as Codex rollouts. docs/TIMELINE_PERF_RECEIPT.md has the results.
@Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_TIMELINE_CORPUS"] != nil))
@MainActor
struct TimelineReopenMeasurement {
    private func seconds(_ body: () async throws -> Void) async rethrows -> Double {
        let start = ContinuousClock.now
        try await body()
        let d = ContinuousClock.now - start
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Nearest rank, as the receipt computes it: rank `ceil(0.95 × n)`.
    private func p95(_ xs: [Double]) -> Double {
        let sorted = xs.sorted()
        return sorted[max(0, Int((0.95 * Double(sorted.count)).rounded(.up)) - 1)]
    }

    private func median(_ xs: [Double]) -> Double { xs.sorted()[xs.count / 2] }

    @Test func reopenP95AtEachSize() async throws {
        let folder = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["HERDWAY_TIMELINE_CORPUS"]))
        let files = FS.children(of: folder).filter { $0.pathExtension == "jsonl" }.sorted { FS.fileSize($0) < FS.fileSize($1) }
        #expect(!files.isEmpty)
        let calibration = TimelineCacheTests.calibration
        let runs = Int(ProcessInfo.processInfo.environment["HERDWAY_TIMELINE_RUNS"] ?? "") ?? 20
        let firstRuns = Int(ProcessInfo.processInfo.environment["HERDWAY_TIMELINE_FIRST_RUNS"] ?? "") ?? 3
        for file in files {
            let isCodex = file.lastPathComponent.contains("rollout")
            let record: SessionRecord
            if isCodex {
                record = SessionRecord(agent: .codex, sessionId: file.deletingPathExtension().lastPathComponent, projectPath: "/p",
                                       title: "t", firstPrompt: "", startedAt: nil, endedAt: nil, models: ["gpt-5.1-codex"],
                                       usage: TokenUsage(), costEstimate: nil, turns: 0, userMessages: 0, toolCalls: [:],
                                       toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                                       firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                                       transcriptPath: file.path, transcriptBytes: FS.fileSize(file), cliVersion: nil,
                                       gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
            } else {
                record = try #require(ClaudeTranscripts.parse(file))
            }
            // First open: what a selection cost before this cache — the pane's own detached build at user-initiated
            // priority — against the store with an empty folder, which is what it costs now. Alternated, and in
            // alternating order, so drift in the machine lands on both.
            var bare: [Double] = [], cold: [Double] = []
            var disk = TimelineCache(directory: TestSandbox.tempDirectory("timeline-measure"))
            for run in 0..<firstRuns {
                let before = {
                    await self.seconds {
                        _ = await Task.detached(priority: .userInitiated) {
                            RequestTimeline.build(for: record, calibration: calibration)
                        }.value
                    }
                }
                if run % 2 == 0 { bare.append(await before()) }
                disk = TimelineCache(directory: TestSandbox.tempDirectory("timeline-measure"))
                let store = TimelineStore(disk: disk)
                cold.append(try await seconds {
                    let r = try await store.load(record, key: "\(record.id)|cold\(run)", calibration: calibration)
                    #expect(r.source == .built)
                })
                await store.settle()
                if run % 2 == 1 { bare.append(await before()) }
            }
            var reopen: [Double] = []
            var shape = ""
            for run in 0..<runs {
                let relaunched = TimelineStore(disk: disk)
                reopen.append(try await seconds {
                    let r = try await relaunched.load(record, key: "\(record.id)|warm\(run)", calibration: calibration)
                    #expect(r.source == .disk)
                    shape = "\(r.timeline.points.count) points, \(TimelineStore.weight(r.timeline) - r.timeline.points.count) parts"
                })
            }
            let entry = disk.entries().first?.bytes ?? 0
            print(String(format: "TIMELINE-REOPEN %@ %lld bytes (%@; entry %.2f MB) | first open: before this cache median %.0f ms, through the store median %.0f ms (n=%d) | reopen from disk: median %.1f ms, p95 %.1f ms, max %.1f ms (n=%d)",
                         file.lastPathComponent, FS.fileSize(file), shape, Double(entry) / 1e6,
                         median(bare) * 1_000, median(cold) * 1_000, firstRuns,
                         median(reopen) * 1_000, p95(reopen) * 1_000, (reopen.max() ?? 0) * 1_000, runs))
            func raw(_ xs: [Double]) -> String { xs.map { String(format: "%.4f", $0) }.joined(separator: ", ") }
            print("TIMELINE-REOPEN-RAW \(file.lastPathComponent) before: \(raw(bare)) | store first open: \(raw(cold)) | reopen: \(raw(reopen))")
            #expect(p95(reopen) <= 0.2)
        }
    }
}
