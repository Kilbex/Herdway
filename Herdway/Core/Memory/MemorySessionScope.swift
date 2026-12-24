import Foundation
import MemoPierKit

/// A scan's folder answers, checked lexically before the engine opens a project or store.
/// This can only defer a read; it grants no authority beyond the engine's own validation.
struct MemoryFolderAccess: Equatable, Sendable {
    let home: String
    let granted: Set<ProtectedFolder>

    init(home: String, states: [ProtectedFolder: FolderAccessState]) {
        self.home = CapabilityResolver.path(home)
        granted = Set(states.compactMap { folder, state in
            if case .granted = state { return folder }
            return nil
        })
    }

    func canRead(_ path: String) -> Bool {
        let path = CapabilityResolver.path(path)
        return !ProtectedFolder.allCases.contains { folder in
            !granted.contains(folder) && CapabilityResolver.contains(home + "/" + folder.directoryName, path: path)
        }
    }
}

enum MemorySessionGrouping {
    static func records(_ records: [SessionRecord], path: String, scopes: [String: SessionMemoryScope]) -> [SessionRecord] {
        let target = scopes[path]?.groupKey ?? scopes.values.first { $0.path == path || $0.groupPath == path }?.groupKey ?? path
        return records.filter { (scopes[$0.projectPath]?.groupKey ?? $0.projectPath) == target }
    }
}

struct ScopeRegistryStamp: Equatable {
    var seconds: Int
    var nanoseconds: Int
    var bytes: Int64
    init?(_ file: URL) {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return nil }
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        bytes = info.st_size
    }
}

/// Only classification is cached. Every operation on memory validates its own access.
struct SessionScopeCache {
    private var entries: [String: SessionMemoryScope] = [:]
    private var classified: [String: Date] = [:]
    private var registry: ScopeRegistryStamp?
    private var invalidated = false

    mutating func invalidate() {
        classified.removeAll(keepingCapacity: true)
        invalidated = true
    }

    mutating func scopes(starts: [String: Date], stamp: ScopeRegistryStamp?, now: Date = Date(),
                         classify: ([String]) throws -> [String: SessionMemoryScope]) -> [String: SessionMemoryScope] {
        if stamp != registry { invalidate(); registry = stamp }
        let missing = starts.keys.filter { path in
            guard let checked = classified[path] else { return true }
            return starts[path]! > checked
        }
        if missing.isEmpty {
            if invalidated {
                entries.removeAll(keepingCapacity: true)
                invalidated = false
            }
        } else if let refreshed = try? classify(missing.sorted()) {
            if invalidated {
                entries.removeAll(keepingCapacity: true)
                invalidated = false
            }
            for (path, scope) in refreshed {
                entries[path] = scope
                classified[path] = max(now, starts[path] ?? now)
            }
        }
        // Returning all known entries also covers registered/worktree paths used by
        // the forecast. Failed refreshes leave their timestamps invalid for a retry.
        return entries
    }
}

extension ProjectMemoryClient {
    func sessionScopes(records: [SessionRecord], paths: [String] = [], includeRegisteredBindings: Bool = false) throws -> [String: SessionMemoryScope] {
        var starts: [String: Date] = [:]
        let engine = manager()
        let access = memoryFolderAccess()
        if access != scopeFolderAccess {
            // Ordinary invalidation retains old classifications on a failed refresh. A lost
            // folder grant must instead discard readable entries before any engine call.
            scopeCache = SessionScopeCache()
            scopeFolderAccess = access
        }
        let stamp = ScopeRegistryStamp(engine.directory.appending(path: "projects.json"))
        if includeRegisteredBindings, stamp != nil, let registry = try? engine.registeredProjects() {
            for binding in registry.filter(\.enabled).flatMap(\.bindings) { starts[binding.path] = .distantPast }
        }
        for path in paths { starts[path] = .distantPast }
        for record in records where [.claude, .codex, .antigravity].contains(record.agent) {
            let path = record.projectPath
            starts[path] = max(starts[path] ?? .distantPast, record.startedAt ?? .distantPast)
        }
        return scopeCache.scopes(starts: starts, stamp: stamp) { paths in
            try engine.sessionScopes(paths: paths, canRead: access.canRead)
        }
    }
}
