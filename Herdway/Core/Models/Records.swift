import Foundation
import MCPTareKit
import QuotaPierKit

enum ConfigScope: String, Codable, Sendable, Hashable, CaseIterable {
    case user, project, plugin, shared, system, enterprise

    var displayName: String {
        switch self {
        case .user: HerdwayL10n.string("User")
        case .project: HerdwayL10n.string("Project")
        case .plugin: HerdwayL10n.string("Plugin")
        case .shared: HerdwayL10n.string("Shared (~/.agents)")
        case .system: HerdwayL10n.string("Bundled")
        case .enterprise: HerdwayL10n.string("Managed")
        }
    }
}

enum EnabledState: Codable, Hashable, Sendable {
    case enabled
    case disabled(reason: String)
    case restricted(reason: String)
    case unknown(reason: String)

    var isEnabled: Bool { if case .enabled = self { return true } else { return false } }
    var label: String {
        switch self {
        case .enabled: "Enabled"
        case .disabled(let r): "Disabled · \(r)"
        case .restricted(let r): "Restricted · \(r)"
        case .unknown(let r): "Unknown · \(r)"
        }
    }
}

struct SecuritySummary: Codable, Hashable, Sendable {
    var high = 0, medium = 0, low = 0, info = 0
    /// The worst finding, so a card can say which line it is about instead of listing every kind of rule there
    /// is. Absent from summaries saved before it existed.
    var lead: SecurityFinding?
    /// The files holding a high finding, sorted, so a reviewed card can tell a new one from those it was reviewed
    /// for. Absent from summaries saved before it existed.
    var highFiles: [String]? = nil
    var total: Int { high + medium + low + info }
    var worst: FindingSeverity? { high > 0 ? .high : medium > 0 ? .medium : low > 0 ? .low : info > 0 ? .info : nil }
}

struct SkillRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String { "\(agent?.rawValue ?? "shared")|\(scope.rawValue)|\(path)" + (pluginId.map { "|plugin:\($0)" } ?? "") }
    var agent: AgentKind?          // owner directory; nil for ~/.agents
    var scope: ConfigScope
    var visibleTo: Set<AgentKind>  // agents that scan this location
    var projectPath: String?
    var pluginId: String?
    var name: String
    var directoryName: String
    var description: String
    var whenToUse: String?
    var path: String               // directory
    var skillFilePath: String
    var directoryBytes: Int64
    var fileCount: Int
    var skillFileBytes: Int
    var bodyTokensEstimate: Int
    var descriptionTokensEstimate: Int
    var frontmatter: [String: String]
    var disableModelInvocation: Bool
    var userInvocable: Bool
    /// Codex's counterpart to `disableModelInvocation`: `policy.allow_implicit_invocation` in the skill's
    /// `agents/openai.yaml`. At `false` Codex leaves the skill out of the listing the model reads.
    var openCodeAutoinvoke: Bool? = nil
    var allowImplicitInvocation: Bool = true
    var allowedTools: [String]
    var model: String?
    var contextMode: String?
    var paths: [String]
    var scriptFiles: [String]
    var binaryFiles: [String]
    var isSymlink: Bool
    var symlinkTarget: String?
    var isGitRepo: Bool
    var gitRemote: String?
    var hasHashManifest: Bool
    var contentHash: String
    var modified: Date?
    var usageCount: Int
    var lastUsed: Date?
    var enabledState: EnabledState
    var issues: [String]
    var security: SecuritySummary
    var frontmatterError: String?
    var sourceBindings: [SkillSourceBinding]? = nil
    var configurationStates: [AgentKind: CapabilityState]? = nil
    var sourceIssue: String? = nil
    var sourceMissing: Bool? = nil
    var usageSummary: SkillUsageSummary? = nil

    var descriptionChars: Int { description.count + (whenToUse?.count ?? 0) }
    var displayLocation: String { FS.abbreviate(path) }

    /// What Claude Code's own skill switch can do about this skill's state.
    ///
    /// `skillOverrides` in `settings.json` is the only switch Herdway writes for Claude, and it is not what
    /// every state is made of. A skill restricted by its own front matter (`disable-model-invocation`,
    /// `user-invocable: false`), moved into a `skills-off` folder, or disabled by Codex's `skills.config` is
    /// held back by something that key cannot reach — and `EnabledState.isEnabled` is false for all of them,
    /// so a button keyed on it offered "Enable for Claude", wrote (and backed up) `settings.json`, reported
    /// success and changed nothing. The same defect `MCPServerRecord.awaitsProjectApproval` was added to stop
    /// for a `.mcp.json` server awaiting Claude Code's own approval.
    ///
    /// Actions use the consuming tool's resolved control and source scope.
    enum ClaudeSwitchAction: Hashable, Sendable {
        case disable
        case enable
        /// Not `skillOverrides`' to change; the string is what is holding the skill, in the scanner's words.
        case unavailable(String)
        /// A plugin's skill: Claude Code ignores `skillOverrides` for one, so the plugin is the switch.
        case pluginSkill
    }

    /// A shared physical file can have a different command name in Claude's logical location.
    var claudeOverrideKey: String {
        let bindings = sources.filter { $0.agent == .claude }
        let names = Set(bindings.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        return SkillScanner.claudeOverrideKey(name: name, directoryName: names.count == 1 ? names.first! : directoryName,
                                             pluginId: bindings.first?.pluginId ?? pluginId)
    }

    var claudeSwitchAction: ClaudeSwitchAction {
        let state = configuration(for: .claude)
        if sources.filter({ $0.agent == .claude }).contains(where: { $0.scope == .enterprise }) {
            return .unavailable("Managed skill; inspect its administrative source.")
        }
        let names = Set(sources.filter { $0.agent == .claude }.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        if names.count > 1 { return .unavailable("Several Claude aliases share this file. Inspect the source binding before changing a name-based override.") }
        if state.policyScope == .project {
            return .unavailable("A higher-priority settings file controls this skill: \(state.sourceFile ?? "project configuration")")
        }
        if pluginId != nil { return .pluginSkill }
        if state.control == .claudeOverride, state.availability == .disabled || state.invocation != .automatic { return .enable }
        if state.isAvailable && state.invocation == .automatic { return .disable }
        return .unavailable(state.reason)
    }
}

struct SubAgentRecord: Identifiable, Codable, Hashable, Sendable {
    /// Several agents can be defined in one file (Codex `[agents.<name>]` tables, OpenCode's `agent` map), so
    /// the path alone is not an identity.
    var id: String { "\(agent.rawValue)|\(path)|\(name)" }
    var agent: AgentKind
    var scope: ConfigScope
    var projectPath: String?
    var pluginId: String?
    var name: String
    var description: String
    var path: String
    var tools: [String]
    var disallowedTools: [String]
    var model: String?
    var permissionMode: String?
    var maxTurns: Int?
    var skills: [String]
    var memory: String?
    var effort: String?
    var color: String?
    var background: Bool?
    var isolation: String?
    var mcpServerCount: Int
    var hookCount: Int
    var mode: String?              // OpenCode: primary/subagent/all
    var disabled: Bool
    var bodyBytes: Int
    var tokensEstimate: Int
    var descriptionTokensEstimate: Int
    var modified: Date?
    var usageCount: Int
    var lastUsed: Date?
    var isValid: Bool
    var skipReason: String?
    var extras: [String: String]
    var security: SecuritySummary
}

enum CommandKind: String, Codable, Sendable { case claudeCommand, codexPrompt, antigravityWorkflow, opencodeCommand, cursorCommand, copilotPrompt }

struct CommandRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String { "\(agent.rawValue)|\(path)" }
    var agent: AgentKind
    var scope: ConfigScope
    var projectPath: String?
    var pluginId: String?
    var kind: CommandKind
    var name: String
    var description: String
    var argumentHint: String?
    var path: String
    var bytes: Int
    var tokensEstimate: Int
    var modified: Date?
    var usageCount: Int
    /// `disable-model-invocation` in the command's front matter: Claude Code keeps such a command out of the listing
    /// it shows the model, as it does a skill (`!e.disableModelInvocation` in `lee`, 2.1.284). Optional so a record
    /// built before this was read still decodes.
    var disableModelInvocation: Bool? = nil
}

enum InstructionKind: String, Codable, Sendable, CaseIterable {
    case claudeMd, claudeLocalMd, userClaudeMd, claudeRule, userClaudeRule, memoryIndex
    /// `geminiMd` and `userGeminiMd` name the file, not Gemini CLI: Antigravity reads both (`~/.gemini/GEMINI.md` is the
    /// `RULE[user_global]` block of its system prompt). `antigravityRule` is a workspace rule, `.agents/rules/*.md`.
    case agentsMd, agentsOverride, geminiMd, userGeminiMd, antigravityRule, cursorRule, cursorrules, copilotInstructions, opencodeInstruction

    var displayName: String {
        switch self {
        case .claudeMd: "CLAUDE.md"
        case .claudeLocalMd: "CLAUDE.local.md"
        case .userClaudeMd: "~/.claude/CLAUDE.md"
        case .claudeRule: ".claude/rules"
        case .userClaudeRule: "~/.claude/rules"
        case .memoryIndex: "MEMORY.md (auto memory)"
        case .agentsMd: "AGENTS.md"
        case .agentsOverride: "AGENTS.override.md"
        case .geminiMd: "GEMINI.md"
        case .userGeminiMd: "~/.gemini/GEMINI.md"
        case .antigravityRule: ".agents/rules"
        case .cursorRule: ".cursor/rules"
        case .cursorrules: ".cursorrules"
        case .copilotInstructions: "copilot-instructions.md"
        case .opencodeInstruction: "OpenCode instructions"
        }
    }
}

enum LoadPolicy: Codable, Hashable, Sendable {
    case always
    case pathScoped([String])
    case onDemand
    case agentDecides

    var label: String {
        switch self {
        case .always: "Every session"
        case .pathScoped(let p): "When editing \(p.joined(separator: ", "))"
        case .onDemand: "On demand"
        case .agentDecides: "Agent decides"
        }
    }
}

struct InstructionFileRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String { path }
    var kind: InstructionKind
    var path: String
    var projectPath: String?
    var loadedBy: Set<AgentKind>
    var loadPolicy: LoadPolicy
    var lines: Int
    var bytes: Int
    var tokensEstimate: Int
    var imports: [String]
    var missingImports: [String]
    var description: String?
    var modified: Date?
    var warnings: [String]
    /// The file is there and an agent will load it, but Herdway's own read did not return in time. Its size and
    /// token estimate are zero because they are unknown, not because the file is empty.
    var unreadable: Bool = false
    /// True when OpenCode loads this file globally (from `~/.config/opencode/opencode.json` `"instructions"` or
    /// its global rules file), even if the same file is also deduplicated against a project instruction record.
    var isGlobalOpenCodeInstruction: Bool? = nil

    /// How to name this file in one phrase, without saying its name twice.
    ///
    /// Ten of the fifteen kinds display as the file name itself, so "\(kind.displayName): \(fileName)" read
    /// "CLAUDE.md is oversized: CLAUDE.md". The five that display as a directory (`.claude/rules`,
    /// `~/.claude/rules`, `.agents/rules`, `.cursor/rules`, OpenCode instructions) hold arbitrarily-named files, so for those the
    /// file name is the half that identifies it and both are needed. `contains` rather than `hasSuffix`,
    /// because `.memoryIndex` displays as "MEMORY.md (auto memory)" and the name is in the middle.
    var displayLabel: String {
        let file = URL(fileURLWithPath: path).lastPathComponent
        return kind.displayName.contains(file) ? kind.displayName : "\(kind.displayName): \(file)"
    }
}

enum HookType: String, Codable, Sendable { case command, prompt, agent, http, mcpTool, unknown }

struct HookRecord: Identifiable, Codable, Hashable, Sendable {
    var groupName: String? = nil
    var id: String { "\(agent.rawValue)|\(sourceFile)|\(event)|\(matcher)|\(index)" }
    var agent: AgentKind
    var scope: ConfigScope
    var projectPath: String?
    var pluginId: String?
    var sourceFile: String
    var index: Int
    var event: String
    var matcher: String
    var type: HookType
    var command: String
    var timeoutSeconds: Double?
    var isAsync: Bool
    var scriptPath: String?
    var scriptExists: Bool?
    var scriptExecutable: Bool?
    var interpreter: String?
    var estimatedStartupMs: Double
    var firesOnEveryTool: Bool
    var enabled: Bool
    var issues: [String]
    var security: SecuritySummary
}

typealias MCPTransport = MCPTareKit.MCPTransport
typealias MCPToolInfo = MCPTareKit.MCPToolInfo
typealias MCPBenchResult = MCPTareKit.MCPBenchResult

struct MCPServerRecord: Identifiable, Codable, Hashable, Sendable {
    /// `sourceFile` is part of the identity: the same server name can appear at project scope both in
    /// `~/.claude.json` (local) and in `.mcp.json`, and those are two distinct rows.
    var id: String { "\(agent.rawValue)|\(scope.rawValue)|\(projectPath ?? "")|\(sourceFile)|\(name)" + (pluginId.map { "|plugin:\($0)" } ?? "") }
    var agent: AgentKind
    var scope: ConfigScope
    var projectPath: String?
    var pluginId: String?
    var name: String
    var transport: MCPTransport
    var command: String?
    var args: [String]
    var envKeys: [String]
    var unresolvedEnvVars: [String]
    var url: String?
    var headerKeys: [String]
    var enabled: Bool
    var enabledReason: String?
    var sourceFile: String
    var startupTimeoutSec: Double?
    var toolTimeoutSec: Double?
    var toolAllowList: [String]
    var toolDenyList: [String]
    var resolvedCommand: String?
    var commandFound: Bool
    var usageCount: Int
    var outputCharsTotal: Int
    var lastUsed: Date?
    /// `outputCharsTotal` at the calibrated ratio, plus framing per result. Defaulted so the memberwise init
    /// stays valid for the scanners and fixtures that construct a server before any session is indexed.
    var outputTokensTotal: Int = 0
    var outputResults: Int = 0
    var issues: [String]
    var env: [String: String] = [:]
    var headers: [String: String] = [:]
    var cwd: String?
    /// Tool results flagged `is_error` in indexed transcripts, and how many of those mention a timeout.
    var errorCount: Int = 0
    var timeoutCount: Int = 0
    /// Whether the config explicitly supplied an allow list. Codex distinguishes `enabled_tools = []`
    /// (expose nothing) from an absent key (expose everything). Optional so older inventory caches decode.
    var toolAllowListConfigured: Bool? = nil
    var unknownStateReason: String? = nil
    /// Field presence is required to distinguish a partial override from an explicit empty value.
    var declaredFields: Set<String>? = nil
    /// Derived by capability resolution, without changing declaration identity. Only a digest is carried;
    /// a check for one working directory and applicable policy cannot prove another context healthy.
    var benchContextFingerprint: String? = nil
    var benchWorkingDirectory: String? = nil
    /// Claude Code's user settings plus overrides from trusted folders only. Used for command lookup,
    /// preflight and launch. Like `env`, these values stay in memory.
    var agentEnvironment: [String: String]? = nil
    /// A server can be enabled by name while its folder is still untrusted. Older snapshots lack
    /// this evidence, so only an explicit true permits unattended project launches.
    var projectFolderTrusted: Bool? = nil
    /// Identity of the executable at scan time, following symlinks. A replaced program needs a new check.
    var scannedProgramIdentity: String? = nil
    /// Retained across partial overrides. All inherited remote credentials must have this same origin.
    var inheritedCredentialOrigin: String? = nil

