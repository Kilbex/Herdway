import Foundation
import Testing
import SwiftUI
import AppKit
@testable import Herdway

@Suite(.sandboxedWrites)
struct CapabilityBrowserTests {
    private func server(_ agent: AgentKind = .cursor, project: String? = nil, enabled: Bool = true, name: String = "lookup") -> MCPServerRecord {
        MCPScanner.record(name: name, fields: MCPFields(json: ["command": "/usr/bin/true"]), agent: agent,
                          scope: project == nil ? .user : .project, projectPath: project, pluginId: nil,
                          sourceFile: (project ?? "/fixture/user") + "/mcp.json", enabled: enabled,
                          enabledReason: enabled ? nil : "Disabled in this configuration")
    }

    private func skill(_ folder: String, consumers: Set<AgentKind> = [.codex, .cursor]) throws -> SkillRecord {
        let root = TestSandbox.tempDirectory("capability-browser")
        let dir = root.appending(path: folder)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: review\ndescription: Review a patch carefully.\n---\nInspect the changes.\n".write(to: dir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: "")
        return try #require(SkillScanner.parse(dir: dir, skillFile: dir.appending(path: "SKILL.md"),
            location: SkillLocation(url: dir.deletingLastPathComponent(), scope: .shared, owner: nil, visibleTo: consumers),
            claude: claude, codex: codex, lock: [:]))
    }

    @Test func summaryAndDestinationUseTheSameToolAndProjectProjection() {
        var inventory = Inventory()
        inventory.mcpServers = [server(), server(project: "/work/alpha"), server(project: "/work/beta", enabled: false), server(.codex)]
        for context in [CapabilityContext.user, .project("/work/alpha"), .project("/work/beta"), .all] {
            let browser = CapabilityBrowserState(agent: .cursor)
            let rows = inventory.mcpRows(browser: browser, context: context)
            let summary = inventory.capabilitySummary(.mcp, agent: .cursor, context: context)
            #expect(summary.total == rows.count)
            #expect(summary.available == rows.filter { $0.state.isAvailable }.count)
            #expect(summary.unknown == rows.filter { $0.state.availability == .unknown }.count)
            #expect(rows.allSatisfy { $0.server.agent == .cursor })
        }
        let alpha = inventory.mcpRows(browser: CapabilityBrowserState(agent: .cursor), context: .project("/work/alpha"))
        #expect(alpha.contains { $0.state.availability == .overridden })
        #expect(alpha.filter { $0.state.isAvailable }.map(\.server.projectPath) == ["/work/alpha"])
    }

    @Test func sharedSkillFiltersRespectTheConsumerAndRetainEveryCopy() throws {
        var first = try skill("one/review")
        let second = try skill("two/review")
        first.configurationStates = [.codex: CapabilityState(availability: .disabled, reason: "Codex path switch"), .cursor: CapabilityState()]
        var inventory = Inventory(); inventory.skills = [first, second]
        var browser = CapabilityBrowserState(agent: .codex)
        browser.filters[.skills] = .attention
        #expect(inventory.skillRows(browser: browser, context: .all).isEmpty, "A deliberate path switch is not a repair prompt")
        browser.agent = .cursor
        #expect(inventory.skillRows(browser: browser, context: .all).isEmpty)
        browser.filters[.skills] = .available
        let rows = inventory.skillRows(browser: browser, context: .all)
        #expect(rows.count == 2)
        let grouped = SkillGrouping.group(rows)
        #expect(grouped.count == 1)
        #expect(Set(grouped[0].copies.map(\.id)) == Set([first.id, second.id]))
        #expect(inventory.capabilitySummary(.skills, agent: .cursor, context: .all).total == 2)
    }

    @Test func searchesDescriptionAndSourceWithinTheSelectedCategory() throws {
        var inventory = Inventory(); inventory.skills = [try skill("source-special/review")]
        inventory.mcpServers = [server(name: "review")]
        var browser = CapabilityBrowserState(agent: .cursor)
        browser.searches[.skills] = "patch source-special"
        browser.searches[.mcp] = "missing"
        #expect(inventory.skillRows(browser: browser, context: .all).count == 1)
        #expect(inventory.mcpRows(browser: browser, context: .all).isEmpty)
        browser.searches[.mcp] = "lookup"
        #expect(browser.search(.skills) == "patch source-special")
        browser.searches[.mcp] = "/fixture/user"
        #expect(inventory.mcpRows(browser: browser, context: .all).count == 1)
    }

    @Test func otherCategoriesUseTheSameToolAndWorkingDirectory() throws {
        let root = TestSandbox.tempDirectory("capability-components")
        let file = root.appending(path: "review.md")
        try "---\nname: reviewer\ndescription: Review changes.\n---\nCheck this patch.\n".write(to: file, atomically: true, encoding: .utf8)
        var inventory = Inventory()
        let base = try #require(SubAgentScanner.parse(file: file, agent: .claude, scope: .user, projectPath: nil, pluginId: nil))
        var alpha = base; alpha.scope = .project; alpha.projectPath = "/work/alpha"; alpha.path += ".alpha"
        var beta = alpha; beta.projectPath = "/work/beta"; beta.path += ".beta"
        var codex = base; codex.agent = .codex
        inventory.subagents = [base, alpha, beta, codex]
        let command = try #require(CommandScanner.scanMarkdown(root, agent: .claude, kind: .claudeCommand, scope: .user, projectPath: nil, pluginId: nil).first)
        inventory.commands = [command]
        var instruction = try #require(InstructionScanner.record(file, kind: .claudeRule, loadedBy: [.claude], projectPath: "/work/alpha"))
        inventory.instructionFiles = [instruction]
        let hooks: [String: Any] = ["PreToolUse": [["matcher": "Read", "hooks": [["type": "command", "command": "/usr/bin/true"]]]]]
        inventory.hooks = HookScanner.parseClaudeStyle(hooks, source: .init(file: file.path, agent: .claude, scope: .project, projectPath: "/work/alpha", pluginId: nil))
        let browser = CapabilityBrowserState(agent: .claude)
        #expect(inventory.subagentRows(browser: browser, context: .project("/work/alpha/nested")).count == 2)
        #expect(inventory.hookRows(browser: browser, context: .project("/work/beta")).isEmpty)
        #expect(inventory.commandRows(browser: browser, context: .project("/work/alpha")).count == 1)
        #expect(inventory.instructionRows(browser: browser, context: .user).isEmpty)
        #expect(inventory.instructionRows(browser: CapabilityBrowserState(agent: .codex), context: .all).isEmpty)
        instruction.unreadable = true; inventory.instructionFiles = [instruction]
        var attention = browser; attention.filters[.rules] = .attention
        #expect(inventory.instructionRows(browser: attention, context: .project("/work/alpha")).count == 1)
        #expect(inventory.commandRows(browser: attention, context: .project("/work/alpha")).isEmpty)
    }

    @Test func availabilityFiltersKeepUnknownSeparateFromDisabled() {
        let unknown = CapabilityState(availability: .unknown, reason: "Account state unavailable")
        let manual = CapabilityState(invocation: .manual)
        #expect(CapabilityListFilter.attention.includes(unknown))
        #expect(!CapabilityListFilter.available.includes(unknown))
        #expect(CapabilityListFilter.available.includes(manual))
        #expect(!CapabilityListFilter.attention.includes(manual))
        #expect(CapabilitySummary([unknown, manual]).unknown == 1)
        #expect(CapabilityCoverage.unsupportedReason(.hooks, agent: .opencode) != nil)
        #expect(CapabilityCoverage.unsupportedReason(.mcp, agent: .opencode) == nil)
    }

    @Test func countsMatchVisibleRowsForEveryStateFilterAndContext() throws {
        var inventory = Inventory()
        inventory.skills = [try skill("review")]
        inventory.mcpServers = [server(), server(project: "/work/alpha", enabled: false), server(.codex)]
        inventory.plugins = [PluginRecord(agent: .claude, identifier: "review@fixture", name: "Review",
            enabled: true, sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0,
            hookCount: 0, mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])]
        inventory.capabilityPolicies = [CapabilityPolicy(agent: .claude, sourceFile: "/fixture/settings.json"),
            CapabilityPolicy(agent: .claude, projectPath: "/work/alpha", sourceFile: "/work/alpha/settings.json", pluginSwitches: ["review@fixture": true])]
        for context in [CapabilityContext.all, .user, .project("/work/alpha")] {
            for filter in CapabilityListFilter.allCases {
                var browser = CapabilityBrowserState()
                for tab in InventoryTab.allCases {
                    browser.filters[tab] = filter
                    #expect(inventory.capabilityCount(tab, browser: browser, context: context)
                        == inventory.capabilityStates(tab, browser: browser, context: context).count)
                    browser.searches[tab] = "absent search term"
                    #expect(inventory.capabilityCount(tab, browser: browser, context: context) == 0)
                }
            }
        }
    }

    @Test func identicalAvailabilityWithDifferentPolicySourcesStillCountsAsAvailable() throws {
        var value = try skill("review")
        value.configurationStates = [
            .codex: CapabilityState(reason: "Codex policy", sourceFile: "/fixture/config.toml"),
            .cursor: CapabilityState(reason: "Cursor policy", sourceFile: "/fixture/mcp.json")
        ]
        var inventory = Inventory(); inventory.skills = [value]
        #expect(inventory.skillState(value, agent: nil).isAvailable)
        #expect(inventory.capabilitySummary(.skills, agent: nil, context: .all).available == 1)
        #expect(inventory.capabilitySummary(.skills, agent: nil, context: .all).unknown == 0)
    }

    /// The state that stands for several tools' identical ones is the first source's, so the Source column names the same
    /// file every launch, not whichever state the process's hash seed put first in a `Set`.
    @Test func identicalStatesAreRepresentedByTheFirstSource() throws {
        var value = try skill("review")
        value.configurationStates = [
            .codex: CapabilityState(reason: "Codex policy", sourceFile: "/fixture/config.toml"),
            .cursor: CapabilityState(reason: "Cursor policy", sourceFile: "/fixture/mcp.json")
        ]
        let path = value.path, file = value.skillFilePath
        func binding(_ agent: AgentKind) -> SkillSourceBinding {
            SkillSourceBinding(agent: agent, scope: .user, path: path, skillFilePath: file, physicalPath: file, surface: CapabilityResolver.surface(agent))
        }
        let inventory = Inventory()
        value.sourceBindings = [binding(.codex), binding(.cursor)]
        #expect(inventory.skillState(value, agent: nil).sourceFile == "/fixture/config.toml")
        value.sourceBindings = [binding(.cursor), binding(.codex)]
        #expect(inventory.skillState(value, agent: nil).sourceFile == "/fixture/mcp.json")
    }

    @Test func claudeSwitchUsesItsLogicalFolderWhenThePhysicalSkillHasAnotherAlias() throws {
        var value = try skill("codex-review", consumers: [.claude, .codex])
        value.sourceBindings = [
            SkillSourceBinding(agent: .codex, scope: .user, path: "/fixture/codex/skills/codex-review", skillFilePath: "/fixture/codex/skills/codex-review/SKILL.md", physicalPath: value.skillFilePath, surface: "Codex"),
            SkillSourceBinding(agent: .claude, scope: .user, path: "/fixture/claude/skills/claude-review", skillFilePath: "/fixture/claude/skills/claude-review/SKILL.md", physicalPath: value.skillFilePath, surface: "Claude Code")
        ]
        #expect(value.claudeOverrideKey == "claude-review")
    }

    @MainActor @Test func routePreservesContextAndOtherCategoriesAndExplainsFilterChanges() {
        let model = AppModel()
        let selected = server(project: "/work/alpha")
        model.inventory.mcpServers = [selected]
        model.capabilityContext = .project("/work/alpha/nested")
        model.capabilityBrowser.agent = .cursor
        model.capabilityBrowser.searches[.skills] = "keep my skills search"
        model.capabilityBrowser.searches[.mcp] = "hidden"
        model.capabilityBrowser.filters[.mcp] = .attention
        model.revealCapability(.mcpServer(selected.id))
        #expect(model.capabilityContext == .project("/work/alpha/nested"))
        #expect(model.capabilityBrowser.agent == .cursor)
        #expect(model.capabilityBrowser.search(.skills) == "keep my skills search")
        #expect(model.capabilityMCPRows.contains { $0.id == selected.id })
        #expect(model.capabilityBrowser.routeNotice?.contains("search") == true)
        #expect(model.capabilityBrowser.routeNotice?.contains("state") == true)
        #expect(!model.isRefreshing && !model.isBenching)
    }

    @MainActor @Test func routeToAnotherProjectRevealsItsSourceWithoutLosingUnrelatedSearch() {
        let model = AppModel()
        let selected = server(.codex, project: "/work/beta")
        model.inventory.mcpServers = [selected]
        model.capabilityContext = .project("/work/alpha")
        model.capabilityBrowser.agent = .cursor
        model.capabilityBrowser.searches[.plugins] = "reviewer"
        model.revealCapability(.mcpServer(selected.id))
        #expect(model.capabilityContext == .project("/work/beta"))
        #expect(model.capabilityBrowser.agent == .codex)
        #expect(model.capabilityBrowser.search(.plugins) == "reviewer")
        #expect(model.capabilityBrowser.routeNotice?.contains("tool") == true)
        #expect(model.capabilityBrowser.routeNotice?.contains("working directory") == true)
        #expect(model.capabilityMCPRows.contains { $0.id == selected.id })
        #expect(!model.isRefreshing && !model.isBenching)
    }

    @MainActor @Test func routeKeepsFiltersThatAlreadyRevealTheTarget() {
        let model = AppModel()
        let selected = server(project: "/work/alpha")
        model.inventory.mcpServers = [selected]
        model.capabilityContext = .project("/work/alpha")
        model.capabilityBrowser.agent = .cursor
        model.capabilityBrowser.searches[.mcp] = "lookup"
        model.capabilityBrowser.filters[.mcp] = .available
        model.revealCapability(.mcpServer(selected.id))
        #expect(model.capabilityBrowser.search(.mcp) == "lookup")
        #expect(model.capabilityBrowser.filter(.mcp) == .available)
        #expect(model.capabilityBrowser.routeNotice == nil)
        #expect(model.capabilityMCPRows.contains { $0.id == selected.id })
    }

    @MainActor @Test func sharedSkillRouteChoosesTheSelectedConsumersProjectBinding() throws {
        var value = try skill("project-alias")
        value.sourceBindings = [
            SkillSourceBinding(agent: .cursor, scope: .user, path: value.path, skillFilePath: value.skillFilePath, physicalPath: value.skillFilePath, surface: "Cursor"),
            SkillSourceBinding(agent: .codex, scope: .project, projectPath: "/work/codex-project", path: "/work/codex-project/.agents/skills/review", skillFilePath: "/work/codex-project/.agents/skills/review/SKILL.md", physicalPath: value.skillFilePath, surface: "Codex")
        ]
        let model = AppModel()
        model.inventory.skills = [value]
        model.capabilityBrowser.agent = .codex
        model.capabilityContext = .user
        model.revealCapability(.skill(value.id))
        #expect(model.capabilityContext == .project("/work/codex-project"))
        #expect(model.inventory.skillRows(browser: model.capabilityBrowser, context: model.capabilityContext).contains { $0.id == value.id })
        #expect(model.capabilityBrowser.routeNotice?.contains("working directory") == true)
    }

    @MainActor @Test(arguments: [CapabilityContext.user, .project("/work/beta"), .project("/work/alpha"), .all])
    func sharedSkillRouteChecksScopeWithinTheCurrentWorkingDirectory(_ context: CapabilityContext) throws {
        var value = try skill("scoped-alias", consumers: [.codex])
        value.sourceBindings = [
            SkillSourceBinding(agent: .codex, scope: .user, path: value.path, skillFilePath: value.skillFilePath,
                               physicalPath: value.skillFilePath, surface: "Codex"),
            SkillSourceBinding(agent: .codex, scope: .project, projectPath: "/work/alpha",
                               path: "/work/alpha/.agents/skills/review", skillFilePath: "/work/alpha/.agents/skills/review/SKILL.md",
                               physicalPath: value.skillFilePath, surface: "Codex")
        ]
        let model = AppModel()
        model.inventory.skills = [value]
        model.capabilityContext = context
        model.capabilityBrowser.agent = .codex
        model.capabilityBrowser.skillScope = .project
        model.capabilityBrowser.searches[.skills] = "review"
        model.capabilityBrowser.filters[.skills] = .available
        model.capabilityBrowser.searches[.mcp] = "keep this search"

        model.revealCapability(.skill(value.id))

        #expect(model.capabilitySkillRows.contains { $0.id == value.id })
        #expect(model.capabilityContext == context)
        #expect(model.capabilityBrowser.search(.skills) == "review")
        #expect(model.capabilityBrowser.filter(.skills) == .available)
        #expect(model.capabilityBrowser.search(.mcp) == "keep this search")
        if context == .user || context == .project("/work/beta") {
            #expect(model.capabilityBrowser.skillScope == nil)
            #expect(model.capabilityBrowser.routeNotice == "Revealed the linked item by adjusting the scope filter.")
        } else {
            #expect(model.capabilityBrowser.skillScope == .project)
            #expect(model.capabilityBrowser.routeNotice == nil)
        }
    }

    @MainActor @Test func agentSummaryRouteRetainsProjectAndUsesTheSummaryCount() {
        let model = AppModel()
        model.inventory.mcpServers = [server(project: "/work/alpha"), server(.codex)]
        model.capabilityContext = .project("/work/alpha")
        model.capabilityBrowser.searches[.mcp] = "hidden"
        model.capabilityBrowser.filters[.mcp] = .attention
        let expected = model.inventory.capabilitySummary(.mcp, agent: .cursor, context: model.capabilityContext)
        model.openCapabilities(.mcp, agent: .cursor)
        #expect(model.capabilityMCPRows.count == expected.total)
        #expect(model.capabilityContext == .project("/work/alpha"))
        #expect(model.sectionRequest == .inventory && model.inventoryTabRequest == .mcp)
        #expect(!model.isRefreshing && !model.isBenching)
    }

    @Test func includesSurfaceUsesPurePathComponentsWithoutResolvingEmptyPath() {
        let app = CapabilityBrowserState(agent: .antigravity, surface: .app)
        #expect(app.includesSurface(path: "/Users/me/.gemini/antigravity/skills/a"))
        #expect(!app.includesSurface(path: "/Users/me/.gemini/antigravity-cli/skills/a"))
        #expect(!app.includesSurface(path: "/Users/me/.gemini/antigravity-ide/skills/a"))
        #expect(app.includesSurface(path: ""))

        let agy = CapabilityBrowserState(agent: .antigravity, surface: .agy)
        #expect(agy.includesSurface(path: "/Users/me/.gemini/antigravity-cli/skills/a"))
        #expect(!agy.includesSurface(path: "/Users/me/.gemini/antigravity/skills/a"))
        #expect(agy.includesSurface(path: "", label: "Antigravity CLI"))
        #expect(!agy.includesSurface(path: "", label: "Antigravity IDE"))
    }

    @MainActor @Test func openHooksClearsBlockingAgentProjectSearchAndStateFilters() {
        let raw: [String: Any] = ["PreToolUse": [["matcher": "Read", "hooks": [["type": "command", "command": "/usr/bin/true"]]]]]
        let alphaHook = HookScanner.parseClaudeStyle(raw, source: .init(file: "/work/alpha/.claude/settings.json", agent: .claude, scope: .project, projectPath: "/work/alpha", pluginId: nil))
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("open-hooks-reveal")))
        model.inventory.hooks = alphaHook
        model.capabilityBrowser.agent = .codex
        model.capabilityContext = .project("/work/beta")
        model.capabilityBrowser.searches[.hooks] = "no-such-hook"
        model.capabilityBrowser.filters[.hooks] = .attention
        #expect(model.capabilityHookRows.isEmpty)

        model.open(.hooks)
        #expect(model.sectionRequest == .inventory && model.inventoryTabRequest == .hooks)
        #expect(model.capabilityBrowser.agent == .claude)
        #expect(model.capabilityContext == .project("/work/alpha"))
        #expect(model.capabilityBrowser.search(.hooks).isEmpty)
        #expect(model.capabilityBrowser.filter(.hooks) == .all)
        #expect(model.capabilityHookRows.count == 1)
        #expect(model.capabilityBrowser.routeNotice?.contains("tool") == true)
        #expect(model.capabilityBrowser.routeNotice?.contains("working directory") == true)

        // Multiple agents/projects fall back to all tools and all working directories.
        let betaHook = HookScanner.parseClaudeStyle(raw, source: .init(file: "/work/beta/.gemini/settings.json", agent: .antigravity, scope: .project, projectPath: "/work/beta", pluginId: nil))
        model.inventory.hooks = alphaHook + betaHook
        model.capabilityBrowser.agent = .codex
        model.capabilityContext = .project("/work/gamma")
        model.open(.hooks)
        #expect(model.capabilityBrowser.agent == nil)
        #expect(model.capabilityContext == .all)
        #expect(model.capabilityHookRows.count == 2)
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct CapabilityBrowserAccessibilityTests {
    @Test func agentCapabilitySummaryHasANamedAccessibleActionAndKeepsItsContext() throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.capabilityBrowser.agent = .codex
        model.capabilityContext = .project("/fixture/work/alpha")
        model.inventory.agents = [AgentStatus(kind: .codex, homeExists: true, cliPath: nil, version: "0.0.0-fixture",
                                              homePath: "/fixture/.codex", dataSizeBytes: 0, lastActivity: nil)]
        model.inventory.mcpServers = [MCPScanner.record(name: "lookup", fields: MCPFields(json: ["command": "/usr/bin/true"]), agent: .codex,
                                                      scope: .user, projectPath: nil, pluginId: nil, sourceFile: "/fixture/.codex/config.toml",
                                                      enabled: true, enabledReason: nil)]
        let (window, host) = RightClick.host(AgentsView(tab: .constant(.installed)).environmentObject(model), size: NSSize(width: 1100, height: 760))
        defer { window.close() }
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        let label = "Open MCP Servers for Codex, 1 found, 1 available, 0 unknown"
        try #require(AXTree.contains(label, in: host), "The selected tool's capability action must be named for VoiceOver.")
        try #require(AXTree.press(label, in: host), "The capability summary must support the accessibility press action.")
        #expect(model.sectionRequest == .inventory && model.inventoryTabRequest == .mcp)
        #expect(model.capabilityBrowser.agent == .codex)
        #expect(model.capabilityContext == .project("/fixture/work/alpha"))
        #expect(model.capabilityMCPRows.count == 1)
        #expect(!model.isRefreshing && !model.isBenching)
    }
}
