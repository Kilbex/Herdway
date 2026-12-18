import Testing
import Foundation
@testable import Herdway

// Two places where Herdway's model of Claude Code fell behind Claude Code (2026-12-05). Claude Code 2.1.277 and later
// reads AGENTS.md wherever no CLAUDE file is in the folder or above it, and Herdway said it never did. And Claude Code
// never reads a project's `.agents/skills`, where Codex and Antigravity find the project's skills, so 19 Claude Code
// sessions on this Mac in 30 days ran without skills the other agents had. Every fixture is built in the sandbox.

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func claudeStatus(_ version: String = "2.1.300") -> AgentStatus {
    AgentStatus(kind: .claude, homeExists: true, cliPath: nil, version: version, homePath: "/tmp/fixture", dataSizeBytes: 0, lastActivity: nil)
}

private func skill(_ name: String, in folder: URL, project: String?, visibleTo: Set<AgentKind>, scope: ConfigScope = .shared,
                   agent: AgentKind? = nil) -> SkillRecord {
    SkillRecord(agent: agent, scope: scope, visibleTo: visibleTo, projectPath: project, pluginId: nil, name: name,
                directoryName: name, description: "Does \(name) things", whenToUse: nil, path: folder.appending(path: name).path,
                skillFilePath: folder.appending(path: "\(name)/SKILL.md").path,
                directoryBytes: 0, fileCount: 1, skillFileBytes: 10, bodyTokensEstimate: 1, descriptionTokensEstimate: 1,
                frontmatter: [:], disableModelInvocation: false, userInvocable: true, allowedTools: [], model: nil,
                contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil,
                isGitRepo: false, gitRemote: nil, hasHashManifest: false, contentHash: "h-\(name)", modified: nil,
                usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [], security: SecuritySummary(), frontmatterError: nil)
}

private func session(_ id: String, in folder: String, daysAgo: Double, agent: AgentKind = .claude, subagent: Bool = false) -> SessionRecord {
    SessionRecord(agent: agent, sessionId: id, projectPath: folder, title: id, firstPrompt: "", startedAt: Date().addingTimeInterval(-daysAgo * 86_400),
                  endedAt: nil, models: [], usage: TokenUsage(input: 0), costEstimate: nil, turns: 1, userMessages: 1,
                  toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                  lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)", transcriptBytes: 0, cliVersion: nil, gitBranch: nil,
                  isSubagent: subagent, source: nil, resumeCommand: nil)
}

private func record(_ fix: FixAction, writes: [FileWrite]) -> FixRecord {
    FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: fix.id, fixLabel: fix.label, fixKind: fix.kind,
              findingID: nil, findingTitle: nil, agent: .claude, writes: writes, metrics: [], before: [], after: [])
}

@Suite(.sandboxedWrites)
struct SkillReachTests {
    // MARK: - AGENTS.md

    @Test func claudeCodeReadsAgentsMdOnlyWhereNoClaudeFileIsInTheFolderOrAbove() throws {
        let home = TestSandbox.tempDirectory("agents-md-home")
        let project = home.appending(path: "work/repo")
        try write("# Rules\n", to: project.appending(path: "AGENTS.md"))
        func reads(_ mode: String = "claude-md-or-agents-md", version: String? = "2.1.300") -> Bool {
            InstructionScanner.claudeReadsAgentsMd(in: project.path, mode: mode, version: version, home: home.path)
        }
        #expect(reads())
        #expect(reads(version: nil))
        #expect(!reads(version: "2.1.276"))
        #expect(!reads("claude-md"))
        #expect(!reads("managed-only"))
        // The user's own CLAUDE.md does not count…
        try write("# Me\n", to: home.appending(path: ".claude/CLAUDE.md"))
        #expect(reads())
        // …one in a folder above the project does, unless both kinds are asked for…
        try write("# Work\n", to: home.appending(path: "work/CLAUDE.local.md"))
        #expect(!reads())
        #expect(reads("claude-md-and-agents-md"))
        // …and so does the project's own .claude/CLAUDE.md.
        try FileManager.default.removeItem(at: home.appending(path: "work/CLAUDE.local.md"))
        try write("# Repo\n", to: project.appending(path: ".claude/CLAUDE.md"))
        #expect(!reads())
    }

