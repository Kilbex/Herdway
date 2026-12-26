import Foundation

enum CapabilityContext: Hashable, Sendable {
    case all, user, project(String)
    var projectPath: String? { if case .project(let path) = self { return path }; return nil }
    var label: String {
        switch self {
        case .all: "All detected projects (aggregate)"
        case .user: "User configuration"
        case .project(let path): FS.abbreviate(path)
        }
    }
}

/// Configuration evidence, never an assertion that a running host loaded a capability.
enum CapabilityAvailability: String, Codable, Hashable, Sendable {
    case available, disabled, overridden, merged, needsApproval, unknown, unavailable

    var label: String {
        switch self {
        case .available: "Available by configuration"
        case .disabled: "Disabled here"
        case .overridden: "Overridden here"
        case .merged: "Merged into applicable definition"
        case .needsApproval: "Needs approval in the tool"
        case .unknown: "Unknown"
        case .unavailable: "Unavailable"
        }
    }
}

enum SkillInvocation: String, Codable, Hashable, Sendable {
    case automatic, manual, modelOnly, nameOnly
}

enum CapabilityControl: String, Codable, Hashable, Sendable {
    case configuration, claudeOverride, codexSkill, invocation, location, plugin, permission, source
}

struct CapabilityState: Codable, Hashable, Sendable {
    var availability: CapabilityAvailability = .available
    var invocation: SkillInvocation = .automatic
    var reason: String = "Found in the tool's local configuration; runtime loading has not been observed."
    var sourceFile: String? = nil
    var sourceKey: String? = nil
    var control: CapabilityControl = .configuration
    var policyScope: ConfigScope? = nil
    /// Aggregate differences can be intentional; malformed or unreadable sources retain attention.
    var attentionRequired: Bool? = nil

    var label: String {
        if availability == .available, invocation == .manual { return "Manual invocation only" }
        if availability == .available, invocation == .modelOnly { return "Available to the model only" }
        return availability.label
    }
    var isAvailable: Bool { availability == .available }
    var isListed: Bool { isAvailable && invocation != .manual }
    var needsAttention: Bool {
        if let attentionRequired { return attentionRequired }
        switch availability {
        case .available, .disabled, .overridden, .merged: return false
        case .needsApproval, .unknown, .unavailable: return true
        }
    }

    var legacyState: EnabledState {
        switch availability {
        case .available: invocation == .automatic ? .enabled : .restricted(reason: reason)
        case .disabled, .unavailable: .disabled(reason: reason)
        case .needsApproval: .restricted(reason: reason)
        case .unknown, .overridden, .merged: .unknown(reason: reason)
        }
    }
}

/// A logical discovery location survives even when several locations refer to the same physical file.
struct SkillSourceBinding: Codable, Hashable, Sendable, Identifiable {
    var agent: AgentKind
    var scope: ConfigScope
    var projectPath: String?
    var pluginId: String?
    var path: String
    var skillFilePath: String
    var physicalPath: String
    var surface: String
    var locationReason: String? = nil
    var configuration: CapabilityState? = nil
    var id: String { "\(agent.rawValue)|\(surface)|\(scope.rawValue)|\(projectPath ?? "")|\(pluginId ?? "")|\(path)" }
}

/// Snapshot of one policy layer. Only selectors and policy values are stored, never credentials.
struct CapabilityPolicy: Codable, Hashable, Sendable {
    var agent: AgentKind
    var projectPath: String?
    var sourceFile: String
    var rules: [Rule] = []
    var issue: String? = nil
    var trusted: Bool = true
    var contentHash: String? = nil
    /// Which categories an issue makes uncertain. Valid rules for other categories still apply.
    var affectsSkills: Bool = true
    var affectsMCP: Bool = true
    var affectsPlugins: Bool = true
    var pluginSwitches: [String: Bool] = [:]
    /// Claude records /mcp disable in its user state, keyed by the exact working directory.
    var claudeDisabledMCPByProject: [String: Set<String>]? = nil
    /// A malformed entry in Claude's server map only makes that name uncertain.
    /// A malformed file or map leaves this nil and affects the whole layer.
    var claudeMCPNamesWithIssues: Set<String>? = nil

    struct Rule: Codable, Hashable, Sendable {
        var key: String
        var selector: String
        var value: String
        var byPath: Bool = false
    }
}

struct ResolvedSkill: Identifiable, Hashable, Sendable {
    var skill: SkillRecord
    var binding: SkillSourceBinding
    var workingDirectory: String?
    var state: CapabilityState
    var id: String { binding.id }
}

struct ResolvedMCP: Identifiable, Hashable, Sendable {
    var server: MCPServerRecord
    var workingDirectory: String?
    var state: CapabilityState
    var overridingID: String? = nil
    var contributingSources: [String] = []
    var id: String { server.id }
}

enum CapabilityResolver {
    static let coverageLimit = "Local configuration only. Profiles, launch overrides, remote environments, dynamic providers, account policies and session-specific approvals are not observed."

    /// Lexical normalization only: resolving filters must not read the filesystem.
    static func path(_ value: String) -> String {
        let expanded = FS.expandTilde(value)
        var result = expanded.hasPrefix("/") ? expanded : FileManager.default.currentDirectoryPath + "/" + expanded
        // URL(fileURLWithPath:) probes whether the path is a directory, and standardizedFileURL can
        // consult symlinks. Resolution only compares captured paths, including missing/protected ones.
        if result.contains("//") || result.contains("/./") || result.contains("/../")
            || result.hasSuffix("/.") || result.hasSuffix("/..") || result.hasSuffix("/") {
            var parts: [Substring] = []
            for part in result.split(separator: "/") {
                if part == ".." { if !parts.isEmpty { parts.removeLast() } }
                else if part != "." { parts.append(part) }
            }
            result = "/" + parts.joined(separator: "/")
        }
        for prefix in ["/private/tmp", "/private/var", "/private/etc"] where contains(prefix, path: result) {
            result = String(result.dropFirst("/private".count))
            break
        }
        return result
    }

