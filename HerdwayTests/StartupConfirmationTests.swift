import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// T75 · Confirmed by your next session: a change to what an agent loads at startup is followed by the first
// session that starts after it, set beside what that project's sessions started with before. Two measured
// numbers, no cause.

private let applied = Date(timeIntervalSince1970: 1_790_000_000)
private func hours(_ h: Double) -> Date { applied.addingTimeInterval(h * 3600) }

private func session(_ id: String, project: String = "/code/atlas-web", at: Date, firstTurn: Int?,
                     agent: AgentKind = .claude, subagent: Bool = false) -> SessionRecord {
    SessionRecord(agent: agent, sessionId: id, projectPath: project, title: id, firstPrompt: "",
                  startedAt: at, endedAt: at.addingTimeInterval(600), models: [], usage: TokenUsage(),
                  costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                  skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                  firstTurnContextTokens: firstTurn, lastContextTokens: nil, contextWindow: nil,
                  transcriptPath: "/t/\(id).jsonl", transcriptBytes: 1, cliVersion: nil, gitBranch: nil,
                  isSubagent: subagent, source: nil, resumeCommand: nil)
}

/// Twelve sessions before the change, starting between 32.8K and 33.8K: median 33.3K, a middle half 500 wide.
private func before(project: String = "/code/atlas-web", agent: AgentKind = .claude) -> [SessionRecord] {
    (0..<12).map { i in session("b\(i)-\(project)", project: project, at: hours(-Double(12 - i)), firstTurn: 32_800 + (i % 6) * 200, agent: agent) }
}

private let projectFix = FixKind.claudeMCPDisabled(settingsFile: "/code/atlas-web/.claude/settings.local.json",
                                                   key: "disabledMcpjsonServers", name: "terraform", disabled: true)

@Suite struct StartupScopeTests {
    @Test func theFileAChangeWritesSaysWhereItApplies() {
        let home = "/Users/ana"
        #expect(StartupWatch.scope(for: projectFix, home: home)?.agent == .claude)
        #expect(StartupWatch.scope(for: projectFix, home: home)?.projectPath == "/code/atlas-web")
        let budget = FixKind.claudeSetting(file: "/Users/ana/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        #expect(StartupWatch.scope(for: budget, home: home).map { $0.projectPath == nil && $0.agent == .claude } == true)
        let local = FixKind.claudeSetting(file: "/code/x/.claude/settings.local.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        #expect(StartupWatch.scope(for: local, home: home)?.projectPath == "/code/x")
        // Retention changes what is kept, not what loads.
        #expect(StartupWatch.scope(for: .claudeSetting(file: "/Users/ana/.claude/settings.json", key: "cleanupPeriodDays", jsonValue: "90"), home: home) == nil)
        #expect(StartupWatch.scope(for: .codexMCPEnabled(name: "t", enabled: false), home: home).map { $0.agent == .codex && $0.projectPath == nil } == true)
        #expect(StartupWatch.scope(for: .codexSetKey(table: "skills", key: "max_context_tokens", literal: "6000"), home: home)?.agent == .codex)
        #expect(StartupWatch.scope(for: .codexSetKey(table: "history", key: "persistence", literal: "\"none\""), home: home) == nil)
        #expect(StartupWatch.scope(for: .writeFile(path: "/code/y/CLAUDE.md", contents: "@AGENTS.md\n"), home: home)?.projectPath == "/code/y")
        #expect(StartupWatch.scope(for: .trash(path: "/x"), home: home) == nil)
        #expect(StartupWatch.scope(for: .copyCommand(command: "/mcp disable x"), home: home) == nil)
    }

    @Test func theBaselineIsTheForecastersWindow() throws {
        let sessions = before() + [session("child", at: hours(-1), firstTurn: 1_000, subagent: true),
                                   session("old", at: hours(-48), firstTurn: 90_000),
                                   session("unmeasured", at: hours(-2), firstTurn: nil)]
        let watch = try #require(StartupWatch.build(for: projectFix, sessions: sessions, at: applied, home: "/Users/ana"))
        let baseline = try #require(watch.baselines.first)
        // The last twelve measured top-level sessions: the child, the unmeasured one and the oldest fall out.
        #expect(baseline.count == 12)
        #expect(baseline.median == 33_300)
        #expect(baseline.middleHalf == 33_000...33_600)
        #expect(baseline.spread == 600)
    }

    /// A user-scope change follows each recently used project against that project's own sessions.
    @Test func aUserScopeChangeFollowsEveryRecentProject() throws {
        let budget = FixKind.claudeSetting(file: "/Users/ana/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        let watch = try #require(StartupWatch.build(for: budget, sessions: before() + before(project: "/code/ledger"),
                                                    at: applied, home: "/Users/ana"))
        #expect(watch.projectPath == nil)
        #expect(Set(watch.baselines.map(\.projectPath)) == ["/code/atlas-web", "/code/ledger"])
    }
}

@Suite struct StartupConfirmationRuleTests {
    private func watch(_ sessions: [SessionRecord] = before()) -> StartupWatch {
        StartupWatch.build(for: projectFix, sessions: sessions, at: applied, home: "/Users/ana")!
    }

