import Foundation
import Testing
@testable import Herdway

/// Opt-in comparison of the Doctor publication that can block the menu-bar panel. No real stores or MCP servers.
@MainActor @Suite(.sandboxedWrites, .serialized,
                 .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_MENU_RESPONSIVENESS_PROBE"] == "1"))
struct MenuBarResponsivenessResourceTests {
    @Test func publicationAndMCPResolutionWithManyProjectPolicies() async throws {
        let projects = 600
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": "/usr/bin/true"]),
                                       agent: .codex, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/fixture/config.toml", enabled: true, enabledReason: nil)
        var inventory = Inventory()
        inventory.mcpServers = [server]
        inventory.capabilityPolicies = [CapabilityPolicy(agent: .codex, sourceFile: "/fixture/config.toml")]
        inventory.capabilityRepositoryRoots = [:]
        for i in 0..<projects {
            let project = "/fixture/projects/p-\(i)"
            inventory.capabilityRepositoryRoots?[project] = project
            for agent in AgentKind.allCases {
                inventory.capabilityPolicies?.append(CapabilityPolicy(agent: agent, projectPath: project,
                                                                     sourceFile: project + "/\(agent.rawValue).json"))
            }
        }
        // A recent check of an older configuration must search all contexts before it can be refused.
        let now = Date()
        let bench = MCPBenchResult(serverId: server.id, date: now, ok: true, initializeMs: 1,
                                   toolsListMs: 0, totalMs: 1, toolCount: 0, resourceCount: 0,
                                   promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
                                   tools: [], stderrTail: "", configFingerprint: "outdated")
        let checks = [server.id: bench]
        let model = AppModel()
        model.inventory = inventory
        model.benchResults = checks

        let resolutionStart = ContinuousClock.now
        #expect(CapabilityResolver.currentBenchEvidence(in: inventory, bench: checks, now: now).isEmpty)
        let resolutionSeconds = Self.seconds(resolutionStart.duration(to: .now))

        var publicationSeconds: [Double] = []
        var schedulingSeconds: [Double] = []
        for _ in 0..<3 {
            let startPing = DispatchSemaphore(value: 0), requested = DispatchSemaphore(value: 0)
            let ping = Task.detached { () -> Double in
                Self.wait(startPing)
                let start = ContinuousClock.now
                requested.signal()
                await MainActor.run {}
                return Self.seconds(start.duration(to: .now))
            }
            startPing.signal()
            Self.wait(requested)
            let start = ContinuousClock.now
            await model.publish([])
            publicationSeconds.append(Self.seconds(start.duration(to: .now)))
            schedulingSeconds.append(await ping.value)
            #expect(model.findings.isEmpty)
        }
        let payload: [String: Any] = ["projects": projects, "policies": inventory.capabilityPolicies?.count ?? 0,
                                      "resolutionSeconds": resolutionSeconds,
                                      "publicationSeconds": publicationSeconds, "schedulingSeconds": schedulingSeconds]
        print("MENU_RESPONSIVENESS \(String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self))")
    }

    nonisolated private static func seconds(_ value: Duration) -> Double {
        Double(value.components.seconds) + Double(value.components.attoseconds) / 1e18
    }

    nonisolated private static func wait(_ semaphore: DispatchSemaphore) {
        semaphore.wait()
    }
}
