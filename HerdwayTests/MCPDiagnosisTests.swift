import Foundation
import Testing
@testable import Herdway

/// In-process responses at a reserved host. No network, real server, package installation or credentials.
private final class DiagnosisEndpoint: URLProtocol, @unchecked Sendable {
    static let host = "mcp.diagnosis.herdway-fixture.invalid"
    static let installed: Void = { URLProtocol.registerClass(DiagnosisEndpoint.self) }()
    private static let lock = NSLock()
    nonisolated(unsafe) private static var methods: [String: [String]] = [:]

    static func requests(_ tag: String) -> [String] { lock.withLock { methods[tag] ?? [] } }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
        }
        let message = JSONL.object(data) ?? [:]
        let method = message["method"] as? String ?? ""
        let tag = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "tag" }?.value ?? ""
        Self.lock.withLock { Self.methods[tag, default: []].append(method) }
        if url.path == "/timeout" { return }
        let status = url.path == "/401" ? 401 : url.path == "/403" ? 403 : method == "notifications/initialized" ? 202 : 200
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
        if status == 200 {
            var reply: [String: Any] = ["jsonrpc": "2.0", "id": message["id"] ?? NSNull()]
            if url.path == "/initialize-failure", method == "initialize" {
                reply["error"] = ["code": -32000, "message": "Authorization: Bearer returned-credential\npassword=returned-password"]
            } else {
                switch method {
                case "initialize": reply["result"] = ["protocolVersion": "2025-06-18", "serverInfo": ["name": "isolated", "version": "1"], "capabilities": ["tools": [:]]]
                case "tools/list": reply["result"] = ["tools": url.path == "/empty" ? [] : [["name": "fixture_tool", "inputSchema": ["type": "object"]]]]
                default: reply["result"] = [:]
                }
            }
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.sandboxedWrites)
struct MCPDiagnosisTests {
    private let environment = ["PATH": "/usr/bin:/bin", "HOME": "/fixture/home"]

    private func server(fields: [String: Any] = ["command": "/usr/bin/true"], agent: AgentKind = .codex) -> MCPServerRecord {
        MCPScanner.record(name: "isolated", fields: MCPFields(json: fields), agent: agent, scope: .user,
                          projectPath: nil, pluginId: nil, sourceFile: "/fixture/config", enabled: true, enabledReason: nil)
    }

    private func remote(_ path: String) -> (MCPServerRecord, String) {
        _ = DiagnosisEndpoint.installed
        let tag = UUID().uuidString
        return (server(fields: ["type": "http", "url": "https://\(DiagnosisEndpoint.host)\(path)?tag=\(tag)"]), tag)
    }

    @Test func missingCommandStopsBeforeLaunchWithExactPrerequisite() async {
        let s = server(fields: ["command": "/fixture/does-not-exist"])
        let d = MCPDiagnosis.inspect(s, environment: environment)
        #expect(d.stage == .executable)
        #expect(d.action == .openConfiguration)
        #expect(!d.permitsCheck)
        let result = await MCPBench.run(s, timeout: 0.1, environment: environment)
        #expect(!result.ok)
        #expect(result.failedStage == .executable)
        #expect(result.resolvedCommand == nil)
    }

    @Test func wrongWorkingDirectoryIsRejectedInsteadOfFallingBackToHome() async {
        let s = server(fields: ["command": "/bin/sh", "args": ["-c", "exit 99"], "cwd": "/fixture/missing-working-directory"])
        let diagnosis = MCPDiagnosis.inspect(s, environment: environment)
        #expect(diagnosis.stage == .workingDirectory)
        #expect(diagnosis.detail.contains("missing-working-directory"))
        #expect(diagnosis.action == .openConfiguration)
        let result = await MCPBench.run(s, timeout: 0.1, environment: environment)
        #expect(result.failedStage == .workingDirectory)
        #expect(!result.ok)
        #expect(result.resolvedCommand == nil)
    }

