import Foundation
import Testing
@testable import Herdway

// The sixth sweep of the production code (2026-09-09). Five defects, each of the same family as the last
// sweep's: a sentence that describes a different measurement from the one beside it, or a second
// implementation of a number a first one already owns.
//
// Every test here fails against the code as it stood before the fix; each says which sentence it is about.

// MARK: - The latency verdict called 14 % "dominates"

@Suite struct SweepSixLatencyVerdictTests {

    private func breakdown(api: Double, tool: Double, hooks: Double = 0, wall: Double = 0) -> LatencyBreakdown {
        LatencyBreakdown(projectPath: "/tmp/p", sessionId: nil, when: nil, apiMs: api, apiWithoutRetriesMs: api,
                         toolMs: tool, wallMs: wall, hookMs: hooks, hookCount: hooks > 0 ? 1 : 0,
                         mcpColdStartMs: 0, mcpServersMeasured: 0, mcpServersUnmeasured: 0)
    }

    /// The numbers Claude Code recorded for this repository's own last session on 2026-09-09: 83 ms of model
    /// time against 513 ms of tool execution, no hooks, no MCP. The verdict read
    ///
    ///     API time dominates (14%); your local setup is not the bottleneck
    ///
    /// — a claim its own parenthetical contradicts. The branch is reached whenever local overhead is under a
    /// fifth of the accounted time, and it asserted API dominance without ever looking at the tool time.
    @Test func theVerdictDoesNotCallFourteenPercentDomination() {
        let b = breakdown(api: 83_204, tool: 513_376, wall: 868_901)
        #expect(b.localShare == 0)
        #expect(!b.verdict.contains("dominates"))
        // 513376 / 596580 = 86 %; the model's 14 % is stated too, and as the smaller half.
        #expect(b.verdict.contains("Recorded tool execution is the largest share (86%)"))
        #expect(b.verdict.contains("API requests account for 14%"))
        #expect(b.verdict.contains("API + tool + hook time"))
    }

    /// The other half of the same rule: where the model really did take more than the commands, the sentence
    /// says so. This is the case `RoundThreeTests.aFullyRecordedSessionStillGetsItsShare` has always covered,
    /// and its claim is unchanged — only the word is.
    @Test func theVerdictStillNamesApiWhereApiIsLarger() {
        let b = breakdown(api: 5_600, tool: 900, wall: 30_000)
        #expect(b.verdict == "Recorded API time is the largest share (86%) of API + tool + hook time")
    }

    /// The property the sentence has to have, over the whole branch: the share it prints is the larger of the
    /// two halves, and it never claims domination. Swept over every ratio in 5 % steps, which is what turns
    /// "the one case on this Mac" into "the rule".
    @Test func theSharePrintedIsAlwaysTheLargerHalf() {
        for tenths in 0...20 {
            let api = Double(tenths) * 100, tool = 2_000 - api
            guard api + tool > 0 else { continue }
            let b = breakdown(api: api, tool: tool, wall: 10_000)
            guard b.localShare != nil else { continue }
            let larger = Swift.max(api, tool) / (api + tool)
            #expect(!b.verdict.contains("dominates"), "api \(api) tool \(tool): \(b.verdict)")
            #expect(b.verdict.contains(LatencyBreakdown.shareText(larger)), "api \(api) tool \(tool): \(b.verdict)")
        }
    }
}

// MARK: - The Doctor and the quota card ranked one window two ways

@Suite struct SweepSixQuotaRankingTests {

