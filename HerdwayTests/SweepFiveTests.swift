import Testing
import Foundation
@testable import Herdway

/// Bug sweep 5 (2026-09-09). Four defects found by reading the shipped round-5 code, each one a place where two
/// surfaces described the same measurement differently or a sentence claimed more than its own number supports.
///
/// Nothing here reads the user's home or the agents' folders: every fixture is built in memory.

// MARK: - (1) The quota window's share had two denominators

/// `AppModel.sessions(in:)` ranks the sessions inside a quota window by what they cost at public rates whenever
/// every record can be priced. The Overview's card divided each row by the same cost total; the verdict sentence
/// took the same first row and divided its *tokens* by the token total. So one row carried two percentages, and
/// the row named as the largest was not the largest by the number printed beside it.
@Suite(.sandboxedWrites)
@MainActor
struct QuotaBurnShareTests {

    private let now = Date(timeIntervalSince1970: 1_788_000_000)

    /// A five-hour window still in force, so `windowStart` exists and the sessions below fall inside it.
    private func fiveHourWindow(percent: Double = 90) -> QuotaWindow {
        QuotaWindow(agent: .claude, label: "5-hour", usedPercent: percent,
                    resetsAt: now.addingTimeInterval(3600), windowSeconds: 5 * 3600,
                    fetchedAt: now.addingTimeInterval(-60), plan: nil, source: "~/.claude.json", note: nil,
                    key: "session", isActive: true)
    }

