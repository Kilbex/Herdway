import Foundation

/// An agent-recorded origin. Message ids stay as evidence; they are not treated as session ids.
struct SessionOrigin: Codable, Hashable, Sendable {
    var agent: AgentKind
    var sessionID: String
    var messageID: String?
    var recordID: String { "\(agent.rawValue)|\(sessionID)" }

    func isValid(for record: SessionRecord) -> Bool {
        !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && recordID != record.id
    }
}

/// Direct reverse edges, rebuilt alongside the other index summaries. No ancestry walk or similarity
/// matching: each record contributes at most two edges, including when a parent is outside the index.
struct SessionRelationships: Sendable {
    var branches: [String: Set<String>] = [:]
    var runs: [String: Set<String>] = [:]

    static func build(_ records: [SessionRecord]) -> Self {
        var result = Self()
        for record in records {
            if let origin = record.branchedFrom, origin.isValid(for: record) {
                result.branches[origin.recordID, default: []].insert(record.id)
            }
            if let origin = parent(of: record) {
                result.runs[origin.recordID, default: []].insert(record.id)
            }
        }
        return result
    }

    static func parent(of record: SessionRecord) -> SessionOrigin? {
        guard let id = record.parentSessionId else { return nil }
        let origin = SessionOrigin(agent: record.agent, sessionID: id)
        return origin.isValid(for: record) ? origin : nil
    }

    static let unavailable = "This conversation is not in the indexed history. It may be outside the history window or its source may be unavailable."
}
