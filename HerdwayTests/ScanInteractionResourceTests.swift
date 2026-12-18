import Foundation
import Combine
import Testing
@testable import Herdway

/// Opt-in Release measurement; all records are synthetic and no scanner or MCP server is started.
@Suite(.sandboxedWrites, .serialized, .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_SCAN_RESOURCE_PROBE"] == "1"))
struct ScanInteractionResourceTests {
    static func index(count: Int) -> SessionIndex {
        var index = SessionIndex()
        let now = Date()
        index.indexedAt = now
        index.sessions = (0..<count).map { i in
            SessionRecord(agent: .claude, sessionId: "fixture-\(i)", projectPath: "/fixture/project-\(i % 40)",
                          title: "A conversation \(i)", firstPrompt: "Review this change",
                          startedAt: now.addingTimeInterval(-Double(i % 80) * 86400), endedAt: now,
                          models: ["fixture"], usage: TokenUsage(input: 100), costEstimate: nil, turns: 1,
                          userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                          agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                          lastContextTokens: nil, contextWindow: nil, transcriptPath: "/fixture/\(i).jsonl",
                          transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        }
        return index
    }

    @MainActor @Test func commandSchedulingDuringSessionPublication() async throws {
        let model = AppModel()
        let index = Self.index(count: 12_000)
        let started = ContinuousClock.now
        let command = Task { @MainActor in
            model.navigate(to: .agents)
            model.showQuickNavigation = true
            return Self.seconds(started.duration(to: .now))
        }
#if HERDWAY_SCAN_BASELINE
        model.sessions = index
        model.rebuildCoverage()
#else
        #expect(await model.publishSessionIndex(index))
#endif
        let publication = Self.seconds(started.duration(to: .now))
        let commandDelay = await command.value
        #expect(model.sessions.sessions.count == 12_000)
        #expect(model.tally(for: .claude).records == 12_000)
        #expect(model.sectionRequest == .agents && model.showQuickNavigation)
        var notifications = 0
        let subscription = model.objectWillChange.sink { notifications += 1 }
        for i in 0..<200 {
            model.phases[.sessions] = .init(state: .running, detail: "Indexing (\(i)/200)…")
            model.refreshStatus = "Indexing (\(i)/200)…"
        }
        withExtendedLifetime(subscription) {}
        let result: [String: Double] = ["records": 12_000, "commandDelaySeconds": commandDelay,
                                        "publicationSeconds": publication, "workspaceProgressNotifications": Double(notifications)]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        print("SCAN_INTERACTION \(String(decoding: data, as: UTF8.self))")
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
