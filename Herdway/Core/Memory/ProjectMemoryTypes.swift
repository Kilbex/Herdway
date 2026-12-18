import Foundation
import MemoPierKit

extension MemoryJSON {
    /// Counts, offsets and revisions are whole numbers. The wire representation is a Double.
    var nonnegativeInteger: Int? {
        guard let number, let integer = Int(exactly: number), integer >= 0 else { return nil }
        return integer
    }
}

struct ProjectMemorySnapshot: Sendable {
    var project: ManagedProject?
    var agents: [MemoPierKit.AgentStatus]
    var bindingStatus: String?
    var usage: MemoryJSON? = nil
    var deliverySince: [String: Double] = [:]
    var included: [MemoryJSON] = []
    var reviewCount: Int? = nil
    var enabled: Bool { project?.enabled == true }
    var usable: Bool { enabled && bindingStatus == "valid" }
}

struct ProjectMemoryPage: Sendable {
    var items: [ProjectMemoryItem]
    var nextOffset: Int?
    var total: Int?
    var searching: Bool
}

struct ProjectMemoryItem: Identifiable, Sendable {
    /// The exact project/worktree used to load this item; never persisted in the session cache.
    var projectPath: String? = nil
    let id: String
    let version: Int
    let summary: String
    let content: String
    let author: String
    let state: String
    let expiresAt: Date?
    private let expiredWhenRead: Bool
    var expired: Bool { expiredWhenRead || expiresAt.map { $0 <= Date() } == true }
    let review: String?
    let startupApproved: Bool?
    let evidenceCount: Int
    let evidence: [MemoryJSON]
    let scope: String
    let current: Bool
    var reference: MemoryJSON { .object(["kind": .string("memory"), "id": .string(id), "version": .number(Double(version))]) }
    var sourceLabel: String { Self.sourceLabel(author) }
    var statusLabel: String {
        if expired { return "Expired" }
        switch state {
        case "approved": return approvedForStartup ? "Approved" : "Recall only"
        case "legacy_active": return "Imported"
        case "candidate": return "Draft"
        case "retired": return "Disabled"
        default: return state.capitalized
        }
    }
    var approvedForStartup: Bool { startupApproved ?? (review == "user") }
    var editable: Bool { current && ["approved", "legacy_active", "candidate"].contains(state) }
    static func sourceLabel(_ value: String) -> String {
        switch value {
        case "user": "User"
        case "claude-code", "claude": "Claude Code"
        case "codex": "Codex"
        case "antigravity": "Antigravity"
        default: value
        }
    }
    init(_ value: MemoryJSON) throws {
        guard let id = value["ref"]?["id"]?.string, let version = value["ref"]?["version"]?.nonnegativeInteger, version > 0,
              let summary = value["summary"]?.string else {
            throw ProjectMemoryFailure(code: "invalid_response", message: "MemoPier returned an incomplete memory.")
        }
        self.id = id; self.version = version; self.summary = summary
        content = value["content"]?.string ?? ""
        author = value["author"]?.string ?? "unknown"
        state = value["state"]?.string ?? "unknown"
        expiresAt = value["expires_at"]?.number.flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil }
        expiredWhenRead = value["expired"]?.bool ?? false
        startupApproved = value["startup_approved"]?.bool
        review = value["review"]?["actor"]?.string ?? value["reviewer"]?.string
        evidence = value["evidence"]?.array ?? []
        evidenceCount = evidence.count
        let applicability = value["applicability"]
        scope = applicability?["scope"]?.string == "branch"
            ? "Branch: " + (applicability?["branch"]?.string ?? "unknown")
            : applicability?["scope"]?.string == "worktree" ? "This worktree" : "Project"
        current = value["current"]?["is_requested_revision"]?.bool ?? true
    }
}

struct ProjectMemoryFailure: LocalizedError, Sendable {
    var code: String
    var message: String
    var errorDescription: String? {
        switch code {
        case "version_conflict": "This memory changed in another session. Your draft is kept. Reload the current memory before editing again."
        case "project_disabled", "authorization_changed": "Project Memory was disabled or its connection changed. Refresh to see its current state."
        case "identity_conflict": "The project folder or memory store moved or changed. Choose Recover Memory… to reconnect the folder before continuing."
        default: message + " (" + code + ")"
        }
    }
}
