import Testing
import Foundation
@testable import Herdway

/// Regressions for T10 of `docs/PRIORITIES-5.md`: quota history and pace, from the samples that already exist.
///
/// Every fixture here is written under `TestSandbox.tempDirectory(_:)`. Nothing reads `~/.codex`, `~/.claude`
/// or the repository's own sources: an unguarded read from the test host stalls the whole suite behind a
/// macOS folder-consent dialog that nobody is there to answer.
enum QuotaFixtures {
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    /// One `token_count` event in the shape Codex actually writes it, read off a rollout on this Mac on
    /// 2026-09-08: `info` with the two cumulative counters, then `rate_limits` carrying `limit_id`, a
    /// `primary` window of `used_percent` / `window_minutes` / epoch `resets_at`, a null `secondary`, the
    /// `credits` block and `plan_type`.
    static func tokenCount(at: Date, usedPercent: Double, resetsAt: Date,
                           windowMinutes: Int = 10_080, limitID: String = "codex") -> String {
        """
        {"timestamp":"\(iso.string(from: at))","ordinal":16,"type":"event_msg","payload":{"type":"token_count",\
        "info":{"total_token_usage":{"input_tokens":26747,"cached_input_tokens":12416,"cache_write_input_tokens":0,\
        "output_tokens":343,"reasoning_output_tokens":173,"total_tokens":27090},\
        "last_token_usage":{"input_tokens":26747,"cached_input_tokens":12416,"cache_write_input_tokens":0,\
        "output_tokens":343,"reasoning_output_tokens":173,"total_tokens":27090},"model_context_window":258400},\
        "rate_limits":{"limit_id":"\(limitID)","limit_name":null,\
        "primary":{"used_percent":\(usedPercent),"window_minutes":\(windowMinutes),"resets_at":\(Int(resetsAt.timeIntervalSince1970))},\
        "secondary":null,"credits":{"has_credits":false,"unlimited":false,"balance":"0"},"individual_limit":null,\
        "spend_control_reached":null,"plan_type":"pro","rate_limit_reached_type":null}}}
        """
    }

    /// The window the same block produces, built through `QuotaReader` so a stored sample and the card it
    /// belongs under can never be given different ids by the fixture.
    static func codexWindow(at: Date, usedPercent: Double, resetsAt: Date,
                            windowMinutes: Int = 10_080, limitID: String = "codex") -> QuotaWindow? {
        let line = Data(tokenCount(at: at, usedPercent: usedPercent, resetsAt: resetsAt,
                                   windowMinutes: windowMinutes, limitID: limitID).utf8)
        guard let o = JSONL.object(line), let p = o["payload"] as? [String: Any],
              let rl = p["rate_limits"] as? [String: Any] else { return nil }
        return QuotaReader.parseCodexRateLimits(rl, fetchedAt: at, source: "fixture").first
    }

    /// A rollout of `count` turns, one a minute, each one carrying the account's limits.
    @discardableResult
    static func rollout(in dir: URL, name: String = "rollout.jsonl", count: Int, endingAt: Date,
                        from: Double = 10, to: Double = 40, resetsAt: Date) -> URL {
        var lines: [String] = []
        for i in 0..<count {
            let at = endingAt.addingTimeInterval(Double(i - count + 1) * 60)
            let used = from + (to - from) * Double(i) / Double(max(1, count - 1))
            lines.append(tokenCount(at: at, usedPercent: (used * 10).rounded() / 10, resetsAt: resetsAt))
        }
        let url = dir.appending(path: name)
        try? Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        return url
    }

    /// `cachedUsageUtilization` in the shape `~/.claude.json` holds it: one `fetchedAtMs`, and a `limits`
    /// array whose entries carry `kind`, `group`, `percent`, `severity`, `resets_at` and `is_active`.
    static func claudeWindows(fetchedAt: Date, percent: Double, resetsAt: Date) -> [QuotaWindow] {
        let state: [String: Any] = [
            "fetchedAtMs": fetchedAt.timeIntervalSince1970 * 1000,
            "utilization": ["limits": [["kind": "weekly_all", "group": "weekly", "percent": percent,
                                        "severity": "normal", "resets_at": iso.string(from: resetsAt),
                                        "is_active": true] as [String: Any]]],
        ]
        return QuotaReader.parseClaude(state, source: "fixture")
    }

