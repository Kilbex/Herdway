import Foundation

// MARK: - T77 · Your week: the activity calendar
//
// EXPERIENCE_PLAN §5.6 and T77 — "when did I do that, and can I pick it back up?" (S2, E13). Thirteen weeks of
// sessions as a grid of days in the Sessions header, a compact copy under the Overview's Your week with at most
// three measured facts, and a click on a day that filters the table to it.
//
// What a day is. A record belongs to the local calendar day its anchor falls on — `ComparableTotals.anchor`, the
// start (or, with none, the end) that the daily chart and the two headline tiles already charge a record to —
// bucketed with `Calendar.startOfDay`, so a 23-hour spring-forward day and a 25-hour fall-back day are one day
// each and nothing slides into a neighbour. The grid is walked with `Calendar.date(byAdding: .day…)`, never in
// 86,400-second steps: from the midnight that begins a fall-back day, 86,400 s lands at 11 PM the same day, and
// the next "day" would have been that one again.
//
// What a day says. Sessions are what a person started: top-level records that are not empty runs, which are the
// rows the Sessions table lists for that day with its default filters. Tokens are what that day's records —
// sessions and the runs they spawned — measured, each record's `usage.total` as `AppModel.buildDailyPoints` sums it
// for the daily chart, so the two agree on a day (a test pins them together). The one difference is deliberate: a
// record with no counter adds nothing here, as the table prints its tokens "not recorded". Copilot CLI writes no
// token counter at all (its reader stamps `usageAvailability = .absent` on every record, with zero usage), and a
// Codex thread is `.absent`, also with zero usage, when its rollout yielded no counter and its state row recorded no
// tokens (`SessionIndexer`, the `counterRead` rule), and so is an Antigravity conversation stored in its older,
// encrypted format; a Claude Code record keeps only the counters every one of its messages carried, so in principle it
// can be left with none and a nonzero sum, which the chart would count and this does not. A day of only such records is drawn with its own pattern and said as "activity without
// token counters", never as a zero. A day Herdway did not index is "not indexed", never an empty day.

/// What one local calendar day holds.
struct ActivityDay: Hashable, Sendable {
    /// Local midnight: the calendar's `startOfDay`, which is what keys a day everywhere in this file.
    let day: Date
    /// Sessions a person started that day — top-level records that are not empty runs.
    var sessions = 0
    /// Spawned runs that started that day, whichever day their session started.
    var spawnedRuns = 0
    /// What that day's records with a token counter measured, each record's `usage.total` as the daily chart sums it.
    var tokens = 0
    /// Records (sessions and spawned runs) carrying at least one token counter, and records carrying none.
    /// Empty runs are in neither: the table folds them away, and a run that did nothing is not activity.
    var recordsWithCounters = 0
    var recordsWithoutCounters = 0
    /// Of the records with counters, those whose counters are partial: the total is then a recorded subset.
    var recordsWithPartialCounters = 0
    /// The sessions among `recordsWithoutCounters`, which is the number a sentence about the day names.
    var sessionsWithoutCounters = 0
    /// Sessions per project, by the folder's name. A session with no recorded folder is counted in `sessions`
    /// and named nowhere: "/" is not a project (see `Format.projectName`).
    var projects: [String: Int] = [:]
    var agents: Set<AgentKind> = []

    init(day: Date) { self.day = day }

    var hasActivity: Bool { sessions > 0 || recordsWithCounters > 0 || recordsWithoutCounters > 0 }

    /// Projects with the most sessions first, ties by name, so two scans of the same day name them in one order.
    var rankedProjects: [String] {
        projects.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
    }

    mutating func add(_ record: SessionRecord) {
        guard !record.isEmptyRun else { return }
        agents.insert(record.agent)
        if record.isChild {
            spawnedRuns += 1
        } else {
            sessions += 1
            if let name = record.associatedProjectName { projects[name, default: 0] += 1 }
        }
        let availability = record.effectiveUsageAvailability
        if availability.hasAny {
            recordsWithCounters += 1
            tokens += record.usage.total
            if availability.isPartial { recordsWithPartialCounters += 1 }
        } else {
            recordsWithoutCounters += 1
            if !record.isChild { sessionsWithoutCounters += 1 }
        }
    }
}