    /// One priced session inside the window. `cost` is what `QuotaBurnRow` sums, `usage` what `tokens` sums, and
    /// the two are set independently on purpose: that is exactly the case where the denominator matters.
    private func session(_ id: String, project: String, cacheRead: Int = 0, output: Int = 0, cost: Double) -> SessionRecord {
        SessionRecord(agent: .claude, sessionId: id, projectPath: project, title: id, firstPrompt: "",
                      startedAt: now.addingTimeInterval(-7200), endedAt: now.addingTimeInterval(-3600),
                      models: ["claude-opus-5"],
                      usage: TokenUsage(input: 0, output: output, cacheRead: cacheRead),
                      costEstimate: cost, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                      skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                      lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id).jsonl",
                      transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil,
                      resumeCommand: nil)
    }

    /// Expensive but small, and cheap but large: cost ranks one first, tokens the other.
    private func model(_ window: QuotaWindow) -> AppModel {
        let m = AppModel()
        var index = SessionIndex()
        index.sessions = [session("a", project: "/p/writes", output: 1_000_000, cost: 25),
                          session("b", project: "/p/rereads", cacheRead: 20_000_000, cost: 10)]
        m.sessions = index
        m.quota = QuotaSnapshot(windows: [window], readAt: now)
        m.quotaDisplayDate = now
        return m
    }

    @Test func priceRanksTheRowsAndTheShareIsOfThatSameTotal() {
        let burn = model(fiveHourWindow()).burn(in: fiveHourWindow())
        #expect(burn.rows.count == 2)
        #expect(burn.isRankedByCost)
        #expect(burn.basis == "what the window cost at public rates")
        // The expensive one leads even though it holds a twentieth of the tokens.
        #expect(burn.rows.first?.session.sessionId == "a")
        #expect(burn.tokenTotal == 21_000_000)
        #expect(burn.costTotal == 35)
        // 25 of 35 at public rates — not 1M of 21M tokens, which is what the sentence used to print for it.
        #expect(abs(burn.share(burn.rows[0]) - 25.0 / 35.0) < 0.0001)
        #expect(abs(burn.share(burn.rows[1]) - 10.0 / 35.0) < 0.0001)
    }

    /// The defect itself: the number in the verdict sentence must be the number the card prints on the row it
    /// names. Before the fix the card said 71 % and the sentence said 5 % about the same session.
    @Test func theVerdictSentenceStatesTheShareTheCardStates() throws {
        let window = fiveHourWindow()
        let m = model(window)
        m.rebuildVerdict()
        let burn = m.burn(in: window)
        let top = try #require(burn.rows.first)
        let s = try #require(m.verdict.sentence(.quota))
        #expect(s.text.contains("the largest share went to a session in writes"))
        #expect(s.text.contains("(\(Format.percent(burn.share(top))) of \(burn.basis))"))
        // Belt and braces: the token share is 5 %, and it may not appear where the card shows 71 %.
        #expect(!s.text.contains("(5% "))
        #expect(s.working.contains("what the window cost at public rates"))
    }

    /// One unpriced record in the window and the whole list falls back to tokens — ranking, share and wording
    /// together, so the percentage is never of a total that is missing part of itself.
    @Test func oneUnpricedRecordMovesRankingAndShareToTokens() throws {
        let window = fiveHourWindow()
        let m = model(window)
        var index = m.sessions
        index.sessions[0].costEstimate = nil
        m.sessions = index
        let burn = m.burn(in: window)
        #expect(!burn.isRankedByCost)
        #expect(burn.basis == "the window's tokens")
        #expect(burn.rows.first?.session.sessionId == "b")           // 20M tokens against 1M
        #expect(abs(burn.share(burn.rows[0]) - 20.0 / 21.0) < 0.0001)
        #expect(burn.rankingSentence.hasPrefix("Ranked by tokens"))
        m.rebuildVerdict()
        let s = try #require(m.verdict.sentence(.quota))
        #expect(s.text.contains("the largest share went to a session in rereads (95% of the window's tokens)"))
    }

    @Test func missingCountersNarrowTheQuotaShareToRecordedUsage() {
        let window = fiveHourWindow()
        let m = model(window)
        var index = m.sessions
        index.sessions[0].usageAvailability = .absent
        index.sessions[0].usage = TokenUsage()
        m.sessions = index
        let burn = m.burn(in: window)
        #expect(!burn.isRankedByCost)
        #expect(burn.unrecordedUsage == 1)
        #expect(burn.basis == "the window's recorded tokens")
        #expect(burn.tokenTotalText == "20M recorded tokens")
        #expect(burn.rows.first(where: { $0.session.sessionId == "a" })?.tokenText == "not recorded")
        #expect(burn.rankingSentence.contains("only the recorded subset"))
    }

    @Test func anEntirelyUnrecordedWindowHasNoShare() {
        let window = fiveHourWindow()
        let m = model(window)
        var index = m.sessions
        for i in index.sessions.indices {
            index.sessions[i].usageAvailability = .absent
            index.sessions[i].usage = TokenUsage()
        }
        m.sessions = index
        let burn = m.burn(in: window)
        #expect(burn.tokenTotal == 0)
        #expect(burn.rows.allSatisfy { burn.shareText($0) == "—" })
        #expect(burn.rankingSentence.contains("ranking is unavailable"))
        m.rebuildVerdict()
        #expect(m.verdict.sentence(.quota)?.text.contains("largest share") == false)
    }

    /// A window the vendor published no start for has no rows, and that is not the same fact as no session
    /// having fallen inside it. The card has always said so; the value now carries the distinction.
    @Test func aWindowWithNoPublishedStartSaysSoRatherThanClaimingEmptiness() {
        let noStart = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 90, resetsAt: nil,
                                  windowSeconds: 5 * 3600, fetchedAt: now, plan: nil, source: "~/.claude.json",
                                  note: nil, key: "session")
        #expect(noStart.windowStart == nil)
        let burn = model(noStart).burn(in: noStart)
        #expect(burn.isEmpty)
        #expect(!burn.windowStartKnown)
        // …while a window that does have a start and no sessions is a measured absence.
        let empty = AppModel()
        empty.quotaDisplayDate = now
        #expect(empty.burn(in: fiveHourWindow()).windowStartKnown)
    }
}

// MARK: - (2) "% used", printed two ways

/// The Doctor's finding title truncated the vendor's percentage (`Int(_:)`) while the Overview's verdict
/// sentence rounded it, so one window at one instant was "95 % used" in the finding and "96 % spent" in the
/// sentence directly above it. One property now answers for both, and it is the complement of what the card
/// shows as left.
@Suite(.sandboxedWrites)
struct QuotaUsedPercentTests {