    static func sample(_ window: String, at: Date, used: Double, resets: Date?) -> QuotaSample {
        QuotaSample(window: window, at: at, usedPercent: used, resetsAt: resets)
    }
}

@Suite struct QuotaCandidateTests {
    @Test func keepsOnlyTheNewestSixWithStableTies() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        func record(_ id: String, _ path: String, _ end: Date?, agent: AgentKind = .codex) -> SessionRecord {
            SessionRecord(agent: agent, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                          startedAt: nil, endedAt: end, models: [], usage: TokenUsage(), costEstimate: nil,
                          turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                          agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                          contextWindow: nil, transcriptPath: path, transcriptBytes: 0, cliVersion: nil,
                          gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        }
        var index = SessionIndex()
        index.sessions = [
            record("nil-b", "/nil-b", nil), record("tie-z", "/z", now.addingTimeInterval(2)),
            record("old", "/old", now.addingTimeInterval(-1)), record("mid", "/mid", now.addingTimeInterval(1)),
            record("db", "db:thread", now.addingTimeInterval(100)),
            record("claude", "/claude", now.addingTimeInterval(100), agent: .claude),
            record("nil-a", "/nil-a", nil), record("late", "/late", now.addingTimeInterval(3)),
            record("tie-a", "/a", now.addingTimeInterval(2)),
        ]
        #expect(QuotaReader.codexCandidates(index).map(\.id) == ["late", "tie-a", "tie-z", "mid", "old", "nil-a"])
    }
}

// MARK: - The store

/// One file, one process, so the tests that write it run one at a time. Swift Testing runs suites in
/// parallel and every one of these exercises the same store file under the sandbox root.
@Suite(.sandboxedWrites, .serialized)
struct QuotaHistoryStoreTests {
    /// The store's own name, not a copy of it. Spelling it again here is how these tests came to delete
    /// `quota-history-v1.json` while the store had moved to v2 — every one of them then loaded whatever the
    /// previous test had left behind and asserted a count that was not its own.
    private var storeFile: URL { FS.cachesDirectory.appending(path: QuotaHistory.fileName) }

    private func freshStore() -> QuotaHistory {
        try? FileManager.default.removeItem(at: storeFile)
        return QuotaHistory()
    }

    /// The acceptance sentence: on the first launch after this shipped, the Codex weekly card carries a
    /// sparkline from the days already on disk and waits for nothing. 150 turns of one rollout, one pass,
    /// and the card has a line — the store was empty when the pass began.
    @Test func theWeeklyCardDrawsAHundredPointsFromRolloutsAlreadyOnDisk() async throws {
        let dir = TestSandbox.tempDirectory("quota-history")
        let now = Date()
        let reset = now.addingTimeInterval(2 * 86_400)
        let url = QuotaFixtures.rollout(in: dir, count: 150, endingAt: now, resetsAt: reset)
        let store = freshStore()
        let before = await store.load()
        #expect(before.sampleCount == 0)

        let after = await store.harvestCodex([.init(path: url.path, fingerprint: "fp1", endedAt: now)], now: now)
        let window = try #require(QuotaFixtures.codexWindow(at: now, usedPercent: 40, resetsAt: reset))
        let trend = after.trend(for: window, at: now)
        #expect(trend.samples.count == 150)
        #expect(trend.drawnPoints >= 100)
        #expect(trend.isDrawable)
        // One run: a turn a minute never trips the quiet-gap rule, and `resets_at` never moved.
        #expect(trend.segments.count == 1)
    }

    /// The ledger is what keeps that from being paid twice. A rollout already read at this fingerprint is
    /// not opened again, however much has been appended to it since; a fingerprint the index has not seen
    /// before is.
    @Test func aRolloutIsReadOncePerFingerprint() async throws {
        let dir = TestSandbox.tempDirectory("quota-harvest-once")
        let now = Date()
        let reset = now.addingTimeInterval(2 * 86_400)
        let url = QuotaFixtures.rollout(in: dir, count: 20, endingAt: now.addingTimeInterval(-7200), resetsAt: reset)
        let store = freshStore()
        let first = await store.harvestCodex([.init(path: url.path, fingerprint: "fp1", endedAt: now)], now: now)
        #expect(first.sampleCount == 20)

        // Rewritten with 20 more turns, but the index still calls it fp1.
        QuotaFixtures.rollout(in: dir, count: 40, endingAt: now, resetsAt: reset)
        let again = await store.harvestCodex([.init(path: url.path, fingerprint: "fp1", endedAt: now)], now: now)
        #expect(again.sampleCount == 20)

        let rescanned = await store.harvestCodex([.init(path: url.path, fingerprint: "fp2", endedAt: now)], now: now)
        #expect(rescanned.sampleCount > 20)
    }

