import Foundation

/// Where a folder's repository is rooted, and where a linked worktree's main checkout is.
///
/// Both agents decide trust by the repository, not the folder: Claude Code keys `~/.claude.json`'s `projects` by the
/// repository's root — a linked worktree by its main checkout's — and Codex checks the folder's own entry, then the
/// project root, then the main checkout's (`resolve_root_git_project_for_trust`). Looked up by the folder alone, a
/// worktree of a trusted repository, or a folder inside one, read as untrusted.
enum GitRoots {
    /// The folder holding the nearest `.git` at or above `path`, and the main checkout's folder when that `.git` is the file a
    /// linked worktree has (`gitdir: <main>/.git/worktrees/<name>`).
    static func of(_ path: String) -> (repository: String, main: String?)? {
        var dir = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<64 {
            let dotGit = dir.appending(path: ".git")
            if FS.exists(dotGit) {
                if !FS.isDirectory(dotGit), let text = FS.readString(dotGit, maxBytes: 4_096) {
                    let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                    if line.hasPrefix("gitdir:") {
                        let gitdir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
                        let absolute = gitdir.hasPrefix("/") ? gitdir : dir.appending(path: gitdir).standardizedFileURL.path
                        let parts = absolute.components(separatedBy: "/.git/worktrees/")
                        if parts.count == 2, !parts[0].isEmpty { return (dir.path, parts[0]) }
                    }
                }
                return (dir.path, nil)
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
        return nil
    }
}


/// Inventory parsers can expand every Unicode scalar into a Character. Bound the read before
/// decoding, including for an untrusted project. Editors still read their complete snapshots.
enum ConfigurationScan {
    static let byteLimit = JSONC.lenientLimit
    typealias Reader = (URL, Int) -> (data: Data?, attempt: GuardedIO.Attempt)

    static func guardedRead(_ file: URL, _ maximum: Int) -> (data: Data?, attempt: GuardedIO.Attempt) {
        GuardedIO.readData(file, maxBytes: maximum)
    }

    static func limitIssue(_ limit: Int = byteLimit) -> String {
        "The file exceeds Herdway’s \(limit / (1 << 20)) MiB scan limit. Its configuration could not be verified."
    }

    static func read(_ file: URL, limit: Int = byteLimit, using reader: Reader = guardedRead) -> (data: Data?, issue: String?) {
        // A complete object or TOML table can end right at the limit with more settings after it.
        // Probe one extra byte on the same read so a valid prefix can never stand in for the file.
        let result = reader(file, limit + 1)
        guard let data = result.data else { return (nil, result.attempt.outcome.explanation) }
        guard data.count <= limit else { return (nil, limitIssue(limit)) }
        return (data, nil)
    }

    /// The corresponding policy layer reports skipped settings, even if there are no records to show.
    static func json(at file: URL, strict: Bool = false) -> [String: Any]? {
        guard let data = read(file).data, !strict || JSONC.strictError(data) == nil else { return nil }
        return JSONC.parse(data) as? [String: Any]
    }
}

extension TOMLParser {
    /// Only inventory reads have a byte budget. An absent layer has no document, while a skipped one
    /// carries its own diagnostic and no partial assignments. Editing calls `parse` on the full text.
    static func scan(_ file: URL, using reader: ConfigurationScan.Reader = ConfigurationScan.guardedRead)
        -> (text: String?, document: TOMLDocument)? {
        let result = ConfigurationScan.read(file, using: reader)
        guard let data = result.data else {
            return result.issue.map { (nil, TOMLDocument(error: $0)) }
        }
        let text = String(decoding: data, as: UTF8.self)
        return (text, parse(text))
    }
}

/// Read-only views over each agent's configuration files. Instances are cheap and created per scan.
struct ClaudeConfig: @unchecked Sendable {
    let home: URL
    let stateFile: URL              // ~/.claude.json
    let userSettings: [String: Any]
    let state: [String: Any]
    let userSettingsPath: String
    /// `settings.local.json`, which Claude Code merges over `settings.json` at the same scope. Kept separate
    /// rather than pre-merged so a switch row can name the file the value actually came from: "configured"
    /// is only useful if it says which file to open.
    let localSettings: [String: Any]
    let localSettingsPath: String
    /// `state["projects"]`, cast once. A computed property cast every entry on each read, and a scan reads it for every
    /// project — two to eight times in `folderIsTrusted` — so the scan grew with the square of the projects listed:
    /// 0.6 s at 100 and a minute at 1,000.
    let projectEntries: [String: [String: Any]]

    /// Entries in Claude's state are independent. A null or malformed row must not discard the
    /// rest of the project's servers, or every project and usage counter in its respective map.
    static func stateEntries(_ value: Any?) -> [String: [String: Any]] {
        (value as? [String: Any])?.compactMapValues { $0 as? [String: Any] } ?? [:]
    }

    /// The user settings path without reading anything, for call sites that only need somewhere to write.
    static var defaultUserSettingsPath: String { AgentKind.claude.homeDirectory.appending(path: "settings.json").path }

    /// The same location as Claude Code, including a relocated configuration directory. Resolving it
    /// alone must not read all the settings merely to install a file watcher.
    static var defaultStateFile: URL {
        let relocated = AgentKind.claude.homeOverrideVariable.flatMap { LoginEnvironment.shared.value(for: $0) }?.isEmpty == false
        return (relocated ? AgentKind.claude.homeDirectory : FS.home).appending(path: ".claude.json")
    }

    /// Only fields used by the inventory/trust readers below. Usage and last-session metrics still
    /// reach the next scan, at most five minutes later; they do not justify rescanning every skill.
    static func inventoryFingerprint(state: [String: Any]) -> String? {
        let projectKeys = ["mcpServers", "disabledMcpServers", "disabledMcpjsonServers", "enabledMcpjsonServers",
                           "enableAllProjectMcpServers", "hasTrustDialogAccepted", "allowedTools"]
        var inventory = state.filter { ["mcpServers", "oauthAccount"].contains($0.key) }
        if let projects = state["projects"] as? [String: Any] {
            inventory["projects"] = projects.mapValues { value -> Any in
                guard let entry = value as? [String: Any] else { return value }
                return entry.filter { projectKeys.contains($0.key) }
            }
        } else if let projects = state["projects"] {
            inventory["projects"] = projects
        }
        guard JSONSerialization.isValidJSONObject(inventory),
              let data = try? JSONSerialization.data(withJSONObject: inventory, options: [.sortedKeys]) else { return nil }
        return FS.sha256(data)
    }

    /// nil is deliberately not a reusable fingerprint: unreadable, absent or malformed state always
    /// asks for an immediate scan, including creation/deletion at the watched path.
    static func inventoryFingerprint(at file: URL) -> String? {
        JSONC.object(at: file).flatMap { inventoryFingerprint(state: $0) }
    }

    init() {
        home = AgentKind.claude.homeDirectory
        // With CLAUDE_CONFIG_DIR set, Claude Code keeps `.claude.json` inside that directory, not in $HOME.
        stateFile = Self.defaultStateFile
        userSettingsPath = home.appending(path: "settings.json").path
        // Strictly, as Claude Code reads them: a file it rejects holds no setting (`JSONC.strictObject`).
        userSettings = ConfigurationScan.json(at: URL(fileURLWithPath: userSettingsPath), strict: true) ?? [:]
        localSettingsPath = home.appending(path: "settings.local.json").path
        localSettings = ConfigurationScan.json(at: URL(fileURLWithPath: localSettingsPath), strict: true) ?? [:]
        state = JSONC.object(at: stateFile) ?? [:]
        projectEntries = Self.stateEntries(state["projects"])
        managedAgentsMdOptions = Self.agentsMdOptions(in: ConfigurationScan.json(at: URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json"), strict: true) ?? [:])
    }

    /// Claude Code's "Project instructions" setting — which of CLAUDE.md and AGENTS.md it loads — from managed settings,
    /// then the user's settings.json, option by option: the only files it reads the setting from (its memory docs).
    /// `InstructionScanner.claudeReadsAgentsMd` says what each value means.
    var instructionFilesMode: String {
        let user = Self.agentsMdOptions(in: userSettings)
        return Self.instructionFilesMode(instructionFiles: managedAgentsMdOptions["instructionFiles"] ?? user["instructionFiles"],
                                         projectInstructions: managedAgentsMdOptions["projectInstructions"] ?? user["projectInstructions"])
    }
    let managedAgentsMdOptions: [String: Any]

    /// `pluginConfigs` → `cc-plugin-agents-md@builtin` (`agents-md@builtin` before 2.1.285) → `options`.
    static func agentsMdOptions(in settings: [String: Any]) -> [String: Any] {
        let configs = settings["pluginConfigs"] as? [String: Any]
        for id in ["cc-plugin-agents-md@builtin", "agents-md@builtin"] {
            if let options = (configs?[id] as? [String: Any])?["options"] as? [String: Any] { return options }
        }
        return [:]
    }

    /// The two options as Claude Code 2.1.331 reads them. A recognised `instructionFiles` other than the default decides.
    /// Otherwise the option it replaced, `projectInstructions` (none, claude, agents-fallback, both), still decides where
    /// it is set — "honoured for now", Claude Code logs — and any other value there means CLAUDE.md only.
    static func instructionFilesMode(instructionFiles: Any?, projectInstructions: Any?) -> String {
        let fallback = "claude-md-or-agents-md"
        let modes = ["claude-md", fallback, "claude-md-and-agents-md", "managed-only"]
        let chosen = (instructionFiles as? String).flatMap { modes.contains($0) ? $0 : nil } ?? fallback
        guard chosen == fallback, let older = projectInstructions else { return chosen }
        let named = ["none": "managed-only", "claude": "claude-md", "agents-fallback": fallback, "both": "claude-md-and-agents-md"]
        return (older as? String).flatMap { named[$0] } ?? "claude-md"
    }

    /// The same view over settings supplied directly. Fixtures need a `settings.json` that says something
    /// specific — `effortLevel: xhigh` against transcripts that ran at `max` is the whole point of the switch
    /// list — and reading the user's own file makes that assertion a statement about their machine.
    init(home: URL, userSettingsPath: String, userSettings: [String: Any], state: [String: Any] = [:],
         localSettings: [String: Any] = [:]) {
        self.home = home
        self.stateFile = home.appending(path: ".claude.json")
        self.userSettingsPath = userSettingsPath
        self.userSettings = userSettings
        self.localSettingsPath = home.appending(path: "settings.local.json").path
        self.localSettings = localSettings
        self.state = state
        self.projectEntries = Self.stateEntries(state["projects"])
        self.managedAgentsMdOptions = [:]
    }

    /// A user-scope setting and the file it came from, local settings first — the order Claude Code merges
    /// them in. Returns nil when neither file sets the key, which is a different answer from "the default".
    func userSetting(_ key: String) -> (value: Any, file: String)? {
        if let v = localSettings[key] { return (v, localSettingsPath) }
        if let v = userSettings[key] { return (v, userSettingsPath) }
        return nil
    }

    /// The file a switch row should point at for one key: whichever of the two carries it, and
    /// `settings.json` when neither does, since that is where one would be added.
    func settingFile(_ key: String) -> String { userSetting(key)?.file ?? userSettingsPath }

    // Typed reads of `userSetting(_:)`. Use the same JSON scalar rules as the other readers so an integral
    // number works in a decimal setting without treating `true` as 1 or truncating a fractional day count.
    func userDouble(_ key: String) -> Double? {
        guard let v = userSetting(key)?.value else { return nil }
        return [key: v].double(key)
    }
    func userInt(_ key: String) -> Int? {
        guard let v = userSetting(key)?.value else { return nil }
        return [key: v].int(key)
    }
    func userBool(_ key: String) -> Bool? {
        guard let v = userSetting(key)?.value else { return nil }
        return [key: v].bool(key)
    }

    var userMcpServers: [String: [String: Any]] {
        Self.stateEntries(state["mcpServers"])
    }

    /// The project's entry in `~/.claude.json`, under whichever spelling Claude Code wrote it.
    ///
    /// Projects are keyed by `standardizedFileURL`, which drops the `/private` macOS hides in front of `/tmp`,
    /// `/var` and `/etc` — and Claude Code keeps the spelling its process started in, `/private/tmp/…` among
    /// them. The exact lookup missed every such entry: the project's local-scope MCP servers, its `/mcp disable`
    /// list, its last session's cost and timings.
    func projectEntry(_ path: String) -> [String: Any]? {
        for key in Self.pathSpellings(path) { if let e = projectEntries[key] { return e } }
        return nil
    }

    /// Whether the person accepted Claude Code's trust dialog for this folder: its own entry, an entry of any folder above it up to
    /// the repository it is in (`GitRoots`), or that repository's main checkout. Claude Code keeps the entry at the repository's
    /// root, so a folder inside a trusted repository, and a linked worktree of one, have none of their own and are trusted all the same.
    func folderIsTrusted(_ project: String) -> Bool {
        func accepted(_ path: String) -> Bool { projectEntry(path)?.bool("hasTrustDialogAccepted") == true }
        if accepted(project) { return true }
        let roots = GitRoots.of(project)
        // Then every folder above it, as Claude Code 2.1.284 walks them (`yS` in `hS`): up to the repository's root, inclusive, or —
        // outside a repository — to the filesystem root. Trust accepted at `repo/packages` covers `repo/packages/app/src`, and trust
        // accepted at `~/notes` covers a `~/notes/sub` that is not in any repository.
        var dir = URL(fileURLWithPath: project).standardizedFileURL.path
        for _ in 0..<64 {
            if accepted(dir) { return true }
            if dir == roots?.repository { break }
            let parent = URL(fileURLWithPath: dir).deletingLastPathComponent().path
            if parent == dir { break }
            dir = parent
        }
        return roots?.main.map(accepted) ?? false
    }

    /// `path`, and the same folder under its other spelling when it has one (`/tmp/x` and `/private/tmp/x`).
    static func pathSpellings(_ path: String) -> [String] {
        for root in ["/tmp", "/var", "/etc"] where path == root || path.hasPrefix(root + "/") { return [path, "/private" + path] }
        for root in ["/private/tmp", "/private/var", "/private/etc"] where path == root || path.hasPrefix(root + "/") {
            return [path, String(path.dropFirst("/private".count))]
        }
        return [path]
    }

    /// The two user-scope settings files, highest precedence first — the same shape, and the same order, as
    /// `projectSettingsFiles`.
    ///
    /// For a key with one value `userSetting(_:)` answers "which file won". This is for the keys where both
    /// files contribute: hooks (Claude Code runs both sets, which is why the project branch already reads the
    /// pair) and the server lists, which are unioned. Reading `settings.json` alone at user scope meant a hook
    /// declared in `settings.local.json` was in no inventory, no finding and no start-up estimate.
    /// A file that sets nothing is left out, so a caller never walks an empty dictionary.
    var userSettingsFiles: [(path: String, dict: [String: Any])] {
        var out: [(String, [String: Any])] = []
        if !localSettings.isEmpty { out.append((localSettingsPath, localSettings)) }
        if !userSettings.isEmpty { out.append((userSettingsPath, userSettings)) }
        return out
    }

    /// A user-scope map with the local file merged over the shared one, key by key.
    ///
    /// `userSetting(_:)` returns whichever file carries the key, which for a map means the nearer file
    /// replaces the whole thing. Claude Code merges these per entry, and so does the project branch below.
    private func mergedUserMap<T>(_ key: String) -> [String: T] {
        var merged = (userSettings[key] as? [String: T]) ?? [:]
        for (k, v) in (localSettings[key] as? [String: T]) ?? [:] { merged[k] = v }
        return merged
    }

    /// Settings files that apply to a project, highest precedence first.
    func projectSettingsFiles(_ project: String) -> [(path: String, scope: ConfigScope, dict: [String: Any])] {
        let local = project + "/.claude/settings.local.json"
        let shared = project + "/.claude/settings.json"
        var out: [(String, ConfigScope, [String: Any])] = []
        if let d = ConfigurationScan.json(at: URL(fileURLWithPath: local), strict: true) { out.append((local, .project, d)) }
        if let d = ConfigurationScan.json(at: URL(fileURLWithPath: shared), strict: true) { out.append((shared, .project, d)) }
        return out
    }

    /// Whether `disableAllHooks` is in force for sessions in `project` (or at user scope when nil).
    ///
    /// Claude Code reads it from the merged settings and, when it is true, runs no hook but the managed policy's
    /// — whichever file declared them. Herdway applied each file's flag to that file's own hooks only, so
    /// `disableAllHooks: true` in `~/.claude/settings.json` left every project's hooks listed as enabled, and a
    /// hook Claude Code never runs could draw a high-severity "Hook script missing". The nearest file that sets
    /// the key decides, as the merge does.
    func disablesAllHooks(project: String?) -> Bool {
        if let project {
            for f in projectSettingsFiles(project) { if let b = f.dict.bool("disableAllHooks") { return b } }
        }
        return userBool("disableAllHooks") ?? false
    }

    /// Merged `enabledPlugins` (user, then project overrides).
    func enabledPlugins(project: String? = nil) -> [String: Bool] {
        var merged = Self.pluginSwitches(userSettings["enabledPlugins"])
        for (k, v) in Self.pluginSwitches(localSettings["enabledPlugins"]) { merged[k] = v }
        if let project {
            for f in projectSettingsFiles(project).reversed() {
                for (k, v) in Self.pluginSwitches(f.dict["enabledPlugins"]) { merged[k] = v }
            }
        }
        return merged
    }

    /// One settings file's `enabledPlugins`, entry by entry.
    ///
    /// Claude Code's schema allows `true`/`false` or a list of version constraints for each plugin, and a list is
    /// a plugin that is on. The whole map used to be cast to `[String: Bool]`, so a single constrained entry
    /// failed the cast for every entry beside it: each other enabled plugin read "Cached but not listed", and its
    /// sub-agents, commands, hooks, MCP servers and skills left the inventory.
    static func pluginSwitches(_ value: Any?) -> [String: Bool] {
        guard let map = value as? [String: Any] else { return [:] }
        var out: [String: Bool] = [:]
        for (id, v) in map {
            if let on = v as? Bool, CFGetTypeID(v as CFTypeRef) == CFBooleanGetTypeID() { out[id] = on }
            else if v is [Any] { out[id] = true }
        }
        return out
    }

    func skillOverrides(project: String? = nil) -> [String: String] {
        var merged: [String: String] = mergedUserMap("skillOverrides")
        if let project {
            for f in projectSettingsFiles(project).reversed() {
                for (k, v) in (f.dict["skillOverrides"] as? [String: String]) ?? [:] { merged[k] = v }
            }
        }
        return merged
    }

    // Resolved through `userSetting(_:)` like every other switch, because Claude Code merges
    // `settings.local.json` over `settings.json` and these four decide numbers the app shows and acts on.
    // Reading `settings.json` alone made the app contradict itself: the Switches row printed the 5 % a
    // `settings.local.json` asked for while the Skills budget bar, the culling order, the context forecast
    // and the Doctor finding were all still computed at the built-in 1 %.
    var skillListingBudgetFraction: Double { userDouble("skillListingBudgetFraction") ?? 0.01 }
    var skillListingMaxDescChars: Int { userInt("skillListingMaxDescChars") ?? 1536 }
    /// Claude Code's ~15 bundled skills share the listing budget unless this is set.
    var disableBundledSkills: Bool { userBool("disableBundledSkills") ?? false }
    /// The retention the settings files ask for. `Self.retention()` answers the same question without a
    /// state-file read, and says which file carried the value.
    var cleanupPeriodDays: Int { userInt("cleanupPeriodDays").flatMap { $0 >= 1 ? $0 : nil } ?? 30 }

    /// How long Claude Code keeps transcripts, and the file that says so.
    ///
    /// A static so it can be read without `~/.claude.json`: the session index needs the retention on every
    /// pass and the state file is the expensive read in this struct (162 KB here, megabytes on a busy Mac).
    /// Local settings win over user settings, which is the order Claude Code merges them in. Nothing here
    /// writes the key; the Doctor's retention finding offers to, through a previewed settings fix.
    ///
    /// `home` is a parameter because the switch list is built from an injected config: reading the real
    /// `~/.claude` from inside a fixture made this one row a statement about the developer's own machine,
    /// and the retention row is exactly the row T18's evidence turns on.
    static func retention(home: URL = AgentKind.claude.homeDirectory) -> (days: Int, isDefault: Bool, sourceFile: String) {
        for name in ["settings.local.json", "settings.json"] {
            let path = home.appending(path: name)
            // Only a value Claude Code accepts. It refuses anything below 1 ("cleanupPeriodDays must be at least
            // 1"; a 0 once disabled transcript writes, which is not what people writing it to mean "never clean
            // up" expected) and pauses cleanup while that settings error stands, so a 0 is no retention at all.
            // Read as one, it made the window every agent is compared over 0 days wide: the Overview totals went
            // blank and every record read as excluded.
            if let d = JSONC.strictObject(at: path)?.int("cleanupPeriodDays"), d >= 1 { return (d, false, path.path) }
        }
        return (30, true, home.appending(path: "settings.json").path)
    }
    // The switches below all resolve through `userSetting(_:)`, so `settings.local.json` wins over
    // `settings.json` the way Claude Code merges them, and `settingFile(_:)` names whichever one carried the
    // value. Reading only `settings.json` would have shown "not set" for a key the user had set next to it.
    var model: String? { userSetting("model")?.value as? String }
    /// The reasoning-effort level the settings files ask for, globally and per model. What the sessions
    /// actually ran at is in the transcripts, and on this Mac the two disagree: see `SwitchInventory`.
    var effortLevel: String? { userSetting("effortLevel")?.value as? String }
    var modelEffortLevels: [String: String] {
        (mergedUserMap("modelSettings") as [String: [String: Any]]).compactMapValues { $0.string("effortLevel") }
    }
    /// Caps on what a tool result may put into the context, in characters.
    var bashOutputMaxChars: Int? { userInt("bashOutputMaxChars") }
    var taskOutputMaxChars: Int? { userInt("taskOutputMaxChars") }
    /// The `env` block the settings files export into every session, which is where a variable such as
    /// `MAX_MCP_OUTPUT_TOKENS` or `MCP_TIMEOUT` is usually set for Claude Code rather than in the login shell.
    /// Merged per variable: an `env` block in `settings.local.json` adds to the one in `settings.json`, it does
    /// not replace it.
    var envOverrides: [String: String] {
        (mergedUserMap("env") as [String: Any]).compactMapValues { v in
            if let text = v as? String { return text }
            let scalar = ["value": v]
            if let flag = scalar.bool("value") { return flag ? "true" : "false" }
            return scalar.int("value").map(String.init)
        }
    }
    var skillUsage: [String: [String: Any]] { Self.stateEntries(state["skillUsage"]) }
    var pluginUsage: [String: [String: Any]] { Self.stateEntries(state["pluginUsage"]) }
    var agentLastUsed: [String: Any] { (state["agentLastUsed"] as? [String: Any]) ?? [:] }

    /// The longest folder name Claude Code writes before it shortens one.
    static let projectDirectoryNameLimit = 200

    /// Claude Code's transcript directory name for a project path.
    ///
    /// Claude Code's own rule (`sk` in 2.1.272's bundled source), not a reading of its output: every UTF-16
    /// code unit outside [A-Za-z0-9] becomes a dash — a JavaScript regex without the `u` flag, so an emoji is
    /// two dashes and `e` + U+0301 is `e-` — and a result longer than 200 characters is cut to 200 and
    /// suffixed with `-` and the base-36 magnitude of a 32-bit hash of the original path, which keeps the
    /// folder under the file system's 255-byte name limit. Mapping per `Character` and never shortening named
    /// a folder that does not exist for any project path past that length.
    static func projectDirectoryName(for path: String) -> String {
        let units = path.utf16
        let name = String(units.map { unit -> Character in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: Character(Unicode.Scalar(UInt8(unit)))
            default: "-"
            }
        })
        guard units.count > projectDirectoryNameLimit else { return name }
        // `(h << 5) - h + charCode | 0`: 31·h + c, wrapping at 32 bits, and `Math.abs` of the result.
        var hash: Int32 = 0
        for unit in units { hash = (hash &<< 5) &- hash &+ Int32(unit) }
        return String(name.prefix(projectDirectoryNameLimit)) + "-" + String(abs(Int64(hash)), radix: 36)
    }

    var projectsDirectory: URL { home.appending(path: "projects") }
    var pluginsDirectory: URL { home.appending(path: "plugins") }
}

struct CodexConfig: Sendable {
    let home: URL
    let configPath: String
    let doc: TOMLDocument
    /// Nil for a missing or skipped file, so neither can yield a hash for empty content.
    let text: String?
    /// How Codex signs in, from `auth.json` (see `authMode(in:)`). Nil when there is no `auth.json` — the keyring
    /// store keeps none — which is not the same as an API key.
    let authMode: String?

    init() {
        home = AgentKind.codex.homeDirectory
        configPath = home.appending(path: "config.toml").path
        let scanned = TOMLParser.scan(URL(fileURLWithPath: configPath))
        text = scanned?.text
        doc = scanned?.document ?? TOMLDocument()
        authMode = Self.authMode(in: FS.readData(home.appending(path: "auth.json")))
    }

    /// The same view over a `config.toml` supplied as text, for fixtures. See `ClaudeConfig.init(home:…)`.
    init(home: URL, configPath: String, text: String, authMode: String? = nil) {
        self.home = home
        self.configPath = configPath
        self.text = text
        self.doc = TOMLParser.parse(text)
        self.authMode = authMode
    }

    /// The sign-in `auth.json` records, resolved as codex-rs resolves it when the file names none
    /// (`AuthDotJson::resolved_mode`): a personal access token, then a Bedrock key, then an `OPENAI_API_KEY`, and
    /// otherwise ChatGPT.
    ///
    /// The file holds the credentials themselves, so none of its values is decoded: `auth_mode` is read as one
    /// raw JSON string, and of every other key Herdway asks only whether it is `null`.
    static func authMode(in data: Data?) -> String? {
        guard let data, data.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }) == UInt8(ascii: "{") else { return nil }
        if let raw = JSONL.rawValue(data, topLevelKey: "auth_mode"),
           let mode = (try? JSONSerialization.jsonObject(with: raw, options: .fragmentsAllowed)) as? String {
            return mode
        }
        func present(_ key: String) -> Bool {
            guard let raw = JSONL.rawValue(data, topLevelKey: key) else { return false }
            return !raw.elementsEqual("null".utf8)
        }
        if present("personal_access_token") { return "personalAccessToken" }
        if present("bedrock_api_key") { return "bedrockApiKey" }
        if present("OPENAI_API_KEY") { return "apikey" }
        return "chatgpt"
    }

    /// Whether a sign-in goes through Codex's own backend (`AuthMode::uses_codex_backend`) — the only kind that
    /// fetches the plugins installed on the account. Nil for a mode Herdway does not know.
    static func usesCodexBackend(_ mode: String) -> Bool? {
        switch mode {
        case "chatgpt", "chatgptAuthTokens", "headers", "agentIdentity", "personalAccessToken": true
        case "apikey", "bedrockApiKey": false
        default: nil
        }
    }

    var mcpServers: [String: [String: TOMLValue]] {
        (doc["mcp_servers"]?.table ?? [:]).compactMapValues(\.table)
    }
    var plugins: [String: [String: TOMLValue]] { (doc["plugins"]?.table ?? [:]).compactMapValues(\.table) }
    var marketplaces: [String: [String: TOMLValue]] { (doc["marketplaces"]?.table ?? [:]).compactMapValues(\.table) }
    var trustedProjects: [String] { (doc["projects"]?.table ?? [:]).filter { $0.value["trust_level"]?.string == "trusted" }.map(\.key) }

    /// Whether Codex loads a project's own `.codex/config.toml`, by the decision `codex-rs` makes
    /// (`ProjectTrustContext::decision_for_dir`): the first `[projects."…"]` entry found for the directory itself,
    /// its resolved path, or the root of the git repository it is in decides, and only `trusted` loads.
    /// An untrusted project's config is "loaded but disabled" — its MCP servers do not start.
    func loadsProjectConfig(_ project: String) -> Bool {
        let entries = doc["projects"]?.table ?? [:]
        var keys = ClaudeConfig.pathSpellings(project) + [URL(fileURLWithPath: project).resolvingSymlinksInPath().path]
        var dir = URL(fileURLWithPath: project)
        while dir.path != "/" {
            // Under every spelling, like the project's own keys: the entry Codex wrote for a repository in `/tmp` is
            // `[projects."/private/tmp/…"]`, and a folder below that root found no key and read as untrusted.
            if FS.exists(dir.appending(path: ".git")) {
                keys += ClaudeConfig.pathSpellings(dir.path) + [dir.resolvingSymlinksInPath().path]
                break
            }
            dir = dir.deletingLastPathComponent()
        }
        // A linked worktree is trusted when its main checkout is: `resolve_root_git_project_for_trust` maps it there and checks it
        // after the folder's own keys and the project root. Stopped at the worktree's own `.git`, it read as untrusted, and its
        // `.codex` servers, plugins and hooks were listed disabled.
        if let main = GitRoots.of(project)?.main {
            keys += ClaudeConfig.pathSpellings(main) + [URL(fileURLWithPath: main).resolvingSymlinksInPath().path]
        }
        for key in keys {
            if let level = entries[key]?.table?["trust_level"]?.string { return level == "trusted" }
        }
        return false
    }
    var allProjects: [String] { Array((doc["projects"]?.table ?? [:]).keys) }
    /// One `[[skills.config]]` entry: it selects by `path` or by `name`, never both.
    struct SkillRule: Equatable { var path: String?; var name: String?; var enabled: Bool }

    /// `[[skills.config]]` as Codex reads it (`codex-rs/core-skills/src/config_rules.rs`), in file order. An entry
    /// with both selectors, or neither, is ignored, as Codex ignores it.
    var skillRules: [SkillRule] {
        (doc.value(at: ["skills", "config"])?.array ?? []).compactMap { entry in
            guard let t = entry.table, let enabled = t["enabled"]?.bool else { return nil }
            let path = t["path"]?.string.map(FS.expandTilde)
            let name = t["name"]?.string?.trimmingCharacters(in: .whitespaces)
            switch (path, name) {
            case (let p?, nil): return SkillRule(path: p, name: nil, enabled: enabled)
            case (nil, let n?) where !n.isEmpty: return SkillRule(path: nil, name: n, enabled: enabled)
            default: return nil
            }
        }
    }

    /// Whether Codex's rules leave this skill disabled, and the rule that did it.
    ///
    /// The rules replay in order and the last one to select the skill decides, which is `resolve_disabled_skill_paths`
    /// in codex-rs. Herdway read only `path` entries that disabled: a skill switched off by `name` — the other
    /// selector Codex's own app server writes (`SetSkillConfigByName`) — stayed enabled and in Codex's budget,
    /// and a skill disabled by one entry and enabled again by a later one stayed disabled. A path rule selects
    /// the skill's own `SKILL.md` and nothing else (`pathRule`).
    func codexSkillRule(skillFile: String, directory: String, name: String) -> SkillRule? {
        var decided: SkillRule? = nil
        for rule in skillRules {
            let selects = rule.path.map { Self.pathRule($0, selects: skillFile) } ?? (rule.name == name)
            if selects { decided = rule }
        }
        return decided.flatMap { $0.enabled ? nil : $0 }
    }

    /// Whether a `path` rule, `~` already expanded, names this skill. The one comparison the scanner reads a
    /// rule with and the editor removes one with: when they differed, a rule written `~/.codex/skills/pdf/SKILL.md`
    /// held the skill disabled and "Enable for Codex" found nothing to remove.
    ///
    /// By Codex's own rule (0.148 `skills_config.rs` and `is_skill_enabled`): the rule's path, canonicalized when it
    /// exists, against the skill's own canonical `SKILL.md` path, and nothing else. A rule naming the folder was
    /// read as disabling the skill, which Codex never does with it; and one written through a symlinked folder, or
    /// to the file behind it — Codex's own `SetSkillConfig` writes the resolved path — was not read at all.
    /// The file name alone is compared without case, as the default volume format compares it.
    static func pathRule(_ p: String, selects skillFile: String) -> Bool {
        let rule = URL(fileURLWithPath: p).resolvingSymlinksInPath()
        let file = URL(fileURLWithPath: skillFile).resolvingSymlinksInPath()
        if rule.path == file.path { return true }
        return rule.deletingLastPathComponent().path == file.deletingLastPathComponent().path
            && rule.lastPathComponent.lowercased() == file.lastPathComponent.lowercased()
    }
    /// The global instructions file Codex loads: the first of `AGENTS.override.md` and `AGENTS.md` in its home whose
    /// text is not blank (codex-rs `codex-home/src/instructions`, 0.148), or nil. Only `AGENTS.md` was read, so an
    /// override Codex loads in its place was in no inventory, and the file it replaces was charged to the forecast.
    static func globalInstructionsFile(in home: URL) -> URL? {
        for name in ["AGENTS.override.md", "AGENTS.md"] {
            let u = home.appending(path: name)
            guard FS.exists(u), !FS.isDirectory(u) else { continue }
            if let text = GuardedIO.readString(u).text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return u }
        }
        return nil
    }

