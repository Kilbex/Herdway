import Foundation

/// The two numbers Claude Code's skill listing budget is made of for a model: `floor(window × chars per token ×
/// skillListingBudgetFraction)` (`nUe` in 2.1.280, called with `Tf(mainLoopModel)` and `xf(mainLoopModel)`;
/// `z0e`, `mp` and `Wf` in 2.1.272).
///
/// Herdway multiplied by four characters per token for every model, and took a 1M window only from a model
/// name containing `1m`. Claude Code budgets four characters per token for a fixed list of older models and
/// three for every other (`zF`/`xf`), and gives a model its table marks `native_1m` a 1M window on the
/// first-party API whatever the name says (`jh`, through `Mg`). On this Mac — `opus[1m]`, which is `claude-opus-5` — the budget is
/// 30,000 characters and Herdway said 40,000, so a listing between the two read "fits" while Claude Code was
/// shortening it; a user with no `model` in settings was told 8,000 and handed a high-severity "descriptions
/// are silently dropped" for a listing Claude Code sends whole.
///
/// Re-read against 2.1.280 on 2026-09-24 (Q3): the four-character list is unchanged, but the table gained
/// `claude-opus-5-5` — natively 1M — and the bare `opus` alias now resolves to it (`zt()` → `opus55`). With no
/// `model` in `settings.json` the listing model is the newest session's, and on this Mac that is
/// `claude-opus-5-5`: missing from the table here, it was budgeted at 6,000 characters (200K × 3 × 1 %) against
/// Claude Code's 30,000, which is the false "silently dropped" finding again. Not modelled, and said so where it
/// matters: `CLAUDE_CODE_DISABLE_1M_CONTEXT`, a custom `ANTHROPIC_BASE_URL`, and Bedrock/Vertex/Foundry, where
/// only a model whose `native_1m_3p` names the provider is 1M without `[1m]`.
enum ClaudeModelBudget {
    /// `zF`: the models Claude Code still budgets at four characters per token (identical in 2.1.272 and 2.1.280).
    static let fourCharsPerToken: Set<String> = [
        "claude-3-opus", "claude-3-sonnet", "claude-3-haiku", "claude-3-5-sonnet", "claude-3-5-haiku", "claude-3-7-sonnet",
        "claude-opus-4-0", "claude-opus-4-1", "claude-opus-4-5", "claude-opus-4-6", "claude-sonnet-4-0", "claude-sonnet-4-5",
        "claude-sonnet-4-6", "claude-haiku-4-5",
    ]
    /// Models whose entry in Claude Code 2.1.284's catalog is `native_1m` (`context:{window:1e6,native_1m:!0}`).
    /// 2.1.280's list plus `claude-sonnet-5-5`, which the `sonnet` alias below now names; and from 2.1.331's catalog
    /// `claude-fable-5-2`, `claude-mythos-5-2` and `claude-haiku-5-5`. Without them a Fable 5.2 session under 200K read
    /// 200K as its window: 62 of this Mac's 220 did, one showing 199,978 tokens as 100 % used (2026-12-13).
    static let native1M: Set<String> = [
        "claude-fable-5", "claude-fable-5-1", "claude-fable-5-2", "claude-mythos-5", "claude-mythos-5-1", "claude-mythos-5-2",
        "claude-opus-4-7", "claude-opus-4-8", "claude-opus-5", "claude-opus-5-5", "claude-sonnet-5", "claude-sonnet-5-5",
        "claude-haiku-5-5",
    ]
    /// What 2.1.284 resolves the bare aliases to on the first-party API when no `ANTHROPIC_DEFAULT_*_MODEL` is
    /// set: its catalog's `aliases` table (`opus` → `claude-opus-5-5`, `sonnet` → `claude-sonnet-5-5`, `haiku`
    /// → `claude-haiku-4-5`, `fable` → `claude-fable-5-1`). 2.1.280 resolved `sonnet` to `claude-sonnet-4-6` and
    /// 2.1.272 resolved `opus` to `claude-opus-5`; on Bedrock, Vertex and the other providers `sonnet` is still a
    /// Sonnet 4.x, which this table cannot tell from the settings file alone.
    ///
    /// `opusplan` and `best` are aliases too (`S2` in 2.1.284 lists both): `ys()` resolves `opusplan` to the Sonnet
    /// it runs outside plan mode, and `best` to the catalog's `best:"fable"`. Left out, either setting read as an
    /// unknown model — a 200K window at three characters a token — and a 30,000-character skill budget was stated,
    /// and warned about, as 6,000.
    ///
    /// 2.1.331's table: `haiku` → `claude-haiku-5-5`, `fable` → `claude-fable-5-2`, and `best:"opus"`.
    static let aliases = ["opus": "claude-opus-5-5", "sonnet": "claude-sonnet-5-5", "haiku": "claude-haiku-5-5", "fable": "claude-fable-5-2",
                          "opusplan": "claude-sonnet-5-5", "best": "claude-opus-5-5"]

    /// A model name as the two tables key it: no `[1m]`, no provider prefix, no date, `.` and `_` as `-`.
    static func canonical(_ model: String) -> String {
        var m = model.lowercased().replacingOccurrences(of: "[1m]", with: "")
        if let slash = m.lastIndex(of: "/") { m = String(m[m.index(after: slash)...]) }
        if let range = m.range(of: "claude-") { m = String(m[range.lowerBound...]) }   // `us.anthropic.claude-…`
        m = m.replacingOccurrences(of: ".", with: "-").replacingOccurrences(of: "_", with: "-")
        // Bedrock's version suffix (`…-20250929-v1:0`) and Vertex's `@` before the date (`…-4-5@20250929`), so
        // the date below is the last part of the name in both.
        if let suffix = m.range(of: #"-v\d+(:\d+)?$"#, options: .regularExpression) { m.removeSubrange(suffix) }
        m = m.replacingOccurrences(of: "@", with: "-")
        if let dash = m.lastIndex(of: "-"), m[m.index(after: dash)...].count == 8, m[m.index(after: dash)...].allSatisfy(\.isNumber) {
            m = String(m[..<dash])
        }
        if let alias = aliases[m] { return alias }
        // The first Claude 4 releases carry no minor version in their name.
        if m == "claude-opus-4" || m == "claude-sonnet-4" { return m + "-0" }
        return m
    }

    /// Four for a model on the old list, three for any other; four when the model is unknown, as Claude Code does.
    static func charsPerToken(model: String?) -> Double {
        guard let model, !model.isEmpty else { return 4 }
        return fourCharsPerToken.contains(canonical(model)) ? 4 : 3
    }

    /// 1M for a `[1m]` name or a natively 1M model; otherwise the window the caller would use.
    static func window(model: String?, fallback: Int) -> Int {
        guard let model, !model.isEmpty else { return fallback }
        if model.lowercased().contains("[1m]") || native1M.contains(canonical(model)) { return 1_000_000 }
        return fallback
    }
}

/// The skill listing Claude Code 2.1.280 sends the model — the `skill_listing` attachment — rebuilt the way it
/// assembles it: `JBt` renders it and `Fmt` budgets it (offsets 180344116 and 178769435 of the 2.1.280 binary).
///
/// The model this replaces charged `name + 4 + description` per skill and, over budget, dropped descriptions
/// least-used first until the total fitted. 2.1.280 does five things differently, each read from that code and
/// checked against this Mac's newest listing (28 lines, 15,791 characters: the sum of its lines plus 27 joins):
/// * lines are joined by newlines, and the joins count against the budget;
/// * `when_to_use` joins the description with " - ", and a description past `skillListingMaxDescChars` is cut
///   to one character short of it and ends in "…" (`NFr`);
/// * a `skillOverrides: name-only` skill is listed as its bare `- name`, and a `user-invocable-only` one is not
///   listed at all (`Mj`);
/// * over budget, bundled skills and `name-only` lines keep their text, every other skill starts from its bare
///   `- name`, and the rest of the budget goes to whole descriptions in order of use — Claude Code's own count
///   (`skillUsage` in `~/.claude.json`), halved for every week since the last use and never below a tenth of it
///   (`LYe`) — so a long description can lose its place to a shorter, less-used one;
/// * a line's cost is its display width (`Bun.stringWidth`, ambiguous characters narrow), so a CJK character
///   costs two.
/// `SLASH_COMMAND_TOOL_CHAR_BUDGET` replaces the budget outright; it is read from `settings.json`'s `env` block.
enum ClaudeSkillListing {
    struct Entry: Equatable {
        /// As listed: a folder name, `plugin:skill`, or `anthropic-skills:skill` for a claude.ai-synced one.
        var name: String
        /// The description and `when_to_use` already joined (`descriptionText`), not yet cut.
        var description: String
        var nameOnly = false
        /// Ships with Claude Code; `JBt` never shortens it.
        var bundled = false
        /// `LYe`: the use count, decayed by a factor that halves every seven days and stops at 0.1.
        var usage: Double = 0
        var path: String = ""
        /// The rendered width of a pseudo-entry that stands for several lines (the bundled skills), joins included.
        var fixedWidth: Int? = nil
    }

    struct Rendered: Equatable {
        /// What the whole listing needs with every description whole, joins included.
        var fullWidth: Int
        /// What the listing Claude Code sends measures after the budget is applied.
        var renderedWidth: Int
        /// Each entry's line as rendered, descriptions dropped where the budget dropped them.
        var lineWidths: [Int]
        /// Indices of the entries whose description the budget dropped (listed as `- name`).
        var dropped: [Int]
        var fits: Bool { dropped.isEmpty }
    }

    /// `NVn`, `DVn`, `LVn`: the defaults 2.1.280 applies with nothing set.
    static let defaultMaxDescChars = 1_536
    static let defaultBudgetFraction = 0.01
    static let unknownWindow = 200_000

    /// The 16 lines Claude Code 2.1.280 lists for its own skills and commands on this Mac's account (dataviz,
    /// artifact-*, update-config, keybindings-help, code-review, simplify, fewer-permission-prompts, loop,
    /// schedule, claude-api, workflow-authoring, run, init, security-review): 7,280 characters plus 15 joins,
    /// measured from the newest `skill_listing` attachment on 2026-09-24. The set depends on the account's
    /// features, so this stays an estimate; it was 6,500 for ~15 skills.
    static let bundledListingWidth = 7_295
    static let bundledEntryName = "Claude Code bundled skills (approx.)"

    /// `nUe`: the override when set, else `floor((window ?? 200000) × chars per token × fraction)`, never below 1.
    static func budget(window: Int?, charsPerToken: Double, fraction: Double, override: Int? = nil) -> Int {
        if let override, override > 0 { return override }
        return max(1, (Double(window ?? unknownWindow) * charsPerToken * fraction).rounded(.down).clampedInt)
    }

    /// `AH(process.env.SLASH_COMMAND_TOOL_CHAR_BUDGET)`: a positive whole number, or nothing.
    static func budgetOverride(_ raw: String?) -> Int? {
        guard let raw = raw?.trimmingCharacters(in: .whitespaces), let n = Int(raw), n > 0 else { return nil }
        return n
    }

    /// `DYe`: the description, and `when_to_use` after " - " when there is one.
    static func descriptionText(_ description: String, whenToUse: String?) -> String {
        guard let w = whenToUse, !w.isEmpty else { return description }
        return description + " - " + w
    }

    /// `NFr`: past `maxDesc` UTF-16 units, the first `maxDesc - 1` and "…".
    static func cut(_ text: String, maxDesc: Int) -> String {
        let units = Array(text.utf16)
        guard units.count > maxDesc else { return text }
        return String(decoding: units.prefix(max(0, maxDesc - 1)), as: UTF16.self) + "\u{2026}"
    }

    /// `FFr` for a listed skill, or the bare line for a `name-only` one.
    static func line(_ e: Entry, maxDesc: Int) -> String {
        e.nameOnly ? "- \(e.name)" : "- \(e.name): \(cut(e.description, maxDesc: maxDesc))"
    }

    /// `Bun.stringWidth(s, {ambiguousIsNarrow: true})`, closely enough: combining marks, format characters and
    /// variation selectors are zero, East Asian wide and fullwidth characters and wide emoji two, the rest one.
    /// Exact for ASCII, which is what nearly every listing is.
    static func width(_ s: String) -> Int {
        var w = 0
        for scalar in s.unicodeScalars {
            let v = scalar.value
            switch scalar.properties.generalCategory {
            case .nonspacingMark, .enclosingMark, .format: continue
            default: break
            }
            if (0xFE00...0xFE0F).contains(v) || (0x200B...0x200F).contains(v) { continue }
            let wide = (0x1100...0x115F).contains(v) || (0x2E80...0x303E).contains(v) || (0x3041...0x33FF).contains(v)
                || (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xA000...0xA4CF).contains(v)
                || (0xAC00...0xD7A3).contains(v) || (0xF900...0xFAFF).contains(v) || (0xFE30...0xFE4F).contains(v)
                || (0xFF00...0xFF60).contains(v) || (0xFFE0...0xFFE6).contains(v) || (0x1F300...0x1F64F).contains(v)
                || (0x1F900...0x1F9FF).contains(v) || (0x20000...0x3FFFD).contains(v)
            w += wide ? 2 : 1
        }
        return w
    }

    /// `LYe`: `usageCount × max(0.5^(days since last use / 7), 0.1)`. With no date there is nothing to decay by,
    /// and the count stands.
    static func usageScore(count: Int, lastUsed: Date?, now: Date = Date()) -> Double {
        guard count > 0 else { return 0 }
        guard let lastUsed else { return Double(count) }
        let days = now.timeIntervalSince(lastUsed) / 86_400
        return Double(count) * max(pow(0.5, days / 7), 0.1)
    }

    /// `JBt` over `entries` in the order given — which is the tie-break among equally used skills, as the order of
    /// Claude Code's own list is its tie-break.
    static func render(_ entries: [Entry], budget: Int, maxDesc: Int) -> Rendered {
        guard !entries.isEmpty else { return Rendered(fullWidth: 0, renderedWidth: 0, lineWidths: [], dropped: []) }
        let full = entries.map { $0.fixedWidth ?? width(line($0, maxDesc: maxDesc)) }
        let bare = entries.map { width($0.name) + 2 }
        let joins = entries.count - 1
        let total = full.reduce(0, +) + joins
        guard total > budget else { return Rendered(fullWidth: total, renderedWidth: total, lineWidths: full, dropped: []) }
        let protected = entries.indices.filter { entries[$0].bundled || entries[$0].nameOnly }
        let base = entries.indices.reduce(0) { $0 + (protected.contains($1) ? full[$1] : bare[$1]) } + joins
        var remaining = budget - base
        // Most used first; JavaScript's sort is stable, so equals keep their order.
        let order = entries.indices.filter { !protected.contains($0) }
            .sorted { entries[$0].usage != entries[$1].usage ? entries[$0].usage > entries[$1].usage : $0 < $1 }
        var widths = full
        var dropped: [Int] = []
        for i in order {
            let extra = full[i] - bare[i]
            if extra <= remaining { remaining -= extra } else { widths[i] = bare[i]; dropped.append(i) }
        }
        return Rendered(fullWidth: total, renderedWidth: widths.reduce(0, +) + joins, lineWidths: widths, dropped: dropped.sorted())
    }

