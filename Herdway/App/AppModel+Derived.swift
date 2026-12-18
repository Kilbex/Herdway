import Foundation

/// One `lastSessionMetrics` percentile family, e.g. `hook_duration_ms_*`.
struct HookFamilyStats: Hashable, Sendable {
    let count: Int
    let avg: Double, p50: Double, p95: Double, p99: Double, max: Double
    /// What the hooks cost over the whole session.
    var totalMs: Double { Double(count) * avg }

    /// nil when the family is absent or empty, so callers never show a zero they cannot justify.
    init?(_ m: [String: Any]?, prefix: String) {
        guard let m, let n = m.int("\(prefix)_count"), n > 0 else { return nil }
        count = n
        avg = m.double("\(prefix)_avg") ?? 0
        p50 = m.double("\(prefix)_p50") ?? 0
        p95 = m.double("\(prefix)_p95") ?? 0
        p99 = m.double("\(prefix)_p99") ?? 0
        max = m.double("\(prefix)_max") ?? 0
    }
}

/// Claude Code records two hook families per session and they measure different things: `pre_tool_hook_duration`
/// is charged once per tool call (≈0.1 ms even when nothing matches), `hook_duration` times the hook runs
/// themselves, of every event type. Neither is a subset of the other on this Mac, so Herdway keeps both and
/// charges the session with the one that reflects real work.
struct HookFamilies: Sendable {
    let allHooks: HookFamilyStats?
    let preTool: HookFamilyStats?

    init(metrics: [String: Any]?) {
        allHooks = HookFamilyStats(metrics, prefix: "hook_duration_ms")
        preTool = HookFamilyStats(metrics, prefix: "pre_tool_hook_duration_ms")
    }

    var charged: HookFamilyStats? { allHooks ?? preTool }
    var chargedSource: String { allHooks != nil ? "all hook events" : (preTool != nil ? "pre-tool hooks only" : "no hook metrics") }
    var isEmpty: Bool { allHooks == nil && preTool == nil }
}

struct ProjectHookMetrics: Identifiable, Sendable {
    var id: String { project }
    let project: String
    let families: HookFamilies

    var allHooks: HookFamilyStats? { families.allHooks }
    var preTool: HookFamilyStats? { families.preTool }
    /// The family the latency card charges the session with.
    var charged: HookFamilyStats? { families.charged }
    var totalMs: Double { charged?.totalMs ?? 0 }
}

// MARK: - T18 · the window on the tile is the window in the data

/// How much of the requested history window each agent can actually contribute, and the window over which a
/// number that adds them together is a comparison rather than a sum of different periods.
///
/// Claude Code deletes its transcripts after `cleanupPeriodDays` — unset on this Mac, so its own default of
/// 30 days applies — while Codex keeps its rollouts indefinitely: 353 days of them here. "Tokens · last 90
/// days" therefore added 30 days of one agent to 90 of the other and called the result a total.
///
/// Depth is bounded by retention, not by when the agent was first used: a store that begins two days ago is
/// missing nothing from a 90-day window, while one that deletes after 30 days is missing 60 of them however
/// long it has been installed.
struct HistoryCoverage: Sendable {
    struct AgentDepth: Identifiable, Sendable {
        var id: AgentKind { agent }
        let agent: AgentKind
        /// Days of the requested window this agent can cover, or nil when nothing it holds carries a date.
        ///
        /// This is a bound, not a measurement: it is the window capped by the agent's own retention, and for
        /// an agent that deletes nothing it is simply the window. What the disk actually holds is
        /// `storeDepthDays`, and the two must never be printed under the same heading — Codex can cover the
        /// whole 90 days asked for while its store reaches back 355.
        let days: Int?
        /// The agent's own retention, where it publishes one: the reason `days` falls short of the window.
        let retentionDays: Int?
        let retentionSource: String?
        let retentionIsDefault: Bool
        /// Indexed records: sessions and the runs they spawned.
        let records: Int
        /// How far the agent's own store reaches, whatever the window, and how many records are beyond it.
        let storeDepthDays: Int?
        let recordsOutsideWindow: Int
        /// Records inside the window Herdway read only in part. See `SessionCoverage.recordsPartiallyRead`.
        let recordsPartiallyRead: Int
        /// What the disk holds, which is what the "History on disk" heading promises: "30 days, then deleted
        /// by Claude Code", "355 days", "45 sessions, no dates".
        let label: String
        /// The same fact without the clause, for a header that has one line per agent.
        let shortLabel: String
        /// What this agent contributes to a cross-agent number: "covers the full 90 days", "covers 30 of 90".
        let coverageLabel: String
        /// The same fact at length, for a tooltip.
        let detail: String
    }

    let requestedDays: Int
    let agents: [AgentDepth]
    /// The deepest window every dated agent with records covers, and when it starts. Cross-agent numbers are
    /// taken over it; anything older exists for one agent and not for another.
    let commonDays: Int
    let commonStart: Date

    /// True when two or more agents hold records and do not reach back equally far — the case in which a
    /// cross-agent total needs the common window stated next to it.
    var agentsDiffer: Bool { Set(agents.filter { $0.records > 0 }.compactMap(\.days)).count > 1 }
    /// Agents whose own retention is shorter than the window that was asked for.
    var truncated: [AgentDepth] { agents.filter { d in d.retentionDays.map { $0 < requestedDays } ?? false } }
    /// The title of the two cross-agent tiles. Named here rather than in the view so a test can assert the
    /// string the tile actually prints: T18's acceptance is about what reaches the screen, and a test that
    /// only reads `commonDays` would pass with the tile still titled from the window that was asked for.
    func tileTitle(_ name: String) -> String { "\(name) · last \(Format.count(commonDays, "day"))" }

