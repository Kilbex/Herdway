import Foundation
import enum MCPTareKit.MCPDiscovery

// MARK: - Sub-agents

enum SubAgentScanner {
    /// Markdown agent definitions (Claude, Cursor, Copilot, OpenCode share the shape; field names differ slightly).
    static func scanMarkdownDirectory(_ dir: URL, agent: AgentKind, scope: ConfigScope, projectPath: String?, pluginId: String?, recursive: Bool = true) -> [SubAgentRecord] {
        guard FS.isDirectory(dir) else { return [] }
        var out: [SubAgentRecord] = []
        let files: [URL]
        if recursive, let en = FS.deepEnumerator(of: dir, keys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            // Below `dir`: the enumerator's paths are resolved, and an agents folder symlinked into an npm global install
            // (`…/lib/node_modules/@x/agents`) has `/node_modules/` in every one of them.
            //
            // And named below `dir` too, not where the link leads. One agents folder linked into two projects gave both
            // scans the same resolved path, so the two projects' records shared an id: the table held two rows it could not
            // tell apart, and selecting project B's opened project A's.
            files = (en.allObjects as? [URL] ?? []).filter { $0.pathExtension.lowercased() == "md" }
                .map { (file: $0, relative: FS.relativePath(of: $0, from: dir)) }
                .filter { !("/" + $0.relative).contains("/node_modules/") }
                .map { dir.appending(path: $0.relative) }
        } else {
            files = FS.children(of: dir).filter { $0.pathExtension.lowercased() == "md" }
        }
        for f in files.sorted(by: { $0.path < $1.path }) {
            if let r = parse(file: f, agent: agent, scope: scope, projectPath: projectPath, pluginId: pluginId) { out.append(r) }
        }
        return out
    }

    static func parse(file: URL, agent: AgentKind, scope: ConfigScope, projectPath: String?, pluginId: String?) -> SubAgentRecord? {
        guard let text = FS.readString(file) else { return nil }
        let fm = FrontMatter.parse(text)
        // Copilot names its files `<name>.agent.md`; the stem is the name, not `<name>.agent`.
        var fileStem = file.deletingPathExtension().lastPathComponent
        if fileStem.hasSuffix(".agent") { fileStem = String(fileStem.dropLast(6)) }
        var name = fm.string("name") ?? ""
        var isValid = true
        var skip: String?
        switch agent {
        case .claude:
            if !fm.hasFrontMatter { skip = "Opening --- is not on line 1; Claude Code treats the file as documentation"; isValid = false }
            else if name.isEmpty { skip = "No `name` in front matter; Claude Code treats the file as documentation"; isValid = false }
            else if name.hasPrefix("-") || name.contains(":") { skip = "Name may not start with '-' or contain ':'"; isValid = false }
            else if (fm.string("description") ?? "").isEmpty { skip = "Missing `description`; Claude Code logs an error and skips it"; isValid = false }
            if let e = fm.parseError { skip = "Front matter does not parse: \(e)"; isValid = false }
        default:
            if name.isEmpty { name = fileStem }
            if let e = fm.parseError { skip = "Front matter does not parse: \(e)"; isValid = false }
        }
        if name.isEmpty { name = fileStem }
        let description = fm.string("description") ?? ""
        var tools = fm.stringList("tools") ?? []
        if let m = fm["tools"]?.mapValue { tools = m.filter { $0.value.boolValue ?? true }.keys.sorted() }   // OpenCode style map
        var extras: [String: String] = [:]
        for (k, v) in fm.fields where !["name", "description", "tools", "disallowedTools", "model", "permissionMode", "maxTurns", "skills", "memory", "effort", "color", "background", "isolation", "mcpServers", "hooks", "mode", "disable"].contains(k) {
            if let s = v.stringValue { extras[k] = String(s.prefix(200)) }
        }
        let mcpCount = fm["mcpServers"]?.listValue?.count ?? fm["mcpServers"]?.mapValue?.count ?? 0
        let hookCount = fm["hooks"]?.mapValue?.values.reduce(0) { $0 + ($1.listValue?.count ?? 0) } ?? 0
        let sec = SecurityScanner.summary(SecurityScanner.scan(text: text, file: file.path, isCode: false))
        return SubAgentRecord(
            agent: agent, scope: scope, projectPath: projectPath, pluginId: pluginId, name: name, description: description, path: file.path,
            tools: tools, disallowedTools: fm.stringList("disallowedTools") ?? [], model: fm.string("model"), permissionMode: fm.string("permissionMode"),
            maxTurns: fm.int("maxTurns"), skills: fm.stringList("skills") ?? [], memory: fm.string("memory"), effort: fm.string("effort"), color: fm.string("color"),
            background: fm.bool("background"), isolation: fm.string("isolation"), mcpServerCount: mcpCount, hookCount: hookCount, mode: fm.string("mode"),
            disabled: fm.bool("disable") ?? false, bodyBytes: fm.body.utf8.count, tokensEstimate: TokenEstimator.estimate(fm.body),
            descriptionTokensEstimate: TokenEstimator.estimate(description), modified: FS.modificationDate(file), usageCount: 0, lastUsed: nil,
            isValid: isValid, skipReason: skip, extras: extras, security: sec)
    }

    /// Codex agents: `[agents.<name>]` in config.toml and `agents/*.toml` files.
    static func scanCodex(config: CodexConfig, projectPath: String?, projectDoc: TOMLDocument?) -> [SubAgentRecord] {
        var out: [SubAgentRecord] = []
        let doc = projectDoc ?? config.doc
        let table = (doc["agents"]?.table ?? [:]).compactMapValues(\.table)
        // A relative `config_file` is relative to the `config.toml` that declares it (`AgentRoleToml` in codex-rs,
        // whose own example is `config_file = "./agents/researcher.toml"`). It was handed to `URL(fileURLWithPath:)`
        // as it stood, which resolves against the app's working directory — `/` — so the documented form drew a
        // "config_file not found" finding for a role Codex loads.
        let declaringDirectory = projectPath.map { URL(fileURLWithPath: $0).appending(path: ".codex") }
            ?? URL(fileURLWithPath: config.configPath).deletingLastPathComponent()
        // A role with no `config_file` lives in the table that declares it. For a project that is the project's
        // own `.codex/config.toml`; falling back to the user's file gave a project role the same id as a
        // same-named user role and opened the wrong file from its row.
        let declaringFile = projectPath == nil ? config.configPath : declaringDirectory.appending(path: "config.toml").path
        var declaredFiles = Set<String>()
        for (name, t) in table where t["config_file"] != nil || t["description"] != nil {
            let cfgPath = t["config_file"]?.string.map { raw -> String in
                let expanded = FS.expandTilde(raw)
                return expanded.hasPrefix("/") ? expanded : declaringDirectory.appending(path: expanded).standardizedFileURL.path
            }
            if let cfgPath { declaredFiles.insert(URL(fileURLWithPath: cfgPath).standardizedFileURL.path) }
            var model = t["model"]?.string
            var body = ""
            var skipReason: String?
            if let cfgPath {
                let file = URL(fileURLWithPath: cfgPath)
                if let d = TOMLParser.scan(file)?.document {
                    model = model ?? d["model"]?.string
                    body = d["developer_instructions"]?.string ?? d["instructions"]?.string ?? ""
                    // A declaration does not make its role file valid. Use the same parse gate as the
                    // agents/*.toml branch so a malformed referenced file reaches the Doctor too.
                    skipReason = d.error
                } else {
                    skipReason = FS.exists(file) ? "config_file could not be read" : "config_file not found"
                }
            }
            out.append(SubAgentRecord(agent: .codex, scope: projectPath == nil ? .user : .project, projectPath: projectPath, pluginId: nil, name: name,
                                      description: t["description"]?.string ?? "", path: cfgPath ?? declaringFile, tools: [], disallowedTools: [], model: model,
                                      permissionMode: nil, maxTurns: nil, skills: [], memory: nil, effort: t["model_reasoning_effort"]?.string, color: nil,
                                      background: nil, isolation: nil, mcpServerCount: 0, hookCount: 0, mode: nil, disabled: false, bodyBytes: body.utf8.count,
                                      tokensEstimate: TokenEstimator.estimate(body), descriptionTokensEstimate: 0, modified: cfgPath.flatMap { FS.modificationDate(URL(fileURLWithPath: $0)) },
                                      usageCount: 0, lastUsed: nil, isValid: skipReason == nil, skipReason: skipReason,
                                      extras: [:], security: SecuritySummary()))
        }
        let agentsDir = (projectPath.map { URL(fileURLWithPath: $0).appending(path: ".codex/agents") } ?? config.home.appending(path: "agents"))
        // A role file a `[agents.<name>]` table already points at is that role, not a second one.
        for f in FS.children(of: agentsDir) where f.pathExtension == "toml" && !declaredFiles.contains(f.standardizedFileURL.path) {
            guard let d = TOMLParser.scan(f)?.document else { continue }
            let name = d["name"]?.string ?? f.deletingPathExtension().lastPathComponent
            let body = d["developer_instructions"]?.string ?? d["instructions"]?.string ?? ""
            out.append(SubAgentRecord(agent: .codex, scope: projectPath == nil ? .user : .project, projectPath: projectPath, pluginId: nil, name: name,
                                      description: d["description"]?.string ?? "", path: f.path, tools: [], disallowedTools: [], model: d["model"]?.string,
                                      permissionMode: d["sandbox_mode"]?.string, maxTurns: nil, skills: [], memory: nil, effort: d["model_reasoning_effort"]?.string,
                                      color: nil, background: nil, isolation: nil, mcpServerCount: 0, hookCount: 0, mode: nil, disabled: false,
                                      bodyBytes: body.utf8.count, tokensEstimate: TokenEstimator.estimate(body), descriptionTokensEstimate: 0,
                                      modified: FS.modificationDate(f), usageCount: 0, lastUsed: nil, isValid: d.error == nil, skipReason: d.error, extras: [:], security: SecuritySummary()))
        }
        return out
    }

