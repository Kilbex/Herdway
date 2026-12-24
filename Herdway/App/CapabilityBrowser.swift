import Foundation

/// Browsing cached configuration never scans, launches a host, or checks a server.
enum CapabilityListFilter: String, CaseIterable, Identifiable, Sendable {
    case attention, available, all
    var id: String { rawValue }
    var title: String {
        switch self {
        case .attention: "Needs attention"
        case .available: "Available by configuration"
        case .all: "All found"
        }
    }
    func includes(_ state: CapabilityState) -> Bool {
        switch self {
        case .attention: state.needsAttention
        case .available: state.isAvailable
        case .all: true
        }
    }
}

/// Kept on AppModel so leaving a category, opening an inspector and returning preserves the journey.
struct CapabilityBrowserState: Equatable, Sendable {
    var agent: AgentKind?
    enum Surface: String, CaseIterable {
        case all = "All surfaces", app = "App", agy = "agy", ide = "IDE"
    }
    var surface = Surface.all

    func includesSurface(path: String, label: String = "") -> Bool {
        guard agent == .antigravity, surface != .all else { return true }
        let parts = path.split(separator: "/")
        if parts.contains("antigravity-ide") || label.hasPrefix("Antigravity IDE") { return surface == .ide }
        if parts.contains("antigravity-cli") || label.hasPrefix("Antigravity CLI") { return surface == .agy }
        if parts.contains("antigravity") && parts.contains(".gemini") { return surface == .app }
        return true
    }
    var searches: [InventoryTab: String] = [:]
    var filters: [InventoryTab: CapabilityListFilter] = [:]
    var selections: [InventoryTab: String] = [:]
    var skillScope: ConfigScope?
    var rulesMode = 0
    var instructionSelection: String?
    var hookSelectedContent: String?
    var additionalProjects: [String] = []
    var routeNotice: String?

    func search(_ tab: InventoryTab) -> String { searches[tab] ?? "" }
    func filter(_ tab: InventoryTab) -> CapabilityListFilter { filters[tab] ?? .all }
    func matches(_ tab: InventoryTab, _ strings: String...) -> Bool {
        matches(tab, in: strings)
    }
    func matches(_ tab: InventoryTab, in strings: [String]) -> Bool {
        let words = search(tab).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        // A path as the tables print it as well: the Source columns show `~/…`, and searching that text found nothing.
        let candidates = strings + strings.filter { $0.hasPrefix("/") }.map(FS.abbreviate)
        return words.allSatisfy { word in candidates.contains { $0.localizedStandardContains(String(word)) } }
    }
}

struct CapabilitySummary: Equatable, Sendable {
    var total = 0
    var available = 0
    var attention = 0
    var unknown = 0
    init(_ states: [CapabilityState]) {
        total = states.count
        for state in states {
            if state.isAvailable { available += 1 }
            if state.needsAttention { attention += 1 }
            if state.availability == .unknown { unknown += 1 }
        }
    }
}