    /// The name a skill is listed under: its folder for a user or project skill (`skillName`), `plugin:folder` for
    /// a plugin's, and the name the scanner already gave a claude.ai-synced one (`anthropic-skills:…`).
    static func listingName(_ s: SkillRecord) -> String {
        if s.name.hasPrefix(syncedNamespace + ":") { return s.name }
        let own = s.directoryName.isEmpty ? s.name : s.directoryName
        guard let plugin = s.pluginId else { return own }
        return "\(pluginName(plugin)):\(own)"
    }

    static func listingName(_ c: CommandRecord) -> String {
        guard let plugin = c.pluginId else { return c.name }
        return "\(pluginName(plugin)):\(c.name)"
    }

    /// `name@marketplace` → `name`.
    private static func pluginName(_ id: String) -> String {
        id.split(separator: "@", maxSplits: 1).first.map(String.init) ?? id
    }

    /// `rpe`: the namespace Claude Code lists a claude.ai-synced skill under.
    static let syncedNamespace = "anthropic-skills"

    /// The `skillOverrides` mode the scanner read for this skill, or nil.
    static func overrideMode(_ s: SkillRecord) -> String? {
        let prefix = SkillScanner.claudeOverrideReasonPrefix + ": "
        switch s.configuration(for: .claude).legacyState {
        case .enabled, .unknown: return nil
        case .disabled(let r), .restricted(let r): return r.hasPrefix(prefix) ? String(r.dropFirst(prefix.count)) : nil
        }
    }
}

/// Forecasts what each agent loads into context at session start for a project, and compares the estimate with
/// the first-turn context measured from real sessions. Baselines (system prompt + built-in tools) are calibrated
/// from the measured residuals when enough sessions exist.
enum ContextForecaster {
    static let charsPerToken = 4.0
    /// Antigravity's per-rule-file cap and the budget its always-on and global rules share (its bundled rules guide,
    /// "Size Limits and Context Budget", 2.18.1).
    static let antigravityRuleFileBytes = 24_000
    static let antigravityRulesBudgetTokens = 20_000

    /// Antigravity's is measured: the first request of 19 conversations on this Mac (2026-05 to 09-30, the app and `agy`)
    /// was sent 13.0K–18.3K tokens, median 17.1K, which holds the first prompt, ~0.4K of user rules and the ~0.7K skill
    /// listing; the system prompt and built-in tools are the rest.
    static let defaultBaseline: [AgentKind: Int] = [.claude: 23_000, .codex: 9_000, .cursor: 8_000, .antigravity: 15_000, .opencode: 7_000, .copilot: 7_000]

    /// `environment` is the login environment Claude Code inherits, which decides tool search with the settings' `env`
    /// (`ClaudeToolSearch`). Nil reads `LoginEnvironment` — and only when a Claude Code server is configured, because
    /// resolving it starts the login shell and nothing else here needs it.
    static func forecastAll(inventory inv: Inventory, sessions: SessionIndex, bench: [String: MCPBenchResult], claudeWindow: Int,
                            environment: [String: String]? = nil, projectMemory: [String: ProjectMemoryContextCost] = [:],
                            claude: ClaudeConfig = ClaudeConfig(), codex: CodexConfig = CodexConfig()) -> [String: ContextForecast] {
        let installed = Set(inv.installedAgents)
        let loginEnvironment = environment ?? (inv.mcpServers.contains { $0.agent == .claude && $0.enabled } ? LoginEnvironment.shared.environment : [:])
        var cache = FileTokenCache()
        var out: [String: ContextForecast] = [:]
        // Codex reports its model_context_window in every token_count event; the newest session is the best estimate of the current model's window.
        let newestCodex = sessions.sessions.filter { $0.agent == .codex && ($0.contextWindow ?? 0) > 0 }
            .max { ($0.endedAt ?? .distantPast) < ($1.endedAt ?? .distantPast) }
        let codexWindow = newestCodex?.contextWindow
        let codexSkillWindow = Self.codexSkillWindow(codex: codex, recordedWindow: codexWindow, recordedModel: newestCodex?.models.first)
        let codexVersion = Self.codexSessionVersion(sessions: sessions.sessions, installed: inv.agentStatus(.codex)?.version)

        // Which (agent, project) pairs to forecast: agents that used the project, plus Claude/Codex for every existing project.
        var pairs: [(AgentKind, ProjectRecord)] = []
        for p in inv.projects where p.exists && !p.isTemporary {
            for a in installed where p.agents[a] != nil || a == .claude || a == .codex { pairs.append((a, p)) }
        }
        // Every session's first-turn context, bucketed by (agent, normalised project) in one pass.
        //
        // The final loop below used to run that filter per pair, and `ProjectAssembler.normalize` allocates a
        // URL: on this Mac, 562 pairs over 3,392 records meant 1.9 M predicate evaluations and 281,000
        // normalisations, measured at 0.89 s of the forecast phase's 1.02–1.33 s. Indexed once it is a
        // dictionary lookup.
        //
        // Built by appending in `sessions.sessions` order, deliberately: the consumer sorts by `startedAt` and
        // takes `suffix(12)`, `sorted(by:)` is not documented as stable, and `measuredLatest` is that tail's
        // last element — so two sessions sharing an instant must keep the order the index gave them, or the
        // headline startup number can move without any datum changing. `normalize`, not
        // `ProjectAssembler.matches`: a session carries the agent's own spelling of its cwd (a trailing slash,
        // a tilde, a `/private` prefix), and `matches` only normalises the last of those.
        var firstTurns: [AgentKind: [String: [(startedAt: Date?, tokens: Int)]]] = [:]
        // Claude Code's own account of which tool definitions each of a project's sessions deferred (T94), in the same
        // pass: every top-level session that made a request, with its record or without one, so "your last 3
        // sessions" counts the sessions that recorded nothing too.
        var deferredByKey: [String: [(startedAt: Date?, names: DeferredToolNames?)]] = [:]
        for s in sessions.sessions where !s.isSubagent {
            let ft = s.firstTurnContextTokens ?? 0
            let claudeRecord = s.agent == .claude && !s.isChild && (ft > 0 || s.deferredTools != nil)
            guard ft > 0 || claudeRecord, let projectPath = s.associatedProjectPath else { continue }
            if ft > 0 { firstTurns[s.agent, default: [:]][projectPath, default: []].append((s.startedAt, ft)) }
            if claudeRecord {
                let key = ContextForecast.key(agent: s.agent, projectPath: projectPath)
                deferredByKey[key, default: []].append((s.startedAt ?? s.endedAt, s.deferredTools))
            }
        }

        // First pass: project-specific items (no baseline) for calibration.
        var itemsByKey: [String: ProjectItems] = [:]
        let claudeModel = claudeListingModel(claude: claude, sessions: sessions)
        for (agent, project) in pairs {
            let key = ContextForecast.key(agent: agent, projectPath: project.path)
            let records = agent == .claude ? newestFirst(deferredByKey[key] ?? []) : []
            let r = projectItems(agent: agent, project: project.path, inv: inv, bench: bench, claude: claude, codex: codex, claudeWindow: claudeWindow, codexWindow: codexWindow,
                                 codexSkillWindow: codexSkillWindow, codexVersion: codexVersion, claudeModel: claudeModel,
                                 loginEnvironment: loginEnvironment, deferredToolRecords: records, projectMemory: projectMemory[project.path], cache: &cache)
            itemsByKey[key] = r
        }
        // Calibrate baselines from residuals.
        var baselines = defaultBaseline
        var calibrationSamples: [AgentKind: Int] = [:]
        for (agent, projects) in firstTurns {
            var residuals: [Int] = []
            for (path, turns) in projects {
                guard let items = itemsByKey[ContextForecast.key(agent: agent, projectPath: path)]?.items else { continue }
                let projectTokens = items.filter { !$0.deferred }.reduce(0) { $0 + $1.tokens }
                for turn in turns {
                    let residual = turn.tokens - projectTokens
                    if residual > 1_000 && residual < 120_000 { residuals.append(residual) }
                }
            }
            if residuals.count >= 3 {
                let sorted = residuals.sorted()
                baselines[agent] = ContextForecast.median(sorted)
                calibrationSamples[agent] = residuals.count
            }
        }
        // Final forecasts.
        for (agent, project) in pairs {
            let key = ContextForecast.key(agent: agent, projectPath: project.path)
            guard let m = itemsByKey[key] else { continue }
            var items = m.items
            let baseline = baselines[agent] ?? 8_000
            let note = calibrationSamples[agent].map { "Calibrated from \($0) measured sessions (median residual)" } ?? "Default estimate; no measured sessions yet"
            items.insert(ContextItem(category: .systemPrompt, label: "\(agent.displayName) system prompt + built-in tools", tokens: baseline, bytes: 0, path: nil, note: note, isEstimated: true, deferred: false), at: 0)
            // Sessions carry the agent's own spelling of the path (`/private/tmp/…`); the project list is
            // keyed by the normalised one, and an exact compare found no measured sessions for such a project.
            // The bucket is `[]` rather than absent for a project nobody has used, so its forecast is still
            // published — with no measured samples, which is a different thing from no forecast.
            let measured = (firstTurns[agent]?[project.path] ?? [])
                .sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }.suffix(12).map(\.tokens)
            out[key] = ContextForecast(agent: agent, projectPath: project.path, items: items, contextWindow: m.window, measuredFirstTurn: Array(measured),
                                       culledSkills: m.culled, truncatedSkillDescriptions: m.truncated, skillListingChars: m.listingChars, skillListingBudgetChars: m.budgetChars,
                                       skillListingUnit: m.unit, skillBudgetSource: m.budgetSource, skillUsageOrderUncertain: m.usageOrderUncertain, mcpSplit: m.mcpSplit)
        }
        return out
    }

    /// The most a split is read from: the same twelve sessions the measured first-turn median is taken over.
    static let deferredToolSessionLimit = 12

    /// A project's sessions newest first, at most `deferredToolSessionLimit`. Two sessions that share an instant keep
    /// the index's order, the later one counting as the newer — as `measuredLatest` takes it.
    static func newestFirst(_ sessions: [(startedAt: Date?, names: DeferredToolNames?)]) -> [DeferredToolNames?] {
        sessions.enumerated()
            .sorted { ($0.element.startedAt ?? .distantPast, $0.offset) > ($1.element.startedAt ?? .distantPast, $1.offset) }
            .prefix(deferredToolSessionLimit).map(\.element.names)
    }

    /// The model Claude Code sends the skill listing to: the one `settings.json` names, else the one the most
    /// recent top-level session ran on. The budget is a function of it (`ClaudeModelBudget`).
    static func claudeListingModel(claude: ClaudeConfig, sessions: SessionIndex) -> String? {
        if let m = claude.model, !m.isEmpty { return m }
        return sessions.sessions.filter { $0.agent == .claude && !$0.isChild && $0.primaryModel != nil }
            .max { ($0.endedAt ?? .distantPast, $0.id) < ($1.endedAt ?? .distantPast, $1.id) }?.primaryModel
    }

    struct ProjectItems {
        var items: [ContextItem]
        var window: Int
        var culled: [String]
        var truncated: [String]
        var listingChars: Int
        var budgetChars: Int
        var unit: String = "chars"
        var budgetSource: String = ""
        var usageOrderUncertain = false
        var mcpSplit: MCPToolSplit? = nil
    }

    // MARK: Codex skill metadata budget (codex-rs/ext/skills/src/render.rs)

    /// Codex's budget for the skills list: `skills.max_context_tokens` (capped at 10,000) if set, else 2 % of the model
    /// context window in tokens, else 8,000 characters when the window is unknown.
    enum CodexSkillBudget: Equatable {
        case tokens(Int), characters(Int)
        var limit: Int { switch self { case .tokens(let n), .characters(let n): n } }
        var unit: String { switch self { case .tokens: "tokens"; case .characters: "chars" } }
        /// Cost of one rendered line. Codex approximates tokens as ceil(bytes / 4).
        func cost(_ line: String) -> Int {
            switch self {
            case .tokens: (line.utf8.count + 3) / 4
            case .characters: line.count
            }
        }
    }

    static let codexMaxConfiguredSkillTokens = 10_000
    static let codexDefaultSkillChars = 8_000
    static let codexSkillWindowPercent = 2
    static let codexCatalogDescriptionChars = 1_024

    /// The first Codex that reads `skills.max_context_tokens`. codex-rs 0.149.0 added it to `SkillsConfig` and
    /// passed it to `skill_metadata_budget`; 0.148.0 — the CLI release this Mac's npm install carries — reads
    /// `[skills]` without it and budgets at 2 % of the window whatever the file says. The gate was 0.120, a guess
    /// at the April build that introduced the 2 % budget, so the Doctor offered the key to builds that ignore it
    /// and the forecast then budgeted with it, and the finding it was meant to clear disappeared from Herdway
    /// while Codex went on cutting the same skills.
    static let codexSkillsMaxContextTokensSince = "0.149.0"

    /// Whether the Codex at `version` honours the key. A version Herdway could not read is given the key.
    static func codexReadsSkillsMaxContextTokens(version: String?) -> Bool {
        version.map { DoctorEngine.version($0, atLeast: codexSkillsMaxContextTokensSince) } ?? true
    }

    /// The Codex that runs this Mac's sessions: the build that wrote the newest thread, which is what the next
    /// one will most likely run — Codex Desktop carries a newer build than the npm CLI — and the installed CLI's
    /// own version when no thread says.
    static func codexSessionVersion(sessions: [SessionRecord], installed: String?) -> String? {
        sessions.filter { $0.agent == .codex && $0.cliVersion?.isEmpty == false }
            .max { ($0.endedAt ?? $0.startedAt ?? .distantPast) < ($1.endedAt ?? $1.startedAt ?? .distantPast) }?.cliVersion ?? installed
    }

    /// The name a skill is listed under: a plugin's skills carry the plugin's name as a namespace
    /// (`data-analytics:build-report`), which codex-rs takes from the manifest's `name` — the plugin's own folder
    /// name for every plugin in this Mac's cache. It is part of each line the budget is charged for.
    static func codexListedName(_ s: SkillRecord) -> String {
        guard s.scope == .plugin, let id = s.pluginId else { return s.name }
        return "\(CodexPluginPolicy.name(of: id)):\(s.name)"
    }

    /// The window the skills budget is 2 % of: the model's own (`CodexConfig.resolvedContextWindow`), for the
    /// configured model or else the one the newest session ran, and the window a session recorded only when
    /// neither is known. The recorded one is the usable part, 95 % of the model's: from it the budget came out at
    /// 5,168 tokens where Codex allows 5,440, and replaying this Mac's newest listing at 5,168 shortens 16
    /// descriptions where Codex shortened 9.
    static func codexSkillWindow(codex: CodexConfig, recordedWindow: Int?, recordedModel: String?) -> Int? {
        (codex.model ?? recordedModel).flatMap(codex.resolvedContextWindow(model:)) ?? recordedWindow
    }

