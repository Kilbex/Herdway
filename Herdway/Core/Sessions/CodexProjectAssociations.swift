import Foundation
import SQLite3

/// Reads only local organization metadata. Rebuilt each scan independently of rollout fingerprints.
struct CodexProjectAssociations: Sendable {
    enum ReadState: Equatable, Sendable {
        case available, absent, missing, unreadable, unsupported
        var issue: String? {
            switch self {
            case .available, .absent: nil
            case .missing: "Codex's project metadata is missing."
            case .unreadable: "Codex's project metadata could not be read."
            case .unsupported: "Codex's project metadata has an unsupported format."
            }
        }
    }
    struct Assignment: Decodable, Sendable {
        var projectKind: String
        var projectId: String
    }
    struct LocalProject: Decodable, Sendable {
        var id: String
        var rootPaths: [String]
    }
    private struct Global: Decodable {
        let projectless: [String]?
        let outputMaps: [[String: String]]
        let assignments: [String: Assignment]?
        let projects: [String: LocalProject]?
        let migrated: [String: [String: String]]?
        let hosts: [String: String]?
        enum Field: String, CodingKey, CaseIterable {
            case projectless = "projectless-thread-ids", outputs = "thread-projectless-output-directories"
            case assignments = "thread-project-assignments", projects = "local-projects"
            case migrated = "app-server-project-id-by-legacy-project-id-by-host"
            case hosts = "thread-project-membership-host-ids"
        }
        static let ownerOutputPrefix = "electron-owner-value:\(Field.outputs.rawValue):"

        private struct Key: CodingKey {
            let stringValue: String
            init(stringValue: String) { self.stringValue = stringValue }
            var intValue: Int? { nil }
            init?(intValue: Int) { return nil }
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            projectless = try fields.decodeIfPresent([String].self, forKey: .projectless)
            assignments = try fields.decodeIfPresent([String: Assignment].self, forKey: .assignments)
            projects = try fields.decodeIfPresent([String: LocalProject].self, forKey: .projects)
            migrated = try fields.decodeIfPresent([String: [String: String]].self, forKey: .migrated)
            hosts = try fields.decodeIfPresent([String: String].self, forKey: .hosts)

            let keys = try decoder.container(keyedBy: Key.self)
            outputMaps = try keys.allKeys.compactMap { key in
                let name = key.stringValue
                guard name == Field.outputs.rawValue || (name.hasPrefix(Self.ownerOutputPrefix) && name != Self.ownerOutputPrefix) else { return nil }
                return try keys.decodeIfPresent([String: String].self, forKey: key)
            }
        }
    }

    var globalState: ReadState = .absent
    var databaseState: ReadState = .absent
    var projectless: Set<String> = []
    private(set) var outputThreads: Set<String> = []
    private(set) var invalidOutputThreads: Set<String> = []
    var assignments: [String: Assignment] = [:]
    var roots: [String: Set<String>] = [:]
    var invalidRoots: Set<String> = []
    var migrated: [String: String] = [:]
    var hosts: [String: String] = [:]
    var threadProjects: [String: String] = [:]
    var managedPaths: Set<String> = []
    var registeredPaths: Set<String> = []

    static func decode(_ data: Data) -> Self {
        var result = Self()
        guard data.count <= 8_000_000, let global = try? JSONDecoder().decode(Global.self, from: data) else {
            result.globalState = .unsupported
            return result
        }
        result.globalState = global.projectless != nil || !global.outputMaps.isEmpty || global.assignments != nil ? .available : .absent
        result.projectless = Set(global.projectless ?? [])
        result.assignments = global.assignments ?? [:]
        result.migrated = global.migrated?["local"] ?? [:]
        result.hosts = global.hosts ?? [:]
        for (key, project) in global.projects ?? [:] {
            for id in Set([key, project.id]) {
                // Conflicting aliases must remain ambiguous, independent of dictionary iteration order.
                if result.roots[id] == nil { result.roots[id] = [] }
                for raw in project.rootPaths { result.addRoot(raw, to: id) }
            }
        }
        // Herdway indexes threads from every local account. During migration the same thread can appear
        // in several maps. Each valid mapping identifies storage, regardless of dictionary order.
        for outputs in global.outputMaps {
            for (id, output) in outputs {
                if let workspace = outputWorkspace(output) {
                    result.outputThreads.insert(id)
                    result.managedPaths.insert(workspace)
                } else {
                    result.invalidOutputThreads.insert(id)
                }
            }
        }
        return result
    }

    private static func outputWorkspace(_ output: String) -> String? {
        guard output.hasPrefix("/"), URL(fileURLWithPath: output).lastPathComponent == "outputs" else { return nil }
        return ProjectAssociation.canonicalFolder(URL(fileURLWithPath: output).deletingLastPathComponent().path)
    }

