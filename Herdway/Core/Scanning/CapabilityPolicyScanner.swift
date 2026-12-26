import Foundation

/// Captures policy and failed discovery alongside the inventory. Resolution never opens a file.
enum CapabilityPolicyScanner {
    static func discoveryIssues(locations: [SkillLocation], io: ScanIOReport,
                                alreadyScanned: Set<String> = [],
                                normalizing normalize: (String) -> String = CapabilityResolver.path) -> [CapabilityPolicy] {
        var layers: [CapabilityPolicy] = [], seen = Set<String>()
        // A blocked protected folder can fill all 5,000 unreadable slots. Normalize each
        // captured path once, not twice for every location/attempt pair (the cold-scan hotspot).
        let unreadable = io.unreadable.map { (attempt: $0, path: normalize($0.path)) }
        for location in locations {
            let root = normalize(location.url.path)
            var issues = unreadable.filter { CapabilityResolver.contains(root, path: $0.path) }.map(\.attempt)
            // Avoid re-listing directories the primary scan already walked, or absent candidate folders
            // that would spuriously fail as `.skipped` when the scan's timeout budget is spent elsewhere.
            if !alreadyScanned.contains(root) {
                var st = stat()
                let probeNeeded = FolderAccessProbe.shared.reasonToSkip(path: location.url.path) != nil
                    || lstat(location.url.path, &st) == 0
                    || errno == EACCES || errno == EPERM
                if probeNeeded {
                    let listing = GuardedIO.listDirectory(location.url, includeHidden: false)
                    if listing.attempt.outcome.explanation != nil { issues.append(listing.attempt) }
                }
            }
            for issue in issues {
                for agent in location.visibleTo {
                    let key = agent.rawValue + "|" + issue.path
                    guard seen.insert(key).inserted else { continue }
                    layers.append(CapabilityPolicy(agent: agent, projectPath: location.projectPath, sourceFile: issue.path,
                        issue: issue.outcome.explanation ?? "Skill discovery did not complete.", affectsMCP: false, affectsPlugins: false))
                }
            }
        }
        return layers
    }
    static func claude(_ config: ClaudeConfig, project: String? = nil) -> [CapabilityPolicy] {
        var files = [(config.userSettingsPath, config.userSettings), (config.localSettingsPath, config.localSettings)]
        if let project { files = config.projectSettingsFiles(project).reversed().map { ($0.path, $0.dict) } }
        return files.map { file, settings in
            let map = (settings["skillOverrides"] as? [String: String]) ?? [:]
            return CapabilityPolicy(agent: .claude, projectPath: project, sourceFile: file,
                rules: map.keys.sorted().map { .init(key: "skillOverrides.\($0)", selector: $0, value: map[$0]!) },
                pluginSwitches: ClaudeConfig.pluginSwitches(settings["enabledPlugins"]))
        }
    }

