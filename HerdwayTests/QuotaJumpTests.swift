import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// T76 · "Not from this Mac": a rise between two readings of one window while this Mac's sessions of that agent
// were idle is named — where the use did not come from, never what caused it.

private let t0 = Date(timeIntervalSince1970: 1_790_000_000)   // a fixed instant; every fixture counts from it
private func at(_ hours: Double) -> Date { t0.addingTimeInterval(hours * 3600) }

private func sample(_ hours: Double, used: Double, reset: Date? = at(100), window: String = "claude|weekly_all") -> QuotaSample {
    QuotaSample(window: window, at: at(hours), usedPercent: used, resetsAt: reset)
}

private func span(_ from: Double, _ to: Double) -> LocalActivity.Span { .init(start: at(from), end: at(to)) }

/// The sessions that took two readings: one ending at the first, one starting at the second. A reading is taken while
/// the agent runs, and without a session beside each the index cannot vouch for the hours between (`hasSpan`).
private func witnesses(_ a: Double, _ b: Double) -> [LocalActivity.Span] { [span(a - 0.1, a), span(b, b + 0.1)] }

private func activity(_ spans: [LocalActivity.Span], agent: AgentKind = .claude, listedAt: Double = 30,
                      unreliable: Set<AgentKind> = []) -> LocalActivity {
    LocalActivity(spans: [agent: spans], listedAt: at(listedAt), unreliable: unreliable, covered: [agent])
}

private func record(_ agent: AgentKind, _ id: String, from: Date?, to: Date?, fullyParsed: Bool = true) -> SessionRecord {
    var r = SessionRecord(agent: agent, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                          startedAt: from, endedAt: to, models: [], usage: TokenUsage(),
                          costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                          skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                          firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                          transcriptPath: "/t/\(id).jsonl", transcriptBytes: 1, cliVersion: nil, gitBranch: nil,
                          isSubagent: false, source: nil, resumeCommand: nil)
    r.transcriptFullyParsed = fullyParsed
    return r
}

@Suite struct QuotaJumpRuleTests {
    /// Claude: 40 % used at hour 0, 75 % at hour 10, the last session ended before the first reading and the next
    /// began after the second. The plan's own example.
    @Test func aRiseWhileThisMacWasIdleIsMarked() throws {
        let samples = [sample(0, used: 40), sample(10, used: 75)]
        let jump = try #require(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                                activity: activity([span(-2, -0.5), span(10.5, 12)])))
        #expect(jump.points == 35)
        #expect(jump.from.at == at(0) && jump.to.at == at(10))
    }