    var skillsMaxContextTokens: Int? { doc.value(at: ["skills", "max_context_tokens"])?.int }
    /// The reasoning effort `config.toml` asks for. Codex records the level each turn actually ran at in its
    /// rollouts (`turn_context.effort`), so this one has a measured counterpart too.
    var modelReasoningEffort: String? { doc["model_reasoning_effort"]?.string }
    var features: [String: Bool] { (doc["features"]?.table ?? [:]).compactMapValues(\.bool) }
    var model: String? { doc["model"]?.string }
    /// `model_context_window`, which replaces the model's own window, never above its maximum.
    var modelContextWindow: Int? { doc["model_context_window"]?.int }
    /// `project_doc_max_bytes`: the bytes of the project's AGENTS.md files Codex sends, 32 KiB when unset and none at 0.
    var projectDocMaxBytes: Int? { doc["project_doc_max_bytes"]?.int.flatMap { $0 >= 0 ? $0 : nil } }
    /// `project_doc_fallback_filenames`: the names Codex looks for in a folder after `AGENTS.override.md` and `AGENTS.md`,
    /// in order — "normal project-document precedence (`AGENTS.override.md`, `AGENTS.md`, then configured fallback
    /// filenames)", 0.164. An entry that is not a plain file name is ignored, as Codex ignores it.
    var projectDocFallbackFilenames: [String] {
        (doc["project_doc_fallback_filenames"]?.array ?? []).compactMap(\.string).filter {
            !$0.isEmpty && !$0.contains("/") && $0 != "." && $0 != ".." && $0.trimmingCharacters(in: .whitespaces) == $0
        }
    }

