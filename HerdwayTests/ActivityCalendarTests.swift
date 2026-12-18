import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// T77 · Your week: the activity calendar, find-by-day and one-click Resume (EXPERIENCE_PLAN §5.6, §7.2).
//
// The calendar is a pure value built once per scan, so almost everything here is asserted without a window: day
// bucketing across both daylight-saving changes, days with activity but no token counters, an empty history, the
// edge of the thirteen weeks, days an agent no longer keeps, the arrow keys at the grid's edges, the week's facts
// and every sentence. The rest is the real UI: the chip's ✕ pressed through the accessibility tree, the row's
// right-click menu as AppKit builds it, the inspector's button, and renders for review in both appearances.

enum ActivityFixtures {
    /// US Eastern, where both 2026 changes fall inside a thirteen-week window: Mar 8 (2 AM → 3 AM) and Nov 1
    /// (2 AM → 1 AM). Sunday-first, as a US Mac's calendar is, unless asked otherwise.
    static func eastern(firstWeekday: Int = 1) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        c.locale = Locale(identifier: "en_US_POSIX")
        c.firstWeekday = firstWeekday
        return c
    }

    static func at(_ cal: Calendar, _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    static func daysAgo(_ n: Int, from now: Date, _ cal: Calendar, hour: Int = 11) -> Date {
        let day = cal.date(byAdding: .day, value: -n, to: cal.startOfDay(for: now))!
        return cal.date(bySettingHour: hour, minute: 0, second: 0, of: day)!
    }

    /// A window that keeps everything for 90 days: no agent with a shorter retention.
    static let open = HistoryCoverage(requestedDays: 90, agents: [], commonDays: 90, commonStart: .distantPast)

    static func record(_ id: String, agent: AgentKind = .claude, at start: Date, minutes: Double = 30, tokens: Int = 1_000,
                       availability: UsageAvailability? = .complete, project: String = "/code/atlas-web",
                       parent: String? = nil, skills: [String: Int] = [:], resume: String? = nil,
                       transcript: String? = nil, empty: Bool = false) -> SessionRecord {
        var r = SessionRecord(agent: agent, sessionId: id, projectPath: project, title: "Session \(id)", firstPrompt: "",
                              startedAt: start, endedAt: start.addingTimeInterval(minutes * 60),
                              models: empty ? [] : ["claude-opus-5"], usage: empty ? TokenUsage() : TokenUsage(input: tokens),
                              costEstimate: nil, turns: empty ? 0 : 2, userMessages: empty ? 0 : 1, toolCalls: [:], toolResultChars: [:],
                              skillsInvoked: skills, agentsSpawned: [:], commandsInvoked: [:],
                              firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: transcript ?? "/t/\(id).jsonl", transcriptBytes: 1_000, cliVersion: nil,
                              gitBranch: nil, isSubagent: parent != nil, source: nil, resumeCommand: resume)
        r.usageAvailability = availability
        r.parentSessionId = parent
        return r
    }

    /// Copilot CLI writes no token counter at all; its reader stamps `.absent` on every record, and its sessions
    /// live in one database, so a record is never an "empty run".
    static func copilot(_ id: String, at start: Date, project: String = "/code/ledger-api") -> SessionRecord {
        record(id, agent: .copilot, at: start, tokens: 0, availability: .absent, project: project,
               resume: "copilot --resume \(id)", transcript: "db:copilot:\(id)")
    }

    static func build(_ records: [SessionRecord], now: Date, cal: Calendar, history: HistoryCoverage = open,
                      indexedAt: Date? = nil) -> ActivityCalendar {
        ActivityCalendar.build(records: records, history: history, indexedAt: indexedAt ?? now, now: now, calendar: cal)
    }

    /// Every cell a local midnight, one calendar day after the one before it — no day twice, none skipped.
    static func consecutive(_ calendar: ActivityCalendar, _ cal: Calendar) -> Bool {
        Set(calendar.cells.map(\.day)).count == calendar.cells.count
            && calendar.cells.allSatisfy { cal.startOfDay(for: $0.day) == $0.day }
            && zip(calendar.cells, calendar.cells.dropFirst()).allSatisfy { cal.dateComponents([.day], from: $0.day, to: $1.day).day == 1 }
    }

    // MARK: The working-day picture the renders and the Overview's design fixture draw

    /// Thirteen weeks of a Claude Code and Codex user who also runs Copilot CLI now and then: Claude Code's
    /// transcripts reach back 30 days (its default retention), Codex's the whole window, Copilot's days carry no
    /// token counter.
    static func workingRecords(now: Date, cal: Calendar = .current) -> [SessionRecord] {
        var out: [SessionRecord] = []
        let projects = ["/code/atlas-web", "/code/orbit-cli", "/code/ledger-api"]
        for back in 0..<92 {
            guard let day = cal.date(byAdding: .day, value: -back, to: cal.startOfDay(for: now)) else { continue }
            let weekday = cal.component(.weekday, from: day)
            let weekend = weekday == 1 || weekday == 7
            if back <= 29 && (!weekend || back % 3 == 0) {
                let n = weekend ? 1 : 2 + (back * 7) % 6
                for i in 0..<n {
                    let start = day.addingTimeInterval(Double(9 * 3_600 + i * 3_100))
                    out.append(record("c\(back)-\(i)", agent: .claude, at: start,
                                      minutes: Double(20 + (back * 13 + i * 29) % 160),
                                      tokens: 300_000 + ((back * 7_919 + i * 104_729) % 9) * 520_000,
                                      project: projects[(back + i) % 3],
                                      skills: back < 7 ? (i == 0 ? ["release-train": 2] : (i == 1 ? ["cohort-metrics": 1] : [:])) : [:],
                                      resume: "claude --resume c\(back)-\(i)"))
                }
            }
            if !weekend && back % 4 != 1 {
                out.append(record("x\(back)", agent: .codex, at: day.addingTimeInterval(14 * 3_600), minutes: 45,
                                  tokens: 900_000 + (back % 5) * 1_400_000, project: "/code/orbit-cli",
                                  resume: "codex resume x\(back)"))
            }
            if weekday == 7 && back % 2 == 0 && back < 80 {
                out.append(copilot("p\(back)", at: day.addingTimeInterval(16 * 3_600)))
            }
        }
        return out
    }

    static func workingHistory(_ records: [SessionRecord], now: Date) -> HistoryCoverage {
        var claude = SessionCoverage()
        claude.filesSeen = 60; claude.filesIndexed = 60
        claude.retentionDays = 30; claude.retentionIsDefault = true
        claude.storeOldest = now.addingTimeInterval(-29.5 * 86_400)
        var codex = SessionCoverage()
        codex.filesSeen = 50; codex.filesIndexed = 50
        codex.storeOldest = now.addingTimeInterval(-200 * 86_400)
        var copilot = SessionCoverage()
        copilot.filesSeen = 6; copilot.filesIndexed = 6
        copilot.storeOldest = now.addingTimeInterval(-120 * 86_400)
        return HistoryCoverage.build(coverage: [.claude: claude, .codex: codex, .copilot: copilot], sessions: records,
                                     requestedDays: 90, now: now)
    }

    static func workingCalendar(now: Date, cal: Calendar = .current) -> ActivityCalendar {
        let records = workingRecords(now: now, cal: cal)
        return ActivityCalendar.build(records: records, history: workingHistory(records, now: now), indexedAt: now,
                                      now: now, calendar: cal)
    }
}

private let byStart = [KeyPathComparator(\SessionRecord.startedAt)]

// MARK: - Days, as the local calendar cuts them

