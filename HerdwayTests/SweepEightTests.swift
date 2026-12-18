import Foundation
import Testing
@testable import Herdway

// The eighth sweep of the production code (2026-09-09). Four defects.
//
// Three are this project's usual family — a sentence naming a number that is not the one that produced it —
// and the fourth is the one that matters most: every Claude switch Herdway writes resolved to one settings
// file while the reading that decided the state merges two, so the Enable direction rewrote a file that did
// not carry the entry, reported success, and changed nothing.
//
// Every test here fails against the code as it stood before its fix, and says so by re-applying the old
// expression beside the new one rather than by asserting that a stash would have failed.

// MARK: - 1 · "dropped by the 1 % listing budget", after the fix that raised it to 2 %

@Suite(.sandboxedWrites)
struct SweepEightBudgetNoteTests {

    private func claude(_ dir: URL, fraction: Double?) throws -> ClaudeConfig {
        let path = dir.appending(path: "settings.json")
        let json = fraction.map { "{\"skillListingBudgetFraction\": \($0)}\n" } ?? "{}\n"
        try Data(json.utf8).write(to: path)
        return ClaudeConfig(home: dir, userSettingsPath: path.path, userSettings: JSONC.object(at: path) ?? [:])
    }

    private func skill(_ name: String, description: String) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: description, whenToUse: nil,
                    path: "/fixture/skills/\(name)", skillFilePath: "/fixture/skills/\(name)/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                    descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                    scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                    gitRemote: nil, hasHashManifest: false, contentHash: name, modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [],
                    security: SecuritySummary(), frontmatterError: nil)
    }

    /// A listing far past any of the budgets below, so something is always dropped or shortened.
    private func skills(_ agent: AgentKind, count: Int = 60) -> [SkillRecord] {
        (0..<count).map { i in
            var s = skill("fixture-skill-\(i)", description: String(repeating: "d", count: 900))
            s.agent = agent
            s.visibleTo = [agent]
            return s
        }
    }

    private func claudeItems(_ claude: ClaudeConfig, dir: URL, window: Int = 200_000) -> ContextForecaster.ProjectItems {
        var inv = Inventory()
        inv.skills = skills(.claude)
        inv.skills[0].usageCount = 9_999   // the most-used survives; the rest are dropped, least used first
        var cache = ContextForecaster.FileTokenCache()
        return ContextForecaster.projectItems(agent: .claude, project: "/fixture/p", inv: inv, bench: [:],
                                              claude: claude,
                                              codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
                                              claudeWindow: window, cache: &cache)
    }

    /// The Doctor's own card offers "Raise budget to 2 %" and "Raise budget to 4 %". Applying either left the
    /// Projects table's note naming the built-in 1 %, beside a Doctor card, a Switches row and a Skills header
    /// that all read the setting.
    @Test func theNoteNamesTheBudgetInForce() throws {
        let dir = TestSandbox.tempDirectory("budget-note")
        // What the note said before the fix, re-applied here so the failure is the old string's.
        let old = "Description dropped by the 1 % listing budget (least used first)"
        for fraction in [0.02, 0.04] {
            let r = claudeItems(try claude(dir, fraction: fraction), dir: dir)
            #expect(!r.culled.isEmpty, "the fixture listing has to overflow the budget to have a dropped note")
            let notes = r.items.filter { $0.category == .skills }.compactMap(\.note).filter { $0.contains("dropped") }
            #expect(!notes.isEmpty)
            #expect(!notes.contains(old), "the note still names the default 1 % at \(fraction)")
            #expect(notes.allSatisfy { $0.contains(Format.percent(fraction)) }, "\(fraction): \(notes.first ?? "-")")
            // The percentage it names is the one the budget beside it was computed from.
            #expect(r.budgetChars == (Double(200_000) * fraction * ContextForecaster.charsPerToken).clampedInt)
        }
    }

    /// The default is still stated as the default, so nothing was traded for the fix.
    @Test func theUnsetDefaultStillReadsOnePercent() throws {
        let dir = TestSandbox.tempDirectory("budget-note-default")
        let r = claudeItems(try claude(dir, fraction: nil), dir: dir)
        let notes = r.items.filter { $0.category == .skills }.compactMap(\.note).filter { $0.contains("dropped") }
        #expect(!notes.isEmpty)
        #expect(notes.allSatisfy { $0.contains("1%") })
    }

    /// Codex's budget is 2 % of the window only when Codex has reported one and `skills.max_context_tokens` is
    /// unset. Set that key — which the Doctor's own finding offers to do — and it is the key; with no window
    /// reported it is an 8,000-**character** default. The note called all three "the 2 % skills budget".
    @Test func theCodexNoteNamesWhicheverOfItsThreeBudgetsApplies() throws {
        let dir = TestSandbox.tempDirectory("codex-budget-note")
        var inv = Inventory()
        inv.skills = skills(.codex)
        func note(configuredTokens: Int?, window: Int?) -> String? {
            let toml = configuredTokens.map { "[skills]\nmax_context_tokens = \($0)\n" } ?? ""
            var cache = ContextForecaster.FileTokenCache()
            let r = ContextForecaster.projectItems(
                agent: .codex, project: "/fixture/p", inv: inv, bench: [:],
                claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: [:]),
                codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: toml),
                claudeWindow: 200_000, codexWindow: window, cache: &cache)
            return r.items.filter { $0.category == .skills }.compactMap(\.note).first { $0.contains("shortened") }
        }
        let old = "by the 2 % skills budget"

        let fromWindow = try #require(note(configuredTokens: nil, window: 400_000))
        #expect(!fromWindow.contains(old), "\(fromWindow)")
        #expect(fromWindow.contains("2% of the 400K model context window"), "\(fromWindow)")

        let fromKey = try #require(note(configuredTokens: 3_000, window: 400_000))
        #expect(!fromKey.contains(old), "\(fromKey)")
        #expect(fromKey.contains("skills.max_context_tokens"), "\(fromKey)")

        let fromDefault = try #require(note(configuredTokens: nil, window: nil))
        #expect(!fromDefault.contains(old), "\(fromDefault)")
        #expect(fromDefault.contains("8,000-character default"), "\(fromDefault)")
    }
}