    /// The paragraph under the two tiles: which window they cover, why it is that one, and what it leaves out.
    func totalsSentence(_ t: ComparableTotals) -> String {
        var s: String
        if agentsDiffer {
            s = "Tokens and API-rate cost above are taken over the \(Format.count(commonDays, "day")) every agent still has, so both numbers describe the same period for all of them."
        } else {
            // "Every agent" only covers the ones Herdway can date. An undated store is excluded from the
            // common window on purpose — it would otherwise bound it to nothing — so it has to be named here
            // rather than swept into a sentence that says everything lines up.
            s = undatedAgents.isEmpty
                ? "Every agent with records reaches back \(Format.count(commonDays, "day")), so the two totals above cover the same period for all of them."
                : "Every agent Herdway can date reaches back \(Format.count(commonDays, "day")), so the two totals above cover the same period for those. "
                    + undatedAgents.map(\.agent.displayName).joined(separator: " and ")
                    + " carr\(undatedAgents.count == 1 ? "ies" : "y") no date Herdway can read and \(undatedAgents.count == 1 ? "is" : "are") in neither."
        }
        // Named on both paths. Records can fall outside the common window without the agents differing — a
        // single agent whose own retention is shorter than the window asked for excludes its own oldest
        // records — and leaving those out of the sentence dropped them from the tiles in silence.
        if t.excludedRecords > 0 {
            let per = t.excluded.map { "\($0.agent.shortName) \($0.records) (\(Format.tokens($0.tokens)))" }.joined(separator: ", ")
            s += " Older records outside it — \(per) — are not in those two totals; the chart below still shows them, per agent and per day."
        }
        for d in truncated {
            s += " \(d.agent.displayName) deletes its own history after \(Format.count(d.retentionDays ?? 0, "day"))"
                + (d.retentionIsDefault ? " by default" : "")
                + "; Herdway reports the depth, it cannot recover what was deleted."
        }
        if t.undated > 0 {
            s += " \(t.undated) record\(t.undated == 1 ? "" : "s") carr\(t.undated == 1 ? "ies" : "y") no date Herdway can read and \(t.undated == 1 ? "is" : "are") in neither total."
        }
        if t.usageUnrecorded > 0 || t.usagePartial > 0 {
            s += " Token totals include only counters the agents recorded: "
                + ComparableTotals.missingCounters(none: t.usageUnrecorded, partial: t.usagePartial, verb: "with")
                + " \(t.usageUnrecorded + t.usagePartial == 1 ? "is" : "are") outside a complete measured total."
        }
        return s
    }

    /// The tooltip on the strip that explains the window. It was on both tiles, so the same multi-sentence
    /// paragraph was reachable twice on one screen; the clause it opens with is now owned by `ScreenNote`,
    /// which is what stops a fourth copy being written somewhere else.
    func windowHelp(_ t: ComparableTotals) -> String {
        var s = ScreenNote.commonWindow(days: commonDays).text + " "
            + agents.filter { $0.records > 0 }.map { "\($0.agent.displayName): \($0.label), \($0.coverageLabel)" }.joined(separator: " · ")
        if t.excludedRecords > 0 {
            s += ". \(t.excludedRecords) older record\(t.excludedRecords == 1 ? "" : "s") (\(Format.tokens(t.excludedTokens))) \(t.excludedRecords == 1 ? "is" : "are") older than the \(Format.count(commonDays, "day")) the shallowest agent still has, so they are left out of these two numbers."
        }
        return s
    }

    /// Agents holding records that carry no date Herdway can read. They cannot bound the common window — an
    /// undated store would shrink it to nothing — so any sentence about "every agent" has to name them.
    var undatedAgents: [AgentDepth] { agents.filter { $0.records > 0 && $0.days == nil } }

    static func build(coverage: [AgentKind: SessionCoverage], sessions: [SessionRecord], requestedDays: Int, now: Date = Date()) -> HistoryCoverage {
        var recordsByAgent: [AgentKind: Int] = [:]
        for s in sessions { recordsByAgent[s.agent, default: 0] += 1 }
        var depths: [AgentDepth] = []
        for agent in AgentKind.allCases {
            guard let cov = coverage[agent] else { continue }
            let records = recordsByAgent[agent] ?? 0
            let days = cov.coverableDays(requested: requestedDays)
            let store = cov.storeDepthDays(now: now)
            let deletes = cov.retentionDays.map { $0 < requestedDays } ?? false
            // What the disk holds. The heading over this says "History on disk", so it may not be the window
            // bound: for Codex the two are 355 days and 90.
            var label: String
            var shortLabel: String
            var detail: String
            if let store {
                label = deletes ? "\(Format.count(store, "day")), then deleted by \(agent.displayName)" : Format.count(store, "day")
                shortLabel = deletes ? "\(Format.count(store, "day")), then deleted" : Format.count(store, "day")
                detail = "\(agent.displayName)'s oldest record on disk is \(Format.count(store, "day")) old."
            } else if records == 0, cov.storeUnreadable {
                label = "could not be read"
                shortLabel = label
                detail = cov.note ?? "\(agent.displayName)'s store could not be read."
            } else if records == 0 {
                label = "nothing Herdway can date"
                shortLabel = label
                detail = cov.note ?? "Nothing in \(agent.displayName)'s store carries a date Herdway can read."
            } else {
                label = "\(records) session\(records == 1 ? "" : "s"), no dates"
                shortLabel = "no dates"
                detail = "\(agent.displayName)'s store carries no timestamp Herdway can read, so its records cannot be placed in any window."
            }
            // What it contributes to a number that adds the agents together, which is the other question.
            let coverageLabel: String
            if records == 0, let gap = cov.readShortfall {
                // Only a store read in full holds nothing inside the window. A Copilot CLI database that refused
                // its read was "nothing in the window" here — "No Copilot CLI record falls inside the last 90
                // days" — beside the Overview's own warning that the same agent's data was incomplete.
                coverageLabel = gap
                detail += " Until Herdway can read all of \(agent.displayName)'s store, it cannot say what falls inside the last \(requestedDays) days."
                if let n = cov.note, !detail.contains(n) { detail += " " + n }
            } else if records == 0 {
                coverageLabel = "nothing in the window"
                detail += " No \(agent.displayName) record falls inside the last \(requestedDays) days."
                // The label branch above already used the note when it had nothing else to say.
                if let n = cov.note, !detail.contains(n) { detail += " " + n }
            } else if let days, let r = cov.retentionDays {
                // Three cases, not two, and the third is the one that used to lie. A retention Herdway has
                // read may be shorter than the window or longer; a retention it has never read supports no
                // sentence about what the vendor keeps at all — and Herdway reads one only for Claude Code, so
                // "Gemini CLI keeps everything it has written" was a claim about a file it never opened (when Herdway
                // still read Gemini CLI).
                let where_ = (cov.retentionIsDefault ? " by default (`cleanupPeriodDays` is not set)" : " (`cleanupPeriodDays`)")
                    + (cov.retentionSource.map { ", in \(FS.abbreviate($0))" } ?? "")
                if r < requestedDays {
                    coverageLabel = "covers \(days) of \(requestedDays) days"
                    detail += " It keeps its history for \(r) days" + where_
                        + ", so of the \(requestedDays) days the window asks for, \(requestedDays - days) are already gone."
                } else {
                    coverageLabel = "covers all \(requestedDays) days"
                    detail += " It deletes its history after \(r) days" + where_
                        + ", and the window asks for \(requestedDays), which fits inside that."
                }
            } else if days != nil {
                coverageLabel = "covers all \(requestedDays) days"
                // No claim about what the vendor keeps — Herdway reads a retention setting for Claude Code
                // alone. The store depth measured above, and the outside-window count appended below, are
                // the only facts here; "nothing it holds is older than the window" was neither, and for
                // Codex (355 days on disk against 90 asked for) it contradicted the next sentence.
                detail += " Herdway reads no history-retention setting for \(agent.displayName), so it cannot say what \(agent.displayName) keeps."
            } else {
                coverageLabel = "cannot be placed in the window"
            }
            if cov.recordsOutsideWindow > 0 {
                detail += " \(cov.recordsOutsideWindow) record\(cov.recordsOutsideWindow == 1 ? " is" : "s are") older than the window and \(cov.recordsOutsideWindow == 1 ? "was" : "were") not read."
            }
            if cov.recordsPartiallyRead > 0 {
                detail += " \(cov.recordsPartiallyRead) inside it were read from the tail only, so they carry no per-turn detail."
            }
            depths.append(AgentDepth(agent: agent, days: days, retentionDays: cov.retentionDays, retentionSource: cov.retentionSource,
                                     retentionIsDefault: cov.retentionIsDefault, records: records, storeDepthDays: store,
                                     recordsOutsideWindow: cov.recordsOutsideWindow, recordsPartiallyRead: cov.recordsPartiallyRead,
                                     label: label, shortLabel: shortLabel, coverageLabel: coverageLabel, detail: detail))
        }
        let contributing = depths.filter { $0.records > 0 }.compactMap(\.days)
        let common = contributing.min() ?? requestedDays
        return HistoryCoverage(requestedDays: requestedDays, agents: depths, commonDays: common,
                               commonStart: now.addingTimeInterval(-Double(common) * 86_400))
    }
}

