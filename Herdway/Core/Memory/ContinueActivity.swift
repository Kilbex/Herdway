import Foundation
import MemoPierKit

/// Only local root keys, direction and launch times are kept; prompts and reports are never stored here.
actor ContinueActivity {
    static let shared = ContinueActivity()
    struct Launch: Codable, Sendable {
        var at: Double
        var root: String
        var source: AgentKind
        var target: AgentKind
    }
    private let fixedFile: URL?
    init(file: URL? = nil) { fixedFile = file }
    /// Resolved on use so a test run's `FS.applicationSupportOverride` applies, as for `QuotaNoticeStore`.
    var file: URL { fixedFile ?? FS.applicationSupport.appending(path: "continue-launches.json") }
    private func load() -> [Launch] { (try? JSONDecoder().decode([Launch].self, from: Data(contentsOf: file))) ?? [] }
    func record(root: String, source: AgentKind, target: AgentKind, now: Date = Date()) {
        var launches = load().filter { $0.at >= now.timeIntervalSince1970 - 30 * 86400 }
        launches.append(Launch(at: now.timeIntervalSince1970, root: root, source: source, target: target))
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(Array(launches.suffix(5000))).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { /* Launch succeeded; optional measurement cannot undo it. */ }
    }
    func counts(since: Date, until: Date, pickups: [MemoryJSON]) -> [String: MemoryJSON] {
        Self.counts(load(), since: since, until: until, pickups: pickups)
    }
    static func counts(_ launches: [Launch], since: Date, until: Date, pickups: [MemoryJSON]) -> [String: MemoryJSON] {
        let launches = launches.filter { $0.at >= since.timeIntervalSince1970 && $0.at <= until.timeIntervalSince1970 }
            .sorted { $0.at < $1.at }
        let agents: [AgentKind] = [.claude, .codex, .antigravity]
        let keys = Set(agents.flatMap { source in agents.map { SessionContinue.direction(source, $0) } })
        var totals = Dictionary(uniqueKeysWithValues: keys.map { ($0, MemoryJSON.number(0)) })
        var read = totals, used = Set<Int>()
        // Match the earliest eligible pickup first. A later pickup may be the only one
        // inside the next launch's window, even if it arrived first in the activity log.
        let pickups = pickups.sorted { ($0["timestamp"]?.number ?? 0) < ($1["timestamp"]?.number ?? 0) }
        for launch in launches {
            let direction = SessionContinue.direction(launch.source, launch.target)
            totals[direction] = .number((totals[direction]?.number ?? 0) + 1)
            // Each pickup can prove at most one launch, in the receiving root and target agent.
            if let index = pickups.indices.first(where: { i in
                let p = pickups[i]
                return !used.contains(i) && p["workspace"]?.string == launch.root
                    && p["actor"]?.string == (launch.target.memoryActor)
                    && p["selection"]?.string == "session"
                    && ["found", "stale"].contains(p["outcome"]?.string ?? "")
                    && (p["timestamp"]?.number ?? 0) >= launch.at
                    && (p["timestamp"]?.number ?? .infinity) <= min(launch.at + 600, until.timeIntervalSince1970)
            }) { used.insert(index); read[direction] = .number((read[direction]?.number ?? 0) + 1) }
        }
        return ["continue_launches": .object(totals), "continue_launches_read": .object(read)]
    }
}

extension ProjectMemoryClient {
    func continuationCounts(since: Date, until: Date) async throws -> [String: MemoryJSON] {
        var pickups: [MemoryJSON] = [], after = 0
        while true {
            let page = try manager().workNotePickupActivity(since: since.timeIntervalSince1970, after: after)
            pickups += page["items"]?.array ?? []
            guard page["more"]?.bool == true, let next = page["after"]?.nonnegativeInteger, next > after else { break }
            after = next
        }
        return await ContinueActivity.shared.counts(since: since, until: until, pickups: pickups)
    }
}
