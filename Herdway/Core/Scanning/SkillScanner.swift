import Foundation

/// A directory that one or more agents scan for skills.
struct SkillLocation: Sendable, Hashable {
    var url: URL
    var scope: ConfigScope
    var owner: AgentKind?
    var visibleTo: Set<AgentKind>
    var projectPath: String?
    var pluginId: String?
    /// Non-nil when the location itself means "disabled" (e.g. a `skills-off` folder).
    var disabledReason: String?
    var surface: String? = nil
}

enum SkillScanner {
    /// The opening of every `EnabledState` reason that came from Claude Code's `skillOverrides` key — the one
    /// switch Herdway writes for Claude. `SkillRecord.claudeSwitchAction` reads it to tell a state that key can
    /// change from one it cannot.
    static let claudeOverrideReasonPrefix = "skillOverrides"

    /// The stray reason for a symlink in a skills folder whose target no longer exists. `DoctorEngine` matches
    /// it exactly to raise `skill.brokenlink` instead of the generic stray card.
    static let brokenSymlinkReason = "Broken symlink in a skills folder"

    /// The key `skillOverrides` holds a skill under in Claude Code: the folder the skill lives in.
    ///
    /// Claude Code names a skill it loads from a directory after that directory (`skillName` in 2.1.272's
    /// loader) and keeps a front-matter `name` only as the name it displays; the listing entry and the override
    /// lookup both use the folder name. Herdway keyed both on the front-matter name, so for a skill whose two
    /// names differ an override Claude Code honours read as absent, and the Skills toggle wrote a key Claude Code
    /// never looks up. Synced skills keep their `anthropic-skills:` namespace; a bare folder key controls
    /// the user's separate skill of that name. A plugin's skills keep the name they had.
    static func claudeOverrideKey(name: String, directoryName: String, pluginId: String?) -> String {
        pluginId == nil && !name.hasPrefix(ClaudeSkillListing.syncedNamespace + ":") ? directoryName : name
    }

    static let scriptExtensions: Set<String> = ["sh", "bash", "zsh", "py", "js", "mjs", "cjs", "ts", "rb", "pl", "ps1", "fish", "applescript", "scpt"]
    static let binaryExtensions: Set<String> = ["dylib", "so", "node", "wasm", "bin", "exe", "o", "a", "mlmodelc", "onnx", "tflite"]