/// The cross-agent numbers, taken over the window every agent covers.
struct ComparableTotals: Sendable {
    struct Excluded: Identifiable, Sendable {
        var id: AgentKind { agent }
        let agent: AgentKind
        let records: Int
        let tokens: Int
    }
    var usage = TokenUsage()
    var usageRecorded = 0
    var usageUnrecorded = 0
    var usagePartial = 0
    var usageText: String {
        guard usageRecorded > 0 else { return "—" }
        return Format.tokens(usage.total) + (usageUnrecorded + usagePartial > 0 ? " recorded" : "")
    }
    /// What the total leaves out, naming only what there is. The tile said "3 unrecorded · 0 partial session
    /// records": a zero the reader had to read past, and a three of nothing in particular.
    /// The records a token total leaves out, naming only the kinds there are: "3 records had no token counters"
    /// rather than "3 records had no counters and 0 had partial counters". `verb` is "had" or "with".
    static func missingCounters(none: Int, partial: Int, verb: String) -> String {
        switch (none, partial) {
        case (_, 0): "\(Format.count(none, "record")) \(verb) no token counters"
        case (0, _): "\(Format.count(partial, "record")) \(verb) partial counters"
        default: "\(Format.count(none, "record")) \(verb) no token counters and \(partial) \(verb) partial counters"
        }
    }
    var usageCoverageText: String? {
        switch (usageUnrecorded, usagePartial) {
        case (0, 0): nil
        case (let none, 0): "\(Format.count(none, "record")) with no token counters"
        case (0, let part): "\(Format.count(part, "record")) counted in part"
        case (let none, let part): "\(Format.count(none, "record")) with no token counters · \(part) in part"
        }
    }
    var cost: Double = 0
    var costAvailable = 0
    var costUnavailable = 0
    var childUsage = TokenUsage()
    var childCost: Double = 0
    var childRuns = 0
    var unpriced = 0
    /// Which models the unpriced records ran on, so the tile can name them rather than count them: a reader
    /// who sees "76 on gpt-6-astra" knows what the total leaves out; one who sees "90 unpriced" does not.
    var unpricedModels: [String: Int] = [:]
    /// Records left out because they are older than the common window, named rather than dropped in silence.
    var excluded: [Excluded] = []
    /// Records no window can hold because nothing dates them.
    var undated = 0

    /// "76 on gpt-6-astra, 14 on codex-auto-review unpriced" — largest first, at most three named.
    var unpricedText: String? {
        guard unpriced > 0 else { return nil }
        let ranked = unpricedModels.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        let named = ranked.prefix(3).map { "\($0.value) on \(Pricing.displayName($0.key))" }
        let rest = ranked.dropFirst(3).reduce(0) { $0 + $1.value }
        return (named + (rest > 0 ? ["\(rest) more"] : [])).joined(separator: ", ") + " unpriced"
    }

    var excludedRecords: Int { excluded.reduce(0) { $0 + $1.records } }
    var excludedTokens: Int { excluded.reduce(0) { $0 + $1.tokens } }

    /// The day a record is charged to. The same anchor the daily chart uses, so the rule it draws at
    /// `commonStart` separates exactly the records these totals exclude — with the two anchors reversed, a
    /// session could sit on the visible side of the rule and outside the total drawn above it.
    static func anchor(_ s: SessionRecord) -> Date? { s.startedAt ?? s.endedAt }

