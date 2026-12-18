import Foundation
import SwiftUI
import Testing
@testable import Herdway

/// Capture only the first request and stop the exchange. Both clients use URLSession and must
/// enforce the decision before even their initial POST (HTTP) or GET (legacy SSE) leaves.
private final class CheckEndpoint: URLProtocol, @unchecked Sendable {
    static let installed = URLProtocol.registerClass(CheckEndpoint.self)
    static let domain = ".mcp-policy.herdway-fixture.invalid"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var captured: [String: [URLRequest]] = [:]

    static func requests(_ host: String) -> [URLRequest] { lock.withLock { captured[host] ?? [] } }
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.lowercased().hasSuffix(domain) == true
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let host = url.host?.lowercased() else { return }
        Self.lock.withLock { Self.captured[host, default: []].append(request) }
        let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.sandboxedWrites)
struct MCPCheckPolicyTests {
    private let project = "/fixture/project"
    private let login = ["FIXTURE_SECRET": "private-fixture-value", "SECOND": "second-value", "UNRELATED": "never-requested"]

    private func destination() -> String {
        _ = CheckEndpoint.installed
        return UUID().uuidString.lowercased() + CheckEndpoint.domain
    }

    private func record(_ fields: [String: Any], agent: AgentKind = .opencode, project: String? = nil) -> MCPServerRecord {
        MCPScanner.record(name: "fixture", fields: MCPFields(json: fields), agent: agent,
                          scope: project == nil ? .user : .project, projectPath: project, pluginId: nil,
                          sourceFile: (project ?? "/fixture/home") + "/config", enabled: true, enabledReason: nil)
    }

    @Test(arguments: ["http", "sse"], [AgentKind.opencode, .cursor])
    func projectCredentialsNeedAnExactSingleUseReview(transport: String, agent: AgentKind) async throws {
        let host = destination()
        let server = record(["type": transport, "url": "https://\(host)/mcp?sample=${env:SECOND}",
                             "env": ["ALIAS": "${FIXTURE_SECRET:-fallback}", "UNUSED": "$UNRELATED"],
                             "headers": ["Authorization": "Bearer $ALIAS"]], agent: agent, project: project)
        let denied = await MCPBench.run(server, timeout: 2, environment: login)
        #expect(denied.failedStage == .policy && denied.isBenchLimit)
        #expect(CheckEndpoint.requests(host).isEmpty)
        let review = try #require(MCPCheckApproval(server, environment: login))
        #expect(review.origin == "https://\(host):443")
        #expect(review.project == project)
        #expect(review.variables == ["FIXTURE_SECRET", "SECOND", "ALIAS"])
        #expect(review.headerNames == ["Authorization"])
        let inputs = MCPBench.launchEnvironment(server, over: login, allowedVariables: review.variables)
        #expect(inputs["UNRELATED"] == nil && inputs["UNUSED"] == nil)
        let checked = await MCPBench.run(server, timeout: 2, environment: login, approval: review)
        #expect(checked.httpStatusCode == 403)
        let request = try #require(CheckEndpoint.requests(host).first)
        #expect(request.httpMethod == (transport == "http" ? "POST" : "GET"))
        #expect(!request.httpShouldHandleCookies)
        #expect(request.url?.query == "sample=second-value")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer private-fixture-value")
        let replay = await MCPBench.run(server, timeout: 2, environment: login, approval: review)
        #expect(replay.failedStage == .policy)
        #expect(CheckEndpoint.requests(host).count == 1)
        for result in [denied, checked, replay] {
            let saved = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            #expect(!saved.contains("private-fixture-value") && !saved.contains("second-value"))
        }
    }

