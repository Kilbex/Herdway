import Testing
import Foundation
@testable import Herdway

@Suite struct OverviewEvidenceTests {
    private func forecast(_ agent: AgentKind, _ project: String, measured: [Int], window: Int = 200_000) -> ContextForecast {
        ContextForecast(agent: agent, projectPath: project, items: [], contextWindow: window,
                        measuredFirstTurn: measured, culledSkills: [], truncatedSkillDescriptions: [],
                        skillListingChars: 0, skillListingBudgetChars: 0)
    }

    private func tally(_ topLevel: Int) -> AgentSessionTally {
        var t = AgentSessionTally()
        t.topLevel = topLevel
        t.records = topLevel
        return t
    }

    @Test func aCodexOnlyMacGetsItsOwnMeasuredStartup() throws {
        let codex = forecast(.codex, "/work/a", measured: [20_000, 24_000])
        let unmeasuredClaude = forecast(.claude, "/work/a", measured: [])
        let lead = try #require(OverviewStartup.select(forecasts: [codex.key: codex, unmeasuredClaude.key: unmeasuredClaude],
                                                       tallies: [.codex: tally(5)]))
        #expect(lead.agent == .codex)
        #expect(lead.measuredMedian == 22_000)
        #expect(lead.projects == 1)
        #expect(lead.claudeSplit == nil)

        let sentence = try #require(OverviewVerdict.build(latency: [], startupMedian: lead.measuredMedian,
                                                           startupSplit: lead.claudeSplit, contextWindow: 0,
                                                           totals: ComparableTotals(), commonDays: 30,
                                                           quota: QuotaSnapshot(), spender: nil,
                                                           startupAgent: lead.agent, startupProjects: lead.projects).sentence(.tokens))
        #expect(sentence.headline.contains("Codex") && sentence.headline.contains("22.0K"))
        #expect(sentence.text.contains("Codex") && sentence.text.contains("first model request"))
        #expect(!sentence.headline.contains("Claude") && !sentence.text.contains("Claude"))
        #expect(sentence.working.contains("does not claim an exact vendor/setup split"))
    }

    @Test func activityThenProjectCountThenNameSelectTheLead() throws {
        let claude = forecast(.claude, "/work/a", measured: [32_000])
        let codexA = forecast(.codex, "/work/a", measured: [24_000])
        let codexB = forecast(.codex, "/work/b", measured: [28_000])
        let forecasts = [claude.key: claude, codexA.key: codexA, codexB.key: codexB]
        #expect(OverviewStartup.select(forecasts: forecasts, tallies: [.claude: tally(10), .codex: tally(9)])?.agent == .claude)
        #expect(OverviewStartup.select(forecasts: forecasts, tallies: [.claude: tally(10), .codex: tally(10)])?.agent == .codex)
        #expect(OverviewStartup.select(forecasts: [claude.key: claude, codexA.key: codexA],
                                      tallies: [.claude: tally(10), .codex: tally(10)])?.agent == .claude)
        #expect(OverviewStartup.select(forecasts: [claude.key: forecast(.claude, "/work/a", measured: []),
                                                    codexA.key: forecast(.codex, "/work/a", measured: [])], tallies: [:])?.agent == nil)
    }

    @Test func aMixedContextWindowDoesNotYieldAFakeShare() throws {
        let a = forecast(.codex, "/work/a", measured: [20_000], window: 200_000)
        let b = forecast(.codex, "/work/b", measured: [30_000], window: 400_000)
        let lead = try #require(OverviewStartup.select(forecasts: [a.key: a, b.key: b], tallies: [.codex: tally(2)]))
        #expect(lead.measuredMedian == 25_000)
        #expect(lead.contextWindow == nil)
    }

    @Test func incompleteSourcesAreNamedButHealthySourcesAreQuiet() throws {
        var healthy = SessionCoverage()
        healthy.filesIndexed = 4
        #expect(OverviewSourceHealth.make([.claude: healthy]) == nil)

        var claude = SessionCoverage()
        claude.sourceListingIncomplete = true
        claude.note = "Some transcript folders could not be listed."
        var codex = SessionCoverage()
        codex.storeUnreadable = true
        codex.note = "The database could not be read."
        let health = try #require(OverviewSourceHealth.make([.codex: codex, .claude: claude]))
        #expect(health.agents == [.claude, .codex])
        #expect(health.title.contains("Claude Code and Codex"))
        #expect(health.detail.contains("token, API-rate cost and project totals"))
        #expect(health.detail.contains("may include retained records or miss new ones"))
        #expect(health.detail.contains("Quota percentages come from a separate cache"))
        #expect(health.reasons.count == 2)

        var antigravity = SessionCoverage()
        antigravity.sourceReadIncomplete = true
        #expect(OverviewSourceHealth.make([.antigravity: antigravity])?.agents == [.antigravity])

        var opencode = SessionCoverage()
        opencode.storeWindowMismatch = true
        #expect(OverviewSourceHealth.make([.opencode: opencode])?.agents == [.opencode])
    }

    @Test func cacheReadsWithoutAFirstTurnDoNotClaimStartupWasMeasured() throws {
        var totals = ComparableTotals()
        totals.usage = TokenUsage(input: 100, output: 20, cacheRead: 500)
        let sentence = try #require(OverviewVerdict.build(latency: [], startupMedian: nil,
                                                           startupSplit: nil, contextWindow: 0,
                                                           totals: totals, commonDays: 30,
                                                           quota: QuotaSnapshot(), spender: nil).sentence(.tokens))
        #expect(!sentence.working.contains("Startup is the median"))
        #expect(!sentence.working.contains("The two numbers"))
    }

    @Test func theFirstStepFitsWhatHerdwayCanRead() {
        #expect(OverviewEmptyCopy.action(installed: [.cursor], hasInventory: true).destination == .inventory)
        #expect(OverviewEmptyCopy.action(installed: [.codex], hasInventory: false).destination == .agents)
        #expect(OverviewEmptyCopy.action(installed: [], hasInventory: false).destination == .agents)
    }

    @MainActor
    @Test func aCursorHomeDoesNotInheritQuotaLinksFromPathOnlyCLIs() {
        let model = AppModel()
        model.lastRefresh = Date()
        model.noteLandedForTesting(.quota)
        model.noteLandedForTesting(.inventory)
        model.inventory.agents = [
            AgentStatus(kind: .claude, homeExists: false, cliPath: "/usr/local/bin/claude", version: nil,
                        homePath: "/fixture/.claude", dataSizeBytes: 0, lastActivity: nil),
            AgentStatus(kind: .codex, homeExists: false, cliPath: "/usr/local/bin/codex", version: nil,
                        homePath: "/fixture/.codex", dataSizeBytes: 0, lastActivity: nil),
            AgentStatus(kind: .cursor, homeExists: true, cliPath: nil, version: nil,
                        homePath: "/fixture/.cursor", dataSizeBytes: 100, lastActivity: nil),
        ]
        #expect(model.emptyQuotaCopy.title == "Quota unavailable for Cursor")
        #expect(model.emptyQuotaCopy.usageAgents.isEmpty)
        #expect(OverviewEmptyCopy.verdict(installed: model.inventory.agents.filter(\.homeExists).map(\.kind))
            .hasPrefix("No local Cursor conversations indexed yet."))
    }
}
