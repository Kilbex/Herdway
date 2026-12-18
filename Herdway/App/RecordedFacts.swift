import Foundation

// MARK: - The record plan's numbers, derived once per scan (RECORD_PLAN T89–T92)
//
// The index keeps what each session's agent recorded — its endings, its permission decisions, the commands it asked to
// run, its compactions. The questions the Overview, Projects, Switches, the Doctor and the diagnostic report ask are
// about many sessions at once: what kind of week it was, which window a limit belonged to, how many sessions ran with
// prompts bypassed. Each is a pure function of the records and a clock, built here when the index is assigned and never
// in a view body.

/// One usage-limit event: a window's reset that one or more turns ran into, counted once however many sessions, spawned
/// runs and records hit it (RECORD_PLAN §3 rule 2). On 2026-09-29 eighteen records were written within ninety seconds by
/// parallel sessions and sub-agents meeting the same 5-hour window; that is one event.
struct LimitEvent: Identifiable, Hashable, Sendable {
    let id: String
    let agent: AgentKind
    let window: TurnEnding.Window?
    /// When the window resets, by the agent's own record.
    let resetsAt: Date?
    let resetText: String?
    /// The first record of it: when the limit was reached.
    var firstAt: Date?
    var records: Int
    /// The top-level sessions that ran into it, by record id, sorted.
    var sessions: [String]

    /// Same agent, same window, and a reset within `QuotaTrend.resetTolerance` of the event's first — the jitter the
    /// quota readings already absorb, and what keeps two records of one reset from splitting at a minute's edge. A limit
    /// whose reset no record pins down is told apart by its text and the local day it was met.
    static func build(_ records: [SessionRecord], roots: [String: String]? = nil, calendar: Calendar = .current,
                      include: (TurnEnding) -> Bool = { _ in true }) -> [LimitEvent] {
        let roots = roots ?? RunRoots.map(records)
        struct Hit { let agent: AgentKind; let ending: TurnEnding; let root: String }
        var dated: [String: [Hit]] = [:], undated: [String: [Hit]] = [:]
        for r in records {
            for e in r.endings ?? [] where e.kind == .limit && include(e) {
                let hit = Hit(agent: r.agent, ending: e, root: roots[r.id] ?? r.id)
                let group = "\(r.agent.rawValue)|\(e.window?.rawValue ?? "-")"
                if e.resetsAt != nil {
                    dated[group, default: []].append(hit)
                } else {
                    let day = e.at.map { calendar.startOfDay(for: $0).timeIntervalSince1970 } ?? 0
                    undated["\(group)|\(e.resetText ?? "")|\(Int(day))", default: []].append(hit)
                }
            }
        }
        // A limit recorded only as a "usage limit" — Claude Code's armed continue-at-reset in a session whose sub-agents
        // met the limit, which has no limit record of its own — is the event of the named window whose reset it shares,
        // not a second one beside it.
        let unnamed = "|\(TurnEnding.Window.usage.rawValue)"
        for group in dated.keys.sorted() where group.hasSuffix(unnamed) {
            let agent = group.dropLast(unnamed.count) + "|"
            let others = dated.keys.sorted().filter { $0 != group && $0.hasPrefix(agent) }
            var kept: [Hit] = []
            for h in dated[group] ?? [] {
                guard let r = h.ending.resetsAt, let named = others.first(where: { other in
                    (dated[other] ?? []).contains { abs(($0.ending.resetsAt ?? .distantPast).timeIntervalSince(r)) <= QuotaTrend.resetTolerance }
                }) else { kept.append(h); continue }
                dated[named, default: []].append(h)
            }
            dated[group] = kept.isEmpty ? nil : kept
        }
        func event(_ id: String, _ hits: [Hit]) -> LimitEvent {
            // Named by a record that names its window, where one does.
            let first = hits.first { $0.ending.window != .usage } ?? hits[0]
            var sessions: [String] = []
            for h in hits where !sessions.contains(h.root) { sessions.append(h.root) }
            return LimitEvent(id: id, agent: first.agent, window: first.ending.window, resetsAt: first.ending.resetsAt,
                              resetText: first.ending.resetText, firstAt: hits.compactMap(\.ending.at).min(), records: hits.count,
                              sessions: sessions.sorted())
        }
        var out: [LimitEvent] = []
        for (group, hits) in dated {
            var cluster: [Hit] = []
            for h in hits.sorted(by: { ($0.ending.resetsAt ?? .distantPast) < ($1.ending.resetsAt ?? .distantPast) }) {
                if let anchor = cluster.first?.ending.resetsAt, let r = h.ending.resetsAt, r.timeIntervalSince(anchor) > QuotaTrend.resetTolerance {
                    out.append(event("\(group)|\(anchor.timeIntervalSince1970.clampedInt)", cluster))
                    cluster = []
                }
                cluster.append(h)
            }
            if let anchor = cluster.first?.ending.resetsAt { out.append(event("\(group)|\(anchor.timeIntervalSince1970.clampedInt)", cluster)) }
        }
        for (key, hits) in undated { out.append(event(key, hits)) }
        return out.sorted { ($0.firstAt ?? .distantPast, $0.id) < ($1.firstAt ?? .distantPast, $1.id) }
    }
}

