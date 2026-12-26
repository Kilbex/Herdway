import Foundation
import Testing
import SwiftUI
import AppKit
@testable import Herdway

/// Opt-in Release comparison; all inputs are synthetic and no agent or server is launched.
@Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_CAPABILITY_PERF"] == "1"))
struct CapabilityResolutionResourceTests {
    private static func inventory(projects: Int = 80, plugins: Int = 12) -> Inventory {
        var inventory = Inventory()
        inventory.capabilityPolicies = AgentKind.allCases.map {
            CapabilityPolicy(agent: $0, sourceFile: "/fixture/user/\($0.rawValue).json")
        }
        inventory.capabilityRepositoryRoots = [:]
        for index in 0..<projects {
            let project = "/fixture/projects/project-\(index)"
            inventory.capabilityRepositoryRoots?[project] = project
            for agent in AgentKind.allCases {
                inventory.capabilityPolicies?.append(CapabilityPolicy(agent: agent, projectPath: project,
                    sourceFile: project + "/\(agent.rawValue).json"))
            }
        }
        inventory.plugins = (0..<plugins).map { index in
            PluginRecord(agent: index.isMultiple(of: 2) ? .claude : .codex, identifier: "plugin-\(index)@fixture",
                name: "Plugin \(index)", enabled: true, sizeBytes: 30_000_000,
                skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0,
                usageCount: 0, isCached: true, issues: [])
        }
        return inventory
    }

    /// The shape that froze Agents ▸ Codex on a real Mac (2026-10-18): the home folder is itself a trusted Codex
    /// project, so `~/.codex/config.toml` is captured a second time as that project's layer — its `[plugins]`
    /// switches included — and every other working directory sits beneath it. No plugin takes the user-only path.
    static func homeProjectInventory(projects: Int = 600, plugins: Int = 26) -> Inventory {
        let home = "/fixture/home"
        var inventory = Inventory()
        inventory.agents = [AgentStatus(kind: .codex, homeExists: true, cliPath: "/usr/bin/codex", version: "0.163.0",
                                        homePath: home + "/.codex", dataSizeBytes: 0, lastActivity: nil)]
        inventory.plugins = (0..<plugins).map { index in
            PluginRecord(agent: .codex, identifier: "plugin-\(index)@fixture", name: "Plugin \(index)", enabled: true,
                sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0,
                usageCount: 0, isCached: true, issues: [])
        }
        let switches = Dictionary(uniqueKeysWithValues: inventory.plugins.map { ($0.identifier, true) })
        inventory.capabilityPolicies = [
            CapabilityPolicy(agent: .codex, sourceFile: home + "/.codex/config.toml", pluginSwitches: switches),
            CapabilityPolicy(agent: .codex, projectPath: home, sourceFile: home + "/.codex/config.toml", pluginSwitches: switches),
        ]
        inventory.capabilityRepositoryRoots = [home: home]
        for index in 0..<projects {
            let project = home + "/work/project-\(index)"
            inventory.capabilityRepositoryRoots?[project] = project
            for agent in AgentKind.allCases {
                inventory.capabilityPolicies?.append(CapabilityPolicy(agent: agent, projectPath: project,
                    sourceFile: project + "/\(agent.rawValue).json"))
            }
        }
        return inventory
    }

    @Test func aggregatePluginResolutionUnderAHomeProject() {
        let inventory = Self.homeProjectInventory()
        let started = Date()
        let states = inventory.plugins.map { inventory.pluginState($0, context: .all) }
        let first = Date().timeIntervalSince(started)
        // The six tiles of an agent's page, as a render asks for them, and as the next nine renders ask again.
        let rendered = Date()
        var summaries: [CapabilitySummary] = []
        for _ in 0..<10 { summaries = InventoryTab.allCases.map { inventory.capabilitySummary($0, agent: .codex, context: .all) } }
        let renders = Date().timeIntervalSince(rendered)
        #expect(states.count == 26 && states.allSatisfy(\.isAvailable))
        #expect(summaries[InventoryTab.allCases.firstIndex(of: .plugins)!].available == 26)
        print(String(format: "CAPABILITY_HOME_PERF projects=600 policies=%d plugins=26 resolveSeconds=%.6f tenRendersSeconds=%.6f",
                     inventory.capabilityPolicies?.count ?? 0, first, renders))
    }

