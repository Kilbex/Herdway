import Testing
import Foundation
@testable import Herdway

// MARK: - T19 · a verdict needs the number it judges

/// `LatencyBreakdown.verdict` used to divide local time by "accounted time" without asking whether the
/// accounted time contained the model's own. Claude Code writes `lastAPIDuration` 0 for some sessions, and
/// for those the denominator was the hook time alone: 39 ms of hooks in a 12.9 s session read as "local
/// overhead is 100 % of the accounted time". The share is now optional, so no call site can state one
/// without the number that gives it meaning.
@Suite(.sandboxedWrites)
struct LatencyVerdictTests {
    private func entry(api: Double, apiWithoutRetries: Double? = nil, tool: Double = 0, wall: Double = 0,
                       metrics: [String: Any]? = nil) -> [String: Any] {
        var e: [String: Any] = ["lastAPIDuration": api, "lastToolDuration": tool, "lastDuration": wall]
        if let apiWithoutRetries { e["lastAPIDurationWithoutRetries"] = apiWithoutRetries }
        if let metrics { e["lastSessionMetrics"] = metrics }
        return e
    }

    private func breakdown(_ e: [String: Any], path: String = "/p") throws -> LatencyBreakdown {
        try #require(AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: [path: e])[path])
    }

    /// Pre-tool checks without API timing: 366 pre-tool checks at 0.107 ms, no API time,
    /// no tool time, and a session Claude Code says lasted 12.9 s.
    @Test func aSessionWithNoRecordedApiTimeIsGivenItsNumbersInsteadOfAShare() throws {
        let b = try breakdown(entry(api: 0, wall: 12_900,
                                    metrics: ["pre_tool_hook_duration_ms_count": 366, "pre_tool_hook_duration_ms_avg": 0.107]))
        #expect(b.apiTimeRecorded == false)
        #expect(b.localShare == nil)
        #expect(b.verdict == "API time was not recorded for this session (Claude Code wrote 0); hooks took 39 ms of a 12.9 s session")
        #expect(!b.verdict.contains("%"))
    }

    /// 10.5 s of hooks recorded against a 6.5 s session. Both counters are Claude Code's, and
    /// they are written independently, so the sentence says that rather than picking one to believe.
    @Test func hookTimeAboveTheRecordedSessionLengthIsNamedAsSuch() throws {
        let b = try breakdown(entry(api: 0, wall: 6_536,
                                    metrics: ["hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041975,
                                              "pre_tool_hook_duration_ms_count": 403, "pre_tool_hook_duration_ms_avg": 0.109181]))
        #expect(b.hookTimeExceedsWallClock)
        #expect(b.verdict.hasPrefix("API time was not recorded for this session (Claude Code wrote 0); hooks took 10.5 s of a 6.5 s session"))
        #expect(b.verdict.contains("more than the session itself"))
        #expect(b.verdict.contains("Claude Code writes the two counters independently"))
        #expect(!b.verdict.contains("%"))
    }

