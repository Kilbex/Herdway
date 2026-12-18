import Foundation
import MemoPierKit
import MemoPierWire

struct MemoryFileStamp: Equatable, Sendable {
    var inode: UInt64
    var seconds: Int
    var nanoseconds: Int
    var bytes: Int64

    init?(_ file: URL) {
        var info = stat()
        guard stat(file.path, &info) == 0 else { return nil }
        inode = UInt64(info.st_ino)
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
        bytes = info.st_size
    }

    init?(_ path: String) {
        self.init(URL(fileURLWithPath: path))
    }
}

/// Thin Herdway adapter. The engine owns identity, policy, storage and every mutation.
/// All blocking disk/Git work stays on this actor, never the UI actor; no Store is retained.
actor ProjectMemoryClient {
    struct CachedContextForecast: Sendable {
        var stamp: [MemoryFileStamp?]
        var access: MemoryFolderAccess
        var tokens: Int
        var bytes: Int
        var units: Int
        var tools: [MCPToolInfo]?
    }

    var scopeCache = SessionScopeCache()
    var scopeFolderAccess: MemoryFolderAccess?
    var projectForecastCache: [String: CachedContextForecast] = [:]
    var workNoteForecastCache: [String: CachedContextForecast] = [:]
    private let folderProbe: FolderAccessProbe
    private let locations: Locations
    private let helper: String
    private let agentEnvironment: [String: String]?

    func invalidateDerivedCaches() {
        projectForecastCache.removeAll(keepingCapacity: true)
        workNoteForecastCache.removeAll(keepingCapacity: true)
    }

    init(home: URL? = nil, helper: String? = nil, agentEnvironment: [String: String]? = nil,
         folderProbe: FolderAccessProbe = .shared) {
        locations = Locations(home: home ?? FS.applicationSupportOverride?.appending(path: "memory-home"))
        self.helper = helper ?? Bundle.main.bundleURL.appending(path: "Contents/MacOS/memopier").path
        self.agentEnvironment = agentEnvironment
        self.folderProbe = folderProbe
    }

    func memoryFolderAccess() -> MemoryFolderAccess {
        MemoryFolderAccess(home: locations.home.path, states: folderProbe.snapshot())
    }

    func manager() -> ProjectManager {
        // Resolve on this actor, using the same cached login-shell locations as the
        // scanner. Finder-launched apps do not inherit shell-only CODEX_HOME overrides.
        let environment = agentEnvironment ?? (locations.isCurrentUserHome
            ? LoginEnvironment.shared.locations.overrides : nil)
        return ProjectManager(locations: Locations(home: locations.home, data: locations.data,
                                                   agentEnvironment: environment))
    }
    func helperPath() -> String { helper }

    func snapshot(path: String) throws -> ProjectMemorySnapshot {
        let manager = manager()
        // Merely opening Projects must not register anything or create control files.
        guard FileManager.default.fileExists(atPath: manager.directory.appending(path: "projects.json").path),
              let project = try manager.project(at: path) else {
            return ProjectMemorySnapshot(project: nil, agents: [], bindingStatus: nil)
        }
        let inspected = try manager.inspect(project.id)["projects"]?.array?.first
        return ProjectMemorySnapshot(project: project, agents: try manager.agentStatuses(project.id),
                                     bindingStatus: inspected?["binding_status"]?.string,
                                     usage: inspected?["binding_status"]?.string == "valid" ? try manager.usage(project.id) : nil,
                                     deliverySince: Dictionary(uniqueKeysWithValues: try AgentHost.allCases.map { agent in
                                         (agent.herdwayAgent.rawValue, max(project.enabledAt ?? 0, try manager.connectionAppliedAt(agent) ?? 0))
                                     }), included: inspected?["included"]?.array ?? [],
                                     reviewCount: project.enabled && inspected?["binding_status"]?.string == "valid"
                                        ? try manager.reviewQueue(project.id, path: path)["items"]?.array?.count : nil)
    }

    func setEnabled(path: String, enabled: Bool) throws -> ProjectMemorySnapshot {
        let manager = manager()
        defer {
            scopeCache.invalidate()
            invalidateDerivedCaches()
        }
        let current = try manager.project(at: path)
        if let current {
            _ = try manager.setEnabled(current.id, enabled: enabled)
        } else if enabled {
            let registered = try manager.register(root: path)
            _ = try manager.setEnabled(registered.id, enabled: true)
        }
        return try snapshot(path: path)
    }

    func execute(path: String, operation: String, parameters: [String: MemoryJSON] = [:],
                         mutation: Bool = false) throws -> MemoryJSON {
        guard let project = try manager().project(at: path) else {
            throw ProjectMemoryFailure(code: "project_disabled", message: "Enable Project Memory first.")
        }
        let connection = MemoryConnection(locations: locations, path: path, actor: "user", project: project.id)
        let response = connection.execute(MemoryRequest(operation: operation,
                                                        requestID: mutation ? UUID().uuidString : nil,
                                                        parameters: parameters))
        guard response.ok, let result = response.result else {
            let error = response.error
            throw ProjectMemoryFailure(code: error?.code ?? "storage_error", message: error?.message ?? "Memory is unavailable.")
        }
        if mutation { invalidateDerivedCaches() }
        return result
    }

    func memory(path: String, reference: String) throws -> ProjectMemoryItem {
        let parts = reference.split(separator: "@")
        guard parts.count == 2, let version = Int(parts[1]), version > 0 else { throw ProjectMemoryFailure(code: "invalid_reference", message: "Invalid reference.") }
        func load(_ path: String) throws -> ProjectMemoryItem {
            let result = try execute(path: path, operation: "get", parameters: ["refs": .array([.object([
                "kind": .string("memory"), "id": .string(String(parts[0])), "version": .number(Double(version))])]),
                "max_bytes": .number(262_144), "max_tokens": .number(65_536)])
            guard let value = result["items"]?.array?.first else { throw ProjectMemoryFailure(code: "budget_too_small", message: "This memory is too large to display.") }
            var item = try ProjectMemoryItem(value)
            item.projectPath = path
            return item
        }
        do { return try load(path) }
        catch let error as ProjectMemoryFailure where error.code == "not_found" { }
        // Agent recall can return a direct include's reference. Resolve that same set
        // for the owner, retaining the owning path for evidence and subsequent edits.
        let manager = manager()
        if let own = try manager.project(at: path) {
            for member in own.includes ?? [] {
                guard let inspected = (try? manager.inspect(member))?["projects"]?.array?.first,
                      inspected["enabled"] == .bool(true), inspected["binding_status"] == .string("valid"),
                      let memberPath = inspected["root"]?.string else { continue }
                do { return try load(memberPath) }
                catch let error as ProjectMemoryFailure where error.code == "not_found" { }
            }
        }
        throw ProjectMemoryFailure(code: "not_found", message: "Memory was not found in this project's readable stores.")
    }

    func activity(path: String, since: Double) throws -> [MemoryJSON] {
        try Task.checkCancellation()
        let manager = manager()
        // Reached by selecting any session. No registry, no activity — and no lock file made by asking.
        guard FileManager.default.fileExists(atPath: manager.directory.appending(path: "projects.json").path),
              let project = try manager.project(at: path) else { return [] }
        var events: [MemoryJSON] = [], after = 0
        while true {
            try Task.checkCancellation()
            let page = try manager.activity(project.id, since: since, after: after, limit: 500)
            events += page["items"]?.array ?? []
            guard page["more"] == .bool(true), let next = page["after"]?.nonnegativeInteger, next > after else { break }
            after = next
        }
        return events
    }

    func memories(path: String, query: String, source: String, offset: Int = 0) throws -> ProjectMemoryPage {
        var parameters: [String: MemoryJSON] = ["limit": .number(25), "max_bytes": .number(65_536), "max_tokens": .number(16_384)]
        if !source.isEmpty { parameters["authors"] = .array([.string(source)]) }
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if searching {
            parameters["query"] = .string(query)
            parameters["states"] = .array(["approved", "legacy_active", "candidate", "retired"].map(MemoryJSON.string))
            parameters["include_expired"] = .bool(true)
        } else {
            parameters["offset"] = .number(Double(offset))
        }
        let result = try execute(path: path, operation: searching ? "search" : "list", parameters: parameters)
        let items = try (result["items"]?.array ?? []).map(ProjectMemoryItem.init)
        return ProjectMemoryPage(items: items, nextOffset: result["next_offset"]?.nonnegativeInteger,
                                 total: result["total"]?.nonnegativeInteger, searching: searching)
    }

    func detail(path: String, item: ProjectMemoryItem) throws -> ProjectMemoryItem {
        let result = try execute(path: path, operation: "get", parameters: [
            "refs": .array([item.reference]), "max_bytes": .number(262_144), "max_tokens": .number(65_536)
        ])
        guard let value = result["items"]?.array?.first else {
            throw ProjectMemoryFailure(code: "budget_too_small", message: "This memory is too large to display.")
        }
        return try ProjectMemoryItem(value)
    }

    func save(path: String, item: ProjectMemoryItem?, summary: String, content: String) throws {
        var parameters: [String: MemoryJSON] = ["summary": .string(summary), "content": .string(content)]
        if let item {
            parameters["id"] = .string(item.id)
            parameters["expected_version"] = .number(Double(item.version))
            parameters["reason"] = .string("Edited by the user in Herdway.")
        } else {
            parameters["kind"] = .string("fact")
            parameters["applicability"] = .object(["scope": .string("project")])
            parameters["sources"] = .array([.object(["content": .string(summary + "\n" + content),
                                                    "origin": .string("User entered in Herdway")])])
            parameters["publish"] = .bool(true)
            parameters["reason"] = .string("Explicitly saved by the user in Herdway.")
        }
        _ = try execute(path: path, operation: item == nil ? "remember" : "edit", parameters: parameters, mutation: true)
    }

    func evidence(path: String, item: ProjectMemoryItem) throws -> String {
        guard !item.evidence.isEmpty else { return "No evidence snapshots were recorded for this imported memory." }
        let result = try execute(path: path, operation: "expand", parameters: [
            "refs": .array(Array(item.evidence.prefix(16))), "max_bytes": .number(131_072), "max_tokens": .number(16_384)
        ])
        let items = result["items"]?.array ?? []
        let text = items.map { value in
            let ref = value["ref"]
            let version = ref?["version"]?.nonnegativeInteger.map { "@\($0)" } ?? ""
            let heading = (ref?["id"]?.string ?? "Evidence") + version
            return heading + "\n" + [value["assertion"]?.string, value["content"]?.string].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
        return "Stored snapshots; verify against current files.\n\n" + text
            + (items.count < item.evidence.count ? "\n\nSome evidence exceeds this view's budget. Exact references remain in MemoPier." : "")
    }

    func setMemoryEnabled(path: String, item: ProjectMemoryItem, enabled: Bool) throws {
        _ = try execute(path: path, operation: enabled ? "restore" : "retire", parameters: [
            "id": .string(item.id), "expected_version": .number(Double(item.version)),
            "reason": .string(enabled ? "Restored by the user in Herdway." : "Disabled by the user in Herdway.")
        ], mutation: true)
    }

    func approve(path: String, item: ProjectMemoryItem) throws {
        _ = try execute(path: path, operation: "edit", parameters: [
            "id": .string(item.id), "expected_version": .number(Double(item.version)),
            "reason": .string("Approved for session startup by the user in Herdway.")
        ], mutation: true)
    }

    func importFolders(path: String) throws -> [ClaudeImportFolder] {
        guard let project = try manager().project(at: path) else {
            throw ProjectMemoryFailure(code: "project_disabled", message: "Enable Project Memory first.")
        }
        return try manager().claudeImportFolders(project.id)
    }

    func importClaude(path: String, folders: [String], publish: Bool) throws -> MemoryJSON {
        guard !folders.isEmpty, let project = try manager().project(at: path) else {
            throw ProjectMemoryFailure(code: "invalid_request", message: "Choose at least one Claude memory folder.")
        }
        defer { invalidateDerivedCaches() }
        return try manager().importClaudeMemory(project.id, folders: folders, publish: publish)
    }

    func connectionPreview(path: String, agent: AgentHost, disconnect: Bool = false, digestHook: Bool = false) throws -> MemoryConnectionPlan {
        let project = path.isEmpty ? nil : try manager().project(at: path)
        return try manager().previewConnection(project?.id ?? "", agent: agent, binary: helper, disconnect: disconnect, digestHook: digestHook)
    }

    func applyConnection(_ plan: MemoryConnectionPlan) throws -> String? {
        defer { invalidateDerivedCaches() }
        return try manager().applyConnection(plan)
    }
    func undoConnection(_ receipt: String) throws {
        defer { invalidateDerivedCaches() }
        try manager().undoConnection(receipt)
    }
    func lastConnectionReceipt(agent: AgentHost) throws -> String? { try manager().lastConnectionReceipt(agent) }

    func exportMemory(path: String, destination: URL) throws -> MemoryBackupInfo {
        guard let project = try manager().project(at: path) else {
            throw ProjectMemoryFailure(code: "project_disabled", message: "This project has no registered memory store.")
        }
        return try manager().exportMemory(project.id, to: destination.path)
    }

    func recoveryProjects() throws -> [ManagedProject] {
        let manager = manager()
        guard FileManager.default.fileExists(atPath: manager.directory.appending(path: "projects.json").path) else { return [] }
        return try manager.registeredProjects()
    }

    func recoveryPreview(project: String, destination: String, backup: String?, adoptCopy: Bool) throws -> MemoryRecoveryPlan {
        if project.isEmpty, let backup { return try manager().previewBackupRestore(root: destination, backup: backup) }
        return try manager().previewRecovery(project, root: destination, backup: backup, adoptCopy: adoptCopy)
    }
    func applyRecovery(_ plan: MemoryRecoveryPlan) throws -> ManagedProject {
        defer {
            scopeCache.invalidate()
            invalidateDerivedCaches()
        }
        return try manager().applyRecovery(plan)
    }

    func connectionSteps(path: String) throws -> String {
        let registered = path.isEmpty ? nil : try manager().project(at: path)
        guard let project = registered else {
            return AgentHost.allCases.map { agent in
                do {
                    let plan = try manager().previewConnection(agent: agent, binary: helper, digestHook: agent != .claudeCode)
                    return agent.displayName + "\n" + plan.preview + "\n" + plan.warnings.joined(separator: "\n")
                } catch { return agent.displayName + ": " + error.localizedDescription }
            }.joined(separator: "\n\n")
        }
        let result = try manager().agents(project.id, binary: helper)
        let plans = result["plans"]?.array ?? []
        func shell(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let claude = plans.first { $0["agent"]?.string == "claude-code" }
        let codex = plans.first { $0["agent"]?.string == "codex" }
        let configFile = codex?["config_file"]?.string.map(FS.abbreviate) ?? "~/.codex/config.toml"
        let hooksFile = codex?["hooks_file"]?.string.map(FS.abbreviate) ?? "~/.codex/hooks.json"
        let command = claude?["command"]?.array?.compactMap(\.string).map(shell).joined(separator: " ") ?? ""
        let hook = codex?["hooks_json_session_start"].map { value in
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        } ?? ""
        let antigravity: String
        do { antigravity = try manager().previewConnection(project.id, agent: .antigravity, binary: helper, digestHook: true).preview }
        catch { antigravity = error.localizedDescription }
        return """
        Keep Herdway in its installed location before connecting agents. These steps use its bundled MemoPier helper.

        Claude Code — run in Terminal:
        \(command)

        Codex — merge this table into \(configFile) (preserve your other settings):
        \(codex?["config_toml"]?.string ?? "")

        Optional Codex startup digest — add this group to hooks.SessionStart in \(hooksFile), then approve it once in Codex /hooks:
        \(hook)

        Antigravity — review these exact connection and startup-hook changes:
        \(antigravity)

        Start a new agent session in your working folder, then Recheck in Settings. Saved settings and observed reads are shown separately. Antigravity CLI can read reports; the App cannot yet bind its report reader to the working folder.
        """
    }
}