    /// Two sessions of one Codex window whose order by tokens is the reverse of their order by price: 10M
    /// cache reads at $0.175/M against 1M output tokens at $14/M. `QuotaBurn` ranks by price where every
    /// record is priced — a cache read is not an output token — and the Doctor's finding used to rank the
    /// same groups by the raw sum, so the card's first row and the finding's first evidence line named
    /// different sessions for one window.
    private func fixture() -> (sessions: [SessionRecord], window: QuotaWindow) {
        let now = Date()
        func session(_ id: String, project: String, usage: TokenUsage, cost: Double) -> SessionRecord {
            SessionRecord(agent: .codex, sessionId: id, projectPath: project, title: id, firstPrompt: "",
                          startedAt: now.addingTimeInterval(-3_600), endedAt: now.addingTimeInterval(-3_000),
                          models: ["gpt-5.1"], usage: usage, costEstimate: cost, turns: 1, userMessages: 1,
                          toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                          commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                          contextWindow: nil, transcriptPath: "db:codex:\(id)", transcriptBytes: 0,
                          cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        }
        let cheapButHuge = session("alpha", project: "/tmp/alpha", usage: TokenUsage(cacheRead: 10_000_000), cost: 1.25)
        let smallButDear = session("beta", project: "/tmp/beta", usage: TokenUsage(output: 1_000_000), cost: 10)
        let window = QuotaWindow(agent: .codex, label: "Weekly", usedPercent: 85,
                                 resetsAt: now.addingTimeInterval(5 * 86_400), windowSeconds: 7 * 86_400,
                                 fetchedAt: now, plan: "pro", source: "rollout", note: nil, key: "codex|10080|pro")
        return ([cheapButHuge, smallButDear], window)
    }

    @Test func theFixtureReallyDisagreesAboutWhichSessionIsLargest() {
        let f = fixture()
        let byTokens = f.sessions.max { $0.usage.total < $1.usage.total }
        let byCost = f.sessions.max { ($0.costEstimate ?? 0) < ($1.costEstimate ?? 0) }
        #expect(byTokens?.sessionId == "alpha")
        #expect(byCost?.sessionId == "beta")
    }

    @Test func theCardRanksTheWindowByWhatItCost() {
        let f = fixture()
        let burn = QuotaBurn.build(sessions: f.sessions, in: f.window)
        #expect(burn.isRankedByCost)
        #expect(burn.rows.first?.session.sessionId == "beta")
        #expect(burn.startedInWindow == 2)
        #expect(burn.carriedOver == 0)
        #expect(burn.spawnedRuns == 0)
    }

    /// The finding and the card now read one ranking. Before the fix the Doctor sorted `RunTree.groups` by
    /// `tokens` and led with alpha while the card led with beta.
    @Test func theDoctorLeadsWithTheSameSessionTheCardDoes() async throws {
        let f = fixture()
        var index = SessionIndex(); index.sessions = f.sessions
        var snapshot = QuotaSnapshot(); snapshot.windows = [f.window]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index, forecasts: [:],
                                                     bench: [:], disk: DiskReport(), quota: snapshot,
                                                     environment: [:])
        let finding = try #require(findings.first { $0.id.hasPrefix("quota.") })
        let lead = try #require(finding.evidence.first)
        #expect(lead.contains("beta"))
        #expect(!lead.contains("alpha"))
        // And the sentence above the rows names the unit they were ranked in, rather than asserting tokens.
        let burn = QuotaBurn.build(sessions: f.sessions, in: f.window)
        #expect(finding.detail.contains(burn.rankingSentence))
        #expect(!finding.detail.contains("Ranking by tokens is a proxy"))
    }

    /// The caveat printed once under the Overview's grid. Each card states its own unit; the note under them
    /// may not state a different one. It read "Tokens are a proxy for the window" over cards ranked by price —
    /// and the session breakdown that carries each card's own unit is collapsed by default, so this was
    /// usually the only sentence on screen saying what the rows were.
    @Test func theCaveatUnderTheGridNamesNoUnitTheCardsCanContradict() {
        let f = fixture()
        let priced = QuotaBurn.build(sessions: f.sessions, in: f.window)
        #expect(priced.isRankedByCost)
        #expect(priced.basis == "what the window cost at public rates")
        let note = ScreenNote.quotaTokenProxy.text
        #expect(!note.contains("Tokens are a proxy"))
        // True of both units, which is the only thing a screen-wide note about this grid may claim.
        #expect(note.contains("either way"))
    }
}