    static func codexSkillBudget(contextWindow: Int?, configuredMaxTokens: Int?) -> CodexSkillBudget {
        if let t = configuredMaxTokens, t > 0 { return .tokens(min(t, codexMaxConfiguredSkillTokens)) }
        // The window is a number out of an agent's file (`model_context_window`), and `w * 2` traps above `Int.max / 2`.
        if let w = contextWindow, w > 0 { return .tokens(max(1, min(w, Int.max / codexSkillWindowPercent) * codexSkillWindowPercent / 100)) }
        return .characters(codexDefaultSkillChars)
    }

    struct CodexSkillLine {
        var name: String
        var description: String
        var path: String
        var scopeRank: Int          // system 0, admin 1, repo 2, user 3 (Codex keeps lower ranks first)
        /// The folder the skill was found under (`SkillCatalogEntry::alias_root`), which the aliased listing
        /// shortens `path` against. Nil keeps the path whole in that listing too.
        var root: String? = nil
        /// Where that folder comes in Codex's own order of roots — user, system, plugins, project — which is
        /// the order the aliases are numbered in.
        var rootRank = 0
        /// What the line calls the file, where that is not `path`: `r4/build-report/SKILL.md` in the aliased
        /// listing.
        var locator: String? = nil
        func render(descriptionChars: Int? = nil) -> String {
            let d = descriptionChars.map { String(description.prefix($0)) } ?? description
            let file = locator ?? path
            return d.isEmpty ? "- \(name): (file: \(file))\n" : "- \(name): \(d) (file: \(file))\n"
        }
    }

    /// `truncate_catalog_skill_description`: over 1,024 characters, the first 1,021 and "...".
    static func codexCatalogDescription(_ description: String) -> String {
        guard description.count > codexCatalogDescriptionChars else { return description }
        return String(description.prefix(codexCatalogDescriptionChars - 3)) + "..."
    }

    /// One way of rendering the listing: each line, what it was allocated, and — when the paths are shortened
    /// against a table of roots — that table and what it takes out of the budget.
    struct CodexListing {
        var lines: [CodexSkillLine]
        var allocation: [CodexSkillAllocation]
        var rootLines: [String] = []
        var tableCost = 0

        var omitted: Int { allocation.filter { $0 == .omitted }.count }
        var included: Int { lines.count - omitted }
        /// Description characters the budget took away, omitted lines' included — what codex-rs compares two
        /// renders by after the number of skills each includes.
        var shortenedChars: Int {
            zip(lines, allocation).reduce(0) { sum, pair in
                switch pair.1 {
                case .omitted: sum + pair.0.description.count
                case .chars(let n): sum + max(0, pair.0.description.count - n)
                }
            }
        }
        /// What the listing as rendered costs, table included (`rendered_catalog_cost`).
        func cost(_ budget: CodexSkillBudget) -> Int {
            tableCost + zip(lines, allocation).reduce(0) { sum, pair in
                switch pair.1 {
                case .omitted: sum
                case .chars(let n): sum + budget.cost(pair.0.render(descriptionChars: n))
                }
            }
        }
        /// What it would cost with every description whole: what the listing needs, against the budget it has.
        func fullCost(_ budget: CodexSkillBudget) -> Int { tableCost + lines.reduce(0) { $0 + budget.cost($1.render()) } }
    }

    /// `render_available_skills` (codex-rs 0.155): the listing with whole paths, or one with its paths shortened
    /// against a table of roots where that does better — more skills included, then fewer description characters
    /// taken, then a lower cost. (0.148 tried the second only once the first had to shorten something; the two
    /// shorten the same descriptions and differ only in what a listing within budget costs.) This Mac's newest
    /// Codex session used the aliased one: 11 roots, 58 skills, 9 descriptions shortened to about 510
    /// characters, where whole paths would have shortened 21.
    static func codexListing(_ lines: [CodexSkillLine], budget: CodexSkillBudget) -> CodexListing {
        let whole = CodexListing(lines: lines, allocation: codexAllocate(lines, budget: budget))
        guard let aliased = codexAliasedListing(lines, budget: budget) else { return whole }
        if aliased.included != whole.included { return aliased.included > whole.included ? aliased : whole }
        if aliased.shortenedChars != whole.shortenedChars { return aliased.shortenedChars < whole.shortenedChars ? aliased : whole }
        return aliased.cost(budget) < whole.cost(budget) ? aliased : whole
    }

    /// `build_aliased_catalog`: roots named `r0`, `r1`, … in Codex's order, each path shortened against the
    /// longest root it lies under, and the budget reduced by what the table adds to the section.
    static func codexAliasedListing(_ lines: [CodexSkillLine], budget: CodexSkillBudget) -> CodexListing? {
        let roots = codexAliasRoots(lines)
        guard !roots.isEmpty else { return nil }
        let names = roots.indices.map { "r\($0)" }
        let rootLines = zip(names, roots).map { "- `\($0)` = `\($1)`" }
        // Never below zero, as codex-rs's `saturating_sub` has it: the aliased intro is the shorter of the two, and a
        // table of one short root can come out cheaper than nothing.
        let tableCost = max(0, budget.cost(codexSkillsSection(aliased: true, rootLines: rootLines)) - budget.cost(codexSkillsSection(aliased: false, rootLines: [])))
        guard tableCost < budget.limit else { return nil }
        let shortened = lines.map { line -> CodexSkillLine in
            guard line.root != nil else { return line }
            var best: (name: String, length: Int, suffix: Substring)? = nil
            for (name, root) in zip(names, roots) {
                var base = Substring(root)
                while base.hasSuffix("/") { base = base.dropLast() }
                guard line.path.hasPrefix(base + "/") else { continue }
                if best == nil || root.count > best!.length { best = (name, root.count, line.path.dropFirst(base.count + 1)) }
            }
            var l = line
            if let best { l.locator = "\(best.name)/\(best.suffix)" }
            return l
        }
        let reduced: CodexSkillBudget = switch budget {
        case .tokens(let n): .tokens(n - tableCost)
        case .characters(let n): .characters(n - tableCost)
        }
        return CodexListing(lines: shortened, allocation: codexAllocate(shortened, budget: reduced), rootLines: rootLines, tableCost: tableCost)
    }

    /// `shared_host_alias_roots`: each skill's own root, except that a plugin with a single skill in the listing
    /// shares its marketplace folder with the others like it — `…/plugins/cache/openai-primary-runtime` stands for
    /// four such plugins on this Mac.
    static func codexAliasRoots(_ lines: [CodexSkillLine]) -> [String] {
        let rooted = lines.filter { $0.root != nil }.sorted { ($0.rootRank, $0.root!) < ($1.rootRank, $1.root!) }
        var skillsPerPlugin: [String: Int] = [:]
        for line in rooted { if let v = pluginVersionFolder(line.root!) { skillsPerPlugin[v, default: 0] += 1 } }
        var seen = Set<String>(), out: [String] = []
        for line in rooted {
            var root = line.root!
            if let v = pluginVersionFolder(root), (skillsPerPlugin[v] ?? 0) <= 1 { root = pluginMarketplaceFolder(root) ?? root }
            if seen.insert(root).inserted { out.append(root) }
        }
        return out
    }

