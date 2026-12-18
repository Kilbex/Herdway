import Foundation
import QuotaPierKit

private let installHerdwayQuotaIOHooksOnce: Void = {
    QuotaSupport.fileOpener = { FS.openForReading($0) }
}()

func installHerdwayQuotaIOHooks() {
    _ = installHerdwayQuotaIOHooksOnce
}

/// Reads locally cached rate-limit windows by delegating to `QuotaPierKit.QuotaReader`.
enum QuotaReader {
    typealias CodexCandidate = QuotaPierKit.QuotaReader.CodexCandidate
    typealias CodexBlock = QuotaPierKit.QuotaReader.CodexBlock

    final class CodexCache: @unchecked Sendable {
        fileprivate let underlying = QuotaPierKit.QuotaReader.CodexCache()
        init() {}

        func read(
            candidates: [CodexCandidate],
            now: Date,
            isComplete: () -> Bool = { true },
            work: () -> (windows: [QuotaWindow], expired: [String])
        ) -> (windows: [QuotaWindow], expired: [String]) {
            let result = underlying.read(candidates: candidates, now: now, isComplete: isComplete) {
                let fresh = work()
                return (fresh.windows.map(\.quotaPierWindow), fresh.expired)
            }
            return (result.windows.map(QuotaWindow.init), result.expired)
        }
    }

    static var gregorianCalendar: Calendar { QuotaPierKit.QuotaReader.gregorianCalendar }

    static func read(claude: ClaudeConfig, sessions: SessionIndex, codexHome: URL = AgentKind.codex.homeDirectory,
                     codexCache: CodexCache? = nil, now: Date = Date()) -> QuotaSnapshot {
        installHerdwayQuotaIOHooks()
        var snap = QuotaSnapshot()
        snap.windows += parseClaude(claudeSnapshot(in: claude.state), source: FS.abbreviate(claude.stateFile.path))
        let codex = readCodex(sessions: sessions, recentRollouts: recentRollouts(home: codexHome, now: now), now: now, cache: codexCache)
        snap.windows += codex.windows
        snap.expiredWindows = codex.expired
        snap.readAt = now
        return snap
    }

    static func claudeSnapshot(in state: [String: Any]) -> [String: Any] {
        QuotaPierKit.QuotaReader.claudeSnapshot(in: state)
    }

    static func parseClaude(_ d: [String: Any], source: String) -> [QuotaWindow] {
        QuotaPierKit.QuotaReader.parseClaude(d, source: source).map(QuotaWindow.init)
    }

    static func codexCandidates(_ sessions: SessionIndex) -> [CodexCandidate] {
        let records = sessions.sessions
        var newest: [Int] = []
        for i in records.indices where records[i].agent == .codex && !records[i].transcriptPath.hasPrefix("db:") {
            let date = records[i].endedAt ?? .distantPast
            let slot = newest.firstIndex { j in
                let other = records[j].endedAt ?? .distantPast
                return date != other ? date > other : records[i].transcriptPath < records[j].transcriptPath
            } ?? newest.count
            if slot < 6 {
                newest.insert(i, at: slot)
                if newest.count > 6 { newest.removeLast() }
            }
        }
        return newest.map { i in
            CodexCandidate(id: records[i].sessionId, path: records[i].transcriptPath, endedAt: records[i].endedAt)
        }
    }

    static func recentRollouts(home: URL = AgentKind.codex.homeDirectory, now: Date = Date(), limit: Int = 6,
                               calendar: Calendar = QuotaReader.gregorianCalendar) -> [URL] {
        installHerdwayQuotaIOHooks()
        return QuotaPierKit.QuotaReader.recentRollouts(home: home, now: now, limit: limit, calendar: calendar)
    }

    static func readCodex(sessions: SessionIndex, recentRollouts: [URL] = [], now: Date = Date(), cache: CodexCache? = nil) -> (windows: [QuotaWindow], expired: [String]) {
        installHerdwayQuotaIOHooks()
        let result = QuotaPierKit.QuotaReader.readCodex(
            candidates: codexCandidates(sessions),
            recentRollouts: recentRollouts,
            now: now,
            cache: cache?.underlying
        )
        return (result.windows.map(QuotaWindow.init), result.expired)
    }

    static func mergeCodex(_ blocks: [CodexBlock], now: Date = Date()) -> (windows: [QuotaWindow], expired: [String]) {
        let result = QuotaPierKit.QuotaReader.mergeCodex(blocks, now: now)
        return (result.windows.map(QuotaWindow.init), result.expired)
    }

    static func parseCodexRateLimits(_ rl: [String: Any], fetchedAt: Date?, source: String) -> [QuotaWindow] {
        QuotaPierKit.QuotaReader.parseCodexRateLimits(rl, fetchedAt: fetchedAt, source: source).map(QuotaWindow.init)
    }

    static func parseISO8601(_ s: String?) -> Date? { QuotaPierKit.QuotaReader.parseISO8601(s) }
    static func parseRFC3339(_ s: String) -> Date? { QuotaPierKit.QuotaReader.parseRFC3339(s) }
    static func timestamp(_ s: String?) -> Date? { QuotaPierKit.QuotaReader.timestamp(s) }
}