    /// Path-component containment for paths already normalized by `path(_:)`.
    static func contains(_ root: String, path: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    static func applies(_ sourceProject: String?, to project: String?) -> Bool {
        guard let sourceProject else { return true }
        guard let project else { return false }
        return contains(path(sourceProject), path: path(project))
    }

    static func applies(_ sourceProject: String?, to project: String?, in inventory: Inventory) -> Bool {
        guard let sourceProject else { return true }
        guard applies(sourceProject, to: project) else { return false }
        return ProjectScope(project, in: inventory).includes(sourceProject)
    }

    /// Find the repository boundary once for a resolution, rather than once per source or policy.
    struct ProjectScope {
        let project: String?
        private let boundary: String?

        init(_ project: String?, in inventory: Inventory) {
            self.project = project.map(CapabilityResolver.path)
            // The boundary is the root of the deepest captured working directory containing this one, which is the
            // first of its own ancestors the index holds. Normalizing every captured directory for every scope
            // instead — about 400 of them, for each of the 600 scopes one aggregate plugin state builds — froze
            // Agents ▸ Codex on the main thread.
            boundary = self.project.flatMap { cwd in
                let roots = inventory.normalizedRepositoryRoots
                guard !roots.isEmpty else { return nil }
                var candidate = Substring(cwd)
                while true {
                    if let root = roots[String(candidate)] { return root }
                    guard candidate != "/", let slash = candidate.lastIndex(of: "/") else { return nil }
                    candidate = slash == candidate.startIndex ? "/" : candidate[..<slash]
                }
            }
        }

        func includes(_ sourceProject: String?) -> Bool {
            includes(normalized: sourceProject.map(CapabilityResolver.path))
        }

        /// `includes(_:)` for a source already passed through `CapabilityResolver.path`.
        func includes(normalized source: String?) -> Bool {
            guard let source else { return true }
            guard let project else { return false }
            return CapabilityResolver.contains(source, path: project)
                && (boundary.map { CapabilityResolver.contains($0, path: source) } ?? true)
        }

        func includes(_ policy: CapabilityPolicy) -> Bool {
            includes(policy, normalizedSource: policy.projectPath.map(CapabilityResolver.path))
        }

        /// `includes(_:)` for a policy whose `projectPath` the caller has already normalized.
        func includes(_ policy: CapabilityPolicy, normalizedSource source: String?) -> Bool {
            guard includes(normalized: source) else { return false }
            if policy.agent == .claude, let source,
               ["settings.json", "settings.local.json"].contains((policy.sourceFile as NSString).lastPathComponent) {
                return project == source
            }
            return true
        }
    }

    static func surface(_ agent: AgentKind) -> String {
        switch agent {
        case .copilot: "Copilot CLI"
        case .antigravity: "Antigravity app / IDE (shared configuration)"
        case .cursor: "Cursor local configuration; CLI runtime unqualified"
        default: agent.displayName
        }
    }

    static func policyApplies(_ policy: CapabilityPolicy, to project: String?) -> Bool {
        guard applies(policy.projectPath, to: project) else { return false }
        // Claude project settings are read from the primary working directory. Skill discovery walks
        // ancestor folders, but that does not make their settings files inherited configuration.
        if policy.agent == .claude, let source = policy.projectPath,
           ["settings.json", "settings.local.json"].contains((policy.sourceFile as NSString).lastPathComponent) {
            return project.map { path($0) == path(source) } ?? false
        }
        return true
    }

    static func baseState(_ skill: SkillRecord, agent: AgentKind, locationReason: String? = nil) -> CapabilityState {
        if let reason = skill.sourceIssue {
            return CapabilityState(availability: skill.sourceMissing == true ? .unavailable : .unknown, reason: reason, sourceFile: skill.skillFilePath, control: .source)
        }
        if let error = skill.frontmatterError {
            return CapabilityState(availability: .unknown, reason: "Malformed skill metadata: \(error)",
                                   sourceFile: skill.skillFilePath, control: .source)
        }
        if let reason = locationReason {
            return CapabilityState(availability: .disabled, reason: reason, sourceFile: skill.path, control: .location)
        }
        if skill.directoryName.hasSuffix(".disabled") {
            return CapabilityState(availability: .disabled, reason: "folder renamed", sourceFile: skill.path, control: .location)
        }
        if agent == .claude {
            if skill.disableModelInvocation {
                return CapabilityState(invocation: .manual, reason: "manual /invoke only", sourceFile: skill.skillFilePath,
                                       sourceKey: "disable-model-invocation", control: .invocation)
            }
            if !skill.userInvocable {
                return CapabilityState(invocation: .modelOnly, reason: "model-invoked only", sourceFile: skill.skillFilePath,
                                       sourceKey: "user-invocable", control: .invocation)
            }
        }
        if agent == .codex, !skill.allowImplicitInvocation {
            return CapabilityState(invocation: .manual, reason: "manual $invoke only (agents/openai.yaml)",
                                   sourceFile: skill.path + "/agents/openai.yaml", sourceKey: "policy.allow_implicit_invocation", control: .invocation)
        }
        return CapabilityState(sourceFile: skill.skillFilePath)
    }

    static func applying(_ policies: [CapabilityPolicy], to skill: SkillRecord, binding: SkillSourceBinding,
                         initial: CapabilityState) -> CapabilityState {
        var result = initial
        guard initial.control != .source, initial.control != .location else { return result }
        for layer in policies where layer.agent == binding.agent {
            if !layer.trusted { continue }
            if layer.affectsSkills, let issue = layer.issue {
                return CapabilityState(availability: .unknown, reason: issue, sourceFile: layer.sourceFile, control: .source)
            }
            // Codex ignores an untrusted configuration layer; it cannot override user policy.
            for rule in layer.rules {
                let matches: Bool
                if rule.byPath {
                    matches = [binding.skillFilePath, binding.physicalPath].contains {
                        let file = path($0) as NSString, selector = path(rule.selector) as NSString
                        return file.deletingLastPathComponent == selector.deletingLastPathComponent
                            && file.lastPathComponent.lowercased() == selector.lastPathComponent.lowercased()
                    }
                } else if binding.agent == .opencode {
                    matches = glob(rule.selector, matches: skill.name)
                } else {
                    matches = rule.selector == (binding.agent == .claude
                        ? SkillScanner.claudeOverrideKey(name: skill.name, directoryName: (binding.path as NSString).lastPathComponent,
                                                         pluginId: binding.pluginId)
                        : skill.name)
                }
                guard matches else { continue }
                switch binding.agent {
                case .claude where binding.pluginId == nil:
                    // A skill whose front matter turns model invocation off is listed under no override: Claude Code
                    // reads `disable-model-invocation` before the override (`Gse`, 2.1.294), and only "off" hides it
                    // further. "on" over any front-matter rule restores that rule. Relabelled as the override's, "name-only"
                    // charged the listing a skill it never shows, and "on" offered an Enable that deleted the entry and
                    // left the skill as it was.
                    if initial.control == .invocation, rule.value == "on" || (initial.invocation == .manual && rule.value != "off") {
                        result = initial
                        continue
                    }
                    switch rule.value {
                    case "off": result.availability = .disabled
                    case "name-only": result.availability = .available; result.invocation = .nameOnly
                    case "user-invocable-only": result.availability = .available; result.invocation = .manual
                    case "on": result = initial
                    default: result.availability = .unknown
                    }
                    result.reason = "skillOverrides: \(rule.value)"; result.control = .claudeOverride
                case .codex:
                    result = initial
                    result.availability = rule.value == "false" ? .disabled : .available
                    result.reason = "Codex skills.config enabled = \(rule.value)"; result.control = .codexSkill
                case .opencode:
                    switch rule.value {
                    case "allow": result.availability = .available
                    case "deny": result.availability = .disabled
                    case "ask": result.availability = .needsApproval
                    default: result.availability = .unknown
                    }
                    result.reason = "OpenCode skill permission: \(rule.value)"; result.control = .permission
                default: continue
                }
                result.sourceFile = layer.sourceFile; result.sourceKey = rule.key
                result.policyScope = layer.projectPath == nil ? .user : .project
            }
        }
        return result
    }

    static func glob(_ pattern: String, matches name: String) -> Bool {
        let expression = "^" + NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*").replacingOccurrences(of: "\\?", with: ".") + "$"
        return name.range(of: expression, options: .regularExpression) != nil
    }

    static func skills(in inventory: Inventory, agent: AgentKind, project: String?, surface: String? = nil) -> [ResolvedSkill] {
        let scope = ProjectScope(project, in: inventory)
        let policies = inventory.scopedPolicies(agent, scope: scope)
        var result: [ResolvedSkill] = inventory.skills.flatMap { skill in
            skill.sources.filter { $0.agent == agent && (surface == nil || $0.surface == surface) && scope.includes($0.projectPath) }.map { originalBinding in
                var binding = originalBinding
                var localSkill = skill
                localSkill.path = binding.path; localSkill.skillFilePath = binding.skillFilePath
                localSkill.directoryName = (binding.path as NSString).lastPathComponent
                var state = inventory.capabilityPolicies == nil ? skill.configuration(for: agent)
                    : applying(policies, to: localSkill, binding: binding, initial: baseState(localSkill, agent: agent, locationReason: binding.locationReason))
                if agent == .codex, let projectPath = binding.projectPath,
                   binding.path.hasPrefix(projectPath + "/.codex/"),
                   policies.contains(where: { $0.projectPath == projectPath && !$0.trusted }) {
                    state = CapabilityState(availability: .needsApproval, reason: "Codex ignores this project's .codex folder until the project is trusted in Codex.",
                                            sourceFile: projectPath + "/.codex/config.toml", control: .permission)
                }
                if let id = binding.pluginId {
                    if let plugin = inventory.plugins.first(where: { $0.agent == agent && $0.identifier == id && $0.projectPath == binding.projectPath }) {
                        let parentState = pluginState(plugin, policies: policies)
                        if !parentState.isAvailable { state = parentState }
                    } else {
                        state = CapabilityState(availability: .unknown, reason: "The parent plugin's configuration was not resolved.", control: .plugin)
                    }
                }
                binding.configuration = state
                return ResolvedSkill(skill: skill, binding: binding, workingDirectory: project, state: state)
            }
        }
        // Claude Code names a skill by its folder, and a claude.ai-synced one `anthropic-skills:<folder>`: the name it is
        // listed under (`listingName`). By folder alone a synced `xlsx` and `~/.claude/skills/xlsx` were one name, and
        // whichever path sorted first "overrode" the other, which then left the listing and lost its switch.
        let groups = Dictionary(grouping: result.indices.filter {
            result[$0].binding.pluginId == nil && result[$0].state.control != .source && result[$0].state.control != .location
        }) {
            agent == .claude
                ? (result[$0].skill.name.hasPrefix(ClaudeSkillListing.syncedNamespace + ":") ? result[$0].skill.name : (result[$0].binding.path as NSString).lastPathComponent)
                : result[$0].skill.name
        }
        for members in groups.values where Set(members.map { result[$0].binding.physicalPath }).count > 1 {
            if agent == .claude {
                let preferred = members.filter { [.enterprise, .user].contains(result[$0].binding.scope) }.sorted {
                    let a = result[$0].binding, b = result[$1].binding
                    return (a.scope == .enterprise ? 0 : 1, a.path) < (b.scope == .enterprise ? 0 : 1, b.path)
                }
                guard let winner = preferred.first else { continue } // Nested project skills can coexist.
                for index in members where result[index].binding.physicalPath != result[winner].binding.physicalPath {
                    result[index].state = CapabilityState(availability: .overridden,
                        reason: "Claude Code gives this name to \(result[winner].binding.skillFilePath). Enterprise skills precede personal skills, which precede project skills.",
                        sourceFile: result[winner].binding.skillFilePath)
                    result[index].binding.configuration = result[index].state
                }
            } else if agent != .codex {
                for index in members {
                    result[index].state = CapabilityState(availability: .unknown,
                        reason: "Independent skills share this name. Name collision handling for this tool surface is not qualified; inspect the selected skill in the tool.", control: .source)
                    result[index].binding.configuration = result[index].state
                }
            }
        }
        return result
    }

    static func mcp(in inventory: Inventory, agent: AgentKind, project: String?) -> [ResolvedMCP] {
        let scope = ProjectScope(project, in: inventory)
        let records = inventory.scopedMCPServers(agent, scope: scope)
        let policies = inventory.scopedPolicies(agent, scope: scope)
        let disabled = scope.project.flatMap { path in
            policies.lazy.compactMap { $0.claudeDisabledMCPByProject?[path] }.first
        }
        var output = records.map { declaration -> ResolvedMCP in
            // A server inherited from user configuration or an ancestor can be disabled here alone.
            var server = declaration
            if agent == .claude, server.enabled, let disabled, disabled.contains(server.claudeSwitchName) {
                server.enabled = false
                server.enabledReason = ClaudeProjectMCPSwitches.disabledReason
            }
            var state = server.configurationState
            if let id = server.pluginId {
                if let plugin = inventory.plugins.first(where: { $0.agent == agent && $0.identifier == id && $0.projectPath == server.projectPath }) {
                    let parentState = pluginState(plugin, policies: policies)
                    if !parentState.isAvailable { state = parentState }
                } else if inventory.capabilityPolicies != nil {
                    state = CapabilityState(availability: .unknown, reason: "The parent plugin's configuration was not resolved.", control: .plugin)
                }
            }
            // A `.mcp.json` Claude Code cannot parse is skipped alone ("MCP config is not a valid JSON", 2.1.331) and every
            // other server still starts; its own servers did not parse here either, and the Doctor names the file. Stamped
            // on all of them, one `//` comment there read every user, local and plugin server as unknown and uncounted.
            if let issue = policies.first(where: { $0.affectsMCP && $0.trusted && $0.issue != nil
                && ($0.claudeMCPNamesWithIssues?.contains(server.claudeSwitchName) ?? true)
                && !(agent == .claude && $0.sourceFile.hasSuffix("/.mcp.json") && $0.sourceFile != server.sourceFile) }) {
                state = CapabilityState(availability: .unknown, reason: issue.issue!, sourceFile: issue.sourceFile, control: .source)
            }
            return ResolvedMCP(server: server, workingDirectory: project, state: state, contributingSources: [server.sourceFile])
        }
        let groups = Dictionary(grouping: output.indices) { index in
            let s = output[index].server
            return "\(s.pluginId ?? "")|\(s.name)"
        }
        for members in groups.values where members.count > 1 {
            // A layer rejected by the host's trust gate does not shadow an accepted user definition. Nor does a Claude
            // `.mcp.json` server the person has not approved or has rejected: Claude Code 2.1.294's loader skips such a
            // server whenever another scope defines its name, and that definition runs. Ranked first, it marked the
            // user's `github` overridden beside a project one that could not start — nothing of that name available,
            // and nothing to bench.
            let eligible = members.filter {
                let s = output[$0].server
                if s.enabledReason == MCPScanner.untrustedProjectReason { return false }
                return !(agent == .claude && (s.awaitsProjectApproval || s.enabledReason == ClaudeProjectMCPSwitches.rejectedReason))
            }
            guard let winner = eligible.sorted(by: {
                precedence(output[$0].server) < precedence(output[$1].server)
            }).first else { continue }
            if ![AgentKind.claude, .codex, .cursor, .opencode, .copilot].contains(agent) {
                for i in eligible {
                    output[i].state = CapabilityState(availability: .unknown, reason: "Multiple sources define this server. Precedence for this tool surface is not qualified; inspect it in the tool.", control: .source)
                }
                continue
            }
            if agent == .codex || agent == .opencode {
                let ordered = eligible.sorted { precedence(output[$0].server) > precedence(output[$1].server) }
                if ordered.allSatisfy({ output[$0].server.declaredFields != nil }) {
                    let originalState = output[winner].server.configurationState
                    var merged = output[ordered[0]].server
                    for index in ordered.dropFirst() { merged = mergeMCP(lower: merged, upper: output[index].server) }
                    output[winner].server = merged
                    if output[winner].state == originalState { output[winner].state = merged.configurationState }
                } else {
                    output[winner].state = CapabilityState(availability: .unknown,
                        reason: "Rescan to resolve this server's merged configuration; the cached declarations lack field-presence evidence.",
                        sourceFile: output[winner].server.sourceFile, control: .source)
                }
                output[winner].contributingSources = eligible.map { output[$0].server.sourceFile }.sorted()
            }
            for i in eligible where i != winner {
                output[i].overridingID = output[winner].id
                output[i].state = CapabilityState(availability: agent == .codex || agent == .opencode ? .merged : .overridden,
                    reason: "The applicable definition is in \(output[winner].server.sourceFile).", sourceFile: output[winner].server.sourceFile)
            }
        }
        for index in output.indices {
            output[index].server = MCPDiagnosis.checkServer(for: output[index], policies: policies)
        }
        return output
    }

    static func pluginState(_ plugin: PluginRecord, policies: [CapabilityPolicy]) -> CapabilityState {
        if plugin.unknownStateReason != nil { return plugin.configurationState }
        let layers = policies.filter { $0.agent == plugin.agent && $0.trusted }
        if let failed = layers.first(where: { $0.affectsPlugins && $0.issue != nil }) {
            return CapabilityState(availability: .unknown, reason: failed.issue!, sourceFile: failed.sourceFile, control: .source)
        }
        // The scanner has already applied Codex's feature, authentication and marketplace gates.
        // A per-plugin switch cannot enable a plugin those gates prevent Codex from loading.
        if plugin.agent == .codex, !plugin.configSwitches { return plugin.configurationState }
        var state = plugin.configurationState
        // Claude's inventory used to enable a cached plugin globally if *any* project enabled it.
        // A captured user context must instead start with no applicable enabledPlugins entry.
        if plugin.agent == .claude, !layers.isEmpty {
            state = CapabilityState(availability: .disabled, reason: "No applicable enabledPlugins entry.", control: .plugin)
        }
        for layer in layers {
            if let enabled = layer.pluginSwitches[plugin.identifier] {
                state = CapabilityState(availability: enabled ? .available : .disabled,
                    reason: "\(plugin.agent == .claude ? "enabledPlugins" : "plugins") sets this plugin \(enabled ? "on" : "off") in \(layer.sourceFile).",
                    sourceFile: layer.sourceFile, sourceKey: plugin.identifier, control: .plugin,
                    policyScope: layer.projectPath == nil ? .user : .project)
            }
        }
        return state
    }

    /// A plugin's state across every detected project: the state they share, or unknown when they differ.
    /// `layers` are the plugin's tool's trusted policies, in capture order.
    static func aggregatePluginState(_ plugin: PluginRecord, layers: [CapabilityPolicy], in inventory: Inventory) -> CapabilityState {
        // Empty project layers and policies for other plugins cannot alter this plugin. Claude's
        // default becomes disabled as soon as *any* applicable layer exists, so retain neutral
        // project layers when there is no global layer establishing that default.
        let hasGlobalLayer = layers.contains { $0.projectPath == nil }
        let relevant = layers.filter {
            $0.projectPath == nil || $0.pluginSwitches[plugin.identifier] != nil
                || ($0.affectsPlugins && $0.issue != nil) || (plugin.agent == .claude && !hasGlobalLayer)
        }
        if plugin.projectPath == nil, relevant.allSatisfy({ $0.projectPath == nil }) {
            return pluginState(plugin, policies: relevant)
        }
        // A project's state depends only on which of these layers its scope includes, and nearly every project
        // includes the same few: a home folder that is itself a project repeats the user's plugin switches in a
        // layer every other project sits under. So each layer is normalized once and each distinct selection
        // resolved once, still visiting the projects in order, so the state returned and the early exit are
        // the ones resolving every project in turn reaches.
        let sources = relevant.map { $0.projectPath.map(path) }
        let owner = plugin.projectPath.map(path)
        var resolved: [[Int]: CapabilityState] = [:]
        var first: CapabilityState?
        for scope in [ProjectScope(nil, in: inventory)] + inventory.capabilityProjectScopes {
            // `applies(plugin.projectPath, to:)`, against the directory the scope has already normalized.
            if let owner {
                guard let project = scope.project, contains(owner, path: project) else { continue }
            }
            let selection = relevant.indices.filter { scope.includes(relevant[$0], normalizedSource: sources[$0]) }
            let state = resolved[selection] ?? pluginState(plugin, policies: selection.map { relevant[$0] })
            resolved[selection] = state
            if let first, first.availability != state.availability {
                return CapabilityState(availability: .unknown, reason: "Plugin state varies by project. Select a configuration context to inspect the applicable policy.", control: .plugin)
            }
            if first == nil { first = state }
        }
        return first ?? plugin.configurationState
    }

    /// Codex TOML and OpenCode JSON merge objects, replace arrays and retain explicit empty arrays.
    static func mergeMCP(lower: MCPServerRecord, upper: MCPServerRecord) -> MCPServerRecord {
        var result = upper
        let keys = upper.declaredFields ?? []
        func has(_ names: String...) -> Bool { !keys.isDisjoint(with: names) }
        if !has("command") {
            result.command = lower.command
            result.resolvedCommand = lower.resolvedCommand
            result.scannedProgramIdentity = lower.scannedProgramIdentity
            result.commandFound = lower.commandFound
        }
        if !has("args") && !(upper.agent == .opencode && has("command")) { result.args = lower.args }
        if !has("url", "httpUrl", "serverUrl") { result.url = lower.url }
        if !has("command", "url", "httpUrl", "serverUrl", "type", "transport") { result.transport = lower.transport }
        if !has("cwd") { result.cwd = lower.cwd }
        // A service name is local to its configuration. Keep an inherited credential (including
        // env aliases feeding a header or URL) only when both layers pin it to the same service.
        // Prove this at every step so a third layer cannot recover a discarded credential.
        if lower.transport == .stdio && result.transport == .stdio {
            result.env = lower.env.merging(upper.env) { _, value in value }
            // The scanner resolved the command against one layer. If resolution now depends on
            // a different folder or environment, review the actual program before running it.
            let source = has("command") ? upper : lower
            if result.projectPath != source.projectPath || result.cwd != source.cwd || result.env != source.env {
                result.scannedProgramIdentity = nil
            }
        } else if [.http, .sse].contains(lower.transport), [.http, .sse].contains(result.transport),
                  let origin = MCPCheckPolicy.fixedOrigin(lower.url),
                  origin == MCPCheckPolicy.fixedOrigin(result.url),
                  lower.inheritedCredentialOrigin.map({ $0 == origin }) ?? true {
            let replaced = Set(upper.headers.keys.map { $0.lowercased() })
            let inherited = lower.headers.filter { !replaced.contains($0.key.lowercased()) }
            result.headers.merge(inherited) { own, _ in own }
            result.env = lower.env.merging(upper.env) { _, value in value }
            if !inherited.isEmpty || !lower.env.keys.allSatisfy({ upper.env[$0] != nil }) {
                result.inheritedCredentialOrigin = origin
            }
        }
        result.envKeys = result.env.keys.sorted(); result.headerKeys = result.headers.keys.sorted()
        if !has("enabled", "disabled") { result.enabled = lower.enabled; result.enabledReason = lower.enabledReason }
        if !has("startup_timeout_sec", "startup_timeout_ms") { result.startupTimeoutSec = lower.startupTimeoutSec }
        if !has("tool_timeout_sec", "timeout") { result.toolTimeoutSec = lower.toolTimeoutSec }
        if !has("enabled_tools", "enabledTools") { result.toolAllowList = lower.toolAllowList; result.toolAllowListConfigured = lower.toolAllowListConfigured }
        if !has("disabled_tools", "disabledTools") { result.toolDenyList = lower.toolDenyList }
        let valueRefs = Set(Array(result.env.values).flatMap { EnvRefs.references(in: $0, agent: result.agent) })
        let fieldRefs = Set(([result.command ?? "", result.cwd ?? "", result.url ?? ""] + result.args + Array(result.headers.values))
            .flatMap { EnvRefs.references(in: $0, agent: result.agent) })
            .subtracting(result.env.keys)
        result.unresolvedEnvVars = Set(lower.unresolvedEnvVars + upper.unresolvedEnvVars).intersection(valueRefs.union(fieldRefs)).sorted()
        result.declaredFields = (lower.declaredFields ?? []).union(keys)
        return result
    }

    private static func precedence(_ server: MCPServerRecord) -> String {
        let rank = server.scope == .enterprise ? 0 : server.isClaudeLocalScope ? 1 : server.projectPath != nil ? 2 : server.scope == .plugin ? 4 : 3
        // A deeper discovered working directory wins among project definitions. Deterministic ties.
        let fileRank = server.agent == .copilot && (server.sourceFile as NSString).lastPathComponent == ".mcp.json" ? 0 : 1
        return "\(rank)|\(String(format: "%06d", 999999 - (server.projectPath?.count ?? 0)))|\(fileRank)|\(server.id)"
    }

    static func benchCandidates(in inventory: Inventory) -> [MCPServerRecord] {
        var seen = Set<String>(), result: [MCPServerRecord] = []
        for agent in AgentKind.allCases {
            let projects = inventory.capabilityProjects
            let userDefinitions = mcp(in: inventory, agent: agent, project: nil)
            // Preserve the existing eligible targets: a user declaration overridden in every detected
            // project must not gain an automatic launch solely because user configuration can be browsed.
            for project in projects.isEmpty ? [String?.none] : projects.map(Optional.some) {
                for item in mcp(in: inventory, agent: agent, project: project) where item.state.isAvailable {
                    let target: MCPServerRecord
                    if item.server.projectPath == nil {
                        // An eligible global declaration runs in user context, rather than silently
                        // inheriting a discovered repository as its working directory.
                        guard let user = userDefinitions.first(where: { $0.id == item.id && $0.state.isAvailable }) else { continue }
                        target = user.server
                    } else {
                        target = item.server
                    }
                    if seen.insert(item.id).inserted { result.append(target) }
                }
            }
        }
        return result
    }

    /// A saved check may be relevant to any current context, independently of the current UI selection.
    /// Match the full context-bound fingerprint before reusing it in aggregate counts or ledger metrics.
    static func currentBenchEvidence(in inventory: Inventory, bench: [String: MCPBenchResult], now: Date = Date()) -> [String: MCPBenchEvidence] {
        let checked = inventory.mcpServers.filter {
            guard let result = bench[$0.id] else { return false }
            let age = now.timeIntervalSince(result.date)
            return age >= 0 && age <= MCPBench.freshnessInterval
        }
        guard !checked.isEmpty else { return [:] }
        let projects = Set(inventory.capabilityProjects + inventory.mcpServers.compactMap(\.projectPath)).sorted()
        var evidence: [String: MCPBenchEvidence] = [:]
        for agent in Set(checked.map(\.agent)) {
            let wanted = Set(checked.filter { $0.agent == agent }.map(\.id))
            for project in [String?.none] + projects.map(Optional.some) {
                for item in mcp(in: inventory, agent: agent, project: project) where wanted.contains(item.id) && item.state.isAvailable && evidence[item.id] == nil {
                    if let result = benchResult(bench[item.id], for: item.server, requiresFingerprint: inventory.capabilityPolicies != nil, now: now) {
                        evidence[item.id] = MCPBenchEvidence(resolution: item, result: result)
                    }
                }
                if wanted.allSatisfy({ evidence[$0] != nil }) { break }
            }
        }
        return evidence
    }

    /// Old bench caches remain inspectable. Only a matching configuration can support a current forecast.
    static func benchResult(_ result: MCPBenchResult?, for server: MCPServerRecord, requiresFingerprint: Bool, now: Date = Date()) -> MCPBenchResult? {
        guard let result else { return nil }
        guard now.timeIntervalSince(result.date) >= 0, now.timeIntervalSince(result.date) <= MCPBench.freshnessInterval else { return nil }
        guard let fingerprint = result.configFingerprint else { return requiresFingerprint ? nil : result }
        return fingerprint == MCPBench.configFingerprint(server) ? result : nil
    }
}

extension SkillRecord {
    var sources: [SkillSourceBinding] {
        sourceBindings ?? visibleTo.union(agent.map { [$0] } ?? []).sorted { $0.rawValue < $1.rawValue }.map {
            SkillSourceBinding(agent: $0, scope: scope, projectPath: projectPath, pluginId: pluginId, path: path,
                               skillFilePath: skillFilePath, physicalPath: skillFilePath, surface: CapabilityResolver.surface($0))
        }
    }