    /// `…/plugins/cache/<marketplace>` for a path under it.
    static func pluginMarketplaceFolder(_ path: String) -> String? {
        // Standardised first, and the walk checked for progress: `deletingLastPathComponent()` cannot go up from a
        // `..` (the parent of `/a/..` is `/a/..`), so a skill path with one in it — `CODEX_HOME=/me/work/../.codex`
        // — never reached `/`, and the forecast spun a core for as long as the app ran.
        var candidate = URL(fileURLWithPath: path).standardizedFileURL
        while candidate.path != "/" {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return nil }
            if parent.lastPathComponent == "cache", parent.deletingLastPathComponent().lastPathComponent == "plugins" { return candidate.path }
            candidate = parent
        }
        return nil
    }

    /// `…/plugins/cache/<marketplace>/<plugin>/<version>` for a path under it.
    static func pluginVersionFolder(_ path: String) -> String? {
        // The same spelling `pluginMarketplaceFolder` walks, so the prefix it returns is a prefix of this string.
        let path = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let market = pluginMarketplaceFolder(path) else { return nil }
        let rest = path.dropFirst(market.count).split(separator: "/")
        guard rest.count >= 2 else { return nil }
        return "\(market)/\(rest[0])/\(rest[1])"
    }

    /// `render_available_skills_body` with no skill lines: the section around them, which is all the table's cost
    /// is measured on.
    static func codexSkillsSection(aliased: Bool, rootLines: [String]) -> String {
        var lines = ["## Skills", aliased ? codexIntroWithHostAliases : codexIntroWithSourceLocators]
        if !rootLines.isEmpty { lines.append("### Skill roots"); lines += rootLines }
        lines.append("### Available skills")
        return "\n" + lines.joined(separator: "\n") + "\n"
    }
    static let codexIntroWithSourceLocators = "A skill is a set of instructions provided through a `SKILL.md` source. Below is the list of skills that can be used. Each entry includes a name, description, and source locator. `file` locators are on the host filesystem, `executor package` locators are owned by their execution environment, `orchestrator package` locators are opaque package identifiers, and `custom resource` locators use their provider's access mechanism."
    static let codexIntroWithHostAliases = "A skill is a set of local instructions to follow that is stored in a `SKILL.md` file. Below is the list of skills that can be used. Each entry includes a name, description, and a short path that can be expanded into an absolute path using the skill roots table."

    enum CodexSkillAllocation: Equatable { case chars(Int), omitted }

    /// Mirrors `allocate_skill_lines`: everything fits → full; name lines fit → descriptions share the remainder evenly
    /// (one character per skill per round); otherwise trailing skills are omitted whole, in scope order.
    static func codexAllocate(_ lines: [CodexSkillLine], budget: CodexSkillBudget) -> [CodexSkillAllocation] {
        let full = lines.reduce(0) { $0 + budget.cost($1.render()) }
        if full <= budget.limit { return lines.map { .chars($0.description.count) } }
        let minimum = lines.reduce(0) { $0 + budget.cost($1.render(descriptionChars: 0)) }
        if minimum <= budget.limit {
            var remaining = budget.limit - minimum
            var alloc = [Int](repeating: 0, count: lines.count)
            var extra = [Int](repeating: 0, count: lines.count)
            var progress = true
            // Not `remaining > 0`: with the budget spent, a line can still take the characters that fit in the
            // token it has already paid for (a token is four bytes), and codex-rs's loop keeps going until no line
            // can. Stopping at zero left this Mac's listing 1–3 characters short on five of its nine shortened lines.
            while progress {
                progress = false
                for i in lines.indices where alloc[i] < lines[i].description.count {
                    let next = alloc[i] + 1
                    // Cost of the description prefix beyond the minimum line (space + chars, rounded the way Codex rounds).
                    let cost = budget.cost(lines[i].render(descriptionChars: next)) - budget.cost(lines[i].render(descriptionChars: 0))
                    let delta = cost - extra[i]
                    if delta <= remaining { remaining -= delta; extra[i] = cost; alloc[i] = next; progress = true }
                }
            }
            return alloc.map { .chars($0) }
        }
        var used = 0
        return lines.map { l in
            let next = used + budget.cost(l.render(descriptionChars: 0))
            if next <= budget.limit { used = next; return .chars(0) }
            return .omitted
        }
    }

    struct FileTokenCache {
        var tokens: [String: Int] = [:]
        /// A `.mcp.json` or plugin manifest's servers by name, read once per forecast for `claudeAlwaysLoad`.
        var serverMaps: [String: [String: [String: Any]]] = [:]
        mutating func tokens(of path: String) -> Int? {
            if let t = tokens[path] { return t }
            guard let text = FS.readString(URL(fileURLWithPath: path), maxBytes: 4_000_000) else { return nil }
            let t = TokenEstimator.estimate(InstructionScanner.stripHTMLComments(text))
            tokens[path] = t
            return t
        }
        /// The `@imports` of a file the forecast reads off disk — a parent folder's CLAUDE.md, a file an import leads to —
        /// found as `InstructionScanner` finds a scanned file's, outside front matter, comments and code.
        var imports: [String: [String]] = [:]
        mutating func claudeImports(of path: String) -> [String] {
            if let i = imports[path] { return i }
            let text = FS.readString(URL(fileURLWithPath: path), maxBytes: 4_000_000) ?? ""
            let i = InstructionScanner.claudeImports(in: InstructionScanner.stripHTMLComments(FrontMatter.parse(text).body))
            imports[path] = i
            return i
        }
        mutating func servers(in path: String) -> [String: [String: Any]] {
            if let m = serverMaps[path] { return m }
            let m = PluginScanner.mcpServers(in: URL(fileURLWithPath: path))
            serverMaps[path] = m
            return m
        }
    }

    // MARK: Project-specific items

    /// `claudeModel` is the model the listing is sent to (`claudeListingModel`); nil falls back to `settings.json`.
    /// `codexVersion` decides whether `skills.max_context_tokens` is in force (`codexReadsSkillsMaxContextTokens`).
    /// `loginEnvironment` and `deferredToolRecords` — the project's sessions newest first, each with Claude Code's record
    /// of the tools it deferred or nil — decide how a Claude Code server's tools are charged (`claudeMCPPlan`).
    static func projectItems(agent: AgentKind, project: String, inv: Inventory, bench: [String: MCPBenchResult], claude: ClaudeConfig, codex: CodexConfig, claudeWindow: Int, codexWindow: Int? = nil, codexSkillWindow: Int? = nil, codexVersion: String? = nil, claudeModel: String? = nil,
                             loginEnvironment: [String: String] = [:], deferredToolRecords: [DeferredToolNames?] = [], projectMemory: ProjectMemoryContextCost? = nil, cache: inout FileTokenCache) -> ProjectItems {
        var items: [ContextItem] = []
        // A project's own settings name its model before the user's do — `.claude/settings.local.json`, then
        // `.claude/settings.json`, as Claude Code merges them — and the window and listing budget are that model's. Read
        // from the user's files alone, a project pinned to a 200K model was forecast against the user's 1M one.
        let projectModel = agent == .claude
            ? claude.projectSettingsFiles(project).lazy.compactMap { ($0.dict["model"] as? String)?.nonEmpty }.first : nil
        let listingModel = projectModel ?? claudeModel ?? claude.model
        let window: Int = {
            switch agent {
            case .claude: return ClaudeModelBudget.window(model: listingModel, fallback: claudeWindow)
            case .codex: return codexWindow ?? agent.defaultContextWindow
            default: return agent.defaultContextWindow
            }
        }()
        var unit = "chars"
        var budgetSource = ""
        var usageOrderUncertain = false
        // Records carry the path the scan walked; `project` is that path with the `/private` prefix macOS
        // hides dropped. See `ProjectAssembler.matches` — an exact compare matches neither, so every
        // project-scoped item of such a project (its CLAUDE.md, rules, skills, sub-agents, MCP schemas,
        // session-start hooks) fell out of the forecast and left only what is user-scoped. A temporary
        // folder is excluded from forecasting above, so this reaches the `/private` projects that are not
        // one; the Projects view's own counts had the same defect for all of them.
        func isProject(_ p: String?) -> Bool { ProjectAssembler.matches(p, project: project) }
        func add(_ c: ContextCategory, _ label: String, _ tokens: Int, path: String? = nil, note: String? = nil, deferred: Bool = false, bytes: Int = 0,
                 unknown: Bool = false, link: InventoryLink? = nil, loading: MCPToolLoading? = nil) {
            items.append(ContextItem(category: c, label: label, tokens: tokens, bytes: bytes, path: path, note: note, isEstimated: true, deferred: deferred,
                                     tokensUnknown: unknown, link: link, toolLoading: loading))
        }
        let instr = inv.instructionFiles
        let home = FS.home.path
        // A file the forecast reads off disk itself — a parent folder's CLAUDE.md, an `@import`, a Codex AGENTS.md
        // above the project — links to Inventory only when the scan listed the same path; `InstructionFileRecord`'s
        // id is its path.
        let listedInstructionPaths = Set(instr.map(\.path))
        func instructionLink(_ path: String) -> InventoryLink? {
            listedInstructionPaths.contains(path) ? .instructionFile(path) : nil
        }

        // ---- Instruction files ----
        switch agent {
        case .claude:
            // Ancestors (excluding home-level user file). Claude Code reads, in every folder above the one it starts in,
            // its CLAUDE.md, its .claude/CLAUDE.md, the rules in its .claude/rules and its CLAUDE.local.md (2.1.294). Only
            // the first and last were charged, so a monorepo's `.claude/CLAUDE.md` and rules were missing from every
            // forecast of a folder inside it — and nothing called the total incomplete.
            let parentFiles = ancestors(of: project).flatMap { dir in ["CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md"].map { dir + "/" + $0 } }
                .filter { $0 != home + "/.claude/CLAUDE.md" && FS.exists(URL(fileURLWithPath: $0)) && !FS.isDirectory(URL(fileURLWithPath: $0)) }
            // AGENTS.md as Claude Code reads it (`InstructionScanner.claudeReadsAgentsMd`): with no CLAUDE file in the project
            // or above it, every AGENTS.md and .claude/AGENTS.md from the project up loads at the start. The project's own
            // AGENTS.md is the scan's record, charged with the project's files below; these are the ones only on disk.
            let agentsFiles = InstructionScanner.claudeReadsAgentsMd(in: project, mode: claude.instructionFilesMode,
                                                                     version: inv.agents.first { $0.kind == .claude }?.version, home: home)
                ? (ancestors(of: project).flatMap { [$0 + "/AGENTS.md", $0 + "/.claude/AGENTS.md"] } + [project + "/.claude/AGENTS.md"])
                    .filter { FS.exists(URL(fileURLWithPath: $0)) && !FS.isDirectory(URL(fileURLWithPath: $0)) }
                : []
            // Read as the scan reads a project's own rules. The home folder's are the user's rules, charged below.
            let parentRules: [InstructionFileRecord] = ancestors(of: project).filter { $0 != home }.flatMap { dir -> [InstructionFileRecord] in
                let rules = URL(fileURLWithPath: dir).appending(path: ".claude/rules")
                guard let en = FS.deepEnumerator(of: rules, keys: nil) else { return [] }
                var found: [InstructionFileRecord] = []
                for case let f as URL in en where f.pathExtension == "md" {
                    // Spelled under the folder as the forecast names it: the enumerator hands back resolved paths.
                    let file = rules.appending(path: FS.relativePath(of: f, from: rules))
                    if let r = InstructionScanner.record(file, kind: .claudeRule, loadedBy: [.claude], projectPath: dir) { found.append(r) }
                }
                return found.sorted { $0.path < $1.path }
            }
            func isPathScoped(_ r: InstructionFileRecord) -> Bool { if case .pathScoped = r.loadPolicy { true } else { false } }
            func loadsAtStart(_ r: InstructionFileRecord) -> Bool {
                switch r.kind {
                case .userClaudeMd: return true
                case .userClaudeRule: return r.loadPolicy == .always
                case .claudeMd, .claudeLocalMd: return isProject(r.projectPath)
                case .agentsMd: return isProject(r.projectPath) && r.loadedBy.contains(.claude)
                case .claudeRule: if case .pathScoped = r.loadPolicy { return false } else { return isProject(r.projectPath) }
                default: return false
                }
            }
            // Claude Code reads a file once, whichever file names it (`processedPaths`, 2.1.294): an import of one of the
            // files charged here, or of one imported already — by CLAUDE.md and CLAUDE.local.md both, or twice down one
            // chain — adds nothing, and is charged once, to the first file that imports it.
            var loaded = Set(parentFiles + agentsFiles + parentRules.filter { !isPathScoped($0) }.map(\.path) + instr.filter(loadsAtStart).map(\.path))
            // An import out of the project is followed from the user's own files, and from the project's — a parent
            // folder's CLAUDE.md among them — only once the person has allowed that: `hasClaudeMdExternalIncludesApproved`
            // on the entry `~/.claude.json` keeps for the repository. "Out" is beside or above the folder Claude Code
            // starts in, the file's real path compared without regard to case, as Claude Code compares them.
            func realPath(_ path: String) -> String {
                ProjectAssembler.normalize(URL(fileURLWithPath: path).resolvingSymlinksInPath().path).lowercased()
            }
            // Only an actual project import needs this policy. `projectEntry` bridges the captured projects
            // dictionary, so doing it eagerly for every forecast made even projects with no imports repeat
            // that work hundreds of times. Resolve it once, when the first restricted import is reached.
            var importScope: (externalApproved: Bool, root: String)?
            func projectImportScope() -> (externalApproved: Bool, root: String) {
                if let importScope { return importScope }
                let approved = (GitRoots.of(project).map { [$0.repository, $0.main].compactMap { $0 } } ?? [project])
                    .contains { claude.projectEntry($0)?.bool("hasClaudeMdExternalIncludesApproved") == true }
                let scope = (externalApproved: approved, root: realPath(project))
                importScope = scope
                return scope
            }
            // `@imports` as Claude Code follows them (`G$`): from every file that loads at the start, and on into the files
            // those import, down to depth 4 — the importing file is depth 0, and Claude Code reads none deeper (`lJn = 5`).
            // Taken one level deep and from the project's CLAUDE.md files alone, the user CLAUDE.md Herdway's own bridge
            // fix writes — the one line `@~/.codex/AGENTS.md` — was charged its five tokens, and the AGENTS.md Claude
            // Code loads through it nothing.
            func chargeImports(_ imports: [String], of file: String, anywhere: Bool, depth: Int = 1) {
                let base = URL(fileURLWithPath: file).deletingLastPathComponent()
                for imp in imports {
                    let target = imp.hasPrefix("~") ? FS.expandTilde(imp) : imp.hasPrefix("/") ? imp : base.appending(path: imp).standardizedFileURL.path
                    if !anywhere {
                        let scope = projectImportScope()
                        if !scope.externalApproved {
                            let real = realPath(target)
                            guard real == scope.root || real.hasPrefix(scope.root + "/") else { continue }
                        }
                    }
                    guard loaded.insert(target).inserted, let t = cache.tokens(of: target) else { continue }
                    add(.instructions, "@" + imp, t, path: target, note: "Imported by \(URL(fileURLWithPath: file).lastPathComponent)", link: instructionLink(target))
                    if depth < 4 { chargeImports(cache.claudeImports(of: target), of: target, anywhere: anywhere, depth: depth + 1) }
                }
            }
            func chargeRecordImports(_ r: InstructionFileRecord) {
                chargeImports(r.imports.filter { !r.missingImports.contains($0) }, of: r.path, anywhere: r.kind == .userClaudeMd || r.kind == .userClaudeRule)
            }
            for r in instr where r.kind == .userClaudeMd || (r.kind == .userClaudeRule && r.loadPolicy == .always) {
                add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
                chargeRecordImports(r)
            }
            for r in instr where r.kind == .userClaudeRule {
                if case .pathScoped(let p) = r.loadPolicy {
                    add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: "Only when editing \(p.joined(separator: ", "))", deferred: true, bytes: r.bytes,
                        unknown: r.unreadable, link: .instructionFile(r.id))
                }
            }
            for p in parentFiles {
                guard let t = cache.tokens(of: p) else { continue }
                add(.instructions, FS.abbreviate(p), t, path: p, note: "Parent directory of the project", link: instructionLink(p))
                chargeImports(cache.claudeImports(of: p), of: p, anywhere: false)
            }
            for p in agentsFiles {
                guard let t = cache.tokens(of: p) else { continue }
                add(.instructions, FS.abbreviate(p), t, path: p, note: p.hasPrefix(project + "/") ? nil : "Parent directory of the project",
                    link: instructionLink(p))
            }
            for r in instr where isProject(r.projectPath) && r.kind == .agentsMd && r.loadedBy.contains(.claude) {
                add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
            }
            for r in parentRules {
                if case .pathScoped(let p) = r.loadPolicy {
                    add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: "Only when editing \(p.joined(separator: ", "))", deferred: true, bytes: r.bytes,
                        unknown: r.unreadable, link: instructionLink(r.path))
                } else {
                    add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: "Parent directory of the project", bytes: r.bytes,
                        unknown: r.unreadable, link: instructionLink(r.path))
                    chargeRecordImports(r)
                }
            }
            for r in instr where isProject(r.projectPath) && [.claudeMd, .claudeLocalMd].contains(r.kind) {
                add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
                chargeRecordImports(r)
            }
            for r in instr where isProject(r.projectPath) && r.kind == .claudeRule {
                if case .pathScoped(let p) = r.loadPolicy {
                    add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: "Only when editing \(p.joined(separator: ", "))", deferred: true, bytes: r.bytes,
                        unknown: r.unreadable, link: .instructionFile(r.id))
                } else {
                    add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
                    chargeRecordImports(r)
                }
            }
            if let m = instr.first(where: { isProject($0.projectPath) && $0.kind == .memoryIndex }) {
                add(.memory, "MEMORY.md (auto memory index)", min(m.tokensEstimate, 6_400), path: m.path, note: m.warnings.first ?? "First 200 lines / 25 KB load every session", bytes: m.bytes,
                    unknown: m.unreadable, link: .instructionFile(m.id))
            }
        case .codex:
            // The global file Codex loads — the override when it has any text, else AGENTS.md — never both.
            for r in instr where [.agentsMd, .agentsOverride].contains(r.kind) && r.projectPath == nil && r.loadedBy.contains(.codex) {
                add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
            }
            // `project_doc_max_bytes`, the budget Codex shares across these files (`project_doc.rs`): 32 KiB unless the
            // file sets one, and no project file at all at 0. Fixed at 32 KiB, a 40 KB AGENTS.md under a 64 KiB setting
            // was charged four fifths of itself and called truncated, and one Codex never sends at 0 was charged whole.
            let limit = codex.projectDocMaxBytes ?? 32_768
            var budget = limit
            // And then the names `project_doc_fallback_filenames` lists: a project holding only the CLAUDE.md that
            // setting names was charged no instructions at all, and the calibration took what Codex sent for its own.
            var names = ["AGENTS.override.md", "AGENTS.md"]
            for name in codex.projectDocFallbackFilenames where !names.contains(name) { names.append(name) }
            for dir in limit > 0 ? gitAncestors(of: project) + [project] : [] {
                // One file per directory: the first of these that exists, as Codex takes it (`agents_md.rs`), even
                // an empty one. Both were charged when a directory held both.
                guard let p = names.lazy.map({ dir + "/" + $0 })
                        .first(where: { FS.exists(URL(fileURLWithPath: $0)) && !FS.isDirectory(URL(fileURLWithPath: $0)) }),
                      let t = cache.tokens(of: p) else { continue }
                let bytes = Int(FS.targetFileSize(URL(fileURLWithPath: p)))
                let capped = min(bytes, max(0, budget)); budget -= bytes
                add(.instructions, FS.abbreviate(p), capped < bytes ? Int(Double(t) * Double(capped) / Double(max(1, bytes))) : t, path: p, note: capped < bytes ? "Truncated by project_doc_max_bytes (\(limit % 1_024 == 0 ? "\(limit / 1_024) KB" : "\(limit.formatted()) bytes"))" : (dir == project ? nil : "Parent directory inside the repo"), bytes: bytes,
                    link: instructionLink(p))
            }
        case .cursor:
            for r in instr where isProject(r.projectPath) && [.agentsMd, .cursorrules].contains(r.kind) {
                add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
            }
            for r in instr where isProject(r.projectPath) && r.kind == .cursorRule {
                add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: r.loadPolicy.label, deferred: r.loadPolicy != .always, bytes: r.bytes,
                    unknown: r.unreadable, link: .instructionFile(r.id))
            }
        case .antigravity:
            // `~/.gemini/GEMINI.md`, then the project's GEMINI.md and AGENTS.md — "the system walks up from the current
            // working directory to the repository root and loads these files" — then its always-on rules. Rules whose
            // trigger is `model_decision`, `glob` or `manual` are offered by name and description, and are deferred.
            //
            // What is sent inline is held to the bundled rules guide's "Size Limits and Context Budget" (2.18.1): each
            // file is cut at 24,000 bytes, and always-on and global rules share a 20,000-token budget, past which a rule
            // is "demoted from full inline text to file path pointers". Every one of these files is a rule in the prompt
            // it sends (`RULE[user_global]`, `RULE[AGENTS.md]`). Charged at full size, a 100 KB GEMINI.md read as 25K
            // tokens where Antigravity sends at most 6K, beside the scan's own warning that it truncates the rest.
            var rulesBudget = Self.antigravityRulesBudgetTokens
            func addInline(_ c: ContextCategory, _ label: String, _ tokens: Int, path: String, note: String?, bytes: Int, unknown: Bool = false, link: InventoryLink?) {
                let size = bytes > 0 ? bytes : Int(FS.targetFileSize(URL(fileURLWithPath: path)))
                let cut = size > Self.antigravityRuleFileBytes
                let sent = cut ? Int(Double(tokens) * Double(Self.antigravityRuleFileBytes) / Double(size)) : tokens
                if !unknown, sent > rulesBudget {
                    add(c, label, Int(Double(path.count + 40) / charsPerToken), path: path,
                        note: "Over Antigravity's 20,000-token rules budget: sent as a path to read on demand", bytes: size, link: link)
                    return
                }
                if !unknown { rulesBudget -= sent }
                add(c, label, sent, path: path, note: cut ? "Truncated at Antigravity's 24,000-byte rule limit" : note, bytes: size, unknown: unknown, link: link)
            }
            for r in instr where r.kind == .userGeminiMd {
                addInline(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: nil, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
            }
            for dir in gitAncestors(of: project) {
                for name in ["GEMINI.md", "AGENTS.md"] {
                    let p = dir + "/" + name
                    if FS.exists(URL(fileURLWithPath: p)), !FS.isDirectory(URL(fileURLWithPath: p)), let t = cache.tokens(of: p) {
                        addInline(.instructions, FS.abbreviate(p), t, path: p, note: "Parent directory inside the repo", bytes: 0, link: instructionLink(p))
                    }
                }
            }
            for r in instr where isProject(r.projectPath) && [.geminiMd, .agentsMd].contains(r.kind) && r.loadedBy.contains(.antigravity) {
                addInline(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: nil, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
            }
            for r in instr where r.kind == .antigravityRule && (r.projectPath == nil || isProject(r.projectPath)) {
                if r.loadPolicy == .always {
                    addInline(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: nil, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
                } else {
                    add(.rules, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, note: r.loadPolicy.label, deferred: true, bytes: r.bytes, unknown: r.unreadable,
                        link: .instructionFile(r.id))
                }
            }
        case .opencode:
            // With the user's CLAUDE.md, where that is the global rules file OpenCode picked (`scanOpenCodeUser`).
            var seenOpenCodeInstructions = Set<String>()
            for r in instr where r.kind == .opencodeInstruction || r.isGlobalOpenCodeInstruction == true || (r.kind == .userClaudeMd && r.loadedBy.contains(.opencode)) {
                if seenOpenCodeInstructions.insert(r.path).inserted {
                    add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
                }
            }
            // By the scan's own reading of which file OpenCode picks: AGENTS.md over CLAUDE.md, never `.claude/CLAUDE.md`.
            for r in instr where isProject(r.projectPath) && [.agentsMd, .claudeMd].contains(r.kind) && r.loadedBy.contains(.opencode) {
                if seenOpenCodeInstructions.insert(r.path).inserted {
                    add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
                }
            }
        case .copilot:
            for r in instr where isProject(r.projectPath) && [.copilotInstructions, .agentsMd].contains(r.kind) {
                add(.instructions, FS.abbreviate(r.path), r.tokensEstimate, path: r.path, bytes: r.bytes, unknown: r.unreadable, link: .instructionFile(r.id))
            }
        }

        // ---- Skill listing ----
        // Everything the agent scans for this project, minus what it will not put in the model's listing.
        // Restricted skills (`user-invocable: false`, `skillOverrides: name-only`) still occupy listing space,
        // so they are kept here; only disabled ones and each agent's manual-only skills drop out — and, for
        // Claude Code, `skillOverrides: user-invocable-only`, which 2.1.280 keeps out of the model's listing
        // (`Mj`) while leaving `/name` typable. It was charged as a listed skill.
        let resolvedSkills = CapabilityResolver.skills(in: inv, agent: agent, project: project)
        if resolvedSkills.isEmpty {
            // One row per file: two issues in one file differ only in their note, and made two rows with one id.
            var reported: Set<String> = []
            for source in inv.capabilityIssues(agent: agent, context: .project(project)) where source.affectsSkills && reported.insert(source.sourceFile).inserted {
                add(.skills, "Skill configuration unavailable", 0, path: source.sourceFile, note: source.issue, unknown: true)
            }
        }
        var seenSkills = Set<String>()
        let visibleSkills = resolvedSkills.filter { $0.state.isListed }.compactMap { item -> SkillRecord? in
            guard seenSkills.insert(item.binding.physicalPath + "|" + (item.binding.pluginId ?? "")).inserted else { return nil }
            var skill = item.skill
            skill.path = item.binding.path; skill.skillFilePath = item.binding.skillFilePath
            skill.scope = item.binding.scope; skill.projectPath = item.binding.projectPath
            skill.configurationStates = [agent: item.state]
            return skill
        }
        for item in resolvedSkills where item.state.availability == .unknown {
            add(.skills, item.skill.name, 0, path: item.binding.skillFilePath, note: item.state.reason, unknown: true, link: .skill(item.skill.id))
        }
        // A plugin's commands, sub-agents and hooks are scanned once, with no project, when any project enables the
        // plugin. Skills and servers above are held to the plugin's state in this project (`CapabilityResolver`), and
        // these must be too: a plugin enabled in one project's settings was charged to every other forecast — and to
        // a project whose own settings turn it off — beside an Inventory that called the same records disabled there.
        let pluginScope = CapabilityResolver.ProjectScope(project, in: inv)
        let pluginPolicies = inv.scopedPolicies(agent, scope: pluginScope)
        var pluginLoads: [String: Bool] = [:]
        func pluginApplies(_ id: String?, from projectPath: String?) -> Bool {
            guard let id, inv.capabilityPolicies != nil else { return true }
            let key = id + "|" + (projectPath ?? "")
            if let known = pluginLoads[key] { return known }
            // A parent that was not captured is left as it was charged: nothing here says it is off.
            let loads = inv.plugins.first { $0.agent == agent && $0.identifier == id && $0.projectPath == projectPath }
                .map { CapabilityResolver.pluginState($0, policies: pluginPolicies).isAvailable } ?? true
            pluginLoads[key] = loads
            return loads
        }
        // A command hidden from the model is in no listing, like a skill that is: charged, it took listing budget
        // from the entries Claude Code does send and could tip a listing that fits into "descriptions dropped".
        let commands = inv.commands.filter {
            $0.agent == agent && ($0.projectPath == nil || isProject($0.projectPath)) && !(agent == .claude && $0.disableModelInvocation == true)
                && pluginApplies($0.pluginId, from: $0.projectPath)
        }
        var listingChars = 0
        var budgetChars = 0
        var culled: [String] = []
        var truncated: [String] = []
        switch agent {
        case .claude:
            // Built and budgeted by `ClaudeSkillListing`, which is Claude Code 2.1.280's own assembly (`JBt`/`Fmt`).
            // This branch used to carry the model that type replaced — `name + 4 + description` per skill, no
            // joins, `when_to_use` joined with a space, a `name-only` skill charged its whole description, the
            // bundled skills at 6,500, `SLASH_COMMAND_TOOL_CHAR_BUDGET` ignored, and descriptions dropped least-used
            // first until the total fitted — so the Doctor's "silently dropped" finding, the Switches row and the
            // Skills header were all computed from a listing Claude Code does not build.
            let maxDesc = claude.skillListingMaxDescChars
            let fraction = claude.skillListingBudgetFraction
            let override = ClaudeSkillListing.budgetOverride(claude.envOverrides["SLASH_COMMAND_TOOL_CHAR_BUDGET"])
            budgetChars = ClaudeSkillListing.budget(window: window, charsPerToken: ClaudeModelBudget.charsPerToken(model: listingModel),
                                                    fraction: fraction, override: override)
            // The budget in the user's own terms, written once. The note under a dropped description used to
            // name a literal "1 %" — the built-in default — while the fraction it was computed from is a
            // setting, and the Doctor's own card offers to raise it to 2 % and to 4 %. Applying that fix left
            // the Projects table saying "dropped by the 1 % listing budget" over a budget that was no longer
            // 1 %, next to a Doctor finding, a Switches row and a Skills header that all read the setting. With
            // the env override set the fraction plays no part, and saying "1 % of the window" would be false.
            budgetSource = override.map { "SLASH_COMMAND_TOOL_CHAR_BUDGET=\($0) in settings.json's env" }
                ?? "\(Format.settingPercent(fraction)) of the \(Format.tokens(window)) context window"

            // Entry order is the tie-break among equally used skills (`render` keeps equals in the order given,
            // as Claude Code's stable sort keeps its own list's order). Herdway does not reproduce Claude Code's
            // source order, so it fixes one of its own: skills by listing name then path, then commands the same
            // way, then the bundled pseudo-entry (protected, so its place changes nothing but its row's
            // position). Sorted here rather than trusting the inventory's order, so two scans of unchanged files
            // — and a fixture built in any order — drop the same descriptions. Where two never-used skills
            // compete for the last of the budget, Claude Code may keep the other one.
            usageOrderUncertain = visibleSkills.contains { skill in
                let use = skill.recordedUsage(for: .claude)
                return use.count == nil || (use.coverage.values.contains(where: \.incomplete)
                    && !use.assigned.contains { $0.source == .nativeCounter })
            }
            let skillEntries = visibleSkills.map { s in
                ClaudeSkillListing.Entry(name: ClaudeSkillListing.listingName(s),
                                         description: ClaudeSkillListing.descriptionText(s.description, whenToUse: s.whenToUse),
                                         nameOnly: ClaudeSkillListing.overrideMode(s) == "name-only",
                                         usage: ClaudeSkillListing.usageScore(count: s.recordedUsage(for: .claude).count ?? 0, lastUsed: s.recordedUsage(for: .claude).last),
                                         path: s.path)
            }.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
            // A command record carries no last-use date, so its count stands undecayed (`usageScore`).
            let commandEntries = commands.map { c in
                ClaudeSkillListing.Entry(name: ClaudeSkillListing.listingName(c), description: c.description,
                                         usage: ClaudeSkillListing.usageScore(count: c.usageCount, lastUsed: nil), path: c.path)
            }.sorted { ($0.name, $0.path) < ($1.name, $1.path) }
            var entries = skillEntries + commandEntries
            if !claude.disableBundledSkills {
                entries.append(ClaudeSkillListing.Entry(name: ClaudeSkillListing.bundledEntryName, description: "", bundled: true,
                                                        fixedWidth: ClaudeSkillListing.bundledListingWidth))
            }
            let rendered = ClaudeSkillListing.render(entries, budget: budgetChars, maxDesc: maxDesc)
            // What the listing needs with every description whole, joins included — the number the budget is
            // compared with everywhere it is shown.
            listingChars = rendered.fullWidth
            // Dropped by entry, not by name: two visible entries can carry the same name — a project skill beside
            // a user skill of the same name is the case the Doctor's own "installed in N places" finding exists
            // for — and `culled`, which the Doctor prints a count of, names each dropped entry once.
            let droppedIndices = Set(rendered.dropped)
            culled = rendered.dropped.map { entries[$0].name }
            // Shortened (`NFr`) only where the line carries the description: a `name-only` line and a dropped one
            // show none, and the bundled pseudo-entry has no text of its own.
            let cutIndices = Set(entries.indices.filter { i in
                let e = entries[i]
                return !e.nameOnly && !e.bundled && !droppedIndices.contains(i) && e.description.utf16.count > maxDesc
            })
            truncated = entries.indices.filter { cutIndices.contains($0) }.map { entries[$0].name }
            // The record behind each entry, by the path the entry carries: a skill's folder or a command's file.
            // The first record of a path wins, as the entries are one per record.
            var listingLinks: [String: InventoryLink] = [:]
            for s in visibleSkills where listingLinks[s.path] == nil { listingLinks[s.path] = .skill(s.id) }
            for c in commands where listingLinks[c.path] == nil { listingLinks[c.path] = .command(c.id) }
            for (i, e) in entries.enumerated() {
                let baseNote: String? = if droppedIndices.contains(i) {
                    "Description dropped by the listing budget (\(budgetSource); the most used keep theirs first)"
                } else if e.nameOnly {
                    "Listed by name only (skillOverrides: name-only)"
                } else if cutIndices.contains(i) {
                    "Truncated to \(maxDesc) chars"
                } else if e.bundled {
                    "Built into Claude Code; estimate"
                } else {
                    nil
                }
                let note = usageOrderUncertain
                    ? (baseNote.map { $0 + ". " } ?? "") + "Estimated listing; usage order is unavailable or unassigned." : baseNote
                add(.skills, e.name, Int(Double(rendered.lineWidths[i]) / charsPerToken), path: e.path.isEmpty ? nil : e.path, note: note,
                    link: e.bundled ? nil : listingLinks[e.path])
            }
        case .codex:
            // Sized from the model's own window (`codexSkillWindow`), not from the usable part a session records.
            let skillWindow = codexSkillWindow ?? codexWindow
            let configured = codex.skillsMaxContextTokens
            let honoured = configured != nil && Self.codexReadsSkillsMaxContextTokens(version: codexVersion)
            let budget = codexSkillBudget(contextWindow: skillWindow, configuredMaxTokens: honoured ? configured : nil)
            unit = budget.unit
            budgetChars = budget.limit
            let fallback = skillWindow.map { "2% of the \(Format.tokens($0)) model context window" } ?? "8,000-character default; no Codex session has reported its context window yet"
            budgetSource = honoured ? "skills.max_context_tokens in config.toml (Codex caps it at 10,000)"
                : configured != nil ? fallback + "; skills.max_context_tokens is set, but Codex \(codexVersion ?? "") reads it only from \(codexSkillsMaxContextTokensSince)"
                : fallback
            func rank(_ s: SkillRecord) -> Int {
                switch s.scope {
                case .system: 0
                case .enterprise: 1
                case .project: 2
                default: 3
                }
            }
            func rootRank(_ s: SkillRecord) -> Int {
                switch s.scope {
                case .system, .enterprise: 1
                case .plugin: 2
                case .project: 3
                default: 0
                }
            }
            let lines = visibleSkills.map {
                CodexSkillLine(name: Self.codexListedName($0), description: Self.codexCatalogDescription($0.description), path: $0.skillFilePath,
                               scopeRank: rank($0), root: URL(fileURLWithPath: $0.path).deletingLastPathComponent().path, rootRank: rootRank($0))
            }.sorted { ($0.scopeRank, $0.name, $0.path) < ($1.scopeRank, $1.name, $1.path) }
            let listing = codexListing(lines, budget: budget)
            let alloc = listing.allocation
            listingChars = listing.fullCost(budget)
            // A line carries the skill's SKILL.md path, which is what names its record here.
            var lineLinks: [String: InventoryLink] = [:]
            for s in visibleSkills where lineLinks[s.skillFilePath] == nil { lineLinks[s.skillFilePath] = .skill(s.id) }
            for (l, a) in zip(listing.lines, alloc) {
                switch a {
                case .omitted:
                    culled.append(l.name)
                    add(.skills, l.name, 0, path: l.path.replacingOccurrences(of: "/SKILL.md", with: ""), note: "Omitted: over the skills budget (Codex keeps system, admin and repo skills first)",
                        link: lineLinks[l.path])
                case .chars(let n):
                    let shortened = n < l.description.count
                    if shortened { truncated.append(l.name) }
                    add(.skills, l.name, Int(Double(l.render(descriptionChars: n).count) / charsPerToken), path: l.path.replacingOccurrences(of: "/SKILL.md", with: ""),
                        // `budgetSource` and not a literal "2 %": the budget is 2 % of the window only when
                        // Codex has reported one and `skills.max_context_tokens` is unset. Set that key — which
                        // the Doctor's own finding offers to do — and it is the key; with no window reported it
                        // is an 8,000-*character* default, and the note called that a 2 % budget too.
                        note: shortened ? "Description shortened to \(n) of \(l.description.count) chars by the skills budget (\(budgetSource))" : nil,
                        link: lineLinks[l.path])
                }
            }
        case .antigravity:
            // Each skill is a line `- <name> (<path to its SKILL.md>): <description>` in the system prompt's `skills`
            // section (every 2026-09 conversation recorded here). Workflows are listed the same way under "Here is the
            // current list of workflows … in - [slash command] (path): [description] format" (the language server's
            // prompt template, 2.18.1), and the rules guide counts them in the same customization budget as skills.
            budgetChars = 0
            for s in visibleSkills {
                let chars = s.name.count + s.skillFilePath.count + s.description.count + 8   // "- ", " (", "): ", the line break
                listingChars += chars
                add(.skills, s.name, Int(Double(chars) / charsPerToken), path: s.path, link: .skill(s.id))
            }
            for c in commands {
                let chars = c.name.count + c.path.count + c.description.count + 9            // as a skill's, and the "/"
                listingChars += chars
                add(.skills, "/" + c.name, Int(Double(chars) / charsPerToken), path: c.path, note: "Workflow", link: .command(c.id))
            }
        default:
            budgetChars = 0
            for s in visibleSkills {
                let chars = s.name.count + 4 + s.description.count
                listingChars += chars
                add(.skills, s.name, Int(Double(chars) / charsPerToken), path: s.path, link: .skill(s.id))
            }
            for c in commands { add(.skills, c.name, Int(Double(c.name.count + 4 + c.description.count) / charsPerToken), path: c.path, link: .command(c.id)) }
        }

        // ---- Sub-agent roster ----
        let agents = inv.subagents.filter {
            $0.agent == agent && $0.isValid && !$0.disabled && ($0.projectPath == nil || isProject($0.projectPath)) && pluginApplies($0.pluginId, from: $0.projectPath)
        }
        if agent == .claude { add(.agents, "Built-in agents (Explore, Plan, general-purpose, …)", 650, note: "Roster lines Claude Code always includes") }
        for a in agents {
            add(.agents, a.name, Int(Double(a.name.count + a.description.count + a.tools.joined(separator: ", ").count + 12) / charsPerToken), path: a.path,
                link: .subagent(a.id))
        }

        // ---- MCP tool schemas ----
        // One server per name, as the agent starts them (`effectiveMCPServers`): a name defined at two scopes was
        // charged twice, and a user-scope and a local-scope `github` — both kept in `~/.claude.json` — made two
        // rows with the same id in the Projects preflight table.
        let resolvedServers = CapabilityResolver.mcp(in: inv, agent: agent, project: project)
        if resolvedServers.isEmpty {
            var reported: Set<String> = []
            for source in inv.capabilityIssues(agent: agent, context: .project(project)) where source.affectsMCP && reported.insert(source.sourceFile).inserted {
                add(.mcpTools, "MCP configuration unavailable", 0, path: source.sourceFile, note: source.issue, unknown: true)
            }
        }
        let servers = resolvedServers.filter { $0.state.isAvailable }.map { item in
            (server: item.server, shadowed: resolvedServers.filter { $0.overridingID == item.id }.map(\.server))
        }
        for item in resolvedServers where item.state.availability == .unknown {
            add(.mcpTools, item.server.name, 0, path: item.server.sourceFile, note: item.state.reason, unknown: true, link: .mcpServer(item.id))
        }
        var applicableBench = Dictionary(uniqueKeysWithValues: servers.compactMap { item -> (String, MCPBenchResult)? in
            CapabilityResolver.benchResult(bench[item.server.id], for: item.server, requiresFingerprint: inv.capabilityPolicies != nil)
                .map { (item.server.id, $0) }
        })
        // MemoPier's tool list depends on this project's includes, language and
        // work-notes switch. A user-scope Bench run can be unbound or older.
        // Use the bundled engine's exact configured definitions for sizing only.
        let configuredMemoryIDs = Set(servers.compactMap { item -> String? in
            guard let sized = projectMemory?.sizingResult(server: item.server, existing: applicableBench[item.server.id]) else { return nil }
            applicableBench[item.server.id] = sized
            return item.server.id
        })
        // Claude Code decides how each server's tools go out (T94), and for all of them at once: `auto` weighs their
        // schemas together, and one session's record names them together. Charged here as `claudeMCPPlan` decides;
        // every other agent keeps the branch below.
        var mcpSplit: MCPToolSplit? = nil
        if agent == .claude, !servers.isEmpty {
            var alwaysLoad: [Bool] = []
            for (s, _) in servers { alwaysLoad.append(claudeAlwaysLoad(s, claude: claude, cache: &cache)) }
            let environment = claudeSessionEnvironment(project: project, claude: claude, login: loginEnvironment)
            let setting = ClaudeToolSearch.resolve(environment.values, origin: { environment.origins[$0] })
            let plan = claudeMCPPlan(servers.map { $0.server }, bench: applicableBench, alwaysLoad: alwaysLoad, records: deferredToolRecords,
                                     setting: setting, window: window)
            for ((s, shadowed), d) in zip(servers, plan.decisions) {
                let overrides = shadowed.isEmpty ? "" : "; overrides the \(shadowed.map(mcpScopeLabel).joined(separator: " and ")) server of the same name"
                // Nothing sized the schemas: the item is listed, its size unknown rather than zero.
                let unsized = applicableBench[s.id]?.error.map { "Bench failed: \($0)" } ?? "Not measured yet: run MCP Bench"
                let sizeSource = configuredMemoryIDs.contains(s.id) ? "Configured Project Memory tools, sized by the bundled engine; " : ""
                let label = d.exposedCount.map { "\(s.name) (\($0) tools)" } ?? s.name
                switch d.loading.mode {
                case .deferred:
                    add(.mcpTools, label, d.exposedTokens ?? 0, path: s.sourceFile,
                        note: sizeSource + (d.exposedTokens == nil ? unsized : "Deferred: loaded on demand by tool search") + overrides, deferred: true,
                        unknown: d.exposedTokens == nil, link: .mcpServer(s.id), loading: d.loading)
                    // What stays in context instead: one line per tool, its name (`announcementTokens`).
                    if let names = d.names, !names.isEmpty {
                        add(.mcpTools, "\(s.name) tool names", announcementTokens(names), path: s.sourceFile,
                            note: DeferredToolsCopy.namesNote(measured: d.loading.measured), link: .mcpServer(s.id), loading: d.loading)
                    }
                case .sent:
                    let sent = DeferredToolsCopy.sentNote(d.sentBecause, setting: setting)
                    add(.mcpTools, label, d.exposedTokens ?? 0, path: s.sourceFile,
                        note: sizeSource + (d.exposedTokens == nil ? unsized + " · " + sent : sent) + overrides,
                        unknown: d.exposedTokens == nil, link: .mcpServer(s.id), loading: d.loading)
                }
            }
            mcpSplit = plan.split
        }
        for (s, shadowed) in servers where agent != .claude {
            let eager = agent.loadsMCPSchemasEagerly
            let overrides = shadowed.isEmpty ? "" : "; overrides the \(shadowed.map(mcpScopeLabel).joined(separator: " and ")) server of the same name"
            if s.exposesNoTools {
                add(.mcpTools, "\(s.name) (0 tools)", 0, path: s.sourceFile, note: "enabled_tools is empty: no tools exposed" + overrides,
                    link: .mcpServer(s.id))
                continue
            }
            if let b = applicableBench[s.id], b.ok {
                let exposed = exposedTools(b, server: s)
                let count = exposed.count == b.toolCount ? "\(b.toolCount) tools" : "\(exposed.count) of \(b.toolCount) tools"
                let source = configuredMemoryIDs.contains(s.id) ? "Configured Project Memory tools, sized by the bundled engine" : "Measured with MCP Bench"
                add(.mcpTools, "\(s.name) (\(count))", exposed.tokens, path: s.sourceFile, note: (eager ? source : source + "; deferred: loaded on demand by tool search") + overrides, deferred: !eager,
                    link: .mcpServer(s.id))
                if !eager { add(.mcpTools, "\(s.name) tool names", 12 * exposed.count + 40, path: s.sourceFile, note: "Names stay in context for tool search", link: .mcpServer(s.id)) }
            } else {
                // Its schemas load (eagerly or on demand), and nothing has sized them: a zero here is not a measurement.
                add(.mcpTools, s.name, 0, path: s.sourceFile, note: (applicableBench[s.id]?.error.map { "Bench failed: \($0)" } ?? "Not measured yet: run MCP Bench") + overrides, deferred: !eager,
                    unknown: true, link: .mcpServer(s.id))
            }
        }

        // ---- Hooks that inject context ----
        let startHooks = inv.hooks.filter {
            $0.agent == agent && $0.enabled && ["SessionStart", "sessionStart", "UserPromptSubmit"].contains($0.event)
                && ($0.projectPath == nil || isProject($0.projectPath)) && pluginApplies($0.pluginId, from: $0.projectPath)
        }
        if !startHooks.isEmpty {
            add(.hooks, "\(startHooks.count) SessionStart/UserPromptSubmit hook(s)", 0, note: "Injected output is only known at run time", unknown: true, link: .hooks)
        }

        if let memory = projectMemory, memory.units > 0 || memory.tokens > 0,
            servers.contains(where: { $0.server.name == "memopier" }), [.claude, .codex].contains(agent),
            memory.helperPath == nil || !configuredMemoryIDs.isEmpty {
            if let index = items.firstIndex(where: { $0.category == .mcpTools && $0.label.hasPrefix("memopier") && !$0.deferred }) {
                items[index].label = "Project Memory"
                items[index].tokens += memory.tokens
                items[index].bytes += memory.bytes
                items[index].note = (items[index].note.map { $0 + "; " } ?? "") + "start-up text: \(memory.units) units, \(memory.tokens) estimated tokens. Deferred tool schemas, when present, remain separate."
            } else {
                add(.hooks, "Project Memory", memory.tokens, note: "Configured start-up text: \(memory.units) units. Current tool definitions are sized separately.", bytes: memory.bytes)
            }
        } else if projectMemory?.helperPath != nil, servers.contains(where: { $0.server.name == "memopier" }), [.claude, .codex].contains(agent) {
            add(.hooks, "Project Memory start-up", 0, note: "Custom or unverified memory launcher: start-up text has not been measured.", unknown: true)
        }

        return ProjectItems(items: items, window: window, culled: culled, truncated: truncated, listingChars: listingChars, budgetChars: budgetChars, unit: unit,
                            budgetSource: budgetSource, usageOrderUncertain: usageOrderUncertain, mcpSplit: mcpSplit)
    }

    /// Where a server's definition stands among its namesakes, lowest first: Claude Code keeps one server per
    /// name with local (the project's entry in `~/.claude.json`) over project (`.mcp.json`) over user, and Codex
    /// and the others let a project's config override the user's.
    static func mcpPrecedence(_ s: MCPServerRecord) -> Int {
        switch s.scope {
        case .project: s.agent == .claude && URL(fileURLWithPath: s.sourceFile).lastPathComponent != ".mcp.json" ? 0 : 1
        case .user: 2
        default: 3
        }
    }

    /// The scope a shadowed definition is named by in the winner's note.
    static func mcpScopeLabel(_ s: MCPServerRecord) -> String {
        switch mcpPrecedence(s) {
        case 0: "local-scope"
        case 1: s.agent == .claude ? ".mcp.json" : "project-scope"
        case 2: "user-scope"
        default: s.scope.displayName.lowercased()
        }
    }

    /// The servers an agent actually starts out of `servers` (already filtered to one agent, one project, and
    /// enabled): one per name, the definition with the lowest `mcpPrecedence` winning and the earlier record
    /// breaking a tie — two spellings of one project in `~/.claude.json` hold the same local server twice. A
    /// plugin's servers are namespaced by the plugin (`plugin:name:server` in Claude Code), so they are keyed by
    /// plugin as well and never shadow, or are shadowed by, a server of the user's. Winners keep the order they
    /// came in, and each carries the definitions it overrides.
    static func effectiveMCPServers(_ servers: [MCPServerRecord]) -> [(server: MCPServerRecord, shadowed: [MCPServerRecord])] {
        var groups: [String: [Int]] = [:]
        for (i, s) in servers.enumerated() {
            let key = s.agent.rawValue + (s.scope == .plugin ? "|plugin|\(s.pluginId ?? s.sourceFile)|\(s.name)" : "|\(s.name)")
            groups[key, default: []].append(i)
        }
        return groups.values.map { members -> (Int, [Int]) in
            let winner = members.min { (mcpPrecedence(servers[$0]), $0) < (mcpPrecedence(servers[$1]), $1) }!
            return (winner, members.filter { $0 != winner })
        }
        .sorted { $0.0 < $1.0 }
        .map { (servers[$0.0], $0.1.map { servers[$0] }) }
    }

    /// How many of a benched server's tools the agent puts in front of the model, and what their schemas cost.
    ///
    /// The bench lists every tool the server has, and an agent need not pass them all on. Codex drops each tool
    /// outside `enabled_tools` or inside `disabled_tools` before any of them reaches a request — `ToolFilter` in
    /// codex-rs `codex-mcp/src/tools.rs`, applied to the tools a server lists in `rmcp_client.rs` — and Antigravity
    /// takes the same pair from `mcp_config.json` as `enabledTools` and `disabledTools` (`McpServerSpec`, 2.18.1), read
    /// the same way: a denied tool is out, and an allow-list keeps only what it names. Charging every tool regardless meant the Doctor
    /// told a Codex user to set `enabled_tools`, and neither its finding nor this forecast moved when they did.
    ///
    /// Only for those two. Claude Code reads neither pair — none of the four names occurs in its 2.1.272 binary —
    /// and a list in the config of an agent that ignores it is not a list in force. An explicitly empty Codex
    /// allow list exposes nothing; an absent list and older records with no presence flag retain the whole set.
    static func exposedTools(_ bench: MCPBenchResult, server: MCPServerRecord) -> (count: Int, tokens: Int) {
        if server.exposesNoTools { return (0, 0) }
        guard server.agent == .codex || server.agent == .antigravity,
              !server.toolAllowList.isEmpty || !server.toolDenyList.isEmpty else {
            return (bench.toolCount, bench.schemaTokensEstimate)
        }
        let deny = Set(server.toolDenyList)
        let kept = bench.tools.filter { tool in
            guard !deny.contains(tool.name) else { return false }
            guard !server.toolAllowList.isEmpty else { return true }
            return server.toolAllowList.contains(tool.name)
        }
        return (kept.count, kept.reduce(0) { $0 + $1.schemaTokensEstimate })
    }

    static func ancestors(of path: String) -> [String] {
        var parts = path.split(separator: "/").map(String.init)
        var out: [String] = []
        while !parts.isEmpty { parts.removeLast(); out.append("/" + parts.joined(separator: "/")) }
        return out.filter { $0 != "/" && $0 != "/Users" && $0 != "/private" }.reversed()
    }

    static func gitAncestors(of path: String) -> [String] {
        // Codex's root is the nearest directory holding `.git`, starting from the working directory itself. A project
        // that is its own repository has no parents in the search, even inside another repository — a home folder
        // kept under git, a submodule — whose AGENTS.md files were charged to it.
        if FS.exists(URL(fileURLWithPath: path).appending(path: ".git")) { return [] }
        var out: [String] = []
        for dir in ancestors(of: path).reversed() {
            out.insert(dir, at: 0)
            if FS.exists(URL(fileURLWithPath: dir).appending(path: ".git")) { break }
        }
        // Only keep the chain inside the git repo; if no .git was found above, keep nothing (Codex uses the cwd only).
        guard let root = out.first, FS.exists(URL(fileURLWithPath: root).appending(path: ".git")) else { return [] }
        return out
    }
}

