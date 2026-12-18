import Foundation
import MemoPierKit

struct MemoryReviewItem: Identifiable, Sendable {
    var ref: String
    var statement: String
    var kind: String
    var author: String
    var recorded: Date
    var returned: Int
    var reason: String
    var id: String { ref }
    var reasonLabel: String {
        switch reason {
        case "agent_saved": "Saved by an agent"
        case "approval_removed": "Start-up approval removed"
        case "claude_note_changed": "Claude note changed"
        case "often_returned": "Often returned"
        case "never_returned": "Older notes never returned"
        default: reason
        }
    }
    init(_ value: MemoryJSON) throws {
        guard let ref = value["ref"]?.string, let statement = value["statement"]?.string,
              let reason = value["reason"]?.string else { throw ProjectMemoryFailure(code: "invalid_response", message: "Review item is incomplete.") }
        self.ref = ref; self.statement = statement; self.reason = reason
        kind = value["kind"]?.string ?? "fact"; author = value["author"]?.string ?? "unknown"
        recorded = Date(timeIntervalSince1970: value["recorded"]?.number ?? 0)
        returned = value["returned_count"]?.nonnegativeInteger ?? 0
    }
}
struct MemoryReviewSnapshot: Sendable {
    var projectID: String
    var items: [MemoryReviewItem]
    var startup: MemoryJSON
}
struct ClaudeRejectedNote: Identifiable {
    var file: String
    var reason: String
    var id: String { file }
}
extension ProjectMemoryClient {
    func reviewQueue(path: String) throws -> MemoryReviewSnapshot {
        guard let project = try manager().project(at: path) else { throw ProjectMemoryFailure(code: "project_disabled", message: "Enable this project first.") }
        let queue = try manager().reviewQueue(project.id, path: path)
        return .init(projectID: project.id, items: try (queue["items"]?.array ?? []).map(MemoryReviewItem.init), startup: queue["startup"] ?? .object([:]))
    }
    func startupPreview(path: String, choices: [String: String]) throws -> MemoryJSON {
        try Task.checkCancellation()
        guard let project = try manager().project(at: path) else { throw ProjectMemoryFailure(code: "project_disabled", message: "Enable this project first.") }
        return try manager().startupPreview(project.id, pending: choices.keys.sorted().map { .object(["ref": .string($0), "action": .string(choices[$0]!)]) }, path: path)
    }
    func applyReview(path: String, choices: [String: String]) throws -> MemoryJSON {
        guard let project = try manager().project(at: path) else { throw ProjectMemoryFailure(code: "project_disabled", message: "Enable this project first.") }
        defer { invalidateDerivedCaches() }
        return try manager().applyReview(project.id, items: choices.keys.sorted().map { .object(["ref": .string($0), "action": .string(choices[$0]!)]) }, path: path)
    }
}
