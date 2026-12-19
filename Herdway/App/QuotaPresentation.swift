import Foundation
import QuotaPierKit

/// A quota reading at one instant. Both surfaces use the same rules; rescanning a file does not make
/// the vendor's cached percentage newer, and a passed reset time never implies 100% available.
struct QuotaReading: Identifiable {
    let window: QuotaWindow
    let now: Date
    var id: String { window.id }
    var hasReset: Bool { window.resetsAt.map { $0 <= now } ?? false }
    /// The same age boundary used for notices. A recent cache is still not a live account balance.
    static let freshnessInterval: TimeInterval = 30 * 60
    var isFresh: Bool {
        guard let fetched = window.fetchedAt else { return false }
        let age = now.timeIntervalSince(fetched)
        return age.isFinite && age >= -60 && age <= Self.freshnessInterval
    }
    var verdictKey: String { "\(id)|\(hasReset)|\(isFresh)" }
    var remainingCaption: String {
        remaining == nil ? HerdwayL10n.string("Awaiting update") : isFresh ? HerdwayL10n.string("remaining capacity") : HerdwayL10n.string("left at last reading")
    }
    var remaining: Double? {
        guard !hasReset, window.usedPercent.isFinite, window.usedPercent >= 0 else { return nil }
        return max(0, 100 - window.usedPercent)
    }
    var percentLabel: String {
        guard let remaining else { return "—" }
        if remaining > 0, remaining < 1 { return "<1%" }
        return "\(Int(remaining.rounded(.down)))%"
    }
    var remainingLabel: String {
        guard remaining != nil else { return HerdwayL10n.string("Awaiting update") }
        return isFresh ? HerdwayL10n.format("%@ left", percentLabel) : HerdwayL10n.format("%@ left at last reading", percentLabel)
    }
    var resetLabel: String {
        if window.hasInvalidResetTimestamp == true { return HerdwayL10n.string("Reset time unavailable") }
        guard let reset = window.resetsAt else { return HerdwayL10n.string("Reset time not recorded") }
        let seconds = reset.timeIntervalSince(now)
        guard let duration = Self.duration(abs(seconds)) else { return HerdwayL10n.string("Reset time unavailable") }
        guard seconds > 0 else { return HerdwayL10n.string("Reset passed · awaiting update") }
        return HerdwayL10n.format("Resets in %@", duration)
    }
    var cacheLabel: String {
        guard let fetched = window.fetchedAt else { return HerdwayL10n.string("Cache time not recorded") }
        let age = now.timeIntervalSince(fetched)
        guard let duration = Self.duration(abs(age)) else { return HerdwayL10n.string("Cache time unavailable") }
        if age < -60 { return HerdwayL10n.string("Cache time is in the future") }
        return age < 60 ? HerdwayL10n.string("Cached just now") : HerdwayL10n.format("Cached %@ ago", duration)
    }
    var alert: String? {
        guard remaining != nil else { return nil }
        let status: String
        if window.spendControlReached == true { status = HerdwayL10n.string("Spend control reached") }
        else if window.usedPercent >= 100 { status = HerdwayL10n.string("Limit reached") }
        else if window.severity >= .high { status = HerdwayL10n.string("Limit needs attention") }
        else if window.severity == .medium { status = HerdwayL10n.string("Running low") }
        else { return nil }
        return isFresh ? status : HerdwayL10n.format("Last reported: %@", status)
    }
    /// Keep limit families separate: a Spark window is not the account's general weekly window.
    var scopeDetail: String? {
        if let scope = window.scopeLabel { return HerdwayL10n.format("%@ only", scope) }
        return window.limitName
    }
    var menuLabel: String {
        // Two different states, and only one of them is "expired": a reset that has passed is measured, an
        // unreadable percentage is not. Saying "expired" for the second asserts a reset nobody observed.
        if hasReset { return HerdwayL10n.format("%@ expired", window.agent.compactLabel) }
        if remaining == nil { return HerdwayL10n.format("%@ no reading", window.agent.compactLabel) }
        if !isFresh { return HerdwayL10n.format("%@ %@ cached", window.agent.compactLabel, percentLabel) }
        if window.spendControlReached == true { return HerdwayL10n.format("%@ paused", window.agent.compactLabel) }
        if window.severity >= .high { return "\(window.agent.compactLabel) \(percentLabel) !" }
        return HerdwayL10n.format("%@ %@ left", window.agent.compactLabel, percentLabel)
    }
    var help: String {
        "\(window.agent.displayName) · \(window.label)\n"
            + (scopeDetail.map { "\($0)\n" } ?? "")
            + "\(remainingLabel) · \(resetLabel)\n\(cacheLabel)\n" + HerdwayL10n.format("Source: %@", window.source)
            + (alert.map { "\n\($0)" } ?? "")
    }

    // MARK: The menu-bar title
    //
    // The status item has one line and no tooltip until the pointer stops on it, so the title carries the
    // three things the window is: which limit it is, what is left of it, and how old the reading is. Every
    // part below is a re-spelling of a label defined above; none of them computes a new number.

    /// The window's own name with the vendor's inner separator collapsed, so the title's " · " means one
    /// thing. "7-day · Fable" becomes "7-day Fable".
    var menuWindowLabel: String {
        QuotaPierLocalization.localizeWindowLabel(
            window.label.replacingOccurrences(of: " · ", with: " "),
            language: HerdwayLocalization.current.quotaPierLanguage
        )
    }

    /// The reset clause, or nil. Only a reset still in the future becomes a clause: "reset passed", "not
    /// recorded" and "unavailable" are states the percentage half of the title already reports, and
    /// repeating them there would be the same fact twice.
    var menuResetClause: String? {
        guard !hasReset, window.hasInvalidResetTimestamp != true, let reset = window.resetsAt else { return nil }
        let seconds = reset.timeIntervalSince(now)
        guard seconds > 0, let duration = Self.duration(abs(seconds)) else { return nil }
        return HerdwayL10n.format("resets in %@", duration)
    }

    /// The clock the reading was cached at, while a time of day is unambiguous; older than that it says how
    /// long ago instead. Nil when the vendor recorded no fetch time.
    var menuCacheClause: String? {
        guard let fetched = window.fetchedAt else { return nil }
        let age = now.timeIntervalSince(fetched)
        guard age.isFinite, age >= -60 else { return nil }
        if age >= 0, age < 11 * 3600 { return HerdwayL10n.format("cached %@", Format.clock(fetched)) }
        guard let duration = Self.duration(abs(age)) else { return nil }
        return age < 60 ? HerdwayL10n.string("cached just now") : HerdwayL10n.format("cached %@ ago", duration)
    }