    var exposesNoTools: Bool { agent == .codex && toolAllowListConfigured == true && toolAllowList.isEmpty }

    var errorRate: Double? { usageCount > 0 ? Double(errorCount) / Double(usageCount) : nil }

    /// True when the only thing stopping this server is Claude Code's own approval of the project's
    /// `.mcp.json`. No switch Herdway writes reaches that: it lives in `~/.claude.json`, which Herdway reads
    /// and never writes.
    var awaitsProjectApproval: Bool { !enabled && enabledReason == MCPScanner.pendingApprovalReason }

    var displayCommand: String {
        if let command { return ([command] + args).joined(separator: " ") }
        return url ?? "—"
    }

    /// A Claude Code server of one project's *local* scope: declared in that project's entry in `~/.claude.json`,
    /// where `claude mcp add` puts it by default, rather than in the project's shared `.mcp.json`. Herdway records
    /// both under `.project`, and they are removed, labelled and shared differently.
    var isClaudeLocalScope: Bool {
        agent == .claude && scope == .project && URL(fileURLWithPath: sourceFile).lastPathComponent != ".mcp.json"
    }

    /// The `claude mcp remove` that removes this server from the file it is actually in, or nil when that command
    /// cannot reach it (a plugin's server, a managed one).
    ///
    /// It chose `--scope project` for every server recorded under `.project`, local ones included — and
    /// `--scope project` is the committed `.mcp.json`. Copied for a local server, it removed a teammate-visible
    /// server of the same name from the repository, or failed, and left the local one in place.
    var claudeRemoveCommand: String? {
        guard agent == .claude else { return nil }
        let flag: String
        switch scope {
        case .user: flag = "user"
        case .project: flag = isClaudeLocalScope ? "local" : "project"
        case .plugin, .shared, .system, .enterprise: return nil
        }
        // Quoted: the name is whatever the config file says, and a cloned repository's `.mcp.json` chooses it.
        return "claude mcp remove \(Shell.quote(name)) --scope \(flag)"
    }
}

struct PluginRecord: Identifiable, Codable, Hashable, Sendable {
    /// The install location is part of the identity. An unpacked plugin's `identifier` is `<name>@project` or
    /// `<name>@local`, the same for every project — two worktrees of one repository each holding
    /// `.codex/plugins/foo` — and for `~/.codex/plugins/foo` beside `~/.config/codex/plugins/foo`; the Plugins
    /// table was handed duplicate row ids and its inspector opened whichever came first.
    var id: String { "\(agent.rawValue)|\(identifier)|\(projectPath ?? "")|\(path ?? "")" }
    var agent: AgentKind
    var identifier: String   // name@marketplace
    var name: String
    var marketplace: String?
    var version: String?
    var path: String?
    var enabled: Bool
    var enabledScope: ConfigScope?
    var sizeBytes: Int64
    var skillCount: Int
    var agentCount: Int
    var commandCount: Int
    var hookCount: Int
    var mcpServerCount: Int
    var description: String?
    var usageCount: Int
    var lastUsed: Date?
    var modified: Date?
    var isCached: Bool
    var issues: [String]
    /// Where the plugin is installed: user cache, user directory, project directory (Agent Plugins 1.0 scopes).
    var scope: ConfigScope = .user
    var projectPath: String? = nil
    /// Manifest format that was read: "Agent Plugins 1.0" (root plugin.json), ".codex-plugin", ".claude-plugin", or nil.
    var sidecars: [String]? = nil
    var manifestFormat: String? = nil
    /// Human-readable install location, e.g. "~/.codex/plugins/cache" or ".codex/plugins (project)".
    var installLocation: String? = nil
    /// What decided `enabled`, in the agent's own terms, where Herdway knows it (`CodexPluginPolicy.Decision`).
    var enabledReason: String? = nil
    /// False where the switch Herdway writes cannot reach the plugin: Codex takes an account-installed plugin's
    /// state from the ChatGPT account and ignores `[plugins."<id>"] enabled` in `config.toml` for it.
    var configSwitches: Bool = true
    var unknownStateReason: String? = nil
}

struct TokenUsage: Codable, Hashable, Sendable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite5m = 0
    var cacheWrite1h = 0
    var reasoning = 0

    var cacheWrite: Int { cacheWrite5m + cacheWrite1h }
    var totalInputSide: Int { input + cacheRead + cacheWrite }
    var total: Int { totalInputSide + output }

    /// A token count as read out of an agent's file, held to a range arithmetic on it cannot leave.
    ///
    /// `int(_:)` accepts any whole number under 9e18, and a count is summed with trapping `+` from the moment it
    /// is read — into a request's context, a session's usage, a project's total — so one transcript line saying
    /// `"input_tokens": 5000000000000000000` beside another took the index pass, and the app with it, down on
    /// every launch while the file stayed on disk. 2^40 is over a trillion tokens in a single counter, more than
    /// two thousand times the largest session this Mac has recorded (397M), and eight million of them still add
    /// up inside `Int`. A negative count is no count.
    static let readableCountLimit = 1 << 40
    static func count(_ value: Int?) -> Int { min(max(value ?? 0, 0), readableCountLimit) }

    static func + (l: TokenUsage, r: TokenUsage) -> TokenUsage {
        TokenUsage(input: l.input + r.input, output: l.output + r.output, cacheRead: l.cacheRead + r.cacheRead,
                   cacheWrite5m: l.cacheWrite5m + r.cacheWrite5m, cacheWrite1h: l.cacheWrite1h + r.cacheWrite1h, reasoning: l.reasoning + r.reasoning)
    }
    static func += (l: inout TokenUsage, r: TokenUsage) { l = l + r }
}

/// Which counters the session source actually supplied. A missing column or token block is not a
/// measurement of zero. `required` names the fields needed for this reader's complete total; optional
/// fields such as reasoning (already included in output) do not make a total partial when absent.
struct UsageAvailability: Codable, Hashable, Sendable {
    enum Counter: String, Codable, Hashable, Sendable { case input, output, cacheRead, cacheWrite, reasoning, total }
    var observed: Set<Counter>
    var required: Set<Counter>

    static let complete = UsageAvailability(observed: [.input, .output, .cacheRead, .cacheWrite],
                                            required: [.input, .output, .cacheRead, .cacheWrite])
    static let absent = UsageAvailability(observed: [], required: [.input, .output])
    static let totalOnly = UsageAvailability(observed: [.total], required: [.total])

    var hasAny: Bool { !observed.isEmpty }
    var isComplete: Bool { required.isSubset(of: observed) }
    var isPartial: Bool { hasAny && !isComplete }
    func has(_ counter: Counter) -> Bool { observed.contains(counter) }
}

/// One session's contribution to the tool-result token calibration, for one tool.
///
/// A pair is two consecutive API requests whose only new input between them was a single text tool result:
/// the tokens that result cost is the second request's context minus the first's, minus the first's own
/// output. Only the totals are kept, never the samples — the index is cached to disk and a per-pair list
/// would multiply it by a hundred.
struct ToolCalibrationSample: Codable, Hashable, Sendable {
    var pairs = 0
    var chars = 0
    /// Tokens the model was charged for those results, framing included.
    var tokens = 0

    static func + (l: ToolCalibrationSample, r: ToolCalibrationSample) -> ToolCalibrationSample {
        ToolCalibrationSample(pairs: l.pairs + r.pairs, chars: l.chars + r.chars, tokens: l.tokens + r.tokens)
    }
    static func += (l: inout ToolCalibrationSample, r: ToolCalibrationSample) { l = l + r }
}

/// What one file cost a session, by the tool whose result was that file's content.
///
/// Kept per session rather than per read: a per-read list would multiply the cache by the 3,642 Read results
/// on this Mac, and every question the largest-inputs table and the re-read finding ask is a total.
///
/// Reads, not touches. Only Read and NotebookRead fill this in (`ClaudeTranscripts.fileContentTools`): an
/// Edit names a `file_path` too but its result is a one-line confirmation, and counting those as reads made
/// this Mac's most re-read plan document read 115 reads instead of 18.
struct FileReadTally: Codable, Hashable, Sendable {
    var reads = 0
    var chars = 0
    /// Images the same tool returned for this path, already in tokens (see `TokenEstimator.imageTokens`).
    var imageTokens = 0

    static func + (l: FileReadTally, r: FileReadTally) -> FileReadTally {
        FileReadTally(reads: l.reads + r.reads, chars: l.chars + r.chars, imageTokens: l.imageTokens + r.imageTokens)
    }
    static func += (l: inout FileReadTally, r: FileReadTally) { l = l + r }
}

/// How many characters of tool output cost one token, measured from the user's own transcripts.
///
/// Herdway divided tool-result characters by four. Measured over 20,174 request pairs on this Mac the real
/// figure is 2.22 characters per token overall (Bash 2.15, Read 2.58), so every tool-output token figure the
/// app showed was about half of what the model was charged — confirmed to the token: 40,892,976 charged
/// against 20,844,348 predicted by ÷4, a 49 % understatement.
///
/// Two things this is not. It is not exact: the tokenizer is unpublished and the ratio rises with result size
/// (1.96 at ~170 characters, 2.62 above 20,000), so a single per-tool ratio over-charges small results and
/// under-charges large ones — hence the ±15 % the UI states. And it is not a median of per-pair ratios but the
/// ratio of the sums, because what the card shows is a total, and the ratio that reproduces a total is the
/// ratio of the sums; on this Mac the two differ by 2 % (2.17 against 2.22).
struct ToolTokenCalibration: Codable, Hashable, Sendable {
    /// Charged per result on top of its content. Measured: results under 20 characters cost a median 30
    /// tokens for a median 8 characters of content. It is not re-fitted per user because the sample that
    /// would fit it is bimodal (peaks at 7–12 and at 30–31 tokens), so a mean of it would be a number that
    /// describes neither mode.
    static let framingTokensPerResult = 30
    /// Used for a tool with too few pairs of its own — and for every Codex tool, since the pairs are measured
    /// from Claude transcripts and Codex's tokenizer is a different one.
    static let defaultCharsPerToken = 2.1
    /// Below this many pairs a tool's own ratio is noise; measured per-tool ratios below it were between 1.9
    /// and 2.7 on samples of three.
    static let minimumPairs = 30

    /// tool name → characters per token, only for tools that cleared `minimumPairs`.
    var perTool: [String: Double] = [:]
    /// How many pairs each of those ratios rests on.
    var pairs: [String: Int] = [:]
    /// Pairs over every tool, including those that did not clear the threshold. This is the N the UI states.
    var totalPairs = 0
    /// The ratio over every tool together, used where a tool has too few pairs of its own.
    var overallCharsPerToken = defaultCharsPerToken
    /// False when nothing could be measured, so the UI can say the figures are the published default rather
    /// than something read from the user's own sessions.
    var isMeasured = false

    func charsPerToken(for tool: String) -> Double {
        if let r = perTool[tool], (pairs[tool] ?? 0) >= Self.minimumPairs { return r }
        return isMeasured ? overallCharsPerToken : Self.defaultCharsPerToken
    }

    /// Tokens for `chars` of text delivered in `results` separate tool results.
    func tokens(chars: Int, results: Int, tool: String) -> Int {
        guard chars > 0 || results > 0 else { return 0 }
        let ratio = charsPerToken(for: tool)
        return Int((Double(chars) / max(0.5, ratio)).rounded()) + results * Self.framingTokensPerResult
    }

    /// The sentence the UI puts under any number derived from this.
    var label: String {
        guard isMeasured else {
            return "Tool output is converted at the published default of \(String(format: "%.1f", Self.defaultCharsPerToken)) characters per token; no request pairs in your transcripts could be measured."
        }
        return "Calibrated on \(totalPairs.formatted()) request pairs from your own transcripts "
            + "(\(String(format: "%.2f", overallCharsPerToken)) characters per token overall, plus \(Self.framingTokensPerResult) tokens of framing per result), about ±15%."
    }

    // MARK: Tool definitions loaded by reference
    //
    // A ToolSearch result carries no text: its content is `tool_reference` blocks, and the API expands each
    // into the named tool's full definition. Herdway charged such a result nothing, so every load was an
    // unexplained step — the median of this Mac's 185 request pairs holding one was 2,937 tokens of residual.
    // What a load costs is measured the way tool output is: over clean pairs, whose only new input was one
    // tool_reference-only result naming one tool. On 2026-09-24 there were 121 such loads of seven tools here.
    // Monitor's 85 had a median of 2,938 tokens and a middle half of 2,937–2,969; predicting each load from the
    // median of the others missed by 1.0 % at p90. The cost is the definition, not the pair: a name loaded a
    // second time in one transcript cost its definition again (Monitor 2,938 and 2,969 on repeats), and the
    // 10 multi-tool loads whose every name was sized cost framing plus the per-name costs less their framing,
    // within −2.0 % to +2.2 %.
    //
    // A median per name rather than a ratio of sums: a definition is one fixed text per Claude Code version,
    // so the number being estimated is a constant, and one pair that also carried something unrecorded should
    // not move it. At six loads the leave-one-out error of the median was 0.2–0.7 %, of the mean 3.6–4.7 %.
    // Pooled across versions, because the per-version cells are too thin to stand alone; the drift that
    // pooling hides is measured: Monitor 2,937 → 2,969 from 2.1.257 to 2.1.272, WebFetch 420 → 459–476 and
    // SendMessage 1,814 → 2,056 by 2.1.280.
    //
    // Not used for the names a `deferred_tools_delta` surfaces, which Q36 first suspected. Every such name here
    // is one of the same three MCP tools. Claude Code's own `deferred_tools_record` marks 167 of the 327 deltas
    // as name-only announcements, which its request builder sends without a definition, and the residual in
    // the gaps holding one followed the text beside the names rather than the names. It records 115 as sent,
    // but only three of those sit between two measured requests — too few to size anything.

    /// Below this many clean loads a tool's definition is not sized, and its part of the growth stays
    /// unattributed with the name beside it. Five, because at six loads the median's worst held-out miss was
    /// 13 % (version drift, not noise) and at 18 it was 8 %; below five there is no middle half to test.
    static let minimumDefinitionLoads = 5
    /// The middle half of a tool's loads must lie within this share of their median. A tool whose definition
    /// changed under the user — an MCP server's schema, a new Claude Code version — splits into two costs, and
    /// a median of those describes neither. Monitor's middle half spans +1.1 %, WebFetch's +7 %.
    static let definitionSpreadLimit = 0.10

    /// tool name → the tokens one load of its definition added, framing included: the median of its clean
    /// loads. Only names that cleared `minimumDefinitionLoads` and `definitionSpreadLimit`.
    var definitionTokens: [String: Int] = [:]
    /// How many clean loads each of those medians rests on.
    var definitionLoads: [String: Int] = [:]

    /// What one ToolSearch result loaded: the tokens of the names that are sized, and the names that are not.
    ///
    /// A result pays its framing once however many tools it names, and each sized cost already includes it,
    /// so a result naming several sized tools is their sum less the framing counted more than once.
    func definitions(for names: [String]) -> (tokens: Int, sized: [String], unsized: [String]) {
        var tokens = 0
        var sized: [String] = [], unsized: [String] = []
        for name in names {
            if let cost = definitionTokens[name] { tokens += cost; sized.append(name) } else { unsized.append(name) }
        }
        if sized.count > 1 { tokens -= (sized.count - 1) * Self.framingTokensPerResult }
        return (max(0, tokens), sized, unsized)
    }