/// An agent whose own retention is shorter than the history window, named on the days it no longer covers.
struct RetentionLimit: Hashable, Sendable {
    let agent: AgentKind
    let days: Int
    let isDefault: Bool
}

/// The facts under the Overview's Your week, from the last seven local days. Each is a count or a span the records
/// state; none ranks what anything cost (EXPERIENCE_PLAN principle 8 and §10: no streaks, no "tokens burned",
/// nothing that rewards spending quota).
struct WeekFacts: Hashable, Sendable {
    struct BusiestDay: Hashable, Sendable {
        let day: Date
        let sessions: Int
    }
    struct LongestSession: Hashable, Sendable {
        let sessionID: SessionRecord.ID
        let seconds: TimeInterval
        let started: Date
        let project: String?
        let agent: AgentKind
    }
    struct Skill: Hashable, Sendable {
        let name: String
        let uses: Int
    }
    var busiest: BusiestDay?
    var longest: LongestSession?
    var skill: Skill?
    /// The first of the seven days the facts are taken over.
    var since: Date?

    var isEmpty: Bool { busiest == nil && longest == nil && skill == nil }
}

/// Thirteen weeks of days, each classified once per scan — never in a view body.
struct ActivityCalendar: Sendable {
    /// How a day is drawn.
    enum Kind: Hashable, Sendable {
        /// After today: no cell at all.
        case future
        /// Herdway has no full record of the day, so its emptiness says nothing.
        case notIndexed(NotIndexed)
        /// Indexed, and nothing was started.
        case quiet
        /// Tokens measured, shaded 1 (least) to 4 (most) among the days in view.
        case measured(level: Int)
        /// Activity whose records carry no token counter: patterned, never shaded as a zero.
        case unrecorded
    }

    enum NotIndexed: Hashable, Sendable {
        /// Older than the history window Herdway indexes (Settings ▸ History window).
        case beforeWindow
        /// Older than what an agent with sessions still keeps: Claude Code deletes transcripts after
        /// `cleanupPeriodDays`, 30 by default. The window every such agent still covers is
        /// `HistoryCoverage.commonStart`, the boundary the Overview's daily chart already draws.
        case historyNotKept
        /// After the last index pass: nothing from that day has been read yet.
        case notYetRead
    }

    struct Cell: Identifiable, Hashable, Sendable {
        let day: Date
        /// The column, 0 being the oldest week.
        let week: Int
        /// The row, 0 being the calendar's first weekday (Sunday in the US, Monday in most of Europe).
        let weekday: Int
        let kind: Kind
        /// What the day holds, when it holds anything.
        let activity: ActivityDay?
        /// Activity on a day that some agent with sessions no longer keeps, so it may be only part of the day.
        let partlyIndexed: Bool
        /// The hover, and what VoiceOver says. Built with the calendar, once per scan, so a render formats nothing.
        var help = ""
        var spoken = ""
        var id: Date { day }
    }

    struct MonthLabel: Hashable, Sendable {
        let week: Int
        let text: String
    }

    static let defaultWeeks = 13

    var weeks = ActivityCalendar.defaultWeeks
    var cells: [Cell] = []
    /// Month names over the columns where a month begins, spaced so two never print over each other.
    var months: [MonthLabel] = []
    /// Short weekday names, row by row from the calendar's first weekday.
    var weekdaySymbols: [String] = []
    /// The calendar every date here was computed in, so the table's filter cuts exactly the same days.
    var calendar: Calendar = .current
    /// Local midnight of the day this was built for. The model rebuilds it when the day turns.
    var today: Date?
    var windowStart: Date?
    var keptSince: Date?
    var indexedThrough: Date?
    var requestedDays = 90
    var shortRetention: [RetentionLimit] = []
    var facts = WeekFacts()

    var isEmpty: Bool { cells.isEmpty }
    /// Days in view: every day up to and including today.
    var visibleCells: [Cell] { cells.filter { $0.kind != .future } }
    var hasActivity: Bool { cells.contains { $0.activity != nil } }

    func cell(for day: Date) -> Cell? {
        let key = calendar.startOfDay(for: day)
        return cells.first { $0.day == key }
    }

    /// The local day `day` falls in, as an interval: 23 hours on a spring-forward day, 25 on a fall-back day.
    func interval(of day: Date) -> DateInterval? {
        calendar.dateInterval(of: .day, for: day)
    }

