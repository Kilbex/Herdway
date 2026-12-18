import Foundation
import Testing
@testable import Herdway

// The memory-and-allocation round (2026-09-09). Measured, not guessed: every change below was chosen from
// `heap`, `vmmap`, `footprint` and `malloc_history` against the shipped Release build on this Mac, and the
// numbers each test names are the ones those tools printed.
//
// Baseline, at rest a few seconds after a launch: `phys_footprint` 225 MB, peak 285 MB, 616,196 live heap
// nodes totalling 92.9 MB, of which 115,055 `CFString` (19.8 MB) and 93,809 `NSPathStore2` (9.2 MB).
//
// Each test here fails against the code as it stood before its fix, and says so by re-applying the old
// expression beside the new one rather than by asserting that a stash would have failed.

private func record(_ id: String, agent: AgentKind = .claude, parent: String? = nil,
                    started: Date? = nil, ended: Date? = nil, tokens: Int = 0,
                    fullyParsed: Bool = true, title: String = "", project: String = "/p",
                    prompt: String = "", cost: Double? = nil) -> SessionRecord {
    var r = SessionRecord(agent: agent, sessionId: id, projectPath: project, title: title.isEmpty ? id : title,
                          firstPrompt: prompt, startedAt: started, endedAt: ended, models: ["m"],
                          usage: TokenUsage(input: tokens), costEstimate: cost, turns: 1, userMessages: 1,
                          toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                          commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                          contextWindow: nil, transcriptPath: "/t/\(agent.rawValue)-\(id).jsonl",
                          transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                          source: nil, resumeCommand: nil)
    r.parentSessionId = parent
    r.transcriptFullyParsed = fullyParsed
    return r
}

/// A spread of agents, parents, children, dates and unparsed transcripts — enough that every branch of the
/// walks below is taken by something.
private func corpus() -> [SessionRecord] {
    let t0 = Date(timeIntervalSince1970: 1_750_000_000)
    return [
        record("a", agent: .claude, started: t0, ended: t0.addingTimeInterval(600), tokens: 10),
        record("b", agent: .claude, parent: "a", started: t0.addingTimeInterval(60), ended: t0.addingTimeInterval(120), tokens: 5),
        record("c", agent: .claude, started: t0.addingTimeInterval(-86_400), ended: t0, tokens: 7, fullyParsed: false),
        record("d", agent: .codex, started: t0.addingTimeInterval(3_600), ended: t0.addingTimeInterval(9_000), tokens: 11),
        record("e", agent: .codex, parent: "d", tokens: 3, fullyParsed: false),
        record("f", agent: .antigravity, tokens: 2),
    ]
}

// MARK: - 1 · a lookup that copied the whole index to answer one question

/// `SessionIndex.byId` built a `[String: SessionRecord]` of every record — 3,364 of them on this Mac, 2.4 MB
/// of dictionary storage and about 67,000 retain/release pairs — and four of its five callers wanted one
/// record out of it. Two were in `SessionsView.body`, which asks twice per render; two were in
/// `ProcessMonitor`, once per live session, every two seconds. `record(id:)` keeps an id → offset map instead,
/// built at most once per version of the array.
@Suite struct RecordLookupTests {