    /// Scans every skill directory inside `location`. Returns records plus strays (dirs without SKILL.md).
    ///
    /// `visited` holds the resolved paths already walked. Grouping folders are descended into, and a symlink
    /// that points back at an ancestor — legal, and easy to create when skill folders are shared between
    /// agents by linking them — would otherwise recurse until the stack ran out.
    ///
    /// `depth` counts the grouping folders above `location`. Only a skills location's own entries are filed as strays:
    /// inside a grouping folder — a vendored skills repository — a file or a folder without a SKILL.md is that
    /// repository's own (its scripts, its docs, its dependencies), not litter to offer to the Trash. A `node_modules`
    /// is not entered at all: its look always ran out of budget, which reads as "may hold skills", and every package in
    /// it was filed as a folder agents ignore, each with a Move to Trash button.
    static func scan(location: SkillLocation, claude: ClaudeConfig, codex: CodexConfig, lock: [String: SkillLockEntry],
                     visited: Set<String> = [], contentCache: SkillContentCache? = nil, depth: Int = 0) -> (skills: [SkillRecord], strays: [StrayItem]) {
        guard FS.isDirectory(location.url) else { return ([], []) }
        var visited = visited
        guard visited.insert(location.url.resolvingSymlinksInPath().path).inserted else { return ([], []) }
        var skills: [SkillRecord] = []
        var strays: [StrayItem] = []
        // A linked library can supply skills without granting this project cleanup rights
        // over its contents. Recheck each grouping directory, including shared/plugin roots.
        let cleanup = try? CleanupLocation(directory: location.url, projectPath: location.projectPath)
        for child in FS.children(of: location.url, includeHidden: false) {
            let isDir = FS.isDirectory(child)  // follows symlinks
            // A link whose target is gone. `isDirectory` and `exists` both follow it, so it used to fall through
            // to "Loose file in a skills folder" — and a skill whose folder was deleted from under a shared link
            // never reached a `SkillRecord`, so the Doctor's broken-symlink finding, which read those, could not
            // fire. Filed under its own reason, which the Doctor keys on.
            if FS.isSymlink(child), !FS.exists(child) {
                if let cleanup {
                    strays.append(StrayItem(agent: location.owner, path: child.path, reason: brokenSymlinkReason, bytes: 0, cleanupLocation: cleanup))
                }
                if let rec = parse(dir: child, skillFile: child.appending(path: "SKILL.md"), location: location,
                                   claude: claude, codex: codex, lock: lock, contentCache: contentCache) { skills.append(rec) }
                continue
            }
            if !isDir {
                if depth > 0 || child.lastPathComponent.lowercased() == "readme.md" || child.pathExtension == "json" { continue }
                if let cleanup {
                    strays.append(StrayItem(agent: location.owner, path: child.path, reason: "Loose file in a skills folder; agents only read <skill>/SKILL.md",
                                            bytes: FS.isSymlink(child) ? 0 : FS.fileSize(child), cleanupLocation: cleanup))
                }
                continue
            }
            if let skillFile = skillFile(in: child) {
                if let rec = parse(dir: child, skillFile: skillFile, location: location, claude: claude, codex: codex, lock: lock, contentCache: contentCache) { skills.append(rec) }
            } else if location.scope != .plugin {
                if child.lastPathComponent == "node_modules" { continue }
                if !holdsSkills(child) {
                    // A symlink is a deliberate act — sharing one skill folder between agents is what the
                    // Doctor itself recommends — and one pointing back at a folder already walked holds no
                    // skills of its own. Calling either of those litter, with a Trash button attached, is not
                    // something Herdway can stand behind.
                    if depth == 0, !FS.isSymlink(child), let cleanup {
                        let stats = FS.directoryStats(child, maxEntries: 5000)
                        strays.append(StrayItem(agent: location.owner, path: child.path, reason: "Folder without SKILL.md; agents ignore it", bytes: stats.bytes, cleanupLocation: cleanup))
                    }
                } else if isClaudeSyncedFolder(child, in: location, claude: claude) {
                    let synced = scanSynced(child, location: location, claude: claude, codex: codex, lock: lock, visited: visited, contentCache: contentCache, depth: depth + 1)
                    skills += synced.skills; strays += synced.strays
                } else {
                    // Grouping folder with nested skills (some installers do this). Scan the nested ones.
                    var sub = location; sub.url = child
                    // Not for Claude Code. Its loader (2.1.280) lists the skills folder and opens each entry's own
                    // `SKILL.md`, one level down and no further, so a skill inside a grouping folder is in no
                    // Claude listing — and counted as visible it was charged to Claude's 1 % budget and could be
                    // named among the descriptions it drops. Codex walks the tree and still reads it.
                    sub.visibleTo.remove(.claude)
                    // Bounded: `visited` stops a cycle of links but not a tree of plain folders, and a couple of hundred
                    // nested ones overflowed the scan thread's 512 KB stack.
                    guard depth < Self.maximumGroupingDepth else { continue }
                    let r = scan(location: sub, claude: claude, codex: codex, lock: lock, visited: visited, contentCache: contentCache, depth: depth + 1)
                    skills += r.skills; strays += r.strays
                }
            }
        }
        return (skills, strays)
    }

    // MARK: claude.ai-synced skills
    //
    // Claude Code keeps the skills an account syncs from claude.ai in `~/.claude/skills/synced/<organization>_<account>/
    // <skill>/SKILL.md`, loads them (`loadedFrom: "syncedSkills"` in 2.1.284) and lists each as `anthropic-skills:<folder>`.
    // `synced` has no SKILL.md of its own, so it was read as a grouping folder: its thirteen skills on this Mac were
    // marked invisible to Claude, left out of the listing and its budget, shown under their bare front-matter names,
    // and never credited the runs Claude Code records under `anthropic-skills:docs`.

    /// Whether `child` is the `synced` folder of Claude Code's own user skills directory.
    static func isClaudeSyncedFolder(_ child: URL, in location: SkillLocation, claude: ClaudeConfig) -> Bool {
        guard location.owner == .claude, location.scope == .user, location.pluginId == nil, child.lastPathComponent == "synced" else { return false }
        return location.url.standardizedFileURL.path == claude.home.appending(path: "skills").standardizedFileURL.path
    }