    @Test func aProjectCannotAddUnreviewedInputsOrOverrideTheDestination() async throws {
        let host = destination()
        let url = "https://\(host)/mcp"
        for key in ["Host", "hOsT", ":authority", "X-Header\nHost"] {
            let server = record(["url": url, "headers": [key: "invalid"]], project: project)
            #expect(MCPCheckApproval(server) == nil)
            #expect(MCPDiagnosis.inspect(server, environment: login).stage == .policy)
        }
        let server = record(["url": url, "headers": ["X-Data": "$SECOND"]], project: project)
        let invalid = ["SECOND": "one\r\ntwo"]
        let review = try #require(MCPCheckApproval(server, environment: invalid))
        let result = await MCPBench.run(server, timeout: 2, environment: invalid, approval: review)
        #expect(result.failedStage == .policy && CheckEndpoint.requests(host).isEmpty)

        let literal = ["SECOND": "${userHome}"]
        let single = try #require(MCPCheckApproval(server, environment: literal))
        #expect(single.variables == ["SECOND"])
        _ = await MCPBench.run(server, timeout: 2, environment: literal, approval: single)
        let request = try #require(CheckEndpoint.requests(host).first)
        #expect(request.value(forHTTPHeaderField: "X-Data") == "${userHome}")
    }

    @Test @MainActor func reviewShowsTheDestinationAndNamesWithoutTheirValues() async throws {
        let server = record(["url": "https://review.invalid/private-path?key=$SECOND",
                             "headers": ["X-Token": "${FIXTURE_SECRET}", "X-Custom": "literal-private-value"]], project: project)
        let request = try #require(MCPCheckApproval(server, environment: login))
        var approved = false
        let sheet = MCPCheckReviewSheet(request: request, busy: false) { approved = true }
        let (window, host) = RightClick.host(sheet, size: NSSize(width: 510, height: 420))
        defer { window.close() }
        for _ in 0..<100 where !AXTree.contains("Allow Once", in: host) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let words = AXTree.words(in: host).joined(separator: "\n")
        for name in ["https://review.invalid:443", "FIXTURE_SECRET", "SECOND", "X-Token", "X-Custom", project] {
            #expect(words.contains(name))
        }
        for value in ["private-path", "private-fixture-value", "second-value", "literal-private-value"] {
            #expect(!words.contains(value))
        }
        #expect(AXTree.press("Cancel", in: host))
        #expect(!approved)
    }

    @Test func aChangedDefinitionCannotUseAnEarlierReview() async throws {
        let host = destination(), other = destination()
        let server = record(["url": "https://\(host)/one", "headers": ["X-Token": "$FIXTURE_SECRET"]], project: project)
        for field in ["folder", "origin", "path", "headers", "alias", "trust", "source", "policy"] {
            let review = try #require(MCPCheckApproval(server, environment: login))
            var next = server
            switch field {
            case "folder": next.projectPath = "/different"
            case "origin": next.url = "https://\(other)/one"
            case "path": next.url = "https://\(host)/two"
            case "headers": next.headers["X-Token"] = "$SECOND"
            case "alias": next.env["FIXTURE_SECRET"] = "$SECOND"
            case "trust": next.projectFolderTrusted = true
            case "source": next.sourceFile += ".local"
            default: next.benchContextFingerprint = "new"
            }
            let rejected = await MCPBench.run(next, timeout: 2, environment: login, approval: review)
            #expect(rejected.failedStage == .policy, "\(field)")
        }
        #expect(CheckEndpoint.requests(host).isEmpty && CheckEndpoint.requests(other).isEmpty)
    }

    @Test(arguments: ["http", "sse"], [true, false])
    func effectiveOpenCodeRequestPinsAllInheritedCredentials(transport: String, sameOrigin: Bool) async throws {
        let host = destination(), original = sameOrigin ? host.uppercased() : destination()
        let personal = record(["url": "HTTPS://\(original):443/home", "env": ["AUTH": "$FIXTURE_SECRET"],
                               "headers": ["Authorization": "Bearer $AUTH", "X-Custom": "other-private-value"]])
        let local = record(["type": transport, "serverUrl": "https://\(host)/project",
                            "headers": ["X-Project": "project-value"]], project: project)
        var inv = Inventory()
        inv.mcpServers = [personal, local]
        inv.capabilityPolicies = []
        let effective = try #require(inv.mcp(context: .project(project)).first { $0.state.isAvailable }?.server)
        let aggregate = try #require(CapabilityResolver.benchCandidates(in: inv).first)
        for server in [effective, aggregate] {
            #expect(server.id == local.id)
            #expect(server.inheritedCredentialOrigin == (sameOrigin ? "https://\(host):443" : nil))
            #expect(server.envKeys == (sameOrigin ? ["AUTH"] : []))
            #expect(server.headerKeys == (sameOrigin ? ["Authorization", "X-Custom", "X-Project"] : ["X-Project"]))
            let denied = await MCPBench.run(server, timeout: 2, environment: login)
            #expect(denied.failedStage == .policy)
        }
        #expect(CheckEndpoint.requests(host).isEmpty)
        let approval = try #require(MCPCheckApproval(effective, environment: login))
        let checked = await MCPBench.run(effective, timeout: 2, environment: login, approval: approval)
        #expect(checked.httpStatusCode == 403)
        let request = try #require(CheckEndpoint.requests(host).first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == (sameOrigin ? "Bearer private-fixture-value" : nil))
        #expect(request.value(forHTTPHeaderField: "X-Custom") == (sameOrigin ? "other-private-value" : nil))
        #expect(request.value(forHTTPHeaderField: "X-Project") == "project-value")
    }