    private func window(_ percent: Double) -> QuotaWindow {
        QuotaWindow(agent: .claude, label: "5-hour", usedPercent: percent,
                    resetsAt: Date().addingTimeInterval(3600), windowSeconds: 5 * 3600, fetchedAt: Date(),
                    plan: nil, source: "~/.claude.json", note: nil, key: "session")
    }

    @Test(arguments: [(95.7, 96), (95.0, 95), (80.4, 81), (0.2, 1), (100.0, 100)])
    func spentIsRoundedUpSoItComplementsWhatIsLeft(_ percent: Double, _ expected: Int) {
        let w = window(percent)
        #expect(w.usedPercentWhole == expected)
        let left = QuotaReading(window: w, now: Date()).percentLabel
        // "N% left" and "M % used" must add to 100 for the same reading; `percentLabel` floors what is left,
        // so what is spent has to round up.
        if let leftValue = Int(left.dropLast()) { #expect(leftValue + w.usedPercentWhole == 100) }
        else { #expect(left == "<1%") }
    }

    @Test func theDoctorAndTheVerdictStateOneNumber() async throws {
        let w = window(95.7)
        let snap = QuotaSnapshot(windows: [w], readAt: Date())
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(),
                                                     forecasts: [:], bench: [:], disk: DiskReport(), quota: snap)
        let f = try #require(findings.first { $0.id.hasPrefix("quota.") })
        let v = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil, contextWindow: 200_000,
                                      totals: ComparableTotals(), commonDays: 30, quota: snap, spender: nil)
        let s = try #require(v.sentence(.quota))
        // Whatever rule is chosen, the two must print the same integer for one window at one instant. The
        // finding truncated (95) and the sentence rounded (96), which is what this pins shut.
        #expect(f.title.contains("96% used"))
        #expect(s.text.contains("96% spent"))
        #expect(Self.percentIn(f.title) == Self.percentIn(s.text))
    }

    /// "\(n) %" as the two sentences write it.
    private static func percentIn(_ s: String) -> Int? {
        guard let r = s.range(of: #"\d+ %"#, options: .regularExpression) else { return nil }
        return Int(s[r].dropLast(2))
    }

    /// The reset clause is drawn from the reading's own clock, not from `Date()`.
    ///
    /// `hasReset` is evaluated at the instant the strip is built; the clause used to be evaluated at the instant
    /// the string was. With the two apart the sentence printed "is 90 % spent and resets 1w ago" — the past
    /// reset in the present tense that four surfaces were changed to stop saying.
    @Test func theResetClauseUsesTheSameClockAsTheGuardAboveIt() throws {
        let then = Date(timeIntervalSince1970: 1_788_000_000)      // long past, so `Date()` disagrees loudly
        let w = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 90,
                            resetsAt: then.addingTimeInterval(3600), windowSeconds: 5 * 3600, fetchedAt: then,
                            plan: nil, source: "~/.claude.json", note: nil, key: "session")
        let v = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil, contextWindow: 200_000,
                                      totals: ComparableTotals(), commonDays: 30,
                                      quota: QuotaSnapshot(windows: [w], readAt: then), spender: nil, now: then)
        let s = try #require(v.sentence(.quota))
        #expect(s.text.contains("is 90% spent and resets in"))
        #expect(!s.text.contains("ago"))
    }

    /// The same window with no published start: the finding may not report a measured emptiness for a boundary
    /// nobody published.
    @Test func aWindowWithNoStartIsNotReportedAsHavingNoSessions() async throws {
        let w = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 90, resetsAt: nil,
                            windowSeconds: 5 * 3600, fetchedAt: Date(), plan: nil, source: "~/.claude.json",
                            note: nil, key: "session")
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(),
                                                     forecasts: [:], bench: [:], disk: DiskReport(),
                                                     quota: QuotaSnapshot(windows: [w], readAt: Date()))
        let f = try #require(findings.first { $0.id.hasPrefix("quota.") })
        #expect(f.detail.contains("published no start for this window"))
        #expect(!f.detail.contains("No indexed sessions fall inside this window"))
    }
}

// MARK: - (3) The skill-listing cull was keyed on a name two skills can share

