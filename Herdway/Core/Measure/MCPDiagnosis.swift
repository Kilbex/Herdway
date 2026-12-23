import Foundation
import MCPTareKit

typealias MCPCheckStage = MCPTareKit.MCPCheckStage

enum MCPDiagnosisAction: Hashable, Sendable {
    case openConfiguration, applicableDefinition(String), nativeManagement, retry, check, reviewToolPolicy
}

enum MCPFindingRoute {
    static func server(for finding: DoctorFinding, in inventory: Inventory) -> MCPServerRecord? {
        guard finding.id.hasPrefix("mcp.") else { return nil }
        return inventory.mcpServers
            .filter { finding.id.hasSuffix("." + $0.id) || finding.id.hasPrefix("mcp.secret." + $0.id + ".") }
            .max { $0.id.count < $1.id.count }
    }
}

struct MCPBenchEvidence: Sendable {
    var resolution: ResolvedMCP
    var result: MCPBenchResult
}

/// A read-only explanation of the first actionable step. Creating it never starts a server or shell.
struct MCPDiagnosis: Hashable, Sendable {
    /// Only policy evidence that can govern this MCP definition. Whole-file hashes and unrelated skill
    /// rules/plugin switches would cause unchanged servers to be launched again after ordinary edits.
    private struct CheckPolicyEvidence: Encodable {
        var sourceFile: String
        var projectPath: String?
        var trusted: Bool
        var issue: String?
        var parentPluginSwitch: Bool?
    }

    var stage: MCPCheckStage
    var title: String
    var detail: String
    var action: MCPDiagnosisAction
    var permitsCheck: Bool
    var passed = false
    var measuredAt: Date? = nil
    var evidence: String? = nil

    /// A benchmark target is the applicable declaration in its selected working directory. Declaration
    /// identity and ownership stay intact so a project check never turns a user-level switch into a project write.
    static func checkServer(for resolution: ResolvedMCP, policies: [CapabilityPolicy] = []) -> MCPServerRecord {
        var server = resolution.server
        server.enabled = resolution.state.isAvailable
        server.benchWorkingDirectory = resolution.workingDirectory
        if server.transport == .stdio, server.cwd == nil { server.cwd = resolution.workingDirectory }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var evidence = (try? encoder.encode(resolution.state)) ?? Data()
        let policyEvidence = policies.filter {
            $0.agent == server.agent && ($0.affectsMCP || server.pluginId != nil && $0.affectsPlugins)
        }.compactMap { policy -> Data? in
            let parentSwitch = policy.affectsPlugins ? server.pluginId.flatMap { policy.pluginSwitches[$0] } : nil
            return try? encoder.encode(CheckPolicyEvidence(sourceFile: policy.sourceFile, projectPath: policy.projectPath,
                trusted: policy.trusted, issue: policy.issue, parentPluginSwitch: parentSwitch))
        }.sorted { $0.lexicographicallyPrecedes($1) }
        for policy in policyEvidence {
            evidence.append(policy)
        }
        evidence.append(Data((resolution.workingDirectory ?? "<user>").utf8))
        server.benchContextFingerprint = String(FS.sha256(evidence).prefix(16))
        return server
    }

