import Testing
import Foundation
@testable import Herdway

/// Regressions for the defects found in the 2026-09-06 bug sweep. Each one is a fact that was wrong on this
/// Mac's real data, so each test states the shape of that data rather than a synthetic minimum.

// MARK: - Skill usage is a total, not the busiest session

/// `UsageAggregator` folded each session into the running count with `max`, which reports the largest single
/// session instead of the sum. Measured on this Mac: `artifact-design` ran once in each of 51 sessions and was
/// reported as 1; four of twenty-two skills came out low once Claude Code's own counter was missing or stale
/// (`kickoff`: counter 3, transcripts 12).
///
/// The number is not only shown. It orders the skills the 1 % listing budget strips descriptions from
/// (least used first) and decides which skills the Doctor calls unused, so an under-count changes behaviour.
@Suite(.sandboxedWrites)
struct SkillUsageTotalTests {
    private func session(_ id: String, skills: [String: Int], daysAgo: Double) -> SessionRecord {
        SessionRecord(agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                      startedAt: Date().addingTimeInterval(-daysAgo * 86_400), endedAt: Date().addingTimeInterval(-daysAgo * 86_400),
                      models: ["claude-opus-5"], usage: TokenUsage(input: 10), costEstimate: 0.01, turns: 1, userMessages: 1,
                      toolCalls: [:], toolResultChars: [:], skillsInvoked: skills, agentsSpawned: [:], commandsInvoked: [:],
                      firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                      transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                      isSubagent: false, source: nil, resumeCommand: nil)
    }

    private func index(_ sessions: [SessionRecord]) -> SessionIndex {
        var i = SessionIndex(); i.sessions = sessions; return i
    }

    /// The state file `aggregate` seeds its counters from, as a fixture.
    ///
    /// These tests used to read the real `~/.claude.json`, so every skill in them had to be named for one no
    /// real Mac could have. One was not: `lastUsedIsTheNewestSession` used `dataviz`, a skill Claude Code ships,
    /// and failed on 2026-09-22 because this Mac's own counter said it had been used that afternoon.
    private func claude(skillUsage: [String: Any] = [:]) -> ClaudeConfig {
        let home = URL(fileURLWithPath: "/nonexistent-herdway-fixture/.claude")
        return ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:],
                            state: ["skillUsage": skillUsage])
    }

    private func milliseconds(daysAgo: Double) -> Double { Date().addingTimeInterval(-daysAgo * 86_400).timeIntervalSince1970 * 1000 }

    /// Written with the live name `artifact-design`, this test asserted 51 and passed only until the real
    /// counter reached 52, which it did on 2026-09-07. The fixture state file now keeps it out.
    @Test func oneInvocationInEachOfManySessionsCountsAsMany() {
        // The `artifact-design` shape: 51 sessions, one run apiece.
        let sessions = (1...51).map { session("s\($0)", skills: ["fixture-only-skill": 1], daysAgo: Double($0)) }
        let u = UsageAggregator.aggregate(sessions: index(sessions), inventory: Inventory(), claude: claude())
        #expect(u.observedSkill("fixture-only-skill").count == 51)
    }

    @Test func countsAreSummedAcrossSessionsNotMaxed() {
        let sessions = [session("a", skills: ["fixture-only-ship": 3], daysAgo: 3),
                        session("b", skills: ["fixture-only-ship": 5], daysAgo: 2),
                        session("c", skills: ["fixture-only-ship": 2], daysAgo: 1)]
        let u = UsageAggregator.aggregate(sessions: index(sessions), inventory: Inventory(), claude: claude())
        #expect(u.observedSkill("fixture-only-ship").count == 10)     // was 5, the busiest session
    }

    /// The last-used date is still the newest of them, whichever session it came from — and newer than a
    /// counter Claude Code last stamped before either.
    @Test func lastUsedIsTheNewestSession() throws {
        let old = session("old", skills: ["dataviz": 1], daysAgo: 30)
        let recent = session("recent", skills: ["dataviz": 1], daysAgo: 1)
        let state = claude(skillUsage: ["dataviz": ["usageCount": 1, "lastUsedAt": milliseconds(daysAgo: 60)]])
        let u = UsageAggregator.aggregate(sessions: index([old, recent]), inventory: Inventory(), claude: state)
        let last = try #require(u.observedSkill("dataviz").last)
        #expect(last.timeIntervalSince(try #require(recent.endedAt)) == 0)
    }

    /// The same merge the other way round: Claude Code's own stamp wins when it is the newer one, which is
    /// what this Mac's counter did to the test above while it read the real state file.
    @Test func theAgentsOwnLastUsedWinsWhenItIsNewer() throws {
        let recent = session("recent", skills: ["dataviz": 1], daysAgo: 1)
        let stamped = milliseconds(daysAgo: 0.25)
        let state = claude(skillUsage: ["dataviz": ["usageCount": 1, "lastUsedAt": stamped]])
        let u = UsageAggregator.aggregate(sessions: index([recent]), inventory: Inventory(), claude: state)
        let last = try #require(u.observedSkill("dataviz").last)
        #expect(abs(last.timeIntervalSince1970 * 1000 - stamped) < 1)
    }

    /// Sessions cannot see past the transcripts Claude Code has already deleted, so its own counter still
    /// wins when it is larger. That is what made the old `max` look right for most skills.
    @Test func theAgentsOwnCounterStillWinsWhenItIsLarger() throws {
        let sessions = [session("a", skills: ["lint-rules": 2], daysAgo: 1)]
        var inv = Inventory()
        inv.skills = [skill(named: "lint-rules")]
        let u = UsageAggregator.aggregate(sessions: index(sessions), inventory: inv,
                                          claude: claude(skillUsage: ["lint-rules": ["usageCount": 40]]))
        #expect(u.observedSkill("lint-rules").count == 40)
        #expect(try #require(UsageAggregator.apply(usage: u, to: inv).skills.first).usageCount == 40)
    }

    /// The count reaches the record the UI and the culling read.
    @Test func theTotalReachesTheSkillRecord() throws {
        var inv = Inventory()
        inv.skills = [skill(named: "fixture-only-kickoff")]
        let sessions = (1...12).map { session("s\($0)", skills: ["fixture-only-kickoff": 1], daysAgo: Double($0)) }
        let u = UsageAggregator.aggregate(sessions: index(sessions), inventory: inv, claude: claude())
        let applied = UsageAggregator.apply(usage: u, to: inv)
        #expect(try #require(applied.skills.first).usageCount == 12)
    }

    @Test func aSkillsNewestAliasDateIsIndependentOfItsLargestCounter() throws {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let newer = older.addingTimeInterval(86_400)
        var record = skill(named: "fixture-skill")
        record.directoryName = "fixture-directory"
        record.pluginId = "fixture-plugin@marketplace"
        var inv = Inventory()
        inv.skills = [record]
        for stamp in [older, nil] as [Date?] {
            var usage = UsageSignals()
            usage.skillEvidence = [
                SkillUse(agent: .claude, name: record.name, source: .nativeCounter, count: 40, last: stamp),
                SkillUse(agent: .claude, name: record.directoryName, source: .nativeCounter, count: 5, last: older),
                SkillUse(agent: .claude, name: "fixture-plugin:fixture-skill", source: .nativeCounter, count: 2, last: newer)]
            let applied = try #require(UsageAggregator.apply(usage: usage, to: inv).skills.first)
            #expect(applied.usageCount == 2, "Bare personal names cannot be credited to a plugin skill")
            #expect(applied.lastUsed == newer)
        }
    }

    private func skill(named name: String) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: "d", whenToUse: nil, path: "/s/\(name)", skillFilePath: "/s/\(name)/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 10, bodyTokensEstimate: 1, descriptionTokensEstimate: 1,
                    frontmatter: [:], disableModelInvocation: false, userInvocable: true, allowedTools: [], model: nil,
                    contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil,
                    isGitRepo: false, gitRemote: nil, hasHashManifest: false, contentHash: "h", modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [], security: SecuritySummary(), frontmatterError: nil)
    }
}