/// The summary and the destination read these same projections. Physical skill copies stay separate here;
/// Skills groups them after filtering, and still exposes every copy in its inspector.
extension Inventory {
    func capabilityApplies(agent: AgentKind, project: String?, context: CapabilityContext, selectedAgent: AgentKind?) -> Bool {
        (selectedAgent == nil || selectedAgent == agent) &&
        (context == .all || CapabilityResolver.applies(project, to: context.projectPath, in: self))
    }
    func componentState(agent: AgentKind, pluginID: String?, project: String?, source: String,
                        disabled: Bool = false, issue: String? = nil, context: CapabilityContext) -> CapabilityState {
        if let issue { return CapabilityState(availability: .unknown, reason: issue, sourceFile: source, control: .source) }
        if disabled { return CapabilityState(availability: .disabled, reason: "Disabled in this source.", sourceFile: source) }
        if let pluginID {
            guard let parent = plugins.first(where: { $0.agent == agent && $0.identifier == pluginID && $0.projectPath == project }) else {
                return CapabilityState(availability: .unknown, reason: "The parent plugin's configuration was not captured. Inspect it in the tool.", sourceFile: source, control: .plugin)
            }
            let state = pluginState(parent, context: context)
            if !state.isAvailable { return state }
        }
        return CapabilityState(sourceFile: source)
    }
    func capabilitySummary(_ tab: InventoryTab, agent: AgentKind?, surface: CapabilityBrowserState.Surface = .all, context: CapabilityContext) -> CapabilitySummary {
        let browser = CapabilityBrowserState(agent: agent, surface: surface)
        return CapabilitySummary(capabilityStates(tab, browser: browser, context: context))
    }
    func capabilityStates(_ tab: InventoryTab, browser: CapabilityBrowserState, context: CapabilityContext) -> [CapabilityState] {
        switch tab {
        case .skills: skillRows(browser: browser, context: context).map { skillState($0, agent: browser.agent) }
        case .mcp: mcpRows(browser: browser, context: context).map(\.state)
        case .plugins: pluginRows(browser: browser, context: context).map { pluginState($0, context: context) }
        case .subagents: subagentRows(browser: browser, context: context).map { subagentState($0, context: context) }
        case .hooks: hookRows(browser: browser, context: context).map { hookState($0, context: context) }
        case .rules: instructionRows(browser: browser, context: context).map(instructionState) + commandRows(browser: browser, context: context).map { commandState($0, context: context) }
        }
    }
    func capabilityCount(_ tab: InventoryTab, browser: CapabilityBrowserState, context: CapabilityContext) -> Int {
        // Counts need the filtered records, not a second resolution of every surviving record's state.
        switch tab {
        case .skills: skillRows(browser: browser, context: context).count
        case .mcp: mcpRows(browser: browser, context: context).count
        case .plugins: pluginRows(browser: browser, context: context).count
        case .subagents: subagentRows(browser: browser, context: context).count
        case .hooks: hookRows(browser: browser, context: context).count
        case .rules: instructionRows(browser: browser, context: context).count + commandRows(browser: browser, context: context).count
        }
    }
    func skillState(_ skill: SkillRecord, agent: AgentKind?) -> CapabilityState {
        if let agent { return skill.configuration(for: agent) }
        // When every tool's state reads the same, the one that stands for them — its reason, and the file the Source
        // column names — is the first source's. Taken from a `Set`, it was whichever the process's hash seed put first: a
        // skill Codex and Cursor both list named config.toml one launch and mcp.json the next.
        let states = skill.sources.map { skill.configuration(for: $0.agent) }
        guard let first = states.first else {
            return CapabilityState(availability: .unknown, reason: "No consuming tool was captured for this source.")
        }
        if Set(states.map(\.label)).count == 1 { return first }
        return CapabilityState(availability: .unknown, reason: "State varies by consuming tool. Select a tool to inspect its configuration.",
                               attentionRequired: states.contains(where: \.needsAttention))
    }
    func skillRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [SkillRecord] {
        skills(context: context, agent: browser.agent).filter { skill in
            skill.sources.contains { source in
                (browser.agent == nil || source.agent == browser.agent) && (browser.skillScope == nil || source.scope == browser.skillScope) &&
                    browser.includesSurface(path: source.path, label: source.surface)
            } &&
            (browser.filter(.skills) == .all || browser.filter(.skills).includes(skillState(skill, agent: browser.agent))) &&
            browser.matches(.skills, in: [skill.name, skill.description] + skill.sources.map(\.path))
        }.map { skill in
            var result = skill
            result.usageSummary = skill.recordedUsage(for: browser.agent)
            result.usageCount = result.usageSummary?.count ?? 0
            result.lastUsed = result.usageSummary?.last
            return result
        }
    }
    func mcpRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [ResolvedMCP] {
        mcp(context: context, agent: browser.agent).filter {
            browser.includesSurface(path: $0.server.sourceFile) && browser.filter(.mcp).includes($0.state) && browser.matches(.mcp, $0.server.name, MCPDiagnosticRedactor.command($0.server), $0.server.sourceFile)
        }
    }
    func pluginRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [PluginRecord] {
        plugins.filter {
            capabilityApplies(agent: $0.agent, project: $0.projectPath, context: context, selectedAgent: browser.agent) &&
            browser.includesSurface(path: $0.path ?? "") && (browser.filter(.plugins) == .all || browser.filter(.plugins).includes(pluginState($0, context: context))) && browser.matches(.plugins, $0.name, $0.identifier, $0.description ?? "", $0.path ?? "")
        }
    }
    func subagentState(_ value: SubAgentRecord, context: CapabilityContext) -> CapabilityState {
        componentState(agent: value.agent, pluginID: value.pluginId, project: value.projectPath, source: value.path,
                       disabled: value.disabled, issue: value.isValid ? nil : value.skipReason ?? "Invalid sub-agent definition.", context: context)
    }
    func subagentRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [SubAgentRecord] {
        subagents.filter {
            capabilityApplies(agent: $0.agent, project: $0.projectPath, context: context, selectedAgent: browser.agent) &&
            browser.includesSurface(path: $0.path) && (browser.filter(.subagents) == .all || browser.filter(.subagents).includes(subagentState($0, context: context))) && browser.matches(.subagents, $0.name, $0.description, $0.path)
        }
    }
    func hookState(_ value: HookRecord, context: CapabilityContext) -> CapabilityState {
        componentState(agent: value.agent, pluginID: value.pluginId, project: value.projectPath, source: value.sourceFile,
                       disabled: !value.enabled, issue: value.issues.first, context: context)
    }
    func hookRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [HookRecord] {
        hooks.filter {
            capabilityApplies(agent: $0.agent, project: $0.projectPath, context: context, selectedAgent: browser.agent) &&
            browser.includesSurface(path: $0.sourceFile) && (browser.filter(.hooks) == .all || browser.filter(.hooks).includes(hookState($0, context: context))) && browser.matches(.hooks, $0.event, $0.matcher, $0.command, $0.sourceFile, $0.pluginId ?? "")
        }
    }
    func instructionState(_ value: InstructionFileRecord) -> CapabilityState {
        CapabilityState(availability: value.unreadable ? .unknown : .available,
                        reason: value.unreadable ? "The source could not be read." : "Found in local configuration; applicability may depend on edited files and the native tool.", sourceFile: value.path)
    }
    func instructionRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [InstructionFileRecord] {
        instructionFiles.filter {
            (browser.agent == nil || $0.loadedBy.contains(browser.agent!)) &&
            (context == .all || CapabilityResolver.applies($0.projectPath, to: context.projectPath, in: self)) &&
            browser.includesSurface(path: $0.path) && (browser.filter(.rules) == .all || browser.filter(.rules).includes(instructionState($0))) && browser.matches(.rules, $0.path, $0.kind.displayName, $0.description ?? "")
        }
    }
    func commandState(_ value: CommandRecord, context: CapabilityContext) -> CapabilityState {
        var state = componentState(agent: value.agent, pluginID: value.pluginId, project: value.projectPath, source: value.path, context: context)
        if value.agent == .claude, value.disableModelInvocation == true { state.invocation = .manual }
        return state
    }
    func commandRows(browser: CapabilityBrowserState, context: CapabilityContext) -> [CommandRecord] {
        commands.filter {
            capabilityApplies(agent: $0.agent, project: $0.projectPath, context: context, selectedAgent: browser.agent) &&
            browser.includesSurface(path: $0.path) && (browser.filter(.rules) == .all || browser.filter(.rules).includes(commandState($0, context: context))) && browser.matches(.rules, $0.name, $0.description, $0.path)
        }
    }