@Suite struct ActivityCalendarDayTests {
    /// Sunday 8 March 2026 is 23 hours long in New York. A session at 11:30 PM is 22.5 hours after its midnight —
    /// inside it — and the table cut to that day lists exactly the two the calendar counted.
    @Test func springForwardIsOneTwentyThreeHourDay() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 3, 18)
        let before = ActivityFixtures.at(cal, 2026, 3, 7, 23, 30)
        let early = ActivityFixtures.at(cal, 2026, 3, 8, 0, 30)
        let late = ActivityFixtures.at(cal, 2026, 3, 8, 23, 30)
        let after = ActivityFixtures.at(cal, 2026, 3, 9, 0, 15)
        let records = [ActivityFixtures.record("a", at: before), ActivityFixtures.record("b", at: early),
                       ActivityFixtures.record("c", at: late), ActivityFixtures.record("d", at: after)]
        let calendar = ActivityFixtures.build(records, now: now, cal: cal)

        let march8 = cal.startOfDay(for: early)
        let interval = try #require(calendar.interval(of: march8))
        #expect(interval.duration == 23 * 3_600)
        #expect(late.timeIntervalSince(march8) == 22.5 * 3_600)
        #expect(calendar.cell(for: before)?.activity?.sessions == 1)
        #expect(calendar.cell(for: march8)?.activity?.sessions == 2)
        #expect(calendar.cell(for: after)?.activity?.sessions == 1)
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: byStart, day: interval)
                    .map(\.sessionId) == ["b", "c"])
        #expect(ActivityFixtures.consecutive(calendar, cal))
        // Moving by days walks over the short day like any other.
        #expect(calendar.moving(before, .nextDay) == march8)
        #expect(calendar.moving(march8, .nextDay) == cal.startOfDay(for: after))
    }

    /// Sunday 1 November 2026 is 25 hours long: 1:30 AM happens twice and 11:30 PM is 24.5 hours after midnight. All
    /// four belong to the 1st, and the grid holds that day once — stepping 86,400 s from its midnight would land on
    /// 11 PM the same day and draw it twice.
    @Test func fallBackIsOneTwentyFiveHourDay() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 11, 10)
        let halloween = ActivityFixtures.at(cal, 2026, 10, 31, 23, 50)
        let first = ActivityFixtures.at(cal, 2026, 11, 1, 0, 10)
        let firstOneThirty = ActivityFixtures.at(cal, 2026, 11, 1, 1, 30)
        let secondOneThirty = firstOneThirty.addingTimeInterval(3_600)
        let late = ActivityFixtures.at(cal, 2026, 11, 1, 23, 30)
        let nextDay = ActivityFixtures.at(cal, 2026, 11, 2, 0, 5)
        let records = [halloween, first, firstOneThirty, secondOneThirty, late, nextDay].enumerated().map {
            ActivityFixtures.record("s\($0.offset)", at: $0.element)
        }
        let calendar = ActivityFixtures.build(records, now: now, cal: cal)

        let november1 = cal.startOfDay(for: first)
        #expect(cal.startOfDay(for: november1.addingTimeInterval(86_400)) == november1, "the trap a fixed step falls into")
        let interval = try #require(calendar.interval(of: november1))
        #expect(interval.duration == 25 * 3_600)
        #expect(late.timeIntervalSince(november1) == 24.5 * 3_600)
        #expect(calendar.cell(for: halloween)?.activity?.sessions == 1)
        #expect(calendar.cell(for: november1)?.activity?.sessions == 4)
        #expect(calendar.cell(for: nextDay)?.activity?.sessions == 1)
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: byStart, day: interval)
                    .map(\.sessionId) == ["s1", "s2", "s3", "s4"])
        #expect(ActivityFixtures.consecutive(calendar, cal))
        #expect(calendar.cells.filter { cal.isDate($0.day, inSameDayAs: november1) }.count == 1)
    }

    /// The table's day filter keeps a record from its day's first instant up to, not including, the next day's.
    @Test func theTableKeepsExactlyTheDay() throws {
        let cal = ActivityFixtures.eastern()
        let day = ActivityFixtures.at(cal, 2026, 9, 22, 0, 0)
        let interval = try #require(cal.dateInterval(of: .day, for: day))
        let records = [ActivityFixtures.record("start", at: interval.start),
                       ActivityFixtures.record("end", at: interval.end.addingTimeInterval(-1)),
                       ActivityFixtures.record("next", at: interval.end),
                       ActivityFixtures.record("before", at: interval.start.addingTimeInterval(-1))]
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: byStart, day: interval)
                    .map(\.sessionId) == ["start", "end"])
        #expect(SessionsView.rows(records, search: "", agent: nil, hideChildRuns: true, sortOrder: byStart).count == 4)
    }

    /// Thirteen columns of seven, the last holding today; the first starts on the calendar's first weekday twelve
    /// weeks before this one. A session the day before the first column is in no cell; one at its first instant is.
    @Test func theThirteenWeekEdge() throws {
        let sundayFirst = ActivityFixtures.eastern(firstWeekday: 1)
        let now = ActivityFixtures.at(sundayFirst, 2026, 9, 30)   // a Wednesday
        let firstDay = ActivityFixtures.at(sundayFirst, 2026, 7, 5, 0, 0)
        let records = [ActivityFixtures.record("outside", at: firstDay.addingTimeInterval(-60)),
                       ActivityFixtures.record("inside", at: firstDay)]
        let calendar = ActivityFixtures.build(records, now: now, cal: sundayFirst)
        #expect(calendar.cells.count == 91)
        #expect(Set(calendar.cells.map(\.week)) == Set(0..<13))
        #expect(calendar.cells.first?.day == firstDay)
        #expect(sundayFirst.component(.weekday, from: firstDay) == 1)
        #expect(calendar.visibleCells.last?.day == sundayFirst.startOfDay(for: now))
        // Thursday to Saturday of this week are still to come: no cell is drawn for them.
        #expect(calendar.cells.suffix(3).allSatisfy { $0.kind == .future })
        #expect(calendar.cells.filter { $0.activity != nil }.map(\.day) == [firstDay])
        #expect(calendar.cells.first?.activity?.sessions == 1)
        #expect(calendar.weekdaySymbols == ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"])

        // A Monday-first calendar starts its columns on Mondays.
        let mondayFirst = ActivityFixtures.eastern(firstWeekday: 2)
        let european = ActivityFixtures.build([], now: now, cal: mondayFirst)
        #expect(european.cells.first?.day == ActivityFixtures.at(mondayFirst, 2026, 7, 6, 0, 0))
        #expect(european.weekdaySymbols.first == "Mon")
        #expect(european.cells.suffix(4).allSatisfy { $0.kind == .future })
    }

    /// The window Herdway indexes is a boundary, and the day it falls in is not a full day of records.
    @Test func daysBeforeTheWindowAreNotIndexed() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25)
        let thirtyDays = HistoryCoverage(requestedDays: 30, agents: [], commonDays: 30, commonStart: .distantPast)
        // A session that began before the window and ended inside it was indexed, and is drawn where it began.
        let straddling = ActivityFixtures.record("long", at: ActivityFixtures.at(cal, 2026, 8, 20, 22), minutes: 60 * 24 * 10)
        let calendar = ActivityFixtures.build([straddling], now: now, cal: cal, history: thirtyDays)
        // The window starts at noon on Aug 26: that day is only half read.
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, 25))?.kind == .notIndexed(.beforeWindow))
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, 26))?.kind == .notIndexed(.beforeWindow))
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, 27))?.kind == .quiet)
        let drawn = try #require(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, 20)))
        #expect(drawn.kind == .measured(level: 4))
        #expect(drawn.partlyIndexed)
        // Its hover gives the reason the day beside it gives: the window, not a retention nobody has.
        #expect(drawn.help.hasSuffix("\nPartly indexed: older than the 30-day history window."), "\(drawn.help)")
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, 3))?.spoken
                == "Monday, August 3: not indexed, older than the 30-day history window")
    }

    /// Claude Code deletes its transcripts after 30 days by default. Past that, a day with nothing from the agents
    /// that still keep it is not "no sessions": it is a day nobody can speak for. A Codex session there is drawn,
    /// and says the day is only partly indexed.
    @Test func daysAnAgentNoLongerKeepsAreNotIndexed() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25)
        let records = [ActivityFixtures.record("claude", at: ActivityFixtures.daysAgo(5, from: now, cal)),
                       ActivityFixtures.record("codex", agent: .codex, at: ActivityFixtures.daysAgo(45, from: now, cal))]
        var claude = SessionCoverage()
        claude.filesIndexed = 1; claude.retentionDays = 30; claude.retentionIsDefault = true
        claude.storeOldest = now.addingTimeInterval(-20 * 86_400)
        var codex = SessionCoverage()
        codex.filesIndexed = 1; codex.storeOldest = now.addingTimeInterval(-300 * 86_400)
        let history = HistoryCoverage.build(coverage: [.claude: claude, .codex: codex], sessions: records, requestedDays: 90, now: now)
        #expect(history.commonDays == 30)
        let calendar = ActivityFixtures.build(records, now: now, cal: cal, history: history)

        let codexDay = try #require(calendar.cell(for: ActivityFixtures.daysAgo(45, from: now, cal)))
        #expect(codexDay.kind == .measured(level: 4))
        #expect(codexDay.partlyIndexed)
        #expect(codexDay.help.hasSuffix("\nPartly indexed: Claude Code deletes transcripts after 30 days."))
        #expect(codexDay.spoken.hasSuffix(", partly indexed"))
        let gone = try #require(calendar.cell(for: ActivityFixtures.daysAgo(50, from: now, cal)))
        #expect(gone.kind == .notIndexed(.historyNotKept))
        #expect(gone.spoken.hasSuffix(": not indexed, Claude Code deletes transcripts after 30 days"))
        #expect(ActivityCalendarCopy.summary(gone, in: calendar) == "not indexed · Claude Code deletes transcripts after 30 days")
        #expect(calendar.cell(for: ActivityFixtures.daysAgo(10, from: now, cal))?.kind == .quiet)
        #expect(calendar.cell(for: ActivityFixtures.daysAgo(29, from: now, cal))?.kind == .quiet)
    }

    /// An index five days old covered the 30 days before it was built. With no agent keeping less than that, the
    /// common window is the same window measured from today — and the five days between the two clocks were read,
    /// so they are quiet, not "history not kept" for a retention nobody has.
    @Test func aStaleIndexBlamesNoRetention() {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25)
        let built = ActivityFixtures.at(cal, 2026, 9, 20)
        let history = HistoryCoverage(requestedDays: 30, agents: [], commonDays: 30,
                                      commonStart: now.addingTimeInterval(-30 * 86_400))
        let calendar = ActivityFixtures.build([], now: now, cal: cal, history: history, indexedAt: built)
        #expect(calendar.shortRetention.isEmpty)
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, 21))?.kind == .notIndexed(.beforeWindow))
        for day in 22...26 {
            #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 8, day))?.kind == .quiet, "Aug \(day)")
        }
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 9, 21))?.kind == .notIndexed(.notYetRead))
    }

    /// After the last index pass nothing has been read; those days are "not indexed yet", not empty.
    @Test func daysAfterTheLastScanAreNotYetRead() {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25)
        let lastScan = ActivityFixtures.at(cal, 2026, 9, 23, 10)
        let calendar = ActivityFixtures.build([], now: now, cal: cal, indexedAt: lastScan)
        #expect(calendar.cell(for: lastScan)?.kind == .quiet)
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 9, 24))?.kind == .notIndexed(.notYetRead))
        #expect(calendar.cell(for: now)?.kind == .notIndexed(.notYetRead))
        #expect(calendar.cell(for: now)?.spoken == "Friday, September 25: not indexed yet")
        #expect(ActivityCalendarCopy.summary(calendar.cell(for: now), in: calendar).hasPrefix("not indexed yet"))
    }
}

