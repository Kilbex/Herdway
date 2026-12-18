import Foundation
import MemoPierKit

struct MemoryEnableStep: Identifiable, Sendable {
    var id: String
    var text: String
    var succeeded: Bool
}
struct MemoryEnableResult: Sendable {
    var steps: [MemoryEnableStep]
    var completed: Bool
}
extension ProjectMemoryClient {
    func expectedStore(path: String) throws -> String { try manager().expectedStorage(root: path) }
    func importCandidates(path: String) throws -> [ClaudeImportFolder] {
        let name = URL(fileURLWithPath: path).lastPathComponent.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined().lowercased()
        return try manager().claudeImportFolders(root: path).filter { folder in
            folder.current || URL(fileURLWithPath: folder.path).deletingLastPathComponent().lastPathComponent.lowercased().hasSuffix("-" + name)
        }
    }
    func importClaude(path: String, folders: [String], mode: ClaudeImportMode) throws -> MemoryJSON {
        guard !folders.isEmpty, let project = try manager().project(at: path) else { throw ProjectMemoryFailure(code: "invalid_request", message: "Choose at least one Claude note folder.") }
        defer { invalidateDerivedCaches() }
        return try manager().importClaudeMemory(project.id, folders: folders, mode: mode)
    }
    func configureIncludes(path: String, selected: Set<String>, names: [String: String]? = nil) throws {
        let manager = manager()
        guard let project = try manager.project(at: path) else { throw ProjectMemoryFailure(code: "project_disabled", message: "Enable this folder first.") }
        let kept = (project.includes ?? []).filter(selected.contains)
        let added = selected.subtracting(kept).sorted()
        defer {
            scopeCache.invalidate()
            invalidateDerivedCaches()
        }
        _ = try manager.setIncludes(project.id, members: kept + added, names: names)
    }
    func followClaude(path: String, folders: [String], enabled: Bool) throws {
        let manager = manager()
        guard let project = try manager.project(at: path) else { throw ProjectMemoryFailure(code: "project_disabled", message: "Enable this folder first.") }
        defer { invalidateDerivedCaches() }
        _ = try manager.followClaude(project.id, folders: enabled ? folders : [], off: !enabled)
    }
    func followingProjects() throws -> [ManagedProject] { try recoveryProjects().filter { $0.enabled && !($0.claudeFollow?.folders.isEmpty ?? true) } }
    func syncClaude(project: String) throws -> MemoryJSON {
        defer { invalidateDerivedCaches() }
        return try manager().syncClaude(project)
    }
    func enableProject(path: String, folders: [String], following: Bool, includes: Set<String>) -> MemoryEnableResult {
        var steps: [MemoryEnableStep] = []
        var stage = "enable"
        do {
            _ = try setEnabled(path: path, enabled: true)
            steps.append(.init(id: stage, text: "Project Memory is enabled.", succeeded: true))
            if !folders.isEmpty {
                stage = "import"
                let result = try importClaude(path: path, folders: folders, mode: .recallOnly)
                let count = Int(result["counts"]?["created"]?.number ?? 0)
                steps.append(.init(id: stage, text: "Imported \(count) notes for recall.", succeeded: true))
            }
            let current = try snapshot(path: path).project
            if (following && !folders.isEmpty) || current?.claudeFollow != nil {
                stage = "follow"
                try followClaude(path: path, folders: folders, enabled: following && !folders.isEmpty)
                steps.append(.init(id: stage, text: following && !folders.isEmpty ? "Following the selected Claude note folders." : "Following is off.", succeeded: true))
            }
            if !includes.isEmpty || !(current?.includes?.isEmpty ?? true) {
                stage = "includes"
                try configureIncludes(path: path, selected: includes)
                steps.append(.init(id: stage, text: "Reading memory from \(includes.count) selected projects.", succeeded: true))
            }
            return .init(steps: steps, completed: true)
        } catch {
            steps.append(.init(id: stage, text: error.localizedDescription + (steps.isEmpty ? "" : " Earlier completed steps remain applied."), succeeded: false))
            return .init(steps: steps, completed: false)
        }
    }
}