    @Test func lowerHigherAndLevel() throws {
        let lower = try #require(StartupConfirmation.find(watch(), appliedAt: applied, undoneAt: nil,
                                                          sessions: before() + [session("n", at: hours(2), firstTurn: 29_400)]))
        #expect(lower.change == -3_900)
        #expect(lower.changeLabel == "3.9K lighter")
        #expect(lower.isBeyondSpread)
        #expect(lower.sentence == "Next Claude Code session in atlas-web started at 29.4K tokens (before: median 33.3K over 12 sessions)")

        let higher = try #require(StartupConfirmation.find(watch(), appliedAt: applied, undoneAt: nil,
                                                           sessions: before() + [session("n", at: hours(2), firstTurn: 35_400)]))
        #expect(higher.changeLabel == "2.1K heavier")
        #expect(!higher.isBeyondSpread)

        let level = try #require(StartupConfirmation.find(watch(), appliedAt: applied, undoneAt: nil,
                                                          sessions: before() + [session("n", at: hours(2), firstTurn: 33_350)]))
        #expect(level.changeLabel == "level with before")
        #expect(!level.isBeyondSpread)
    }

    /// A drop inside the spread the project already had is a session like the others, not a change worth marking.
    @Test func aDropInsideTheUsualSpreadIsNotCelebrated() throws {
        let small = try #require(StartupConfirmation.find(watch(), appliedAt: applied, undoneAt: nil,
                                                          sessions: before() + [session("n", at: hours(2), firstTurn: 32_900)]))
        #expect(small.changeLabel == "400 lighter")
        #expect(!small.isBeyondSpread)
    }

    @Test func fewerThanThreeSessionsBeforeShowsNoComparison() throws {
        let two = Array(before().suffix(2))
        let c = try #require(StartupConfirmation.find(watch(two), appliedAt: applied, undoneAt: nil,
                                                      sessions: two + [session("n", at: hours(2), firstTurn: 20_000)]))
        #expect(!c.isComparable)
        #expect(c.change == nil && c.changeLabel == nil && !c.isBeyondSpread)
        #expect(c.sentence == "Next Claude Code session in atlas-web started at 20.0K tokens")
        #expect(c.explanation.contains("nothing to compare it with"))
    }

    @Test func onlyASessionInScopeThatStartedAfterTheChangeCounts() {
        let w = watch()
        // Another project, another agent, a spawned run, and a session that began before the change and ran past it.
        let elsewhere = [session("p", project: "/code/ledger", at: hours(1), firstTurn: 10_000),
                         session("a", at: hours(1), firstTurn: 10_000, agent: .codex),
                         session("c", at: hours(1), firstTurn: 10_000, subagent: true),
                         session("straddle", at: hours(-0.1), firstTurn: 10_000)]
        #expect(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil, sessions: before() + elsewhere) == nil)
        #expect(StartupFollowUp.make(w, appliedAt: applied, undoneAt: nil, sessions: before() + elsewhere)?.waitingSentence
                == "Measured when your next Claude Code session in atlas-web starts")
        // The earliest one in scope is the one named.
        let two = [session("second", at: hours(3), firstTurn: 31_000), session("first", at: hours(2), firstTurn: 30_000)]
        #expect(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil, sessions: before() + two)?.tokens == 30_000)
    }

    /// Undone before any session: nothing ran with the change, so there is nothing to confirm or to wait for.
    @Test func aChangeUndoneBeforeTheNextSessionIsNotConfirmed() {
        let w = watch()
        let after = [session("n", at: hours(2), firstTurn: 29_000)]
        #expect(StartupConfirmation.find(w, appliedAt: applied, undoneAt: hours(1), sessions: before() + after) == nil)
        #expect(StartupFollowUp.make(w, appliedAt: applied, undoneAt: hours(1), sessions: before() + after) == nil)
        // A session that ran with the change before it was undone still counts.
        #expect(StartupFollowUp.make(w, appliedAt: applied, undoneAt: hours(3), sessions: before() + after)?.confirmation?.tokens == 29_000)
    }

    @Test func aUserScopeChangeIsConfirmedAgainstTheSessionsOwnProject() throws {
        let budget = FixKind.claudeSetting(file: "/Users/ana/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        let history = before() + before(project: "/code/ledger").map { var s = $0; s.firstTurnContextTokens = (s.firstTurnContextTokens ?? 0) + 10_000; return s }
        let w = try #require(StartupWatch.build(for: budget, sessions: history, at: applied, home: "/Users/ana"))
        let c = try #require(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil,
                                                      sessions: history + [session("n", project: "/code/ledger", at: hours(1), firstTurn: 44_000)]))
        #expect(c.projectPath == "/code/ledger")
        #expect(c.baseline.median == 43_300)
        #expect(c.changeLabel == "700 heavier")
        // A first session in a project with nothing to compare with is still the next session, shown without a
        // comparison — "waiting for the next session" after one has started would be false.
        let elsewhere = try #require(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil,
                                                             sessions: history + [session("n", project: "/code/new", at: hours(1), firstTurn: 1_000)]))
        #expect(elsewhere.projectPath == "/code/new" && !elsewhere.isComparable)
    }

    /// Once found, the first session is kept: the index forgets transcripts as they age (Claude Code's 30-day cleanup),
    /// and a later session must never be named "next" in its place (review, 2026-10-02).
    @Test func theFirstSessionFoundIsKept() throws {
        var w = watch()
        let first = try #require(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil,
                                                          sessions: before() + [session("next", at: hours(2), firstTurn: 29_400)]))
        w.confirmed = first
        let monthLater = session("later", at: hours(24 * 29), firstTurn: 36_000)
        #expect(StartupFollowUp.make(w, appliedAt: applied, undoneAt: nil, sessions: [monthLater])?.confirmation?.tokens == 29_400)
        #expect(StartupFollowUp.make(w, appliedAt: applied, undoneAt: nil, sessions: [])?.confirmation?.sessionID == first.sessionID)
        // It survives the ledger.
        let again = try JSONDecoder().decode(StartupWatch.self, from: JSONEncoder().encode(w))
        #expect(again.confirmed == first)
    }

    /// A session already open when the change was made started with what was there before, even though its transcript
    /// — which begins at the first prompt — is dated after the change.
    @Test func aSessionAlreadyRunningAtTheChangeIsNotTheNextOne() throws {
        let w = try #require(StartupWatch.build(for: projectFix, sessions: before(), at: applied, home: "/Users/ana",
                                                running: ["open"]))
        let sessions = before() + [session("open", at: hours(1), firstTurn: 33_000), session("fresh", at: hours(2), firstTurn: 29_000)]
        #expect(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil, sessions: sessions)?.tokens == 29_000)
        #expect(w.runningAtChange == ["open"])
    }

    /// A new user's change in the agent's home: no project has three sessions to compare with, so the first session
    /// anywhere is the follow-up, shown without a comparison — never a card that waits for ever.
    @Test func aUserScopeChangeWithNothingToCompareTakesTheFirstSession() throws {
        let budget = FixKind.claudeSetting(file: "/Users/ana/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        let few = [session("one", at: hours(-3), firstTurn: 30_000)]
        let w = try #require(StartupWatch.build(for: budget, sessions: few, at: applied, home: "/Users/ana"))
        let c = try #require(StartupConfirmation.find(w, appliedAt: applied, undoneAt: nil,
                                                      sessions: few + [session("n", project: "/code/new", at: hours(1), firstTurn: 28_000)]))
        #expect(c.projectPath == "/code/new" && !c.isComparable && c.changeLabel == nil)
        let none = try #require(StartupWatch.build(for: budget, sessions: [], at: applied, home: "/Users/ana"))
        #expect(StartupFollowUp.make(none, appliedAt: applied, undoneAt: nil,
                                     sessions: [session("n", at: hours(1), firstTurn: 28_000)])?.confirmation?.tokens == 28_000)
    }

    @Test func theWordsNameNoCause() throws {
        let c = try #require(StartupConfirmation.find(watch(), appliedAt: applied, undoneAt: nil,
                                                      sessions: before() + [session("n", at: hours(2), firstTurn: 29_400)]))
        let waiting = StartupFollowUp.waiting(agent: .codex, projectPath: nil).waitingSentence ?? ""
        for text in [c.sentence, c.changeLabel ?? "", c.explanation, waiting] {
            for banned in ["because", "caused", "due to", " will ", "!", "thanks to"] {
                #expect(!text.lowercased().contains(banned), "\(banned) in: \(text)")
            }
        }
        #expect(waiting == "Measured when your next Codex session starts")
    }

    /// A ledger written before the follow-up existed still decodes, with nothing to follow.
    @Test func anOlderLedgerRowDecodes() throws {
        let row = #"{"id":"r","appliedAt":0,"fixID":"f","fixLabel":"Disable","writes":[],"metrics":[],"before":[],"after":[]}"#
        let record = try JSONDecoder().decode(FixRecord.self, from: Data(row.utf8))
        #expect(record.startup == nil)
        var withWatch = record
        withWatch.startup = watch()
        let again = try JSONDecoder().decode(FixRecord.self, from: JSONEncoder().encode(withWatch))
        #expect(again.startup == withWatch.startup)
    }
}