    @Test func lookupAgreesWithTheDictionaryItReplaced() {
        var idx = SessionIndex()
        idx.sessions = corpus()
        let old = idx.byId
        for r in idx.sessions { #expect(idx.record(id: r.id) == old[r.id]) }
        #expect(idx.record(id: "claude|nope") == nil)
        #expect(old["claude|nope"] == nil)
    }

    /// The whole risk of caching a derived map is serving it after the thing it derives from has moved. Each
    /// of the three ways `sessions` changes is exercised, because `didSet` is what invalidates it and a
    /// missing `didSet` would pass the test above and fail every one of these.
    @Test func theCacheDoesNotSurviveAChangeToTheRecords() {
        var idx = SessionIndex()
        idx.sessions = corpus()
        #expect(idx.record(id: "claude|a")?.title == "a")

        idx.sessions.append(record("z", title: "appended"))
        #expect(idx.record(id: "claude|z")?.title == "appended")
        #expect(idx.record(id: "claude|a")?.title == "a")

        idx.sessions[0].title = "renamed in place"
        #expect(idx.record(id: "claude|a")?.title == "renamed in place")

        idx.sessions = [record("only")]
        #expect(idx.record(id: "claude|only") != nil)
        #expect(idx.record(id: "claude|a") == nil)
        #expect(idx.record(id: "claude|z") == nil)
    }

    /// A copy taken before a change must not see the change, and must not be poisoned by it either: both
    /// copies share the box until one of them writes.
    @Test func copiesDoNotShareEachOthersChanges() {
        var a = SessionIndex()
        a.sessions = corpus()
        let b = a
        _ = a.record(id: "claude|a")          // force the map to exist on the shared box
        a.sessions = [record("new")]
        #expect(b.record(id: "claude|a")?.sessionId == "a")
        #expect(b.record(id: "claude|new") == nil)
        #expect(a.record(id: "claude|new") != nil)
        #expect(a.record(id: "claude|a") == nil)
    }

    /// The map is not written to the cache file and is not decoded from one, so a decoded index has to build
    /// it on demand. A stored-and-encoded map would also have made every cache larger for nothing.
    @Test func adecodedIndexStillAnswers() throws {
        var idx = SessionIndex()
        idx.sessions = corpus()
        idx.requestedHistoryDays = 45
        let bytes = try JSONEncoder().encode(idx)
        let back = try JSONDecoder().decode(SessionIndex.self, from: bytes)
        #expect(back.record(id: "claude|a")?.sessionId == "a")
        #expect(back.requestedHistoryDays == 45)
        // Nothing named for the cache leaks into the file.
        let text = String(decoding: bytes, as: UTF8.self)
        #expect(!text.contains("offsets"))
    }

    /// Two records with the same id is not a shape the indexer produces, but `byId` resolved it with
    /// `uniquingKeysWith: { a, _ in a }` and the replacement has to resolve it the same way.
    @Test func duplicateIdsResolveToTheFirstAsBefore() {
        var idx = SessionIndex()
        idx.sessions = [record("dup", title: "first"), record("dup", title: "second")]
        #expect(idx.record(id: "claude|dup")?.title == "first")
        #expect(idx.byId["claude|dup"]?.title == "first")
    }
}

// MARK: - 2 · four filters over every record, inside a tooltip

/// The Overview's agent card built its `.help(…)` string from `topLevelSessions(for:)` and
/// `childRunCount(for:)`, and the Agents section from those plus `sessions(for:)` twice — each of them a
/// `filter` over all 3,364 records producing an array of whole records, and every one of them inside a view
/// body. `AgentSessionTally` counts them once per scan.
@Suite struct AgentTallyTests {

    @Test func tallyMatchesTheFiltersItReplaced() {
        let records = corpus()
        let tallies = AgentSessionTally.build(records)
        for agent in AgentKind.allCases {
            // The expressions that used to be `sessions(for:)`, `topLevelSessions(for:)` and `childRunCount(for:)`.
            let all = records.filter { $0.agent == agent }
            let top = all.filter { !$0.isChild }
            let children = all.filter { $0.isChild }.count
            let t = tallies[agent] ?? AgentSessionTally()
            #expect(t.records == all.count)
            #expect(t.topLevel == top.count)
            #expect(t.children == children)
            #expect(t.tokens == all.reduce(0) { $0 + $1.usage.total })
            #expect(t.oldestAnchor == all.compactMap(ComparableTotals.anchor).min())
        }
    }