/// Claude Code's listing budget drops the least-used descriptions first. Herdway modelled which ones by keeping
/// a `Set` of *names* — and two visible skills can carry one name: a project skill beside a user skill of the
/// same name is exactly what the Doctor's own "installed in N places" finding is about, and both are in the
/// listing. Culling one of them therefore struck the description off both while the budget was credited with
/// one, so the forecast disagreed with the very list it had just trimmed.
@Suite(.sandboxedWrites)
struct SkillCullIdentityTests {

    private func skill(_ name: String, scope: ConfigScope, project: String?, description: String, usage: Int) -> SkillRecord {
        let dir = (project ?? "/Users/x/.claude") + "/skills/" + name
        return SkillRecord(agent: .claude, scope: scope, visibleTo: [.claude], projectPath: project, pluginId: nil,
                           name: name, directoryName: name, description: description, whenToUse: nil,
                           path: dir, skillFilePath: dir + "/SKILL.md", directoryBytes: 0, fileCount: 1,
                           skillFileBytes: 10, bodyTokensEstimate: 1, descriptionTokensEstimate: 1,
                           frontmatter: [:], disableModelInvocation: false, userInvocable: true, allowedTools: [],
                           model: nil, contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [],
                           isSymlink: false, symlinkTarget: nil, isGitRepo: false, gitRemote: nil,
                           hasHashManifest: false, contentHash: "h", modified: nil, usageCount: usage,
                           lastUsed: nil, enabledState: .enabled, issues: [], security: SecuritySummary(),
                           frontmatterError: nil, usageSummary: SkillUsageSummary(assigned: [
                            SkillUse(agent: .claude, name: name, source: .nativeCounter, count: usage, last: nil)]))
    }

    /// Nested projects, two independently loadable project skills called `shared` — and one busy skill that
    /// the budget can afford to keep.
    private func items(budgetFraction: Double) -> ContextForecaster.ProjectItems {
        var inv = Inventory()
        inv.projects = [ProjectRecord(path: "/p/sub", name: "p", exists: true, isGitRepo: false, agents: [:],
                                      localSkillCount: 0, localAgentCount: 0, localCommandCount: 0,
                                      localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                                      hasProjectMCPJson: false, lastUsed: nil)]
        inv.skills = [skill("shared", scope: .project, project: "/p", description: String(repeating: "u", count: 400), usage: 0),
                      skill("shared", scope: .project, project: "/p/sub", description: String(repeating: "p", count: 400), usage: 9),
                      skill("busy", scope: .user, project: nil, description: String(repeating: "b", count: 400), usage: 99)]
        var cache = ContextForecaster.FileTokenCache()
        let claude = ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x/settings.json",
                                  userSettings: ["skillListingBudgetFraction": budgetFraction,
                                                 "disableBundledSkills": true])
        return ContextForecaster.projectItems(agent: .claude, project: "/p/sub", inv: inv, bench: [:], claude: claude,
                                              codex: CodexConfig(home: FS.home, configPath: "/x", text: ""),
                                              claudeWindow: 200_000, cache: &cache)
    }

    /// Items the forecast marks as having lost their description to the budget.
    private func dropped(_ r: ContextForecaster.ProjectItems) -> [ContextItem] {
        // Bound outside `#expect`: the macro cannot rewrite optional chaining inside a closure it captures.
        r.items.filter { $0.note?.hasPrefix("Description dropped") == true }
    }

    /// Under a budget that fits everything, nothing is culled and both copies keep their descriptions.
    @Test func aBudgetThatFitsCullsNothing() {
        let r = items(budgetFraction: 0.01)          // 8,000 chars against a listing of ~1,240
        let struck = dropped(r)
        #expect(r.culled.isEmpty)
        #expect(r.listingChars > 1_200 && r.listingChars < 1_400)
        #expect(struck.isEmpty)
    }

    /// The defect: exactly one entry is chosen, so exactly one may be shown as dropped. Keyed on the name, the
    /// project copy lost its description too — a second drop the running total never accounted for.
    @Test func cullingOneEntryDoesNotStrikeItsNamesakeToo() {
        let r = items(budgetFraction: 0.00135)       // ~1,080 chars: room for two of the three entries
        let struck = dropped(r)
        let keptNames = r.items.filter { $0.category == .skills }.map(\.label)
        #expect(r.culled == ["shared"])              // the never-used one, by usage order
        #expect(struck.count == r.culled.count)
        #expect(struck.count == 1)
        // Three skill rows in all; the busy skill and the project copy of `shared` keep their descriptions.
        #expect(keptNames.count == 3)
        #expect(r.items.count(where: { $0.category == .skills }) - struck.count == 2)
    }

    /// Least used first, and then a fixed order, so two scans of unchanged files cull the same entries:
    /// `sorted(by:)` is not documented as stable and most skills have never been invoked.
    @Test func theCullOrderIsFixedForSkillsThatHaveNeverBeenUsed() {
        let first = items(budgetFraction: 0.00135)
        for _ in 0..<12 { #expect(items(budgetFraction: 0.00135).culled == first.culled) }
    }
}