/// What kind of week it was for turns that did not finish (RECORD_PLAN T89), and what its compactions took (T92).
struct InterruptionWeek: Sendable, Equatable {
    /// The first of the seven local days, as Your week counts them.
    var since: Date?
    /// Turns per kind — except `.limit`, which counts events (`LimitEvent`).
    var counts: [TurnEnding.Kind: Int] = [:]
    /// The records behind the limit events, for the ⓘ: "3 events, from 30 records".
    var limitRecords = 0
    /// Limit events whose record names no window — Claude Code's "Request rejected (429)", a rate limit it does not
    /// place — so the line says "usage or rate limit" rather than "usage limit".
    var unnamedLimits = 0
    /// Compactions in the week, and their total length where every one recorded it (Claude Code does; Codex does not).
    var compactions = 0
    var compactionSeconds: Double?
    /// Whether any record of an agent the readers do read fell in the week — a quiet line means a quiet week only then.
    var hasReadRecords = false

    /// Whether the Overview has anything to say: an ending that was not the person's own Escape.
    var hasNews: Bool { counts.contains { !$0.key.isPersons && $0.value > 0 } }

    static func build(_ records: [SessionRecord], now: Date = Date(), calendar: Calendar = .current,
                      roots: [String: String]? = nil) -> InterruptionWeek {
        let today = calendar.startOfDay(for: now)
        let since = calendar.date(byAdding: .day, value: -6, to: today).map(calendar.startOfDay(for:)) ?? today
        var week = InterruptionWeek(since: since)
        func inWeek(_ d: Date?) -> Bool { d.map { $0 >= since && $0 <= now } ?? false }
        var seconds: Double = 0, timed = 0
        for r in records where r.recordsAreRead {
            if inWeek(r.endedAt ?? r.startedAt) && r.endings != nil { week.hasReadRecords = true }
            for e in r.endings ?? [] where inWeek(e.at) && e.kind != .limit {
                week.counts[e.kind, default: 0] += 1
            }
            for c in r.compactions ?? [] where inWeek(c.at) {
                week.compactions += 1
                if let ms = c.durationMs { seconds += ms / 1000; timed += 1 }
            }
        }
        let limits = LimitEvent.build(records, roots: roots, calendar: calendar) { inWeek($0.at) }
        if !limits.isEmpty { week.counts[.limit] = limits.count }
        week.limitRecords = limits.reduce(0) { $0 + $1.records }
        week.unnamedLimits = limits.filter { $0.window == nil }.count
        week.compactionSeconds = week.compactions > 0 && timed == week.compactions ? seconds : nil
        return week
    }
}

/// One project's record-plan lines (RECORD_PLAN §4, Projects): its prompts over 30 days, and its commands worth a look.
struct ProjectRecordFacts: Sendable, Equatable {
    /// Prompts a person answered, in how many sessions they answered any, and the three prefixes approved most. The
    /// sessions are those with an answer of the person's: counting every session that recorded a decision — auto mode's
    /// included — read "3 prompts in 10 sessions" for three answered in one (found by the independent review).
    var promptsAnswered = 0
    var sessionsWithAnswers = 0
    var topPrefixes: [(prefix: String, count: Int)] = []
    /// Tool calls that asked for one of the kinds, and the top-level sessions they were in.
    var commandCalls = 0
    var commandSessions = 0
    /// Top-level Claude Code sessions whose `cost-state` separated API time with and without retries, the median retry
    /// time among them and the median share of its API time (T92: the project card's retry figure, labelled).
    var retrySessions = 0
    var retryMedianMs: Double?
    var retryShareMedian: Double?

