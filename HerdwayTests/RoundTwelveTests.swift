import Foundation
import Testing
@testable import Herdway

// MARK: - A cached record may not outlive the reader that built it
//
// The session cache reuses a record whenever its transcript's size and mtime are unchanged. Neither says
// anything about the code that read it, so every reader change had to be paired, by hand, with a rename of
// `SessionIndexer.cacheFileName` — five times between v13 and v18 — or the old numbers were restored by
// fingerprint for as long as the transcripts sat still. `builtBy` stamps the build that wrote the file and
// `adoptableCache` refuses any other, so the pairing is no longer something anyone has to remember.

@Suite(.sandboxedWrites)
struct CacheOutlivingItsReaderTests {

    private func index(_ sentinel: String) -> SessionIndex {
        var idx = SessionIndex()
        // A recognizable record for the cache-reader assertions. A completed scan must also remove it
        // when the current store does not contain it; cache refusal is asserted separately below.
        idx.sessions = [SessionRecord(agent: .opencode, sessionId: sentinel, projectPath: "/tmp/p", title: "cached",
                                      firstPrompt: "", startedAt: Date(), endedAt: Date(), models: ["gpt-5"],
                                      usage: TokenUsage(input: 1_000), costEstimate: 123.45, turns: 1, userMessages: 1,
                                      toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                                      commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                                      contextWindow: nil, transcriptPath: "db:opencode:\(sentinel)", transcriptBytes: 0,
                                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)]
        idx.indexedAt = Date()
        idx.priceTableVersion = Pricing.tableVersion
        return idx
    }

    /// Rewrites the stamp in an encoded cache without touching anything else, which is what a file written by
    /// another build looks like from here.
    private func restamped(_ data: Data, to value: String?) throws -> Data {
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        if let value { object["builtBy"] = value } else { object.removeValue(forKey: "builtBy") }
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func aCacheThisBuildWroteIsAdopted() throws {
        let bytes = try #require(SessionIndexer.encodeCache(index("mine")))
        #expect(SessionIndexer.adoptableCache(bytes)?.sessions.map(\.sessionId) == ["mine"])
    }

    @Test func aCacheAnotherBuildWroteIsNotAdopted() throws {
        let bytes = try #require(SessionIndexer.encodeCache(index("theirs")))
        let foreign = try restamped(bytes, to: "cd:0000000000000000000000000000000000000000")
        #expect(SessionIndexer.adoptableCache(foreign) == nil)
    }

    /// Every cache on every Mac running Herdway today was written before the stamp existed. An absent key is a
    /// build that is not this one, and is refused on exactly the same footing.
    @Test func aCacheFromBeforeTheStampIsNotAdopted() throws {
        let bytes = try #require(SessionIndexer.encodeCache(index("older")))
        let unstamped = try restamped(bytes, to: nil)
        #expect(try #require(try JSONSerialization.jsonObject(with: unstamped) as? [String: Any])["sessions"] != nil,
                "the fixture must still be a readable cache, or it would be refused for the wrong reason")
        #expect(SessionIndexer.adoptableCache(unstamped) == nil)
    }

    /// The header is assembled by hand, so a field added to `SessionIndex` reaches the file only if it is
    /// added there too — the omission that stamped every cache with `priceTableVersion` 0 and re-indexed for
    /// 56 s on every launch.
    @Test func theHeaderCarriesTheStamp() throws {
        let bytes = try #require(SessionIndexer.encodeCache(index("header")))
        let object = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(object["builtBy"] as? String == CodeIdentity.buildFingerprint)
        #expect(!CodeIdentity.buildFingerprint.isEmpty)
    }

