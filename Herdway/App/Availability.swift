import Foundation
import MemoPierKit

/// Count-only availability evidence. The heartbeat is one preference double; closed intervals contain
/// times and counts only and share the preference domain (no additional file or background writer).
struct HerdwayAvailability {
    static let heartbeatKey = "herdway.availability.lastAlive"
    static let intervalsKey = "herdway.availability.closedIntervals"
    static let loginChoiceKey = "herdway.availability.loginChoice"
    static let autoLoginKey = "herdway.availability.autoLogin"
    static var blockedNoticesLine: String { HerdwayL10n.string("macOS is not letting Herdway show notices") }
    static var autoLoginLine: String { HerdwayL10n.string("Herdway now opens at login, because work notes are written only while it runs.") }

    enum ExitCause: String, Codable {
        case ownerQuit = "owner_quit"
        case install, tooling, system, other, unexpected
        var writerReason: NoteWriterStopReason {
            switch self { case .ownerQuit: .ownerQuit; case .install: .install; default: .other }
        }
    }
    static let markerKey = "herdway.availability.quitMarker"
    static var processMarkerKey: String { markerKey + "." + String(ProcessInfo.processInfo.processIdentifier) }
    private static let exitTime = "herdway.availability.exitTime"
    private static let exitReason = "herdway.availability.exitReason"

    struct Interval: Codable, Equatable {
        var start: Date
        var end: Date
        var turnEnds: [Date]
        var dismissed = false
        var cause: ExitCause?
        /// Whether work notes were on when the gap was found; nil in rows written before this was kept.
        var notes: Bool? = nil
        var line: String {
            let from = start.formatted(date: .omitted, time: .shortened)
            let to = end.formatted(date: .omitted, time: .shortened)
            let count = turnEnds.count
            if let cause {
                let lead: String
                switch cause {
                case .ownerQuit: lead = HerdwayL10n.string("You quit Herdway")
                case .unexpected: lead = HerdwayL10n.string("Herdway stopped unexpectedly")
                case .install: lead = HerdwayL10n.string("Herdway closed for installation")
                case .tooling: lead = HerdwayL10n.string("A development tool closed Herdway")
                case .system: lead = HerdwayL10n.string("macOS closed Herdway")
                case .other: lead = HerdwayL10n.string("Herdway closed")
                }
                // With notes off no note exists to be late.
                let turns = notes == false
                    ? (count == 1 ? HerdwayL10n.string("1 turn finished without a notice.") : HerdwayL10n.format("%lld turns finished without a notice.", count))
                    : (count == 1 ? HerdwayL10n.string("1 turn finished without a notice and its note was written late.") : HerdwayL10n.format("%lld turns finished without a notice and their notes were written late.", count))
                return HerdwayL10n.format("%@ at %@. It stayed closed until %@; %@", lead, from, to, turns)
            }
            if count == 1 {
                return HerdwayL10n.format("Herdway was closed from %@ to %@. 1 turn finished without a notice.", from, to)
            }
            return HerdwayL10n.format("Herdway was closed from %@ to %@. %lld turns finished without a notice.", from, to, count)
        }
    }

    let defaults: UserDefaults
    private(set) var pendingGap: (start: Date, end: Date, cause: ExitCause)?
    private(set) var interval: Interval?
    private(set) var autoLoginShown = false
    private(set) var lastHeartbeat: Date

    init(defaults: UserDefaults, now: Date = Date()) {
        self.defaults = defaults
        let previous = defaults.double(forKey: Self.heartbeatKey)
        let exit = defaults.double(forKey: Self.exitTime)
        let cause = ExitCause(rawValue: defaults.string(forKey: Self.exitReason) ?? "")
        let orderly = exit >= previous && exit <= now.timeIntervalSince1970 && cause != nil
        let stopped = orderly ? exit : previous
        if previous.isFinite, previous > 0, now.timeIntervalSince1970 - stopped > 600 {
            pendingGap = (Date(timeIntervalSince1970: stopped), now, orderly ? cause! : .unexpected)
        }
        // Keep the last orderly exit inspectable after a short restart. The next
        // launch compares it with its preceding heartbeat to detect an unexpected exit.
        defaults.removeObject(forKey: Self.markerKey)
        lastHeartbeat = now
        defaults.set(now.timeIntervalSince1970, forKey: Self.heartbeatKey)
        interval = Self.intervals(defaults).last(where: { !$0.turnEnds.isEmpty && !$0.dismissed && now >= $0.end && now.timeIntervalSince($0.end) < 86400 })
    }

    /// Only a launch gap is investigated. A sleeping but still running process never invents a gap.
    /// This runs on the fresh index, rather than concluding there were no turns from yesterday's cache.
    mutating func indexed(_ records: [SessionRecord], labels: MemoryLabels, notesOn: Bool = true, now: Date = Date()) {
        guard let gap = pendingGap else { return }
        pendingGap = nil
        let ends = Self.turnEnds(records, labels: labels, after: gap.start, through: gap.end)
        let row = Interval(start: gap.start, end: gap.end, turnEnds: ends, cause: gap.cause, notes: notesOn)
        var rows = Self.intervals(defaults).filter { now.timeIntervalSince($0.end) <= 28 * 86400 }
        rows.append(row)
        Self.save(Array(rows.suffix(128)), defaults)
        if !ends.isEmpty { interval = row }
    }

