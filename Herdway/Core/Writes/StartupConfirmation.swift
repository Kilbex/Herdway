import Foundation

// T75 · Confirmed by your next session (EXPERIENCE_PLAN §5.5). A change to what an agent loads at startup —
// a server disabled, a skill switched off, a listing budget raised — is followed up by the first session that
// starts after it: "Next Claude Code session in atlas-web started at 29.4K tokens (before: median 33.3K over 12
// sessions)", measured from that session's own first request. It closes the loop from a change to a number the
// agent itself recorded.
//
// What it never says: why. One session against a median is not a trend, the first request includes the first
// prompt, and a lighter start is not a better answer (plan L11). The words compare two measured numbers and stop.

/// What one project's sessions started with before a change.
struct StartupBaseline: Codable, Hashable, Sendable {
    var projectPath: String
    /// First-turn context of the sessions it was taken from, oldest first.
    var samples: [Int]

    var count: Int { samples.count }
    /// The one median Herdway uses everywhere (`ContextForecast.median`), so this cannot disagree with the
    /// Projects view's "median over 12 sessions" for the same sessions.
    var median: Int? { samples.isEmpty ? nil : ContextForecast.median(samples) }
    /// The middle half of the samples — Tukey's hinges, the medians of the lower and upper halves, each holding the
    /// median when the count is odd. Without it, three sessions' "middle half" was all three, and the spread a drop
    /// has to exceed was the whole range.
    var middleHalf: ClosedRange<Int>? {
        guard samples.count >= StartupWatch.minimumComparable else { return nil }
        let sorted = samples.sorted()
        let half = (sorted.count + 1) / 2
        let lower = Array(sorted[..<half]), upper = Array(sorted[(sorted.count - half)...])
        guard !lower.isEmpty, !upper.isEmpty else { return nil }
        return ContextForecast.median(lower)...ContextForecast.median(upper)
    }
    /// How far apart the project's sessions usually started: the width of the middle half.
    var spread: Int? { middleHalf.map { $0.upperBound - $0.lowerBound } }
}

/// The startup side of one change: which agent's sessions it touches, where, and what they started with before.
struct StartupWatch: Codable, Hashable, Sendable {
    var agent: AgentKind
    /// The project the change applies to; nil when it applies to every project — a file in the agent's home.
    var projectPath: String?
    var baselines: [StartupBaseline]
    /// Sessions already running when the change was made. A Claude Code transcript begins at the first prompt, so a
    /// session opened before the change and first prompted after it would read as the next one while running with
    /// what was loaded before. Optional so a row written before the field still decodes.
    var runningAtChange: [String]? = nil
    /// The first session found after the change, kept once found. Recomputing it from the index each pass named a
    /// later session — "Next … 2.7K heavier" — once the first one's transcript aged out (review, 2026-10-02).
    var confirmed: StartupConfirmation? = nil

    /// The forecaster's own window (`ContextForecaster`, `suffix(12)`), so "the 12 before" means the same sessions
    /// the Projects view takes its median from.
    static let sampleLimit = 12
    /// Fewer sessions than this and no comparison is shown — a median of two is either of them (plan T75).
    static let minimumComparable = 3
    /// A change in the agent's home touches every project; the most recently used ones are followed.
    static let userScopeProjects = 20

    /// Settings keys whose value changes what Claude Code lists at startup.
    static let claudeStartupKeys: Set<String> = ["skillListingBudgetFraction", "skillListingMaxDescChars"]