    /// `ModelInfo::resolved_context_window` for a model, the window Codex sizes its skills budget from:
    /// `model_context_window` when set, else the model's `context_window` from Codex's own `models_cache.json`,
    /// else its `max_context_window`. Not the window a session records — that one is the usable part, after
    /// `effective_context_window_percent` holds back 5 %: 258,400 of gpt-6-astra's 272,000 on this Mac.
    func resolvedContextWindow(model: String) -> Int? {
        var context: Int? = nil, maximum: Int? = nil
        if let cache = JSONC.object(at: home.appending(path: "models_cache.json")),
           let entry = (cache["models"] as? [[String: Any]])?.first(where: { $0.string("slug") == model }) {
            context = entry.int("context_window").flatMap { $0 > 0 ? $0 : nil }
            maximum = entry.int("max_context_window").flatMap { $0 > 0 ? $0 : nil }
        }
        if let configured = modelContextWindow, configured > 0 { return maximum.map { min(configured, $0) } ?? configured }
        return context ?? maximum
    }
    var customAgents: [String: [String: TOMLValue]] {
        (doc["agents"]?.table ?? [:]).compactMapValues(\.table).filter { $0.value["config_file"] != nil || $0.value["description"] != nil }
    }

    static func projectConfig(_ project: String, using reader: ConfigurationScan.Reader = ConfigurationScan.guardedRead) -> TOMLDocument? {
        let p = URL(fileURLWithPath: project).appending(path: ".codex/config.toml")
        return TOMLParser.scan(p, using: reader)?.document
    }
}

