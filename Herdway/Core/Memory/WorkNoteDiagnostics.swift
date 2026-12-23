import Foundation
import MemoPierKit

enum WorkNoteDiagnostics {
    static func shouldWarn(project: ManagedProject, usage: MemoryJSON, sessions: [SessionRecord], labels: MemoryLabels = MemoryLabels(), now: Date = Date()) -> Bool {
        guard project.enabled, project.workNotes == true, let since = project.workNotesChangedAt,
              now.timeIntervalSince1970 - since >= 86400,
              (usage["work_notes"]?["last_written"]?.number ?? 0) < since else { return false }
        return sessions.filter { WorkNoteRunner.eligible($0, labels: labels)
            && ($0.endedAt?.timeIntervalSince1970 ?? 0) >= max(since, project.workNotesClearedAt ?? 0)
            && ($0.endedAt ?? .distantFuture) <= now.addingTimeInterval(60) }.count >= 3
    }
    static func missingTool(events: [MemoryJSON], sessions: [SessionRecord], labels: MemoryLabels = MemoryLabels()) -> Set<MemoryHostSurface> {
        let groups = Dictionary(grouping: sessions.filter { MemoryPickups.ordinary($0, labels: labels) }, by: { $0.hostSurface ?? .unknown })
        var missing = Set<MemoryHostSurface>()
        for (surface, group) in groups {
            guard let session = group.max(by: { $0.startedAt! < $1.startedAt! }), session.memoryDelivery?.toolsListed == true else { continue }
            guard let host = AgentHost(rawValue: session.agent.memoryActor) else { continue }
            let opens = events.filter { $0["operation"] == .string("session.open") && $0["actor"] == .string(host.rawValue)
                && host.recognizes(client: $0["detail"]?["client"]?.string)
                && $0["detail"]?["client"]?.string?.lowercased() != "codex_exec"
                && ($0["timestamp"]?.number ?? 0) >= session.startedAt!.timeIntervalSince1970 - 5
                && ($0["timestamp"]?.number ?? 0) <= session.startedAt!.timeIntervalSince1970 + 120 }
                .sorted { abs(($0["timestamp"]?.number ?? 0) - session.startedAt!.timeIntervalSince1970) < abs(($1["timestamp"]?.number ?? 0) - session.startedAt!.timeIntervalSince1970) }
            // The audit has no host session id. Multiple plausible opens cannot
            // safely be attributed to this ordinary session.
            if opens.count == 1, opens.first?["detail"]?["pickup_tool"] == .bool(false) { missing.insert(surface) }
        }
        return missing
    }
}

struct WorkNoteDiagnostic: Sendable { var project: String; var path: String }
extension ProjectMemoryClient {
    func workNoteDiagnostics(records: [SessionRecord], now: Date = Date()) async throws -> [WorkNoteDiagnostic] {
        guard try workNotesEnabled() else { return [] }
        let failures = await WorkNoteRunner.shared.failedRoots().map { WorkNoteDiagnostic(project: URL(fileURLWithPath: $0).lastPathComponent, path: $0) }
        let status = (try? globalWorkNotesStatus()) ?? .object([:])
        guard let since = status["changed_at"]?.number, now.timeIntervalSince1970 - since >= 86400 else { return failures }
        let labels = try await MemoryLabelsStore.shared.load()
        let eligible = records.filter { WorkNoteRunner.eligible($0, labels: labels) }
        let targets = try workNoteTargets(paths: eligible.map(\.projectPath))
        var results: [WorkNoteDiagnostic] = []
        let groups = Dictionary(grouping: eligible, by: { targets[$0.projectPath]?.id ?? "" })
        for (key, sessions) in groups where !key.isEmpty {
            guard let target = sessions.first.flatMap({ targets[$0.projectPath] }),
                  let info = try? folderWorkNotes(path: target.root),
                  (info["last_written"]?.number ?? 0) < since else { continue }
            if sessions.filter({ ($0.endedAt?.timeIntervalSince1970 ?? 0) >= max(since, target.clearedAt)
                && ($0.endedAt ?? .distantFuture) <= now.addingTimeInterval(60) }).count >= 3 {
                results.append(.init(project: URL(fileURLWithPath: target.root).lastPathComponent, path: target.root))
            }
        }
        return results + failures.filter { failed in !results.contains { $0.path == failed.path } }
    }
    func pickupToolDiagnostics(path: String, records: [SessionRecord], labels: MemoryLabels) throws -> Set<MemoryHostSurface> {
        guard try workNotesEnabled() else { return [] }
        let since = records.compactMap(\.startedAt).min() ?? Date()
        return WorkNoteDiagnostics.missingTool(events: try activity(path: path, since: since.timeIntervalSince1970 - 5), sessions: records, labels: labels)
    }
}