    /// The card must not say the same thing twice: with no API time the verdict already carries the
    /// exceeds-the-wall-clock sentence, so the footnote drops its own copy.
    @MainActor @Test func theFootnoteDoesNotRepeatWhatTheVerdictAlreadySaid() throws {
        let noAPI = try breakdown(entry(api: 0, wall: 6_536,
                                        metrics: ["hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041975]))
        #expect(!LatencyCard.footnote(noAPI).contains("exceeds that wall clock"))
        let withAPI = try breakdown(entry(api: 2_000, wall: 6_536,
                                          metrics: ["hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041975]))
        #expect(withAPI.hookTimeExceedsWallClock)
        #expect(LatencyCard.footnote(withAPI).contains("exceeds that wall clock"))
    }

    /// The bar is a picture of a ratio, so it may only be drawn where there is a whole to take shares of.
    /// When hooks (10.5 s) exceed the session Claude Code recorded (6.5 s), no denominator describes both
    /// counters and a full-width orange bar drew the "100 %" the sentence no longer says.
    @MainActor @Test func theBarIsNotDrawnWhenThereIsNoWholeToTakeSharesOf() throws {
        let overWall = try breakdown(entry(api: 0, wall: 6_536,
                                           metrics: ["hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041975]))
        #expect(!LatencyCard.barIsMeaningful(overWall))

        // A session with a remainder to draw has a meaningful bar and names the unrecorded part.
        let partial = try breakdown(entry(api: 0, wall: 12_900,
                                          metrics: ["pre_tool_hook_duration_ms_count": 366, "pre_tool_hook_duration_ms_avg": 0.107]))
        #expect(LatencyCard.barIsMeaningful(partial))
        let segments = LatencyCard.segments(partial).filter { $0.ms > 0 }
        #expect(segments.map(\.label) == ["Hooks", "Not recorded"])
        #expect(abs(segments.last!.ms - (12_900 - partial.accountedMs)) < 0.001)
        // Hooks must not fill the bar: they are 39 ms of a 12.9 s session.
        let total = segments.reduce(0) { $0 + $1.ms }
        #expect(segments.first!.ms / total < 0.01)

        // A fully recorded session draws the five components it always did, and no grey segment.
        let recorded = try breakdown(entry(api: 5_600, tool: 900, wall: 30_000))
        #expect(LatencyCard.barIsMeaningful(recorded))
        #expect(!LatencyCard.segments(recorded).contains { $0.label == "Not recorded" })
    }

    /// A session where everything was recorded keeps the verdict it always had.
    @Test func aFullyRecordedSessionStillGetsItsShare() throws {
        let b = try breakdown(entry(api: 5_600, tool: 900, wall: 30_000))
        let share = try #require(b.localShare)
        #expect(share == 0)
        // Same claim, in the words the sentence is allowed to use: 5.6 s of model time against 0.9 s of tools
        // really is the largest share. See `SweepSixTests.theLatencyVerdictNamesWhicheverHalfIsLarger`.
        #expect(b.verdict == "Recorded API time is the largest share (\(LatencyBreakdown.shareText(5_600.0 / 6_500.0))) of API + tool + hook time")
        #expect(b.verdict.contains("86"))
    }

    /// Local overhead is still reported where it is real — and where there is an API time to measure it against.
    @Test func realLocalOverheadIsStillCalledLocalOverhead() throws {
        let b = try breakdown(entry(api: 10_000, tool: 1_000, wall: 60_000,
                                    metrics: ["hook_duration_ms_count": 100, "hook_duration_ms_avg": 50]))
        let share = try #require(b.localShare)
        #expect(abs(share - 5_000.0 / 16_000.0) < 0.0001)
        #expect(b.verdict.hasPrefix("Recorded hook time is"))
    }

    @Test func apiRetriesAreStillAttributedToTheVendor() throws {
        let b = try breakdown(entry(api: 10_000, apiWithoutRetries: 6_000, tool: 500))
        #expect(b.verdict.hasPrefix("Recorded API retries total"))
    }

    /// The local share is strictly below 1 whenever API time is recorded. API time itself can be exactly
    /// 100% when it is the only measured component; the shared formatter must distinguish that from rounding.
    @Test func noBreakdownCanEverReportOneHundredPercentLocal() {
        var entries: [String: [String: Any]] = [:]
        let hookShapes: [[String: Any]?] = [
            nil,
            ["hook_duration_ms_count": 405, "hook_duration_ms_avg": 26.041975],
            ["pre_tool_hook_duration_ms_count": 366, "pre_tool_hook_duration_ms_avg": 0.107],
            ["hook_duration_ms_count": 10, "hook_duration_ms_avg": 5_000],
        ]
        var i = 0
        for api in [0.0, 1.0, 5_600.0] {
            for tool in [0.0, 900.0] {
                for wall in [0.0, 6_536.0, 120_000.0] {
                    for hooks in hookShapes {
                        i += 1
                        entries["/p\(i)"] = entry(api: api, tool: tool, wall: wall, metrics: hooks)
                    }
                }
            }
        }
        let out = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: entries)
        #expect(out.count > 50)
        for b in out.values {
            if b.verdict.contains("100%") || b.verdict.contains("100 %") {
                #expect(b.verdict.hasPrefix("Recorded API time"))
                #expect(b.apiMs > 0 && b.toolMs == 0 && b.hookMs == 0)
            }
            if let s = b.localShare { #expect(s < 1) } else { #expect(!b.verdict.contains("%")) }
        }
    }

    /// A project with nothing recorded at all still gets no card; the guard that decides this is unchanged.
    ///
    /// "Wrote 0" is a claim about what is in the file, so it is only made where the key is in the file. The
    /// `/wall-only` entry has no `lastAPIDuration` at all, and `?? 0` at the read cannot tell that from a
    /// recorded zero — which is why the presence of the key is carried separately.
    @Test func nothingRecordedStillMeansNoBreakdown() {
        let out = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: [
            "/silent": ["lastAPIDuration": 0.0],
            "/wall-only": ["lastDuration": 12_900.0],
            "/wrote-zero": ["lastAPIDuration": 0.0, "lastDuration": 12_900.0],
        ])
        #expect(out["/silent"] == nil)
        #expect(out["/wall-only"]?.apiDurationRecorded == false)
        #expect(out["/wall-only"]?.verdict == "API time was not recorded for this session (Claude Code wrote no `lastAPIDuration` for it); no API, tool or hook duration is available against its 12.9 s wall clock")
        #expect(out["/wrote-zero"]?.apiDurationRecorded == true)
        #expect(out["/wrote-zero"]?.verdict == "API time was not recorded for this session (Claude Code wrote 0); no API, tool or hook duration is available against its 12.9 s wall clock")
    }

    /// The MCP cold start is Herdway's own bench of the servers a project loads, not a number the session
    /// measured, so it is its own sentence rather than an item in the list of what Claude Code recorded.
    @Test func herdwaysOwnBenchIsNotReportedAsSomethingTheSessionMeasured() throws {
        var inv = Inventory()
        let server = MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: "s", transport: .stdio,
                                     command: "node", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                                     enabled: true, enabledReason: nil, sourceFile: "/f.json", startupTimeoutSec: nil,
                                     toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/usr/bin/node",
                                     commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
        inv.mcpServers = [server]
        let bench = [server.id: MCPBenchResult(serverId: server.id, date: Date(), ok: true, error: nil, initializeMs: 2_000,
                                               toolsListMs: 5, totalMs: 2_005, toolCount: 1, resourceCount: 0, promptCount: 0,
                                               schemaBytes: 10, schemaTokensEstimate: 3, serverName: "s", serverVersion: nil,
                                               protocolVersion: nil, tools: [], stderrTail: "", resolvedCommand: "/usr/bin/node")]
        let b = try #require(AppModel.latencyBreakdowns(inventory: inv, bench: bench, projectEntries: [
            "/p": ["lastAPIDuration": 0.0, "lastDuration": 12_900.0,
                   "lastSessionMetrics": ["pre_tool_hook_duration_ms_count": 366, "pre_tool_hook_duration_ms_avg": 0.107]],
        ])["/p"])
        #expect(b.verdict.hasPrefix("API time was not recorded for this session (Claude Code wrote 0); hooks took 39 ms of a 12.9 s session"))
        #expect(b.verdict.contains("Herdway's own bench puts this project's MCP servers at 2.0 s of cold start, which the session did not measure"))
        // The bench must not appear inside the clause that says what the session recorded.
        #expect(!b.verdict.contains("MCP start-up took"))
        #expect(!b.verdict.contains("%"))
    }
}

// MARK: - T18 · the window on the tile is the window in the data

/// The Overview's two cross-agent tiles were titled with the window the preferences asked for while the data
/// behind them was whatever each agent had not yet deleted. Claude Code's transcripts stop at 30 days here —
/// an age histogram of this Mac's 376 transcripts is dense to 29 days and exactly zero at 30 — while Codex
/// has kept 353 days of rollouts and deletes nothing.
@Suite(.sandboxedWrites)
struct HistoryCoverageTests {
    private func day(_ n: Double) -> Date { Date().addingTimeInterval(-n * 86_400) }

    private func coverage(indexed: Int, oldest: Double?, storeOldest: Double?, outside: Int = 0,
                          retention: Int? = nil, retentionIsDefault: Bool = true, source: String? = nil) -> SessionCoverage {
        var c = SessionCoverage()
        c.filesSeen = indexed
        c.filesIndexed = indexed
        c.oldest = oldest.map(day)
        c.newest = oldest == nil ? nil : Date()
        c.storeOldest = storeOldest.map(day)
        c.recordsOutsideWindow = outside
        c.retentionDays = retention
        c.retentionIsDefault = retentionIsDefault
        c.retentionSource = source
        return c
    }

    private func record(_ agent: AgentKind, id: String, daysAgo: Double, tokens: Int) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                      startedAt: day(daysAgo), endedAt: day(daysAgo), models: ["claude-opus-5"],
                      usage: TokenUsage(input: tokens), costEstimate: Double(tokens) / 1000, turns: 1, userMessages: 1,
                      toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                      firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                      transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                      isSubagent: false, source: nil, resumeCommand: nil)
    }

    /// This Mac's shape: Claude keeps 30 days, Codex keeps everything, and the window asks for 90.
    private var thisMac: [AgentKind: SessionCoverage] {
        [.claude: coverage(indexed: 376, oldest: 30, storeOldest: 30, retention: 30, source: "/home/.claude/settings.json"),
         .codex: coverage(indexed: 1_599, oldest: 89.9, storeOldest: 353, outside: 653)]
    }

    private var records: [SessionRecord] {
        [record(.claude, id: "c1", daysAgo: 5, tokens: 100),
         record(.claude, id: "c2", daysAgo: 25, tokens: 200),
         record(.codex, id: "x1", daysAgo: 5, tokens: 400),
         record(.codex, id: "x2", daysAgo: 60, tokens: 800)]
    }

    @Test func eachAgentReportsTheDepthItCanActuallyCover() {
        let c = HistoryCoverage.build(coverage: thisMac, sessions: records, requestedDays: 90)
        let claude = c.agents.first { $0.agent == .claude }
        let codex = c.agents.first { $0.agent == .codex }
        #expect(claude?.days == 30)
        #expect(codex?.days == 90)
        // Two facts, two fields. `label` is what the disk holds, which is what the heading over it promises;
        // `coverageLabel` is what that agent can contribute to the window. Codex is 353 days and 90 days, and
        // printing the second under a heading that says the first was the defect this task exists to remove.
        #expect(claude?.label == "30 days, then deleted by Claude Code")
        #expect(codex?.label == "353 days")
        #expect(claude?.coverageLabel == "covers 30 of 90 days")
        #expect(codex?.coverageLabel == "covers all 90 days")
        #expect(c.agentsDiffer)
        #expect(c.truncated.map(\.agent) == [.claude])
        #expect(codex?.detail.contains("353 days old") == true)
    }

    /// The common window is the shallowest depth any contributing agent can cover.
    @Test func theCommonWindowIsTheShallowestDepth() {
        let c = HistoryCoverage.build(coverage: thisMac, sessions: records, requestedDays: 90)
        #expect(c.commonDays == 30)
        #expect(c.requestedDays == 90)
        #expect(abs(c.commonStart.timeIntervalSinceNow + 30 * 86_400) < 60)
    }

    /// Depth is bounded by retention, not by when the agent was first used. An agent installed two days ago
    /// is missing nothing from a 90-day window, and must not drag the common window down to two days.
    @Test func aRecentlyInstalledAgentDoesNotShrinkTheWindow() {
        var cov = thisMac
        cov[.antigravity] = coverage(indexed: 3, oldest: 2, storeOldest: 2)
        let all = records + [record(.antigravity, id: "g1", daysAgo: 2, tokens: 10)]
        let c = HistoryCoverage.build(coverage: cov, sessions: all, requestedDays: 90)
        #expect(c.agents.first { $0.agent == .antigravity }?.days == 90)
        #expect(c.commonDays == 30)
    }

    /// A store whose timestamps Herdway cannot read has no depth, and says so instead of claiming a window.
    @Test func aStoreWithNoDatesIsCountedNotDated() {
        var cov = thisMac
        cov[.copilot] = coverage(indexed: 1, oldest: nil, storeOldest: nil)
        var undated = record(.copilot, id: "p1", daysAgo: 1, tokens: 5)
        undated.startedAt = nil
        undated.endedAt = nil
        let c = HistoryCoverage.build(coverage: cov, sessions: records + [undated], requestedDays: 90)
        let copilot = c.agents.first { $0.agent == .copilot }
        #expect(copilot?.days == nil)
        #expect(copilot?.label == "1 session, no dates")
        #expect(c.commonDays == 30)   // an agent with no dates cannot bound the window either
    }

    /// An agent present in the index but with nothing inside the window says that, rather than claiming the
    /// whole window or a depth of zero. Copilot on this Mac is exactly this: 45 sessions in its store, the
    /// newest 101 days old.
    @Test func anAgentWithNothingInTheWindowSaysSo() {
        var cov = thisMac
        var copilot = coverage(indexed: 0, oldest: nil, storeOldest: 123)
        copilot.note = "45 sessions in the store, none inside the last 90 days"
        cov[.copilot] = copilot
        let c = HistoryCoverage.build(coverage: cov, sessions: records, requestedDays: 90)
        let row = c.agents.first { $0.agent == .copilot }
        #expect(row?.label == "123 days")
        #expect(row?.coverageLabel == "nothing in the window")
        #expect(row?.detail.contains("45 sessions in the store") == true)
        #expect(c.commonDays == 30)
    }

    /// With one agent's history deleted, the tiles' totals are over the common window and what they leave out
    /// is named per agent rather than dropped.
    @Test func crossAgentTotalsAreTakenOverTheCommonWindowAndNameWhatTheyExclude() {
        let c = HistoryCoverage.build(coverage: thisMac, sessions: records, requestedDays: 90)
        let totals = ComparableTotals.build(sessions: records, since: c.commonStart)
        #expect(totals.usage.total == 700)          // 100 + 200 + 400; the 60-day-old Codex record is out
        #expect(totals.excludedRecords == 1)
        #expect(totals.excludedTokens == 800)
        #expect(totals.excluded.first?.agent == .codex)
        #expect(totals.undated == 0)
    }

    /// A record no window can hold is counted as undated rather than silently included or silently dropped.
    @Test func undatedRecordsAreCountedSeparately() {
        var orphan = record(.copilot, id: "p1", daysAgo: 1, tokens: 5)
        orphan.startedAt = nil
        orphan.endedAt = nil
        let totals = ComparableTotals.build(sessions: records + [orphan], since: day(30))
        #expect(totals.undated == 1)
        #expect(totals.usage.total == 700)
    }

    /// When every agent reaches back equally far the window is the one that was asked for, and there is
    /// nothing to exclude.
    @Test func agentsOfEqualDepthGetTheWholeWindow() {
        let cov: [AgentKind: SessionCoverage] = [
            .claude: coverage(indexed: 5, oldest: 20, storeOldest: 20, retention: 90),
            .codex: coverage(indexed: 5, oldest: 20, storeOldest: 20),
        ]
        let c = HistoryCoverage.build(coverage: cov, sessions: records, requestedDays: 90)
        #expect(c.commonDays == 90)
        #expect(!c.agentsDiffer)
        #expect(c.truncated.isEmpty)
        #expect(ComparableTotals.build(sessions: records, since: c.commonStart).excludedRecords == 0)
    }

    /// The acceptance clause is about the tile, not the model behind it: the string the two cross-agent tiles
    /// print, and the sentence under them, are asserted here so a tile still titled from the window that was
    /// asked for would fail even though `commonDays` was right.
    @Test func theTileAndTheComparisonLineNameTheWindowTheyCover() {
        let c = HistoryCoverage.build(coverage: thisMac, sessions: records, requestedDays: 90)
        let t = ComparableTotals.build(sessions: records, since: c.commonStart)
        #expect(c.tileTitle("Tokens") == "Tokens · last 30 days")
        #expect(c.tileTitle("API-rate cost") == "API-rate cost · last 30 days")
        let sentence = c.totalsSentence(t)
        #expect(sentence.hasPrefix("Tokens and API-rate cost above are taken over the 30 days every agent still has"))
        #expect(sentence.contains("Older records outside it — Codex 1 (800) — are not in those two totals"))
        #expect(sentence.contains("Claude Code deletes its own history after 30 days by default"))
        // Both depths reach the tooltip, each with the two facts it carries.
        let help = c.windowHelp(t)
        #expect(help.contains("Claude Code: 30 days, then deleted by Claude Code, covers 30 of 90 days"))
        #expect(help.contains("Codex: 353 days, covers all 90 days"))
    }

    /// An undated store cannot bound the common window, so it is excluded from it — and therefore has to be
    /// named in the sentence, which used to say "every agent" while one of them was in neither total.
    @Test func anUndatedAgentIsNamedRatherThanCoveredBySayingEveryAgent() {
        let cov: [AgentKind: SessionCoverage] = [
            .claude: coverage(indexed: 5, oldest: 20, storeOldest: 20, retention: 90),
            .copilot: coverage(indexed: 1, oldest: nil, storeOldest: nil),
        ]
        var undated = record(.copilot, id: "p1", daysAgo: 1, tokens: 5)
        undated.startedAt = nil; undated.endedAt = nil
        let all = records + [undated]
        let c = HistoryCoverage.build(coverage: cov, sessions: all, requestedDays: 90)
        #expect(!c.agentsDiffer)
        #expect(c.undatedAgents.map(\.agent) == [.copilot])
        let sentence = c.totalsSentence(ComparableTotals.build(sessions: all, since: c.commonStart))
        #expect(sentence.hasPrefix("Every agent Herdway can date reaches back 90 days"))
        #expect(sentence.contains("Copilot CLI carries no date Herdway can read and is in neither."))
    }

    /// Herdway reads a retention setting for Claude Code alone, so it may not tell an Antigravity user what
    /// Antigravity keeps. The old else-branch said "keeps everything it has written" for every agent whose retention was
    /// simply never read — including a two-day-old install.
    @Test func anAgentWhoseRetentionWasNeverReadGetsNoClaimAboutWhatItKeeps() {
        var cov = thisMac
        cov[.antigravity] = coverage(indexed: 3, oldest: 2, storeOldest: 2)
        let all = records + [record(.antigravity, id: "g1", daysAgo: 2, tokens: 10)]
        let c = HistoryCoverage.build(coverage: cov, sessions: all, requestedDays: 90)
        let antigravity = c.agents.first { $0.agent == .antigravity }
        #expect(antigravity?.detail.contains("Herdway reads no history-retention setting for Antigravity") == true)
        #expect(antigravity?.detail.contains("keeps everything") == false)
        // A retention that is known and longer than the window is stated as the fact it is.
        let inside = HistoryCoverage.build(
            coverage: [.claude: coverage(indexed: 5, oldest: 20, storeOldest: 20, retention: 90)],
            sessions: records, requestedDays: 30)
        #expect(inside.agents.first?.detail.contains("It deletes its history after 90 days by default (`cleanupPeriodDays` is not set), and the window asks for 30, which fits inside that.") == true)
    }

    /// Herdway reads a retention setting for Claude Code only, so for every other agent it may state what it
    /// measured and nothing more. The clause "nothing it holds is older than the window" was a claim about
    /// the disk, and for Codex — 353 days on disk against a 90-day window — it contradicted the count of
    /// outside-window records appended to the very same string.
    @Test func noClaimIsMadeAboutADiskHerdwayDidNotMeasure() throws {
        let c = HistoryCoverage.build(coverage: thisMac, sessions: records, requestedDays: 90)
        let codex = try #require(c.agents.first { $0.agent == .codex })
        #expect(codex.detail.contains("Herdway reads no history-retention setting for Codex, so it cannot say what Codex keeps."))
        #expect(!codex.detail.contains("nothing it holds is older than the window"))
        #expect(codex.detail.contains("653 records are older than the window and were not read."))
    }

    /// Records can fall outside the common window without the agents differing: one agent whose own
    /// retention is shorter than the window excludes its own oldest records. The sentence names them either
    /// way, or the tiles drop tokens in silence.
    @Test func whatTheWindowDropsIsNamedEvenWhenTheAgentsAgree() {
        let cov: [AgentKind: SessionCoverage] = [
            .claude: coverage(indexed: 5, oldest: 40, storeOldest: 40, retention: 30, source: "/home/.claude/settings.json"),
        ]
        let all = [record(.claude, id: "recent", daysAgo: 5, tokens: 100),
                   record(.claude, id: "old", daysAgo: 40, tokens: 900)]
        let c = HistoryCoverage.build(coverage: cov, sessions: all, requestedDays: 90)
        #expect(!c.agentsDiffer)               // only one agent holds records
        #expect(c.commonDays == 30)
        let t = ComparableTotals.build(sessions: all, since: c.commonStart)
        #expect(t.excludedRecords == 1)
        #expect(c.totalsSentence(t).contains("Older records outside it — Claude 1 (900) — are not in those two totals"))
        #expect(c.windowHelp(t).contains("older than the 30 days the shallowest agent still has"))
    }

    /// An undated store with a coverage note used to have that note printed twice in one tooltip.
    @Test func theCoverageNoteIsNotRepeated() throws {
        var cov = thisMac
        var copilot = coverage(indexed: 0, oldest: nil, storeOldest: nil)
        copilot.note = "45 sessions in the store, none dated"
        cov[.copilot] = copilot
        let c = HistoryCoverage.build(coverage: cov, sessions: records, requestedDays: 90)
        let detail = try #require(c.agents.first { $0.agent == .copilot }?.detail)
        #expect(detail.components(separatedBy: "45 sessions in the store, none dated").count == 2)
    }

    @Test func coverableDaysIsCappedByRetentionAndNothingElse() {
        #expect(coverage(indexed: 1, oldest: 3, storeOldest: 3, retention: 30).coverableDays(requested: 90) == 30)
        #expect(coverage(indexed: 1, oldest: 3, storeOldest: 3, retention: 30).coverableDays(requested: 14) == 14)
        #expect(coverage(indexed: 1, oldest: 3, storeOldest: 3).coverableDays(requested: 90) == 90)
        #expect(coverage(indexed: 1, oldest: nil, storeOldest: nil).coverableDays(requested: 90) == nil)
        // A store Herdway can date but has not indexed inside the window still has a depth to state.
        #expect(coverage(indexed: 0, oldest: nil, storeOldest: 123).coverableDays(requested: 90) == 90)
    }
}

/// The Doctor names the retention that shortens the window, with the file that sets it — and stops naming it
/// as soon as the window fits inside it.
@Suite(.sandboxedWrites)
struct RetentionFindingTests {
    private func index(requestedDays: Int, retention: Int, retentionIsDefault: Bool = true) -> SessionIndex {
        var cov = SessionCoverage()
        cov.filesSeen = 376
        cov.filesIndexed = 376
        cov.childFilesIndexed = 1_565
        cov.oldest = Date().addingTimeInterval(-30 * 86_400)
        cov.storeOldest = Date().addingTimeInterval(-30 * 86_400)
        cov.retentionDays = retention
        cov.retentionIsDefault = retentionIsDefault
        cov.retentionSource = "/fixture/.claude/settings.json"
        var idx = SessionIndex()
        idx.coverage = [.claude: cov]
        idx.requestedHistoryDays = requestedDays
        return idx
    }

    @Test func aWindowDeeperThanTheRetentionIsReported() async throws {
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index(requestedDays: 90, retention: 30),
                                                     forecasts: [:], bench: [:], disk: DiskReport())
        let f = try #require(findings.first { $0.id == "history.retention.claude" })
        #expect(f.severity == .info)
        #expect(f.title == "Claude Code deletes transcripts after 30 days")
        #expect(f.detail.contains("`cleanupPeriodDays` is not set"))
        #expect(f.detail.contains("nothing brings it back"))
        #expect(f.detail.contains("the 30 days every agent still has, not the 90 it asks for"))
        #expect(f.paths == ["/fixture/.claude/settings.json"])
        #expect(f.evidence.contains { $0.hasPrefix("Oldest record still on disk:") })
    }

    /// The same setup with a window that fits: nothing is missing, so nothing is claimed.
    @Test func aWindowInsideTheRetentionSaysNothing() async {
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index(requestedDays: 30, retention: 30),
                                                     forecasts: [:], bench: [:], disk: DiskReport())
        #expect(!findings.contains { $0.id == "history.retention.claude" })
    }

    /// The retention is read from the home the config was built for, so a fixture asserts the fixture. It
    /// used to call a static that resolved the real `~/.claude`, which made this row — the one T18's whole
    /// evidence turns on — a statement about whichever machine the suite happened to run on.
    @Test func theRetentionRowFollowsTheHomeItWasGiven() throws {
        let home = TestSandbox.tempDirectory("retention-home")
        try "{}".write(to: home.appending(path: "settings.json"), atomically: true, encoding: .utf8)
        let unset = ClaudeConfig.retention(home: home)
        #expect(unset.days == 30)
        #expect(unset.isDefault)
        #expect(unset.sourceFile == home.appending(path: "settings.json").path)

        // `settings.local.json` wins, the way Claude Code merges the two.
        try #"{"cleanupPeriodDays": 45}"#.write(to: home.appending(path: "settings.local.json"), atomically: true, encoding: .utf8)
        let set = ClaudeConfig.retention(home: home)
        #expect(set.days == 45)
        #expect(!set.isDefault)
        #expect(set.sourceFile == home.appending(path: "settings.local.json").path)

        var cov = SessionCoverage()
        cov.storeOldest = Date().addingTimeInterval(-20 * 86_400)
        var idx = SessionIndex()
        idx.coverage = [.claude: cov]
        let switches = SwitchInventory.build(
            inventory: Inventory(), sessions: idx, bench: [:], forecasts: [:],
            claude: ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:]),
            codex: CodexConfig(home: URL(fileURLWithPath: "/fixture/.codex"), configPath: "/fixture/.codex/config.toml", text: ""),
            environment: [:])
        let row = try #require(switches.first { $0.key == "cleanupPeriodDays" })
        #expect(row.configured == "45 days")
        #expect(row.sourceFile == home.appending(path: "settings.local.json").path)
        #expect(row.effective == "20 days on disk")
        #expect(row.agreement == .agrees)
        #expect(row.note?.contains("after a preview") == true)
    }

    /// An explicitly set retention is described as set, not as a default.
    @Test func anExplicitRetentionIsNotCalledADefault() async throws {
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index(requestedDays: 90, retention: 45, retentionIsDefault: false),
                                                     forecasts: [:], bench: [:], disk: DiskReport())
        let f = try #require(findings.first { $0.id == "history.retention.claude" })
        #expect(f.detail.contains("as `cleanupPeriodDays` asks"))
        #expect(f.title == "Claude Code deletes transcripts after 45 days")
    }
}