    func configuration(for agent: AgentKind) -> CapabilityState {
        if let state = configurationStates?[agent] { return state }
        var state = CapabilityResolver.baseState(self, agent: agent)
        // Compatibility for pre-snapshot fixtures/caches. A vendor's old reason never controls another tool.
        switch enabledState {
        case .enabled: break
        case .unknown(let reason): state = CapabilityState(availability: .unknown, reason: reason, control: .source)
        case .disabled(let reason), .restricted(let reason):
            let claude = reason.hasPrefix(SkillScanner.claudeOverrideReasonPrefix)
            let codex = reason.hasPrefix("Codex skills.config")
            if claude && agent != .claude || codex && agent != .codex { return state }
            if claude || codex {
                state.availability = { if case .disabled = enabledState { return .disabled }; return .available }()
                state.reason = reason; state.control = claude ? .claudeOverride : .codexSkill
                if reason.contains("user-invocable-only") { state.invocation = .manual }
                if reason.contains("name-only") { state.invocation = .nameOnly }
            } else if case .disabled = enabledState {
                state = CapabilityState(availability: .disabled, reason: reason, control: .location)
            } else if reason == "manual /invoke only", agent == .claude {
                state = CapabilityState(invocation: .manual, reason: reason, control: .invocation)
            } else if reason == "model-invoked only", agent == .claude {
                state = CapabilityState(invocation: .modelOnly, reason: reason, control: .invocation)
            } else if reason == "folder renamed" || reason.hasPrefix("moved to ") {
                state = CapabilityState(availability: .disabled, reason: reason, control: .location)
            }
        }
        return state
    }

