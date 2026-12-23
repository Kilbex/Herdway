import Foundation
import MCPTareKit

typealias MCPError = MCPTareKit.MCPError
typealias MCPResponseLimits = MCPTareKit.MCPResponseLimits
typealias JSONBox = MCPTareKit.JSONBox
typealias JSONRPC = MCPTareKit.JSONRPC
typealias MCPStdioClient = MCPTareKit.MCPStdioClient
typealias ServerSentEvent = MCPTareKit.ServerSentEvent
typealias ServerSentEventDecoder = MCPTareKit.ServerSentEventDecoder
typealias MCPRemoteClient = MCPTareKit.MCPRemoteClient
typealias MCPRedirectPolicy = MCPTareKit.MCPRedirectPolicy
typealias MCPHTTPClient = MCPTareKit.MCPHTTPClient
typealias MCPSSEClient = MCPTareKit.MCPSSEClient

private let installHerdwayMCPProcessHooksOnce: Void = {
    MCPTareKit.MCPStdioClient.processRowsProvider = {
        NativeProcessSampler().rows(query: .all).map { MCPProcessRow(pid: $0.pid, ppid: $0.ppid, args: $0.args) }
    }
    MCPTareKit.MCPStdioClient.processIdentityChecker = { targets in
        ProcessIdentity.states(targets).mapValues { state in
            switch state {
            case .same: return .same
            case .different: return .different
            case .exited: return .exited
            }
        }
    }
}()

extension MCPTareKit.MCPStdioClient {
    nonisolated static func descendants(of root: Int32, in rows: [ProcessMonitor.PSRow]) -> [(pid: Int32, command: String)] {
        descendants(of: root, in: rows.map { MCPProcessRow(pid: $0.pid, ppid: $0.ppid, args: $0.args) })
    }
}

/// Spawns or connects to a configured Herdway MCP server via `MCPTareKit` and measures start-up latency,
/// tool count, and schema size.
enum MCPBench {
    static let freshnessInterval: TimeInterval = 86_400
    static let maxToolPages = MCPProbe.maxToolPages
    static let maxCursorBytes = MCPProbe.maxCursorBytes
    static let handshakeCeiling = MCPProbe.handshakeCeiling

    static func expand(_ s: String, env: [String: String], agent: AgentKind? = nil) -> String {
        MCPEnvExpansion.expand(s, env: env, bracedOnly: agent == .claude, homePath: FS.home.path)
    }

    static func toolPagesRead(by agent: AgentKind) -> Int? {
        MCPAgent(rawValue: agent.rawValue)?.maxToolPages
    }

    static func listTools(
        agent: AgentKind? = nil,
        _ page: @Sendable ([String: Any]) async throws -> [String: Any]
    ) async throws -> [[String: Any]] {
        try await MCPProbe.listTools(maxAgentPages: agent.flatMap(toolPagesRead(by:)), page)
    }