// MARK: - settings.local.json applies to the numbers, not only to the row that names it

/// Claude Code merges `settings.local.json` over `settings.json`. Four accessors read `settings.json` alone,
/// so a budget set in the local file was named correctly by the Switches row and then ignored by everything
/// that computes with it: the Skills budget bar, the culling order, the context forecast and the Doctor.
@Suite(.sandboxedWrites)
struct LocalSettingsAreEffectiveTests {
    private func config(_ settings: [String: Any], local: [String: Any]) -> ClaudeConfig {
        ClaudeConfig(home: URL(fileURLWithPath: "/fixture/.claude"), userSettingsPath: "/fixture/.claude/settings.json",
                     userSettings: settings, state: [:], localSettings: local)
    }

    @Test func theListingBudgetComesFromTheMergedSettings() {
        #expect(config([:], local: ["skillListingBudgetFraction": 0.05]).skillListingBudgetFraction == 0.05)
        // Local wins over the shared file, the order Claude Code merges them in.
        #expect(config(["skillListingBudgetFraction": 0.02], local: ["skillListingBudgetFraction": 0.04]).skillListingBudgetFraction == 0.04)
        // Unset anywhere is still Claude Code's built-in 1 %.
        #expect(config([:], local: [:]).skillListingBudgetFraction == 0.01)
    }

    @Test func theDescriptionCapComesFromTheMergedSettings() {
        #expect(config([:], local: ["skillListingMaxDescChars": 2048]).skillListingMaxDescChars == 2048)
        #expect(config(["skillListingMaxDescChars": 900], local: [:]).skillListingMaxDescChars == 900)
        #expect(config([:], local: [:]).skillListingMaxDescChars == 1536)
    }

    @Test func retentionAndBundledSkillsComeFromTheMergedSettings() {
        #expect(config([:], local: ["cleanupPeriodDays": 7]).cleanupPeriodDays == 7)
        #expect(config(["cleanupPeriodDays": 60], local: [:]).cleanupPeriodDays == 60)
        #expect(config([:], local: [:]).cleanupPeriodDays == 30)
        #expect(config([:], local: ["disableBundledSkills": true]).disableBundledSkills)
        #expect(config([:], local: [:]).disableBundledSkills == false)
    }

    /// A fraction written as a whole number is an `Int` after JSON decoding, and `as? Double` on it is nil.
    /// Falling back to the default there would report a budget the user had explicitly set as "not set".
    @Test func aWholeNumberIsStillARead() {
        #expect(config([:], local: ["skillListingBudgetFraction": 1]).skillListingBudgetFraction == 1.0)
        #expect(config([:], local: ["skillListingMaxDescChars": 2048.0]).skillListingMaxDescChars == 2048)
    }
}

// MARK: - The scan's own progress line

/// The second inventory pass reported `inventory.projects.count`, which `ProjectAssembler` fills in later in
/// the refresh — so every launch printed "0 project roots probed" while the scan had walked hundreds.
@Suite(.sandboxedWrites)
struct ScanProgressTests {
    @Test func projectsAreAssembledAfterTheScanSoTheScanCountsItsOwn() {
        var inv = Inventory()
        #expect(inv.projects.isEmpty)
        #expect(inv.projectRootsScanned == 0)
        inv.projectRootsScanned = 385
        // The counter survives the assembly step that fills in `projects`, so the two never trade places.
        inv.projects = []
        #expect(inv.projectRootsScanned == 385)
    }
}