/// The model announces a confirmation the once it arrives, and marks only one that started lighter than its project's
/// usual spread — never again at the next launch.
@MainActor
@Suite(.sandboxedWrites)
struct StartupConfirmationModelTests {
    private func model(records: [FixRecord]) async -> AppModel {
        let folder = TestSandbox.tempDirectory("t75-\(UUID().uuidString)")
        let ledger = FixLedger(file: folder.appending(path: "fix-ledger.json"))
        for r in records { _ = await ledger.append(r) }
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("t75"))!
        defaults.set((try? JSONEncoder().encode(Preferences.Stored())) ?? Data(), forKey: "herdway.preferences.v1")
        let model = AppModel(ledger: ledger, preferences: Preferences(defaults: defaults),
                             reviews: FindingReviewStore(file: folder.appending(path: "reviews.json")))
        await model.loadLedgerForTesting()
        return model
    }

    private func record(_ id: String, finding: String? = "mcp.unused.terraform") -> FixRecord {
        FixRecord(id: id, appliedAt: applied, fixID: "f", fixLabel: "Disable in this project", fixKind: projectFix,
                  findingID: finding, findingTitle: finding.map { _ in "MCP server not called in the indexed sessions: terraform" }, agent: .claude,
                  writes: [FileWrite(path: "/code/atlas-web/.claude/settings.local.json", change: .replaced)],
                  metrics: [], before: [], after: [],
                  startup: StartupWatch.build(for: projectFix, sessions: before(), at: applied, home: "/Users/ana"))
    }

    private func index(_ sessions: [SessionRecord]) -> SessionIndex {
        var idx = SessionIndex()
        idx.sessions = sessions
        idx.indexedAt = hours(10)
        return idx
    }

    @Test func aConfirmationThatArrivesIsMarkedOnce() async throws {
        let m = await model(records: [record("r")])
        m.sessions = index(before())
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.startup?.waitingSentence != nil)
        #expect(m.confirmationMoments.isEmpty)
        m.sessions = index(before() + [session("n", at: hours(2), firstTurn: 29_400)])
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.startup?.confirmation?.tokens == 29_400)
        #expect(m.confirmationMoments == ["r": 1])
        await m.rebuildOutcomes()
        #expect(m.confirmationMoments == ["r": 1], "a confirmation already seen is not marked again")
        // Kept on the record, so it outlives the transcript it came from.
        #expect(m.fixRecords.first?.startup?.confirmed?.tokens == 29_400)
        m.sessions = index([])
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.startup?.confirmation?.tokens == 29_400)
    }

    /// A switch flipped in Inventory has no finding card to show its follow-up on, so it is not announced.
    @Test func aChangeWithNoCardIsNotAnnounced() async {
        let m = await model(records: [record("quiet", finding: nil)])
        m.sessions = index(before())
        await m.rebuildOutcomes()
        m.sessions = index(before() + [session("n", at: hours(2), firstTurn: 29_400)])
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.startup?.confirmation != nil)
        #expect(m.confirmationMoments.isEmpty)
    }

    /// What was already confirmed when the app launched is learnt, not announced.
    @Test func aConfirmationKnownAtLaunchIsNotMarked() async {
        let m = await model(records: [record("r")])
        m.sessions = index(before() + [session("n", at: hours(2), firstTurn: 29_400)])
        await m.rebuildOutcomes()
        #expect(m.outcomes.first?.startup?.confirmation != nil)
        #expect(m.confirmationMoments.isEmpty)
    }

    /// Before any index has loaded nothing is learnt, so the first real pass is still the launch pass.
    @Test func aPassBeforeTheIndexLearnsNothing() async {
        let m = await model(records: [record("r")])
        await m.rebuildOutcomes()
        m.sessions = index(before() + [session("n", at: hours(2), firstTurn: 29_400)])
        await m.rebuildOutcomes()
        #expect(m.confirmationMoments.isEmpty)
    }
}