// MARK: - What a day says

@Suite struct ActivityCalendarCopyTests {
    private let cal = ActivityFixtures.eastern()
    private var now: Date { ActivityFixtures.at(cal, 2026, 9, 25) }

    /// The task's own sentence, from fourteen sessions on Tuesday 22 September worth 1,912,345 tokens.
    @Test func aBusyDaySaysItsSessionsAndTokens() throws {
        let tuesday = ActivityFixtures.at(cal, 2026, 9, 22, 9)
        let records = (0..<14).map { i in
            ActivityFixtures.record("t\(i)", at: tuesday.addingTimeInterval(Double(i) * 1_800),
                                    tokens: i == 0 ? 1_912_345 - 13 * 1_000 : 1_000,
                                    project: i < 8 ? "/code/atlas-web" : "/code/orbit-cli")
        }
        let calendar = ActivityFixtures.build(records, now: now, cal: cal)
        let cell = try #require(calendar.cell(for: tuesday))
        #expect(cell.spoken == "Tuesday, September 22: 14 sessions, about 1.9 million tokens measured")
        #expect(ActivityCalendarCopy.summary(cell, in: calendar) == "14 sessions · atlas-web, orbit-cli · 1.91M tokens measured")
        #expect(cell.help == "Tue, Sep 22 · 14 sessions · atlas-web, orbit-cli · 1.91M tokens measured")
        #expect(ActivityCalendarCopy.shortDay(tuesday, calendar: cal) == "Tue, Sep 22")
        #expect(ActivityDayChip.removeLabel(tuesday, calendar: cal) == "Remove the Tue, Sep 22 filter")
    }

