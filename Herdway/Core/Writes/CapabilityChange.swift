import Foundation

/// The meaning of a supported configuration write, captured with its preview. No runtime claim is made.
struct CapabilityChange: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable { case skill, mcp, plugin, hook, setting }
    var agent: AgentKind
    var kind: Kind
    var name: String
    var subjectIDs: [String]
    var project: String?
    var scope: ConfigScope
    var key: String
    var expectedEnabled: Bool?
    var affectedProjects: [String]
    var sharedConsumers: [AgentKind] = []
    var componentKinds: [String] = []
    var blockedReason: String? = nil

    var context: CapabilityContext { project.map(CapabilityContext.project) ?? .user }
    var scopeText: String {
        scope == .user ? "User configuration for \(agent.displayName)" : "\(scope.displayName) configuration for \(agent.displayName)"
    }
    var reloadInstruction: String {
        let baseline = VerifiedVersions.entry(for: agent)
        let qualification = baseline.map { " Configuration reader checked with \(agent.displayName) \($0.version); live reload is not verified." } ?? " Live reload for this tool version is not verified."
        return "Start a new \(agent.displayName) session to read the updated configuration; an existing session may keep its previous setup." + qualification
    }

    static func describe(_ fix: FixAction, inventory: Inventory, context: CapabilityContext) -> CapabilityChange? {
        let agent: AgentKind, kind: Kind, name: String, key: String, expected: Bool?
        var destination: String? = nil
        switch fix.kind {
        case .antigravitySwitch(let file, let component, let value, let enabled):
            agent = .antigravity; name = value; destination = file; expected = enabled
            kind = component == .plugin ? .plugin : component == .hook ? .hook : .mcp
            key = [component.collection, value, component == .mcp ? "disabled" : "enabled"].compactMap { $0 }.joined(separator: ".")
        case .claudeSkillOverride(let value, let mode):
            agent = .claude; kind = .skill; name = value; key = "skillOverrides.\(value)"; expected = mode != "off"
        case .codexSkillEnabled(let path, let enabled):
            agent = .codex; kind = .skill; name = path; key = "skills.config[path=\(path)].enabled"; expected = enabled
        case .claudeMCPDisabled(let file, let list, let value, let disabled):
            agent = .claude; kind = .mcp; name = value; key = list + "[\(value)]"; expected = !disabled; destination = file
        case .codexMCPEnabled(let value, let enabled):
            agent = .codex; kind = .mcp; name = value; key = CodexConfigEditor.tableName(forServer: value) + ".enabled"; expected = enabled
        case .claudePluginEnabled(let value, let enabled):
            agent = .claude; kind = .plugin; name = value; key = "enabledPlugins.\(value)"; expected = enabled
        case .claudeSetting(let file, let value, _):
            agent = .claude; kind = .setting; name = value; key = value; expected = nil; destination = file
        case .claudePermissionAllow(let file, let rule):
            agent = .claude; kind = .setting; name = "permission rule"; key = "permissions.allow[\(rule)]"; expected = nil; destination = file
        case .codexSetKey(let table, let value, let literal):
            agent = .codex; key = table.isEmpty ? value : table + "." + value
            let path = TOMLParser.parse("[\(table)]").headers.first?.path ?? []
            if path.first == "plugins", path.count == 2, value == "enabled" {
                kind = .plugin; name = path[1]; expected = literal == "true"
            } else { kind = .setting; name = key; expected = nil }
        default: return nil
        }
        // Use the same scope as the writer. The home folder can itself occur in the
        // inventory as a project while its .claude settings remain user-wide.
        let destinationProject = fix.writeProjectPath
        let project = destinationProject ?? context.projectPath
        let scope: ConfigScope = destinationProject == nil ? .user : .project
        var change = CapabilityChange(agent: agent, kind: kind, name: name, subjectIDs: [], project: project,
            scope: scope, key: key, expectedEnabled: expected,
            affectedProjects: scope == .user ? inventory.capabilityProjects : destinationProject.map { [$0] } ?? [])
        let states: [CapabilityState]
        switch kind {
        case .skill:
            let selects: (SkillRecord) -> Bool = { skill in
                if agent == .codex {
                    let directory = name.hasSuffix("/SKILL.md") ? URL(fileURLWithPath: name).deletingLastPathComponent().path : name
                    return CapabilityResolver.path(skill.path) == CapabilityResolver.path(directory)
                        || skill.sources.contains { CapabilityResolver.path($0.path) == CapabilityResolver.path(directory) }
                }
                return skill.claudeOverrideKey == name
            }
            let matches = inventory.skills(context: change.context, agent: agent).filter(selects)
            let found = matches.isEmpty ? inventory.skills.filter { $0.sources.contains { $0.agent == agent } && selects($0) } : matches
            change.subjectIDs = found.map(\.id)
            if let first = found.first { change.name = first.name }
            change.sharedConsumers = Set(inventory.skills.filter { change.subjectIDs.contains($0.id) }.flatMap { Array($0.visibleTo) })
                .filter { $0 != agent }.sorted { $0.rawValue < $1.rawValue }
            states = matches.map { $0.configuration(for: agent) }
        case .mcp:
            let matches = inventory.mcp(context: change.context, agent: agent).filter {
                $0.server.name == name && (agent != .antigravity || $0.server.sourceFile == destination) && ![.overridden, .merged].contains($0.state.availability)
            }
            change.subjectIDs = matches.map(\.id)
            states = matches.map(\.state)
            if scope == .user, agent == .codex, let project,
               let controlling = inventory.mcpServers.first(where: {
                   $0.agent == agent && $0.name == name && $0.projectPath != nil
                       && CapabilityResolver.applies($0.projectPath, to: project, in: inventory)
                       && $0.enabledReason != MCPScanner.untrustedProjectReason
                       && ($0.declaredFields?.contains("enabled") ?? false)
               }) {
                change.blockedReason = "\(FS.abbreviate(controlling.sourceFile)) sets enabled for this server at project scope. A user-level switch cannot override it; open that definition in Codex."
            }
        case .plugin:
            let matches = inventory.plugins.filter { $0.agent == agent && ($0.identifier == name || (agent == .antigravity && $0.path.map { URL(fileURLWithPath: $0).lastPathComponent } == name)) && CapabilityResolver.applies($0.projectPath, to: project, in: inventory) }
            change.subjectIDs = matches.map(\.id)
            let totals = (matches.map(\.skillCount).reduce(0, +), matches.map(\.agentCount).reduce(0, +), matches.map(\.commandCount).reduce(0, +), matches.map(\.hookCount).reduce(0, +), matches.map(\.mcpServerCount).reduce(0, +))
            change.componentKinds = [(totals.0, "skills"), (totals.1, "sub-agents"), (totals.2, "commands"), (totals.3, "hooks"), (totals.4, "MCP servers")].compactMap { $0.0 > 0 ? "\($0.0) \($0.1)" : nil }
            states = matches.map { inventory.pluginState($0, context: change.context) }
            if let native = matches.first(where: { !$0.configSwitches || $0.unknownStateReason != nil }) {
                change.blockedReason = native.unknownStateReason ?? "This plugin is managed in \(agent.displayName). A local configuration switch cannot establish its account state."
            }
        case .hook:
            let matches = inventory.hooks.filter { $0.agent == agent && $0.groupName == name && $0.sourceFile == destination }
            change.subjectIDs = matches.map(\.id)
            states = matches.map { inventory.hookState($0, context: change.context) }
        case .setting: states = []
        }
        if scope == .user, project != nil, let controlling = states.first(where: {
            $0.policyScope == .project || $0.policyScope == .enterprise || [.overridden, .merged, .needsApproval, .unknown, .unavailable].contains($0.availability)
        }) {
            change.blockedReason = "This user-level switch cannot establish the requested state in the selected project. \(controlling.reason) Open the controlling configuration or manage it in \(agent.displayName)."
        }
        return change
    }
}