    static func build(sessions: [SessionRecord], since: Date) -> ComparableTotals {
        var out = ComparableTotals()
        var excluded: [AgentKind: (records: Int, tokens: Int)] = [:]
        for s in sessions {
            guard let anchor = anchor(s) else { out.undated += 1; continue }
            guard anchor >= since else {
                var e = excluded[s.agent] ?? (0, 0)
                e.records += 1; e.tokens += s.usage.total
                excluded[s.agent] = e
                continue
            }
            out.usage += s.usage
            // A run that made no request has no counter because it spent nothing, which Claude Code's reader records as
            // no counter observed: counted here, a run opened and quit read "1 record with no token counters" beside a
            // complete total, and the verdict lost its cache-read clause. Empty runs are in neither count, as on the calendar.
            if !s.isEmptyRun {
                if !s.effectiveUsageAvailability.hasAny { out.usageUnrecorded += 1 }
                else if s.effectiveUsageAvailability.isPartial { out.usagePartial += 1; out.usageRecorded += 1 }
                else { out.usageRecorded += 1 }
            }
            out.cost += s.costEstimate ?? 0
            // A run that made no request has no estimate and needs none: counted here, the tile said "21 sessions have
            // no API-rate estimate" for 21 runs that cost nothing, which the per-project tally and the chart leave out.
            if s.costEstimate != nil { out.costAvailable += 1 } else if !s.isEmptyRun { out.costUnavailable += 1 }
            if s.isChild {
                out.childUsage += s.usage
                out.childCost += s.costEstimate ?? 0
                out.childRuns += 1
            }
            if s.costEstimate == nil, s.usage.total > 0 {
                out.unpriced += 1
                out.unpricedModels[s.primaryModel ?? "no model recorded", default: 0] += 1
            }
        }
        // Ties go to the agent's name: `excluded` is a dictionary, and the sentence under the tiles names these in order.
        out.excluded = excluded.map { Excluded(agent: $0.key, records: $0.value.records, tokens: $0.value.tokens) }
            .sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.agent.rawValue < $1.agent.rawValue }
        return out
    }
}

/// What one agent's records add up to, counted in a single pass over the index.
///
/// Every number here was a separate `filter` over all 3,364 records that built an array of whole records to
/// count or sum it, and each was called from a view body — the Overview's agent card asked for two of them in
/// its tooltip, the Agents section for four. One walk per scan replaces all of them.
struct AgentSessionTally: Sendable, Hashable {
    /// Every indexed record: sessions and the runs they spawned.
    var records = 0
    /// Only the sessions a person started. This is what "how many sessions" means to a user.
    var topLevel = 0
    var children = 0
    /// Own usage summed over every record, spawned runs included — what the Agents tile prints.
    var tokens = 0
    var usageRecorded = 0
    var usageUnrecorded = 0
    var usagePartial = 0
    var usageText: String {
        guard usageRecorded > 0 else { return "tokens not recorded" }
        return Format.tokens(tokens) + (usageUnrecorded + usagePartial > 0 ? " recorded subset tokens" : " tokens")
    }
    /// The oldest anchor date any of them carries, for the tile's "Nd indexed" span.
    var oldestAnchor: Date?

    static func build(_ records: [SessionRecord]) -> [AgentKind: AgentSessionTally] {
        var out: [AgentKind: AgentSessionTally] = [:]
        for s in records {
            var t = out[s.agent] ?? AgentSessionTally()
            t.records += 1
            if s.isChild { t.children += 1 } else { t.topLevel += 1 }
            t.tokens += s.usage.total
            // An empty run spent nothing; it is no record missing its counters (see `ComparableTotals.build`).
            if !s.isEmptyRun {
                if !s.effectiveUsageAvailability.hasAny { t.usageUnrecorded += 1 }
                else if s.effectiveUsageAvailability.isPartial { t.usagePartial += 1; t.usageRecorded += 1 }
                else { t.usageRecorded += 1 }
            }
            if let a = ComparableTotals.anchor(s), a < (t.oldestAnchor ?? .distantFuture) { t.oldestAnchor = a }
            out[s.agent] = t
        }
        return out
    }

    /// Days between the oldest record and now, which is what the Agents tile titles itself with.
    var indexedSpanDays: Int? {
        oldestAnchor.map { max(0, (Date().timeIntervalSince($0) / 86_400).rounded().clampedInt) }
    }
}

extension AppModel {
    var overviewSourceHealth: OverviewSourceHealth? { OverviewSourceHealth.make(sessions.coverage) }

    var installedAgents: [AgentStatus] { inventory.agents.filter(\.isInstalled) }

    /// Agents with indexed sessions. These get a card of their own on the Overview; the rest are one line.
    ///
    /// Four of the six agents on this Mac have no sessions at all, and each took the same space as the two in
    /// use. The strip is not a roster: it is what is running here.
    ///
    /// Both read `agentTallies`, which the scan builds, rather than mapping all 3,364 records into a `Set` —
    /// the Overview reads both of these in the same body, so that array was built twice per render.
    var activeAgents: [AgentStatus] { inventory.agents.filter { $0.isInstalled && tally(for: $0.kind).records > 0 } }
    var quietAgents: [AgentStatus] { inventory.agents.filter { $0.isInstalled && tally(for: $0.kind).records == 0 } }
    var absentAgents: [AgentStatus] { inventory.agents.filter { !$0.isInstalled } }

    // `sessions(for:)`, `topLevelSessions(for:)` and `childRunCount(for:)` were here. Each filtered all 3,364
    // records into a new array to answer a question about counts, and every caller was a view body. They are
    // `AgentSessionTally` now — one pass per scan, and spend still adds up over sessions *and* the runs they
    // spawned, because a Claude sub-agent writes its own transcript and a Codex child thread its own rollout
    // and neither is counted in its parent's usage (a sampled parent spent 67.5M tokens while its 13 children
    // spent 98.2M).

    /// How Herdway's transcript-derived cost compares with the agents' own published totals, over the sessions
    /// that publish one.
    ///
    /// The totals everywhere else stay transcript-derived, so every view agrees with every other. This is the
    /// error bar on them: on this Mac Herdway reads low, because a sub-agent transcript records `output_tokens`
    /// as a mid-stream snapshot and the small side requests the agent makes on a cheaper model are written to
    /// no transcript at all.
    ///
    /// `since` is not optional: this qualifies a headline number, and an error bar taken over a different
    /// period from the number it qualifies is the defect T18 exists to remove.
    struct VendorReconciliation: Sendable {
        let sessions: Int
        let vendorTotal: Double
        let herdwayTotal: Double
        var deltaFraction: Double { vendorTotal > 0 ? (herdwayTotal / vendorTotal) - 1 : 0 }
    }