    var configurationLabel: String {
        let states = Set(sources.map { configuration(for: $0.agent).label })
        return states.count == 1 ? states.first! : "Varies by tool"
    }

    var codexSwitchAction: ClaudeSwitchAction {
        let state = configuration(for: .codex)
        if state.policyScope == .project { return .unavailable("The project configuration controls this skill. Open \(state.sourceFile ?? "its configuration") in Codex; Herdway's switch changes user configuration.") }
        if state.control == .codexSkill && state.availability == .disabled { return .enable }
        if pluginId != nil { return .pluginSkill }
        if sources.filter({ $0.agent == .codex }).contains(where: { $0.scope == .enterprise }) {
            return .unavailable("Managed skill; inspect its administrative source.")
        }
        return state.isAvailable ? .disable : .unavailable(state.reason)
    }
}

extension PluginRecord {
    var configurationState: CapabilityState {
        if let unknownStateReason {
            return CapabilityState(availability: .unknown, reason: unknownStateReason, sourceFile: path, control: .plugin)
        }
        return CapabilityState(availability: enabled ? .available : .disabled,
                               reason: enabledReason ?? (enabled ? "Enabled in local configuration." : "Disabled in local configuration."),
                               sourceFile: path, control: .plugin)
    }
}

extension MCPServerRecord {
    fileprivate var claudeSwitchName: String {
        if scope == .plugin, let plugin = pluginId?.split(separator: "@").first {
            return "plugin:\(plugin):\(name)"
        }
        return ClaudeProjectMCPSwitches.normalize(name)
    }