    // MARK: Building

    /// The calendar for `records` as of `now`.
    ///
    /// `history` supplies the window that was asked for and the one every agent with sessions still keeps
    /// (`commonStart`); `indexedAt` is when the index was built, after which nothing has been read. Pure, so a
    /// test can pin `now` and a calendar whose time zone has a daylight-saving change inside the 13 weeks.
    static func build(records: [SessionRecord], history: HistoryCoverage, indexedAt: Date?,
                      now: Date, calendar: Calendar, weeks: Int = ActivityCalendar.defaultWeeks) -> ActivityCalendar {
        let today = calendar.startOfDay(for: now)
        guard weeks > 0,
              let thisWeek = calendar.dateInterval(of: .weekOfYear, for: today)?.start,
              let firstRaw = calendar.date(byAdding: .day, value: -7 * (weeks - 1), to: thisWeek),
              let tomorrowRaw = calendar.date(byAdding: .day, value: 1, to: today) else { return ActivityCalendar() }
        let first = calendar.startOfDay(for: firstRaw)
        let tomorrow = calendar.startOfDay(for: tomorrowRaw)
        let weekStart = calendar.date(byAdding: .day, value: -6, to: today).map(calendar.startOfDay(for:)) ?? today

        // One pass over the index: the days in view, and what the last seven of them held.
        var days: [Date: ActivityDay] = [:]
        var longest: WeekFacts.LongestSession?
        var skillUses: [String: Int] = [:]
        for record in records {
            guard let anchor = ComparableTotals.anchor(record), anchor >= first, anchor < tomorrow else { continue }
            let key = calendar.startOfDay(for: anchor)
            days[key, default: ActivityDay(day: key)].add(record)
            guard anchor >= weekStart, !record.isEmptyRun else { continue }
            for (name, uses) in record.skillsInvoked where uses > 0 { skillUses[name, default: 0] += uses }
            // Longest first; a tie goes to the later start, then to the id, so a rescan names the same session.
            if !record.isChild, let seconds = record.durationSeconds, seconds > 0,
               longest.map({ (seconds, anchor, record.id) > ($0.seconds, $0.started, $0.sessionID) }) ?? true {
                longest = WeekFacts.LongestSession(sessionID: record.id, seconds: seconds, started: anchor,
                                                   project: record.associatedProjectName, agent: record.agent)
            }
        }

        // The shade is a rank among the days in view, in quarters: a day's token total here runs from thousands to
        // tens of millions, and a scale against the busiest day would leave nearly every other day in its lightest step.
        let measured = days.values.filter { $0.recordsWithCounters > 0 && $0.tokens > 0 }.map(\.tokens).sorted()

        // The window the index was built over, measured from when it was built: what it cut off is what it read.
        let reference = indexedAt ?? now
        let windowStart = reference.addingTimeInterval(-Double(max(1, history.requestedDays)) * 86_400)
        // An agent with sessions that keeps less than the window (`HistoryCoverage.truncated`) bounds what can be
        // said about older days; `commonStart` is that bound. It is measured from now, as the agent's own deletion
        // is, so without such an agent it is only the window again on another clock and is not used: with a stale
        // index the two clocks would otherwise disagree about a day and blame a retention nobody has.
        let shortRetention = history.truncated.filter { $0.records > 0 }.compactMap { depth in
            depth.retentionDays.map { RetentionLimit(agent: depth.agent, days: $0, isDefault: depth.retentionIsDefault) }
        }
        let keptSince = shortRetention.isEmpty ? windowStart : max(windowStart, history.commonStart)
        let lastRead = indexedAt.map(calendar.startOfDay(for:))

        var result = ActivityCalendar()
        result.weeks = weeks
        result.calendar = calendar
        result.today = today
        result.windowStart = windowStart
        result.keptSince = keptSince
        result.indexedThrough = indexedAt
        result.requestedDays = history.requestedDays
        result.shortRetention = shortRetention

        let formatters = ActivityCalendarCopy.Formatters(calendar: calendar)
        var cells: [Cell] = []
        cells.reserveCapacity(weeks * 7)
        for offset in 0..<(weeks * 7) {
            guard let raw = calendar.date(byAdding: .day, value: offset, to: first) else { continue }
            let day = calendar.startOfDay(for: raw)
            let activity = days[day].flatMap { $0.hasActivity ? $0 : nil }
            let kind: Kind
            if day > today {
                kind = .future
            } else if let activity {
                kind = activity.recordsWithCounters > 0 ? .measured(level: level(activity.tokens, among: measured)) : .unrecorded
            } else if let lastRead, day > lastRead {
                kind = .notIndexed(.notYetRead)
            } else if day < windowStart {
                kind = .notIndexed(.beforeWindow)
            } else if day < keptSince {
                kind = .notIndexed(.historyNotKept)
            } else {
                kind = .quiet
            }
            var cell = Cell(day: day, week: offset / 7, weekday: offset % 7, kind: kind, activity: activity,
                            partlyIndexed: activity != nil && day < keptSince)
            cell.help = ActivityCalendarCopy.help(cell, in: result, formatters: formatters)
            cell.spoken = ActivityCalendarCopy.spoken(cell, in: result, formatters: formatters)
            cells.append(cell)
        }
        result.cells = cells
        result.months = monthLabels(cells: cells, weeks: weeks, calendar: calendar, formatters: formatters)
        result.weekdaySymbols = (0..<7).compactMap { row in
            cells.first { $0.weekday == row }.map { formatters.weekday.string(from: $0.day) }
        }

        // The busiest of the last seven days by sessions started (a tie goes to the later day), the longest session,
        // and the skill invoked most (a tie goes to the name).
        var facts = WeekFacts(since: weekStart)
        if let busiest = days.values.filter({ $0.day >= weekStart && $0.sessions > 0 })
            .max(by: { ($0.sessions, $0.day) < ($1.sessions, $1.day) }) {
            facts.busiest = WeekFacts.BusiestDay(day: busiest.day, sessions: busiest.sessions)
        }
        facts.longest = longest
        if let top = skillUses.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) {
            facts.skill = WeekFacts.Skill(name: top.key, uses: top.value)
        }
        result.facts = facts
        return result
    }

    /// The step a day's total takes among `sorted`, the measured days in view: the share of them at or below it, in
    /// quarters — 1 for the lightest quarter, 4 for the busiest. The busiest day in view is always the darkest, and
    /// days with equal totals share a step. (Nearest-rank cut points did neither: with two measured days the busier
    /// one was the third step.) A day whose counters were present and read zero is still a day with sessions, so it
    /// takes the lightest step and never the empty cell's.
    static func level(_ tokens: Int, among sorted: [Int]) -> Int {
        guard tokens > 0, !sorted.isEmpty else { return 1 }
        // Binary search for the count of totals at or below `tokens`.
        var low = 0, high = sorted.count
        while low < high {
            let mid = (low + high) / 2
            if sorted[mid] <= tokens { low = mid + 1 } else { high = mid }
        }
        return max(1, min(4, Int((4 * Double(low) / Double(sorted.count)).rounded(.up))))
    }

    /// A month's name over the first column whose top day is in it. A label closer than `spacing` columns to the
    /// next one is left out — the first column's, usually — since the two would print over each other.
    static func monthLabels(cells: [Cell], weeks: Int, calendar: Calendar,
                            formatters: ActivityCalendarCopy.Formatters, spacing: Int = 3) -> [MonthLabel] {
        var starts: [(week: Int, day: Date)] = []
        var previousMonth: Int?
        for week in 0..<weeks {
            guard let top = cells.first(where: { $0.week == week && $0.weekday == 0 }) else { continue }
            let month = calendar.component(.month, from: top.day)
            if month != previousMonth { starts.append((week, top.day)) }
            previousMonth = month
        }
        var labels: [MonthLabel] = []
        for (index, start) in starts.enumerated() {
            if let next = starts.dropFirst(index + 1).first, next.week - start.week < spacing { continue }
            labels.append(MonthLabel(week: start.week, text: formatters.month.string(from: start.day)))
        }
        return labels
    }

    // MARK: Moving between days

    enum Move: Sendable { case previousDay, nextDay, previousWeek, nextWeek }

    /// Where an arrow key goes from `day`: ↑/↓ a day, ←/→ a week, in the grid's column-major order — so ↓ from the
    /// bottom row is the next week's first day, which is simply the next day. At an edge it stays put: there is
    /// nothing before the first day in view and nothing after today.
    func moving(_ day: Date, _ move: Move) -> Date {
        let visible = visibleCells
        guard let first = visible.first?.day, let last = visible.last?.day else { return day }
        let from = calendar.startOfDay(for: day)
        // A cursor left on a day the grid no longer shows — the oldest week dropped at the turn of a week while
        // the grid had focus — comes back to the nearest day it does show; every move but one left it stranded
        // there (review, 2026-10-04).
        if from < first { return first }
        if from > last { return last }
        let steps: Int
        switch move {
        case .previousDay: steps = -1
        case .nextDay: steps = 1
        case .previousWeek: steps = -7
        case .nextWeek: steps = 7
        }
        guard let raw = calendar.date(byAdding: .day, value: steps, to: from) else { return from }
        let target = calendar.startOfDay(for: raw)
        return target < first || target > last ? from : target
    }

    /// The day the keyboard starts on: the one selected when it is in view, otherwise today.
    /// `cursor` while the grid still shows that day, else where a cursor starts.
    func cursorDay(_ cursor: Date?, selection: Date?) -> Date? {
        if let cursor, let cell = cell(for: cursor), cell.kind != .future { return cell.day }
        return startingDay(selection: selection)
    }

    func startingDay(selection: Date?) -> Date? {
        if let selection, let cell = cell(for: selection), cell.kind != .future { return cell.day }
        return visibleCells.last?.day
    }
}