    @Test func aRiseWithALocalSessionBetweenIsNot() {
        let samples = [sample(0, used: 40), sample(10, used: 75)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: activity([span(4, 4.5)])) == nil)
        // A session that merely touches the span's ends made no request inside it.
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: activity([span(-1, 0), span(10, 11)])) != nil)
    }

    @Test func aResetBetweenTheReadingsIsNotAJump() {
        let samples = [sample(0, used: 10, reset: at(5)), sample(10, used: 60, reset: at(173))]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(173), activity: activity(witnesses(0, 10))) == nil)
    }

    /// Claude's own `resets_at` wanders by a minute between readings of one window (2026-09-28: 12:09, 12:10).
    @Test func aResetThatWandersByAMinuteIsTheSameWindow() {
        let samples = [sample(0, used: 10, reset: at(4)), sample(3, used: 40, reset: at(4).addingTimeInterval(60))]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(4), activity: activity(witnesses(0, 3))) != nil)
    }

    @Test func aSmallRiseIsNotAJump() {
        let samples = [sample(0, used: 40), sample(10, used: 44)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100), activity: activity([])) == nil)
        let five = [sample(0, used: 40), sample(10, used: 45)]
        #expect(QuotaJump.latest(in: five, history: five, agent: .claude, liveReset: at(100), activity: activity(witnesses(0, 10))) != nil)
    }

    /// The quota poll runs every two minutes, the index only on a scan: a session started after the last scan
    /// listed the folders is invisible to it, so nothing is claimed past that moment.
    @Test func anIndexListedBeforeTheReadingSaysNothing() {
        let samples = [sample(0, used: 40), sample(10, used: 75)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: activity([], listedAt: 9.9)) == nil)
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: LocalActivity(spans: [.claude: []], listedAt: nil)) == nil)
    }

    @Test func anIndexThatCouldNotReadEverythingSaysNothing() {
        let samples = [sample(0, used: 40), sample(10, used: 75)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: activity([], unreliable: [.claude])) == nil)
        // An agent the index never covered has no evidence either way.
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: LocalActivity(spans: [:], listedAt: at(30), covered: [.codex])) == nil)
    }

    @Test func theNewestJumpInTheWindowIsTheOneNamed() throws {
        let samples = [sample(0, used: 10), sample(5, used: 20), sample(6, used: 21), sample(20, used: 50)]
        let jump = try #require(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                                activity: activity(witnesses(6, 20))))
        #expect(jump.from.at == at(6) && jump.points == 29)
    }

    /// Codex writes a reading from every turn; with sessions in parallel they arrive out of order — 15, 20, 14, 28
    /// within one minute on 2026-09-12. None of those may be compared, whatever the index says.
    @Test func codexReadingsInsideAnHourAreNotCompared() {
        let w = "codex|codex|300|plus"
        let samples = [sample(0, used: 15, window: w), sample(0.002, used: 20, window: w), sample(0.004, used: 14, window: w), sample(0.006, used: 28, window: w),
                       sample(0.9, used: 40, window: w)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .codex, liveReset: at(100), activity: activity([], agent: .codex)) == nil)
    }

    /// A Codex reading is written by a turn on this Mac. The session that took it may begin minutes before it —
    /// that turn is excused — but a session that ran earlier in the gap is not.
    @Test func theCodexTurnThatTookTheReadingIsExcused() {
        let w = "codex|codex|10080|plus"
        let samples = [sample(0, used: 30, window: w), sample(11, used: 42, window: w)]
        let started = 11 - 5.0 / 60
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .codex, liveReset: at(100),
                                 activity: activity([span(-0.1, 0), span(started, 11.5)], agent: .codex)) != nil)
        let earlier = 11 - 30.0 / 60
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .codex, liveReset: at(100),
                                 activity: activity([span(-0.1, 0), span(earlier, 11.5)], agent: .codex)) == nil)
        // The session that took the first reading may write its last events a little after it: those are not
        // requests, because every Codex request writes a reading of its own.
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .codex, liveReset: at(100),
                                 activity: activity([span(-0.1, 0.05), span(started, 11.5)], agent: .codex)) != nil)
        // Claude's reading is a usage fetch, not a turn: nothing before it is excused.
        let claude = [sample(0, used: 30), sample(11, used: 42)]
        #expect(QuotaJump.latest(in: claude, history: claude, agent: .claude, liveReset: at(100),
                                 activity: activity([span(started, 11.5)])) == nil)
    }

    /// A window whose single turns are big moves the bar with them.
    @Test func aCodexWindowWithBigTurnsNeedsABiggerRise() {
        let w = "codex|codex|300|plus"
        var history: [QuotaSample] = []
        for i in 0..<30 { history.append(sample(Double(i) * 0.1 - 40, used: Double(i) * 8, reset: at(-30), window: w)) }
        #expect(QuotaJump.usualStep(history, quietGap: 3600) == 8)
        let current = [sample(0, used: 30, window: w), sample(2, used: 37, window: w)]
        #expect(QuotaJump.latest(in: current, history: history + current, agent: .codex, liveReset: at(100),
                                 activity: activity(witnesses(0, 2), agent: .codex)) == nil)
        let bigger = [sample(0, used: 30, window: w), sample(2, used: 39, window: w)]
        #expect(QuotaJump.latest(in: bigger, history: history + bigger, agent: .codex, liveReset: at(100),
                                 activity: activity(witnesses(0, 2), agent: .codex)) != nil)
        // Too few steps to know: the five points decide.
        #expect(QuotaJump.usualStep(Array(history.prefix(5)), quietGap: 3600) == nil)
    }

    /// Each reading is taken while the agent runs, so a reading with no indexed session near it is a session the
    /// index lost — a transcript deleted by hand, a folder Herdway was not shown — and nothing is claimed across it.
    @Test func aReadingWithNoSessionBesideItSaysNothing() {
        let samples = [sample(0, used: 40), sample(10, used: 75)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100), activity: activity([])) == nil)
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100), activity: activity([span(10, 10.1)])) == nil)
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100), activity: activity([span(-0.1, 0)])) == nil)
        // Within half an hour either side counts; an hour away does not.
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: activity([span(-1, -0.4), span(10.4, 11)])) != nil)
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100),
                                 activity: activity([span(-2, -1), span(10.4, 11)])) == nil)
    }

    /// The review's case: Claude Code deletes after two days, so Monday's working day has no transcript left by
    /// Thursday. Monday 9 AM 20 % to 6 PM 60 % was not idle, and the index cannot reach back to say so either way.
    @Test func anIndexThatCannotReachBackThatFarSaysNothing() throws {
        let reset = at(6 * 24)
        let samples = [sample(0, used: 20, reset: reset), sample(9, used: 60, reset: reset),
                       sample(30, used: 62, reset: reset), sample(55, used: 80, reset: reset)]
        var idx = SessionIndex()
        var cov = SessionCoverage(); cov.retentionDays = 2
        idx.coverage = [.claude: cov]
        idx.requestedHistoryDays = 90
        idx.sessions = [record(.claude, "tue", from: at(26), to: at(34)), record(.claude, "wed", from: at(50), to: at(56))]
        idx.scanStartedAt = at(72)
        let a = LocalActivity(index: idx)
        #expect(a.evidenceFloor[.claude] == at(24))
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: reset, activity: a) == nil)
        // The history window bounds it the same way when it is the shorter.
        idx.requestedHistoryDays = 1
        cov.retentionDays = nil
        idx.coverage = [.claude: cov]
        #expect(LocalActivity(index: idx).evidenceFloor[.claude] == at(48))
    }

    /// A transcript Herdway moved to the Trash leaves the index, not the hours it covered.
    @Test func aTrashedSessionStillCountsAsActivity() {
        var idx = SessionIndex()
        idx.coverage = [.claude: SessionCoverage()]
        idx.sessions = [record(.claude, "before", from: at(-1), to: at(0)), record(.claude, "after", from: at(10), to: at(11))]
        idx.scanStartedAt = at(30)
        let samples = [sample(0, used: 40), sample(10, used: 75)]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100), activity: LocalActivity(index: idx)) != nil)
        let trashed = LocalActivity(index: idx, removed: [RemovedSessionSpan(agent: .claude, start: at(3), end: at(6))])
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .claude, liveReset: at(100), activity: trashed) == nil)
        #expect(RemovedSessionSpan.of(idx.sessions, under: ["/t/after.jsonl"]).map(\.start) == [at(10)])
        #expect(RemovedSessionSpan.of(idx.sessions, under: ["/t"]).count == 2)
        #expect(RemovedSessionSpan.of(idx.sessions, under: ["/t/aft"]).isEmpty)
    }

    @Test func agentsWithoutQuotaNeverJump() {
        let samples = [sample(0, used: 0, window: "antigravity|x"), sample(10, used: 90, window: "antigravity|x")]
        #expect(QuotaJump.latest(in: samples, history: samples, agent: .antigravity, liveReset: at(100), activity: activity([], agent: .antigravity)) == nil)
    }
}