    /// Which agent's startup a change touches, and in which project — nil for a change that does not touch what
    /// loads before the first prompt (retention, a process, a file moved to the Trash).
    ///
    /// The project is read from the file the change writes: `<project>/.claude/settings.local.json` is that
    /// project's, a file under the home folder is everyone's.
    static func scope(for kind: FixKind, home: String = FS.home.path) -> (agent: AgentKind, projectPath: String?)? {
        func project(of file: String) -> String? {
            let path = ProjectAssembler.normalize(file)
            let homePath = ProjectAssembler.normalize(home)
            for suffix in ["/.claude/settings.local.json", "/.claude/settings.json"] where path.hasSuffix(suffix) {
                let root = String(path.dropLast(suffix.count))
                return root == homePath || root.isEmpty ? nil : root
            }
            return nil
        }
        switch kind {
        case .claudeSetting(let file, let key, _):
            guard claudeStartupKeys.contains(key) else { return nil }
            return (.claude, project(of: file))
        case .claudeSkillOverride, .claudePluginEnabled:
            // Both write `ClaudeSettingsEditor.userSettingsPath` (`FixPlanner.plan`).
            return (.claude, nil)
        case .claudeMCPDisabled(let file, _, _, _):
            return (.claude, project(of: file))
        case .codexMCPEnabled, .codexSkillEnabled:
            return (.codex, nil)
        case .codexSetKey(let table, _, _):
            return table == "skills" || table.hasPrefix("mcp_servers") ? (.codex, nil) : nil
        case .antigravitySwitch(let file, let component, _, _):
            let directory = URL(fileURLWithPath: file).deletingLastPathComponent()
            return (.antigravity, component == .hook && AntigravityLayout.workspaceRoots.contains(directory.lastPathComponent) ? ProjectAssembler.normalize(directory.deletingLastPathComponent().path) : nil)
        case .claudePermissionAllow:
            // A permission rule changes what Claude Code asks, not what it loads; `PromptWatch` follows it instead.
            return nil
        case .writeFile(let path, _):
            // The one writer is the `@AGENTS.md` bridge, which writes a project's CLAUDE.md — or the user's, in Claude
            // Code's own folder (`~/.claude/CLAUDE.md`, or under `CLAUDE_CONFIG_DIR`). That one is everyone's: read as
            // a project's, it waited for a session started in `~/.claude` and said "Measured when your next Claude
            // Code session in .claude starts" for as long as it was shown.
            guard (path as NSString).lastPathComponent == "CLAUDE.md" else { return nil }
            let root = ProjectAssembler.normalize((path as NSString).deletingLastPathComponent)
            let userWide = [home, home + "/.claude", AgentKind.claude.homeDirectory.path].map(ProjectAssembler.normalize).contains(root)
            return (.claude, userWide ? nil : root)
        case .linkSkills(let project, _):
            // The skill list a Claude Code session in this project starts with grows by the linked skills.
            let root = ProjectAssembler.normalize(project)
            return root.isEmpty || root == ProjectAssembler.normalize(home) ? nil : (.claude, root)
        case .reveal, .openInEditor, .trash, .trashMany, .copyCommand, .openURL, .terminateProcess, .terminateProcesses, .openSessions, .copyHandoffNote:
            return nil
        }
    }

    /// The sessions a startup comparison may use: top-level ones that recorded a first request. A spawned run
    /// starts with what its parent handed it, not with what the agent loads — the forecaster's own filter.
    static func measured(_ sessions: [SessionRecord], agent: AgentKind) -> [SessionRecord] {
        sessions.filter { $0.agent == agent && !$0.isSubagent && ($0.firstTurnContextTokens ?? 0) > 0 && $0.startedAt != nil }
    }

    /// What the sessions in scope started with up to `now`. Nil when the change does not touch startup.
    /// - Parameter running: the ids of the agents' sessions running as the change is made (the live sessions).
    static func build(for kind: FixKind, sessions: [SessionRecord], at now: Date = Date(), home: String = FS.home.path,
                      running: [String] = []) -> StartupWatch? {
        guard let scope = scope(for: kind, home: home) else { return nil }
        let measured = Self.measured(sessions, agent: scope.agent).filter { ($0.startedAt ?? .distantFuture) <= now }
        let byProject = Dictionary(grouping: measured) { ProjectAssembler.normalize($0.projectPath) }
        func baseline(_ path: String) -> StartupBaseline { Self.baseline(path, from: byProject[path] ?? []) }
        let runningAtChange = running.isEmpty ? nil : running
        if let project = scope.projectPath {
            return StartupWatch(agent: scope.agent, projectPath: project, baselines: [baseline(project)],
                                runningAtChange: runningAtChange)
        }
        var lastUsed: [(path: String, at: Date)] = []
        for (path, list) in byProject {
            lastUsed.append((path, list.compactMap(\.startedAt).max() ?? .distantPast))
        }
        // Most recent first, then by path, so two launches over the same index follow the same projects.
        lastUsed.sort { a, b in a.at != b.at ? a.at > b.at : a.path < b.path }
        let recent: [String] = lastUsed.prefix(userScopeProjects).map(\.path)
        return StartupWatch(agent: scope.agent, projectPath: nil, baselines: recent.map(baseline), runningAtChange: runningAtChange)
    }

    /// The newest `sampleLimit` first-turn counts of one project's measured sessions, oldest first.
    static func baseline(_ path: String, from sessions: [SessionRecord]) -> StartupBaseline {
        let samples = sessions.sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
            .suffix(sampleLimit).compactMap(\.firstTurnContextTokens)
        return StartupBaseline(projectPath: path, samples: Array(samples))
    }
}

/// The first session after a change, set beside what its project's sessions started with before.
struct StartupConfirmation: Codable, Hashable, Sendable {
    var agent: AgentKind
    var projectPath: String
    var sessionID: String
    var startedAt: Date
    var tokens: Int
    var baseline: StartupBaseline

    var isComparable: Bool { baseline.count >= StartupWatch.minimumComparable && baseline.median != nil }
    /// Tokens above (positive) or below (negative) the median before; nil without a comparison.
    var change: Int? { isComparable ? baseline.median.map { tokens - $0 } : nil }

    /// A difference under this many tokens reads as level: the counters are exact, but a first request also
    /// carries the first prompt, so a few dozen tokens either way is that prompt, not the change.
    static let levelTokens = 100