    /// Codex creates split workspaces at <configured container>/<date>/<generated name>/{work,outputs}.
    /// The container can be customized. Learn it from confirmed output paths.
    static func splitWorkspaceContainer(_ workspace: String) -> String? {
        let url = URL(fileURLWithPath: workspace, isDirectory: true)
        let date = url.deletingLastPathComponent()
        guard date.lastPathComponent.wholeMatch(of: #/[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])/#) != nil,
              url.lastPathComponent.wholeMatch(of: #/[a-z0-9][a-z0-9-]*/#) != nil else { return nil }
        return date.deletingLastPathComponent().path
    }

    /// Used only for a trust entry with no other project evidence. Old trust entries can outlive both
    /// the thread and its output mapping. Check the two directories Codex created, without walking them.
    static func isUnmappedSplitWorkspace(_ path: String, in containers: Set<String>) -> Bool {
        guard !containers.isEmpty, let container = splitWorkspaceContainer(path), containers.contains(container) else { return false }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        guard !FS.isSymlink(folder), !FS.isSymlink(folder.deletingLastPathComponent()),
              let entries = GuardedIO.listDirectory(folder, includeHidden: true).urls else { return false }
        let contents = entries.filter { $0.lastPathComponent != ".DS_Store" }
        guard Set(contents.map(\.lastPathComponent)) == ["work", "outputs"] else { return false }
        return contents.allSatisfy { url in
            let type = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return type?.isDirectory == true && type?.isSymbolicLink == false
        }
    }

    private mutating func addRoot(_ raw: String, to id: String) {
        guard let path = ProjectAssociation.canonicalFolder(raw) else { invalidRoots.insert(id); return }
        roots[id, default: []].insert(path)
        registeredPaths.insert(path)
    }

    static let settingsDatabaseName = ".codex-global-state.sqlite"

    private static func readGlobal(home: URL) -> Self {
        let store = home.appending(path: settingsDatabaseName)
        if FS.exists(store) {
            // SQLite takes over from JSON at migration. Mixing in the frozen JSON can undo a later
            // reassignment or resurrect a deleted mapping. One statement reads a consistent snapshot.
            let fields = Global.Field.allCases.map(\.rawValue)
            let slots = Array(repeating: "?", count: fields.count).joined(separator: ", ")
            let sql = """
                SELECT json_group_object(key, json(value)) AS metadata FROM settings
                WHERE scope = 'global' AND (key IN (\(slots)) OR key GLOB ?)
                """
            switch SQLite.read(path: store.path, sql: sql, binds: fields + [Global.ownerOutputPrefix + "?*"]) {
            case .success(let rows):
                guard let json = rows.first?["metadata"] as? String else { return Self(globalState: .unsupported) }
                return decode(Data(json.utf8))
            case .failure(let error):
                return Self(globalState: error.code & 0xff == SQLITE_ERROR ? .unsupported : .unreadable)
            }
        }
        let file = home.appending(path: ".codex-global-state.json")
        guard FS.exists(file) else { return Self(globalState: .missing) }
        guard FS.fileSize(file) <= 8_000_000 else { return Self(globalState: .unsupported) }
        guard let data = FS.readData(file) else { return Self(globalState: .unreadable) }
        return decode(data)
    }

    static func read(home: URL, threads: [CodexSessions.Thread], databaseFailed: Bool = false) -> Self {
        var result = readGlobal(home: home)
        result.threadProjects = Dictionary(threads.compactMap { thread in thread.projectId.map { (thread.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let db = home.appending(path: "state_5.sqlite")
        if databaseFailed { result.databaseState = .unreadable; return result }
        guard FS.exists(db) else { return result }
        switch SQLite.read(path: db.path, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('projects','project_roots')") {
        case .failure: result.databaseState = .unreadable
        case .success(let tables):
            guard tables.count == 2 else {
                result.databaseState = tables.isEmpty ? .absent : .unsupported
                return result
            }
            switch SQLite.read(path: db.path, sql: "SELECT p.id, r.path FROM projects p LEFT JOIN project_roots r ON r.project_id = p.id") {
            case .failure: result.databaseState = .unreadable
            case .success(let rows):
                result.databaseState = .available
                // Current database roots replace legacy roots for the same ID, including an empty root list.
                let ids = Set(rows.compactMap { $0["id"] as? String })
                for id in ids { result.roots[id] = []; result.invalidRoots.remove(id) }
                for row in rows {
                    guard let id = row["id"] as? String else { result.databaseState = .unsupported; continue }
                    if let path = row["path"] as? String { result.addRoot(path, to: id) }
                }
            }
        }
        result.registeredPaths = Set(result.roots.values.flatMap { $0 })
        return result
    }

    mutating func reconcileRegistry(with index: inout SessionIndex) {
        // Trust config outlives the history window. Remember corroborated storage even when its
        // conversation is no longer indexed, and retire it when the provider registers a real workspace.
        managedPaths.formUnion(index.managedProjectPaths)
        if globalState.issue == nil, databaseState.issue == nil {
            index.registeredCodexProjectPaths = registeredPaths
        } else if let lastRegistry = index.registeredCodexProjectPaths {
            // A partial read can confirm a registration but cannot establish that an old one was removed.
            registeredPaths.formUnion(lastRegistry)
            index.registeredCodexProjectPaths = registeredPaths
        }
        index.managedProjectPaths = managedPaths.subtracting(registeredPaths)
    }

    func resolve(_ session: SessionRecord, previous: ProjectAssociation? = nil) -> ProjectAssociation {
        let id = session.sessionId
        let workingPath = ProjectAssociation.canonicalFolder(session.projectPath)
        let managed = workingPath.map {
            (managedPaths.contains($0) || previous?.managedWorkingDirectory == true) && !registeredPaths.contains($0)
        } ?? false
        func unknown(_ reason: String, evidence: ProjectAssociation.Evidence = .membership) -> ProjectAssociation {
            ProjectAssociation(location: .unknown, evidence: evidence, issue: reason, managedWorkingDirectory: managed)
        }
        func unavailable(_ reason: String) -> ProjectAssociation {
            if var old = previous, old.location != .unknown, !(managed && old.evidence == .workingDirectory) {
                old.isStale = true; old.issue = reason
                old.managedWorkingDirectory = managed
                return old
            }
            return unknown(reason, evidence: .unavailable)
        }
        if let host = hosts[id], host != "local" { return unknown("This conversation belongs to a remote workspace.") }
        let assignment = assignments[id]
        if let assignment, assignment.projectKind != "local" { return unknown("This conversation's project is not a local folder.") }
        let explicitNone = projectless.contains(id) || outputThreads.contains(id)
        if invalidOutputThreads.contains(id), !explicitNone {
            return unknown("The recorded output folder has an unsupported format.", evidence: .outputDirectory)
        }
        let ids = Set([threadProjects[id], assignment.map { migrated[$0.projectId] ?? $0.projectId }].compactMap { $0 })
        if !ids.isEmpty && explicitNone { return unknown("Codex recorded conflicting project and no-project associations.") }

        if globalState == .unreadable || globalState == .unsupported {
            return unavailable(globalState.issue!)
        }

        if !ids.isEmpty {
            if let issue = databaseState.issue { return unavailable(issue) }
            var candidates: Set<String> = []
            for project in ids {
                guard let paths = roots[project], !invalidRoots.contains(project), paths.count == 1 else {
                    return unknown("The recorded project could not be resolved to one local folder.")
                }
                candidates.formUnion(paths)
            }
            guard candidates.count == 1, let path = candidates.first else { return unknown("Codex recorded conflicting project folders.") }
            return ProjectAssociation(location: .folder(path), evidence: .membership, managedWorkingDirectory: managed)
        }
        if let issue = globalState.issue {
            // A CLI-only installation may never have an app metadata file. Existing cwd behavior remains valid.
            if globalState != .missing || previous?.hasIndependentEvidence == true || previous?.managedWorkingDirectory == true
                || session.source == "vscode" {
                return unavailable(issue)
            }
        }
        if let issue = databaseState.issue { return unavailable(issue) }
        if explicitNone {
            return ProjectAssociation(location: .noProject, evidence: projectless.contains(id) ? .projectless : .outputDirectory,
                                      managedWorkingDirectory: managed)
        }
        if globalState == .absent, previous?.hasIndependentEvidence == true || previous?.managedWorkingDirectory == true {
            return unavailable("Codex's project metadata no longer includes this association.")
        }
        if managed { return unknown("This is a managed working folder; no project association was recorded.", evidence: .unavailable) }
        return .workingDirectory(session.projectPath)
    }

    func applying(to records: [SessionRecord], previous: [SessionRecord]) -> [SessionRecord] {
        let prior = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return records.map { record in
            guard record.agent == .codex else { return record }
            var record = record
            var previous = prior[record.id]?.projectAssociation
            if ProjectAssociation.canonicalFolder(prior[record.id]?.projectPath ?? "") != ProjectAssociation.canonicalFolder(record.projectPath) {
                previous?.managedWorkingDirectory = false
            }
            record.projectAssociation = resolve(record, previous: previous)
            return record
        }
    }
}
