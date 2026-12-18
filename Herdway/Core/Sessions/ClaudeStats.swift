import Foundation

/// Claude Code's own statistics, as it last computed them (RECORD_PLAN T95).
///
/// `~/.claude/stats-cache.json` (version 5 on 2.1.294; 19 KB here) holds the sessions, messages and tokens Claude Code
/// counted itself, recomputed on its own schedule — `lastComputedDate` was 2026-09-29 on 2026-10-09, ten days old. So
/// it is shown with its own date, beside Herdway's indexed count, and never used as a total: a number ten days old is a
/// reconciliation, not a measurement of now.
struct ClaudeStats: Equatable, Sendable {
    var totalSessions: Int
    /// The first session it counted, as it wrote it (an ISO 8601 instant).
    var firstSession: Date?
    /// The day it last recomputed these, as it wrote it ("2026-09-29").
    var lastComputed: String

    static func read(home: URL? = nil) -> ClaudeStats? {
        read(configDirectory: home?.appending(path: ".claude") ?? AgentKind.claude.homeDirectory)
    }

    static func read(configDirectory: URL) -> ClaudeStats? {
        let url = configDirectory.appending(path: "stats-cache.json")
        guard FS.fileSize(url) < 4 << 20, let d = JSONC.object(at: url),
              let sessions = d.int("totalSessions"), sessions >= 0,
              let computed = d.string("lastComputedDate")?.nonEmpty, computed.count <= 32 else { return nil }
        return ClaudeStats(totalSessions: sessions, firstSession: ClaudeTranscripts.date(d.string("firstSessionDate")), lastComputed: computed)
    }

    private static let day: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
    }()

    /// "its own statistics, as of 2026-09-29: 865 sessions since 2026-07-28 · Herdway indexes 412 sessions of the last 90 days".
    func reportLine(indexed: Int, days: Int) -> String {
        "its own statistics, as of \(lastComputed): \(Format.count(totalSessions, "session"))"
            + (firstSession.map { " since " + Self.day.string(from: $0) } ?? "")
            + " · Herdway indexes \(Format.count(indexed, "session")) of the last \(days) days"
    }
}