    /// The app's own sequence: `loadCache()` at bootstrap, then the first scan's `pass` with what it left.
    /// Both readers apply the gate, and the pass stamps what it writes with this build.
    @Test func neitherReaderReusesAForeignBuildsRecords() async throws {
        let dir = TestSandbox.tempDirectory("foreign-build-cache")
        let sentinel = "herdway-round-twelve-\(UUID().uuidString)"
        let bytes = try #require(SessionIndexer.encodeCache(index(sentinel)))
        try restamped(bytes, to: "cd:deadbeef").write(to: dir.appending(path: SessionIndexer.cacheFileName))

        let indexer = TestSandbox.sessionIndexer(cacheDirectory: dir)
        #expect(await indexer.loadCache() == nil)
        let pass = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(!pass.index.sessions.contains { $0.sessionId == sentinel },
                "the pass re-used a record another build's readers produced")
        #expect(pass.index.builtBy == CodeIdentity.buildFingerprint)
        // The phase line carries the reason, so the one slow scan after an upgrade is not a mystery.
        #expect(pass.refusedCache == .otherBuild)
        #expect(pass.detail.contains("different build of Herdway"))
    }

    /// A refusal is only worth reporting when there was a cache to refuse. A Mac that has never run Herdway
    /// re-indexes for the obvious reason and the phase line should not imply something went wrong.
    @Test func aFirstRunWithNoCacheReportsNoRefusal() async throws {
        let dir = TestSandbox.tempDirectory("no-cache-at-all")
        let pass = await TestSandbox.sessionIndexer(cacheDirectory: dir).pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(pass.refusedCache == nil)
        #expect(!pass.detail.contains("different build"))
    }

    @Test func anUnreadableCacheSaysSoRatherThanBlamingTheBuild() throws {
        #expect(SessionIndexer.classifyCache(Data("{ not json".utf8)).refusal == .unreadable)
        #expect(SessionIndexer.classifyCache(nil).refusal == nil)
    }

    /// A price table that moved under the same build is still refused, and still says which of the two
    /// reasons it was — the build gate must not swallow the older one.
    @Test func aStalePriceTableKeepsItsOwnReason() throws {
        var idx = index("priced")
        idx.priceTableVersion = Pricing.tableVersion - 1
        let bytes = try #require(SessionIndexer.encodeCache(idx))
        #expect(SessionIndexer.classifyCache(bytes).refusal == .priceTable)
    }

    /// The stamp is read once from the running code, so two calls in one process cannot disagree — a cache
    /// written under one value and checked against another would re-index on every launch forever.
    @Test func theStampIsStableWithinAProcess() {
        #expect(CodeIdentity.buildFingerprint == CodeIdentity.buildFingerprint)
        #expect(CodeIdentity.buildFingerprint.contains(":"))
    }
}

// Database rows must still exist in the current scan, just like transcript files. A `db:` path is an
// identity, not evidence that a deleted row still exists. Undated rows are especially important: without
// a current-store check they never age out, so their cached usage survives indefinitely.
@Suite(.sandboxedWrites)
struct DeletedDatabaseSessionTests {
    @Test func deletedRowsLeaveBothTheIndexAndTheSavedCache() async throws {
        let dir = TestSandbox.tempDirectory("deleted-database-sessions")
        var previous = SessionIndex()
        for agent in [AgentKind.opencode, .copilot] {
            for dated in [true, false] {
                let id = "herdway-deleted-row-\(UUID().uuidString)"
                previous.sessions.append(SessionRecord(
                    agent: agent, sessionId: id, projectPath: "/deleted-project", title: "Deleted session",
                    firstPrompt: "", startedAt: dated ? Date() : nil, endedAt: dated ? Date() : nil,
                    models: [], usage: TokenUsage(input: 1_000), costEstimate: 123.45, turns: 1,
                    userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                    agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                    lastContextTokens: nil, contextWindow: nil, transcriptPath: "db:\(agent.rawValue):\(id)",
                    transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                    source: nil, resumeCommand: nil))
            }
        }
        let deleted = Set(previous.sessions.map(\.id))
        let pass = await TestSandbox.sessionIndexer(cacheDirectory: dir).pass(
            previous: previous, historyDays: 1, progress: { _ in })
        #expect(pass.index.sessions.allSatisfy { !deleted.contains($0.id) },
                "rows absent from the current stores still contribute cached tokens and cost")
        let saved = try #require(await TestSandbox.sessionIndexer(cacheDirectory: dir).loadCache())
        #expect(saved.sessions.allSatisfy { !deleted.contains($0.id) },
                "deleted rows return on the next launch")
    }
}

