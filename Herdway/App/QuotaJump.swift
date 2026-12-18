import Foundation

// "Not from this Mac" (EXPERIENCE_PLAN T76): when a quota window rises between two readings while this Mac's
// sessions of that agent were not running, the card says so — where the use did *not* come from, never what
// caused it. The most frequent and angriest quota complaint is a jump nobody can explain (plan X1, X2), and a
// tool that reads the local sessions is the one thing that can rule this Mac out.
//
// Everything here only ever claims an absence, so every rule leans the same way: when in doubt, say nothing.

/// When this Mac's indexed sessions of each agent were running — enough to answer the one question a quota
/// card asks of them: did any of them make a request between two readings?
///
/// Spans, not requests. The index keeps a session's first and last timestamps rather than each request's, and a
/// session's span contains every request it made, so "no span overlaps" proves "no request" while an overlapping
/// span may have sat idle. That is the right way round for a rule that only claims absences: it can miss a quiet
/// evening, it cannot invent one.
struct LocalActivity: Sendable, Equatable {
    struct Span: Sendable, Equatable {
        var start: Date
        var end: Date
    }

    /// Per agent, sorted by start and merged where they touch, so the ends are sorted too.
    private(set) var spans: [AgentKind: [Span]] = [:]
    /// When the pass that built the index began walking the agents' folders (`SessionIndex.scanStartedAt`).
    /// A transcript written after it may not be indexed yet, so no absence is claimed past it: the quota poll
    /// runs every two minutes and the index only on a scan, and without this a session started after the last
    /// scan would read as "no requests".
    private(set) var listedAt: Date?
    /// Agents whose index could not read everything it listed — or list everything that was there — and so
    /// cannot vouch for an absence. Zero such agents on this Mac on 2026-10-02 (errors 0, no incomplete read).
    private(set) var unreliable: Set<AgentKind> = []
    /// Agents the index looked for at all. One it never covered has no evidence either way.
    private(set) var covered: Set<AgentKind> = []
    /// How far back the index can vouch for an absence, per agent: the history window it was asked for, or the
    /// agent's own retention where that is shorter. Before this, a missing span is a deleted transcript or one the
    /// window left out, not an idle hour — a Claude Code that deletes after two days left Monday's working day with no
    /// span, and a Monday-to-Monday rise read "while this Mac's Claude Code was idle" (review, 2026-10-02).
    private(set) var evidenceFloor: [AgentKind: Date] = [:]

    init() {}

    /// - Parameter removed: sessions Herdway moved to the Trash itself. Their transcripts are gone from the index but
    ///   not from the hours they covered (`FixRecord.removedSessions`).
    init(index: SessionIndex, removed: [RemovedSessionSpan] = []) {
        listedAt = index.scanStartedAt
        covered = Set(index.coverage.keys)
        unreliable = Set(index.coverage.filter { _, c in
            c.storeUnreadable || c.errors > 0 || c.sourceListingIncomplete == true || c.sourceReadIncomplete == true
                || c.storeWindowMismatch == true
        }.keys)
        if let listed = index.scanStartedAt {
            for (agent, c) in index.coverage {
                let days = min(index.requestedHistoryDays, c.retentionDays ?? Int.max)
                evidenceFloor[agent] = listed.addingTimeInterval(-Double(max(1, days)) * 86_400)
            }
        }
        var raw: [AgentKind: [Span]] = [:]
        for gone in removed {
            let start = gone.start ?? .distantPast, end = gone.end ?? .distantFuture
            raw[gone.agent, default: []].append(Span(start: min(start, end), end: end))
        }
        for record in index.sessions {
            // A record read from its tail cannot vouch for where it began: the rollouts Codex wrote over 60 MB are
            // read from their last 32 MB. Its span is taken to reach back indefinitely — those end more than 14
            // days ago on this Mac (1,642 of them), so they quiet nothing a 7-day window can ask about, and a
            // recent one silences the note for as long as it is in the window, which is the safe direction.
            let start = record.transcriptFullyParsed ? (record.startedAt ?? .distantPast) : .distantPast
            // No end is a session that may still be running.
            let end = record.endedAt ?? .distantFuture
            raw[record.agent, default: []].append(Span(start: min(start, end), end: end))
        }
        for (agent, list) in raw {
            var merged: [Span] = []
            for span in list.sorted(by: { $0.start < $1.start }) {
                if let last = merged.last, span.start <= last.end {
                    merged[merged.count - 1].end = max(last.end, span.end)
                } else {
                    merged.append(span)
                }
            }
            spans[agent] = merged
        }
    }