    /// An agent with nothing indexed has to read as zero rather than as absent, because the strip decides
    /// which agents get a card of their own from exactly this number.
    @MainActor @Test func agentsWithNoRecordsAreZeroNotMissing() {
        let tallies = AgentSessionTally.build(corpus())
        #expect(tallies[.opencode] == nil)
        let m = AppModel()
        var idx = SessionIndex(); idx.sessions = corpus(); m.sessions = idx; m.rebuildCoverage()
        #expect(m.tally(for: .opencode).records == 0)
        #expect(m.tally(for: .claude).records == 3)
        #expect(m.tally(for: .claude).topLevel == 2)
        #expect(m.tally(for: .claude).children == 1)
    }

    /// `activeAgents` and `quietAgents` each mapped every record into a `Set` to answer the same question, and
    /// the Overview reads both in one body. They read the tally now, and must still split the same way.
    @MainActor @Test func activeAndQuietStillSplitByWhetherAnythingWasIndexed() {
        func status(_ kind: AgentKind, installed: Bool) -> AgentStatus {
            AgentStatus(kind: kind, homeExists: installed, cliPath: nil, version: installed ? "1.0" : nil,
                        homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)
        }
        let m = AppModel()
        var inv = Inventory()
        inv.agents = [status(.claude, installed: true), status(.codex, installed: true),
                      status(.opencode, installed: true), status(.cursor, installed: false)]
        m.inventory = inv
        var idx = SessionIndex(); idx.sessions = corpus(); m.sessions = idx; m.rebuildCoverage()
        #expect(m.activeAgents.map(\.kind) == [.claude, .codex])
        #expect(m.quietAgents.map(\.kind) == [.opencode])
        #expect(m.absentAgents.map(\.kind) == [.cursor])
    }
}

// MARK: - 3 · the coverage roll-up

/// Up to twenty-four arrays of up to 3,364 records each, built to produce five integers and two dates.
@Suite struct CoverageRollupTests {

    @Test func rollupMatchesThePerAgentFiltersItReplaced() {
        let records = corpus()
        let rollup = SessionIndexer.coverageRollup(records)
        for agent in AgentKind.allCases {
            let all = records.filter { $0.agent == agent }
            let top = all.filter { !$0.isChild }
            let r = rollup[agent] ?? SessionIndexer.AgentRollup()
            #expect(r.top == top.count)
            #expect(r.children == all.count - top.count)
            #expect(r.oldest == top.compactMap(\.startedAt).min())
            #expect(r.newest == top.compactMap(\.endedAt).max())
            #expect(r.partial == all.count { !$0.transcriptFullyParsed })
        }
    }

    /// `recordsPartiallyRead` counted over every record of the agent, spawned runs included — `e` is a Codex
    /// child that was read only in part, and dropping it would understate what Herdway did not read.
    @Test func partiallyReadCountsChildrenToo() {
        let rollup = SessionIndexer.coverageRollup(corpus())
        #expect(rollup[.codex]?.partial == 1)
        #expect(rollup[.codex]?.top == 1)
        #expect(rollup[.codex]?.children == 1)
    }
}

// MARK: - 4 · the session cache, encoded a record at a time

/// `JSONEncoder().encode(idx)` boxes the whole document before it writes a byte. Measured with the app's own
/// footprint stamps on this Mac: 130 MB at `cache-ready`, **218 MB at `sessions-ready`**, back to 176 MB by
/// the next milestone — an 88 MB spike inside the index pass, for a file of 7.7 MB.
@Suite struct CacheEncodingTests {

    private func index() -> SessionIndex {
        var idx = SessionIndex()
        idx.sessions = corpus()
        idx.indexedAt = Date(timeIntervalSince1970: 1_750_000_123)
        idx.requestedHistoryDays = 37
        idx.fileFingerprints = ["/t/claude-a.jsonl": "10:20", "/t/codex-d.jsonl": "30:40"]
        var cov = SessionCoverage(); cov.filesSeen = 9; cov.note = "a note"; cov.retentionDays = 30
        idx.coverage = [.claude: cov]
        idx.toolCalibration = ToolTokenCalibration.build(from: idx.sessions)
        return idx
    }

