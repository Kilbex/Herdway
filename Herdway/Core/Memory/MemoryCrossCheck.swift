import Foundation
import MemoPierKit
import MemoPierWire

struct MemoryCrossCheck: Sendable {
    var engine = 0, sessions = 0, unmatchedEngine = 0, unmatchedSessions = 0, probes = 0
    var corrected: [String: MemoryCall] = [:]
    var summary: String { "Engine counted \(engine) recalls; session records show \(sessions). Unmatched: \(unmatchedEngine) engine, \(unmatchedSessions) session; \(probes) probe recalls." }
    /// Applies the same normalization and secret redaction MemoPier runs when recording `read.recall` audit entries.
    static func normalizedAuditQuery(_ query: String) -> String {
        var text = query.replacingOccurrences(of: "\r\n", with: "\n")
        if text.unicodeScalars.first == "\u{FEFF}" {
            text = String(String.UnicodeScalarView(text.unicodeScalars.dropFirst()))
        }
        return TextSafety.clean(TextSafety.redact(text))
    }

    static func build(events: [MemoryJSON], records: [SessionRecord], queries: [String: String]) -> Self {
        var result = Self()
        let opens = events.filter { $0["operation"] == .string("session.open") }
        let probes = Set(opens.filter { event in
            let host = event["actor"]?.string.flatMap(AgentHost.init(rawValue:))
            return host?.recognizes(client: event["detail"]?["client"]?.string) != true
        }.compactMap { $0["instance"]?.string })
        let rows = events.filter { $0["operation"] == .string("read.recall") }
        result.probes = rows.filter { probes.contains($0["instance"]?.string ?? "") }.count
        let engine = rows.filter { !probes.contains($0["instance"]?.string ?? "") }
        result.engine = engine.count
        var used = Set<Int>()
        for session in records {
            for call in session.memoryCalls ?? [] where call.tool == "recall" {
                result.sessions += 1
                let key = session.id + "|" + call.id
                var corrected = call
                if let query = queries[key] {
                    corrected.queryScript = MemoryQueryScript.classify(query)
                    // Unmatched calls still have a measured script after this
                    // explicit on-demand read. No query enters the cache.
                    result.corrected[key] = corrected
                }
                guard let query = queries[key], let at = call.at else { result.unmatchedSessions += 1; continue }
                let normalized = normalizedAuditQuery(query)
                guard let index = engine.indices.first(where: { index in
                    !used.contains(index) && engine[index]["actor"]?.string == (session.agent == .claude ? "claude-code" : session.agent.rawValue)
                        && engine[index]["detail"]?["query"]?.string == normalized
                        && abs((engine[index]["timestamp"]?.number ?? 0) - at.timeIntervalSince1970) <= 5
                }) else { result.unmatchedSessions += 1; continue }
                used.insert(index)
                let detail = engine[index]["detail"]
                corrected.ranker = detail?["ranker"]?.string
                if let script = detail?["query_script"]?.string, MemoryQueryScript.measured.contains(script) { corrected.queryScript = script }
                corrected.returned = detail?["returned"]?.array?.compactMap(\.string) ?? call.returned
                if let strong = detail?["strong_count"]?.nonnegativeInteger,
                   let weak = detail?["weak_count"]?.nonnegativeInteger {
                    corrected.strongCount = strong
                    corrected.weakCount = weak
                    corrected.outcome = strong > 0 ? "strong" : weak > 0 ? "weakOnly" : "none"
                }
                if let index = session.memoryCalls?.firstIndex(where: { $0.id == call.id }) {
                    corrected.expandedLater = (session.memoryCalls ?? []).dropFirst(index + 1).contains {
                        $0.tool == "expand" && $0.outcome == "found" && !Set($0.returned).isDisjoint(with: corrected.returned)
                    }
                }
                result.corrected[key] = corrected
            }
        }
        result.unmatchedEngine = engine.count - used.count
        return result
    }
}
extension ProjectMemoryClient {
    func crossCheck(path: String, sessions: [SessionRecord], since: Date,
                    queriesBySession: [String: [String: String]] = [:]) throws -> MemoryCrossCheck {
        let events = try activity(path: path, since: max(0, since.timeIntervalSince1970))
        let selected = sessions.filter { ($0.startedAt ?? .distantPast) >= since }
        var queries: [String: String] = [:]
        for session in selected where (session.memoryCalls ?? []).contains(where: { $0.tool == "recall" }) {
            try Task.checkCancellation()
            let sessionQueries = queriesBySession[session.id] ?? MemoryActivityReader.queries(for: session)
            for (id, query) in sessionQueries { queries[session.id + "|" + id] = query }
        }
        try Task.checkCancellation()
        return MemoryCrossCheck.build(events: events, records: selected, queries: queries)
    }
}