    /// OpenCode JSON agents in opencode.json(c).
    static func scanOpenCodeJSON(_ agents: [String: [String: Any]], configPath: String, projectPath: String?) -> [SubAgentRecord] {
        agents.map { name, a in
            let prompt = a.string("prompt") ?? ""
            return SubAgentRecord(agent: .opencode, scope: projectPath == nil ? .user : .project, projectPath: projectPath, pluginId: nil, name: name,
                                  description: a.string("description") ?? "", path: configPath, tools: (a.dict("tools") ?? [:]).filter { ($0.value as? Bool) ?? true }.keys.sorted(),
                                  disallowedTools: [], model: a.string("model"), permissionMode: nil, maxTurns: a.int("steps"), skills: [], memory: nil, effort: nil,
                                  color: a.string("color"), background: nil, isolation: nil, mcpServerCount: 0, hookCount: 0, mode: a.string("mode"),
                                  disabled: a.bool("disable") ?? false, bodyBytes: prompt.utf8.count, tokensEstimate: TokenEstimator.estimate(prompt), descriptionTokensEstimate: 0,
                                  modified: nil, usageCount: 0, lastUsed: nil, isValid: true, skipReason: nil, extras: [:], security: SecuritySummary())
        }
    }
}

// MARK: - Commands

enum CommandScanner {
    static func scanMarkdown(_ dir: URL, agent: AgentKind, kind: CommandKind, scope: ConfigScope, projectPath: String?, pluginId: String?, suffix: String = ".md") -> [CommandRecord] {
        guard FS.isDirectory(dir), let en = FS.deepEnumerator(of: dir, keys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [CommandRecord] = []
        for case let resolved as URL in en where resolved.lastPathComponent.hasSuffix(suffix) {
            // Below `dir`, as the caller named it: see `SubAgentScanner.scanMarkdownDirectory`.
            let relative = FS.relativePath(of: resolved, from: dir)
            let f = dir.appending(path: relative)
            guard let text = FS.readString(f) else { continue }
            let fm = FrontMatter.parse(text)
            let rel = relative.dropLast(suffix.count)
            let name = rel.replacingOccurrences(of: "/", with: ":")
            out.append(CommandRecord(agent: agent, scope: scope, projectPath: projectPath, pluginId: pluginId, kind: kind, name: String(name),
                                     description: fm.string("description") ?? firstLine(fm.body), argumentHint: fm.string("argument-hint"),
                                     path: f.path, bytes: text.utf8.count, tokensEstimate: TokenEstimator.estimate(fm.body), modified: FS.modificationDate(f), usageCount: 0,
                                     disableModelInvocation: fm.bool("disable-model-invocation")))
        }
        return out.sorted { $0.name < $1.name }
    }

    /// Antigravity's workflows: one `<name>.md` per slash command, flat, in `~/.gemini/config/global_workflows` and
    /// `~/.gemini/config/workflows` and in a workspace's `.agents/workflows` (or `.agent/`, `_agents/`, `_agent/`) —
    /// the folders its own `migrate-workflows` skill lists (2.18.1). Antigravity calls them deprecated in favour of
    /// skills and still runs them; that skill archives one it has converted as `<name>.md.bak`, which is not a
    /// workflow and is not listed.
    static func scanAntigravityWorkflows(_ dir: URL, scope: ConfigScope, projectPath: String?, pluginId: String?) -> [CommandRecord] {
        var out: [CommandRecord] = []
        for f in FS.children(of: dir) where f.pathExtension.lowercased() == "md" && !FS.isDirectory(f) {
            guard let text = FS.readString(f) else { continue }
            let fm = FrontMatter.parse(text)
            out.append(CommandRecord(agent: .antigravity, scope: scope, projectPath: projectPath, pluginId: pluginId, kind: .antigravityWorkflow,
                                     name: f.deletingPathExtension().lastPathComponent, description: fm.string("description") ?? firstLine(fm.body),
                                     argumentHint: nil, path: f.path, bytes: text.utf8.count, tokensEstimate: TokenEstimator.estimate(fm.body),
                                     modified: FS.modificationDate(f), usageCount: 0))
        }
        return out.sorted { $0.name < $1.name }
    }

    static func firstLine(_ s: String) -> String {
        s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty && !$0.hasPrefix("---") }.map { String($0.prefix(160)) } ?? ""
    }
}

// MARK: - Instruction files

enum InstructionScanner {
    /// The agents that load `name` from a project root where the instruction files `present` exist.
    ///
    /// Codex reads one file per directory, the first of `AGENTS.override.md` and `AGENTS.md` that exists (codex-rs
    /// `agents_md.rs`, 0.148). OpenCode reads the first of `AGENTS.md` and `CLAUDE.md` found up the tree and no other
    /// name, and never `.claude/CLAUDE.md` (`session/instruction.ts`, 1.14). A project holding both files had both
    /// listed as loaded, and both charged to the agent's forecast.
    ///
    /// Antigravity reads `GEMINI.md` and `AGENTS.md` alike, both of them when both are there ("Directory-Based Rules
    /// (`GEMINI.md` / `AGENTS.md`)", its bundled rules guide, 2.18.1), and knows nothing of `AGENTS.override.md`.
    ///
    /// Claude Code reads `AGENTS.md` too, where `claudeReadsAgentsMd(in:mode:version:home:)` says so for the folder.
    static func projectInstructionReaders(_ name: String, present: Set<String>, installed: Set<AgentKind>,
                                          claudeReadsAgentsMd: Bool = false) -> Set<AgentKind> {
        switch name {
        case "AGENTS.md":
            var agents = installed.intersection([.codex, .cursor, .antigravity, .opencode, .copilot])
            if present.contains("AGENTS.override.md") { agents.remove(.codex) }
            if claudeReadsAgentsMd { agents.formUnion(installed.intersection([.claude])) }
            return agents
        case "GEMINI.md":
            return installed.intersection([.antigravity])
        case "AGENTS.override.md":
            return installed.intersection([.codex])
        case "CLAUDE.md":
            var agents = installed.intersection([.claude, .opencode])
            if present.contains("AGENTS.md") { agents.remove(.opencode) }
            return agents
        default:
            return installed.intersection([.claude])
        }
    }

    /// The first Claude Code release that reads `AGENTS.md` itself, with no `@AGENTS.md` import (its memory docs, "AGENTS.md").
    static let claudeAgentsMdSince = "2.1.277"

    /// Whether Claude Code loads the `AGENTS.md` files of `folder` and of every folder above it when a session starts there.
    ///
    /// Claude Code's memory docs, "Choose which instruction files load": in the default mode, `claude-md-or-agents-md`, it
    /// reads them only when no `CLAUDE.md`, `.claude/CLAUDE.md` or `CLAUDE.local.md` is in the folder or any folder above
    /// it, and the user's own `~/.claude/CLAUDE.md` does not count. `claude-md-and-agents-md` reads both kinds, `claude-md`
    /// and `managed-only` no `AGENTS.md`, and a release before 2.1.277 none. Herdway said Claude Code never read the file, so
    /// in every project with only an `AGENTS.md` its rules were missing from Claude Code's startup forecast and its row.
    static func claudeReadsAgentsMd(in folder: String, mode: String, version: String?, home: String) -> Bool {
        if let version, VerifiedVersions.compare(version, claudeAgentsMdSince) == .orderedAscending { return false }
        switch mode {
        case "claude-md-and-agents-md": return true
        case "claude-md", "managed-only": return false
        default:
            let userFile = home + "/.claude/CLAUDE.md"
            for dir in [folder] + ContextForecaster.ancestors(of: folder) {
                for name in ["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"] where dir + "/" + name != userFile {
                    let url = URL(fileURLWithPath: dir + "/" + name)
                    if FS.exists(url) && !FS.isDirectory(url) { return false }
                }
            }
            return true
        }
    }