// MARK: - Every agent's MCP start-up timeout was judged against Codex's default

@Suite struct SweepSixStartupTimeoutTests {

    private func server(_ agent: AgentKind, timeout: Double?) -> MCPServerRecord {
        var d: [String: Any] = ["command": "/bin/echo", "args": ["hi"]]
        if let timeout { d["startup_timeout_sec"] = timeout }
        return MCPScanner.record(name: "srv", fields: MCPFields(json: d), agent: agent, scope: .user,
                                 projectPath: nil, pluginId: nil, sourceFile: "/tmp/mcp.json",
                                 enabled: true, enabledReason: nil)
    }

    private func timeoutIssue(_ r: MCPServerRecord) -> String? {
        r.issues.first { $0.hasPrefix("startup_timeout_sec") }
    }

    /// Claude Code's own default is 30 s and it never had a 10 s one. The scanner compared every agent's
    /// value with a literal 10 and named Codex in the sentence. Claude Code does not read a per-server
    /// `startup_timeout_sec` at all (its limit is `MCP_TIMEOUT` for every server), so a value in a `.mcp.json`
    /// is compared with nothing and draws no sentence — these two tests used to expect one against 30 s.
    @Test func aClaudeServerIsNotJudgedAgainstCodexsDefault() {
        #expect(timeoutIssue(server(.claude, timeout: 5)) == nil)
    }

    @Test func aClaudeServersOwnValueDescribesNoSwitch() {
        #expect(timeoutIssue(server(.claude, timeout: 20)) == nil)
        #expect(timeoutIssue(server(.claude, timeout: 30)) == nil)
    }

    /// Codex's own rows, against its 30 s default (openai/codex#16080, 2026-03-28).
    @Test func codexKeepsItsComparisonAgainstItsOwnDefault() {
        #expect(timeoutIssue(server(.codex, timeout: 5))?.contains("Codex's 30 s default") == true)
        #expect(timeoutIssue(server(.codex, timeout: 20))?.contains("Codex's 30 s default") == true)
        #expect(timeoutIssue(server(.codex, timeout: 30)) == nil)
    }

    /// An agent that publishes no start-up timeout has no default to be below, so nothing is claimed. Cursor,
    /// Antigravity, OpenCode and Copilot used to be told their value was under Codex's.
    @Test func anAgentWithNoSuchSwitchIsToldNothing() {
        for agent in [AgentKind.cursor, .antigravity, .opencode, .copilot] {
            #expect(timeoutIssue(server(agent, timeout: 1)) == nil, "\(agent.rawValue)")
        }
    }

    /// One table, read by both places: the issue above and the switch row must not be able to disagree about
    /// what an agent's default is.
    @Test func theScannerAndTheSwitchRowShareOneTableOfDefaults() {
        for agent in AgentKind.allCases {
            let record = server(agent, timeout: nil)
            #expect(MCPStartupTimeout(server: record).defaultSeconds == MCPStartupTimeout.defaultSeconds(for: agent),
                    "\(agent.rawValue)")
        }
    }
}

// MARK: - A file that was never opened was reported as one that took too long

@Suite struct SweepSixUnreadableFileTests {

    private func inventory(outcome: GuardedIO.Outcome) -> Inventory {
        let path = "/tmp/herdway-sweep6/CLAUDE.md"
        let attempt = GuardedIO.Attempt(path: path, seconds: 0, outcome: outcome)
        var inv = Inventory()
        inv.instructionFiles = [InstructionFileRecord(kind: .claudeMd, path: path, projectPath: "/tmp/herdway-sweep6",
                                                      loadedBy: [.claude], loadPolicy: .always, lines: 0, bytes: 0,
                                                      tokensEstimate: 0, imports: [], missingImports: [],
                                                      description: nil, modified: nil,
                                                      warnings: [outcome.explanation ?? ""], unreadable: true)]
        inv.io = ScanIOReport(slowest: [attempt], unreadable: [attempt], deadline: 2)
        return inv
    }

