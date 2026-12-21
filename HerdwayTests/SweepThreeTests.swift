import Testing
import Foundation
@testable import Herdway

/// Regressions for the third bug sweep (2026-09-07). Each test states the shape of the input that was
/// mishandled — a number an agent wrote that Swift cannot convert, a path spelling macOS hides, a line
/// ending Swift does not split on — rather than a synthetic minimum.

// MARK: - Numbers an agent wrote that `Int(_:)` cannot take
//
// `Int(Double)` traps on a value that is not finite or that falls outside `Int`'s range. Every number
// converted below came out of a file Herdway does not write: `1e300` is valid JSON and valid TOML, and TOML
// spells infinity as a literal. The sweep before this one fixed the same class in the parsers and left the
// consumers; these are the consumers.

@Suite(.sandboxedWrites)
struct UnboundedNumberSweepTests {
    @Test func clampedIntSurvivesEveryValueAFileCanHold() {
        #expect(Double.infinity.clampedInt == Int.max)
        #expect((-Double.infinity).clampedInt == Int.min)
        #expect(Double.nan.clampedInt == 0)
        #expect(1e300.clampedInt == Int.max)
        #expect((-1e300).clampedInt == Int.min)
        #expect(120.0.clampedInt == 120)
        #expect((-2.9).clampedInt == -2)   // truncates towards zero, as `Int(_:)` does
    }

    /// `~/.claude.json` carries `totalCostUSD` for a session, and nothing bounds it.
    @Test func costFormattingSurvivesAnUnboundedTotal() {
        #expect(Format.usd(.nan) == "—")
        #expect(Format.usd(.infinity) == "—")
        #expect(!Format.usd(1e300).isEmpty)
        // The ordinary path is unchanged: whole dollars above 10, cents below it.
        #expect(Format.usd(1234.4) == "$1,234")
        #expect(Format.usd(9.5) == "$9.50")
    }

    /// `settings.json` is hand-edited, and `"cleanupPeriodDays": 1e300` used to trap inside `Int(Double)`
    /// rather than being rejected the way every other JSON read rejects it.
    @Test func settingsIntegersRejectWhatIsNotOne() {
        func config(_ value: Any) -> ClaudeConfig {
            ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x/settings.json",
                         userSettings: ["cleanupPeriodDays": value])
        }
        #expect(config(1e300).userInt("cleanupPeriodDays") == nil)
        #expect(config(45).userInt("cleanupPeriodDays") == 45)
        #expect(config(45.0).userInt("cleanupPeriodDays") == 45)
        #expect(config(1e300).cleanupPeriodDays == 30)   // falls back to Claude Code's default
    }

    /// TOML spells infinity as a literal, so `startup_timeout_sec = -inf` is a file a user can write.
    @Test func mcpTimeoutsSurviveANonFiniteConfiguredValue() {
        for literal in ["-inf", "inf", "1e300", "-1e300"] {
            let doc = TOMLParser.parse("[mcp_servers.x]\ncommand = \"/bin/echo\"\nstartup_timeout_sec = \(literal)\n")
            let table = doc.value(at: ["mcp_servers", "x"])?.table ?? [:]
            let server = MCPScanner.record(name: "x", fields: MCPFields(toml: table), agent: .codex, scope: .user,
                                           projectPath: nil, pluginId: nil, sourceFile: "/x/config.toml", enabled: true, enabledReason: nil)
            #expect(server.startupTimeoutSec != nil)
            // The description is rendered into the Doctor finding and into the switch row.
            #expect(!MCPStartupTimeout(server: server).description.isEmpty)
        }
    }

    /// The quota card, the Doctor finding and the merge key all take the percentage and the window length
    /// straight out of the vendor's own cache.
    @Test func quotaWindowsSurviveUnboundedNumbers() {
        let windows = QuotaReader.parseCodexRateLimits(["limit_id": "codex",
                                                        "primary": ["used_percent": 1e300, "window_minutes": 1e300]],
                                                       fetchedAt: Date(), source: "s")
        #expect(windows.count == 1)
        #expect(!(windows.first?.key.isEmpty ?? true))
        #expect(windows.first?.usedPercent.clampedInt == Int.max)

        let claude = QuotaReader.parseClaude(["utilization": ["limits": [["kind": "session", "group": "session", "percent": 1e300]]]], source: "s")
        #expect(claude.first?.usedPercent == 1e300)
        #expect(claude.first?.severity == .high)
    }

    /// `skillListingBudgetFraction` multiplies the window before it becomes a character budget.
    @Test func skillListingBudgetSurvivesAnUnboundedFraction() {
        var inv = Inventory()
        inv.projects = [ProjectRecord(path: "/p", name: "p", exists: true, isGitRepo: false, agents: [:], localSkillCount: 0,
                                      localAgentCount: 0, localCommandCount: 0, localHookCount: 0, localMCPCount: 0,
                                      instructionFileCount: 0, hasProjectMCPJson: false, lastUsed: nil)]
        var cache = ContextForecaster.FileTokenCache()
        let claude = ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x/settings.json",
                                  userSettings: ["skillListingBudgetFraction": 1e300])
        let items = ContextForecaster.projectItems(agent: .claude, project: "/p", inv: inv, bench: [:], claude: claude,
                                                   codex: CodexConfig(home: FS.home, configPath: "/x", text: ""),
                                                   claudeWindow: 200_000, cache: &cache)
        #expect(items.budgetChars == Int.max)
    }
}