@Suite struct LocalActivityTests {
    @Test func spansMergeAndTheSearchFindsOverlaps() {
        let a = LocalActivity(spans: [.claude: [span(5, 6), span(1, 2), span(1.5, 3)]], listedAt: at(30))
        #expect(a.spans[.claude]?.count == 2)
        #expect(!a.isQuiet(.claude, from: at(2.5), to: at(4)))
        #expect(a.isQuiet(.claude, from: at(3), to: at(5)))
        #expect(!a.isQuiet(.claude, from: at(0), to: at(1.1)))
        #expect(a.isQuiet(.claude, from: at(6), to: at(9)))
        #expect(!a.isQuiet(.claude, from: at(4), to: at(4)))
    }

    /// Built from an index: the pass's listing time, its coverage, and every record's span — a record read from its
    /// tail reaching back indefinitely, a record with no end still running.
    @Test func builtFromAnIndex() {
        var idx = SessionIndex()
        idx.coverage = [.claude: SessionCoverage(), .codex: SessionCoverage()]
        idx.sessions = [record(.claude, "a", from: at(1), to: at(2)),
                        record(.codex, "tail", from: at(5), to: at(6), fullyParsed: false),
                        record(.claude, "open", from: at(20), to: nil)]
        idx.scanStartedAt = at(30)
        let a = LocalActivity(index: idx)
        #expect(a.isQuiet(.claude, from: at(3), to: at(19)))
        #expect(!a.isQuiet(.claude, from: at(3), to: at(21)))
        #expect(!a.isQuiet(.codex, from: at(-50), to: at(4)), "a tail read cannot vouch for where it began")
        #expect(a.isQuiet(.codex, from: at(7), to: at(25)))
        // An index restored from disk has no listing time of this process: nothing is claimed from it.
        idx.scanStartedAt = nil
        #expect(!LocalActivity(index: idx).isQuiet(.claude, from: at(3), to: at(19)))
    }