    @Test func aFailedHarvestCanRetryTheSameFingerprintAfterReopening() async throws {
        let dir = TestSandbox.tempDirectory("quota-harvest-retry")
        let now = Date()
        let source = QuotaFixtures.rollout(in: dir, count: 20, endingAt: now,
                                           resetsAt: now.addingTimeInterval(2 * 86_400))
        let bytes = try Data(contentsOf: source)
        let path = dir.appending(path: "temporarily-unreadable.jsonl")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        let candidate = QuotaHistory.Rollout(path: path.path, fingerprint: "same-fingerprint", endedAt: now)

        let first = await freshStore().harvestCodex([candidate], now: now)
        #expect(first.sampleCount == 0)
        try FileManager.default.removeItem(at: path)
        try bytes.write(to: path)

        // A new actor reloads the persisted ledger, as Herdway does after relaunch. The source recovered but
        // the supplied fingerprint has not moved; a failed first read must not have marked it harvested.
        let recovered = await QuotaHistory().harvestCodex([candidate], now: now)
        #expect(recovered.sampleCount == 20)
    }

    @Test(arguments: ["parent_thread_id", "forked_from_id"], ["replay-only", "later-counter", "communication"])
    func anOversizedRolloutsReplayDoesNotEnterQuotaHistory(_ parentKey: String, _ boundary: String) async throws {
        let dir = TestSandbox.tempDirectory("quota-large-replay")
        let url = dir.appending(path: "rollout.jsonl")
        let started = Date(timeIntervalSince1970: 1_790_000_000)
        let reset = started.addingTimeInterval(86_400)
        let header: [String: Any] = ["type": "session_meta", "payload": [
            "timestamp": QuotaFixtures.iso.string(from: started), parentKey: "parent-thread"
        ]]
        var head = try JSONSerialization.data(withJSONObject: header)
        head.append(0x0A)
        try head.write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        // A sparse padding line puts the metadata outside the bounded tail without allocating a
        // 60 MB fixture. The tail discards this incomplete line before reaching the quota records.
        try handle.seek(toOffset: UInt64(QuotaHistory.fullReadLimit + 1))
        var ending = "\n" + QuotaFixtures.tokenCount(at: started, usedPercent: 12, resetsAt: reset) + "\n"
        if boundary == "communication" {
            ending += #"{"type":"inter_agent_communication_metadata","payload":{}}"# + "\n"
        }
        if boundary != "replay-only" {
            let ownAt = boundary == "communication" ? started : started.addingTimeInterval(10)
            ending += QuotaFixtures.tokenCount(at: ownAt, usedPercent: 25, resetsAt: reset) + "\n"
        }
        try handle.write(contentsOf: Data(ending.utf8))
        let candidate = QuotaHistory.Rollout(path: url.path, fingerprint: "oversized", endedAt: started)
        let after = await freshStore().harvestCodex([candidate], now: started)
        let percentages = after.series.values.flatMap { $0.map(\.usedPercent) }
        #expect(percentages == (boundary == "replay-only" ? [] : [25]))
        let reopened = await QuotaHistory().load()
        #expect(reopened.sampleCount == after.sampleCount)
    }

    /// A rollout that cannot hold a sample inside any window still in force is not opened at all. The
    /// longest window either agent publishes is seven days.
    @Test func aRolloutOlderThanEveryLiveWindowIsNotRead() async throws {
        let dir = TestSandbox.tempDirectory("quota-harvest-old")
        let now = Date()
        let old = now.addingTimeInterval(-30 * 86_400)
        let url = QuotaFixtures.rollout(in: dir, count: 20, endingAt: old, resetsAt: old.addingTimeInterval(86_400))
        let store = freshStore()
        let after = await store.harvestCodex([.init(path: url.path, fingerprint: "fp", endedAt: old)], now: now)
        #expect(after.sampleCount == 0)
    }