// MARK: - The `/private` prefix macOS hides
//
// A record carries the path the scan walked, which is `standardizedFileURL` of the spelling an agent's config
// used; `ProjectRecord.path` is that with the `/private` prefix dropped as well. `~/.claude.json` and
// `~/.codex/config.toml` on this Mac both hold `/private/tmp/…` and `/private/var/folders/…` projects, and an
// exact compare reported every one of them as having no local configuration at all.

@Suite(.sandboxedWrites)
struct PrivatePathSweepTests {
    @Test func matchesAcceptsTheSpellingTheScanRecorded() {
        #expect(ProjectAssembler.matches("/private/tmp/p", project: "/tmp/p"))
        #expect(ProjectAssembler.matches("/tmp/p", project: "/tmp/p"))
        #expect(ProjectAssembler.matches("/private/var/folders/a/T/p", project: "/var/folders/a/T/p"))
        #expect(!ProjectAssembler.matches("/private/tmp/other", project: "/tmp/p"))
        #expect(!ProjectAssembler.matches(nil, project: "/tmp/p"))
        // A `/private` path that is not one of the hidden roots is its own project.
        #expect(!ProjectAssembler.matches("/private/other/p", project: "/other/p"))
    }

    @Test func localConfigurationCountsReachAPrivateProject() {
        var inv = Inventory()
        let raw = "/private/tmp/p"
        inv.instructionFiles = [instruction(raw + "/CLAUDE.md", project: raw)]
        inv.mcpServers = [server(project: raw)]
        inv.skills = [skill(project: raw)]
        let projects = ProjectAssembler.assemble(inventory: inv, sessions: SessionIndex(), includeTemporary: true)
        let p = projects.first { $0.path == "/tmp/p" }
        #expect(p != nil)
        #expect(p?.instructionFileCount == 1)
        #expect(p?.localMCPCount == 1)
        #expect(p?.localSkillCount == 1)
    }

    @Test func projectCountsCombineAliasesAndExcludeGlobalAndManagedItems() throws {
        let path = "/tmp/fixture", alias = "/private" + path, managed = "/fixture/managed"
        var inv = Inventory()
        inv.skills = [skill(project: alias), skill(project: path), skill(project: managed), InventoryFixture.skill("global")]
        inv.subagents = [InventoryFixture.subAgent("review")]
        inv.subagents[0].projectPath = path
        inv.commands = [InventoryFixture.command(1)]
        inv.commands[0].projectPath = alias
        inv.hooks = [InventoryFixture.hook(0)]
        inv.hooks[0].projectPath = path
        inv.mcpServers = [server(project: alias), server(project: "/fixture/other")]
        inv.instructionFiles = [instruction(path + "/CLAUDE.md", project: path)]
        var index = SessionIndex()
        index.managedProjectPaths = [managed]
        let rows = assemble(inv, sessions: index)
        #expect(rows.map(\.path) == ["/fixture/other", path])
        let project = try #require(rows.first { $0.path == path })
        #expect(project.localSkillCount == 2)
        #expect(project.localAgentCount == 1)
        #expect(project.localCommandCount == 1)
        #expect(project.localHookCount == 1)
        #expect(project.localMCPCount == 1)
        #expect(project.instructionFileCount == 1)
        #expect(rows.first?.localSkillCount == 0)
    }

    @Test func unreadableFilesKeepFirstSeenOrderAcrossNestedProjects() {
        let root = "/fixture/app", child = root + "/lib"
        let rules = child + "/CLAUDE.md", config = child + "/.mcp.json"
        var inv = Inventory()
        inv.skills = [skill(project: root)]
        inv.instructionFiles = [instruction(rules, project: child)]
        inv.instructionFiles[0].unreadable = true
        inv.io.unreadable = [config, rules, config, root + "-other/CLAUDE.md"].map {
            GuardedIO.Attempt(path: $0, seconds: 0, outcome: .failed("fixture"))
        }
        let rows = assemble(inv, sessions: SessionIndex())
        #expect(rows.map(\.path) == [root, child])
        #expect(rows.first?.unreadableFiles == [config, rules])
        #expect(rows.last?.unreadableFiles == [rules, config])
    }