// MARK: - Deferred tools in the context stack (RECORD_PLAN T94)
//
// Claude Code 2.1.294 sends an MCP server's tools one of two ways. Deferred — the default whenever tool search is on —
// each tool is announced by its name alone, one per line under "The following deferred tools are now available via
// ToolSearch…", and its definition goes out only once the model loads it; sent in full, the definition is in every
// request. Herdway charged every Claude Code server as deferred whatever the settings said (`loadsMCPSchemasEagerly` is
// false for Claude Code), priced its names at twelve tokens a tool plus forty, and read neither `ENABLE_TOOL_SEARCH` nor
// a server's `alwaysLoad`.
//
// What decides it is in the binary: three variables (`ClaudeToolSearch`) and the server's own `alwaysLoad` — "always
// included in the prompt and never deferred behind tool search" (the server schema @185348323; the rule itself is `xHe`
// @191820046). What a session did is on record: the index keeps, per Claude Code session, the names it announced before
// its first request (`SessionRecord.deferredTools`; 737 of the 807 Claude Code sessions indexed here on 2026-10-09 carry
// one). So the record decides first and the settings second (`claudeMCPPlan`), the names are priced as the lines they
// are (`announcementTokens`), and the stack says which of the two the split came from (`MCPToolSplit`).
// Q36's accuracy gate is not closed by any of this: the split changes what the stack charges, not what the timeline
// can attribute.