/// The Doctor is the second place a share must be withheld when the API time was not recorded, and the
/// finding it produces has to be reachable at all: ranked by a nil-share-last sort behind `prefix(20)`, the
/// branch that says what *was* recorded could never fire on a machine with twenty busier projects.
@Suite(.sandboxedWrites)
struct LatencyFindingTests {
    private func entries(recorded: Int, hookMs: Double) -> [String: [String: Any]] {
        var e: [String: [String: Any]] = [:]
        // Twenty-five projects that recorded everything and have a real share, so a nil-share project sorted
        // last would fall outside `prefix(20)`.
        for i in 0..<25 {
            e["/recorded\(i)"] = ["lastAPIDuration": 200_000.0, "lastToolDuration": 1_000.0, "lastDuration": 300_000.0,
                                  "lastSessionMetrics": ["hook_duration_ms_count": 100, "hook_duration_ms_avg": 500]]
        }
        e["/no-api"] = ["lastAPIDuration": 0.0, "lastDuration": 400_000.0,
                        "lastSessionMetrics": ["hook_duration_ms_count": 100, "hook_duration_ms_avg": hookMs / 100]]
        return e
    }

    @Test func aProjectWithNoRecordedApiTimeStillReachesTheFinding() async throws {
        let latency = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: entries(recorded: 25, hookMs: 70_000))
        let out = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:],
                                                bench: [:], disk: DiskReport(), latency: latency, environment: [:])
        let f = try #require(out.first { $0.id == "latency.local./no-api" })
        // Only the session's own counters: `localMs` would add Herdway's MCP bench, which the session
        // never measured and the detail below explicitly says so.
        #expect(f.title == "Hooks took 1 min in the last session in no-api")
        #expect(!f.title.contains("%"))
        #expect(f.detail.contains("API not recorded"))
    }

    /// The title says what was divided. `localShare` is local over *accounted* time, and accounted time ran
    /// from 0.02x to 2.6x the session length Claude Code recorded on this Mac, so "of the last session's
    /// time" named a denominator that was never used.
    @Test func theTitleNamesTheDenominatorItActuallyDivided() async throws {
        let latency = AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:], projectEntries: [
            "/p": ["lastAPIDuration": 100_000.0, "lastToolDuration": 1_000.0, "lastDuration": 11_824.0,
                   "lastSessionMetrics": ["hook_duration_ms_count": 100, "hook_duration_ms_avg": 500]],
        ])
        let out = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:],
                                                bench: [:], disk: DiskReport(), latency: latency, environment: [:])
        let f = try #require(out.first { $0.id == "latency.local./p" })
        #expect(f.title.contains("of API + tool + hook time in p's last session"))
        #expect(!f.title.contains("session's time"))
    }
}