    /// The medians of every tool's clean loads, for the names whose loads agree with each other.
    static func definitionCosts(from loads: [String: [Int]]) -> (tokens: [String: Int], loads: [String: Int]) {
        var tokens: [String: Int] = [:], counts: [String: Int] = [:]
        for (name, costs) in loads {
            let sorted = costs.filter { $0 > 0 }.sorted()
            guard sorted.count >= minimumDefinitionLoads else { continue }
            func quantile(_ p: Double) -> Double {
                let k = Double(sorted.count - 1) * p
                let lower = Int(k), upper = min(lower + 1, sorted.count - 1)
                return Double(sorted[lower]) + Double(sorted[upper] - sorted[lower]) * (k - Double(lower))
            }
            let median = quantile(0.5)
            guard median > 0, quantile(0.25) >= median * (1 - definitionSpreadLimit),
                  quantile(0.75) <= median * (1 + definitionSpreadLimit) else { continue }
            tokens[name] = Int(median.rounded())
            counts[name] = sorted.count
        }
        return (tokens, counts)
    }

    /// Builds the calibration from every session's evidence.
    static func build(from sessions: [SessionRecord]) -> ToolTokenCalibration {
        var totals: [String: ToolCalibrationSample] = [:]
        var loads: [String: [Int]] = [:]
        for s in sessions {
            for (tool, sample) in s.toolCalibration { totals[tool, default: ToolCalibrationSample()] += sample }
            for (tool, costs) in s.toolDefinitionLoads ?? [:] { loads[tool, default: []] += costs }
        }
        var out = ToolTokenCalibration()
        (out.definitionTokens, out.definitionLoads) = definitionCosts(from: loads)
        var allChars = 0, allTokens = 0, allPairs = 0
        for (tool, t) in totals {
            allPairs += t.pairs
            // The framing is charged per result and is not content, so it comes off before the ratio is taken.
            let content = t.tokens - t.pairs * framingTokensPerResult
            allChars += t.chars
            allTokens += content
            guard t.pairs >= minimumPairs, content > 0 else { continue }
            out.perTool[tool] = Double(t.chars) / Double(content)
            out.pairs[tool] = t.pairs
        }
        out.totalPairs = allPairs
        if allPairs > 0, allTokens > 0 {
            out.overallCharsPerToken = Double(allChars) / Double(allTokens)
            out.isMeasured = true
        }
        return out
    }
}

extension ToolTokenCalibration {
    private enum DecodingKeys: String, CodingKey {
        case perTool, pairs, totalPairs, overallCharsPerToken, isMeasured, definitionTokens, definitionLoads
    }

    /// Tolerant of the two definition maps, which a calibration written before them does not carry. A
    /// synthesized decoder throws on a missing key whatever the property's default says, and this value sits
    /// in the session cache's header, so the throw would report a readable cache from an older build as
    /// unreadable. In an extension so the memberwise and empty initializers stay synthesized.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DecodingKeys.self)
        self.init()
        perTool = try c.decode([String: Double].self, forKey: .perTool)
        pairs = try c.decode([String: Int].self, forKey: .pairs)
        totalPairs = try c.decode(Int.self, forKey: .totalPairs)
        overallCharsPerToken = try c.decode(Double.self, forKey: .overallCharsPerToken)
        isMeasured = try c.decode(Bool.self, forKey: .isMeasured)
        definitionTokens = try c.decodeIfPresent([String: Int].self, forKey: .definitionTokens) ?? [:]
        definitionLoads = try c.decodeIfPresent([String: Int].self, forKey: .definitionLoads) ?? [:]
    }
}

struct SessionRecord: Identifiable, Codable, Hashable, Sendable {
    var hostSurface: MemoryHostSurface? = nil
    var hostSurfaceRaw: String? = nil
    var memoryDelivery: MemoryDelivery? = nil
    var memoryCalls: [MemoryCall]? = nil
    var memoryCallsBeyondCap: Int? = nil
    var id: String { "\(agent.rawValue)|\(sessionId)" }
    var agent: AgentKind
    var sessionId: String
    var projectPath: String
    /// Presentation/attribution only. `projectPath` remains the working location used by file and resume actions.
    var projectAssociation: ProjectAssociation? = nil
    /// Only a recorded working directory may be used to start an agent. Missing in older caches.
    var resumeDirectorySource: ResumeDirectorySource? = nil
    var title: String
    var firstPrompt: String
    var firstPromptCharacters: Int? = nil
    var startedAt: Date?
    var endedAt: Date?
    var models: [String]
    var usage: TokenUsage
    /// nil only in older caches and programmatic fixtures. Production readers stamp their observed counters;
    /// the build-identity cache gate reindexes unchanged source files when this reader code changes.
    var usageAvailability: UsageAvailability? = nil
    var costEstimate: Double?
    var turns: Int
    var userMessages: Int
    var toolCalls: [String: Int]
    /// Characters of the tool result the model actually received, by tool name — the `tool_result` block's own
    /// content, never the line's `toolUseResult` copy of it. Images are not in here; they are counted below.
    ///
    /// Characters, not tokens, and not bytes: they become tokens at a ratio measured from this Mac's own
    /// transcripts (`ToolTokenCalibration`), because the tokenizer is unpublished and dividing by four reported
    /// about half of what the model was charged.
    var toolResultChars: [String: Int]
    var skillsInvoked: [String: Int]
    var agentsSpawned: [String: Int]
    var commandsInvoked: [String: Int]
    var firstTurnContextTokens: Int?
    var lastContextTokens: Int?
    var contextWindow: Int?
    var transcriptPath: String
    var transcriptBytes: Int64
    var cliVersion: String?
    var gitBranch: String?
    var isSubagent: Bool
    var source: String?
    var resumeCommand: String?
    /// Tool results the agent flagged as errors, by tool name; `toolTimeouts` is the subset whose error text mentions a timeout.
    var toolErrors: [String: Int] = [:]
    var toolTimeouts: [String: Int] = [:]

    /// Image blocks returned by a tool, by tool name. A screenshot is billed by its pixel dimensions, not by
    /// the length of its base64, so it cannot be added to `toolResultChars` without corrupting both numbers.
    var toolResultImages: [String: Int] = [:]
    /// Estimated input tokens those images cost, by tool name. See `TokenEstimator.imageTokens`.
    var toolResultImageTokens: [String: Int] = [:]
    /// Images whose result carried no dimensions, so their tokens are the flat fallback rather than a measurement.
    var imagesWithoutDimensions: Int = 0

    /// Text results received, by tool name. Not the same as `toolCalls`: a call can produce no result, and a
    /// result can be image-only. The framing tokens every result costs are charged per result, so this is the
    /// number they multiply.
    var toolResultCount: [String: Int] = [:]
    /// The largest single text result each tool returned, in characters. The totals above say what a tool
    /// cost; this says whether the cap that governs it is binding — a `bashOutputMaxChars` of 30,000 means
    /// nothing until a Bash result actually reaches it, and it is the only reading of that switch the records
    /// can give.
    var toolResultMaxChars: [String: Int] = [:]
    /// What this session contributes to the chars-per-token calibration, by tool name. See `ToolTokenCalibration`.
    var toolCalibration: [String: ToolCalibrationSample] = [:]
    /// What this session contributes to the tool-definition calibration: the measured cost of each clean
    /// ToolSearch load, by the one tool it named. See `ToolTokenCalibration.definitionTokens`.
    ///
    /// The samples, not a total, because the calibration takes their median; there are few of them — 121 over
    /// this Mac's 1,173 records on 2026-09-24. Optional so the synthesized decoder reads a cache written before
    /// the field existed as nil instead of throwing on the missing key; nil for every session without a load.
    var toolDefinitionLoads: [String: [Int]]? = nil

    /// Files this session read, by the path the model asked for (`input.file_path`, `input.notebook_path`).
    /// 222 of this Mac's 321 top-level Claude sessions have at least one, median 10 paths, p90 26, max 65,
    /// over 2,052 distinct paths.
    ///
    /// Indexed rather than parsed on demand because the largest-inputs table's "across the window" toggle and
    /// the re-read finding are questions about every session at once, which no parse of the one selected
    /// transcript can answer. Adding it moved the cache to `sessions-v13.json`: a defaulted field decodes
    /// from a v12 cache perfectly well, and every unchanged transcript would then be restored with an empty
    /// map that no pass ever revisits.
    var fileReads: [String: FileReadTally] = [:]

    // MARK: The switch these requests actually ran with
    //
    // Claude Code stamps `effort` on almost every assistant record; Codex writes it on every `turn_context`,
    // on `thread_settings_applied` for the builds that do not, and per thread in its own state database.
    // `settings.json` and `config.toml` hold what was *configured*, which is a different value on 79 % of
    // this Mac's session requests (39,332 of 49,754 ran at something other than the `xhigh` the file asks
    // for; 76 % of them ran at `max`) — the level is set in the CLI and stored somewhere Herdway does not
    // read, so the records are the only reliable account of it. Values are kept as strings: Claude writes
    // max/xhigh/high/low, Codex also writes `ultra` and `medium`, and a closed enum would drop whichever
    // level a vendor adds next.
    //
    // Counted per request (Claude) and per turn (Codex), never per record: one long request writes many
    // assistant records and would otherwise outvote a whole session's worth of short ones.

    /// Requests, by the reasoning-effort level they ran at. Empty when nothing recorded one — which is the
    /// case for every agent that does not write it, and for Claude Code builds before it started to.
    var effortByLevel: [String: Int] = [:]
    /// True when the levels above are one thread-wide setting rather than a per-turn tally: Codex records the
    /// level it started a thread with in `thread_settings_applied` and in its state database, and both say
    /// what the thread was set to, not how many turns ran at it. Counting such a record as one vote keeps it
    /// from outweighing a thread whose turns were actually read, and the label says which it is.
    var effortIsThreadWide = false
    /// Whether Herdway read the whole transcript. Codex rollouts older than 14 days, and any above 60 MB, are
    /// read from the tail only — 1,187 of this Mac's 1,630 threads inside a 90-day window (2026-09-06). A
    /// record Herdway did not read is not a record the agent left empty, and no count may treat the two alike.
    var transcriptFullyParsed = true
    /// A deliberate selected-session read, distinct from the background scan or rotating cache audit.
    /// Optional so older caches keep their existing behavior without claiming the person loaded details.
    var detailsReadAt: Date? = nil
    /// When a read of this record's source last produced it or confirmed it: the scan that built it, or the
    /// last cache audit that re-read the unchanged source and got the same record back. The audit re-reads
    /// the oldest of these first (`SessionAudit`), so this is the record's place in that rotation.
    ///
    /// Optional, so a cache written before it existed still decodes (a synthesized `Codable` supplies no
    /// default for a missing key, but it does decode an absent optional as nil); nil sorts first.
    var verifiedAt: Date? = nil
    /// The size of the file transcript search reads, where that is not the file at `transcriptPath`: Antigravity's
    /// plain-text log beside its conversation database. A finding holds only at the size it was read at, and the
    /// database's size says nothing of the log's — in WAL mode it does not move at all while a conversation runs.
    /// Optional, so a cache written before it existed still decodes.
    var searchedFileBytes: Int64? = nil
    /// A source can change without changing its byte count: file rewrites and database WAL updates both do this.
    /// Search results are valid only for this source revision as well as its recorded size. File-backed records
    /// use the indexer's fingerprint; database readers supply their own revision.
    var searchRevision: String? = nil
    /// Cursor stores a conversation's body and workspace membership in separate databases. A failed read
    /// of either source cannot establish that the conversation was deleted.
    var sourceStorePaths: [String]? = nil
    /// What a transcript search finding is measured against: see `searchedFileBytes`.
    var searchBytes: Int64 { searchedFileBytes ?? transcriptBytes }

    // MARK: What the agent recorded about how it went (RECORD_PLAN T89–T95)
    //
    // Why a turn stopped, what the person was asked, what the agent asked to run, how long its retries and compactions
    // took. Each is kept as kinds, counts and line offsets — never a command line, an error sentence or a recap, which
    // the inspector reads back from the transcript when it is opened (RECORD_PLAN §3 rule 4).
    //
    // Optional for two reasons. A cache written before a field existed decodes it as nil instead of refusing the file,
    // and nil is also the honest value for "not read": an agent whose records Herdway does not read for these (L30), or a
    // Codex rollout read from its tail. Every surface says "not read" for nil and never prints it as none.

    /// Turns that did not simply finish, oldest first. Empty when every turn the reader saw finished.
    var endings: [TurnEnding]? = nil
    /// Claude Code's permission decisions, by who made them (T90). Nil when the transcript holds none — every build
    /// before 2.1.294 — which is "not recorded", never zero prompts.
    var prompts: PermissionTally? = nil
    /// The permission modes the session's records name, sorted (`default`, `acceptEdits`, `plan`, `auto`,
    /// `bypassPermissions`). Nil when none does.
    var permissionModes: [String]? = nil
    /// Commands worth a look (T91): one note per tool call and kind, at most `CommandNote.limit`, oldest first.
    var commandNotes: [CommandNote]? = nil
    /// Tool calls per kind (`CommandReview.Kind` raw values), counted past the notes' cap. Nil when not read.
    var commandCounts: [String: Int]? = nil
    struct CommandExecutions: Codable, Hashable, Sendable {
        var run = 0
        var failed = 0
    }
    /// Shell processes Codex recorded completing, including code-mode calls. Absent for older call-only rollouts.
    var commandExecutions: CommandExecutions? = nil
    /// Claude Code's own API time, with and without the time its retries took (`cost-state`, last wins). T92.
    var apiMs: Double? = nil
    var apiWithoutRetriesMs: Double? = nil
    /// Each compaction, oldest first (T92). Nil when not read.
    var compactions: [Compaction]? = nil
    /// The tool definitions Claude Code deferred and sent on the session's first request (T94). Names only.
    var deferredTools: DeferredToolNames? = nil
    /// What Codex's compaction requests cost, from each `compacted` record's own usage (T95). Already in `usage` —
    /// this says how much of it — and nil when the thread compacted nothing or was not read in full.
    var compactionUsage: TokenUsage? = nil
    /// Claude Code's own counts from `cost-state` (T95): lines it added and removed, web searches, and whether it
    /// could not price a model, which makes its own `totalCostUSD` partial.
    var linesAdded: Int? = nil
    var linesRemoved: Int? = nil
    var webSearches: Int? = nil
    var vendorCostPartial: Bool? = nil

    /// The transcript line of the model's last reply. Nil when it made none, or the record was not read for endings.
    var lastReplyLine: Int? = nil
    /// Latest positive finish, retained for historical counts after work resumes.
    /// Use `lastTurnEnding` to determine whether the current turn has ended.
    var finishedEnding: TurnEnding? = nil
    var lastPromptAt: Date? = nil
    var lastTurnStartedAt: Date? = nil
    /// The ending the session's last turn stopped on: its newest ending, when no reply of the model's follows it. A
    /// session that hit a limit on Tuesday and was picked up again on Wednesday did not stop on that limit — the same
    /// rule Live Runtime reads from a transcript's tail (`ProcessMonitor.conversationEnd`: the last record decides),
    /// here over the whole record. Nil when the current turn has no recorded ending.
    var lastTurnEnding: TurnEnding? {
        guard let last = ((endings ?? []) + [finishedEnding].compactMap { $0 }).max(by: { $0.record < $1.record }) else { return nil }
        if let reply = lastReplyLine, reply > last.record { return nil }
        if let prompt = lastPromptAt, let end = last.at, prompt > end { return nil }
        if let start = lastTurnStartedAt, let end = last.at, start > end { return nil }
        return last
    }

