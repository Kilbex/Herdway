import Foundation
import Testing
@testable import Herdway

// The forecast's Claude skill listing is `ClaudeSkillListing` — Claude Code 2.1.280's own assembly — and no longer
// the model that type was written to replace. That model charged `name + 4 + description`, counted no joins,
// charged a `skillOverrides: name-only` skill its whole description, ignored `SLASH_COMMAND_TOOL_CHAR_BUDGET`,
// and so raised (or missed) the Doctor's "N skill descriptions are silently dropped" over a listing Claude Code
// does not build.

@Suite(.sandboxedWrites)
struct ClaudeSkillListingForecastTests {
    private func skill(_ name: String, description: String, whenToUse: String? = nil, usage: Int = 0,
                       state: EnabledState = .enabled) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: description, whenToUse: whenToUse,
                    path: "/fixture/skills/\(name)", skillFilePath: "/fixture/skills/\(name)/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                    descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                    scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                    gitRemote: nil, hasHashManifest: false, contentHash: name, modified: nil,
                    usageCount: usage, lastUsed: nil, enabledState: state, issues: [],
                    security: SecuritySummary(), frontmatterError: nil,
                    usageSummary: SkillUsageSummary(assigned: [SkillUse(agent: .claude, name: name, source: .nativeCounter, count: usage, last: nil)]))
    }

    @Test func unassignedUsageMakesTheDropOrderAnExplicitEstimate() {
        var unknown = skill("unknown", description: String(repeating: "x", count: 200))
        unknown.usageSummary = nil
        unknown.usageCount = 9_999 // An old cache must not provide a qualified ranking.
        let result = items([unknown], settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "30"]])
        #expect(result.usageOrderUncertain)
        #expect(result.items.filter { $0.category == .skills }.allSatisfy { $0.note?.contains("usage order is unavailable or unassigned") == true })
    }

    /// `disableBundledSkills` unless a test is about the bundled entry, so each listing is only the fixture's.
    private func items(_ skills: [SkillRecord], settings: [String: Any] = [:], bundled: Bool = false) -> ContextForecaster.ProjectItems {
        let dir = TestSandbox.tempDirectory("claude-listing")
        var s = settings
        if !bundled { s["disableBundledSkills"] = true }
        var inv = Inventory()
        inv.skills = skills
        var cache = ContextForecaster.FileTokenCache()
        return ContextForecaster.projectItems(
            agent: .claude, project: "/fixture/p", inv: inv, bench: [:],
            claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: s),
            codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
            claudeWindow: 200_000, cache: &cache)
    }

    private func skillItem(_ r: ContextForecaster.ProjectItems, _ label: String) -> ContextItem? {
        r.items.first { $0.category == .skills && $0.label == label }
    }

    /// A `name-only` skill is listed as `- name`, whatever its description, and is never "dropped" or "truncated".
    @Test func aNameOnlySkillIsChargedItsBareName() throws {
        let long = String(repeating: "x", count: 2_000)
        let quiet = skill("fixture-quiet", description: long, state: .restricted(reason: "skillOverrides: name-only"))
        let plain = skill("fixture-plain", description: "Does one thing.")
        let r = items([quiet, plain])
        // "- fixture-quiet" + "\n" + "- fixture-plain: Does one thing."
        #expect(r.listingChars == ("- fixture-quiet".count) + 1 + ("- fixture-plain: Does one thing.".count))
        #expect(r.culled.isEmpty)
        #expect(r.truncated.isEmpty, "the description a name-only line never shows cannot be shortened")
        let item = try #require(skillItem(r, "fixture-quiet"))
        #expect(item.tokens == Int(Double("- fixture-quiet".count) / ContextForecaster.charsPerToken))
        #expect(item.note?.contains("name-only") == true, "\(item.note ?? "-")")

        // Over budget it keeps its bare line and is not among the dropped.
        let tight = items([quiet, plain], settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "20"]])
        #expect(tight.culled == ["fixture-plain"])
    }

    /// `SLASH_COMMAND_TOOL_CHAR_BUDGET` in `settings.json`'s `env` replaces the fraction's budget outright, and the
    /// forecast says which budget it used.
    @Test func theEnvOverrideBudgetIsHonoured() throws {
        let skills = (0..<4).map { skill("fixture-\($0)", description: String(repeating: "d", count: 200), usage: $0) }
        let byFraction = items(skills)
        #expect(byFraction.budgetChars == 8_000)                  // 200K × 4 × 1 %: no model known
        #expect(byFraction.culled.isEmpty)
        #expect(byFraction.budgetSource.contains("1%"), "\(byFraction.budgetSource)")

        let overridden = items(skills, settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "500"]])
        #expect(overridden.budgetChars == 500)
        #expect(overridden.budgetSource.contains("SLASH_COMMAND_TOOL_CHAR_BUDGET"), "\(overridden.budgetSource)")
        // Four 213-character lines and three joins need 855; 500 keeps the two most used whole.
        #expect(overridden.listingChars == 4 * ("- fixture-0: ".count + 200) + 3)
        #expect(overridden.culled == ["fixture-0", "fixture-1"])
        let note = try #require(skillItem(overridden, "fixture-0")?.note)
        #expect(note.hasPrefix("Description dropped") && note.contains("SLASH_COMMAND_TOOL_CHAR_BUDGET"), "\(note)")

        // Written as a number it is the same override; not a positive whole number, it is no override.
        #expect(items(skills, settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": 500]]).budgetChars == 500)
        #expect(items(skills, settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "0"]]).budgetChars == 8_000)
        #expect(items(skills, settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "lots"]]).budgetChars == 8_000)
    }

    /// Lines are joined by newlines, and a listing whose lines alone fit can still overflow by its joins.
    @Test func theJoinsCountAgainstTheBudget() {
        let skills = ["fixture-a", "fixture-b", "fixture-c"].map { skill($0, description: String(repeating: "d", count: 50)) }
        let lines = 3 * ("- fixture-a: ".count + 50)
        #expect(items(skills).listingChars == lines + 2)
        #expect(items(skills, settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "\(lines + 2)"]]).culled.isEmpty)
        #expect(!items(skills, settings: ["env": ["SLASH_COMMAND_TOOL_CHAR_BUDGET": "\(lines)"]]).culled.isEmpty,
                "the lines fit without their joins, and the listing does not")
    }

    /// `when_to_use` follows the description after " - ", and the cut is at `skillListingMaxDescChars` UTF-16 units.
    @Test func whenToUseJoinsWithADashAndLongTextIsCut() throws {
        let r = items([skill("fixture-w", description: "Does it.", whenToUse: "When asked.")])
        #expect(r.listingChars == "- fixture-w: Does it. - When asked.".count)

        let cut = items([skill("fixture-long", description: String(repeating: "d", count: 100))],
                        settings: ["skillListingMaxDescChars": 40])
        #expect(cut.truncated == ["fixture-long"])
        #expect(cut.listingChars == "- fixture-long: ".count + 40)   // 39 characters and "…"
        #expect(skillItem(cut, "fixture-long")?.note == "Truncated to 40 chars")
    }

    /// The bundled skills are one protected entry of `bundledListingWidth`, plus the join to the user's lines.
    @Test func theBundledSkillsAreChargedTheirMeasuredWidth() throws {
        #expect(items([], bundled: true).listingChars == ClaudeSkillListing.bundledListingWidth)
        let one = items([skill("fixture-a", description: "d")], bundled: true)
        #expect(one.listingChars == ClaudeSkillListing.bundledListingWidth + 1 + "- fixture-a: d".count)
        let bundled = try #require(skillItem(one, ClaudeSkillListing.bundledEntryName))
        #expect(bundled.path == nil)
        #expect(bundled.note == "Built into Claude Code; estimate")
    }
}