// MARK: - T17 · name the switch next to the number, and read the switch that was actually used

/// `settings.json` is what was asked for; the transcript is what happened. On this Mac the file says
/// `effortLevel: xhigh` and pins `claude-opus-5` to `high`, while 37,051 of the 48,894 requests the sessions
/// recorded (76 %) ran at `max`. The level is set in the CLI and stored somewhere Herdway does not read.
@Suite(.sandboxedWrites)
struct EffectiveEffortTests {
    private func transcript(_ lines: [String]) -> URL {
        let dir = TestSandbox.tempDirectory("effort")
        let f = dir.appending(path: "\(UUID().uuidString).jsonl")
        try? lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        return f
    }

    /// One billed request as Claude Code writes it: `effort` is a top-level key on the assistant record,
    /// beside `requestId` — not inside `message`.
    private func assistant(request: String, effort: String?, model: String = "claude-opus-5", output: Int = 5) -> String {
        let effortKey = effort.map { "\"effort\":\"\($0)\"," } ?? ""
        return """
        {"type":"assistant","sessionId":"s1","cwd":"/tmp/p","version":"2.1.257","timestamp":"2026-09-01T10:00:00.000Z",\(effortKey)"requestId":"\(request)","message":{"model":"\(model)","usage":{"input_tokens":10,"output_tokens":\(output)},"content":[]}}
        """
    }