// MARK: - (4) The effort clause divided by a population its numerator could not come from

/// "xhigh on 406 of 458 turns (89%), in 126 of 648 threads that recorded one" — on this Mac, 510 of those 648
/// threads carry only the level Codex stored for the thread itself, no turn tally at all, so they could never
/// be among the 126. The clause read 19 % for a level 126 of the 138 counted threads actually ran at, and its
/// own next clause said the 510 were "not counted in the turns above".
@Suite(.sandboxedWrites)
struct EffortDenominatorTests {

    private func thread(_ id: String, effort: [String: Int], threadWide: Bool = false, child: Bool = false) -> SessionRecord {
        var r = SessionRecord(agent: .codex, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                              startedAt: Date(), endedAt: Date(), models: [], usage: TokenUsage(),
                              costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                              firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                              isSubagent: child, source: nil, resumeCommand: nil)
        r.effortByLevel = effort
        r.effortIsThreadWide = threadWide
        if child { r.parentSessionId = "root" }
        return r
    }

    /// Two threads counted turn by turn and three carrying only the setting their thread was started with.
    private var usage: SwitchInventory.EffortUsage {
        SwitchInventory.EffortUsage.measure(agent: .codex, sessions: [
            thread("t1", effort: ["xhigh": 40]),
            thread("t2", effort: ["ultra": 5]),
            thread("w1", effort: ["xhigh": 1], threadWide: true),
            thread("w2", effort: ["xhigh": 1], threadWide: true),
            thread("w3", effort: ["ultra": 1], threadWide: true),
        ])
    }

    @Test func theCountedPopulationIsSeparateFromTheThreadWideOne() {
        let p = usage.sessions
        #expect(p.recordsWithLevel == 5)
        #expect(p.threadWideRecords == 3)
        #expect(p.recordsWithCountedLevel == 2)
        #expect(p.votes == 45)
        #expect(p.dominant?.level == "xhigh")
        #expect(p.dominant?.records == 1)      // one of the two counted threads
    }

    @Test func theClauseDividesByTheThreadsThatRecordedALevelPerTurn() throws {
        let s = try #require(usage.summary)
        #expect(s.contains("xhigh on 40 of 45 turns (89%), in 1 of 2 threads that recorded one per turn"))
        #expect(!s.contains("of 5 threads"))
        // The thread-wide ones are still named, in their own clause and their own unit.
        #expect(s.contains("3 more carry only the level their thread was set to"))
    }

    /// Claude has no thread-wide records, so its number is unchanged — only the noun says what it counted.
    @Test func claudeCountsPerRequestAndItsDenominatorIsUnchanged() throws {
        var a = SessionRecord(agent: .claude, sessionId: "s1", projectPath: "/p", title: "s1", firstPrompt: "",
                              startedAt: Date(), endedAt: Date(), models: [], usage: TokenUsage(),
                              costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                              firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: "/t/s1", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                              isSubagent: false, source: nil, resumeCommand: nil)
        a.effortByLevel = ["max": 300]
        let u = SwitchInventory.EffortUsage.measure(agent: .claude, sessions: [a])
        #expect(u.sessions.recordsWithCountedLevel == u.sessions.recordsWithLevel)
        let s = try #require(u.summary)
        #expect(s.contains("in 1 of 1 sessions that recorded one per request"))
    }
}