    var configurationState: CapabilityState {
        if let unknownStateReason { return CapabilityState(availability: .unknown, reason: unknownStateReason, sourceFile: sourceFile, control: .plugin) }
        if awaitsProjectApproval || enabledReason == MCPScanner.untrustedProjectReason || enabledReason == MCPScanner.copilotApprovalReason {
            return CapabilityState(availability: .needsApproval, reason: enabledReason ?? "Project approval is required.", sourceFile: sourceFile)
        }
        if enabled, transport == .unknown {
            return CapabilityState(availability: .unknown, reason: "The server has no resolved command or URL. Inspect its configuration layers.", sourceFile: sourceFile, control: .source)
        }
        return CapabilityState(availability: enabled ? .available : .disabled,
                               reason: enabledReason ?? "Configured here. A Herdway connection check does not prove host connectivity.",
                               sourceFile: sourceFile, sourceKey: (agent == .codex ? "mcp_servers." : agent == .opencode ? "mcp." : "mcpServers.") + name)
    }
}

/// Lookups capability resolution derives from an inventory, built once per version of their inputs rather than
/// once per row and per render.
///
/// Shared between copies of the inventory on purpose, as `SessionIndex` shares its record offsets: everything here
/// is a pure function of the properties whose `didSet` replaces the box, so every copy that still holds those
/// wants the same answers, and a copy that changes one gets an empty box. The aggregate plugin states are keyed by
/// the whole record, so a changed plugin is resolved afresh.
final class CapabilityCache: @unchecked Sendable {
    struct PolicySource: Sendable {
        var policy: CapabilityPolicy
        var normalizedProject: String?
    }
    struct MCPSource: Sendable {
        var server: MCPServerRecord
        var normalizedProject: String?
    }