/// Which Codex plugins load, and what decides it — codex-rs `core-plugins`, the same in 0.148 and 0.155: `load_plugins_from_layer_stack`,
/// `merge_configured_plugins_with_remote_installed` and `resolve_loaded_plugins_for_auth`.
///
/// `[plugins]` in `config.toml` is one of two sources. A sign-in through Codex's backend — ChatGPT, the default —
/// also loads every plugin installed on the account: Codex downloads each into
/// `plugins/cache/<remote marketplace>/<name>/<version>`, deletes the folder of one the account no longer lists,
/// and takes its state from the account, ignoring a `config.toml` entry for it and needing none. Reading only
/// `config.toml` marked all six such plugins on this Mac disabled, none of them being in the file — among them
/// `data-analytics`, `google-drive`, `sites` and `plugin-management` from `openai-curated-remote`, with 24 skills
/// in Codex's own listing. With that catalog on (`[features] remote_plugin`, default on) the `openai-curated`
/// entries in `config.toml` are dropped outright.
struct CodexPluginPolicy: Sendable {
    /// Every marketplace the account's plugins are downloaded into (`remote_installed_plugin_sync`).
    static let remoteMarketplaces: Set<String> = ["openai-curated-remote", "created-by-me-remote", "workspace-directory",
                                                  "workspace-shared-with-me", "workspace-shared-with-me-private",
                                                  "workspace-shared-with-me-unlisted"]
    static let curatedMarketplace = "openai-curated"
    static let remoteCuratedMarketplace = "openai-curated-remote"
    static let apiCuratedMarketplace = "openai-api-curated"

