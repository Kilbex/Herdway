import Foundation

// MARK: - The record plan's words (RECORD_PLAN §4 copy, T89–T95)
//
// Every sentence the new blocks, the Ended column, the Overview's line, the quota card's line, the Projects lines and
// the diagnostic report print is built here, from values, so the wording can be asserted without a window — and so one
// test can hold all of it to the plan's third rule: no cause and no verdict. The words outage, down, unsafe, dangerous,
// safe and harmless appear in none of it (`RecordCopyTests`). Second person, conclusion first, no "will".

enum RecordCopy {
    // MARK: Ended (T89)

    /// The Ended column's cell: the kind of the last turn that did not finish, and how many more did — empty when every
    /// turn read finished, "—" when the record was not read for this.
    static func endedCell(_ s: SessionRecord) -> (text: String, help: String?, persons: Bool) {
        guard let endings = s.endings else {
            if s.agent == .antigravity {
                return ("—", "Herdway has no readable turn-ending records for this Antigravity session.", false)
            }
            return ("—", s.recordsAreRead
                    ? "Herdway read this rollout from its tail only, so it has no account of how its turns ended."
                    : "Herdway does not read \(s.agent.displayName)'s records for how turns ended.", false)
        }
        guard let last = endings.last else { return ("", nil, false) }
        let text = last.kind.label + (endings.count > 1 ? " +\(endings.count - 1)" : "")
        var counts: [TurnEnding.Kind: Int] = [:]
        for e in endings { counts[e.kind, default: 0] += 1 }
        let parts = TurnEnding.Kind.allCases.compactMap { k in counts[k].map { "\($0) \(k.label)" } }
        var help = (endings.count == 1 ? "A turn did not finish: " : "\(endings.count) turns did not finish: ") + parts.joined(separator: ", ") + "."
        if let at = last.at { help += " The last ended \(Format.date(at))." }
        help += " The agent's own words are in Details (⌥⌘I)."
        return (text, help, endings.allSatisfy { $0.kind.isPersons })
    }

    /// The first line of an ending in the inspector, in the agent's terms: "Claude Code hit your weekly limit".
    static func endingTitle(_ e: TurnEnding, agent: AgentKind) -> String {
        let name = agent.displayName
        switch e.kind {
        case .limit:
            switch e.window {
            case .session: return "\(name) hit your session limit (the 5-hour window)"
            case .weekly: return "\(name) hit your weekly limit"
            case .opus, .sonnet, .fable: return "\(name) hit your \(e.window!.label)"
            case .credits: return "\(name) stopped on usage credits"
            case .spend: return "\(name) hit a spend limit"
            case .allowance: return "\(name) stopped on your organisation's usage allowance"
            case .usage: return "\(name) hit your usage limit"
            case nil: return "\(name) stopped on a rate limit"
            }
        case .finished: return "\(name) finished its last turn"
        case .overloaded: return "\(name) reported the service as overloaded"
        case .lostConnection: return "The response did not arrive whole"
        case .couldNotConnect: return "\(name) could not connect"
        case .error: return agent == .codex && e.code == "other" ? "Ended on Codex's error" : "Ended on \(name)'s error" + (e.code.map { " (\($0))" } ?? "")
        case .stoppedByYou: return "Stopped by you"
        case .aborted: return "\(name) ended the turn" + (e.code.map { " (\(TurnEnding.liveWords(code: $0)))" } ?? "")
        }
    }

    /// What follows the title: when, the window's reset, and whether Claude Code continued on its own.
    static func endingDetails(_ e: TurnEnding, now: Date = Date()) -> [String] {
        var out: [String] = []
        if let at = e.at { out.append(Format.date(at)) }
        if e.kind == .limit {
            if let text = e.resetText {
                let past = e.resetsAt.map { $0 <= now } ?? false
                out.append((past ? "reset " : "resets ") + text)
            } else if let resets = e.resetsAt {
                out.append((resets <= now ? "reset " : "resets ") + Format.date(resets))
            }
        }
        switch e.autoContinue {
        case .armed?: out.append("set to continue on its own at the reset")
        case .resumed?: out.append("continued on its own once it reset")
        case .cancelled?: out.append("its automatic continue was cancelled")
        case .didNotRun?: out.append("set to continue on its own, and did not")
        case nil: break
        }
        return out
    }