    /// Whether the drop is one worth marking: lower than the median by more than the project's own usual spread,
    /// and by at least 1 % of it. "There is no celebration unless the drop exceeds the spread that project had
    /// before the change" (plan §5.5).
    var isBeyondSpread: Bool {
        guard let change, change < 0, let median = baseline.median, let spread = baseline.spread else { return false }
        let drop = -change
        return drop > spread && Double(drop) >= Double(median) * 0.01 && drop >= Self.levelTokens
    }

    /// The first measured session of the agent, in scope, that started after the change and before any undo.
    ///
    /// A change in the agent's home applies to every project, so its next session is the next one anywhere, compared
    /// with that project's own sessions where it has three or more and shown without a comparison where it has not.
    /// Waiting for a project with history instead left "Measured when your next Claude Code session starts" on the
    /// card after sessions had started elsewhere (review, 2026-10-02).
    static func find(_ watch: StartupWatch, appliedAt: Date, undoneAt: Date?, sessions: [SessionRecord]) -> StartupConfirmation? {
        let baselines = Dictionary(watch.baselines.map { ($0.projectPath, $0) }, uniquingKeysWith: { a, _ in a })
        let running = Set(watch.runningAtChange ?? [])
        let candidates = StartupWatch.measured(sessions, agent: watch.agent).filter { s in
            guard let started = s.startedAt, started > appliedAt, !running.contains(s.sessionId) else { return false }
            if let undoneAt, started >= undoneAt { return false }
            return watch.projectPath.map { $0 == ProjectAssembler.normalize(s.projectPath) } ?? true
        }
        guard let first = candidates.min(by: { ($0.startedAt ?? .distantFuture, $0.id) < ($1.startedAt ?? .distantFuture, $1.id) }),
              let started = first.startedAt, let tokens = first.firstTurnContextTokens else { return nil }
        let project = ProjectAssembler.normalize(first.projectPath)
        // A change in the agent's home keeps a baseline for the most recently used projects only. When the next
        // session is in another one, its baseline is taken now from that project's sessions before the change —
        // an empty one said "fewer than 3 sessions in this project" of a project with twelve (review, 2026-10-04).
        let baseline = baselines[project] ?? StartupWatch.baseline(project, from: StartupWatch.measured(sessions, agent: watch.agent)
            .filter { s in (s.startedAt.map { $0 <= appliedAt } ?? false) && ProjectAssembler.normalize(s.projectPath) == project })
        return StartupConfirmation(agent: watch.agent, projectPath: project, sessionID: first.id, startedAt: started,
                                   tokens: tokens, baseline: baseline)
    }

    // MARK: Words

    /// "Next Claude Code session in atlas-web started at 29.4K tokens (before: median 33.3K over 12 sessions)".
    var sentence: String {
        let head = "Next \(agent.displayName) session in \(Format.projectName(projectPath, fallback: "this project")) started at \(Format.tokens(tokens)) tokens"
        guard isComparable, let median = baseline.median else { return head }
        return head + " (before: median \(Format.tokens(median)) over \(Format.count(baseline.count, "session")))"
    }

    /// "3.9K lighter", "2.1K heavier", "level with before" — the comparison in two words, or nil without one.
    var changeLabel: String? {
        guard let change else { return nil }
        if abs(change) < Self.levelTokens { return "level with before" }
        return "\(Format.tokens(abs(change))) \(change < 0 ? "lighter" : "heavier")"
    }

    /// The ⓘ: what was measured and what it does not show.
    var explanation: String {
        let compared = isComparable
            ? "It is set beside the median of the \(Format.count(baseline.count, "session")) before the change in the same project."
            : "Fewer than \(StartupWatch.minimumComparable) sessions in this project recorded a start before the change, so there is nothing to compare it with."
        return "Measured from the first request of that session, as \(agent.displayName) recorded it; the first request includes the first prompt. A session already open when the change was made is not counted. \(compared) One session is not a trend, and Herdway names no cause."
    }
}

/// Where a change's follow-up stands.
enum StartupFollowUp: Hashable, Sendable {
    /// No session in scope has started since the change.
    case waiting(agent: AgentKind, projectPath: String?)
    case confirmed(StartupConfirmation)

    static func make(_ watch: StartupWatch?, appliedAt: Date, undoneAt: Date?, sessions: [SessionRecord]) -> StartupFollowUp? {
        guard let watch else { return nil }
        if let kept = watch.confirmed { return .confirmed(kept) }
        if let found = StartupConfirmation.find(watch, appliedAt: appliedAt, undoneAt: undoneAt, sessions: sessions) {
            return .confirmed(found)
        }
        // Undone with no session in between: there is nothing left to wait for.
        return undoneAt == nil ? .waiting(agent: watch.agent, projectPath: watch.projectPath) : nil
    }

    var confirmation: StartupConfirmation? {
        if case .confirmed(let c) = self { return c }
        return nil
    }

    /// "Measured when your next Claude Code session in atlas-web starts".
    var waitingSentence: String? {
        guard case .waiting(let agent, let project) = self else { return nil }
        let place = project.map { " in \(Format.projectName($0, fallback: "this project"))" } ?? ""
        return "Measured when your next \(agent.displayName) session\(place) starts"
    }
}