    static func record(_ url: URL, kind: InstructionKind, loadedBy: Set<AgentKind>, projectPath: String?, policy: LoadPolicy? = nil) -> InstructionFileRecord? {
        guard FS.exists(url), !FS.isDirectory(url) else { return nil }
        // This is the call that stalled: every `sample` of the four failed launches sat in `__open` here, under
        // `FS.readString`, on one project's CLAUDE.md. It now has a deadline, and a file that misses it stays on
        // the record — saying it could not be read — instead of silently vanishing from the inventory.
        let read = GuardedIO.readString(url)
        guard let raw = read.text else {
            guard let why = read.attempt.outcome.explanation else { return nil }
            return InstructionFileRecord(kind: kind, path: url.path, projectPath: projectPath, loadedBy: loadedBy,
                                         loadPolicy: policy ?? .always, lines: 0, bytes: 0, tokensEstimate: 0,
                                         imports: [], missingImports: [], description: nil,
                                         modified: FS.modificationDate(url), warnings: [why], unreadable: true)
        }
        // Swift matches a line separator by grapheme cluster and CRLF is one, so splitting on "\n" returned a
        // whole CRLF file as a single line: its line count was 1, the over-200-lines warning could never fire,
        // and `claudeImports` had one line to work with and so could not skip a fenced code block — every
        // `@path` inside one was reported as an import, and as a missing one. The byte count below stays the
        // file's own.
        let text = raw.contains("\r\n") ? raw.replacingOccurrences(of: "\r\n", with: "\n") : raw
        let fm = FrontMatter.parse(text)
        var loadPolicy: LoadPolicy = policy ?? .always
        var description: String? = nil
        var warnings: [String] = []
        switch kind {
        case .claudeRule, .userClaudeRule:
            if let paths = fm.stringList("paths"), !paths.isEmpty { loadPolicy = .pathScoped(paths) }
        case .cursorRule:
            description = fm.string("description")
            if fm.bool("alwaysApply") == true { loadPolicy = .always }
            else if let g = fm.stringList("globs"), !g.isEmpty { loadPolicy = .pathScoped(g) }
            else { loadPolicy = .agentDecides }
        case .antigravityRule:
            description = fm.string("description")
            loadPolicy = Self.antigravityPolicy(trigger: fm.string("trigger"), globs: [fm.stringList("glob"), fm.stringList("globs")].compactMap { $0 }.first { !$0.isEmpty })
        case .memoryIndex:
            let lines = lineCount(text)
            if lines > 200 || raw.utf8.count > 25 * 1024 { warnings.append("Over the 200-line / 25 KB limit; Claude Code drops the rest") }
        default: break
        }
        let body = kind == .cursorRule || kind.rawValue.contains("Rule") ? fm.body : text
        let stripped = stripHTMLComments(body)
        let lineCount = Self.lineCount(text)
        if [.claudeMd, .claudeLocalMd, .userClaudeMd, .agentsMd, .geminiMd].contains(kind) && lineCount > 200 {
            warnings.append("\(lineCount) lines; over the recommended 200 lines, adherence drops and every session pays for it")
        }
        if raw.utf8.count > 4 * 1024 * 1024 { warnings.append("Over 4 MiB; Claude Code skips the file") }
        if loadedBy.contains(.antigravity), raw.utf8.count > Self.antigravityRuleBytes {
            warnings.append("Over Antigravity's 24,000-byte rule limit; it truncates the rest at a line break")
        }
        var imports: [String] = [], missing: [String] = []
        if loadedBy.contains(.antigravity) {
            let include = #/@\[[^\]\n]*\]\(([^)\n]+)\)/#
            for match in stripped.matches(of: include) {
                let path = String(match.1)
                guard !path.contains("://") else { continue }
                imports.append(path)
                let target = URL(fileURLWithPath: FS.expandTilde(path), relativeTo: url.deletingLastPathComponent())
                if !FS.exists(target) { missing.append(path) }
            }
        }
        if kind == .claudeMd || kind == .claudeLocalMd || kind == .userClaudeMd || kind == .claudeRule || kind == .userClaudeRule {
            for imp in claudeImports(in: stripped) {
                imports.append(imp)
                let base = url.deletingLastPathComponent()
                let target = imp.hasPrefix("~") ? URL(fileURLWithPath: FS.expandTilde(imp)) : imp.hasPrefix("/") ? URL(fileURLWithPath: imp) : base.appending(path: imp)
                // A bare `@Word` (`@MainActor`, `@Observable`, a handle in prose) is far more often a token
                // than an import; Claude Code ignores one that resolves to nothing, so it is not "missing".
                // Judged without the sentence punctuation the pattern swallows: "…are @MainActor." is a token and a
                // full stop, and read as `MainActor.` it contained a "." and so was reported as a missing import —
                // in the Doctor, for every CLAUDE.md that mentions a Swift attribute at the end of a sentence.
                let word = imp.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)"))
                let bareWord = !word.contains("/") && !word.contains(".")
                if !FS.exists(target), !bareWord { missing.append(imp) }
            }
        }
        return InstructionFileRecord(kind: kind, path: url.path, projectPath: projectPath, loadedBy: loadedBy, loadPolicy: loadPolicy, lines: lineCount,
                                     bytes: raw.utf8.count, tokensEstimate: TokenEstimator.estimate(stripped), imports: imports, missingImports: missing,
                                     description: description, modified: FS.modificationDate(url), warnings: warnings)
    }

    /// Antigravity's per-file cap on a rule — `GEMINI.md`, `AGENTS.md` or `.agents/rules/*.md` — "after expanding
    /// `@[label](path)` includes", truncated "on line boundaries when over the cap" (its bundled rules guide, 2.18.1).
    static let antigravityRuleBytes = 24_000

    /// When Antigravity loads a workspace rule, from the `trigger` its front matter names. The template it writes is
    /// `trigger: always_on`, `glob:`, `description:` (2.18.1); "Only `always_on` rules are loaded unconditionally",
    /// `model_decision` ones are offered by their description, and a `glob` rule waits for a matching file. A rule
    /// with no trigger is read as the template's default.
    static func antigravityPolicy(trigger: String?, globs: [String]?) -> LoadPolicy {
        switch trigger?.trimmingCharacters(in: .whitespaces).lowercased() {
        case nil, "", "always_on", "always": return .always
        case "model_decision": return .agentDecides
        case "glob":
            let patterns = (globs ?? []).flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }.filter { !$0.isEmpty }
            return patterns.isEmpty ? .onDemand : .pathScoped(patterns)
        default: return .onDemand
        }
    }

    /// How many lines a text has, counted the way a person counts them.
    ///
    /// The previous expression — `split(separator: "\n", omittingEmptySubsequences: false).count` — counts
    /// *separators plus one*, so the empty string after a file's final newline was a line of its own and every
    /// file that ends in a newline read one too high. This Mac's two 627-line instruction files were reported
    /// as 628 by every surface that shows a line count, and had been since the counter was written.
    ///
    /// The rule here: a file that ends in a newline has as many lines as it has newlines; a file that does not
    /// has one more, because its last line is real and unterminated; an empty file has none. That is `wc -l`
    /// plus the unterminated last line, which `wc -l` alone does not count.
    ///
    /// Counted over UTF-8 bytes rather than `Character`s on purpose. Swift matches a line separator by grapheme
    /// cluster and CRLF is one cluster, so a `split` over a CRLF file returns a single element — the round-3
    /// bug `SweepThreeTests.linesAreCountedInACRLFFile` exists to catch. A newline byte is a newline byte in
    /// both encodings, so this counter is right whether or not the caller normalised CRLF first, and it
    /// allocates nothing where the old one materialised one Substring per line of every file on the scan path.
    static func lineCount(_ s: String) -> Int {
        var newlines = 0
        var last: UInt8 = 0
        for b in s.utf8 {
            if b == 0x0A { newlines += 1 }
            last = b
        }
        if newlines == 0 { return s.isEmpty ? 0 : 1 }
        return last == 0x0A ? newlines : newlines + 1
    }

    /// The text without its `<!-- … -->` comments, as `/<!--[\s\S]*?-->/g` would leave it; an unclosed one stays.
    ///
    /// One pass over the bytes. Removing each comment and searching again from the start made a file of many
    /// comments quadratic — 200 KB of them took 7.4 s, and reads allow 8 MB — on every scan and every forecast.
    /// The markers are ASCII, so a cut at one is always a cut between characters.
    static func stripHTMLComments(_ s: String) -> String {
        guard s.contains("<!--") else { return s }
        let bytes = Array(s.utf8)
        var kept: [UInt8] = []
        kept.reserveCapacity(bytes.count)
        var i = 0, keptFrom = 0
        scan: while i + 4 <= bytes.count {
            guard bytes[i] == 0x3C, bytes[i + 1] == 0x21, bytes[i + 2] == 0x2D, bytes[i + 3] == 0x2D else { i += 1; continue }
            var j = i + 4
            while j + 3 <= bytes.count {
                if bytes[j] == 0x2D, bytes[j + 1] == 0x2D, bytes[j + 2] == 0x3E {
                    kept += bytes[keptFrom..<i]
                    i = j + 3
                    keptFrom = i
                    continue scan
                }
                j += 1
            }
            break
        }
        kept += bytes[keptFrom...]
        return String(decoding: kept, as: UTF8.self)
    }

    /// The `@path` pattern, compiled once. It used to be built inside the per-line loop, so every line of
    /// every instruction file on the scan path paid for an `NSRegularExpression`.
    private static let importPattern = try? NSRegularExpression(pattern: #"(?:^|[\s(])@((?:~|\.{1,2})?/[^\s)`"']+|[A-Za-z0-9_.-]+(?:/[^\s)`"']+)?\.(?:md|txt|json|yaml|yml)|[A-Z][A-Za-z0-9_.-]*)"#)

    /// `@path` imports outside code spans/fences (Claude Code semantics).
    static func claudeImports(in text: String) -> [String] {
        guard let re = importPattern else { return [] }
        var out: [String] = []
        var inFence = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inFence.toggle(); continue }
            if inFence { continue }
            // remove inline code spans
            var cleaned = ""; var inSpan = false
            for ch in line { if ch == "`" { inSpan.toggle(); continue }; if !inSpan { cleaned.append(ch) } }
            for m in re.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
                if let r = Range(m.range(at: 1), in: cleaned) {
                    let p = String(cleaned[r])
                    if p.contains("@") || p.hasPrefix("anthropic") { continue }
                    out.append(p)
                }
            }
        }
        return out
    }
}

// MARK: - Hooks

enum HookScanner {
    struct Source { let file: String; let agent: AgentKind; let scope: ConfigScope; let projectPath: String?; let pluginId: String? }

    /// The issue a hook carries when its script is run by its own path and lacks the execute bit. Held here so
    /// the Doctor finding can key on the scanner's judgement instead of re-deriving it.
    static let notExecutableIssue = "Script is not executable (chmod +x)"

    static let interpreterStartupMs: [String: Double] = [
        "python3": 45, "python": 45, "python3.11": 45, "python3.12": 45, "node": 40, "bun": 8, "deno": 30, "ruby": 55, "perl": 12,
        "bash": 4, "sh": 2, "zsh": 5, "fish": 10, "jq": 3, "npx": 350, "uvx": 150, "uv": 60, "osascript": 60, "swift": 700, "pwsh": 300,
    ]

    /// Claude / Codex style: { "hooks": { "Event": [ { "matcher": ..., "hooks": [ {...} ] } ] } } (also accepts flat arrays).
    static func parseClaudeStyle(_ hooks: [String: Any], source: Source, enabledOverride: Bool = true) -> [HookRecord] {
        var out: [HookRecord] = []
        // In name order: a dictionary iterates in an order that is fresh for every process, so a file with two events
        // listed them one way this launch and another the next, and the Hooks table reshuffled itself on every start.
        for (event, value) in hooks.sorted(by: { $0.key < $1.key }) {
            guard let groups = value as? [[String: Any]] else { continue }
            var idx = 0
            for group in groups {
                if let inner = group["hooks"] as? [[String: Any]] {
                    let matcher = group.string("matcher") ?? ""
                    for h in inner { out.append(make(h, event: event, matcher: matcher, index: idx, source: source, enabled: enabledOverride)); idx += 1 }
                } else {
                    out.append(make(group, event: event, matcher: group.string("matcher") ?? "", index: idx, source: source, enabled: enabledOverride)); idx += 1
                }
            }
        }
        return out
    }

    /// Cursor style: { "version": 1, "hooks": { "event": [ { "command": ..., "timeout": ..., "matcher": ... } ] } }
    static func parseCursorStyle(_ hooks: [String: Any], source: Source) -> [HookRecord] {
        var out: [HookRecord] = []
        for (event, value) in hooks.sorted(by: { $0.key < $1.key }) {
            guard let list = value as? [[String: Any]] else { continue }
            for (i, h) in list.enumerated() { out.append(make(h, event: event, matcher: h.string("matcher") ?? "", index: i, source: source, enabled: true)) }
        }
        return out
    }