    @Test func aSessionCarriesTheLevelItsRequestsRanAt() throws {
        let r = try #require(ClaudeTranscripts.parse(transcript([
            assistant(request: "r1", effort: "max"),
            assistant(request: "r2", effort: "max"),
            assistant(request: "r3", effort: "max"),
        ])))
        #expect(r.effortByLevel == ["max": 3])
        #expect(r.dominantEffort == "max")
        #expect(!r.effortIsMixed)
        #expect(r.effortLabel == "max")
        #expect(r.effortRequests == 3)
    }

    /// One request writes many assistant records — 2.1 of them on average across this Mac's corpus — and it
    /// must count once, or a single long request outvotes a whole session.
    @Test func aRequestCountsOnceHoweverManyRecordsItWrote() throws {
        let r = try #require(ClaudeTranscripts.parse(transcript([
            assistant(request: "r1", effort: "max", output: 1),
            assistant(request: "r1", effort: "max", output: 9),
            assistant(request: "r1", effort: "max", output: 40),
            assistant(request: "r2", effort: "xhigh"),
        ])))
        #expect(r.effortByLevel == ["max": 1, "xhigh": 1])
        #expect(r.effortRequests == 2)
    }

    /// 8 of this Mac's sessions genuinely change level part-way. The label names both rather than picking one.
    @Test func aLevelThatChangesMidSessionIsCalledMixed() throws {
        let r = try #require(ClaudeTranscripts.parse(transcript([
            assistant(request: "r1", effort: "high"),
            assistant(request: "r2", effort: "max"),
            assistant(request: "r3", effort: "max"),
        ])))
        #expect(r.effortIsMixed)
        #expect(r.dominantEffort == "max")
        #expect(r.effortLabel == "mixed · max 2, high 1")
    }

    /// Every record with no `effort` on this Mac is a `<synthetic>` API-error record. 195 sessions look
    /// "mixed" if those count; only 8 change level for real. A missing level contributes nothing.
    @Test func syntheticErrorRecordsWithNoLevelDoNotMakeASessionMixed() throws {
        let r = try #require(ClaudeTranscripts.parse(transcript([
            assistant(request: "r1", effort: "max"),
            """
            {"type":"assistant","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:01.000Z","isApiErrorMessage":true,"message":{"id":"err-1","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0},"content":[{"type":"text","text":"API Error: Connection lost mid-response"}]}}
            """,
            assistant(request: "r2", effort: "max"),
        ])))
        #expect(r.effortByLevel == ["max": 2])
        #expect(!r.effortIsMixed)
        #expect(r.effortLabel == "max")
    }

    /// A build that records no level at all is reported as not recorded, never filled in from a settings file.
    @Test func aSessionWithNoLevelRecordedSaysNothing() throws {
        let r = try #require(ClaudeTranscripts.parse(transcript([assistant(request: "r1", effort: nil)])))
        #expect(r.effortByLevel.isEmpty)
        #expect(r.dominantEffort == nil)
        #expect(r.effortLabel == nil)
    }

    /// Codex writes the level on every `turn_context` — 387 of this Mac's 400 most recent rollouts — and
    /// `ultra`, a level Claude never writes, is one of its values.
    @Test func codexRecordsItsLevelOnEveryTurn() throws {
        let dir = TestSandbox.tempDirectory("codex-effort")
        let f = dir.appending(path: "rollout-2026-09-05T10-00-00-abc.jsonl")
        let lines = [
            #"{"timestamp":"2026-09-05T14:00:00.000Z","type":"session_meta","payload":{"id":"t1","cwd":"/tmp/p","timestamp":"2026-09-05T14:00:00.000Z"}}"#,
            #"{"timestamp":"2026-09-05T14:00:01.000Z","type":"turn_context","payload":{"model":"gpt-6-astra","effort":"ultra"}}"#,
            #"{"timestamp":"2026-09-05T14:00:02.000Z","type":"turn_context","payload":{"model":"gpt-6-astra","effort":"ultra"}}"#,
            #"{"timestamp":"2026-09-05T14:00:03.000Z","type":"turn_context","payload":{"model":"gpt-6-astra","effort":"xhigh"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "t1", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: "0.153.1",
                                          firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
        let r = try #require(CodexSessions.record(for: thread))
        #expect(r.effortByLevel == ["ultra": 2, "xhigh": 1])
        #expect(r.dominantEffort == "ultra")
    }

    /// Codex records the level per thread in its own state database, and that is the only reading available
    /// for a rollout Herdway reads from the tail alone — 1,187 of this Mac's 1,630 threads inside a 90-day
    /// window. Reporting those as "Codex recorded no level" described a gap Herdway had made itself.
    @Test func aThreadWhoseRolloutWasNotReadStillGetsTheLevelCodexRecordedForIt() throws {
        let dir = TestSandbox.tempDirectory("codex-db-effort")
        let f = dir.appending(path: "rollout-2025-01-01T10-00-00-old.jsonl")
        try #"{"timestamp":"2025-01-01T10:00:00.000Z","type":"session_meta","payload":{"id":"t9","cwd":"/tmp/p","timestamp":"2025-01-01T10:00:00.000Z"}}"#
            .write(to: f, atomically: true, encoding: .utf8)
        // Older than the 14-day full-parse gate, so the rollout is read from the tail only.
        let thread = CodexSessions.Thread(id: "t9", rolloutPath: f.path, createdAt: Date().addingTimeInterval(-200 * 86_400),
                                          updatedAt: Date().addingTimeInterval(-200 * 86_400), cwd: "/tmp/p", title: "t",
                                          tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: "0.148.0",
                                          firstUserMessage: "", archived: false, isSubagent: false, source: "cli",
                                          threadSource: "", reasoningEffort: "xhigh")
        let r = try #require(CodexSessions.record(for: thread))
        #expect(r.effortByLevel == ["xhigh": 1])
        #expect(r.effortIsThreadWide)
        #expect(!r.transcriptFullyParsed)

        // Without the column there is nothing to report, and Herdway says nothing rather than guessing.
        var bare = thread
        bare = CodexSessions.Thread(id: "t8", rolloutPath: f.path, createdAt: thread.createdAt, updatedAt: thread.updatedAt,
                                    cwd: "/tmp/p", title: "t", tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: "0.148.0",
                                    firstUserMessage: "", archived: false, isSubagent: false, source: "cli",
                                    threadSource: "", reasoningEffort: nil)
        let none = try #require(CodexSessions.record(for: bare))
        #expect(none.effortByLevel.isEmpty)
        #expect(!none.transcriptFullyParsed)
    }

    /// A rollout Herdway did read in full says so, and its per-turn tally beats the thread-wide setting.
    @Test func perTurnLevelsWinOverTheThreadWideSetting() throws {
        let dir = TestSandbox.tempDirectory("codex-turn-wins")
        let f = dir.appending(path: "rollout-2026-09-05T12-00-00-xyz.jsonl")
        try [
            #"{"timestamp":"2026-09-05T16:00:00.000Z","type":"session_meta","payload":{"id":"t3","cwd":"/tmp/p","timestamp":"2026-09-05T16:00:00.000Z"}}"#,
            #"{"timestamp":"2026-09-05T16:00:01.000Z","type":"turn_context","payload":{"model":"gpt-6-astra","effort":"ultra"}}"#,
        ].joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "t3", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: "0.153.1",
                                          firstUserMessage: "", archived: false, isSubagent: false, source: "cli",
                                          threadSource: "", reasoningEffort: "low")
        let r = try #require(CodexSessions.record(for: thread))
        #expect(r.effortByLevel == ["ultra": 1])
        #expect(!r.effortIsThreadWide)
        #expect(r.transcriptFullyParsed)
    }

    /// The session row must not tell the reader a rollout went unread when it was read in full. A thread-wide
    /// level reaches Herdway two ways and only one of them means the file was skipped.
    @MainActor @Test func theEffortTooltipSaysWhichEvidenceItHas() {
        func rec(threadWide: Bool, fullyParsed: Bool) -> SessionRecord {
            var r = SessionRecord(agent: .codex, sessionId: "t", projectPath: "/p", title: "t", firstPrompt: "",
                                  startedAt: Date(), endedAt: Date(), models: [], usage: TokenUsage(), costEstimate: nil,
                                  turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                                  agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                                  lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t", transcriptBytes: 0,
                                  cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
            r.effortByLevel = ["xhigh": 1]
            r.effortIsThreadWide = threadWide
            r.transcriptFullyParsed = fullyParsed
            return r
        }
        // Read in full, level only from the thread's settings: no claim that the file went unread.
        let applied = SessionsView.effortHelp(rec(threadWide: true, fullyParsed: true), dominant: "xhigh")
        #expect(applied.contains("recorded when this thread's settings were applied"))
        #expect(!applied.contains("tail only"))
        // Read from the tail: the level came from Codex's own state database, and the sentence says so.
        let tail = SessionsView.effortHelp(rec(threadWide: true, fullyParsed: false), dominant: "xhigh")
        #expect(tail.contains("read this rollout from the tail only"))
        // A per-turn tally names the turns it counted.
        let counted = SessionsView.effortHelp(rec(threadWide: false, fullyParsed: true), dominant: "xhigh")
        #expect(counted.contains("1 turn recorded a level"))
    }

    /// A build that writes only the thread-wide setting still gets a level, counted as the one observation
    /// it is rather than as a per-turn tally.
    @Test func codexFallsBackToTheThreadSettingWhenNoTurnRecordsOne() throws {
        let dir = TestSandbox.tempDirectory("codex-effort-fallback")
        let f = dir.appending(path: "rollout-2026-09-05T11-00-00-def.jsonl")
        let lines = [
            #"{"timestamp":"2026-09-05T15:00:00.000Z","type":"session_meta","payload":{"id":"t2","cwd":"/tmp/p","timestamp":"2026-09-05T15:00:00.000Z"}}"#,
            #"{"timestamp":"2026-09-05T15:00:01.000Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_id":"t2","thread_settings":{"model":"gpt-6-astra","reasoning_effort":"low"}}}"#,
        ]
        try lines.joined(separator: "\n").write(to: f, atomically: true, encoding: .utf8)
        let thread = CodexSessions.Thread(id: "t2", rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/tmp/p",
                                          title: "t", tokensUsed: 0, model: nil, gitBranch: nil, cliVersion: "0.148.0",
                                          firstUserMessage: "", archived: false, isSubagent: false, source: "cli")
        let r = try #require(CodexSessions.record(for: thread))
        #expect(r.effortByLevel == ["low": 1])
    }
}