    /// The skills of each account bucket under `synced`. Only the signed-in account's bucket is Claude Code's to load
    /// — the one bucket there is, where the state file names no account; another account's is left as any nested
    /// folder is, out of Claude's listing.
    private static func scanSynced(_ folder: URL, location: SkillLocation, claude: ClaudeConfig, codex: CodexConfig,
                                   lock: [String: SkillLockEntry], visited: Set<String>, contentCache: SkillContentCache? = nil, depth: Int = 1) -> (skills: [SkillRecord], strays: [StrayItem]) {
        let buckets = FS.children(of: folder, includeHidden: false).filter { FS.isDirectory($0) }
        let account = claude.state.dict("oauthAccount")
        let signedIn: String? = {
            guard let organization = account?.string("organizationUuid"), let id = account?.string("accountUuid") else { return nil }
            return "\(organization)_\(id)"
        }()
        let policies = CapabilityPolicyScanner.claude(claude)
        var skills: [SkillRecord] = [], strays: [StrayItem] = []
        for bucket in buckets {
            let isLive = signedIn.map { bucket.lastPathComponent == $0 } ?? (buckets.count == 1)
            var sub = location
            sub.url = bucket
            if !isLive { sub.visibleTo.remove(.claude) }
            let found = scan(location: sub, claude: claude, codex: codex, lock: lock, visited: visited, contentCache: contentCache, depth: depth)
            skills += found.skills.map { skill in
                guard isLive, skill.visibleTo.contains(.claude) else { return skill }
                var skill = skill
                skill.name = "\(ClaudeSkillListing.syncedNamespace):\(skill.directoryName)"
                // The ordinary folder reader used the unqualified name. Resolve again after the synced
                // identity is known so a personal xlsx override cannot disable anthropic-skills:xlsx.
                if let binding = skill.sources.first(where: { $0.agent == .claude }) {
                    let state = CapabilityResolver.applying(policies, to: skill, binding: binding,
                        initial: CapabilityResolver.baseState(skill, agent: .claude, locationReason: binding.locationReason))
                    skill.configurationStates?[.claude] = state
                    skill.sourceBindings = skill.sources.map {
                        var source = $0
                        if source.agent == .claude { source.configuration = state }
                        return source
                    }
                    skill.enabledState = state.legacyState
                }
                return skill
            }
            strays += found.strays
        }
        return (skills, strays)
    }

    /// Whether a folder holds a skill below it, not only one level down: a vendored skills repository keeps
    /// them at `anthropic-skills/skills/pdf/SKILL.md`, which Codex's walk reads. Checked one level at a time
    /// only, such a folder was filed as one agents ignore — with a Move to Trash button beside it. Bounded in
    /// depth and in folders looked at, so a symlink cycle or a `node_modules` ends the look.
    /// How many grouping folders deep `scan` follows nested skills. Real repositories nest two or three.
    static let maximumGroupingDepth = 8

    static func holdsSkills(_ dir: URL, depth: Int = 4) -> Bool {
        var budget = 500
        var ranOut = false
        func look(_ d: URL, _ depth: Int) -> Bool {
            let listing = GuardedIO.listDirectory(d, includeHidden: false)
            guard let children = listing.urls else {
                if case .absent = listing.attempt.outcome { return false }
                ranOut = true
                return false
            }
            guard depth > 0 else {
                if children.contains(where: FS.isDirectory) { ranOut = true }
                return false
            }
            for c in children where FS.isDirectory(c) {
                budget -= 1
                if budget < 0 { ranOut = true; return false }
                if skillFile(in: c) != nil || look(c, depth - 1) { return true }
            }
            return false
        }
        // A look that ran out of budget or depth, or could not list a folder, did not finish. That is not evidence
        // the folder holds nothing: a vendored
        // skills repository with a big `node_modules` ahead of `skills/` was called a folder agents ignore, with a
        // Move to Trash button beside it. Only a look that reached the end without finding one says "no".
        return look(dir, depth) || ranOut
    }

    static func skillFile(in dir: URL) -> URL? {
        for name in ["SKILL.md", "skill.md", "Skill.md"] {
            let f = dir.appending(path: name)
            if FS.exists(f) && !FS.isDirectory(f) { return f }
        }
        return nil
    }

    static func parse(dir: URL, skillFile: URL, location: SkillLocation, claude: ClaudeConfig, codex: CodexConfig, lock: [String: SkillLockEntry], contentCache: SkillContentCache? = nil) -> SkillRecord? {
        // A scan can visit thousands of bindings in one synchronous job. Foundation's directory, path and
        // configuration temporaries belong to this binding; only its record and cached metadata escape.
        autoreleasepool {
            parseBinding(dir: dir, skillFile: skillFile, location: location, claude: claude, codex: codex,
                         lock: lock, contentCache: contentCache)
        }
    }