    /// What VoiceOver reads for one ending: its title, when and the reset, then the agent's own sentence, once.
    static func endingSpoken(_ e: TurnEnding, agent: AgentKind, words: String?, now: Date = Date()) -> String {
        ([endingTitle(e, agent: agent)] + endingDetails(e, now: now)).joined(separator: ", ")
            + (words.map { ". " + agentWords($0, agent: agent) } ?? "")
    }

    /// The agent's own sentence, read back from the transcript, labelled as the agent's.
    static func agentWords(_ text: String, agent: AgentKind) -> String {
        "\(agent.displayName)'s words: “\(text.trimmingCharacters(in: .whitespacesAndNewlines))”"
    }

    /// The block's ⓘ.
    static let endedNote = "Each line is a record the agent wrote when a turn did not finish: its error and its own sentence, or the record of you stopping it. Herdway names no cause — a lost connection says nothing about whose network it was — and does not say whether a turn that ended on an error used quota."

    // MARK: The week (T89, T92)

    /// One clause per kind for the Overview's line, most first: "usage limit reached 3 times", "9 turns lost the
    /// connection". A limit is counted by event, everything else by turn.
    private static func clause(_ kind: TurnEnding.Kind, _ n: Int, unnamedLimits: Bool = false) -> String {
        switch kind {
        case .limit:
            // A 429 Claude Code does not place in a window is a rate limit, not a usage limit it named.
            let what = unnamedLimits ? "usage or rate limit" : "usage limit"
            return n == 1 ? "\(what) reached once" : "\(what) reached \(n) times"
        case .lostConnection: return "\(Format.count(n, "turn")) lost the connection"
        case .couldNotConnect: return "\(n) could not connect"
        case .overloaded: return "\(Format.count(n, "turn")) met an overloaded service"
        case .error: return Format.count(n, "other error")
        case .aborted: return "\(n) ended by the agent"
        case .stoppedByYou: return "\(n) stopped by you"
        case .finished: return "\(n) finished"
        }
    }

    /// "This week: usage limit reached 3 times · 9 turns lost the connection", then the compactions — or nil in a week
    /// with nothing to say. At most two kinds, then how many more ended early: the line is held to sixteen words, its
    /// separators not counted, before its compaction clause (RECORD_PLAN §4).
    static func weekHeadline(_ w: InterruptionWeek) -> String? {
        guard w.hasNews else { return nil }
        let kinds = TurnEnding.Kind.allCases.filter { !$0.isPersons && (w.counts[$0] ?? 0) > 0 }
            .sorted { (w.counts[$0] ?? 0, $1.rawValue) > (w.counts[$1] ?? 0, $0.rawValue) }
        var parts = kinds.prefix(2).map { clause($0, w.counts[$0] ?? 0, unnamedLimits: w.unnamedLimits > 0) }
        let rest = kinds.dropFirst(2).reduce(0) { $0 + (w.counts[$1] ?? 0) }
        // "1 more" alone read as more of the kind before it.
        if rest > 0 { parts.append("\(rest) more ended early") }
        var line = "This week: " + parts.joined(separator: " · ")
        if w.compactions > 0 {
            line += ", " + Format.count(w.compactions, "compaction") + (w.compactionSeconds.map { " (\(Format.duration($0)))" } ?? "")
        }
        return line
    }

    /// The measured sentence behind the line's ⓘ: every kind, the person's own stops, and the records behind the limits.
    static func weekText(_ w: InterruptionWeek) -> String {
        let kinds = TurnEnding.Kind.allCases.filter { (w.counts[$0] ?? 0) > 0 }
        var s = "In the last seven days: " + kinds.map { clause($0, w.counts[$0] ?? 0, unnamedLimits: w.unnamedLimits > 0) }.joined(separator: "; ")
        if (w.counts[.limit] ?? 0) > 0 {
            s += ". The usage limits are \(Format.count(w.limitRecords, "record")) from your sessions and the runs they spawned, counted once per window reset"
        }
        if w.compactions > 0 {
            s += ". \(Format.count(w.compactions, "compaction")) took place" + (w.compactionSeconds.map { ", \(Format.duration($0)) in all by Claude Code's clock" } ?? "")
        }
        return s + "."
    }

    static let weekWorking = "Herdway reads turn endings from Claude Code transcripts, Codex rollouts and Antigravity conversation steps. It counts a usage limit once per window reset across all affected sessions. Each other interruption counts once per turn."

