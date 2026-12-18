import Foundation

// MARK: - Room elsewhere (HANDOFF_PLAN T100)
//
// The question at a usage limit is "can I carry on anywhere", and Herdway already holds the one answer it may give: the
// other agent's quota window as that agent last cached it on this Mac. So beside a limit — on the live card, in the
// ended notice, on the quota card — one sentence states that reading with its age. The age is the point: at 7 of this
// Mac's 11 Codex limits the newest Claude Code reading was a day old or more, and at no limit was either agent's
// reading under 30 minutes old (HANDOFF_PLAN R32, counted 2026-10-10).
//
// A reading, not advice (HANDOFF_PLAN §3 rule 4). No form of the sentence says when a window runs out or what the
// percentage is good for, and the words switch, instead, will last and enough appear in none of them
// (`RoomElsewhereTests`). Nothing is fetched: the sentence is built from the snapshot the quota surfaces already show.
//
// Every part of it is a label those surfaces already print — the window by `QuotaSnapshot.precedes`, the percentage
// by `QuotaReading.percentLabel`, the clock by `QuotaRunway.clock`, the age by `QuotaReading.cacheLabel` — so the
// sentence and the card for the same window cannot state two readings.

enum RoomElsewhere {
    /// What the sentence is built from: the cached snapshot and the agents installed on this Mac. A value, so the
    /// notifier's decision and a test can hold one without a model.
    struct Source: Sendable {
        var quota: QuotaSnapshot
        var installed: Set<AgentKind>
    }

    /// The other of the two agents whose limits Herdway records and whose quota it reads. Nil for every other agent:
    /// Herdway reads no turn ending and no quota for them (L30), so there is neither a limit nor a reading to pair.
    static func other(than agent: AgentKind) -> AgentKind? {
        switch agent {
        case .claude: .codex
        case .codex: .claude
        default: nil
        }
    }

    // MARK: The three places a limit is shown

    /// The other installed agent's lead window beside a turn that ended on a limit, as one sentence — or nil when the
    /// ending is not a limit, the agent is neither Claude Code nor Codex, or the other one is not installed.
    static func sentence(after ending: TurnEnding, agent: AgentKind, source: Source, now: Date,
                         calendar: Calendar = .current) -> String? {
        guard ending.kind == .limit, [.claude, .codex, .antigravity].contains(agent) else { return nil }
        let alternatives = [AgentKind.claude, .codex, .antigravity].filter { $0 != agent && source.installed.contains($0) }
        return alternatives.compactMap { reading(for: $0, source: source, now: now, calendar: calendar) }
            .joined(separator: " ").nonEmpty
    }

    private static func reading(for other: AgentKind, source: Source, now: Date, calendar: Calendar) -> String? {
        let name = other.displayName
        // The window every quota surface leads that agent's card with: one ordering, never a second one here.
        if let lead = source.quota.readings(at: now).first(where: { $0.window.agent == other }) {
            return sentence(for: lead, calendar: calendar)
        }
        if other == .antigravity { return "Antigravity is installed. Check Settings → Usage in the Antigravity app or /usage in agy for its balance." }
        // Codex windows past their reset are set aside by the reader and kept by name only ("Codex Weekly"). They are
        // cached, so "no reading is cached" would be false of them — the mistake `QuotaEmptyCopy.make` records.
        let expired = source.quota.expiredWindows.filter { $0.hasPrefix(other.shortName + " ") }
        if !expired.isEmpty {
            return "\(name): \(expired.count == 1 ? "its cached window has" : "every cached window has") reset — waiting for \(name)'s next reading."
        }
        // Emptiness is a claim, and only a cache that has been read supports it (`DataState`): before the quota phase
        // lands there is nothing to say.
        guard source.quota.readAt != nil else { return nil }
        return "No \(name) reading is cached."
    }

    /// The same, for a live session: the turn that just ended, by the agent's own word for it.
    static func sentence(afterLive state: LiveState, agent: AgentKind, source: Source, now: Date,
                         calendar: Calendar = .current) -> String? {
        ending(of: state).flatMap { sentence(after: $0, agent: agent, source: source, now: now, calendar: calendar) }
    }

    /// The same, for the limit events of the quota window a card shows (`RecordedFacts.events(in:)`).
    static func sentence(after events: [LimitEvent], source: Source, now: Date, calendar: Calendar = .current) -> String? {
        guard let event = events.first else { return nil }
        let ending = TurnEnding(kind: .limit, window: event.window, resetText: event.resetText, resetsAt: event.resetsAt,
                                at: event.firstAt, record: 0)
        return sentence(after: ending, agent: event.agent, source: source, now: now, calendar: calendar)
    }