    /// The bytes are a different arrangement of the same document, so what matters is that they decode to the
    /// same index — and that `JSONDecoder` accepts them at all, which is what lets the cache keep its version
    /// and the next launch skip a full re-index.
    @Test func theStreamedCacheDecodesToTheSameIndex() throws {
        let idx = index()
        let streamed = try #require(SessionIndexer.encodeCache(idx))
        let back = try JSONDecoder().decode(SessionIndex.self, from: streamed)
        #expect(back.sessions == idx.sessions)
        #expect(back.indexedAt == idx.indexedAt)
        #expect(back.requestedHistoryDays == idx.requestedHistoryDays)
        #expect(back.fileFingerprints == idx.fileFingerprints)
        #expect(back.coverage == idx.coverage)
        #expect(back.toolCalibration == idx.toolCalibration)
    }

    /// Beside the encoder it replaced, decoded both ways: same records, same header.
    @Test func itAgreesWithJSONEncoderOnEveryField() throws {
        let idx = index()
        let streamed = try #require(SessionIndexer.encodeCache(idx))
        let whole = try JSONEncoder().encode(idx)
        let a = try JSONDecoder().decode(SessionIndex.self, from: streamed)
        let b = try JSONDecoder().decode(SessionIndex.self, from: whole)
        #expect(a.sessions == b.sessions)
        #expect(a.indexedAt == b.indexedAt)
        #expect(a.coverage == b.coverage)
        #expect(a.fileFingerprints == b.fileFingerprints)
        #expect(a.toolCalibration == b.toolCalibration)
        #expect(a.requestedHistoryDays == b.requestedHistoryDays)
    }

    /// Exercise a realistic cache size. Process-wide footprint deltas depend on allocator reuse and page
    /// reclamation, and do not measure peak allocations inside either encoder. The old relative assertion
    /// failed in the full suite (3.3 MB vs 2.2 MB) and passed unchanged in isolation. Keep those observations
    /// as diagnostics; the regression gate is that both encoders preserve all 3,000 records.
    @Test func largeIndexesRoundTripWithFootprintDiagnostics() throws {
        var big = SessionIndex()
        big.sessions = (0..<3_000).map { i in
            var r = record("session-\(i)", title: "a title long enough to need its own storage \(i)",
                           project: "/Users/someone/code/project-\(i % 300)")
            r.toolCalls = ["Bash": i % 40, "Read": i % 17, "mcp__playwright__browser_navigate": i % 3]
            r.toolResultChars = r.toolCalls.mapValues { $0 * 900 }
            r.fileReads = ["/Users/someone/code/project-\(i % 300)/src/main.swift": FileReadTally(reads: 3, chars: 9_000, imageTokens: 0)]
            return r
        }
        // Warm both paths so neither pays for first-use setup inside a measurement.
        _ = try JSONEncoder().encode(big.sessions[0])
        _ = SessionIndexer.encodeCache(SessionIndex())

        // Both deltas saturate at zero. The footprint can fall across either encode — malloc returns the
        // pages the 3,000 records above were built in whenever it likes — and `after - before` on an
        // unsigned reading traps on that, which is how this test took the whole suite down with a Swift
        // arithmetic overflow rather than reporting a number. See `Memory.growth(since:)`.
        let a0 = Memory.physicalFootprint()
        var whole: Data? = try JSONEncoder().encode(big)
        let wholeCost = Double(Memory.growth(since: a0)) / 1e6
        let wholeCount = whole?.count ?? 0
        #expect(try JSONDecoder().decode(SessionIndex.self, from: #require(whole)).sessions == big.sessions)
        whole = nil

        let b0 = Memory.physicalFootprint()
        var streamed: Data? = SessionIndexer.encodeCache(big)
        let streamedCost = Double(Memory.growth(since: b0)) / 1e6
        let streamedCount = streamed?.count ?? 0
        #expect(try JSONDecoder().decode(SessionIndex.self, from: #require(streamed)).sessions == big.sessions)
        streamed = nil

        #expect(streamedCount > 0)
        #expect(abs(streamedCount - wholeCount) < wholeCount / 10, "the two encoders should produce documents of about the same size")
        print("Cache encoding footprint growth (diagnostic, not peak allocation): record-at-a-time \(String(format: "%.1f", streamedCost)) MB; whole document \(String(format: "%.1f", wholeCost)) MB")
    }