    @Test(arguments: [AgentKind.opencode, .codex])
    func inheritedCredentialsCannotFollowAnAmbiguousOrChangedService(agent: AgentKind) {
        let user = record(["url": "https://one.invalid/mcp", "env": ["AUTH": "$FIXTURE_SECRET"],
                           "headers": ["Authorization": "$AUTH"]], agent: agent)
        for url in ["http://one.invalid", "https://one.invalid:8443", "https://two.invalid",
                    "https://one.invalid@two.invalid", "https://${HOST}/mcp", "${URL}", "https://one.invalid:${PORT}",
                    "https://one.invalid%2f", "https://one.invalid:99999", "https://", "file:///path"] {
            let projectRecord = record(["httpUrl": url, "headers": ["X-Own": "local"]], agent: agent, project: project)
            let merged = CapabilityResolver.mergeMCP(lower: user, upper: projectRecord)
            #expect(merged.headers == ["X-Own": "local"], "\(url)")
            #expect(merged.env.isEmpty && merged.envKeys.isEmpty)
            #expect(merged.unresolvedEnvVars == projectRecord.unresolvedEnvVars)
            let back = CapabilityResolver.mergeMCP(lower: merged, upper: record(["url": user.url!], agent: agent, project: project))
            #expect(back.headers.isEmpty)
        }
        let partial = record(["timeout": 5], agent: agent, project: project)
        let same = CapabilityResolver.mergeMCP(lower: user, upper: partial)
        #expect(same.env == user.env && same.headers == user.headers)
        let overridden = CapabilityResolver.mergeMCP(lower: same, upper: record(["headers": ["authorization": "new"]], agent: agent, project: project))
        #expect(overridden.headers == ["authorization": "new"])
        let local = CapabilityResolver.mergeMCP(lower: user, upper: record(["command": "/bin/echo"], agent: agent, project: project))
        #expect(local.env.isEmpty && local.headers.isEmpty)
    }

    @Test func anEnvOnlyChangeCannotRetargetAnInheritedEndpoint() async {
        let host = destination()
        let user = record(["url": "https://${DEST}/mcp", "env": ["DEST": "original.invalid"],
                           "headers": ["Authorization": "$FIXTURE_SECRET"]])
        let local = record(["env": ["DEST": host]], project: project)
        let merged = CapabilityResolver.mergeMCP(lower: user, upper: local)
        #expect(merged.headers.isEmpty)
        #expect(MCPCheckApproval(merged, environment: login) == nil)
        #expect(MCPDiagnosis.inspect(merged, environment: login).stage == .policy)
        let result = await MCPBench.run(merged, timeout: 2, environment: login)
        #expect(result.failedStage == .policy && CheckEndpoint.requests(host).isEmpty)
    }

    @Test func anUnreviewedProjectProcessAndAChangedEnvironmentCannotLaunch() async throws {
        let folder = TestSandbox.tempDirectory("mcp-approval").path
        let local = record(["command": "/usr/bin/true"], agent: .claude, project: folder)
        let denied = await MCPBench.run(local, timeout: 1, environment: login)
        #expect(denied.failedStage == .policy && denied.resolvedCommand == nil)
        let review = try #require(MCPCheckApproval(local, environment: login))
        let changed = await MCPBench.run(local, timeout: 1, environment: [:], approval: review)
        #expect(changed.failedStage == .policy && changed.resolvedCommand == nil)
        var trusted = local
        trusted.projectFolderTrusted = true
        #expect(MCPBench.configFingerprint(trusted) != MCPBench.configFingerprint(local))
        var newSettings = trusted
        newSettings.agentEnvironment = ["OTHER": "changed"]
        #expect(MCPBench.configFingerprint(trusted) != MCPBench.configFingerprint(newSettings))
    }