    /// A live turn's ending as the record it stands for: the agent's own word, under the kind the Sessions column
    /// files it under (`TurnEnding.kind(code:)`), so a live card and the history gate the sentence on one rule. Nil
    /// while a turn is running or waiting, and for one that simply finished.
    static func ending(of state: LiveState) -> TurnEnding? {
        guard case .ready(let since, _, _, let problem?) = state else { return nil }
        return TurnEnding(kind: TurnEnding.kind(code: problem), code: problem, at: since, record: 0)
    }

    // MARK: The sentence

    /// One reading as its sentence.
    ///
    /// - fresh (`QuotaReading.isFresh`): "Codex: 71% of its Weekly window left, as it reported at 10:02 AM (18m ago)."
    /// - older: "Codex: 71% of its Weekly window left at its last reading, 2h ago."
    /// - past its own reset: the percentage describes a period that has ended, so none is printed — "Claude Code: its
    ///   5-hour window reset at 9 AM — waiting for Claude Code's next reading.", as the card says it (`QuotaRunway`).
    /// - a percentage Herdway cannot use: no number either, as every quota surface has it.
    static func sentence(for reading: QuotaReading, calendar: Calendar = .current) -> String {
        let w = reading.window
        let name = w.agent.displayName
        let window = "its \(windowName(reading)) window"
        if reading.hasReset {
            let when = w.resetsAt.flatMap { QuotaRunway.clock($0, now: reading.now, calendar: calendar) }
            return "\(name): " + (when.map { "\(window) reset at \($0)" } ?? "the reset time of \(window) has passed")
                + " — waiting for \(name)'s next reading."
        }
        guard reading.remaining != nil else {
            return "\(name): no current reading of \(window) — waiting for \(name) to write one."
        }
        // Spend control stops the account whatever the percentage says, and the card prints both.
        let left = "\(reading.percentLabel) of \(window) left" + (w.spendControlReached == true ? " and spend control reached" : "")
        if reading.isFresh, let fetched = w.fetchedAt, let clock = QuotaRunway.clock(fetched, now: reading.now, calendar: calendar) {
            return "\(name): \(left), as it reported at \(clock) (\(age(reading)))."
        }
        return "\(name): \(left) at its last reading, \(age(reading))."
    }

    /// The window as the quota card heads it — its label, with a model's or a surface's scope already in it ("7-day ·
    /// Fable") — the vendor's inner separator collapsed as the menu bar and the quota notices collapse it
    /// (`QuotaReading.menuWindowLabel`), and a Codex limit family after it, which the card prints as "Limit family: …"
    /// under the same condition. A Spark-only weekly is not the account's weekly, and a sentence that stands alone
    /// has to say which it is.
    static func windowName(_ reading: QuotaReading) -> String {
        let w = reading.window
        let family = w.scopeLabel == nil ? w.limitName?.trimmingCharacters(in: .whitespaces) : nil
        return [reading.menuWindowLabel, family].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// "18m ago", "2h ago", "just now": `QuotaReading.cacheLabel` without its "Cached", so the age here is spelled as
    /// the menu and the ⓘ spell it. A reading with no time, or one stamped in the future, says that instead of an age.
    static func age(_ reading: QuotaReading) -> String {
        let label = reading.cacheLabel
        if label.hasPrefix("Cached ") { return String(label.dropFirst("Cached ".count)) }
        return label.prefix(1).lowercased() + label.dropFirst()
    }

    // MARK: Where it is said

    /// The sentence as one clause of a notice body, whose parts are joined by " · " and end on no full stop.
    static func clause(_ sentence: String) -> String {
        sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence
    }

    /// What VoiceOver reads where the sentence stands under an ending: the ending, then the sentence, as one element.
    static func spoken(ending: String, room: String?) -> String {
        guard let room else { return ending }
        return ending + (ending.hasSuffix(".") ? " " : ". ") + room
    }

    /// The ⓘ (`ScreenNote.roomElsewhere`): what the sentence is and is not, said once.
    static let note = "Each line shows an agent’s last reported quota and when it was checked. Claude Code and Codex write local readings. For Antigravity, Herdway can request the account limits through agy when automatic checks are enabled. The agent’s usage page has the current figure."
}