    /// Activity without token counters is patterned and said as such — never shaded, never "0 tokens". A day with
    /// both says what was measured and how many sessions were not.
    @Test func unrecordedUsageIsPatternedNotZero() throws {
        let tuesday = ActivityFixtures.at(cal, 2026, 9, 22, 9)
        let wednesday = ActivityFixtures.at(cal, 2026, 9, 23, 9)
        let monday = ActivityFixtures.at(cal, 2026, 9, 21, 9)
        let records = [
            ActivityFixtures.copilot("p1", at: tuesday), ActivityFixtures.copilot("p2", at: tuesday.addingTimeInterval(600)),
            ActivityFixtures.copilot("p3", at: tuesday.addingTimeInterval(1_200)),
            ActivityFixtures.record("c1", at: wednesday, tokens: 1_912_345),
            ActivityFixtures.copilot("p4", at: wednesday.addingTimeInterval(600)),
            ActivityFixtures.record("partial", at: monday, tokens: 40_000,
                                    availability: UsageAvailability(observed: [.output], required: [.input, .output])),
        ]
        let calendar = ActivityFixtures.build(records, now: now, cal: cal)

        let patterned = try #require(calendar.cell(for: tuesday))
        #expect(patterned.kind == .unrecorded)
        #expect(patterned.activity?.sessions == 3)
        #expect(patterned.spoken == "Tuesday, September 22: 3 sessions, activity without token counters")
        #expect(ActivityCalendarCopy.summary(patterned, in: calendar) == "3 sessions · ledger-api · no token counters")
        for text in [patterned.spoken, patterned.help, ActivityCalendarCopy.summary(patterned, in: calendar)] {
            #expect(!text.contains("0 tokens") && !text.contains(" 0 "), "\(text)")
        }

        let mixed = try #require(calendar.cell(for: wednesday))
        #expect(mixed.kind == .measured(level: 4))
        #expect(mixed.spoken == "Wednesday, September 23: 2 sessions, about 1.9 million tokens measured, 1 session without token counters")
        #expect(ActivityCalendarCopy.summary(mixed, in: calendar).hasSuffix("1.91M tokens measured · 1 without token counters"))

        let partial = try #require(calendar.cell(for: monday))
        #expect(ActivityCalendarCopy.summary(partial, in: calendar).hasSuffix("40.0K tokens measured (partial)"))
        #expect(partial.spoken.hasSuffix(", some counters partial"))

        let quiet = try #require(calendar.cell(for: ActivityFixtures.at(cal, 2026, 9, 24)))
        #expect(quiet.kind == .quiet)
        #expect(quiet.spoken == "Thursday, September 24: no sessions")
        #expect(ActivityCalendarCopy.chartSentence(calendar)
                == "Activity calendar, 13 weeks: 3 days with activity, 1 of them without token counters.")
    }

    /// An empty run is folded out of the table, so it is not activity; a run spawned on a day its session did not
    /// start is, and the day says whose it was.
    @Test func emptyRunsAreNotActivityAndRunsSayWhoseTheyAre() throws {
        let tuesday = ActivityFixtures.at(cal, 2026, 9, 22, 23, 50)
        let wednesday = ActivityFixtures.at(cal, 2026, 9, 23, 0, 20)
        let records = [ActivityFixtures.record("parent", at: tuesday, tokens: 5_000),
                       ActivityFixtures.record("child", at: wednesday, tokens: 2_000_000, parent: "parent"),
                       ActivityFixtures.record("nothing", at: ActivityFixtures.at(cal, 2026, 9, 24, 9), empty: true)]
        let calendar = ActivityFixtures.build(records, now: now, cal: cal)
        #expect(calendar.cell(for: tuesday)?.activity?.sessions == 1)
        let runOnly = try #require(calendar.cell(for: wednesday))
        #expect(runOnly.activity?.sessions == 0)
        #expect(runOnly.activity?.spawnedRuns == 1)
        #expect(runOnly.spoken == "Wednesday, September 23: no new sessions, 2 million tokens measured in spawned runs")
        #expect(ActivityCalendarCopy.emptyDayDetail(runOnly, in: calendar, otherFilters: false).contains("Hide spawned runs"))
        #expect(calendar.cell(for: ActivityFixtures.at(cal, 2026, 9, 24))?.kind == .quiet)
    }

    @Test func tokensAreSpokenTheWayTheyAreMeant() {
        #expect(ActivityCalendarCopy.spokenTokens(1) == "1 token")
        #expect(ActivityCalendarCopy.spokenTokens(512) == "512 tokens")
        #expect(ActivityCalendarCopy.spokenTokens(12_400) == "about 12 thousand tokens")
        #expect(ActivityCalendarCopy.spokenTokens(4_250) == "about 4.3 thousand tokens")
        #expect(ActivityCalendarCopy.spokenTokens(1_000_000) == "1 million tokens")
        #expect(ActivityCalendarCopy.spokenTokens(1_912_345) == "about 1.9 million tokens")
        #expect(ActivityCalendarCopy.spokenTokens(999_499) == "about 999 thousand tokens")
        #expect(ActivityCalendarCopy.spokenTokens(2_500_000_000) == "2.5 billion tokens")
    }

    /// Principle 8 and §10: the week reports facts, never scores — no streaks, nothing burned, no spending ranked,
    /// and nothing said in the future tense.
    @Test func nothingRewardsConsumption() {
        let calendar = ActivityFixtures.workingCalendar(now: now, cal: cal)
        var texts = calendar.cells.flatMap { [$0.help, $0.spoken] } + [ActivityCalendarCopy.chartSentence(calendar),
                    ActivityCalendarCopy.legendHelp, ActivityCalendarCopy.legendSpoken, ActivityCalendarCopy.hint,
                    ActivityCalendarCopy.busiestHelp, ActivityCalendarCopy.longestHelp, ActivityCalendarCopy.skillHelp,
                    ActivityCalendarCopy.noSessionsThisWeek, ActivityCalendarCopy.weekTitle]
        let facts = calendar.facts
        if let b = facts.busiest { texts.append(ActivityCalendarCopy.busiest(b, calendar: cal)) }
        if let l = facts.longest { texts.append(ActivityCalendarCopy.longest(l)) }
        if let s = facts.skill { texts.append(ActivityCalendarCopy.skill(s)) }
        for text in texts {
            for word in ["streak", "burn", "will ", "record day", "rank", "$"] {
                #expect(!text.localizedCaseInsensitiveContains(word), "\(word) in \(text)")
            }
        }
        // The facts are counts and spans: none of them is a token figure.
        for fact in [facts.busiest.map { ActivityCalendarCopy.busiest($0, calendar: cal) }, facts.longest.map(ActivityCalendarCopy.longest),
                     facts.skill.map(ActivityCalendarCopy.skill)].compactMap({ $0 }) {
            #expect(!fact.localizedCaseInsensitiveContains("token"), "\(fact)")
        }
    }
}

// MARK: - Shades, edges and an empty history

@Suite struct ActivityCalendarShapeTests {
    /// The share of measured days at or below a day, in quarters: the busiest day in view is always the darkest,
    /// equal days share a step, and two measured days are a light one and a dark one.
    @Test func shadesAreQuartersOfTheMeasuredDays() {
        let four = [10, 20, 30, 40]
        #expect(four.map { ActivityCalendar.level($0, among: four) } == [1, 2, 3, 4])
        #expect(ActivityCalendar.level(40_000, among: [40_000, 1_912_345]) == 2)
        #expect(ActivityCalendar.level(1_912_345, among: [40_000, 1_912_345]) == 4)
        #expect(ActivityCalendar.level(5, among: [5]) == 4)
        #expect([7, 7, 7].map { ActivityCalendar.level($0, among: [7, 7, 7]) } == [4, 4, 4])
        let spread = Array(1...100)
        #expect([1, 25, 26, 50, 51, 75, 76, 100].map { ActivityCalendar.level($0, among: spread) } == [1, 1, 2, 2, 3, 3, 4, 4])
        // Sessions whose counters were present and read zero are still a day with sessions: the lightest step.
        #expect(ActivityCalendar.level(0, among: four) == 1)
        #expect(ActivityCalendar.level(500, among: []) == 1)
        #expect(ActivityCellMark.opacity(level: 1, increased: false) < ActivityCellMark.opacity(level: 4, increased: false))
        #expect(ActivityCellMark.opacity(level: 1, increased: true) > ActivityCellMark.opacity(level: 1, increased: false))
    }

