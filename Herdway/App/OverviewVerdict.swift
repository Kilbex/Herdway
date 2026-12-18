import Foundation

/// The answer on the first screen (T21).
///
/// Herdway's numbers were right and two clicks away. The one sentence that answers the product's own question —
/// "is my setup why my agents are slow and expensive?" — lived on a project card, reached by opening Projects,
/// selecting a project and scrolling; the Overview opened with a paragraph about history retention. This builds
/// at most three sentences out of the same functions the sections use, so the strip cannot drift from the
/// tables that show the working, and every sentence is *suppressed* when its input is missing rather than
/// hedged: a missing number produces no clause, never "unknown" and never a share taken against nothing.
///
/// Nothing here is computed from a source no section shows. Time comes from `LatencyBreakdown` (Claude Code's
/// own `~/.claude.json` counters plus Herdway's MCP bench), tokens from the same `ComparableTotals` the two
/// headline tiles read, quota from the windows the agents cached.
struct OverviewVerdict: Sendable, Equatable {

    /// Where a sentence's working is shown. Every sentence has one: a claim on the first screen that cannot be
    /// checked is the kind of number rounds 1–3 exist to remove.
    enum Destination: Sendable, Equatable {
        case section(SidebarSection)
        /// A card further down this same screen, addressed by its scroll id.
        case card(id: String, label: String)
        /// Sessions, filtered to one of its chips (RECORD_PLAN T89).
        case sessions(SessionChip)

        var label: String {
            switch self {
            case .section(let s): s.title
            case .card(_, let l): l
            case .sessions(let chip): "Sessions · \(chip.title)"
            }
        }
    }

    struct Sentence: Identifiable, Sendable, Equatable {
        enum Topic: String, Sendable, CaseIterable {
            case time, tokens, quota
            /// How the week's turns ended, when any did not simply finish (RECORD_PLAN T89).
            case stops

            var symbol: String {
                switch self {
                case .time: "timer"
                case .tokens: "number"
                case .quota: "gauge.with.dots.needle.33percent"
                case .stops: "pause.circle"
                }
            }

            /// The disclosure label under this sentence. One label per topic, so no string is printed three
            /// times — and written out rather than interpolated from `rawValue`, which produced "How the
            /// tokens is measured".
            var workingLabel: String {
                switch self {
                case .time: "How the time is measured"
                case .tokens: "How these token numbers are measured"
                case .quota: "How the quota reading is measured"
                case .stops: "How these stops are counted"
                }
            }
        }
        var id: String { topic.rawValue }
        let topic: Topic
        /// The conclusion, in one line a person can take in without decoding the sentence under it: "The
        /// recorded API calls take most of the accounted time", "Your setup adds ≈22K tokens to every
        /// session start", "Claude's 7-day window is running low: 15% left". Every word of judgement in it
        /// — "most", "negligible", "running low" — is a threshold named in `OverviewVerdict`, the same
        /// one the Doctor and the cards use, and the number it rests on is printed beside it.
        ///
        /// Nine rounds put the measured sentence first. It was right and it was read by nobody who did not
        /// already know what "a median 83% of API + tool time" meant; the persona with two projects got
        /// "a median" of two and "at most 6 ms" and no sentence saying that this is good news.
        let headline: String
        /// The sentence itself: measured fact, and no adjective Herdway cannot back with a number.
        let text: String
        /// Where every number in it came from, and what it does not say. Shown on hover, so the sentence stays
        /// one line and the provenance is still one gesture away (T22's rule, applied to a new screen).
        let working: String
        let destination: Destination
    }

    var sentences: [Sentence] = []
    /// The measurement behind the time sentence, kept so the tests and the Doctor can assert numbers rather
    /// than parse the string that was built from them.
    var time = TimeAttribution()
    /// The window the quota sentence was built from. The menu-bar title and the Overview's grid lead with the
    /// same window by construction; this records which one this strip described, so the model can tell when a
    /// passing reset has moved the lead out from under a sentence built at the last scan.
    var quotaLeadID: String?
    /// Identity, passed reset time and freshness; each can change the sentence without a scan.
    var quotaLeadKey: String?