struct CapabilityChangeReceipt: Codable, Hashable, Sendable {
    enum Result: String, Codable, Sendable {
        case updated = "Configuration updated"
        case stillDisabled = "Still disabled by another source"
        case couldNotVerify = "Could not verify"
        case restored = "Configuration restored"
    }
    var change: CapabilityChange
    var result: Result
    var detail: String
    var checkedAt: Date
    var recordID: String?

    /// Re-read bytes and resolved availability are separate checks. Neither proves loading in the host.
    static func verify(_ change: CapabilityChange, files: [FixPlan.FileChange], inventory: Inventory,
                       recordID: String?, now: Date = Date()) -> CapabilityChangeReceipt {
        func receipt(_ result: Result, _ detail: String) -> Self {
            Self(change: change, result: result, detail: detail, checkedAt: now, recordID: recordID)
        }
        for file in files {
            guard let data = GuardedIO.readData(URL(fileURLWithPath: file.path), budgeted: false).data else {
                return receipt(.couldNotVerify, "The write completed, but \(FS.abbreviate(file.path)) could not be read afterward. Undo remains available.")
            }
            guard data == Data(file.after.utf8) else {
                return receipt(.couldNotVerify, "\(FS.abbreviate(file.path)) differs from the applied preview. Inspect it before making another change.")
            }
        }
        if let issue = inventory.capabilityIssues(agent: change.agent, context: change.context).first {
            return receipt(.couldNotVerify, "The destination was re-read, but configuration discovery is incomplete: \(issue.issue ?? issue.sourceFile)")
        }
        guard let expected = change.expectedEnabled else {
            return receipt(.updated, "Re-read the destination file and confirmed the previewed value. Runtime loading has not been observed.")
        }
        let states: [CapabilityState]
        switch change.kind {
        case .skill:
            states = inventory.skills(context: change.context, agent: change.agent).filter { change.subjectIDs.contains($0.id) }.map { $0.configuration(for: change.agent) }
        case .mcp:
            states = inventory.mcp(context: change.context, agent: change.agent).filter { change.subjectIDs.contains($0.id) }.map(\.state)
        case .plugin:
            states = inventory.plugins.filter { change.subjectIDs.contains($0.id) }.map { inventory.pluginState($0, context: change.context) }
        case .hook:
            states = inventory.hooks.filter { change.subjectIDs.contains($0.id) }.map { inventory.hookState($0, context: change.context) }
        case .setting: states = []
        }
        guard !states.isEmpty else { return receipt(.couldNotVerify, "The file was re-read, but this capability was not resolved in \(change.context.label). Select its working directory to verify project-scoped sources, or check its source if it disappeared.") }
        if let failure = states.first(where: { [.unknown, .unavailable, .needsApproval, .overridden, .merged].contains($0.availability) }) {
            return receipt(.couldNotVerify, failure.reason)
        }
        if let held = states.first(where: { $0.isAvailable != expected }) {
            return receipt(expected ? .stillDisabled : .couldNotVerify, held.reason)
        }
        return receipt(.updated, "Re-read the destination and resolved \(change.name) as \(states[0].label.lowercased()) for \(change.agent.displayName) in \(change.context.label). Runtime loading has not been observed.")
    }

    static func verifyUndo(_ change: CapabilityChange, original: FixRecord, inventory: Inventory, now: Date = Date()) -> Self {
        var result: Result = .restored
        var detail = "Undo restored the previous configuration. Runtime loading has not been observed."
        // Check the whole original operation: a retry may restore only the files left by a partial Undo.
        for write in original.writes {
            let matches: Bool
            let url = URL(fileURLWithPath: write.path)
            if write.change == .created {
                let read = GuardedIO.readData(url, budgeted: false)
                if case .absent = read.attempt.outcome { matches = !FS.isSymlink(url) }
                else { matches = false }
            } else {
                matches = write.shaBefore.map { FS.sha256(of: url, budgeted: false) == $0 } ?? false
            }
            guard matches else {
                result = .couldNotVerify
                detail = "Undo completed, but the restored configuration could not be re-read or changed afterward. Inspect \(FS.abbreviate(write.path))."
                break
            }
        }
        if let issue = inventory.capabilityIssues(agent: change.agent, context: change.context).first {
            result = .couldNotVerify
            detail = "Undo completed, but configuration discovery is incomplete: \(issue.issue ?? issue.sourceFile)"
        }
        return Self(change: change, result: result, detail: detail, checkedAt: now, recordID: nil)
    }
}