    @Test func coverageThatCouldNotReadEverythingIsUnreliable() {
        var idx = SessionIndex()
        var bad = SessionCoverage(); bad.sourceReadIncomplete = true
        var errors = SessionCoverage(); errors.errors = 1
        idx.coverage = [.claude: bad, .codex: errors, .antigravity: SessionCoverage()]
        idx.scanStartedAt = at(30)
        let a = LocalActivity(index: idx)
        #expect(a.unreliable == [.claude, .codex])
        #expect(a.isQuiet(.antigravity, from: at(1), to: at(2)))
        #expect(!a.isQuiet(.copilot, from: at(1), to: at(2)), "not covered")
    }
}

@Suite struct QuotaJumpPresentationTests {
    private let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }()

    private var jump: QuotaJump {
        QuotaJump(agent: .claude, from: sample(0, used: 40), to: sample(10, used: 75))
    }

    @Test func theWordsNameNoCause() {
        let now = at(10.5)
        let texts = [jump.line(now: now, calendar: calendar), jump.spokenLine(now: now, calendar: calendar),
                     jump.explanation(now: now, calendar: calendar),
                     QuotaJump(agent: .codex, from: sample(0, used: 1, window: "codex|w"), to: sample(9, used: 9, window: "codex|w"))
                        .explanation(now: now, calendar: calendar)]
        for text in texts {
            for banned in ["because", "caused", "due to", " will ", "!"] {
                #expect(!text.lowercased().contains(banned), "\(banned) in: \(text)")
            }
        }
        #expect(jump.line(now: now, calendar: calendar).hasPrefix("+35 points while this Mac's Claude Code was idle ("))
        #expect(jump.explanation(now: now, calendar: calendar).contains("names none"))
        #expect(jump.explanation(now: now, calendar: calendar).contains("40% used"))
    }

    /// One reading, one integer: at 14.4 the card says "85% left" and the verdict "15% spent", and the ⓘ said "14% used"
    /// (review, 2026-10-18).
    @Test func theExplanationRoundsWhatIsUsedAsTheCardDoes() {
        let words = QuotaJump(agent: .claude, from: sample(0, used: 14.4), to: sample(10, used: 40.2)).explanation(now: at(10.5), calendar: calendar)
        #expect(words.contains("(15% used)") && words.contains("(41% used)"), "\(words)")
        let codex = QuotaJump(agent: .codex, from: sample(0, used: 30, window: "codex|w"), to: sample(10, used: 42, window: "codex|w"), burstHigh: 33.2)
            .explanation(now: at(10.5), calendar: calendar)
        #expect(codex.contains("the highest 34% used"), "\(codex)")
    }

    /// A line through the jump would draw a steady spend across hours this Mac's agent was idle.
    @Test func theDrawnLineIsCutAtTheJump() {
        let window = QuotaWindow(agent: .claude, label: "7-day", usedPercent: 75, resetsAt: at(100),
                                 windowSeconds: 7 * 86_400, fetchedAt: at(10), plan: nil, source: "~/.claude.json",
                                 key: "weekly_all")
        var store = QuotaHistorySnapshot()
        store.series[window.id] = [sample(-2, used: 30), sample(0, used: 40), sample(10, used: 75), sample(10.5, used: 76)]
        let plain = store.trend(for: window, at: at(11))
        #expect(plain.segments.count == 1 && plain.jump == nil)
        let marked = store.trend(for: window, at: at(11), activity: activity(witnesses(0, 10)))
        #expect(marked.jump?.points == 35)
        #expect(marked.segments.map(\.count) == [2, 2])
        // A window past its reset carries no jump.
        #expect(store.trend(for: window, at: at(101), activity: activity(witnesses(0, 10))).jump == nil)
    }

    /// The review's case: Claude's 5-hour window between periods publishes no reset, and the rolling window then
    /// reaches into the period that ended. A jump from that period must not land on the idle window's card.
    @Test func aWindowWithNoResetHasNoJump() {
        let id = "claude|session"
        var store = QuotaHistorySnapshot()
        store.series[id] = [QuotaSample(window: id, at: at(-4), usedPercent: 10, resetsAt: at(-1)),
                            QuotaSample(window: id, at: at(-3), usedPercent: 40, resetsAt: at(-1)),
                            QuotaSample(window: id, at: at(-0.2), usedPercent: 0, resetsAt: nil)]
        let idle = QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 0, resetsAt: nil, windowSeconds: 18_000,
                               fetchedAt: at(-0.2), plan: nil, source: "fixture", key: "session")
        let all = LocalActivity(spans: [.claude: [span(-4.1, -4), span(-3, -2.9)]], listedAt: at(0), covered: [.claude])
        #expect(store.trend(for: idle, at: at(0), activity: all).jump == nil)
    }

    @Test func aCodexLineEndsAtItsNextTurn() {
        let jump = QuotaJump(agent: .codex, from: sample(0, used: 30, window: "codex|w"), to: sample(10, used: 42, window: "codex|w"))
        let line = jump.line(now: at(10.5), calendar: calendar)
        #expect(line.hasPrefix("+12 points while this Mac's Codex was idle ("))
        #expect(line.contains(" until its next turn, "))
        #expect(jump.spokenLine(now: at(10.5), calendar: calendar).contains("idle until the turn that took the later reading"))
    }

    @Test func theChartSaysWhatItMarks() {
        let window = QuotaWindow(agent: .claude, label: "7-day", usedPercent: 75, resetsAt: at(100),
                                 windowSeconds: 7 * 86_400, fetchedAt: at(10), plan: nil, source: "x")
        let runway = QuotaRunway(QuotaReading(window: window, now: at(10.2)))
        let plain = RunwayChart.spokenSummary(runway: runway, jump: nil, now: at(10.2))
        #expect(plain == runway.sentence + ". The dotted line is where an even pace would leave you.")
        let marked = RunwayChart.spokenSummary(runway: runway, jump: jump, now: at(10.2))
        #expect(marked.hasPrefix(plain + " Marked: Up 35 points between "))
        #expect(!marked.contains(".."))
    }
}