    /// Fixtures build one directly.
    init(spans: [AgentKind: [Span]], listedAt: Date?, unreliable: Set<AgentKind> = [], covered: Set<AgentKind>? = nil,
         evidenceFloor: [AgentKind: Date] = [:]) {
        self.listedAt = listedAt
        self.unreliable = unreliable
        self.covered = covered ?? Set(spans.keys)
        self.evidenceFloor = evidenceFloor
        for (agent, list) in spans {
            var merged: [Span] = []
            for span in list.sorted(by: { $0.start < $1.start }) {
                if let last = merged.last, span.start <= last.end { merged[merged.count - 1].end = max(last.end, span.end) }
                else { merged.append(span) }
            }
            self.spans[agent] = merged
        }
    }

    /// True only when the index can say that no session of `agent` on this Mac was running at any moment
    /// strictly between `from` and `to`.
    func isQuiet(_ agent: AgentKind, from: Date, to: Date) -> Bool {
        guard to > from, let listedAt, listedAt >= to,
              covered.contains(agent), !unreliable.contains(agent) else { return false }
        if let floor = evidenceFloor[agent], from < floor { return false }
        let list = spans[agent] ?? []
        // The first span that ends after `from`; merged spans are disjoint, so their ends are sorted.
        var low = 0, high = list.count
        while low < high {
            let mid = (low + high) / 2
            if list[mid].end <= from { low = mid + 1 } else { high = mid }
        }
        guard low < list.count else { return true }
        return list[low].start >= to
    }

    /// Whether an indexed session of `agent` was running within `within` of `date`.
    ///
    /// Each reading of a window was taken while that agent ran on this Mac — Codex writes one from a turn, Claude Code
    /// from a usage fetch while it is open — so a reading with no session anywhere near it is a session the index
    /// lost (a transcript deleted by hand, a folder Herdway was not shown). Herdway then cannot vouch for the hours
    /// around it either.
    func hasSpan(_ agent: AgentKind, near date: Date, within: TimeInterval) -> Bool {
        let list = spans[agent] ?? []
        let from = date.addingTimeInterval(-within), to = date.addingTimeInterval(within)
        var low = 0, high = list.count
        while low < high {
            let mid = (low + high) / 2
            if list[mid].end < from { low = mid + 1 } else { high = mid }
        }
        return low < list.count && list[low].start <= to
    }
}

/// A rise in one window between two readings while this Mac's sessions of that agent were idle.
struct QuotaJump: Equatable, Sendable {
    var agent: AgentKind
    /// The last reading before the rise and the first after it.
    var from: QuotaSample
    var to: QuotaSample
    /// For Codex, the highest reading of the out-of-order burst that ended at `from`, when it was above `from`'s own.
    /// Kept beside `from` rather than written into it: `from` is a real reading, and the ⓘ and the chart's connector
    /// state its time and percentage together.
    var burstHigh: Double? = nil

    /// Where the rise is measured from: the window stood at least at the burst's highest reading.
    var base: Double { burstHigh ?? from.usedPercent }
    var rise: Double { to.usedPercent - base }
    /// Whole points, as every other quota sentence counts them: the two readings each rounded as the card and the ⓘ
    /// round them (`QuotaWindow.wholeSpent`), then subtracted. The rise rounded on its own read "Up 5 points" beside an
    /// ⓘ that went from 15% to 21% used, for readings of 14.9 and 20.1.
    var points: Int {
        let whole = { (used: Double) in QuotaWindow.wholeSpent(min(1_000, max(0, used))) }
        return max(1, whole(to.usedPercent) - whole(base))
    }

    // MARK: The rule

    /// A rise smaller than this is not called a jump. Five points is the runway's own "about even" margin
    /// (`QuotaRunway.pointsOverThreshold`): the vendor's counter moves in whole points, and a rise inside that
    /// margin is not one a person would ask about.
    static let minimumRise: Double = 5

    /// How far apart two readings have to be before Herdway compares them.
    ///
    /// Codex writes a reading from every turn's response, and with several sessions running those readings
    /// arrive out of order: a long response carries the snapshot from when it started. On this Mac's
    /// `codex|codex|300|plus` samples of 2026-09-12 02:09 the counter read 15, 20, 14, 28 within one minute,
    /// with no turn between any two of them — twelve "jumps" with no local request in between, every one of
    /// them false. Codex is not running at all across an hour without a reading (`QuotaTrend.quietGap`), so
    /// only a gap that long is compared. Claude Code writes its snapshot from a usage fetch rather than from a
    /// turn — `IAo` in Claude Code 2.1.287 stores the `/usage` endpoint's answer, at most once a minute (`m5e`
    /// = 60,000 ms) — so its readings are compared whenever they are a minute or more apart.
    static func minimumGap(for agent: AgentKind) -> TimeInterval? {
        switch agent {
        case .codex: QuotaTrend.quietGap(for: .codex)
        case .claude: 60
        default: nil
        }
    }

