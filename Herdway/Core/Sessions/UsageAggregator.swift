import Foundation

/// Merges usage evidence from agent state files and indexed sessions, then stamps it onto inventory records.
enum UsageAggregator {
    /// `claude` is a parameter so a fixture can supply the state file's counters. Read from the real
    /// `~/.claude.json`, a test's skill named like a real one merged in that skill's live `lastUsedAt`, and
    /// `lastUsedIsTheNewestSession` failed on any Mac where `dataviz` had been used within the day.
    static func aggregate(sessions: SessionIndex, inventory: Inventory, claude: ClaudeConfig = ClaudeConfig()) -> UsageSignals {
        var u = UsageSignals()
        func ms(_ v: Any?) -> Date? {
            guard let v, let value = ["timestamp": v].double("timestamp"), value.isFinite else { return nil }
            return Date(timeIntervalSince1970: value / 1000)
        }
        for (name, d) in claude.skillUsage {
            guard let count = d.int("usageCount"), count >= 0 else { continue }
            u.skillEvidence.append(SkillUse(agent: .claude, name: name, source: .nativeCounter,
                                           count: count, last: ms(d["lastUsedAt"])))
        }
        // Only Claude's reader currently extracts a complete family of skill invocation events.
        // Other tools with no extracted events have unavailable usage, not measured zero.
        let supported = Set([AgentKind.claude]).union(sessions.sessions.filter { !$0.skillsInvoked.isEmpty }.map(\.agent))
        for agent in supported {
            let records = sessions.sessions.filter { $0.agent == agent }
            let coverage = sessions.coverage[agent]
            u.skillCoverage[agent] = SkillUsageCoverage(sessions: records.count, requestedDays: sessions.requestedHistoryDays,
                incomplete: coverage == nil || coverage?.readShortfall != nil || (coverage?.filesSkipped ?? 0) > 0
                    || records.contains { !$0.transcriptFullyParsed },
                oldest: records.compactMap(\.startedAt).min(), newest: records.compactMap { $0.endedAt ?? $0.startedAt }.max())
        }
        for (id, d) in claude.pluginUsage { u.pluginUsage[id] = (d.int("usageCount") ?? 0, ms(d["lastUsedAt"])) }
        for (name, v) in claude.agentLastUsed { u.agentUsage[UsageSignals.agentKey(agent: .claude, name: name)] = (0, ms(v)) }

        // A configured name can itself contain the tool separator. Antigravity's older direct names
        // use a single underscore; its generic dispatcher and the other agents use a double underscore.
        let namesWithSeparators = Dictionary(grouping: inventory.mcpServers, by: \.agent).mapValues { servers in
            let separator = servers.first?.agent == .antigravity ? "_" : "__"
            return Set(servers.flatMap { UsageSignals.mcpNames(for: $0) }.filter { $0.contains(separator) || $0.hasSuffix("_") })
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
        }

        struct SkillKey: Hashable { var agent: AgentKind; var name: String; var project: String? }
        var sessionSkills: [SkillKey: SkillUse] = [:]
        for s in sessions.sessions {
            let when = s.endedAt ?? s.startedAt
            for (skill, n) in s.skillsInvoked where n > 0 {
                let key = SkillKey(agent: s.agent, name: skill, project: s.projectPath.isEmpty ? nil : s.projectPath)
                var entry = sessionSkills[key] ?? SkillUse(agent: s.agent, name: skill, source: .indexedSessions,
                    count: 0, last: nil, project: key.project)
                entry.count = SkillUsageSummary.adding(entry.count, n)
                entry.last = later(entry.last, when)
                entry.first = [entry.first, s.startedAt].compactMap { $0 }.min()
                sessionSkills[key] = entry
            }
            // Keyed by agent as well as name, like the servers below: Claude Code's `subagent_type` and Codex's `agent_type` are
            // different namespaces, and a `reviewer` in both used to show the sum of both agents' runs on each row.
            for (agent, n) in s.agentsSpawned {
                let key = UsageSignals.agentKey(agent: s.agent, name: agent)
                let e = u.agentUsage[key] ?? (0, nil)
                u.agentUsage[key] = (e.count + n, later(e.last, when))
            }
            // And the commands, for the same reason: a `/review` run seven times in Claude Code showed 7 beside a Codex prompt
            // and a Cursor command of that name, neither of which had run.
            for (cmd, n) in s.commandsInvoked {
                let key = UsageSignals.agentKey(agent: s.agent, name: cmd)
                let e = u.commandUsage[key] ?? (0, nil)
                u.commandUsage[key] = (e.count + n, later(e.last, when))
            }
            for (tool, n) in s.toolCalls where tool.hasPrefix("mcp__") || (s.agent == .antigravity && tool.hasPrefix("mcp_")) {
                let delimiter = tool.hasPrefix("mcp__") ? "__" : "_"
                let rest = String(tool.dropFirst(3 + delimiter.count))
                // The configured names first: `GitHub (work)` is called as `mcp__GitHub__work___create_issue`, and splitting
                // at the first `__` credited the calls to a server named `GitHub`, which it also left showing none.
                let server = namesWithSeparators[s.agent]?.first { rest.hasPrefix($0 + delimiter) }
                    ?? rest.components(separatedBy: delimiter).first ?? ""
                // Keyed by agent as well as name: a `github` server configured for both Claude Code and
                // Codex used to show the sum of both agents' calls on each row.
                let key = UsageSignals.mcpKey(agent: s.agent, name: server)
                var e = u.mcpUsage[key] ?? MCPUsageStat()
                e.calls += n
                let chars = s.toolResultChars[tool] ?? 0
                let results = s.toolResultCount[tool] ?? 0
                e.chars += chars
                e.results += results
                // Converted here, once, at the ratio measured for this tool. The MCP page used to divide by
                // four on its own and so reported about half of what the Overview card is now showing for the
                // very same output.
                e.tokens += sessions.toolCalibration.tokens(chars: chars, results: results, tool: tool)
                e.errors += s.toolErrors[tool] ?? 0
                e.timeouts += s.toolTimeouts[tool] ?? 0
                e.last = later(e.last, when)
                u.mcpUsage[key] = e
            }
        }
        u.skillEvidence += sessionSkills.values.sorted {
            ($0.agent.rawValue, $0.name, $0.project ?? "") < ($1.agent.rawValue, $1.name, $1.project ?? "")
        }
        return u
    }