/// The note on the two cards that print it, from the design fixture with a jump planted in the Claude 7-day
/// window: 41 % used at the last reading before an idle night, 72 % at the next.
@MainActor
@Suite struct QuotaJumpRenderTests {
    @Test func theCardsMarkTheJump() throws {
        let model = designModel()
        let now = model.quotaDisplayDate
        let window = try #require(model.quota.windows.first { $0.agent == .claude && $0.label == "7-day" })
        let start = try #require(window.windowStart)
        var history = QuotaHistorySnapshot()
        // Two days of steady use, an idle night, and the current reading.
        let evening = now.addingTimeInterval(-11 * 3_600)
        var samples = stride(from: 0.0, through: 1.0, by: 1.0 / 24).map { t in
            QuotaSample(window: window.id, at: start.addingTimeInterval(t * evening.timeIntervalSince(start)),
                        usedPercent: 41 * t, resetsAt: window.resetsAt)
        }
        samples.append(QuotaSample(window: window.id, at: window.fetchedAt!, usedPercent: 72, resetsAt: window.resetsAt))
        history.series[window.id] = samples
        model.applyDesignFixtureForTesting(tallies: [:], liveSessions: 0, history: history)
        var idx = SessionIndex()
        idx.coverage = [.claude: SessionCoverage(), .codex: SessionCoverage()]
        // The day's session, ending ten minutes before the evening reading, and the one that took this morning's.
        idx.sessions = [record(.claude, "day", from: start, to: evening.addingTimeInterval(-600)),
                        record(.claude, "morning", from: window.fetchedAt!.addingTimeInterval(60), to: now)]
        idx.scanStartedAt = now
        model.sessions = idx
        model.rebuildCoverage()

        let trend = model.quotaHistory.trend(for: window, at: now, activity: model.localActivity)
        let jump = try #require(trend.jump)
        #expect(jump.points == 31)
        for scheme in [ColorScheme.light, .dark] {
            try renderForReview(QuotaWindowCard(window: window, now: now).environmentObject(model)
                                    .padding(16).frame(width: 380).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 380, height: 520), name: "t76-window-card-\(scheme == .dark ? "dark" : "light")")
        }
    }
}