// MARK: - A finding that appears or vanishes with nothing having changed
//
// Q10 in the ledger: the Doctor's sidebar badge read 9, then 11, then 11, then 6 across launches minutes
// apart. Some of that movement is honest — live processes come and go, the bench lands after the scan. These
// two sorts are not. Both rank a dictionary's values without a tie-break, and the file already carries the
// fix for a third one ("two projects whose measured median is equal swapped places between launches").

@Suite(.sandboxedWrites)
struct DoctorFindingsDoNotDependOnDictionaryOrderTests {

    private func latency(_ path: String, hookMs: Double) -> LatencyBreakdown {
        LatencyBreakdown(projectPath: path, sessionId: nil, when: Date(), apiMs: 200_000,
                         apiWithoutRetriesMs: 200_000, toolMs: 0, wallMs: 200_000,
                         hookMs: hookMs, hookCount: 10, mcpColdStartMs: 0,
                         mcpServersMeasured: 0, mcpServersUnmeasured: 0)
    }

    /// Twenty-five projects with identical local time for twenty places. Which five miss out is a decision,
    /// and it has to be the same decision every launch — so it is made by the only stable key there is.
    @Test func theTwentySlowestProjectsAreChosenByAStableRule() async throws {
        // Deliberately not in path order: the input is a dictionary either way, and the output must not care.
        let paths = (1...25).map { "/tmp/p\(String(format: "%02d", $0))" }.shuffled()
        let breakdowns = Dictionary(uniqueKeysWithValues: paths.map { ($0, latency($0, hookMs: 40_000)) })
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:],
                                                     bench: [:], disk: DiskReport(), latency: breakdowns,
                                                     environment: [:], autoBench: false)
        let named = findings.filter { $0.id.hasPrefix("latency.local.") }.map { String($0.id.dropFirst("latency.local.".count)) }.sorted()
        #expect(named.count == 20)
        #expect(named == (1...20).map { "/tmp/p\(String(format: "%02d", $0))" },
                "with every project equally slow, the twenty that get a finding must be decided by path, not by where the dictionary happened to put them")
    }

    /// A configuration warning's id followed its position in the list, so one warning clearing renamed every
    /// warning behind it — and a finding id is what the fix ledger stores and what a card's own state follows
    /// across a rescan. The id has to belong to the warning, not to the scan that found it.
    @Test func aWarningKeepsItsIdWhenAnotherOneClears() async throws {
        func ids(_ warnings: [String]) async -> [String] {
            var inv = Inventory()
            inv.warnings = warnings
            return await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:],
                                                 disk: DiskReport(), environment: [:], autoBench: false)
                .filter { $0.id.hasPrefix("config.warning.") }.map(\.id).sorted()
        }
        let before = await ids(["Codex config.toml could not be fully parsed", "~/.claude/settings.json is not valid JSON"])
        let after = await ids(["~/.claude/settings.json is not valid JSON"])
        #expect(before.count == 2)
        #expect(after.count == 1)
        #expect(before.contains(try #require(after.first)),
                "the surviving warning was renamed when the one above it cleared")
    }

    /// The same inputs twice: every id, title and evidence line identical. This one cannot see the defect
    /// above — one process builds the same dictionary the same way both times — so it is a guard against the
    /// other sources of drift, a clock or a `Set` reaching the text, rather than evidence about ordering.
    @Test func twoRunsOverTheSameInputsAgree() async throws {
        let breakdowns = Dictionary(uniqueKeysWithValues: (1...25).map {
            ("/tmp/q\($0)", latency("/tmp/q\($0)", hookMs: 40_000))
        })
        func run() async -> [String] {
            await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:],
                                          bench: [:], disk: DiskReport(), latency: breakdowns,
                                          environment: [:], autoBench: false)
                .map { "\($0.id)|\($0.title)|\($0.evidence.joined(separator: "~"))" }
        }
        let first = await run(), second = await run()
        #expect(first == second)
    }
}