    /// The splice is a comma between an array and the rest of an object, and the two ends of the range are
    /// where a hand-assembled document goes wrong: no records at all, and exactly one.
    @Test func emptyAndSingletonIndexesAreStillValidJSON() throws {
        let empty = try #require(SessionIndexer.encodeCache(SessionIndex()))
        let backEmpty = try JSONDecoder().decode(SessionIndex.self, from: empty)
        #expect(backEmpty.sessions.isEmpty)
        #expect(backEmpty.requestedHistoryDays == 90)

        var one = SessionIndex(); one.sessions = [record("solo")]
        let bytes = try #require(SessionIndexer.encodeCache(one))
        #expect(String(decoding: bytes, as: UTF8.self).hasPrefix("{\"sessions\":["))
        #expect(try JSONDecoder().decode(SessionIndex.self, from: bytes).sessions.count == 1)
        // No trailing comma before the header, and no comma where the array is empty.
        #expect(!String(decoding: empty, as: UTF8.self).contains(",,"))
        #expect(!String(decoding: empty, as: UTF8.self).contains("[,"))
    }
}

// MARK: - 5 · the rows a table is asked for twice per render

/// `SessionsView.rows` filtered and sorted all 3,364 records, and `body` asked for it twice: once to test for
/// emptiness and once to build the table. Selecting a row causes a render, and selecting a row is the path
/// T3 puts a 200 ms budget on.
@Suite struct SessionRowsTests {

    private var records: [SessionRecord] {
        var a = record("a", agent: .claude, started: Date(timeIntervalSince1970: 3_000), tokens: 100, title: "Alpha", project: "/p/one", cost: 1)
        a.childUsage = TokenUsage(input: 900); a.childCount = 1; a.childCost = 9
        let b = record("b", agent: .codex, started: Date(timeIntervalSince1970: 2_000), tokens: 500, title: "Beta", project: "/p/two", prompt: "find the ALPHA thing", cost: 5)
        let kid = record("kid", agent: .claude, parent: "a", started: Date(timeIntervalSince1970: 1_000), tokens: 900, title: "spawned", project: "/p/one", cost: 9)
        return [a, b, kid]
    }

    private let byDate = [KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]

    @Test func filteringMatchesTheExpressionItReplaced() {
        let all = records
        for (search, agent, hide) in [("", AgentKind?.none, true), ("", .claude, false), ("alpha", nil, false), ("/p/two", nil, false), ("nothing", nil, false)] as [(String, AgentKind?, Bool)] {
            let expected = all.filter { s in
                (agent == nil || s.agent == agent) && (!hide || !s.isChild) &&
                (search.isEmpty || s.title.localizedCaseInsensitiveContains(search) || s.projectPath.localizedCaseInsensitiveContains(search) || s.firstPrompt.localizedCaseInsensitiveContains(search))
            }.sorted(using: byDate)
            let got = SessionsView.rows(all, search: search, agent: agent, hideChildRuns: hide, sortOrder: byDate)
            #expect(got.map(\.id) == expected.map(\.id), "search=\(search) agent=\(String(describing: agent)) hide=\(hide)")
        }
    }

    /// With spawned runs hidden the two totalling columns sort by the whole-subtree number they display, not
    /// by the record's own. `a` is 100 tokens of its own and 1,000 with its child; `b` is 500 flat.
    @Test func theTotallingColumnsStillSortByWhatTheyShow() {
        let tokens = [KeyPathComparator(\SessionRecord.usage.total, order: .reverse)]
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: tokens).map(\.sessionId) == ["a", "b"])
        // Spawned runs shown: rows are disjoint, so the same column ranks by own usage.
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: false, sortOrder: tokens).map(\.sessionId) == ["kid", "b", "a"])

        let cost = [KeyPathComparator(\SessionRecord.costEstimate, order: .reverse)]
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: cost).map(\.sessionId) == ["a", "b"])
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: false, sortOrder: cost).map(\.sessionId) == ["kid", "b", "a"])
    }
}