    static func codex(_ config: CodexConfig, project: String? = nil, trusted: Bool = true) -> CapabilityPolicy {
        guard let text = config.text else {
            return CapabilityPolicy(agent: .codex, projectPath: project, sourceFile: config.configPath,
                                    issue: config.doc.error, trusted: trusted)
        }
        return CapabilityPolicy(agent: .codex, projectPath: project, sourceFile: config.configPath,
            rules: config.skillRules.map { rule in
                // Canonicalize during scanning, not while the person filters the cached result.
                .init(key: "skills.config", selector: rule.path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } ?? rule.name ?? "",
                      value: rule.enabled ? "true" : "false", byPath: rule.path != nil)
            }, issue: config.doc.error.map { "Malformed TOML: \($0)" }, trusted: trusted, contentHash: FS.sha256(Data(text.utf8)),
            pluginSwitches: config.plugins.mapValues { $0["enabled"]?.bool ?? true })
    }

    static func openCode(_ text: String, source: String, project: String? = nil) -> CapabilityPolicy {
        var layer = CapabilityPolicy(agent: .opencode, projectPath: project, sourceFile: source)
        guard text.utf8.count <= ConfigurationScan.byteLimit else {
            layer.issue = ConfigurationScan.limitIssue()
            return layer
        }
        return jsonPolicy(Data(text.utf8), for: layer)
    }

    private static func applyOpenCode(_ object: [String: Any], skillKeys: [String], to layer: inout CapabilityPolicy) {
        if let agents = object["agent"] as? [String: [String: Any]], agents.values.contains(where: {
            ($0["permission"] as? [String: Any])?["skill"] != nil || ($0["tools"] as? [String: Any])?["skill"] != nil
        }) {
            layer.issue = "OpenCode has per-agent skill permissions. The active session's agent is not known; inspect permissions in OpenCode."
            layer.affectsMCP = false
            layer.affectsPlugins = false
        }
        let permission: Any?
        if let permissions = object["permission"] as? [String: Any] { permission = permissions["skill"] }
        else { permission = object["permission"] }
        if let value = permission as? String {
            layer.rules = [.init(key: "permission.skill", selector: "*", value: value)]
        } else if let map = permission as? [String: String] {
            guard skillKeys.count == map.count else {
                layer.issue = "The order of OpenCode’s skill permissions could not be verified."
                layer.affectsMCP = false; layer.affectsPlugins = false
                return
            }
            layer.rules = skillKeys.map { .init(key: "permission.skill.\($0)", selector: $0, value: map[$0] ?? "unknown") }
        } else if permission != nil {
            layer.issue = "The OpenCode skill permission format is not supported."
            layer.affectsMCP = false; layer.affectsPlugins = false
        }
    }

    /// Absent is a successful empty source. Denied, malformed and changed sources stay distinguishable.
    static func read(agent: AgentKind, file: String, project: String? = nil, strict: Bool = false,
                     toml: Bool = false, trusted: Bool = true,
                     using reader: ConfigurationScan.Reader = ConfigurationScan.guardedRead) -> CapabilityPolicy {
        let url = URL(fileURLWithPath: file)
        // Claude's user state includes history and can legitimately exceed 8 MB. Beyond the scan
        // budget it follows JSONC.parse's plain-JSON path and the byte-only key walk below.
        let userState = agent == .claude && project == nil && !strict && !toml && url.lastPathComponent == ".claude.json"
        let limit = userState ? Int(JSONC.fileLimit) : ConfigurationScan.byteLimit
        let result = ConfigurationScan.read(url, limit: limit, using: reader)
        var layer = CapabilityPolicy(agent: agent, projectPath: project, sourceFile: file, trusted: trusted)
        let mcpFile = [".mcp.json", "mcp.json", "mcp-config.json", "mcp_config.json"].contains(url.lastPathComponent)
        layer.affectsSkills = !mcpFile; layer.affectsPlugins = !mcpFile
        guard let bytes = result.data else {
            layer.issue = result.issue
            return layer
        }
        if toml {
            let config = CodexConfig(home: url.deletingLastPathComponent(), configPath: file, text: String(decoding: bytes, as: UTF8.self))
            return codex(config, project: project, trusted: trusted)
        }
        return jsonPolicy(bytes, for: layer, strict: strict, mcpFile: mcpFile, claudeState: userState)
    }

    private static func jsonPolicy(_ data: Data, for source: CapabilityPolicy, strict: Bool = false, mcpFile: Bool = false,
                                   claudeState: Bool = false) -> CapabilityPolicy {
        var layer = source
        let agent = layer.agent
        layer.contentHash = FS.sha256(data)
        if agent == .antigravity && String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return layer }
        if strict {
            if let error = JSONC.strictError(data) {
                layer.issue = "Malformed configuration: \(error)"; return layer
            }
            // The strict settings reader accepts a blank file as an empty object, including a BOM.
            // Preserve its hash as evidence without turning an accepted empty source into unknown policy.
            let text = String(decoding: data, as: UTF8.self)
            let body = text.hasPrefix("\u{FEFF}") ? text.dropFirst() : text[...]
            if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return layer }
        }
        guard let parsed = JSONC.parseWithSource(data), let dict = parsed.value as? [String: Any] else {
            layer.issue = "Malformed configuration: expected a JSON object."; return layer
        }
        let keys = JSONC.inspectKeys(in: parsed.json, orderedAt: agent == .opencode ? ["permission", "skill"] : nil)
        if keys.duplicate != nil {
            layer.issue = "Duplicate configuration keys; the winning value cannot be verified."; return layer
        }
        if agent == .claude, !mcpFile {
            if claudeState, let projects = dict.dict("projects") {
                var disabled: [String: Set<String>] = [:]
                for (path, entry) in projects where path.hasPrefix("/") {
                    guard let names = (entry as? [String: Any])?.stringArray("disabledMcpServers"), !names.isEmpty else { continue }
                    disabled[CapabilityResolver.path(path), default: []].formUnion(names.map(ClaudeProjectMCPSwitches.normalize))
                }
                if !disabled.isEmpty { layer.claudeDisabledMCPByProject = disabled }
            }
            layer.pluginSwitches = ClaudeConfig.pluginSwitches(dict["enabledPlugins"])
            if let value = dict["skillOverrides"], !(value is [String: String]) {
                layer.issue = "Unsupported skillOverrides format: expected a map of skill names to modes."
                layer.affectsMCP = false; layer.affectsPlugins = false
            } else {
                let map = (dict["skillOverrides"] as? [String: String]) ?? [:]
                layer.rules = map.keys.sorted().map { .init(key: "skillOverrides.\($0)", selector: $0, value: map[$0]!) }
            }
        } else if agent == .opencode { applyOpenCode(dict, skillKeys: keys.ordered, to: &layer) }
        // Semantic failures belong to their fields. Preserve independent rules and collect all failed
        // categories rather than returning after the first one and silently dropping the rest.
        let mapKey = agent == .opencode ? "mcp" : "mcpServers"
        let mcpIssue: String?
        if let value = dict[mapKey], !(value is [String: [String: Any]]) {
            mcpIssue = "Unsupported \(mapKey) format: expected named server objects."
            if claudeState, let entries = value as? [String: Any] {
                layer.claudeMCPNamesWithIssues = Set(entries.compactMap { name, entry in
                    entry is [String: Any] ? nil : ClaudeProjectMCPSwitches.normalize(name)
                })
            }
        } else if mcpFile, agent == .copilot, dict["servers"] != nil {
            mcpIssue = "VS Code's servers format is not a Copilot CLI server map."
        } else { mcpIssue = nil }
        if let mcpIssue {
            if layer.issue == nil { layer.affectsSkills = false; layer.affectsPlugins = false }
            layer.issue = [layer.issue, mcpIssue].compactMap { $0 }.joined(separator: " ")
            layer.affectsMCP = true
        }
        return layer
    }

    static func capture(claude: ClaudeConfig, codex: CodexConfig, opencode: OpenCodeConfig,
                        antigravity: AntigravityConfig, installed: Set<AgentKind>, projects: [String]) -> [CapabilityPolicy] {
        var layers: [CapabilityPolicy] = []
        func json(_ agent: AgentKind, _ file: String, project: String? = nil, strict: Bool = false) {
            guard installed.contains(agent) else { return }
            layers.append(read(agent: agent, file: file, project: project, strict: strict))
        }
        json(.claude, claude.userSettingsPath, strict: true)
        json(.claude, claude.localSettingsPath, strict: true)
        json(.claude, claude.stateFile.path)
        if installed.contains(.codex) { layers.append(read(agent: .codex, file: codex.configPath, toml: true)) }
        json(.cursor, AgentKind.cursor.homeDirectory.appending(path: "mcp.json").path)
        json(.opencode, opencode.configPath)
        json(.antigravity, antigravity.mcpConfigFile.path)
        json(.copilot, AgentKind.copilot.homeDirectory.appending(path: "mcp-config.json").path)
        for project in projects.sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
            json(.claude, project + "/.claude/settings.json", project: project, strict: true)
            json(.claude, project + "/.claude/settings.local.json", project: project, strict: true)
            json(.claude, project + "/.mcp.json", project: project, strict: true)
            if installed.contains(.codex) {
                layers.append(read(agent: .codex, file: project + "/.codex/config.toml", project: project, toml: true,
                                   trusted: codex.loadsProjectConfig(project)))
            }
            json(.cursor, project + "/.cursor/mcp.json", project: project)
            if installed.contains(.opencode) {
                var sources = ["opencode.json", "opencode.jsonc"].map { read(agent: .opencode, file: project + "/" + $0, project: project) }
                if sources.allSatisfy({ $0.contentHash != nil }) {
                    // The existing scanner selects jsonc. Do not silently claim a merged result for this
                    // ambiguous same-directory pair until its installed-version behavior is qualified.
                    for i in sources.indices { sources[i].issue = "Both opencode.json and opencode.jsonc are present. Same-directory precedence requires inspection in OpenCode." }
                }
                layers += sources
            }
            for file in [".copilot/mcp-config.json", ".github/mcp.json", ".mcp.json"] { json(.copilot, project + "/" + file, project: project) }
        }
        for (agent, files) in [
            (AgentKind.claude, ["/Library/Application Support/ClaudeCode/managed-settings.json", "/Library/Application Support/ClaudeCode/managed-mcp.json"]),
            (.codex, ["/etc/codex/managed_config.toml", "/etc/codex/requirements.toml"]),
            (.opencode, ["/Library/Application Support/opencode/opencode.json", "/Library/Application Support/opencode/opencode.jsonc"])
        ] where installed.contains(agent) {
            for file in files {
                var layer = read(agent: agent, file: file, strict: agent == .claude, toml: agent == .codex)
                if layer.contentHash != nil, layer.issue == nil {
                    layer.issue = "Managed configuration is present. Its composition with device and account policy is not qualified; inspect the effective policy in the tool."
                }
                layers.append(layer)
            }
        }
        return layers
    }
}