    /// Nothing indexed at all: every day in view is a quiet day (none is a zero-token day), no fact is invented,
    /// and the one sentence says so plainly.
    @Test func anEmptyHistory() {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25)
        let calendar = ActivityFixtures.build([], now: now, cal: cal)
        #expect(calendar.cells.count == 91)
        #expect(!calendar.hasActivity)
        #expect(calendar.facts.isEmpty)
        #expect(calendar.visibleCells.allSatisfy { $0.kind == .quiet && $0.activity == nil })
        #expect(calendar.visibleCells.allSatisfy { $0.spoken.hasSuffix(": no sessions") })
        #expect(ActivityCalendarCopy.chartSentence(calendar) == "Activity calendar, 13 weeks: 0 days with activity.")
        // A calendar never built is empty, which is what keeps it off screen before the index has answered.
        #expect(ActivityCalendar().isEmpty)
    }

    /// ↑/↓ a day, ←/→ a week; nothing before the first day in view and nothing after today.
    @Test func arrowKeysStopAtTheEdges() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 30)   // Wednesday: Thu–Sat of this week are not drawn
        let calendar = ActivityFixtures.build([], now: now, cal: cal)
        let first = try #require(calendar.visibleCells.first?.day)
        let today = cal.startOfDay(for: now)
        #expect(calendar.moving(first, .previousDay) == first)
        #expect(calendar.moving(first, .previousWeek) == first)
        #expect(calendar.moving(first, .nextDay) == cal.date(byAdding: .day, value: 1, to: first))
        #expect(calendar.moving(first, .nextWeek) == cal.date(byAdding: .day, value: 7, to: first))
        #expect(calendar.moving(today, .nextDay) == today)
        #expect(calendar.moving(today, .nextWeek) == today)
        #expect(calendar.moving(today, .previousWeek) == cal.date(byAdding: .day, value: -7, to: today))
        // Last Friday: a week on is a day still to come, so the cursor stays where it is.
        let lastFriday = try #require(cal.date(byAdding: .day, value: -5, to: today))
        #expect(calendar.moving(lastFriday, .nextWeek) == lastFriday)
        // Down from a column's last row is the next column's first: the next day.
        let saturday = try #require(cal.date(byAdding: .day, value: -4, to: today))
        #expect(calendar.cell(for: saturday)?.weekday == 6)
        #expect(calendar.moving(saturday, .nextDay) == cal.date(byAdding: .day, value: 1, to: saturday))
        // The keyboard starts on the chosen day when it is in view, otherwise today.
        #expect(calendar.startingDay(selection: nil) == today)
        #expect(calendar.startingDay(selection: first) == first)
        #expect(calendar.startingDay(selection: cal.date(byAdding: .day, value: 2, to: today)) == today)
        #expect(calendar.startingDay(selection: cal.date(byAdding: .day, value: -200, to: today)) == today)
    }

    /// Built once per scan on the main actor, beside the coverage it reads: one pass over the index and 91 cells.
    /// Measured here on 5,000 records — more than this Mac's 3,600 — with a bound loose enough for a Debug build on a
    /// busy machine; the figure itself is printed for the record.
    @Test func buildingIsOnePassOverTheIndex() {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25)
        let records = (0..<5_000).map { i in
            ActivityFixtures.record("r\(i)", agent: i % 3 == 0 ? .codex : .claude,
                                    at: now.addingTimeInterval(-Double(i % 120) * 86_400 - Double(i % 17) * 3_600),
                                    tokens: 1_000 + i, parent: i % 7 == 0 ? "r\(i - 1)" : nil, skills: i % 5 == 0 ? ["s\(i % 4)": 1] : [:])
        }
        let started = Date()
        let calendar = ActivityFixtures.build(records, now: now, cal: cal)
        let elapsed = Date().timeIntervalSince(started)
        print("ActivityCalendar.build: \(records.count) records in \(String(format: "%.1f", elapsed * 1_000)) ms")
        #expect(calendar.cells.count == 91)
        #expect(elapsed < 1.0, "\(elapsed) s")
    }

    /// Month names sit over the column where the month's first full week begins, and never over each other.
    @Test func monthLabelsDoNotCollide() {
        let cal = ActivityFixtures.eastern()
        let calendar = ActivityFixtures.build([], now: ActivityFixtures.at(cal, 2026, 9, 30), cal: cal)
        #expect(calendar.months.map(\.text) == ["Jul", "Aug", "Sep"])
        let weeks = calendar.months.map(\.week)
        #expect(zip(weeks, weeks.dropFirst()).allSatisfy { $1 - $0 >= 3 })
    }

    /// The facts are the last seven days': busiest by sessions started (a tie goes to the later day), the longest
    /// session that started in them, the skill invoked most — spawned runs' skills included, empty runs nowhere.
    @Test func theWeeksFacts() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 25, 18)
        let records = [
            // Eight days ago: outside the seven, however busy and long.
            ActivityFixtures.record("old1", at: ActivityFixtures.daysAgo(8, from: now, cal), minutes: 900, skills: ["old-skill": 50]),
            ActivityFixtures.record("old2", at: ActivityFixtures.daysAgo(8, from: now, cal, hour: 12)),
            ActivityFixtures.record("old3", at: ActivityFixtures.daysAgo(8, from: now, cal, hour: 13)),
            // Two days with two sessions each: the later one is the busiest.
            ActivityFixtures.record("m1", at: ActivityFixtures.daysAgo(4, from: now, cal), minutes: 50, skills: ["release-train": 2]),
            ActivityFixtures.record("m2", at: ActivityFixtures.daysAgo(4, from: now, cal, hour: 14), minutes: 190, project: "/code/orbit-cli"),
            ActivityFixtures.record("w1", at: ActivityFixtures.daysAgo(2, from: now, cal), minutes: 20, skills: ["cohort-metrics": 1]),
            ActivityFixtures.record("w2", at: ActivityFixtures.daysAgo(2, from: now, cal, hour: 15), minutes: 40),
            // A spawned run's skill counts as a use; its length does not make it the longest session.
            ActivityFixtures.record("run", at: ActivityFixtures.daysAgo(2, from: now, cal, hour: 16), minutes: 600,
                                    parent: "w2", skills: ["release-train": 1, "cohort-metrics": 2]),
            ActivityFixtures.record("empty", at: ActivityFixtures.daysAgo(1, from: now, cal), empty: true),
        ]
        let facts = ActivityFixtures.build(records, now: now, cal: cal).facts
        let busiest = try #require(facts.busiest)
        #expect(busiest.day == cal.startOfDay(for: ActivityFixtures.daysAgo(2, from: now, cal)))
        #expect(busiest.sessions == 2)
        let longest = try #require(facts.longest)
        #expect(longest.sessionID == "claude|m2")
        #expect(longest.seconds == 190 * 60)
        #expect(ActivityCalendarCopy.longest(longest) == "3.2 h · orbit-cli")
        // release-train 3, cohort-metrics 3: the tie goes to the name.
        #expect(facts.skill == WeekFacts.Skill(name: "cohort-metrics", uses: 3))
        #expect(ActivityCalendarCopy.skill(try #require(facts.skill)) == "cohort-metrics · 3 uses")
        #expect(ActivityCalendarCopy.busiest(busiest, calendar: cal) == "Wed, Sep 23 · 2 sessions")
        #expect(ActivityCalendarCopy.busiestSpoken(busiest, calendar: cal) == "Busiest day: Wednesday, September 23, 2 sessions")

        let quietWeek = ActivityFixtures.build(Array(records.prefix(3)), now: now, cal: cal).facts
        #expect(quietWeek.isEmpty)
    }
}

// MARK: - The calendar and the daily chart agree

@MainActor
@Suite(.sandboxedWrites)
struct ActivityCalendarModelTests {
    /// Each day's tokens are the daily chart's for that day, summed over its agents: one bucketing, one total — except
    /// a record left with no counter, which the table prints "not recorded" and the calendar does not count either.
    @Test func eachDayMatchesTheDailyChart() throws {
        let cal = Calendar.current
        let now = Date()
        var records = ActivityFixtures.workingRecords(now: now, cal: cal)
        records.append(ActivityFixtures.record("run", at: ActivityFixtures.daysAgo(3, from: now, cal), tokens: 77_000, parent: "c3-0"))
        records.append(ActivityFixtures.record("empty", at: ActivityFixtures.daysAgo(2, from: now, cal), empty: true))
        // Counters seen on one message and not the next: none survive, though the sum is not zero.
        let lost = ActivityFixtures.record("lost", at: ActivityFixtures.daysAgo(4, from: now, cal), tokens: 5_500,
                                           availability: UsageAvailability(observed: [], required: [.input, .output]))
        records.append(lost)
        #expect(lost.usageTotalText == "not recorded")
        let calendar = ActivityCalendar.build(records: records, history: ActivityFixtures.open, indexedAt: now, now: now, calendar: cal)
        let points = AppModel.buildDailyPoints(records)
        for cell in calendar.visibleCells {
            let chart = points.filter { cal.isDate($0.day, inSameDayAs: cell.day) }.reduce(0) { $0 + $1.tokens }
            let uncounted = cal.isDate(cell.day, inSameDayAs: lost.startedAt!) ? lost.usage.total : 0
            #expect((cell.activity?.tokens ?? 0) == chart - uncounted, "\(cell.day)")
        }
        #expect(calendar.visibleCells.contains { $0.kind == .unrecorded })
    }

    /// The model builds the calendar with the index, and the Overview's click becomes a request Sessions consumes.
    @Test func theModelBuildsItWithTheIndexAndRoutesADay() {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let now = Date()
        model.sessions.sessions = [ActivityFixtures.record("a", at: ActivityFixtures.daysAgo(1, from: now, .current))]
        model.sessions.indexedAt = now
        model.rebuildCoverage()
        #expect(model.activity.cells.count == 91)
        #expect(model.activity.cell(for: ActivityFixtures.daysAgo(1, from: now, .current))?.activity?.sessions == 1)
        let day = Calendar.current.startOfDay(for: ActivityFixtures.daysAgo(1, from: now, .current))
        model.openSessions(on: day)
        #expect(model.sessionQuery.day == day)
        #expect(model.sectionRequest == .sessions)
    }
}

