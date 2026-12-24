import Foundation
import MemoPierKit
import MemoPierWire

struct ProjectMemoryContextCost: Sendable {
    var tokens: Int
    var bytes: Int
    var units: Int
    var configuredTools: [MCPToolInfo]? = nil
    var helperPath: String? = nil
    var configuredAgents = Set<AgentKind>()
    func supports(_ server: MCPServerRecord) -> Bool {
        guard let helperPath, server.name == "memopier", server.enabled, configuredAgents.contains(server.agent), server.transport == .stdio,
            server.url == nil, server.envKeys.isEmpty, server.unresolvedEnvVars.isEmpty, server.headerKeys.isEmpty,
            let command = server.command, let resolved = server.resolvedCommand, server.commandFound,
            Wire.canonical(command) == Wire.canonical(helperPath), Wire.canonical(resolved) == Wire.canonical(helperPath) else { return false }
        let actor = server.agent.memoryActor
        // Other profiles, launch roots, read-only/no-digest flags and environment
        // overrides keep their actual Bench evidence (or unknown size).
        return server.args == ["memory", "mcp", "--project", "auto", "--actor", actor, "--profile", "agent"]
    }
    func sizingResult(server: MCPServerRecord, existing: MCPBenchResult?) -> MCPBenchResult? {
        guard supports(server), existing?.ok != false else { return nil }
        return sizingResult(serverID: server.id)
    }
    /// Size-only adapter for the forecaster's existing tool-selection machinery.
    /// It is never persisted as a Bench result or used as handshake/timing evidence.
    func sizingResult(serverID: String) -> MCPBenchResult? {
        guard let tools = configuredTools else { return nil }
        return MCPBenchResult(serverId: serverID, date: Date(), ok: true, error: nil,
            initializeMs: 0, toolsListMs: 0, totalMs: 0, toolCount: tools.count, resourceCount: 0, promptCount: 0,
            schemaBytes: tools.reduce(0) { $0 + $1.schemaBytes }, schemaTokensEstimate: tools.reduce(0) { $0 + $1.schemaTokensEstimate },
            serverName: "memopier", serverVersion: nil, protocolVersion: nil, tools: tools, stderrTail: "", resolvedCommand: nil)
    }
}
extension ProjectMemoryClient {
    func contextCosts(paths: [String] = [], knownScopes: [String: SessionMemoryScope]? = nil) throws -> [String: ProjectMemoryContextCost] {
        let allRegistered = try recoveryProjects()
        let projects = allRegistered.filter(\.enabled)
        let manager = manager()
        let workNotesOn = (try? manager.workNotesEnabled()) == true
        guard !projects.isEmpty || workNotesOn else { return [:] }
        let registered = projects.flatMap { $0.bindings.map(\.path) }
        let requested = Set(paths + registered)
        guard !requested.isEmpty else { return [:] }
        var scopes: [String: SessionMemoryScope]
        if let knownScopes {
            scopes = knownScopes
            for scope in knownScopes.values { scopes[scope.path] = scope }
            let missing = requested.filter { scopes[$0] == nil }
            if !missing.isEmpty {
                let remaining = try sessionScopes(records: [], paths: Array(missing))
                scopes.merge(remaining) { existing, _ in existing }
            }
        } else { scopes = try sessionScopes(records: [], paths: Array(requested)) }
        let access = memoryFolderAccess()
        let helper = helperPath()
        let projectsByID = Dictionary(allRegistered.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let registryStamp = MemoryFileStamp(manager.directory.appending(path: "projects.json"))
        let workNotesDBStamp = MemoryFileStamp(manager.workNotesFile)
        let workNotesWALStamp = MemoryFileStamp(manager.workNotesFile.path + "-wal")
        let workNoteStamp: [MemoryFileStamp?] = [
            registryStamp,
            workNotesDBStamp,
            workNotesWALStamp,
            MemoryFileStamp(manager.directory.appending(path: "work-notes.json")),
            MemoryFileStamp(manager.directory.appending(path: "worknotes.json")),
        ]
        func gitHeadStamp(for directory: String) -> MemoryFileStamp? {
            var dir = URL(fileURLWithPath: directory).standardizedFileURL
            for _ in 0..<64 {
                guard access.canRead(dir.path) else { return nil }
                let dotGit = dir.appending(path: ".git")
                var info = stat()
                if stat(dotGit.path, &info) == 0 {
                    if (info.st_mode & S_IFMT) == S_IFDIR {
                        return MemoryFileStamp(dotGit.appending(path: "HEAD"))
                    }
                    if (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0, info.st_size <= 4_096,
                       let data = try? Data(contentsOf: dotGit),
                       let first = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first,
                       first.hasPrefix("gitdir:") {
                        let raw = first.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !raw.isEmpty else { return nil }
                        let gitDir = raw.hasPrefix("/")
                            ? URL(fileURLWithPath: raw).standardizedFileURL
                            : dir.appending(path: raw).standardizedFileURL
                        guard access.canRead(gitDir.path) else { return nil }
                        return MemoryFileStamp(gitDir.appending(path: "HEAD"))
                    }
                    return nil
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { return nil }
                dir = parent
            }
            return nil
        }
        func projectForecastStamp(id: String, scopePath: String) -> [MemoryFileStamp?] {
            var stamps: [MemoryFileStamp?] = workNoteStamp + [MemoryFileStamp(scopePath), gitHeadStamp(for: scopePath)]
            var seen: Set<String> = []
            let relatedIDs = [id] + (projectsByID[id]?.includes ?? []).sorted()
            for relatedID in relatedIDs where seen.insert(relatedID).inserted {
                guard let project = projectsByID[relatedID] else { continue }
                stamps.append(MemoryFileStamp(project.root))
                stamps.append(gitHeadStamp(for: project.root))
                stamps.append(MemoryFileStamp(project.store + "/memopier.sqlite"))
                stamps.append(MemoryFileStamp(project.store + "/memopier.sqlite-wal"))
            }
            return stamps
        }
        var cachedWorkNoteAgents: Set<AgentKind>?
        func workNoteAgents() -> Set<AgentKind> {
            if let cachedWorkNoteAgents { return cachedWorkNoteAgents }
            let found = Set(AgentHost.allCases.filter { (try? manager.hasAgentConnection($0)) == true }.map(\.herdwayAgent))
            cachedWorkNoteAgents = found
            return found
        }
        var configuredByProject: [String: Set<AgentKind>] = [:]
        func configuredAgents(for id: String) throws -> Set<AgentKind> {
            if let cached = configuredByProject[id] { return cached }
            let found = Set(try manager.agentStatuses(id).filter { $0.configuration == "configured" }.map { $0.agent.herdwayAgent })
            configuredByProject[id] = found
            return found
        }
        var excludedByBinding: [String: Bool] = [:]
        func isWorkNotesExcluded(_ bindingPath: String) -> Bool {
            if let cached = excludedByBinding[bindingPath] { return cached }
            let excluded = (try? manager.workNotesExcluded(root: bindingPath)) != false
            excludedByBinding[bindingPath] = excluded
            return excluded
        }
        func decodeTools(_ definitions: [MemoryJSON]?) throws -> [MCPToolInfo]? {
            try definitions?.compactMap { definition -> MCPToolInfo? in
                guard let name = definition["name"]?.string else { return nil }
                let data = try Wire.encode(definition)
                return MCPToolInfo(name: name, description: definition["description"]?.string ?? "",
                                   schemaTokensEstimate: TokenEstimator.estimate(String(decoding: data, as: UTF8.self)), schemaBytes: data.count)
            }
        }
        var result: [String: ProjectMemoryContextCost] = [:]
        for path in requested {
            if let scope = scopes[path], scope.readable, let id = scope.projectID {
                let cacheKey = "\(id)|\(scope.path)"
                let stamp = projectForecastStamp(id: id, scopePath: scope.path)
                let entry: CachedContextForecast
                if let cached = projectForecastCache[cacheKey], cached.stamp == stamp, cached.access == access {
                    entry = cached
                } else {
                    guard let forecast = try? manager.contextForecast(project: id, path: scope.path, countTokens: { TokenEstimator.estimate($0) }) else {
                        projectForecastCache.removeValue(forKey: cacheKey)
                        continue
                    }
                    let tools = try decodeTools(forecast.tools)
                    entry = CachedContextForecast(stamp: stamp, access: access, tokens: forecast.tokens,
                                                  bytes: forecast.bytes, units: forecast.units, tools: tools)
                    projectForecastCache[cacheKey] = entry
                }
                let configured = try configuredAgents(for: id)
                result[path] = .init(tokens: entry.tokens, bytes: entry.bytes, units: entry.units,
                                     configuredTools: entry.tools, helperPath: helper, configuredAgents: configured)
            } else if workNotesOn, access.canRead(path) {
                let canonical = Wire.canonical(path)
                guard access.canRead(canonical),
                      let binding = try? WorkNoteRoot.resolve(canonical, home: manager.locations.home, canRead: access.canRead),
                      access.canRead(binding.path),
                      !isWorkNotesExcluded(binding.path) else { continue }
                let entry: CachedContextForecast
                if let cached = workNoteForecastCache[binding.path], cached.stamp == workNoteStamp, cached.access == access {
                    entry = cached
                } else {
                    var longest = ""
                    var definitions: [MemoryJSON]?
                    for actor in AgentHost.allCases.map(\.rawValue) {
                        let connection = MemoryConnection(locations: manager.locations, path: canonical, actor: actor,
                                                          project: MemoryConnection.automatic, profile: .agent)
                        if definitions == nil { definitions = (try? connection.agentToolDefinitions())?.array }
                        if let text = try? connection.startupText(), text.utf16.count > longest.utf16.count {
                            longest = text
                        }
                    }
                    guard let definitions, !definitions.isEmpty, let tools = try decodeTools(definitions) else {
                        workNoteForecastCache.removeValue(forKey: binding.path)
                        continue
                    }
                    let tokens = longest.isEmpty ? 0 : TokenEstimator.estimate(longest)
                    entry = CachedContextForecast(stamp: workNoteStamp, access: access, tokens: tokens,
                                                  bytes: longest.utf8.count, units: longest.utf16.count, tools: tools)
                    workNoteForecastCache[binding.path] = entry
                }
                result[path] = .init(tokens: entry.tokens, bytes: entry.bytes, units: entry.units,
                                     configuredTools: entry.tools, helperPath: helper, configuredAgents: workNoteAgents())
            }
        }
        return result
    }
}