    /// Activity allowed just before the second reading.
    ///
    /// A Codex reading is written by a turn on this Mac, so the turn that took it is local by construction —
    /// the plan's "the turn that produced the second reading is excluded" — and a session that began a few
    /// minutes before it is that turn. Ten minutes covers one response; anything earlier still counts. A Claude
    /// reading is a usage fetch, not a request, so nothing before it is excused.
    static func turnAllowance(for agent: AgentKind) -> TimeInterval {
        agent == .codex ? 600 : 0
    }

    /// Activity allowed just after the first reading. For Codex the readings are the requests — every request writes
    /// one, and the walk keeps them all — so a session's events after its last reading (the turn's final message, a
    /// `task_complete`) are not a request. On 2026-09-29 a rise from 08:15 to 11:35 was refused only because the
    /// session that wrote 08:15 wrote its last event 19 s later. Claude Code's readings are fetches, and a request
    /// can follow one at once, so nothing after a Claude reading is excused.
    static func trailingAllowance(for agent: AgentKind) -> TimeInterval {
        agent == .codex ? 300 : 0
    }

    /// How near a reading an indexed session has to be for the index to vouch for the hours around it
    /// (`LocalActivity.hasSpan`).
    static let readingEvidence: TimeInterval = 30 * 60

    /// How many in-run steps it takes before the window's own usual step is trusted over `minimumRise`.
    static let usualStepSamples = 20

    /// The 90th percentile of the window's rises between consecutive readings of one run, or nil with too few.
    ///
    /// The plan asks for a rise "above the agent's usual per-turn step": one Codex turn can move a 5-hour window
    /// several points by itself, and the turn that took the second reading is excused above. Measured on this
    /// Mac on 2026-10-02: 1 point for every weekly window, 3 for the 5-hour one (797 steps) — both under
    /// `minimumRise`, so the five points decide in practice, and this only lifts the bar for a window whose
    /// single turns are bigger. Only Codex's readings are turns; Claude's step is a usage fetch's and says
    /// nothing about a request.
    static func usualStep(_ samples: [QuotaSample], quietGap: TimeInterval?) -> Double? {
        let sorted = samples.sorted { $0.at < $1.at }
        var steps: [Double] = []
        for (a, b) in zip(sorted, sorted.dropFirst()) where !QuotaTrend.breaks(a, b, quietGap: quietGap) {
            let step = b.usedPercent - a.usedPercent
            if step > 0 { steps.append(step) }
        }
        guard steps.count >= usualStepSamples else { return nil }
        steps.sort()
        return steps[min(steps.count - 1, Int(Double(steps.count) * 0.9))]
    }

    /// How far back a burst of Codex readings is looked at for the window's level before a gap.
    static let burstSpan: TimeInterval = 600

    /// The newest jump inside the window now in force, or nil.
    ///
    /// - Parameters:
    ///   - current: the window's samples in force (`QuotaTrend.current`).
    ///   - history: every sample kept for the window, for the usual step.
    ///   - liveReset: the reset time of the window now in force. Only its own period is searched: Claude's 5-hour window
    ///     publishes no reset between periods, and the rolling `current` then reaches into the period that ended.
    static func latest(in current: [QuotaSample], history: [QuotaSample], agent: AgentKind, liveReset: Date?,
                       activity: LocalActivity) -> QuotaJump? {
        guard let gap = minimumGap(for: agent), let liveReset else { return nil }
        // The window's own step is a sort over up to 2,400 samples, and a card asks for its trend on every render:
        // worked out only once a pair has passed the cheap tests, and at most once.
        var step: Double??
        func threshold() -> Double {
            guard agent == .codex else { return minimumRise }
            if step == nil { step = .some(usualStep(history, quietGap: QuotaTrend.quietGap(for: agent))) }
            return max(minimumRise, (step ?? nil) ?? 0)
        }
        func inForce(_ s: QuotaSample) -> Bool {
            s.resetsAt.map { abs($0.timeIntervalSince(liveReset)) <= QuotaTrend.resetTolerance } ?? false
        }
        let sorted = current.filter(inForce).sorted { $0.at < $1.at }
        for (a, b) in zip(sorted, sorted.dropFirst()).reversed() {
            // One window period: the reset did not move and the counter did not start again. Claude's own
            // `resets_at` wanders by a minute between readings of one window (12:09 / 12:10 on 2026-09-28); the
            // five-minute tolerance `breaks` applies absorbs it.
            guard !QuotaTrend.breaks(a, b, quietGap: nil) else { continue }
            guard b.usedPercent - a.usedPercent >= minimumRise, b.at.timeIntervalSince(a.at) >= gap else { continue }
            // Codex sessions running in parallel write their readings out of order: 15, 28, 14 inside a minute.
            // The window stood at the highest of the burst before the gap, not at its last reading — measured from
            // the 14, "+16 while idle" was at most 2 (review, 2026-10-04).
            var burstHigh: Double?
            if agent == .codex {
                let burst = sorted.lazy.filter { $0.at <= a.at && a.at.timeIntervalSince($0.at) <= burstSpan && !QuotaTrend.breaks($0, a, quietGap: nil) }
                if let high = burst.map(\.usedPercent).max(), high > a.usedPercent { burstHigh = high }
            }
            let base = burstHigh ?? a.usedPercent
            guard b.usedPercent - base >= minimumRise, b.usedPercent - base >= threshold() else { continue }
            let quietFrom = a.at.addingTimeInterval(trailingAllowance(for: agent))
            let quietUntil = b.at.addingTimeInterval(-turnAllowance(for: agent))
            guard quietUntil > quietFrom, activity.isQuiet(agent, from: quietFrom, to: quietUntil) else { continue }
            // The reading after the excused turn still has to be one the index could have seen.
            guard let listed = activity.listedAt, listed >= b.at else { continue }
            // And both readings have to sit beside a session the index holds: each was taken while the agent ran.
            guard activity.hasSpan(agent, near: a.at, within: readingEvidence),
                  activity.hasSpan(agent, near: b.at, within: readingEvidence) else { continue }
            return QuotaJump(agent: agent, from: a, to: b, burstHigh: burstHigh)
        }
        return nil
    }