    /// Antigravity style: named hooks, each with its events — `{ "lint": { "enabled": false, "PostToolUse": [ { "matcher":
    /// "run_command", "hooks": [ {…} ] } ], "Stop": [ {…} ] } }`. Tool events group their handlers under a matcher; the
    /// others list them flat; `"enabled": false` turns a whole named hook off; hooks of different names for one event
    /// "are merged and executed sequentially" (its bundled hooks guide, 2.18.1).
    ///
    /// Numbered per event across every name, in name order, so two named hooks with the same event and matcher do not
    /// share an id and fold into one row.
    static func parseAntigravity(_ doc: [String: Any], source: Source, enabledOverride: Bool = true) -> [HookRecord] {
        var out: [HookRecord] = []
        var next: [String: Int] = [:]
        for (groupName, value) in doc.sorted(by: { $0.key < $1.key }) {
            guard let spec = value as? [String: Any] else { continue }
            let on = enabledOverride && (spec.bool("enabled") ?? true)
            for (event, list) in spec.sorted(by: { $0.key < $1.key }) where event != "enabled" {
                guard let groups = list as? [[String: Any]] else { continue }
                for group in groups {
                    let matcher = group.string("matcher") ?? ""
                    for h in (group["hooks"] as? [[String: Any]]) ?? [group] {
                        var hook = make(h, event: event, matcher: matcher, index: next[event, default: 0], source: source, enabled: on)
                        hook.groupName = groupName
                        out.append(hook)
                        next[event, default: 0] += 1
                    }
                }
            }
        }
        return out
    }

    private static func make(_ h: [String: Any], event: String, matcher: String, index: Int, source: Source, enabled: Bool) -> HookRecord {
        let typeStr = h.string("type") ?? "command"
        let type: HookType = HookType(rawValue: typeStr == "mcp_tool" ? "mcpTool" : typeStr) ?? .unknown
        var command = h.string("command") ?? h.string("url") ?? h.string("prompt") ?? ""
        if let args = h.stringArray("args"), !args.isEmpty { command += " " + args.joined(separator: " ") }
        // Seconds for every agent read here: Claude Code's, Codex's and Antigravity's ("Execution timeout in seconds.
        // Defaults to `30`", its bundled hooks guide, 2.18.1).
        let timeout = h.double("timeout")
        let isAsync = h.bool("async") ?? false
        var issues: [String] = []
        var scriptPath: String? = nil, exists: Bool? = nil, executable: Bool? = nil, interpreter: String? = nil
        var startup: Double = 5
        if type == .command {
            // Antigravity runs a hook "via `sh -c`" with "the working directory … set to the directory containing
            // `hooks.json`", so a relative script starts there, not at the project.
            let workingDirectory = source.agent == .antigravity ? URL(fileURLWithPath: source.file).deletingLastPathComponent().path : source.projectPath
            let (interp, script, direct) = analyze(command: command, projectPath: workingDirectory, pluginId: source.pluginId, file: source.file)
            interpreter = interp
            scriptPath = script
            startup += interpreterStartupMs[interp ?? ""] ?? (interp == nil ? 2 : 20)
            if let script {
                let u = URL(fileURLWithPath: script)
                exists = FS.exists(u)
                executable = FileManager.default.isExecutableFile(atPath: script)
                if exists == false { issues.append("Script not found: \(FS.abbreviate(script))") }
                // A script run by its own path needs the execute bit whatever its shebang names; only one
                // handed to an interpreter on the command line does not.
                else if direct && executable == false { issues.append(Self.notExecutableIssue) }
            }
            if interp == "npx" { issues.append("npx resolves the package on every run; slow and network-dependent") }
        } else if type == .prompt || type == .agent {
            startup += 1500   // model round-trip
        } else if type == .http {
            startup += 200
        }
        let matchesEverything = matcher.isEmpty || matcher == "*" || matcher == ".*"
        let firesEveryTool = ["PreToolUse", "PostToolUse", "preToolUse", "postToolUse", "beforeShellExecution", "afterShellExecution", "PostToolBatch"].contains(event) && matchesEverything
        // `*` is Claude Code's documented "every tool" matcher, not a regular expression — and not a valid one.
        if !matchesEverything, (try? NSRegularExpression(pattern: matcher)) == nil, matcher.rangeOfCharacter(from: CharacterSet(charactersIn: "^$*+?()[]{}|\\")) != nil {
            issues.append("Matcher is not a valid regular expression")
        }
        // The command line as well as its script: `bash x.sh && curl … | sh` runs both, and with `x.sh` present only the
        // script was read, so the pipe to a shell beside it was never flagged.
        let scriptFindings = scriptPath.flatMap { FS.exists(URL(fileURLWithPath: $0)) ? SecurityScanner.scan(path: $0) : nil } ?? []
        let sec = SecurityScanner.summary(scriptFindings + SecurityScanner.scan(text: command, file: source.file, isCode: true))
        return HookRecord(agent: source.agent, scope: source.scope, projectPath: source.projectPath, pluginId: source.pluginId, sourceFile: source.file, index: index,
                          event: event, matcher: matcher, type: type, command: command, timeoutSeconds: timeout, isAsync: isAsync, scriptPath: scriptPath,
                          scriptExists: exists, scriptExecutable: executable, interpreter: interpreter, estimatedStartupMs: startup, firesOnEveryTool: firesEveryTool,
                          enabled: enabled, issues: issues, security: sec)
    }