    static func turnEnds(_ records: [SessionRecord], labels: MemoryLabels, after start: Date, through end: Date) -> [Date] {
        records.filter { MemoryPickups.ordinary($0, labels: labels) }.flatMap { record -> [Date] in
            // Readers keep exceptional results and the most recent positive finish. Deduplicate by record
            // offset, and use a result's captured start rather than a resumed session's current prompt.
            var seen = Set<Int>()
            return ((record.endings ?? []) + [record.finishedEnding].compactMap { $0 }).compactMap { ending in
                guard seen.insert(ending.record).inserted, let at = ending.at, at > start, at <= end,
                      let began = ending.turnStartedAt ?? (record.lastTurnEnding?.record == ending.record ? record.lastTurnStartedAt ?? record.lastPromptAt : nil),
                      at.timeIntervalSince(began) >= 180 else { return nil }
                return at
            }
        }.sorted()
    }

    func recordExit(ownerQuit: Bool, system: Bool, now: Date = Date()) -> ExitCause {
        let key = defaults.object(forKey: Self.processMarkerKey) == nil ? Self.markerKey : Self.processMarkerKey
        let marker = defaults.string(forKey: key)?.split(separator: ":", maxSplits: 1).first
            .flatMap { ExitCause(rawValue: String($0)) }
        defaults.removeObject(forKey: key)
        // A marker or the owner's own Quit is direct evidence. A power-off notification is only a hint:
        // another app can cancel that logout, and the owner may quit Herdway within the 120 seconds.
        let cause: ExitCause
        if marker == .install || marker == .tooling { cause = marker! }
        else if ownerQuit { cause = .ownerQuit }
        else { cause = system ? .system : .other }
        defaults.set(now.timeIntervalSince1970, forKey: Self.exitTime)
        defaults.set(cause.rawValue, forKey: Self.exitReason)
        return cause
    }

    mutating func heartbeat(now: Date = Date(), force: Bool = false) -> Bool {
        guard force || now.timeIntervalSince(lastHeartbeat) >= 60 || now < lastHeartbeat else { return false }
        lastHeartbeat = now
        defaults.set(now.timeIntervalSince1970, forKey: Self.heartbeatKey)
        if let row = interval, now.timeIntervalSince(row.end) >= 86400 { interval = nil }
        return true
    }

    mutating func dismissInterval() {
        guard let row = interval else { return }
        var rows = Self.intervals(defaults)
        if let index = rows.lastIndex(where: { $0.start == row.start && $0.end == row.end }) { rows[index].dismissed = true }
        Self.save(rows, defaults)
        interval = nil
    }

    var hasLoginChoice: Bool { (defaults.object(forKey: Self.loginChoiceKey) as? Bool ?? false) }
    func shouldRegisterLogin(notesOn: Bool, state: LoginItem.State) -> Bool {
        notesOn && state == .off && !hasLoginChoice
    }
    mutating func ownerChoseLogin() {
        defaults.set(true, forKey: Self.loginChoiceKey)
        defaults.set(false, forKey: Self.autoLoginKey)
        autoLoginShown = false
    }
    mutating func didAutoRegisterLogin() {
        // An attempted automatic registration is never repeated; macOS approval can be completed in Settings.
        defaults.set(true, forKey: Self.loginChoiceKey)
        defaults.set(true, forKey: Self.autoLoginKey)
        autoLoginShown = true
    }
    mutating func dismissAutoLogin() {
        autoLoginShown = false
    }

    static func noticesBlocked(_ authorization: NoticeAuthorization, quota: Bool, waiting: Bool, finished: Bool) -> Bool {
        authorization == .denied && (quota || waiting || finished)
    }
    static func counts(defaults: UserDefaults, since: Date, until: Date, permission: NoticeAuthorization) -> [String: MemoryJSON] {
        let rows = intervals(defaults).filter { $0.end >= since && $0.start <= until }
        let causes = Dictionary(grouping: rows, by: { $0.cause?.rawValue ?? "unknown" }).mapValues { MemoryJSON.number(Double($0.count)) }
        return ["closed_intervals_by_cause": .object(causes), "closed_intervals": .number(Double(rows.count)),
            "closed_seconds": .number(rows.reduce(0) { $0 + max(0, min($1.end, until).timeIntervalSince(max($1.start, since))) }),
            "turn_ends_while_closed": .number(Double(rows.flatMap(\.turnEnds).filter { $0 >= since && $0 <= until }.count)),
            "notice_permission": .string(permission == .notAsked ? "not_asked" : permission.rawValue)]
    }
    private static func intervals(_ defaults: UserDefaults) -> [Interval] {
        guard let data = defaults.data(forKey: intervalsKey) else { return [] }
        return (try? JSONDecoder().decode([Interval].self, from: data)) ?? []
    }
    private static func save(_ rows: [Interval], _ defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(rows) { defaults.set(data, forKey: intervalsKey) }
    }
}