/// How Claude Code sends one MCP server's tools on a session's first request, and how Herdway knows.
struct MCPToolLoading: Codable, Hashable, Sendable {
    enum Mode: String, Codable, Sendable {
        /// Every definition in every request: tool search is off, the server says `alwaysLoad`, `auto` found the
        /// schemas under its threshold, or the session's record lists them as sent.
        case sent
        /// One line per tool, its name, in the deferred-tools announcement; tool search loads a definition when the
        /// model asks for it.
        case deferred
    }
    var mode: Mode
    /// True when a session's own record named this server's tools — "measured" in EXPERIENCE_PLAN §4.1's words —
    /// and false when Herdway estimated it from the settings and the server's configuration.
    var measured: Bool
}

/// The MCP part of a Claude Code forecast in tools, and where the split came from: what the stack's MCP line and its ⓘ
/// say (`DeferredToolsCopy`).
struct MCPToolSplit: Codable, Hashable, Sendable {
    /// Tools whose definitions go out in full, and tools announced by name, over the servers whose tools are counted —
    /// by MCP Bench, or by a session's record.
    var sentTools = 0
    var deferredTools = 0
    /// Servers whose tools nothing has counted: never benched, and named in no session's record. Never read as zero.
    var unsizedServers = 0
    /// Servers a session's record decided, and servers Herdway estimated.
    var measuredServers = 0
    var estimatedServers = 0
    /// Of the estimated servers, the ones the setting decided; the rest are sent in full by their `alwaysLoad`.
    var settingServers = 0
    /// How far back the measured part reaches, in the project's sessions: 1 is the last session alone.
    var sessions = 0
    /// MCP tool names those sessions announced for the configured servers, and tools they recorded as sent in full.
    var announcedNames = 0
    var recordedSent = 0
    /// What the estimated part rests on.
    var setting = ClaudeToolSearch()
    /// Servers sent in full because their configuration says `alwaysLoad: true`, by name.
    var alwaysLoad: [String] = []
    /// Under `auto`: the schemas Herdway has sized for the servers it would defer (nil when it has sized none), and
    /// Claude Code's threshold for the window, in tokens.
    var autoTokens: Int? = nil
    var autoThreshold: Int? = nil
    /// A server a session's record shows deferred is one the settings, as they read now, send in full (tool search
    /// turned off, `alwaysLoad` added since): the record is what the stack shows, and the ⓘ says the next session is
    /// what settles it.
    var settingDiffers = false