    static func inspect(_ server: MCPServerRecord, resolution: ResolvedMCP? = nil, result: MCPBenchResult? = nil,
                        environment: [String: String]? = nil, now: Date = Date()) -> MCPDiagnosis {
        let state = resolution?.state ?? server.configurationState
        let env = MCPBench.agentEnvironment(server, over: environment ?? LoginEnvironment.shared.environmentWithoutResolving)
        func finding(_ stage: MCPCheckStage, _ title: String, _ detail: String, _ action: MCPDiagnosisAction,
                     check: Bool = false) -> MCPDiagnosis {
            MCPDiagnosis(stage: stage, title: title, detail: MCPDiagnosticRedactor.redact(detail, server: server, environment: env),
                         action: action, permitsCheck: check)
        }
        if [.overridden, .merged].contains(state.availability) {
            return finding(.configuration, "Another definition applies here", state.reason,
                           resolution?.overridingID.map(MCPDiagnosisAction.applicableDefinition) ?? .openConfiguration)
        }
        if state.availability == .needsApproval {
            return finding(.policy, "Approval is required in \(server.agent.displayName)", state.reason, .nativeManagement)
        }
        if state.availability == .disabled {
            return finding(.policy, "This server is disabled here", state.reason + " Use the supported scope switch below, or manage it in the tool.", .openConfiguration)
        }
        if !state.isAvailable {
            return finding(.configuration, "Configuration needs inspection", state.reason, .openConfiguration)
        }
        let remote = [.http, .sse].contains(server.transport)
        if remote, let refusal = MCPCheckPolicy.remoteRefusal(server) {
            return finding(.policy, "Review the project destination", refusal, .openConfiguration)
        }
        let allowed = remote && server.requiresCheckApproval ? MCPCheckPolicy.remoteVariables(server) : nil
        let login = env.merging(MCPBench.placeholders(server)) { _, value in value }
        let launch = MCPBench.launchEnvironment(server, over: env, allowedVariables: allowed)
        if let refusal = MCPBench.launchRefusal(executable: server.command ?? "", args: server.args, cwd: server.cwd, env: launch) {
            return finding(.configuration, "The launch configuration is invalid", refusal, .openConfiguration)
        }
        func missingNames(_ strings: [String], in source: [String: String]) -> [String] {
            strings.flatMap { text in
                EnvRefs.matches(in: text, agent: server.agent).compactMap { match in
                    source[match.name] == nil && match.fallback == nil ? match.name : nil
                }
            }
        }
        let settings = server.env.filter { allowed?.contains($0.key) ?? true }
        let fields = remote ? [server.url ?? ""] + Array(server.headers.values)
                            : [server.command ?? "", server.cwd ?? ""] + server.args
        let missing = Set(missingNames(Array(settings.values), in: login) + missingNames(fields, in: launch)).sorted()
        if !missing.isEmpty {
            return finding(.environment, "An environment reference is unset",
                           "Expected \(missing.joined(separator: ", ")) in Herdway's login environment or the server's env configuration at \(server.sourceFile). After changing the login-shell environment, restart Herdway to reload it, then recheck. After a config edit, rescan and recheck.", .openConfiguration)
        }
        if server.transport == .stdio {
            let cwd = MCPBench.workingDirectory(server, environment: launch)
            if let cwd, !FS.isDirectory(URL(fileURLWithPath: cwd)) {
                return finding(.workingDirectory, "The working directory is missing", "The configured folder \(cwd) does not exist or cannot be read. Fix cwd in \(server.sourceFile), then check again.", .openConfiguration)
            }
            guard let command = server.command, !command.isEmpty else {
                return finding(.configuration, "No command is configured", "Add a command at the server's configuration key in \(server.sourceFile).", .openConfiguration)
            }
            let expanded = MCPBench.expand(command.replacingOccurrences(of: "${/}", with: "/"), env: launch, agent: server.agent)
            let sourceDir = server.projectPath == nil ? URL(fileURLWithPath: server.sourceFile).deletingLastPathComponent().path : nil
            if MCPBench.executable(expanded, environment: launch, workingDirectory: cwd, sourceDirectory: sourceDir, serverName: server.name) == nil {
                return finding(.executable, "The executable is unavailable", "\(command) is not executable on Herdway's login PATH. Correct the command or its PATH prerequisite. After changing the login-shell PATH, restart Herdway to reload it, then recheck. Herdway does not install packages.", .openConfiguration)
            }
        } else if [.http, .sse].contains(server.transport) {
            guard let raw = server.url, let url = URL(string: MCPBench.expand(raw, env: launch, agent: server.agent)),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
                return finding(.configuration, "The endpoint is invalid", "Use an HTTP or HTTPS endpoint in \(server.sourceFile).", .openConfiguration)
            }
        } else {
            return finding(.connection, "This transport cannot be checked by Herdway", "Inspect the \(server.transport.label) connection in \(server.agent.displayName).", .nativeManagement)
        }
        guard let result else {
            return finding(.connection, "No Herdway check for this definition", "Check this server to measure its initialize handshake and returned tool list. This does not prove the selected tool can use it.", .check, check: true)
        }
        guard result.configFingerprint == MCPBench.configFingerprint(server, environment: env),
              now.timeIntervalSince(result.date) >= 0, now.timeIntervalSince(result.date) <= MCPBench.freshnessInterval else {
            var diagnosis = finding(.connection, "The saved check is stale", "Configuration, policy or relevant environment changed, or the check is more than 24 hours old. Recheck this definition for current evidence.", .check, check: true)
            diagnosis.measuredAt = result.date
            return diagnosis
        }
        if !result.ok {
            let status = result.httpStatusCode
            let authentication = status == 401 || status == 403 || result.error?.hasPrefix("authentication required (HTTP") == true || result.error?.hasPrefix("HTTP request rejected (HTTP") == true
            var diagnosis = finding(result.failedStage ?? .initialize,
                authentication ? "The server rejected Herdway's HTTP request" : "The check failed at \((result.failedStage ?? .initialize).label)",
                authentication ? "\(status.map { "HTTP \($0). " } ?? "")This can be authentication or access policy; it does not prove a credential is missing. Use \(server.agent.displayName)'s own login or management flow, whose environment and credentials may differ from Herdway's."
                    : "Review the bounded evidence, fix the prerequisite, then retry this server.",
                authentication ? .nativeManagement : .retry, check: true)
            diagnosis.measuredAt = result.date
            diagnosis.evidence = MCPDiagnosticRedactor.redact([result.error ?? "Unknown error", result.stderrTail].filter { !$0.isEmpty }.joined(separator: "\n"), server: server, environment: env)
            return diagnosis
        }
        let exposed = ContextForecaster.exposedTools(result, server: server)
        if result.toolCount > 0 && exposed.count == 0 {
            var diagnosis = finding(.tools, "The handshake passed; policy exposes no tools", "The server returned \(result.toolCount) tools. The configured allow/deny policy exposes none to \(server.agent.displayName); review that policy separately from the server's returned list.", .reviewToolPolicy, check: true)
            diagnosis.measuredAt = result.date
            return diagnosis
        }
        let projectScopedMemoPier = server.name == "memopier" && result.toolCount == 0
            && server.benchWorkingDirectory == nil && server.projectPath == nil
            && server.args.contains("--project") && server.args.contains("auto")
        let title = projectScopedMemoPier ? "Herdway handshake passed (tools vary by project)"
            : (result.toolCount == 0 ? "Herdway handshake passed; no tools returned" : "Herdway handshake passed")
        let detail = projectScopedMemoPier
            ? "MemoPier exposes tools only inside projects with Project Memory or Work Notes enabled. Select a project in the scope picker to inspect its tools here."
            : "The server returned \(result.toolCount) tools; configured policy exposes \(exposed.count). If \(server.agent.displayName) still cannot use it, inspect it there: its environment, credentials and approval can differ. Host connectivity has not been observed."
        var diagnosis = finding(.complete, title, detail, .nativeManagement, check: true)
        diagnosis.passed = true
        diagnosis.measuredAt = result.date
        return diagnosis
    }
}