/// One scan's physical content snapshot. Keep the metadata consumers need, rather than every document's
/// body, while preserving one read and one answer for all logical bindings of the same physical file.
final class SkillContentCache {
    struct Content {
        var frontMatter: FrontMatter
        var fallbackDescription: String
        var bodyTokensEstimate: Int
        var bytes: Int
        var isReadable: Bool
        var hash: String
        var issue: String?
        var missing: Bool
    }
    private var content: [String: Content] = [:]
    private(set) var reads = 0
    struct DirectorySnapshot {
        var fingerprint: String
        var content: SkillScanner.DirectoryContent
    }
    private let previousDirectories: [String: DirectorySnapshot]
    private let securityRuleBudget: TimeInterval
    private var directories: [String: SkillScanner.DirectoryContent] = [:]
    private(set) var directorySnapshots: [String: DirectorySnapshot] = [:]
    private(set) var directoryReads = 0
    private(set) var directoryReuses = 0

    init(previousDirectories: [String: DirectorySnapshot] = [:], securityRuleBudget: TimeInterval = SecurityScanner.ruleBudget) {
        self.previousDirectories = previousDirectories
        self.securityRuleBudget = securityRuleBudget
    }

    /// A fresh per-scan snapshot, optionally reusing physical facts from the previous file-change
    /// pass. Only folders actually read escape in directorySnapshots, pruning removed locations.
    func readDirectory(_ directory: URL) -> SkillScanner.DirectoryContent {
        let physical = directory.resolvingSymlinksInPath()
        if let value = directories[physical.path] { return value }
        let before = Self.directoryFingerprint(physical)
        if let before, let old = previousDirectories[physical.path], old.fingerprint == before {
            directories[physical.path] = old.content
            directorySnapshots[physical.path] = old
            directoryReuses += 1
            return old.content
        }
        let unreadableBefore = GuardedIO.state.report().unreadable.count
        let value = SkillScanner.readDirectory(physical, securityRuleBudget: securityRuleBudget)
        directories[physical.path] = value
        directoryReads += 1
        // Failed/partial reads and changes during inspection must be retried next scan even when
        // metadata later stays still. This also avoids caching a temporarily blocked security read.
        if value.cacheable, let before, !Task.isCancelled,
           unreadableBefore < GuardedIO.Recorder.unreadableLimit,
           GuardedIO.state.report().unreadable.count == unreadableBefore,
           Self.directoryFingerprint(physical) == before {
            directorySnapshots[physical.path] = DirectorySnapshot(fingerprint: before, content: value)
        }
        return value
    }