// MARK: - One MCP server per name

/// A Claude server named `github` at user scope and at local scope — both kept in `~/.claude.json` — was charged
/// twice, as two items with the same id, which duplicated a row id in the Projects preflight table. Claude Code
/// keeps one per name: local over `.mcp.json` over user. A plugin's server is namespaced and stands apart.
@Suite(.sandboxedWrites)
struct EffectiveMCPServerTests {
    private func server(_ name: String, agent: AgentKind = .claude, scope: ConfigScope, project: String? = nil,
                        pluginId: String? = nil, source: String) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: scope, projectPath: project, pluginId: pluginId, name: name, transport: .stdio,
                        command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true,
                        enabledReason: nil, sourceFile: source, startupTimeoutSec: nil, toolTimeoutSec: nil,
                        toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0,
                        outputCharsTotal: 0, lastUsed: nil, issues: [], declaredFields: ["command", "args", "enabled"])
    }

    private func bench(_ s: MCPServerRecord, tools: Int) -> MCPBenchResult {
        MCPBenchResult(serverId: s.id, date: Date(), ok: true, error: nil, initializeMs: 1, toolsListMs: 1, totalMs: 2,
                       toolCount: tools, resourceCount: 0, promptCount: 0, schemaBytes: tools * 400, schemaTokensEstimate: tools * 100,
                       serverName: nil, serverVersion: nil, protocolVersion: nil,
                       tools: (0..<tools).map { MCPToolInfo(name: "t\($0)", description: "", schemaTokensEstimate: 100, schemaBytes: 400) },
                       stderrTail: "", resolvedCommand: "/bin/echo")
    }

    private func forecast(_ agent: AgentKind, _ servers: [MCPServerRecord], bench: [String: MCPBenchResult],
                          project: String = "/fixture/p") -> [ContextItem] {
        let dir = TestSandbox.tempDirectory("mcp-dedupe")
        var inv = Inventory()
        inv.mcpServers = servers
        var cache = ContextForecaster.FileTokenCache()
        return ContextForecaster.projectItems(
            agent: agent, project: project, inv: inv, bench: bench,
            claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: ["disableBundledSkills": true]),
            codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
            claudeWindow: 200_000, codexWindow: 272_000, cache: &cache).items
    }

    @Test func claudeKeepsTheLocalServerOverMcpJsonAndUser() throws {
        let state = "/fixture/home/.claude.json"
        let user = server("github", scope: .user, source: state)
        let mcpJson = server("github", scope: .project, project: "/fixture/p", source: "/fixture/p/.mcp.json")
        let local = server("github", scope: .project, project: "/fixture/p", source: state)
        let plugin = server("github", scope: .plugin, pluginId: "gh@market", source: "/fixture/plugins/gh/.mcp.json")
        let benches = [user.id: bench(user, tools: 7), mcpJson.id: bench(mcpJson, tools: 5), local.id: bench(local, tools: 3),
                       plugin.id: bench(plugin, tools: 2)]
        let items = forecast(.claude, [user, mcpJson, local, plugin], bench: benches)
        let mcp = items.filter { $0.category == .mcpTools }

        #expect(Set(items.map(\.id)).count == items.count, "two items share an id: \(items.map(\.id))")
        #expect(mcp.filter { $0.label.hasSuffix("tools)") }.map(\.label).sorted() == ["github (2 tools)", "github (3 tools)"])
        let winner = try #require(mcp.first { $0.label == "github (3 tools)" })
        #expect(winner.path == state)
        #expect(winner.note?.contains("overrides the user-scope and .mcp.json server") == true
                || winner.note?.contains("overrides the .mcp.json and user-scope server") == true, "\(winner.note ?? "-")")
        #expect(mcp.first { $0.label == "github (2 tools)" }?.path == plugin.sourceFile, "the plugin's server is its own")

        // Without the local entry, `.mcp.json` wins over the user's.
        let withoutLocal = forecast(.claude, [user, mcpJson], bench: benches).filter { $0.category == .mcpTools && $0.label.hasSuffix("tools)") }
        #expect(withoutLocal.map(\.label) == ["github (5 tools)"])
    }

    /// Two spellings of one project in `~/.claude.json` hold the same local server twice; it is charged once.
    @Test func anIdenticalDefinitionIsChargedOnce() {
        let state = "/fixture/home/.claude.json"
        let a = server("docs", scope: .project, project: "/tmp/herdway-fixture-p", source: state)
        let b = server("docs", scope: .project, project: "/private/tmp/herdway-fixture-p", source: state)
        #expect(a.id != b.id)
        let items = forecast(.claude, [a, b], bench: [:], project: "/tmp/herdway-fixture-p")
        #expect(items.filter { $0.category == .mcpTools }.count == 1)
        #expect(Set(items.map(\.id)).count == items.count)
    }

    /// Codex lets a project's `.codex/config.toml` override the user's server of the same name.
    @Test func codexKeepsTheProjectServerOverTheUsers() {
        let user = server("github", agent: .codex, scope: .user, source: "/fixture/home/.codex/config.toml")
        let project = server("github", agent: .codex, scope: .project, project: "/fixture/p", source: "/fixture/p/.codex/config.toml")
        let items = forecast(.codex, [user, project], bench: [user.id: bench(user, tools: 7), project.id: bench(project, tools: 3)])
        let mcp = items.filter { $0.category == .mcpTools }
        #expect(mcp.map(\.label) == ["github (3 tools)"])
        #expect(mcp.first?.tokens == 300)
    }
}

