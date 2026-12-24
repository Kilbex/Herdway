import Foundation

/// Discovers projects the agents have touched, from their own state files.
enum ProjectDiscovery {
    static func knownProjects(claude: ClaudeConfig, codex: CodexConfig, antigravity: AntigravityConfig, copilot: CopilotConfig, opencode: OpenCodeConfig, expandCursorWorkspaces: Bool = true) -> [String: Set<AgentKind>] {
        var out: [String: Set<AgentKind>] = [:]
        func add(_ p: String, _ a: AgentKind) {
            let path = URL(fileURLWithPath: FS.expandTilde(p)).standardizedFileURL.path
            out[path, default: []].insert(a)
        }
        for p in claude.projectEntries.keys { add(p, .claude) }
        for p in codex.allProjects { add(p, .codex) }
        // Antigravity's registered projects, and the folders `agy` was told to trust.
        for p in Set(antigravity.projectFolders).sorted() + antigravity.cliTrustedWorkspaces where p != "/" { add(p, .antigravity) }
        for p in copilot.trustedFolders { add(p, .copilot) }
        for p in OpenCodeSessions.projectDirectories(opencode) { add(p, .opencode) }
        for p in CursorSessions.projectDirectories(expandWorkspaces: expandCursorWorkspaces) { add(p.path, .cursor) }
        return out
    }
}

/// Cheap read of OpenCode's project table (no dependency on the session indexer).
enum OpenCodeSessions {
    static func projectDirectories(_ cfg: OpenCodeConfig) -> [String] {
        let db = cfg.dataDirectory.appending(path: "opencode.db")
        guard FS.exists(db) else { return [] }
        return SQLite.query(path: db.path, sql: "SELECT DISTINCT directory FROM session") .compactMap { $0["directory"] as? String }
    }
}

