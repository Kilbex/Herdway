import Foundation

/// One pass per session publication, with only the twelve displayed conversations retained per project.
struct ProjectSessionSummary: Sendable {
    var recent: [SessionRecord] = []
    var spawned = 0

    static func build(_ records: [SessionRecord]) -> [String: Self] {
        var result: [String: Self] = [:]
        for record in records {
            if Task.isCancelled { return [:] }
            guard let path = record.associatedProjectPath else { continue }
            let key = SessionProjectOption.normalized(path)
            if record.isChild { result[key, default: Self()].spawned += 1 }
            else if result[key, default: Self()].recent.count < 12 { result[key, default: Self()].recent.append(record) }
        }
        return result
    }
}

/// Capability resolution can walk policies and every installed capability. It runs when the selected
/// project or inventory revision changes, never as part of the native pane's layout or body evaluation.
struct ProjectConfiguration: Sendable {
    struct Key: Equatable, Sendable {
        var path: String
        var inventoryRevision: UInt64
    }

    var skills: [SkillRecord]
    var agents: [SubAgentRecord]
    var commands: [CommandRecord]
    var hooks: [HookRecord]
    var servers: [ResolvedMCP]
    var instructions: [InstructionFileRecord]

    static func build(inventory: Inventory, path: String) throws -> Self {
        func belongs(_ candidate: String?) -> Bool {
            candidate.map { SessionProjectOption.normalized($0) == path } ?? false
        }
        try Task.checkCancellation()
        let skills = inventory.skills(context: .project(path)).filter { $0.sources.contains { belongs($0.projectPath) } }
        try Task.checkCancellation()
        let servers = inventory.mcp(context: .project(path)).filter { belongs($0.server.projectPath) }
        try Task.checkCancellation()
        return Self(skills: skills, agents: inventory.subagents.filter { belongs($0.projectPath) },
                    commands: inventory.commands.filter { belongs($0.projectPath) },
                    hooks: inventory.hooks.filter { belongs($0.projectPath) }, servers: servers,
                    instructions: inventory.instructionFiles.filter { belongs($0.projectPath) })
    }
}