    /// Over the sessions whose two totals are both whole: the agent priced every model it ran (`vendorCostPartial`), and
    /// Herdway priced the session and every run it spawned (`costWithChildren`). A session on a model Herdway's table does
    /// not list counted the agent's full total against nothing, and a parent with one unpriced spawned run counted only
    /// its own cost against a total that holds all of them, so "% under the agent's own total" measured what Herdway
    /// could not price rather than how far its prices differ.
    func vendorReconciliation(since: Date) -> VendorReconciliation? {
        let published = sessions.sessions.filter {
            $0.vendorCostUSD != nil && $0.vendorCostPartial != true && $0.costWithChildren != nil
                && (ComparableTotals.anchor($0).map { $0 >= since } ?? false)
        }
        guard !published.isEmpty else { return nil }
        let vendor = published.reduce(0.0) { $0 + ($1.vendorCostUSD ?? 0) }
        let ours = published.reduce(0.0) { $0 + ($1.costWithChildren ?? 0) }
        return VendorReconciliation(sessions: published.count, vendorTotal: vendor, herdwayTotal: ours)
    }

    /// One bar per agent per day. Built once per index pass by `rebuildCoverage`, not per render; see
    /// `AppModel.dailyPoints`. The anchor is `ComparableTotals.anchor`, so the rule the chart draws at the
    /// common window's start separates exactly the records the tiles above it exclude.
    ///
    /// Within a day the agents come in declaration order, the order of the chart's own legend
    /// (`chartForegroundStyleScale(domain: AgentKind.allCases…)`). Swift Charts stacks a day's segments in the
    /// order its points arrive, and they arrived in the order of `byKey`, a dictionary Swift seeds per process:
    /// Claude sat under Codex on some days and over it on others, and a relaunch dealt them again.
    nonisolated static func buildDailyPoints(_ records: [SessionRecord]) -> [DailyTokensChart.Point] {
        var byKey: [String: (Date, AgentKind, Int, Double, Int)] = [:]
        let cal = Calendar.current
        for s in records {
            guard let d = ComparableTotals.anchor(s) else { continue }
            let day = cal.startOfDay(for: d)
            let key = "\(s.agent.rawValue)|\(day.timeIntervalSince1970)"
            var e = byKey[key] ?? (day, s.agent, 0, 0, 0)
            e.2 += s.usage.total; e.3 += s.costEstimate ?? 0
            // A record with no estimate is counted, not folded into the sum as $0: the chart and the menu bar say
            // "$12+" or "n/a" for the day it is on, and a day of nothing but such records no longer reads "$0".
            if s.costEstimate == nil, !s.isEmptyRun { e.4 += 1 }
            byKey[key] = e
        }
        let order = Dictionary(uniqueKeysWithValues: AgentKind.allCases.enumerated().map { ($1, $0) })
        return byKey.map { DailyTokensChart.Point(id: $0.key, day: $0.value.0, agent: $0.value.1, tokens: $0.value.2, cost: $0.value.3, unpriced: $0.value.4) }
            .sorted { ($0.day, order[$0.agent] ?? 0) < ($1.day, order[$1.agent] ?? 0) }
    }

    /// Tool output attribution across indexed sessions.
    ///
    /// `chars` is text the model received; images are separate because they are billed by pixel dimensions and
    /// adding a screenshot's base64 to a character count is what put Read ahead of Bash in the old card.
    /// `tokens` is the comparable figure: text characters at the ratio measured for that tool from the user's
    /// own transcripts, plus the framing every result costs, plus the estimated image tokens. It used to be
    /// characters ÷ 4, which reported about half of what the model was charged.
    struct ToolOutputRow: Identifiable, Sendable {
        var id: String { tool }
        let tool: String
        let calls: Int
        let chars: Int
        /// Text results received. The framing constant is per result, so it is this that it multiplies —
        /// never `calls`, which counts calls that returned nothing and calls that returned only an image.
        let results: Int
        let images: Int
        let imageTokens: Int
        let calibration: ToolTokenCalibration
        var textTokens: Int { calibration.tokens(chars: chars, results: results, tool: tool) }
        var tokens: Int { textTokens + imageTokens }
        var charsPerToken: Double { calibration.charsPerToken(for: tool) }
        /// True when this tool has enough pairs of its own; false when it borrows the overall ratio.
        var isCalibratedForThisTool: Bool { (calibration.pairs[tool] ?? 0) >= ToolTokenCalibration.minimumPairs }
        var isMCP: Bool { tool.hasPrefix("mcp__") }
    }

    /// `since` is required for the same reason the two headline tiles take it: this card ranks tools across
    /// every agent, and over the requested window it was ranking 30 days of Claude Code against 90 of Codex.
    func toolOutputTotals(since: Date) -> [ToolOutputRow] {
        var calls: [String: Int] = [:], chars: [String: Int] = [:], results: [String: Int] = [:]
        var images: [String: Int] = [:], imageTokens: [String: Int] = [:]
        for s in sessions.sessions where ComparableTotals.anchor(s).map({ $0 >= since }) ?? false {
            for (t, n) in s.toolCalls { calls[t, default: 0] += n }
            for (t, c) in s.toolResultChars { chars[t, default: 0] += c }
            for (t, n) in s.toolResultCount { results[t, default: 0] += n }
            for (t, n) in s.toolResultImages { images[t, default: 0] += n }
            for (t, n) in s.toolResultImageTokens { imageTokens[t, default: 0] += n }
        }
        let cal = sessions.toolCalibration
        // Ties go to the name. The rows come out of a `Set`, and the tools with equal totals — every one with no
        // output at all among them — changed places in the card's top eight from one launch to the next.
        return Set(calls.keys).union(chars.keys).union(images.keys)
            .map { ToolOutputRow(tool: $0, calls: calls[$0] ?? 0, chars: chars[$0] ?? 0, results: results[$0] ?? 0,
                                 images: images[$0] ?? 0, imageTokens: imageTokens[$0] ?? 0, calibration: cal) }
            .sorted { $0.tokens != $1.tokens ? $0.tokens > $1.tokens : $0.tool < $1.tool }
    }

    /// Every image any tool returned inside the common window, and what Herdway estimates they cost. Windowed
    /// with the card it sits in; see `toolOutputTotals(since:)`.
    func imageResultTotals(since: Date) -> (count: Int, tokens: Int, withoutDimensions: Int) {
        sessions.sessions.reduce(into: (0, 0, 0)) { acc, s in
            guard ComparableTotals.anchor(s).map({ $0 >= since }) ?? false else { return }
            acc.0 += s.totalImageResults; acc.1 += s.totalImageTokens; acc.2 += s.imagesWithoutDimensions
        }
    }