    @Test func theScanListsClaudeCodeAmongAgentsMdReadersAsClaudeCodeDecides() throws {
        let home = TestSandbox.tempDirectory("agents-md-scan")
        let project = home.appending(path: "repo")
        try write("# Rules\n", to: project.appending(path: "AGENTS.md"))
        func readers(_ settings: [String: Any] = [:], version: String = "2.1.300") -> Set<AgentKind>? {
            let claude = ClaudeConfig(home: home.appending(path: ".claude"), userSettingsPath: home.appending(path: ".claude/settings.json").path,
                                      userSettings: settings)
            let codex = CodexConfig(home: home.appending(path: ".codex"), configPath: home.appending(path: ".codex/config.toml").path, text: "")
            var inv = Inventory()
            inv.agents = [claudeStatus(version)]
            InventoryScanner().scanProject(project.path, inv: &inv, installed: [.claude, .codex], claude: claude, codex: codex,
                                           addLocation: { _, _, _, _, _ in }, home: home)
            return inv.instructionFiles.first { $0.kind == .agentsMd }?.loadedBy
        }
        #expect(readers() == [.claude, .codex])
        #expect(readers(version: "2.1.200") == [.codex])
        let claudeMdOnly: [String: Any] = ["pluginConfigs": ["cc-plugin-agents-md@builtin": ["options": ["instructionFiles": "claude-md"]]]]
        #expect(readers(claudeMdOnly) == [.codex])
        // The plugin's name before 2.1.285.
        #expect(ClaudeConfig.agentsMdOptions(in: ["pluginConfigs": ["agents-md@builtin": ["options": ["instructionFiles": "claude-md"]]]])["instructionFiles"] as? String == "claude-md")
        // The option instructionFiles replaced decides until instructionFiles is set to something other than the default.
        func older(_ value: String) -> [String: Any] { ["pluginConfigs": ["cc-plugin-agents-md@builtin": ["options": ["projectInstructions": value]]]] }
        #expect(readers(older("claude")) == [.codex])
        #expect(ClaudeConfig.instructionFilesMode(instructionFiles: nil, projectInstructions: nil) == "claude-md-or-agents-md")
        #expect(ClaudeConfig.instructionFilesMode(instructionFiles: "claude-md-or-agents-md", projectInstructions: "none") == "managed-only")
        #expect(ClaudeConfig.instructionFilesMode(instructionFiles: "claude-md-and-agents-md", projectInstructions: "claude") == "claude-md-and-agents-md")
        #expect(ClaudeConfig.instructionFilesMode(instructionFiles: "unknown", projectInstructions: nil) == "claude-md-or-agents-md")
        #expect(ClaudeConfig.instructionFilesMode(instructionFiles: nil, projectInstructions: "unknown") == "claude-md")
        try write("# Claude\n", to: project.appending(path: "CLAUDE.md"))
        #expect(readers() == [.codex])
        #expect(readers(older("both")) == [.claude, .codex])
    }