// MARK: - What the calendar says

/// Every sentence the calendar prints or speaks, apart from the views, so each can be asserted.
///
/// Dates are formatted with fixed English patterns in the calendar's own time zone, as `QuotaRunway.clock` does:
/// the rest of the app's copy is English, and a test that pins a time zone reads the same day names on any Mac.
enum ActivityCalendarCopy {
    /// Made once per build of the calendar, not once per cell.
    struct Formatters {
        let short: DateFormatter
        let spokenDay: DateFormatter
        let month: DateFormatter
        let weekday: DateFormatter

        init(calendar: Calendar) {
            func make(_ format: String) -> DateFormatter {
                let f = DateFormatter()
                f.calendar = calendar
                f.timeZone = calendar.timeZone
                f.locale = Locale(identifier: "en_US_POSIX")
                f.dateFormat = format
                return f
            }
            short = make("EEE, MMM d")
            spokenDay = make("EEEE, MMMM d")
            month = make("MMM")
            weekday = make("EEE")
        }
    }

    /// "Tue, Sep 22".
    static func shortDay(_ day: Date, calendar: Calendar) -> String { Formatters(calendar: calendar).short.string(from: day) }
    /// "Tuesday, September 22".
    static func spokenDay(_ day: Date, calendar: Calendar) -> String { Formatters(calendar: calendar).spokenDay.string(from: day) }