    static func configFingerprint(_ s: MCPServerRecord, environment: [String: String]? = nil) -> String {
        let environment = agentEnvironment(s, over: environment ?? LoginEnvironment.shared.environmentWithoutResolving)
        let strings = [s.command ?? "", s.url ?? "", s.cwd ?? ""] + s.args + Array(s.env.values) + Array(s.headers.values)
        let referenced = Set(strings.flatMap { EnvRefs.references(in: $0, agent: s.agent) })
        let environmentDigest = referenced.sorted().map { "\($0)=\(environment[$0] ?? "<unset>")" }.joined(separator: "\u{1}")
        let policy = [
            s.enabled ? "enabled" : "disabled", s.enabledReason ?? "", s.unknownStateReason ?? "",
            s.toolAllowListConfigured.map(String.init) ?? "unknown", s.toolAllowList.sorted().joined(separator: "\u{1}"),
            s.toolDenyList.sorted().joined(separator: "\u{1}"), s.startupTimeoutSec.map(String.init(describing:)) ?? "",
        ]
        var parts = [
            s.transport.rawValue, s.command ?? "", s.args.joined(separator: "\u{1}"),
            s.url ?? "", s.cwd ?? "", s.resolvedCommand ?? "",
            s.env.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1}"),
            s.headers.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\u{1}"),
            policy.joined(separator: "\u{1}"), s.benchContextFingerprint ?? "", environmentDigest,
            s.transport == .stdio ? environment["PATH"] ?? "" : "",
        ]
        if s.isProjectDefinition || s.requiresCheckApproval || s.inheritedCredentialOrigin != nil {
            parts += ["project-check-v1", s.projectFolderTrusted.map(String.init) ?? "unknown", s.inheritedCredentialOrigin ?? ""]
            if s.transport == .stdio { parts.append(s.scannedProgramIdentity ?? "") }
            if s.transport == .stdio, let settings = s.agentEnvironment {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                if let data = try? encoder.encode(settings) { parts.append(FS.sha256(data)) }
            }
        }
        return String(FS.sha256(Data(parts.joined(separator: "\u{2}").utf8)).prefix(16))
    }

    static func agentEnvironment(_ server: MCPServerRecord, over environment: [String: String]) -> [String: String] {
        guard let own = server.agentEnvironment, !own.isEmpty else { return environment }
        return environment.merging(own) { _, agent in agent }
    }

    static func launchEnvironment(_ server: MCPServerRecord, over environment: [String: String],
                                  allowedVariables: Set<String>? = nil) -> [String: String] {
        let inputs = environment.merging(placeholders(server)) { _, p in p }
        let login = allowedVariables.map { names in inputs.filter { names.contains($0.key) } } ?? inputs
        var launch = login
        for (key, value) in server.env where allowedVariables?.contains(key) ?? true {
            launch[key] = expand(value, env: login, agent: server.agent)
        }
        return launch
    }

    static func workingDirectory(_ server: MCPServerRecord, environment: [String: String]) -> String? {
        server.cwd.map { FS.expandTilde(expand($0, env: environment, agent: server.agent)) }
            .map { $0.hasPrefix("/") ? $0 : URL(fileURLWithPath: server.benchWorkingDirectory ?? server.projectPath ?? FS.home.path).appending(path: $0).path }
            ?? server.benchWorkingDirectory ?? server.projectPath
    }

    static func placeholders(_ server: MCPServerRecord) -> [String: String] {
        placeholders(agent: server.agent, pluginId: server.pluginId, sourceFile: server.sourceFile,
                     project: server.benchWorkingDirectory ?? server.projectPath)
    }

    static func placeholders(agent: AgentKind, pluginId: String?, sourceFile: String, project: String?) -> [String: String] {
        var values = MCPScanner.placeholders(agent: agent, pluginId: pluginId, sourceFile: sourceFile)
        values["userHome"] = FS.home.path
        values["pathSeparator"] = "/"
        if let project {
            values["workspaceFolder"] = project
            values["workspaceFolderBasename"] = URL(fileURLWithPath: project).lastPathComponent
            values["CLAUDE_PROJECT_DIR"] = project
        }
        return values
    }

    static func executable(_ command: String, environment: [String: String], workingDirectory: String? = nil,
                           sourceDirectory: String? = nil, serverName: String? = nil) -> String? {
        MCPCheckPolicyRules.executable(
            command, environment: environment, workingDirectory: workingDirectory,
            sourceDirectory: sourceDirectory, serverName: serverName, fallbackHome: FS.home.path
        )
    }

    static func launchRefusal(executable: String, args: [String], cwd: String?, env: [String: String]) -> String? {
        MCPCheckPolicyRules.launchRefusal(executable: executable, args: args, cwd: cwd, env: env)
    }

    static func handshakeTimeout(_ server: MCPServerRecord, requested: Double, environment: [String: String]) -> Double {
        let configured = MCPStartupTimeout(server: server, environment: environment).configured ?? 0
        return max(requested, min(configured, handshakeCeiling))
    }

    static func run(_ server: MCPServerRecord, timeout: Double, environment: [String: String]? = nil,
                    approval: MCPCheckApproval? = nil) async -> MCPBenchResult {
        _ = installHerdwayMCPProcessHooksOnce
        let started = Date()
        var result = MCPBenchResult(
            serverId: server.id, date: started, ok: false, error: nil,
            initializeMs: 0, toolsListMs: 0, totalMs: 0, toolCount: 0, resourceCount: 0, promptCount: 0,
            schemaBytes: 0, schemaTokensEstimate: 0, serverName: nil, serverVersion: nil, protocolVersion: nil,
            tools: [], stderrTail: "", resolvedCommand: nil, configFingerprint: nil
        )
        if server.requiresCheckApproval || approval != nil {
            guard let approval, await approval.consume(for: server) else {
                result.failedStage = .policy
                result.error = "Review this project server in MCP and approve a single check."
                return result
            }
        }
        let baseEnvironment = environment ?? approval?.approvedBaseEnvironment ?? LoginEnvironment.shared.environment
        let environment = agentEnvironment(server, over: baseEnvironment)
        result.configFingerprint = configFingerprint(server, environment: environment)
        let allowed = server.transport == .stdio ? nil : approval?.variables
        let env = launchEnvironment(server, over: environment, allowedVariables: allowed)
        let initParams: [String: Any] = ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "Herdway", "version": "1.0"]]
        let handshake = handshakeTimeout(server, requested: timeout, environment: environment)

        var activeStdioClient: MCPStdioClient?
        var redactedFullStderr: String?
        do {
            try Task.checkCancellation()
            if let refusal = launchRefusal(executable: server.command ?? "", args: server.args, cwd: server.cwd, env: env) {
                result.failedStage = .configuration
                throw MCPError(description: refusal)
            }
            let preflight = MCPDiagnosis.inspect(server, environment: environment)
            guard preflight.permitsCheck else {
                result.failedStage = preflight.stage
                throw MCPError(description: preflight.detail)
            }
            switch server.transport {
            case .stdio:
                guard let cmd = server.command else { throw MCPError(description: "no command configured") }
                let expandedCmd = expand(cmd.replacingOccurrences(of: "${/}", with: "/"), env: env, agent: server.agent)
                result.failedStage = .executable
                let cwd = workingDirectory(server, environment: env)
                let sourceDir = server.projectPath == nil ? URL(fileURLWithPath: server.sourceFile).deletingLastPathComponent().path : nil
                guard let exe = executable(expandedCmd, environment: env, workingDirectory: cwd, sourceDirectory: sourceDir, serverName: server.name) else {
                    throw MCPError(description: "command not found: \(cmd)")
                }
                if let approval {
                    guard approval.permitsLaunch(exe, environment: env) else {
                        result.failedStage = .policy
                        throw MCPError(description: "The program or its environment changed. Review the server again.")
                    }
                } else if server.isProjectDefinition,
                          exe != server.resolvedCommand || MCPCheckPolicy.programIdentity(exe) != server.scannedProgramIdentity {
                    result.failedStage = .policy
                    throw MCPError(description: "The program differs from the last scan. Rescan before checking this project server.")
                }
                result.resolvedCommand = exe
                let args = server.args.map { expand($0.replacingOccurrences(of: "${/}", with: "/"), env: env, agent: server.agent) }
                result.failedStage = .workingDirectory
                if let cwd, !FS.isDirectory(URL(fileURLWithPath: cwd)) {
                    throw MCPError(description: "working directory does not exist or cannot be read: \(cwd)")
                }
                if let why = launchRefusal(executable: exe, args: args, cwd: cwd, env: env) {
                    result.failedStage = .configuration
                    throw MCPError(description: why)
                }
                let client = MCPStdioClient(executable: exe, args: args, env: env, cwd: cwd)
                activeStdioClient = client
                result.failedStage = .executable
                try client.start()
                let t0 = Date()
                result.failedStage = .initialize
                let initRes = try await client.request("initialize", params: initParams, timeout: handshake)
                result.initializeMs = Date().timeIntervalSince(t0) * 1000
                MCPProbe.fillInitialize(&result, from: initRes)
                client.notify("notifications/initialized")
                if asksForTools(agent: server.agent, initializeResult: initRes) {
                    result.failedStage = .tools
                    let t1 = Date()
                    let tools = try await listTools(agent: server.agent) { try await client.request("tools/list", params: $0, timeout: handshake) }
                    result.toolsListMs = Date().timeIntervalSince(t1) * 1000
                    applyTools(&result, tools)
                }
                if let r = try? await client.request("resources/list", timeout: min(timeout, 10)) { result.resourceCount = ((r["resources"] as? [Any]) ?? []).count }
                if let r = try? await client.request("prompts/list", timeout: min(timeout, 10)) { result.promptCount = ((r["prompts"] as? [Any]) ?? []).count }
                try Task.checkCancellation()
                result.ok = true
                result.failedStage = nil
            case .http, .sse:
                guard let urlString = server.url, let url = URL(string: expand(urlString, env: env, agent: server.agent)) else {
                    throw MCPError(description: "invalid URL")
                }
                let origin = MCPRedirectPolicy.origin(url)
                for required in [server.inheritedCredentialOrigin, approval?.origin].compactMap({ $0 }) {
                    guard required == origin, url.user == nil, url.password == nil else {
                        result.failedStage = .policy
                        throw MCPError(description: "The destination changed. Review the server again.")
                    }
                }
                let redirects = MCPRedirectPolicy(requiredOrigin: approval?.origin ?? server.inheritedCredentialOrigin)
                let headers = server.headers.mapValues { expand($0, env: env, agent: server.agent) }
                if approval != nil || server.inheritedCredentialOrigin != nil,
                   headers.values.contains(where: { $0.rangeOfCharacter(from: .newlines) != nil }) {
                    result.failedStage = .policy
                    throw MCPError(description: "Remove line breaks from the configured HTTP header values.")
                }
                if server.transport == .sse {
                    let client = MCPSSEClient(url: url, headers: headers, redirects: redirects)
                    defer { client.close() }
                    try await MCPProbe.benchRemote(
                        client, result: &result, maxAgentPages: toolPagesRead(by: server.agent),
                        strictCapabilities: server.agent == .claude, initParams: initParams, timeout: timeout, handshake: handshake
                    )
                } else {
                    let client = MCPHTTPClient(url: url, headers: headers, redirects: redirects)
                    try await MCPProbe.benchRemote(
                        client, result: &result, maxAgentPages: toolPagesRead(by: server.agent),
                        strictCapabilities: server.agent == .claude, initParams: initParams, timeout: timeout, handshake: handshake
                    )
                }
                result.ok = true
                result.failedStage = nil
            case .ws, .unknown:
                throw MCPError(description: "transport \(server.transport.rawValue) is not supported by the bench")
            }
        } catch {
            if let client = activeStdioClient {
                let fullStderr = MCPDiagnosticRedactor.redactUnbounded(client.stderrText, server: server, environment: environment)
                redactedFullStderr = fullStderr
                result.stderrTail = String(fullStderr.suffix(2000))
                let rawError = errorText(error)
                if error is MCPError, let prefix = Self.stdioTerminationPrefix(rawError) {
                    let trimmed = fullStderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let exitMessage = trimmed.isEmpty ? prefix : "\(prefix): \(trimmed.suffix(300))"
                    result.error = MCPDiagnosticRedactor.redact(exitMessage, server: server, environment: environment)
                } else {
                    result.error = MCPDiagnosticRedactor.redact(rawError, server: server, environment: environment)
                }
            } else {
                result.error = MCPDiagnosticRedactor.redact(errorText(error), server: server, environment: environment)
            }
            result.httpStatusCode = (error as? MCPError)?.httpStatusCode
        }
        if let client = activeStdioClient {
            if redactedFullStderr == nil {
                result.stderrTail = MCPDiagnosticRedactor.redactTail(client.stderrText, maxLength: 2000, server: server, environment: environment)
            }
            client.stop()
        }
        result.totalMs = Date().timeIntervalSince(started) * 1000
        return result
    }

    /// Matches `MCPStdioClient`'s termination error format (`server exited with status N: <raw tail>`
    /// or `server killed by signal N: <raw tail>`) so the stderr excerpt can be rebuilt from already-redacted
    /// `stderrText` instead of retaining a pre-redaction 300-character slice.
    static func stdioTerminationPrefix(_ message: String) -> String? {
        for stem in ["server exited with status ", "server killed by signal "] {
            guard message.hasPrefix(stem) else { continue }
            let rest = message.dropFirst(stem.count)
            guard let colon = rest.range(of: ": ") else { continue }
            let code = rest[..<colon.lowerBound]
            guard !code.isEmpty, Int(code) != nil else { continue }
            return String(message[..<colon.lowerBound])
        }
        return nil
    }

    static func errorText(_ error: any Error) -> String { MCPProbe.errorText(error) }

    static func asksForTools(agent: AgentKind, initializeResult: [String: Any]) -> Bool {
        MCPProbe.asksForTools(strictCapabilities: agent == .claude, initializeResult: initializeResult)
    }

    static func applyTools(_ r: inout MCPBenchResult, _ tools: [[String: Any]]) {
        MCPProbe.applyTools(&r, tools)
    }
}