/// This same bounded representation is displayed and text-selected. Raw transport diagnostics never leave
/// MCPBench; exports continue to use the existing counts-only Diagnostic Report.
enum MCPDiagnosticRedactor {
    static func command(_ server: MCPServerRecord) -> String {
        if let command = server.command { return redact(command, server: server) + (server.args.isEmpty ? "" : " [\(server.args.count) arguments hidden]") }
        return endpoint(server.url ?? "—")
    }

    static func endpoint(_ value: String) -> String { MCPRedactor.endpoint(value) }
    static func namesCredential(_ name: String) -> Bool { MCPRedactor.namesCredential(name) }
    static func mayBeCredential(_ value: String) -> Bool { MCPRedactor.mayBeCredential(value) }
    static func distinctive(_ value: String) -> Bool { MCPRedactor.distinctive(value) }

    static func redact(_ value: String, server: MCPServerRecord, environment: [String: String]? = nil) -> String {
        let env = MCPBench.agentEnvironment(server, over: environment ?? LoginEnvironment.shared.environmentWithoutResolving)
        return MCPRedactor.redact(
            value,
            url: server.url,
            args: server.args,
            serverEnv: server.env,
            headers: server.headers,
            environment: env,
            placeholders: MCPBench.placeholders(server),
            bracedOnly: server.agent == .claude,
            homePath: FS.home.path
        )
    }

    /// Redacts `value` without prefix truncation so callers can safely slice a tail afterward
    /// without splitting a secret across the boundary.
    static func redactUnbounded(_ value: String, server: MCPServerRecord, environment: [String: String]? = nil) -> String {
        let inputs = redactionInputs(server, environment: environment)
        return MCPRedactor.redactUnbounded(value, spec: inputs.spec, environment: inputs.environment)
    }

    /// Redacts `value` before taking its trailing `maxLength` characters.
    static func redactTail(_ value: String, maxLength: Int = 2000, server: MCPServerRecord, environment: [String: String]? = nil) -> String {
        let inputs = redactionInputs(server, environment: environment)
        return MCPRedactor.redactTail(value, maxLength: maxLength, spec: inputs.spec, environment: inputs.environment)
    }

    private static func redactionInputs(_ server: MCPServerRecord, environment: [String: String]?) -> (spec: MCPServerSpec, environment: [String: String]) {
        var env = MCPBench.agentEnvironment(server, over: environment ?? LoginEnvironment.shared.environmentWithoutResolving)
        for (key, value) in MCPScanner.placeholders(agent: server.agent, pluginId: server.pluginId, sourceFile: server.sourceFile) {
            env[key] = value
        }
        if env["HOME"]?.isEmpty != false {
            env["HOME"] = FS.home.path
        }
        let scope: MCPConfigScope = switch server.scope {
        case .user: .user
        case .project: .project
        case .plugin: .plugin
        case .shared, .system, .enterprise: .adhoc
        }
        let spec = MCPServerSpec(
            name: server.name,
            agent: MCPAgent(rawValue: server.agent.rawValue),
            scope: scope,
            transport: server.transport,
            command: server.command,
            args: server.args,
            env: server.env,
            url: server.url,
            headers: server.headers,
            cwd: server.cwd,
            sourceFile: server.sourceFile,
            projectPath: server.benchWorkingDirectory ?? server.projectPath,
            enabled: server.enabled,
            startupTimeoutSec: server.startupTimeoutSec
        )
        return (spec, env)
    }
}