    /// The plan's de-duplication rule: `resets_at` + `used_percent` + the minute. Codex writes a block per
    /// turn and turns are a minute apart, so without this the store keeps thousands of identical points.
    @Test func samplesAreDistinctByResetPercentageAndMinute() async throws {
        let store = freshStore()
        let base = Date(timeIntervalSince1970: 1_788_919_800)   // an exact minute boundary
        let reset = base.addingTimeInterval(86_400)
        let same = QuotaFixtures.sample("codex|codex|10080", at: base, used: 30, resets: reset)
        let sameMinute = QuotaFixtures.sample("codex|codex|10080", at: base.addingTimeInterval(31), used: 30, resets: reset)
        let newPercent = QuotaFixtures.sample("codex|codex|10080", at: base.addingTimeInterval(32), used: 31, resets: reset)
        let nextMinute = QuotaFixtures.sample("codex|codex|10080", at: base.addingTimeInterval(60), used: 30, resets: reset)
        let after = await store.record([same, sameMinute, newPercent, nextMinute, same])
        #expect(after.samples(for: "codex|codex|10080").count == 3)
    }

    /// The bound is a count, not an age, so it does not depend on the clock. The oldest points go and the
    /// newest stay — the sparkline draws the window in force.
    @Test func theStoreKeepsItsCapacityAndDropsTheOldestFirst() async throws {
        let store = freshStore()
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let extra = 50
        let samples = (0..<(QuotaHistory.capacityPerWindow + extra)).map {
            QuotaFixtures.sample("codex|codex|10080", at: base.addingTimeInterval(Double($0) * 60),
                                 used: Double($0 % 100), resets: nil)
        }
        let after = await store.record(samples)
        let kept = after.samples(for: "codex|codex|10080")
        #expect(kept.count == QuotaHistory.capacityPerWindow)
        #expect(kept.last?.at == samples.last?.at)
        #expect(kept.first?.at == samples[extra].at)
        // Thinning the series never moves the date the card states as the beginning of its history.
        #expect(after.firstSeen["codex|codex|10080"] == base)
    }

    /// A file Herdway cannot read is set aside under a name that says what it is, not overwritten. Same rule
    /// as `FixLedger`: the next save would otherwise destroy whatever was in it.
    @Test(arguments: [false, true])
    func anUnreadableStoreIsMovedAsideRatherThanOverwritten(archiveAlreadyExists: Bool) async throws {
        _ = freshStore()
        for stale in FS.children(of: FS.cachesDirectory)
        where stale.lastPathComponent.hasPrefix(QuotaHistory.unreadablePrefix) {
            try? FileManager.default.removeItem(at: stale)
        }
        let older = Data("older unreadable history".utf8)
        if archiveAlreadyExists {
            let second = Int(Date().timeIntervalSince1970)
            // Occupy the old timestamp-only name across a minute so a second boundary cannot hide the collision.
            for timestamp in (second - 1)...(second + 60) {
                try older.write(to: FS.cachesDirectory.appending(path: "\(QuotaHistory.unreadablePrefix)\(timestamp).json"))
            }
        }
        let garbage = Data("{\"samples\": not json".utf8)
        try garbage.write(to: storeFile)
        let store = QuotaHistory()
        let loaded = await store.load()
        #expect(loaded.sampleCount == 0)
        _ = await store.record([QuotaFixtures.sample("codex|codex|10080", at: Date(), used: 5, resets: nil)])

        let aside = FS.children(of: FS.cachesDirectory)
            .filter { $0.lastPathComponent.hasPrefix(QuotaHistory.unreadablePrefix) }
        #expect(aside.count == (archiveAlreadyExists ? 63 : 1))
        let copies = try aside.map { try Data(contentsOf: $0) }
        #expect(copies.filter { $0 == garbage }.count == 1)
        #expect(copies.filter { $0 == older }.count == (archiveAlreadyExists ? 62 : 0))
        // And the live file is readable again.
        let reread = await QuotaHistory().load()
        #expect(reread.sampleCount == 1)
    }