    @Test(arguments: ["~", "~/."])
    func homeRelativeWorkingDirectoriesPassPreflightAndLaunch(_ cwd: String) async throws {
        let script = #"""
        pwd -P >&2
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}}'
        IFS= read -r notification
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"resources":[]}}'
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"prompts":[]}}'
        IFS= read -r request
        """#
        let file = TestSandbox.tempDirectory("mcp-home-cwd").appending(path: "server.sh")
        try script.write(to: file, atomically: true, encoding: .utf8)
        let s = server(fields: ["command": "/bin/sh", "args": [file.path], "cwd": cwd])
        let env = ["PATH": "/usr/bin:/bin", "HOME": FS.home.path]
        #expect(MCPDiagnosis.inspect(s, environment: env).permitsCheck)
        let result = await MCPBench.run(s, timeout: 2, environment: env)
        #expect(result.ok, "\(result.error ?? "No failure detail")")
        let physicalHome = try #require(GitLocator.real(FS.home.path))
        #expect(result.stderrTail.trimmingCharacters(in: .whitespacesAndNewlines) == physicalHome)
    }

    @Test(arguments: ["./bin/fixture", "bin/fixture", "fixture", ".${/}bin${/}fixture", "bin${/}fixture"])
    func relativeExecutablesUseTheServersWorkingDirectory(_ command: String) async throws {
        let root = TestSandbox.tempDirectory("mcp-relative-command")
        let executable = root.appending(path: "bin/fixture")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}}}}'
        IFS= read -r notification
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":3,"result":{"resources":[]}}'
        IFS= read -r request
        printf '%s\n' '{"jsonrpc":"2.0","id":4,"result":{"prompts":[]}}'
        IFS= read -r request
        """#
        try (script + "\n").write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let env = ["PATH": "bin:/usr/bin:/bin"]
        let s = server(fields: ["command": command, "cwd": root.path, "env": env])
        #expect(s.commandFound)
        #expect(s.resolvedCommand == executable.path)
        #expect(MCPDiagnosis.inspect(s, environment: env).permitsCheck)
        // This verifies cwd/PATH resolution. Under the full fixture suite Foundation can schedule a
        // pipe callback after a one-second deadline, which is unrelated to the behavior being checked.
        let result = await MCPBench.run(s, timeout: 3, environment: env)
        #expect(result.ok, "\(result.error ?? "No failure detail")")
        #expect(result.resolvedCommand == executable.path)
    }

    @Test func anExecutableDirectoryIsNotAServerCommand() {
        let root = TestSandbox.tempDirectory("mcp-command-directory")
        let s = server(fields: ["command": root.path])
        let diagnosis = MCPDiagnosis.inspect(s, environment: environment)
        #expect(diagnosis.stage == .executable)
        #expect(!diagnosis.permitsCheck)
    }

    @Test func separatorPlaceholdersResolveInPreflightEnvironmentAndWorkingDirectory() {
        let s = server(fields: ["command": "true", "cwd": "/usr${/}bin",
                                "env": ["PATH": "/usr${/}bin"]], agent: .cursor)
        let diagnosis = MCPDiagnosis.inspect(s, environment: environment)
        #expect(diagnosis.permitsCheck)
        #expect(MCPBench.workingDirectory(s, environment: environment) == "/usr/bin")
        #expect(MCPBench.expand("folder${/}file", env: [:], agent: .cursor) == "folder/file")
        #expect(MCPBench.expand("${VALUE}", env: ["VALUE": "literal${/}value"], agent: .cursor) == "literal${/}value")
    }

    @Test func missingVariableAndFallbackAreDistinct() {
        let missing = server(fields: ["command": "/usr/bin/true", "env": ["ACCESS": "${HERDWAY_TEST_UNSET_TOKEN}"]])
        let d = MCPDiagnosis.inspect(missing, environment: environment)
        #expect(d.stage == .environment)
        #expect(d.detail.contains("HERDWAY_TEST_UNSET_TOKEN"))
        #expect(d.action == .openConfiguration)
        let fallback = server(fields: ["command": "/usr/bin/true", "env": ["ACCESS": "${HERDWAY_TEST_UNSET_TOKEN:-public}"]])
        #expect(MCPDiagnosis.inspect(fallback, environment: environment).permitsCheck)
        var configured = server(fields: ["command": "/usr/bin/true", "args": ["${ACCESS}"]])
        configured.env = ["ACCESS": "configured-value"]
        #expect(MCPDiagnosis.inspect(configured, environment: environment).permitsCheck)
    }

    @Test func pendingApprovalNeverStartsACommand() async {
        var s = server(agent: .claude)
        s.enabled = false
        s.enabledReason = MCPScanner.pendingApprovalReason
        let d = MCPDiagnosis.inspect(s, environment: environment)
        #expect(d.stage == .policy)
        #expect(d.action == .nativeManagement)
        #expect(!d.permitsCheck)
        let result = await MCPBench.run(s, timeout: 0.1, environment: environment)
        #expect(result.failedStage == .policy)
        #expect(result.resolvedCommand == nil)
    }

    @Test(arguments: [401, 403])
    func rejectedHTTPRequestsRouteToNativeManagementWithoutProvingMissingCredential(_ status: Int) async {
        let (s, tag) = remote("/\(status)")
        let r = await MCPBench.run(s, timeout: 1, environment: environment)
        #expect(!r.ok)
        #expect(r.httpStatusCode == status)
        #expect(r.failedStage == .initialize)
        #expect(r.isBenchLimit)
        let d = MCPDiagnosis.inspect(s, result: r, environment: environment)
        #expect(d.action == .nativeManagement)
        #expect(d.detail.contains("does not prove a credential is missing"))
        #expect(DiagnosisEndpoint.requests(tag) == ["initialize"])
    }

    @Test func timeoutIdentifiesInitializeAndOffersRetry() async {
        let (s, _) = remote("/timeout")
        let started = Date()
        let r = await MCPBench.run(s, timeout: 0.1, environment: environment)
        #expect(Date().timeIntervalSince(started) < 3)
        #expect(r.failedStage == .initialize)
        let d = MCPDiagnosis.inspect(s, result: r, environment: environment)
        #expect(d.stage == .initialize)
        #expect(d.action == .retry)
        #expect(d.evidence?.contains("timed out") == true)
    }

    @Test func initializeFailureRetainsStageAndMasksReturnedSecrets() async {
        let (s, tag) = remote("/initialize-failure")
        let r = await MCPBench.run(s, timeout: 1, environment: environment)
        #expect(!r.ok)
        #expect(r.failedStage == .initialize)
        #expect(r.error?.contains("returned-credential") == false)
        #expect(r.error?.contains("returned-password") == false)
        let d = MCPDiagnosis.inspect(s, result: r, environment: environment)
        #expect(d.action == .retry)
        #expect(DiagnosisEndpoint.requests(tag) == ["initialize"])
    }

    @Test func successfulEmptyListIsAHandshakeWithNoBusinessCalls() async {
        let (s, tag) = remote("/empty")
        let r = await MCPBench.run(s, timeout: 1, environment: environment)
        #expect(r.ok)
        #expect(r.toolCount == 0)
        let d = MCPDiagnosis.inspect(s, result: r, environment: environment)
        #expect(d.passed)
        #expect(d.title.contains("no tools returned"))
        #expect(d.action == .nativeManagement)
        #expect(DiagnosisEndpoint.requests(tag) == ["initialize", "notifications/initialized", "tools/list", "resources/list", "prompts/list"])
    }

    @Test func allToolsDeniedSeparatesPolicyFromReturnedList() async {
        var (s, _) = remote("/tools")
        s.toolDenyList = ["fixture_tool"]
        let r = await MCPBench.run(s, timeout: 1, environment: environment)
        #expect(r.ok)
        #expect(r.toolCount == 1)
        let d = MCPDiagnosis.inspect(s, result: r, environment: environment)
        #expect(d.stage == .tools)
        #expect(d.action == .reviewToolPolicy)
        #expect(!d.passed)
        #expect(d.detail.contains("returned 1 tools"))
    }

    @Test func staleSuccessNeverProvidesACurrentSuccessBadge() async {
        let (s, _) = remote("/empty")
        var r = await MCPBench.run(s, timeout: 1, environment: environment)
        r.date = Date().addingTimeInterval(-MCPBench.freshnessInterval - 1)
        let d = MCPDiagnosis.inspect(s, result: r, environment: environment)
        #expect(!d.passed)
        #expect(d.action == .check)
        #expect(d.title.contains("stale"))
        #expect(CapabilityResolver.benchResult(r, for: s, requiresFingerprint: true) == nil)
    }

    @Test func policyAndReferencedEnvironmentInvalidateFreshnessWithoutPersistingValues() {
        var s = server(fields: ["command": "/usr/bin/true", "env": ["ACCESS": "${TOKEN}"]])
        let a = MCPBench.configFingerprint(s, environment: environment.merging(["TOKEN": "secret-one"]) { _, v in v })
        let b = MCPBench.configFingerprint(s, environment: environment.merging(["TOKEN": "secret-two"]) { _, v in v })
        #expect(a != b)
        #expect(!a.contains("secret"))
        #expect(a.count == 16)
        s.toolDenyList = ["fixture_tool"]
        #expect(b != MCPBench.configFingerprint(s, environment: environment.merging(["TOKEN": "secret-two"]) { _, v in v }))
        let before = LoginEnvironment.shared.shellSpawnCount
        _ = MCPBench.configFingerprint(s)
        _ = MCPDiagnosis.inspect(s)
        #expect(LoginEnvironment.shared.shellSpawnCount == before)
    }

    @Test func resolvedWorkingDirectoryAndApplicablePolicyBindTheCheckWithoutChangingOwnership() throws {
        let s = server()
        var inv = Inventory()
        inv.mcpServers = [s]
        inv.capabilityPolicies = []
        let user = try #require(CapabilityResolver.mcp(in: inv, agent: .codex, project: nil).first)
        let project = try #require(CapabilityResolver.mcp(in: inv, agent: .codex, project: "/fixture/project").first)
        #expect(project.server.id == s.id)
        #expect(project.server.scope == .user)
        #expect(project.server.projectPath == nil)
        #expect(project.server.cwd == "/fixture/project")
        #expect(MCPBench.configFingerprint(user.server) != MCPBench.configFingerprint(project.server))
        inv.capabilityPolicies = [CapabilityPolicy(agent: .codex, projectPath: "/fixture/project", sourceFile: "/fixture/project/.codex/config.toml", trusted: true, contentHash: "policy-v2")]
        let changedPolicy = try #require(CapabilityResolver.mcp(in: inv, agent: .codex, project: "/fixture/project").first)
        #expect(MCPBench.configFingerprint(project.server) != MCPBench.configFingerprint(changedPolicy.server))
    }

    @Test func onlyRelevantMCPPolicyEvidenceInvalidatesFreshness() {
        var s = server()
        s.pluginId = "parent@local"
        let resolved = ResolvedMCP(server: s, workingDirectory: nil, state: s.configurationState)
        var policy = CapabilityPolicy(agent: .codex, sourceFile: "/fixture/config.toml",
            rules: [.init(key: "skills.config", selector: "unrelated-skill", value: "false")], contentHash: "v1",
            pluginSwitches: ["parent@local": true, "unrelated@local": false])
        func fingerprint(_ resolution: ResolvedMCP, _ policy: CapabilityPolicy) -> String {
            MCPBench.configFingerprint(MCPDiagnosis.checkServer(for: resolution, policies: [policy]), environment: environment)
        }
        let initial = fingerprint(resolved, policy)
        policy.rules[0].value = "true"
        policy.contentHash = "unrelated-settings-edit"
        policy.pluginSwitches["unrelated@local"] = true
        #expect(fingerprint(resolved, policy) == initial)
        policy.pluginSwitches["parent@local"] = false
        #expect(fingerprint(resolved, policy) != initial)
        policy.pluginSwitches["parent@local"] = true
        var disabled = resolved
        disabled.state.availability = .disabled
        #expect(fingerprint(disabled, policy) != initial)
        var filtered = resolved
        filtered.server.toolDenyList = ["fixture_tool"]
        #expect(fingerprint(filtered, policy) != initial)
        policy.trusted = false
        #expect(fingerprint(resolved, policy) != initial)
        policy.trusted = true
        policy.issue = "The MCP configuration could not be read."
        #expect(fingerprint(resolved, policy) != initial)
    }

    @Test func overriddenDefinitionRoutesToTheApplicableRecordWithoutLaunching() {
        let s = server()
        let state = CapabilityState(availability: .overridden, reason: "A project source applies.")
        let resolved = ResolvedMCP(server: s, workingDirectory: "/fixture/project", state: state, overridingID: "project-record")
        let d = MCPDiagnosis.inspect(s, resolution: resolved, environment: environment)
        #expect(d.stage == .configuration)
        #expect(d.action == .applicableDefinition("project-record"))
        #expect(!d.permitsCheck)
    }

    @Test func automaticUserChecksKeepUserWorkingDirectoryAndRelativeCwdUsesSelectedProject() throws {
        var inv = Inventory()
        let s = server()
        inv.mcpServers = [s]
        inv.capabilityPolicies = [CapabilityPolicy(agent: .codex, projectPath: "/fixture/project", sourceFile: "/fixture/project/config")]
        let automatic = try #require(CapabilityResolver.benchCandidates(in: inv).first)
        #expect(automatic.id == s.id)
        #expect(automatic.cwd == nil)
        #expect(automatic.benchWorkingDirectory == nil)
        var relative = s
        relative.cwd = "subdirectory"
        let target = MCPDiagnosis.checkServer(for: ResolvedMCP(server: relative, workingDirectory: "/fixture/project", state: relative.configurationState))
        #expect(MCPBench.workingDirectory(target, environment: environment) == "/fixture/project/subdirectory")
        #expect(MCPBench.placeholders(target)["workspaceFolder"] == "/fixture/project")
    }

    @Test func automaticTargetsExcludeAUserDeclarationOverriddenInEveryKnownProject() throws {
        let user = server(agent: .cursor)
        var first = user
        first.scope = .project
        first.projectPath = "/fixture/first"
        first.sourceFile = "/fixture/first/.cursor/mcp.json"
        var second = first
        second.projectPath = "/fixture/second"
        second.sourceFile = "/fixture/second/.cursor/mcp.json"
        var inv = Inventory()
        inv.mcpServers = [user, first, second]
        inv.capabilityPolicies = []
        #expect(Set(CapabilityResolver.benchCandidates(in: inv).map(\.id)) == [first.id, second.id])
        let selected = CapabilityResolver.mcp(in: inv, agent: .cursor, project: "/fixture/first")
        #expect(selected.first { $0.id == user.id }?.state.availability == .overridden)
        #expect(selected.first { $0.id == first.id }?.state.isAvailable == true)
        #expect(selected.first { $0.id == first.id }?.server.cwd == "/fixture/first")
        let userContext = try #require(CapabilityResolver.mcp(in: inv, agent: .cursor, project: nil).first)
        #expect(userContext.state.isAvailable)
        #expect(userContext.server.cwd == nil)
    }

    @Test func aggregateEvidenceReusesOnlyTheMatchingCurrentContext() async throws {
        let (s, _) = remote("/empty")
        var inv = Inventory()
        inv.mcpServers = [s]
        inv.capabilityPolicies = [CapabilityPolicy(agent: .codex, projectPath: "/fixture/project", sourceFile: "/fixture/project/config", contentHash: "v1")]
        let target = try #require(CapabilityResolver.mcp(in: inv, agent: .codex, project: "/fixture/project").first)
        let r = await MCPBench.run(target.server, timeout: 1, environment: environment)
        #expect(r.ok)
        let evidence = CapabilityResolver.currentBenchEvidence(in: inv, bench: [s.id: r])
        #expect(evidence[s.id]?.resolution.workingDirectory == "/fixture/project")
        #expect(evidence[s.id]?.result.ok == true)
        inv.capabilityPolicies?[0].contentHash = "changed-policy"
        #expect(CapabilityResolver.currentBenchEvidence(in: inv, bench: [s.id: r])[s.id]?.result.ok == true)
        inv.capabilityPolicies?[0].trusted = false
        #expect(CapabilityResolver.currentBenchEvidence(in: inv, bench: [s.id: r]).isEmpty)
    }

    @Test func diagnosticsMaskAllCredentialSurfacesBeforePersistenceOrCopy() {
        var s = server(fields: ["command": "/usr/bin/true", "args": ["--token", "argument-secret"]])
        s.env = ["VALUE": "environment-secret"]
        s.headers = ["Authorization": "Bearer header-secret"]
        let input = "argument-secret environment-secret Bearer header-secret https://user:pass@example.invalid/path?token=url-secret&other=private#secret\nAuthorization: Bearer returned-secret\nTOKEN=arbitrary-secret"
        let masked = MCPDiagnosticRedactor.redact(input, server: s, environment: environment)
        for secret in ["argument-secret", "environment-secret", "header-secret", "user:", ":pass", "url-secret", "private", "#secret", "returned-secret", "arbitrary-secret"] {
            #expect(!masked.contains(secret))
        }
        #expect(masked.contains("redacted"))
        #expect(!MCPDiagnosticRedactor.command(s).contains("argument-secret"))
        #expect(MCPDiagnosticRedactor.redact(String(repeating: "x", count: 10_000), server: s).count == 2400)
    }

    @Test func structuredErrorsAndBareAuthorizationCredentialsAreRedacted() {
        var s = server()
        s.headers = ["Authorization": "Bearer configured-header-secret"]
        let input = #"{"api_key":"structured secret with spaces","client_secret":"escaped\"credential","password":"private-password","status":429} rejected configured-header-secret HTTPS://example.invalid/mcp?token=private-query"#
        let masked = MCPDiagnosticRedactor.redact(input, server: s, environment: environment)
        for secret in ["structured secret", "escaped", "credential", "private-password", "configured-header-secret", "private-query"] {
            #expect(!masked.contains(secret), "Leaked \(secret) in \(masked)")
        }
        #expect(masked.contains(#""status":429"#))
    }

    @Test func bareEndpointCredentialsAreRedactedInDecodedAndEncodedForms() {
        let s = server(fields: ["type": "http", "url":
            "https://fixture-user:p%40ss-word@example.invalid/mcp?api_key=private%20query&token=${ENDPOINT_VALUE}&version=1&mode=failed"])
        let input = "Request failed: p@ss-word p%40ss-word private query private%20query endpoint-secret; status 401"
        let masked = MCPDiagnosticRedactor.redact(input, server: s, environment: ["ENDPOINT_VALUE": "endpoint-secret"])
        for secret in ["p@ss-word", "p%40ss-word", "private query", "private%20query", "endpoint-secret"] {
            #expect(!masked.contains(secret), "Leaked \(secret) in \(masked)")
        }
        #expect(masked.contains("status 401"))
        #expect(masked.contains("Request failed"))
    }

    @Test func cancellationStopsOnlyHerdwaysOwnFixtureProcess() async throws {
        let root = TestSandbox.tempDirectory("mcp-diagnosis-cancel")
        let pidFile = root.appending(path: "fixture.pid")
        let script = root.appending(path: "fixture.sh")
        try "echo $$ > \(Shell.quote(pidFile.path))\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        let s = server(fields: ["command": "/bin/sh", "args": [script.path]])
        let task = Task { await MCPBench.run(s, timeout: 30, environment: environment) }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: pidFile.path), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(pidText))
        #expect(kill(pid, 0) == 0)
        task.cancel()
        let result = await task.value
        #expect(!result.ok)
        let stoppedDeadline = Date().addingTimeInterval(3)
        while kill(pid, 0) == 0, Date() < stoppedDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(kill(pid, 0) != 0)
    }

    @Test func stdioStderrTerminationErrorsAndDoctorEvidenceRedactSecretsAcrossTruncationBoundaries() async throws {
        let root = TestSandbox.tempDirectory("mcp-boundary-redact")
        let secret = "super_secret_boundary_token_9876543210"
        let s = server(fields: ["command": "/bin/sh", "args": ["-c", "exit 1"]])

        // Secret straddling a 2,000-char stderr tail cutoff and a 400-char Doctor evidence cutoff.
        let across2000 = "Authorization: Bearer \(secret) " + String(repeating: "a", count: 1_990)
        let tail2000 = MCPDiagnosticRedactor.redactTail(across2000, maxLength: 2000, server: s, environment: environment)
        #expect(!tail2000.contains(secret))
        #expect(!tail2000.contains("boundary_token_9876543210"))

        let across400 = "Authorization: Bearer \(secret) " + String(repeating: "b", count: 390)
        var inv = Inventory()
        inv.mcpServers = [s]
        let resolved = try #require(CapabilityResolver.mcp(in: inv, agent: s.agent, project: s.projectPath).first)
        let failedBench = MCPBenchResult(
            serverId: s.id, date: Date(), ok: false, error: "failed",
            initializeMs: 0, toolsListMs: 0, totalMs: 10, toolCount: 0, resourceCount: 0, promptCount: 0,
            schemaBytes: 0, schemaTokensEstimate: 0, tools: [], stderrTail: across400,
            resolvedCommand: s.resolvedCommand, configFingerprint: MCPBench.configFingerprint(resolved.server),
            failedStage: .initialize
        )
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:],
                                                     bench: [s.id: failedBench], disk: DiskReport(), environment: environment)
        let finding = try #require(findings.first { $0.id == "mcp.bench.fail.\(s.id)" })
        #expect(finding.evidence.allSatisfy { !$0.contains(secret) && !$0.contains("boundary_token_9876543210") })

        // Real stdio process exiting non-zero with a secret straddling the 300-char exit error cutoff.
        let exitSecret = "super_secret_exit_token_1234567890"
        let pad300 = String(repeating: "z", count: 290)
        let script = root.appending(path: "leak.sh")
        try "#!/bin/sh\nprintf 'Authorization: Bearer \(exitSecret) \(pad300)\\n' >&2\nexit 1\n"
            .write(to: script, atomically: true, encoding: .utf8)
        let stdio = server(fields: ["command": "/bin/sh", "args": [script.path]])
        let result = await MCPBench.run(stdio, timeout: 5, environment: environment)
        #expect(!result.ok)
        #expect(!result.stderrTail.contains(exitSecret))
        #expect(!result.stderrTail.contains("exit_token_1234567890"))
        #expect(!(result.error ?? "").contains(exitSecret))
        #expect(!(result.error ?? "").contains("exit_token_1234567890"))
    }
}