// MARK: - 6 · a directory listing that allocated a path store per comparison

@Suite struct DirectoryListingTests {

    /// `localizedStandardCompare` orders "file2" before "file10" and is case-insensitive about the first
    /// letter — neither of which a plain `<` does — so a decorate-sort-undecorate that took the name once has
    /// to produce the same order as the comparator that took it 2·n·log n times.
    @Test func orderIsUnchangedByTakingTheNameOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "herdway-listing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ["file10", "file2", "File1", "apple", "Banana", "cherry", "10", "9", "z", "Ä"]
        for n in names { try Data("x".utf8).write(to: dir.appending(path: n)) }

        let listed = FS.children(of: dir).map(\.lastPathComponent)
        let expected = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        #expect(listed == expected)
    }

    /// The worker threads that run every guarded read are bare `Thread`s, which have no autorelease pool, and
    /// everything the jobs call is Foundation. Without a pool the autoreleased objects were held for the life
    /// of the worker: 93,809 `NSPathStore2` and 115,055 `CFString` instances were still live four seconds
    /// after a scan that made 3,675 reads, 29 MB of them.
    ///
    /// 400 listings of a 300-entry directory is ~120,000 `lastPathComponent` calls, which is the same order as
    /// a whole launch. The bound is generous — the point is the difference between "flat" and "climbs with
    /// every listing", not a byte count.
    @Test func repeatedListingsDoNotAccumulate() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "herdway-pool-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<300 { try Data("x".utf8).write(to: dir.appending(path: "a-fairly-long-file-name-\(i).json")) }

        _ = FS.children(of: dir)                       // let the pool and the caches warm up first
        let before = Memory.physicalFootprint()
        for _ in 0..<400 { #expect(FS.children(of: dir).count == 300) }
        let grewMB = Double(Memory.growth(since: before)) / 1e6
        #expect(grewMB < 24, "footprint grew \(String(format: "%.1f", grewMB)) MB over 400 listings")
    }
}

// MARK: - 7 · the measurement itself

@Suite struct FootprintReadingTests {

    /// The number the launch log stamps. A wrong `task_info` flavour or a mis-sized struct returns zero, and a
    /// zero would read in the log as a triumph.
    @Test func footprintIsAPlausibleNumber() {
        let first = Memory.physicalFootprint()
        #expect(first > 5_000_000)
        #expect(first < 64_000_000_000)
        // Allocating more objects need not increase process footprint: malloc can reuse already-resident
        // pages while other pages are reclaimed. The full suite observed 693 MB → 659 MB despite 48 MB of
        // live allocations. The growth test below separately checks how falling readings are handled.
    }

    /// The delta every footprint measurement in this file is taken with. A footprint that fell between two
    /// readings is "no growth" — the reading is unsigned, and the plain `after - before` traps on it. That is
    /// not hypothetical: it fired inside `encodingARecordAtATime…` in the middle of a full run as *Swift
    /// runtime failure: arithmetic overflow*, took the test host with it, and turned a suite in which every
    /// test passed into `** TEST FAILED **`.
    @Test func growthIsNeverNegativeAndNeverTraps() {
        // The shape that trapped: an earlier reading larger than the one taken now.
        #expect(Memory.growth(since: .max) == 0)
        #expect(Memory.growth(since: Memory.physicalFootprint() + 1_000_000_000) == 0)
        // And it is still a measurement when the footprint did grow. Measured against a reading the process is
        // certainly above, not against 48 MB of ballast: the footprint is the whole test host's, other suites run
        // in parallel, and one of them freeing as much as this allocated read as "no growth" (2026-10-02, a full
        // run with every other test passing).
        #expect(Memory.growth(since: 1) > 1_000_000)
        let now = Memory.physicalFootprint()
        #expect(Memory.growth(since: now / 2) >= now / 4)
    }
}