    private let lock = NSLock()
    private var roots: [String: String]?
    private var projectList: [String]?
    private var scopes: [CapabilityResolver.ProjectScope]?
    private var trusted: [AgentKind: [CapabilityPolicy]] = [:]
    private var policySources: [AgentKind: [PolicySource]] = [:]
    private var mcpSources: [AgentKind: [MCPSource]] = [:]
    private var aggregates: [PluginRecord: CapabilityState] = [:]

    func repositoryRoots(_ build: () -> [String: String]) -> [String: String] { cached(\.roots, build) }
    func projects(_ build: () -> [String]) -> [String] { cached(\.projectList, build) }
    func projectScopes(_ build: () -> [CapabilityResolver.ProjectScope]) -> [CapabilityResolver.ProjectScope] { cached(\.scopes, build) }
    func trustedPolicies(_ agent: AgentKind, _ build: () -> [CapabilityPolicy]) -> [CapabilityPolicy] { cached(\.trusted[agent], build) }
    func policies(_ agent: AgentKind, _ build: () -> [PolicySource]) -> [PolicySource] { cached(\.policySources[agent], build) }
    func servers(_ agent: AgentKind, _ build: () -> [MCPSource]) -> [MCPSource] { cached(\.mcpSources[agent], build) }
    func aggregateState(_ plugin: PluginRecord, _ build: () -> CapabilityState) -> CapabilityState { cached(\.aggregates[plugin], build) }