    private static func parseBinding(dir: URL, skillFile: URL, location: SkillLocation, claude: ClaudeConfig,
                                     codex: CodexConfig, lock: [String: SkillLockEntry], contentCache: SkillContentCache?) -> SkillRecord? {
        let cache = contentCache ?? SkillContentCache()
        let content = cache.read(skillFile)
        let directory = cache.readDirectory(dir)
        let fm = content.frontMatter
        let dirName = dir.lastPathComponent
        let name = fm.string("name")?.trimmingCharacters(in: .whitespaces).nonEmpty ?? dirName
        var description = fm.string("description")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if description.isEmpty { description = content.fallbackDescription }
        let whenToUse = fm.string("when_to_use")
        var issues: [String] = []
        // About the text, so only where there was text: a SKILL.md that could not be read — a broken link, a refused or
        // timed-out read — has no front matter and no description Herdway knows of, and said "No description", with an
        // Open in editor for a file that is not there. `sourceIssue` says what happened to it.
        if content.isReadable {
            if let e = fm.parseError { issues.append("Front matter did not parse: \(e)") }
            if !fm.hasFrontMatter { issues.append("No front matter; name falls back to the folder name") }
            // The finding that carries this issue is titled `Skill “<name>”: <issue>`, and `name` is this very
            // front-matter value, so quoting it again made the card say it twice. The folder is the half the
            // reader does not already have.
            if let n = fm.string("name"), n != dirName { issues.append("Front matter name differs from the folder name \"\(dirName)\"") }
            if description.isEmpty { issues.append("No description; the agent cannot decide when to use this skill") }
            // As Claude Code counts it: the two joined by " - ", in UTF-16 units (`ClaudeSkillListing.cut`).
            let descChars = ClaudeSkillListing.descriptionText(description, whenToUse: whenToUse).utf16.count
            if descChars > claude.skillListingMaxDescChars { issues.append("Description is \(descChars) chars; Claude Code truncates at \(claude.skillListingMaxDescChars)") }
            if let n = fm.string("name"), n.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) == nil {
                issues.append("The name is not lowercase-hyphenated; Codex/Cursor/OpenCode may reject it")
            }
        }

        // Git / manifests
        let gitDir = dir.appending(path: ".git")
        let isGit = FS.exists(gitDir)
        let gitRemote = isGit ? gitOriginURL(gitDir) : nil
        let hashManifest = FS.exists(dir.appending(path: "files.sha256")) || FS.exists(dir.deletingLastPathComponent().appending(path: ".\(dirName)/files.sha256"))

        let disableModel = fm.bool("disable-model-invocation") ?? false
        let userInvocable = fm.bool("user-invocable") ?? true
        let allowImplicit = codexAllowsImplicitInvocation(skillDir: dir)