    /// `[features] plugins`, on by default. Off, Codex loads no plugin at all.
    var pluginsFeature = true
    /// `[features] remote_plugin`, on by default.
    var remotePluginFeature = true
    /// Whether the sign-in goes through Codex's backend; nil when Herdway cannot tell.
    var usesBackend: Bool?
    /// `[plugins]` from `config.toml`, by id.
    var configured: [String: [String: TOMLValue]] = [:]
    /// Ids with a version folder in the plugin cache — what codex-rs calls installed.
    var installed: Set<String> = []

    init(pluginsFeature: Bool = true, remotePluginFeature: Bool = true, usesBackend: Bool?,
         configured: [String: [String: TOMLValue]], installed: Set<String>) {
        self.pluginsFeature = pluginsFeature
        self.remotePluginFeature = remotePluginFeature
        self.usesBackend = usesBackend
        self.configured = configured
        self.installed = installed
    }

    init(config: CodexConfig, installed: Set<String>) {
        // A cached account plugin can outlive a sign-out or a change of authentication method.
        self.init(pluginsFeature: config.features["plugins"] ?? true,
                  remotePluginFeature: config.features["remote_plugin"] ?? true,
                  usesBackend: config.authMode.flatMap(CodexConfig.usesCodexBackend),
                  configured: config.plugins, installed: installed)
    }

