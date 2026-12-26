import Testing
import Foundation
@testable import Herdway

// A review of the inventory scanner found eight places where what Herdway listed was not what the agent loads.
// Each test below builds the case on disk in a temporary folder — never the person's home — and asserts what
// the scanner now reports for it.

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

private func json(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

private func claudeConfig(home: URL, settings: String = "{}", state: [String: Any] = [:]) -> ClaudeConfig {
    ClaudeConfig(home: home.appending(path: ".claude"), userSettingsPath: home.appending(path: ".claude/settings.json").path,
                 userSettings: json(settings), state: state)
}

private func codexConfig(home: URL, _ text: String = "") -> CodexConfig {
    CodexConfig(home: home.appending(path: ".codex"), configPath: home.appending(path: ".codex/config.toml").path, text: text)
}

private func scanProject(_ path: URL, installed: Set<AgentKind>, claude: ClaudeConfig, codex: CodexConfig, home: URL) -> Inventory {
    var inv = Inventory()
    InventoryScanner().scanProject(path.path, inv: &inv, installed: installed, claude: claude, codex: codex,
                                   addLocation: { _, _, _, _, _ in }, home: home)
    return inv
}

@Suite(.sandboxedWrites)
struct ScanFixesTests {
    @Test func codexRemoteChecksUseOnlyTheEffectiveHeaderVariables() throws {
        let home = TestSandbox.tempDirectory("scan-codex-headers")
        let config = codexConfig(home: home, """
        [mcp_servers.docs]
        url = "https://example.invalid/mcp"
        env_http_headers = { "X-Org" = "ORG", "X-Mode" = "MODE", "Authorization" = "AUTH" }
        bearer_token_env_var = "TOKEN"
        http_headers = { "x-mode" = "test", "authorization" = "fixed" }
        """)
        let fields = MCPFields(toml: try #require(config.mcpServers["docs"]))
        #expect(fields.headers == ["X-Org": "${ORG}", "x-mode": "test", "authorization": "fixed"])
        let server = MCPScanner.record(name: "docs", fields: fields, agent: .codex, scope: .project,
            projectPath: home.path, pluginId: nil, sourceFile: config.configPath, enabled: true, enabledReason: nil)
        #expect(MCPCheckPolicy.remoteVariables(server) == ["ORG"])
    }

    @Test func malformedClaudeStateEntriesDoNotHideTheirValidNeighbors() throws {
        let home = TestSandbox.tempDirectory("scan-mixed-state")
        let state = json(#"""
        {
          "projects": {
            "/work/app": {"hasTrustDialogAccepted": true, "mcpServers": {"local":{"command":"/bin/echo"}, "bad":null}},
            "/work/broken": null
          },
          "mcpServers": {"user":{"command":"/bin/echo"}, "other":false},
          "skillUsage": {"review":{"usageCount":3}, "other":null},
          "pluginUsage": {"tools@mkt":{"usageCount":2}, "other":"invalid"}
        }
        """#)
        let config = claudeConfig(home: home, state: state)
        #expect(Set(config.projectEntries.keys) == ["/work/app"])
        let entry = config.projectEntry("/work/app") ?? [:]
        #expect(entry.bool("hasTrustDialogAccepted") == true)
        let servers = MCPScanner.claudeProjectServers(project: "/work/app", entry: entry, stateFile: config.stateFile.path,
                                                     settings: [], mcpJson: nil)
        #expect(servers.map(\.name) == ["local"])
        #expect(Set(config.userMcpServers.keys) == ["user"])
        try FileManager.default.createDirectory(at: config.home, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: state).write(to: config.stateFile)
        let policy = CapabilityPolicyScanner.read(agent: .claude, file: config.stateFile.path)
        #expect(policy.issue?.contains("mcpServers") == true)
        var inv = Inventory()
        inv.capabilityPolicies = [policy]
        inv.mcpServers = servers + MCPScanner.fromJSONMap(config.userMcpServers, agent: .claude, scope: .user,
            projectPath: nil, pluginId: nil, sourceFile: config.stateFile.path)
        inv.mcpServers += MCPScanner.fromJSONMap(["other": ["command": "/bin/echo"]], agent: .claude,
            scope: .project, projectPath: "/work/app", pluginId: nil, sourceFile: config.stateFile.path)
        #expect(inv.mcp(context: .user).first?.state.isAvailable == true)
        let project = inv.mcp(context: .project("/work/app"))
        #expect(Set(project.filter(\.state.isAvailable).map(\.server.name)) == ["user", "local"])
        #expect(project.first { $0.server.name == "other" }?.state.availability == .unknown)
        #expect(config.skillUsage["review"]?.int("usageCount") == 3)
        #expect(config.pluginUsage["tools@mkt"]?.int("usageCount") == 2)
    }

    // 1. `claude mcp add` run from `~` writes local scope into `projects["<home>"]`, and a session there reads
    // `~/.mcp.json`. The home-as-project branch returned before either was read.
    @Test func theHomeProjectKeepsItsClaudeServers() throws {
        let home = TestSandbox.tempDirectory("scan-home")
        try write(#"{"mcpServers":{"shared":{"command":"/bin/echo"}}}"#, to: home.appending(path: ".mcp.json"))
        let state: [String: Any] = [
            "mcpServers": ["user-one": ["command": "/bin/echo"]],
            "projects": [home.path: ["mcpServers": ["local-one": ["command": "/bin/echo"]]]],
        ]
        let claude = claudeConfig(home: home, state: state)
        let inv = scanProject(home, installed: [.claude], claude: claude, codex: codexConfig(home: home), home: home)

        // The user-scope server is `scanClaudeUser`'s to list; read here as well it would be counted twice.
        #expect(Set(inv.mcpServers.map(\.name)) == ["local-one", "shared"])
        #expect(inv.mcpServers.allSatisfy { $0.scope == .project && $0.projectPath == home.path })
        #expect(inv.mcpServers.first { $0.name == "local-one" }?.sourceFile == claude.stateFile.path)
        #expect(inv.mcpServers.first { $0.name == "shared" }?.sourceFile == home.appending(path: ".mcp.json").path)
    }

    @Test func theHomeProjectReadsNoClaudeServersWithoutClaudeCode() throws {
        let home = TestSandbox.tempDirectory("scan-home-noclaude")
        try write(#"{"mcpServers":{"shared":{"command":"/bin/echo"}}}"#, to: home.appending(path: ".mcp.json"))
        let inv = scanProject(home, installed: [.codex], claude: claudeConfig(home: home), codex: codexConfig(home: home), home: home)
        #expect(inv.mcpServers.isEmpty)
    }

    // 2. A project role with no `config_file` is in the project's own config.toml, not the user's.
    @Test func aProjectCodexRoleWithoutAConfigFilePointsAtTheProjectConfig() throws {
        let dir = TestSandbox.tempDirectory("scan-codex-role")
        let project = dir.appending(path: "repo")
        let codex = codexConfig(home: dir, "[agents.reviewer]\ndescription = \"user\"\n")
        let projectRoles = SubAgentScanner.scanCodex(config: codex, projectPath: project.path,
                                                     projectDoc: TOMLParser.parse("[agents.reviewer]\ndescription = \"project\"\n"))
        let userRoles = SubAgentScanner.scanCodex(config: codex, projectPath: nil, projectDoc: nil)
        let p = try #require(projectRoles.first), u = try #require(userRoles.first)
        #expect(p.path == project.appending(path: ".codex/config.toml").path)
        #expect(u.path == codex.configPath)
        #expect(p.id != u.id)
    }

    // 3. The manifest's `agents` and `commands` replace the default folders, and its `hooks` and `mcpServers`
    // load beside the defaults (Claude Code 2.1.280). The counts and the inventory must say the same thing.
    @Test func aClaudePluginsManifestPathsFeedTheInventoryAndTheCounts() throws {
        let home = TestSandbox.tempDirectory("scan-claude-plugin")
        let vd = home.appending(path: ".claude/plugins/cache/mkt/plug/1.0.0")
        try write(#"{"name":"plug","version":"1.0.0","agents":"./custom-agents","commands":"./cmds","hooks":"./extra/hooks.json","mcpServers":"./servers.json"}"#,
                  to: vd.appending(path: ".claude-plugin/plugin.json"))
        func agent(_ name: String) -> String { "---\nname: \(name)\ndescription: d\n---\nBody\n" }
        try write(agent("shadowed"), to: vd.appending(path: "agents/shadowed.md"))
        try write(agent("helper"), to: vd.appending(path: "custom-agents/helper.md"))
        try write("Shadowed\n", to: vd.appending(path: "commands/shadowed.md"))
        try write("Go\n", to: vd.appending(path: "cmds/go.md"))
        try write(#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"echo a"}]}]}}"#, to: vd.appending(path: "hooks/hooks.json"))
        try write(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo b"}]}]}}"#, to: vd.appending(path: "extra/hooks.json"))
        try write(#"{"mcpServers":{"one":{"command":"/bin/echo"}}}"#, to: vd.appending(path: ".mcp.json"))
        try write(#"{"mcpServers":{"two":{"command":"/bin/echo"}}}"#, to: vd.appending(path: "servers.json"))

        let claude = claudeConfig(home: home, settings: #"{"enabledPlugins":{"plug@mkt":true}}"#)
        var inv = Inventory()
        InventoryScanner().scanClaudePlugins(&inv, claude: claude, projects: [])

        #expect(inv.subagents.map(\.name) == ["helper"])
        #expect(inv.commands.map(\.name) == ["go"])
        var usage = UsageSignals()
        usage.commandUsage[UsageSignals.agentKey(agent: .claude, name: "go")] = (2, nil)
        usage.commandUsage[UsageSignals.agentKey(agent: .claude, name: "plug:go")] = (7, nil)
        #expect(UsageAggregator.apply(usage: usage, to: inv).commands.first?.usageCount == 7)
        #expect(Set(inv.hooks.map(\.event)) == ["PreToolUse", "Stop"])
        #expect(Set(inv.mcpServers.map(\.name)) == ["one", "two"])
        let record = try #require(inv.plugins.first { $0.identifier == "plug@mkt" })
        #expect(record.agentCount == inv.subagents.count)
        #expect(record.commandCount == inv.commands.count)
        #expect(record.hookCount == inv.hooks.count)
        #expect(record.mcpServerCount == inv.mcpServers.count)
    }

    @Test func aManifestNamingTheStandardHooksFileLoadsItOnce() throws {
        let root = TestSandbox.tempDirectory("scan-plugin-hooks-once")
        try write(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo b"}]}]}}"#, to: root.appending(path: "hooks/hooks.json"))
        let sources = PluginScanner.hookSources(in: root, manifest: ["hooks": "./hooks/hooks.json"])
        #expect(sources.count == 1)
    }

    // 4. A project's `.codex/hooks.json` is under `[features] hooks` and the project's trust, like its servers.
    @Test func projectCodexHooksFollowTheFeatureSwitchAndTrust() throws {
        let dir = TestSandbox.tempDirectory("scan-codex-hooks")
        let project = dir.appending(path: "repo")
        try write(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo done"}]}]}}"#, to: project.appending(path: ".codex/hooks.json"))
        let trust = "[projects.\"\(project.path)\"]\ntrust_level = \"trusted\"\n"
        func enabled(_ toml: String) -> [Bool] {
            scanProject(project, installed: [.codex], claude: claudeConfig(home: dir), codex: codexConfig(home: dir, toml), home: dir).hooks.map(\.enabled)
        }
        #expect(enabled("") == [false])
        #expect(enabled(trust) == [true])
        #expect(enabled("[features]\nhooks = false\n\n" + trust) == [false])
    }

    // 5. OpenCode reads a root CLAUDE.md when there is no AGENTS.md, with or without Claude Code.
    @Test func aProjectClaudeMdIsRecordedForOpenCodeAlone() throws {
        let dir = TestSandbox.tempDirectory("scan-claude-md")
        let project = dir.appending(path: "repo")
        try write("# Rules\n", to: project.appending(path: "CLAUDE.md"))
        let claude = claudeConfig(home: dir), codex = codexConfig(home: dir)

        let forOpenCode = scanProject(project, installed: [.opencode], claude: claude, codex: codex, home: dir).instructionFiles
        #expect(forOpenCode.map(\.path) == [project.appending(path: "CLAUDE.md").path])
        #expect(forOpenCode.first?.loadedBy == [.opencode])

        let forBoth = scanProject(project, installed: [.claude, .opencode], claude: claude, codex: codex, home: dir).instructionFiles
        #expect(forBoth.filter { $0.path.hasSuffix("/CLAUDE.md") }.count == 1)
        #expect(forBoth.first?.loadedBy == [.claude, .opencode])

        // Nobody reads it: not listed, as before.
        #expect(scanProject(project, installed: [.codex], claude: claude, codex: codex, home: dir).instructionFiles.isEmpty)
    }

    // 6. A cached version describes the binary it was cached for, and nothing else.
    @Test func aCachedVersionIsOnlyTheBinarysItWasCachedFor() {
        let entry = InventoryScanner.VersionCacheEntry(binary: "/usr/local/bin/codex", mtime: nil, version: "0.148.0")
        #expect(InventoryScanner.cachedVersion(entry, for: "/usr/local/bin/codex") == "0.148.0")
        #expect(InventoryScanner.cachedVersion(entry, for: nil) == nil)
        #expect(InventoryScanner.cachedVersion(entry, for: "/opt/homebrew/bin/codex") == nil)
        #expect(InventoryScanner.cachedVersion(entry, for: "/Applications/Cursor.app") == nil)
        #expect(InventoryScanner.cachedVersion(nil, for: "/usr/local/bin/codex") == nil)
    }

    // 7. A dangling link in a skills folder is a broken symlink, and the Doctor says so.
    @Test func aDanglingSkillLinkIsABrokenSymlinkFinding() async throws {
        let dir = TestSandbox.tempDirectory("scan-broken-link")
        let skills = dir.appending(path: "skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        let link = skills.appending(path: "gone")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir.appending(path: "elsewhere/gone"))

        let loc = SkillLocation(url: skills, scope: .user, owner: .claude, visibleTo: [.claude], projectPath: nil, pluginId: nil, disabledReason: nil)
        let r = SkillScanner.scan(location: loc, claude: claudeConfig(home: dir), codex: codexConfig(home: dir), lock: [:])
        #expect(r.skills.count == 1)
        #expect(r.skills.first?.configuration(for: .claude).availability == .unavailable)
        #expect(r.strays.map(\.reason) == [SkillScanner.brokenSymlinkReason])
        let stray = try #require(r.strays.first)

        var inv = Inventory()
        inv.strays = r.strays
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport())
        let f = try #require(findings.first { $0.id == "skill.brokenlink.\(stray.path)" })
        #expect(f.title == "Broken symlink: gone")
        #expect(f.fixes.contains { if case .trash(let p) = $0.kind { p == stray.path } else { false } })
        #expect(!findings.contains { $0.id == "stray.\(stray.path)" })
    }

    // 8. Only a marketplace cache names its folders after versions.
    @Test func aLocalCursorPluginHasNoFolderVersion() throws {
        let dir = TestSandbox.tempDirectory("scan-plugin-version")
        let local = dir.appending(path: ".cursor/plugins/local/my-plugin")
        try write(#"{"name":"my-plugin"}"#, to: local.appending(path: "plugin.json"))
        let cached = dir.appending(path: ".codex/plugins/cache/mkt/tool/2.3.4")
        try write(#"{"name":"tool"}"#, to: cached.appending(path: ".codex-plugin/plugin.json"))

        let localRecord = PluginScanner.record(root: local, agent: .cursor, identifier: "my-plugin@local", marketplace: "local", scope: .user, projectPath: nil,
                                               installLocation: "~/.cursor/plugins/local", enabled: true, enabledScope: .user)
        let cachedRecord = PluginScanner.record(root: cached, agent: .codex, identifier: "tool@mkt", marketplace: "mkt", scope: .user, projectPath: nil,
                                                installLocation: "~/.codex/plugins/cache", enabled: true, enabledScope: .user)
        #expect(localRecord.version == nil)
        #expect(cachedRecord.version == "2.3.4")
    }

    @Test func instructionFileDedupPreservesProjectMetadataAndGlobalOpenCodeForecast() throws {
        let dir = TestSandbox.tempDirectory("instr-dedup")
        let projectA = dir.appending(path: "repoA")
        let projectB = dir.appending(path: "repoB")
        try FileManager.default.createDirectory(at: projectA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectB, withIntermediateDirectories: true)
        let claudeMd = projectA.appending(path: "CLAUDE.md")
        let lines = (0..<210).map { "Rule line \($0)" }.joined(separator: "\n") + "\n@missing-guide.md\n"
        try write(lines, to: claudeMd)

        var opencodeRec = try #require(InstructionScanner.record(claudeMd, kind: .opencodeInstruction, loadedBy: [.opencode], projectPath: nil))
        opencodeRec.isGlobalOpenCodeInstruction = true
        let projectRec = try #require(InstructionScanner.record(claudeMd, kind: .claudeMd, loadedBy: [.claude], projectPath: projectA.path))

        let merged = InventoryScanner.mergeInstructionFiles([opencodeRec, projectRec])
        #expect(merged.count == 1)
        let rec = try #require(merged.first)
        #expect(rec.kind == .claudeMd)
        #expect(rec.projectPath == projectA.path)
        #expect(rec.loadedBy == [.claude, .opencode])
        #expect(!rec.warnings.isEmpty, "200-line warning must survive deduplication")
        #expect(rec.missingImports == ["missing-guide.md"], "Claude @imports must survive deduplication")
        #expect(rec.isGlobalOpenCodeInstruction == true)

        var inv = Inventory()
        inv.instructionFiles = merged
        var cache = ContextForecaster.FileTokenCache()
        let forecastA = ContextForecaster.projectItems(agent: .opencode, project: projectA.path, inv: inv, bench: [:],
                                                       claude: ClaudeConfig(), codex: CodexConfig(), claudeWindow: 200_000, cache: &cache).items
        let forecastB = ContextForecaster.projectItems(agent: .opencode, project: projectB.path, inv: inv, bench: [:],
                                                       claude: ClaudeConfig(), codex: CodexConfig(), claudeWindow: 200_000, cache: &cache).items
        #expect(forecastA.filter { $0.path == claudeMd.path }.count == 1)
        #expect(forecastB.filter { $0.path == claudeMd.path }.count == 1)
    }

    @Test func projectAssemblerAttachesPrivatePrefixAndRootUnreadableFiles() {
        let projectPath = "/tmp/herdway-unreadable-proj"
        var inv = Inventory()
        inv.instructionFiles = [
            InstructionFileRecord(kind: .claudeMd, path: projectPath + "/CLAUDE.md", projectPath: projectPath,
                                  loadedBy: [.claude], loadPolicy: .always, lines: 1, bytes: 10, tokensEstimate: 3,
                                  imports: [], missingImports: [], description: nil, modified: nil, warnings: [])
        ]
        inv.io = ScanIOReport(unreadable: [
            GuardedIO.Attempt(path: "/private" + projectPath + "/.claude/rules/secret.md", seconds: 0.1, outcome: .failed("EACCES")),
            GuardedIO.Attempt(path: "/private" + projectPath, seconds: 0.1, outcome: .failed("EACCES"))
        ])
        let projects = ProjectAssembler.assemble(inventory: inv, sessions: SessionIndex(), includeTemporary: true,
                                                 claude: claudeConfig(home: TestSandbox.tempDirectory("pa-home")),
                                                 codex: codexConfig(home: TestSandbox.tempDirectory("pa-codex")))
        let proj = projects.first { $0.path == projectPath }
        #expect(proj != nil)
        #expect(proj?.unreadableFiles.contains("/private" + projectPath + "/.claude/rules/secret.md") == true)
        #expect(proj?.unreadableFiles.contains("/private" + projectPath) == true)
    }

    @Test func claudeSettingsEnvMCPTimeoutIsClassifiedAsSettingsNotLoginShell() throws {
        let home = TestSandbox.tempDirectory("switches-mcp-timeout")
        let claude = claudeConfig(home: home, settings: #"{"env":{"MCP_TIMEOUT":"60000"}}"#)
        let codex = codexConfig(home: home)
        let server = MCPScanner.record(name: "docs", fields: MCPFields(json: ["command": "/bin/echo"]), agent: .claude,
                                       scope: .user, projectPath: nil, pluginId: nil, sourceFile: home.appending(path: ".claude.json").path,
                                       enabled: true, enabledReason: nil)
        var inv = Inventory()
        inv.agents = [AgentStatus(kind: .claude, homeExists: true, cliPath: "/usr/bin/true", version: "2.1.272",
                                  homePath: claude.home.path, dataSizeBytes: 0, lastActivity: nil)]
        inv.mcpServers = [server]
        let rows = SwitchInventory.build(inventory: inv, sessions: SessionIndex(), bench: [:], forecasts: [:],
                                         claude: claude, codex: codex, environment: [:])
        let row = try #require(rows.first { $0.key == "MCP_TIMEOUT · docs" })
        #expect(row.configured == "60 s")
        #expect(row.sourceFile == claude.userSettingsPath)
        #expect(row.note?.contains("environment variable, not a settings key") != true)
    }
}