    @MainActor @Test func agentsRenderingUnderAHomeProject() {
        let model = AppModel()
        model.inventory = Self.homeProjectInventory()
        model.capabilityBrowser.agent = .codex
        let started = Date()
        let host = NSHostingView(rootView: AgentsView(tab: .constant(.installed)).environmentObject(model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        print(String(format: "CAPABILITY_AGENTS_UI_PERF projects=600 plugins=26 seconds=%.6f", Date().timeIntervalSince(started)))
        #expect(model.capabilityBrowser.agent == .codex)
    }

    @Test func aggregatePluginResolution() {
        let inventory = Self.inventory()
        let footprint = Memory.physicalFootprint()
        let started = Date()
        let states = inventory.plugins.map { inventory.pluginState($0, context: .all) }
        let elapsed = Date().timeIntervalSince(started)
        #expect(states.filter(\.isAvailable).count == 6)
        #expect(states.filter { $0.availability == .disabled }.count == 6)
        print(String(format: "CAPABILITY_PERF projects=80 policies=%d plugins=12 seconds=%.6f footprintGrowthMB=%.3f",
                     inventory.capabilityPolicies?.count ?? 0, elapsed, Double(Memory.growth(since: footprint)) / 1e6))
    }

    @MainActor @Test func inventoryRendering() async throws {
        let model = AppModel()
        model.inventory = Self.inventory(projects: 20)
        let footprint = Memory.physicalFootprint()
        let started = Date()
        let host = NSHostingView(rootView: InventoryView(tab: .constant(.plugins)).environmentObject(model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        let elapsed = Date().timeIntervalSince(started)
        // AppKit may shorten the window to fit the current display's visible frame.
        #expect(abs(host.frame.width - 1440) < 1 && host.frame.height.isFinite && host.frame.height > 0)
        print(String(format: "CAPABILITY_UI_PERF projects=20 plugins=12 seconds=%.6f footprintGrowthMB=%.3f",
                     elapsed, Double(Memory.growth(since: footprint)) / 1e6))
        // Give AppKit the same idle interval to release temporary layout objects in both builds.
        try await Task.sleep(for: .seconds(1))
        print(String(format: "CAPABILITY_UI_SETTLED footprintGrowthMB=%.3f", Double(Memory.growth(since: footprint)) / 1e6))
        if let directory = ProcessInfo.processInfo.environment["HERDWAY_CAPABILITY_PERF_DIR"] {
            let folder = URL(fileURLWithPath: directory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "inventory.png"))
        }
    }
}

@Suite(.sandboxedWrites)
struct CapabilityStateTests {
    @Test(arguments: [AgentKind.claude, .opencode])
    func malformedMCPDoesNotDiscardAnIndependentSkillDisable(_ agent: AgentKind) throws {
        let (skill, _, _) = try fixture(consumers: [agent])
        let file = TestSandbox.tempDirectory("independent-policy").appending(path: "settings.json")
        let text = agent == .claude
            ? #"{"mcpServers":[],"skillOverrides":{"review":"off"}}"#
            : #"{"mcp":[],"permission":{"skill":"deny"}}"#
        try text.write(to: file, atomically: true, encoding: .utf8)
        let layer = CapabilityPolicyScanner.read(agent: agent, file: file.path)
        #expect(layer.issue != nil && layer.affectsMCP && !layer.affectsSkills)
        var inventory = Inventory(); inventory.skills = [skill]; inventory.capabilityPolicies = [layer]
        #expect(CapabilityResolver.skills(in: inventory, agent: agent, project: nil).first?.state.availability == .disabled)
    }

    @Test func aMalformedSkillOverrideDoesNotDiscardPluginPolicyOrHideAnMCPError() throws {
        let file = TestSandbox.tempDirectory("multiple-policy-fields").appending(path: "settings.json")
        let id = "review@fixture"
        let plugin = PluginRecord(agent: .claude, identifier: id, name: "review", enabled: true,
            sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0,
            usageCount: 0, isCached: true, issues: [])
        for map in ["{}", "[]"] {
            try "{\"skillOverrides\":[],\"enabledPlugins\":{\"\(id)\":true},\"mcpServers\":\(map)}"
                .write(to: file, atomically: true, encoding: .utf8)
            let layer = CapabilityPolicyScanner.read(agent: .claude, file: file.path)
            #expect(layer.affectsSkills && !layer.affectsPlugins)
            #expect(layer.affectsMCP == (map == "[]"))
            #expect(CapabilityResolver.pluginState(plugin, policies: [layer]).isAvailable)
            var inventory = Inventory(); inventory.capabilityPolicies = [layer]
            inventory.mcpServers = [server(.claude)]
            #expect(CapabilityResolver.mcp(in: inventory, agent: .claude, project: nil).first?.state.availability
                    == (map == "[]" ? .unknown : .available))
        }
    }

    @Test(arguments: ["feature", "api-sign-in", "chatgpt-sign-in", "remote-catalog"])
    func aPluginSwitchCannotOverrideCodexLoadingPolicy(_ gate: String) throws {
        let id = gate == "feature" ? "review@local" : gate == "chatgpt-sign-in"
            ? "review@openai-api-curated" : "review@openai-curated"
        let policy = CodexPluginPolicy(pluginsFeature: gate != "feature", usesBackend: gate != "api-sign-in",
            configured: [id: ["enabled": .bool(true)]], installed: [id])
        let decision = policy.decide(id)
        #expect(!decision.enabled && !decision.configSwitches && !decision.unknown)
        var plugin = PluginRecord(agent: .codex, identifier: id, name: "review", enabled: decision.enabled,
            sizeBytes: 1, skillCount: 1, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0,
            usageCount: 0, isCached: true, issues: [])
        plugin.configSwitches = decision.configSwitches
        plugin.enabledReason = decision.reason
        let (original, _, _) = try fixture(consumers: [.codex])
        var skill = original
        skill.pluginId = id
        skill.sourceBindings = skill.sources.map { var binding = $0; binding.pluginId = id; return binding }
        var inventory = Inventory()
        inventory.plugins = [plugin]; inventory.skills = [skill]
        inventory.capabilityPolicies = [.init(agent: .codex, sourceFile: "/fixture/config.toml", pluginSwitches: [id: true]),
            .init(agent: .codex, projectPath: "/work/app", sourceFile: "/work/app/.codex/config.toml", pluginSwitches: [id: true])]
        for context in [CapabilityContext.user, .project("/work/app"), .all] {
            let state = inventory.pluginState(plugin, context: context)
            #expect(state.availability == .disabled)
            #expect(state.reason == decision.reason)
        }
        #expect(CapabilityResolver.skills(in: inventory, agent: .codex, project: "/work/app").first?.state.availability == .disabled)
    }

    private func fixture(frontmatter: String = "", codexText: String = "", claudeOverrides: [String: String] = [:],
                         consumers: Set<AgentKind> = [.claude, .codex, .cursor, .opencode]) throws -> (SkillRecord, ClaudeConfig, CodexConfig) {
        let root = TestSandbox.tempDirectory("capability-state")
        let dir = root.appending(path: "skills/review")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try "---\nname: review\ndescription: Review changes carefully.\n\(frontmatter)---\nReview the patch.\n".write(to: dir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path,
                                  userSettings: ["skillOverrides": claudeOverrides])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: codexText)
        let skill = try #require(SkillScanner.parse(dir: dir, skillFile: dir.appending(path: "SKILL.md"),
            location: SkillLocation(url: dir.deletingLastPathComponent(), scope: .shared, owner: nil, visibleTo: consumers),
            claude: claude, codex: codex, lock: [:]))
        return (skill, claude, codex)
    }

    private func server(_ agent: AgentKind = .cursor, project: String? = nil, file: String? = nil,
                        fields: [String: Any] = ["command": "/usr/bin/true"]) -> MCPServerRecord {
        MCPScanner.record(name: "test", fields: MCPFields(json: fields), agent: agent,
                          scope: project == nil ? .user : .project, projectPath: project, pluginId: nil,
                          sourceFile: file ?? project.map { $0 + "/.cursor/mcp.json" } ?? "/fixture/user/mcp.json",
                          enabled: (fields["enabled"] as? Bool) ?? true, enabledReason: nil)
    }

    @Test func codexDisableDoesNotDisableCursorOrClaudesAction() throws {
        let (skill, _, _) = try fixture(codexText: "[[skills.config]]\nname = \"review\"\nenabled = false\n")
        #expect(skill.configuration(for: .codex).availability == .disabled)
        #expect(skill.configuration(for: .cursor).isAvailable)
        #expect(skill.configuration(for: .claude).isAvailable)
        #expect(skill.codexSwitchAction == .enable)
        #expect(skill.claudeSwitchAction == .disable)
        #expect(skill.configurationLabel == "Varies by tool")
    }

    @Test func claudeDisableAndInvocationControlsStayWithClaude() throws {
        let (off, _, _) = try fixture(claudeOverrides: ["review": "off"])
        #expect(off.configuration(for: .claude).availability == .disabled)
        #expect(off.configuration(for: .codex).isAvailable)
        #expect(off.codexSwitchAction == .disable)
        let (manual, _, _) = try fixture(frontmatter: "disable-model-invocation: true\n")
        #expect(manual.configuration(for: .claude).isAvailable)
        #expect(!manual.configuration(for: .claude).isListed)
        #expect(manual.configuration(for: .cursor).isListed)
        #expect(manual.configuration(for: .codex).isListed)
    }

    @Test func openCodeAllowAskDenyDoNotChangeSharedConsumers() throws {
        let (skill, _, _) = try fixture()
        for (permission, expected) in [("allow", CapabilityAvailability.available), ("ask", .needsApproval), ("deny", .disabled)] {
            var inv = Inventory(); inv.skills = [skill]
            inv.capabilityPolicies = [CapabilityPolicyScanner.openCode("{\"permission\":{\"skill\":{\"*\":\"allow\",\"rev*\":\"\(permission)\"}}}", source: "/fixture/opencode.json")]
            #expect(CapabilityResolver.skills(in: inv, agent: .opencode, project: nil).first?.state.availability == expected)
            #expect(CapabilityResolver.skills(in: inv, agent: .codex, project: nil).first?.state.isAvailable == true)
        }
    }

    @Test func openCodeUsesRuleOrderAndExposesSessionSpecificUncertainty() throws {
        let (skill, _, _) = try fixture()
        var inv = Inventory(); inv.skills = [skill]
        inv.capabilityPolicies = [CapabilityPolicyScanner.openCode(#"{"permission":{"skill":{"review":"deny","*":"allow"}}}"#, source: "/fixture/opencode.json")]
        #expect(CapabilityResolver.skills(in: inv, agent: .opencode, project: nil).first?.state.isAvailable == true)
        inv.capabilityPolicies = [CapabilityPolicyScanner.openCode(#"{"agent":{"plan":{"permission":{"skill":{"*":"deny"}}}}}"#, source: "/fixture/opencode.json")]
        #expect(CapabilityResolver.skills(in: inv, agent: .opencode, project: nil).first?.state.availability == .unknown)
    }

    @Test func anOpenCodeConfigWithoutSkillPermissionsRetainsTheDefault() throws {
        let (skill, _, _) = try fixture(consumers: [.opencode])
        for text in ["{}", #"{"permission":{"bash":"ask"}}"#, #"{"model":"fixture"}"#] {
            let policy = CapabilityPolicyScanner.openCode(text, source: "/fixture/opencode.json")
            #expect(policy.issue == nil && policy.rules.isEmpty)
            var inv = Inventory(); inv.skills = [skill]; inv.capabilityPolicies = [policy]
            #expect(CapabilityResolver.skills(in: inv, agent: .opencode, project: nil).first?.state.isAvailable == true)
        }
    }

    @Test func aProjectOverrideAppliesToUserSkillsAndCannotBeUndoneByAUserSwitch() throws {
        let (skill, _, _) = try fixture()
        var inv = Inventory(); inv.skills = [skill]
        inv.capabilityPolicies = [.init(agent: .claude, projectPath: "/work/app", sourceFile: "/work/app/.claude/settings.json",
            rules: [.init(key: "skillOverrides.review", selector: "review", value: "off")])]
        #expect(CapabilityResolver.skills(in: inv, agent: .claude, project: nil).first?.state.isAvailable == true)
        #expect(CapabilityResolver.skills(in: inv, agent: .claude, project: "/work/apple").first?.state.isAvailable == true)
        let rows = inv.skills(context: .project("/work/app"), agent: .claude)
        #expect(rows.first?.configuration(for: .claude).availability == .disabled)
        if case .unavailable = rows.first?.claudeSwitchAction {} else { Issue.record("A user switch cannot clear the project override") }
        #expect(inv.skills(context: .project("/work/app/src"), agent: .claude).first?.configuration(for: .claude).isAvailable == true)
    }

    @Test func symlinkBindingsPreserveToolsAndProjectsAndReadPhysicalContentOnce() throws {
        let (skill, claude, codex) = try fixture()
        let root = TestSandbox.tempDirectory("skill-bindings")
        let first = root.appending(path: "one"), second = root.appending(path: "two")
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: URL(fileURLWithPath: skill.path))
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: URL(fileURLWithPath: skill.path))
        let cache = SkillContentCache()
        let a = try #require(SkillScanner.parse(dir: first, skillFile: first.appending(path: "SKILL.md"),
            location: SkillLocation(url: root, scope: .project, owner: .codex, visibleTo: [.codex], projectPath: "/work/a"), claude: claude, codex: codex, lock: [:], contentCache: cache))
        let b = try #require(SkillScanner.parse(dir: second, skillFile: second.appending(path: "SKILL.md"),
            location: SkillLocation(url: root, scope: .project, owner: .cursor, visibleTo: [.cursor], projectPath: "/work/b"), claude: claude, codex: codex, lock: [:], contentCache: cache))
        let merged = SkillScanner.mergeBindings([a, b])
        #expect(cache.reads == 1)
        #expect(merged.count == 1)
        #expect(merged[0].sources.count == 2)
        var inv = Inventory(); inv.skills = merged; inv.capabilityPolicies = []
        #expect(CapabilityResolver.skills(in: inv, agent: .codex, project: "/work/a/sub").count == 1)
        #expect(CapabilityResolver.skills(in: inv, agent: .cursor, project: "/work/a").isEmpty)
        #expect(CapabilityResolver.skills(in: inv, agent: .cursor, project: "/work/b").first?.binding.path == second.path)
    }

    @Test func independentSameNameCopiesAndPluginNamespacesRemainSeparate() throws {
        let (a, _, _) = try fixture(), (b, _, _) = try fixture()
        #expect(SkillScanner.mergeBindings([a, b]).count == 2)
        var plugin = a; plugin.pluginId = "plugin@fixture"
        plugin.sourceBindings = plugin.sources.map { var s = $0; s.pluginId = plugin.pluginId; return s }
        #expect(SkillScanner.mergeBindings([a, plugin]).count == 2)
        #expect(a.id != plugin.id)
        var other = plugin; other.pluginId = "second@fixture"
        #expect(other.id != plugin.id)
    }

    @Test func brokenSkillLinkIsInspectableAndUnavailable() throws {
        let (_, claude, codex) = try fixture()
        let root = TestSandbox.tempDirectory("broken-skill-binding")
        try FileManager.default.createSymbolicLink(at: root.appending(path: "broken"), withDestinationURL: root.appending(path: "gone"))
        let scanned = SkillScanner.scan(location: .init(url: root, scope: .user, owner: .codex, visibleTo: [.codex]), claude: claude, codex: codex, lock: [:])
        #expect(scanned.skills.count == 1)
        #expect(scanned.skills[0].configuration(for: .codex).availability == .unavailable)
        #expect(scanned.skills[0].sourceIssue?.contains("missing") == true)
        #expect(scanned.strays.first?.reason == SkillScanner.brokenSymlinkReason)
        var other = scanned.skills[0]
        other.path += "-another"
        other.sourceBindings = other.sources.map { var s = $0; s.path = other.path; s.physicalPath += "-another"; return s }
        var inv = Inventory(); inv.skills = [scanned.skills[0], other]; inv.capabilityPolicies = []
        for index in inv.skills.indices {
            inv.skills[index].sourceBindings = inv.skills[index].sources.map { var s = $0; s.agent = .cursor; return s }
        }
        #expect(CapabilityResolver.skills(in: inv, agent: .cursor, project: nil).allSatisfy { $0.state.availability == .unavailable })
    }

    @Test func codexPathSelectorMustNameTheFileAndLastMatchingRuleWins() throws {
        let (skill, _, _) = try fixture()
        let source = "/fixture/config.toml"
        let binding = try #require(skill.sources.first { $0.agent == .codex })
        let folder = CapabilityPolicy(agent: .codex, sourceFile: source, rules: [.init(key: "skills.config", selector: skill.path, value: "false", byPath: true)])
        #expect(CapabilityResolver.applying([folder], to: skill, binding: binding, initial: .init()).isAvailable)
        let file = CapabilityPolicy(agent: .codex, sourceFile: source, rules: [.init(key: "skills.config", selector: skill.skillFilePath, value: "false", byPath: true), .init(key: "skills.config", selector: skill.name, value: "true")])
        #expect(CapabilityResolver.applying([file], to: skill, binding: binding, initial: .init()).isAvailable)
    }

    @Test func cursorProjectDefinitionShadowsUserEvenWhenDisabled() {
        var inv = Inventory()
        let user = server(), project = server(project: "/work/app", fields: ["command": "/usr/bin/false", "enabled": false])
        inv.mcpServers = [user, project]
        let resolved = CapabilityResolver.mcp(in: inv, agent: .cursor, project: "/work/app")
        #expect(resolved.first { $0.id == user.id }?.state.availability == .overridden)
        #expect(resolved.first { $0.id == project.id }?.state.availability == .disabled)
        #expect(CapabilityResolver.mcp(in: inv, agent: .cursor, project: "/work/other").first?.state.isAvailable == true)
    }

    @Test func claudeLocalPrecedesProjectAndUserAndOtherToolsRemainIndependent() {
        var inv = Inventory()
        let user = server(.claude), project = server(.claude, project: "/work/app", file: "/work/app/.mcp.json")
        let local = server(.claude, project: "/work/app", file: "/fixture/.claude.json")
        let cursor = server(.cursor, project: "/work/app", file: project.sourceFile)
        inv.mcpServers = [user, project, local, cursor]
        #expect(Set(inv.mcpServers.map(\.id)).count == 4)
        let resolved = CapabilityResolver.mcp(in: inv, agent: .claude, project: "/work/app")
        #expect(resolved.filter { $0.state.isAvailable }.map(\.id) == [local.id])
        #expect(CapabilityResolver.mcp(in: inv, agent: .cursor, project: "/work/app").first?.id == cursor.id)
    }

    @Test func claudeProjectDisableAppliesToInheritedServersOnlyInThatFolder() throws {
        let file = TestSandbox.tempDirectory("claude-mcp-disabled").appending(path: ".claude.json")
        try #"{"projects":{"/private/tmp/app":{"disabledMcpServers":["my_server","local","plugin:tools:remote"]}}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        var inv = Inventory()
        let project = "/tmp/app"
        inv.capabilityPolicies = [
            CapabilityPolicyScanner.read(agent: .claude, file: file.path),
            .init(agent: .claude, projectPath: project, sourceFile: project + "/.claude/settings.json")
        ]
        var user = server(.claude, file: file.path)
        user.name = "my.server"
        inv.mcpServers = [user]
        let disabled = try #require(inv.mcp(context: .project(project)).first)
        #expect(disabled.state.availability == .disabled)
        #expect(!disabled.server.enabled && disabled.server.enabledReason == ClaudeProjectMCPSwitches.disabledReason)
        #expect(CapabilityResolver.benchCandidates(in: inv).isEmpty)
        #expect(inv.mcp(context: .user).first?.state.isAvailable == true)
        #expect(inv.mcp(context: .all).first?.state.isAvailable == true)
        #expect(inv.mcp(context: .project(project + "/child")).first?.state.isAvailable == true)
        inv.capabilityPolicies?.append(.init(agent: .claude, projectPath: "/tmp/b", sourceFile: "/tmp/b/.claude/settings.json"))
        #expect(CapabilityResolver.benchCandidates(in: inv).map(\.id) == [user.id])

        var inherited = server(.claude, project: "/tmp", file: "/tmp/.mcp.json")
        inherited.name = "local"
        inv.mcpServers = [inherited]
        #expect(inv.mcp(context: .project(project)).first?.state.availability == .disabled)
        #expect(inv.mcp(context: .project("/tmp/b")).first?.state.isAvailable == true)

        let id = "tools@fixture"
        inv.plugins = [PluginRecord(agent: .claude, identifier: id, name: "tools", enabled: true, sizeBytes: 1,
            skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 2, usageCount: 0, isCached: true, issues: [])]
        inv.capabilityPolicies?.append(.init(agent: .claude, sourceFile: "/fixture/settings.json", pluginSwitches: [id: true]))
        inv.mcpServers = ["remote", "my.server"].map { name in
            var plugin = server(.claude)
            plugin.scope = .plugin; plugin.pluginId = id; plugin.name = name
            return plugin
        }
        #expect(inv.mcp(context: .project(project)).filter { $0.state.isAvailable }.map(\.server.name) == ["my.server"])
    }

    @Test func codexAndOpenCodeMergePartialMapsAndPreserveExplicitEmptyLists() {
        for agent in [AgentKind.codex, .opencode] {
            var inv = Inventory()
            let user = server(agent, fields: ["command": "/usr/bin/true", "args": ["one"], "env": ["A": "a", "B": "b"], "enabled_tools": ["read"]])
            let project = server(agent, project: "/work/app", fields: ["args": [], "env": ["B": "project"], "enabled_tools": [], "enabled": false])
            inv.mcpServers = [user, project]
            let resolved = CapabilityResolver.mcp(in: inv, agent: agent, project: "/work/app")
            let winner = resolved.first { $0.id == project.id }
            #expect(winner?.server.command == "/usr/bin/true")
            #expect(winner?.server.args == [])
            #expect(winner?.server.env == ["A": "a", "B": "project"])
            #expect(winner?.server.toolAllowList == [])
            #expect(winner?.server.toolAllowListConfigured == true)
            #expect(winner?.state.availability == .disabled)
            #expect(winner?.contributingSources.count == 2)
        }
    }

    @Test func untrustedCodexLayerDoesNotShadowUserConfiguration() {
        var inv = Inventory()
        var project = server(.codex, project: "/work/app"); project.enabled = false; project.enabledReason = MCPScanner.untrustedProjectReason
        let user = server(.codex)
        inv.mcpServers = [user, project]
        let resolved = CapabilityResolver.mcp(in: inv, agent: .codex, project: "/work/app")
        #expect(resolved.first { $0.id == user.id }?.state.isAvailable == true)
        #expect(resolved.first { $0.id == project.id }?.state.availability == .needsApproval)
        #expect(!CapabilityResolver.benchCandidates(in: inv).contains { $0.id == project.id })
    }

    @Test func accountControlledPluginAndItsChildrenAreUnknown() throws {
        let (original, _, _) = try fixture(consumers: [.codex])
        let id = "fixture@openai-curated-remote"
        let policy = CodexPluginPolicy(usesBackend: true, configured: [:], installed: [id]).decide(id)
        #expect(!policy.enabled && policy.unknown && !policy.configSwitches)
        var skill = original; skill.pluginId = id
        skill.sourceBindings = skill.sources.map { var b = $0; b.pluginId = id; return b }
        var mcp = server(.codex); mcp.pluginId = id; mcp.unknownStateReason = policy.reason
        var inv = Inventory(); inv.skills = [skill]; inv.mcpServers = [mcp]; inv.capabilityPolicies = []
        inv.plugins = [PluginRecord(agent: .codex, identifier: id, name: "fixture", enabled: false, sizeBytes: 30_000_000,
            skillCount: 1, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 1, usageCount: 0, isCached: true,
            issues: [], configSwitches: false, unknownStateReason: policy.reason)]
        #expect(CapabilityResolver.skills(in: inv, agent: .codex, project: nil).first?.state.availability == .unknown)
        #expect(CapabilityResolver.mcp(in: inv, agent: .codex, project: nil).first?.state.availability == .unknown)
        #expect(CapabilityResolver.benchCandidates(in: inv).isEmpty)
        SkillScanner.resolveStates(in: &inv)
        #expect(inv.skills[0].configuration(for: .codex).availability == .unknown)
    }

    @Test func missingMalformedAndChangedPolicySourcesAreDistinct() throws {
        let root = TestSandbox.tempDirectory("policy-evidence"), file = root.appending(path: "settings.json")
        let empty = CapabilityPolicyScanner.read(agent: .claude, file: file.path, strict: true)
        #expect(empty.issue == nil && empty.contentHash == nil)
        try "{".write(to: file, atomically: true, encoding: .utf8)
        let malformed = CapabilityPolicyScanner.read(agent: .claude, file: file.path, strict: true)
        #expect(malformed.issue?.contains("Malformed") == true)
        try "{}".write(to: file, atomically: true, encoding: .utf8)
        let valid = CapabilityPolicyScanner.read(agent: .claude, file: file.path, strict: true)
        #expect(valid.issue == nil && valid.contentHash != malformed.contentHash)
    }

    @Test(arguments: ["", " \t\r\n", "\u{FEFF}", "\u{FEFF} \r\n"])
    func blankClaudeSettingsDoNotInvalidateAvailableCapabilities(_ text: String) throws {
        let (skill, _, _) = try fixture()
        let file = TestSandbox.tempDirectory("blank-policy").appending(path: "settings.json")
        try text.write(to: file, atomically: true, encoding: .utf8)
        let policy = CapabilityPolicyScanner.read(agent: .claude, file: file.path, strict: true)
        #expect(JSONC.strictError(Data(text.utf8)) == nil)
        #expect(policy.issue == nil)
        #expect(policy.contentHash == FS.sha256(Data(text.utf8)))
        var inventory = Inventory()
        inventory.skills = [skill]; inventory.mcpServers = [server(.claude)]
        inventory.capabilityPolicies = [policy]
        #expect(CapabilityResolver.skills(in: inventory, agent: .claude, project: nil).first?.state.isAvailable == true)
        #expect(CapabilityResolver.benchCandidates(in: inventory).count == 1)
    }

    @Test func incompleteSourceCannotProduceAvailableSkillsOrBenchCandidates() throws {
        let (skill, _, _) = try fixture()
        var inv = Inventory(); inv.skills = [skill]; inv.mcpServers = [server(.codex)]
        inv.capabilityPolicies = [.init(agent: .codex, sourceFile: "/fixture/config.toml", issue: "Folder access denied")]
        #expect(CapabilityResolver.skills(in: inv, agent: .codex, project: nil).first?.state.availability == .unknown)
        #expect(CapabilityResolver.benchCandidates(in: inv).isEmpty)
        #expect(inv.capabilityIssues(agent: .codex, context: .user).count == 1)
        #expect(CapabilityResolver.skills(in: inv, agent: .cursor, project: nil).first?.state.isAvailable == true)
    }

    @Test func failedEmptyDiscoveryStaysUnknownInDoctorAndForecasts() async throws {
        let (_, claude, codex) = try fixture()
        var inv = Inventory()
        inv.capabilityPolicies = [.init(agent: .codex, sourceFile: "/fixture/config.toml", issue: "Read access denied")]
        var cache = ContextForecaster.FileTokenCache()
        let forecast = ContextForecaster.projectItems(agent: .codex, project: "/fixture/project", inv: inv, bench: [:],
            claude: claude, codex: codex, claudeWindow: 200_000, cache: &cache)
        #expect(forecast.items.contains { $0.category == .skills && $0.tokensUnknown })
        #expect(forecast.items.contains { $0.category == .mcpTools && $0.tokensUnknown })
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        #expect(findings.contains { $0.id.hasPrefix("capability.source.codex.") && $0.detail == "Read access denied" })
    }

    @Test func resolutionUsesSnapshotWithoutReadingChangedOrDeletedSources() throws {
        let (skill, _, _) = try fixture()
        var inv = Inventory(); inv.skills = [skill]; inv.capabilityPolicies = []
        try FileManager.default.removeItem(atPath: skill.path)
        for _ in 0..<100 {
            #expect(CapabilityResolver.skills(in: inv, agent: .codex, project: "/work/app").first?.state.isAvailable == true)
        }
    }

    @Test func optionalEvidenceDecodesOldInventoryAndNewSnapshotRoundTrips() throws {
        let (skill, _, _) = try fixture()
        var inv = Inventory(); inv.skills = [skill]; inv.capabilityPolicies = []
        let data = try JSONEncoder().encode(inv)
        let decoded = try JSONDecoder().decode(Inventory.self, from: data)
        #expect(decoded.skills[0].sources == skill.sources)
        #expect(decoded.skills[0].configurationStates == skill.configurationStates)
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        // Derived lookups are rebuilt on demand, never written.
        #expect(old["capabilityCache"] == nil && old["capabilityPolicies"] != nil)
        old.removeValue(forKey: "capabilityPolicies"); old.removeValue(forKey: "capabilityRepositoryRoots")
        var records = try #require(old["skills"] as? [[String: Any]])
        for key in ["sourceBindings", "configurationStates", "sourceIssue", "sourceMissing"] { records[0].removeValue(forKey: key) }
        old["skills"] = records
        let legacy = try JSONDecoder().decode(Inventory.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.capabilityPolicies == nil)
        #expect(legacy.skills[0].sources.count == skill.visibleTo.count)
    }

    @Test func aPartialEnabledServerInheritsItsLaunchCommand() {
        for agent in [AgentKind.codex, .opencode] {
            var inv = Inventory(); inv.capabilityPolicies = []
            let user = server(agent), project = server(agent, project: "/work/app", fields: ["env": ["MODE": "local"]])
            inv.mcpServers = [user, project]
            let rows = CapabilityResolver.mcp(in: inv, agent: agent, project: "/work/app")
            #expect(rows.first { $0.id == project.id }?.state.isAvailable == true)
            #expect(rows.first { $0.id == user.id }?.state.availability == .merged)
            #expect(CapabilityResolver.benchCandidates(in: inv).map(\.id) == [project.id])
        }
    }

    @Test func logicalAliasNamesKeepTheirOwnClaudeOverrides() throws {
        let (skill, _, _) = try fixture(consumers: [.claude])
        var a = skill.sources[0], b = a
        a.path = "/aliases/one"; a.skillFilePath = a.path + "/SKILL.md"
        b.path = "/aliases/two"; b.skillFilePath = b.path + "/SKILL.md"
        var shared = skill; shared.sourceBindings = [a, b]
        var inv = Inventory(); inv.skills = [shared]
        inv.capabilityPolicies = [.init(agent: .claude, sourceFile: "/fixture/settings.json", rules: [.init(key: "skillOverrides.one", selector: "one", value: "off")])]
        let resolved = CapabilityResolver.skills(in: inv, agent: .claude, project: nil)
        #expect(resolved.first { $0.binding.path == a.path }?.state.availability == .disabled)
        #expect(resolved.first { $0.binding.path == b.path }?.state.isAvailable == true)
        if case .unavailable = shared.claudeSwitchAction {} else { Issue.record("Multiple aliases need a binding-specific edit") }
    }

    @Test func aNestedRepositoryDoesNotInheritOuterRepositorySources() {
        var inv = Inventory(); inv.capabilityPolicies = []
        inv.capabilityRepositoryRoots = ["/work/outer": "/work/outer", "/work/outer/inner": "/work/outer/inner"]
        let outer = server(.codex, project: "/work/outer"), inner = server(.codex, project: "/work/outer/inner")
        inv.mcpServers = [outer, inner]
        #expect(CapabilityResolver.mcp(in: inv, agent: .codex, project: "/work/outer/inner/src").map(\.id) == [inner.id])
        #expect(CapabilityResolver.applies("/private/tmp/project", to: "/tmp/project/src"))
        #expect(!CapabilityResolver.applies("/tmp/project", to: "/tmp/project-two"))
    }

    @Test func capabilityPathsAreLexicalEvenWhenAnAncestorIsASymlink() throws {
        let root = TestSandbox.tempDirectory("lexical-capability-paths")
        let target = root.appending(path: "elsewhere/nested")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let alias = root.appending(path: "alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let expected = CapabilityResolver.path(root.path) + "/skill"
        #expect(CapabilityResolver.path(alias.path + "/../skill") == expected)
        try FileManager.default.removeItem(at: alias)
        #expect(CapabilityResolver.path(alias.path + "/../skill") == expected)
        for (input, output) in [
            ("/work//app/./src/../", "/work/app"), ("/../../app", "/app"),
            ("/private/tmp/app", "/tmp/app"), ("/private/var/app", "/var/app"),
            ("/private/etc/app", "/etc/app"), ("/private/tmp-other/app", "/private/tmp-other/app"),
            ("/work/日本語 space/../app", "/work/app"), ("/", "/")
        ] {
            #expect(CapabilityResolver.path(input) == output)
        }
        #expect(CapabilityResolver.path("~/fixture") == CapabilityResolver.path(FS.home.path + "/fixture"))
    }

    @Test func discoveryIssuesPreserveMatchingAndNormalizeEachInputOnce() throws {
        let root = TestSandbox.tempDirectory("discovery-issue-normalization")
        let skills = root.appending(path: "skills"), nested = skills.appending(path: "nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let other = root.appending(path: "skills-other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let locations = [skills, nested, other, skills].enumerated().map { i, url in
            SkillLocation(url: url, scope: .project, owner: .codex, visibleTo: i == 3 ? [.claude] : [.codex],
                projectPath: "/fixture/project-\(i)")
        }
        let paths = [skills.path, nested.path + "/SKILL.md", skills.path + "//./日本語.md",
            skills.path + "/../skills-other/SKILL.md", other.path + "/SKILL.md",
            root.path + "/skills-extra/SKILL.md", "/private" + skills.path + "/alias.md"]
        let attempts = paths.enumerated().map { i, path in
            GuardedIO.Attempt(path: path, seconds: 0, outcome: .skipped(reason: "fixture"), sequence: i)
        }
        let report = ScanIOReport(unreadable: attempts + [attempts[0]])
        // The original exhaustive rule is the reference, including order, lexical aliases,
        // path-component boundaries and first-per-agent de-duplication.
        var expected: [CapabilityPolicy] = [], seen = Set<String>()
        for location in locations {
            for issue in report.unreadable where CapabilityResolver.applies(location.url.path, to: issue.path) {
                for agent in location.visibleTo where seen.insert(agent.rawValue + "|" + issue.path).inserted {
                    expected.append(CapabilityPolicy(agent: agent, projectPath: location.projectPath,
                        sourceFile: issue.path, issue: issue.outcome.explanation, affectsMCP: false, affectsPlugins: false))
                }
            }
        }
        var normalizations = 0
        let result = CapabilityPolicyScanner.discoveryIssues(locations: locations, io: report) { path in
            normalizations += 1
            return CapabilityResolver.path(path)
        }
        #expect(result == expected)
        #expect(normalizations == report.unreadable.count + locations.count)
        // Many duplicate captured locations do not multiply path normalization work.
        normalizations = 0
        let repeated = Array(repeating: locations[0], count: 100)
        _ = CapabilityPolicyScanner.discoveryIssues(locations: repeated, io: report) { path in
            normalizations += 1
            return CapabilityResolver.path(path)
        }
        #expect(normalizations == report.unreadable.count + repeated.count)
    }

    @Test func aggregatePluginResolutionPreservesPolicyOrderDefaultsAndUnknownEvidence() {
        let id = "review@fixture"
        let base = PluginRecord(agent: .claude, identifier: id, name: "review", enabled: true,
            sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0,
            mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])
        let a = "/work/a", nested = "/work/a/nested", b = "/work/b"
        // Keep a straightforward exhaustive reference for the optimized aggregate's early exits.
        func reference(_ plugin: PluginRecord, in inventory: Inventory) -> CapabilityState {
            let contexts = [String?.none] + inventory.capabilityProjects.map(Optional.some)
            let states = contexts.filter { CapabilityResolver.applies(plugin.projectPath, to: $0) }.map { project in
                CapabilityResolver.pluginState(plugin, policies: (inventory.capabilityPolicies ?? []).filter {
                    CapabilityResolver.policyApplies($0, to: project)
                        && CapabilityResolver.applies($0.projectPath, to: project, in: inventory)
                })
            }
            if Set(states.map(\.availability)).count > 1 {
                return CapabilityState(availability: .unknown, reason: "Plugin state varies by project. Select a configuration context to inspect the applicable policy.", control: .plugin)
            }
            return states.first ?? plugin.configurationState
        }
        for agent in [AgentKind.claude, .codex, .cursor] {
            let global = CapabilityPolicy(agent: agent, sourceFile: "/fixture/user.json")
            let neutral = CapabilityPolicy(agent: agent, projectPath: a, sourceFile: a + "/settings.json")
            let on = CapabilityPolicy(agent: agent, projectPath: a, sourceFile: a + "/settings.json", pluginSwitches: [id: true])
            let off = CapabilityPolicy(agent: agent, projectPath: b, sourceFile: b + "/settings.json", pluginSwitches: [id: false])
            let inherited = CapabilityPolicy(agent: agent, projectPath: a, sourceFile: a + "/config.json", pluginSwitches: [id: false])
            let failure = CapabilityPolicy(agent: agent, projectPath: nested, sourceFile: nested + "/config.json", issue: "Unreadable")
            let irrelevant = CapabilityPolicy(agent: .opencode, projectPath: b, sourceFile: b + "/other.json", issue: "Other tool")
            var untrusted = off; untrusted.trusted = false
            var skillsOnly = failure; skillsOnly.affectsPlugins = false
            let policies: [[CapabilityPolicy]] = [[], [global], [neutral], [on], [global, neutral],
                [global, on, off], [global, inherited, failure], [global, skillsOnly, irrelevant],
                [global, on, untrusted], [neutral, global], [on, global, inherited]]
            for layers in policies {
                var inventory = Inventory()
                inventory.capabilityPolicies = layers
                inventory.capabilityRepositoryRoots = [a: a, nested: nested, b: b]
                for project in [String?.none, a, nested, "/work/missing"] {
                    var plugin = base; plugin.agent = agent; plugin.projectPath = project
                    #expect(inventory.pluginState(plugin, context: .all) == reference(plugin, in: inventory))
                }
            }
        }
    }

    /// The scope test as resolution first ran it: every captured directory normalized and compared, the longest
    /// one containing the working directory naming the boundary. The reference for the indexed lookup.
    private static func linearScopeIncludes(_ source: String?, project: String?, roots: [String: String]?) -> Bool {
        guard let source else { return true }
        guard let project else { return false }
        let cwd = CapabilityResolver.path(project)
        var nearest: (length: Int, root: String)?
        for (key, root) in roots ?? [:] {
            let key = CapabilityResolver.path(key)
            if CapabilityResolver.applies(key, to: cwd), key.count > (nearest?.length ?? -1) {
                nearest = (key.count, CapabilityResolver.path(root))
            }
        }
        let normalized = CapabilityResolver.path(source)
        return CapabilityResolver.applies(normalized, to: cwd) && (nearest.map { CapabilityResolver.applies($0.root, to: normalized) } ?? true)
    }

    @Test func aProjectScopeFindsTheBoundaryTheSearchOverEveryCapturedDirectoryFound() {
        let roots: [[String: String]?] = [nil, [:], [
            "/work/outer": "/work/outer", "/work/outer/inner": "/work/outer/inner",
            "/private/tmp/repo": "/private/tmp/repo", "/work/trailing/": "/work/trailing",
            "/work/dots/./x/..": "/work/dots", "/home/user/proj": "/home/user", "/home": "/home",
            "/work/dup": "/work/dup", "/work/dup/": "/work",
        ], ["/": "/", "/work/outer/inner": "/work/outer"]]
        let projects: [String?] = [nil, "/", "/work", "/work/outer", "/work/outer/inner/src", "/work/outer-two",
                                   "/tmp/repo/src", "/private/tmp/repo", "/work/trailing/x", "/work/dots/y",
                                   "/home/user/proj/sub", "/work/dup/z", "/elsewhere"]
        let sources: [String?] = [nil, "/", "/work", "/work/outer", "/work/outer/inner", "/tmp/repo", "/private/tmp/repo/src",
                                  "/work/trailing", "/work/dots", "/home", "/home/user", "/home/user/proj", "/work/dup", "/elsewhere"]
        for map in roots {
            var inventory = Inventory()
            inventory.capabilityRepositoryRoots = map
            for project in projects {
                let scope = CapabilityResolver.ProjectScope(project, in: inventory)
                for source in sources {
                    #expect(scope.includes(source) == Self.linearScopeIncludes(source, project: project, roots: map),
                            "\(source ?? "nil") from \(project ?? "nil") with \(map.map { "\($0.count) roots" } ?? "no roots")")
                }
            }
        }
    }

    /// A home folder that is a project of its own captures the user's configuration file twice: once as the user
    /// layer and once as that project's layer, with every other project under it — the shape that froze
    /// Agents ▸ Codex. The resolved aggregate must still be the one resolving every project in turn gives.
    @Test func aHomeFolderProjectResolvesTheAggregateEveryProjectGives() {
        let id = "review@fixture"
        let home = "/work/home", app = "/work/home/app", nested = "/work/home/app/nested", loose = "/work/home/loose"
        func reference(_ plugin: PluginRecord, in inventory: Inventory) -> CapabilityState {
            let contexts = [String?.none] + inventory.capabilityProjects.map(Optional.some)
            let states = contexts.filter { CapabilityResolver.applies(plugin.projectPath, to: $0) }.map { project in
                CapabilityResolver.pluginState(plugin, policies: (inventory.capabilityPolicies ?? []).filter {
                    CapabilityResolver.policyApplies($0, to: project)
                        && Self.linearScopeIncludes($0.projectPath, project: project, roots: inventory.capabilityRepositoryRoots)
                })
            }
            if Set(states.map(\.availability)).count > 1 {
                return CapabilityState(availability: .unknown, reason: "Plugin state varies by project. Select a configuration context to inspect the applicable policy.", control: .plugin)
            }
            return states.first ?? plugin.configurationState
        }
        for agent in [AgentKind.claude, .codex, .cursor] {
            let file = agent == .claude ? "/.claude/settings.json" : "/config.toml"
            let user = CapabilityPolicy(agent: agent, sourceFile: home + file, pluginSwitches: [id: true])
            let homeOn = CapabilityPolicy(agent: agent, projectPath: home, sourceFile: home + file, pluginSwitches: [id: true])
            var homeOff = homeOn; homeOff.pluginSwitches = [id: false]
            let appOff = CapabilityPolicy(agent: agent, projectPath: app, sourceFile: app + "/config.json", pluginSwitches: [id: false])
            let failure = CapabilityPolicy(agent: agent, projectPath: nested, sourceFile: nested + "/config.json", issue: "Unreadable")
            let neutral = (0..<40).map { CapabilityPolicy(agent: agent, projectPath: home + "/work/p\($0)", sourceFile: home + "/work/p\($0)/config.json") }
            let layerSets: [[CapabilityPolicy]] = [[user, homeOn] + neutral, [user, homeOff] + neutral, [homeOn] + neutral,
                                                    [user, homeOn, appOff] + neutral, [user, homeOn, failure] + neutral, [user, homeOff, appOff]]
            let rootSets: [[String: String]] = [
                Dictionary(uniqueKeysWithValues: ([home, app, nested, loose] + neutral.compactMap(\.projectPath)).map { ($0, $0) }),
                [home: home, app: app],   // `nested` and `loose` record no boundary, so the home layer reaches them
                [app: home, nested: nested, home: home],
            ]
            for layers in layerSets {
                for roots in rootSets {
                    var inventory = Inventory()
                    inventory.capabilityPolicies = layers
                    inventory.capabilityRepositoryRoots = roots
                    for owner in [String?.none, home, app, loose, "/elsewhere"] {
                        var plugin = PluginRecord(agent: agent, identifier: id, name: "review", enabled: true,
                            sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0,
                            mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])
                        plugin.projectPath = owner
                        let expected = reference(plugin, in: inventory)
                        #expect(inventory.pluginState(plugin, context: .all) == expected, "\(agent) \(owner ?? "user")")
                        // The second answer comes from the cache and must be the same one.
                        #expect(inventory.pluginState(plugin, context: .all) == expected)
                    }
                }
            }
        }
    }

    @Test func aggregatePluginStatesFollowTheInventoryTheyWereResolvedFrom() {
        let id = "review@fixture", home = "/work/home", app = "/work/home/app"
        var plugin = PluginRecord(agent: .cursor, identifier: id, name: "review", enabled: true,
            sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0,
            mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])
        plugin.projectPath = app
        var inventory = Inventory()
        inventory.capabilityPolicies = [
            CapabilityPolicy(agent: .cursor, sourceFile: "/fixture/user.json", pluginSwitches: [id: true]),
            CapabilityPolicy(agent: .cursor, projectPath: home, sourceFile: home + "/config.json", pluginSwitches: [id: false]),
            CapabilityPolicy(agent: .cursor, projectPath: app, sourceFile: app + "/mcp.json"),
        ]
        inventory.capabilityRepositoryRoots = [home: home, app: app]
        #expect(inventory.capabilityProjects == [home, app])
        #expect(inventory.pluginState(plugin, context: .all).availability == .available)
        let before = inventory

        // A boundary that no longer stops at the app's own repository lets the home layer reach it.
        inventory.capabilityRepositoryRoots = [home: home]
        #expect(inventory.pluginState(plugin, context: .all).availability == .disabled)
        #expect(before.pluginState(plugin, context: .all).availability == .available)

        // A changed switch is resolved afresh.
        inventory.capabilityPolicies?[1].pluginSwitches[id] = true
        #expect(inventory.pluginState(plugin, context: .all).availability == .available)
        // With no switch left, the record's own state decides, so a changed record must not reuse the old answer.
        inventory.capabilityPolicies?.removeAll { $0.pluginSwitches[id] != nil }
        #expect(inventory.pluginState(plugin, context: .all).availability == .available)
        plugin.enabled = false
        #expect(inventory.pluginState(plugin, context: .all).availability == .disabled)

        // The projects follow the records that name them.
        inventory.capabilityPolicies = []
        #expect(inventory.capabilityProjects.isEmpty)
        inventory.mcpServers = [server(.cursor, project: app)]
        #expect(inventory.capabilityProjects == [app])
    }

    @Test func benchEvidenceContinuesUntilEveryCurrentContextMatchesAndRejectsExpiredResults() throws {
        let user = server(.codex)
        let project = server(.codex, project: "/work/app", fields: ["command": "/usr/bin/true", "args": ["project"]])
        var inventory = Inventory()
        inventory.mcpServers = [user, project]
        inventory.capabilityPolicies = []
        let now = Date()
        func result(_ server: MCPServerRecord) -> MCPBenchResult {
            MCPBenchResult(serverId: server.id, date: now, ok: true, initializeMs: 1, toolsListMs: 1,
                totalMs: 2, toolCount: 0, resourceCount: 0, promptCount: 0, schemaBytes: 0,
                schemaTokensEstimate: 0, tools: [], stderrTail: "", configFingerprint: MCPBench.configFingerprint(server))
        }
        let userTarget = try #require(CapabilityResolver.mcp(in: inventory, agent: .codex, project: nil).first)
        let projectTarget = try #require(CapabilityResolver.mcp(in: inventory, agent: .codex, project: "/work/app").first { $0.id == project.id })
        var results = [user.id: result(userTarget.server), project.id: result(projectTarget.server)]
        let evidence = CapabilityResolver.currentBenchEvidence(in: inventory, bench: results, now: now)
        #expect(Set(evidence.keys) == Set(results.keys))
        #expect(evidence[user.id]?.resolution.workingDirectory == nil)
        #expect(evidence[project.id]?.resolution.workingDirectory == "/work/app")
        results[user.id]?.date = now.addingTimeInterval(-MCPBench.freshnessInterval - 1)
        results[project.id]?.date = now.addingTimeInterval(1)
        #expect(CapabilityResolver.currentBenchEvidence(in: inventory, bench: results, now: now).isEmpty)
    }

    @Test func cachedScopeInputsMatchTheFullOrderedSearchAndFollowInventoryChanges() {
        let home = "/fixture/home", project = home + "/project", nested = project + "/nested"
        var inventory = Inventory()
        inventory.capabilityRepositoryRoots = [home: home, project: project, nested: nested]
        inventory.capabilityPolicies = [
            CapabilityPolicy(agent: .claude, sourceFile: "/fixture/user.json"),
            CapabilityPolicy(agent: .claude, projectPath: home + "/./project", sourceFile: project + "/settings.json"),
            CapabilityPolicy(agent: .claude, projectPath: project, sourceFile: project + "/.mcp.json"),
            CapabilityPolicy(agent: .codex, projectPath: home, sourceFile: home + "/config.toml"),
            CapabilityPolicy(agent: .codex, projectPath: nested, sourceFile: nested + "/config.toml", trusted: false),
        ]
        inventory.mcpServers = [server(.claude), server(.claude, project: project),
                                server(.codex, project: nested), server(.cursor, project: home)]

        func compare(_ inventory: Inventory) {
            for agent in [AgentKind.claude, .codex, .cursor] {
                for path in [String?.none, home, project, nested, project + "/child", "/fixture/other"] {
                    let scope = CapabilityResolver.ProjectScope(path, in: inventory)
                    let policies = (inventory.capabilityPolicies ?? []).filter { $0.agent == agent && scope.includes($0) }
                    let servers = inventory.mcpServers.filter { $0.agent == agent && scope.includes($0.projectPath) }
                    #expect(inventory.scopedPolicies(agent, scope: scope) == policies)
                    #expect(inventory.scopedMCPServers(agent, scope: scope) == servers)
                }
            }
        }
        compare(inventory)
        let before = inventory
        inventory.capabilityPolicies?[2].projectPath = nested
        inventory.mcpServers[1].projectPath = nested
        inventory.capabilityRepositoryRoots?[nested] = project
        compare(inventory)
        compare(before) // The modified copy cannot invalidate or replace the original's cached inputs.
    }

    @Test func copilotProjectFormatsRequireTrustAndUseTheDocumentedPrecedence() {
        let map: [String: Any] = ["test": ["command": "/usr/bin/true"]]
        let wrapped: [String: Any] = ["mcpServers": map]
        let untrusted = MCPScanner.copilotProjectServers(wrapped, project: "/work/app", sourceFile: "/work/app/.mcp.json", trusted: false)
        #expect(untrusted.first?.configurationState.availability == .needsApproval)
        var inv = Inventory(); inv.capabilityPolicies = []
        inv.mcpServers = MCPScanner.copilotProjectServers(map, project: "/work/app", sourceFile: "/work/app/.mcp.json", trusted: true)
            + MCPScanner.copilotProjectServers(wrapped, project: "/work/app", sourceFile: "/work/app/.github/mcp.json", trusted: true)
            + [server(.copilot)]
        let rows = CapabilityResolver.mcp(in: inv, agent: .copilot, project: "/work/app")
        #expect(rows.filter { $0.state.isAvailable }.map(\.server.sourceFile) == ["/work/app/.mcp.json"])
        #expect(MCPScanner.copilotProjectServers(["servers": map], project: "/work/app", sourceFile: "/work/app/.vscode/mcp.json", trusted: true).isEmpty)
    }

    @Test func projectOnlyClaudePluginIsNotGloballyEnabled() throws {
        let (original, _, _) = try fixture(consumers: [.claude])
        let id = "review@fixture"
        var skill = original; skill.pluginId = id
        skill.sourceBindings = skill.sources.map { var s = $0; s.pluginId = id; return s }
        let plugin = PluginRecord(agent: .claude, identifier: id, name: "review", enabled: true, enabledScope: .project, sizeBytes: 1,
            skillCount: 1, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])
        var inv = Inventory(); inv.skills = [skill]; inv.plugins = [plugin]
        inv.capabilityPolicies = [.init(agent: .claude, sourceFile: "/fixture/settings.json"),
            .init(agent: .claude, projectPath: "/work/app", sourceFile: "/work/app/.claude/settings.json", pluginSwitches: [id: true])]
        #expect(inv.pluginState(plugin, context: .user).availability == .disabled)
        #expect(inv.pluginState(plugin, context: .project("/work/app")).isAvailable)
        #expect(inv.pluginState(plugin, context: .all).availability == .unknown)
        #expect(CapabilityResolver.skills(in: inv, agent: .claude, project: nil).first?.state.availability == .disabled)
        #expect(CapabilityResolver.skills(in: inv, agent: .claude, project: "/work/app").first?.state.isAvailable == true)
    }

    @Test func malformedServerMapIsNotSuccessfulEmptyDiscovery() throws {
        let root = TestSandbox.tempDirectory("bad-mcp-map"), file = root.appending(path: "mcp.json")
        try #"{"mcpServers":[]}"#.write(to: file, atomically: true, encoding: .utf8)
        let policy = CapabilityPolicyScanner.read(agent: .cursor, file: file.path)
        #expect(policy.issue?.contains("Unsupported mcpServers") == true)
        #expect(!policy.affectsSkills && policy.affectsMCP)
    }

    @Test func managedSkillRetainsItsSourceAndHasNoUserToggle() throws {
        let (original, _, _) = try fixture(consumers: [.claude, .codex])
        var managed = original; managed.scope = .enterprise
        managed.sourceBindings = managed.sources.map { var b = $0; b.scope = .enterprise; return b }
        if case .unavailable = managed.claudeSwitchAction {} else { Issue.record("Managed Claude skill cannot use user switch") }
        if case .unavailable = managed.codexSwitchAction {} else { Issue.record("Managed Codex skill cannot use user switch") }
        #expect(managed.sources.allSatisfy { $0.scope == .enterprise && $0.skillFilePath == original.skillFilePath })
    }

    @Test func runtimeFailureAndChangedConfigurationRemainSeparate() {
        let s = server(.codex)
        let failure = MCPBenchResult(serverId: s.id, date: Date(), ok: false, error: "fixture failure", initializeMs: 0,
            toolsListMs: 0, totalMs: 0, toolCount: 0, resourceCount: 0, promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
            tools: [], stderrTail: "", configFingerprint: MCPBench.configFingerprint(s))
        #expect(s.configurationState.isAvailable)
        #expect(CapabilityResolver.benchResult(failure, for: s, requiresFingerprint: true)?.ok == false)
        var changed = s; changed.args = ["changed"]
        #expect(CapabilityResolver.benchResult(failure, for: changed, requiresFingerprint: true) == nil)
        var legacy = failure; legacy.configFingerprint = nil
        #expect(CapabilityResolver.benchResult(legacy, for: s, requiresFingerprint: true) == nil)
    }

    @Test func latencyEstimateDoesNotResurrectAnOverriddenUserServer() {
        let user = server(.claude)
        let project = server(.claude, project: "/work/app", file: "/work/app/.mcp.json", fields: ["command": "/usr/bin/true", "enabled": false])
        let result = MCPBenchResult(serverId: user.id, date: Date(), ok: true, initializeMs: 500,
            toolsListMs: 0, totalMs: 500, toolCount: 0, resourceCount: 0, promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
            tools: [], stderrTail: "", configFingerprint: MCPBench.configFingerprint(user))
        var inv = Inventory(); inv.mcpServers = [user, project]; inv.capabilityPolicies = []
        let latency = AppModel.latencyBreakdowns(inventory: inv, bench: [user.id: result], projectEntries: ["/work/app": ["lastDuration": 1000]])
        #expect(latency["/work/app"]?.mcpServersMeasured == 0)
        #expect(latency["/work/app"]?.mcpColdStartMs == 0)
    }

    @Test func unknownPluginDoesNotBecomeACleanupOrForecastRecommendation() async throws {
        let (original, claude, codex) = try fixture(consumers: [.codex])
        let id = "review@account"
        var skill = original; skill.pluginId = id
        skill.sourceBindings = skill.sources.map { var s = $0; s.pluginId = id; return s }
        var inv = Inventory(); inv.skills = [skill]; inv.capabilityPolicies = []
        inv.plugins = [PluginRecord(agent: .codex, identifier: id, name: "review", enabled: false, sizeBytes: 100_000_000,
            skillCount: 1, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0, usageCount: 0, isCached: true,
            issues: [], configSwitches: false, unknownStateReason: "Account state unavailable")]
        var cache = ContextForecaster.FileTokenCache()
        let forecast = ContextForecaster.projectItems(agent: .codex, project: "/fixture", inv: inv, bench: [:],
            claude: claude, codex: codex, claudeWindow: 200_000, cache: &cache)
        let skills = forecast.items.filter { $0.category == .skills }
        #expect(skills.count == 1 && skills[0].tokensUnknown && skills[0].tokens == 0)
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), environment: [:])
        #expect(!findings.contains { $0.id == "plugin.disabled.cache" && $0.detail.contains(id) })
    }

    @Test func syntheticScanAndCachedFilterReceipt() throws {
        let root = TestSandbox.tempDirectory("capability-performance")
        for i in 0..<100 {
            let dir = root.appending(path: "skills/skill-\(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "---\nname: skill-\(i)\ndescription: Review fixture \(i).\n---\nReview the fixture.\n"
                .write(to: dir.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        }
        let claude = ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: "")
        let location = SkillLocation(url: root.appending(path: "skills"), scope: .shared, owner: nil, visibleTo: [.claude, .codex, .cursor])
        let start = Date()
        let cold = SkillScanner.scan(location: location, claude: claude, codex: codex, lock: [:], contentCache: SkillContentCache())
        let coldSeconds = Date().timeIntervalSince(start), warmStart = Date()
        let warm = SkillScanner.scan(location: location, claude: claude, codex: codex, lock: [:], contentCache: SkillContentCache())
        let warmSeconds = Date().timeIntervalSince(warmStart)
        #expect(cold.skills.count == 100 && warm.skills.count == 100)
        var inv = Inventory(); inv.skills = warm.skills; inv.capabilityPolicies = []
        try FileManager.default.removeItem(at: root.appending(path: "skills"))
        let filterStart = Date()
        for _ in 0..<100 {
            let rows = inv.skills(context: .project("/work/app"), agent: .codex)
            #expect(rows.count == 100)
            #expect(SkillGrouping.group(rows).count == 100)
        }
        let filterMS = Date().timeIntervalSince(filterStart) * 10
        print(String(format: "T106_SYNTHETIC skills=100 bindings=300 cold=%.3fs warm=%.3fs cached-filter-mean=%.3fms iterations=100", coldSeconds, warmSeconds, filterMS))
    }
}