    /// Relative path, size and mtime, plus type, mode and link target: chmod can change an
    /// extensionless script without changing its bytes, and a symlink can point outside the tree.
    /// Any incomplete enumeration or metadata read refuses reuse instead of guessing unchanged.
    static func directoryFingerprint(_ directory: URL, maxEntries: Int = 20_000) -> String? {
        guard FS.isDirectory(directory), GuardedIO.state.reasonToSkip(path: directory.path) == nil else { return nil }
        var failed = false
        guard let walk = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: [],
            errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var entries: [String] = []
        func append(_ file: URL, relative: String) -> Bool {
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                let physical = file.resolvingSymlinksInPath()
                let target = physical.path == file.path ? attributes : try FileManager.default.attributesOfItem(atPath: physical.path)
                guard let size = target[.size] as? NSNumber, let modified = target[.modificationDate] as? Date,
                      let mode = target[.posixPermissions] as? NSNumber,
                      let type = attributes[.type] as? FileAttributeType else { return false }
                let fields = [relative, size.stringValue, String(modified.timeIntervalSince1970), mode.stringValue,
                              type.rawValue, physical.path == file.path ? "" : physical.path,
                              (target[.systemFileNumber] as? NSNumber)?.stringValue ?? ""]
                let data = try JSONEncoder().encode(fields)
                entries.append(String(decoding: data, as: UTF8.self))
                return true
            } catch { return false }
        }
        guard append(directory, relative: ".") else { return nil }
        for case let file as URL in walk {
            guard !Task.isCancelled, entries.count <= maxEntries,
                  append(file, relative: FS.relativePath(of: file, from: directory)) else { return nil }
        }
        guard !failed else { return nil }
        return FS.sha256(Data(entries.sorted().joined(separator: "\n").utf8))
    }

    func read(_ file: URL) -> Content {
        let key = file.resolvingSymlinksInPath().path
        if let value = content[key] { return value }
        let result = GuardedIO.readString(file)
        reads += 1
        let value = autoreleasepool {
            let text = result.text ?? ""
            var fm = FrontMatter.parse(text)
            var fallback = ""
            if fm.string("description")?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
                // Claude Code falls back to the first body paragraph. It can itself be the description,
                // so preserve it exactly as before even when a document has no front matter.
                fallback = fm.body.split(separator: "\n\n", maxSplits: 1).first.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                fallback = fallback.replacingOccurrences(of: "\n", with: " ")
                if fallback.hasPrefix("#") { fallback = fallback.drop(while: { $0 == "#" || $0 == " " }).description }
            }
            let tokens = TokenEstimator.estimate(fm.body)
            // Only fields, parse diagnostics and the front-matter presence flag are used by bindings.
            fm.body = ""
            fm.raw = ""
            return Content(frontMatter: fm, fallbackDescription: fallback, bodyTokensEstimate: tokens,
                           bytes: text.utf8.count, isReadable: result.text != nil,
                           hash: result.text.map { FS.sha256(Data($0.utf8)) } ?? "",
                           issue: result.text == nil ? result.attempt.outcome.explanation ?? "The skill file is missing or its symlink is broken." : nil,
                           missing: result.attempt.outcome == .absent)
        }
        content[key] = value
        return value
    }
}