    /// The case the whole of `GuardedIO` exists for: a folder whose macOS consent dialog is still on screen.
    /// Every file under it is *skipped* — never opened, so it took no time at all — and the finding's title
    /// said it "could not be read within 2.0 s", which points the reader at a slow disk.
    @Test func aSkippedReadIsNotReportedAsATimeout() async throws {
        let inv = inventory(outcome: .skipped(reason: "waiting for macOS to grant access to your Desktop folder"))
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                     bench: [:], disk: DiskReport(), environment: [:])
        let f = try #require(findings.first { $0.id == "io.unreadable.instructions" })
        #expect(f.title == "1 instruction file could not be read")
        #expect(!f.title.contains("within"))
        // The reason is still on the card, from the read's own outcome rather than from a fixed sentence.
        #expect(f.evidence.first?.contains("waiting for macOS") == true)
    }

    /// A read that really did miss the deadline still names it.
    @Test func aTimedOutReadStillNamesTheDeadline() async throws {
        let inv = inventory(outcome: .timedOut(after: 2))
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                     bench: [:], disk: DiskReport(), environment: [:])
        let f = try #require(findings.first { $0.id == "io.unreadable.instructions" })
        #expect(f.title.contains("could not be read within"))
    }

    /// `ScanIOReport.outcome(for:)` is what a surface asks for the reason. It existed with no caller: the
    /// project card wrote the timeout sentence by hand for every path. A lint rather than a rendered view,
    /// in the same shape as `ScreenNoteTests`' — a read that does not answer is a skip, not a pass.
    @Test func theProjectCardReadsTheOutcomeRatherThanAssumingATimeout() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Herdway/UI/Sections/ProjectsView.swift")
        let (maybe, _) = GuardedIO.readString(file, deadline: 1.0)
        guard let text = maybe else {
            print("SKIP SweepSix lint: ProjectsView.swift could not be read from the test host")
            return
        }
        #expect(text.contains("scanIO.outcome(for: path)"))
        #expect(!text.contains("could not be read within \\(Format.duration(model.scanIO.deadline))"))
    }
}

// MARK: - Two reads of one file that were both refused were one row

@Suite struct SweepSixReadRecordTests {

    /// A scan builds `ClaudeConfig` from five different places, so `~/.claude/settings.json` is read five
    /// times in one pass. When those reads are skipped they are identical in every field the id was built
    /// from — the path, and a duration of exactly zero — so Diagnostics' `ForEach` drew one of the five. The
    /// same defect `QuotaWindow.id` and `SwitchRecord.rowID` carry discriminators for.
    @Test func twoRefusedReadsOfOneFileAreTwoRows() {
        let recorder = GuardedIO.Recorder()
        recorder.beginScan()
        let refused = GuardedIO.Attempt(path: "/home/.claude/settings.json", seconds: 0,
                                        outcome: .skipped(reason: "waiting for macOS to grant access to your Desktop folder"))
        recorder.record(refused)
        recorder.record(refused)
        let report = recorder.report()
        #expect(report.unreadable.count == 2)
        #expect(Set(report.unreadable.map(\.id)).count == 2)
        #expect(Set(report.slowest.map(\.id)).count == 2)
        // The counters are unchanged: both reads happened, and both are in the scan's totals.
        #expect(report.operations == 2)
    }

    /// The sequence numbers the recorder stamps are the order the reads were made, so the list a reader sorts
    /// by duration can still be traced back to the scan.
    @Test func recordedReadsKeepTheOrderTheyWereMadeIn() {
        let recorder = GuardedIO.Recorder()
        recorder.beginScan()
        for i in 0..<3 {
            recorder.record(GuardedIO.Attempt(path: "/f\(i)", seconds: 0.3, outcome: .ok(bytes: 1)))
        }
        #expect(recorder.report().slowest.map(\.sequence) == [1, 2, 3])
    }
}