        let fmFlat: [String: String] = fm.fields.reduce(into: [:]) { acc, kv in
            switch kv.value {
            case .map(let m): acc[kv.key] = m.keys.sorted().joined(separator: ", ")
            default: acc[kv.key] = kv.value.stringValue ?? ""
            }
        }
        var record = SkillRecord(
            agent: location.owner, scope: location.scope, visibleTo: location.visibleTo, projectPath: location.projectPath, pluginId: location.pluginId,
            name: name, directoryName: dirName, description: description, whenToUse: whenToUse, path: dir.path, skillFilePath: skillFile.path,
            directoryBytes: directory.bytes, fileCount: directory.files, skillFileBytes: content.bytes,
            bodyTokensEstimate: content.bodyTokensEstimate, descriptionTokensEstimate: TokenEstimator.estimate(description + (whenToUse ?? "")),
            frontmatter: fmFlat, disableModelInvocation: disableModel, userInvocable: userInvocable, allowImplicitInvocation: allowImplicit,
            allowedTools: fm.stringList("allowed-tools") ?? [], model: fm.string("model"), contextMode: fm.string("context"), paths: fm.stringList("paths") ?? [],
            scriptFiles: directory.scripts, binaryFiles: directory.binaries, isSymlink: FS.isSymlink(dir), symlinkTarget: FS.symlinkTarget(dir),
            isGitRepo: isGit, gitRemote: gitRemote, hasHashManifest: hashManifest, contentHash: content.hash,
            modified: FS.modificationDate(skillFile), usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: issues, security: directory.security, frontmatterError: fm.parseError)
        record.openCodeAutoinvoke = fm["metadata"]?.mapValue?["opencode/autoinvoke"]?.boolValue
        record.sourceIssue = content.issue ?? fm.parseError.map { "Malformed skill front matter: \($0)" }
        record.sourceMissing = content.missing
        let consumers = location.visibleTo.union(location.disabledReason != nil ? location.owner.map { [$0] } ?? [] : [])
        record.sourceBindings = consumers.sorted { $0.rawValue < $1.rawValue }.map {
            SkillSourceBinding(agent: $0, scope: location.scope, projectPath: location.projectPath, pluginId: location.pluginId,
                               path: dir.path, skillFilePath: skillFile.path, physicalPath: skillFile.resolvingSymlinksInPath().path,
                               surface: location.surface ?? CapabilityResolver.surface($0), locationReason: location.disabledReason)
        }
        let policies = CapabilityPolicyScanner.claude(claude) + (location.projectPath.map { CapabilityPolicyScanner.claude(claude, project: $0) } ?? [])
            + [CapabilityPolicyScanner.codex(codex)]
        record.configurationStates = Dictionary(record.sources.map { binding in
            (binding.agent, CapabilityResolver.applying(policies, to: record, binding: binding,
                initial: CapabilityResolver.baseState(record, agent: binding.agent, locationReason: binding.locationReason)))
        }, uniquingKeysWith: { first, _ in first })
        record.sourceBindings = record.sources.map { var binding = $0; binding.configuration = record.configurationStates?[binding.agent]; return binding }
        // Kept only as the owning location's legacy summary. Consumers select their own tool state.
        record.enabledState = record.configuration(for: location.owner ?? record.sources.first?.agent ?? .codex).legacyState
        if let l = lock[name] ?? lock[dirName], record.gitRemote == nil { record.gitRemote = l.sourceUrl ?? l.source }
        return record
    }

    /// A physical folder's facts only. Binding identity, paths, policy and manifests stay outside
    /// this snapshot: links can give the same contents different names and configuration scopes.
    struct DirectoryContent {
        var bytes: Int64
        var files: Int
        var scripts: [String]
        var binaries: [String]
        var security: SecuritySummary
        var cacheable: Bool
    }

    static func readDirectory(_ dir: URL, securityRuleBudget: TimeInterval = SecurityScanner.ruleBudget) -> DirectoryContent {
        let stats = FS.directoryStats(dir, maxEntries: 20_000)
        // Files
        var scripts: [String] = [], binaries: [String] = []
        if let en = FS.deepEnumerator(of: dir, keys: [.isRegularFileKey, .isExecutableKey]) {
            var visited = 0
            for case let f as URL in en {
                // The skill's own `node_modules` and `.git`, left unentered: counting every dependency file against the 5,000 cap
                // ended the walk before a `scripts/` folder listed after them had been reached.
                if f.lastPathComponent == "node_modules" || f.lastPathComponent == ".git" { en.skipDescendants(); continue }
                visited += 1; if visited > 5000 { break }
                // Below the skill's own folder: the enumerator hands back resolved paths, so testing the whole path dropped every
                // script and binary of a skill that is a symlink into an npm global install (`…/lib/node_modules/@x/skills/y`).
                let rel = FS.relativePath(of: f, from: dir)
                if ("/" + rel).contains("/node_modules/") || ("/" + rel).contains("/.git/") { continue }
                guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .isExecutableKey]), v.isRegularFile == true else { continue }
                let ext = f.pathExtension.lowercased()
                if binaryExtensions.contains(ext) || (ext.isEmpty && isMachO(f)) { binaries.append(rel) }
                else if scriptExtensions.contains(ext) || (v.isExecutable == true && ext.isEmpty) { scripts.append(rel) }
            }
        }

        let security = SecurityScanner.scanWithCompletion(path: dir.path, ruleTimeBudget: securityRuleBudget)
        return DirectoryContent(bytes: stats.bytes, files: stats.files,
                                scripts: scripts.sorted(), binaries: binaries.sorted(), security: SecurityScanner.summary(security.findings),
                                cacheable: !stats.truncated && !Task.isCancelled && security.completed)
    }

    static func mergeBindings(_ skills: [SkillRecord]) -> [SkillRecord] {
        var result: [SkillRecord] = [], indices: [String: Int] = [:]
        for skill in skills {
            let key = (skill.sources.first?.physicalPath ?? skill.skillFilePath) + "|" + (skill.pluginId ?? "")
            if let index = indices[key] {
                var seen = Set(result[index].sources.map(\.id))
                result[index].sourceBindings = result[index].sources + skill.sources.filter { seen.insert($0.id).inserted }
                result[index].visibleTo.formUnion(skill.visibleTo)
                for (agent, state) in skill.configurationStates ?? [:] {
                    result[index].configurationStates?[agent] = state
                }
            } else { indices[key] = result.count; result.append(skill) }
        }
        return result
    }

    static func resolveStates(in inventory: inout Inventory) {
        var bySkill: [String: [AgentKind: [CapabilityState]]] = [:]
        var byBinding: [String: CapabilityState] = [:]
        for agent in AgentKind.allCases {
            let projects = Set(inventory.skills.flatMap(\.sources).filter { $0.agent == agent }.compactMap(\.projectPath)).sorted()
            for project in [String?.none] + projects.map(Optional.some) {
                for item in CapabilityResolver.skills(in: inventory, agent: agent, project: project)
                where item.binding.projectPath == project {
                    bySkill[item.skill.id, default: [:]][agent, default: []].append(item.state)
                    byBinding[item.binding.id] = item.state
                }
            }
        }
        for i in inventory.skills.indices {
            inventory.skills[i].sourceBindings = inventory.skills[i].sources.map { var binding = $0; binding.configuration = byBinding[binding.id]; return binding }
            inventory.skills[i].configurationStates = bySkill[inventory.skills[i].id]?.mapValues { states in
                Set(states).count == 1 ? states[0] : CapabilityState(availability: .unknown,
                    reason: "State differs between source bindings. Select a project to inspect the applicable source.", control: .source)
            }
        }
    }

    /// Codex's per-skill switch: `policy.allow_implicit_invocation` in `agents/openai.yaml` beside SKILL.md.
    ///
    /// At `false` Codex keeps the skill out of the listing it shows the model, so it runs only when named with
    /// `$`: on this Mac `review-agent` and the five such skills in `data-analytics` are missing from the listing
    /// of every recent rollout while 19 of their siblings are in it. Codex's default is true, and anything but
    /// a YAML `false` — no file, no key, a quoted `"false"`, a file that does not parse — is read as that
    /// default, which is what this forecast assumed for every skill before.
    static func codexAllowsImplicitInvocation(skillDir: URL) -> Bool {
        guard let text = FS.readString(skillDir.appending(path: "agents/openai.yaml")),
              let doc = try? MiniYAML(text: text.replacingOccurrences(of: "\r\n", with: "\n")).parseDocument(),
              case .bool(false)? = doc["policy"]?.mapValue?["allow_implicit_invocation"] else { return true }
        return false
    }

    private static func isMachO(_ url: URL) -> Bool {
        guard let h = FS.openForReading(url) else { return false }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4), d.count == 4 else { return false }
        let magic = d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return [0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE, 0xCAFEBABE, 0xBEBAFECA, 0x464C457F].contains(magic)
    }

    static func gitOriginURL(_ gitDir: URL) -> String? {
        var configURL = gitDir.appending(path: "config")
        if !FS.isDirectory(gitDir), let text = FS.readString(gitDir), let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") }) {
            let p = String(line.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
            configURL = URL(fileURLWithPath: p.hasPrefix("/") ? p : gitDir.deletingLastPathComponent().appending(path: p).path).appending(path: "config")
        }
        guard let cfg = FS.readString(configURL) else { return nil }
        var inOrigin = false
        for raw in cfg.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inOrigin = line.contains("remote \"origin\"") ; continue }
            if inOrigin, line.hasPrefix("url"), let eq = line.firstIndex(of: "=") { return line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces) }
        }
        return nil
    }

    /// Reads the Agent Skills CLI lock file (`~/.agents/.skill-lock.json`).
    static func readSkillLock() -> [String: SkillLockEntry] {
        guard let d = JSONC.object(at: FS.home.appending(path: ".agents/.skill-lock.json")), let skills = d["skills"] as? [String: [String: Any]] else { return [:] }
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso2 = ISO8601DateFormatter()
        func date(_ s: String?) -> Date? { s.flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } }
        return skills.mapValues { e in
            SkillLockEntry(source: e.string("source"), sourceType: e.string("sourceType"), sourceUrl: e.string("sourceUrl"), installedAt: date(e.string("installedAt")), updatedAt: date(e.string("updatedAt")))
        }
    }

    /// Verifies a `files.sha256` manifest; returns the list of relative paths whose content no longer matches.
    static func verifyHashManifest(skillDir: URL) -> (checked: Int, modified: [String], missing: [String])? {
        let name = skillDir.lastPathComponent
        let candidates = [skillDir.appending(path: "files.sha256"), skillDir.deletingLastPathComponent().appending(path: ".\(name)/files.sha256")]
        var manifestURL: URL?
        var base = skillDir
        for c in candidates where FS.exists(c) { manifestURL = c; base = c.path.contains("/.\(name)/") ? skillDir.deletingLastPathComponent() : skillDir; break }
        // Installer manifests can also sit beside a whole set of skills (e.g. .competitor-analysis/files.sha256 next to comp-*).
        if manifestURL == nil {
            for hidden in FS.children(of: skillDir.deletingLastPathComponent(), includeHidden: true) where hidden.lastPathComponent.hasPrefix(".") && FS.isDirectory(hidden) {
                let f = hidden.appending(path: "files.sha256")
                if FS.exists(f), let t = FS.readString(f), t.contains(" \(name)/") || t.contains(" *\(name)/") { manifestURL = f; base = skillDir.deletingLastPathComponent(); break }
            }
        }
        guard let manifestURL, let text = FS.readString(manifestURL) else { return nil }
        let canonicalSkillRoot: String
        if let rootPtr = realpath(skillDir.path, nil) {
            canonicalSkillRoot = String(cString: rootPtr)
            free(rootPtr)
        } else {
            canonicalSkillRoot = skillDir.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let rootPrefix = canonicalSkillRoot.hasSuffix("/") ? canonicalSkillRoot : canonicalSkillRoot + "/"
        let maxVerifiedFileBytes: Int64 = 16 << 20
        var checked = 0, modified: [String] = [], missing: [String] = []
        // CRLF is one Swift Character, so splitting on LF alone joins every checksum into one
        // pathname. Both text and binary shasum output use a mode character before the filename.
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let digest = String(parts[0])
            guard digest.utf8.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }) else { continue }
            var rel = String(parts[1])
            // Also accept the single-space separator older installer manifests used. Do not trim
            // the filename itself: leading and trailing spaces can be part of its actual name.
            if rel.first == " " || rel.first == "*" { rel.removeFirst() }
            guard !rel.isEmpty else { continue }
            guard rel.hasPrefix(name + "/") || base == skillDir else { continue }
            checked += 1
            // Reject absolute paths, NUL bytes, and parent traversal before touching the filesystem.
            if rel.hasPrefix("/") || rel.contains("\0") || rel.split(separator: "/").contains("..") {
                modified.append(rel)
                continue
            }
            let f = base.appending(path: rel)
            guard let resolvedPtr = realpath(f.path, nil) else { missing.append(rel); continue }
            let resolvedPath = String(cString: resolvedPtr)
            free(resolvedPtr)
            guard resolvedPath == canonicalSkillRoot || resolvedPath.hasPrefix(rootPrefix) else {
                modified.append(rel)
                continue
            }
            var st = stat()
            guard stat(resolvedPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0,
                  Int64(st.st_size) <= maxVerifiedFileBytes else {
                modified.append(rel)
                continue
            }
            guard let h = FS.sha256(of: URL(fileURLWithPath: resolvedPath)) else { missing.append(rel); continue }
            if h != digest.lowercased() { modified.append(rel) }
        }
        return (checked, modified, missing)
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - Duplicate copies of one skill