    static func sessions(_ n: Int) -> String { Format.count(n, "session") }

    /// "1.90M tokens measured", with "(partial)" when a counter was.
    static func measuredTokens(_ day: ActivityDay) -> String {
        Format.tokens(day.tokens) + " tokens measured" + (day.recordsWithPartialCounters > 0 ? " (partial)" : "")
    }

    /// A token total in words a screen reader says well: "about 1.9 million tokens", "512 tokens". "about" only
    /// where the figure was rounded.
    static func spokenTokens(_ n: Int) -> String {
        guard n >= 1_000 else { return "\(n) token\(n == 1 ? "" : "s")" }
        let value: Double, unit: String
        if n < 999_500 { value = Double(n) / 1_000; unit = "thousand" }
        else if n < 999_500_000 { value = Double(n) / 1_000_000; unit = "million" }
        else { value = Double(n) / 1_000_000_000; unit = "billion" }
        let rounded = value < 9.95 ? (value * 10).rounded() / 10 : value.rounded()
        let figure = rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
        return (abs(rounded - value) < 1e-9 ? "" : "about ") + "\(figure) \(unit) tokens"
    }

    /// "atlas-web, orbit-cli +2", or nil when no session that day recorded a folder.
    static func projects(_ day: ActivityDay, limit: Int = 2) -> String? {
        let ranked = day.rankedProjects
        guard !ranked.isEmpty else { return nil }
        let rest = ranked.count - min(limit, ranked.count)
        return ranked.prefix(limit).joined(separator: ", ") + (rest > 0 ? " +\(rest)" : "")
    }

