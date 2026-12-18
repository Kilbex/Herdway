import Foundation

// MARK: - Lost time: retries and compactions, as the agents measured them (RECORD_PLAN T92)
//
// Two things a person waiting on an agent cannot see from the terminal, both of which the agents write down. Claude
// Code's `cost-state` separates the API time its retries cost from the API time itself — `totalAPIDuration` against
// `totalAPIDurationWithoutRetries` — and every `compact_boundary` carries how long the compaction took
// (`compactMetadata.durationMs`, 77–181 s each on this Mac, median 98 s) and what it kept. Codex writes a `compacted`
// record for each compaction with the token usage of the request that produced it, and no length.
//
// "Lost" is used for exactly one thing: the retry time the agent itself separates. A compaction is not called lost —
// it is work the agent chose to do — so it is counted and timed, and no sentence says why one happened beyond the
// `trigger` the record names.

/// One compaction, as the agent recorded it.
struct Compaction: Codable, Hashable, Sendable {
    /// Claude Code's `trigger`: "auto" or "manual". Nil for Codex, which records none.
    var trigger: String?
    /// How long it took, by the agent's own clock. Nil where the agent records none (Codex).
    var durationMs: Double?
    /// The context before and after, where recorded (Claude Code's `preTokens` and `postTokens`).
    var preTokens: Int?
    var postTokens: Int?
    /// What every compaction up to this one has dropped, where recorded (`cumulativeDroppedTokens`).
    var droppedTokens: Int?
    var at: Date?
    /// The line of the transcript that holds the record, 1-based as `JSONL.forEachLine` counts.
    var record: Int
}

extension Compaction {
    /// Claude Code's `compact_boundary` record, or nil when it is not one.
    static func claude(_ record: [String: Any], line: Int) -> Compaction? {
        guard record.string("type") == "system", record.string("subtype") == "compact_boundary" else { return nil }
        let meta = record.dict("compactMetadata") ?? [:]
        func count(_ key: String) -> Int? { meta.int(key).map { TokenUsage.count($0) } }
        let duration = meta.double("durationMs").flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        return Compaction(trigger: meta.string("trigger")?.nonEmpty, durationMs: duration, preTokens: count("preTokens"),
                          postTokens: count("postTokens"), droppedTokens: count("cumulativeDroppedTokens"),
                          at: ClaudeTranscripts.date(record.string("timestamp")), record: line)
    }
}

/// What a session's lost time comes to, in the words the inspector and the Overview use.
enum LostTimeCopy {
    /// "Retries 6 min of 41 min API time" — nil when the agent recorded no API time, or no retry time at all.
    static func retries(apiMs: Double?, withoutRetriesMs: Double?) -> String? {
        guard let api = apiMs, let clean = withoutRetriesMs, api.isFinite, clean.isFinite, api > 0 else { return nil }
        let retry = max(0, api - clean)
        guard retry >= 1_000 else { return nil }
        return "Retries \(Format.duration(retry / 1000)) of \(Format.duration(api / 1000)) API time"
    }

    /// "compacted 3 times (auto), 95 s, 101 s, 98 s; kept 16K of 180K each time".
    static func compactions(_ list: [Compaction], agent: AgentKind) -> String? {
        guard !list.isEmpty else { return nil }
        var s = "compacted " + (list.count == 1 ? "once" : "\(list.count) times")
        let triggers = Set(list.compactMap(\.trigger))
        if !triggers.isEmpty { s += " (" + triggers.sorted().joined(separator: ", ") + ")" }
        let durations = list.compactMap(\.durationMs)
        if durations.count == list.count {
            let shown = durations.prefix(4).map(seconds)
            s += ", " + shown.joined(separator: ", ") + (durations.count > 4 ? ", …" : "")
        } else if durations.isEmpty {
            s += ", length not recorded by \(agent.displayName)"
        }
        let kept = list.compactMap { c -> (Int, Int)? in
            guard let pre = c.preTokens, let post = c.postTokens, pre > 0 else { return nil }
            return (post, pre)
        }
        if kept.count == list.count, let medianPost = kept.map(\.0).sortedMedian, let medianPre = kept.map(\.1).sortedMedian {
            s += list.count == 1 ? "; kept \(Format.tokens(medianPost)) of \(Format.tokens(medianPre))"
                                 : "; kept a median \(Format.tokens(medianPost)) of \(Format.tokens(medianPre))"
        }
        return s
    }

    /// A compaction's length as the plan's copy prints it: "95 s" — a compaction takes one to three minutes here (77–181 s),
    /// and minutes rounded down would print "1 min" for most of them — and minutes past ten.
    static func seconds(_ ms: Double) -> String {
        let s = max(0, ms / 1000)
        return s < 600 ? "\(Int(s.rounded())) s" : Format.duration(s)
    }

    /// Total compaction time, where every compaction recorded one.
    static func totalSeconds(_ list: [Compaction]) -> Double? {
        let durations = list.compactMap(\.durationMs)
        guard !durations.isEmpty, durations.count == list.count else { return nil }
        return durations.reduce(0, +) / 1000
    }
}

extension Array where Element == Int {
    /// The one median every "median" in Herdway uses (`ContextForecast.median`), or nil for no samples.
    var sortedMedian: Int? { isEmpty ? nil : ContextForecast.median(self) }
}