    // MARK: What the agent recorded changing (HANDOFF_PLAN T98)

    /// The files this session's edit tools changed, by absolute path: how often, how many lines, where, and the
    /// transcript line of the last record of each (`FileEditTally`). Counts and offsets only — never a patch.
    ///
    /// Nil is *not read*, never *nothing changed*: an agent whose edit records Herdway does not read, or a Codex
    /// rollout read from its end (L36). A session that was read and changed nothing holds an empty map.
    var fileEdits: [String: FileEditTally]? = nil
    /// Completed edit-shaped calls from tool names whose exact result format is not verified.
    var unverifiedFileTools: [String]? = nil
    /// Derived from the agent's recent sessions at each index pass; raw tallies remain available for recovery.
    var fileEditsUnread: Bool? = nil
    /// Files changed past the `FileEditLog.limit` the map keeps. Nil when none were.
    var fileEditsBeyondCap: Int? = nil
    /// Applied edit calls whose relative file paths have no recorded working folder. They establish a
    /// change, but cannot establish a distinct file count or a path to reveal or ask git about.
    var fileEditsUnplaced: Int? = nil
    /// Distinct files this session and every run it spawned changed, recomputed at the end of each index pass like
    /// `childUsage`. Nil when the session's own record was not read for edits; a child holds its own count.
    var filesChangedInTree: Int? = nil
    /// The tree's displayed file count is a minimum because a run's edits were unread or unlocated.
    var fileEditsIncompleteInTree: Bool? = nil

    /// Files with at least one applied change, as this record alone holds them; nil when it was not read for edits.
    var filesChanged: Int? {
        fileEditsUnread == true ? nil : fileEdits.map { max($0.values.filter(\.wasChanged).count + (fileEditsBeyondCap ?? 0), (fileEditsUnplaced ?? 0) > 0 ? 1 : 0) }
    }
    var editSummary: EditSummary? { fileEditsUnread == true ? nil : fileEdits.map(EditSummary.init) }
    /// Whether Herdway reads this agent's edit records, independently of its turn endings.
    var editsAreRead: Bool { FileEditCoverage.agents.contains(agent) }

    /// The kinds this session ended turns on, counted. Empty for a session that ended none, or was not read.
    var endingCounts: [TurnEnding.Kind: Int] {
        var out: [TurnEnding.Kind: Int] = [:]
        for e in endings ?? [] { out[e.kind, default: 0] += 1 }
        return out
    }
    /// Antigravity's step databases can establish endings and commands. Its encrypted summaries cannot.
    var recordsAreRead: Bool { agent == .claude || agent == .codex || (agent == .antigravity && endings != nil) }

    var totalImageResults: Int { toolResultImages.values.reduce(0, +) }
    var totalImageTokens: Int { toolResultImageTokens.values.reduce(0, +) }

    // MARK: Sub-agent and workflow runs
    //
    // Claude Code writes each spawned agent to `<project>/<session>/subagents/agent-<id>.jsonl`, or
    // `<session>/subagents/workflows/wf_<run>/agent-<id>.jsonl` for a Workflow script. Codex writes each child
    // thread as its own rollout carrying `parent_thread_id`. These are real requests against the same account,
    // so they are indexed as records of their own and also rolled up onto the session that spawned them.

    /// The session that spawned this run; nil for a top-level session.
    var parentSessionId: String? = nil
    /// A branch is its own conversation; it is never rolled into its source’s usage.
    var branchedFrom: SessionOrigin? = nil
    /// From Claude Code's `<name>.meta.json` sidecar ("workflow-subagent", "general-purpose", "Explore",
    /// "fork", …) or Codex's `thread_source` ("subagent", "guardian_review").
    var agentType: String? = nil
    /// 1 for a child of the main session, 2 for a child of a child.
    var spawnDepth: Int? = nil
    /// `wf_…` when the run came from a Workflow script.
    var workflowRunId: String? = nil
    /// The throwaway git worktree a run was given, when it had one. Such a run's `cwd` is not a project.
    var worktreePath: String? = nil
    /// Usage of every indexed descendant, recomputed at the end of each index pass. Zero on a child.
    var childUsage: TokenUsage = TokenUsage()
    var childUsageUnrecorded = 0
    var childUsagePartial = 0
    /// nil when at least one descendant ran on a model outside the price table.
    var childCost: Double? = nil
    var childCount: Int = 0
    /// Codex replays a parent thread's whole history into a child's cumulative counter when the thread runs in
    /// `legacy` history mode. Those tokens were billed to the parent and are excluded from `usage`; this is how
    /// many, so the difference from Codex's own display can be explained rather than argued about.
    var replayedTokens: Int = 0

    /// The agent's own published total for this session, when it writes one. Claude Code 2.1.257 records a
    /// `cost-state` line in the transcript whose `totalCostUSD` is byte-identical to `~/.claude.json`'s
    /// `lastCost`, and it already includes every run the session spawned. Where it exists it is the number to
    /// show: a transcript-derived total cannot match it, because sub-agent transcripts record `output_tokens`
    /// as a mid-stream snapshot and lose 41 % of the spawned output, and because the small `haiku` requests
    /// Claude Code makes on the side are written to no transcript at all.
    var vendorCostUSD: Double? = nil
    /// Requests of this Codex thread that ran in the Fast tier (`service_tier: "priority"`), priced at twice the API
    /// rate in `costEstimate`; nil when none did or the rollout was not read in full. Optional so a cache written
    /// before it existed still decodes.
    var fastTierRequests: Int? = nil
    /// This Claude Code session's requests by what their own `usage` block says they ran as (HANDOFF_PLAN T103;
    /// `RequestTierTally`): `speed: "fast"`, and `service_tier: "priority"` or `"batch"`. Counted per request, never per
    /// record. nil when no request of the session named the key — `speed` is only on the record written after a
    /// response ended, so a run that never wrote one names none — and 0 when they named it and none said so: "not
    /// recorded" and "none" are different facts, and every surface says which. Optional, so a cache written before
    /// they existed still decodes.
    var fastRequests: Int? = nil
    var priorityRequests: Int? = nil
    var batchRequests: Int? = nil
    /// Requests that named a `speed` at all: what `fastRequests` is a share of. nil exactly when that is.
    var speedRequests: Int? = nil
    /// Fast requests on a model no vendor page prices in fast mode, which is why `costEstimate` is nil; and requests
    /// held to US-only inference (`inference_geo: "us"`), priced at 1.1 times the rate. nil when there were none.
    var fastUnpricedRequests: Int? = nil
    var usInferenceRequests: Int? = nil
    /// Per-model totals from the same record, which is the only place the missing tokens are visible.
    ///
    /// `cost-state` reports one `cacheCreationInputTokens` figure and does not say how it splits between the
    /// 5-minute and 1-hour tiers, so the whole of it lands in `cacheWrite5m`. The total is exact; that one
    /// split is not, and nothing prices this value — the vendor's own `totalCostUSD` is used for that.
    var vendorUsage: TokenUsage? = nil

    /// The cost to show, and where it came from.
    enum CostSource: String, Codable, Sendable {
        case vendor          // the agent's own published total, children included
        case estimated       // priced from this transcript at public API rates
        case lowerBound      // as above, but the session spawned runs whose output the agent under-records
        case unavailable
    }
    var costSource: CostSource {
        if vendorCostUSD != nil { return .vendor }
        guard costEstimate != nil else { return .unavailable }
        return childCount > 0 ? .lowerBound : .estimated
    }
    /// The session's cost including everything it spawned, from the best source available.
    var bestCost: Double? { vendorCostUSD ?? costWithChildren }
    var costSourceNote: String {
        switch costSource {
        case .vendor: "as recorded by \(agent.shortName) for this session, spawned runs included" + FastModeCopy.costClause(self, pricedHere: false)
        case .estimated: "estimated at public API rates" + fastTierClause + FastModeCopy.costClause(self, pricedHere: true)
        case .lowerBound: "estimated at public API rates; a lower bound, because \(agent.shortName) records only a partial output count for spawned runs" + fastTierClause + FastModeCopy.costClause(self, pricedHere: true)
        case .unavailable: FastModeCopy.unpricedNote(self) ?? "no price for this model"
        }
    }

    /// "; 312 requests ran in the Fast tier, at twice the API rate" — said wherever the estimate is explained.
    private var fastTierClause: String {
        guard let n = fastTierRequests, n > 0 else { return "" }
        return "; \(Format.count(n, "request")) ran in the Fast tier, at twice the API rate"
    }

    var isChild: Bool { parentSessionId != nil }

    /// A run the agent opened and never used: no prompt, no model, no tokens, no turn, no tool call, and nothing
    /// spawned from it. 21 of this Mac's 1,015 top-level records on 2026-09-14 — drawn as "(untitled) ·
    /// 8 ms · $0" rows that carry no answer to any question the table is asked.
    ///
    /// The `transcriptFullyParsed` guard is the whole point of that flag, and it changes the count here:
    /// four Codex rollouts on this Mac have no model and no tokens *because Herdway read them from the tail*,
    /// and their transcripts are 18–48 KB. A record Herdway did not read is not a record the agent left
    /// empty, so those four stay in the table and only the 21 it did read are folded.
    var isEmptyRun: Bool {
        !transcriptPath.hasPrefix("db:") && transcriptFullyParsed && models.isEmpty && usage == TokenUsage()
            && userMessages == 0 && firstPrompt.isEmpty && turns == 0 && toolCalls.isEmpty && childCount == 0
            && (endings?.isEmpty ?? true)
    }

    /// The levels this session ran at, most-used first; ties broken by name so the order is stable.
    var effortRanking: [(level: String, requests: Int)] {
        effortByLevel.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
    }
    /// The level most of this session's requests ran at, or nil when none of them recorded one.
    var dominantEffort: String? { effortRanking.first?.level }
    /// True when the level changed while the session ran. 8 of this Mac's sessions did.
    var effortIsMixed: Bool { effortByLevel.count > 1 }
    /// "max", or "mixed · max 120, xhigh 5" when it changed. nil when the agent recorded no level at all,
    /// which is stated as "not recorded" rather than filled in from a settings file.
    var effortLabel: String? {
        guard let dominant = dominantEffort else { return nil }
        guard effortIsMixed else { return dominant }
        return "mixed · " + effortRanking.map { "\($0.level) \($0.requests)" }.joined(separator: ", ")
    }
    /// Requests (Claude) or turns (Codex) that carried a level.
    var effortRequests: Int { effortByLevel.values.reduce(0, +) }

    /// Whether `turns` is a count. A rollout read from its tail counts none of its turns, the OpenCode reader never
    /// has, and both leave it at zero — but a session that spent tokens took at least one, so a zero beside
    /// tokens is a count nobody made, not "no turns". The same distinction `usageAvailability` draws for the
    /// tokens themselves, and the rule `isEmptyRun` states: a record Herdway did not read is not a record the
    /// agent left empty. 1,621 of one Mac's 2,959 records read "0 turns" beside hundreds of millions of tokens.
    /// "Spent nothing, so took none" holds only for a reader that counts turns: an OpenCode row without tokens read
    /// "0" turns and "0 / 0" turns and prompts, counts its reader never makes.
    var turnsAreCounted: Bool { turns > 0 || (agent != .opencode && transcriptFullyParsed && usage.total == 0) }
    /// The Turns column's cell, and the inspector's "Turns / prompts".
    var turnsText: String { turnsAreCounted ? "\(turns)" : "—" }
    var turnsAndPromptsText: String { turnsAreCounted ? "\(turns) / \(userMessages)" : "not counted" }

    var usageWithChildren: TokenUsage { usage + childUsage }
    var effectiveUsageAvailability: UsageAvailability { usageAvailability ?? .complete }
    var usageIsComplete: Bool { effectiveUsageAvailability.isComplete }
    /// Whether any token counter stands behind `usageTotalText`: false exactly where it says "not recorded".
    var hasRecordedUsage: Bool { effectiveUsageAvailability.hasAny }
    /// The same for `usageWithChildrenText`: this session's counter or any spawned run's.
    var hasRecordedUsageWithChildren: Bool {
        childCount > 0 ? hasRecordedUsage || childCount > childUsageUnrecorded : hasRecordedUsage
    }
    /// Whether `usageTotalText`'s figure is short of the session's real usage: a counter that kept some fields only.
    var usageTotalIsPartial: Bool { effectiveUsageAvailability.isPartial }
    /// Whether `usageWithChildrenText`'s figure leaves something out: an unrecorded or partial run, or this session's own.
    var usageWithChildrenIsSubset: Bool {
        guard childCount > 0 else { return usageTotalIsPartial }
        return childUsageUnrecorded + childUsagePartial + (usageIsComplete ? 0 : 1) > 0
    }
    var usageTotalText: String {
        guard hasRecordedUsage else { return "not recorded" }
        return Format.tokens(usage.total) + (usageTotalIsPartial ? " (partial)" : "")
    }
    var usageWithChildrenText: String {
        guard childCount > 0 else { return usageTotalText }
        guard hasRecordedUsageWithChildren else { return "not recorded" }
        return Format.tokens(usageWithChildren.total) + (usageWithChildrenIsSubset ? " (recorded subset)" : "")
    }
    /// nil when this session or any descendant is unpriced — the same discipline as `costEstimate`.
    var costWithChildren: Double? {
        guard let own = costEstimate else { return nil }
        guard childCount > 0 else { return own }
        guard let children = childCost else { return nil }
        return own + children
    }

    var primaryModel: String? { models.first }
    var durationSeconds: TimeInterval? {
        guard let s = startedAt, let e = endedAt else { return nil }
        let elapsed = e.timeIntervalSince(s)
        // Sources can disagree or round one endpoint to a whole second. A reversed interval is unknown,
        // rather than negative time or a fabricated zero-length session.
        return elapsed.isFinite && elapsed >= 0 ? elapsed : nil
    }
    var mcpToolCalls: [String: Int] { toolCalls.filter { $0.key.hasPrefix("mcp__") } }
}

struct SessionIndex: Codable, Sendable {
    var sessions: [SessionRecord] = [] { didSet { offsets = RecordOffsets() } }
    var indexedAt: Date?
    /// Characters-to-tokens for tool results, measured from these sessions. Recomputed on every index pass.
    var toolCalibration = ToolTokenCalibration()
    var coverage: [AgentKind: SessionCoverage] = [:]
    var fileFingerprints: [String: String] = [:]   // transcriptPath -> "size:mtime"
    /// Provider-confirmed storage, including conversations outside the current history window. A trust
    /// entry alone must not turn these folders back into projects. Registered workspaces retire this evidence.
    var managedProjectPaths: Set<String> = []
    /// Last verified registry, plus registrations seen during a partial read. Nil until a scan has
    /// checked the registry, including caches written before this field existed.
    var registeredCodexProjectPaths: Set<String>?
    /// The window this index pass asked for, in days. `coverage` says how much of it each agent could
    /// actually supply; the two together are what makes a total that adds agents together a comparison.
    /// Kept on the index rather than read from the preferences, so it always describes the data on screen
    /// even when the setting has been changed and nothing has rescanned yet.
    var requestedHistoryDays: Int = 90
    /// `Pricing.tableVersion` the costs in `sessions` were computed with. A cache priced with an older table
    /// is re-indexed rather than shown, because a cached cost is a number the current table did not produce.
    var priceTableVersion: Int = 0