actor BenchStore {
    static let defaultRetention: TimeInterval = 14 * 86_400

    private var url: URL { FS.cachesDirectory.appending(path: "mcp-bench-v2.json") }
    func load() -> [String: MCPBenchResult] {
        guard let d = FS.readData(url) else { return [:] }
        guard let entries = try? JSONDecoder().decode([String: Entry].self, from: d) else { return [:] }
        return entries.compactMapValues(\.result)
    }
    private struct Entry: Decodable {
        var result: MCPBenchResult?
        init(from decoder: any Decoder) throws { result = try? MCPBenchResult(from: decoder) }
    }
    func save(_ r: [String: MCPBenchResult]) {
        if let d = try? JSONEncoder().encode(r) { try? d.write(to: url, options: [.atomic]) }
    }

    /// Drops results for servers absent from the current inventory once they are older than `retention`
    /// (default 14 days), preventing obsolete versioned plugin servers from growing `mcp-bench-v2.json` forever.
    nonisolated static func pruned(_ results: [String: MCPBenchResult], keeping activeServerIDs: Set<String>,
                                   retention: TimeInterval = defaultRetention, now: Date = Date()) -> [String: MCPBenchResult] {
        let cutoff = now.addingTimeInterval(-retention)
        return results.filter { id, result in
            activeServerIDs.contains(id) || result.date >= cutoff
        }
    }
}
