import Foundation
import MemoPierKit

struct MemoryDeliveryDiagnostic: Sendable {
    var project: String
    var path: String
    var status: MemoryDeliveryStatus
}
extension ProjectMemoryClient {
    func deliveryDiagnostics(records: [SessionRecord]) throws -> [MemoryDeliveryDiagnostic] {
        let projects = try recoveryProjects().filter(\.enabled)
        guard !projects.isEmpty else { return [] }
        let scopes = try sessionScopes(records: records, paths: projects.map(\.root))
        let engine = manager()
        // Read global connection receipts once across all projects instead of 3x per project,
        // and avoid `snapshot(path:)`'s full `usage`/`reviewQueue`/`agentStatuses` DB reads.
        var appliedAt: [AgentHost: Double] = [:]
        for agent in AgentHost.allCases {
            appliedAt[agent] = try engine.connectionAppliedAt(agent) ?? 0
        }
        var result: [MemoryDeliveryDiagnostic] = []
        for project in projects {
            // Background inspection must not reopen a store whose folder probe is
            // still pending. The admitted inspection still validates its own identity.
            guard scopes[project.root]?.readable == true else { continue }
            let inspected = try engine.inspect(project.id)["projects"]?.array?.first
            guard inspected?["enabled"]?.bool == true,
                  inspected?["binding_status"]?.string == "valid" else { continue }
            let deliverySince = Dictionary(uniqueKeysWithValues: AgentHost.allCases.map { agent in
                (agent.herdwayAgent.rawValue, max(project.enabledAt ?? 0, appliedAt[agent] ?? 0))
            })
            let all = records.filter { scopes[$0.projectPath]?.projectID == project.id }
            let selected = all.filter { ($0.startedAt?.timeIntervalSince1970 ?? 0) >= (deliverySince[$0.agent.rawValue] ?? 0) }
            for status in MemoryDeliveryStatus.build(selected, since: .distantPast, surfaces: Array(Set(all.compactMap(\.hostSurface)))) where status.state == .missing {
                result.append(.init(project: URL(fileURLWithPath: project.root).lastPathComponent, path: project.root, status: status))
            }
        }
        return result
    }
}