// MARK: - One import, charged once

@Suite(.sandboxedWrites)
struct SharedImportTests {
    /// CLAUDE.md and CLAUDE.local.md importing the same file produced two items with one id.
    @Test func aFileImportedTwiceIsChargedOnce() throws {
        let project = TestSandbox.tempDirectory("shared-import").appending(path: "p")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try String(repeating: "Shared notes. ", count: 40).write(to: project.appending(path: "notes.md"), atomically: true, encoding: .utf8)
        func record(_ name: String, _ kind: InstructionKind) -> InstructionFileRecord {
            InstructionFileRecord(kind: kind, path: project.appending(path: name).path, projectPath: project.path, loadedBy: [.claude],
                                  loadPolicy: .always, lines: 1, bytes: 20, tokensEstimate: 5, imports: ["notes.md"], missingImports: [],
                                  description: nil, modified: nil, warnings: [])
        }
        var inv = Inventory()
        inv.instructionFiles = [record("CLAUDE.md", .claudeMd), record("CLAUDE.local.md", .claudeLocalMd)]
        let dir = project.deletingLastPathComponent()
        var cache = ContextForecaster.FileTokenCache()
        let items = ContextForecaster.projectItems(
            agent: .claude, project: project.path, inv: inv, bench: [:],
            claude: ClaudeConfig(home: dir, userSettingsPath: dir.appending(path: "settings.json").path, userSettings: [:]),
            codex: CodexConfig(home: dir, configPath: dir.appending(path: "config.toml").path, text: ""),
            claudeWindow: 200_000, cache: &cache).items
        #expect(items.filter { $0.label == "@notes.md" }.count == 1)
        #expect(Set(items.map(\.id)).count == items.count, "\(items.map(\.id))")
    }
}