    static func == (a: ProjectRecordFacts, b: ProjectRecordFacts) -> Bool {
        a.promptsAnswered == b.promptsAnswered && a.sessionsWithAnswers == b.sessionsWithAnswers
            && a.topPrefixes.map(\.prefix) == b.topPrefixes.map(\.prefix) && a.topPrefixes.map(\.count) == b.topPrefixes.map(\.count)
            && a.commandCalls == b.commandCalls && a.commandSessions == b.commandSessions
            && a.retrySessions == b.retrySessions && a.retryMedianMs == b.retryMedianMs && a.retryShareMedian == b.retryShareMedian
    }

    static let days = 30

    /// Every project's facts, keyed by the normalised project path (`ProjectAssembler.normalize`).
    static func build(_ records: [SessionRecord], now: Date = Date(), roots: [String: String]? = nil) -> [String: ProjectRecordFacts] {
        let roots = roots ?? RunRoots.map(records)
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        var byProject: [String: ProjectRecordFacts] = [:]
        var decisionSessions: [String: Set<String>] = [:], commandSessions: [String: Set<String>] = [:]
        var prefixes: [String: [String: Int]] = [:]
        var retries: [String: [(ms: Double, share: Double)]] = [:]
        // A spawned run's records count toward its session's project, which is what the person opened.
        var rootProject: [String: String] = [:]
        for r in records where !r.isChild { rootProject[r.id] = r.associatedProjectPath ?? "" }
        for r in records where r.recordsAreRead {
            guard let anchor = r.startedAt ?? r.endedAt, anchor >= since else { continue }
            let root = roots[r.id] ?? r.id
            let project = rootProject[root] ?? r.associatedProjectPath ?? ""
            guard !project.isEmpty else { continue }
            var f = byProject[project] ?? ProjectRecordFacts()
            if let p = r.prompts, p.total > 0 {
                f.promptsAnswered += p.answeredByYou
                if p.answeredByYou > 0 { decisionSessions[project, default: []].insert(root) }
                for (k, v) in p.approvedPrefixes { prefixes[project, default: [:]][k, default: 0] += v }
            }
            let calls = (r.commandCounts ?? [:]).values.reduce(0, +)
            if calls > 0 {
                f.commandCalls += calls
                commandSessions[project, default: []].insert(root)
            }
            if !r.isChild, let api = r.apiMs, let clean = r.apiWithoutRetriesMs, api.isFinite, clean.isFinite, api > 0 {
                let retry = max(0, api - clean)
                retries[project, default: []].append((ms: retry, share: retry / api))
            }
            byProject[project] = f
        }
        for (project, var f) in byProject {
            f.sessionsWithAnswers = decisionSessions[project]?.count ?? 0
            f.commandSessions = commandSessions[project]?.count ?? 0
            f.topPrefixes = (prefixes[project] ?? [:]).sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .prefix(3).map { (prefix: $0.key, count: $0.value) }
            if let samples = retries[project], !samples.isEmpty {
                f.retrySessions = samples.count
                f.retryMedianMs = median(samples.map(\.ms))
                f.retryShareMedian = median(samples.map(\.share))
            }
            byProject[project] = f
        }
        return byProject
    }