// MARK: - 2 · a bar standing for two requests, describing one

@Suite struct SweepEightTimelineReadoutTests {

    private func point(_ index: Int, context: Int, parts: [RequestPart], unattributed: Int = 0) -> RequestPoint {
        RequestPoint(index: index, requestKey: "r\(index)", at: nil, context: context, outputTokens: 0,
                     thinkingTokens: nil, model: nil, effort: nil, parts: parts,
                     unattributed: unattributed, isBaseline: index == 1)
    }

    /// Four requests drawn on two bars. The second bar stands for #3 and #4: #3 read an 88K file, #4 a 1K one.
    private func timeline() -> SessionTimeline {
        var t = SessionTimeline(recordID: "claude|s", agent: .claude, contextWindow: 200_000)
        t.points = [
            point(1, context: 10_000, parts: [RequestPart(kind: .baseline, tokens: 10_000)]),
            point(2, context: 20_000, parts: [RequestPart(kind: .toolResult, tokens: 10_000, label: "Bash")]),
            point(3, context: 110_000,
                  parts: [RequestPart(kind: .toolResult, tokens: 88_000, label: "Read", path: "/p/huge.md")],
                  unattributed: 2_000),
            point(4, context: 112_000,
                  parts: [RequestPart(kind: .toolResult, tokens: 1_000, label: "Read", path: "/p/small.md")],
                  unattributed: 1_000),
        ]
        return t
    }