/// One skill, however many folders hold a copy of it.
///
/// The Skills table listed one row per folder, so twelve skills installed under both `~/.claude/skills` and
/// `~/.codex/skills` filled twenty-four rows that differ in one column. Grouping them changes no total: the
/// usage counter is the agent's own, stamped by name onto every copy, so the group reports the maximum and
/// never a sum.
struct SkillGroup: Identifiable, Hashable, Sendable {
    var id: SkillRecord.ID { primary.id }
    /// The copy whose fields the row shows: the most-used, then the first by path so the row cannot swap.
    let primary: SkillRecord
    /// Every copy, path-sorted, including the primary.
    let copies: [SkillRecord]

    var isDuplicated: Bool { copies.count > 1 }
    /// Whether the copies' SKILL.md files differ. `contentHash` is that file's bytes and nothing else, so
    /// the badge below says SKILL.md rather than claiming the folders are identical — two copies can share a
    /// SKILL.md and differ in every script beside it.
    var isDiverged: Bool { Set(copies.map(\.contentHash)).count > 1 }
    /// "×2" for copies whose SKILL.md matches, "×2 · differs" when it does not, or nil at one copy. The count
    /// is all the badge asserts; what was compared is in `badgeHelp`, because the column has no room for a
    /// sentence and a shorter one would have claimed the folders were identical.
    var badge: String? { isDuplicated ? "×\(copies.count)" + (isDiverged ? " · differs" : "") : nil }
    var badgeHelp: String {
        (isDiverged ? "The copies' SKILL.md files differ.\n" : "The copies' SKILL.md files match; the other files in each folder were not compared.\n")
            + copies.map { FS.abbreviate($0.path) }.joined(separator: "\n")
    }
    /// What the copies occupy together, which is what a row sorted by size should report. A folder reached through
    /// a symlink as well is counted once: the link's own record carries its target's size, and summing both
    /// doubled a skill shared between two agents' folders the recommended way.
    var directoryBytes: Int64 { SkillGrouping.distinctFolders(copies).reduce(0) { $0 + $1.directoryBytes } }
    /// The union across copies: two folders can be read by different agents, and a folded row that showed one
    /// copy's set would assert something false about the copy it hid.
    var visibleTo: Set<AgentKind> { copies.reduce(into: Set<AgentKind>()) { $0.formUnion($1.visibleTo) } }
    var enabledStatesDiffer: Bool { Set(copies.map(\.enabledState)).count > 1 }
    /// The agent's counter is per name, stamped onto every copy; summing it would count one invocation twice.
    var usageCount: Int { copies.map(\.usageCount).max() ?? 0 }
    var usageLabel: String {
        if copies.contains(where: { !$0.recordedUsage().ambiguous.isEmpty }) { return "Unassigned" }
        guard let count = copies.compactMap({ $0.recordedUsage().count }).max() else { return "—" }
        return count == 0 ? "0 recorded" : "≥\(count)"
    }
    var usageDetail: String { copies.map { $0.recordedUsage().label + "\n" + $0.recordedUsage().detail }.joined(separator: "\n\n") }
    var lastUsed: Date? { copies.compactMap(\.lastUsed).max() }
    var scopeLabel: String {
        if isDuplicated { return "\(copies.count) folders" }
        let scopes = Set(primary.sources.map { source in
            source.pluginId ?? source.projectPath.map { "Project · " + URL(fileURLWithPath: $0).lastPathComponent } ?? source.scope.displayName
        })
        return scopes.count == 1 ? scopes.first! : "Multiple scopes"
    }
}