    func containsCapability(_ link: InventoryLink, browser: CapabilityBrowserState, context: CapabilityContext) -> Bool {
        switch link {
        case .skill(let id): skillRows(browser: browser, context: context).contains { $0.id == id }
        case .mcpServer(let id): mcpRows(browser: browser, context: context).contains { $0.id == id }
        case .subagent(let id): subagentRows(browser: browser, context: context).contains { $0.id == id }
        case .command(let id): commandRows(browser: browser, context: context).contains { $0.id == id }
        case .instructionFile(let id): instructionRows(browser: browser, context: context).contains { $0.id == id }
        case .hooks: !hookRows(browser: browser, context: context).isEmpty
        }
    }
}

/// The record an Inventory tab's inspector shows (`InventoryInspector`).
enum InventoryInspection {
    case skill(SkillRecord)
    case subagent(SubAgentRecord)
    case mcpServer(ResolvedMCP)
    case instructionFile(InstructionFileRecord)
    case command(CommandRecord)
    case hook(HookRecord)
    case plugin(PluginRecord)

    /// The record's id, as its table selects it.
    var recordID: String {
        switch self {
        case .skill(let r): r.id
        case .subagent(let r): r.id
        case .mcpServer(let r): r.id
        case .instructionFile(let r): r.id
        case .command(let r): r.id
        case .hook(let r): r.id
        case .plugin(let r): r.id
        }
    }
}