    private func assemble(_ inv: Inventory, sessions: SessionIndex) -> [ProjectRecord] {
        let home = URL(fileURLWithPath: "/fixture")
        return ProjectAssembler.assemble(inventory: inv, sessions: sessions, includeTemporary: true,
            claude: ClaudeConfig(home: home, userSettingsPath: "/fixture/settings.json", userSettings: [:], state: [:]),
            codex: CodexConfig(home: home, configPath: "/fixture/config.toml", text: ""))
    }

    /// The forecast is where this cost the most: a `/private` project's preflight held the vendor baseline
    /// and nothing else — no CLAUDE.md, no skills, no MCP schemas — while the Projects view beside it listed
    /// every one of them.
    @Test func theForecastSeesAPrivateProjectsOwnFiles() {
        var inv = Inventory()
        let raw = "/private/tmp/p"
        inv.instructionFiles = [instruction(raw + "/CLAUDE.md", project: raw)]
        inv.mcpServers = [server(project: raw)]
        inv.skills = [skill(project: raw)]
        var cache = ContextForecaster.FileTokenCache()
        let items = ContextForecaster.projectItems(agent: .claude, project: "/tmp/p", inv: inv, bench: [:],
                                                   claude: ClaudeConfig(home: FS.home.appending(path: ".claude"), userSettingsPath: "/x", userSettings: [:]),
                                                   codex: CodexConfig(home: FS.home, configPath: "/x", text: ""),
                                                   claudeWindow: 200_000, cache: &cache)
        #expect(items.items.contains { $0.category == .instructions && $0.path == raw + "/CLAUDE.md" })
        #expect(items.items.contains { $0.category == .mcpTools && $0.label.contains("srv") })
        #expect(items.items.contains { $0.category == .skills && $0.label == "local-skill" })
    }

    private func instruction(_ path: String, project: String) -> InstructionFileRecord {
        InstructionFileRecord(kind: .claudeMd, path: path, projectPath: project, loadedBy: [.claude], loadPolicy: .always,
                              lines: 10, bytes: 100, tokensEstimate: 40, imports: [], missingImports: [], description: nil,
                              modified: nil, warnings: [])
    }

    private func server(project: String) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .project, projectPath: project, pluginId: nil, name: "srv", transport: .stdio,
                        command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true,
                        enabledReason: nil, sourceFile: project + "/.mcp.json", startupTimeoutSec: nil, toolTimeoutSec: nil,
                        toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0,
                        outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    private func skill(project: String) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .project, visibleTo: [.claude], projectPath: project, pluginId: nil,
                    name: "local-skill", directoryName: "local-skill", description: "d", whenToUse: nil,
                    path: project + "/.claude/skills/local-skill", skillFilePath: project + "/.claude/skills/local-skill/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 10, bodyTokensEstimate: 1, descriptionTokensEstimate: 1,
                    frontmatter: [:], disableModelInvocation: false, userInvocable: true, allowedTools: [], model: nil,
                    contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil,
                    isGitRepo: false, gitRemote: nil, hasHashManifest: false, contentHash: "h", modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [], security: SecuritySummary(), frontmatterError: nil)
    }
}

// MARK: - CRLF
//
// Swift matches a line separator by grapheme cluster and CRLF is one, so `split(separator: "\n")` returns a
// whole CRLF file as a single line. An instruction file written on Windows therefore had one line however
// long it was, could never trip the over-200-lines warning, and gave `claudeImports` nothing to skip.