actor InventoryScanner {
    /// The throwaway home a `--version` probe runs with, created fresh for each agent.
    ///
    /// Inside Herdway's own caches rather than `/tmp`, so it is covered by the uninstall instructions the Help
    /// guide already gives and by nothing else. One folder per agent, because the probes run concurrently: a
    /// single shared one emptied on the way in would be deleted out from under whichever CLI was still writing
    /// into it. Emptied rather than kept, because a CLI that reads a config from its home must see the same
    /// absence every time or the version it prints is a function of the last probe. Never the person's home:
    /// that is the whole point — see the call site in `agentStatuses`.
    nonisolated static func probeHome(for agent: AgentKind) -> URL {
        let dir = FS.cachesDirectory.appending(path: "VersionProbeHome/\(agent.rawValue)")
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Everything those probes left behind. Called once the inventory has its versions, so a folder a CLI made
    /// does not outlive the answer it was made for.
    nonisolated static func clearProbeHomes() {
        try? FileManager.default.removeItem(at: FS.cachesDirectory.appending(path: "VersionProbeHome"))
    }

    /// What each agent's CLI answered to `--version`, and the binary it answered for.
    ///
    /// Kept across launches, not only across scans. Asking six CLIs their version means six process spawns,
    /// and on this Mac they are not cheap: `gemini --version` took **1.88 s** and `copilot --version` 1.26 s
    /// (`claude` 0.05, `codex` 0.32, `opencode` 0.07, timed 2026-09-08). They run concurrently, so the
    /// inventory phase waited on the slowest of them — about 1.9 s of the 2.2 s the phase cost, on every
    /// launch, to print a string that had not changed.
    ///
    /// The key is the binary's path and modification time, which is exactly when a version can change: an
    /// upgrade rewrites or relinks the file. A binary that has moved, or that Herdway has never seen, is asked
    /// again. Nothing here is trusted for anything but display — the answer is a version string, and a stale
    /// one is corrected by the next `npm install`, not by a shorter cache life.
    struct VersionCacheEntry: Codable, Sendable, Equatable {
        var binary: String
        var mtime: Date?
        var version: String
    }
    private var versionCache: [AgentKind: VersionCacheEntry] = [:]
    private var versionCacheLoaded = false
    private var skillDirectorySnapshots: [String: SkillContentCache.DirectorySnapshot] = [:]
    private static var versionCacheURL: URL { FS.cachesDirectory.appending(path: "agent-versions-v1.json") }

    private func loadVersionCache() {
        guard !versionCacheLoaded else { return }
        versionCacheLoaded = true
        guard let d = try? Data(contentsOf: Self.versionCacheURL),
              let m = try? JSONDecoder().decode([String: VersionCacheEntry].self, from: d) else { return }
        for (k, v) in m { if let kind = AgentKind(rawValue: k) { versionCache[kind] = v } }
    }

    private func saveVersionCache() {
        var m: [String: VersionCacheEntry] = [:]
        for (k, v) in versionCache { m[k.rawValue] = v }
        guard let d = try? JSONEncoder().encode(m) else { return }
        try? d.write(to: Self.versionCacheURL, options: [.atomic])
    }

    /// `resetsReadBudget` is false when a caller is running a whole scan and has already reset it.
    ///
    /// Round 5 moved this phase from first to fourth: the quota read and the session index now run before it.
    /// Resetting the budget here would have meant those two phases spent the *previous* scan's timeout
    /// allowance and then had their reads erased from the report `Settings ▸ Diagnostics` and the ready file
    /// print — `scanIO` would have described a scan that began a third of the way through itself. `AppModel`
    /// resets it once, at the top of `runRefresh`; every other caller (the smoke scan, a bench, a test) is a
    /// scan of one thing and keeps the old behaviour.
    func scan(extraProjects: [String] = [], resetsReadBudget: Bool = true, reusingSkillDirectories: Bool = false) async -> Inventory {
        let started = Date()
        // Manual and every non-file-change scan reread all physical skill facts.
        if !reusingSkillDirectories { skillDirectorySnapshots.removeAll() }
        // Every read below goes through `GuardedIO`; this resets its per-scan budget and its record of what the
        // reads cost, which Settings ▸ Diagnostics shows for the scan that just ran.
        if resetsReadBudget { GuardedIO.state.beginScan() }
        var inv = Inventory()
        let claude = ClaudeConfig(), codex = CodexConfig(), cursor = CursorConfig(), antigravity = AntigravityConfig(), opencode = OpenCodeConfig(), copilot = CopilotConfig()
        let lock = SkillScanner.readSkillLock()
        inv.skillLock = lock

        if let e = codex.doc.error { inv.warnings.append("Codex config.toml could not be fully parsed (\(e)); some entries may be missing") }
        for f in [claude.userSettingsPath, claude.localSettingsPath] {
            let result = ConfigurationScan.read(URL(fileURLWithPath: f))
            guard let d = result.data else {
                if let issue = result.issue { inv.warnings.append("\(FS.abbreviate(f)) — \(issue)") }
                continue
            }
            if let err = JSONC.strictError(d) {
                inv.warnings.append("\(FS.abbreviate(f)) is not valid JSON (\(err)), so Claude Code ignores every setting in it")
            } else if let key = JSONC.inspectKeys(in: d).duplicate {
                inv.warnings.append("\(FS.abbreviate(f)) gives “\(key)” twice; Claude Code uses the last one, and Herdway shows the first")
            }
        }
        for f in [claude.stateFile.path, opencode.configPath, antigravity.mcpConfigFile.path, antigravity.hooksFile.path] where FS.exists(URL(fileURLWithPath: f)) {
            // An empty file is how Antigravity leaves `mcp_config.json` until a server is added (0 bytes here, 2026-10-04).
            if FS.targetFileSize(URL(fileURLWithPath: f)) == 0 { continue }
            if let err = JSONC.validationError(at: URL(fileURLWithPath: f)) { inv.warnings.append("\(FS.abbreviate(f)) is not valid JSON: \(err)") }
        }

        inv.agents = await agentStatuses()
        let installed = Set(inv.agents.filter(\.isInstalled).map(\.kind))
        var projects = ProjectDiscovery.knownProjects(claude: claude, codex: codex, antigravity: antigravity, copilot: copilot, opencode: opencode)
        for p in extraProjects where p.hasPrefix("/") { projects[URL(fileURLWithPath: p).standardizedFileURL.path, default: []].formUnion([]) }
        projects = projects.filter { FS.isDirectory(URL(fileURLWithPath: $0.key)) }
        inv.capabilityRepositoryRoots = [:]
        for path in projects.keys.sorted() {
            let ancestors = ContextForecaster.gitAncestors(of: path)
            inv.capabilityRepositoryRoots?[CapabilityResolver.path(path)] = CapabilityResolver.path(ancestors.first ?? path)
            for ancestor in ancestors { projects[ancestor, default: []].formUnion(projects[path] ?? []) }
        }

        // Keep logical locations; physical content is cached separately. A symlink does not transfer scope.
        var locations: [String: SkillLocation] = [:]
        var expectedLocations: [SkillLocation] = []
        func addLocation(_ url: URL, scope: ConfigScope, owner: AgentKind?, visibleTo: Set<AgentKind>, projectPath: String? = nil, pluginId: String? = nil, disabled: String? = nil, surface: String? = nil) {
            expectedLocations.append(SkillLocation(url: url, scope: scope, owner: owner, visibleTo: visibleTo, projectPath: projectPath, pluginId: pluginId, disabledReason: disabled))
            guard FS.isDirectory(url) else { return }
            let key = "\(url.standardizedFileURL.path)|\(scope.rawValue)|\(projectPath ?? "")|\(pluginId ?? "")|\(surface ?? "")"
            if var existing = locations[key] {
                existing.visibleTo.formUnion(visibleTo)
                if existing.owner == nil { existing.owner = owner }
                locations[key] = existing
            } else {
                locations[key] = SkillLocation(url: url, scope: scope, owner: owner, visibleTo: visibleTo, projectPath: projectPath, pluginId: pluginId, disabledReason: disabled, surface: surface)
            }
        }
        let home = FS.home
        if installed.contains(.claude) {
            addLocation(claude.home.appending(path: "skills"), scope: .user, owner: .claude, visibleTo: [.claude])
            // Managed skills sit in a `.claude` folder under the managed-settings directory: Claude Code 2.1.294 loads
            // `eu(lC(), ".claude", "skills")`, `lC()` being `/Library/Application Support/ClaudeCode` on macOS. Read
            // from `ClaudeCode/skills`, none an administrator deployed was listed, and the rule that they come before
            // personal skills never applied.
            addLocation(URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/.claude/skills"), scope: .enterprise, owner: .claude, visibleTo: [.claude])
            for off in ["skills-off", "skills.disabled", "skills-disabled"] {
                addLocation(claude.home.appending(path: off), scope: .user, owner: .claude, visibleTo: [], disabled: "moved to \(off)")
            }
        }
        if installed.contains(.codex) {
            addLocation(codex.home.appending(path: "skills"), scope: .user, owner: .codex, visibleTo: [.codex])
            addLocation(URL(fileURLWithPath: "/etc/codex/skills"), scope: .enterprise, owner: .codex, visibleTo: [.codex])
            addLocation(codex.home.appending(path: "skills/.system"), scope: .system, owner: .codex, visibleTo: [.codex])
        }
        if installed.contains(.cursor) {
            addLocation(cursor.home.appending(path: "skills"), scope: .user, owner: .cursor, visibleTo: [.cursor])
            addLocation(cursor.home.appending(path: "skills-cursor"), scope: .system, owner: .cursor, visibleTo: [.cursor])
        }
        // Antigravity's skills folder. Its bundled ones (`~/.gemini/antigravity/builtin/skills`, "mounted by name rather
        // than discovered") are not listed: the measured baseline already holds their names, and the app, `agy` and the
        // IDE each keep a copy that would read as three duplicates of every skill.
        if installed.contains(.antigravity) {
            addLocation(antigravity.skillsDirectory, scope: .user, owner: .antigravity, visibleTo: [.antigravity])
            addLocation(antigravity.home.deletingLastPathComponent().appending(path: "antigravity-cli/skills"), scope: .user,
                        owner: .antigravity, visibleTo: [.antigravity], surface: "Antigravity CLI (documented layout; native qualification pending)")
            addLocation(antigravity.home.deletingLastPathComponent().appending(path: "antigravity/skills"), scope: .user,
                        owner: .antigravity, visibleTo: [.antigravity], surface: "Antigravity App")
            addLocation(antigravity.home.deletingLastPathComponent().appending(path: "antigravity-ide/skills"), scope: .user,
                        owner: .antigravity, visibleTo: [.antigravity], surface: "Antigravity IDE")
        }
        if installed.contains(.opencode) {
            addLocation(opencode.home.appending(path: "skills"), scope: .user, owner: .opencode, visibleTo: [.opencode])
            addLocation(opencode.home.appending(path: "skill"), scope: .user, owner: .opencode, visibleTo: [.opencode])
        }
        if installed.contains(.copilot) { addLocation(copilot.home.appending(path: "skills"), scope: .user, owner: .copilot, visibleTo: [.copilot]) }
        // agy reads it too since 1.5.16: "Added discovery of user-global skills in `~/.agents/skills` … with skills in
        // `~/.gemini` taking precedence on name collisions" (its changelog; this Mac runs 1.5.29). The app's language
        // server (2.37.0) shows no such discovery, but Antigravity is one agent here, as its CLI-only folders above are.
        addLocation(home.appending(path: ".agents/skills"), scope: .shared, owner: nil, visibleTo: installed.intersection([.codex, .cursor, .opencode, .copilot, .antigravity]))
        // Cross-agent visibility of ~/.claude/skills and ~/.codex/skills
        if installed.contains(.cursor) {
            addLocation(claude.home.appending(path: "skills"), scope: .user, owner: .claude, visibleTo: [.cursor])
            addLocation(codex.home.appending(path: "skills"), scope: .user, owner: .codex, visibleTo: [.cursor])
        }
        // OpenCode reads the home folder's `.claude/skills` itself (1.14.29: `[".claude", ".agents"]` under its home path) and
        // never `CLAUDE_CONFIG_DIR`: with that set, the relocated folder was credited to OpenCode and its own was missed.
        if installed.contains(.opencode) { addLocation(home.appending(path: ".claude/skills"), scope: .user, owner: .claude, visibleTo: [.opencode]) }

        // ---- User-level components ----
        if installed.contains(.claude) { scanClaudeUser(&inv, claude: claude, projects: Array(projects.keys)) }
        if installed.contains(.codex) { scanCodexUser(&inv, codex: codex) }
        if installed.contains(.cursor) { scanCursorUser(&inv, cursor: cursor) }
        if installed.contains(.antigravity) { scanAntigravityUser(&inv, antigravity: antigravity, addLocation: { u, s, o, v, p in addLocation(u, scope: s, owner: o, visibleTo: v, pluginId: p) }) }
        if installed.contains(.opencode) { scanOpenCodeUser(&inv, opencode: opencode) }
        if installed.contains(.copilot) { scanCopilotUser(&inv, copilot: copilot) }

        // ---- Project-level components ----
        for (path, _) in projects.sorted(by: { $0.key < $1.key }) {
            scanProject(path, inv: &inv, installed: installed, claude: claude, codex: codex, antigravity: antigravity, copilotTrustedFolders: copilot.trustedFolders,
                        addLocation: { u, s, o, v, p in addLocation(u, scope: s, owner: o, visibleTo: v, projectPath: path, pluginId: p) })
        }

        let skillContent = SkillContentCache(previousDirectories: skillDirectorySnapshots)
        var declaredSkills: [SkillRecord] = [], declarationIssues: [CapabilityPolicy] = []
        if installed.contains(.antigravity) {
            for (base, project) in Self.antigravityDeclarationRoots(home: antigravity.home, projects: Array(projects.keys)) {
                let scope: ConfigScope = project == nil ? .user : .project
                let skills = AntigravityDeclarations.read(base.appending(path: "skills.json"), project: project)
                declarationIssues += skills.issues
                for dir in skills.directories {
                    let location = SkillLocation(url: dir.deletingLastPathComponent(), scope: scope, owner: .antigravity, visibleTo: [.antigravity], projectPath: project, pluginId: nil)
                    if let file = SkillScanner.skillFile(in: dir), let record = SkillScanner.parse(dir: dir, skillFile: file, location: location, claude: claude, codex: codex, lock: lock, contentCache: skillContent) {
                        declaredSkills.append(record)
                    }
                }
                let plugins = AntigravityDeclarations.read(base.appending(path: "plugins.json"), project: project)
                declarationIssues += plugins.issues
                if !plugins.directories.isEmpty {
                    scanAntigravityPlugins(&inv, directory: base, label: "plugins.json", scope: scope, projectPath: project,
                        config: antigravity, candidates: plugins.directories) { url, scope, owner, visible, plugin in
                            addLocation(url, scope: scope, owner: owner, visibleTo: visible, projectPath: project, pluginId: plugin)
                        }
                }
            }
        }
        for psd in inv.pluginSkillDirectories {
            addLocation(URL(fileURLWithPath: psd.path), scope: .plugin, owner: psd.agent, visibleTo: [psd.agent], projectPath: psd.projectPath, pluginId: psd.pluginId)
        }

        // ---- Skills ----
        var skills: [SkillRecord] = declaredSkills
        var strays: [StrayItem] = []
        for loc in locations.values.sorted(by: { $0.url.path < $1.url.path }) {
            let r = SkillScanner.scan(location: loc, claude: claude, codex: codex, lock: lock, contentCache: skillContent)
            skills += r.skills; strays += r.strays
        }
        skillDirectorySnapshots = skillContent.directorySnapshots
        inv.skills = SkillScanner.mergeBindings(skills).sorted { ($0.name.lowercased(), $0.path) < ($1.name.lowercased(), $1.path) }
        inv.strays += strays

        inv.instructionFiles = Self.mergeInstructionFiles(inv.instructionFiles)
        var seenMCP = Set<String>()
        inv.mcpServers = inv.mcpServers.filter { seenMCP.insert($0.id).inserted }
        var seenHooks = Set<String>()
        inv.hooks = inv.hooks.filter { seenHooks.insert($0.id).inserted }

        inv.capabilityPolicies = CapabilityPolicyScanner.capture(claude: claude, codex: codex, opencode: opencode,
            antigravity: antigravity, installed: installed, projects: Array(projects.keys))
        inv.capabilityPolicies? += declarationIssues
        let scannedLocationRoots = Set(locations.values.map { CapabilityResolver.path($0.url.path) })
        inv.capabilityPolicies? += CapabilityPolicyScanner.discoveryIssues(
            locations: expectedLocations, io: GuardedIO.state.report(), alreadyScanned: scannedLocationRoots)
        // Store per-tool aggregate states for legacy consumers and standalone inspectors. Contextual consumers
        // use the same resolver with their selected working directory instead.
        SkillScanner.resolveStates(in: &inv)

        inv.projectRootsScanned = projects.count
        // When the walk began, not when it ended: a file it read early can predate a fix applied mid-walk.
        inv.scannedAt = started
        inv.scanDuration = Date().timeIntervalSince(started)
        inv.io = GuardedIO.state.report()
        return inv
    }

    // MARK: Agent statuses

    /// All Antigravity roots that may declare `skills.json` / `plugins.json`: the global config root plus
    /// every workspace root spelling (`.agents`, `.agent`, `_agents`, `_agent`) for each known project.
    nonisolated static func antigravityDeclarationRoots(home: URL, projects: [String]) -> [(URL, String?)] {
        [(home, nil)] + projects.sorted().flatMap { project in
            let root = URL(fileURLWithPath: project)
            return AntigravityLayout.workspaceRoots.map { (root.appending(path: $0), project) }
        }
    }

    /// Merges duplicate instruction records by normalized path while preserving project-specific
    /// `warnings`, `imports`, `missingImports`, `loadPolicy`, and global OpenCode membership.
    nonisolated static func mergeInstructionFiles(_ records: [InstructionFileRecord]) -> [InstructionFileRecord] {
        var mergedInstr: [InstructionFileRecord] = []
        var instrIndexByPath: [String: Int] = [:]
        for record in records {
            let key = URL(fileURLWithPath: record.path).standardizedFileURL.path
            if let idx = instrIndexByPath[key] {
                let existing = mergedInstr[idx]
                let combinedLoadedBy = existing.loadedBy.union(record.loadedBy)
                let isGlobalOpenCode = existing.isGlobalOpenCodeInstruction == true
                    || record.isGlobalOpenCodeInstruction == true
                    || existing.kind == .opencodeInstruction
                    || record.kind == .opencodeInstruction
                let (base, other) = (existing.projectPath == nil && record.projectPath != nil)
                    ? (record, existing)
                    : (existing, record)
                var merged = base
                merged.loadedBy = combinedLoadedBy
                if isGlobalOpenCode { merged.isGlobalOpenCodeInstruction = true }
                for warning in other.warnings where !merged.warnings.contains(warning) {
                    merged.warnings.append(warning)
                }
                for imp in other.imports where !merged.imports.contains(imp) {
                    merged.imports.append(imp)
                }
                for missing in other.missingImports where !merged.missingImports.contains(missing) {
                    merged.missingImports.append(missing)
                }
                if merged.description == nil { merged.description = other.description }
                mergedInstr[idx] = merged
            } else {
                instrIndexByPath[key] = mergedInstr.count
                mergedInstr.append(record)
            }
        }
        return mergedInstr
    }

    private func agentStatuses() async -> [AgentStatus] {
        loadVersionCache()
        return await withTaskGroup(of: (status: AgentStatus, probed: Bool).self, returning: [AgentStatus].self) { group in
            for kind in AgentKind.allCases {
                let cached = versionCache[kind]
                group.addTask {
                    let home = kind.homeDirectory
                    let homeExists = FS.isDirectory(home) || (kind == .cursor && FS.isDirectory(CursorSessions.userDirectory))
                        || (kind == .antigravity && kind.dataDirectories.contains(where: FS.isDirectory))
                    var cli = LoginEnvironment.shared.which(kind.cliName)
                    if cli == nil, kind == .cursor, FS.exists(URL(fileURLWithPath: "/Applications/Cursor.app")) { cli = "/Applications/Cursor.app" }
                    // The app runs Antigravity's agents itself; `agy` is a separate install.
                    if cli == nil, kind == .antigravity, FS.exists(URL(fileURLWithPath: "/Applications/Antigravity.app")) { cli = "/Applications/Antigravity.app" }
                    var version: String? = Self.cachedVersion(cached, for: cli)
                    // Desktop apps report their installed version in the bundle rather than through a CLI.
                    if kind == .antigravity || kind == .cursor, let cli, cli.hasSuffix(".app") { version = Self.bundleVersion(cli) }
                    // True when this pairing of binary and version is one this process established, or one the
                    // cache already held for the same binary at the same modification time.
                    var probed = false
                    if let cli, cli.hasSuffix(".app") == false {
                        let mtime = FS.modificationDate(URL(fileURLWithPath: cli))
                        if cached?.binary == cli, cached?.mtime == mtime, cached?.version != nil { probed = true }
                        if cached == nil || cached?.binary != cli || cached?.mtime != mtime {
                            var env = LoginEnvironment.shared.environment
                            for k in env.keys where k == "CLAUDECODE" || k.hasPrefix("CLAUDE_CODE_") || k == "CODEX_SANDBOX" { env.removeValue(forKey: k) }
                            // Asking a CLI its version makes that CLI's home folder if it has none. Measured on
                            // an empty synthetic home, 2026-09-20: `codex --version` created `~/.codex`,
                            // `gemini --version` created `~/.gemini`, `copilot --version` created `~/Library`.
                            // Harmless where the agent is already in use, and not harmless at all on a Mac
                            // where it is not: Herdway writes into a stranger's home before the welcome has
                            // finished explaining what it reads, and the folder it makes is then read back by
                            // Herdway's own "which agents are here" as evidence that the agent is in use.
                            //
                            // So the probe gets a home of Herdway's own. Every other variable is left alone, so
                            // an nvm- or Homebrew-installed CLI still resolves. Checked against all four CLIs
                            // installed here: the version strings are byte-identical either way (Claude Code
                            // 2.1.272, Codex 0.148.0, Gemini 0.60.0, Copilot 1.0.54), and the folders land in
                            // Herdway's cache instead. See `Self.probeHome`.
                            let probeHome = Self.probeHome(for: kind)
                            env["HOME"] = probeHome.path
                            env["CFFIXED_USER_HOME"] = probeHome.path
                            // `agy` spawns its background updater on launch; a version probe must not update the
                            // person's install (the switch is in the binary, 1.2.14).
                            if kind == .antigravity { env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "1" }
                            // A probe that did not answer leaves `version` at whatever the old binary said,
                            // and the cache below is keyed on the binary — so writing that pairing to disk
                            // would pin the previous release's number against the new one and never ask again.
                            // `probed` is what decides whether this answer is worth keeping.
                            if let r = try? await Shell.run(cli, ["--version"], env: env, timeout: 12),
                               let answer = Self.version(from: r) {
                                version = answer
                                probed = version != nil
                            } else {
                                version = nil
                            }
                        }
                    }
                    let size: Int64 = 0   // filled in later by DiskAudit
                    let activityFiles: [String] = {
                        switch kind {
                        case .claude: ["history.jsonl", "stats-cache.json"]
                        case .codex: ["session_index.jsonl", "history.jsonl", "state_5.sqlite-wal"]
                        case .cursor: ["ide_state.json"]
                        case .antigravity: ["config.json"]
                        case .opencode: []
                        case .copilot: ["command-history-state.json"]
                        }
                    }()
                    var last: Date? = activityFiles.compactMap { FS.modificationDate(home.appending(path: $0)) }.max()
                    if kind == .opencode { last = FS.modificationDate(FS.home.appending(path: ".local/share/opencode/opencode.db-wal")) ?? FS.modificationDate(FS.home.appending(path: ".local/share/opencode/opencode.db")) }
                    // Each product rewrites its conversation index as it works.
                    if kind == .antigravity {
                        last = ([last] + kind.dataDirectories.flatMap { dir in
                            [FS.modificationDate(dir.appending(path: "conversation_summaries.db")),
                             FS.modificationDate(dir.appending(path: "conversation_summaries.db-wal"))]
                        }).compactMap { $0 }.max()
                    }
                    var status = AgentStatus(kind: kind, homeExists: homeExists, cliPath: cli, version: version, homePath: home.path, dataSizeBytes: size, lastActivity: last)
                    if kind == .antigravity {
                        var surfaces: [String: String] = [:]
                        if let cli, !cli.hasSuffix(".app") { surfaces["agy"] = version ?? "installed" }
                        for app in ["Antigravity", "Antigravity IDE"] where FS.exists(URL(fileURLWithPath: "/Applications/\(app).app")) {
                            surfaces[app] = Self.bundleVersion("/Applications/\(app).app") ?? "installed"
                        }
                        status.surfaceVersions = surfaces
                    }
                    return (status, probed)
                }
            }
            var out: [AgentStatus] = []
            var changed = false
            for await answer in group {
                out.append(answer.status)
                let s = answer.status
                guard answer.probed, let v = s.version, let cli = s.cliPath else { continue }
                let entry = VersionCacheEntry(binary: cli, mtime: FS.modificationDate(URL(fileURLWithPath: cli)), version: v)
                if versionCache[s.kind] != entry { versionCache[s.kind] = entry; changed = true }
            }
            if changed { saveVersionCache() }
            // Whatever the CLIs made in their throwaway homes goes now, not at the next launch. On a Mac with
            // nothing installed this leaves no folder at all, which is the state the probe found.
            Self.clearProbeHomes()
            return out.sorted { $0.kind.rawValue < $1.kind.rawValue }
        }
    }

    /// The version the cache may answer with before any probe: only one recorded for this very binary.
    ///
    /// It used to start from whatever was cached, whatever the binary. With no CLI on PATH any more — uninstalled,
    /// or a PATH that changed — nothing overwrote it, so an agent whose home folder was still there kept showing
    /// the old version, and `VerifiedVersions` reported it as "the build on PATH". Cursor's `.app` stand-in is
    /// never probed and never cached, so a version cached for a `cursor` CLI that has since gone does not
    /// describe it either. A cached binary with a new modification time is asked again below.
    nonisolated static func cachedVersion(_ cached: VersionCacheEntry?, for cli: String?) -> String? {
        guard let cached, let cli, cached.binary == cli else { return nil }
        return cached.version
    }

    /// What a leftover takes on disk. `fileSize` has no answer for a folder — it reads 0 — and the leftovers of a
    /// backup are as often folders as files: `skills.bak` was offered as "0 B" with nothing to reclaim. A link is
    /// a few bytes, not the tree it points at, and Trash moves only the link.
    static func strayBytes(_ url: URL) -> Int64 { FS.isSymlink(url) ? 0 : FS.bytesOnDisk(url) }

    /// An app bundle's own version (`CFBundleShortVersionString`), for an agent whose stand-in for a CLI is its app.
    static func bundleVersion(_ app: String) -> String? {
        (NSDictionary(contentsOf: URL(fileURLWithPath: app).appending(path: "Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    static func extractVersion(_ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: #"(\d+\.\d+(?:\.\d+)?(?:[-.][0-9A-Za-z.]+)?)"#) else { return nil }
        guard let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    /// A version line can be complete even if an updater inherited the pipe. Never infer a version
    /// from the unfinished tail, or from a command that timed out, failed or exceeded its output cap.
    nonisolated static func version(from result: ShellResult) -> String? {
        guard result.status == 0, !result.timedOut, !result.outputLimitExceeded else { return nil }
        func completeLines(_ data: Data) -> String {
            guard let newline = data.lastIndex(of: 0x0A) else { return "" }
            return String(decoding: data[...newline], as: UTF8.self)
        }
        let stdout = result.outputIncomplete ? completeLines(result.stdout) : result.stdoutString
        let stderr = result.outputIncomplete ? completeLines(result.stderr) : result.stderrString
        return extractVersion(stdout + " " + stderr)
    }

    // MARK: Claude

    private func scanClaudeUser(_ inv: inout Inventory, claude: ClaudeConfig, projects: [String]) {
        let home = claude.home
        inv.subagents += SubAgentScanner.scanMarkdownDirectory(home.appending(path: "agents"), agent: .claude, scope: .user, projectPath: nil, pluginId: nil)
        inv.commands += CommandScanner.scanMarkdown(home.appending(path: "commands"), agent: .claude, kind: .claudeCommand, scope: .user, projectPath: nil, pluginId: nil)
        if let r = InstructionScanner.record(home.appending(path: "CLAUDE.md"), kind: .userClaudeMd, loadedBy: [.claude], projectPath: nil) { inv.instructionFiles.append(r) }
        if let en = FS.deepEnumerator(of: home.appending(path: "rules"), keys: nil) {
            for case let f as URL in en where f.pathExtension == "md" {
                if let r = InstructionScanner.record(f, kind: .userClaudeRule, loadedBy: [.claude], projectPath: nil) { inv.instructionFiles.append(r) }
            }
        }
        // Both user-scope settings files, as the project branch already reads both project ones: Claude Code
        // merges `settings.local.json` over `settings.json` at every scope, and a hook declared only in the
        // local file used to be in no inventory, no finding and no start-up estimate.
        for f in claude.userSettingsFiles {
            guard let hooks = f.dict["hooks"] as? [String: Any] else { continue }
            inv.hooks += HookScanner.parseClaudeStyle(hooks, source: .init(file: f.path, agent: .claude, scope: .user, projectPath: nil, pluginId: nil),
                                                     enabledOverride: !claude.disablesAllHooks(project: nil))
        }
        // No settings key disables a user-scope server everywhere. `/mcp disable` does it one project at a time,
        // in that project's entry in `~/.claude.json` (`ClaudeProjectMCPSwitches`), and a `disabledMcpServers` in
        // a settings file — which this used to read — is a key Claude Code never looks at.
        inv.mcpServers += MCPScanner.fromJSONMap(claude.userMcpServers, agent: .claude, scope: .user, projectPath: nil, pluginId: nil, sourceFile: claude.stateFile.path,
                                                 definedVariables: MCPScanner.settingsEnvironment(claude.userSettingsFiles.map(\.dict)),
                                                 agentEnvironment: MCPScanner.settingsEnvironmentValues(claude.userSettingsFiles.map(\.dict)))
        // Auto-memory indexes per project
        for p in projects {
            // Under the spelling Claude Code named the folder after, which for a `/private/tmp` project is the
            // one standardisation removed (`-private-tmp-…`).
            //
            // And composed. Claude Code normalises its working directory to NFC before it names the folder
            // (`cwd: e.cwd?.normalize("NFC")` in 2.1.284), and a path that has been through `URL(fileURLWithPath:)` is
            // decomposed: `café` is `caf` + `é` there and `cafe` + U+0301 here, one dash against `e-`, so the memory
            // index of any project with an accented, Hangul or voiced-kana name was looked for in a folder that does
            // not exist and left out of the inventory and the forecast.
            let candidates = ClaudeConfig.pathSpellings(p).map {
                claude.projectsDirectory.appending(path: ClaudeConfig.projectDirectoryName(for: $0.precomposedStringWithCanonicalMapping)).appending(path: "memory/MEMORY.md")
            }
            let mem = candidates.first(where: { FS.exists($0) }) ?? candidates[0]
            if let r = InstructionScanner.record(mem, kind: .memoryIndex, loadedBy: [.claude], projectPath: p) { inv.instructionFiles.append(r) }
        }
        scanClaudePlugins(&inv, claude: claude, projects: projects)
        // Strays in ~/.claude root that are known leftovers
        for f in FS.children(of: home, includeHidden: true) where f.lastPathComponent.hasSuffix(".bak") || f.lastPathComponent.contains(".bak.") || f.lastPathComponent.hasSuffix(".orig") {
            inv.strays.append(StrayItem(agent: .claude, path: f.path, reason: "Backup leftover", bytes: Self.strayBytes(f)))
        }
    }

    nonisolated func scanClaudePlugins(_ inv: inout Inventory, claude: ClaudeConfig, projects: [String]) {
        let enabledById = PluginScanner.claudeEnablement(user: claude.enabledPlugins(),
                                                         projects: projects.map { p in (p, claude.projectSettingsFiles(p).map(\.dict)) })
        var installedInfo: [String: [String: Any]] = [:]
        if let inst = JSONC.object(at: claude.pluginsDirectory.appending(path: "installed_plugins.json")), let plugins = inst["plugins"] as? [String: Any] {
            for (id, v) in plugins {
                if let arr = v as? [[String: Any]], let first = arr.first { installedInfo[id] = first }
                else if let d = v as? [String: Any] { installedInfo[id] = d }
            }
        }
        var cacheDirs: [String: URL] = [:]
        let cache = claude.pluginsDirectory.appending(path: "cache")
        for market in FS.children(of: cache) where FS.isDirectory(market) {
            for plugin in FS.children(of: market) where FS.isDirectory(plugin) {
                cacheDirs["\(plugin.lastPathComponent)@\(market.lastPathComponent)"] = plugin
            }
        }
        let ids = Set(enabledById.keys).union(installedInfo.keys).union(cacheDirs.keys)
        for id in ids.sorted() {
            let parts = id.split(separator: "@", maxSplits: 1).map(String.init)
            let name = parts.first ?? id
            let market = parts.count > 1 ? parts[1] : nil
            // The version Claude Code says is installed (`installed_plugins.json`), not the one whose folder name sorts highest: an update
            // leaves the previous version's folder in the cache for two weeks, and a plugin with no version is a folder named by a
            // hash, so the "newest" name is arbitrary — its skills, hooks, servers and size were read from a copy that is not in use.
            let installedDir = (installedInfo[id]?.string("installPath")).map { URL(fileURLWithPath: $0) }
            // A folder that is not there is no version to read: falling back to `installPath` itself gave a plugin whose files were gone a
            // path, "Cached: yes", and no "not present in the plugin cache" issue.
            let versionDir = installedDir.flatMap { FS.isDirectory($0) ? $0 : nil } ?? cacheDirs[id].flatMap(PluginScanner.latestVersionDirectory)
            var manifest: [String: Any] = [:]
            var manifestFile: URL?
            if let vd = versionDir {
                for rel in [".claude-plugin/plugin.json", "plugin.json"] {
                    if let m = JSONC.object(at: vd.appending(path: rel)) { manifest = m; manifestFile = vd.appending(path: rel); break }
                }
            }
            let counts = versionDir.map { PluginScanner.componentCounts($0, manifest: manifest) } ?? (skills: 0, agents: 0, commands: 0, hooks: 0, mcp: 0)
            // Claude Code's own rule for a plugin's servers, not `componentCounts`' one-file rule: see `claudeMCPSources`.
            let mcpSources = versionDir.map { PluginScanner.claudeMCPSources(in: $0, manifest: manifest, manifestFile: manifestFile) } ?? []
            let stats = versionDir.map { FS.directoryStats($0, maxEntries: 40_000) }
            let usage = claude.pluginUsage[id]
            var issues: [String] = []
            if enabledById[id]?.0 == true && versionDir == nil { issues.append("Enabled in settings but not present in the plugin cache") }
            if enabledById[id] == nil && versionDir != nil { issues.append("Cached but not listed in enabledPlugins (disabled or orphaned)") }
            inv.plugins.append(PluginRecord(agent: .claude, identifier: id, name: manifest.string("displayName") ?? manifest.string("name") ?? name, marketplace: market,
                                            version: manifest.string("version") ?? versionDir?.lastPathComponent ?? installedInfo[id]?.string("version"), path: versionDir?.path,
                                            enabled: enabledById[id]?.0 ?? false, enabledScope: enabledById[id]?.1, sizeBytes: stats?.bytes ?? 0,
                                            skillCount: counts.skills, agentCount: counts.agents, commandCount: counts.commands, hookCount: counts.hooks, mcpServerCount: mcpSources.reduce(0) { $0 + $1.servers.count },
                                            description: manifest.string("description"), usageCount: usage?.int("usageCount") ?? 0,
                                            lastUsed: (usage?.double("lastUsedAt")).map { Date(timeIntervalSince1970: $0 / 1000) }, modified: versionDir.flatMap(FS.modificationDate),
                                            isCached: versionDir != nil, issues: issues))
            // Plugin components feed the inventory too, from the places the record above counted them: the
            // manifest's `agents`, `commands`, `hooks` and `mcpServers` were honoured by the counts and ignored
            // here, so a plugin could say "3 agents" beside an inventory holding none of them.
            if let vd = versionDir {
                if enabledById[id]?.0 == true {
                    inv.subagents += SubAgentScanner.scanMarkdownDirectory(PluginScanner.agentsDirectory(in: vd, manifest: manifest), agent: .claude, scope: .plugin, projectPath: nil, pluginId: id)
                    inv.commands += CommandScanner.scanMarkdown(PluginScanner.commandsDirectory(in: vd, manifest: manifest), agent: .claude, kind: .claudeCommand, scope: .plugin, projectPath: nil, pluginId: id)
                    for source in PluginScanner.hookSources(in: vd, manifest: manifest, manifestFile: manifestFile) {
                        inv.hooks += HookScanner.parseClaudeStyle(source.hooks, source: .init(file: source.file, agent: .claude, scope: .plugin, projectPath: nil, pluginId: id),
                                                                 enabledOverride: !claude.disablesAllHooks(project: nil))
                    }
                }
                for source in mcpSources {
                    // Listed whether or not the plugin is on, as Codex's are (`addPluginComponents`), and off with it: a
                    // disabled plugin's server read as enabled, so the Overview counted it among enabled servers beside an
                    // MCP tab that called it disabled, and live processes were matched against it.
                    inv.mcpServers += MCPScanner.fromJSONMap(source.servers, agent: .claude, scope: .plugin, projectPath: nil, pluginId: id, sourceFile: source.file,
                                                             definedVariables: MCPScanner.settingsEnvironment(claude.userSettingsFiles.map(\.dict)),
                                                             agentEnvironment: MCPScanner.settingsEnvironmentValues(claude.userSettingsFiles.map(\.dict))).map { s in
                        var s = s
                        if enabledById[id]?.0 != true { s.enabled = false; s.enabledReason = "plugin disabled" }
                        return s
                    }
                }
                // The folder `componentCounts` counted, so "2 skills" on the plugin and the skills listed agree.
                inv.pluginSkillDirectories.append(PluginSkillDirectory(id, PluginScanner.skillsDirectory(in: vd, manifest: manifest).path, agent: .claude))
            }
        }
    }

    // MARK: Codex

    private func scanCodexUser(_ inv: inout Inventory, codex: CodexConfig) {
        let home = codex.home
        inv.subagents += SubAgentScanner.scanCodex(config: codex, projectPath: nil, projectDoc: nil)
        inv.commands += CommandScanner.scanMarkdown(home.appending(path: "prompts"), agent: .codex, kind: .codexPrompt, scope: .user, projectPath: nil, pluginId: nil)
        let loaded = CodexConfig.globalInstructionsFile(in: home)
        for (name, kind) in [("AGENTS.override.md", InstructionKind.agentsOverride), ("AGENTS.md", .agentsMd)] {
            let u = home.appending(path: name)
            if let r = InstructionScanner.record(u, kind: kind, loadedBy: u == loaded ? [.codex] : [], projectPath: nil) { inv.instructionFiles.append(r) }
        }
        let hooksFile = home.appending(path: "hooks.json")
        if let h = JSONC.object(at: hooksFile) {
            inv.hooks += HookScanner.parseClaudeStyle((h["hooks"] as? [String: Any]) ?? [:], source: .init(file: hooksFile.path, agent: .codex, scope: .user, projectPath: nil, pluginId: nil),
                                                     enabledOverride: codex.features["hooks"] ?? true)
        }
        for (name, t) in codex.mcpServers.sorted(by: { $0.key < $1.key }) {
            let f = MCPFields(toml: t)
            inv.mcpServers.append(MCPScanner.record(name: name, fields: f, agent: .codex, scope: .user, projectPath: nil, pluginId: nil, sourceFile: codex.configPath,
                                                    enabled: f.enabled ?? true, enabledReason: f.enabled == false ? "enabled = false" : nil))
        }
        // Plugins: marketplace cache (`plugins/cache/<market>/<name>/<version>`), then the Agent Plugins 1.0 scopes
        // (`~/.codex/plugins/<name>`, `~/.config/codex/plugins/<name>`; project `.codex/plugins` is read in scanProject).
        var cacheDirs: [String: URL] = [:]
        let cache = home.appending(path: "plugins/cache")
        for market in FS.children(of: cache) where FS.isDirectory(market) {
            for plugin in FS.children(of: market) where FS.isDirectory(plugin) { cacheDirs["\(plugin.lastPathComponent)@\(market.lastPathComponent)"] = plugin }
        }
        let ids = Set(codex.plugins.keys).union(cacheDirs.keys)
        let versionDirs = cacheDirs.compactMapValues(PluginScanner.latestVersionDirectory)
        // Not `config.toml` alone: see `CodexPluginPolicy` for the account's plugins, which have no entry there.
        let policy = CodexPluginPolicy(config: codex, installed: Set(versionDirs.keys))
        for id in ids.sorted() {
            let parts = id.split(separator: "@", maxSplits: 1).map(String.init)
            let versionDir = versionDirs[id]
            let decision = policy.decide(id)
            let enabled = decision.enabled
            var issues: [String] = []
            if enabled && versionDir == nil { issues.append("Enabled in config.toml but not present in the plugin cache") }
            var record: PluginRecord
            if let vd = versionDir {
                record = PluginScanner.record(root: vd, agent: .codex, identifier: id, marketplace: parts.count > 1 ? parts[1] : nil, scope: .user, projectPath: nil,
                                              installLocation: "~/.codex/plugins/cache", enabled: enabled, enabledScope: .user, issues: issues)
                addPluginComponents(&inv, root: vd, agent: .codex, pluginId: id, projectPath: nil, enabled: enabled,
                                    unknownReason: decision.unknown ? decision.reason : nil)
            } else {
                record = PluginRecord(agent: .codex, identifier: id, name: parts.first ?? id, marketplace: parts.count > 1 ? parts[1] : nil, version: nil, path: nil, enabled: enabled, enabledScope: .user,
                                      sizeBytes: 0, skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0, description: nil, usageCount: 0, lastUsed: nil, modified: nil,
                                      isCached: false, issues: issues, scope: .user, projectPath: nil, manifestFormat: nil, installLocation: "~/.codex/plugins/cache")
            }
            record.enabledReason = decision.reason
            record.configSwitches = decision.configSwitches
            record.unknownStateReason = decision.unknown ? decision.reason : nil
            inv.plugins.append(record)
        }
        scanUnpackedPluginDirectories(&inv, agent: .codex, projectPath: nil, enabledIds: codex.plugins)
        for f in FS.children(of: home, includeHidden: true) {
            let n = f.lastPathComponent
            if n.hasPrefix("..codex-global-state.json.tmp-") || n.hasSuffix(".bak") || n.contains(".bak.") || n.hasSuffix(".orig") {
                inv.strays.append(StrayItem(agent: .codex, path: f.path, reason: n.hasPrefix("..") ? "Abandoned temp write of the global state file" : "Backup leftover", bytes: Self.strayBytes(f)))
            }
        }
    }

    /// Skills, sub-agents and MCP servers bundled in a plugin directory, attributed to `pluginId`.
    private nonisolated func addPluginComponents(_ inv: inout Inventory, root: URL, agent: AgentKind, pluginId: String, projectPath: String?, enabled: Bool,
                                                 disabledReason: String = "plugin disabled", unknownReason: String? = nil,
                                                 projectFolderTrusted: Bool? = nil) {
        let manifest = PluginScanner.manifest(in: root)?.dict
        if let mcp = PluginScanner.mcpFile(in: root, manifest: manifest) {
            let servers = PluginScanner.mcpServers(in: mcp)
            inv.mcpServers += MCPScanner.fromJSONMap(servers, agent: agent, scope: .plugin, projectPath: projectPath, pluginId: pluginId, sourceFile: mcp.path).map { s in
                var s = s
                if !enabled { s.enabled = false; s.enabledReason = disabledReason }
                s.unknownStateReason = unknownReason
                s.projectFolderTrusted = projectFolderTrusted
                return s
            }
        }
        // Found components remain inspectable even when the parent is off or account-controlled.
        inv.pluginSkillDirectories.append(PluginSkillDirectory(pluginId, PluginScanner.skillsDirectory(in: root, manifest: manifest).path, agent: agent, projectPath: projectPath))
        if enabled {
            if agent != .codex {
                inv.subagents += SubAgentScanner.scanMarkdownDirectory(PluginScanner.resolve(manifest?["agents"], in: root) ?? root.appending(path: "agents"), agent: agent, scope: .plugin, projectPath: projectPath, pluginId: pluginId)
            }
        }
    }

    /// Agent Plugins 1.0 directories (`<scope>/plugins/<name>/plugin.json`). Skips the marketplace cache, which has its own layout.
    ///
    /// `untrustedReason` is set for a project the agent does not load its folder from (Codex's trust): its
    /// plugins are listed disabled, whatever the project's own config says. Left enabled, an untrusted clone's
    /// `.codex/plugins/*/.mcp.json` was benched automatically — Herdway running that repository's command.
    private nonisolated func scanUnpackedPluginDirectories(_ inv: inout Inventory, agent: AgentKind, projectPath: String?, enabledIds: [String: [String: TOMLValue]],
                                                           untrustedReason: String? = nil) {
        var dirs: [(URL, String, ConfigScope)] = []
        if let projectPath {
            for rel in PluginScanner.projectPluginDirectories(for: agent) { dirs.append((URL(fileURLWithPath: projectPath).appending(path: rel), "\(rel) (project)", .project)) }
        } else {
            for (u, label) in PluginScanner.userPluginDirectories(for: agent) { dirs.append((u, label, .user)) }
        }
        for (dir, label, scope) in dirs where FS.isDirectory(dir) {
            for plugin in FS.children(of: dir) where FS.isDirectory(plugin) && !["cache", "local", "marketplaces"].contains(plugin.lastPathComponent) {
                guard PluginScanner.manifest(in: plugin) != nil || FS.isDirectory(plugin.appending(path: "skills")) else { continue }
                let name = plugin.lastPathComponent
                let id = "\(name)@\(scope == .project ? "project" : "local")"
                let toml = enabledIds[name] ?? enabledIds[id] ?? enabledIds.first(where: { $0.key.hasPrefix(name + "@") })?.value
                let enabled = untrustedReason == nil && (toml?["enabled"]?.bool ?? true)
                var record = PluginScanner.record(root: plugin, agent: agent, identifier: id, marketplace: nil, scope: scope, projectPath: projectPath, installLocation: label, enabled: enabled, enabledScope: scope)
                if let untrustedReason { record.enabledReason = untrustedReason }
                inv.plugins.append(record)
                addPluginComponents(&inv, root: plugin, agent: agent, pluginId: id, projectPath: projectPath, enabled: enabled,
                                    disabledReason: untrustedReason ?? "plugin disabled",
                                    projectFolderTrusted: agent == .codex && projectPath != nil ? untrustedReason == nil : nil)
            }
        }
    }

    // MARK: Cursor

    private func scanCursorUser(_ inv: inout Inventory, cursor: CursorConfig) {
        let home = cursor.home
        inv.subagents += SubAgentScanner.scanMarkdownDirectory(home.appending(path: "agents"), agent: .cursor, scope: .user, projectPath: nil, pluginId: nil)
        inv.commands += CommandScanner.scanMarkdown(home.appending(path: "commands"), agent: .cursor, kind: .cursorCommand, scope: .user, projectPath: nil, pluginId: nil)
        let hooksFile = home.appending(path: "hooks.json")
        if let h = JSONC.object(at: hooksFile), let hooks = h["hooks"] as? [String: Any] {
            inv.hooks += HookScanner.parseCursorStyle(hooks, source: .init(file: hooksFile.path, agent: .cursor, scope: .user, projectPath: nil, pluginId: nil))
        }
        if let m = cursor.userMcp { inv.mcpServers += MCPScanner.fromJSONMap(m, agent: .cursor, scope: .user, projectPath: nil, pluginId: nil, sourceFile: home.appending(path: "mcp.json").path) }
        for plugin in FS.children(of: home.appending(path: "plugins/local")) where FS.isDirectory(plugin) {
            let id = plugin.lastPathComponent + "@local"
            inv.plugins.append(PluginScanner.record(root: plugin, agent: .cursor, identifier: id, marketplace: "local", scope: .user, projectPath: nil, installLocation: "~/.cursor/plugins/local", enabled: true, enabledScope: .user))
            addPluginComponents(&inv, root: plugin, agent: .cursor, pluginId: id, projectPath: nil, enabled: true)
        }
        scanUnpackedPluginDirectories(&inv, agent: .cursor, projectPath: nil, enabledIds: [:])
    }

    // MARK: Antigravity

    nonisolated func scanAntigravityUser(_ inv: inout Inventory, antigravity: AntigravityConfig, addLocation: (URL, ConfigScope, AgentKind?, Set<AgentKind>, String?) -> Void) {
        if let r = InstructionScanner.record(antigravity.globalRulesFile, kind: .userGeminiMd, loadedBy: [.antigravity], projectPath: nil) {
            inv.instructionFiles.append(r)
        }
        for f in FS.children(of: antigravity.rulesDirectory) where f.pathExtension.lowercased() == "md" && !FS.isDirectory(f) {
            if let r = InstructionScanner.record(f, kind: .antigravityRule, loadedBy: [.antigravity], projectPath: nil) { inv.instructionFiles.append(r) }
        }
        for dir in antigravity.workflowDirectories {
            inv.commands += CommandScanner.scanAntigravityWorkflows(dir, scope: .user, projectPath: nil, pluginId: nil)
        }
        if let d = JSONC.object(at: antigravity.hooksFile) {
            inv.hooks += HookScanner.parseAntigravity(d, source: .init(file: antigravity.hooksFile.path, agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil))
        }
        inv.mcpServers += MCPScanner.fromJSONMap(antigravity.mcpServers, agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil,
                                                 sourceFile: antigravity.mcpConfigFile.path)
        inv.subagents += SubAgentScanner.scanMarkdownDirectory(antigravity.home.appending(path: "agents"), agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil, recursive: false)
        let sidecarState = antigravity.settings["sidecars"] as? [String: [String: Any]] ?? [:]
        inv.antigravitySidecars = Dictionary(uniqueKeysWithValues: AntigravityDeclarations.sidecars(antigravity.home.appending(path: "sidecars")).map {
            ($0, sidecarState[$0]?.bool("enabled").map { $0 ? "Enabled" : "Disabled" } ?? "Discovered")
        })
        let ide = antigravity.home.deletingLastPathComponent().appending(path: "antigravity-ide")
        let ideMCP = ide.appending(path: "mcp_config.json")
        if let servers = JSONC.object(at: ideMCP)?["mcpServers"] as? [String: [String: Any]] {
            inv.mcpServers += MCPScanner.fromJSONMap(servers, agent: .antigravity, scope: .user, projectPath: nil, pluginId: nil, sourceFile: ideMCP.path)
        }
        scanAntigravityPlugins(&inv, directory: ide.appending(path: "plugins"), label: "Antigravity IDE", scope: .user, projectPath: nil, config: antigravity, addLocation: addLocation)
        scanAntigravityPlugins(&inv, directory: antigravity.pluginsDirectory, label: "~/.gemini/config/plugins", scope: .user, projectPath: nil,
                               config: antigravity, addLocation: addLocation)
    }

    /// `plugins/<name>/` under a customization root. "The `plugin.json` file serves as the marker declaring the directory
    /// as a plugin", and the folder bundles `skills/`, `rules/`, `mcp_config.json` and `hooks.json`, all loaded only
    /// while the plugin is on (its plugins guide, 2.18.1). Keyed by the folder's name, as Antigravity keys its switch.
    nonisolated func scanAntigravityPlugins(_ inv: inout Inventory, directory: URL, label: String, scope: ConfigScope, projectPath: String?,
                                            config: AntigravityConfig, candidates: [URL]? = nil, addLocation: (URL, ConfigScope, AgentKind?, Set<AgentKind>, String?) -> Void) {
        for plugin in candidates ?? FS.children(of: directory) {
            guard let file = AntigravityDeclarations.pluginManifest(plugin),
                  !inv.plugins.contains(where: { $0.agent == .antigravity && $0.path == plugin.path && $0.projectPath == projectPath }) else { continue }
            let manifest = JSONC.object(at: file)
            let id = plugin.lastPathComponent + "@" + (label == "Antigravity IDE" ? "antigravity-ide" : scope == .project ? "antigravity-project" : "antigravity")
            let state = config.pluginEnabled(directory: plugin, manifest: manifest)
            let mcpFile = plugin.appending(path: "mcp_config.json")
            let servers = (JSONC.object(at: mcpFile)?["mcpServers"] as? [String: [String: Any]]) ?? [:]
            let hooksFile = plugin.appending(path: "hooks.json")
            let hooks = JSONC.object(at: hooksFile).map {
                HookScanner.parseAntigravity($0, source: .init(file: hooksFile.path, agent: .antigravity, scope: .plugin, projectPath: projectPath, pluginId: id),
                                             enabledOverride: state.enabled)
            } ?? []
            let skills = plugin.appending(path: "skills")
            let rules = FS.children(of: plugin.appending(path: "rules")).filter { $0.pathExtension.lowercased() == "md" && !FS.isDirectory($0) }
            let subagents = SubAgentScanner.scanMarkdownDirectory(plugin.appending(path: "agents"), agent: .antigravity, scope: .plugin, projectPath: projectPath, pluginId: id, recursive: false)
            var issues: [String] = []
            if manifest == nil { issues.append("The plugin manifest is unreadable.") }
            var record = PluginRecord(agent: .antigravity, identifier: id, name: manifest?.string("name") ?? plugin.lastPathComponent, marketplace: nil,
                                      version: manifest?.string("version"), path: plugin.path, enabled: state.enabled, enabledScope: scope,
                                      sizeBytes: FS.directoryStats(plugin, maxEntries: 40_000).bytes,
                                      skillCount: FS.children(of: skills).filter { SkillScanner.skillFile(in: $0) != nil }.count, agentCount: subagents.count, commandCount: 0,
                                      hookCount: hooks.count, mcpServerCount: servers.count, description: manifest?.string("description"), usageCount: 0, lastUsed: nil,
                                      modified: FS.modificationDate(plugin), isCached: false, issues: issues, scope: scope, projectPath: projectPath,
                                      manifestFormat: String(file.path.dropFirst(plugin.path.count + 1)), installLocation: label)
            record.sidecars = AntigravityDeclarations.sidecars(plugin.appending(path: "sidecars"))
            if state.enabled { inv.subagents += subagents }
            record.enabledReason = state.reason
            inv.plugins.append(record)
            inv.hooks += hooks
            inv.mcpServers += MCPScanner.fromJSONMap(servers, agent: .antigravity, scope: .plugin, projectPath: projectPath, pluginId: id, sourceFile: mcpFile.path,
                                                     disabledReason: { _ in state.enabled ? nil : "plugin disabled" })
            guard state.enabled else { continue }
            addLocation(skills, .plugin, .antigravity, [.antigravity], id)
            // "Rules in `plugins/<name>/rules/` are merged into the active rule set"; a plugin's `rules/AGENTS.md` is plain
            // Markdown with no front matter, so it loads every session.
            for f in rules {
                if let r = InstructionScanner.record(f, kind: .antigravityRule, loadedBy: [.antigravity], projectPath: projectPath) { inv.instructionFiles.append(r) }
            }
        }
    }

    /// One workspace customization root of a project (`.agents/`, `.agent/`, `_agents/` or `_agent/`): its skills, rules,
    /// workflows, hooks and plugins.
    nonisolated func scanAntigravityWorkspace(_ base: URL, project: String, inv: inout Inventory, config: AntigravityConfig,
                                              addLocation: (URL, ConfigScope, AgentKind?, Set<AgentKind>, String?) -> Void) {
        // `.agents/skills` is listed once for every agent that reads it, by the caller.
        if base.lastPathComponent != ".agents" { addLocation(base.appending(path: "skills"), .project, .antigravity, [.antigravity], nil) }
        inv.commands += CommandScanner.scanAntigravityWorkflows(base.appending(path: "workflows"), scope: .project, projectPath: project, pluginId: nil)
        for f in FS.children(of: base.appending(path: "rules")) where f.pathExtension.lowercased() == "md" && !FS.isDirectory(f) {
            if let r = InstructionScanner.record(f, kind: .antigravityRule, loadedBy: [.antigravity], projectPath: project) { inv.instructionFiles.append(r) }
        }
        let hooksFile = base.appending(path: "hooks.json")
        if let d = JSONC.object(at: hooksFile) {
            inv.hooks += HookScanner.parseAntigravity(d, source: .init(file: hooksFile.path, agent: .antigravity, scope: .project, projectPath: project, pluginId: nil))
        }
        scanAntigravityPlugins(&inv, directory: base.appending(path: "plugins"), label: "\(base.lastPathComponent)/plugins (project)", scope: .project,
                               projectPath: project, config: config, addLocation: addLocation)
    }

    // MARK: OpenCode

    private func scanOpenCodeUser(_ inv: inout Inventory, opencode: OpenCodeConfig) {
        let home = opencode.home
        for d in ["agents", "agent"] { inv.subagents += SubAgentScanner.scanMarkdownDirectory(home.appending(path: d), agent: .opencode, scope: .user, projectPath: nil, pluginId: nil, recursive: false) }
        inv.subagents += SubAgentScanner.scanOpenCodeJSON(opencode.agents, configPath: opencode.configPath, projectPath: nil)
        for d in ["commands", "command"] { inv.commands += CommandScanner.scanMarkdown(home.appending(path: d), agent: .opencode, kind: .opencodeCommand, scope: .user, projectPath: nil, pluginId: nil) }
        inv.mcpServers += MCPScanner.fromJSONMap(opencode.mcp, agent: .opencode, scope: .user, projectPath: nil, pluginId: nil, sourceFile: opencode.configPath)
        for p in opencode.plugins {
            inv.plugins.append(PluginRecord(agent: .opencode, identifier: p + "@npm", name: p, marketplace: "npm", version: nil, path: nil, enabled: true, enabledScope: .user, sizeBytes: 0,
                                            skillCount: 0, agentCount: 0, commandCount: 0, hookCount: 0, mcpServerCount: 0, description: nil, usageCount: 0, lastUsed: nil, modified: nil, isCached: false, issues: []))
        }
        for p in opencode.config.stringArray("instructions") ?? [] where !p.contains("*") {
            if var r = InstructionScanner.record(URL(fileURLWithPath: FS.expandTilde(p)), kind: .opencodeInstruction, loadedBy: [.opencode], projectPath: nil) {
                r.isGlobalOpenCodeInstruction = true
                inv.instructionFiles.append(r)
            }
        }
        // The global rules file every OpenCode session loads: the first of these that exists (1.14.29, `Instruction`'s
        // system paths). None was inventoried, so OpenCode's forecast left it out and no table named it. The user's
        // CLAUDE.md, when it is the one, is the record Claude Code's scan already holds, now read by OpenCode too.
        let environment = LoginEnvironment.shared
        var global: [URL] = []
        if let dir = environment.value(for: "OPENCODE_CONFIG_DIR")?.nonEmpty { global.append(URL(fileURLWithPath: FS.expandTilde(dir)).appending(path: "AGENTS.md")) }
        global.append(home.appending(path: "AGENTS.md"))
        if environment.value(for: "OPENCODE_DISABLE_CLAUDE_CODE_PROMPT")?.nonEmpty == nil { global.append(FS.home.appending(path: ".claude/CLAUDE.md")) }
        if let file = global.first(where: { FS.exists($0) && !FS.isDirectory($0) }) {
            if let i = inv.instructionFiles.firstIndex(where: { $0.path == file.path }) {
                inv.instructionFiles[i].loadedBy.insert(.opencode)
                inv.instructionFiles[i].isGlobalOpenCodeInstruction = true
            } else if var r = InstructionScanner.record(file, kind: .opencodeInstruction, loadedBy: [.opencode], projectPath: nil) {
                r.isGlobalOpenCodeInstruction = true
                inv.instructionFiles.append(r)
            }
        }
    }

    // MARK: Copilot

    private func scanCopilotUser(_ inv: inout Inventory, copilot: CopilotConfig) {
        inv.subagents += SubAgentScanner.scanMarkdownDirectory(copilot.home.appending(path: "agents"), agent: .copilot, scope: .user, projectPath: nil, pluginId: nil)
        inv.mcpServers += MCPScanner.fromJSONMap(copilot.mcpServers, agent: .copilot, scope: .user, projectPath: nil, pluginId: nil, sourceFile: copilot.home.appending(path: "mcp-config.json").path)
        scanUnpackedPluginDirectories(&inv, agent: .copilot, projectPath: nil, enabledIds: [:])
    }

    // MARK: Projects

    /// When the home directory itself is used as a project, only the plain instruction files count — and the
    /// Claude Code servers that belong to the home directory as a project.
    ///
    /// `claude mcp add` run from `~` writes to local scope by default, which is `projects["<home>"].mcpServers`
    /// in `~/.claude.json`, and a session started there reads `~/.mcp.json` as its project file. Neither is a
    /// user-level config dir, and neither is read by `scanClaudeUser` (that reads the top-level `mcpServers`,
    /// user scope), so returning early left both out of every inventory. The settings passed are the user
    /// files alone: at home, `projectSettingsFiles` would name those same two files a second time.
    private nonisolated func scanHomeAsProject(_ root: URL, inv: inout Inventory, installed: Set<AgentKind>, claude: ClaudeConfig) {
        let present = Set(["AGENTS.md", "AGENTS.override.md"].filter { FS.exists(root.appending(path: $0)) })
        let claudeAgents = installed.contains(.claude) && InstructionScanner.claudeReadsAgentsMd(
            in: root.path, mode: claude.instructionFilesMode, version: inv.agents.first { $0.kind == .claude }?.version, home: root.path)
        for (rel, kind, agents) in [("CLAUDE.md", InstructionKind.claudeMd, InstructionScanner.projectInstructionReaders("CLAUDE.md", present: present, installed: installed)), ("AGENTS.md", .agentsMd, InstructionScanner.projectInstructionReaders("AGENTS.md", present: present, installed: installed, claudeReadsAgentsMd: claudeAgents)), ("AGENTS.override.md", .agentsOverride, installed.intersection([.codex])), ("GEMINI.md", .geminiMd, InstructionScanner.projectInstructionReaders("GEMINI.md", present: present, installed: installed))] {
            let u = root.appending(path: rel)
            if FS.exists(u), let r = InstructionScanner.record(u, kind: kind, loadedBy: agents, projectPath: root.path) { inv.instructionFiles.append(r) }
        }
        if installed.contains(.claude) {
            let dotMCP = root.appending(path: ".mcp.json")
            let mcpJson = ConfigurationScan.json(at: dotMCP, strict: true).map { (path: dotMCP.path, servers: ($0["mcpServers"] as? [String: [String: Any]]) ?? [:]) }
            inv.mcpServers += MCPScanner.claudeProjectServers(project: root.path, entry: claude.projectEntry(root.path) ?? [:], stateFile: claude.stateFile.path,
                                                              settings: claude.userSettingsFiles.map(\.dict), mcpJson: mcpJson)
        }
    }

    /// `home` is the person's home directory; a parameter so a fixture can stand in for it.
    nonisolated func scanProject(_ path: String, inv: inout Inventory, installed: Set<AgentKind>, claude: ClaudeConfig, codex: CodexConfig,
                                 antigravity: AntigravityConfig = AntigravityConfig(),
                                 copilotTrustedFolders: [String] = [],
                                 addLocation: (URL, ConfigScope, AgentKind?, Set<AgentKind>, String?) -> Void, home: URL = FS.home) {
        let root = URL(fileURLWithPath: path)
        // The home directory is a valid project, but its .claude/.codex/… folders are the user-level config dirs, already scanned.
        let isHome = root.standardizedFileURL.path == home.standardizedFileURL.path
        func exists(_ rel: String) -> URL? {
            if isHome, let first = rel.split(separator: "/").first, [".claude", ".codex", ".cursor", ".gemini", ".copilot", ".opencode", ".agents"].contains(String(first)) { return nil }
            let u = root.appending(path: rel); return FS.exists(u) ? u : nil
        }
        if isHome { return scanHomeAsProject(root, inv: &inv, installed: installed, claude: claude) }

        // Shared instruction files
        let present = Set(["AGENTS.md", "AGENTS.override.md"].filter { exists($0) != nil })
        let claudeAgents = installed.contains(.claude) && present.contains("AGENTS.md") && InstructionScanner.claudeReadsAgentsMd(
            in: path, mode: claude.instructionFilesMode, version: inv.agents.first { $0.kind == .claude }?.version, home: home.path)
        func readers(_ name: String) -> Set<AgentKind> {
            InstructionScanner.projectInstructionReaders(name, present: present, installed: installed, claudeReadsAgentsMd: claudeAgents)
        }
        if let u = exists("AGENTS.md") { if let r = InstructionScanner.record(u, kind: .agentsMd, loadedBy: readers("AGENTS.md"), projectPath: path) { inv.instructionFiles.append(r) } }
        if let u = exists("AGENTS.override.md") { if let r = InstructionScanner.record(u, kind: .agentsOverride, loadedBy: readers("AGENTS.override.md"), projectPath: path) { inv.instructionFiles.append(r) } }
        addLocation(root.appending(path: ".agents/skills"), .shared, nil, installed.intersection([.codex, .cursor, .antigravity, .opencode, .copilot]), nil)

        // Cursor and OpenCode read a project's `.claude/skills` too, whether or not Claude Code is installed.
        if !installed.isDisjoint(with: [.claude, .cursor, .opencode, .copilot]) {
            addLocation(root.appending(path: ".claude/skills"), .project, .claude, installed.intersection([.claude, .cursor, .opencode, .copilot]), nil)
        }
        // Whoever reads it, not whether Claude Code is installed: OpenCode reads a root `CLAUDE.md` when there is no
        // `AGENTS.md` (`projectInstructionReaders`), and the file used to vanish with Claude Code, taking its cost
        // out of OpenCode's forecast. The other two names are Claude Code's alone and stay in its branch.
        if let u = exists("CLAUDE.md"), !readers("CLAUDE.md").isEmpty,
           let r = InstructionScanner.record(u, kind: .claudeMd, loadedBy: readers("CLAUDE.md"), projectPath: path) { inv.instructionFiles.append(r) }
        if installed.contains(.claude) {
            inv.subagents += SubAgentScanner.scanMarkdownDirectory(root.appending(path: ".claude/agents"), agent: .claude, scope: .project, projectPath: path, pluginId: nil)
            inv.commands += CommandScanner.scanMarkdown(root.appending(path: ".claude/commands"), agent: .claude, kind: .claudeCommand, scope: .project, projectPath: path, pluginId: nil)
            for (rel, kind) in [(".claude/CLAUDE.md", InstructionKind.claudeMd), ("CLAUDE.local.md", .claudeLocalMd)] {
                if let u = exists(rel), let r = InstructionScanner.record(u, kind: kind, loadedBy: readers(rel), projectPath: path) { inv.instructionFiles.append(r) }
            }
            if let en = FS.deepEnumerator(of: root.appending(path: ".claude/rules"), keys: nil) {
                for case let f as URL in en where f.pathExtension == "md" {
                    if let r = InstructionScanner.record(f, kind: .claudeRule, loadedBy: [.claude], projectPath: path) { inv.instructionFiles.append(r) }
                }
            }
            let projectSettings = claude.projectSettingsFiles(path)
            for f in projectSettings {
                if let hooks = f.dict["hooks"] as? [String: Any] {
                    inv.hooks += HookScanner.parseClaudeStyle(hooks, source: .init(file: f.path, agent: .claude, scope: .project, projectPath: path, pluginId: nil), enabledOverride: !claude.disablesAllHooks(project: path))
                }
            }
            let mcpJson = exists(".mcp.json").flatMap { u in ConfigurationScan.json(at: u, strict: true).map { (path: u.path, servers: ($0["mcpServers"] as? [String: [String: Any]]) ?? [:]) } }
            inv.mcpServers += MCPScanner.claudeProjectServers(project: path, entry: claude.projectEntry(path) ?? [:], stateFile: claude.stateFile.path,
                                                              settings: claude.userSettingsFiles.map(\.dict), repoSettings: projectSettings.map(\.dict),
                                                              trusted: claude.folderIsTrusted(path), mcpJson: mcpJson)
        }
        if !installed.isDisjoint(with: [.codex, .cursor]) {
            addLocation(root.appending(path: ".codex/skills"), .project, .codex, installed.intersection([.codex, .cursor]), nil)
        }
        if installed.contains(.codex) {
            let config = CodexConfig.projectConfig(path)
            let trusted = codex.loadsProjectConfig(path)
            // Untrusted layers cannot affect active policy, so the capability inspector deliberately
            // excludes them. Still show when the inventory could not inspect this project's settings.
            if !trusted, let issue = config?.error {
                inv.warnings.append("\(FS.abbreviate(path))/.codex/config.toml — \(issue)")
            }
            scanUnpackedPluginDirectories(&inv, agent: .codex, projectPath: path, enabledIds: (config?["plugins"]?.table ?? [:]).compactMapValues(\.table),
                                          untrustedReason: trusted ? nil : "project not trusted; Codex ignores its .codex folder")
            // A `.codex/` with no `config.toml` is still a layer, with nothing in it but what it holds beside the file: Codex reads
            // its `agents/*.toml` roles all the same.
            if let doc = config ?? (FS.isDirectory(root.appending(path: ".codex")) ? TOMLDocument() : nil) {
                // Roles load from a layer Codex loads, which an untrusted project's is not: its servers, plugins and hooks are listed
                // disabled for that reason, and its roles were listed as running.
                inv.subagents += SubAgentScanner.scanCodex(config: codex, projectPath: path, projectDoc: doc).map { role in
                    guard !trusted else { return role }
                    var role = role
                    role.disabled = true
                    role.skipReason = role.skipReason ?? "project not trusted; Codex ignores its .codex folder"
                    return role
                }
                inv.mcpServers += MCPScanner.codexProjectServers(doc: doc, project: path, sourceFile: root.appending(path: ".codex/config.toml").path,
                                                                 trusted: trusted)
            }
            // Under the same two switches as everything else Codex reads from here: `[features] hooks` (honoured for
            // `~/.codex/hooks.json` above) and the project's trust, which decides whether this `.codex/` layer loads
            // at all (`codexProjectServers`). Listed as enabled regardless, an untrusted repository's hooks were
            // charged to the start-up estimate as if Codex ran them.
            if let h = exists(".codex/hooks.json"), let d = JSONC.object(at: h) {
                inv.hooks += HookScanner.parseClaudeStyle((d["hooks"] as? [String: Any]) ?? [:], source: .init(file: h.path, agent: .codex, scope: .project, projectPath: path, pluginId: nil),
                                                         enabledOverride: (codex.features["hooks"] ?? true) && trusted)
            }
        }
        if installed.contains(.cursor) {
            addLocation(root.appending(path: ".cursor/skills"), .project, .cursor, [.cursor], nil)
            scanUnpackedPluginDirectories(&inv, agent: .cursor, projectPath: path, enabledIds: [:])
            inv.subagents += SubAgentScanner.scanMarkdownDirectory(root.appending(path: ".cursor/agents"), agent: .cursor, scope: .project, projectPath: path, pluginId: nil)
            inv.commands += CommandScanner.scanMarkdown(root.appending(path: ".cursor/commands"), agent: .cursor, kind: .cursorCommand, scope: .project, projectPath: path, pluginId: nil)
            for f in FS.children(of: root.appending(path: ".cursor/rules")) where ["mdc", "md"].contains(f.pathExtension) {
                if let r = InstructionScanner.record(f, kind: .cursorRule, loadedBy: [.cursor], projectPath: path) { inv.instructionFiles.append(r) }
            }
            if let u = exists(".cursorrules"), let r = InstructionScanner.record(u, kind: .cursorrules, loadedBy: [.cursor], projectPath: path) { inv.instructionFiles.append(r) }
            if let h = exists(".cursor/hooks.json"), let d = JSONC.object(at: h), let hooks = d["hooks"] as? [String: Any] {
                inv.hooks += HookScanner.parseCursorStyle(hooks, source: .init(file: h.path, agent: .cursor, scope: .project, projectPath: path, pluginId: nil))
            }
            if let m = exists(".cursor/mcp.json"), let d = ConfigurationScan.json(at: m) {
                inv.mcpServers += MCPScanner.fromJSONMap((d["mcpServers"] as? [String: [String: Any]]) ?? [:], agent: .cursor, scope: .project, projectPath: path, pluginId: nil, sourceFile: m.path)
            }
        }
        if installed.contains(.antigravity) {
            // AGENTS.md is read above, with every agent that reads it.
            if let u = exists("GEMINI.md"), let r = InstructionScanner.record(u, kind: .geminiMd, loadedBy: readers("GEMINI.md"), projectPath: path) {
                inv.instructionFiles.append(r)
            }
            for name in AntigravityLayout.workspaceRoots {
                guard let base = exists(name), FS.isDirectory(base) else { continue }
                scanAntigravityWorkspace(base, project: path, inv: &inv, config: antigravity, addLocation: addLocation)
            }
        }
        if installed.contains(.opencode) {
            for d in [".opencode/skills", ".opencode/skill"] { addLocation(root.appending(path: d), .project, .opencode, [.opencode], nil) }
            for d in [".opencode/agents", ".opencode/agent"] { inv.subagents += SubAgentScanner.scanMarkdownDirectory(root.appending(path: d), agent: .opencode, scope: .project, projectPath: path, pluginId: nil, recursive: false) }
            for d in [".opencode/commands", ".opencode/command"] { inv.commands += CommandScanner.scanMarkdown(root.appending(path: d), agent: .opencode, kind: .opencodeCommand, scope: .project, projectPath: path, pluginId: nil) }
            if let cfg = OpenCodeConfig.projectConfig(path) {
                let file = exists("opencode.jsonc")?.path ?? root.appending(path: "opencode.json").path
                inv.mcpServers += MCPScanner.fromJSONMap((cfg["mcp"] as? [String: [String: Any]]) ?? [:], agent: .opencode, scope: .project, projectPath: path, pluginId: nil, sourceFile: file)
                inv.subagents += SubAgentScanner.scanOpenCodeJSON((cfg["agent"] as? [String: [String: Any]]) ?? [:], configPath: file, projectPath: path)
            }
        }
        if installed.contains(.copilot) {
            addLocation(root.appending(path: ".github/skills"), .project, .copilot, [.copilot], nil)
            scanUnpackedPluginDirectories(&inv, agent: .copilot, projectPath: path, enabledIds: [:])
            inv.subagents += SubAgentScanner.scanMarkdownDirectory(root.appending(path: ".github/agents"), agent: .copilot, scope: .project, projectPath: path, pluginId: nil, recursive: false)
            inv.commands += CommandScanner.scanMarkdown(root.appending(path: ".github/prompts"), agent: .copilot, kind: .copilotPrompt, scope: .project, projectPath: path, pluginId: nil, suffix: ".prompt.md")
            if let u = exists(".github/copilot-instructions.md"), let r = InstructionScanner.record(u, kind: .copilotInstructions, loadedBy: [.copilot], projectPath: path) { inv.instructionFiles.append(r) }
            for rel in [".copilot/mcp-config.json", ".github/mcp.json", ".mcp.json"] {
                if let m = exists(rel), let d = ConfigurationScan.json(at: m) {
                    inv.mcpServers += MCPScanner.copilotProjectServers(d, project: path, sourceFile: m.path,
                        trusted: copilotTrustedFolders.contains { CapabilityResolver.applies($0, to: path) }).map {
                            var server = $0
                            if rel == ".copilot/mcp-config.json" { server.unknownStateReason = "Legacy project path. Current Copilot CLI documentation names .mcp.json and .github/mcp.json; this path is not qualified." }
                            return server
                        }
                }
            }
        }
    }
}