extension AppModel {
    /// What `tab`'s inspector shows: the record selected in its table, while the table still lists it — a record a rescan
    /// or a filter took away leaves no inspector open on nothing. A server is looked for among every definition in the
    /// context, not only the rows the search leaves, as it always was.
    func inventoryInspection(_ tab: InventoryTab) -> InventoryInspection? {
        let browser = capabilityBrowser
        switch tab {
        case .skills:
            guard let id = browser.selections[.skills] else { return nil }
            return capabilitySkillRows.first { $0.id == id }.map(InventoryInspection.skill)
        case .subagents:
            guard let id = browser.selections[.subagents] else { return nil }
            return capabilitySubagentRows.first { $0.id == id }.map(InventoryInspection.subagent)
        case .mcp:
            guard let id = browser.selections[.mcp] else { return nil }
            return capabilityMCPRecords.first { $0.id == id }.map(InventoryInspection.mcpServer)
        case .rules:
            // The list on screen: a file selected under Instruction files does not open over Commands, nor the reverse.
            if browser.rulesMode == 0 {
                guard let id = browser.instructionSelection else { return nil }
                return capabilityInstructionRows.first { $0.id == id }.map(InventoryInspection.instructionFile)
            }
            guard let id = browser.selections[.rules] else { return nil }
            return capabilityCommandRows.first { $0.id == id }.map(InventoryInspection.command)
        case .hooks:
            guard let id = browser.selections[.hooks] else { return nil }
            return capabilityHookRows.first { $0.id == id }.map(InventoryInspection.hook)
        case .plugins:
            guard let id = browser.selections[.plugins] else { return nil }
            return capabilityPluginRows.first { $0.id == id }.map(InventoryInspection.plugin)
        }
    }

    /// Closing a tab's inspector lets its record go, as it always did — on Rules, both lists' selections.
    func endInventoryInspection(_ tab: InventoryTab) {
        if tab == .rules { capabilityBrowser.instructionSelection = nil }
        capabilityBrowser.selections[tab] = nil
    }

    private func capabilityRows(_ tab: InventoryTab) -> CapabilityViewData.Rows {
        capabilityViewData.rows(tab, inventory: inventory, revision: inventoryRevision,
                                browser: capabilityBrowser, context: capabilityContext)
    }
    var capabilitySkillRows: [SkillRecord] {
        if case .skills(let rows) = capabilityRows(.skills) { return rows }; return []
    }
    var capabilitySubagentRows: [SubAgentRecord] {
        if case .subagents(let rows) = capabilityRows(.subagents) { return rows }; return []
    }
    var capabilityPluginRows: [PluginRecord] {
        if case .plugins(let rows) = capabilityRows(.plugins) { return rows }; return []
    }
    var capabilityHookRows: [HookRecord] {
        if case .hooks(let rows) = capabilityRows(.hooks) { return rows }; return []
    }
    var capabilityInstructionRows: [InstructionFileRecord] {
        if case .rules(let rows, _) = capabilityRows(.rules) { return rows }; return []
    }
    var capabilityCommandRows: [CommandRecord] {
        if case .rules(_, let rows) = capabilityRows(.rules) { return rows }; return []
    }
    var capabilityMCPRows: [ResolvedMCP] {
        if case .mcp(let rows) = capabilityRows(.mcp) { return rows }; return []
    }
    var capabilityMCPRecords: [ResolvedMCP] { inventory.mcp(context: capabilityContext, agent: capabilityBrowser.agent) }
    func capabilityCount(_ tab: InventoryTab) -> Int { capabilityRows(tab).count }

    func openCapabilities(_ tab: InventoryTab, agent: AgentKind) {
        capabilityBrowser.agent = agent
        capabilityBrowser.searches[tab] = ""
        capabilityBrowser.filters[tab] = .all
        if tab == .skills { capabilityBrowser.skillScope = nil }
        capabilityBrowser.routeNotice = nil
        navigate(to: .inventory(tab))
    }