    /// `remote_global_catalog_active`: the account's plugins stand in for the `openai-curated` entries.
    var remoteCatalogActive: Bool { pluginsFeature && remotePluginFeature && usesBackend == true }

    static func marketplace(of id: String) -> String { id.split(separator: "@", maxSplits: 1).dropFirst().first.map(String.init) ?? "" }
    static func name(of id: String) -> String { id.split(separator: "@", maxSplits: 1).first.map(String.init) ?? id }

    struct Decision: Equatable, Sendable {
        var enabled: Bool
        /// What decided it, in Codex's terms.
        var reason: String
        /// Whether `[plugins."<id>"] enabled` in `~/.codex/config.toml` decides it — the only switch Herdway writes.
        var configSwitches: Bool
        var unknown: Bool = false
    }

    func decide(_ id: String) -> Decision {
        let market = Self.marketplace(of: id)
        guard pluginsFeature else {
            return Decision(enabled: false, reason: "[features] plugins = false in config.toml, so Codex loads no plugins", configSwitches: false)
        }
        let remote = Self.remoteMarketplaces.contains(market)
        if usesBackend == nil, remote || [Self.curatedMarketplace, Self.apiCuratedMarketplace].contains(market) {
            return Decision(enabled: false, reason: "The active Codex sign-in and account plugin policy are unavailable locally. Inspect this plugin in Codex.", configSwitches: false, unknown: true)
        }
        // `resolve_loaded_plugins_for_auth`: each sign-in loads only its own curated marketplace.
        if usesBackend == false, remote || market == Self.curatedMarketplace {
            return Decision(enabled: false, reason: "Codex is signed in with an API key, which loads neither OpenAI's curated plugins nor an account's", configSwitches: false)
        }
        if usesBackend == true, market == Self.apiCuratedMarketplace {
            return Decision(enabled: false, reason: "openai-api-curated loads only for an API-key sign-in, and Codex is signed in with ChatGPT", configSwitches: false)
        }
        if remote {
            guard installed.contains(id) else {
                return Decision(enabled: false, reason: "Not installed: Codex keeps a folder in the plugin cache for every plugin installed on the account", configSwitches: false)
            }
            // Without the remote catalog, an `openai-curated` copy that is both listed and installed wins.
            if !remoteCatalogActive, market == Self.remoteCuratedMarketplace {
                let local = "\(Self.name(of: id))@\(Self.curatedMarketplace)"
                if configured[local] != nil, installed.contains(local) {
                    return Decision(enabled: false, reason: "Codex loads \(local), which config.toml lists, in its place", configSwitches: false)
                }
            }
            return Decision(enabled: false, reason: "Installed on your ChatGPT account. Its on/off state is controlled by the account and is unavailable locally. Manage it in Codex.", configSwitches: false, unknown: true)
        }
        if market == Self.curatedMarketplace, remoteCatalogActive {
            return Decision(enabled: false, reason: "Signed in with ChatGPT, Codex takes OpenAI's curated plugins from the account and ignores the openai-curated entries in config.toml", configSwitches: false)
        }
        guard let entry = configured[id] else {
            return Decision(enabled: false, reason: "Not listed under [plugins] in config.toml, so Codex does not load it", configSwitches: true)
        }
        let on = entry["enabled"]?.bool ?? true
        return Decision(enabled: on, reason: on ? "Listed under [plugins] in config.toml" : "enabled = false in config.toml", configSwitches: true)
    }
}