/// The switch list: what the file says beside what the records show, and the disagreement named where there
/// is one.
@Suite(.sandboxedWrites)
struct SwitchInventoryTests {
    private func record(_ agent: AgentKind, id: String, effort: [String: Int], child: Bool = false,
                        model: String = "claude-opus-5", maxChars: [String: Int] = [:]) -> SessionRecord {
        var r = SessionRecord(agent: agent, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                              startedAt: Date(), endedAt: Date(), models: [model], usage: TokenUsage(input: 10),
                              costEstimate: 0.01, turns: 3, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)", transcriptBytes: 0,
                              cliVersion: nil, gitBranch: nil, isSubagent: child, source: nil, resumeCommand: nil)
        r.effortByLevel = effort
        r.toolResultMaxChars = maxChars
        if child { r.parentSessionId = "root" }
        return r
    }

    private func index(_ records: [SessionRecord]) -> SessionIndex {
        var idx = SessionIndex()
        idx.sessions = records
        idx.coverage = [.claude: SessionCoverage()]
        return idx
    }

    private func claudeConfig(_ settings: [String: Any]) -> ClaudeConfig {
        ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json", userSettings: settings)
    }

    private func codexConfig(_ toml: String = "") -> CodexConfig {
        CodexConfig(home: URL(fileURLWithPath: "/fixture/.codex"), configPath: "/fixture/.codex/config.toml", text: toml)
    }

    /// Sessions and the runs they spawned are two populations. Pooling them turns this Mac's 76 % into a 45 %
    /// that describes neither: the sessions ran at max, the spawned runs mostly at xhigh and high.
    @Test func sessionsAndSpawnedRunsAreCountedSeparately() {
        let usage = SwitchInventory.EffortUsage.measure(agent: .claude, sessions: [
            record(.claude, id: "s1", effort: ["max": 300]),
            record(.claude, id: "s2", effort: ["max": 200, "xhigh": 20]),
            record(.claude, id: "k1", effort: ["xhigh": 400], child: true),
            record(.claude, id: "k2", effort: ["high": 350], child: true),
        ])
        #expect(usage.sessions.dominant?.level == "max")
        #expect(usage.sessions.votes == 520)
        #expect(usage.sessions.mixedRecords == 1)
        #expect(usage.spawnedRuns.dominant?.level == "xhigh")
        #expect(usage.spawnedRuns.votes == 750)
        let summary = usage.summary ?? ""
        #expect(summary.hasPrefix("max on 500 of 520 requests (96%), in 2 of 2 sessions that recorded one per request; also xhigh 20; 1 changed level part-way"))
        #expect(summary.contains("The runs those sessions spawned ran at xhigh on 400 of 750 requests (53%), in 1 of 2 spawned runs that recorded one per request"))
        #expect(summary.contains("does not inherit the level of the session that started it"))
    }

    /// The denominator is the records that recorded a level, not every record: 381 Claude sessions exist on
    /// this Mac and 337 record one, so "in 250 of 381" invited the reader to subtract a number that means
    /// something else. Records Herdway never read in full are named separately again.
    @Test func theDenominatorIsTheRecordsThatRecordedALevel() {
        var unread = record(.codex, id: "old", effort: [:])
        unread.transcriptFullyParsed = false
        let usage = SwitchInventory.EffortUsage.measure(agent: .codex, sessions: [
            record(.codex, id: "t1", effort: ["ultra": 10]),
            record(.codex, id: "t2", effort: [:]),
            unread,
        ])
        #expect(usage.sessions.recordsWithLevel == 1)
        #expect(usage.sessions.recordsWithoutLevel == 1)
        #expect(usage.sessions.recordsNotRead == 1)
        let summary = try! #require(usage.summary)
        // Codex is counted per turn, and its threads are threads.
        #expect(summary.contains("ultra on 10 of 10 turns (100%), in 1 of 1 threads that recorded one per turn"))
        #expect(summary.contains("1 recorded none"))
        #expect(summary.contains("1 were not read in full"))
        #expect(!summary.contains("requests"))
    }

    /// A level that came from the thread's own setting is one observation, and the sentence says so rather
    /// than presenting it as a turn that was counted.
    @Test func aThreadWideLevelIsNamedRatherThanCountedAsTurns() {
        var threadWide = record(.codex, id: "t1", effort: ["xhigh": 1])
        threadWide.effortIsThreadWide = true
        let usage = SwitchInventory.EffortUsage.measure(agent: .codex, sessions: [threadWide])
        #expect(usage.sessions.threadWideRecords == 1)
        #expect(usage.sessions.dominantIsThreadWide)
        // Nothing may be stated in turns: no turn was read. The observation is reported in threads.
        #expect(usage.sessions.votes == 0)
        let summary = try! #require(usage.summary)
        #expect(summary == "xhigh in 1 of 1 threads, from the level Codex records for the thread itself; no turn of them was read")
        #expect(!summary.contains("turns ("))
        #expect(!summary.contains("100%"))
    }

    /// A level recorded only by the spawned runs is the spawned runs' level. Reporting it as "your sessions
    /// ran at X" would attribute one population's number to another.
    @Test func aLevelOnlyTheSpawnedRunsRecordedIsNotCalledTheSessionsLevel() throws {
        let usage = SwitchInventory.EffortUsage.measure(agent: .claude, sessions: [
            record(.claude, id: "s1", effort: [:]),
            record(.claude, id: "k1", effort: ["high": 20], child: true),
        ])
        #expect(usage.dominant == nil)
        // The user's own sessions produced nothing, and the sentence says why before reporting the
        // spawned runs' level as what it is.
        #expect(try #require(usage.summary).hasPrefix("1 session was read in full and none records a level. Only the spawned runs recorded a level:"))

        let switches = SwitchInventory.build(
            inventory: Inventory(),
            sessions: index([record(.claude, id: "s1", effort: [:]), record(.claude, id: "k1", effort: ["high": 20], child: true)]),
            bench: [:], forecasts: [:], claude: claudeConfig(["effortLevel": "xhigh"]), codex: codexConfig(), environment: [:])
        let effort = try #require(switches.first { $0.agent == .claude && $0.key == "effortLevel" })
        #expect(effort.agreement == .notComparable)
        #expect(effort.note == nil)
    }

    /// `modelSettings` pins the model in force to a level of its own. Comparing the records with a global the
    /// file does not apply to reported a disagreement the file never had.
    @Test func aPerModelPinIsWhatTheRecordsAreComparedWith() throws {
        let switches = SwitchInventory.build(
            inventory: Inventory(), sessions: index([record(.claude, id: "s1", effort: ["high": 40], model: "claude-opus-5")]),
            bench: [:], forecasts: [:],
            claude: claudeConfig(["effortLevel": "xhigh", "modelSettings": ["claude-opus-5": ["effortLevel": "high"]]]),
            codex: codexConfig(), environment: [:])
        let effort = try #require(switches.first { $0.key == "effortLevel" })
        #expect(effort.agreement == .agrees)
        #expect(effort.note == nil)
    }

    /// A row's value and the file it is attributed to must come from one read. The skill-budget row took its
    /// file from the merged view and its number from `settings.json` alone, so a fraction set only in
    /// `settings.local.json` was rendered as Claude Code's built-in default under the local file's name.
    @Test func aRowsValueAndItsFileComeFromTheSameRead() throws {
        let claude = ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json",
                                  userSettings: [:], state: [:], localSettings: ["skillListingBudgetFraction": 0.05])
        let switches = SwitchInventory.build(inventory: Inventory(), sessions: index([]), bench: [:], forecasts: [:],
                                             claude: claude, codex: codexConfig(), environment: [:])
        let row = try #require(switches.first { $0.key == "skillListingBudgetFraction" })
        #expect(row.configured == "5.0%")
        #expect(row.sourceFile == "/fixture/.claude/settings.local.json")
    }

    /// `settings.local.json` wins over `settings.json`, the way Claude Code merges them, and the row names
    /// the file the value actually came from rather than the one it would have been in.
    @Test func aLocalSettingWinsAndTheRowNamesItsFile() throws {
        let claude = ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json",
                                  userSettings: ["effortLevel": "xhigh"], state: [:], localSettings: ["effortLevel": "low"])
        let switches = SwitchInventory.build(inventory: Inventory(), sessions: index([record(.claude, id: "s1", effort: ["low": 5])]),
                                             bench: [:], forecasts: [:], claude: claude, codex: codexConfig(), environment: [:])
        let effort = try #require(switches.first { $0.key == "effortLevel" })
        #expect(effort.configured == "low")
        #expect(effort.sourceFile == "/fixture/.claude/settings.local.json")
        #expect(effort.agreement == .agrees)
    }

    /// Every row names a file, or names none because none exists — the acceptance clause, asserted over the
    /// whole list rather than over the three rows a test happened to reach for.
    @Test func everySwitchNamesItsFileOrSaysWhyItHasNone() throws {
        var server = MCPServerRecord(agent: .codex, scope: .user, projectPath: nil, pluginId: nil, name: "node_repl", transport: .stdio,
                                     command: "node", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                                     enabled: true, enabledReason: nil, sourceFile: "/fixture/.codex/config.toml", startupTimeoutSec: 120,
                                     toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/usr/bin/node",
                                     commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
        server.enabled = true
        var inv = Inventory()
        inv.mcpServers = [server]
        var idx = index([record(.claude, id: "s1", effort: ["max": 3], maxChars: ["Bash": 10])])
        idx.coverage[.codex] = SessionCoverage()
        idx.sessions.append(record(.codex, id: "t1", effort: ["xhigh": 2], model: "gpt-6-astra"))
        let switches = SwitchInventory.build(inventory: inv, sessions: idx, bench: [:], forecasts: [:],
                                             claude: claudeConfig(["effortLevel": "xhigh"]),
                                             codex: codexConfig("model_reasoning_effort = \"xhigh\"\n"), environment: [:])
        #expect(switches.count >= 8)
        for s in switches {
            // The only row allowed no file is one whose value came from the environment, and it says so.
            if s.sourceFile == nil {
                #expect(s.configured == nil || s.note?.contains("login shell") == true,
                        "\(s.agent.rawValue) \(s.key) names no file and does not say why")
            } else {
                #expect(!s.sourceFile!.isEmpty)
                #expect(s.sourceFile!.hasPrefix("/fixture"), "\(s.key) points outside the fixture at \(s.sourceFile!)")
            }
        }
    }

    /// The headline of T17: the file and the records disagree, and the row says so with both numbers.
    @Test func theEffortRowNamesTheFileAndTheRecordsAndFlagsTheDisagreement() throws {
        let switches = SwitchInventory.build(
            inventory: Inventory(), sessions: index([record(.claude, id: "s1", effort: ["max": 300])]),
            bench: [:], forecasts: [:],
            claude: claudeConfig(["effortLevel": "xhigh", "modelSettings": ["claude-opus-5": ["effortLevel": "high"]]]),
            codex: codexConfig(), environment: [:])
        let effort = try #require(switches.first { $0.agent == .claude && $0.key == "effortLevel" })
        #expect(effort.configured?.hasPrefix("xhigh globally") == true)
        #expect(effort.configured?.contains("high") == true)
        #expect(effort.effective?.hasPrefix("max on") == true)
        #expect(effort.agreement == .disagrees)
        #expect(effort.sourceFile == "/fixture/.claude/settings.json")
        #expect(effort.note?.contains("set in the CLI") == true)
    }

    /// When they agree, nothing is flagged and no story is told about it.
    @Test func aSwitchThatMatchesItsRecordsIsNotFlagged() throws {
        let switches = SwitchInventory.build(
            inventory: Inventory(), sessions: index([record(.claude, id: "s1", effort: ["xhigh": 30])]),
            bench: [:], forecasts: [:], claude: claudeConfig(["effortLevel": "xhigh"]), codex: codexConfig(), environment: [:])
        let effort = try #require(switches.first { $0.agent == .claude && $0.key == "effortLevel" })
        #expect(effort.agreement == .agrees)
        #expect(effort.note == nil)
    }

    /// A switch nothing records is reported as not recorded, with the reason — never filled in from the file.
    @Test func aSwitchWithNoRecordedValueSaysSoRatherThanEchoingTheFile() throws {
        let switches = SwitchInventory.build(
            inventory: Inventory(), sessions: index([]), bench: [:], forecasts: [:],
            claude: claudeConfig(["effortLevel": "xhigh"]), codex: codexConfig(), environment: [:])
        let effort = try #require(switches.first { $0.agent == .claude && $0.key == "effortLevel" })
        #expect(effort.effective == nil)
        #expect(effort.effectiveDisplay == "not recorded")
        #expect(effort.effectiveGap != nil)
        #expect(effort.agreement == .notComparable)
    }

    /// A cap is only shaping anything once something reaches it, and the row says which it is.
    @Test func anOutputCapIsMeasuredAgainstTheLargestResultReceived() throws {
        let switches = SwitchInventory.build(
            inventory: Inventory(),
            sessions: index([record(.claude, id: "s1", effort: [:], maxChars: ["Bash": 29_900, "Read": 4_000])]),
            bench: [:], forecasts: [:], claude: claudeConfig(["bashOutputMaxChars": 30_000]), codex: codexConfig(), environment: [:])
        let cap = try #require(switches.first { $0.key == "bashOutputMaxChars" })
        #expect(cap.configured == "30,000 chars")
        #expect(cap.effective?.contains("29,900 chars (Bash)") == true)
        #expect(cap.note?.contains("truncating output") == true)
    }

    @Test func aCapNothingComesCloseToIsCalledNotBinding() throws {
        let switches = SwitchInventory.build(
            inventory: Inventory(),
            sessions: index([record(.claude, id: "s1", effort: [:], maxChars: ["Bash": 900])]),
            bench: [:], forecasts: [:], claude: claudeConfig(["bashOutputMaxChars": 30_000]), codex: codexConfig(), environment: [:])
        let cap = try #require(switches.first { $0.key == "bashOutputMaxChars" })
        #expect(cap.note?.contains("not binding") == true)
    }

    /// An environment variable set in the login shell but not in settings.json is a real difference: a GUI
    /// launcher may never see it.
    @Test func anEnvironmentSwitchNamesWhereItWasFound() throws {
        let fromShell = SwitchInventory.build(
            inventory: Inventory(), sessions: index([]), bench: [:], forecasts: [:],
            claude: claudeConfig([:]), codex: codexConfig(), environment: ["MAX_MCP_OUTPUT_TOKENS": "50000"])
        let row = try #require(fromShell.first { $0.key == "MAX_MCP_OUTPUT_TOKENS" })
        #expect(row.configured == "50000 tokens")
        #expect(row.sourceFile == nil)
        #expect(row.note?.contains("login shell") == true)

        let unset = SwitchInventory.build(
            inventory: Inventory(), sessions: index([]), bench: [:], forecasts: [:],
            claude: claudeConfig([:]), codex: codexConfig(), environment: [:])
        #expect(try #require(unset.first { $0.key == "MAX_MCP_OUTPUT_TOKENS" }).configured == nil)
    }

    @Test func codexReasoningEffortIsReadFromItsOwnRecords() throws {
        var idx = index([record(.codex, id: "t1", effort: ["ultra": 40], model: "gpt-6-astra")])
        idx.coverage[.codex] = SessionCoverage()
        let switches = SwitchInventory.build(inventory: Inventory(), sessions: idx, bench: [:], forecasts: [:],
                                             claude: claudeConfig([:]),
                                             codex: codexConfig("model = \"gpt-6-astra\"\nmodel_reasoning_effort = \"xhigh\"\n"),
                                             environment: [:])
        let row = try #require(switches.first { $0.agent == .codex && $0.key == "model_reasoning_effort" })
        #expect(row.configured == "xhigh")
        #expect(row.effective?.hasPrefix("ultra on") == true)
        #expect(row.agreement == .disagrees)
        #expect(row.sourceFile == "/fixture/.codex/config.toml")
    }
}