    /// The build of Herdway whose readers produced these records. A cache written by a different build is not
    /// adopted, because a record is only as good as the reader that built it and the fingerprint that keeps
    /// it — the source file's size and mtime — says nothing about that reader.
    ///
    /// Newly built indexes carry the current build. The empty UI placeholder has no producer yet.
    var builtBy: String

    /// What the cache audit has re-read and found since this index was first built — by this build, since a
    /// cache another build wrote is never adopted. See `SessionAudit`.
    var audit = SessionAuditLedger()

    /// When the pass that built this index began walking the agents' folders; nil for an index restored from
    /// disk until a pass of this process replaces it. A transcript written after this moment may not be in
    /// `sessions` yet, so nothing may conclude from the index that an agent made no requests after it — which
    /// is exactly what the quota cards' "not from this Mac" note concludes (`LocalActivity`).
    ///
    /// Not encoded, so the cache's shape is unchanged: a stamp from an earlier launch says nothing about what
    /// this launch's agents have written since.
    var scanStartedAt: Date? = nil

    /// Not encoded: it is derived from `sessions`, and `didSet` above drops it whenever those change.
    private enum CodingKeys: String, CodingKey {
        case sessions, indexedAt, toolCalibration, coverage, fileFingerprints, managedProjectPaths, registeredCodexProjectPaths, requestedHistoryDays, priceTableVersion, builtBy, audit
    }

    init(builtBy: String = CodeIdentity.buildFingerprint) { self.builtBy = builtBy }

    /// Tolerant of the two keys that arrived after the first caches were written. A synthesized decoder
    /// throws on a missing key whatever the property's default says (the `FixRecord` lesson), and a cache
    /// that fails to decode is a full re-index on every launch until someone notices.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessions = try c.decode([SessionRecord].self, forKey: .sessions)
        indexedAt = try c.decodeIfPresent(Date.self, forKey: .indexedAt)
        toolCalibration = try c.decodeIfPresent(ToolTokenCalibration.self, forKey: .toolCalibration) ?? ToolTokenCalibration()
        coverage = try c.decodeIfPresent([AgentKind: SessionCoverage].self, forKey: .coverage) ?? [:]
        fileFingerprints = try c.decodeIfPresent([String: String].self, forKey: .fileFingerprints) ?? [:]
        managedProjectPaths = try c.decodeIfPresent(Set<String>.self, forKey: .managedProjectPaths) ?? []
        registeredCodexProjectPaths = try c.decodeIfPresent(Set<String>.self, forKey: .registeredCodexProjectPaths)
        requestedHistoryDays = try c.decodeIfPresent(Int.self, forKey: .requestedHistoryDays) ?? 90
        priceTableVersion = try c.decodeIfPresent(Int.self, forKey: .priceTableVersion) ?? 0
        // "" for a file written before the stamp existed, which is a build that is not this one — exactly
        // what the gate in `SessionIndexer.adoptableCache` is for.
        builtBy = try c.decodeIfPresent(String.self, forKey: .builtBy) ?? ""
        audit = try c.decodeIfPresent(SessionAuditLedger.self, forKey: .audit) ?? SessionAuditLedger()
    }

    /// `id` → position in `sessions`, built at most once per version of the array.
    ///
    /// Shared between copies of the index on purpose: it is a pure function of `sessions`, and every copy that
    /// still holds the same array wants the same answer. A copy that changes the array gets a fresh box.
    private final class RecordOffsets: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: Int]?
        func offsets(_ records: [SessionRecord]) -> [String: Int] {
            lock.lock(); defer { lock.unlock() }
            if let map { return map }
            var m = [String: Int](minimumCapacity: records.count)
            for (i, r) in records.enumerated() where m[r.id] == nil { m[r.id] = i }
            map = m
            return m
        }
    }
    private var offsets = RecordOffsets()

    /// One record by id.
    ///
    /// This is what four of the five callers of the old `byId` wanted, and building a 3,364-entry dictionary of
    /// whole records to answer it was the most expensive thing the app did while idle: `SessionsView`'s body
    /// asked twice per render and the runtime sampler once per live session, every two seconds, each time
    /// copying every record in the index (2.4 MB and ~67,000 retain/release pairs a call).
    func record(id: String) -> SessionRecord? {
        guard let i = offsets.offsets(sessions)[id], i < sessions.count else { return nil }
        return sessions[i]
    }

    /// Every record keyed by id. Only for callers that need a mutable dictionary of the whole index; ask
    /// `record(id:)` for a lookup.
    var byId: [String: SessionRecord] { Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
}

struct SessionCoverage: Codable, Hashable, Sendable {
    var filesSeen = 0
    var filesIndexed = 0
    var filesSkipped = 0
    var errors = 0
    /// Sub-agent and workflow transcripts, counted separately so the Sessions header can say how many of the
    /// indexed files are runs the sessions spawned rather than sessions themselves.
    var childFilesSeen = 0
    var childFilesIndexed = 0
    var oldest: Date?
    var newest: Date?
    var note: String?
    /// True when the agent's own index could not be read and what stands here was built from less than the
    /// agent holds. `note` says what is missing. Kept as its own flag rather than read out of the note's text,
    /// because the Doctor, the Sessions header and the diagnostic report each need to *branch* on it: a number
    /// taken from a store Herdway could not read is not the same claim as one taken from a store that is empty.
    /// See `SQLite.ReadFailure` for the measurement that put this here.
    var storeUnreadable = false
    /// A readable Codex database returned no rows in the window while rollout file modification dates fell
    /// inside it. The fallback uses those file dates, which may describe a copied or touched older rollout.
    /// Optional so caches written before this field existed still decode and reach the build-identity gate.
    var storeWindowMismatch: Bool?
    /// A file-backed store could not be completely enumerated. Old records are held until a successful
    /// rescan, so its totals can be stale as well as incomplete. Optional for older cache compatibility.
    var sourceListingIncomplete: Bool?
    /// One or more listed transcript files refused a read. Cached records from those files are kept without
    /// fingerprints, so they are shown as potentially stale and retried on the next scan.
    var sourceReadIncomplete: Bool?
    /// What this scan's cache audit re-read for this agent and what it found; nil when it re-read none of
    /// this agent's records. Optional for the same reason as the three flags above. See `SessionAudit`.
    var audit: SessionAuditCoverage?

    /// What kept the store from being read in full, in a few words, or nil when nothing did: the states
    /// `OverviewSourceHealth` calls incomplete, in the order the scan's phase line names them, and a bare error
    /// count, which is a file that could not be read. Only a store read in full can be said to hold nothing.
    var readShortfall: String? {
        if storeUnreadable { return "store could not be read" }
        if storeWindowMismatch == true { return "database and rollout dates disagree" }
        if sourceListingIncomplete == true { return "folders could not all be listed" }
        if sourceReadIncomplete == true || errors > 0 { return "files could not all be read" }
        return nil
    }

    // MARK: How deep the agent's own store goes
    //
    // `oldest` is the oldest record Herdway indexed, which is bounded by the window it asked for. These say
    // what the agent itself still holds, which is the different — and, for a number that adds two agents
    // together, the deciding — question: Claude Code deletes its transcripts after `cleanupPeriodDays` while
    // Codex keeps its rollouts indefinitely, so a "last 90 days" total was 30 days of one and 90 of the other.

    /// The oldest record still in the agent's store, whatever window Herdway asked for. For file-backed stores
    /// this is a modification time, which is also what the agent's own deletion goes by.
    var storeOldest: Date?
    /// Records in the store older than the window: counted while walking, never parsed. Zero means the window
    /// reached the end of the store. Counts the same population as `filesSeen` plus `childFilesSeen` — for
    /// Claude Code the transcripts *and* the spawned-run transcripts nested under them, which outnumber the
    /// sessions 1,565 to 376 here, so leaving them out would have made the same word mean a different set
    /// per agent on the one card whose purpose is cross-agent comparability.
    var recordsOutsideWindow = 0
    /// Records inside the window that Herdway read only in part: Codex rollouts older than 14 days or above
    /// 60 MB. They carry no per-turn detail, so any count taken from that detail has to state them rather
    /// than let them fall into "the agent recorded nothing".
    var recordsPartiallyRead = 0
    /// The agent's own history retention in days, where it publishes a setting for it. After this it deletes
    /// its own history, so no window Herdway asks for can contain more of it than this.
    var retentionDays: Int?
    /// The file and key that set `retentionDays`, for a sentence that names it — and the file the Doctor's
    /// "Keep transcripts" fix writes, so the value it raises is the one Claude Code reads.
    var retentionSource: String?
    /// True when nothing sets the retention and `retentionDays` is the agent's documented default.
    var retentionIsDefault = false

    /// True when something here carries a date to measure a depth from. A store whose timestamps Herdway
    /// cannot read has no depth at all, and "45 sessions, no dates" is the only honest thing to say about it.
    var hasDatedRecords: Bool { oldest != nil || storeOldest != nil }

    /// How far back the agent's own store reaches, in whole days.
    func storeDepthDays(now: Date = Date()) -> Int? {
        guard let o = storeOldest ?? oldest else { return nil }
        return max(0, (now.timeIntervalSince(o) / 86_400).rounded().clampedInt)
    }

    /// Days of a requested window this agent can actually cover.
    ///
    /// Bounded by its retention, not by when the user started using it: an agent whose store begins two days
    /// ago has nothing missing from a 90-day window, while one that deletes after 30 days is missing 60 of
    /// them no matter how long it has been installed.
    func coverableDays(requested: Int) -> Int? {
        guard hasDatedRecords else { return nil }
        guard let r = retentionDays else { return requested }
        return Swift.min(requested, r)
    }
}

struct ProjectAgentUsage: Codable, Hashable, Sendable {
    var sessions = 0
    /// Sub-agent and workflow runs those sessions spawned. Their tokens are already in `usage`.
    var childRuns = 0
    var lastUsed: Date?
    var usage = TokenUsage()
    var usageUnrecorded = 0
    var usagePartial = 0
    var usageRecorded = 0
    var usageText: String {
        guard usageRecorded > 0 else { return "tokens not recorded" }
        let qualifier = usageUnrecorded + usagePartial > 0 ? " recorded subset" : ""
        return Format.tokens(usage.total) + qualifier + " tokens"
    }
    var costEstimate: Double = 0
    /// Sessions of this agent in this project that carry no estimate at all — a model outside the price table, or
    /// an agent that records no tokens — and that were more than an empty run. `costEstimate` sums only the rest,
    /// so beside a count of them it is a floor, and with nothing else it is no figure: "$0 est." over twelve
    /// sessions on an unpriced model said the project had cost nothing.
    var costUnpriced = 0
    var costPriced = 0
    /// The cost clause of the agent tile, or nil when there is nothing to say (no sessions in the window).
    var costText: String? {
        switch (costPriced, costUnpriced) {
        case (0, 0): return nil
        case (0, let n): return "no estimate (\(n) unpriced)"
        case (_, 0): return "\(Format.usd(costEstimate)) est."
        case (_, let n): return "\(Format.usd(costEstimate))+ est. (\(n) unpriced)"
        }
    }
    var costRecorded: Double?
    var trusted: Bool?
    var firstTurnContextMedian: Int?
}

struct ProjectRecord: Identifiable, Codable, Hashable, Sendable {
    var id: String { path }
    var path: String
    var name: String
    var exists: Bool
    var isGitRepo: Bool
    var agents: [AgentKind: ProjectAgentUsage]
    var localSkillCount: Int
    var localAgentCount: Int
    var localCommandCount: Int
    var localHookCount: Int
    var localMCPCount: Int
    var instructionFileCount: Int
    var hasProjectMCPJson: Bool
    var lastUsed: Date?
    /// Files in this project the scan could not read within its deadline; each one is a file some agent still
    /// loads and Herdway cannot account for.
    var unreadableFiles: [String] = []

    var displayPath: String { FS.abbreviate(path) }
    /// Under macOS's per-user temporary folder or `/tmp`. Matched as whole leading folders: a `/T/` anywhere
    /// in the path took `/Volumes/T/app` for a scratch folder, and a bare `/tmp` prefix took `/tmpfs/x`.
    var isTemporary: Bool { Self.isTemporary(path: path) }

    static func isTemporary(path: String) -> Bool {
        ["/var/folders", "/private/var/folders", "/tmp", "/private/tmp"].contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}

enum FindingSeverity: String, Codable, Sendable, Comparable, CaseIterable {
    case info, low, medium, high, critical
    private var rank: Int { switch self { case .info: 0; case .low: 1; case .medium: 2; case .high: 3; case .critical: 4 } }
    static func < (a: FindingSeverity, b: FindingSeverity) -> Bool { a.rank < b.rank }
    var label: String { HerdwayL10n.string(rawValue.capitalized) }
}

enum FindingCategory: String, Codable, Sendable, CaseIterable {
    case context, performance, disk, hygiene, config, security
    var label: String {
        switch self {
        case .context: HerdwayL10n.string("Context budget")
        case .performance: HerdwayL10n.string("Performance")
        case .disk: HerdwayL10n.string("Disk")
        case .hygiene: HerdwayL10n.string("Hygiene")
        case .config: HerdwayL10n.string("Configuration")
        case .security: HerdwayL10n.string("Security")
        }
    }
    var symbol: String {
        switch self {
        case .context: "square.stack.3d.up"
        case .performance: "speedometer"
        case .disk: "internaldrive"
        case .hygiene: "sparkles"
        case .config: "slider.horizontal.3"
        case .security: "lock.shield"
        }
    }
}

enum AntigravitySwitch: String, Codable, Hashable, Sendable {
    case plugin, hook, mcp
    var collection: String? {
        switch self { case .plugin: "plugins"; case .mcp: "mcpServers"; case .hook: nil }
    }
    var filename: String {
        switch self { case .plugin: "config.json"; case .mcp: "mcp_config.json"; case .hook: "hooks.json" }
    }
}

enum FixKind: Codable, Hashable, Sendable {
    case antigravitySwitch(file: String, component: AntigravitySwitch, name: String, enabled: Bool)
    case reveal(path: String)
    case openInEditor(path: String)
    case trash(path: String)
    case trashMany(paths: [String])
    case claudeSetting(file: String, key: String, jsonValue: String)
    case claudeSkillOverride(name: String, mode: String)
    case claudePluginEnabled(identifier: String, enabled: Bool)
    case claudeMCPDisabled(settingsFile: String, key: String, name: String, disabled: Bool)
    /// Add one allow rule — `Bash(npm test *)`, escaped as Claude Code escapes it — to `permissions.allow` in a project's
    /// `.claude/settings.local.json`: the file and the spelling Claude Code's own "don't ask again" writes (RECORD_PLAN T93).
    case claudePermissionAllow(settingsFile: String, rule: String)
    case codexMCPEnabled(name: String, enabled: Bool)
    case codexSkillEnabled(path: String, enabled: Bool)
    case codexSetKey(table: String, key: String, literal: String)
    case copyCommand(command: String)
    case openURL(url: String)
    /// Send SIGTERM to a process. `command` is re-checked against `ps` before the signal so a reused PID is never hit.
    case terminateProcess(pid: Int32, command: String)
    case terminateProcesses(pids: [Int32], commands: [String])
    /// Replace a file's contents (backup first). Used for the `@AGENTS.md` bridge.
    case writeFile(path: String, contents: String)
    /// Give Claude Code a project's `.agents/skills/<name>` folders: one relative link each, `.claude/skills/<name>` →
    /// `../../.agents/skills/<name>`, listed in the repository's own `.git/info/exclude` (`SkillLinks`). Undo removes the links.
    case linkSkills(project: String, names: [String])
    /// Open Sessions on exactly these sessions, by record id — the Doctor's bypass card's "Open those sessions"
    /// (RECORD_PLAN §4). Navigation only: nothing on disk changes and nothing is recorded.
    case openSessions(ids: [String], label: String)
    /// Copy a handoff note for one session, by record id (HANDOFF_PLAN T101): its own words and records, to the
    /// pasteboard. Nothing on disk changes and nothing is recorded.
    case copyHandoffNote(session: String)
}

struct FixAction: Identifiable, Codable, Hashable, Sendable {
    var id: String { label + "|" + String(describing: kind) }
    var label: String
    var kind: FixKind
    var destructive: Bool = false
    /// What the preview says this does, when the finding knows more than the fix kind does — a retention change
    /// states its disk cost at this Mac's rate. Nil uses `FixPlanner.effect(for:)`.
    var effect: String? = nil
    /// Scope recorded by the producer of a project configuration edit.
    var projectPath: String? = nil
    /// The directory the scanner approved for this single-item cleanup.
    var cleanupLocation: CleanupLocation? = nil
}

struct DoctorFinding: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var severity: FindingSeverity
    var category: FindingCategory
    var agent: AgentKind?
    var title: String
    var detail: String
    var evidence: [String]
    var paths: [String]
    var fixes: [FixAction]
    var reclaimBytes: Int64?
    /// The numbers this finding is about, so a fix applied from its card knows what to re-measure. Defaulted
    /// and declared last, so every existing construction site keeps compiling.
    var metrics: [FixMetric] = []
    /// A key shared by findings that report one cause. Set only where the cause is measured, never inferred:
    /// two findings share it when the same fact produced both, not when they merely look alike.
    var cause: String?
    /// The header such a card shows, identical on every member.
    var causeTitle: String?
    /// A named boundary on Herdway's ability to act. Optional for previously encoded findings.
    var limitation: FindingLimitation? = nil