    private static func later(_ a: Date?, _ b: Date?) -> Date? {
        switch (a, b) { case (nil, nil): nil; case (let x?, nil): x; case (nil, let y?): y; case (let x?, let y?): max(x, y) }
    }

    static func apply(usage u: UsageSignals, to inv: Inventory) -> Inventory {
        var inv = inv
        inv.skills = SkillUsageAttribution.apply(u, to: inv.skills)
        inv.subagents = inv.subagents.map { a in
            var a = a
            // Claude Code names a plugin's agent `<plugin>[:<folder>…]:<name>` and records its runs under that, so the bare name
            // never matched: every plugin agent read 0 runs and no last-used date. Skills already fall back the same way.
            // Nor is the bare name ever a Claude plugin agent's own: it is a personal agent of that name, whose runs —
            // the larger count winning — were shown as the plugin agent's, and kept an unused one off the Doctor's list.
            let bareIsOwn = !(a.agent == .claude && a.pluginId != nil)
            var entries = [bareIsOwn ? u.agentUsage[UsageSignals.agentKey(agent: a.agent, name: a.name)] : nil].compactMap { $0 }
            if let plugin = a.pluginId?.split(separator: "@").first.map(String.init), !plugin.isEmpty {
                let prefix = UsageSignals.agentKey(agent: a.agent, name: plugin + ":"), suffix = ":" + a.name
                entries += u.agentUsage.filter { $0.key.hasPrefix(prefix) && $0.key.hasSuffix(suffix) }.map(\.value)
            }
            if let count = entries.map(\.count).max() {
                a.usageCount = count
                a.lastUsed = entries.compactMap(\.last).max()
            }
            return a
        }
        inv.commands = inv.commands.map { c in
            var c = c
            // Claude records a plugin command as /plugin:command. A bare name belongs to a separate command.
            let name = c.agent == .claude ? ClaudeSkillListing.listingName(c) : c.name
            if let e = u.commandUsage[UsageSignals.agentKey(agent: c.agent, name: name)]
                ?? u.commandUsage[UsageSignals.agentKey(agent: c.agent, name: name.replacingOccurrences(of: ":", with: "/"))] { c.usageCount = e.count }
            return c
        }
        inv.mcpServers = inv.mcpServers.map { m in
            var m = m
            if let e = UsageSignals.mcpKeys(for: m).lazy.compactMap({ u.mcpUsage[$0] }).first {
                m.usageCount = e.calls; m.outputCharsTotal = e.chars; m.outputTokensTotal = e.tokens; m.outputResults = e.results
                m.lastUsed = e.last; m.errorCount = e.errors; m.timeoutCount = e.timeouts
            }
            return m
        }
        inv.plugins = inv.plugins.map { p in
            var p = p
            if let e = u.pluginUsage[p.identifier] { p.usageCount = max(p.usageCount, e.count); p.lastUsed = e.last ?? p.lastUsed }
            return p
        }
        return inv
    }
}

