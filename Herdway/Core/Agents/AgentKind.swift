import Foundation

/// The coding agents Herdway understands. Raw values are stable identifiers used in caches.
enum AgentKind: String, CaseIterable, Codable, Sendable, Identifiable, Hashable {
    case claude, codex, cursor, antigravity, opencode, copilot

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        case .copilot: "Copilot CLI"
        }
    }

    var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        case .copilot: "Copilot"
        }
    }

    /// Two-letter label that stays unique across agents.
    var compactLabel: String {
        switch self {
        case .claude: "Cl"
        case .codex: "Cx"
        case .cursor: "Cu"
        case .antigravity: "Ag"
        case .opencode: "Oc"
        case .copilot: "Cp"
        }
    }

    /// Executable name on PATH.
    var cliName: String {
        switch self {
        case .claude: "claude"
        case .codex: "codex"
        case .cursor: "cursor-agent"
        case .antigravity: "agy"
        case .opencode: "opencode"
        case .copilot: "copilot"
        }
    }

    var symbol: String {
        switch self {
        case .claude: "asterisk.circle"
        case .codex: "chevron.left.forwardslash.chevron.right"
        case .cursor: "cursorarrow.rays"
        case .antigravity: "arrow.up.circle"
        case .opencode: "terminal"
        case .copilot: "airplane"
        }
    }

    /// Environment variable that relocates the agent's home directory.
    var homeOverrideVariable: String? {
        switch self {
        case .claude: "CLAUDE_CONFIG_DIR"
        case .codex: "CODEX_HOME"
        case .copilot: "COPILOT_HOME"
        case .cursor, .antigravity, .opencode: nil
        }
    }

    /// The user-level configuration directory.
    ///
    /// Antigravity's is `~/.gemini/config`, the "global customization root" its own guide names (the
    /// `agy-customizations` skill bundled with Antigravity 2.18.1): `mcp_config.json`, `hooks.json`, `skills/`,
    /// `plugins/`, `config.json` and the `projects/` registry. Its conversations live beside it, one folder per
    /// product — see `dataDirectories`. `~/.gemini` itself is Gemini CLI's folder, which Herdway no longer reads.
    var homeDirectory: URL {
        if let v = homeOverrideVariable, let p = LoginEnvironment.shared.value(for: v), !p.isEmpty {
            return URL(fileURLWithPath: FS.expandTilde(p))
        }
        let home = FS.home
        switch self {
        case .claude: return home.appending(path: ".claude")
        case .codex: return home.appending(path: ".codex")
        case .cursor: return home.appending(path: ".cursor")
        case .antigravity: return home.appending(path: ".gemini/config")
        case .opencode: return home.appending(path: ".config/opencode")
        case .copilot: return home.appending(path: ".copilot")
        }
    }

    /// Whether Herdway reads this agent's local sessions. Cursor desktop conversations are read from its SQLite
    /// app storage; reading history does not imply that the agent records token usage or a local quota reading.
    var sessionsReadable: Bool { true }

    /// QuotaReader currently reads only these agents' local quota records. Installation alone does not
    /// guarantee a reading: the agent, account and session must actually have written one.
    var cachesQuotaLocally: Bool { self == .claude || self == .codex }

    /// The provider's own account page, separate from the cached local reading Herdway shows.
    var providerStatusURL: URL? {
        switch self {
        case .claude: URL(string: "https://status.claude.com")
        case .codex: URL(string: "https://status.openai.com")
        case .antigravity: URL(string: "https://status.cloud.google.com")
        case .cursor: URL(string: "https://status.cursor.com")
        case .copilot: URL(string: "https://www.githubstatus.com")
        case .opencode: nil
        }
    }

    var quotaUsageURL: URL? {
        switch self {
        case .claude: URL(string: "https://claude.ai/settings/usage")
        case .codex: URL(string: "https://chatgpt.com/codex/settings/usage")
        case .antigravity: URL(string: "https://antigravity.google/docs/cli/commands/usage")
        default: nil
        }
    }

    var quotaUsageLinkTitle: String {
        self == .antigravity ? "Antigravity usage guide" : "Open \(shortName) usage"
    }

    /// The agents whose configuration folder exists on this Mac, in the order the app lists agents.
    ///
    /// One `stat` each, so the welcome can say what Herdway found before the scan that finds it properly has run.
    /// A folder is the evidence an agent has been used here; a binary on the PATH is only evidence it was
    /// installed, which is what the Agents section reports instead.
    /// Antigravity counts by its data folders too: a copy from before 2.0 kept everything in
    /// `~/.gemini/antigravity` and has no `~/.gemini/config`. Cursor desktop can keep its conversation history
    /// without having created `~/.cursor`, so its app storage counts as local state as well.
    static var withFolders: [AgentKind] {
        allCases.filter { FS.isDirectory($0.homeDirectory) || (($0 == .antigravity || $0 == .cursor) && $0.dataDirectories.contains { FS.isDirectory($0) }) }
    }

    /// Where the agent stores data that is not configuration (session databases, logs).
    ///
    /// Antigravity keeps one folder per product, each named by the `--app_data_dir` its language server is started
    /// with: `antigravity` (the Antigravity app; `ps` on 2026-10-04 shows `language_server … --app_data_dir antigravity`),
    /// `antigravity-cli` (`agy`) and `antigravity-ide` (Antigravity IDE). Each holds `conversation_summaries.db`,
    /// `conversations/` and `brain/`.
    var dataDirectories: [URL] {
        let home = FS.home
        switch self {
        case .opencode: return [home.appending(path: ".local/share/opencode")]
        case .cursor: return [home.appending(path: "Library/Application Support/Cursor/User")]
        case .antigravity: return AntigravityLayout.dataFolderNames.map { home.appending(path: ".gemini/\($0)") }
        default: return []
        }
    }

    /// Project-level config directory name.
    var projectConfigDirectory: String {
        switch self {
        case .claude: ".claude"
        case .codex: ".codex"
        case .cursor: ".cursor"
        case .antigravity: ".agents"
        case .opencode: ".opencode"
        case .copilot: ".copilot"
        }
    }

    /// Project instruction files this agent loads at launch (relative to project root).
    var instructionFileNames: [String] {
        switch self {
        case .claude: ["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"]
        case .codex: ["AGENTS.md", "AGENTS.override.md"]
        case .cursor: ["AGENTS.md", ".cursorrules"]
        case .antigravity: ["GEMINI.md", "AGENTS.md"]
        case .opencode: ["AGENTS.md", "CLAUDE.md"]
        case .copilot: [".github/copilot-instructions.md", "AGENTS.md"]
        }
    }

    /// Default assumed context window (tokens) used when the transcript does not state one.
    ///
    /// Antigravity records the window it ran each request against (`ContextWindowMetadata.max_context_tokens`):
    /// 256,000 in 15 of the 17 conversations on this Mac that record one, 128,000 for Gemini 3.1 Pro (High).
    var defaultContextWindow: Int {
        switch self {
        case .claude: 200_000
        case .codex: 258_400
        case .cursor: 200_000
        case .antigravity: 256_000
        case .opencode: 200_000
        case .copilot: 128_000
        }
    }

    /// Whether the agent loads every MCP tool schema into context at startup (true) or defers them (false).
    ///
    /// Antigravity's own MCP guide (bundled with 2.18.1) says discovered tools "are automatically added to the
    /// agent's toolset and listed in the system prompt". Its server spec also carries `force_all_tools_eager` and
    /// per-tool `eager`, and its harness a `ToolSearchConfig`, so a model that supports deferred loading may be sent
    /// less; the guide is what is published, so it is what Herdway models.
    var loadsMCPSchemasEagerly: Bool {
        switch self {
        case .claude: false   // Tool Search is on by default since 2.1.x
        case .cursor: false   // lazy-loads MCP tools since 2.x
        case .codex, .antigravity, .opencode, .copilot: true
        }
    }

    /// Skill directories (user-level) that this agent scans, in precedence order.
    var userSkillDirectories: [URL] {
        let home = FS.home
        switch self {
        case .claude: return [homeDirectory.appending(path: "skills")]
        case .codex: return [homeDirectory.appending(path: "skills"), home.appending(path: ".agents/skills")]
        case .cursor: return [home.appending(path: ".agents/skills"), homeDirectory.appending(path: "skills"), homeDirectory.appending(path: "skills-cursor"), home.appending(path: ".claude/skills"), home.appending(path: ".codex/skills")]
        case .antigravity: return [homeDirectory.appending(path: "skills")]
        case .opencode: return [homeDirectory.appending(path: "skills"), homeDirectory.appending(path: "skill"), home.appending(path: ".claude/skills"), home.appending(path: ".agents/skills")]
        case .copilot: return [homeDirectory.appending(path: "skills"), home.appending(path: ".agents/skills")]
        }
    }

    /// Project-relative skill directories this agent scans.
    var projectSkillDirectories: [String] {
        switch self {
        case .claude: [".claude/skills"]
        case .codex: [".agents/skills", ".codex/skills"]
        case .cursor: [".agents/skills", ".cursor/skills", ".claude/skills", ".codex/skills"]
        case .antigravity: AntigravityLayout.workspaceRoots.map { $0 + "/skills" }
        case .opencode: [".opencode/skills", ".opencode/skill", ".claude/skills", ".agents/skills"]
        case .copilot: [".github/skills", ".agents/skills"]
        }
    }
}

/// Runtime status of an agent installation.
struct AgentStatus: Codable, Hashable, Sendable, Identifiable {
    var id: AgentKind { kind }
    let kind: AgentKind
    var homeExists: Bool
    var cliPath: String?
    var version: String?
    var homePath: String
    var dataSizeBytes: Int64
    var lastActivity: Date?

    var surfaceVersions: [String: String]?
    var isInstalled: Bool { homeExists || cliPath != nil || surfaceVersions?.isEmpty == false }
}