// MARK: - Hunt, 2026-10-04

extension QuotaJumpRuleTests {
    /// Parallel Codex sessions write 15, 28, 14 inside a minute; the next morning's turn reads 30. The window stood
    /// at 28 before the quiet hours, so 2 points arrived while idle, not 16.
    @Test func aCodexJumpIsMeasuredFromTheBurstsHighestReading() {
        let w = "codex|codex|10080|plus"
        let burst = [sample(0, used: 15, window: w), sample(0.002, used: 28, window: w), sample(0.004, used: 14, window: w)]
        let next = sample(11, used: 30, window: w)
        let sessions = activity([span(-0.1, 0.01), span(11 - 5.0 / 60, 11.5)], agent: .codex)
        #expect(QuotaJump.latest(in: burst + [next], history: burst + [next], agent: .codex, liveReset: at(100), activity: sessions) == nil)
        // A burst that really ended low still jumps, from its highest reading.
        let low = [sample(0, used: 12, window: w), sample(0.004, used: 14, window: w)]
        let jump = QuotaJump.latest(in: low + [next], history: low + [next], agent: .codex, liveReset: at(100), activity: sessions)
        #expect(jump?.from.usedPercent == 14)
        #expect(jump?.to.usedPercent == 30)
    }

    /// The burst's highest reading is where the rise is measured from, but it is not the reading at `from`'s time:
    /// the ⓘ said "the reading at 9 AM (28% used)" when the reading at 9 AM was 14%, and the chart's connector started
    /// 14 points above the line it joins.
    @Test func aCodexJumpKeepsTheRealReadingItStartsFrom() {
        let w = "codex|codex|10080|plus"
        let burst = [sample(0, used: 20, window: w), sample(0.002, used: 15, window: w), sample(0.004, used: 14, window: w)]
        let next = sample(11, used: 34, window: w)
        let sessions = activity([span(-0.1, 0.01), span(11 - 5.0 / 60, 11.5)], agent: .codex)
        let jump = QuotaJump.latest(in: burst + [next], history: burst + [next], agent: .codex, liveReset: at(100), activity: sessions)
        #expect(jump?.from == burst[2], "from is the reading as it was recorded")
        #expect(jump?.burstHigh == 20)
        #expect(jump?.points == 14, "measured from the burst's highest reading")
        let words = jump?.explanation(now: at(12)) ?? ""
        #expect(words.contains("(the highest 20% used"), "\(words)")
        #expect(!words.contains("(14% used)"), "\(words)")
    }
}