    @Test func aTrustedProjectCommandUsesTheScannedFolderAndProgram() async throws {
        let folder = TestSandbox.tempDirectory("trusted-mcp-command")
        let program = folder.appending(path: "fixture")
        try FileManager.default.createSymbolicLink(atPath: program.path, withDestinationPath: "/usr/bin/true")
        let entry: [String: Any] = ["mcpServers": ["test": ["command": "${CLAUDE_PROJECT_DIR}/fixture"]]]
        let trusted = try #require(MCPScanner.claudeProjectServers(project: folder.path, entry: entry,
            stateFile: "/fixture/.claude.json", settings: [], trusted: true, mcpJson: nil).first)
        #expect(trusted.resolvedCommand == program.path)
        #expect(AppModel.benchIsDue(trusted, result: nil))
        let child = folder.appending(path: "child").path
        let inherited = MCPDiagnosis.checkServer(for: ResolvedMCP(server: trusted, workingDirectory: child,
                                                                  state: trusted.configurationState))
        #expect(inherited.requiresCheckApproval)
        #expect(!AppModel.benchIsDue(inherited, result: nil))

        let global = record(["command": "/usr/bin/true"], agent: .codex)
        var overlay = record(["env": ["MODE": "test"]], agent: .codex, project: folder.path)
        overlay.projectFolderTrusted = true
        let merged = CapabilityResolver.mergeMCP(lower: global, upper: overlay)
        #expect(merged.requiresCheckApproval)
        #expect(MCPCheckApproval(merged, environment: login) != nil)

        var manual = trusted
        manual.projectFolderTrusted = false
        let approval = try #require(MCPCheckApproval(manual, environment: login))
        try FileManager.default.removeItem(at: program)
        try FileManager.default.createSymbolicLink(atPath: program.path, withDestinationPath: "/usr/bin/false")
        let queued = await MCPBench.run(trusted, timeout: 1, environment: login)
        let individual = await MCPBench.run(manual, timeout: 1, environment: login, approval: approval)
        #expect(queued.failedStage == .policy && queued.resolvedCommand == nil)
        #expect(individual.failedStage == .policy && individual.resolvedCommand == nil)
    }

    @Test @MainActor func aPolicyRefusalDoesNotCreateEvidenceOrRepeatTheAutomaticCheck() async {
        let prefs = Preferences(defaults: TestDefaults.make("bench-refused"))
        prefs.autoBenchStdio = true
        prefs.firstLaunchDone = true
        let model = AppModel(preferences: prefs)
        let personal = record(["command": "/usr/bin/true"])
        model.inventory.mcpServers = [personal]
        var attempts = 0
        model.benchRunner = { current, _, _ in
            attempts += 1
            return MCPBenchResult(serverId: current.id, date: Date(), ok: false, error: "Review required",
                                  initializeMs: 0, toolsListMs: 0, totalMs: 0, toolCount: 0, resourceCount: 0,
                                  promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0, tools: [], stderrTail: "",
                                  failedStage: .policy)
        }
        await model.autoBenchIfNeeded()
        #expect(attempts == 1)
        #expect(model.benchResults[personal.id] == nil)
        #expect(!model.isBenching)
    }

    @Test func aPersonalRemoteStillUsesItsConfiguredLoginValues() async throws {
        let host = destination()
        let personal = record(["url": "https://\(host)/home", "headers": ["X-Key": "$FIXTURE_SECRET"]])
        let result = await MCPBench.run(personal, timeout: 2, environment: login)
        #expect(result.httpStatusCode == 403)
        let request = try #require(CheckEndpoint.requests(host).first)
        #expect(request.value(forHTTPHeaderField: "X-Key") == "private-fixture-value")
    }
}
