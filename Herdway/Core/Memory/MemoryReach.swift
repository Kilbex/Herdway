import Foundation
import MemoPierKit

struct MemoryReachRow: Identifiable, Sendable {
    var path: String
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }
    var exists: Bool
    var usable = true
    var sessions: Int
    var codex: Int
    var claude: Int
    var antigravity: Int = 0
    var switches: Int
    var switchesWithinDay: Int
    var project: ManagedProject?
    var members: [ManagedProject]
    var includedNames: [String]
    var folders: [ClaudeImportFolder]
    var store: String
    var pickups: Int { switches }
    var currentNotes: Int { folders.filter(\.current).reduce(0) { $0 + $1.entries } }
    var movedNotes: Int { folders.filter { !$0.current }.reduce(0) { $0 + $1.entries } }
    var state: String {
        if !exists { return "Folder not available" }
        if project?.enabled == true && !usable { return "Unavailable · recover memory" }
        if project?.enabled == true { return includedNames.isEmpty ? "On" : "Reads " + includedNames.joined(separator: ", ") }
        if !members.isEmpty { return "Contains " + members.map { URL(fileURLWithPath: $0.root).lastPathComponent }.joined(separator: ", ") + " — sessions started here get no memory" }
        return "Off"
    }
}
struct MemoryReach: Sendable {
    var days: Int
    var total: Int
    var reached: Int
    var toolsSeen: Int
    var everEnabled: Bool
    var rows: [MemoryReachRow]
    var pickups = 0
    var marked = 0
    var reexplained = 0
    static func ordinary(_ records: [SessionRecord], labels: MemoryLabels, since: Date) -> [SessionRecord] {
        records.filter { MemoryPickups.ordinary($0, labels: labels) && ($0.startedAt ?? .distantPast) >= since }
    }
    static func adjacentSwitchCounts(_ records: [SessionRecord]) -> (all: Int, withinDay: Int) {
        let ordered = records.sorted { ($0.startedAt ?? .distantPast, $0.id) < ($1.startedAt ?? .distantPast, $1.id) }
        var all = 0, withinDay = 0
        for (a, b) in zip(ordered, ordered.dropFirst()) where a.agent != b.agent {
            all += 1
            if let start = b.startedAt, let previous = a.startedAt, start.timeIntervalSince(previous) <= 86400 { withinDay += 1 }
        }
        return (all, withinDay)
    }
    static func adjacentSwitchesWithinDayBySurface(_ records: [SessionRecord]) -> [MemoryHostSurface: Int] {
        let ordered = records.sorted { ($0.startedAt ?? .distantPast, $0.id) < ($1.startedAt ?? .distantPast, $1.id) }
        var counts: [MemoryHostSurface: Int] = [:]
        for (a, b) in zip(ordered, ordered.dropFirst()) where a.agent != b.agent {
            if let start = b.startedAt, let previous = a.startedAt, start.timeIntervalSince(previous) <= 86400 {
                counts[b.hostSurface ?? .unknown, default: 0] += 1
            }
        }
        return counts
    }
}

extension ProjectMemoryClient {
    /// Called once per scan/window, entirely on the disk actor. Inspecting Off projects
    /// must not register them, initialize stores, or modify either host's configuration.
    func reach(records: [SessionRecord], days: Int, labels: MemoryLabels, now: Date = Date()) throws -> MemoryReach {
        let ordinary = MemoryReach.ordinary(records, labels: labels, since: now.addingTimeInterval(-Double(days) * 86400))
        let projects = try recoveryProjects()
        let scopes = try sessionScopes(records: ordinary, paths: projects.map(\.root))
        let pickupSources = MemoryPickups.sources(records, scopes: scopes, labels: labels)
        let picked = ordinary.filter { pickupSources[$0.id] != nil }
        let grouped = Dictionary(grouping: ordinary, by: { scopes[$0.projectPath]?.groupPath ?? $0.projectPath })
        let paths = Set(grouped.keys).union(projects.filter(\.enabled).map(\.root)).filter { !$0.isEmpty }
        var rows: [MemoryReachRow] = []
        var reached = 0
        for path in paths.sorted() {
            let sessions = grouped[path] ?? []
            let scopeID = scopes[path]?.projectID ?? sessions.first.flatMap { scopes[$0.projectPath]?.projectID }
            let project = projects.first { $0.id == scopeID }
            let children = projects.filter { $0.enabled && $0.root != path && $0.root.hasPrefix(path + "/") }
            reached += sessions.filter { scopes[$0.projectPath]?.readable == true }.count
            guard sessions.count >= 3 || !children.isEmpty || project?.enabled == true else { continue }
            let exists = FileManager.default.fileExists(atPath: path)
            let folders = exists ? try importCandidates(path: path) : []
            let pickupCount = sessions.filter { pickupSources[$0.id] != nil }.count
            let included = (project?.includes ?? []).compactMap { id in projects.first { $0.id == id && $0.enabled } }
            rows.append(.init(path: path, exists: exists, usable: scopes[path]?.readable ?? sessions.first.flatMap { scopes[$0.projectPath]?.readable } ?? false, sessions: sessions.count,
                codex: sessions.filter { $0.agent == .codex }.count, claude: sessions.filter { $0.agent == .claude }.count,
                antigravity: sessions.filter { $0.agent == .antigravity }.count,
                switches: pickupCount, switchesWithinDay: pickupCount, project: project, members: children,
                includedNames: included.map { URL(fileURLWithPath: $0.root).lastPathComponent }, folders: folders,
                store: project?.store ?? (try? expectedStore(path: path)) ?? "Unavailable"))
        }
        rows.sort { $0.sessions == $1.sessions ? $0.path < $1.path : $0.sessions > $1.sessions }
        return .init(days: days, total: ordinary.count, reached: reached,
                     toolsSeen: ordinary.filter { $0.memoryDelivery?.toolsListed == true }.count,
                     everEnabled: projects.contains { $0.enabled || $0.enabledAt != nil }, rows: rows, pickups: picked.count,
                     marked: picked.filter { labels.pickupMarks[$0.id] != nil }.count, reexplained: picked.filter { labels.pickupMarks[$0.id] == "reexplained" }.count)
    }
}