    /// Findings that report one cause, gathered into one card.
    ///
    /// A pure partition: `grouped(f).flatMap(\.findings)` contains every finding exactly once, so nothing
    /// computed over the array — the severity chips, the reclaimable total, the per-category count — can
    /// change. Only the number of cards does. It is a permutation, not element-for-element: members of one
    /// cause are gathered at the position of the first of them, so findings between them move.
    static func grouped(_ findings: [DoctorFinding]) -> [FindingGroup] {
        var order: [String] = []
        var byKey: [String: [DoctorFinding]] = [:]
        for f in findings {
            let key = f.cause ?? "solo|\(f.id)"
            if byKey[key] == nil { order.append(key) }
            byKey[key, default: []].append(f)
        }
        return order.compactMap { key in
            guard let members = byKey[key], !members.isEmpty else { return nil }
            // The first member's id, whether grouped or not, so a card's expansion survives its group
            // forming or dissolving as a filter changes.
            return FindingGroup(id: members[0].id, findings: members)
        }
    }

    /// Bytes a set of findings offers to free, each path counted once: the per-file stray findings and the
    /// batch that gathers them name the same files, and summing every finding's figure counted those twice.
    ///
    /// The narrowest finding first, rather than the order they arrive in. The rule has always been "a per-file
    /// finding is counted and the batch that gathers it is the one skipped", and the caller's order used to
    /// decide it — but the Doctor sorts by severity before anything reads this, and a stray whose reason
    /// begins "Abandoned" is `.low` while one that begins "Backup" is `.info`. The `.low` batch therefore
    /// arrived *before* the `.info` per-file findings it gathers: the batch was counted, its paths were marked
    /// seen, and those findings were then dropped as duplicates of a batch that had itself been skipped for
    /// overlapping the `.low` ones. Their bytes were in neither number — 745,036 of them on this Mac
    /// (2026-09-08), the eight `.info` backup leftovers, against a 3.63 GB total. Sorting here makes the
    /// answer the same in every order, which is what the rule was always meant to say.
    static func reclaimableBytes(of findings: [DoctorFinding]) -> Int64 {
        var seen = Set<String>()
        var total: Int64 = 0
        for f in findings.sorted(by: { ($0.paths.count, $0.id) < ($1.paths.count, $1.id) }) {
            guard let bytes = f.reclaimBytes else { continue }
            if f.paths.isEmpty || f.paths.allSatisfy({ !seen.contains($0) }) { total += bytes }
            seen.formUnion(f.paths)
        }
        return total
    }
}

/// One card: a single finding, or several that share a cause.
///
/// A group of one keeps the finding's own id, so expansion state — a `Set<String>` keyed by finding id —
/// survives a finding gaining or losing a cause.
struct FindingGroup: Identifiable, Hashable, Sendable {
    var id: String
    var findings: [DoctorFinding]
    var isGrouped: Bool { findings.count > 1 }
    var severity: FindingSeverity { findings.map(\.severity).max() ?? .info }
    var title: String { isGrouped ? (findings[0].causeTitle ?? findings[0].title) : findings[0].title }
    var detail: String { findings[0].detail }
    /// Nil when the members do not agree: a card headed by one agent's badge over another agent's rows
    /// asserts something none of them said.
    var agent: AgentKind? {
        let agents = Set(findings.map(\.agent))
        return agents.count == 1 ? agents.first ?? nil : nil
    }
    var severitiesDiffer: Bool { Set(findings.map(\.severity)).count > 1 }
}

struct SecurityFinding: Identifiable, Codable, Hashable, Sendable {
    var id: String { "\(file)|\(line)|\(rule)" }
    var severity: FindingSeverity
    var rule: String
    var title: String
    var file: String
    var line: Int
    var excerpt: String
}

enum ProcessRole: String, Codable, Sendable { case agent, mcpServer, subprocess, helper, unknown }

struct LiveProcess: Identifiable, Codable, Hashable, Sendable {
    var id: Int32 { pid }
    var pid: Int32
    var ppid: Int32
    var cpuPercent: Double
    var rssBytes: Int64
    var elapsedSeconds: TimeInterval
    var command: String
    var executable: String
    var agent: AgentKind?
    var role: ProcessRole
    var matchedMCPServer: String?
    var children: [Int32]
    var depth: Int
    /// True when the process looks like an MCP server but its parent agent is gone (re-parented to launchd).
    var isOrphan: Bool = false
    /// The process's own argv as the kernel holds it (`NativeProcessSampler`), so an argument that contains a space
    /// is still one argument. Nil for a row read through `ps`, which joins argv with spaces into `command`.
    var arguments: [String]? = nil
}

struct LiveSession: Identifiable, Codable, Hashable, Sendable {
    /// With the process: two terminals can resume one session (`claude --resume <id>` twice), and two rows with
    /// one id in a `ForEach` leave SwiftUI to drop or repeat one of them.
    var id: String { "\(agent.rawValue)|\(sessionId)" + (pid.map { "|\($0)" } ?? "") }
    var agent: AgentKind
    var sessionId: String
    var pid: Int32?
    var name: String
    var cwd: String
    var projectAssociation: ProjectAssociation? = nil
    var status: String
    var startedAt: Date?
    var version: String?
    var transcriptPath: String?
    var contextTokens: Int?
    var contextWindow: Int?
    var usage: TokenUsage?
    var costEstimate: Double?
    var lastActivity: Date?
    var model: String?
    var isProcessAlive: Bool
    /// The context reading came from a compaction marker: the history Codex kept, before this turn adds to it.
    /// Decoded as `false` for a snapshot written before the field existed.
    var contextJustCompacted = false
    /// The last requests' context sizes, oldest first, for the card's sparkline. Seeded from the transcript
    /// tail the sampler already reads and appended to as the session runs, so the shape grows past what one
    /// tail can hold. Capped by the monitor that fills it.
    var contextSeries: [Int] = []
    /// True while the series begins where the tail began rather than where the session did, which is the
    /// caption the card prints under it.
    var contextSeriesFromTail = true
    /// What the agent itself recorded about the turn: working, waiting for the person, or ready. Nil for an
    /// agent that records none Herdway reads, which is every agent but Claude Code and Codex — and for those two
    /// when the record is missing or says something this build does not know. See `LiveState`.
    var turn: LiveTurn?
    /// Claude Code's own recap of the pause the session is in, from the transcript tail the sampler already reads
    /// (`RecapReader`, RECORD_PLAN T96). Nil for every other agent, and when the newest recap is older than the person's
    /// last prompt. A surface shows it only while the session is Ready or Waiting (`shownRecap`).
    var recap: LiveRecap? = nil
    /// The app the session's process runs inside — Terminal, an editor, the agent's own desktop app — so a card
    /// and a notice can bring it forward. Filled in by the model after a sample, from the process's ancestors;
    /// nil when there is no such app (tmux, ssh) or the process is not known.
    var hostApp: LiveHostApp?
    /// A run another session spawned — a Codex sub-agent thread, which takes a writer lock of its own. It is
    /// listed like any other; its turns are its parent's business and are never announced.
    var spawned: Bool?
    /// The wait now showing began while a turn was running, as Herdway watched it (`LiveWatch`): written by the
    /// model after a sample, like `hostApp`. It is what tells Claude Code's "dialog open" — the same word for a
    /// dialog the person opened and for one that paused the agent mid-turn — apart. Nil when Herdway did not see
    /// the wait begin.
    var parentSessionId: String? = nil
    var checkoutPath: String? = nil
    var agentSurface: String? = nil
    var waitStoppedWork: Bool?
}

/// The regular (Dock-visible) app above a live session's process.
struct LiveHostApp: Codable, Hashable, Sendable {
    var pid: Int32
    /// The app's own name as macOS shows it: "Terminal", "Ghostty", "Code", "ChatGPT".
    var name: String
    /// Where its bundle is, when macOS says: what is opened to bring it forward.
    var bundlePath: String?
    /// The app's bundle identifier, when it has one.
    var bundleID: String?

    /// Whether having this app in front means its person is with the session: a terminal, or the agent's own
    /// desktop app, where the session is what the window is for. An editor is not — its window is in front all
    /// day while the agent runs in a panel that may be hidden — and neither is an app this list does not know.
    /// Matched on the identifier, so a renamed copy still counts and another app with the same name does not.
    var keepsSessionInView: Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return Self.sessionApps.contains { id == $0 || id.hasPrefix($0 + ".") }
    }

    /// Terminal emulators and the agents' desktop apps, lower-cased. Read from the apps installed on this Mac on
    /// 2026-10-04 for Terminal, iTerm2 and Codex's desktop app (`/Applications/ChatGPT.app` declares
    /// `com.openai.codex`); the others are the identifiers their publishers ship and were not installed here to
    /// check. An app missing from the list is simply treated as an editor is: its notices are not held back.
    static let sessionApps: [String] = [
        "com.apple.terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.warp-stable", "dev.warp.warp",
        "net.kovidgoyal.kitty", "com.github.wez.wezterm", "org.alacritty", "io.alacritty", "co.zeit.hyper", "org.tabby",
        "com.openai.chat", "com.openai.codex", "com.anthropic.claudefordesktop",
    ]
}

/// The state of a live session's turn, as its agent wrote it down.
///
/// Claude Code keeps it in the session file it writes for every running process
/// (`~/.claude/sessions/<pid>.json`: `status`, `waitingFor`, `statusUpdatedAt`); Codex writes the start and the
/// end of each turn into the thread's rollout (`task_started`, `task_complete`, `turn_aborted`). Both were read
/// on 2026-10-04 — the 2.1.287 binary and this Mac's own files — and are recorded in docs/LIVE_PLAN.md §7.
/// Nothing here is inferred from silence: a state is either what the agent wrote or absent.
struct LiveTurn: Codable, Hashable, Sendable {
    enum Phase: String, Codable, Sendable {
        /// A turn is running.
        case working
        /// The agent has stopped for the person: a permission prompt, a question, an open dialog.
        case waiting
        /// No turn is running and nothing is being asked. The prompt is the person's.
        case ready
    }
    var finished: Bool? = nil
    var phase: Phase
    /// When the agent entered this state, by its own clock. Nil when it wrote no time Herdway can use.
    var since: Date?
    /// Claude Code's own word for what it waits on ("permission prompt", "input needed", "dialog open"…),
    /// kept verbatim so a value this build has never seen is still shown rather than renamed. Only while waiting.
    var waitingFor: String?
    /// How long the turn that just ended ran, where the agent recorded it (Codex's `duration_ms`). Only when
    /// ready. Claude Code records no such number in the session file, so a Claude turn's length is known only
    /// when Herdway watched it start (`LiveWatch`).
    var ranFor: TimeInterval?
    /// The person stopped the turn: Codex's `turn_aborted` with the reason `interrupted`, or the interruption
    /// record Claude Code writes when Escape is pressed.
    var interrupted: Bool = false
    /// The agent's own word for why the turn that just ended did not finish, when it wrote one: `codex_error_info`
    /// on a Codex `task_complete` (`usage_limit_exceeded`, `server_overloaded`…), a `turn_aborted` reason other
    /// than the person's own, or the `error` on the API-error record a Claude transcript ends with. Only when
    /// ready. 76 of this Mac's 909 completed Codex turns carry one, and 54 of those ran three minutes or more —
    /// "finished" would have been the wrong word for every one of them.
    var problem: String?
    /// The agent's own id for the turn, where it stamps one (Codex's `turn_id`), so a notice is said once per
    /// turn however many samples see it.
    var turnID: String?
}

/// Claude Code's recap of what happened while its person was away: the newest `away_summary` record no prompt of
/// theirs follows (`RecapReader`, RECORD_PLAN T96). The agent's text, shown labelled as Claude Code's (`RecapCopy`).
///
/// Never written anywhere by Herdway (RECORD_PLAN §3 rule 4). Nothing stores a `LiveSession` today — checked 2026-10-09:
/// no encoder in the app takes a `RuntimeSnapshot`, a `LiveSession` or a `LiveTurn`, and the ready file and the
/// diagnostic report print counts — and a recap encodes as `null` so that stays true if a snapshot is ever kept: the
/// synthesized `encodeIfPresent` of `LiveSession` writes `"recap":null`, which decodes as no recap.
struct LiveRecap: Codable, Hashable, Sendable {
    /// Claude Code's words, with only its trailing " (disable recaps in /config)" taken off (`RecapReader.configNote`).
    var text: String
    /// When Claude Code wrote it: the record's `timestamp`. Nil when the record carries none Herdway can read.
    var at: Date?

    init(text: String, at: Date?) {
        self.text = text
        self.at = at
    }

    private enum CodingKeys: String, CodingKey { case text, at }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encodeNil()
    }

    /// Reads one written by something other than Herdway. Herdway's own encoding is `null`, which never reaches here.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(text: try c.decode(String.self, forKey: .text), at: try c.decodeIfPresent(Date.self, forKey: .at))
    }
}