    @Test func aBucketedBarNamesTheLargestContributorInIt() throws {
        let columns = TimelineColumns.build(timeline(), limit: 2)
        #expect(columns.count == 2)
        let second = columns[1]
        #expect(second.span == 2 && second.firstIndex == 3 && second.lastIndex == 4)

        let readout = TimelineReadout.build(second, previous: columns[0])
        // The heading names a range and the change is the range's growth: 112K − 20K.
        #expect(readout.heading.hasPrefix("#3\u{2013}4"))
        #expect(readout.change == "+92.0K since #2")

        // What the readout said before the fix — the last request's parts alone — re-applied here.
        let old = second.point.parts.filter { $0.kind != .unattributed && $0.tokens > 0 }.max { $0.tokens < $1.tokens }
        #expect(old?.path == "/p/small.md")
        #expect(readout.largestPath != old?.path, "the readout still names the last request's file")
        #expect(readout.largestPath == "/p/huge.md")
        #expect(readout.largest == "Read huge.md 88.0K")

        // And the residual is the residual of the growth printed beside it, not one request's.
        #expect(second.point.unattributed == 1_000)
        #expect(readout.residual == "3.0K unattributed")
    }

    /// The same contributor arriving twice in one bucket is one row, summed, not two ranked separately.
    @Test func oneFileReadTwiceInABucketIsSummed() {
        var t = timeline()
        t.points[2].parts = [RequestPart(kind: .toolResult, tokens: 45_000, label: "Read", path: "/p/huge.md"),
                             RequestPart(kind: .toolResult, tokens: 60_000, label: "Bash")]
        t.points[3].parts = [RequestPart(kind: .toolResult, tokens: 50_000, label: "Read", path: "/p/huge.md")]
        let columns = TimelineColumns.build(t, limit: 2)
        let readout = TimelineReadout.build(columns[1], previous: columns[0])
        // 45K + 50K beats the single 60K Bash result; ranked one request at a time, Bash would lead.
        #expect(readout.largest == "Read huge.md 95.0K")
    }

    /// One request to a bar — 89 % of this Mac's sessions — is unchanged: the bucket is the request.
    @Test func anUnbucketedBarIsUnchanged() {
        let columns = TimelineColumns.build(timeline())
        #expect(columns.count == 4)
        #expect(columns.allSatisfy { $0.span == 1 && $0.points.count == 1 })
        let readout = TimelineReadout.build(columns[2], previous: columns[1])
        #expect(readout.heading.hasPrefix("#3 \u{b7}"))
        #expect(readout.largest == "Read huge.md 88.0K")
        #expect(readout.residual == "2.0K unattributed")
    }

    /// The over-attributed direction is summed the same way and still never drawn as a band.
    @Test func aNegativeResidualIsSummedOverTheBucket() {
        var t = timeline()
        t.points[2].unattributed = -3_000
        t.points[3].unattributed = -1_000
        let columns = TimelineColumns.build(t, limit: 2)
        #expect(TimelineReadout.build(columns[1], previous: columns[0]).residual == "parts run 4.0K above the counter")
    }
}

// MARK: - 3 · a switch written to a file that does not hold it

/// Serialized with the other suites that touch `ClaudeSettingsEditor`'s process-global override.
@Suite(.sandboxedWrites, .serialized)
struct SweepEightSettingsPairTests {

    /// A user-scope pair: `settings.json` and `settings.local.json`, whichever is given the entry.
    private func pair(_ purpose: String, shared: String = "{}\n", local: String = "{}\n") throws -> (dir: URL, shared: String, local: String) {
        let dir = TestSandbox.tempDirectory(purpose)
        let sharedURL = dir.appending(path: "settings.json")
        let localURL = dir.appending(path: "settings.local.json")
        try Data(shared.utf8).write(to: sharedURL)
        try Data(local.utf8).write(to: localURL)
        return (dir, sharedURL.path, localURL.path)
    }