    @Test func aFailedHistoryRecoveryIsRetriedBeforeSaving() async throws {
        _ = freshStore()
        let original = Data("unreadable history to preserve".utf8)
        try original.write(to: storeFile)
        // Lock only this fixture, leaving the shared cache directory available to other suites.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: storeFile.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: storeFile.path) }
        let store = QuotaHistory()
        #expect(await store.load().sampleCount == 0)
        #expect(try Data(contentsOf: storeFile) == original)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: storeFile.path)
        _ = await store.record([QuotaFixtures.sample("codex|codex|10080", at: Date(), used: 5, resets: nil)])

        let archives = FS.children(of: FS.cachesDirectory)
            .filter { $0.lastPathComponent.hasPrefix(QuotaHistory.unreadablePrefix) }
        #expect(archives.contains { (try? Data(contentsOf: $0)) == original })
        #expect(await QuotaHistory().load().sampleCount == 1)
    }

    /// Claude keeps one snapshot and overwrites it, so its series is exactly the distinct fetches Herdway
    /// watched go by — and the caption says when the first of them was, rather than implying a week.
    @Test func theClaudeSeriesBeginsAtTheFirstFetchHerdwaySawAndSaysSo() async throws {
        let store = freshStore()
        let reset = Date(timeIntervalSince1970: 1_789_435_526)
        let first = reset.addingTimeInterval(-6 * 86_400)
        let later = first.addingTimeInterval(4 * 3600)

        let firstWindows = QuotaFixtures.claudeWindows(fetchedAt: first, percent: 34, resetsAt: reset)
        _ = await store.record(firstWindows.compactMap { QuotaSample($0) })
        // The same cache read again is the same fetch; only a new `fetchedAtMs` is a new point.
        _ = await store.record(firstWindows.compactMap { QuotaSample($0) })
        let snapshot = await store.record(QuotaFixtures.claudeWindows(fetchedAt: later, percent: 41, resetsAt: reset)
            .compactMap { QuotaSample($0) })

        let window = try #require(firstWindows.first)
        let trend = snapshot.trend(for: window, at: later)
        #expect(trend.samples.count == 2)
        #expect(trend.firstSeen == first)
        #expect(trend.caption.contains(Format.date(first)))
        #expect(trend.caption.contains("overwrites"))
        // Four hours between two readings of a cache nobody was looking at is not a break in the line.
        #expect(trend.segments.count == 1)
    }
}

// MARK: - The seam in the index walk

/// The samples are on the very lines the Codex record is already built from, which is why collecting them
/// costs no read. `record(for:)` keeps its old shape for every caller that only wants the record.
@Suite(.sandboxedWrites)
struct CodexIndexHistorySeamTests {
    @Test func theIndexWalkReturnsTheSamplesItAlreadyReads() throws {
        let dir = TestSandbox.tempDirectory("quota-seam")
        let now = Date()
        let url = QuotaFixtures.rollout(in: dir, count: 12, endingAt: now, resetsAt: now.addingTimeInterval(86_400))
        let thread = CodexSessions.Thread(id: "seam", rolloutPath: url.path, createdAt: now.addingTimeInterval(-720),
                                          updatedAt: now, cwd: "/tmp/p", title: "t", tokensUsed: 0, model: nil,
                                          gitBranch: nil, cliVersion: "0.148.0", firstUserMessage: "",
                                          archived: false, isSubagent: false, source: "cli")
        let built = CodexSessions.indexed(thread)
        let record = try #require(built.record)
        #expect(record.transcriptFullyParsed)
        #expect(built.samples.count == 12)
        #expect(built.samples.allSatisfy { $0.window.hasPrefix("codex|codex|10080") })
        // The old entry point still answers the question it always did.
        #expect(CodexSessions.record(for: thread)?.sessionId == record.sessionId)
    }

    /// The counter that reads these events must not change: a rate-limit block sits on a `token_count` event
    /// whose `info` is present here, and the usage numbers still come out of it.
    @Test func collectingSamplesDoesNotDisturbTheUsageCounter() throws {
        let dir = TestSandbox.tempDirectory("quota-seam-usage")
        let now = Date()
        let url = QuotaFixtures.rollout(in: dir, count: 3, endingAt: now, resetsAt: now.addingTimeInterval(86_400))
        let thread = CodexSessions.Thread(id: "usage", rolloutPath: url.path, createdAt: now, updatedAt: now,
                                          cwd: "/tmp/p", title: "t", tokensUsed: 0, model: nil, gitBranch: nil,
                                          cliVersion: "0.148.0", firstUserMessage: "", archived: false,
                                          isSubagent: false, source: "cli")
        let record = try #require(CodexSessions.indexed(thread).record)
        #expect(record.usage.cacheRead == 12_416)
        #expect(record.usage.output == 343)
        #expect(record.contextWindow == 258_400)
    }
}