    /// Why a day is not indexed, as a clause.
    static func notIndexed(_ why: ActivityCalendar.NotIndexed, in calendar: ActivityCalendar) -> String {
        switch why {
        case .beforeWindow:
            return "older than the \(calendar.requestedDays)-day history window"
        case .historyNotKept:
            guard !calendar.shortRetention.isEmpty else { return "older than the history every agent still keeps" }
            return Format.list(calendar.shortRetention.map {
                "\($0.agent.displayName) deletes transcripts after \(Format.count($0.days, "day"))"
            })
        case .notYetRead:
            // Against the day the calendar was built for, not `Date()`, so the clause is a function of its inputs.
            return calendar.indexedThrough.map {
                "last read \(Format.shortDate($0, now: calendar.today ?? $0, calendar: calendar.calendar))"
            } ?? "not read yet"
        }
    }

    /// What follows the date on the filter chip: "14 sessions · atlas-web, orbit-cli · 1.90M tokens measured".
    static func summary(_ cell: ActivityCalendar.Cell?, in calendar: ActivityCalendar) -> String {
        guard let cell else { return "outside the \(calendar.weeks) weeks in view" }
        switch cell.kind {
        case .future: return "a day still to come"
        case .notIndexed(let why):
            return why == .notYetRead ? "not indexed yet" : "not indexed · " + notIndexed(why, in: calendar)
        case .quiet: return "no sessions"
        case .measured, .unrecorded:
            guard let day = cell.activity else { return "no sessions" }
            var parts: [String] = [day.sessions > 0 ? sessions(day.sessions) : "no new sessions"]
            if let projects = projects(day) { parts.append(projects) }
            if cell.kind == .unrecorded {
                parts.append("no token counters")
            } else {
                parts.append(measuredTokens(day) + (day.sessions > 0 ? "" : " in spawned runs"))
                if day.sessionsWithoutCounters > 0 { parts.append("\(day.sessionsWithoutCounters) without token counters") }
            }
            return parts.joined(separator: " · ")
        }
    }

    /// The hover on a cell: the date, what it held, and why it may be only part of the day.
    static func help(_ cell: ActivityCalendar.Cell, in calendar: ActivityCalendar, formatters: Formatters) -> String {
        let date = formatters.short.string(from: cell.day)
        guard cell.kind != .future else { return date }
        var text = date + " · " + summary(cell, in: calendar)
        // The same reason the day beside it gives: a day before the window was cut by the window, not by an agent's
        // retention — "older than the history every agent still keeps" beside "older than the 30-day history
        // window" (review, 2026-10-04).
        if cell.partlyIndexed {
            let why: ActivityCalendar.NotIndexed = calendar.windowStart.map { cell.day < $0 } == true ? .beforeWindow : .historyNotKept
            text += "\nPartly indexed: " + notIndexed(why, in: calendar) + "."
        }
        return text
    }

    /// What VoiceOver says for a cell: "Tuesday, September 22: 14 sessions, about 1.9 million tokens measured".
    static func spoken(_ cell: ActivityCalendar.Cell, in calendar: ActivityCalendar, formatters: Formatters) -> String {
        let date = formatters.spokenDay.string(from: cell.day)
        switch cell.kind {
        case .future: return date
        case .notIndexed(let why):
            return date + ": " + (why == .notYetRead ? "not indexed yet" : "not indexed, " + notIndexed(why, in: calendar))
        case .quiet: return date + ": no sessions"
        case .unrecorded:
            let started = cell.activity?.sessions ?? 0
            return date + ": " + (started > 0 ? sessions(started) : "spawned runs only") + ", activity without token counters"
                + (cell.partlyIndexed ? ", partly indexed" : "")
        case .measured:
            guard let day = cell.activity else { return date + ": no sessions" }
            var text = date + ": " + (day.sessions > 0
                ? sessions(day.sessions) + ", " + spokenTokens(day.tokens) + " measured"
                : "no new sessions, " + spokenTokens(day.tokens) + " measured in spawned runs")
            if day.recordsWithPartialCounters > 0 { text += ", some counters partial" }
            if day.sessionsWithoutCounters > 0 { text += ", \(sessions(day.sessionsWithoutCounters)) without token counters" }
            if cell.partlyIndexed { text += ", partly indexed" }
            return text
        }
    }