// MARK: - (5) "none is marked active"

/// The verdict's working text had two cases where there are three. A window the vendor marks active whose own
/// reset has passed carries no current reading, so `QuotaSnapshot.precedes` ranks it last and a readable window
/// leads — and the text then said "none is marked active" about a snapshot that marks one.
@Suite(.sandboxedWrites)
struct VerdictActiveWindowClaimTests {

    private func window(_ label: String, percent: Double, active: Bool, resetsAt: Date,
                        readAgo: TimeInterval = 600) -> QuotaWindow {
        QuotaWindow(agent: .claude, label: label, usedPercent: percent, resetsAt: resetsAt,
                    windowSeconds: 7 * 86_400, fetchedAt: Date().addingTimeInterval(-readAgo), plan: nil,
                    source: "~/.claude.json", note: nil, key: label, isActive: active)
    }

    private func build(_ quota: QuotaSnapshot) -> OverviewVerdict {
        OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil, contextWindow: 200_000,
                              totals: ComparableTotals(), commonDays: 30, quota: quota, spender: nil)
    }

    @Test func anExpiredActiveWindowIsNotReportedAsNoneBeingActive() throws {
        let past = Date().addingTimeInterval(-3600), future = Date().addingTimeInterval(86_400)
        let q = QuotaSnapshot(windows: [window("7-day", percent: 61, active: true, resetsAt: past),
                                        window("7-day · Fable", percent: 32, active: false, resetsAt: future)],
                              readAt: Date())
        // The active one has reset, so the readable one leads.
        #expect(q.lead(at: Date())?.window.label == "7-day · Fable")
        let s = try #require(build(q).sentence(.quota))
        #expect(!s.working.contains("none is marked active"))
        #expect(s.working.contains("has no current reading"))
    }

    /// With nothing marked active the old wording is the right one and still appears.
    @Test func withNothingActiveTheHighestLeadsAndSaysSo() throws {
        let future = Date().addingTimeInterval(86_400)
        let q = QuotaSnapshot(windows: [window("7-day", percent: 61, active: false, resetsAt: future),
                                        window("7-day · Fable", percent: 32, active: false, resetsAt: future)],
                              readAt: Date())
        let s = try #require(build(q).sentence(.quota))
        #expect(s.working.contains("none is marked active"))
    }

    /// And when the lead is itself the active window, nothing about the other cases is said.
    @Test func theActiveLeadSaysOnlyThat() throws {
        let future = Date().addingTimeInterval(86_400)
        let q = QuotaSnapshot(windows: [window("7-day", percent: 61, active: false, resetsAt: future),
                                        window("7-day · Fable", percent: 32, active: true, resetsAt: future)],
                              readAt: Date())
        let s = try #require(build(q).sentence(.quota))
        #expect(s.working.contains("the one the vendor marks currently in force"))
        #expect(!s.working.contains("none is marked active"))
        #expect(!s.working.contains("has no current reading"))
    }

    /// Round 11 ranked freshness above `isActive`, which made a fourth state reachable: the active window has a
    /// perfectly readable percentage, only an old one, so a fresher window leads. Saying it "has no current
    /// reading" would be false about a window that has one — the text says how old it is instead.
    @Test func aStaleActiveWindowIsSaidToBeOldRatherThanUnreadable() throws {
        let future = Date().addingTimeInterval(86_400)
        let q = QuotaSnapshot(windows: [window("7-day", percent: 61, active: true, resetsAt: future, readAgo: 4 * 3600),
                                        window("7-day · Fable", percent: 32, active: false, resetsAt: future)],
                              readAt: Date())
        // Fresh beats marked-active, so the 10-minute-old reading leads the 4-hour-old one.
        #expect(q.lead(at: Date())?.window.label == "7-day · Fable")
        let s = try #require(build(q).sentence(.quota))
        #expect(s.working.contains("marks active was last read"))
        #expect(!s.working.contains("has no current reading"))
        #expect(!s.working.contains("none is marked active"))
    }
}