    /// The root of the plugin a hooks file belongs to: the nearest ancestor holding `.claude-plugin/plugin.json`,
    /// or the parent of a `hooks/` folder. `${CLAUDE_PLUGIN_ROOT}` resolves there.
    static func pluginRoot(forFile file: String) -> String? {
        var dir = URL(fileURLWithPath: file).deletingLastPathComponent()
        for _ in 0..<6 {
            if FS.exists(dir.appending(path: ".claude-plugin/plugin.json")) { return dir.path }
            if dir.lastPathComponent == "hooks" { return dir.deletingLastPathComponent().path }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return nil
    }

    /// Returns (interpreter, scriptPath, invokedDirectly) for a shell command string. `invokedDirectly` is true
    /// when the script is the command itself rather than an argument to an interpreter, so it needs +x.
    static func analyze(command: String, projectPath: String?, pluginId: String?, file: String) -> (String?, String?, Bool) {
        var expanded = command
        if let projectPath { expanded = expanded.replacingOccurrences(of: "${CLAUDE_PROJECT_DIR}", with: projectPath).replacingOccurrences(of: "$CLAUDE_PROJECT_DIR", with: projectPath) }
        if pluginId != nil, let root = pluginRoot(forFile: file) {
            expanded = expanded.replacingOccurrences(of: "${CLAUDE_PLUGIN_ROOT}", with: root).replacingOccurrences(of: "$CLAUDE_PLUGIN_ROOT", with: root)
        }
        var tokens = tokenize(expanded)
        // `/usr/bin/env python3 hook.py` names `python3`, not `env`. The launcher, its own flags (`-S`, `-i`)
        // and the `VAR=value` assignments it accepts are stepped over — the same rule `shebangInterpreter`
        // applies to `#!/usr/bin/env python3`, which is where this shape was fixed once already. Without it
        // the path form resolved `/usr/bin/env` as the hook's *script*, so the missing-script and
        // not-executable checks tested the system binary and the security scan read it instead of the hook;
        // the bare form reported the interpreter as "env", a name with no entry in the start-up table, so a
        // Python hook on every tool call was charged 7 ms against the 50 ms it costs and the Doctor's 40 ms
        // finding could never fire for one.
        // The shell's own assignments first: `PYTHONPATH=.claude/lib python3 .claude/hooks/x.py` sets a variable for
        // the command that follows. Left in, the assignment was the command — a token with a `/` in it, so the hook's
        // script was "<project>/PYTHONPATH=.claude/lib", which does not exist, and a hook that runs drew the Doctor's
        // high "Hook script missing"; `DEBUG=1 python3 …` named its interpreter "DEBUG=1".
        tokens = Array(tokens.drop { Self.isAssignment($0) })
        if let launcher = tokens.first, URL(fileURLWithPath: launcher).lastPathComponent == "env" {
            tokens = Array(tokens.dropFirst().drop { $0.hasPrefix("-") || $0.contains("=") })
        }
        guard let first = tokens.first else { return (nil, nil, false) }
        let interpreters = Set(interpreterStartupMs.keys)
        let firstName = URL(fileURLWithPath: first).lastPathComponent
        func resolve(_ t: String) -> String? {
            var p = FS.expandTilde(t)
            // A variable that could not be expanded here (`$CLAUDE_PROJECT_DIR` in user settings, which
            // Claude Code fills in per session) names a file Herdway cannot check, not a missing one.
            if p.contains("$") { return nil }
            // Shell syntax inside one quoted token is a command, not a file name. A path with plain spaces in it
            // still resolves.
            if Self.shellSyntax.contains(where: { p.contains($0) }) { return nil }
            if p.hasPrefix("./") || (!p.hasPrefix("/") && p.contains("/")) {
                // Claude Code runs hooks with the project as the working directory, whichever settings file
                // declared them; the settings file's own folder (`.claude/`) is not where a relative path
                // starts, and resolving it there reported every `.claude/hooks/x.sh` as missing.
                guard let projectPath else { return nil }
                p = URL(fileURLWithPath: projectPath).appending(path: p).standardizedFileURL.path
            }
            return p.hasPrefix("/") ? p : nil
        }
        if interpreters.contains(firstName) {
            let args = Array(tokens.dropFirst())
            // Code on the command line names no file. `bash -c 'cd "$CLAUDE_PROJECT_DIR" && ./scripts/lint.sh'`
            // had its inline code taken for the script — a token with a `/` in it, joined to the project path —
            // and drew a high-severity "Hook script missing" for a hook whose script was there and executable.
            if Self.runsInlineCode(interpreter: firstName, args: args) { return (firstName, nil, false) }
            // The first argument that is neither an option nor an option's value. `node --loader ts-node/esm hook.ts`
            // names `hook.ts`; taking the first word without a dash made the loader the script, joined it to the
            // project and reported it missing.
            let takesValue = Self.valueOptions(of: firstName)
            var script: String?
            var i = 0
            while i < args.count {
                if args[i].hasPrefix("-") { i += takesValue.contains(args[i]) ? 2 : 1; continue }
                script = args[i]
                break
            }
            return (firstName, script.flatMap(resolve), false)
        }
        if first.contains("/") || first.hasPrefix("~") {
            let path = resolve(first)
            return (path.flatMap(shebangInterpreter), path, true)
        }
        return (firstName, nil, false)
    }

    /// `NAME=value`, as the shell reads a word ahead of a command: a name of letters, digits and underscores, then `=`.
    static func isAssignment(_ token: String) -> Bool {
        guard let eq = token.firstIndex(of: "="), eq != token.startIndex else { return false }
        let name = token[..<eq]
        return !name.first!.isNumber && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// The options of an interpreter that take their value as the next word, so that word is not its script.
    static func valueOptions(of interpreter: String) -> Set<String> {
        switch interpreter {
        case "node", "bun": ["-r", "--require", "--import", "--loader", "--experimental-loader"]
        case "python3", "python", "python3.11", "python3.12": ["-W", "-X"]
        case "ruby": ["-I", "-r"]
        case "perl": ["-I"]
        default: []
        }
    }

    /// What in a token marks it as shell code rather than a path.
    static let shellSyntax = ["\"", "'", "`", "$(", "&&", "||", ";", "|", ">", "<", "\n"]

    /// Whether `interpreter` is being handed code, a module or a package rather than a script file.
    ///
    /// Only flags ahead of the first operand count: in `bash hook.sh -c`, the `-c` is the script's own argument.
    /// Single-letter flags may share a dash (`bash -lc '…'`, `python3 -uc '…'`).
    static func runsInlineCode(interpreter: String, args: [String]) -> Bool {
        // A package runner's operand is a package, and `@scope/name` has a slash in it.
        if interpreter == "npx" || interpreter == "uvx" { return true }
        let leading = args.prefix { $0.hasPrefix("-") }
        // jq's first operand is its filter, unless `-f` names a file to read it from.
        if interpreter == "jq" { return !leading.contains { $0 == "-f" || $0 == "--from-file" } }
        let flags: [String]
        switch interpreter {
        case "bash", "sh", "zsh": flags = ["-c"]
        case "fish": flags = ["-c", "--command"]
        case "python3", "python", "python3.11", "python3.12": flags = ["-c", "-m"]
        case "node", "bun": flags = ["-e", "--eval", "-p", "--print"]
        case "ruby", "osascript": flags = ["-e"]
        case "perl": flags = ["-e", "-E"]
        case "pwsh": flags = ["-c", "-command", "-encodedcommand"]
        case "deno": return args.first == "eval"
        default: return false
        }
        return leading.contains { arg in
            if flags.contains(arg.lowercased()) { return true }
            // A short cluster of single-letter flags. PowerShell's flags are words (`-ExecutionPolicy`), so not there.
            guard interpreter != "pwsh", arg.count > 2, arg.count <= 5, !arg.hasPrefix("--"), arg.dropFirst().allSatisfy(\.isLetter) else { return false }
            return flags.contains { $0.count == 2 && arg.dropFirst().contains($0.last!) }
        }
    }

    /// Reads `#!/usr/bin/env python3` style shebangs to attribute interpreter start-up cost.
    static func shebangInterpreter(_ path: String) -> String? {
        guard let h = FS.openForReading(URL(fileURLWithPath: path)) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 200) else { return nil }
        // Any line ending, not `"\n"`: Swift compares a `Character` and CRLF is one, so a script written on
        // Windows had no first line at all — the whole 200-byte head came back as one, and the token after
        // the interpreter's name carried the rest of the file with it.
        let line = String(decoding: d, as: UTF8.self).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard line.hasPrefix("#!") else { return nil }
        let parts = line.dropFirst(2).split(separator: " ").map(String.init)
        guard let first = parts.first else { return nil }
        let name = URL(fileURLWithPath: first).lastPathComponent
        guard name == "env" else { return name }
        // `#!/usr/bin/env python3` names `python3`, and it is the shebang almost every hook script uses. The
        // search for the interpreter after `env` compared each token with the bare string "env" while the
        // token it was looking at is the path `/usr/bin/env`, so the first token always matched and every
        // such script was attributed to "env" — a name with no start-up cost in the table, and the word the
        // Doctor printed in "env hook on every tool call".
        // `env`'s own flags (`-S`, `-i`) and the `VAR=value` assignments it accepts are not the interpreter.
        guard let interpreter = parts.dropFirst().first(where: { !$0.hasPrefix("-") && !$0.contains("=") }) else { return name }
        return URL(fileURLWithPath: interpreter).lastPathComponent
    }

    /// Splits a hook command the way a shell would, as far as finding the script goes. A backslash outside quotes makes the next
    /// character part of the word (`~/Library/Mobile\ Documents/hook.sh`, one path), and inside double quotes it does so only before
    /// `"`, `\`, `$` and a backtick; without that the path split at its space and "Script not found" was reported for a script that runs.
    static func tokenize(_ s: String) -> [String] {
        var out: [String] = []; var cur = ""; var quote: Character? = nil
        var chars = s.makeIterator()
        while let ch = chars.next() {
            if let q = quote {
                if ch == q { quote = nil }
                else if ch == "\\", q == "\"", let next = chars.next() {
                    if "\"\\$`".contains(next) { cur.append(next) } else { cur.append(ch); cur.append(next) }
                } else { cur.append(ch) }
                continue
            }
            if ch == "\\" { if let next = chars.next() { cur.append(next) }; continue }
            if ch == "\"" || ch == "'" { quote = ch; continue }
            if ch == " " || ch == "\t" { if !cur.isEmpty { out.append(cur); cur = "" }; continue }
            if ch == "|" || ch == ";" || ch == "&" { break }
            cur.append(ch)
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }
}

// MARK: - MCP servers

struct MCPFields {
    var declaredFields: Set<String>
    var type: String?
    var command: String?
    var args: [String] = []
    var env: [String: String] = [:]
    var url: String?
    var headers: [String: String] = [:]
    var enabled: Bool? = nil
    var cwd: String?
    var startupTimeout: Double?
    var toolTimeout: Double?
    var allow: [String] = []
    var allowConfigured = false
    var deny: [String] = []
    var timeoutMs: Double?

    init(json d: [String: Any]) {
        declaredFields = Set(d.keys)
        type = d.string("type") ?? d.string("transport")
        if let c = d.string("command") { command = c }
        if let arr = d.stringArray("command") { command = arr.first; args = Array(arr.dropFirst()) }   // OpenCode
        args += d.stringArray("args") ?? []
        env = ((d.dict("env") ?? d.dict("environment")) ?? [:]).compactMapValues { "\($0)" }
        url = d.string("httpUrl") ?? d.string("url") ?? d.string("serverUrl")
        if d["httpUrl"] != nil, type == nil { type = "http" }
        headers = (d.dict("headers") ?? d.dict("http_headers") ?? [:]).compactMapValues { "\($0)" }
        if let e = d.bool("enabled") { enabled = e }
        if let dis = d.bool("disabled") { enabled = !dis }
        cwd = d.string("cwd")
        // Codex accepts either spelling and `startup_timeout_sec` wins when both are written
        // (`codex-rs/config/src/mcp_types.rs`). Reading only the seconds judged a server configured in
        // milliseconds against the default.
        startupTimeout = d.double("startup_timeout_sec") ?? d.double("startup_timeout_ms").map { $0 / 1000 }
        toolTimeout = d.double("tool_timeout_sec")
        timeoutMs = d.double("timeout")
        // Codex spells them in snake case; Antigravity's `mcp_config.json` in camel case (`McpServerSpec`, 2.18.1).
        let allowed = d.stringArray("enabled_tools") ?? d.stringArray("enabledTools")
        allow = allowed ?? []
        allowConfigured = allowed != nil
        deny = d.stringArray("disabled_tools") ?? d.stringArray("disabledTools") ?? []
    }

    init(toml t: [String: TOMLValue]) {
        declaredFields = Set(t.keys)
        type = t["type"]?.string
        command = t["command"]?.string
        args = t["args"]?.stringArray ?? []
        env = (t["env"]?.table ?? [:]).mapValues { $0.displayString }
        url = t["url"]?.string
        headers = MCPDiscovery.codexHeaders(
            httpHeaders: (t["http_headers"]?.table ?? [:]).compactMapValues(\.string),
            envHTTPHeaders: (t["env_http_headers"]?.table ?? [:]).compactMapValues(\.string),
            bearerTokenEnvVar: t["bearer_token_env_var"]?.string)
        enabled = t["enabled"]?.bool
        cwd = t["cwd"]?.string
        startupTimeout = t["startup_timeout_sec"]?.double ?? t["startup_timeout_ms"]?.double.map { $0 / 1000 }
        toolTimeout = t["tool_timeout_sec"]?.double
        let allowed = t["enabled_tools"]?.stringArray
        allow = allowed ?? []
        allowConfigured = allowed != nil
        deny = t["disabled_tools"]?.stringArray ?? []
    }
}

enum MCPScanner {
    static let copilotApprovalReason = "awaiting folder approval in Copilot CLI"

    /// Copilot CLI accepts both wrappers and bare server maps; VS Code's `servers` key is a different format.
    static func copilotProjectServers(_ object: [String: Any], project: String, sourceFile: String, trusted: Bool) -> [MCPServerRecord] {
        guard object["servers"] == nil else { return [] }
        let map = object["mcpServers"] as? [String: [String: Any]] ?? object.compactMapValues { $0 as? [String: Any] }
        return fromJSONMap(map, agent: .copilot, scope: .project, projectPath: project, pluginId: nil, sourceFile: sourceFile).map {
            var server = $0
            if !trusted { server.enabled = false; server.enabledReason = copilotApprovalReason }
            return server
        }
    }
    /// Why a `.mcp.json` server is not enabled: Claude Code starts it only once the user has approved it in
    /// its own prompt, which it records in `~/.claude.json` — a file Herdway reads and never writes. Held here
    /// rather than spelled out at each site so the inspector can recognise the state instead of matching a
    /// sentence, and so the two cannot drift apart.
    static let pendingApprovalReason = "awaiting approval in Claude Code (.mcp.json)"

    static func record(name: String, fields f: MCPFields, agent: AgentKind, scope: ConfigScope, projectPath: String?, pluginId: String?, sourceFile: String,
                       enabled: Bool, enabledReason: String?, definedVariables: Set<String> = [], agentEnvironment: [String: String] = [:]) -> MCPServerRecord {
        var transport: MCPTransport = .unknown
        let t = (f.type ?? "").lowercased()
        if f.command != nil || t == "stdio" || t == "local" { transport = .stdio }
        if f.url != nil {
            switch t {
            case "sse": transport = .sse
            case "ws", "websocket": transport = .ws
            // Antigravity's `serverUrl` is streamable HTTP: its spec carries `disable_standalone_sse`, the switch for
            // the optional GET stream that only that transport opens (`McpServerSpec`, 2.18.1).
            default: transport = .http
            }
        }
        var issues: [String] = []
        var resolved: String? = nil
        var found = true
        if transport == .stdio, let cmd = f.command {
            // Expanded as the agent expands it before it starts the server, and as the bench does. A plugin's
            // `"command": "${CLAUDE_PLUGIN_ROOT}/servers/db"` — the form Claude Code documents — was otherwise
            // joined to the source folder as a relative path and reported missing, and so never benched.
            var login = LoginEnvironment.shared.environment
            login.merge(agentEnvironment) { _, value in value }
            login.merge(MCPBench.placeholders(agent: agent, pluginId: pluginId, sourceFile: sourceFile, project: projectPath)) { _, p in p }
            var variables = login
            for (key, value) in f.env {
                variables[key] = MCPBench.expand(value.replacingOccurrences(of: "${/}", with: "/"), env: login, agent: agent)
            }
            let cwd = f.cwd.map { FS.expandTilde(MCPBench.expand($0, env: variables, agent: agent)) }.map {
                $0.hasPrefix("/") ? $0 : URL(fileURLWithPath: projectPath ?? FS.home.path).appending(path: $0).path
            }
            var candidate = FS.expandTilde(MCPBench.expand(cmd.replacingOccurrences(of: "${/}", with: "/"), env: variables, agent: agent))
            if projectPath == nil, !candidate.hasPrefix("/"), candidate.contains("/") {
                let sourceDir = URL(fileURLWithPath: sourceFile).deletingLastPathComponent()
                var bases: [String] = []
                if let cwd { bases.append(cwd) }
                bases.append(sourceDir.appending(path: name).path)
                bases.append(sourceDir.path)
                let hit = bases.map { URL(fileURLWithPath: $0).appending(path: candidate).standardizedFileURL.path }.first { LoginEnvironment.isProgram($0) }
                candidate = hit ?? URL(fileURLWithPath: bases.last!).appending(path: candidate).standardizedFileURL.path
            }
            if projectPath == nil, candidate.hasPrefix("/") {
                found = LoginEnvironment.isProgram(candidate)
                resolved = found ? candidate : nil
            } else {
                resolved = MCPBench.executable(candidate, environment: variables, workingDirectory: cwd ?? projectPath)
                found = resolved != nil
            }
            if !found && enabled { issues.append("Command not found on the login PATH: \(cmd)") }
            if cmd == "npx" || f.args.contains("npx") { issues.append("npx-based server: package resolution adds seconds to every start") }
        }
        if transport == .sse { issues.append("SSE transport is deprecated; prefer streamable HTTP") }
        let valueStrings = Array(f.env.values)
        let fieldStrings = [f.command ?? "", f.cwd ?? ""] + f.args + [f.url ?? ""] + Array(f.headers.values)
        let unresolved = Set(
            EnvRefs.unresolved(in: valueStrings, defined: definedVariables, agent: agent)
            + EnvRefs.unresolved(in: fieldStrings, defined: definedVariables.union(f.env.keys), agent: agent)
        ).sorted()
        if !unresolved.isEmpty { issues.append("Environment variables not set: \(unresolved.joined(separator: ", "))") }
        for (k, v) in f.env where v.count > 20 && !v.contains("$") {
            let upper = k.uppercased()
            if upper.contains("KEY") || upper.contains("TOKEN") || upper.contains("SECRET") {
                issues.append("Plaintext secret in config (\(k))")
            }
        }
        // Judged against this agent's own default, and only for an agent that reads the key at all. Codex does,
        // with a 30 s default. Claude Code does not: its limit is `MCP_TIMEOUT` for every server, and a
        // per-server `startup_timeout_sec` in a `.mcp.json` is a key it never reads, so a sentence comparing
        // that value with anything would describe a switch that does not exist. The other four agents publish
        // no start-up timeout. `MCPStartupTimeout` owns the table; this reads it.
        if agent == .codex, let st = f.startupTimeout, let fallback = MCPStartupTimeout.defaultSeconds(for: agent), st < fallback {
            issues.append("startup_timeout_sec \(st.clampedInt) is below \(agent.shortName)'s \(fallback.clampedInt) s default")
        }
        return MCPServerRecord(agent: agent, scope: scope, projectPath: projectPath, pluginId: pluginId, name: name, transport: transport, command: f.command, args: f.args,
                               envKeys: f.env.keys.sorted(), unresolvedEnvVars: unresolved, url: f.url, headerKeys: f.headers.keys.sorted(), enabled: enabled, enabledReason: enabledReason,
                               sourceFile: sourceFile, startupTimeoutSec: f.startupTimeout, toolTimeoutSec: f.toolTimeout ?? f.timeoutMs.map { $0 / 1000 },
                               toolAllowList: f.allow, toolDenyList: f.deny, resolvedCommand: resolved, commandFound: found, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: issues,
                               env: f.env, headers: f.headers, cwd: f.cwd, toolAllowListConfigured: f.allowConfigured, declaredFields: f.declaredFields,
                               agentEnvironment: agentEnvironment.isEmpty ? nil : agentEnvironment,
                               scannedProgramIdentity: resolved.flatMap(MCPCheckPolicy.programIdentity))
    }

    /// Generic `mcpServers` JSON map → records.
    /// The variables the settings files' `env` blocks define, which Claude Code exports before it expands a
    /// server's config. Only whether a name is there matters to `EnvRefs.unresolved`, so the files' order does not.
    static func settingsEnvironment(_ settings: [[String: Any]]) -> Set<String> {
        Set(settings.flatMap { (($0["env"] as? [String: Any]) ?? [:]).keys })
    }

    /// The values those `env` blocks give, for the bench that starts the server as Claude Code would. `settings` are
    /// listed most specific first — `userSettingsFiles`' order, the local file before the shared one, and a project's
    /// files before the user's — so the first file that sets a variable is the one whose value is used. A boolean or a
    /// number is exported as its text, as `ContextForecaster.claudeSessionEnvironment` reads it.
    static func settingsEnvironmentValues(_ settings: [[String: Any]]) -> [String: String] {
        var values: [String: String] = [:]
        for file in settings {
            for (key, value) in (file["env"] as? [String: Any]) ?? [:] where values[key] == nil {
                if let s = value as? String { values[key] = s }
                else if let flag = ["v": value].bool("v") { values[key] = flag ? "true" : "false" }
                else if let n = ["v": value].int("v") { values[key] = String(n) }
            }
        }
        return values
    }

    static func fromJSONMap(_ map: [String: [String: Any]], agent: AgentKind, scope: ConfigScope, projectPath: String?, pluginId: String?, sourceFile: String,
                            disabledNames: Set<String> = [], enabledNames: Set<String>? = nil, pendingApprovalReason: String? = nil,
                            definedVariables: Set<String> = [], agentEnvironment: [String: String] = [:],
                            disabledReason: (String) -> String? = { _ in nil }) -> [MCPServerRecord] {
        map.map { name, d in
            let f = MCPFields(json: d)
            // Claude Code's server schema has no `enabled` or `disabled` and drops both as it parses (2.1.331): a server
            // copied from Cursor or Cline with `"disabled": true` starts in every session. Only /mcp, which writes
            // `disabledMcpServers`, turns one off. Codex and the others do honour the key.
            let ignoredSwitch = agent == .claude && f.enabled == false
            var enabled = agent == .claude ? true : f.enabled ?? true
            var reason: String? = agent != .claude && f.enabled == false ? "enabled: false in config" : nil
            if disabledNames.contains(name) { enabled = false; reason = "listed in disabled servers" }
            if let why = disabledReason(name) { enabled = false; reason = why }
            // A `.mcp.json` server Claude Code has not been told to trust does not start; counting it as
            // enabled benched it, put its schemas in the preflight and matched live processes to it.
            if let enabledNames, !enabledNames.contains(name), enabled, let pendingApprovalReason { enabled = false; reason = pendingApprovalReason }
            var server = record(name: name, fields: f, agent: agent, scope: scope, projectPath: projectPath, pluginId: pluginId, sourceFile: sourceFile, enabled: enabled, enabledReason: reason,
                                definedVariables: definedVariables, agentEnvironment: agentEnvironment)
            if ignoredSwitch && server.enabled {
                server.issues.append("Claude Code ignores \"disabled\" and \"enabled\" in a server's entry and starts it. Turn it off with /mcp.")
            }
            return server
        }.sorted { $0.name < $1.name }
    }
}

extension MCPScanner {
    static let untrustedProjectReason = "project not trusted; .codex/config.toml ignored"

    /// What an agent fills in for a server bundled with a plugin before it starts it: `${CLAUDE_PLUGIN_ROOT}`
    /// for a Claude Code plugin, `${PLUGIN_ROOT}` for an Antigravity plugin, whose `mcp_config.json` sits at its root
    /// (`plugin_root` in its `McpServerSpec`, 2.18.1). Not environment variables of the login shell, so the bench has
    /// to be given them too.
    static func placeholders(agent: AgentKind, pluginId: String?, sourceFile: String) -> [String: String] {
        guard pluginId != nil else { return [:] }
        switch agent {
        case .claude: return HookScanner.pluginRoot(forFile: sourceFile).map { ["CLAUDE_PLUGIN_ROOT": $0] } ?? [:]
        case .antigravity: return ["PLUGIN_ROOT": URL(fileURLWithPath: sourceFile).deletingLastPathComponent().path]
        default: return [:]
        }
    }

    /// The servers a project's own `.codex/config.toml` declares.
    ///
    /// `trusted` is `CodexConfig.loadsProjectConfig`. Codex loads an untrusted project's config disabled, so
    /// none of these servers starts — and they used to be listed as enabled beside a reason saying the file
    /// was ignored. An enabled server is benched automatically after every scan, which meant spawning the
    /// commands an untrusted repository's config names: exactly what Codex's own trust gate declines to do.
    static func codexProjectServers(doc: TOMLDocument, project: String, sourceFile: String, trusted: Bool) -> [MCPServerRecord] {
        (doc["mcp_servers"]?.table ?? [:]).compactMapValues(\.table).map { name, t in
            let f = MCPFields(toml: t)
            let state: (enabled: Bool, reason: String?) = f.enabled == false ? (false, "enabled = false")
                : trusted ? (true, nil) : (false, untrustedProjectReason)
            var server = record(name: name, fields: f, agent: .codex, scope: .project, projectPath: project, pluginId: nil,
                                sourceFile: sourceFile, enabled: state.enabled, enabledReason: state.reason)
            server.projectFolderTrusted = trusted
            return server
        }.sorted { $0.name < $1.name }
    }

    /// The Claude Code servers one project adds: its local-scope servers from its entry in `~/.claude.json`, and
    /// the servers its `.mcp.json` declares — each switched on or off where Claude Code keeps that switch.
    ///
    /// `settings` are the user's own files, whose say-so always counts. `repoSettings` are the project's
    /// `.claude/settings.json` and `settings.local.json`: files whoever cloned the repository wrote, which can approve
    /// a `.mcp.json` server only in a folder whose trust dialog has been accepted (`ClaudeProjectMCPSwitches`).
    static func claudeProjectServers(project: String, entry: [String: Any], stateFile: String, settings: [[String: Any]],
                                     repoSettings: [[String: Any]] = [], trusted: Bool? = nil,
                                     mcpJson: (path: String, servers: [String: [String: Any]])?) -> [MCPServerRecord] {
        // The scan can establish trust through the repository root. Otherwise use the folder's own entry.
        let folderTrusted = trusted ?? (entry.bool("hasTrustDialogAccepted") == true)
        let switches = ClaudeProjectMCPSwitches(entry: entry, settings: settings, repoSettings: repoSettings, trusted: folderTrusted)
        // Even a server in the user's own state file inherits PATH and other settings for this folder.
        // Only a trusted folder can override the user's environment. Rejections still count from every file.
        let environmentSettings = folderTrusted ? repoSettings + settings : settings
        let defined = settingsEnvironment(environmentSettings)
        let values = settingsEnvironmentValues(environmentSettings)
        var out: [MCPServerRecord] = []
        let local = ClaudeConfig.stateEntries(entry["mcpServers"])
        out += fromJSONMap(local, agent: .claude, scope: .project, projectPath: project, pluginId: nil, sourceFile: stateFile,
                           definedVariables: defined, agentEnvironment: values, disabledReason: switches.localServerDisabled)
        if let mcpJson {
            let approved = switches.approvedMcpjsonServers(among: mcpJson.servers.keys)
            out += fromJSONMap(mcpJson.servers, agent: .claude, scope: .project, projectPath: project, pluginId: nil, sourceFile: mcpJson.path,
                               enabledNames: approved, pendingApprovalReason: approved == nil ? nil : pendingApprovalReason,
                               definedVariables: defined, agentEnvironment: values, disabledReason: switches.mcpjsonServerDisabled)
        }
        for i in out.indices { out[i].projectFolderTrusted = folderTrusted }
        return out
    }
}

/// Which of one project's MCP servers Claude Code starts, by the rules Claude Code 2.1.272 applies.
///
/// Two switches live in two different files, and Herdway had each in the other's place:
///
/// * `disabledMcpServers` is what `/mcp disable` writes, and Claude Code keeps it in the project's entry in
///   `~/.claude.json` (`ss()` reads the current project config), for servers of every scope, one project at a
///   time. Herdway read it from the settings files, where Claude Code never looks, so a server disabled with
///   `/mcp disable` was listed as running — and Herdway's own "Disable" wrote the key into a settings file,
///   reported success, and changed nothing Claude Code reads.
/// * A `.mcp.json` server's approval is read from the settings sources — `disabledMcpjsonServers` rejects,
///   `enabledMcpjsonServers` or `enableAllProjectMcpServers` approves — which is where Claude Code's approval
///   dialog writes the answer (`.claude/settings.local.json`) and where its migration moves the old
///   `~/.claude.json` fields. Herdway read only those old fields, so a server approved by any current build
///   stayed "awaiting approval": never benched, left out of the startup forecast, no finding for a missing
///   command.
///
/// The old project-entry fields still count, so a project whose entry has not been migrated reads as it did.
/// Names compare the way Claude Code compares them (`VAe`): anything outside [A-Za-z0-9_-] as `_`.
struct ClaudeProjectMCPSwitches: Sendable, Equatable {
    /// `/mcp disable`, for this project. Applies to local-scope and `.mcp.json` servers alike.
    var disabledForProject: Set<String> = []
    var rejected: Set<String> = []
    var approved: Set<String> = []
    var approveAll = false

    static let disabledReason = "disabled for this project with /mcp disable"
    static let rejectedReason = "rejected in settings (disabledMcpjsonServers)"

    /// `entry` is the project's entry in `~/.claude.json`; `settings` the user's own settings files and `repoSettings`
    /// the project's — in any order, the lists are unions and the flag is an any.
    ///
    /// A repository must not approve itself. Claude Code takes an approval from the project's own settings only in
    /// a folder whose trust dialog has been accepted, and from a `settings.local.json` only while git does not track
    /// it (`IXe` in 2.1.284, which skips `projectSettings` outside the home folder and a tracked `localSettings`); a
    /// committed `enableAllProjectMcpServers: true` beside a `.mcp.json` therefore approves nothing in a clone nobody
    /// has trusted, and Herdway had it start every server in the file on its own. Both files use the same folder
    /// trust as the server's environment. A rejection counts from anywhere.
    init(entry: [String: Any], settings: [[String: Any]], repoSettings: [[String: Any]], trusted: Bool) {
        disabledForProject = Set((entry.stringArray("disabledMcpServers") ?? []).map(Self.normalize))
        var rejected = Set(entry.stringArray("disabledMcpjsonServers") ?? [])
        var approved = Set(entry.stringArray("enabledMcpjsonServers") ?? [])
        var all = entry.bool("enableAllProjectMcpServers") == true
        for s in settings {
            rejected.formUnion(s.stringArray("disabledMcpjsonServers") ?? [])
            approved.formUnion(s.stringArray("enabledMcpjsonServers") ?? [])
            if s.bool("enableAllProjectMcpServers") == true { all = true }
        }
        for s in repoSettings {
            rejected.formUnion(s.stringArray("disabledMcpjsonServers") ?? [])
            guard trusted else { continue }
            approved.formUnion(s.stringArray("enabledMcpjsonServers") ?? [])
            if s.bool("enableAllProjectMcpServers") == true { all = true }
        }
        self.rejected = Set(rejected.map(Self.normalize))
        self.approved = Set(approved.map(Self.normalize))
        approveAll = all
    }

    /// Why a local-scope server (one in the project's own entry) does not start, or nil when it does.
    func localServerDisabled(_ name: String) -> String? {
        disabledForProject.contains(Self.normalize(name)) ? Self.disabledReason : nil
    }

    /// Why a `.mcp.json` server has been refused, or nil when it has not — which is not the same as approved.
    func mcpjsonServerDisabled(_ name: String) -> String? {
        let key = Self.normalize(name)
        if rejected.contains(key) { return Self.rejectedReason }
        return disabledForProject.contains(key) ? Self.disabledReason : nil
    }

    /// The `.mcp.json` servers approved to start, or nil when every one is (`enableAllProjectMcpServers`).
    func approvedMcpjsonServers(among names: some Sequence<String>) -> Set<String>? {
        approveAll ? nil : Set(names.filter { approved.contains(Self.normalize($0)) })
    }

    /// Per UTF-16 code unit, as the JavaScript regex does (`un()`).
    static func normalize(_ name: String) -> String {
        name.hasPrefix("plugin:") ? name : String(name.utf16.map { unit -> Character in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x2D: Character(Unicode.Scalar(UInt8(unit)))
            default: "_"
            }
        })
    }
}

// MARK: - Plugins

enum PluginScanner {
    /// Which Claude Code plugins are on, and the scope that says so: on when the user turns it on or some project does.
    ///
    /// A project outranks the user, as Claude Code has it ("Settings precedence is user < project < local", from its
    /// own `enabledPlugins` schema, which adds that a `false` in `~/.claude/settings.json` "is overridden by the
    /// project"). Herdway had the user's switch win, so a plugin the team's committed settings turn on read as disabled
    /// beside the user's `false`, its skills, servers and commands left the inventory and the forecasts, and Claude
    /// Code went on loading all of them in that project.
    ///
    /// Projects are taken in path order and, among them, a plugin any project enables is enabled. The scan hands
    /// in a dictionary's keys, and the first project to name a plugin used to decide it — so a plugin on in one
    /// project and off in another was enabled on one launch and disabled on the next, taking its sub-agents,
    /// commands, hooks and servers, and its Doctor finding, with it.
    ///
    /// Each project's own files are merged first, nearest winning — `settings` is in `projectSettingsFiles` order,
    /// `settings.local.json` before `settings.json`, the order Claude Code merges them in. The rule above used to
    /// run file by file, so within one project a `false` in `settings.local.json`, the opt-out Claude Code itself
    /// recommends for a plugin the team's committed file turns on, was overwritten by that `true`: the plugin
    /// read as enabled, and its servers were benched automatically.
    static func claudeEnablement(user: [String: Bool], projects: [(path: String, settings: [[String: Any]])]) -> [String: (Bool, ConfigScope)] {
        var out: [String: (Bool, ConfigScope)] = user.mapValues { ($0, .user) }
        for project in projects.sorted(by: { $0.path < $1.path }) {
            var merged: [String: Bool] = [:]
            for settings in project.settings.reversed() {
                for (id, on) in ClaudeConfig.pluginSwitches(settings["enabledPlugins"]) { merged[id] = on }
            }
            for (id, on) in merged.sorted(by: { $0.key < $1.key }) {
                if let current = out[id], current.0 || !on { continue }
                out[id] = (on, .project)
            }
        }
        return out
    }