    /// A route reveals its target with the smallest necessary filter changes, and explains those changes.
    func revealCapability(_ link: InventoryLink) {
        guard link.isListed(in: inventory) else {
            capabilityBrowser.routeNotice = "The linked item is no longer in the cached inventory. Rescan its configuration to find its current source."
            return
        }
        let tab = link.tab
        var changes: [String] = []
        var targetAgent: AgentKind?, targetProject: String?
        switch link {
        case .skill(let id):
            if let skill = inventory.skills.first(where: { $0.id == id }) {
                if let agent = capabilityBrowser.agent, !skill.sources.contains(where: { $0.agent == agent }) { targetAgent = skill.sources.first?.agent }
                let consumer = targetAgent ?? capabilityBrowser.agent
                if !inventory.skills(context: capabilityContext, agent: consumer).contains(where: { $0.id == id }) {
                    targetProject = skill.sources.first { consumer == nil || $0.agent == consumer }?.projectPath
                }
            }
        case .mcpServer(let id):
            if let value = inventory.mcpServers.first(where: { $0.id == id }) { targetAgent = value.agent; targetProject = value.projectPath }
        case .subagent(let id):
            if let value = inventory.subagents.first(where: { $0.id == id }) { targetAgent = value.agent; targetProject = value.projectPath }
        case .command(let id):
            if let value = inventory.commands.first(where: { $0.id == id }) { targetAgent = value.agent; targetProject = value.projectPath }
            capabilityBrowser.rulesMode = 1
        case .instructionFile(let id):
            if let value = inventory.instructionFiles.first(where: { $0.id == id }) {
                if let selected = capabilityBrowser.agent, !value.loadedBy.contains(selected) { targetAgent = value.loadedBy.sorted { $0.rawValue < $1.rawValue }.first }
                if capabilityBrowser.agent != nil, value.loadedBy.isEmpty { capabilityBrowser.agent = nil; changes.append("tool") }
                targetProject = value.projectPath
            }
            capabilityBrowser.rulesMode = 0
        case .hooks:
            if let selected = capabilityBrowser.agent,
               !inventory.hooks.contains(where: { $0.agent == selected }) {
                let agents = Set(inventory.hooks.map(\.agent))
                if agents.count == 1, let only = agents.first {
                    targetAgent = only
                } else {
                    capabilityBrowser.agent = nil
                    changes.append("tool")
                }
            }
            let effectiveAgent = targetAgent ?? capabilityBrowser.agent
            if capabilityContext != .all,
               !inventory.hooks.contains(where: {
                   inventory.capabilityApplies(agent: $0.agent, project: $0.projectPath,
                                               context: capabilityContext, selectedAgent: effectiveAgent)
               }) {
                let matching = inventory.hooks.filter { effectiveAgent == nil || $0.agent == effectiveAgent }
                let projects = Set(matching.compactMap(\.projectPath))
                if projects.count == 1, let only = projects.first,
                   matching.allSatisfy({ $0.projectPath == only }) {
                    targetProject = only
                } else {
                    capabilityContext = .all
                    changes.append("working directory")
                }
            }
        }
        if let targetAgent, let selected = capabilityBrowser.agent, selected != targetAgent { capabilityBrowser.agent = targetAgent; changes.append("tool") }
        if capabilityContext != .all, !CapabilityResolver.applies(targetProject, to: capabilityContext.projectPath, in: inventory) {
            capabilityContext = targetProject.map(CapabilityContext.project) ?? .all; changes.append("working directory")
        }
        // The table filters the sources applicable to this tool and working directory. A shared skill's
        // project binding elsewhere cannot satisfy the scope filter on its user binding here.
        if case .skill(let id) = link, let scope = capabilityBrowser.skillScope,
           let skill = inventory.skills(context: capabilityContext, agent: capabilityBrowser.agent).first(where: { $0.id == id }),
           !skill.sources.contains(where: { $0.scope == scope && (capabilityBrowser.agent == nil || $0.agent == capabilityBrowser.agent) }) {
            capabilityBrowser.skillScope = nil; changes.append("scope")
        }
        if capabilityBrowser.agent == .antigravity, capabilityBrowser.surface != .all {
            var surfaceProbe = capabilityBrowser
            surfaceProbe.searches[tab] = ""
            surfaceProbe.filters[tab] = .all
            if !inventory.containsCapability(link, browser: surfaceProbe, context: capabilityContext) {
                capabilityBrowser.surface = .all; changes.append("surface")
            }
        }
        var probe = capabilityBrowser
        probe.filters[tab] = .all
        if !capabilityBrowser.search(tab).isEmpty, !inventory.containsCapability(link, browser: probe, context: capabilityContext) {
            capabilityBrowser.searches[tab] = ""; changes.append("search")
        }
        probe = capabilityBrowser
        probe.searches[tab] = ""
        if capabilityBrowser.filter(tab) != .all, !inventory.containsCapability(link, browser: probe, context: capabilityContext) {
            capabilityBrowser.filters[tab] = .all; changes.append("state")
        }
        capabilityBrowser.routeNotice = changes.isEmpty ? nil : "Revealed the linked item by adjusting the \(changes.joined(separator: ", ")) filter\(changes.count == 1 ? "" : "s")."
    }
}