struct CursorConfig: Sendable {
    let home: URL
    init() { home = AgentKind.cursor.homeDirectory }
    var userMcp: [String: [String: Any]]? { (JSONC.object(at: home.appending(path: "mcp.json"))?["mcpServers"] as? [String: [String: Any]]) }
    var managedSkillManifest: [String: Any]? { JSONC.object(at: home.appending(path: "skills-cursor/.cursor-managed-skills-manifest.json")) }
}

/// Where Antigravity keeps things. Read from the guides Antigravity 2.18.1 bundles (its `agy-customizations` and
/// `migrate-workflows` skills, in `~/.gemini/antigravity/builtin/skills`) and from its folders on this Mac on 2026-10-04.
enum AntigravityLayout {
    /// `~/.gemini`, the parent of every Antigravity folder. Gemini CLI keeps its own files here too; Herdway reads none.
    static var geminiFolder: URL { FS.home.appending(path: ".gemini") }
    /// One data folder per product, named by the `--app_data_dir` its language server runs with: the Antigravity app,
    /// `agy`, Antigravity IDE.
    static let dataFolderNames = ["antigravity", "antigravity-cli", "antigravity-ide"]
    /// A workspace's customization roots: "`.agents/` (or `.agent/`, `_agents/`, `_agent/`) at the root of your
    /// project". Each holds `skills/`, `rules/`, `workflows/`, `plugins/` and `hooks.json`.
    static let workspaceRoots = [".agents", ".agent", "_agents", "_agent"]
}

/// Antigravity's global customization root, `~/.gemini/config` — "applies to all projects and workspaces run on your
/// machine" — shared by the app, `agy` and Antigravity IDE.
struct AntigravityConfig: @unchecked Sendable {
    let home: URL
    /// `config.json`: the settings the app and `agy` write (`userSettings`), and which plugins are on (`plugins`).
    let settings: [String: Any]
    init(home: URL = AgentKind.antigravity.homeDirectory) {
        self.home = home
        settings = JSONC.object(at: home.appending(path: "config.json")) ?? [:]
    }

    /// `mcp_config.json`. Antigravity before 2.0 kept it in `~/.gemini/antigravity`, and 2.0 left a link there to this
    /// one (on this Mac, `antigravity/mcp_config.json -> config/mcp_config.json`); the old file is read only when the
    /// new one is not there.
    var mcpConfigFile: URL {
        let current = home.appending(path: "mcp_config.json")
        let legacy = home.deletingLastPathComponent().appending(path: "antigravity/mcp_config.json")
        return FS.exists(current) || !FS.exists(legacy) ? current : legacy
    }
    var mcpServers: [String: [String: Any]] { (JSONC.object(at: mcpConfigFile)?["mcpServers"] as? [String: [String: Any]]) ?? [:] }
    var hooksFile: URL { home.appending(path: "hooks.json") }
    var pluginsDirectory: URL { home.appending(path: "plugins") }
    var skillsDirectory: URL { home.appending(path: "skills") }
    /// "Within any of the customization roots … Rules: Location: "rules/" (relative to the customization root)" — the
    /// system prompt's own description of its roots (2.18.1), the global one included.
    var rulesDirectory: URL { home.appending(path: "rules") }
    /// `~/.gemini/GEMINI.md`, beside the root rather than in it: the `RULE[user_global]` block of every system prompt
    /// Antigravity recorded here (2026-09-18 and 09-30 conversations).
    var globalRulesFile: URL { home.deletingLastPathComponent().appending(path: "GEMINI.md") }
    var workflowDirectories: [URL] { [home.appending(path: "global_workflows"), home.appending(path: "workflows")] }

    /// "Whether a plugin is active is recorded in your `config.json`, under a `plugins` map keyed by the plugin's
    /// **directory** name" — `{ "my-plugin": { "enabled": false } }` — and "`config.json` wins wherever it has an
    /// entry" over the plugin's own `"disabled": true` (its plugins guide, 2.18.1).
    var pluginSwitches: [String: Bool] {
        ((settings["plugins"] as? [String: Any]) ?? [:]).compactMapValues { ($0 as? [String: Any])?.bool("enabled") }
    }

    /// Whether the plugin in `directory` loads: the user's switch where `config.json` has one, else not `"disabled": true`
    /// in its `plugin.json`.
    func pluginEnabled(directory: URL, manifest: [String: Any]?) -> (enabled: Bool, reason: String?) {
        if let on = pluginSwitches[directory.lastPathComponent] { return (on, on ? nil : "turned off in ~/.gemini/config/config.json") }
        if manifest?.bool("disabled") == true { return (false, "ships disabled (\"disabled\": true in plugin.json)") }
        return (true, nil)
    }

    /// The projects Antigravity has registered, by id: `projects/<id>.json`, each naming its folders as
    /// `projectResources.resources[].folderUri` or `….gitFolder.folderUri`. A conversation names its project by this id.
    var projects: [String: String] { Self.projects(in: home.appending(path: "projects")) }

    /// Every folder of every registered project. A project's `resources` is a list — Antigravity speaks of "N active
    /// workspaces" — and each folder's GEMINI.md, AGENTS.md and `.agents/` load, not only the first's.
    var projectFolders: [String] { Self.projectFolders(in: home.appending(path: "projects")).values.flatMap { $0 } }

    /// A registration alone identifies a folder only for a single-root project. Multi-root conversations use their recorded workspace.
    static func projects(in folder: URL) -> [String: String] {
        projectFolders(in: folder).compactMapValues { paths in Set(paths).count == 1 ? paths.first : nil }
    }

