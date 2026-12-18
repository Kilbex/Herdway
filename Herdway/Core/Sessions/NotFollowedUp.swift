import Foundation
import MemoPierKit
import MemoPierWire

/// Derived from records; there is no inbox or review state to keep current.
enum NotFollowedUp {
    static let dismissalPrefix = "work.followup."
    static func key(_ session: SessionRecord) -> String {
        dismissalPrefix + session.id + "." + String(session.lastTurnEnding?.at?.timeIntervalSince1970 ?? 0)
    }
    static func select(_ records: [SessionRecord], scopes: [String: SessionMemoryScope] = [:], labels: MemoryLabels = MemoryLabels(),
                       live: [LiveSession] = [], reviews: [String: FindingReview] = [:], minimumSeconds: Double = 180, now: Date = Date()) -> [SessionRecord] {
        let ordinary = records.filter { MemoryPickups.ordinary($0, labels: labels) }
        func project(_ record: SessionRecord) -> String { scopes[record.projectPath]?.groupKey ?? record.projectPath }
        var latest: [String: Date] = [:]
        for record in ordinary { latest[project(record)] = max(latest[project(record)] ?? .distantPast, record.startedAt!) }
        let active = Set(live.compactMap { session -> String? in
            switch session.state { case .working, .waiting: "\(session.agent.rawValue)|\(session.sessionId)"; default: nil }
        })
        return ordinary.filter { record in
            guard !active.contains(record.id), let ending = record.lastTurnEnding, let end = ending.at,
                  end <= now, now.timeIntervalSince(end) <= 72 * 3600,
                  ending.kind == .finished || ending.kind == .limit || ending.kind.isError,
                  (record.lastPromptAt ?? .distantPast) <= end,
                  (latest[project(record)] ?? .distantPast) <= end,
                  reviews[key(record)] == nil else { return false }
            let doctorKey = DoctorFinding.uncommittedEditsPrefix + record.agent.rawValue + "." + record.sessionId
            if let review = reviews[doctorKey], review.reviewedAt >= end { return false }
            if ending.kind == .finished {
                guard let start = ending.turnStartedAt ?? record.lastTurnStartedAt ?? record.lastPromptAt, end.timeIntervalSince(start) >= minimumSeconds else { return false }
            }
            return true
        }.sorted {
            let a = $0.lastTurnEnding!, b = $1.lastTurnEnding!
            if (a.kind == .finished) != (b.kind == .finished) { return a.kind != .finished }
            return a.at == b.at ? $0.id < $1.id : a.at! > b.at!
        }
    }
    static func phrase(_ session: SessionRecord, now: Date = Date()) -> String {
        guard let ending = session.lastTurnEnding, let at = ending.at else { return "end not recorded" }
        let age = Format.relative(at, to: now)
        if ending.kind == .finished {
            let duration = (ending.turnStartedAt ?? session.lastTurnStartedAt ?? session.lastPromptAt).map { at.timeIntervalSince($0) }
            return "finished \(age)" + (duration.map { " · ran " + Format.duration($0) } ?? "")
        }
        return (ending.kind == .limit ? "stopped on a limit " : "stopped on an error ") + age
    }
    /// Reconstructs the latest recorded result per session, rather than claiming a complete view history.
    static func activity(_ records: [SessionRecord], scopes: [String: SessionMemoryScope], labels: MemoryLabels,
                         minimumSeconds: Double = 180, since: Date, now: Date = Date()) -> MemoryJSON {
        let ordinary = records.filter { MemoryPickups.ordinary($0, labels: labels) }
        let groups = Dictionary(grouping: ordinary, by: { scopes[$0.projectPath]?.groupKey ?? $0.projectPath })
        var days: [String: Int] = [:], followed = 0, aged = 0, pending = 0
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0); formatter.dateFormat = "yyyy-MM-dd"
        for group in groups.values {
            let starts = group.compactMap(\.startedAt).sorted()
            for record in group {
                guard let end = ((record.endings ?? []) + [record.finishedEnding].compactMap { $0 }).max(by: { $0.record < $1.record }),
                      let at = end.at, at >= since, at <= now,
                      end.kind == .finished || end.kind == .limit || end.kind.isError else { continue }
                if end.kind == .finished {
                    guard let start = end.turnStartedAt ?? record.lastTurnStartedAt ?? record.lastPromptAt, at.timeIntervalSince(start) >= minimumSeconds else { continue }
                }
                days[formatter.string(from: at), default: 0] += 1
                let deadline = at.addingTimeInterval(72 * 3600)
                let prompt = record.lastPromptAt.map { $0 > at && $0 <= deadline } ?? false
                if prompt || starts.contains(where: { $0 > at && $0 <= deadline }) { followed += 1 }
                else if now > deadline { aged += 1 }
                else { pending += 1 }
            }
        }
        return .object(["basis": .string("latest recorded result per session; reconstructed, not view history"),
            "results_by_day": .object(days.mapValues { .number(Double($0)) }), "followed_up": .number(Double(followed)),
            "aged_out": .number(Double(aged)), "within_72_hours": .number(Double(pending))])
    }
}