/// The slow-start finding measures a server against the timeout that is actually in force, and says which
/// one it used. `config.toml` on this Mac sets `startup_timeout_sec = 120` for one server, and comparing its
/// cold start with Codex's default 10 s claimed it "exceeds the timeout" when it does not.
@Suite(.sandboxedWrites)
struct StartupTimeoutTests {
    private func server(agent: AgentKind, name: String, timeout: Double?) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio,
                        command: "node", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [],
                        enabled: true, enabledReason: nil, sourceFile: "/fixture/config.toml", startupTimeoutSec: timeout,
                        toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/usr/bin/node",
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    private func bench(_ s: MCPServerRecord, ms: Double) -> [String: MCPBenchResult] {
        [s.id: MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: ms, toolsListMs: 5,
                              totalMs: ms + 5, toolCount: 3, resourceCount: 0, promptCount: 0, schemaBytes: 100,
                              schemaTokensEstimate: 30, serverName: s.name, serverVersion: nil, protocolVersion: nil,
                              tools: [], stderrTail: "", resolvedCommand: "/usr/bin/node")]
    }

    private func findings(_ s: MCPServerRecord, ms: Double) async -> [DoctorFinding] {
        var inv = Inventory()
        inv.mcpServers = [s]
        return await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                             bench: bench(s, ms: ms), disk: DiskReport())
    }

    /// The node_repl shape: 120 s configured, a 15 s cold start. Slow, but nowhere near the limit.
    @Test func aServerInsideItsConfiguredTimeoutIsSlowNotOverTheLimit() async throws {
        let s = server(agent: .codex, name: "node_repl", timeout: 120)
        let out = await findings(s, ms: 15_000)
        #expect(!out.contains { $0.id == "mcp.bench.slow.\(s.id)" })
        let slowish = try #require(out.first { $0.id == "mcp.bench.slowish.\(s.id)" })
        #expect(slowish.severity == .medium)
        #expect(slowish.detail.contains("It is within the 120 s `startup_timeout_sec` your config sets."))
    }

    /// A 45 s start against Codex's default, with nothing configured: over the limit, and the sentence names
    /// the default rather than a number the user set. The default is 30 s since openai/codex#16080
    /// (2026-03-28); this test used a 15 s start against 10, which 0.148.0 does not give up on.
    @Test func theDefaultTimeoutStillAppliesWhenNothingIsConfigured() async throws {
        let s = server(agent: .codex, name: "slow", timeout: nil)
        let out = await findings(s, ms: 45_000)
        let f = try #require(out.first { $0.id == "mcp.bench.slow.\(s.id)" })
        #expect(f.severity == .high)
        #expect(f.detail.contains("This separate bench exceeded Codex's own 30 s default start-up timeout"))
        #expect(f.fixes.contains { $0.label.hasPrefix("Set startup_timeout_sec = ") })
    }

    /// A 200 s cold start against a 120 s timeout is over it, and the finding says which timeout.
    @Test func aServerPastItsConfiguredTimeoutIsReportedAgainstThatTimeout() async throws {
        let s = server(agent: .codex, name: "node_repl", timeout: 120)
        let f = try #require(await findings(s, ms: 200_000).first { $0.id == "mcp.bench.slow.\(s.id)" })
        #expect(f.detail.contains("This separate bench exceeded the 120 s `startup_timeout_sec` your config sets."))
        #expect(!f.detail.contains("10 s default"))
    }

    /// An agent that publishes no start-up timeout gets no claim about one — the old finding told a Cursor
    /// user their server exceeded Codex's timeout.
    @Test func anAgentWithNoTimeoutSwitchIsNeverToldItExceededOne() async throws {
        let s = server(agent: .cursor, name: "heavy", timeout: nil)
        let out = await findings(s, ms: 15_000)
        #expect(!out.contains { $0.id == "mcp.bench.slow.\(s.id)" })
        let slowish = try #require(out.first { $0.id == "mcp.bench.slowish.\(s.id)" })
        #expect(!slowish.detail.contains("Codex"))
        #expect(!slowish.detail.lowercased().contains("timeout"))
    }

    /// Claude Code publishes one too — 30 s, overridden by `MCP_TIMEOUT` in milliseconds — and the repo's own
    /// notes have recorded it all along. Judging a Claude Code server against Codex's 10 s, or against no
    /// limit at all, are both wrong; the second is what the first fix left behind.
    @Test func claudeCodeIsJudgedAgainstItsOwnThirtySecondDefault() async throws {
        let s = server(agent: .claude, name: "heavy", timeout: nil)
        let inside = await findings(s, ms: 15_000)
        #expect(!inside.contains { $0.id == "mcp.bench.slow.\(s.id)" })
        #expect(try #require(inside.first { $0.id == "mcp.bench.slowish.\(s.id)" }).detail.contains("It is within Claude Code's own 30 s default"))

        var inv = Inventory()
        inv.mcpServers = [s]
        let over = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                 bench: bench(s, ms: 40_000), disk: DiskReport(), environment: [:])
        #expect(try #require(over.first { $0.id == "mcp.bench.slow.\(s.id)" }).detail.contains("This separate bench exceeded Claude Code's own 30 s default"))
    }

    /// `MCP_TIMEOUT` is in milliseconds and comes from the environment a session would see, so a value there
    /// replaces the default rather than being ignored.
    @Test func theEnvironmentVariableReplacesClaudeCodesDefault() async throws {
        let s = server(agent: .claude, name: "heavy", timeout: nil)
        var inv = Inventory()
        inv.mcpServers = [s]
        let out = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                bench: bench(s, ms: 15_000), disk: DiskReport(),
                                                environment: ["MCP_TIMEOUT": "5000"])
        // An environment variable is not a config file, and the sentence says which it was.
        #expect(try #require(out.first { $0.id == "mcp.bench.slow.\(s.id)" }).detail.contains("This separate bench exceeded the 5 s `MCP_TIMEOUT` your environment sets"))
    }

    /// The key and the file must be the pair the agent actually reads, and a value taken from the environment
    /// must not name the server's config as its source. (This test once pinned a Claude Code server's own
    /// `startup_timeout_sec` as the key in force; Claude Code 2.1.272 reads no such key — `SweepTenMCPTimeoutTests`.)
    @Test func theTimeoutRowNamesTheKeyAndFileThatCarriedIt() {
        let perServer = MCPStartupTimeout(server: server(agent: .codex, name: "a", timeout: 45))
        #expect(perServer.key == "startup_timeout_sec")
        #expect(perServer.configuredSource == "/fixture/config.toml")
        #expect(!perServer.configuredFromEnvironment)
        #expect(perServer.description == "the 45 s `startup_timeout_sec` your config sets")

        let fromEnv = MCPStartupTimeout(server: server(agent: .claude, name: "a", timeout: nil), environment: ["MCP_TIMEOUT": "5000"])
        #expect(fromEnv.key == "MCP_TIMEOUT")
        #expect(fromEnv.configuredSource == nil)      // an environment variable is in no file
        #expect(fromEnv.configuredFromEnvironment)
        #expect(fromEnv.description == "the 5 s `MCP_TIMEOUT` your environment sets")

        // Nothing configured: the default applies and no file is named for it.
        let bare = MCPStartupTimeout(server: server(agent: .claude, name: "a", timeout: nil))
        #expect(bare.configuredSource == nil)
        #expect(bare.description == "Claude Code's own 30 s default (`MCP_TIMEOUT`, in ms, overrides it)")
    }

    @Test func theTimeoutInForceIsTheConfiguredOneWhereThereIsOne() {
        #expect(MCPStartupTimeout(server: server(agent: .codex, name: "a", timeout: 120)).seconds == 120)
        #expect(MCPStartupTimeout(server: server(agent: .codex, name: "a", timeout: nil)).seconds == 30)
        #expect(MCPStartupTimeout(server: server(agent: .claude, name: "a", timeout: nil)).seconds == 30)
        #expect(MCPStartupTimeout(server: server(agent: .claude, name: "a", timeout: 45)).seconds == 30)
        #expect(MCPStartupTimeout(server: server(agent: .claude, name: "a", timeout: nil), environment: ["MCP_TIMEOUT": "5000"]).seconds == 5)
        // Cursor, Antigravity and the rest publish none, and Herdway may not invent one for them.
        #expect(MCPStartupTimeout(server: server(agent: .cursor, name: "a", timeout: nil)).seconds == nil)
    }
}