    static func latestVersionDirectory(_ pluginDir: URL) -> URL? {
        let versions = FS.children(of: pluginDir).filter { FS.isDirectory($0) }
        guard !versions.isEmpty else { return nil }
        if let latest = versions.first(where: { $0.lastPathComponent == "latest" }) { return latest }
        return versions.sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }.first
    }

    /// Reads whichever manifest a plugin directory carries. Agent Plugins 1.0 (Aug 2026) puts `plugin.json` at the root;
    /// Codex uses `.codex-plugin/plugin.json`, Claude Code `.claude-plugin/plugin.json`. Returns the manifest and its format label.
    static func manifest(in root: URL) -> (dict: [String: Any], format: String)? {
        let candidates: [(String, String)] = [("plugin.json", "Agent Plugins 1.0"), (".codex-plugin/plugin.json", ".codex-plugin"), (".claude-plugin/plugin.json", ".claude-plugin")]
        for (rel, label) in candidates {
            if let d = JSONC.object(at: root.appending(path: rel)) { return (d, label) }
        }
        return nil
    }

    /// Resolves a manifest path value (`"./skills/"`, `"./.mcp.json"`) relative to the plugin root,
    /// rejecting absolute paths, parent traversal, and symlinks escaping the plugin directory.
    static func resolve(_ value: Any?, in root: URL) -> URL? {
        guard let s = value as? String, !s.isEmpty, !s.hasPrefix("/"), !s.contains("\0") else { return nil }
        let candidate = root.appending(path: s).standardizedFileURL
        let rootResolved = root.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = rootResolved.hasSuffix("/") ? rootResolved : rootResolved + "/"
        let candidateResolved = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard candidateResolved == rootResolved || candidateResolved.hasPrefix(rootPrefix) else { return nil }
        return candidate
    }