    private func config(_ dir: URL) -> ClaudeConfig {
        ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path,
                     userSettings: JSONC.object(at: dir.appending(path: "settings.json")) ?? [:],
                     localSettings: JSONC.object(at: dir.appending(path: "settings.local.json")) ?? [:])
    }

    private func key(_ path: String, _ name: String) -> Bool {
        JSONC.object(at: URL(fileURLWithPath: path))?.keys.contains(name) ?? false
    }

    /// The pair, in the order Claude Code merges it.
    @Test func thePairIsNearestFirst() {
        #expect(ClaudeSettingsEditor.settingsPair("/h/.claude/settings.json")
                == ["/h/.claude/settings.local.json", "/h/.claude/settings.json"])
        #expect(ClaudeSettingsEditor.settingsPair("/h/.claude/settings.local.json")
                == ["/h/.claude/settings.local.json", "/h/.claude/settings.json"])
        // Anything else stands alone: a `.mcp.json` has no local sibling to merge.
        #expect(ClaudeSettingsEditor.settingsPair("/p/.mcp.json") == ["/p/.mcp.json"])
    }

    /// `skillOverrides` merges key by key with the local file winning. "Enable for Claude" removed the entry
    /// from `settings.json`, which did not have one, backed that file up, reported success — and the skill was
    /// still disabled by `settings.local.json`.
    @Test func enablingASkillRemovesTheOverrideFromTheFileThatHoldsIt() throws {
        let p = try pair("skill-override-pair", local: #"{"skillOverrides": {"held": "off"}}"#)
        #expect(config(p.dir).skillOverrides()["held"] == "off")

        // The old write, re-applied: the shared file rewritten, which carries nothing to remove.
        try ClaudeSettingsEditor.save(try ClaudeSettingsEditor.load(p.shared), to: p.shared)
        #expect(config(p.dir).skillOverrides()["held"] == "off", "the old write cannot have changed anything")

        try ClaudeSettingsEditor.setSkillOverride(file: p.shared, name: "held", mode: "on")
        #expect(config(p.dir).skillOverrides()["held"] == nil)
        #expect(!key(p.local, "skillOverrides"))
    }

    /// Disabling writes the file whose value is in force, so the entry it adds is the one that wins.
    @Test func disablingASkillWritesTheFileAlreadyHoldingItsEntry() throws {
        let p = try pair("skill-override-set", local: #"{"skillOverrides": {"held": "name-only"}}"#)
        try ClaudeSettingsEditor.setSkillOverride(file: p.shared, name: "held", mode: "off")
        #expect(config(p.dir).skillOverrides()["held"] == "off")
        #expect(!key(p.shared, "skillOverrides"), "nothing is written to a file whose value would be overridden")

        // With neither file carrying it, a new entry still goes where the call site said.
        try ClaudeSettingsEditor.setSkillOverride(file: p.shared, name: "fresh", mode: "off")
        #expect(key(p.shared, "skillOverrides"))
        #expect(config(p.dir).skillOverrides()["fresh"] == "off")
    }

    /// The names every file of the pair lists under `key`, which is how Claude Code merges a server list.
    private func listed(_ p: (dir: URL, shared: String, local: String), _ key: String) -> Set<String> {
        Set([p.shared, p.local].flatMap { JSONC.object(at: URL(fileURLWithPath: $0))?.stringArray(key) ?? [] })
    }

    /// The disabled-server lists are read as a **union** of the two files, so an Enable has to reach both.
    /// (`disabledMcpjsonServers`, the list Herdway writes. These two tests used `disabledMcpServers`, which Claude
    /// Code keeps in `~/.claude.json` rather than in any settings file — see `ClaudeProjectMCPSwitches`.)
    @Test func enablingAServerRemovesItFromEveryFileThatListsIt() throws {
        let p = try pair("mcp-pair", shared: #"{"disabledMcpjsonServers": ["held"]}"#,
                         local: #"{"disabledMcpjsonServers": ["held", "other"]}"#)
        #expect(listed(p, "disabledMcpjsonServers") == ["held", "other"])

        try ClaudeSettingsEditor.setListMembership(file: p.shared, key: "disabledMcpjsonServers", value: "held", present: false)
        #expect(listed(p, "disabledMcpjsonServers") == ["other"])
    }

    /// Disabling still goes to the file the call site named — a name in either file disables the server.
    @Test func disablingAServerAddsItWhereTheCallSiteSaid() throws {
        let p = try pair("mcp-add")
        try ClaudeSettingsEditor.setListMembership(file: p.shared, key: "disabledMcpjsonServers", value: "fresh", present: true)
        #expect(listed(p, "disabledMcpjsonServers") == ["fresh"])
        #expect(!key(p.local, "disabledMcpjsonServers"))
    }

    /// `enabledPlugins` merges with the local file winning, so `true` written to the shared file under a
    /// `false` in the local one left the plugin disabled while the button reported success.
    @Test func enablingAPluginWritesTheFileWhoseValueIsInForce() throws {
        let p = try pair("plugin-pair", local: #"{"enabledPlugins": {"held@market": false}}"#)
        #expect(config(p.dir).enabledPlugins()["held@market"] == false)

        try ClaudeSettingsEditor.setPluginEnabled(file: p.shared, id: "held@market", enabled: true)
        #expect(config(p.dir).enabledPlugins()["held@market"] == true)
        #expect(!key(p.shared, "enabledPlugins"), "no value is written where nothing would read it")
    }

    /// A removal with nothing to remove is reported, not swallowed: whatever holds this one is in a file
    /// Herdway does not write — a project's own settings — and a fix that rewrites a file and then says
    /// "complete" is the defect, not the remedy.
    @Test func anEnableWithNothingToRemoveFails() throws {
        let p = try pair("nothing-to-remove")
        #expect(throws: (any Error).self) {
            try ClaudeSettingsEditor.setSkillOverride(file: p.shared, name: "elsewhere", mode: "on")
        }
        #expect(throws: (any Error).self) {
            try ClaudeSettingsEditor.setListMembership(file: p.shared, key: "disabledMcpServers", value: "elsewhere", present: false)
        }
        #expect(!key(p.shared, "skillOverrides"))
        #expect(!key(p.shared, "disabledMcpServers"))
    }

    /// Reading the pair to decide where an edit goes is a question, not a rewrite. `load` refuses a settings
    /// file carrying comments — the right gate for a rewrite — and a commented `settings.local.json` holding
    /// nothing relevant must not be able to refuse an edit to the file beside it.
    @Test func aCommentedSiblingThatHoldsNothingDoesNotBlockAnEdit() throws {
        let p = try pair("commented-sibling", local: "{\n  // a comment Claude Code accepts\n  \"model\": \"opus\"\n}\n")
        try ClaudeSettingsEditor.set(file: p.shared, key: "skillListingBudgetFraction", jsonValue: "0.02")
        #expect(config(p.dir).skillListingBudgetFraction == 0.02)
        #expect(key(p.shared, "skillListingBudgetFraction"))
        // And the commented file is left exactly as it was, comment included.
        #expect(try String(contentsOf: URL(fileURLWithPath: p.local), encoding: .utf8).contains("// a comment"))
    }

    /// The same rule in the resolver the Doctor's budget fix now uses: `userSetting(_:)` takes the local file,
    /// and `settingFile(_:)` names it. The fix wrote `userSettingsPath` whatever `userSetting` had read.
    @Test func theBudgetFixTargetsTheFileTheFractionWasReadFrom() throws {
        let p = try pair("budget-target", local: #"{"skillListingBudgetFraction": 0.01}"#)
        let c = config(p.dir)
        #expect(c.skillListingBudgetFraction == 0.01)
        #expect(c.userSettingsPath == p.shared)
        #expect(c.settingFile("skillListingBudgetFraction") == p.local)

        // Named the shared file, as the Doctor's fix used to: the editor resolves it to the file the value
        // was read from, so the fraction in force actually moves. Writing `settings.json` under a local entry
        // left it at 1 % while the card reported "Raise budget to 2 % complete".
        try ClaudeSettingsEditor.set(file: c.userSettingsPath, key: "skillListingBudgetFraction", jsonValue: "0.02")
        #expect(config(p.dir).skillListingBudgetFraction == 0.02)
        #expect(!key(p.shared, "skillListingBudgetFraction"))

        // With neither file carrying it, a new key still goes where the call site said.
        try ClaudeSettingsEditor.set(file: c.userSettingsPath, key: "disableBundledSkills", jsonValue: "true")
        #expect(key(p.shared, "disableBundledSkills"))
    }
}

// MARK: - 4 · "largest first", listed in a unit that is not the ranking

@Suite(.sandboxedWrites)
struct SweepEightQuotaEvidenceTests {

    /// Two Codex sessions whose token order and price order disagree: alpha re-sent a large cached context,
    /// beta wrote. `QuotaBurn` ranks by price wherever every record inside the window is priced.
    private func fixture() -> (index: SessionIndex, window: QuotaWindow) {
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
        var index = SessionIndex()
        index.sessions = [session("alpha", project: "/p/alpha", usage: TokenUsage(cacheRead: 40_000_000), cost: 7),
                          session("beta", project: "/p/beta", usage: TokenUsage(output: 1_000_000), cost: 14)]
        var w = QuotaWindow(agent: .codex, label: "Weekly", usedPercent: 94,
                            resetsAt: now.addingTimeInterval(86_400), windowSeconds: 7 * 86_400,
                            fetchedAt: now, plan: "pro", source: "rollout", note: nil)
        w.key = "codex|10080|pro"
        return (index, w)
    }

    private func finding(_ index: SessionIndex, _ window: QuotaWindow) async throws -> DoctorFinding {
        var snapshot = QuotaSnapshot(); snapshot.windows = [window]
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: index, forecasts: [:],
                                                     bench: [:], disk: DiskReport(), quota: snapshot, environment: [:])
        return try #require(findings.first { $0.id == "quota.\(window.id)" })
    }

    /// The shares, read off the evidence lines in the order they are listed.
    private func shares(_ evidence: [String]) -> [Double] {
        evidence.compactMap { line in Double(line.prefix(while: { (c: Character) in c != "%" })) }
    }

    @Test func theEvidenceCarriesTheNumberTheRowsWereRankedBy() async throws {
        let f = fixture()
        let burn = QuotaBurn.build(sessions: f.index.sessions, in: f.window)
        #expect(burn.isRankedByCost)
        #expect(burn.basis == "what the window cost at public rates")
        // The ranking and the token totals disagree, which is the whole point of the fixture.
        #expect(burn.rows.first?.session.sessionId == "beta")
        #expect(burn.rows[0].tokens < burn.rows[1].tokens)

        let card = try await finding(f.index, f.window)
        #expect(card.detail.contains("largest first"))
        #expect(card.detail.contains(burn.rankingSentence))
        #expect(card.evidence.count == 2)

        // What the evidence said before the fix, re-applied: a raw token total, under "largest first".
        let old = burn.rows.prefix(6).map { "\(Format.tokens($0.tokens)) tokens" }
        #expect(!card.evidence[0].hasPrefix(old[0]), "the evidence still leads with a number that is not the ranking")

        // The card on the Overview prints the share beside the tokens; so does this.
        for (line, row) in zip(card.evidence, burn.rows) {
            #expect(line.hasPrefix(Format.percent(burn.share(row)) + " \u{b7} " + Format.tokens(row.tokens) + " tokens"), "\(line)")
        }
        // Read down the column, the shares are the order the sentence promises.
        let listed = shares(card.evidence)
        #expect(listed.count == 2)
        #expect(listed == listed.sorted(by: >), "\(listed)")
    }

    /// A window ranked by tokens states shares of the tokens, and those descend too.
    @Test func aTokenRankedWindowIsConsistentToo() async throws {
        var f = fixture()
        f.index.sessions[0].costEstimate = nil          // one unpriced record ranks the whole list by tokens
        let burn = QuotaBurn.build(sessions: f.index.sessions, in: f.window)
        #expect(!burn.isRankedByCost)
        #expect(burn.rows.first?.session.sessionId == "alpha")

        let card = try await finding(f.index, f.window)
        for (line, row) in zip(card.evidence, burn.rows) {
            #expect(line.hasPrefix(Format.percent(burn.share(row)) + " \u{b7} " + Format.tokens(row.tokens) + " tokens"), "\(line)")
        }
        let listed = shares(card.evidence)
        #expect(listed == listed.sorted(by: >), "\(listed)")
    }
}