    /// The quota card's line, for the current window's limit events: "Limit reached today, 12:26 AM · 2 sessions".
    static func limitReachedLine(_ events: [LimitEvent], now: Date = Date()) -> String? {
        guard let first = events.compactMap(\.firstAt).min() else { return nil }
        let sessions = Set(events.flatMap(\.sessions)).count
        let when = Format.shortDate(first, now: now)
        return "Limit reached " + (when.hasPrefix("Today") || when.hasPrefix("Yesterday") ? when.prefix(1).lowercased() + when.dropFirst() : when)
            + " · " + Format.count(sessions, "session")
    }

    static let limitReachedHelp = "When your sessions ran into this window's limit, from the agent's own record of the turn it ended — counted once however many sessions and spawned runs hit it."

    /// "Interruptions (7 days)  limit 3 · lost connection 9 · stopped by you 12" — counts only.
    static func reportInterruptions(_ w: InterruptionWeek) -> String {
        let kinds = TurnEnding.Kind.allCases.filter { (w.counts[$0] ?? 0) > 0 }
        guard !kinds.isEmpty else { return w.hasReadRecords ? "none in the sessions read" : "no turn-ending records in the last 7 days" }
        return kinds.map { "\($0.reportLabel) \(w.counts[$0] ?? 0)" }.joined(separator: " · ")
    }

    // MARK: Prompts (T90)

    /// The inspector's Prompts block, line by line.
    static func promptLines(_ s: SessionRecord) -> [String] {
        switch s.agent {
        case .codex: return ["Codex writes no record of approval prompts, so none can be counted here."]
        case .claude: break
        default: return ["Herdway reads prompts from Claude Code's records only."]
        }
        let bypassed = s.permissionModes?.contains("bypassPermissions") == true
        guard let p = s.prompts, p.total > 0 else {
            var out: [String] = []
            if bypassed {
                out.append("No prompts: this session ran with prompts bypassed.")
            } else if let v = s.cliVersion, VerifiedVersions.compare(v, "2.1.294") != .orderedAscending {
                // The build records decisions; this session's calls asked for none ("not recorded by 2.1.294" contradicted
                // itself — found by the independent review).
                out.append(s.toolCalls.isEmpty ? "No prompts: this session made no tool calls."
                                               : "No prompts: Claude Code recorded no decision for this session's tool calls.")
            } else {
                out.append("Not recorded by Claude Code \(s.cliVersion ?? "(build unknown)"); it records who answered each prompt from 2.1.294.")
            }
            if let refused = s.prompts?.deniedAtPrompt, refused > 0 {
                out.append("Claude Code recorded that you refused \(Format.count(refused, "tool call")) at the prompt.")
            }
            return out
        }
        var out: [String] = []
        let answered = p.answeredByYou
        if answered > 0 {
            let how = [(p.allowOnce, "allow once"), (p.allowAlways, "always"), (p.deniedByYou, "deny"), (p.stoppedAtPrompt, "stopped")]
                .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
            out.append("You answered \(Format.count(answered, "prompt")) (" + how.joined(separator: " · ") + ")")
        } else {
            out.append(bypassed ? "No prompts: this session ran with prompts bypassed." : "You answered no prompts.")
        }
        let others = [(p.byRules, "under your rules"), (p.byMode, "by the permission mode"), (p.byAutoMode, "by auto mode"),
                      (p.byHook, "by a hook"), (p.other, "by Claude Code's own checks")].filter { $0.0 > 0 }
        if !others.isEmpty { out.append(others.map { "\($0.0.formatted()) \($0.1)" }.joined(separator: " · ")) }
        if p.refusedByAutoMode > 0 { out.append("\(Format.count(p.refusedByAutoMode, "call")) refused by auto mode") }
        let top = p.approvedPrefixes.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(3)
        if !top.isEmpty { out.append("You allowed most: " + top.map { "\($0.key) (\($0.value))" }.joined(separator: " · ")) }
        return out
    }

    static let promptsNote = "Who decided each tool call, as Claude Code 2.1.294 and later record it. \"Always\" counts the prompt where you chose always allow; later calls that rule allowed count under your rules. Auto mode's decisions are its classifier's. Codex records no approvals."