    /// Claude Code's own hook latency percentiles, per project (from ~/.claude.json lastSessionMetrics), both families.
    ///
    /// A pure function over entries already read by the scan. As a computed property that built its own
    /// `ClaudeConfig` it re-read and re-parsed `~/.claude.json` — 162 KB here, megabytes on a busy machine —
    /// inside the Hooks view's body, so every render and every keystroke paid for it on the main thread.
    nonisolated static func hookMetrics(projectEntries: [String: [String: Any]]) -> [ProjectHookMetrics] {
        projectEntries.compactMap { path, e in
            let families = HookFamilies(metrics: e["lastSessionMetrics"] as? [String: Any])
            return families.isEmpty ? nil : ProjectHookMetrics(project: path, families: families)
        }.sorted { $0.totalMs != $1.totalMs ? $0.totalMs > $1.totalMs : $0.project < $1.project }
    }

    /// Median measured startup context for Claude across projects with sessions.
    var claudeStartupMedian: Int? { Self.startupMedian(forecasts) }

    /// The same median split into what the vendor loads and what Herdway can name as yours. Both are medians
    /// across projects, so they do not add up to `claudeStartupMedian` exactly; the tile says "typically".
    var claudeStartupSplit: (vendor: Int, yours: Int)? { Self.startupSplit(forecasts) }

    /// Both taken over a plain forecast map, so the tile, the Overview's verdict strip and the acceptance test
    /// that checks them against this machine all read one implementation. `ContextForecast.median` is that one
    /// median: `sorted[count / 2]` reported a two-project machine's maximum as its median.
    nonisolated static func startupMedian(_ forecasts: [String: ContextForecast]) -> Int? {
        let v = forecasts.values.filter { $0.agent == .claude }.compactMap(\.measuredMedian)
        return v.isEmpty ? nil : ContextForecast.median(v)
    }

    nonisolated static func startupSplit(_ forecasts: [String: ContextForecast]) -> (vendor: Int, yours: Int)? {
        let f = forecasts.values.filter { $0.agent == .claude && $0.measuredMedian != nil }
        guard !f.isEmpty else { return nil }
        return (ContextForecast.median(f.map(\.vendorBaseline)), ContextForecast.median(f.map(\.namedControllable)))
    }

    var mostRecentForecast: ContextForecast? { Self.mostRecentForecast(forecasts, projects: inventory.projects) }

    /// The context window Claude's own startup figures are a share of. `mostRecentForecast` may be another
    /// agent's, when Claude has none for the lead project, and a Codex or Antigravity window under a Claude label
    /// printed "12 % of 258K" for a figure that is 15 % of Claude's 200K.
    var claudeContextWindow: Int {
        mostRecentForecast.flatMap { $0.agent == .claude ? $0.contextWindow : nil } ?? preferences.claudeContextWindow
    }

    /// The forecast the Overview's context-window tile, the Skills header and the verdict all read: the most
    /// recently used project that still exists, Claude's own reading for it where there is one.
    ///
    /// The fallback was `forecasts.values.first { … }`. `forecasts` is a dictionary and Swift seeds its
    /// hashing per process, so on a lead project Claude has no forecast for — a Codex-only or Antigravity-only
    /// one, which is what the most recently used project often is on a machine running several agents —
    /// whichever agent's forecast the hash happened to put first decided the context window printed under a
    /// Claude label, and it was a different agent's window on the next launch with nothing on disk having
    /// moved. `key` is `"<agent>|<path>"` and every candidate here shares the path, so the lowest key is the
    /// first agent by name: arbitrary but fixed, the same discipline as `SwitchInventory`'s
    /// `representativeForecast` — which names this property as the one it follows — and the Doctor's `heavy`.
    ///
    /// Static for the same reason as `startupMedian` above: the rule can then be asserted without building a
    /// model, and the one implementation is what every surface reads.
    nonisolated static func mostRecentForecast(_ forecasts: [String: ContextForecast],
                                               projects: [ProjectRecord]) -> ContextForecast? {
        guard let p = projects.first(where: { $0.exists && !$0.isTemporary }) else { return nil }
        return forecasts[ContextForecast.key(agent: .claude, projectPath: p.path)]
            ?? forecasts.values.filter { $0.projectPath == p.path }.min { $0.key < $1.key }
    }

    var findingsBySeverity: [FindingSeverity: Int] { Dictionary(grouping: findings, by: \.severity).mapValues(\.count) }

    /// Sessions of the window's agent that were active inside the window, largest first, each carrying what the
    /// runs it spawned spent inside the same window. This is the attribution the quota view shows.
    ///
    /// Tokens are a proxy: which tokens count how much against a rate limit is not published by either vendor.
    func sessions(in window: QuotaWindow) -> [QuotaBurnRow] { burn(in: window).rows }

    /// The whole attribution: the rows, the two totals, and which of them the ranking and the shares are in.
    ///
    /// One value rather than a list, because the card and the Overview's verdict sentence both state a share of
    /// it. They used to compute their own: the card divided by whichever total the ranking used, the sentence
    /// always by the token total — so on a machine where every record is priced, the card's first row and the
    /// sentence about that same row stated two different percentages, and the sentence's own doc comment
    /// promised they could not.
    func burn(in window: QuotaWindow) -> QuotaBurn {
        quotaAttribution.value(version: sessionState.version, records: sessions.sessions, window: window)
    }

    var reclaimableBytes: Int64 { DoctorFinding.reclaimableBytes(of: findings) }

    // MARK: Room elsewhere (HANDOFF_PLAN T100)

    /// The room sentence uses the latest quota snapshot and the same agent availability as the quota cards.
    var roomSource: RoomElsewhere.Source {
        RoomElsewhere.Source(quota: quota, installed: Set(agentsForQuota))
    }

    /// Beside a turn of Claude Code or Codex that ended on a limit: the other installed agent's lead window as one
    /// sentence, a reading with its age (`RoomElsewhere`). Nil for any other ending and when only one of the two is
    /// installed. `now` defaults to the clock every quota surface reads, so its "18m ago" and the card's agree.
    func roomElsewhere(after ending: TurnEnding, agent: AgentKind, now: Date? = nil) -> String? {
        RoomElsewhere.sentence(after: ending, agent: agent, source: roomSource, now: now ?? quotaDisplayDate)
    }