struct RuntimeSnapshot: Codable, Sendable {
    var processes: [LiveProcess] = []
    var liveSessions: [LiveSession] = []
    /// MCP-looking processes whose parent agent has exited (see `ProcessMonitor.orphans`).
    var orphans: [LiveProcess] = []
    var sampledAt: Date?
    /// When the orphan list was last derived, which is not when this snapshot was taken.
    ///
    /// Finding an orphan means looking at every process on the Mac; the agent trees are sixteen rows. Round 5
    /// separated the two cadences — the trees every two seconds, the whole machine every ten — so a screen
    /// that reports an orphan has to say which of the two clocks its answer came from. Nil until the first
    /// full pass.
    var orphansSampledAt: Date?
    var totalCPU: Double { processes.reduce(0) { $0 + $1.cpuPercent } }
    var totalRSS: Int64 { processes.reduce(0) { $0 + $1.rssBytes } }
    var orphanRSS: Int64 { orphans.reduce(0) { $0 + $1.rssBytes } }
}

/// One rate-limit window as the agent itself cached it. Herdway mirrors the number; it cannot change it.
struct QuotaWindow: Identifiable, Codable, Hashable, Sendable {
    /// Identity within one agent. `label` alone stopped being unique the moment every cached window is shown:
    /// the all-models weekly and the model-scoped weekly are both weeklies, and this account has two Codex
    /// limit families that both publish one. Duplicate ids silently drop rows from a SwiftUI `ForEach` and
    /// collide as Doctor finding ids, so the vendor's own discriminator goes in `key`.
    var id: String { "\(agent.rawValue)|\(key.isEmpty ? label : key)" }
    var agent: AgentKind
    var label: String              // "5-hour", "7-day", "7-day · Fable", "Weekly"
    var usedPercent: Double
    var resetsAt: Date?
    var windowSeconds: TimeInterval?
    var fetchedAt: Date?
    var plan: String?
    var source: String             // file the number came from
    var note: String?

    // Everything below arrived with the vendors' newer cache formats and carries a default, so the three
    // construction sites in `QuotaReader` stay valid and an older decoded snapshot still loads.

    /// The vendor's own discriminator: Claude's `limits[].kind` (plus the scope), Codex's `limit_id` and window.
    var key: String = ""
    /// `is_active` in Claude's `limits` array: the window the vendor says is currently binding. Tonight that is
    /// the model-scoped weekly, nine points above the all-models one the card used to show alone.
    var isActive: Bool = false
    /// The vendor's severity string ("normal", …), where it publishes one. Preferred over a threshold Herdway
    /// invented, because only the vendor knows what its own limit considers serious.
    var vendorSeverity: String?
    /// What the window is scoped to, when it is scoped to anything: a model display name ("Fable").
    var scopeLabel: String?
    /// Codex's `limit_name` — the limit family, e.g. "GPT-5.3-Codex-Spark". Two families are live here.
    var limitName: String?
    /// Codex `credits`: the balance is a string in the rollout, not a number.
    var creditsBalance: String?
    var creditsUnlimited: Bool?
    var spendControlReached: Bool?

    /// The agent supplied a reset timestamp Herdway could not use. The live balance remains readable.
    var hasInvalidResetTimestamp: Bool? = nil

    var windowStart: Date? {
        guard let r = resetsAt, let w = windowSeconds else { return nil }
        return r.addingTimeInterval(-w)
    }

    /// What this window states as *spent*, in whole percentage points.
    ///
    /// One property, because two surfaces print it and they rounded it differently: the Doctor's finding title
    /// took `usedPercent.clampedInt`, which truncates, and the Overview's verdict sentence took
    /// `usedPercent.rounded().clampedInt`, which does not — so one window at one instant was "95 % used" in the
    /// finding and "96 % spent" in the sentence above it.
    ///
    /// Rounded *up*, so it is the exact complement of what the card shows as left: `QuotaReading.percentLabel`
    /// floors `100 − usedPercent`, and `ceil(u) + floor(100 − u) = 100` for every u. At 95.7 the card says
    /// "4% left" and both of the other two now say 96 % spent.
    ///
    /// Past 100 there is nothing left for it to complement — the card says 0 — and rounding up only overstated
    /// the overage: a vendor's 104.2 read "105% spent". There it rounds to the nearest point.
    var usedPercentWhole: Int { Self.wholeSpent(usedPercent) }

    /// `usedPercentWhole` for a percentage read anywhere else — a history sample the quota ⓘ quotes — so the same
    /// reading prints the same integer there too.
    static func wholeSpent(_ usedPercent: Double) -> Int { (usedPercent > 100 ? usedPercent.rounded() : usedPercent.rounded(.up)).clampedInt }

    /// The window's own reset time has passed, so its percentage describes a period that has already ended.
    var hasReset: Bool { resetsAt.map { $0 <= Date() } ?? false }

    /// True when the number counts only part of what runs against the account — a model-scoped window. Herdway
    /// cannot tell which of its indexed sessions counted against such a window, and says so rather than
    /// implying the session list beneath it is the scoped list.
    var isScoped: Bool { scopeLabel != nil }

    /// Severity for the Doctor and the card. The vendor's own word raises it to what the word says — "warning" at 10 %
    /// is a medium finding — and the percentage counts whatever the word, as `QuotaRunway` has it: a window at 97 %
    /// with the vendor's "warning" was "Nearly used up" on the runway and only medium here, and a lower level than
    /// the same window carries with no word at all, so the card, the notice and the Doctor told three stories.
    var severity: FindingSeverity {
        let byPercent: FindingSeverity = usedPercent >= 95 ? .high : usedPercent >= 80 ? .medium : .info
        let byVendor: FindingSeverity
        switch vendorSeverity?.lowercased() {
        case "critical", "exceeded", "blocked": byVendor = .critical
        case "high", "severe": byVendor = .high
        case "warning", "warn", "elevated": byVendor = .medium
        default: byVendor = .info
        }
        return max(byVendor, byPercent)
    }

    /// What to show beside the label: the scope or limit family, when there is one.
    var qualifier: String? { scopeLabel ?? limitName }
}

extension QuotaWindow {
    var quotaPierWindow: QuotaPierKit.QuotaWindow {
        QuotaPierKit.QuotaWindow(
            agent: QuotaPierKit.QuotaAgent(rawValue: agent.rawValue) ?? .claude,
            label: label, usedPercent: usedPercent, resetsAt: resetsAt, windowSeconds: windowSeconds,
            fetchedAt: fetchedAt, plan: plan, source: source, note: note, key: key,
            isActive: isActive, vendorSeverity: vendorSeverity, scopeLabel: scopeLabel,
            limitName: limitName, creditsBalance: creditsBalance, creditsUnlimited: creditsUnlimited,
            spendControlReached: spendControlReached, hasInvalidResetTimestamp: hasInvalidResetTimestamp
        )
    }

    init(_ w: QuotaPierKit.QuotaWindow) {
        self.init(
            agent: AgentKind(rawValue: w.agent.rawValue) ?? .claude,
            label: w.label, usedPercent: w.usedPercent, resetsAt: w.resetsAt, windowSeconds: w.windowSeconds,
            fetchedAt: w.fetchedAt, plan: w.plan, source: w.source, note: w.note, key: w.key,
            isActive: w.isActive, vendorSeverity: w.vendorSeverity, scopeLabel: w.scopeLabel,
            limitName: w.limitName, creditsBalance: w.creditsBalance, creditsUnlimited: w.creditsUnlimited,
            spendControlReached: w.spendControlReached, hasInvalidResetTimestamp: w.hasInvalidResetTimestamp
        )
    }
}

struct QuotaSnapshot: Codable, Sendable {
    var windows: [QuotaWindow] = []
    var readAt: Date?
    /// Cached windows that were dropped because their own reset time had already passed. Named rather than
    /// silently discarded, so "three windows cached, two shown" is never an unexplained subtraction.
    var expiredWindows: [String] = []
    func windows(for agent: AgentKind) -> [QuotaWindow] { windows.filter { $0.agent == agent } }
}

extension QuotaSnapshot {
    var quotaPierSnapshot: QuotaPierKit.QuotaSnapshot {
        QuotaPierKit.QuotaSnapshot(windows: windows.map(\.quotaPierWindow), readAt: readAt, expiredWindows: expiredWindows)
    }

    init(_ s: QuotaPierKit.QuotaSnapshot) {
        self.init(windows: s.windows.map(QuotaWindow.init), readAt: s.readAt, expiredWindows: s.expiredWindows)
    }
}

/// Where the last Claude Code session in a project spent its wall-clock time, from `~/.claude.json`.
struct LatencyBreakdown: Identifiable, Codable, Hashable, Sendable {
    var id: String { projectPath }
    var projectPath: String
    var sessionId: String?
    var when: Date?
    var apiMs: Double                 // lastAPIDuration (includes retries)
    var apiWithoutRetriesMs: Double
    var toolMs: Double                // lastToolDuration
    var wallMs: Double                // lastDuration (includes time spent typing/thinking)
    /// Hook time actually spent: `hook_duration_ms` count × average, which covers every hook event Claude Code
    /// ran. Falls back to the pre-tool family when the all-hooks one is absent. Measured on this Mac, the two
    /// families are NOT nested — `pre_tool_hook_duration` is charged per tool call (≈0.1 ms even when no hook
    /// matches) while `hook_duration` times the hook runs themselves, so either count can be the larger one.
    var hookMs: Double
    var hookCount: Int
    /// Which family `hookMs` came from, for the label under the chart.
    var hookSource: String = "all hook events"
    /// Per-tool-call pre-tool hook overhead, kept separately because it answers a different question.
    var preToolHookMs: Double = 0
    var preToolHookCount: Int = 0
    var mcpColdStartMs: Double        // sum of measured initialize times for servers this project loads
    var mcpServersMeasured: Int
    var mcpServersUnmeasured: Int
    /// Whether `lastAPIDuration` was in the record at all. Absent and zero are different facts about Claude
    /// Code — one build wrote a number it measured as nothing, another wrote no key — and `?? 0` at the read
    /// collapses them, so the verdict may not say "Claude Code wrote 0" unless it did. 58 of this Mac's
    /// project entries carry the key and 12 of those are 0 (measured 2026-09-06).
    var apiDurationRecorded: Bool = true

    var retryMs: Double { max(0, apiMs - apiWithoutRetriesMs) }
    /// Session counters and a later MCP benchmark must never share a denominator.
    var localMs: Double { hookMs }
    var accountedMs: Double { apiMs + toolMs + localMs }

    /// Whether Claude Code recorded API duration for this session. It writes `lastAPIDuration` 0 for
    /// some sessions, and then the accounted time is the
    /// hook time alone, so a share taken against it is a ratio of a number to itself: 39 ms of
    /// hooks, in a session Claude Code says lasted 12.9 s, used to read "local overhead is 100 % of the
    /// accounted time".
    var apiTimeRecorded: Bool { apiMs > 0 }

    /// The local share of accounted time, or nil when the API time it would be measured against was never
    /// recorded. Optional deliberately: every call site has to decide what to say when there is no share,
    /// which is what makes the "100 %" sentence impossible to produce out of hook time alone.
    var localShare: Double? { apiTimeRecorded && accountedMs > 0 ? localMs / accountedMs : nil }

    /// The hooks Claude Code timed add up to more than the session it says they ran in. It writes the hook
    /// percentiles and the wall clock independently, so this is a fact about the two counters, not about the
    /// session.
    var hookTimeExceedsWallClock: Bool { wallMs > 0 && hookMs > wallMs }

    /// A share, rendered so that it can never read "100 %" unless it is one.
    ///
    /// Shares are rounded to whole percent everywhere in Herdway, and 99.998 % rounds to "100 %" — the exact
    /// sentence that used to mean "the model's own time was never counted". A recorded API time makes the
    /// local share strictly less than one, so anything that would round up to a whole hundred is stated as
    /// the bound it is instead.
    static func shareText(_ share: Double) -> String {
        if share > 0, share < 0.01 { return "under 1%" }
        if share > 0.99, share < 1 { return "over 99%" }
        return Format.percent(share)
    }

    var verdict: String {
        guard apiMs > 0 || toolMs > 0 || localMs > 0 || wallMs > 0 else { return "No timing recorded yet" }
        guard let share = localShare else { return unrecordedAPIVerdict }
        if share >= 0.2 { return "Recorded hook time is \(Self.shareText(share)) of API + tool + hook time" }
        if retryMs > apiMs * 0.2 { return "Recorded API retries total \(Format.duration(retryMs / 1000))" }
        // Local overhead is under a fifth of the accounted time, so the bottleneck is one of the two parts
        // Herdway does not judge — and *which* of them it is has to be read off the numbers rather than
        // assumed. This branch used to say "API time dominates" whatever the share was, and then print the
        // share that contradicted it: on this Mac (2026-09-09) six of the 48 projects with a recorded API
        // time read "API time dominates (14 %)" through "…(43 %)", of which this repo's own last session —
        // 83 ms of API time against 513 ms of tool execution — was the worst. The larger half is named.
        let apiShare = apiMs / accountedMs
        if apiMs >= toolMs {
            return "Recorded API time is the largest share (\(Self.shareText(apiShare))) of API + tool + hook time"
        }
        return "Recorded tool execution is the largest share (\(Self.shareText(toolMs / accountedMs))) of API + tool + hook time; "
            + "API requests account for \(Self.shareText(apiShare))"
    }

    /// How the sentence names the missing number. "Wrote 0" is a claim about what is in the file, so it is
    /// only made when the key is there; a build that wrote no key at all gets the weaker statement, which is
    /// all the record supports.
    private var missingAPIClause: String {
        apiDurationRecorded
            ? "API time was not recorded for this session (Claude Code wrote 0)"
            : "API time was not recorded for this session (Claude Code wrote no `lastAPIDuration` for it)"
    }

    /// What there is to say when there is no API time: the components that were recorded, in the units they
    /// were recorded in, and the one that was not. Never a share.
    ///
    /// Only Claude Code's own counters go inside the "of a N s session" clause. The MCP cold start is
    /// Herdway's bench of the servers this project loads, not something the session measured, so it is a
    /// separate sentence — putting it in the list would have said Herdway's number happened inside the run.
    private var unrecordedAPIVerdict: String {
        var recorded: [String] = []
        if hookMs > 0 { recorded.append("hooks took \(Format.duration(hookMs / 1000))") }
        if toolMs > 0 { recorded.append("tool execution took \(Format.duration(toolMs / 1000))") }
        var text = missingAPIClause
        if recorded.isEmpty {
            text += wallMs > 0
                ? "; no API, tool or hook duration is available against its \(Format.duration(wallMs / 1000)) wall clock"
                : "; no API, tool or hook duration is available"
        } else {
            text += "; " + recorded.joined(separator: ", ")
            if wallMs > 0 {
                text += " of a \(Format.duration(wallMs / 1000)) session"
                if hookTimeExceedsWallClock {
                    text += " — more than the session itself, and Claude Code writes the two counters independently, so they may not describe the same run"
                }
            }
        }
        if mcpColdStartMs > 0 {
            text += ". Herdway's own bench puts this project's MCP servers at \(Format.duration(mcpColdStartMs / 1000)) of cold start, which the session did not measure"
        }
        return text
    }
}

enum ContextCategory: String, Codable, Sendable, CaseIterable {
    case systemPrompt, builtinTools, instructions, rules, memory, skills, agents, mcpTools, hooks, plugins
    var label: String {
        switch self {
        case .systemPrompt: "System prompt"
        case .builtinTools: "Built-in tools"
        case .instructions: "Instruction files"
        case .rules: "Rules"
        case .memory: "Auto memory"
        case .skills: "Skill listing"
        case .agents: "Sub-agent roster"
        case .mcpTools: "MCP tool schemas"
        case .hooks: "Hook context"
        case .plugins: "Plugin components"
        }
    }
}