    /// "Last 30 days: you answered 61 prompts in 9 sessions; most often npm test (23)" — nil when no prompt was answered.
    static func projectPrompts(_ f: ProjectRecordFacts) -> String? {
        guard f.promptsAnswered > 0 else { return nil }
        var s = "Last \(ProjectRecordFacts.days) days: you answered \(Format.count(f.promptsAnswered, "prompt")) in \(Format.count(f.sessionsWithAnswers, "session"))"
        if let top = f.topPrefixes.first { s += "; most often \(top.prefix) (\(top.count))" }
        return s
    }

    // MARK: Commands worth a look (T91)

    /// One row of the inspector's block: a kind, how often, and the last call's places and allower.
    struct CommandRow: Identifiable, Hashable, Sendable {
        var id: String { kind.rawValue }
        let kind: CommandReview.Kind
        let count: Int
        let places: [CommandReview.Place]
        let allowedBy: PermissionSource?
        let named: Bool
        /// The lines of the transcript holding this kind's calls, for "Show in conversation" — each once, though one
        /// line can hold two calls (an `exec` input naming two deletes, an assistant record with two Bash calls).
        let records: [Int]
        /// Whether every call of the kind is among the notes the session kept (`CommandNote.limit`): past the cap, the
        /// last note is not the last call, and the row says "last listed target".
        var listedAll = true
        /// Calls of the kind Codex recorded as declined (`status: declined`): asked for, not run.
        var declined = 0
    }

    static func commandRows(_ s: SessionRecord) -> [CommandRow] {
        let notes = s.commandNotes ?? []
        return CommandReview.Kind.allCases.compactMap { kind in
            let count = s.commandCounts?[kind.rawValue] ?? 0
            guard count > 0 else { return nil }
            let mine = notes.filter { $0.kind == kind }
            let last = mine.last
            var seen = Set<Int>()
            return CommandRow(kind: kind, count: count, places: last?.places ?? [], allowedBy: last?.allowedBy,
                              named: last?.named ?? false, records: mine.map(\.record).filter { seen.insert($0).inserted },
                              listedAll: mine.count >= count, declined: mine.filter { $0.allowedBy?.source == "declined" }.count)
        }
    }

    /// "Recursive delete · 4 · last target inside the project (build/) · allowed by you (allow once)".
    static func commandRow(_ r: CommandRow, lastTarget: String? = nil) -> String {
        var parts = [r.kind.label, r.count.formatted()]
        if r.kind.readsTargets, !r.places.isEmpty {
            let places = r.places.map(\.label).joined(separator: ", ")
            parts.append((r.listedAll ? "last target " : "last listed target ") + places + (lastTarget.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""))
        }
        if r.named { parts.append("named in the tool input") }
        // A declined call is said as a count of its own, whichever call came last: it was asked for and did not run.
        if let a = r.allowedBy, a.source != "declined" { parts.append(a.phrase) }
        if r.declined > 0 { parts.append("\(r.declined.formatted()) declined, as Codex recorded it") }
        return parts.joined(separator: " · ")
    }

    static func commandsNote(_ agent: AgentKind) -> String {
        "What \(agent.displayName) " + (agent == .codex ? "asked to run, from its own record of each command; one it declined says so"
                                                        : "asked to run, from its own record")
            + ". Herdway does not know what a command did. A delete inside the project or a temporary folder is listed like any other, so you can decide."
    }

    static func commandsCapNote(shown: Int, total: Int) -> String? {
        total > shown ? "Rows are counted over all \(total.formatted()) calls; Show in conversation opens the first \(shown.formatted())." : nil
    }

    /// The project card's retry figure (T92): "Retries, last 30 days: median 20 s a session, 3% of its API time · 12 sessions
    /// recorded" — nil when no session separated its API time. The bar above it stays the last session's: a median in one
    /// segment of a single session's bar would divide by two different things.
    static func projectRetries(_ f: ProjectRecordFacts) -> String? {
        guard f.retrySessions > 0, let ms = f.retryMedianMs, let share = f.retryShareMedian else { return nil }
        let time = ms < 1_000 ? "under 1 s" : LostTimeCopy.seconds(ms)
        let percent = share < 0.005 ? "under 1%" : Format.percent(share)
        return "Retries, last \(ProjectRecordFacts.days) days: median \(time) a session, \(percent) of its API time · \(Format.count(f.retrySessions, "session")) recorded"
    }