    /// Builds outside the lock, because one lookup is built from others; two threads that race both build the
    /// same answer, and the first one stored is the one both return.
    private func cached<Value>(_ slot: ReferenceWritableKeyPath<CapabilityCache, Value?>, _ build: () -> Value) -> Value {
        lock.lock()
        let stored = self[keyPath: slot]
        lock.unlock()
        if let stored { return stored }
        let value = build()
        lock.lock(); defer { lock.unlock() }
        if let raced = self[keyPath: slot] { return raced }
        self[keyPath: slot] = value
        return value
    }
}

extension Inventory {
    /// Normalize captured paths once per inventory rather than once per project resolution. Preserve capture
    /// order: policy precedence and the choice of an MCP declaration depend on that order.
    func scopedPolicies(_ agent: AgentKind, scope: CapabilityResolver.ProjectScope) -> [CapabilityPolicy] {
        let sources = capabilityCache.policies(agent) {
            (capabilityPolicies ?? []).filter { $0.agent == agent }.map {
                CapabilityCache.PolicySource(policy: $0, normalizedProject: $0.projectPath.map(CapabilityResolver.path))
            }
        }
        return sources.compactMap { scope.includes($0.policy, normalizedSource: $0.normalizedProject) ? $0.policy : nil }
    }

    func scopedMCPServers(_ agent: AgentKind, scope: CapabilityResolver.ProjectScope) -> [MCPServerRecord] {
        let sources = capabilityCache.servers(agent) {
            mcpServers.filter { $0.agent == agent }.map {
                CapabilityCache.MCPSource(server: $0, normalizedProject: $0.projectPath.map(CapabilityResolver.path))
            }
        }
        return sources.compactMap { scope.includes(normalized: $0.normalizedProject) ? $0.server : nil }
    }