// MARK: - What the line may claim

/// The line is drawn only where the samples support it, and the sentence under it is arithmetic over hours
/// it names. Neither is a forecast of the vendor's counter.
struct QuotaTrendTests {
    private let window = "codex|codex|10080"
    private let base = Date(timeIntervalSince1970: 1_788_800_000)

    private func codexWindow(used: Double, resetsIn: TimeInterval, at: Date) -> QuotaWindow? {
        QuotaFixtures.codexWindow(at: at, usedPercent: used, resetsAt: at.addingTimeInterval(resetsIn))
    }

    /// The acceptance fixture: a reset between two samples draws two segments, not one line through it.
    @Test func aResetBetweenTwoSamplesDrawsTwoSegments() {
        let firstReset = base.addingTimeInterval(3600)
        let samples = [
            QuotaFixtures.sample(window, at: base, used: 96, resets: firstReset),
            QuotaFixtures.sample(window, at: base.addingTimeInterval(600), used: 2,
                                 resets: firstReset.addingTimeInterval(7 * 86_400)),
        ]
        let runs = QuotaTrend.segments(samples, quietGap: QuotaTrend.quietGap(for: .codex))
        #expect(runs.count == 2)
        #expect(runs.allSatisfy { $0.count == 1 })
    }

    /// And the second of a pair whose reset merely jitters — Codex's own value moves a second between
    /// consecutive events — stays on the same line.
    @Test func aSecondOfJitterInTheResetTimeIsNotAReset() {
        let reset = base.addingTimeInterval(5 * 86_400)
        let samples = [
            QuotaFixtures.sample(window, at: base, used: 30, resets: reset),
            QuotaFixtures.sample(window, at: base.addingTimeInterval(120), used: 31, resets: reset.addingTimeInterval(1)),
            QuotaFixtures.sample(window, at: base.addingTimeInterval(240), used: 32, resets: reset.addingTimeInterval(13)),
        ]
        #expect(QuotaTrend.segments(samples, quietGap: QuotaTrend.quietGap(for: .codex)).count == 1)
    }

    /// An hour with no Codex turn is an hour Codex was not running. 2,353 of this Mac's 2,370 consecutive
    /// September samples are less than an hour apart, so the seventeen that are not are gaps, and a line
    /// across one would draw a spend no sample records.
    @Test func anHourWithNoCodexTurnBreaksTheLine() {
        let reset = base.addingTimeInterval(5 * 86_400)
        let samples = [
            QuotaFixtures.sample(window, at: base, used: 30, resets: reset),
            QuotaFixtures.sample(window, at: base.addingTimeInterval(3601), used: 44, resets: reset),
        ]
        #expect(QuotaTrend.segments(samples, quietGap: QuotaTrend.quietGap(for: .codex)).count == 2)
        // Claude's snapshot is refreshed when someone looks at it, so the same gap there is nobody looking.
        #expect(QuotaTrend.segments(samples, quietGap: QuotaTrend.quietGap(for: .claude)).count == 1)
    }