    /// The same under a live session's ending, on its Live Runtime card.
    func roomElsewhere(for session: LiveSession) -> String? {
        RoomElsewhere.ending(of: session.state).flatMap { roomElsewhere(after: $0, agent: session.agent) }
    }

    /// The same on the quota card's "Limit reached" line, for the limit events of the window the card shows.
    func roomElsewhere(after events: [LimitEvent], now: Date? = nil) -> String? {
        guard !events.isEmpty else { return nil }
        return RoomElsewhere.sentence(after: events, source: roomSource, now: now ?? quotaDisplayDate)
    }

    /// Enabled servers with a successful bench: the "measured" under the Overview's count of enabled servers.
    ///
    /// The tile counted `benchResults.values.filter(\.ok)`, and `BenchStore` keeps every result it has saved —
    /// for a server since removed from its config, one since disabled, a project-scope server of a worktree that
    /// is gone. The two numbers on one tile described two different sets, so it could read "3 · 11 measured".
    var measuredServerCount: Int {
        CapabilityResolver.currentBenchEvidence(in: inventory, bench: benchResults).values.filter { $0.result.ok }.count
    }
}

/// Every session inside one quota window, with the unit the rows are ranked and shared in.
///
/// The unit is not cosmetic: it decides both which row leads and what each row's percentage is a percentage of.
/// Holding the rule here means the card's rows, its caption and the Overview's verdict sentence read one answer
/// instead of three.
struct QuotaBurn: Sendable {
    /// Every session inside one window, ranked once.
    ///
    /// A static on the value rather than a method on the model, because the Doctor's quota finding needs the
    /// same answer and cannot reach `AppModel`. It built its own — `RunTree.groups(…).sorted { $0.tokens >
    /// $1.tokens }` — so the card said "Ranked by what each cost at public rates" while the finding above it
    /// listed the same window's sessions "largest first" by a raw token sum, and named a different session
    /// first. Two surfaces, one measurement: this is now the only implementation of the ranking.
    ///
    /// Ranked by price at public rates, not by a raw token sum. A raw sum treats a cache read and an output
    /// token as the same thing, and at the published rates they are not: a cache read is a tenth of an input
    /// token and an output token is five times one. A session that re-sent a large cached context a hundred
    /// times therefore outranks one that wrote a lot, on a number that is not what drained the window. Neither
    /// vendor publishes how its quota weights a token, so this is a proxy either way —
    /// `ScreenNote.quotaTokenProxy` says so on the card — and price is the better of the two proxies available.
    ///
    /// Only when every row can be priced. One record on a model with no published price would rank the whole
    /// list on a number missing part of itself, so the raw sum ranks instead and `rankingSentence` says which
    /// it used. The token total is beside the share in both cases.
    nonisolated static func build(sessions: [SessionRecord], in window: QuotaWindow) -> QuotaBurn {
        guard let start = window.windowStart else { return QuotaBurn(rows: [], windowStartKnown: false) }
        // A run opened and quit spent none of the window. Listed, it was a session without a price, which took the
        // ranking off cost, and one without token counters, which made the share "of the recorded subset".
        let inWindow = sessions.filter { $0.agent == window.agent && !$0.isEmptyRun && ($0.endedAt ?? $0.startedAt ?? .distantPast) >= start }
        let rows = RunTree.groups(inWindow).map(QuotaBurnRow.init)
        if rows.allSatisfy({ $0.cost != nil }), rows.compactMap(\.cost).reduce(0, +) > 0 {
            return QuotaBurn(rows: rows.sorted { ($0.cost ?? 0, $0.tokens) > ($1.cost ?? 0, $1.tokens) }, isRankedByCost: true)
        }
        return QuotaBurn(rows: rows.sorted { $0.tokens > $1.tokens })
    }

    /// Largest first, by `basis`.
    var rows: [QuotaBurnRow] = []
    /// True when every record inside the window carries a published price, so price ranks the list.
    var isRankedByCost = false
    /// False when the vendor published no start for this window, which is why there are no rows. Different from
    /// "no session fell inside it": one is a boundary Herdway does not have, the other a measured absence.
    var windowStartKnown = true

    var tokenTotal: Int { rows.reduce(0) { $0 + $1.tokens } }
    var costTotal: Double { rows.compactMap(\.cost).reduce(0, +) }
    var isEmpty: Bool { rows.isEmpty }
    var unrecordedUsage: Int { rows.reduce(0) { $0 + $1.unrecordedUsage } }
    var partialUsage: Int { rows.reduce(0) { $0 + $1.partialUsage } }
    var hasIncompleteUsage: Bool { unrecordedUsage + partialUsage > 0 }
    var tokenTotalText: String {
        Format.tokens(tokenTotal) + (hasIncompleteUsage ? " recorded tokens" : " tokens")
    }
    var usageScopeSentence: String {
        guard hasIncompleteUsage else { return "" }
        return " " + ComparableTotals.missingCounters(none: unrecordedUsage, partial: partialUsage, verb: "had")
            + "; shares describe only the recorded subset."
    }

    // The three counts the card's caption and the Doctor's finding both state about one window. Held here for
    // the same reason as the ranking: they were computed twice, from two different shapes.

    /// Rows rooted by a session that started inside the window.
    var startedInWindow: Int { rows.count { !$0.rootIsSpawnedRun } }
    /// Rows rooted by a spawned run whose own session started before it.
    var carriedOver: Int { rows.count - startedInWindow }
    /// Runs beneath those roots, at any depth. `RunTree` puts every record in one group, so this never double-counts.
    var spawnedRuns: Int { rows.reduce(0) { $0 + $1.childCount } }

    // The three counts as the two surfaces print them. Held here for the same reason as the ranking: the card
    // and the Doctor's finding each carried their own copy, and only the card's guarded the zero — so a window
    // whose sessions spawned nothing read "including the 0 runs they spawned" in the finding and said nothing
    // at all on the card above it. A clause whose count is zero is a clause with nothing to report.

    /// "3 sessions in the window" — the roots, never the runs beneath them.
    var sessionsClause: String { "\(startedInWindow) session\(startedInWindow == 1 ? "" : "s") in the window" }
    /// ", including 7 spawned runs", or "" when the sessions in this window spawned none.
    var spawnedClause: String {
        spawnedRuns > 0 ? ", including \(spawnedRuns) spawned run\(spawnedRuns == 1 ? "" : "s")" : ""
    }
    /// ", plus 1 run of a session that started earlier", or "" when nothing carried over.
    var carriedOverClause: String {
        carriedOver > 0 ? ", plus \(carriedOver) run\(carriedOver == 1 ? "" : "s") of sessions that started earlier" : ""
    }