/// A model name in a settings file is an alias the agent resolves at run time. `opus[1m]` and
/// `claude-opus-5[1m]` are the same model, and reporting them as a difference was Herdway being wrong about a
/// name it does not own.
@Suite(.sandboxedWrites)
struct ModelAgreementTests {
    private func index(model: String) -> SessionIndex {
        var r = SessionRecord(agent: .claude, sessionId: "s1", projectPath: "/p", title: "s", firstPrompt: "",
                              startedAt: Date(), endedAt: Date(), models: [model], usage: TokenUsage(input: 10),
                              costEstimate: nil, turns: 10, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/s1", transcriptBytes: 0,
                              cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        r.effortByLevel = ["max": 5]
        var idx = SessionIndex()
        idx.sessions = [r]
        idx.coverage = [.claude: SessionCoverage()]
        return idx
    }

    private func row(settingsModel: String, recordModel: String) throws -> SwitchRecord {
        let switches = SwitchInventory.build(
            inventory: Inventory(), sessions: index(model: recordModel), bench: [:], forecasts: [:],
            claude: ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json",
                                 userSettings: ["model": settingsModel]),
            codex: CodexConfig(home: URL(fileURLWithPath: "/fixture/.codex"), configPath: "/fixture/.codex/config.toml", text: ""),
            environment: [:])
        return try #require(switches.first { $0.agent == .claude && $0.key == "model" })
    }

    @Test func anAliasThatResolvesToTheModelInTheRecordsMatches() throws {
        #expect(try row(settingsModel: "opus[1m]", recordModel: "claude-opus-5[1m]").agreement == .agrees)
        #expect(try row(settingsModel: "claude-opus-5", recordModel: "claude-opus-5").agreement == .agrees)
        #expect(try row(settingsModel: "sonnet", recordModel: "claude-sonnet-5").agreement == .agrees)
        #expect(try row(settingsModel: "opus[1m]", recordModel: "claude-opus-5[1m]").note == nil)
    }

    /// Two names Herdway cannot reconcile are shown side by side, not called a difference: it does not know
    /// the vendor's alias table, and saying "differs" would be a claim it cannot support.
    @Test func twoNamesHerdwayCannotReconcileAreShownNotJudged() throws {
        let r = try row(settingsModel: "opus[1m]", recordModel: "claude-fable-5-1")
        #expect(r.agreement == .notComparable)
        #expect(r.configured == "opus[1m]")
        #expect(r.effective?.hasPrefix("fable-5-1") == true)
        #expect(r.note?.contains("rather than calling either one wrong") == true)
    }
}