    /// Only the samples inside the window now in force are drawn: an earlier window's percentages describe a
    /// period that has ended.
    @Test func onlyTheWindowNowInForceIsDrawn() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 40, resetsIn: 86_400, at: at))
        let start = try #require(w.windowStart)
        let samples = [
            QuotaFixtures.sample(w.id, at: start.addingTimeInterval(-3600), used: 90, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: start.addingTimeInterval(60), used: 5, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: at, used: 40, resets: w.resetsAt),
        ]
        #expect(QuotaTrend.current(samples, window: w).count == 2)
    }

    /// Fewer than two samples an hour apart is no pace at all, and the card says nothing rather than
    /// extrapolating from minutes.
    @Test func thePaceSentenceIsAbsentWithFewerThanTwoSamplesAnHourApart() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 43, resetsIn: 3 * 86_400, at: at))
        let one = [QuotaFixtures.sample(w.id, at: at, used: 43, resets: w.resetsAt)]
        #expect(QuotaTrend.pace(in: one, window: w, now: at) == nil)

        let tooClose = [
            QuotaFixtures.sample(w.id, at: at.addingTimeInterval(-3540), used: 30, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: at, used: 43, resets: w.resetsAt),
        ]
        #expect(QuotaTrend.pace(in: tooClose, window: w, now: at) == nil)
    }

    /// And with an hour or more it names the hours it measured, says "at that pace", and never says "will".
    @Test func thePaceSentenceNamesItsHoursAndNeverSaysWill() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 43, resetsIn: 5 * 86_400, at: at))
        let run = [
            QuotaFixtures.sample(w.id, at: at.addingTimeInterval(-5.6 * 3600), used: 30, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: at, used: 43, resets: w.resetsAt),
        ]
        let sentence = try #require(QuotaTrend.pace(in: run, window: w, now: at))
        #expect(sentence.contains("13 points"))
        #expect(sentence.contains("5.6 h"))
        #expect(sentence.contains("at that pace"))
        #expect(sentence.contains("would be empty in"))
        #expect(!sentence.lowercased().contains("will"))
    }

    /// The rule stated as a rule, over every sentence this function can produce on a spread of inputs: the
    /// word "will" may never appear without "at that pace" beside it.
    @Test func noSentenceEverSaysWillWithoutAtThatPace() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        for used in stride(from: 0.0, through: 100.0, by: 7.0) {
            for hours in [1.0, 2.5, 9.0, 40.0] {
                for resetsIn in [1800.0, 6 * 3600.0, 6 * 86_400.0] {
                    let w = try #require(codexWindow(used: used, resetsIn: resetsIn, at: at))
                    let run = [
                        QuotaFixtures.sample(w.id, at: at.addingTimeInterval(-hours * 3600),
                                             used: max(0, used - 9), resets: w.resetsAt),
                        QuotaFixtures.sample(w.id, at: at, used: used, resets: w.resetsAt),
                    ]
                    guard let sentence = QuotaTrend.pace(in: run, window: w, now: at) else { continue }
                    if sentence.lowercased().contains("will") { #expect(sentence.contains("at that pace")) }
                }
            }
        }
    }

    /// When the vendor's own clock gets there first the sentence says so, rather than leaving two durations
    /// a line apart to be subtracted by the reader.
    @Test func thePaceSentenceNamesTheResetWhenItComesFirst() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 43, resetsIn: 2 * 3600, at: at))
        let run = [
            QuotaFixtures.sample(w.id, at: at.addingTimeInterval(-5.6 * 3600), used: 30, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: at, used: 43, resets: w.resetsAt),
        ]
        let sentence = try #require(QuotaTrend.pace(in: run, window: w, now: at))
        #expect(sentence.contains("It resets in 2h first."))
    }

    /// Hours in which nothing was spent get a sentence of their own, with no projection in it.
    @Test func hoursWithNoSpendMakeNoProjection() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 30, resetsIn: 3 * 86_400, at: at))
        let run = [
            QuotaFixtures.sample(w.id, at: at.addingTimeInterval(-3 * 3600), used: 30, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: at, used: 30, resets: w.resetsAt),
        ]
        let sentence = try #require(QuotaTrend.pace(in: run, window: w, now: at))
        #expect(sentence == "No more of this window spent in the 3.0 h sampled.")
        #expect(!sentence.contains("empty"))
    }

    /// The pace is averaged across a quiet gap but never across a reset. Measured on this Mac tonight: the
    /// weekly window's current samples break once, on a 16.6 h gap with no turns in it, and the stretch since
    /// the window opened is 20.9 h and 52 points — the pace the card exists to state. Measured over the last
    /// drawn run alone it would have been the twenty-five minutes after that gap.
    @Test func theQuietGapIsInsideThePaceAndTheResetIsNot() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 64, resetsIn: 5 * 86_400, at: at))
        let opened = at.addingTimeInterval(-20.9 * 3600)
        // Two turns when the window opened, then nothing for most of a day, then two more just now. The
        // fixture's first pair has to be inside the quiet gap itself: an hour of silence breaks the line
        // wherever it falls, so a four-hour hole between the first two samples would make three runs and the
        // assertion below would be about the fixture rather than about the rule.
        let quiet = [
            QuotaFixtures.sample(w.id, at: opened, used: 12, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: opened.addingTimeInterval(1800), used: 40, resets: w.resetsAt),
            // 20 h with no turn in it: two runs on the chart, one stretch for the pace.
            QuotaFixtures.sample(w.id, at: at.addingTimeInterval(-1500), used: 61, resets: w.resetsAt),
            QuotaFixtures.sample(w.id, at: at, used: 64, resets: w.resetsAt),
        ]
        #expect(QuotaTrend.segments(quiet, quietGap: QuotaTrend.quietGap(for: .codex)).count == 2)
        #expect(QuotaTrend.sinceLastReset(quiet).count == 4)
        let sentence = try #require(QuotaTrend.pace(in: QuotaTrend.sinceLastReset(quiet), window: w, now: at))
        #expect(sentence.contains("52 points"))
        #expect(sentence.contains("20.9 h"))

        // A reset in the same stretch cuts it: the counter started again.
        let afterReset = quiet.dropLast() + [
            QuotaFixtures.sample(w.id, at: at, used: 64, resets: w.resetsAt?.addingTimeInterval(7 * 86_400)),
        ]
        #expect(QuotaTrend.sinceLastReset(Array(afterReset)).count == 1)
        #expect(QuotaTrend.pace(in: QuotaTrend.sinceLastReset(Array(afterReset)), window: w, now: at) == nil)
    }

    /// A run longer than a card is wide is thinned, and keeps both of its ends, so the sentence and the line
    /// describe the same two samples.
    @Test func aLongRunIsThinnedButKeepsItsEnds() {
        let reset = base.addingTimeInterval(7 * 86_400)
        let samples = (0..<1_200).map {
            QuotaFixtures.sample(window, at: base.addingTimeInterval(Double($0) * 60),
                                 used: Double($0) / 20, resets: reset)
        }
        let thinned = QuotaTrend.thin(samples)
        #expect(thinned.count <= QuotaTrend.maximumDrawnPoints)
        #expect(thinned.count >= 100)
        #expect(thinned.first == samples.first)
        #expect(thinned.last == samples.last)
        // Still in order, and never the same sample twice.
        #expect(zip(thinned, thinned.dropFirst()).allSatisfy { $0.0.at < $0.1.at })
    }

    @Test func thinningKeepsAOneSampleSpike() {
        let reset = base.addingTimeInterval(7 * 86_400)
        let samples = (0..<1_200).map { index in
            QuotaFixtures.sample(window, at: base.addingTimeInterval(Double(index) * 60),
                                 used: index == 601 ? 95 : 10, resets: reset)
        }
        let thinned = QuotaTrend.thin(samples)
        #expect(thinned.count <= QuotaTrend.maximumDrawnPoints)
        #expect(thinned.contains { $0.at == samples[601].at && $0.usedPercent == 95 })
        #expect(thinned.first == samples.first && thinned.last == samples.last)
    }

    /// One reading is not a chart: it says less than the percentage printed above it. Two are drawn, whether
    /// or not they fall in the same run — round 9 draws separate short runs as the points they are.
    @Test func oneSampleDrawsNothing() throws {
        let at = base.addingTimeInterval(6 * 86_400)
        let w = try #require(codexWindow(used: 40, resetsIn: 86_400, at: at))
        var snapshot = QuotaHistorySnapshot()
        snapshot.series[w.id] = [QuotaFixtures.sample(w.id, at: at, used: 40, resets: w.resetsAt)]
        #expect(!snapshot.trend(for: w, at: at).isDrawable)
    }

    /// A percentage or a timestamp an agent file can legally hold but a chart cannot place is dropped at the
    /// door rather than carried to the axis.
    @Test func aValueNoAxisCanPlaceIsNotKept() {
        #expect(!QuotaFixtures.sample(window, at: base, used: .nan, resets: nil).isUsable)
        #expect(!QuotaFixtures.sample(window, at: Date(timeIntervalSince1970: 1e300), used: 5, resets: nil).isUsable)
        #expect(QuotaFixtures.sample(window, at: base, used: 0, resets: nil).isUsable)
    }
}