/// The follow-up as it reads on the card under "Just fixed": confirmed lighter, and still waiting.
@MainActor
@Suite struct StartupFollowUpRenderTests {
    @Test func theOutcomeStripCarriesTheFollowUp() throws {
        let model = designModel()
        let watch = try #require(StartupWatch.build(for: projectFix, sessions: before(), at: applied, home: "/Users/ana"))
        let confirmed = try #require(StartupFollowUp.make(watch, appliedAt: applied, undoneAt: nil,
                                                          sessions: before() + [session("n", at: hours(2), firstTurn: 29_400)]))
        let waiting = try #require(StartupFollowUp.make(watch, appliedAt: applied, undoneAt: nil, sessions: before()))
        for (followUp, name) in [(confirmed, "confirmed"), (waiting, "waiting")] {
            let outcome = FixOutcome(id: name, recordID: name, findingID: "mcp.unused.x", findingTitle: "MCP server not called in the indexed sessions: terraform",
                                     fixLabel: "Disable in this project", appliedAt: applied, lines: [], note: nil,
                                     undo: .available, check: .complete, startup: followUp)
            for scheme in [ColorScheme.light, .dark] {
                try renderForReview(FixOutcomeStrip(outcome: outcome, showTitle: true).environmentObject(model)
                                        .frame(width: 560).padding(16).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                    size: NSSize(width: 592, height: 170),
                                    name: "t75-strip-\(name)-\(scheme == .dark ? "dark" : "light")")
            }
        }
    }
}