/// An Inventory record, named by the id its own table selects: where a context item's switch lives (T78).
///
/// The forecaster knows which record it charged each item for, so it says so rather than leaving a view to find
/// the record again by label — an MCP item's label is "name (12 tools)" and its path is the config file the server
/// is declared in, which two servers can share.
enum InventoryLink: Codable, Hashable, Sendable {
    case skill(SkillRecord.ID)
    case command(CommandRecord.ID)
    case mcpServer(MCPServerRecord.ID)
    case subagent(SubAgentRecord.ID)
    case instructionFile(InstructionFileRecord.ID)
    /// The Hooks table. The forecast's hook row counts every SessionStart/UserPromptSubmit hook in scope, so it
    /// has no one record to select.
    case hooks
}

struct ContextItem: Identifiable, Codable, Hashable, Sendable {
    var id: String { category.rawValue + "|" + label + "|" + (path ?? "") }
    var category: ContextCategory
    var label: String
    var tokens: Int
    var bytes: Int
    var path: String?
    var note: String?
    var isEstimated: Bool
    var deferred: Bool
    /// The item loads, but nothing sized it: an MCP server MCP Bench has not measured or could not, the output a
    /// SessionStart hook injects at run time, an instruction file Herdway's own read did not return. `tokens` is 0
    /// because nothing was counted, not because nothing loads, so a view prints "—" for it and never "0"
    /// (EXPERIENCE_PLAN §4, T63), and any total it is part of is a floor. The Projects table used to guess this
    /// from `tokens == 0 && note != nil`, which also caught a Codex skill the listing omits — a real zero — and an
    /// empty parent CLAUDE.md, and missed an unreadable project CLAUDE.md, which carries no note.
    ///
    /// Defaulted rather than optional: a forecast is rebuilt every scan and never written to disk, so no stored
    /// copy can be missing the key.
    var tokensUnknown: Bool = false
    /// The Inventory record this item was charged for. Nil where there is none to open: the vendor's system
    /// prompt, the built-in agent roster, Claude Code's bundled skills, a parent folder's CLAUDE.md or an `@import`
    /// the inventory does not list.
    var link: InventoryLink? = nil
    /// RECORD_PLAN T94: how Claude Code loads the tools of the MCP server this item was charged for — sent in full, or
    /// announced by name for tool search — and whether a session's own record said so (`MCPToolLoading`). Nil for
    /// every other item, and for every other agent's servers.
    var toolLoading: MCPToolLoading? = nil
}

struct ContextForecast: Codable, Hashable, Sendable {
    /// The one spelling of the forecast map's key. It was written out at five call sites; a sixth that
    /// spelled it differently would silently miss every forecast.
    static func key(agent: AgentKind, projectPath: String) -> String { "\(agent.rawValue)|\(projectPath)" }
    var key: String { Self.key(agent: agent, projectPath: projectPath) }

    var agent: AgentKind
    var projectPath: String
    var items: [ContextItem]
    var contextWindow: Int
    var measuredFirstTurn: [Int]
    var culledSkills: [String]
    var truncatedSkillDescriptions: [String]
    var skillListingChars: Int
    var skillListingBudgetChars: Int
    /// "chars" (Claude, Codex without a known window) or "tokens" (Codex with a known window). The two counts above are in this unit.
    var skillListingUnit: String = "chars"
    /// Where the budget number comes from, e.g. "2 % of the 258K window".
    var skillBudgetSource: String = ""
    var skillUsageOrderUncertain: Bool? = nil
    /// RECORD_PLAN T94: the MCP part of a Claude Code forecast in tools — sent in full, announced by name — and where
    /// that split came from (`MCPToolSplit`). Nil for every other agent, and for a project with no MCP server.
    var mcpSplit: MCPToolSplit? = nil

    var estimatedTotal: Int { items.filter { !$0.deferred }.reduce(0) { $0 + $1.tokens } }
    var deferredTotal: Int { items.filter { $0.deferred }.reduce(0) { $0 + $1.tokens } }
    /// A true median. `sorted[count / 2]` returned the upper of the two middle samples, so a project with two
    /// measurements reported its maximum as its median — which on this Mac was the difference between a
    /// medium finding and an informational one for roughly half of all projects.
    var measuredMedian: Int? { measuredFirstTurn.isEmpty ? nil : Self.median(measuredFirstTurn) }

    /// The one median every "median" in Herdway uses, so two views of the same samples cannot disagree.
    static func median(_ samples: [Int]) -> Int {
        let s = samples.sorted()
        precondition(!s.isEmpty)
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2] + 1) / 2
    }
    var measuredLatest: Int? { measuredFirstTurn.last }
    func total(for c: ContextCategory) -> Int { items.filter { $0.category == c && !$0.deferred }.reduce(0) { $0 + $1.tokens } }

    // MARK: What of the startup context is actually yours
    //
    // Measured on this Mac, 74–88 % of the context loaded before the first prompt is the agent's own system
    // prompt and built-in tools. Reporting the whole figure as something to trim is a claim Herdway cannot back,
    // so the number is split into what it can name and what it cannot.

    /// The agent's own system prompt and built-in tools: vendor-side, and not Herdway's to promise away.
    var vendorBaseline: Int { total(for: .systemPrompt) }
    /// Everything else Herdway can name: your instruction files, rules, skills, agents, MCP schemas, hooks.
    var namedControllable: Int { items.filter { !$0.deferred && $0.category != .systemPrompt }.reduce(0) { $0 + $1.tokens } }
    /// The part of that which is a file on disk you can edit or delete, as opposed to a default the agent ships.
    var editableControllable: Int { items.filter { !$0.deferred && $0.category != .systemPrompt && $0.path != nil }.reduce(0) { $0 + $1.tokens } }
    /// Measured startup minus the baseline minus everything Herdway named. Positive means real context Herdway
    /// cannot yet attribute to any item; negative means the forecast over-counts. Either way it is not a claim.
    var unattributedStartup: Int? {
        guard let m = measuredMedian else { return nil }
        return m - vendorBaseline - namedControllable
    }
}

struct MCPUsageStat: Codable, Hashable, Sendable {
    var calls = 0
    var chars = 0
    /// Text results received, which is what the per-result framing tokens multiply.
    var results = 0
    /// Those characters at the calibrated ratio for each contributing tool. Computed once, in
    /// `UsageAggregator`, so the MCP page and the Overview card cannot disagree about the same output.
    var tokens = 0
    var errors = 0
    var timeouts = 0
    var last: Date? = nil
}

struct UsageSignals: Codable, Sendable {
    /// Historical, unscoped evidence. Retained when decoding but never attributed to an asset.
    var skillUsage: [String: (count: Int, last: Date?)] = [:]
    var skillEvidence: [SkillUse] = []
    var skillCoverage: [AgentKind: SkillUsageCoverage] = [:]
    var pluginUsage: [String: (count: Int, last: Date?)] = [:]
    /// Keyed by `agentKey(agent:name:)`.
    var agentUsage: [String: (count: Int, last: Date?)] = [:]
    /// Keyed by `agentKey(agent:name:)`, like `agentUsage`: only Claude Code records command runs, and a name is its own.
    var commandUsage: [String: (count: Int, last: Date?)] = [:]
    /// Keyed by `mcpKey(agent:name:)`.
    var mcpUsage: [String: MCPUsageStat] = [:]
    static func mcpKey(agent: AgentKind, name: String) -> String { "\(agent.rawValue)|\(name)" }
    /// `agentUsage`'s key: a sub-agent's name is only unique within its agent.
    static func agentKey(agent: AgentKind, name: String) -> String { "\(agent.rawValue)|\(name)" }

    /// The name that stands for a server between `mcp__` and the tool in every tool call it answers: each
    /// character outside `[A-Za-z0-9_-]` becomes `_` (Claude Code's own `name.replace(/[^a-zA-Z0-9_-]/g, "_")`).
    /// `my.server` is called as `mcp__my_server__query`.
    ///
    /// Per UTF-16 code unit, as the JavaScript regex is (no `u` flag): a character outside the Basic Multilingual Plane
    /// is two units and so two underscores — `🚀 deploy` is `___deploy` to Claude Code — where the regular expression
    /// here, which reads code points, made it `__deploy`, and an emoji-named server was never credited its calls.
    static func toolServerName(_ name: String) -> String {
        var out = String(name.utf16.map { unit -> Character in
            switch unit {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x5F, 0x2D: Character(Unicode.Scalar(UInt8(unit)))
            default: "_"
            }
        })
        // A claude.ai connector ("claude.ai Google Drive") is tidied further: runs of `_` become one, and none is left
        // at either end.
        if name.hasPrefix("claude.ai ") {
            out = out.replacingOccurrences(of: "_+", with: "_", options: .regularExpression)
                .replacingOccurrences(of: "^_|_$", with: "", options: .regularExpression)
        }
        return out
    }

    /// Every key a configured server's calls can have been counted under, most literal first. The session walk
    /// keys by the name in the tool call, which is the normalised one, and a plugin's server is registered as
    /// `plugin:<plugin>:<server>`, so its calls read `mcp__plugin_<plugin>_<server>__…`. Looked up by the
    /// configured name alone, a plugin's server — or any name with a dot or a space in it — showed 0 calls, and
    /// the Doctor said none of the sessions had called it.
    static func mcpKeys(for server: MCPServerRecord) -> [String] {
        mcpNames(for: server).map { mcpKey(agent: server.agent, name: $0) }
    }

    /// The names behind `mcpKeys`, most literal first.
    static func mcpNames(for server: MCPServerRecord) -> [String] {
        var names = [server.name, toolServerName(server.name)]
        if server.scope == .plugin, let plugin = server.pluginId?.split(separator: "@").first, !plugin.isEmpty {
            // The plugin's own name first, and for Claude Code alone: it registers every plugin server under it, so the
            // bare name is another server's — a user's own `github` beside a plugin's `github`, whose row showed the
            // user server's calls and none of its own.
            let qualified = toolServerName("plugin:\(plugin):\(server.name)")
            names = server.agent == .claude ? [qualified] : [qualified] + names
        }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    enum CodingKeys: CodingKey { case skill, plugin, agent, command, mcp, skillEvidence, skillCoverage }
    struct Entry: Codable { var count: Int; var chars: Int; var last: Date? }
    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func load(_ k: CodingKeys) -> [String: (count: Int, last: Date?)] {
            ((try? c.decode([String: Entry].self, forKey: k)) ?? [:]).mapValues { ($0.count, $0.last) }
        }
        skillUsage = load(.skill); pluginUsage = load(.plugin); agentUsage = load(.agent); commandUsage = load(.command)
        skillEvidence = try c.decodeIfPresent([SkillUse].self, forKey: .skillEvidence) ?? []
        skillCoverage = try c.decodeIfPresent([AgentKind: SkillUsageCoverage].self, forKey: .skillCoverage) ?? [:]
        mcpUsage = (try? c.decode([String: MCPUsageStat].self, forKey: .mcp)) ?? [:]
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func save(_ d: [String: (count: Int, last: Date?)], _ k: CodingKeys) throws {
            try c.encode(d.mapValues { Entry(count: $0.count, chars: 0, last: $0.last) }, forKey: k)
        }
        try save(skillUsage, .skill); try save(pluginUsage, .plugin); try save(agentUsage, .agent); try save(commandUsage, .command)
        try c.encode(skillEvidence, forKey: .skillEvidence)
        try c.encode(skillCoverage, forKey: .skillCoverage)
        try c.encode(mcpUsage, forKey: .mcp)
    }
}

struct Inventory: Codable, Sendable {
    var agents: [AgentStatus] = []
    var skills: [SkillRecord] = [] { didSet { capabilityCache = CapabilityCache() } }
    var subagents: [SubAgentRecord] = []
    var commands: [CommandRecord] = []
    var instructionFiles: [InstructionFileRecord] = []
    var hooks: [HookRecord] = []
    var mcpServers: [MCPServerRecord] = [] { didSet { capabilityCache = CapabilityCache() } }
    var plugins: [PluginRecord] = []
    var projects: [ProjectRecord] = [] { didSet { capabilityCache = CapabilityCache() } }
    /// Project roots this scan walked. `projects` is assembled later, from the sessions as well as the
    /// inventory, so it is empty while the scan is the only thing that has run — which is why the scan's own
    /// progress line reported "0 project roots probed" on every launch.
    var antigravitySidecars: [String: String]?
    var projectRootsScanned: Int = 0
    var scannedAt: Date?
    var warnings: [String] = []
    var scanDuration: TimeInterval = 0
    /// What this scan's file reads cost, and which of them did not answer. See `GuardedIO`.
    var io = ScanIOReport()
    var _strays: [StrayItem]? = nil
    var skillLock: [String: SkillLockEntry] = [:]
    /// (pluginId, skills directory) pairs discovered while scanning plugins; scanned as skill locations.
    var pluginSkillDirectories: [PluginSkillDirectory] = []
    /// Ordered, read-only policy evidence captured by the inventory scan. Filtering does no I/O.
    var capabilityPolicies: [CapabilityPolicy]? = nil { didSet { capabilityCache = CapabilityCache() } }
    /// Nearest repository boundary captured while scanning each known working directory.
    var capabilityRepositoryRoots: [String: String]? = nil { didSet { capabilityCache = CapabilityCache() } }
    /// What capability resolution derives from `skills`, `mcpServers`, `projects` and the two properties above,
    /// each of which replaces it when it changes. Not encoded. See `CapabilityCache`.
    var capabilityCache = CapabilityCache()

    /// Every stored property but `capabilityCache`, which is derived and is rebuilt on demand.
    private enum CodingKeys: String, CodingKey {
        case agents, skills, subagents, commands, instructionFiles, hooks, mcpServers, plugins, projects
        case projectRootsScanned, scannedAt, warnings, scanDuration, io, _strays, skillLock, pluginSkillDirectories
        case capabilityPolicies, capabilityRepositoryRoots, antigravitySidecars
    }

    func agentStatus(_ k: AgentKind) -> AgentStatus? { agents.first { $0.kind == k } }
    var installedAgents: [AgentKind] { agents.filter(\.isInstalled).map(\.kind) }
}

/// Something found in an agent folder that the agent will ignore or misread (a skill dir without SKILL.md, a leftover backup…).
struct PluginSkillDirectory: Codable, Hashable, Sendable {
    var pluginId: String
    var path: String
    var agent: AgentKind
    var projectPath: String? = nil
    init(_ id: String, _ path: String, agent: AgentKind, projectPath: String? = nil) {
        pluginId = id; self.path = path; self.agent = agent; self.projectPath = projectPath
    }
}

struct SkillLockEntry: Codable, Hashable, Sendable {
    var source: String?
    var sourceType: String?
    var sourceUrl: String?
    var installedAt: Date?
    var updatedAt: Date?
}

struct StrayItem: Identifiable, Codable, Hashable, Sendable {
    var id: String { path }
    var agent: AgentKind?
    var path: String
    var reason: String
    var bytes: Int64
    var cleanupLocation: CleanupLocation? = nil
}

extension Inventory {
    var strays: [StrayItem] {
        get { _strays ?? [] }
        set { _strays = newValue }
    }
}
