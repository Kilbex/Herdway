import Foundation
import MCPTareKit

extension MCPServerRecord {
    var isProjectDefinition: Bool { projectPath != nil || scope == .project }

    /// Only the scanner can establish folder trust. A plugin can be project-owned and an
    /// enabled Claude local server can still have an untrusted working directory.
    var requiresCheckApproval: Bool {
        if transport == .stdio {
            if !isProjectDefinition { return benchWorkingDirectory != nil }
            guard let projectPath, projectFolderTrusted == true, agent == .claude || agent == .codex,
                  scannedProgramIdentity != nil else { return true }
            // A parent definition may apply in a child folder whose own trust is unknown.
            return benchWorkingDirectory.map { CapabilityResolver.path($0) != CapabilityResolver.path(projectPath) } ?? false
        }
        // A personal server can also use a project name to choose its destination.
        return isProjectDefinition || (benchWorkingDirectory != nil && MCPCheckPolicy.fixedOrigin(url) == nil)
    }
}

enum MCPCheckPolicy {
    static func programIdentity(_ path: String) -> String? {
        MCPCheckPolicyRules.programIdentity(path)
    }

    static func fixedOrigin(_ template: String?) -> String? {
        MCPCheckPolicyRules.fixedOrigin(template)
    }

    static func remoteVariables(_ server: MCPServerRecord) -> Set<String> {
        func names(_ text: String) -> [String] {
            EnvRefs.references(in: text.replacingOccurrences(of: "${/}", with: "/"), agent: server.agent)
        }
        let direct = Set(([server.url ?? ""] + Array(server.headers.values)).flatMap(names))
        return direct.union(direct.compactMap { server.env[$0] }.flatMap(names))
    }

    static func remoteRefusal(_ server: MCPServerRecord) -> String? {
        guard server.requiresCheckApproval || server.inheritedCredentialOrigin != nil else { return nil }
        return MCPCheckPolicyRules.remoteRefusal(
            url: server.url, headers: server.headers, inheritedOrigin: server.inheritedCredentialOrigin
        )
    }
}

/// An in-memory, single-use decision. The sheet shows the origin and names only. Keep an exact
/// snapshot so a rescan, a different working directory or an edited definition needs a new review.
/// A bench result is evidence of a check and never grants permission for another one.
actor MCPCheckApproval: Identifiable {
    nonisolated let id = UUID()
    nonisolated let project: String
    nonisolated let origin: String?
    nonisolated let variables: Set<String>
    nonisolated let headerNames: [String]
    nonisolated let program: String?
    nonisolated let workingDirectory: String?
    private let definition: MCPServerRecord
    nonisolated let approvedBaseEnvironment: [String: String]?
    private let launchEnvironment: [String: String]?
    private let programIdentity: String?
    private var used = false

    static func prepare(
        _ server: MCPServerRecord,
        resolveEnvironment: @escaping @Sendable () -> [String: String] = { LoginEnvironment.shared.environment }
    ) async -> MCPCheckApproval? {
        guard server.requiresCheckApproval, server.configurationState.isAvailable else { return nil }
        if server.transport != .stdio { return MCPCheckApproval(server) }
        let worker = Task.detached(priority: .userInitiated) {
            MCPCheckApproval(server, environment: resolveEnvironment())
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    init?(_ server: MCPServerRecord, environment: [String: String] = LoginEnvironment.shared.environmentWithoutResolving) {
        guard server.requiresCheckApproval, server.configurationState.isAvailable,
              let folder = server.benchWorkingDirectory ?? server.projectPath else { return nil }
        definition = server
        project = folder
        switch server.transport {
        case .http, .sse:
            guard MCPCheckPolicy.remoteRefusal(server) == nil, let destination = MCPCheckPolicy.fixedOrigin(server.url) else { return nil }
            origin = destination
            variables = MCPCheckPolicy.remoteVariables(server)
            headerNames = server.headers.keys.sorted()
            program = nil
            programIdentity = nil
            workingDirectory = nil
            approvedBaseEnvironment = nil
            launchEnvironment = nil
        case .stdio:
            let base = MCPBench.agentEnvironment(server, over: environment)
            let env = MCPBench.launchEnvironment(server, over: base)
            let cwd = MCPBench.workingDirectory(server, environment: env)
            let sourceDir = server.projectPath == nil ? URL(fileURLWithPath: server.sourceFile).deletingLastPathComponent().path : nil
            guard let command = server.command,
                  let path = MCPBench.executable(MCPBench.expand(command.replacingOccurrences(of: "${/}", with: "/"), env: env, agent: server.agent),
                                                 environment: env, workingDirectory: cwd, sourceDirectory: sourceDir, serverName: server.name) else { return nil }
            origin = nil
            headerNames = []
            variables = []
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            guard let identity = MCPCheckPolicy.programIdentity(resolved) else { return nil }
            programIdentity = identity
            workingDirectory = cwd.map { MCPDiagnosticRedactor.redact($0, server: server, environment: base) }
            program = MCPDiagnosticRedactor.redact(resolved, server: server, environment: base)
            approvedBaseEnvironment = environment
            launchEnvironment = env
        case .ws, .unknown: return nil
        }
    }

    func consume(for server: MCPServerRecord) -> Bool {
        guard !used else { return false }
        used = true
        return server == definition
    }

    nonisolated func permitsLaunch(_ path: String, environment: [String: String]) -> Bool {
        guard let programIdentity, programIdentity == MCPCheckPolicy.programIdentity(path) else { return false }
        return launchEnvironment == environment
    }
}