    /// The middle sample, or the mean of the two middle ones.
    static func median(_ samples: [Double]) -> Double? {
        let s = samples.sorted()
        guard !s.isEmpty else { return nil }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

/// The sessions that ran with prompts bypassed, and what they asked to run (RECORD_PLAN §4, Doctor; T91).
struct BypassedSessions: Sendable, Equatable {
    static let days = 60
    /// Top-level sessions whose records name `bypassPermissions`, by record id, newest first.
    var sessions: [String] = []
    /// Claude Code sessions in the same window that recorded a mode at all — the denominator the Switches row states.
    var sessionsWithMode = 0
    /// Sessions per mode their records name. A session that changed mode counts under each.
    var sessionsByMode: [String: Int] = [:]
    /// Tool calls of each kind inside those sessions (and the runs they spawned).
    var commandsByKind: [CommandReview.Kind: Int] = [:]

    static func build(_ records: [SessionRecord], now: Date = Date(), roots: [String: String]? = nil) -> BypassedSessions {
        let roots = roots ?? RunRoots.map(records)
        let since = now.addingTimeInterval(-Double(days) * 86_400)
        var bypassed: [String: Date] = [:]
        var withMode = Set<String>()
        var byMode: [String: Set<String>] = [:]
        for r in records where r.agent == .claude {
            guard let anchor = r.startedAt ?? r.endedAt, anchor >= since, let modes = r.permissionModes else { continue }
            let root = roots[r.id] ?? r.id
            withMode.insert(root)
            for m in modes { byMode[m, default: []].insert(root) }
            if modes.contains("bypassPermissions") { bypassed[root] = max(bypassed[root] ?? anchor, anchor) }
        }
        var out = BypassedSessions(sessions: bypassed.sorted { ($0.value, $0.key) > ($1.value, $1.key) }.map(\.key), sessionsWithMode: withMode.count,
                                   sessionsByMode: byMode.mapValues(\.count))
        let set = Set(bypassed.keys)
        for r in records where r.agent == .claude && set.contains(roots[r.id] ?? r.id) {
            for (k, v) in r.commandCounts ?? [:] { if let kind = CommandReview.Kind(rawValue: k) { out.commandsByKind[kind, default: 0] += v } }
        }
        return out
    }
}

/// Everything above, for one index.
struct RecordedFacts: Sendable, Equatable {
    var limitEvents: [LimitEvent] = []
    var week = InterruptionWeek()
    var projects: [String: ProjectRecordFacts] = [:]
    var bypassed = BypassedSessions()
    /// Commands worth a look over the report's 60 days, by kind, and endings over its 7 — the diagnostic report's lines.
    var commandsByKind: [CommandReview.Kind: Int] = [:]
    /// The record ids each Sessions chip lets through: the records that match and the top-level sessions they belong to.
    var chipMatches: [SessionChip: Set<String>] = [:]
    /// Record id → its top-level session's record id.
    var roots: [String: String] = [:]

    /// `ids` and every run spawned under them, so an exact list of sessions still lists its runs when they are shown.
    func withRuns(_ ids: Set<String>) -> Set<String> {
        var out = ids
        for (record, root) in roots where ids.contains(root) { out.insert(record) }
        return out
    }

    static func == (a: RecordedFacts, b: RecordedFacts) -> Bool {
        a.limitEvents == b.limitEvents && a.week == b.week && a.projects == b.projects && a.bypassed == b.bypassed
            && a.commandsByKind == b.commandsByKind && a.chipMatches == b.chipMatches && a.roots == b.roots
    }

    static func build(_ records: [SessionRecord], now: Date = Date(), calendar: Calendar = .current) -> RecordedFacts {
        let roots = RunRoots.map(records)
        var facts = RecordedFacts()
        facts.roots = roots
        for chip in SessionChip.allCases { facts.chipMatches[chip] = SessionChip.matching(chip, in: records, roots: roots) }
        facts.limitEvents = LimitEvent.build(records, roots: roots, calendar: calendar)
        facts.week = InterruptionWeek.build(records, now: now, calendar: calendar, roots: roots)
        facts.projects = ProjectRecordFacts.build(records, now: now, roots: roots)
        facts.bypassed = BypassedSessions.build(records, now: now, roots: roots)
        let since = now.addingTimeInterval(-Double(BypassedSessions.days) * 86_400)
        for r in records where r.recordsAreRead {
            guard let anchor = r.startedAt ?? r.endedAt, anchor >= since else { continue }
            for (k, v) in r.commandCounts ?? [:] { if let kind = CommandReview.Kind(rawValue: k) { facts.commandsByKind[kind, default: 0] += v } }
        }
        return facts
    }

    /// The limit events of one quota window: the agent's own reset matched against the window's `resets_at`, within
    /// the tolerance the quota readings use (`QuotaTrend.resetTolerance`), and only the window that is current.
    func events(in window: QuotaWindow, now: Date = Date()) -> [LimitEvent] {
        guard let resets = window.resetsAt, resets > now else { return [] }
        return limitEvents.filter { e in
            guard e.agent == window.agent, let r = e.resetsAt else { return false }
            return abs(r.timeIntervalSince(resets)) <= QuotaTrend.resetTolerance && Self.window(e.window, fits: window)
        }
    }

    /// Whether an event's window is the card's: the 5-hour card takes session limits, a 7-day card weekly ones, a
    /// model-scoped card that model's, Codex's cards its usage limit.
    static func window(_ w: TurnEnding.Window?, fits card: QuotaWindow) -> Bool {
        let seconds = card.windowSeconds ?? 0
        switch w {
        case .session: return seconds > 0 && seconds <= 6 * 3600
        // Antigravity names every card by its model group; its weekly pool is still the week's.
        case .weekly: return seconds >= 6 * 86_400 && (card.scopeLabel == nil || card.agent == .antigravity)
        case .opus: return card.scopeLabel?.localizedCaseInsensitiveContains("opus") == true
        case .sonnet: return card.scopeLabel?.localizedCaseInsensitiveContains("sonnet") == true
        case .fable: return card.scopeLabel?.localizedCaseInsensitiveContains("fable") == true
        case .usage: return card.agent == .codex
        case .credits, .spend, .allowance, nil: return false
        }
    }
}

// MARK: - Opening Sessions on a chip

/// The filter chips above the Sessions table (RECORD_PLAN §4): a session that ended a turn on a limit, one that ended a
/// turn on any other kind of error, and one that asked to run a command worth a look — and (HANDOFF_PLAN §4) one whose
/// edit tools changed a file, and one with a changed file still uncommitted. With spawned runs hidden a session
/// matches when it or any run it spawned does.
///
/// Four are facts of the records alone, matched here. *Edits uncommitted* is git's answer as of its last check, which
/// no record holds: `EditFacts.uncommitted` lists it, and `AppModel.chipMatches` is where a view asks for either.
enum SessionChip: String, CaseIterable, Sendable, Identifiable {
    case endedOnLimit, endedOnError, commandsWorthALook, changedFiles, editsUncommitted, usedMemory, pickups, notFollowedUp

    var id: String { rawValue }
    var title: String {
        switch self {
        case .endedOnLimit: "Ended on a limit"
        case .endedOnError: "Ended on an error"
        case .commandsWorthALook: "Commands worth a look"
        case .changedFiles: "Changed files"
        case .notFollowedUp: "Not followed up"
        case .pickups: "Pick-ups"
        case .usedMemory: "Used memory"
        case .editsUncommitted: "Edits uncommitted"
        }
    }
    /// The chip's word where the header is narrow — beside an open inspector in a 1100-pt window; the full title stays its
    /// help and its spoken name.
    var shortTitle: String {
        switch self {
        case .endedOnLimit: "Limit"
        case .endedOnError: "Error"
        case .commandsWorthALook: "Commands"
        case .changedFiles: "Files"
        case .notFollowedUp: "Not followed up"
        case .pickups: "Pick-ups"
        case .usedMemory: "Memory"
        case .editsUncommitted: "Uncommitted"
        }
    }
    var help: String {
        switch self {
        case .endedOnLimit: "Sessions where a turn ended on a usage, spend or rate limit, as the agent recorded it. Claude Code and Codex only."
        case .endedOnError: "Sessions where a turn ended on an error the agent recorded: a lost connection, an overloaded service, or another error. Not the turns you stopped. Claude Code and Codex only."
        case .commandsWorthALook: "Sessions that asked to run a command of a kind worth a look — a recursive delete, a force-push, sudo and the rest. Listed, not judged. Claude Code and Codex only."
        case .changedFiles: HandoffCopy.changedChipHelp + " \(HandoffCopy.agentsRead) only."
        case .notFollowedUp: "Recorded results from the last 72 hours with no later prompt or session in this project."
        case .pickups: "Sessions that called pickup to read an earlier session’s work note."
        case .usedMemory: "Sessions with at least one Project Memory call."
        case .editsUncommitted: HandoffCopy.uncommittedChipHelp
        }
    }

    /// Whether one record, on its own, matches.
    func matches(_ s: SessionRecord) -> Bool {
        switch self {
        case .endedOnLimit: (s.endings ?? []).contains { $0.kind == .limit }
        case .endedOnError: (s.endings ?? []).contains { $0.kind.isError }
        case .commandsWorthALook: (s.commandCounts ?? [:]).values.contains { $0 > 0 }
        case .changedFiles: (s.filesChanged ?? 0) > 0
        // Git's answer, not the record's: see `EditFacts.uncommitted`.
        case .notFollowedUp: false
        case .pickups: (s.memoryCalls ?? []).contains { $0.tool == "pickup" && ["found", "stale"].contains($0.outcome) }
        case .usedMemory: !(s.memoryCalls ?? []).isEmpty
        case .editsUncommitted: false
        }
    }

    /// The record ids a chip lists: the records that match, and — for a table that hides spawned runs — the top-level
    /// sessions any of whose runs matches.
    static func matching(_ chip: SessionChip, in records: [SessionRecord], roots: [String: String]) -> Set<String> {
        var out = Set<String>()
        for r in records where chip.matches(r) {
            out.insert(r.id)
            if let root = roots[r.id] { out.insert(root) }
        }
        return out
    }
}