    /// The lead window's full title: which window, what is left, when it resets, when it was read.
    /// An expired or unreadable window says so in words and prints no percentage at all.
    func menuTitle(nameLimit: Int = 18) -> String {
        let head = "\(window.agent.shortName) \(Self.truncate(menuWindowLabel, to: nameLimit))"
        if hasReset { return HerdwayL10n.format("%@ expired · awaiting update", head) }
        if remaining == nil { return HerdwayL10n.format("%@ no reading · awaiting update", head) }
        if !isFresh { return HerdwayL10n.format("%@ %@ left at last reading", head, percentLabel) }
        if window.spendControlReached == true { return HerdwayL10n.format("%@ spend control reached", head) }
        return HerdwayL10n.format("%@ %@ left", head, percentLabel)
    }

    /// The reset for a title with no room for a sentence: whole days beyond a day ("5d"), hours and minutes
    /// inside one ("1h 12m"), minutes inside an hour ("45m"). Nil for the states the percentage half of the
    /// title already reports.
    var menuShortReset: String? {
        guard !hasReset, let reset = window.resetsAt else { return nil }
        let seconds = reset.timeIntervalSince(now)
        guard seconds.isFinite, seconds > 0, seconds / 86400 < Double(Int.max) else { return nil }
        if seconds >= 86400 { return "\(Int(seconds / 86400))d" }
        if seconds >= 3600 {
            let hours = Int(seconds / 3600), minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        return "\(max(1, Int(seconds / 60)))m"
    }

    /// The title beside the ring: what is left and when it comes back, and nothing the ring already shows.
    /// `68% · 5d`. The states with no percentage say what they are in one word; the hover has the sentence.
    var menuCompactTitle: String {
        if hasReset { return HerdwayL10n.string("expired") }
        if remaining == nil { return HerdwayL10n.string("no reading") }
        if !isFresh { return HerdwayL10n.format("%@ cached", percentLabel) }
        if window.spendControlReached == true { return HerdwayL10n.string("paused") }
        guard let reset = menuShortReset else { return percentLabel }
        return "\(percentLabel) · \(reset)"
    }

    static func truncate(_ s: String, to limit: Int) -> String {
        s.count <= limit ? s : String(s.prefix(max(1, limit - 1))) + "…"
    }

    /// Not private: `QuotaTrend` states how long it would take a window to empty at the pace it measured, and
    /// a card that said "resets in 2d 3h" beside "empty in 2.1 d" would be spelling one clock two ways.
    static func duration(_ seconds: TimeInterval) -> String? {
        // Quota timestamps come from agent files. A valid JSON number such as 1e300 still cannot be
        // converted to an integer day count; represent it as unavailable instead of trapping in the UI.
        guard seconds.isFinite, seconds >= 0, seconds / 86400 < Double(Int.max) else { return nil }
        if seconds < 60 { return "<1m" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if seconds < 86400 {
            let hours = Int(seconds / 3600), minutes = Int(seconds.truncatingRemainder(dividingBy: 3600) / 60)
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        let days = Int(seconds / 86400), hours = Int(seconds.truncatingRemainder(dividingBy: 86400) / 3600)
        return hours == 0 ? "\(days)d" : "\(days)d \(hours)h"
    }
}

struct QuotaAgentSummary: Identifiable {
    let agent: AgentKind
    let readings: [QuotaReading]
    var id: AgentKind { agent }
    var primary: QuotaReading? { readings.first }
}

extension QuotaSnapshot {
    /// The one ranking rule, used by every surface that shows a quota window.
    ///
    /// There used to be two. The menu bar sorted per agent inside `summaries(at:)`; the Overview grid and the
    /// verdict sentence used a separate `ordered`, which had no clock, no finiteness guard and no tie-break,
    /// so the two could and did name different windows — an active window whose reset had passed led the
    /// Overview while the menu bar led with the window still in force, and neither surface said why. The rule
    /// is: usable readings precede expired/unreadable ones, recent before older, then marked active; then
    /// the most-spent; then a fixed agent order and the id, so equal keys never swap places between renders.
    static func precedes(_ a: QuotaReading, _ b: QuotaReading) -> Bool {
        let ak = (a.remaining == nil ? 1 : 0, a.isFresh ? 0 : 1, a.window.isActive ? 0 : 1,
                  a.window.usedPercent.isFinite ? -a.window.usedPercent : 0,
                  agentOrder[a.window.agent] ?? 0, a.id)
        let bk = (b.remaining == nil ? 1 : 0, b.isFresh ? 0 : 1, b.window.isActive ? 0 : 1,
                  b.window.usedPercent.isFinite ? -b.window.usedPercent : 0,
                  agentOrder[b.window.agent] ?? 0, b.id)
        return ak < bk
    }

    /// Declaration order of `AgentKind`, precomputed: `firstIndex` inside a comparator is a linear scan per
    /// comparison, and the order itself must not depend on where the comparator is called from.
    static let agentOrder: [AgentKind: Int] =
        Dictionary(uniqueKeysWithValues: AgentKind.allCases.enumerated().map { ($1, $0) })

    /// Every cached window as a reading at one instant, worst-first by the rule above.
    func readings(at now: Date) -> [QuotaReading] {
        windows.map { QuotaReading(window: $0, now: now) }.sorted(by: Self.precedes)
    }

    /// The window every surface leads with.
    func lead(at now: Date) -> QuotaReading? { readings(at: now).first }

    /// The windows in the order the Overview's grid shows them. Replaces the clock-free `ordered`, so the
    /// grid, the menu-bar title and the verdict sentence cannot disagree about which window comes first.
    func orderedWindows(at now: Date) -> [QuotaWindow] { readings(at: now).map(\.window) }

    /// The dropdown's per-agent cards, grouped from the same global order: an agent appears where its own
    /// leading window falls, and each agent's rows keep that order inside the card.
    func summaries(at now: Date) -> [QuotaAgentSummary] {
        var order: [AgentKind] = []
        var byAgent: [AgentKind: [QuotaReading]] = [:]
        for reading in readings(at: now) {
            let agent = reading.window.agent
            if byAgent[agent] == nil { order.append(agent) }
            byAgent[agent, default: []].append(reading)
        }
        return order.map { QuotaAgentSummary(agent: $0, readings: byAgent[$0] ?? []) }
    }
}

/// What stands beside the menu bar icon.
enum MenuBarStyle: String, CaseIterable, Sendable, Identifiable {
    /// `68% · 5d` — what is left of the leading window and when it comes back.
    case compact
    /// `Claude 7-day 68% left · resets in 5d 3h · cached 22:39` — the window's name, the reset and the cache clock.
    case detailed
    var id: String { rawValue }
    var title: String { self == .compact ? HerdwayL10n.string("Compact") : HerdwayL10n.string("Detailed") }
    var example: String { self == .compact ? "68% · 5d" : "Claude 7-day 68% left · resets in 5d 3h · cached 22:39" }
}

/// What the menu-bar status item shows, computed once per reading rather than in the status item's own body.
///
/// The label used to sort the whole snapshot inside `MenuBarQuotaLabel.body`, which runs on every observation
/// the view touches. It is a value here, rebuilt only when the reading changes, so the status item redraws
/// only when its text actually differs.
struct MenuQuota: Equatable, Sendable {
    var title = ""
    var help = "Herdway · quota and agent activity"
    var symbol = "gauge.with.dots.needle.33percent"
    var leadID: String?
    /// What the ring draws: the lead window's remaining share, and the severity that tints it.
    var remaining: Double?
    var severity: FindingSeverity = .info
    var isEmpty: Bool { leadID == nil }

    /// The menu bar is shared with every other app's status item, so the title is bounded in characters —
    /// the only bound Herdway can enforce, since the status item sizes itself to its text. When it does not
    /// fit, clauses are dropped in a fixed order — the second agent, then the cache clock, then the reset —
    /// and the window's name and what is left of it are never dropped.
    static func build(_ snapshot: QuotaSnapshot, at now: Date, style: MenuBarStyle = .detailed, maxCharacters: Int = 64) -> MenuQuota {
        let readings = snapshot.readings(at: now)
        guard let lead = readings.first else { return MenuQuota() }
        var q = MenuQuota()
        q.leadID = lead.id
        q.symbol = Self.symbol(for: lead)
        q.remaining = lead.isFresh ? lead.remaining : nil
        q.severity = lead.isFresh ? lead.window.severity : .info
        // The whole snapshot on hover, in the order the surfaces show it.
        q.help = "Cached quota remaining\n" + readings.map(\.help).joined(separator: "\n\n")
        // Two figures beside the ring, which already shows the share: the sentence is on the hover and in the
        // dropdown. A MacBook's notch leaves every status item together about half the strip, and a title of
        // sixty characters was the one thing on it a person could not shorten.
        if style == .compact {
            q.title = lead.menuCompactTitle
            return q
        }

        // The second chip is the next agent's own leading window, never a second window of the same agent:
        // two rows of one agent's limits in a menu-bar title is a table, not a glance.
        let second = readings.first { $0.window.agent != lead.window.agent }
        let head = lead.menuTitle()
        var clauses: [String] = []
        if let reset = lead.menuResetClause { clauses.append(reset) }
        if let cache = lead.menuCacheClause { clauses.append(cache) }
        var chip = second.map { " · " + $0.menuLabel } ?? ""

        func compose() -> String { ([head] + clauses).joined(separator: " · ") + chip }
        if compose().count > maxCharacters, !chip.isEmpty { chip = "" }
        if compose().count > maxCharacters, clauses.count > 1 { clauses.removeLast() }     // the cache clock
        if compose().count > maxCharacters, !clauses.isEmpty { clauses.removeAll() }        // then the reset
        q.title = compose()
        return q
    }

    /// A gauge in every state, at the needle position the lead window is actually at. The alert variant used
    /// to pick the full gauge, which drew an exhausted limit as a full tank.
    private static func symbol(for lead: QuotaReading) -> String {
        guard let remaining = lead.remaining else { return "gauge.with.dots.needle.33percent" }
        switch remaining {
        case ..<12.5: return "gauge.with.dots.needle.0percent"
        case ..<50: return "gauge.with.dots.needle.33percent"
        case ..<87.5: return "gauge.with.dots.needle.67percent"
        default: return "gauge.with.dots.needle.100percent"
        }
    }
}

// MARK: - Where the window has been

/// One window's kept samples as a card draws them: the run of the window now in force, cut wherever a line
/// between two samples would assert something neither of them says, and the one sentence that may be said
/// about the pace.
///
/// What this never says: a forecast of the vendor's counter, or the vendor's weighting. The pace sentence is
/// arithmetic over the hours it names and it says so.
struct QuotaTrend: Equatable, Sendable {
    /// Samples inside the window now in force, oldest first, before thinning.
    var samples: [QuotaSample] = []
    /// Those samples as the separate lines the chart draws, thinned to what a card can show.
    var segments: [[QuotaSample]] = []
    /// The window's own start and reset, where the vendor published a duration for it.
    var start: Date?
    var reset: Date?
    /// The first sample Herdway ever kept for this window.
    var firstSeen: Date?
    var agent: AgentKind = .claude
    /// Nil unless the run in force holds two samples an hour or more apart.
    var pace: String?
    var caption = ""
    /// The newest rise in this window that came while this Mac's sessions of the agent were idle (T76). Nil
    /// unless the card was given the local activity to test it against.
    var jump: QuotaJump?

    /// Nothing is drawn until two readings exist: a chart of one reading is a dot on an axis and says less
    /// than the percentage above it already does.
    ///
    /// Two *readings*, not two in one run. The rule used to be "some run has two samples", which refused a
    /// window whose readings were three separate bursts a day apart — three real readings at three real
    /// times, which `RunwayChart` draws as the points they are rather than as unjoinable line stubs.
    var isDrawable: Bool { drawnPoints >= 2 }
    var drawnPoints: Int { segments.reduce(0) { $0 + $1.count } }

    /// The span the chart is drawn over: the window's own bounds where the vendor published them, otherwise
    /// the samples' own extent. Nil when there is nothing to draw.
    var domain: ClosedRange<Date>? {
        guard let first = segments.first?.first?.at, let last = segments.last?.last?.at else { return nil }
        let low = min(start ?? first, first)
        let high = max(reset ?? last, last)
        guard low < high else { return nil }
        return low...high
    }

    /// Some vendor counters report more than 100 percent. Keep those readings on the plot instead of
    /// clipping the line at the top while the percentage printed above it says otherwise.
    var chartYMaximum: Double { max(100, segments.flatMap { $0.map(\.usedPercent) }.max() ?? 100) }

    // MARK: The rules

    /// How long a silence has to be before the line breaks, per agent.
    ///
    /// Codex writes a sample on every turn: over this Mac's 2,370 consecutive weekly samples in September the
    /// median gap is 1.0 min and the 99th percentile 35.5 min, and only 17 gaps exceed an hour. Those
    /// seventeen are hours in which Codex was not running, and a line through one would draw a spend that no
    /// sample records — the plan's own caveat, "samples are turns, and a quiet day has none".
    ///
    /// Claude Code refreshes its snapshot only when it renders `/usage` or its status line, so a gap there is
    /// an hour nobody looked rather than an hour nobody spent. Its line joins the readings it has, and the
    /// caption says that is what it is.
    static func quietGap(for agent: AgentKind) -> TimeInterval? { agent == .codex ? 3600 : nil }

    /// How far `resets_at` may move between two samples and still be the same window.
    ///
    /// Codex's own value jitters by a second between consecutive events — 13 s across one whole window on
    /// this Mac — while a real reset moves it forward by days: the four resets in September's weekly samples
    /// moved it 1.7, 2.1, 4.2 and 6.8 days. Five minutes separates the two beyond argument, in either direction.
    static let resetTolerance: TimeInterval = 300

    /// `PRIORITIES-5.md` §5: the pace sentence appears "only when the window has ≥ 2 samples ≥ 1 h apart".
    static let minimumPaceSpan: TimeInterval = 3600

    /// A quota card is at least 300 pt wide (`GridItem(.adaptive(minimum: 300))` on the Overview, 392 pt in
    /// the menu bar), so more than one sample per point of width cannot be seen. Longer runs keep both ends
    /// and the low and high reading in each bucket; uniform index sampling can erase a short usage spike.
    static let maximumDrawnPoints = 300

    /// The samples that belong to the window now in force.
    ///
    /// `windowStart` is `resetsAt - windowSeconds`, so it is nil whenever *either* is nil — and one of them is
    /// nil on this Mac right now: `~/.claude.json` publishes a `session` limit with `percent: 0` and
    /// `resets_at: null`, from which `QuotaReader.limitWindow` derives a five-hour duration and no end. Keeping
    /// every sample there drew one unbroken line across four separate five-hour windows and handed the pace
    /// sentence a 26-hour span for a five-hour limit.
    ///
    /// So a published *length* with no published *end* is read as the rolling window it is: everything within
    /// one window's length of the newest sample. Only a window with neither is kept whole, and the
    /// segmentation below is then the only thing separating one window from the last.
    static func current(_ samples: [QuotaSample], window: QuotaWindow) -> [QuotaSample] {
        let sorted = samples.sorted { $0.at < $1.at }
        if let start = window.windowStart { return sorted.filter { $0.at >= start } }
        guard let length = window.windowSeconds, length > 0, let newest = sorted.last?.at else { return sorted }
        let start = newest.addingTimeInterval(-length)
        return sorted.filter { $0.at >= start }
    }

    /// How far the counter may fall between two samples and still be the same window.
    ///
    /// Measured over this Mac's September rollouts: within one `(limit_id, window_minutes, resets_at)` the
    /// vendor's `used_percent` falls on **138 of 15,536 consecutive pairs**, and never by more than **1.0
    /// point** — rounding, not spending. A reset is the other kind of fall entirely: 64 points to 0. Five
    /// points is above every fall observed and far below any reset.
    static let counterFallTolerance: Double = 5

    /// True when a line drawn between two samples would assert something neither of them says.
    ///
    /// Three ways that happens. The vendor moved its own `resets_at` between them. The agent went quiet for
    /// longer than it ever does mid-run. Or the two samples do not agree on whether this window has a reset
    /// time at all — one carries one and the other does not, which is the shape Claude writes when a window
    /// expires and the next one has not been fetched: joining them draws continuity across a boundary nothing
    /// on disk records. Where neither sample carries a reset time, a fall in the counter is the only evidence
    /// a new window began, and only a fall bigger than the vendor's own rounding counts as one.
    ///
    /// A move of `resets_at` counts in either direction. A reset only ever moves it forward, but two ChatGPT
    /// accounts on the same plan write one window id — `rate_limits` carries nothing that tells them apart,
    /// as `QuotaReader.parseCodexRateLimits` records — and their samples interleave with the reset time
    /// jumping back and forth by days. On this Mac's `codex|codex|10080|plus` samples of 2026-09-10 one
    /// account read 16 % resetting on the 17th and the other 26 % resetting on the 15th, three and a half hours
    /// later. Only a forward move counted as a break, so the pace was averaged across both counters: "Spent 26
    /// points in 4.4 h — at that pace the window would be empty in 12h 27m", a spend neither account made.
    static func breaks(_ a: QuotaSample, _ b: QuotaSample, quietGap: TimeInterval?) -> Bool {
        if let quietGap, b.at.timeIntervalSince(a.at) > quietGap { return true }
        switch (a.resetsAt, b.resetsAt) {
        case (.some(let ra), .some(let rb)): return abs(rb.timeIntervalSince(ra)) > resetTolerance
        case (.none, .none): return b.usedPercent < a.usedPercent - counterFallTolerance
        default: return true
        }
    }

    /// The samples cut into the runs a line may be drawn through.
    static func segments(_ samples: [QuotaSample], quietGap: TimeInterval?) -> [[QuotaSample]] {
        var out: [[QuotaSample]] = []
        for sample in samples.sorted(by: { $0.at < $1.at }) {
            if let last = out.last?.last, !breaks(last, sample, quietGap: quietGap) { out[out.count - 1].append(sample) }
            else { out.append([sample]) }
        }
        return out
    }

    /// The runs, with the one holding `a` immediately followed by `b` cut between the two. Unchanged when no
    /// run has them side by side — for Codex the jump's hour of silence has already broken the line there.
    static func split(_ runs: [[QuotaSample]], between a: QuotaSample, and b: QuotaSample) -> [[QuotaSample]] {
        var out: [[QuotaSample]] = []
        for run in runs {
            if let i = run.indices.dropLast().first(where: { run[$0] == a && run[$0 + 1] == b }) {
                out.append(Array(run[...i]))
                out.append(Array(run[(i + 1)...]))
            } else {
                out.append(run)
            }
        }
        return out
    }

    /// Preserve the shape's extrema while fitting it to the card. The low and high reading in each interior
    /// bucket are emitted in time order, so a brief spike or reset-sized fall cannot disappear between two
    /// uniformly sampled indices. The endpoints stay exact and the result never exceeds the mark budget.
    static func thin(_ segment: [QuotaSample]) -> [QuotaSample] {
        guard segment.count > maximumDrawnPoints else { return segment }
        let interior = segment.count - 2
        let bucketCount = (maximumDrawnPoints - 2) / 2
        var picked = [0]
        for bucket in 0..<bucketCount {
            let start = 1 + bucket * interior / bucketCount
            let end = 1 + (bucket + 1) * interior / bucketCount
            guard start < end else { continue }
            var low = start, high = start
            for index in (start + 1)..<end {
                if segment[index].usedPercent < segment[low].usedPercent { low = index }
                if segment[index].usedPercent > segment[high].usedPercent { high = index }
            }
            picked.append(min(low, high))
            if low != high { picked.append(max(low, high)) }
        }
        picked.append(segment.count - 1)
        return picked.map { segment[$0] }
    }

    // MARK: The pace sentence

    /// The stretch a pace may be averaged over: everything since the vendor last reset this window.
    ///
    /// Not the last drawn run. The line breaks where Codex went quiet for an hour, and those quiet hours are
    /// exactly the ones a pace has to average over — measured over the last run alone, this Mac's weekly
    /// window tonight would report the twenty-five minutes since a 16.6 h gap instead of the 52 points it
    /// spent over the 20.9 h since the window opened. A reset is the other case: the counter started again,
    /// and nothing before it belongs in the same average.
    static func sinceLastReset(_ samples: [QuotaSample]) -> [QuotaSample] {
        let sorted = samples.sorted { $0.at < $1.at }
        guard sorted.count > 1 else { return sorted }
        var start = 0
        for i in 1..<sorted.count where breaks(sorted[i - 1], sorted[i], quietGap: nil) { start = i }
        return Array(sorted[start...])
    }

    /// What the run in force says about the pace, or nil when it says nothing.
    ///
    /// Two samples and the hours between them, and no more than that. It is not a forecast of the vendor's
    /// counter: what the account spends in the next hour is the user's decision, and the sentence's own
    /// "at that pace" is the whole of its claim. The word "will" never appears in it.
    ///
    /// Every duration it prints counts from `now`, the clock the card's own "Resets in" is read on.
    static func pace(in run: [QuotaSample], window: QuotaWindow, now: Date) -> String? {
        guard let first = run.first, let last = run.last else { return nil }
        // A window past its reset is over: the counter started again, and "the window would be empty in 1h 29m"
        // is about a budget that no longer exists. Claude's windows stay on the card after their reset — "Reset at
        // 11:00 AM, waiting for Claude Code's next reading" — for as long as the agent writes nothing, and the
        // popover under each of them went on stating the pace of the window before.
        if let reset = window.resetsAt, reset <= now { return nil }
        let span = last.at.timeIntervalSince(first.at)
        guard span.isFinite, span >= minimumPaceSpan else { return nil }
        let sampled = Format.duration(span)
        let spent = last.usedPercent - first.usedPercent
        guard spent > 0 else { return "No more of this window spent in the \(sampled) sampled." }
        let remaining = max(0, 100 - last.usedPercent)
        guard remaining > 0 else { return "Spent \(points(spent)) in \(sampled); the window is already full." }
        // From `now`, not from the newest sample. The emptiness was measured from the sample and the reset
        // below from `now`, and the two are only the same instant while the sample is fresh. Codex writes one
        // per turn, so an idle evening leaves the newest a day and more behind: with 36 hours since it, the
        // card read "would be empty in 2d. It resets in 1d 19h first." about a window its own arithmetic
        // emptied 12 hours from now, before that reset.
        let fromSample = remaining / (spent / span)
        let age = max(0, now.timeIntervalSince(last.at))
        let untilEmpty = fromSample - age
        guard untilEmpty > 0 else {
            // Two different facts reach this line, and they were printed as one. When the reading is fresh,
            // "at that pace the window would already be empty" is what the arithmetic says. When it is not —
            // and on this Mac it was 1d 3h old — the arithmetic ran past now because *nothing has been
            // written since*, and the sentence then sat two lines under a card reading "41 % remaining
            // capacity" and contradicted it with no explanation. The age is the reason, so the age is what
            // the sentence names.
            // "Old" is `minimumPaceSpan`, the same hour that decides a pace may be stated at all: a reading
            // younger than the span this sentence works over is inside its own resolution, and there
            // "would already be empty" is simply what the arithmetic says.
            guard age >= minimumPaceSpan, age > fromSample, let ageLabel = QuotaReading.duration(age) else {
                return "Spent \(points(spent)) in \(sampled) — at that pace the window would already be empty."
            }
            let reach = QuotaReading.duration(fromSample).map { " within \($0) of that reading" } ?? ""
            return "Spent \(points(spent)) in \(sampled) — at that pace the window would have emptied\(reach). The newest reading is \(ageLabel) old; the figure above is what \(window.agent.displayName) last wrote."
        }
        guard let toEmpty = QuotaReading.duration(untilEmpty) else { return nil }
        var sentence = "Spent \(points(spent)) in \(sampled) — at that pace the window would be empty in \(toEmpty)."
        // The reset is a fact about the window and the emptiness is arithmetic, so when the vendor's own
        // clock gets there first the card says which of the two comes first rather than leaving the reader
        // to subtract two durations printed a line apart.
        if let reset = window.resetsAt {
            let toReset = reset.timeIntervalSince(now)
            if toReset > 0, toReset < untilEmpty, let resetLabel = QuotaReading.duration(toReset) {
                sentence += " It resets in \(resetLabel) first."
            }
        }
        return sentence
    }

    /// Percentage points, in the vendor's own unit. A tenth where a whole number would read as none.
    static func points(_ value: Double) -> String {
        if value < 1 { return String(format: "%.1f points", value) }
        let whole = value.rounded().clampedInt
        return "\(whole) point\(whole == 1 ? "" : "s")"
    }

    /// How many separate runs the chart holds, when that is more than one.
    ///
    /// A card of bursty usage draws several short marks with space between them, and the space is the point:
    /// it is time in which the agent wrote no sample. Without this the reader has to guess whether the gaps
    /// are missing data or missing activity, and "the chart is broken" is the likelier guess.
    static func runsClause(_ runs: Int) -> String {
        runs > 1 ? " Drawn as \(runs) separate runs, with nothing between them to draw." : ""
    }

    /// What the samples are, in the terms of the agent that wrote them.
    static func caption(agent: AgentKind, samples: Int, firstSeen: Date?) -> String {
        switch agent {
        case .codex:
            return "\(Format.count(samples, "sample")), one per turn, from rollouts Codex had already written. "
                + "A period with no turns has no samples, so the line breaks rather than crossing it."
        case .claude:
            let since = firstSeen.map { "the first Herdway saw on \(Format.date($0))" } ?? "kept since Herdway first ran"
            return "\(Format.count(samples, "reading")) of Claude Code’s own cached snapshot, \(since). "
                + "Claude Code keeps one snapshot and overwrites it, so nothing before then exists to draw."
        case .antigravity:
            return "Herdway keeps the latest /usage report. Antigravity supplies model groups without an account identifier for comparing checks over time."
        default:
            let since = firstSeen.map { " since \(Format.date($0))" } ?? ""
            return "\(Format.count(samples, "reading")) Herdway has kept\(since)."
        }
    }
}

extension QuotaHistorySnapshot {
    /// Everything one card draws under one window. With `activity`, also the newest jump this Mac's sessions
    /// cannot account for (`QuotaJump`).
    func trend(for window: QuotaWindow, at now: Date, activity: LocalActivity? = nil) -> QuotaTrend {
        let current = QuotaTrend.current(samples(for: window.id), window: window)
        // A window past its reset is over; a jump inside it is history about a budget that no longer exists. And one
        // with no reset at all — Claude's 5-hour window between periods — has no period of its own to search.
        var jump: QuotaJump?
        if let activity, let reset = window.resetsAt, reset > now {
            jump = QuotaJump.latest(in: current, history: samples(for: window.id), agent: window.agent,
                                    liveReset: reset, activity: activity)
        }
        var runs = QuotaTrend.segments(current, quietGap: QuotaTrend.quietGap(for: window.agent))
        // A line through the jump would draw a steady spend across hours this Mac's agent was idle — the one
        // claim the jump note exists to deny — so the run is cut there and the chart marks the rise instead.
        if let jump { runs = QuotaTrend.split(runs, between: jump.from, and: jump.to) }
        var trend = QuotaTrend()
        trend.jump = jump
        trend.agent = window.agent
        trend.samples = current
        trend.segments = runs.map(QuotaTrend.thin)
        trend.start = window.windowStart
        trend.reset = window.resetsAt
        trend.firstSeen = firstSeen[window.id] ?? since
        // From the un-thinned samples, and across a quiet gap but never across a reset.
        trend.pace = QuotaTrend.pace(in: QuotaTrend.sinceLastReset(current), window: window, now: now)
        trend.caption = QuotaTrend.caption(agent: window.agent, samples: current.count, firstSeen: trend.firstSeen)
            + QuotaTrend.runsClause(trend.segments.count)
        return trend
    }
}

/// A window that has just started again (EXPERIENCE_PLAN §5.7, T80): the first readings of a new period, when the
/// period before it ended with more spent. "Refilled — 97% left" is the one moment of good news the quota cards get,
/// and it is told from the readings alone — a reading that shows the refill, never the reset clock passing — so it
/// cannot announce a refill the agent has not written.
struct QuotaRefill: Equatable, Sendable {
    /// When the new period's first reading was taken.
    var since: Date
    /// What is left now, as every other quota label prints it (`QuotaReading.percentLabel`, rounded down).
    var percentLabel: String

    /// How long the moment lasts after the new period's first reading: the freshness of a reading, so the words are
    /// gone by the time the reading they describe is old. Codex writes a reading every turn, so "while the newest
    /// reading is the first of its period" would last one turn.
    static let lasts: TimeInterval = QuotaReading.freshnessInterval
    /// The period before has to have ended this much further spent. A window at 2 % coming back at 0 % has not been
    /// refilled in any sense a person would notice — the notifier's "the reset that matters is the one after a window
    /// ran low" rule, at a lower bar.
    static let minimumGain: Double = 5

    /// "Refilled — 97% left".
    var sentence: String { "Refilled — \(percentLabel) left" }
}

extension QuotaHistorySnapshot {
    /// The refill now in force for `window`, or nil.
    func refill(for window: QuotaWindow, at now: Date) -> QuotaRefill? {
        guard let reset = window.resetsAt else { return nil }
        let all = samples(for: window.id).sorted { $0.at < $1.at }
        func inPeriod(_ s: QuotaSample) -> Bool {
            s.resetsAt.map { abs($0.timeIntervalSince(reset)) <= QuotaTrend.resetTolerance } ?? false
        }
        // The period's first reading is its earliest anywhere in the store, not the start of the last run: two ChatGPT
        // accounts interleave under one window id, and a late reading of the account seen days ago would otherwise
        // start the moment again.
        guard let start = all.firstIndex(where: inPeriod) else { return nil }
        let first = all[start]
        // The period before is the last reading with a reset of its own — never Claude's in-between 5-hour reading
        // (`percent: 0, resets_at: null`), which 4 of this Mac's 23 period changes passed through. The first reading
        // Herdway ever kept is not a refill.
        guard let previous = all[..<start].last(where: { $0.resetsAt != nil }), let before = previous.resetsAt else { return nil }
        // A new period, not another account: the old period's reset had passed by the new period's first reading.
        // Switching between two accounts moves `resets_at` forward as well, with the old one still days ahead — 10
        // such moves with a five-point fall in this Mac's history, against 42 genuine resets.
        guard reset.timeIntervalSince(before) > QuotaTrend.resetTolerance,
              before <= first.at.addingTimeInterval(QuotaTrend.resetTolerance) else { return nil }
        // News only while it is news: the old reset passed less than a window's length before the new reading, so a
        // window that has sat full for weeks is not announced as refilled the next time it is read.
        if let length = window.windowSeconds, first.at.timeIntervalSince(before) > length { return nil }
        let age = now.timeIntervalSince(first.at)
        guard age >= -60, age < QuotaRefill.lasts else { return nil }
        guard previous.usedPercent - window.usedPercent >= QuotaRefill.minimumGain else { return nil }
        return QuotaRefill(since: first.at, percentLabel: QuotaReading(window: window, now: now).percentLabel)
    }

    /// The refill a card may show in place of its pace line: only beside a current reading the runway calls calm. It
    /// never stands in for "Running low" — a new period spent fast is still spent.
    func shownRefill(for reading: QuotaReading, runway: QuotaRunway) -> QuotaRefill? {
        switch runway.state {
        case .even, .slower, .noPace: refill(for: reading.window, at: reading.now)
        case .noReading, .resetPassed, .old, .nearlyOut, .low, .faster: nil
        }
    }
}

extension QuotaWindow {
    /// "Credits balance 490.07" — the vendor writes the balance as a decimal string ("490.0697390000"), and the
    /// card printed it verbatim. Two decimals when it parses; the vendor's own text when it does not, because
    /// a balance Herdway could not read is still a balance. Nothing when there is none, or it is unlimited.
    var creditsText: String? {
        guard let raw = creditsBalance, creditsUnlimited != true else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let value = Double(trimmed) {
            guard value != 0 else { return nil }
            return "Credits balance " + value.formatted(.number.precision(.fractionLength(0...2)))
        }
        return trimmed.isEmpty || trimmed == "0" ? nil : "Credits balance \(trimmed)"
    }
}

/// The same next step on both quota surfaces. An unsupported agent cannot produce a reading by rescanning,
/// and an agent that has not finished scanning must not be declared absent.
struct QuotaEmptyCopy {
    enum Action: Equatable {
        case inventory, agents

        var title: String {
            switch self {
            case .inventory: "Explore Inventory"
            case .agents: "View agents"
            }
        }
    }

    let title: String
    let detail: String?
    let action: Action?
    var usageAgents: [AgentKind] = []

    /// `expiredWindows` counts the windows the agents cached whose reset time has passed. They are cached — the
    /// note under the card names every one of them — so the card may not say nothing is: a Codex user back after
    /// a week read "No quota cached yet" directly above "2 cached windows have already reset".
    static func make(installed: [AgentKind], isScanning: Bool, expiredWindows: Int = 0, hasAntigravityCLI: Bool = false) -> QuotaEmptyCopy {
        if isScanning {
            return QuotaEmptyCopy(title: ScanCopy.scanning(.quota), detail: nil, action: nil)
        }
        let supported = Set(installed.filter(\.cachesQuotaLocally))
        if expiredWindows > 0 {
            return QuotaEmptyCopy(title: expiredWindows == 1 ? "The cached window has reset" : "Every cached window has reset",
                                  detail: "Your agent writes a new reading the next time it runs; until then there is no current percentage to show. Check your account’s current limits on its usage page; opening the page does not refresh that cache.",
                                  action: nil, usageAgents: AgentKind.allCases.filter(supported.contains))
        }
        if !supported.isEmpty {
            return QuotaEmptyCopy(title: "No quota cached yet",
                                  detail: "Check your account’s current limits on its usage page. Herdway updates when your agent writes a local reading; opening the page does not refresh that cache.",
                                  action: nil, usageAgents: AgentKind.allCases.filter(supported.contains))
        }
        if installed.contains(.antigravity) {
            return QuotaEmptyCopy(title: "No Antigravity quota reading yet",
                                  detail: hasAntigravityCLI ? "Choose Check usage in Herdway’s menu bar to ask agy for your account limits."
                                      : "Open Antigravity Settings → Usage to see your account limits.",
                                  action: nil)
        }
        if !installed.isEmpty {
            let agents = Format.list(AgentKind.allCases.filter { installed.contains($0) }.map(\.displayName))
            return QuotaEmptyCopy(title: "Quota unavailable for \(agents)",
                                  detail: "Herdway currently reads local quota from Claude Code and Codex. You can still inspect your agents’ local setup in Inventory.",
                                  action: .inventory)
        }
        return QuotaEmptyCopy(title: "No local quota source yet",
                              detail: "Herdway reads quota from local Claude Code and Codex records after those agents run on this Mac. The Agents view shows what Herdway found.",
                              action: .agents)
    }
}

@MainActor
extension AppModel {
    /// Local cache guidance follows agents used on this Mac. A standalone agy installation also
    /// offers an explicit account check, before its first indexed session.
    var agentsForQuota: [AgentKind] {
        inventory.agents.filter { $0.homeExists || ($0.kind == .antigravity && $0.isInstalled) }.map(\.kind)
    }

    var emptyQuotaCopy: QuotaEmptyCopy {
        QuotaEmptyCopy.make(installed: agentsForQuota,
                            isScanning: state(.quota, hasValue: false) == .scanning
                                || state(.inventory, hasValue: !inventory.agents.isEmpty) == .scanning,
                            expiredWindows: quota.expiredWindows.count,
                            hasAntigravityCLI: AntigravityQuota.executable(for: inventory.agentStatus(.antigravity)) != nil)
    }
}

// MARK: - The runway

/// Where one window stands against an even pace, and how old that reading is — one sentence every quota
/// surface prints the same way (EXPERIENCE_PLAN T71).
///
/// **Even pace** is the share of the window's time still to run: a window used evenly across its whole length,
/// nights included, would have that share of its capacity left now. A window with less left than that is being
/// used faster than it can sustain. Nothing here is a forecast. The comparison uses the reading, the vendor's
/// own window length and its reset time, and never states when a window would run out: in the one public
/// backtest found, such run-out times were right about half the time (X7). The older "at that pace" sentence
/// (`QuotaTrend.pace`) stays behind each card's ⓘ.
struct QuotaRunway: Equatable, Sendable {
    enum State: Equatable, Sendable {
        /// The window is cached but its percentage could not be read.
        case noReading
        /// The vendor's reset time has passed since the reading, so its percentage describes a finished period.
        case resetPassed
        /// Older than `QuotaReading.freshnessInterval`: the last value, with its time, and no pace.
        case old
        /// ≥ 95 % spent, or the vendor says the limit needs attention.
        case nearlyOut
        /// ≥ 80 % spent, or the vendor warns.
        case low
        /// Below the even-pace line by `pointsOverThreshold` points or more.
        case faster(points: Int)
        /// Within `pointsOverThreshold` points of the line.
        case even
        /// Above the line by `pointsOverThreshold` points or more.
        case slower
        /// Fresh, but the vendor published no window length, so there is no line to compare with.
        case noPace
    }

    enum Tone: Equatable, Sendable { case neutral, calm, caution, critical }

    /// Closer than this to the line is "about even": the vendor's counter moves in whole points, and a
    /// window a point or two either side of the line is not using itself faster or slower in any useful sense.
    static let pointsOverThreshold: Double = 5

    let state: State
    /// Percent of the window left at the reading, when there is a current one.
    let remaining: Double?
    /// Percent an even pace would have left at the moment of the reading; nil when the window's length or reset is
    /// unknown. At the reading, not now: a fresh reading can be 30 minutes old, and on a five-hour window half an
    /// hour moves the line ten points — twice the "about even" margin — always in the reading's favour.
    let evenPace: Double?
    /// The sentence, as the card and the menu print it, and as VoiceOver reads it.
    let sentence: String
    /// "resets 4:10 PM" / "resets Fri 9 AM"; nil when the vendor published no reset or it has passed.
    let resetClause: String?
    /// "read just now" / "read 12m ago" for a fresh reading; "as of 9:14 PM" for an old one.
    let ageClause: String?

    var tone: Tone {
        switch state {
        case .noReading, .resetPassed, .old, .noPace: .neutral
        case .nearlyOut: .critical
        case .low, .faster: .caution
        case .even, .slower: .calm
        }
    }

    /// True for a reading that is not current. Surfaces fade it rather than colour it.
    var isOld: Bool { state == .old || state == .resetPassed }

    /// The line a card prints under its big percentage, which already says what is left: the pace, or the
    /// state in words. Nil where the percentage and its "as of" are the whole story.
    var paceLine: String? {
        switch state {
        case .faster, .even, .slower, .resetPassed, .noReading: sentence
        case .nearlyOut: remaining.map { $0 <= 0 } == true ? "Used up" : sentence.hasPrefix("Spend control") ? "Spend control reached" : "Nearly used up"
        case .low: "Running low"
        case .old, .noPace: nil
        }
    }

    /// The share of the window's time still to run (0…1), when the vendor published both its length and its
    /// reset and the reset is still ahead. The same arithmetic the pace ring used; moved here with the ring.
    nonisolated static func timeLeft(resetsAt: Date?, windowSeconds: TimeInterval?, now: Date) -> Double? {
        guard let reset = resetsAt, let length = windowSeconds, length > 0, reset > now else { return nil }
        let left = reset.timeIntervalSince(now) / length
        guard left.isFinite else { return nil }
        return min(1, max(0, left))
    }

    init(_ reading: QuotaReading, calendar: Calendar = .current) {
        let window = reading.window, now = reading.now
        remaining = reading.remaining
        let readAt = window.fetchedAt.map { min($0, now) } ?? now
        evenPace = Self.timeLeft(resetsAt: window.resetsAt, windowSeconds: window.windowSeconds, now: readAt).map { $0 * 100 }
        resetClause = reading.hasReset ? nil : window.resetsAt.flatMap { Self.clock($0, now: now, calendar: calendar) }.map { "resets \($0)" }
        let asOf = window.fetchedAt.flatMap { Self.clock($0, now: now, calendar: calendar) }.map { "as of \($0)" }

        if reading.hasReset {
            state = .resetPassed
            ageClause = asOf
            let when = window.resetsAt.flatMap { Self.clock($0, now: now, calendar: calendar) }.map { "Reset at \($0)" } ?? "Reset passed"
            sentence = "\(when) — waiting for \(window.agent.displayName)'s next reading"
            return
        }
        guard let remaining = reading.remaining else {
            state = .noReading
            ageClause = asOf
            sentence = "No current reading — waiting for \(window.agent.displayName) to write one"
            return
        }
        let left = "\(reading.percentLabel) left"
        guard reading.isFresh else {
            state = .old
            ageClause = asOf
            sentence = [left + (asOf.map { " \($0)" } ?? " at the last reading"), resetClause].compactMap { $0 }.joined(separator: " · ")
            return
        }
        ageClause = Self.age(window.fetchedAt, now: now)
        // The vendor's word raises the state, and the percentage raises it too: a "warning" at 97 % spent is
        // nearly out, not merely running low.
        if window.spendControlReached == true || window.severity >= .high || window.usedPercent >= 95 {
            state = .nearlyOut
            sentence = [window.spendControlReached == true ? "Spend control reached" : left, resetClause].compactMap { $0 }.joined(separator: " · ")
            return
        }
        if window.severity == .medium || window.usedPercent >= 80 {
            state = .low
            sentence = [left, resetClause].compactMap { $0 }.joined(separator: " · ")
            return
        }
        guard let even = evenPace else {
            state = .noPace
            sentence = [left, resetClause].compactMap { $0 }.joined(separator: " · ")
            return
        }
        let over = even - remaining
        if over >= Self.pointsOverThreshold {
            let points = Int(over.rounded())
            state = .faster(points: points)
            sentence = "Faster than an even pace — \(points) points over"
        } else if over <= -Self.pointsOverThreshold {
            state = .slower
            sentence = "Slower than an even pace — room to spare"
        } else {
            state = .even
            sentence = "About an even pace"
        }
    }

    /// A time of day on the same calendar day, a weekday and time for one to six calendar days away, a date
    /// beyond that. "resets 3 PM" twenty hours from now would read as this afternoon, and "resets Mon 9 AM" six and
    /// a half days from a Monday evening as this morning, so the choice is by calendar days, never by hours. Never
    /// a duration from now: "resets 4:10 PM" is the vendor's clock, not Herdway's arithmetic.
    static func clock(_ date: Date, now: Date, calendar: Calendar = .current) -> String? {
        let seconds = date.timeIntervalSince(now)
        guard seconds.isFinite, abs(seconds) < 400 * 86_400 else { return nil }
        let days = abs(calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 99)
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        let minute = calendar.component(.minute, from: date)
        let time = minute == 0 ? "h a" : "h:mm a"
        if days == 0 { f.dateFormat = time }
        else if days <= 6 { f.dateFormat = "EEE " + time }
        else { f.dateFormat = "MMM d, " + time }
        return f.string(from: date)
    }

    /// "read just now", "read 12m ago", "read 1h 5m ago" — how old a fresh reading is.
    static func age(_ fetched: Date?, now: Date) -> String? {
        guard let fetched else { return nil }
        let age = now.timeIntervalSince(fetched)
        guard age.isFinite, age >= -60 else { return nil }
        if age < 60 { return "read just now" }
        return QuotaReading.duration(age).map { "read \($0) ago" }
    }

    // MARK: One line for several windows

    /// How urgent a state is, for choosing which window a one-line status names. Only fresh readings rank.
    private var urgency: Double? {
        switch state {
        case .nearlyOut: 3_000 - (remaining ?? 0)
        case .low: 2_000 - (remaining ?? 0)
        case .faster(let points): 1_000 + Double(points)
        case .even, .slower, .noPace: 0
        case .noReading, .resetPassed, .old: nil
        }
    }

    /// The header's status: the most urgent fresh window — "Claude 7-day: faster than an even pace",
    /// "Codex weekly: 4% left" — or "On pace" when every fresh window with a pace is at or under the line.
    /// Nil when no reading is fresh: a status built from an old reading would be a claim about now.
    static func headline(_ readings: [QuotaReading]) -> String? {
        let ranked = readings.compactMap { r -> (QuotaReading, QuotaRunway, Double)? in
            let runway = QuotaRunway(r)
            return runway.urgency.map { (r, runway, $0) }
        }.sorted { $0.2 > $1.2 }
        guard let (lead, runway, urgency) = ranked.first else { return nil }
        let name = "\(lead.window.agent.shortName) \(lead.menuWindowLabel)"
        if urgency > 0 {
            switch runway.state {
            case .faster: return "\(name): faster than an even pace"
            // What makes it urgent is the stop, not the percentage: "Codex Weekly: 88% left" led the header for a
            // window whose spend control had paused the agent, beside a card and a menu that said so.
            case .nearlyOut where lead.window.spendControlReached == true: return "\(name): spend control reached"
            default: return "\(name): \(lead.percentLabel) left"
            }
        }
        // "On pace" only when something was compared: a window with no published length has no line.
        return ranked.contains { [.even, .slower].contains($0.1.state) } ? "On pace" : nil
    }
}