    static let projectRetriesHelp = "Claude Code's cost record separates each session's API time with and without its retries. This is the median over this project's sessions of the last 30 days that wrote one; the bar above is the last session's alone."

    /// "12 commands worth a look in 3 sessions" — nil when there are none.
    static func projectCommands(_ f: ProjectRecordFacts) -> String? {
        guard f.commandCalls > 0 else { return nil }
        return "\(Format.count(f.commandCalls, "command")) worth a look in \(Format.count(f.commandSessions, "session")) (last \(ProjectRecordFacts.days) days)"
    }

    /// "recursive delete 754 · kills 246 · sudo 23", or "none".
    static func reportCommands(_ byKind: [CommandReview.Kind: Int]) -> String {
        let parts = CommandReview.Kind.allCases.compactMap { k in byKind[k].map { "\(k.reportLabel) \($0)" } }
        return parts.isEmpty ? "none in the sessions read" : parts.joined(separator: " · ")
    }

    // MARK: The bypass card (T90, T91)

    /// What the Doctor's bypass card adds: the measured count, and what those sessions asked to run.
    static func bypassDetail(_ b: BypassedSessions) -> String? {
        guard !b.sessions.isEmpty else { return nil }
        var s = "In the last \(BypassedSessions.days) days, \(Format.count(b.sessions.count, "session")) ran with prompts bypassed."
        let kinds = CommandReview.Kind.allCases.compactMap { k in b.commandsByKind[k].map { "\(k.reportLabel) \($0)" } }
        if !kinds.isEmpty { s += " In those sessions Claude Code asked to run: " + kinds.joined(separator: " · ") + "." }
        return s
    }

    // MARK: Switches (T90)

    /// The effective side of the Permission mode row: how the sessions actually ran.
    static func modesEffective(_ b: BypassedSessions) -> String? {
        guard b.sessionsWithMode > 0 else { return nil }
        return "\(b.sessions.count.formatted()) of \(Format.count(b.sessionsWithMode, "session")) ran with prompts bypassed (last \(BypassedSessions.days) days)"
    }

    /// The same, with every mode the sessions named: "157 of 377 sessions ran with prompts bypassed · default in 220 ·
    /// auto in 1 (last 60 days)". A session that changed mode counts under each.
    static func modesEffectiveDetail(_ b: BypassedSessions) -> String? {
        guard b.sessionsWithMode > 0 else { return nil }
        let others = b.sessionsByMode.filter { $0.key != "bypassPermissions" }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key) in \($0.value.formatted())" }
        return "\(b.sessions.count.formatted()) of \(Format.count(b.sessionsWithMode, "session")) ran with prompts bypassed"
            + (others.isEmpty ? "" : " · " + others.joined(separator: " · ")) + " (last \(BypassedSessions.days) days)"
    }

    // MARK: Lost time and the agent's own counts (T92, T95)

    /// "Changed +980 / −260 lines (Claude Code's count)".
    static func linesChanged(_ s: SessionRecord) -> String? {
        guard let added = s.linesAdded, let removed = s.linesRemoved, added + removed > 0 else { return nil }
        return "+\(added.formatted()) / −\(removed.formatted()) lines (Claude Code's count)"
    }

    /// The inspector's "Web searches" row: "12 (Claude Code's count)" — the row names what is counted.
    static func webSearches(_ s: SessionRecord) -> String? {
        guard let n = s.webSearches, n > 0 else { return nil }
        return "\(n.formatted()) (Claude Code's count)"
    }

    /// Codex's compaction requests, as a part of the thread's total: "including 2 compactions, 45K tokens". A rollout read
    /// from its end — older than 14 days, or over 60 MB — had none of them read, and its total says so rather than
    /// passing for one that had none: on the Mac this was built on, those rollouts held 365 of 546 compactions (L31).
    static func compactionPart(_ s: SessionRecord) -> String? {
        if s.agent == .codex, s.compactionUsage == nil, s.compactions == nil, !s.transcriptFullyParsed {
            return "· compactions not read (read from the rollout's end)"
        }
        guard let u = s.compactionUsage, u.total > 0 else { return nil }
        let n = s.compactions?.count ?? 0
        return "including " + (n > 0 ? Format.count(n, "compaction") + ", " : "") + "\(Format.tokens(u.total)) tokens"
    }

    static let vendorCostPartial = "Claude Code could not price one of the models this session used, so its own total is partial."
}