    static func projectFolders(in folder: URL) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for f in FS.children(of: folder) where f.pathExtension == "json" {
            guard let d = JSONC.object(at: f) else { continue }
            let id = d.string("id") ?? f.deletingPathExtension().lastPathComponent
            let resources = ((d["projectResources"] as? [String: Any])?["resources"] as? [[String: Any]]) ?? []
            let paths = resources.compactMap { r in r.string("folderUri") ?? (r["gitFolder"] as? [String: Any])?.string("folderUri") }.compactMap(Self.path(fromFileURI:))
            if !paths.isEmpty { out[id] = paths }
        }
        return out
    }

    /// The folders `agy` was told to trust (`trustedWorkspaces` in `~/.gemini/antigravity-cli/settings.json`, "the CLI is
    /// configured via" that file).
    var cliTrustedWorkspaces: [String] {
        JSONC.object(at: home.deletingLastPathComponent().appending(path: "antigravity-cli/settings.json"))?.stringArray("trustedWorkspaces") ?? []
    }

    /// `file:///Users/me/proj` → `/Users/me/proj`. Anything but a local file URI is no folder.
    static func path(fromFileURI uri: String) -> String? {
        guard let u = URL(string: uri), u.isFileURL, u.path.hasPrefix("/"),
              u.host == nil || u.host == "" || u.host?.lowercased() == "localhost" else { return nil }
        return u.standardizedFileURL.path
    }
}

struct OpenCodeConfig: @unchecked Sendable {
    let home: URL
    let configPath: String
    let config: [String: Any]
    init() {
        home = AgentKind.opencode.homeDirectory
        let jsonc = home.appending(path: "opencode.jsonc"), json = home.appending(path: "opencode.json")
        if FS.exists(jsonc) { configPath = jsonc.path } else { configPath = json.path }
        config = ConfigurationScan.json(at: URL(fileURLWithPath: configPath)) ?? [:]
    }
    var mcp: [String: [String: Any]] { (config["mcp"] as? [String: [String: Any]]) ?? [:] }
    var agents: [String: [String: Any]] { (config["agent"] as? [String: [String: Any]]) ?? [:] }
    var plugins: [String] { config.stringArray("plugin") ?? [] }
    var model: String? { config.string("model") }
    var dataDirectory: URL { FS.home.appending(path: ".local/share/opencode") }
    static func projectConfig(_ project: String) -> [String: Any]? {
        for name in ["opencode.jsonc", "opencode.json"] {
            let result = ConfigurationScan.read(URL(fileURLWithPath: project).appending(path: name))
            // Inventory attributes the definitions to the preferred file. Only fall through
            // to the other spelling when the preferred file was genuinely absent.
            if let data = result.data { return JSONC.parse(data) as? [String: Any] }
            if result.issue != nil { return nil }
        }
        return nil
    }
}

struct CopilotConfig: @unchecked Sendable {
    let home: URL
    let config: [String: Any]
    init() {
        home = AgentKind.copilot.homeDirectory
        config = JSONC.object(at: home.appending(path: "config.json")) ?? [:]
    }
    var mcpServers: [String: [String: Any]] { (JSONC.object(at: home.appending(path: "mcp-config.json"))?["mcpServers"] as? [String: [String: Any]]) ?? [:] }
    var trustedFolders: [String] { config.stringArray("trustedFolders") ?? [] }
}

/// Environment-variable references in config strings (`${VAR}`, `${VAR:-default}`, `$VAR`, `${env:VAR}`).
///
/// Which forms count depends on whose config it is. Claude Code expands `${VAR}` and `${VAR:-default}` and
/// nothing else (2.1.294: `/\$\{([A-Za-z_][A-Za-z0-9_]*(?::-[^}]*)?)\}/g`), so a bare `$f` in a server's
/// `sh -c` argument is the shell's own variable there: reading it as a reference drew "Environment variables not
/// set" for a loop counter, and the bench substituted a login-shell `$PORT` into a command the agent passes through
/// untouched. The other agents' expanders are not established, and keep every form.
enum EnvRefs {
    private static let anyForm = try? NSRegularExpression(pattern: #"\$\{(?:env:)?([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}|\$([A-Za-z_][A-Za-z0-9_]*)"#)
    private static let bracedOnly = try? NSRegularExpression(pattern: #"\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}"#)

    /// The references `agent` expands, as (whole reference, name, default) ranges in `s`, in order.
    static func matches(in s: String, agent: AgentKind? = nil) -> [(full: Range<String.Index>, name: String, fallback: String?)] {
        guard let re = agent == .claude ? bracedOnly : anyForm else { return [] }
        return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).compactMap { match in
            var nameRange = match.range(at: 1)
            if nameRange.location == NSNotFound, match.numberOfRanges > 3 { nameRange = match.range(at: 3) }
            guard let range = Range(nameRange, in: s), let full = Range(match.range, in: s) else { return nil }
            let fallback = match.range(at: 2).location != NSNotFound ? Range(match.range(at: 2), in: s).map { String(s[$0]) } : nil
            return (full, String(s[range]), fallback)
        }
    }

    private static func occurrences(in s: String, agent: AgentKind? = nil) -> [(name: String, hasDefault: Bool)] {
        matches(in: s, agent: agent).map { ($0.name, $0.fallback != nil) }
    }

    static func references(in s: String, agent: AgentKind? = nil) -> [String] {
        Array(Set(occurrences(in: s, agent: agent).map(\.name))).sorted()
    }

    static func hasDefault(_ s: String, variable: String, agent: AgentKind? = nil) -> Bool {
        occurrences(in: s, agent: agent).contains { $0.name == variable && $0.hasDefault }
    }

    /// Returns the referenced variables that are not defined in the login environment (and have no default).
    ///
    /// `defined` names variables the agent sets itself before it expands the config: Claude Code exports every
    /// settings file's `env` block into its own environment at start-up, and a server that reads `${API_TOKEN}`
    /// from there drew "Unset environment variables … probably fail its first call" for a token it was given.
    static func unresolved(in strings: [String], defined: Set<String> = [], agent: AgentKind? = nil) -> [String] {
        let env = LoginEnvironment.shared.environment
        var out = Set<String>()
        for s in strings {
            // A fallback belongs to one occurrence. `${TOKEN}` remains unresolved even when the same
            // argument also contains `${TOKEN:-public}`.
            for reference in occurrences(in: s, agent: agent) where !reference.hasDefault && env[reference.name] == nil && !defined.contains(reference.name) {
                let v = reference.name
                // Cursor/VS Code-style placeholders are not env vars, and neither are the ones Antigravity fills in
                // for a plugin's servers (`${PLUGIN_ROOT}`, `${PLUGIN_DATA}`, 2.18.1).
                if ["userHome", "workspaceFolder", "workspaceFolderBasename", "pathSeparator", "CLAUDE_PROJECT_DIR", "CLAUDE_PLUGIN_ROOT", "CLAUDE_PLUGIN_DATA", "CLAUDE_SKILL_DIR", "CODEX_HOME",
                    "PLUGIN_ROOT", "PLUGIN_DATA"].contains(v) { continue }
                out.insert(v)
            }
        }
        return out.sorted()
    }
}