    func pluginState(_ plugin: PluginRecord, context: CapabilityContext) -> CapabilityState {
        if plugin.unknownStateReason != nil { return plugin.configurationState }
        let layers = trustedPolicies(plugin.agent)
        if context == .all {
            // Asked for each plugin row, each record a plugin supplies and each capability tile, on every render
            // of Agents and Inventory, and the same for every one of them until the inventory changes.
            return capabilityCache.aggregateState(plugin) {
                CapabilityResolver.aggregatePluginState(plugin, layers: layers, in: self)
            }
        }
        let scope = CapabilityResolver.ProjectScope(context.projectPath, in: self)
        return CapabilityResolver.pluginState(plugin, policies: layers.filter { scope.includes($0) })
    }

    var capabilityProjects: [String] {
        capabilityCache.projects {
            Set((capabilityPolicies ?? []).compactMap(\.projectPath) + skills.flatMap(\.sources).compactMap(\.projectPath)
                + mcpServers.compactMap(\.projectPath) + projects.map(\.path)).sorted()
        }
    }

    /// A scope for each of `capabilityProjects`, in the same order.
    var capabilityProjectScopes: [CapabilityResolver.ProjectScope] {
        capabilityCache.projectScopes { capabilityProjects.map { CapabilityResolver.ProjectScope($0, in: self) } }
    }

    /// `capabilityRepositoryRoots` with both sides normalized. Where two captured directories normalize to the
    /// same path, the first in the dictionary's order keeps its root, as the search over every entry kept it.
    var normalizedRepositoryRoots: [String: String] {
        capabilityCache.repositoryRoots {
            var roots: [String: String] = [:]
            for (source, root) in capabilityRepositoryRoots ?? [:] {
                let key = CapabilityResolver.path(source)
                if roots[key] == nil { roots[key] = CapabilityResolver.path(root) }
            }
            return roots
        }
    }

    /// One tool's trusted policy layers, in capture order.
    func trustedPolicies(_ agent: AgentKind) -> [CapabilityPolicy] {
        capabilityCache.trustedPolicies(agent) { (capabilityPolicies ?? []).filter { $0.agent == agent && $0.trusted } }
    }

    func capabilityIssues(agent: AgentKind? = nil, context: CapabilityContext) -> [CapabilityPolicy] {
        (capabilityPolicies ?? []).filter { layer in
            (agent == nil || agent == layer.agent) && layer.issue != nil && layer.trusted
                && (context == .all || CapabilityResolver.policyApplies(layer, to: context.projectPath)
                    && CapabilityResolver.applies(layer.projectPath, to: context.projectPath, in: self))
        }
    }

    /// Presentation projections retain record identity and all source bindings. They do not mutate evidence.
    func skills(context: CapabilityContext, agent: AgentKind? = nil) -> [SkillRecord] {
        if context == .all { return skills.filter { agent == nil || $0.sources.contains { $0.agent == agent } } }
        let resolved = (agent.map { [$0] } ?? AgentKind.allCases).flatMap {
            CapabilityResolver.skills(in: self, agent: $0, project: context.projectPath)
        }
        let byID = Dictionary(grouping: resolved, by: { $0.skill.id })
        return skills.compactMap { skill in
            guard let items = byID[skill.id] else { return nil }
            var row = skill
            row.sourceBindings = items.map(\.binding)
            row.visibleTo = Set(items.map(\.binding.agent))
            row.configurationStates = Dictionary(grouping: items, by: { $0.binding.agent }).mapValues { values in
                let states = Set(values.map(\.state))
                return states.count == 1 ? values[0].state : CapabilityState(availability: .unknown,
                    reason: "The tool has multiple source bindings with different policies; inspect the sources below.", control: .source, attentionRequired: values.contains { $0.state.needsAttention })
            }
            return row
        }
    }

    func mcp(context: CapabilityContext, agent: AgentKind? = nil) -> [ResolvedMCP] {
        let agents = agent.map { [$0] } ?? AgentKind.allCases
        if context == .all {
            // An aggregate names declarations; it does not pretend every declaration wins in one project.
            return mcpServers.filter { agent == nil || $0.agent == agent }.map { server in
                var state = server.configurationState
                if let id = server.pluginId, let parent = plugins.first(where: { $0.agent == server.agent && $0.identifier == id && $0.projectPath == server.projectPath }) {
                    let parentState = pluginState(parent, context: .all)
                    if !parentState.isAvailable { state = parentState }
                }
                return ResolvedMCP(server: server, state: state, contributingSources: [server.sourceFile])
            }
        }
        return agents.flatMap { CapabilityResolver.mcp(in: self, agent: $0, project: context.projectPath) }
    }
}