// MARK: - The table, cut to a day and back

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct ActivityDayFilterTests {
    private func settle(_ until: @escaping () -> Bool) async throws {
        for _ in 0..<150 where !until() { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func table(in host: NSView) -> NSTableView? {
        func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        return tables(host).first { $0.tableColumns.count > 5 }
    }

    /// Presses the Day filter and returns the calendar it opens: a popover, which AppKit shows in a window of its own.
    private func openDayFilter(in host: NSView, window: NSWindow) async throws -> NSView {
        window.orderFrontRegardless()
        #expect(AXTree.press("Day", in: host), "no Day filter: \(AXTree.words(in: host).prefix(40))")
        var found: NSView?
        try await settle {
            found = NSApp.windows.first { $0 !== window && $0.isVisible && String(describing: type(of: $0)).contains("Popover") }?.contentView
            return found != nil
        }
        return try #require(found, "the Day filter opened no popover")
    }

    /// Choosing a day cuts the table to it and shows the chip; the chip's ✕ — pressed as VoiceOver or a click
    /// would — lists every day again.
    @Test func removingTheChipClearsTheFilter() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let now = Date()
        let cal = Calendar.current
        let dayA = cal.startOfDay(for: ActivityFixtures.daysAgo(3, from: now, cal))
        model.sessions.sessions = [
            ActivityFixtures.record("a1", at: ActivityFixtures.daysAgo(3, from: now, cal, hour: 9)),
            ActivityFixtures.record("a2", at: ActivityFixtures.daysAgo(3, from: now, cal, hour: 15)),
            ActivityFixtures.record("b1", at: ActivityFixtures.daysAgo(5, from: now, cal, hour: 10)),
        ]
        model.sessions.indexedAt = now
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        model.sessionQuery.day = dayA
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }

        try await settle { self.table(in: host)?.numberOfRows == 2 }
        #expect(model.sessionQuery.day == dayA, "the query remains owned by the model")
        #expect(table(in: host)?.numberOfRows == 2)
        // The Day filter names the day the table is cut to.
        #expect(AXTree.contains(ActivityCalendarCopy.shortDay(dayA, calendar: cal), in: host))
        let remove = ActivityDayChip.removeLabel(dayA, calendar: cal)
        #expect(AXTree.press(remove, in: host), "no element named \(remove): \(AXTree.words(in: host).prefix(40))")
        try await settle {
            host.layoutSubtreeIfNeeded()
            return self.table(in: host)?.numberOfRows == 3
        }
        #expect(table(in: host)?.numberOfRows == 3)
        #expect(!AXTree.contains(remove, in: host), "the chip is gone with its filter")
    }

    /// A day's cell is a VoiceOver button that says the day, and choosing it cuts the table; choosing it again
    /// lists every day.
    @Test func aDayIsAButtonThatTogglesTheFilter() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let now = Date()
        let cal = Calendar.current
        model.sessions.sessions = [
            ActivityFixtures.record("a1", at: ActivityFixtures.daysAgo(2, from: now, cal, hour: 9)),
            ActivityFixtures.record("b1", at: ActivityFixtures.daysAgo(6, from: now, cal, hour: 10)),
        ]
        model.sessions.indexedAt = now
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }
        try await settle { self.table(in: host)?.numberOfRows == 2 }

        let cell = try #require(model.activity.cell(for: ActivityFixtures.daysAgo(2, from: now, cal)))
        #expect(cell.spoken.hasSuffix(": 1 session, 1 thousand tokens measured"))
        // The calendar is the Day filter's popover: it opens over the page, in a window of its own.
        let calendar = try await openDayFilter(in: host, window: window)
        #expect(AXTree.contains(ActivityCalendarCopy.chartSentence(model.activity), in: calendar))
        #expect(AXTree.press(cell.spoken, in: calendar), "no element named \(cell.spoken)")
        try await settle { host.layoutSubtreeIfNeeded(); return self.table(in: host)?.numberOfRows == 1 }
        #expect(table(in: host)?.numberOfRows == 1)
        #expect(AXTree.contains(ActivityDayChip.removeLabel(cell.day, calendar: cal), in: host))

        #expect(AXTree.press(cell.spoken, in: calendar))
        try await settle { host.layoutSubtreeIfNeeded(); return self.table(in: host)?.numberOfRows == 2 }
        #expect(table(in: host)?.numberOfRows == 2)
        #expect(!AXTree.contains(ActivityDayChip.removeLabel(cell.day, calendar: cal), in: host))
    }

    /// On the Overview a day — and the busiest-day fact — opens Sessions cut to that day: a request the Sessions
    /// view consumes, as the chip test above shows it does.
    @Test func theOverviewOpensSessionsOnTheDayChosen() async throws {
        let model = designModel()
        // A standalone NSHostingView has no scene storage; start expanded so its constant default includes
        // the calendar. In the app the disclosure uses the scene's saved state.
        let (window, host) = RightClick.host(OverviewView(workspaceDetailsInitiallyOpen: true).environmentObject(model),
                                           size: NSSize(width: 1207, height: 2700))
        defer { window.close() }
        let cell = try #require(model.activity.visibleCells.last { $0.activity != nil })
        try await settle { AXTree.contains(cell.spoken, in: host) }
        #expect(AXTree.press(cell.spoken, in: host), "no element named \(cell.spoken)")
        #expect(model.sessionQuery.day == cell.day)
        #expect(model.sectionRequest == .sessions)

        model.sessionQuery.day = nil
        model.sectionRequest = nil
        let busiest = try #require(model.activity.facts.busiest)
        #expect(AXTree.press(ActivityCalendarCopy.busiestSpoken(busiest, calendar: model.activity.calendar), in: host))
        #expect(model.sessionQuery.day == busiest.day)
        #expect(model.sectionRequest == .sessions)
    }

    /// With nothing indexed the calendar is not drawn at all: the page says "No sessions indexed", not a grid of
    /// empty days.
    @Test func anEmptyHistoryDrawsNoCalendar() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = Date()
        model.rebuildCoverage()
        #expect(!model.activity.isEmpty, "the model has a calendar; the view decides not to draw it")
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }
        // SwiftUI has no nodes to give until it has drawn once.
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains("No sessions in this history window") }
        let words = AXTree.words(in: host)
        // The tree was read — the page's own empty state is in it — and holds no calendar.
        #expect(words.contains("No sessions in this history window"), "\(words.prefix(30))")
        #expect(!words.contains { $0.hasPrefix("Activity calendar") }, "\(words.prefix(30))")
    }
}