enum SkillGrouping {
    /// One record per folder on disk: records whose paths resolve through symlinks to the same folder are one
    /// copy, kept in the order given.
    static func distinctFolders(_ skills: [SkillRecord]) -> [SkillRecord] {
        var seen = Set<String>()
        return skills.filter { skill in
            // Current snapshots already captured canonical identity. Filtering must not stat a symlink.
            let key = skill.sourceBindings?.first?.physicalPath
                ?? URL(fileURLWithPath: skill.path).resolvingSymlinksInPath().path
            return seen.insert(key).inserted
        }
    }

    /// Copies of one skill, keyed exactly as `DoctorEngine`'s duplicate finding keys them — by name, and never
    /// folding a plugin-scoped copy — so the table and the Doctor cannot disagree about what a duplicate is.
    static func group(_ skills: [SkillRecord]) -> [SkillGroup] {
        var order: [String] = []
        var byKey: [String: [SkillRecord]] = [:]
        for s in skills {
            let key = s.scope == .plugin ? "plugin|\(s.id)" : "name|\(s.name)"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(s)
        }
        return order.compactMap { key in
            guard let copies = byKey[key], !copies.isEmpty else { return nil }
            let sorted = copies.sorted { $0.path < $1.path }
            let primary = sorted.max { a, b in (a.usageCount, b.path) < (b.usageCount, a.path) } ?? sorted[0]
            return SkillGroup(primary: primary, copies: sorted)
        }
    }
}