    /// What a row's percentage is a percentage of, named the way the sentences that print it need it.
    var basis: String { isRankedByCost ? "what the window cost at public rates" : (hasIncompleteUsage ? "the window's recorded tokens" : "the window's tokens") }

    /// One row's share of the window, in `basis`. Zero when there is nothing to divide by.
    func share(_ row: QuotaBurnRow) -> Double {
        if isRankedByCost {
            let total = costTotal
            return total > 0 ? (row.cost ?? 0) / total : 0
        }
        let total = tokenTotal
        return total > 0 ? Double(row.tokens) / Double(total) : 0
    }
    func shareText(_ row: QuotaBurnRow) -> String {
        let denominator = isRankedByCost ? costTotal : Double(tokenTotal)
        return denominator > 0 ? Format.percent(share(row)) : "—"
    }

    /// The sentence above the rows that says which unit they are in.
    var rankingSentence: String {
        if tokenTotal == 0, hasIncompleteUsage {
            return "No recorded tokens in these sessions, so a usage-based ranking is unavailable." + usageScopeSentence
        }
        if hasIncompleteUsage {
            return "Ranked by recorded tokens; incomplete usage prevents a full window share." + usageScopeSentence
        }
        return isRankedByCost
            ? "Ranked by what each cost at public rates — a cache read is a tenth of an input token and an output token five times one."
            : "Ranked by tokens: one of these used a model with no published price."
    }
}

/// One row of the quota attribution: a session plus every run beneath it inside the same window.
struct QuotaBurnRow: Identifiable, Sendable {
    var id: String { session.id }
    let session: SessionRecord
    let childTokens: Int
    /// Runs beneath this one, at any depth. Never counted twice: `RunTree` puts every record in one group.
    let childCount: Int
    /// True when this row is itself a spawned run whose session started before the window — it roots the group
    /// because its parent is not here, not because it has no parent.
    let rootIsSpawnedRun: Bool

    /// What this group cost at public rates, this session and every run beneath it.
    ///
    /// Each record's **own** estimate, summed — the exact parallel of `tokens`, which sums each record's own
    /// `usage.total`. Not `bestCost`: that is `vendorCostUSD ?? costWithChildren` and both halves of it already
    /// carry the whole subtree, so adding it up over root *and* descendants charges every spawned run twice and
    /// a grandchild three times. Not `vendorCostUSD` either, for a second reason: the vendor's figure is for
    /// the whole session, and this group is only what fell inside one quota window.
    ///
    /// Nil when any record in the group used a model Herdway has no published price for — a partial sum would
    /// rank the list on a number that is missing part of itself, and the card says so instead.
    let cost: Double?
    let unrecordedUsage: Int
    let partialUsage: Int

    init(_ g: RunTree.Group) {
        session = g.root
        childTokens = g.descendantTokens
        childCount = g.count
        rootIsSpawnedRun = g.rootIsOrphan
        let records = [g.root] + g.descendants
        unrecordedUsage = records.count { !$0.effectiveUsageAvailability.hasAny }
        partialUsage = records.count { $0.effectiveUsageAvailability.isPartial }
        let costs = records.map(\.costEstimate)
        cost = unrecordedUsage + partialUsage > 0 || costs.contains(where: { $0 == nil })
            ? nil : costs.compactMap { $0 }.reduce(0, +)
    }

    var tokens: Int { session.usage.total + childTokens }
    var tokenText: String {
        if unrecordedUsage == childCount + 1 { return "not recorded" }
        return Format.tokens(tokens) + (unrecordedUsage + partialUsage > 0 ? " recorded tokens" : " tokens")
    }
    var label: String {
        rootIsSpawnedRun ? "spawned run of a session that started earlier · \(session.title)" : session.title
    }
}

// MARK: - What a fix did

extension AppModel {
    /// The newest result for this finding.
    ///
    /// Matched by finding id first, then by the numbers the finding is about. The second clause is what keeps
    /// a result attached to `context.culled`, whose own id is keyed on the list of dropped skills — the very
    /// thing a successful fix changes — so the card would otherwise lose its own result the moment it worked.
    func outcome(for finding: DoctorFinding) -> FixOutcome? {
        if let direct = outcomes.first(where: { $0.findingID == finding.id }) { return direct }
        // Keyed on (kind, key), not the key alone. `context.culled` and `context.heavy` can name the same
        // project — certain on a machine with one Claude project — and matching on the forecast key alone
        // put a live Undo for the budget fix on the startup-context card.
        let keys = Set(finding.metrics.compactMap { m -> String? in
            guard m.kind != .findingOpen, let k = m.forecastKey ?? m.serverID else { return nil }
            return m.kind.rawValue + "|" + k
        })
        guard !keys.isEmpty else { return nil }
        return outcomes.first { outcome in
            guard let record = fixRecords.first(where: { $0.id == outcome.recordID }) else { return false }
            return record.metrics.contains { m in
                guard m.kind != .findingOpen, let k = m.forecastKey ?? m.serverID else { return false }
                return keys.contains(m.kind.rawValue + "|" + k)
            }
        }
    }

    /// Fixes whose finding is no longer reported: the success case, which would otherwise leave nothing on
    /// screen at all because the card it was attached to is gone.
    var resolvedOutcomes: [FixOutcome] {
        outcomes.filter { $0.resolved && !$0.undo.isUndoneState }
    }
}

extension UndoState {
    var isUndoneState: Bool { if case .undone = self { return true } else { return false } }
}

/// The one line the Overview shows instead of a card per agent nobody is using.
///
/// Pure and separate from the view so the wording can be asserted. Nothing is dropped: every agent named here
/// is still in the Agents section, one click away, and the line names it.
enum AgentStripCopy {
    static func line(quiet: [AgentStatus], absent: [AgentStatus]) -> String? {
        var parts: [String] = []
        if !quiet.isEmpty {
            parts.append("Also installed: " + quiet.map(\.kind.shortName).joined(separator: ", ") + " · no indexed sessions")
        }
        if !absent.isEmpty {
            parts.append("Not installed: " + absent.map(\.kind.shortName).joined(separator: ", "))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
