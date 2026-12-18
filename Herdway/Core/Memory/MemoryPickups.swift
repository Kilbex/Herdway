import Foundation
import MemoPierKit

/// One definition for the inspector, filters, reach and pilot report. Receiving
/// sessions are compared with the latest earlier ordinary session of the other host.
extension AgentHost {
    var herdwayAgent: AgentKind {
        switch self {
        case .claudeCode: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

extension AgentKind {
    var memoryActor: String { self == .claude ? "claude-code" : rawValue }
}

enum MemoryPickups {
    static func ordinary(_ record: SessionRecord, labels: MemoryLabels = MemoryLabels()) -> Bool {
        [.codex, .claude, .antigravity].contains(record.agent) && (record.agent != .antigravity || record.associatedProjectPath != nil) && !record.isSubagent && !record.isChild
            && record.hostSurface?.ordinary == true && !labels.excluded.contains(record.id)
            && record.startedAt != nil && !record.projectPath.isEmpty
    }
    static func sources(_ records: [SessionRecord], scopes: [String: SessionMemoryScope] = [:], labels: MemoryLabels = MemoryLabels()) -> [String: SessionRecord] {
        let groups = Dictionary(grouping: records.filter { ordinary($0, labels: labels) }, by: { scopes[$0.projectPath]?.groupKey ?? $0.projectPath })
        var result: [String: SessionRecord] = [:]
        for group in groups.values {
            let batches = Dictionary(grouping: group, by: { $0.startedAt! })
            var previous: [AgentKind: SessionRecord] = [:]
            for at in batches.keys.sorted() {
                let batch = batches[at]!.sorted { $0.id < $1.id }
                for record in batch {
                    let source = previous.values.filter { $0.agent != record.agent }.max {
                        ($0.startedAt!, $0.id) < ($1.startedAt!, $1.id)
                    }
                    if let source, let started = source.startedAt, at.timeIntervalSince(started) <= 86400 { result[record.id] = source }
                }
                for record in batch { previous[record.agent] = record }
            }
        }
        return result
    }
    static func continuityCounts(_ records: [SessionRecord], scopes: [String: SessionMemoryScope], labels: MemoryLabels, since: Date) -> MemoryJSON {
        let groups = Dictionary(grouping: records.filter { ordinary($0, labels: labels) }, by: { scopes[$0.projectPath]?.groupKey ?? $0.projectPath })
        var eligible = 0, called = 0
        for group in groups.values {
            let ordered = group.sorted { $0.startedAt! < $1.startedAt! }
            var ended: [Date] = []
            for record in ordered {
                let at = record.startedAt!
                if at >= since, ended.contains(where: { $0 < at && at.timeIntervalSince($0) <= 72 * 3600 }) {
                    eligible += 1
                    if (record.memoryCalls ?? []).contains(where: { $0.tool == "pickup" }) { called += 1 }
                }
                if let end = record.endedAt { ended.append(end) }
            }
        }
        return .object(["eligible_sessions": .number(Double(eligible)), "called_pickup": .number(Double(called))])
    }
    static func openingCounts(_ records: [SessionRecord], scopes: [String: SessionMemoryScope], labels: MemoryLabels, since: Date) -> MemoryJSON {
        let eligible = records.filter { ordinary($0, labels: labels) }
        let sources = sources(eligible, scopes: scopes, labels: labels)
        let grouped = Dictionary(grouping: eligible, by: { scopes[$0.projectPath]?.groupKey ?? $0.projectPath })
        var lengths: [String: [Int]] = [:], unknown: [String: Int] = [:]
        for group in grouped.values {
            let ordered = group.sorted { $0.startedAt! < $1.startedAt! }
            var same: [AgentKind: Date] = [:]
            for record in ordered {
                let at = record.startedAt!
                let category = sources[record.id] != nil ? "pickup" : same[record.agent].map { at > $0 && at.timeIntervalSince($0) <= 86400 } == true ? "same_agent" : "rest"
                if at >= since {
                    if let count = record.firstPromptCharacters { lengths[category, default: []].append(count) }
                    else { unknown[category, default: 0] += 1 }
                    if category == "pickup" {
                        let read = (record.memoryCalls ?? []).contains { $0.tool == "pickup" && ["found", "stale"].contains($0.outcome) }
                        let key = read ? "pickup_with_note" : "pickup_without_note"
                        if let count = record.firstPromptCharacters { lengths[key, default: []].append(count) }
                        else { unknown[key, default: 0] += 1 }
                    }
                }
                same[record.agent] = at
            }
        }
        return .object(Dictionary(uniqueKeysWithValues: ["pickup", "same_agent", "rest", "pickup_with_note", "pickup_without_note"].map { key in
            let values = (lengths[key] ?? []).sorted()
            let median: MemoryJSON = values.isEmpty ? .null : .number((Double(values[(values.count - 1) / 2]) + Double(values[values.count / 2])) / 2)
            return (key, .object(["measured": .number(Double(values.count)), "unknown": .number(Double(unknown[key] ?? 0)), "median_characters": median]))
        }))
    }
}