    var isEmpty: Bool { sentences.isEmpty }
    func sentence(_ topic: Sentence.Topic) -> Sentence? { sentences.first { $0.topic == topic } }

    // MARK: - Time, across projects rather than one card at a time

    /// Where the last session's time went, taken over every project that recorded one.
    ///
    /// Three parts that are never merged, because only one of them is Herdway's business: the model's own API
    /// time, tool execution — the user's commands and test suites — and setup overhead, meaning hooks and MCP
    /// start-up. A test run that takes an hour is not a setup problem, so it is reported as tool time and left
    /// unjudged.
    struct TimeAttribution: Sendable, Equatable {
        /// Projects whose last session recorded the model's own API time: the only ones a share can be taken
        /// over.
        var withAPITime = 0
        /// Projects whose last session recorded none. Stated in the sentence, never folded into the median —
        /// T19's rule (no share without its denominator) applied across projects instead of one card.
        var withoutAPITime = 0
        var medianAPIShare: Double?
        var lowestAPIShare: Double?
        var highestAPIShare: Double?
        /// How many of `withAPITime` are at or above 60 %, for the tooltip: a median says nothing about spread.
        var atOrAbove60 = 0
        /// Projects where Claude Code recorded hook time in its session counters.
        var setupProjects = 0
        /// Of those, how many had hooks timed by Claude Code and how many carry only Herdway's bench of the
        /// servers they load. The two are measured by different parties, and a count that merged them would
        /// imply hooks were timed everywhere a global MCP server is benched — which is every project.
        var setupHookProjects = 0
        var setupBenchProjects = 0
        var setupAnyProjects = 0
        var benchWorstMs: Double = 0
        var setupWorstMs: Double = 0
        var setupWorstProject: String?
        /// True when that worst figure comes from a project whose hook total exceeds the session length Claude
        /// Code recorded for it. The two counters are written independently, so they may not describe one run,
        /// and the bound is stated with that caveat rather than without it.
        var setupWorstExceedsWallClock = false
        /// The longest tool execution, named in the tooltip so "the rest is your own commands" points at
        /// something concrete.
        var toolWorstProject: String?
        var toolWorstMs: Double = 0

        var projects: Int { withAPITime + withoutAPITime }

        static func measure(_ breakdowns: [LatencyBreakdown]) -> TimeAttribution {
            var a = TimeAttribution()
            var shares: [Double] = []
            // Sorted: the caller holds these in a dictionary keyed by path, and the ties below (two projects
            // with the same setup cost) would otherwise be broken by hash order and the sentence would change
            // between launches with no change in the data.
            for b in breakdowns.sorted(by: { $0.projectPath < $1.projectPath }) {
                let modelAndTools = b.apiMs + b.toolMs
                if b.apiTimeRecorded, modelAndTools > 0 {
                    a.withAPITime += 1
                    let share = b.apiMs / modelAndTools
                    shares.append(share)
                    if share >= 0.6 { a.atOrAbove60 += 1 }
                } else {
                    // Includes the projects where Claude Code wrote `lastAPIDuration: 0`. Dividing there would
                    // report "the model took 0 % of the time", which is a claim about the counter, not the run.
                    a.withoutAPITime += 1
                }
                if b.mcpServersMeasured > 0 {
                    a.setupBenchProjects += 1
                    a.benchWorstMs = max(a.benchWorstMs, b.mcpColdStartMs)
                }
                if b.hookCount > 0 || b.mcpServersMeasured > 0 { a.setupAnyProjects += 1 }
                if b.hookCount > 0 {
                    a.setupProjects += 1
                    a.setupHookProjects += 1
                    if b.localMs > a.setupWorstMs || a.setupWorstProject == nil {
                        a.setupWorstMs = b.localMs
                        a.setupWorstProject = Self.name(b.projectPath)
                        a.setupWorstExceedsWallClock = b.hookTimeExceedsWallClock
                    }
                }
                if b.toolMs > a.toolWorstMs {
                    a.toolWorstMs = b.toolMs
                    a.toolWorstProject = Self.name(b.projectPath)
                }
            }
            if !shares.isEmpty {
                a.medianAPIShare = OverviewVerdict.median(shares)
                a.lowestAPIShare = shares.min()
                a.highestAPIShare = shares.max()
            }
            return a
        }