/// Builds the project list from every agent's evidence.
enum ProjectAssembler {
    /// The one spelling of a project path the list is keyed by. Session records keep the agent's own `cwd`
    /// (`/private/tmp/x`, a trailing slash), so anything that compares a record with a `ProjectRecord.path`
    /// has to normalise the same way or the tile counts sessions the detail pane then cannot find.
    static func normalize(_ p: String) -> String {
        // No folder is no project. `URL(fileURLWithPath: "")` is the process's working directory — "/" for an app
        // opened from Finder — so every `!project.isEmpty` guard after this let the records with no folder (92 % of
        // Codex sessions once reached the cache without one) pile up under "/" or wherever Herdway was started.
        guard p.contains(where: { !$0.isWhitespace }) else { return "" }
        var path = URL(fileURLWithPath: FS.expandTilde(p)).standardizedFileURL.path
        // `/private/tmp` and `/tmp` are one folder; agents record whichever spelling their process started in.
        for prefix in ["/private/tmp", "/private/var", "/private/etc"] where path == prefix || path.hasPrefix(prefix + "/") {
            path = String(path.dropFirst("/private".count))
        }
        return path
    }

    /// Whether an inventory record belongs to `project`.
    ///
    /// A record carries the path the scan walked, which is `standardizedFileURL` of the spelling an agent's
    /// own config used; `ProjectRecord.path` is that path with the `/private` prefix macOS hides dropped as
    /// well. Only that prefix can make the two differ, and it does: `~/.claude.json` and `~/.codex/config.toml`
    /// on this Mac both hold `/private/tmp/…` and `/private/var/folders/…` projects. An exact compare reported
    /// every one of them as having no local skills, agents, commands, hooks, MCP servers or instruction files,
    /// and left their context preflight with nothing but the vendor baseline. The prefix test is what keeps the
    /// normalisation — which allocates a URL — off the path for the records that cannot need it.
    static func matches(_ recordPath: String?, project: String) -> Bool {
        guard let recordPath else { return false }
        if recordPath == project { return true }
        return recordPath.hasPrefix("/private/") && normalize(recordPath) == project
    }
    static func assemble(inventory inv: Inventory, sessions: SessionIndex, includeTemporary: Bool,
                         claude: ClaudeConfig = ClaudeConfig(), codex: CodexConfig = CodexConfig()) -> [ProjectRecord] {
        var map: [String: ProjectRecord] = [:]
        let norm = Self.normalize
        let associatedRoots = Set(sessions.sessions.compactMap(\.associatedProjectPath))
        let managedRoots = sessions.managedProjectPaths.union(sessions.sessions.filter { $0.projectAssociation?.managedWorkingDirectory == true }
            .map { norm($0.projectPath) }).subtracting(associatedRoots)
        let configured = Set(codex.allProjects.map(norm))
        let trusted = Set(codex.trustedProjects.map(norm))
        func makeProject(_ path: String) -> ProjectRecord {
            let url = URL(fileURLWithPath: path)
            return ProjectRecord(path: path, name: url.lastPathComponent.isEmpty ? path : url.lastPathComponent,
                                 exists: FS.isDirectory(url), isGitRepo: FS.exists(url.appending(path: ".git")),
                                 agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0,
                                 localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                                 hasProjectMCPJson: FS.exists(url.appending(path: ".mcp.json")), lastUsed: nil)
        }
        // Count each item as we discover its project. The dictionary creates the row and probes
        // the filesystem only once, even when several agents use different spellings of the path.
        func add(_ p: String?, update: (inout ProjectRecord) -> Void = { _ in }) {
            guard let p else { return }
            let path = map[p] == nil ? norm(p) : p
            guard !path.isEmpty, !managedRoots.contains(path) else { return }
            update(&map[path, default: makeProject(path)])
        }
        for p in claude.projectEntries.keys { add(p) }
        for path in associatedRoots { add(path) }
        for s in inv.skills { add(s.projectPath) { $0.localSkillCount += 1 } }
        for s in inv.subagents { add(s.projectPath) { $0.localAgentCount += 1 } }
        for s in inv.commands { add(s.projectPath) { $0.localCommandCount += 1 } }
        for s in inv.hooks { add(s.projectPath) { $0.localHookCount += 1 } }
        for s in inv.mcpServers { add(s.projectPath) { $0.localMCPCount += 1 } }
        for file in inv.instructionFiles {
            add(file.projectPath) { project in
                project.instructionFileCount += 1
                if file.unreadable { project.unreadableFiles.append(file.path) }
            }
        }
        let containers = Set(sessions.managedProjectPaths.compactMap(CodexProjectAssociations.splitWorkspaceContainer))
        for path in configured where map[path] == nil && !managedRoots.contains(path) {
            if trusted.contains(path), let registered = sessions.registeredCodexProjectPaths, !registered.contains(path),
               CodexProjectAssociations.isUnmappedSplitWorkspace(path, in: containers) { continue }
            add(path)
        }

        // A failed read belongs to every enclosing project, including nested ones and the project root itself.
        // Normalize before lookup so `/private/tmp/...` and `/private/var/...` match normalized project keys.
        for read in inv.io.unreadable {
            let normalized = norm(read.path)
            map[normalized]?.unreadableFiles.append(read.path)
            for slash in normalized.indices where normalized[slash] == "/" {
                map[String(normalized[..<slash])]?.unreadableFiles.append(read.path)
            }
        }

        // Sessions → per-agent usage
        var perProjectAgent: [String: [AgentKind: ProjectAgentUsage]] = [:]
        var firstTurn: [String: [Int]] = [:]
        for s in sessions.sessions {
            guard let key = s.associatedProjectPath else { continue }
            var a = perProjectAgent[key, default: [:]][s.agent] ?? ProjectAgentUsage()
            // Spend counts every record; the session count is what a person started.
            if s.isChild { a.childRuns += 1 } else { a.sessions += 1 }
            a.usage += s.usage
            // An empty run spent nothing; it is no record missing its counters (see `ComparableTotals.build`).
            if !s.isEmptyRun {
                if !s.effectiveUsageAvailability.hasAny { a.usageUnrecorded += 1 }
                else if s.effectiveUsageAvailability.isPartial { a.usagePartial += 1; a.usageRecorded += 1 }
                else { a.usageRecorded += 1 }
            }
            if let cost = s.costEstimate { a.costEstimate += cost; a.costPriced += 1 }
            else if !s.isEmptyRun { a.costUnpriced += 1 }
            a.lastUsed = [a.lastUsed, s.endedAt ?? s.startedAt].compactMap { $0 }.max()
            perProjectAgent[key, default: [:]][s.agent] = a
            if [.claude, .antigravity].contains(s.agent), let f = s.firstTurnContextTokens, !s.isSubagent { firstTurn["\(key)|\(s.agent.rawValue)", default: []].append(f) }
        }
        for (path, var rec) in map {
            var agents = perProjectAgent[path] ?? [:]
            if let e = claude.projectEntry(path) {
                var a = agents[.claude] ?? ProjectAgentUsage()
                a.costRecorded = e.double("lastCost")
                a.trusted = e.bool("hasTrustDialogAccepted")
                if a.lastUsed == nil, let t = e.double("lastStartTime") { a.lastUsed = Date(timeIntervalSince1970: t / 1000) }
                agents[.claude] = a
            }
            if configured.contains(path) {
                var a = agents[.codex] ?? ProjectAgentUsage()
                a.trusted = trusted.contains(path)
                agents[.codex] = a
            }
            for agent in [AgentKind.claude, .antigravity] {
                if let ft = firstTurn["\(path)|\(agent.rawValue)"] { agents[agent, default: ProjectAgentUsage()].firstTurnContextMedian = ContextForecast.median(ft) }
            }
            rec.agents = agents
            rec.lastUsed = agents.values.compactMap(\.lastUsed).max()
            if rec.unreadableFiles.count > 1 {
                var seen = Set<String>()
                rec.unreadableFiles = rec.unreadableFiles.filter { seen.insert($0).inserted }
            }
            map[path] = rec
        }
        var out = Array(map.values)
        if !includeTemporary { out = out.filter { !$0.isTemporary || $0.exists } }
        // The path breaks ties. `map.values` is a dictionary's order, which Swift seeds per process, and about
        // 97 of this Mac's projects — known only from an agent's config, with no session — share the same
        // missing date, so the Projects list came up in a different order on every launch.
        return out.sorted { ($0.lastUsed ?? .distantPast, $1.path) > ($1.lastUsed ?? .distantPast, $0.path) }
    }
}