@Suite(.sandboxedWrites)
struct CRLFSweepTests {
    private func write(_ text: String, name: String = "CLAUDE.md") throws -> URL {
        let dir = TestSandbox.tempDirectory("crlf")
        let url = dir.appending(path: name)
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test func linesAreCountedInACRLFFile() throws {
        let body = (1...250).map { "line \($0)" }.joined(separator: "\r\n")
        let url = try write(body)
        let r = try #require(InstructionScanner.record(url, kind: .claudeMd, loadedBy: [.claude], projectPath: nil))
        #expect(r.lines == 250)
        #expect(r.warnings.contains { $0.contains("250 lines") })
        // The byte count stays the file's own, carriage returns included.
        #expect(r.bytes == body.utf8.count)
    }

    /// A fenced block is skipped only if there are lines to skip. With the file read as one line, every
    /// `@path` inside an example block was reported as an import — and then as a missing one.
    @Test func fencedCodeIsSkippedInACRLFFile() throws {
        let text = "Real: @docs/real.md\r\n```\r\n@docs/example.md\r\n```\r\n"
        try Data(text.utf8).write(to: TestSandbox.tempDirectory("crlf").appending(path: "x.md"))
        #expect(InstructionScanner.claudeImports(in: text.replacingOccurrences(of: "\r\n", with: "\n")) == ["docs/real.md"])

        let url = try write(text)
        let r = try #require(InstructionScanner.record(url, kind: .claudeMd, loadedBy: [.claude], projectPath: nil))
        #expect(r.imports == ["docs/real.md"])
        #expect(r.missingImports == ["docs/real.md"])
    }

    /// The drift finding compares the two files line by line. With CRLF unsplit, the per-line trim never ran
    /// and two files with the same text but different line endings were reported as drifted apart.
    @Test func lineEndingsAloneAreNotDrift() throws {
        let dir = TestSandbox.tempDirectory("drift")
        let claudeURL = dir.appending(path: "CLAUDE.md")
        let agentsURL = dir.appending(path: "AGENTS.md")
        try Data("Rule one\r\nRule two\r\n".utf8).write(to: claudeURL)
        try Data("Rule one\nRule two\n".utf8).write(to: agentsURL)
        let files = [InstructionFileRecord(kind: .claudeMd, path: claudeURL.path, projectPath: dir.path, loadedBy: [.claude],
                                           loadPolicy: .always, lines: 2, bytes: 20, tokensEstimate: 4, imports: [], missingImports: [],
                                           description: nil, modified: nil, warnings: []),
                     InstructionFileRecord(kind: .agentsMd, path: agentsURL.path, projectPath: dir.path, loadedBy: [.codex],
                                           loadPolicy: .always, lines: 2, bytes: 18, tokensEstimate: 4, imports: [], missingImports: [],
                                           description: nil, modified: nil, warnings: [])]
        #expect(DoctorEngine.driftFindings(files: files).isEmpty)
    }
}

// MARK: - OpenCode child sessions
//
// The session table carries `parent_id`. It was read only to set `isSubagent`, so the record claimed to be a
// spawned run while `isChild` — which the roll-up, the quota attribution and the Sessions filter all go by —
// stayed false: the child was listed as a session of its own, its tokens were never folded into its parent,
// and the quota card called it a run of a session that started before the window.

@Suite(.sandboxedWrites)
struct OpenCodeParentSweepTests {
    @Test func aChildSessionNamesItsParent() throws {
        let sqlite = "/usr/bin/sqlite3"
        try #require(FileManager.default.isExecutableFile(atPath: sqlite), "sqlite3 is needed to build the fixture")
        let db = TestSandbox.tempDirectory("opencode").appending(path: "opencode.db")
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let sql = """
        CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER,
                              model TEXT, agent TEXT, cost REAL, tokens_input INTEGER, tokens_output INTEGER,
                              tokens_reasoning INTEGER, tokens_cache_read INTEGER, tokens_cache_write INTEGER, parent_id TEXT);
        INSERT INTO session VALUES ('root', '/p', 'root', \(now), \(now), 'm', 'build', 1.0, 100, 10, 0, 0, 0, NULL);
        INSERT INTO session VALUES ('kid', '/p', 'kid', \(now), \(now), 'm', 'build', 0.5, 40, 5, 0, 0, 0, 'root');
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: sqlite)
        proc.arguments = [db.path, sql]
        try proc.run()
        proc.waitUntilExit()
        try #require(proc.terminationStatus == 0)

        let (rows, _) = OpenCodeSessionsReader.sessions(db: db, cutoff: Date().addingTimeInterval(-86_400))
        #expect(rows.count == 2)
        let kid = try #require(rows.first { $0.sessionId == "kid" })
        #expect(kid.parentSessionId == "root")
        #expect(SessionRelationships.parent(of: kid)?.recordID == "opencode|root")
        #expect(SessionRelationships.build(rows).runs["opencode|root"] == [kid.id])
        #expect(kid.isChild)
        #expect(kid.resumeCommand == nil, "a spawned run cannot be resumed on its own")
        let root = try #require(rows.first { $0.sessionId == "root" })
        #expect(!root.isChild)

        // It rolls up like every other agent's runs, and the quota attribution shows one group, not two.
        let rolled = SessionIndexer.rollUpChildren(rows)
        let parent = try #require(rolled.first { $0.sessionId == "root" })
        #expect(parent.childCount == 1)
        #expect(parent.childUsage.total == 45)
        let groups = RunTree.groups(rows)
        #expect(groups.count == 1)
        #expect(groups.first?.rootIsOrphan == false)
    }
}