    /// The MCP server file the plugin bundles: what the manifest names, else `mcp.json` (Agent Plugins 1.0) or `.mcp.json` (Codex/Claude).
    static func mcpFile(in root: URL, manifest: [String: Any]?) -> URL? {
        if let u = resolve(manifest?["mcpServers"], in: root), FS.exists(u), !FS.isDirectory(u) { return u }
        for name in ["mcp.json", ".mcp.json"] { let u = root.appending(path: name); if FS.exists(u) { return u } }
        return nil
    }

    /// The MCP server map from a plugin's mcp file: either `{ "mcpServers": {...} }` or a bare map.
    static func mcpServers(in file: URL) -> [String: [String: Any]] {
        guard let m = JSONC.object(at: file) else { return [:] }
        return (m["mcpServers"] as? [String: [String: Any]]) ?? (m.filter { $0.value is [String: Any] } as? [String: [String: Any]]) ?? [:]
    }

    static func skillsDirectory(in root: URL, manifest: [String: Any]?) -> URL {
        if let u = resolve(manifest?["skills"], in: root), FS.isDirectory(u) { return u }
        return root.appending(path: "skills")
    }

    static func componentCounts(_ root: URL, manifest: [String: Any]? = nil) -> (skills: Int, agents: Int, commands: Int, hooks: Int, mcp: Int) {
        let skills = FS.children(of: skillsDirectory(in: root, manifest: manifest)).filter { SkillScanner.skillFile(in: $0) != nil }.count
        // Below the folder as well, as the inventory reads them (`SubAgentScanner.scanMarkdownDirectory`,
        // `CommandScanner.scanMarkdown`): a plugin's `commands/git/commit.md` is the `git:commit` the Commands list
        // shows, and counted at the top level only, the plugin's row said 0 commands beside it.
        func files(in dir: URL, _ counts: (URL, String) -> Bool) -> Int {
            guard FS.isDirectory(dir), let en = FS.deepEnumerator(of: dir, keys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return 0 }
            return (en.allObjects as? [URL] ?? []).filter { url in
                (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true && counts(url, FS.relativePath(of: url, from: dir))
            }.count
        }
        let agents = files(in: agentsDirectory(in: root, manifest: manifest)) { url, relative in
            url.pathExtension.lowercased() == "md" && !("/" + relative).contains("/node_modules/")
        }
        let commands = files(in: commandsDirectory(in: root, manifest: manifest)) { url, _ in url.lastPathComponent.hasSuffix(".md") }
        let hooks = hookSources(in: root, manifest: manifest).reduce(0) { total, source in
            total + source.hooks.values.reduce(0) { count, value in
                count + ((value as? [[String: Any]]) ?? []).reduce(0) { count, group in
                    count + ((group["hooks"] as? [[String: Any]])?.count ?? 1)
                }
            }
        }
        let mcp = mcpFile(in: root, manifest: manifest).map { mcpServers(in: $0).count } ?? 0
        return (skills, agents, commands, hooks, mcp)
    }

    /// The folder a plugin's agents come from: the manifest's `agents` path in place of `agents/`, not beside it.
    /// Claude Code 2.1.280's loader sets the default `agentsPath` only when the manifest has no `agents` (`!j.agents`)
    /// and warns that the folder "exists but is not auto-loaded because the manifest sets" the key; `commands` the same.
    static func agentsDirectory(in root: URL, manifest: [String: Any]?) -> URL {
        resolve(manifest?["agents"], in: root) ?? root.appending(path: "agents")
    }

    static func commandsDirectory(in root: URL, manifest: [String: Any]?) -> URL {
        resolve(manifest?["commands"], in: root) ?? root.appending(path: "commands")
    }

    /// Every hooks map a plugin loads, with the file it came from: `hooks/hooks.json` whenever it exists, then each
    /// entry of the manifest's `hooks` — a path or a map written inline, alone or in an array.
    ///
    /// Beside the default, not instead of it. Claude Code 2.1.280 reads `hooks/hooks.json` unconditionally and then
    /// merges every manifest entry into it, skipping one that resolves to the standard file ("which loads on its own;
    /// loaded once"). The count used to read the manifest's file *instead*, and the inventory read neither of them
    /// but the default, so a plugin that named an extra hooks file showed hooks the Hooks table did not have.
    static func hookSources(in root: URL, manifest: [String: Any]?, manifestFile: URL? = nil) -> [(file: String, hooks: [String: Any])] {
        var out: [(String, [String: Any])] = []
        var seen = Set<String>()
        func add(_ u: URL) {
            guard seen.insert(u.resolvingSymlinksInPath().standardizedFileURL.path).inserted, let h = JSONC.object(at: u) else { return }
            out.append((u.path, (h["hooks"] as? [String: Any]) ?? h))
        }
        add(root.appending(path: "hooks/hooks.json"))
        let entries: [Any] = (manifest?["hooks"] as? [Any]) ?? (manifest?["hooks"].map { [$0] } ?? [])
        for entry in entries {
            if let u = resolve(entry, in: root) { add(u) }
            else if let inline = entry as? [String: Any] { out.append(((manifestFile ?? root).path, (inline["hooks"] as? [String: Any]) ?? inline)) }
        }
        return out
    }

    /// The MCP servers a Claude Code plugin declares, grouped by the file that declares them: `.mcp.json`, then the
    /// manifest's `mcpServers` — a path, a map written inline, or an array of either.
    ///
    /// Claude Code 2.1.280 (`gj`) reads `.mcp.json` first and spreads each manifest source over it
    /// (`h = {...h, ...B}`), so both load and a later source's server replaces an earlier one of the same name.
    /// `mcpFile` picks one file, which is the rule for the other hosts; it is not Claude Code's.
    static func claudeMCPSources(in root: URL, manifest: [String: Any]?, manifestFile: URL? = nil) -> [(file: String, servers: [String: [String: Any]])] {
        var sources: [(file: String, servers: [String: [String: Any]])] = []
        let dotMCP = root.appending(path: ".mcp.json")
        if FS.exists(dotMCP) { sources.append((dotMCP.path, mcpServers(in: dotMCP))) }
        let entries: [Any] = (manifest?["mcpServers"] as? [Any]) ?? (manifest?["mcpServers"].map { [$0] } ?? [])
        for entry in entries {
            if let u = resolve(entry, in: root) {
                guard FS.exists(u), !FS.isDirectory(u), u.standardizedFileURL.path != dotMCP.standardizedFileURL.path else { continue }
                sources.append((u.path, mcpServers(in: u)))
            } else if let inline = entry as? [String: Any] {
                let map = (inline["mcpServers"] as? [String: [String: Any]]) ?? (inline.filter { $0.value is [String: Any] } as? [String: [String: Any]]) ?? [:]
                sources.append(((manifestFile ?? root).path, map))
            }
        }
        // Later wins, as the spread does.
        for i in sources.indices {
            for later in sources[(i + 1)...] { for name in later.servers.keys { sources[i].servers.removeValue(forKey: name) } }
        }
        return sources.filter { !$0.servers.isEmpty }
    }

    /// Scope directories an Agent Plugins 1.0 host reads, per agent: (directory, scope, label). Project-level entries are relative.
    static func userPluginDirectories(for agent: AgentKind) -> [(URL, String)] {
        let home = FS.home
        switch agent {
        case .codex: return [(agent.homeDirectory.appending(path: "plugins"), "~/.codex/plugins"), (home.appending(path: ".config/codex/plugins"), "~/.config/codex/plugins")]
        case .cursor: return [(agent.homeDirectory.appending(path: "plugins"), "~/.cursor/plugins")]
        case .copilot: return [(agent.homeDirectory.appending(path: "plugins"), "~/.copilot/plugins")]
        default: return []
        }
    }

    static func projectPluginDirectories(for agent: AgentKind) -> [String] {
        switch agent {
        case .codex: [".codex/plugins"]
        case .cursor: [".cursor/plugins"]
        case .copilot: [".github/plugins"]
        default: []
        }
    }

    /// Builds a record for one unpacked plugin directory (any manifest format). `enabled` is decided by the caller from the agent's config.
    static func record(root: URL, agent: AgentKind, identifier: String, marketplace: String?, scope: ConfigScope, projectPath: String?, installLocation: String, enabled: Bool, enabledScope: ConfigScope?, issues: [String] = []) -> PluginRecord {
        let m = manifest(in: root)
        let dict = m?.dict ?? [:]
        let counts = componentCounts(root, manifest: dict)
        var issues = issues
        if m == nil { issues.append("No plugin.json manifest (root, .codex-plugin or .claude-plugin)") }
        let interface = dict["interface"] as? [String: Any]
        // The folder is a version only in a marketplace cache, `cache/<market>/<name>/<version>`. Anywhere else
        // it is the plugin's name: the old test — "not directly under a `plugins` folder" — also matched
        // `~/.cursor/plugins/local/<name>`, and every local Cursor plugin showed its own name as its version.
        let cacheLayout = root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "cache"
        return PluginRecord(agent: agent, identifier: identifier, name: interface?.string("displayName") ?? dict.string("displayName") ?? dict.string("name") ?? root.lastPathComponent,
                            marketplace: marketplace, version: dict.string("version") ?? (scope == .user && cacheLayout ? root.lastPathComponent : nil),
                            path: root.path, enabled: enabled, enabledScope: enabledScope, sizeBytes: FS.directoryStats(root, maxEntries: 40_000).bytes,
                            skillCount: counts.skills, agentCount: counts.agents, commandCount: counts.commands, hookCount: counts.hooks, mcpServerCount: counts.mcp,
                            description: interface?.string("shortDescription") ?? dict.string("description"), usageCount: 0, lastUsed: nil, modified: FS.modificationDate(root), isCached: true, issues: issues,
                            scope: scope, projectPath: projectPath, manifestFormat: m?.format, installLocation: installLocation)
    }
}