// MARK: - Resume in one click

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct ResumeTests {
    private func session(_ id: String, _ agent: AgentKind, project: String = "/w/app", resume: String?,
                         parent: String? = nil, hoursAgo: Double = 1) -> SessionRecord {
        var r = FinderFixtures.session(id, agent: agent, project: project, transcript: "/t/\(id).jsonl")
        r.resumeCommand = resume
        r.parentSessionId = parent
        r.isSubagent = parent != nil
        r.startedAt = Date().addingTimeInterval(-hoursAgo * 3_600)
        r.endedAt = r.startedAt?.addingTimeInterval(600)
        return r
    }

    /// Each agent's own command, after a `cd` into the session's folder — quoted only when it must be — through the
    /// Finder seam, so the suite never touches the pasteboard of the person running it.
    @Test func eachAgentsResumeLineIsCopied() {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        model.noticeRecordID = "an-earlier-fix"
        let sessions = [session("s1", .claude, resume: "claude --resume s1"),
                        session("t1", .codex, project: "/w/my app", resume: "codex resume t1"),
                        session("ses_1", .opencode, project: "", resume: "opencode --session ses_1"),
                        session("c1", .copilot, project: "/w/it's", resume: "copilot --resume c1")]
        for s in sessions { #expect(model.copyResumeLine(for: s)) }
        #expect(finder.copied == ["cd /w/app && claude --resume s1",
                                  "cd '/w/my app' && codex resume t1",
                                  "opencode --session ses_1",
                                  "cd '/w/it'\\''s' && copilot --resume c1"])
        #expect(model.actionNotice == "Copied — paste in Terminal")
        #expect(model.noticeRecordID == nil, "a copy is not a change with an Undo")
        #expect(SessionInspector.resumeLine(projectPath: "/w/app", command: "x") == SessionResume.line(projectPath: "/w/app", command: "x"))
    }

    /// No command, no button: an Antigravity app conversation has none, and a spawned run is resumed with its session.
    @Test func noResumeWithoutACommand() {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        for s in [session("g1", .antigravity, resume: nil), session("k1", .claude, resume: nil, parent: "s1"),
                  session("blank", .claude, resume: "  ")] {
            #expect(!SessionResume.isAvailable(s))
            #expect(!model.copyResumeLine(for: s))
        }
        #expect(finder.copied.isEmpty)
        #expect(model.actionNotice == nil)
    }

    /// The row's right-click menu, as AppKit builds it: Resume first for a session with a command, and not at all
    /// for one without. Choosing it copies the line and says so.
    @Test func theRowMenuOffersResumeOnlyWithACommand() async throws {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        model.sessions.sessions = [session("s1", .claude, resume: "claude --resume s1", hoursAgo: 1),
                                   session("g1", .antigravity, resume: nil, hoursAgo: 3)]
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }

        // Rows are prepared off-main; the menu contract starts when the requested list is displayed.
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if TableFit.tables(host).contains(where: { $0.tableColumns.count > 5 && $0.numberOfRows == 2 }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        _ = try #require(TableFit.tables(host).first { $0.tableColumns.count > 5 && $0.numberOfRows == 2 })
        host.layoutSubtreeIfNeeded()

        let claudeMenu = RightClick.menu(row: 0, in: host, window: window) { $0.tableColumns.count > 5 }
        let lines = RightClick.lines(claudeMenu)
        #expect(lines.first == "Copy resume command", "\(lines)")
        #expect(lines.contains { $0.contains("no verified recorded folder") })
        #expect(lines.contains { $0.hasPrefix("Copy handoff note") })
        RightClick.choose("Copy resume command", in: claudeMenu)
        #expect(finder.copied == ["cd /w/app && claude --resume s1"])
        #expect(model.actionNotice == "Copied — paste in Terminal")

        let appLines = RightClick.lines(RightClick.menu(row: 1, in: host, window: window) { $0.tableColumns.count > 5 })
        #expect(!appLines.contains { $0.hasPrefix("Resume") || $0.hasPrefix("Copy handoff note") }, "\(appLines)")
        #expect(appLines.first?.hasPrefix("Reveal in Finder") == true, "\(appLines)")
    }

    /// The inspector has a Resume button for a session with a command, and none for one without.
    @Test func theInspectorOffersResumeOnlyWithACommand() async throws {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        let size = NSSize(width: 420, height: 900)
        func drawn(_ host: NSView, _ word: String) async throws {
            for _ in 0..<150 where !AXTree.contains(word, in: host) { try await Task.sleep(for: .milliseconds(20)) }
        }
        let (window, host) = RightClick.host(SessionInspector(session: session("s1", .claude, resume: "claude --resume s1"))
                                                .environmentObject(model), size: size)
        defer { window.close() }
        try await drawn(host, SessionResume.copyTitle)
        #expect(AXTree.press(SessionResume.copyTitle, in: host), "\(AXTree.words(in: host).prefix(40))")
        #expect(finder.copied == ["cd /w/app && claude --resume s1"])
        #expect(model.actionNotice == SessionResume.copiedNotice)

        let (other, otherHost) = RightClick.host(SessionInspector(session: session("g1", .antigravity, resume: nil))
                                                    .environmentObject(model), size: size)
        defer { other.close() }
        try await drawn(otherHost, "Session g1")
        let words = AXTree.words(in: otherHost)
        #expect(words.contains("Session g1"), "the inspector was read: \(words.prefix(30))")
        #expect(!words.contains(SessionResume.copyTitle))
    }
}

// MARK: - Renders for review

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct ActivityCalendarRenderTests {
    /// The calendar alone, with every kind of day and one chosen, in both appearances and with Increase Contrast.
    @Test func theCalendarRenders() throws {
        let now = Date()
        let calendar = ActivityFixtures.workingCalendar(now: now)
        let chosen = Calendar.current.startOfDay(for: ActivityFixtures.daysAgo(4, from: now, .current))
        for scheme in [ColorScheme.light, .dark] {
            for contrast in [ColorSchemeContrast.standard, .increased] {
                let view = ActivityCalendarView(calendar: calendar, selection: chosen) { _ in }
                    .padding(20).background(HerdwayTheme.canvas)
                    .environment(\._colorSchemeContrast, contrast)
                    .preferredColorScheme(scheme)
                try renderForReview(view, size: NSSize(width: 420, height: 190),
                                    name: "activity-calendar-\(scheme)\(contrast == .increased ? "-increased" : "")")
            }
        }
        // The sentence the whole chart says names each kind it draws.
        let sentence = ActivityCalendarCopy.chartSentence(calendar)
        #expect(sentence.contains("without token counters") && sentence.contains("not indexed"), "\(sentence)")
    }

    private func sessionsModel(chosen: Bool) -> (AppModel, Date) {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let now = Date()
        let records = ActivityFixtures.workingRecords(now: now)
        model.sessions.sessions = records
        model.sessions.indexedAt = now
        var claude = SessionCoverage(); claude.filesIndexed = 60; claude.filesSeen = 60
        claude.retentionDays = 30; claude.retentionIsDefault = true; claude.storeOldest = now.addingTimeInterval(-29.5 * 86_400)
        var codex = SessionCoverage(); codex.filesIndexed = 50; codex.filesSeen = 50; codex.storeOldest = now.addingTimeInterval(-200 * 86_400)
        var copilot = SessionCoverage(); copilot.filesIndexed = 6; copilot.filesSeen = 6; copilot.storeOldest = now.addingTimeInterval(-120 * 86_400)
        model.sessions.coverage = [.claude: claude, .codex: codex, .copilot: copilot]
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        let day = Calendar.current.startOfDay(for: ActivityFixtures.daysAgo(1, from: now, .current))
        if chosen { model.sessionQuery.day = model.activity.facts.busiest?.day ?? day }
        return (model, now)
    }

    /// The Sessions header with its calendar, and with a day chosen — the chip and the table cut to it — at the
    /// main-pane sizes of a 1440 × 900 and a 1100 × 760 window, in both appearances.
    @Test func theSessionsHeaderRenders() throws {
        for chosen in [false, true] {
            for (name, size) in FirstViewportTests.sizes {
                for scheme in [ColorScheme.light, .dark] {
                    let (model, _) = sessionsModel(chosen: chosen)
                    try renderForReview(SessionsView().environmentObject(model).background(HerdwayTheme.canvas)
                                            .preferredColorScheme(scheme),
                                        size: size, name: "activity-sessions-\(chosen ? "day" : "all")-\(name)-\(scheme)")
                }
            }
        }
    }

    /// A session selected at the 1100 × 760 window's pane size: the header with its calendar, the table, and the
    /// timeline pane at its minimum height under them, as the split view shares 708 pt between them.
    @Test func theSessionsHeaderWithATimelineOpenRenders() throws {
        for scheme in [ColorScheme.light, .dark] {
            let (model, now) = sessionsModel(chosen: false)
            model.sessionSelection = ActivityFixtures.workingRecords(now: now).first { $0.agent == .claude }?.id
            try renderForReview(SessionsView().environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: try #require(FirstViewportTests.sizes.last?.size), name: "activity-sessions-selected-1100-\(scheme)")
        }
    }

    /// The Overview's Your week, in the working-day design fixture, drawn tall enough to reach it.
    @Test func theOverviewWeekRenders() throws {
        let model = designModel()
        #expect(model.activity.hasActivity)
        for scheme in [ColorScheme.light, .dark] {
            try renderForReview(OverviewView().environmentObject(model).groupBoxStyle(HerdwayCardStyle())
                                    .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 1207, height: 2700), name: "activity-overview-\(scheme)")
        }
        try renderForReview(OverviewView().environmentObject(model).groupBoxStyle(HerdwayCardStyle()).background(HerdwayTheme.canvas),
                            size: NSSize(width: 867, height: 2900), name: "activity-overview-narrow")
    }
}

// MARK: - The Overview's order

@Suite struct ActivityOverviewOrderTests {
    /// Your week comes after Insights, as the plan draws it, but after the agents and the three figures too — below
    /// the first viewport, whose word budget it would otherwise spend — and before the daily chart it sits beside.
    @MainActor @Test func yourWeekSitsBelowTheFirstViewport() throws {
        let order = OverviewView.bodyOrder
        let week = try #require(order.firstIndex(of: .week))
        for earlier in [OverviewView.Slot.greeting, .rightNow, .insights, .quota, .agents, .tiles] {
            let index = try #require(order.firstIndex(of: earlier))
            #expect(index < week, "\(earlier)")
        }
        let chart = try #require(order.firstIndex(of: .chart))
        #expect(week < chart)
    }
}