// MARK: - Hunt, 2026-10-04

@Suite struct StartupBaselineOutsideTheFollowedProjectsTests {
    /// A change in the agent's home keeps baselines for the 20 most recently used projects. The next session in a
    /// 21st project was shown with an empty baseline: "Fewer than 3 sessions in this project recorded a start
    /// before the change" of a project with twelve. Its baseline is now taken from its own sessions before the change.
    @Test func aProjectBeyondTheFollowedOnesIsStillComparedWithItsOwnSessions() throws {
        let budget = FixKind.claudeSetting(file: "/Users/ana/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        // proj0 is the least recently used: each later project's sessions are shifted an hour nearer the change.
        let history = (0..<21).flatMap { p in
            before(project: "/code/proj\(p)").map { s -> SessionRecord in
                var s = s
                s.startedAt = s.startedAt?.addingTimeInterval(Double(p - 30) * 3_600)
                return s
            }
        }
        let watch = try #require(StartupWatch.build(for: budget, sessions: history, at: applied, home: "/Users/ana"))
        #expect(watch.baselines.count == StartupWatch.userScopeProjects)
        #expect(!watch.baselines.contains { $0.projectPath == "/code/proj0" })

        let next = session("n", project: "/code/proj0", at: hours(2), firstTurn: 29_400)
        let found = try #require(StartupConfirmation.find(watch, appliedAt: applied, undoneAt: nil, sessions: history + [next]))
        #expect(found.projectPath == "/code/proj0")
        #expect(found.baseline.count == 12)
        #expect(found.isComparable)
        #expect(found.changeLabel == "3.9K lighter")
        #expect(found.sentence == "Next Claude Code session in proj0 started at 29.4K tokens (before: median 33.3K over 12 sessions)")
        #expect(!found.explanation.contains("Fewer than"))
    }

    /// A project that really had nothing before the change still says so, and a session after the change is never
    /// taken into the baseline it is compared with.
    @Test func theTakenBaselineHoldsOnlySessionsBeforeTheChange() throws {
        let budget = FixKind.claudeSetting(file: "/Users/ana/.claude/settings.json", key: "skillListingBudgetFraction", jsonValue: "0.04")
        let watch = try #require(StartupWatch.build(for: budget, sessions: before(), at: applied, home: "/Users/ana"))
        let sessions = before() + [session("n1", project: "/code/new", at: hours(1), firstTurn: 20_000),
                                   session("n2", project: "/code/new", at: hours(2), firstTurn: 20_000),
                                   session("n3", project: "/code/new", at: hours(3), firstTurn: 20_000)]
        let found = try #require(StartupConfirmation.find(watch, appliedAt: applied, undoneAt: nil, sessions: sessions))
        #expect(found.startedAt == hours(1), "the first session after the change")
        #expect(found.baseline.count == 0)
        #expect(!found.isComparable)
        #expect(found.explanation.contains("Fewer than 3 sessions"))
    }
}

@Suite(.sandboxedWrites)
struct ResumeCommandQuotesTheSessionIDTests {
    /// The session id is read from inside the transcript; pasted unquoted, `abc; touch x` ran its second command.
    @Test func aHostileSessionIDIsQuotedAndARealOneIsNot() throws {
        let dir = TestSandbox.tempDirectory("resume-quote")
        func parsed(_ id: String) throws -> String? {
            let f = dir.appending(path: "\(UUID().uuidString).jsonl")
            let line = #"{"type":"assistant","sessionId":"\#(id)","cwd":"/tmp/p","timestamp":"2026-09-01T10:00:00.000Z","requestId":"r1","message":{"model":"claude-opus-5","usage":{"input_tokens":10,"output_tokens":5},"content":[{"type":"text","text":"hi"}]}}"#
            try line.write(to: f, atomically: true, encoding: .utf8)
            return try #require(ClaudeTranscripts.parse(f)).resumeCommand
        }
        #expect(try parsed("abc; touch /tmp/pwned") == "claude --resume 'abc; touch /tmp/pwned'")
        #expect(try parsed("6f1c2d3e-0000-4000-8000-0123456789ab") == "claude --resume 6f1c2d3e-0000-4000-8000-0123456789ab")
    }
}
