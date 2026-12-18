import Foundation

/// Snapshot the project independently of the configuration file or skills directory below it.
/// The project itself may be a symlink. Its destination must stay fixed throughout the operation.
struct ProjectBoundary: Codable, Hashable, Sendable {
    let root: String
    let resolvedRoot: String

    init(_ root: String) throws {
        guard root.hasPrefix("/"), let resolved = GitLocator.real(root), resolved != "/",
              FS.isDirectory(URL(fileURLWithPath: resolved)) else {
            throw FixExecutor.FixError(description: "Cannot verify the project folder \(FS.abbreviate(root)). Rescan before making changes.")
        }
        self.root = root
        resolvedRoot = resolved
    }

    func check(directory: String) throws {
        guard GitLocator.real(root) == resolvedRoot else { throw FixPlanner.Stale(path: root) }
        guard CapabilityResolver.contains(resolvedRoot, path: directory) else {
            throw FixExecutor.FixError(description: "\(directory) is outside the project \(resolvedRoot). A project change cannot modify that folder.")
        }
    }

    /// The writer may create missing directories. Only a genuinely absent suffix is safe to
    /// create. An inaccessible ancestor or a link that still cannot be resolved is not absence.
    func check(destination: URL) throws {
        var parent = destination.deletingLastPathComponent()
        while true {
            if let directory = GitLocator.real(parent.path) {
                try check(directory: directory)
                break
            }
            var info = stat()
            guard parent.path != "/", lstat(parent.path, &info) != 0, errno == ENOENT else {
                throw FixExecutor.FixError(description: "Cannot verify the destination folder \(parent.path).")
            }
            parent.deleteLastPathComponent()
        }
        // AtomicWriter preserves hard links by writing in place. A project cannot authorize
        // changes to the other names of the same file, which may be outside the project.
        guard !FS.isSymlink(destination), !AtomicWriter.isHardLinked(destination) else {
            throw FixExecutor.FixError(description: "The project cannot safely change the linked file \(destination.path).")
        }
    }

    /// A bare action (including a previously saved finding) also needs a boundary before
    /// planning, even if no inventory or selected project is available.
    static func claudeRoot(for file: String) -> String? {
        let folder = (file as NSString).deletingLastPathComponent
        guard (folder as NSString).lastPathComponent == ".claude",
              !ClaudeSettingsEditor.settingsPair(ClaudeSettingsEditor.userSettingsPath).contains(file) else { return nil }
        let root = (folder as NSString).deletingLastPathComponent
        return root == FS.home.path ? nil : root
    }
}

extension FixAction {
    /// The browser can be showing a different project from the one that owns a Doctor action.
    var writeProjectPath: String? {
        if let projectPath { return projectPath }
        switch kind {
        case .claudeSetting(let file, _, _), .claudeMCPDisabled(let file, _, _, _), .claudePermissionAllow(let file, _):
            return ProjectBoundary.claudeRoot(for: file)
        case .antigravitySwitch(_, .hook, _, _), .writeFile:
            return StartupWatch.scope(for: kind)?.projectPath
        default: return nil
        }
    }
}

/// Cleanup moves a directory entry. Resolve only its parent, so a link (including a broken
/// one) can itself be moved without ever turning its target into a cleanup candidate.
struct CleanupLocation: Codable, Hashable, Sendable {
    let project: ProjectBoundary?
    let resolvedParent: String

    init(directory: URL, projectPath: String?) throws {
        project = try projectPath.map(ProjectBoundary.init)
        guard let parent = GitLocator.real(directory.path) else { throw FixPlanner.Stale(path: directory.path) }
        try project?.check(directory: parent)
        resolvedParent = parent
    }

    func entry(_ path: String) throws -> URL {
        let url = URL(fileURLWithPath: path, isDirectory: false)
        guard GitLocator.real(url.deletingLastPathComponent().path) == resolvedParent else {
            throw FixPlanner.Stale(path: path)
        }
        try project?.check(directory: resolvedParent)
        return URL(fileURLWithPath: resolvedParent, isDirectory: true).appending(path: url.lastPathComponent)
    }
}