// MARK: - The accessibility tree, as VoiceOver would walk it

///
/// SwiftUI builds no accessibility tree for an app no assistive client has asked about: in the test host an
/// `NSHostingView` has no accessibility children at all. VoiceOver asks by setting `AXEnhancedUserInterface` on the
/// application, and set in-process the same attribute makes SwiftUI build the tree on request (checked 2026-10-02 on
/// this Mac, macOS 27: zero children before, every node after, presses delivered to Button actions and to
/// `.accessibilityAction`). It is switched on only inside one synchronous call and put back before it returns, so no
/// other test on the main actor ever runs with it on. SwiftUI's nodes answer the NSAccessibility methods without
/// declaring the protocol, so they are asked through `AnyObject`.
@MainActor
enum AXTree {
    private static let enhanced = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")

    static func with<T>(_ body: () throws -> T) rethrows -> T {
        let previous = NSApp.accessibilityAttributeValue(enhanced)
        NSApp.accessibilitySetValue(true, forAttribute: enhanced)
        defer { NSApp.accessibilitySetValue(previous ?? false, forAttribute: enhanced) }
        return try body()
    }

    /// A static text's words are its value, not its label. `accessibilityValue` has several Objective-C signatures,
    /// so `AnyObject` cannot name it unambiguously; the selector can.
    private static func value(of element: AnyObject) -> String? { text(of: element, "accessibilityValue") }

    /// A string attribute asked for by its selector, which SwiftUI may answer with an attributed string.
    private static func text(of element: AnyObject, _ name: String) -> String? {
        let selector = NSSelectorFromString(name)
        guard let object = element as? NSObject, object.responds(to: selector),
              let raw = object.perform(selector)?.takeUnretainedValue() else { return nil }
        return (raw as? NSAttributedString)?.string ?? (raw as? String)
    }

    /// Every element under `root`, depth first, with the words it carries — label, title and value.
    private static func elements(in root: NSView) -> [(element: AnyObject, words: [String])] {
        var out: [(AnyObject, [String])] = []
        func walk(_ element: AnyObject, depth: Int) {
            guard depth < 80 else { return }
            let words = [text(of: element, "accessibilityLabel"), text(of: element, "accessibilityTitle"), value(of: element)]
                .compactMap { $0 }.filter { !$0.isEmpty }
            out.append((element, words))
            for child in (element.accessibilityChildren?() ?? nil) ?? [] { walk(child as AnyObject, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return out
    }

    static func words(in root: NSView) -> [String] {
        with { elements(in: root).flatMap(\.words) }
    }

    static func contains(_ label: String, in root: NSView) -> Bool {
        words(in: root).contains(label)
    }
    static func enabled(_ label: String, in root: NSView) -> Bool {
        with { elements(in: root).first(where: { $0.words.contains(label) })?.element.isAccessibilityEnabled?() ?? false }
    }
    static func setText(_ label: String, value: String, in root: NSView) -> Bool {
        with {
            guard let element = elements(in: root).first(where: { $0.words.contains(label) && ($0.element.accessibilityRole?() ?? nil) == .textField })?.element else { return false }
            element.setAccessibilityFocused?(true)
            guard let editor = root.window?.firstResponder as? NSTextView else { return false }
            editor.selectAll(nil)
            editor.insertText(value, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            return true
        }
    }
    /// The screen frame of the first element whose words contain `part`.
    static func frame(containing part: String, in root: NSView) -> NSRect? {
        with {
            elements(in: root).first { $0.words.contains { $0.contains(part) } }
                .flatMap { ($0.element as? NSAccessibilityProtocol)?.accessibilityFrame() }
        }
    }
    /// Selects `part` in the text that holds it, as assistive technology selects, and returns what that text then
    /// reports as selected. Nil when no element holding `part` takes a selection, as text that cannot be selected
    /// does not.
    static func select(_ part: String, in root: NSView) -> String? {
        with {
            let set = NSSelectorFromString("setAccessibilitySelectedTextRange:"), get = NSSelectorFromString("accessibilitySelectedText")
            for (element, _) in elements(in: root) {
                guard let object = element as? NSObject, object.responds(to: set), object.responds(to: get),
                      let text = element as? NSAccessibilityProtocol,
                      let whole = value(of: element), let range = whole.range(of: part) else { continue }
                text.setAccessibilitySelectedTextRange(NSRange(range, in: whole))
                return text.accessibilitySelectedText()
            }
            return nil
        }
    }

    /// What VoiceOver stops on to act — buttons, switches, links, adjustable elements — each with its role and the
    /// words it carries. A control with no words is one VoiceOver can only call "button". AppKit's own scroller
    /// arrows and knobs are left out: they are parts of a scroll bar, which VoiceOver names itself.
    static func controls(in root: NSView) -> [(role: String, words: [String])] {
        let acting: Set<NSAccessibility.Role> = [.button, .checkBox, .radioButton, .popUpButton, .menuButton, .link,
                                                 .slider, .incrementor, .disclosureTriangle]
        return with {
            elements(in: root).compactMap { element, words in
                guard let role = element.accessibilityRole?() ?? nil, acting.contains(role) else { return nil }
                let parent = (element.accessibilityParent?() ?? nil) as AnyObject?
                if (parent?.accessibilityRole?() ?? nil) == .scrollBar { return nil }
                return (role.rawValue, words)
            }
        }
    }

    /// Steps the element `label` names up or down, as VoiceOver's VO-Up / VO-Down arrows do on an adjustable one.
    /// False when nothing carries the label or it does not take the action.
    static func adjust(_ label: String, up: Bool, in root: NSView) -> Bool {
        with {
            guard let element = elements(in: root).first(where: { $0.words.contains(label) })?.element else { return false }
            return (up ? element.accessibilityPerformIncrement?() : element.accessibilityPerformDecrement?()) ?? false
        }
    }

    /// The role of the element `label` names and what VoiceOver says for its value: the value's description where
    /// it has one, as a slider does, otherwise the value itself.
    static func describe(_ label: String, in root: NSView) -> (role: String, value: String?)? {
        with {
            guard let element = elements(in: root).first(where: { $0.words.contains(label) })?.element else { return nil }
            let described = text(of: element, "accessibilityValueDescription").flatMap { $0.isEmpty ? nil : $0 }
            return ((element.accessibilityRole?() ?? nil)?.rawValue ?? "", described ?? value(of: element))
        }
    }

    /// Presses the element `label` names, as VoiceOver's VO-Space would. False when nothing carries the label.
    static func press(_ label: String, in root: NSView) -> Bool {
        with {
            guard let element = elements(in: root).first(where: { $0.words.contains(label) })?.element else { return false }
            return element.accessibilityPerformPress?() ?? false
        }
    }
}

// MARK: - Hunt, 2026-10-04

@Suite struct ActivityCalendarCursorTests {
    /// The grid had focus when the week turned and its oldest column dropped: the cursor still named a day it no
    /// longer showed, and every move but → left it there. Return then filtered to a day outside the grid.
    @Test func aCursorOnADroppedDayComesBackIntoView() throws {
        let cal = ActivityFixtures.eastern()
        let now = ActivityFixtures.at(cal, 2026, 9, 30)
        let calendar = ActivityFixtures.build([], now: now, cal: cal)
        let first = try #require(calendar.visibleCells.first?.day)
        let dropped = try #require(cal.date(byAdding: .day, value: -7, to: first))
        for move in [ActivityCalendar.Move.previousDay, .nextDay, .previousWeek, .nextWeek] {
            #expect(calendar.moving(dropped, move) == first, "\(move)")
        }
        #expect(calendar.cursorDay(dropped, selection: nil) == calendar.visibleCells.last?.day)
        #expect(calendar.cursorDay(first, selection: nil) == first)
    }
}