    /// The one sentence the whole chart says, which is what it shows: "Activity calendar, 13 weeks: 46 days with
    /// activity, 8 of them without token counters, 21 days not indexed."
    static func chartSentence(_ calendar: ActivityCalendar) -> String {
        let visible = calendar.visibleCells
        let active = visible.filter { $0.activity != nil }.count
        let unrecorded = visible.filter { $0.kind == .unrecorded }.count
        let notIndexed = visible.filter { if case .notIndexed = $0.kind { return true } else { return false } }.count
        var parts = ["\(Format.count(active, "day")) with activity"]
        if unrecorded > 0 { parts.append("\(unrecorded) of them without token counters") }
        if notIndexed > 0 { parts.append("\(Format.count(notIndexed, "day")) not indexed") }
        return "Activity calendar, \(calendar.weeks) weeks: " + parts.joined(separator: ", ") + "."
    }

    // MARK: The legend

    static let less = "Less"
    static let more = "More"
    static let unrecordedLegend = "no token counters"
    static let notIndexedLegend = "not indexed"
    static let legendHelp = "Shade: tokens your agents measured that day, in four steps from the quietest to the busiest days in view. Pattern: sessions whose agent recorded no token counters — activity, not zero. Dashed: a day Herdway has not indexed, so nothing is known about it. A session sits on the day it started."
    static let legendSpoken = "Shading runs from fewer to more tokens measured. A patterned day had activity without token counters. A dashed day is not indexed."
    static let hint = "Click a day to list its sessions"

    // MARK: The table, filtered to a day

    /// The title over an empty table cut to a day: "Tue, Sep 22 is not indexed", "Nothing listed for Tue, Sep 22".
    static func emptyDayTitle(_ day: Date, cell: ActivityCalendar.Cell?, calendar: Calendar) -> String {
        let name = shortDay(day, calendar: calendar)
        if case .notIndexed = cell?.kind { return name + " is not indexed" }
        return "Nothing listed for " + name
    }

    /// Why the table has no rows for the day it is filtered to.
    static func emptyDayDetail(_ cell: ActivityCalendar.Cell?, in calendar: ActivityCalendar, otherFilters: Bool) -> String {
        guard let cell else { return "That day is outside the \(calendar.weeks) weeks in view." }
        switch cell.kind {
        case .notIndexed(let why):
            return why == .notYetRead ? "Herdway has not read that day yet. Refresh to read your agents' records again."
                                      : "That day is not indexed: " + notIndexed(why, in: calendar) + "."
        case .quiet, .future:
            return "Nothing was started that day in the records Herdway indexed."
        case .measured, .unrecorded:
            if !otherFilters, (cell.activity?.sessions ?? 0) == 0 {
                return "Only runs spawned by earlier sessions ran that day. Turn off Hide spawned runs to list them."
            }
            return "Nothing from that day matches the other filters."
        }
    }

    // MARK: Your week

    static let weekTitle = "Your week"
    static let factsEyebrow = "Last 7 days"
    static let noSessionsThisWeek = "No sessions in the last 7 days."
    static let busiestLabel = "Busiest day"
    static let longestLabel = "Longest session"
    static let skillLabel = "Most-used skill"

    static func busiest(_ fact: WeekFacts.BusiestDay, calendar: Calendar) -> String {
        shortDay(fact.day, calendar: calendar) + " · " + sessions(fact.sessions)
    }

    static func busiestSpoken(_ fact: WeekFacts.BusiestDay, calendar: Calendar) -> String {
        busiestLabel + ": " + spokenDay(fact.day, calendar: calendar) + ", " + sessions(fact.sessions)
    }

    static func longest(_ fact: WeekFacts.LongestSession) -> String {
        Format.duration(fact.seconds) + " · " + (fact.project ?? fact.agent.displayName)
    }

    static func skill(_ fact: WeekFacts.Skill) -> String {
        fact.name + " · " + Format.count(fact.uses, "use")
    }

    static let busiestHelp = "The day in the last 7 with the most sessions started. Opens that day in Sessions."
    static let longestHelp = "From the session's first record to its last, as its agent wrote them; a session resumed later counts the time between. Opens it in Sessions."
    static let skillHelp = "Times a skill was invoked in the last 7 days, counted from Claude Code transcripts — the only records Herdway reads skill use from."
}