    /// Measured only when a record decided every server; one estimated server makes the whole split an estimate.
    var isMeasured: Bool { measuredServers > 0 && estimatedServers == 0 }
}

/// Whether Claude Code 2.1.294 defers MCP tools behind tool search, from the variables it reads at start-up — its `u`,
/// `Kno`, `PMe` and `Oh` (@188406482–188408661), `T6` (@185325584), `Pe` and `pi` (@184417401), `PWe` and `qVt`
/// (@194214472), read on 2026-10-09.
///
/// * `ENABLE_TOOL_SEARCH` unset, or any value it does not recognise: on. `true`, `1`, `yes`, `on` (any case, trimmed):
///   on; `false`, `0`, `no`, `off`: off. `auto`: on once the deferrable tools' schemas reach 10 % of the model's
///   context window; `auto:N`: N % — 0 always on, 100 or more never, a value that is no number 10 %. `force`: on, over
///   everything below, on the first-party API.
/// * `CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS`, a boolean variable (`1`, `true`, `yes`, `on`): off.
/// * Unset, on the first-party API, with `ANTHROPIC_BASE_URL` naming a host other than `api.anthropic.com`: off —
///   Claude Code's own debug line says to set `ENABLE_TOOL_SEARCH` "if your proxy forwards tool_reference blocks".
///
/// Read from the merged environment a session starts with (`ContextForecaster.claudeSessionEnvironment`). Not read: a
/// HIPAA organisation (off), models Claude Code does not search with (`claude-3-haiku`, `claude-3-5-haiku`; Vertex
/// before 4.5; some Foundry deployments), `ToolSearch` taken away by `disallowedTools`, and managed settings.
struct ClaudeToolSearch: Codable, Hashable, Sendable {
    enum Mode: Codable, Hashable, Sendable {
        case on, off
        /// Deferred once the deferrable schemas reach this share of the window (`tst-auto`).
        case auto(percent: Int)
    }
    /// What decided it, for the sentence that says so.
    enum Cause: String, Codable, Sendable { case unset, enableToolSearch, disableExperimentalBetas, thirdPartyBaseURL }

    var mode: Mode = .on
    var cause: Cause = .unset
    /// The deciding variable's value, as written.
    var value: String? = nil
    /// Where it was set: "settings.json's env", "your login environment"…
    var origin: String? = nil

    /// `xWe`: the share `auto` and an unreadable `auto:N` use.
    static let defaultAutoPercent = 10
    /// `Pe()`: any of these, set true, moves Claude Code off the first-party API.
    static let providerSwitches = ["CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_FOUNDRY", "CLAUDE_CODE_USE_ANTHROPIC_AWS",
                                   "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD", "CLAUDE_CODE_USE_MANTLE", "CLAUDE_CODE_USE_VERTEX"]