        private static func name(_ path: String) -> String { URL(fileURLWithPath: path).lastPathComponent }
    }

    /// The largest spender inside the window the quota sentence names, from the rows the quota card lists.
    ///
    /// Passed in rather than computed here: it needs the whole session index, and the strip is rebuilt at the
    /// end of a scan, not in a view's body.
    struct QuotaSpender: Sendable, Equatable {
        /// Nil when the record carries no project folder — a Codex thread read from its rollout alone, an
        /// agent run outside any project. The sentence then names the session instead of inventing a place.
        let project: String?
        /// The session's own title, for that case. Nil when it has none either, and the sentence then states
        /// the share without naming anything, which is still the measurement it was built to report.
        var session: String? = nil
        let share: Double
        /// What `share` is a share of, in the card's own words: "the window's tokens", or "what the window cost
        /// at public rates" where every record inside it carries a published price. The card ranks and divides
        /// by that same unit (`QuotaBurn.basis`), and naming it here is what keeps the two from printing one
        /// row's percentage two ways.
        var basis: String = "the window's tokens"
    }

    /// The median of a set of ratios. `ContextForecast.median` is the one median Herdway uses for token counts;
    /// shares are `Double`, and the same rule is applied here — the mean of the two middle samples for an even
    /// count, so a two-project machine does not report its maximum as its median.
    static func median(_ samples: [Double]) -> Double {
        let s = samples.sorted()
        precondition(!s.isEmpty)
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    // MARK: - Building

    static func build(latency: [LatencyBreakdown],
                      startupMedian: Int?, startupSplit: (vendor: Int, yours: Int)?, contextWindow: Int,
                      totals: ComparableTotals, commonDays: Int,
                      quota: QuotaSnapshot, spender: QuotaSpender?, now: Date = Date(),
                      startupAgent: AgentKind = .claude, startupProjects: Int = 0,
                      week: InterruptionWeek? = nil) -> OverviewVerdict {
        var v = OverviewVerdict()
        v.time = TimeAttribution.measure(latency.filter { isRecent($0, now: now) })
        let lead = quota.lead(at: now)
        v.quotaLeadID = lead?.id
        v.quotaLeadKey = lead?.verdictKey
        v.sentences = [timeSentence(v.time),
                       tokensSentence(startupMedian: startupMedian, startupSplit: startupSplit,
                                      contextWindow: contextWindow, totals: totals, commonDays: commonDays,
                                      agent: startupAgent, projects: startupProjects),
                       quotaSentence(quota, lead: lead, spender: spender),
                       week.flatMap(stopsSentence)].compactMap { $0 }
        return v
    }

    // MARK: Stops

    /// The week's turns that did not finish, by kind (RECORD_PLAN T89, T92) — only in a week with one that was not the
    /// person's own Escape. Opens Sessions on the chip for the larger of limits and errors.
    private static func stopsSentence(_ week: InterruptionWeek) -> Sentence? {
        guard let headline = RecordCopy.weekHeadline(week) else { return nil }
        let limits = week.counts[.limit] ?? 0
        let errors = TurnEnding.Kind.allCases.filter(\.isError).reduce(0) { $0 + (week.counts[$1] ?? 0) }
        return Sentence(topic: .stops, headline: headline, text: RecordCopy.weekText(week), working: RecordCopy.weekWorking,
                        destination: .sessions(limits >= errors ? .endedOnLimit : .endedOnError))
    }

    // MARK: Time

    private static func timeSentence(_ a: TimeAttribution) -> Sentence? {
        // No project recorded a last session at all: there is nothing to say, and "no data" is not a verdict.
        guard a.projects > 0 else { return nil }
        let text: String
        if let median = a.medianAPIShare {
            // "A median" of one project is that project's own share, and saying "median" over a single number
            // told a person with one project that Herdway had averaged something.
            var s = "In the last Claude Code session of \(Format.count(a.withAPITime, "project")) recorded API requests took "
                + (a.withAPITime == 1 ? "" : "a median ")
                + "\(LatencyBreakdown.shareText(median)) of API + tool time; tool execution accounts for the rest"
            if a.setupProjects > 0 {
                // The only part of the three that is Herdway's to judge, and it is stated as the bound that was
                // measured — never as "small", which would be an adjective for a number that is the user's to
                // read.
                s += "; recorded hooks reached at most \(Format.duration(a.setupWorstMs / 1000))"
                    + " where it was measured (\(Format.count(a.setupProjects, "project")))"
            }
            if a.withoutAPITime > 0 { s += "; \(a.withoutAPITime) recorded no API time" }
            text = s + "."
        } else {
            // The acceptance sentence for a machine whose Claude Code never wrote `lastAPIDuration`. It says
            // what is missing and stops; a median of nothing is not reported as zero.
            var s = "API time not recorded in any project's last Claude Code session"
            if a.withoutAPITime > 0 { s += " — \(Format.count(a.withoutAPITime, "project")) recorded one without it" }
            s += ", so there is no share to take"
            if a.setupProjects > 0 {
                s += "; recorded hooks reached at most \(Format.duration(a.setupWorstMs / 1000))"
                    + " where it was measured (\(Format.count(a.setupProjects, "project")))"
            }
            text = s + "."
        }
        let bench = a.setupBenchProjects > 0
            ? " Separately, Herdway benched MCP initialization at up to \(Format.duration(a.benchWorstMs / 1000)) across \(Format.count(a.setupBenchProjects, "project")); this was not observed blocking those sessions."
            : ""
        return Sentence(topic: .time, headline: timeHeadline(a), text: text + bench, working: timeWorking(a), destination: .section(.projects))
    }

    private static func timeWorking(_ a: TimeAttribution) -> String {
        var s = "Claude Code writes `lastAPIDuration`, `lastToolDuration` and its hook percentiles per project "
            + "in ~/.claude.json; Herdway reads those. It benches MCP servers separately; their initialization is outside the session-time denominator. "
        if a.medianAPIShare != nil {
            s += "The share is the model's API time over API + tool time, taken per project and then the median "
                + "across the \(a.withAPITime) that recorded API time — never a sum, because one project's session "
                + "is not the same length as another's."
            if let lo = a.lowestAPIShare, let hi = a.highestAPIShare {
                // Through `shareText` like the headline: the highest share on this Mac is 99.51 %, and
                // `Format.percent` would round it to the one number the sentence is never allowed to state.
                s += " Range \(LatencyBreakdown.shareText(lo)) to \(LatencyBreakdown.shareText(hi)); "
                    + "\(a.atOrAbove60) of \(a.withAPITime) at or above 60%."
            }
        } else {
            s += "No project's last session carries recorded API duration, so no share of it is stated."
        }
        if a.withoutAPITime > 0 {
            s += " \(Format.count(a.withoutAPITime, "project")) recorded a last session with no API time and "
                + "\(a.withoutAPITime == 1 ? "is" : "are") in no share above; \(a.withoutAPITime == 1 ? "its own numbers are on its card" : "their own numbers are on their cards")."
        }
        if let worst = a.setupWorstProject, a.setupProjects > 0 {
            s += " Largest setup figure: \(worst) at \(Format.duration(a.setupWorstMs / 1000))"
            if a.setupWorstExceedsWallClock {
                s += ", which is more than the length Claude Code recorded for that session — it writes the hook "
                    + "percentiles and the wall clock independently, so the two may not describe one run"
            }
            s += ". Claude Code timed hooks in \(a.setupHookProjects) of them."
            let unmeasured = a.projects - a.setupAnyProjects
            if unmeasured > 0 {
                s += " The other \(Format.count(unmeasured, "project")) measured neither, so "
                    + "\(unmeasured == 1 ? "it is" : "they are") outside that bound rather than zeroes inside it."
            }
        }
        if let tool = a.toolWorstProject, a.toolWorstMs > 0 {
            s += " Longest tool execution: \(tool) at \(Format.duration(a.toolWorstMs / 1000)) — your own commands "
                + "and tests, which Herdway names and does not judge."
        }
        return s
    }

    // MARK: Tokens

    private static func tokensSentence(startupMedian: Int?, startupSplit: (vendor: Int, yours: Int)?,
                                       contextWindow: Int, totals: ComparableTotals, commonDays: Int,
                                       agent: AgentKind, projects: Int) -> Sentence? {
        var clauses: [String] = []
        if let m = startupMedian {
            var c: String
            if agent == .claude, contextWindow > 0 {
                c = "Before your first prompt Claude Code loads a median \(Format.tokens(m)) of its \(Format.tokens(contextWindow)) window"
                // "Typically", as on the tile: two medians taken across projects do not add up to a third.
                if let split = startupSplit { c += "; estimated named setup components are ≈\(Format.tokens(split.yours))" }
            } else {
                c = "At the first model request \(agent.displayName) carried a median \(Format.tokens(m)) context tokens"
            }
            if projects > 0 { c += " across \(Format.count(projects, "project")) with a measured first turn" }
            clauses.append(c)
        }
        let total = totals.usage.total
        if total > 0 {
            if totals.usageUnrecorded + totals.usagePartial > 0 {
                clauses.append("the agents recorded \(Format.tokens(total)) tokens in the last \(Format.count(commonDays, "day")); "
                    + ComparableTotals.missingCounters(none: totals.usageUnrecorded, partial: totals.usagePartial, verb: "had"))
            } else {
                let share = Double(totals.usage.cacheRead) / Double(total)
                clauses.append("of the \(Format.tokens(total)) tokens your agents spent in the last \(Format.count(commonDays, "day")), "
                               + "\(Format.percent(share, digits: 1)) were cache reads — context the sessions had already sent")
            }
        }
        guard !clauses.isEmpty else { return nil }
        // Either clause can lead, so the sentence is capitalised once assembled rather than written
        // capitalised twice.
        let text = sentenceCased(clauses.joined(separator: "; ")) + "."
        var working = ""
        if startupMedian != nil {
            working = agent == .claude
                ? "Startup is the median measured first-turn context across the projects with Claude Code sessions, "
                    + "against the window Herdway reads for the model; the split is what the forecast can name as yours "
                    + "(instruction files, rules, skills, sub-agents, MCP schemas) against the vendor's own system prompt. "
                : "Startup is the median of each measured project's first-turn context for \(agent.displayName). "
                    + "It includes the agent's own prompt and tools; Herdway does not claim an exact vendor/setup split for this agent. "
        }
        working += "Cache reads are the agents' own `cache_read_input_tokens`, over the same window as the two tiles "
            + "below, which the strip under them explains."
        if startupMedian != nil {
            working += " The two numbers are not shares of one total: startup is charged once per session, a cache read on every turn."
        }
        if totals.excludedRecords > 0 {
            working += " \(Format.count(totals.excludedRecords, "record")) older than that window "
                + "\(totals.excludedRecords == 1 ? "is" : "are") not counted, as on the tiles."
        }
        return Sentence(topic: .tokens,
                        headline: tokensHeadline(startupMedian: startupMedian, startupSplit: startupSplit,
                                                 contextWindow: contextWindow, totals: totals, commonDays: commonDays,
                                                 agent: agent, projects: projects),
                        text: text, working: working, destination: .section(.sessions))
    }

    // MARK: Quota

    private static func quotaSentence(_ quota: QuotaSnapshot, lead: QuotaReading?, spender: QuotaSpender?) -> Sentence? {
        // No cached window: no sentence. Herdway never asks a vendor API for one.
        guard let reading = lead else { return nil }
        let w = reading.window
        var text = "\(w.agent.shortName)'s \(w.label) window"
        if w.isActive && reading.isFresh { text += ", the one \(w.agent.displayName) marks active," }
        // A window whose own reset time has passed is not a current percentage. Printing "is 32 % spent and
        // resets 2 hours ago" stated a past reset in the present tense; the reading says it has reset and
        // that Herdway is waiting for a newer record, which is what it is doing.
        var statesShare = false
        if reading.hasReset {
            text += " reached its recorded reset time; \(w.agent.displayName) has not written a newer reading yet"
        } else if reading.remaining == nil {
            // `usedPercentWhole` clamps whatever it is handed, so a percentage that is not a number came out
            // of the branch below as "is 0% spent" — a full window, stated as measured, for a reading nobody
            // could read. Every other surface says so instead; see `QuotaReading.menuTitle`.
            // The comma the active-window clause above ends on would sit in front of the colon: "…marks active,:".
            if text.hasSuffix(",") { text.removeLast() }
            text += ": \(w.agent.displayName) cached a percentage Herdway cannot use, so nothing is stated about what is left"
        } else {
            // "79%", as the card beside it and the menu bar write it. The strip said "79 % spent" two lines under
            // "90.5% were cache reads".
            text += reading.isFresh ? " is \(w.usedPercentWhole)% spent" : " was \(w.usedPercentWhole)% spent at the last reading"
            // Measured from the reading's own clock, not from `Date()`. The `hasReset` guard above is taken at
            // the instant the strip is built; this clause was taken at the instant the string was, and with the
            // two apart the branch printed exactly what the comment above says was removed from every surface:
            // "is 90 % spent and resets 2 hours ago", a past reset in the present tense.
            //
            // Still the coarse wording rather than `QuotaReading.menuResetClause`'s minute-precise one. The
            // strip is rebuilt only when the lead window or its reset state changes (`AppModel.sampleRuntime`,
            // which is what keeps the idle cost T6 measured), so a frozen "resets in 2h 3m" would be wrong
            // within the minute while "in 3 hr" stays true for an hour.
            if let r = w.resetsAt { text += " and resets \(Format.relative(r, to: reading.now))" }
            if let s = spender {
                // "most of it went to" was an adjective the number beside it contradicted: the share printed
                // here is the largest single one, not a majority — 27 % of a window is the largest share of it
                // and nothing like most of it. The claim is now exactly what the percentage supports.
                // The name is the project's, or the session's, or neither — and "neither" still carries the
                // share, which is the measured part. See `QuotaSpender.project`.
                //
                // The share is one session's, with the runs it spawned: the card's row. "went to atlas-web" gave it
                // to the whole project, so a project of three sessions that together spent 70 % read as losing to
                // the one with a single 30 % session, and the project named was credited with less than it spent.
                let where_ = s.project.map { "to a session in \($0)" } ?? s.session.map { "to the session “\($0)”" } ?? "to one session with no project folder recorded"
                text += "; the largest share went \(where_) (\(Format.percent(s.share)) of \(s.basis))"
                statesShare = true
            }
        }
        var working = "As \(w.agent.displayName) cached it"
            + (w.fetchedAt.map { " at \(Format.date($0))" } ?? "")
            + " in \(w.source). Herdway mirrors the vendor's own number and never asks its API, so the figure is as "
            + "fresh as that cache and no fresher."
        if quota.windows.count > 1 {
            // Why *this* window leads, said about the windows on this Mac rather than as a sorting rule. The
            // rule itself ("usable percentages … then the most-used") is one sentence in the menu's own hover
            // and reads the same for every snapshot; printed here it answered a question nobody asked, and
            // stopped answering the one they did — which of my windows is this, and what happened to the
            // one my agent says is in force.
            //
            // Three cases, and the middle one has to say what actually disqualified the active window.
            // Freshness now ranks above `isActive`, so an active window with a real but hours-old reading can
            // lose the lead — and calling that "no current reading" was false about a window that has one.
            let active = quota.windows.first { $0.isActive && $0.id != w.id }
            working += " \(quota.windows.count) windows are cached; this is "
            if w.isActive {
                working += "the one the vendor marks currently in force"
            } else if let active {
                let other = QuotaReading(window: active, now: reading.now)
                let why = other.remaining == nil ? "has no current reading"
                    : active.fetchedAt.map { "was last read \(Format.relative($0, to: reading.now))" }
                        ?? "carries no reading time"
                working += "the leading window still in force — the one \(active.agent.displayName) marks active \(why)"
            } else if quota.windows.contains(where: { $0.id != w.id && $0.usedPercent.isFinite && $0.usedPercent > w.usedPercent }) {
                // A recent reading leads an older one and a window past its reset (`QuotaSnapshot.precedes`), so
                // the lead is not always the most spent: "the highest of them" was said of a 30 % window read five
                // minutes ago beside a 72 % one read two days ago.
                working += "the highest among the most recent readings — a window showing more was read earlier or is past its reset — and none is marked active"
            } else {
                working += "the highest of them, and none is marked active"
            }
            working += ". The rest are in the Quota windows card below."
        }
        if w.isScoped, let scope = w.scopeLabel {
            working += " It is scoped to \(scope), so it counts only part of what runs against the account."
        }
        // Only beside a sentence that states the share: a window past its reset, or one with no usable percentage, says
        // nothing of one, and its ⓘ explained a share that was not there.
        if let s = spender, statesShare {
            working += " The share is of \(s.basis), which is the unit the card's own rows are ranked and "
                + "divided by — and a proxy either way: neither vendor publishes how each token is weighted "
                + "against the limit."
        }
        if !quota.expiredWindows.isEmpty {
            let n = quota.expiredWindows.count
            working += " \(Format.count(n, "cached window")) \(n == 1 ? "has" : "have") already reset and "
                + "\(n == 1 ? "is" : "are") not counted here."
        }
        return Sentence(topic: .quota, headline: quotaHeadline(reading), text: text + ".", working: working,
                        destination: .card(id: OverviewVerdict.quotaCardAnchor, label: "Quota windows"))
    }

    // MARK: Headlines
    //
    // Each is the sentence's conclusion with its number beside it. The thresholds are the ones the rest of the
    // app already draws: "most" is a share of one half, "running low" is the cards' 80 % line, "nearly used
    // up" their 95 % line. The two setup thresholds are this file's own and are named here so a test can hold
    // them: a second of hooks and MCP start-up in a session is negligible, five seconds is something a person
    // waits for.

    /// Claude Code keeps a project's last-session counters until that project is opened again, so a stale
    /// reading ("recorded hooks reached 10.5 s in <project> in the last session") could lead the Overview months
    /// after that session ran. Only a last session inside this window speaks for the
    /// setup as it is now. One dated more than a day ahead of this Mac's clock is not a reading of now. A counter with
    /// no start time is kept, as before: every counter Claude Code writes today has one, and an older Claude Code that
    /// wrote none would otherwise lose the line altogether.
    static let recentLatencyDays: Double = 30

    static func isRecent(_ b: LatencyBreakdown, now: Date) -> Bool {
        guard let when = b.when else { return true }
        let age = now.timeIntervalSince(when)
        return age >= -86_400 && age <= recentLatencyDays * 86_400
    }

    /// Hooks and MCP start-up at or above this, in one project's last session, lead the time headline.
    static let noticeableSetupMs: Double = 5_000
    /// Below this the headline calls setup overhead negligible; between the two, small.
    static let negligibleSetupMs: Double = 1_000
    /// Instruction files, rules, skills, sub-agents and MCP schemas of your own at or above this, per session
    /// start, lead the tokens headline — the Doctor's own heavy-startup line is 25K over everything loaded.
    static let heavyOwnStartupTokens = 10_000

    static func timeHeadline(_ a: TimeAttribution) -> String {
        let setup: String? = a.setupProjects > 0 ? Format.duration(a.setupWorstMs / 1000) : nil
        if let setup, a.setupWorstMs >= noticeableSetupMs {
            let where_ = a.setupWorstProject.map { " in \($0)" } ?? ""
            return "Recorded hooks reached \(setup)\(where_) in the last session"
        }
        if let median = a.medianAPIShare {
            var s = median >= 0.5 ? "Recorded API requests account for most API + tool time"
                                  : "Recorded tool execution accounts for most API + tool time"
            if let setup {
                s += "; recorded hooks reached at most \(setup)"
            }
            return s
        }
        if let setup { return "No API time recorded in the last sessions; hooks reached at most \(setup) where measured" }
        if a.setupBenchProjects > 0 { return "Only separate MCP initialization benchmarks are available for these projects" }
        return "No API timing recorded in the last sessions"
    }

    static func tokensHeadline(startupMedian: Int?, startupSplit: (vendor: Int, yours: Int)?,
                               contextWindow: Int, totals: ComparableTotals, commonDays: Int,
                               agent: AgentKind = .claude, projects: Int = 0) -> String {
        if let m = startupMedian, agent != .claude || contextWindow <= 0 {
            let sample = projects == 1 ? "in one measured project" : projects > 1 ? "across \(projects) projects" : "in measured sessions"
            return "\(agent.displayName) starts with a median \(Format.tokens(m)) context tokens \(sample)"
        }
        if let m = startupMedian, contextWindow > 0 {
            if let split = startupSplit {
                if split.yours >= heavyOwnStartupTokens {
                    return "Estimated named setup is ≈\(Format.tokens(split.yours)) tokens beside a \(Format.tokens(m)) measured startup median"
                }
                // "mostly the vendor's" is a claim about the share, so it is taken from the share and not from
                // the threshold above it. The two numbers are separate medians over the same projects —
                // `startupMedian` is measured, `split.yours` forecast — so the forecast can stand at or above
                // the measurement it is quoted against; `ContextForecast.unattributedStartup` records exactly
                // that case, and the Doctor's heavy-startup detail already prints it. Under 10K of your own
                // in a 12K startup, this headline said "mostly Claude Code's own" above "≈9K of the 12K
                // tokens loaded comes from your setup", which is the sentence contradicting its own numbers.
                guard split.yours * 2 < m else {
                    return "Estimated named setup is ≈\(Format.tokens(split.yours)) beside \(Format.tokens(m)) measured first-turn context"
                }
                return "Measured startup context is \(Format.tokens(m)) median; named setup is estimated at ≈\(Format.tokens(split.yours))"
            }
            return "Measured first-turn context is \(Format.tokens(m)) median, \(Format.percent(Double(m) / Double(contextWindow))) of the \(Format.tokens(contextWindow)) window"
        }
        let total = totals.usage.total
        if totals.usageUnrecorded + totals.usagePartial > 0 {
            // Tokens, not counters: "1.20M token counters recorded" stated 1.2 million counters.
            return total > 0 ? "\(Format.tokens(total)) tokens recorded in the last \(Format.count(commonDays, "day")); some sessions are incomplete"
                : "Token usage was not recorded for these sessions"
        }
        guard total > 0 else { return "" }
        let share = Double(totals.usage.cacheRead) / Double(total)
        return "\(Format.percent(share, digits: 1)) of the tokens your agents spent in the last \(Format.count(commonDays, "day")) were cache reads"
    }

    static func quotaHeadline(_ reading: QuotaReading) -> String {
        let w = reading.window
        let name = "\(w.agent.shortName)'s \(w.label) window"
        if reading.hasReset { return "\(name): reset time passed — waiting for a newer reading" }
        // A percentage Herdway cannot use is not a percentage of zero. The menu bar has read this state as
        // "no reading" since round 10 and prints no number for it; this line printed "— left" beside a
        // sentence that called the same window "0% spent".
        if reading.remaining == nil {
            return "\(name): no reading — \(w.agent.displayName) cached a percentage Herdway cannot use"
        }
        if !reading.isFresh { return "\(name): \(reading.percentLabel) left at last reading — check current usage in \(w.agent.displayName)" }
        // The coarse clock, as the sentence under it: the strip is rebuilt when the lead changes, not by the minute.
        let reset = w.resetsAt.map { ", resets \(Format.relative($0, to: reading.now))" } ?? ""
        if w.spendControlReached == true { return "\(name): spend control reached\(reset)" }
        if w.usedPercent >= 100 { return "\(name) limit reached\(reset)" }
        if w.severity >= .high { return "\(name) is nearly used up: \(reading.percentLabel) left\(reset)" }
        if w.severity == .medium { return "\(name) is running low: \(reading.percentLabel) left\(reset)" }
        return "\(name): \(reading.percentLabel) left\(reset)"
    }

    private static func sentenceCased(_ s: String) -> String {
        guard let f = s.first else { return s }
        return f.uppercased() + s.dropFirst()
    }

    /// The scroll id of the Overview's own quota card. The working for the quota sentence is on the same
    /// screen, so its link scrolls rather than navigates.
    static let quotaCardAnchor = "overview.quota"

    /// The scroll id of the verdict strip. `ScreenNote.verdictProvenance` has declared this anchor since the
    /// note catalogue was written, and no view carried it — the note pointed at nothing. It does now.
    static let verdictAnchor = "overview.verdict"
}
