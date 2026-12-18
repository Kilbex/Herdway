import Foundation

/// Organization is independent of execution location. `SessionRecord.projectPath` remains the recorded cwd.
struct ProjectAssociation: Codable, Hashable, Sendable {
    enum Location: Codable, Hashable, Sendable {
        case folder(String), noProject, unknown
    }
    enum Evidence: String, Codable, Sendable {
        case workingDirectory, membership, projectless, outputDirectory, parent, unavailable
    }
    var location: Location
    var evidence: Evidence
    var issue: String?
    var isStale = false
    /// Corroborated provider storage (output folders or spawned worktrees), not a path-name heuristic.
    var managedWorkingDirectory = false

    var path: String? { if case .folder(let path) = location { path } else { nil } }
    var hasIndependentEvidence: Bool { [.membership, .projectless, .outputDirectory].contains(evidence) }
    var label: String {
        switch location {
        case .folder(let path): Format.projectName(path, fallback: path)
        case .noProject: "No project"
        case .unknown: "Project not recorded"
        }
    }
    static func workingDirectory(_ path: String) -> Self {
        guard let path = canonicalFolder(path) else {
            return Self(location: .unknown, evidence: .unavailable, issue: "No project folder was recorded.")
        }
        return Self(location: .folder(path), evidence: .workingDirectory)
    }
    static func canonicalFolder(_ path: String) -> String? {
        guard path.hasPrefix("/") || path == "~" || path.hasPrefix("~/") else { return nil }
        let normalized = ProjectAssembler.normalize(path)
        return normalized.isEmpty ? nil : normalized
    }
}

extension SessionRecord {
    var effectiveProjectAssociation: ProjectAssociation { projectAssociation ?? .workingDirectory(projectPath) }
    var associatedProjectPath: String? { effectiveProjectAssociation.path }
    var projectLabel: String { effectiveProjectAssociation.label }
    var associatedProjectName: String? { associatedProjectPath.flatMap(Format.projectName) }
}

/// One predicate for navigation, rows, counts and transcript-search candidates. No sentinel filesystem paths.
enum SessionProjectScope: Hashable, Sendable {
    case all, folder(String), noProject, unknown

    init(project: String?) { self = project.map { .folder(ProjectAssembler.normalize($0)) } ?? .all }
    var label: String {
        switch self {
        case .all: "All conversations"
        case .folder(let path): Format.projectName(path, fallback: path)
        case .noProject: "No project"
        case .unknown: "Project not recorded"
        }
    }
    var symbol: String { if case .folder = self { "folder" } else { "bubble.left.and.bubble.right" } }
    var key: String {
        switch self {
        case .all: "all"
        case .folder(let path): "folder:\(path)"
        case .noProject: "noProject"
        case .unknown: "unknown"
        }
    }
    func contains(_ session: SessionRecord) -> Bool {
        switch self {
        case .all: return true
        case .folder(let path):
            guard let candidate = session.associatedProjectPath else { return false }
            return candidate == path || ProjectAssembler.normalize(candidate) == ProjectAssembler.normalize(path)
        case .noProject: return session.effectiveProjectAssociation.location == .noProject
        case .unknown: return session.effectiveProjectAssociation.location == .unknown
        }
    }
    func conversationCount(in records: [SessionRecord]) -> Int {
        records.reduce(0) { $0 + (!$1.isChild && !$1.isEmptyRun && contains($1) ? 1 : 0) }
    }
}