    /// `Le`: `1`, `true`, `yes` or `on`, in any case, trimmed.
    static func isTruthy(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["1", "true", "yes", "on"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// `ps`: `0`, `false`, `no` or `off`, in any case, trimmed.
    static func isFalsy(_ value: String?) -> Bool {
        guard let value else { return false }
        return ["0", "false", "no", "off"].contains(value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// `$g`: a base URL whose host is `api.anthropic.com`, on its scheme's own port. One that does not parse is not.
    static func isFirstPartyBaseURL(_ url: String) -> Bool {
        guard let c = URLComponents(string: url), let host = c.host?.lowercased(), host == "api.anthropic.com" else { return false }
        guard let port = c.port else { return true }
        return (c.scheme?.lowercased() == "https" && port == 443) || (c.scheme?.lowercased() == "http" && port == 80)
    }

    /// `floor(window × percent / 100)` tokens (`qVt`), which the deferrable schemas must reach for `auto` to defer them:
    /// 20,000 of a 200K window at 10 %, 100,000 of a 1M one. Taken in two parts so the product cannot overflow on a
    /// window read out of a file.
    static func autoThreshold(window: Int, percent: Int) -> Int {
        let w = max(0, window), p = min(100, max(0, percent))
        return w / 100 * p + w % 100 * p / 100
    }

    /// `ud`: the number in `auto:N`. A whole number in exponent notation (`1e2`) or with grouped thousands (`1,000`),
    /// else JavaScript's `parseInt(text, 10)` — an optional sign and the digits after it, so `15.5` is 15 and `5%` is 5.
    /// Nil where JavaScript gets NaN: no digits, or an exponent that is no whole number (`1.5e0`).
    static func jsInteger(_ text: String) -> Int? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.count <= 32 {
            if s.range(of: #"^[+-]?(\d+(\.\d*)?|\.\d+)[eE][+-]?\d+$"#, options: .regularExpression) != nil {
                guard let d = Double(s), d.isFinite, d.rounded() == d else { return nil }
                return d >= 1e15 ? Int(1e15) : d <= -1e15 ? -Int(1e15) : Int(d)
            }
            if s.range(of: #"^[+-]?\d{1,3}([_,   ])\d{3}(?:\1\d{3})*$"#, options: .regularExpression) != nil {
                return jsInteger(s.filter { !"_,\u{00A0}\u{202F} ".contains($0) })
            }
        }
        var rest = Substring(s)
        var sign = 1
        if let first = rest.first, first == "+" || first == "-" { sign = first == "-" ? -1 : 1; rest = rest.dropFirst() }
        let digits = rest.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
        let trimmed = digits.drop { $0 == "0" }
        if trimmed.isEmpty { return 0 }
        // Anything past fifteen significant digits is far above the 100 % it is clamped to; it is never added to anything.
        return sign * (trimmed.count > 15 ? Int(1e15) : Int(trimmed)!)
    }

    /// Tool search as a session starts with it, from `env` — every settings file's `env` already merged over the login
    /// environment — and `origin`, which names where a variable was set.
    static func resolve(_ env: [String: String], origin: (String) -> String? = { _ in nil }) -> ClaudeToolSearch {
        let raw = env["ENABLE_TOOL_SEARCH"]
        let firstParty = !providerSwitches.contains { isTruthy(env[$0]) }
        // `u()`: exactly "force", untrimmed, wins over the betas switch and the base URL.
        if raw == "force", firstParty {
            return ClaudeToolSearch(mode: .on, cause: .enableToolSearch, value: raw, origin: origin("ENABLE_TOOL_SEARCH"))
        }
        // `T6()`: `a.CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS` is a boolean variable, so `0` or `false` leaves it on.
        if isTruthy(env["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"]) {
            return ClaudeToolSearch(mode: .off, cause: .disableExperimentalBetas, value: env["CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"],
                                    origin: origin("CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS"))
        }
        // `PMe()` reads the value as written; `Oh()` trims it, so a value of spaces is unset there and on here.
        if let e = raw, !e.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let mode: Mode
            if e.hasPrefix("auto:") {
                if let n = jsInteger(String(e.dropFirst(5))) {
                    let percent = min(100, max(0, n))
                    mode = percent == 0 ? .on : percent == 100 ? .off : .auto(percent: percent)
                } else {
                    mode = .auto(percent: defaultAutoPercent)
                }
            } else if e == "auto" {
                mode = .auto(percent: defaultAutoPercent)
            } else if isTruthy(e) {
                mode = .on
            } else if isFalsy(e) {
                mode = .off
            } else {
                mode = .on
            }
            return ClaudeToolSearch(mode: mode, cause: .enableToolSearch, value: e, origin: origin("ENABLE_TOOL_SEARCH"))
        }
        if firstParty, let base = env["ANTHROPIC_BASE_URL"], !base.isEmpty, !isFirstPartyBaseURL(base) {
            return ClaudeToolSearch(mode: .off, cause: .thirdPartyBaseURL, value: base, origin: origin("ANTHROPIC_BASE_URL"))
        }
        return ClaudeToolSearch()
    }
}

extension ContextForecaster {
    /// How Claude Code sends one server's tools in each project whose stack charges it: the decision `claudeMCPPlan`
    /// made, as the stack's own item for the server carries it. Empty when no Claude Code forecast lists the server.
    static func claudeLoading(of serverID: MCPServerRecord.ID, in forecasts: [String: ContextForecast]) -> [MCPToolLoading] {
        forecasts.values.compactMap { f in
            guard f.agent == .claude else { return nil }
            return f.items.first { $0.link == .mcpServer(serverID) && $0.toolLoading != nil }?.toolLoading
        }
    }

    /// Why a server's tools go out in full.
    enum SentCause: String, Hashable, Sendable {
        /// A session's record lists them without `defer_loading`.
        case recorded
        /// `alwaysLoad: true` in the server's configuration.
        case alwaysLoad
        /// Tool search is off (`ClaudeToolSearch.Mode.off`).
        case setting
        /// `auto`, and the schemas Herdway has sized stay under Claude Code's threshold.
        case underAutoThreshold
    }

    /// How one Claude Code server is charged, and why.
    struct ClaudeMCPDecision: Hashable, Sendable {
        var loading: MCPToolLoading
        var sentBecause: SentCause? = nil
        /// The `mcp__<server>__<tool>` names it is announced under, when deferred: the record's own where a record
        /// decided it, else made from MCP Bench's tool list; nil where neither has them.
        var names: [String]? = nil
        /// What MCP Bench sized: the tools Claude Code exposes, and their schemas. Nil when nothing sized them.
        var exposedCount: Int? = nil
        var exposedTokens: Int? = nil
        /// The session whose record decided it — 0 is the newest — and how many of the server's names it listed.
        var session: Int? = nil
        var recorded = 0
    }

    /// Decides how each of a project's Claude Code servers is charged, and sums the split the stack shows.
    ///
    /// The record first. Going back from the newest of `records` — the project's sessions that made a request, each
    /// with its record of deferred tools or nil — the first record that names a server's tools decides it: among the
    /// deferred names, deferred; among those listed without `defer_loading`, sent in full. A name is a server's when it
    /// starts `mcp__<server>__` (`claudeToolServerPart`), the longest such prefix winning, so `mcp__a__b__x` belongs to a
    /// server called `a__b` and not to one called `a`.
    ///
    /// A server no record names is estimated, and its absence is never read as "sent in full". Claude Code starts MCP
    /// servers without waiting for them — only `alwaysLoad` makes it wait, 5 s at most — so a server can miss the first
    /// request: 195 of the 368 sessions on this Mac that announced deferred tools before their first request named a
    /// server still connecting (`pendingMcpServers`, which the index does not keep). A server added after the newest
    /// session is missing from it too. And Claude Code writes no line for a tool it sends in full: all 943
    /// `deferred_tools_record` entries here carry `defer_loading`. So `sent` is measured only where a record lists it.
    ///
    /// The estimate: `alwaysLoad` sends a server in full; otherwise `setting` decides — on, deferred; off, sent; `auto`,
    /// deferred once the sized schemas of every server it would defer reach `ClaudeToolSearch.autoThreshold` of `window`.
    /// Claude Code counts its own deferrable tools (WebFetch, WebSearch, the Task tools…) toward that threshold as well,
    /// which Herdway has not sized, so near the line Claude Code can defer where this says sent.
    static func claudeMCPPlan(_ servers: [MCPServerRecord], bench: [String: MCPBenchResult], alwaysLoad: [Bool],
                              records: [DeferredToolNames?], setting: ClaudeToolSearch, window: Int) -> (decisions: [ClaudeMCPDecision], split: MCPToolSplit) {
        let flags = alwaysLoad.count == servers.count ? alwaysLoad : servers.map { _ in false }
        let prefixes = servers.map { "mcp__" + claudeToolServerPart($0) + "__" }
        var decisions = servers.map { s -> ClaudeMCPDecision in
            var d = ClaudeMCPDecision(loading: MCPToolLoading(mode: .deferred, measured: false))
            if let b = bench[s.id], b.ok {
                let exposed = exposedTools(b, server: s)
                d.exposedCount = exposed.count
                d.exposedTokens = exposed.tokens
            }
            return d
        }
        func benchNames(_ i: Int) -> [String]? {
            guard let b = bench[servers[i].id], b.ok else { return nil }
            return b.tools.map { prefixes[i] + UsageSignals.toolServerName($0.name) }
        }
        func attribute(_ names: [String]) -> [Int: [String]] {
            var out: [Int: [String]] = [:]
            for name in names where name.hasPrefix("mcp__") {
                var best: (index: Int, length: Int)? = nil
                for (i, prefix) in prefixes.enumerated() where name.count > prefix.count && name.hasPrefix(prefix) {
                    if prefix.count > best?.length ?? -1 { best = (i, prefix.count) }
                }
                if let best { out[best.index, default: []].append(name) }
            }
            return out
        }

        // The record.
        for (r, record) in records.enumerated() {
            guard let record else {
                // With tool search off Claude Code writes no record at all (2.1.294: `if(!Oh())return[]`), so a
                // session without one, newer than any record and under a setting that reads off, is that setting at
                // work. An older record no longer describes the next session: letting it decide kept "deferred
                // (measured)" and a few hundred tokens on the stack for the eleven sessions after the switch.
                if case .off = setting.mode { break }
                continue
            }
            guard decisions.contains(where: { $0.session == nil }) else { break }
            let deferred = attribute(record.deferred), sent = attribute(record.sent)
            // The index keeps at most 200 names of each kind; a record at the limit can hold part of a server's list,
            // and the bench's whole list then names its tools better.
            let complete = record.deferred.count < DeferredToolNames.limit
            for i in decisions.indices where decisions[i].session == nil {
                if let names = deferred[i], !names.isEmpty {
                    decisions[i].loading = MCPToolLoading(mode: .deferred, measured: true)
                    decisions[i].names = complete ? names : (benchNames(i) ?? names)
                } else if let names = sent[i], !names.isEmpty {
                    decisions[i].loading = MCPToolLoading(mode: .sent, measured: true)
                    decisions[i].sentBecause = .recorded
                } else {
                    continue
                }
                decisions[i].session = r
                decisions[i].recorded = (deferred[i] ?? sent[i])?.count ?? 0
            }
        }

        // The estimate, for every server, so a record that disagrees with the settings as they read now can say so.
        var split = MCPToolSplit(setting: setting)
        if case .auto(let percent) = setting.mode {
            split.autoThreshold = ClaudeToolSearch.autoThreshold(window: window, percent: percent)
            let sized = decisions.indices.filter { !flags[$0] && !(decisions[$0].loading.measured && decisions[$0].loading.mode == .sent) }
                .compactMap { decisions[$0].exposedTokens }
            split.autoTokens = sized.isEmpty ? nil : sized.reduce(0, +)
        }
        func estimate(_ i: Int) -> (mode: MCPToolLoading.Mode, cause: SentCause?) {
            if flags[i] { return (.sent, .alwaysLoad) }
            switch setting.mode {
            case .on: return (.deferred, nil)
            case .off: return (.sent, .setting)
            case .auto: return (split.autoTokens ?? 0) >= (split.autoThreshold ?? 0) ? (.deferred, nil) : (.sent, .underAutoThreshold)
            }
        }
        for i in decisions.indices {
            let guess = estimate(i)
            if decisions[i].loading.measured {
                // Only the direction a settings change explains: deferred on record, sent by the settings now (tool
                // search turned off, `alwaysLoad` added). A tool recorded as sent where the settings say deferred is a
                // tool's own `_meta`, which Herdway cannot read — not a setting that has changed.
                if decisions[i].loading.mode == .deferred, guess.mode == .sent { split.settingDiffers = true }
            } else {
                decisions[i].loading = MCPToolLoading(mode: guess.mode, measured: false)
                decisions[i].sentBecause = guess.cause
                if guess.mode == .deferred { decisions[i].names = benchNames(i) }
            }
            let d = decisions[i]
            if d.loading.measured {
                split.measuredServers += 1
                split.sessions = max(split.sessions, (d.session ?? 0) + 1)
            } else {
                split.estimatedServers += 1
                if d.sentBecause == .alwaysLoad { split.alwaysLoad.append(servers[i].name) } else { split.settingServers += 1 }
            }
            switch d.loading.mode {
            case .deferred:
                if d.loading.measured { split.announcedNames += d.recorded }
                if let count = d.names?.count ?? d.exposedCount { split.deferredTools += count } else { split.unsizedServers += 1 }
            case .sent:
                if d.loading.measured { split.recordedSent += d.recorded }
                if let count = d.exposedCount ?? (d.loading.measured ? d.recorded : nil) { split.sentTools += count } else { split.unsizedServers += 1 }
            }
        }
        return (decisions, split)
    }

    /// The `<server>` in the `mcp__<server>__<tool>` names Claude Code gives a server's tools — 2.1.294 builds them as
    /// `mcp__${Pn(server)}__${Pn(tool)}` (`bi`, `ns`), `Pn` being `UsageSignals.toolServerName` — and for a plugin's
    /// server the name it registers it under, `plugin:<plugin>:<server>`.
    static func claudeToolServerPart(_ s: MCPServerRecord) -> String {
        if s.scope == .plugin, let plugin = s.pluginId?.split(separator: "@").first, !plugin.isEmpty {
            return UsageSignals.toolServerName("plugin:\(plugin):\(s.name)")
        }
        return UsageSignals.toolServerName(s.name)
    }

    /// What a deferred server's lines cost: each name and its line break, as the announcement lists them (`Ojr`
    /// @196516931, joined by the `deferred_tools_delta` case @196536812) — the lines are the names themselves in all 371
    /// first-request announcements on this Mac — through `TokenEstimator`.
    ///
    /// The announcement's first line ("The following deferred tools are now available via ToolSearch…") is not
    /// charged here, though the plan's brief asked for it once. It opens Claude Code's own deferred tools too —
    /// WebFetch, WebSearch, NotebookEdit, the Task tools — and those are deferred whenever an MCP tool is, so the line is
    /// already in the calibrated system prompt + built-in tools item, and charging it per project would count it twice.
    static func announcementTokens(_ names: [String]) -> Int {
        TokenEstimator.estimate(names.map { $0 + "\n" }.joined())
    }

    /// `alwaysLoad: true` in the definition Claude Code reads the server from: its entry in `~/.claude.json` (user or
    /// local scope), a `.mcp.json`, or a plugin's. 2.1.294's server schema (@185348323): "When true, all tools from this
    /// server are always included in the prompt and never deferred behind tool search, except a tool the server itself
    /// lists with _meta anthropic/alwaysLoad set to false". A JSON boolean only, as the schema's `boolean()` takes it. A
    /// tool's own `_meta` is not read: MCP Bench does not keep it.
    static func claudeAlwaysLoad(_ s: MCPServerRecord, claude: ClaudeConfig, cache: inout FileTokenCache) -> Bool {
        func flag(_ definition: Any?) -> Bool { (definition as? [String: Any])?.bool("alwaysLoad") == true }
        if s.sourceFile == claude.stateFile.path {
            switch s.scope {
            case .user: return flag(claude.userMcpServers[s.name])
            case .project: return flag((s.projectPath.flatMap(claude.projectEntry)?["mcpServers"] as? [String: Any])?[s.name])
            default: return false
            }
        }
        return flag(cache.servers(in: s.sourceFile)[s.name])
    }

    /// The environment a Claude Code session in `project` starts with, for the variables tool search reads: every
    /// settings file's `env` over the login environment, the project's files over the user's and a `.local` file over
    /// its neighbour — Claude Code exports each settings `env` into its own environment at start-up. Each value comes
    /// with where it was set, for the sentence that names it. Managed settings are not read.
    static func claudeSessionEnvironment(project: String, claude: ClaudeConfig, login: [String: String]) -> (values: [String: String], origins: [String: String]) {
        var values = login
        var origins = login.mapValues { _ in "your login environment" }
        // Lowest precedence first, so each later file overwrites what came before.
        var files: [(name: String, dict: [String: Any])] = [("settings.json", claude.userSettings), ("settings.local.json", claude.localSettings)]
        for f in claude.projectSettingsFiles(project).reversed() {
            files.append((".claude/" + URL(fileURLWithPath: f.path).lastPathComponent, f.dict))
        }
        for file in files {
            for (key, value) in (file.dict["env"] as? [String: Any]) ?? [:] {
                let text: String?
                if let s = value as? String { text = s }
                else if let flag = ["v": value].bool("v") { text = flag ? "true" : "false" }
                else { text = ["v": value].int("v").map(String.init) }
                guard let text else { continue }
                values[key] = text
                origins[key] = "\(file.name)'s env"
            }
        }
        return (values, origins)
    }
}

/// The words the stack's MCP line, its ⓘ and its rows use for T94's split. Pure, so every sentence is tested, the
/// banned words of RECORD_PLAN §3 rule 3 included.
enum DeferredToolsCopy {
    /// "MCP tools · 3 sent, 41 deferred", in tools, then "· 1 server not measured" for servers nothing has counted.
    /// With no tool counted at all the two counts are left out rather than printed as zeros (EXPERIENCE_PLAN §4.1:
    /// what was not read is never shown as zero).
    static func line(_ split: MCPToolSplit) -> String {
        var parts: [String] = []
        if split.sentTools > 0 || split.deferredTools > 0 || split.unsizedServers == 0 {
            parts.append("\(split.sentTools) sent, \(split.deferredTools) deferred")
        }
        if split.unsizedServers > 0 { parts.append("\(Format.count(split.unsizedServers, "server")) not measured") }
        return (["MCP tools"] + parts).joined(separator: " · ")
    }

    /// EXPERIENCE_PLAN §4.1's word for the split.
    static func provenance(_ split: MCPToolSplit) -> String { split.isMeasured ? "measured" : "estimated" }

    /// What VoiceOver reads for the line, under the same rule for zeros.
    static func accessibilityLabel(_ split: MCPToolSplit) -> String {
        var parts: [String] = []
        if split.sentTools > 0 || split.deferredTools > 0 || split.unsizedServers == 0 {
            parts.append("\(split.sentTools) sent in full, \(split.deferredTools) deferred")
        }
        if split.unsizedServers > 0 { parts.append("\(Format.count(split.unsizedServers, "server")) not measured") }
        return "MCP tools: " + (parts + [provenance(split)]).joined(separator: ", ")
    }

    /// The ⓘ: where the split came from, a sentence for each source.
    static func source(_ split: MCPToolSplit) -> String {
        var sentences: [String] = []
        if split.measuredServers > 0 {
            let sessions = split.sessions <= 1 ? "your last session in this project" : "your last \(split.sessions) sessions in this project"
            var did: [String] = []
            if split.announcedNames > 0 { did.append("announced \(Format.count(split.announcedNames, "tool name")) without their schemas") }
            if split.recordedSent > 0 { did.append("sent \(Format.count(split.recordedSent, "tool")) in full") }
            sentences.append("From \(sessions), which \(did.joined(separator: " and ")).")
        }
        if split.estimatedServers > 0 {
            let others = split.measuredServers == 0 ? "" : split.estimatedServers == 1 ? " for the other server" : " for the other \(split.estimatedServers) servers"
            var basis: [String] = []
            if split.settingServers > 0 { basis.append(settingPhrase(split)) }
            if !split.alwaysLoad.isEmpty { basis.append("alwaysLoad on \(Format.list(split.alwaysLoad))") }
            sentences.append("Estimated\(others) from \(basis.joined(separator: " and ")).")
        }
        if split.settingDiffers {
            sentences.append("Your settings now give a different split; your next session in this project measures it.")
        }
        return sentences.joined(separator: " ")
    }

    /// The setting and what it does: "ENABLE_TOOL_SEARCH (not set: on)", "ENABLE_TOOL_SEARCH (false in settings.json's
    /// env: off)", "ENABLE_TOOL_SEARCH (auto: off, as these schemas stay under 10% of the context window)".
    static func settingPhrase(_ split: MCPToolSplit) -> String {
        let s = split.setting
        let place = s.origin.map { " in \($0)" } ?? ""
        switch s.cause {
        case .unset:
            return "ENABLE_TOOL_SEARCH (not set: on)"
        case .disableExperimentalBetas:
            return "CLAUDE_CODE_DISABLE_EXPERIMENTAL_BETAS (\(s.value ?? "set")\(place): off)"
        case .thirdPartyBaseURL:
            return "ANTHROPIC_BASE_URL (a host other than api.anthropic.com\(place), with ENABLE_TOOL_SEARCH not set: off)"
        case .enableToolSearch:
            let effect: String
            switch s.mode {
            case .on: effect = "on"
            case .off: effect = "off"
            case .auto(let percent):
                let share = "\(percent)% of the context window"
                if let tokens = split.autoTokens, let threshold = split.autoThreshold {
                    effect = tokens >= threshold ? "on, as these schemas reach \(share)" : "off, as these schemas stay under \(share)"
                } else {
                    effect = "off, as no schema here is sized yet against \(share)"
                }
            }
            return "ENABLE_TOOL_SEARCH (\(s.value ?? "")\(place): \(effect))"
        }
    }

    /// The note on a deferred server's names row.
    static func namesNote(measured: Bool) -> String {
        "Names stay in context for tool search (\(measured ? "measured" : "estimated"))"
    }

    /// The note on a server sent in full: why, and how Herdway knows.
    /// The MCP inspector's *Loading* row: how the agent sends the server's tool definitions. For Claude Code it is the
    /// decision each project's stack charged (`ContextForecaster.claudeLoading`), so the row and the stack cannot disagree
    /// — before T94 the row said "defers" for every Claude Code server, tool search on or off.
    static func loadingRow(_ server: MCPServerRecord, forecasts: [String: ContextForecast]) -> String {
        if server.exposesNoTools { return "No tool schemas exposed" }
        guard server.agent == .claude else {
            return server.agent.loadsMCPSchemasEagerly ? "\(server.agent.displayName) sends every tool schema with each request"
                                                       : "\(server.agent.displayName) defers tool schemas (tool search); only names stay in context"
        }
        let loadings = ContextForecaster.claudeLoading(of: server.id, in: forecasts)
        let sent = loadings.filter { $0.mode == .sent }.count, deferred = loadings.count - sent
        let measured = !loadings.isEmpty && loadings.allSatisfy(\.measured)
        switch (sent, deferred) {
        case (0, 0):
            return "Claude Code defers tool schemas (tool search) unless tool search is off or the server sets alwaysLoad; only names stay in context"
        case (_, 0):
            return "Claude Code sends every tool schema with each request" + (measured ? ", as its sessions recorded" : " (estimated from your settings)")
        case (0, _):
            return "Claude Code defers tool schemas (tool search); only names stay in context" + (measured ? ", as its sessions recorded" : "")
        default:
            return "Claude Code sends every tool schema in \(Format.count(sent, "project")) and defers them in \(deferred); each project's context stack says why"
        }
    }

    static func sentNote(_ cause: ContextForecaster.SentCause?, setting: ClaudeToolSearch) -> String {
        switch cause {
        case .recorded:
            return "Sent in full (measured)"
        case .alwaysLoad:
            return "Sent in full: alwaysLoad is set for this server (estimated)"
        case .underAutoThreshold:
            if case .auto(let percent) = setting.mode { return "Sent in full: under auto's \(percent)% of the context window (estimated)" }
            return "Sent in full: under auto's threshold (estimated)"
        case .setting, nil:
            return "Sent in full: tool search is off (estimated)"
        }
    }
}