    // MARK: Words

    /// "+35 points while this Mac's Claude Code was idle (9:14 PM – 7:02 AM)" — the card's one line.
    ///
    /// "Idle" is exactly what was tested: no indexed session of the agent was running. It never says where the
    /// points came from. A Codex reading is taken by a turn on this Mac, so its line ends at that turn rather than
    /// calling the turn idle: "(9:14 PM until its next turn, 7:02 AM)".
    func line(now: Date, calendar: Calendar = .current) -> String {
        let from = QuotaRunway.clock(self.from.at, now: now, calendar: calendar) ?? "earlier"
        let to = QuotaRunway.clock(self.to.at, now: now, calendar: calendar) ?? "later"
        let span = agent == .codex ? "\(from) until its next turn, \(to)" : "\(from) – \(to)"
        return "+\(points) points while this Mac's \(agent.displayName) was idle (\(span))"
    }

    /// The same, as a sentence VoiceOver can read without the symbols.
    func spokenLine(now: Date, calendar: Calendar = .current) -> String {
        let from = QuotaRunway.clock(self.from.at, now: now, calendar: calendar) ?? "the earlier reading"
        let to = QuotaRunway.clock(self.to.at, now: now, calendar: calendar) ?? "the later reading"
        if agent == .codex {
            return "Up \(points) points between \(from) and \(to); Codex on this Mac was idle until the turn that took the later reading."
        }
        return "Up \(points) points between \(from) and \(to) while \(agent.displayName) on this Mac was idle."
    }

    /// The ⓘ: the two readings, what was checked, and every place use can come from — none of them chosen.
    func explanation(now: Date, calendar: Calendar = .current) -> String {
        let from = QuotaRunway.clock(self.from.at, now: now, calendar: calendar) ?? "the earlier reading"
        let to = QuotaRunway.clock(self.to.at, now: now, calendar: calendar) ?? "the later reading"
        // Rounded as the card's "left" and the verdict's "spent" round it (`QuotaWindow.usedPercentWhole`): to the
        // nearest point, a reading at 14.4 read "14% used" here beside "85% left" on the card and "15% spent" above it.
        let percent = { (used: Double) in "\(QuotaWindow.wholeSpent(min(1_000, max(0, used))))%" }
        let used = { (s: QuotaSample) in percent(s.usedPercent) }
        let checked: String
        let elsewhere: String
        switch agent {
        case .codex:
            // The reading at `from` may be lower than the burst it ended: say what the rise is measured from.
            let before = burstHigh.map { "the readings up to \(from) (the highest \(percent($0)) used; Codex sessions running in parallel wrote them out of order)" }
                ?? "the reading at \(from) (\(used(self.from)) used)"
            checked = "No Codex session on this Mac was running between \(before) and the turn that took the one at \(to) (\(used(self.to)) used), according to the sessions Herdway indexed."
            elsewhere = "Codex on another device, ChatGPT, Codex cloud tasks, or a change in OpenAI's own accounting can count toward the same limit."
        default:
            checked = "No \(agent.displayName) session on this Mac was running between the reading at \(from) (\(used(self.from)) used) and the one at \(to) (\(used(self.to)) used), according to the sessions Herdway indexed."
            elsewhere = "Claude Code on another device or on the web, claude.ai and the Claude apps — on this Mac too — or a change in Anthropic's own accounting can count toward the same limit."
        }
        return "\(checked) \(elsewhere) Herdway cannot see which, so it names none."
    }
}