    @Test func claudeCodesForecastChargesTheAgentsMdItReads() {
        let path = "/var/data/agents-only"
        var inv = Inventory()
        inv.agents = [claudeStatus(), AgentStatus(kind: .codex, homeExists: true, cliPath: nil, version: "0.172.0", homePath: "/tmp/fixture",
                                                  dataSizeBytes: 0, lastActivity: nil)]
        inv.projects = [ProjectRecord(path: path, name: "agents-only", exists: true, isGitRepo: false, agents: [:], localSkillCount: 0,
                                      localAgentCount: 0, localCommandCount: 0, localHookCount: 0, localMCPCount: 0, instructionFileCount: 1,
                                      hasProjectMCPJson: false, lastUsed: nil)]
        inv.instructionFiles = [InstructionFileRecord(kind: .agentsMd, path: path + "/AGENTS.md", projectPath: path, loadedBy: [.claude, .codex],
                                                      loadPolicy: .always, lines: 3, bytes: 1_200, tokensEstimate: 300, imports: [], missingImports: [],
                                                      description: nil, modified: nil, warnings: [], unreadable: false)]
        let home = TestSandbox.root.appending(path: "forecast-agents-home")
        let claude = ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: home, configPath: home.appending(path: "config.toml").path, text: "")
        func charged(_ inv: Inventory) -> Bool {
            let out = ContextForecaster.forecastAll(inventory: inv, sessions: SessionIndex(), bench: [:], claudeWindow: 200_000,
                                                    environment: [:], claude: claude, codex: codex)
            return out[ContextForecast.key(agent: .claude, projectPath: path)]?.items.contains { $0.path == path + "/AGENTS.md" && $0.tokens == 300 } == true
        }
        #expect(charged(inv))
        var unread = inv
        unread.instructionFiles[0].loadedBy = [.codex]
        #expect(!charged(unread))
    }

    // MARK: - Which projects are offered the links

    @Test func aProjectsSharedSkillsAreOfferedToClaudeCodeOnlyWhereItWasUsed() throws {
        let root = TestSandbox.tempDirectory("skill-reach")
        let project = root.appending(path: "app")
        try FileManager.default.createDirectory(at: project.appending(path: ".git"), withIntermediateDirectories: true)
        let shared = project.appending(path: ".agents/skills")
        var inv = Inventory()
        inv.agents = [claudeStatus()]
        inv.skills = [skill("alpha", in: shared, project: project.path, visibleTo: [.codex, .antigravity]),
                      skill("beta", in: shared, project: project.path, visibleTo: [.codex, .antigravity]),
                      // Claude Code already has a "beta" of the user's own.
                      skill("beta", in: root.appending(path: "home/.claude/skills"), project: nil, visibleTo: [.claude], scope: .user, agent: .claude)]
        func gaps(_ sessions: [SessionRecord]) -> [SkillLinks.Gap] { SkillLinks.gaps(inventory: inv, sessions: sessions) }

        #expect(gaps([]).isEmpty)
        #expect(gaps([session("old", in: project.path, daysAgo: 40)]).isEmpty)
        #expect(gaps([session("codex", in: project.path, daysAgo: 1, agent: .codex)]).isEmpty)
        #expect(gaps([session("spawned", in: project.path, daysAgo: 1, subagent: true)]).isEmpty)
        let found = gaps([session("here", in: project.path, daysAgo: 1), session("sub", in: project.path + "/src", daysAgo: 2)])
        #expect(found.map(\.project) == [project.path])
        #expect(found.first?.skills.map(\.directoryName) == ["alpha"])
        #expect(found.first?.sessions == 2)
        // A subfolder that is a repository of its own does not see the project's .claude/skills.
        try FileManager.default.createDirectory(at: project.appending(path: "vendor/lib/.git"), withIntermediateDirectories: true)
        #expect(gaps([session("nested", in: project.path + "/vendor/lib", daysAgo: 1)]).isEmpty)
        // Something already at .claude/skills/alpha, a link or a folder: nothing left to offer.
        try FileManager.default.createDirectory(at: project.appending(path: ".claude/skills/alpha"), withIntermediateDirectories: true)
        #expect(gaps([session("here", in: project.path, daysAgo: 1)]).isEmpty)
    }

    @Test func theDoctorOffersTheLinksForAProjectClaudeCodeWorksIn() async throws {
        let project = TestSandbox.tempDirectory("skill-reach-doctor").appending(path: "app")
        try write("---\nname: alpha\ndescription: d\n---\n", to: project.appending(path: ".agents/skills/alpha/SKILL.md"))
        try write("", to: project.appending(path: ".git/info/exclude"))
        var inv = Inventory()
        inv.agents = [claudeStatus()]
        inv.skills = [skill("alpha", in: project.appending(path: ".agents/skills"), project: project.path, visibleTo: [.codex, .antigravity])]
        var index = SessionIndex()
        index.sessions = [session("here", in: project.path, daysAgo: 1)]
        func reachCard() async -> DoctorFinding? {
            await DoctorEngine().diagnose(inventory: inv, sessions: index, forecasts: [:], bench: [:], disk: DiskReport())
                .first { $0.id.hasPrefix("skill.reach.claude.") }
        }
        // Opened here once: offered, without taking a place in "Next up".
        #expect(await reachCard()?.severity == .low)
        index.sessions += [session("again", in: project.path, daysAgo: 2), session("more", in: project.path, daysAgo: 3)]
        let card = try #require(await reachCard())
        #expect(card.severity == .medium && card.agent == .claude && card.disposition == .changes)
        #expect(card.title == "Claude Code can't see 1 skill in app")
        #expect(card.detail.contains("Antigravity and Codex read this skill") && card.detail.contains(".git/info/exclude"))
        guard case .linkSkills(let linked, let names)? = card.fixes.first?.kind else { Issue.record("no link fix"); return }
        #expect(linked == project.path && names == ["alpha"])

        // Applied and scanned again from disk, the skill is in Claude Code's folder too: the card is gone, and one folder
        // reached through a link is one copy, so no duplicate-skill card takes its place.
        let fix = try #require(card.fixes.first)
        let plan = try FixPlanner.plan(fix, finding: card)
        try await WriteJournal.$recorder.withValue(WriteRecorder()) { try await FixPlanner.commit(plan) }
        let claude = ClaudeConfig(home: project, userSettingsPath: project.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: project, configPath: project.appending(path: "config.toml").path, text: "")
        func scanned(_ folder: String, owner: AgentKind?, _ readers: Set<AgentKind>) -> [SkillRecord] {
            SkillScanner.scan(location: SkillLocation(url: project.appending(path: folder), scope: .project, owner: owner, visibleTo: readers,
                                                      projectPath: project.path, pluginId: nil, disabledReason: nil),
                              claude: claude, codex: codex, lock: [:]).skills
        }
        inv.skills = scanned(".agents/skills", owner: nil, [.codex, .antigravity]) + scanned(".claude/skills", owner: .claude, [.claude])
        #expect(inv.skills.filter { $0.visibleTo.contains(.claude) }.map(\.name) == ["alpha"])
        let after = await DoctorEngine().diagnose(inventory: inv, sessions: index, forecasts: [:], bench: [:], disk: DiskReport())
        #expect(!after.contains { $0.id.hasPrefix("skill.reach.") || $0.id.hasPrefix("skill.dup.") || $0.id.hasPrefix("skill.diverged.") })
    }

    // MARK: - The fix

    @Test func linksArePreviewedMadeRelativeAndUndoneWithoutTouchingTheSkills() async throws {
        let project = TestSandbox.tempDirectory("skill-links").appending(path: "app")
        for name in ["alpha", "beta"] {
            try write("---\nname: \(name)\ndescription: d\n---\n", to: project.appending(path: ".agents/skills/\(name)/SKILL.md"))
        }
        let exclude = project.appending(path: ".git/info/exclude")
        try write("# local ignores\n*.log", to: exclude)
        let fix = FixAction(label: "Link", kind: .linkSkills(project: project.path, names: ["beta", "alpha"]))
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(plan.links.map(\.target) == ["../../.agents/skills/alpha", "../../.agents/skills/beta"])
        #expect(plan.files.map(\.path) == [exclude.path])
        #expect(plan.files.first?.after == "# local ignores\n*.log\n\(SkillLinks.excludeHeader)\n/.claude/skills/alpha\n/.claude/skills/beta\n")
        #expect(!plan.changesNothing)
        #expect(ChangePreviewSheet.summaryLine(plan) == "2 links to make · 1 file would change")

        let recorder = WriteRecorder()
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        for name in ["alpha", "beta"] {
            let link = project.appending(path: ".claude/skills/\(name)").path
            #expect(SkillLinks.target(of: link) == "../../.agents/skills/\(name)")
            #expect(FileManager.default.fileExists(atPath: link + "/SKILL.md"))
        }
        // Planned again, there is nothing left to do.
        #expect(try FixPlanner.plan(fix, finding: nil).changesNothing)

        let applied = record(fix, writes: recorder.recorded)
        #expect(applied.writes.filter { $0.change == .linked }.count == 2)
        #expect(UndoExecutor.state(for: applied) == .available)
        let restore = try UndoExecutor.undo(applied)
        #expect(restore.writes.filter { $0.change == .unlinked }.count == 2)
        // The links and the folders made for them are gone, the skills are where they were, the exclude file as it was.
        #expect(!SkillLinks.isOccupied(project.appending(path: ".claude").path))
        #expect(FileManager.default.fileExists(atPath: project.appending(path: ".agents/skills/alpha/SKILL.md").path))
        #expect(try String(contentsOf: exclude, encoding: .utf8) == "# local ignores\n*.log")
        // An undo of links is not itself undone; the fix is applied again instead.
        if case .unavailable = UndoExecutor.state(for: restore) {} else { Issue.record("an undo that removed links offered its own undo") }
    }

    @Test func undoLeavesWhateverReplacedALinkAndALinkedClaudeFolderIsRefused() async throws {
        let project = TestSandbox.tempDirectory("skill-links-safety").appending(path: "app")
        for name in ["alpha", "beta"] { try write("---\nname: \(name)\n---\n", to: project.appending(path: ".agents/skills/\(name)/SKILL.md")) }
        // Outside a repository there is no exclude file to write.
        let fix = FixAction(label: "Link", kind: .linkSkills(project: project.path, names: ["alpha", "beta"]))
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(plan.files.isEmpty && plan.links.count == 2)
        let recorder = WriteRecorder()
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }

        // The person replaces one link with a folder of their own.
        let alpha = project.appending(path: ".claude/skills/alpha")
        #expect(unlink(alpha.path) == 0)
        try write("mine\n", to: alpha.appending(path: "SKILL.md"))
        let applied = record(fix, writes: recorder.recorded)
        if case .changedSinceFix = UndoExecutor.state(for: applied) {} else { Issue.record("a replaced link was not reported as changed") }
        _ = try UndoExecutor.undo(applied, force: true)
        #expect(try String(contentsOf: alpha.appending(path: "SKILL.md"), encoding: .utf8) == "mine\n")
        #expect(!SkillLinks.isOccupied(project.appending(path: ".claude/skills/beta").path))
        #expect(FileManager.default.fileExists(atPath: project.appending(path: ".agents/skills/alpha/SKILL.md").path))

        // A .claude that is itself a link would put the links in another folder, where they would point nowhere.
        let elsewhere = TestSandbox.tempDirectory("skill-links-elsewhere")
        let linked = TestSandbox.tempDirectory("skill-links-linked").appending(path: "app")
        try write("---\nname: alpha\n---\n", to: linked.appending(path: ".agents/skills/alpha/SKILL.md"))
        try FileManager.default.createSymbolicLink(atPath: linked.appending(path: ".claude").path, withDestinationPath: elsewhere.path)
        #expect(throws: FixExecutor.FixError.self) {
            try FixPlanner.plan(FixAction(label: "Link", kind: .linkSkills(project: linked.path, names: ["alpha"])), finding: nil)
        }
        // A name that is not one folder is refused before anything is planned.
        #expect(throws: FixExecutor.FixError.self) {
            try FixPlanner.plan(FixAction(label: "Link", kind: .linkSkills(project: project.path, names: ["../escape"])), finding: nil)
        }
    }

    @Test func theExcludeFileIsFoundForAWorktreeWithoutRunningGit() throws {
        let root = TestSandbox.tempDirectory("skill-links-git")
        let main = root.appending(path: "main"), tree = root.appending(path: "tree")
        try FileManager.default.createDirectory(at: main.appending(path: ".git/worktrees/tree"), withIntermediateDirectories: true)
        try write("../..\n", to: main.appending(path: ".git/worktrees/tree/commondir"))
        try write("\(tree.path)/.git\n", to: main.appending(path: ".git/worktrees/tree/gitdir"))
        try write("gitdir: \(main.path)/.git/worktrees/tree\n", to: tree.appending(path: ".git"))
        let found = try #require(SkillLinks.gitExclude(for: tree.appending(path: "packages/app").path))
        #expect(found.file == main.appending(path: ".git/info/exclude").path)
        #expect(found.topLevel == tree.path)
        #expect(SkillLinks.gitExclude(for: main.path)?.file == main.appending(path: ".git/info/exclude").path)
        #expect(SkillLinks.gitExclude(for: TestSandbox.tempDirectory("no-git").path) == nil)
        #expect(SkillLinks.escaped("odd*name ") == "odd\\*name\\ ")
    }
}
