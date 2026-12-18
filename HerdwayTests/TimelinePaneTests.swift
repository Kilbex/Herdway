import Testing
import Foundation
@testable import Herdway

/// Regressions for T3 of `docs/PRIORITIES-5.md`, surface half: the chart's columns, the pane's sentences and
/// the largest-inputs table.
///
/// Everything here is a value: `TimelineColumns`, `TimelinePaneCopy` and `LargestInputs` are free functions on
/// enums rather than statics on a `View`, precisely so a test can call them off the main queue — one on a
/// `View` inherits `@MainActor` and traps in `dispatch_assert_queue`. Nothing reads the user's home or the
/// repository's own sources, which would stall the run behind a macOS folder-consent dialog.
@Suite(.sandboxedWrites)
struct TimelinePaneTests {

    // MARK: Fixtures

    private func point(_ index: Int, _ context: Int, _ parts: [RequestPart] = [],
                       unattributed: Int = 0, baseline: Bool = false, at: Date? = nil) -> RequestPoint {
        RequestPoint(index: index, requestKey: "req-\(index)", at: at, context: context,
                     parts: parts, unattributed: unattributed, isBaseline: baseline)
    }

    private func timeline(_ points: [RequestPoint], gaps: [TimelineGap] = [], agent: AgentKind = .claude,
                          window: Int? = nil, measured: Int = 0, attributed: Int = 0,
                          complete: Bool = true, reason: String? = nil, hasParts: Bool = true) -> SessionTimeline {
        SessionTimeline(recordID: "claude|fixture", agent: agent, points: points, gaps: gaps,
                        contextWindow: window, measuredGrowth: measured, attributedGrowth: attributed,
                        isComplete: complete, truncationReason: reason, hasParts: hasParts)
    }

    /// The three-request session every column test is built on: a baseline, a request whose growth is what the
    /// model wrote, and one whose growth is a tool result with a residual Herdway could not name.
    private var threeRequests: SessionTimeline {
        timeline([
            point(1, 1_000, [RequestPart(kind: .baseline, tokens: 1_000)], baseline: true),
            point(2, 3_000, [RequestPart(kind: .said, tokens: 1_500), RequestPart(kind: .toolResult, tokens: 500, label: "Bash")]),
            point(3, 4_000, [RequestPart(kind: .toolResult, tokens: 900, label: "Read", path: "/tmp/plan.md"),
                             RequestPart(kind: .unattributed, tokens: 100)], unattributed: 100),
        ], measured: 3_000, attributed: 2_900)
    }

    private func record(_ id: String, reads: [String: FileReadTally], isChild: Bool = false,
                        agent: AgentKind = .claude) -> SessionRecord {
        var r = SessionRecord(agent: agent, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                              startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(), costEstimate: nil,
                              turns: 2, userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                              agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id)",
                              transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                              source: nil, resumeCommand: nil)
        r.fileReads = reads
        if isChild { r.parentSessionId = "parent" }
        return r
    }

    /// A pinned calibration, so a row asserts against a stated ratio rather than whatever this Mac measured
    /// on the day the suite runs.
    private var pinned: ToolTokenCalibration {
        var c = ToolTokenCalibration()
        c.perTool = ["Read": 2.5]
        c.pairs = ["Read": 100]
        c.totalPairs = 100
        c.overallCharsPerToken = 2.1
        c.isMeasured = true
        return c
    }

    // MARK: The columns

    /// The bar is cumulative: its top is the context the split accounts for at that request, which is what
    /// makes the counter's line — drawn over it — a comparison rather than a decoration.
    @Test func theStackIsCumulativeAndItsTopIsTheAttributedContext() {
        let columns = TimelineColumns.build(threeRequests)
        #expect(columns.count == 3)
        #expect(columns.map(\.x) == [1, 2, 3])
        #expect(columns[0].bands.map(\.tokens).reduce(0, +) == 1_000)
        #expect(columns[1].bands.map(\.tokens).reduce(0, +) == 3_000)
        #expect(columns[2].bands.map(\.tokens).reduce(0, +) == 4_000)
        // In drawing order, bottom first, and one band per kind however many parts fed it.
        #expect(columns[2].bands.map(\.kind) == [.baseline, .said, .toolResult, .unattributed])
        #expect(columns[2].bands.first { $0.kind == .toolResult }?.tokens == 1_400)
        #expect(columns[1].growth == 2_000)
        #expect(columns[0].growth == nil)
    }

    /// A compaction rebuilt the prefix, so the stack starts again from the new baseline. Carrying the old
    /// total forward would draw a session as still holding tokens it is no longer charged for.
    @Test func aBreakRestartsTheStackRatherThanCarryingTheOldTotal() {
        let t = timeline([
            point(1, 1_000, [RequestPart(kind: .baseline, tokens: 1_000)], baseline: true),
            point(2, 3_000, [RequestPart(kind: .said, tokens: 2_000)]),
            point(3, 500, [RequestPart(kind: .baseline, tokens: 500)], baseline: true),
            point(4, 900, [RequestPart(kind: .said, tokens: 400)]),
        ], gaps: [TimelineGap(beforeIndex: 3, cause: .compaction(trigger: "auto", preTokens: 3_000, postTokens: 500, droppedTokens: 2_500), from: 3_000, to: 500)])
        let columns = TimelineColumns.build(t)
        #expect(columns[2].bands == [TimelineBand(kind: .baseline, tokens: 500)])
        #expect(columns[2].bands.map(\.tokens).reduce(0, +) == 500)
        #expect(columns[3].bands.map(\.tokens).reduce(0, +) == 900)
        // The fall across the break is not a growth: the two counters describe different prefixes.
        #expect(columns[2].growth == nil)
        #expect(columns[3].growth == 400)
        #expect(columns.map(\.run) == [0, 0, 1, 1], "the counter line must stop at the reset")
    }

    @Test func aResetInsideABucketKeepsBothSidesOfTheBarChart() {
        let t = timeline([
            point(1, 1_000, [RequestPart(kind: .baseline, tokens: 1_000)], baseline: true),
            point(2, 400, [RequestPart(kind: .baseline, tokens: 400)], baseline: true),
            point(3, 700, [RequestPart(kind: .said, tokens: 300)]),
            point(4, 900, [RequestPart(kind: .said, tokens: 200)]),
        ], gaps: [TimelineGap(beforeIndex: 2, cause: .unexplained, from: 1_000, to: 400)])
        let columns = TimelineColumns.build(t, limit: 2)
        #expect(columns.map(\.x) == [1, 3, 4])
        #expect(columns.map(\.run) == [0, 1, 1])
        #expect(columns.map { $0.bands.reduce(0) { $0 + $1.tokens } } == [1_000, 700, 900])
        #expect(columns[1].firstIndex == 2)
        #expect(columns[1].growth == nil)
    }

    /// The longest session on this Mac is 793 requests. At the ~900 pt the pane's chart gets, one bar each
    /// would be under a point wide and 8,000 marks would redraw on every hover frame.
    @Test func aSessionLongerThanTheChartIsWideIsBucketed() {
        let points = (1...793).map { point($0, 1_000 + $0 * 10, [RequestPart(kind: $0 == 1 ? .baseline : .said, tokens: $0 == 1 ? 1_010 : 10)], baseline: $0 == 1) }
        let columns = TimelineColumns.build(timeline(points))
        #expect(columns.count <= TimelineColumns.maxColumns)
        #expect(columns[0].span == 3)
        // The x value is a real request number either way, so the axis is never read as something else.
        #expect(columns[0].x == 3)
        #expect(columns.last?.lastIndex == 793)
        #expect(TimelinePaneCopy.perBar(columns) == "3 requests per bar")
    }

    /// 287 of this Mac's 321 sessions are under 300 requests and draw one bar each, including the 25 MB
    /// transcript the acceptance names, which has 228.
    @Test func aSessionShorterThanTheChartIsWideDrawsOneBarPerRequest() {
        let points = (1...228).map { point($0, 1_000 * $0, [RequestPart(kind: .said, tokens: 1_000)]) }
        let columns = TimelineColumns.build(timeline(points))
        #expect(columns.count == 228)
        #expect(columns.allSatisfy { $0.span == 1 })
        #expect(columns.map(\.x) == Array(1...228))
        #expect(TimelinePaneCopy.perBar(columns) == nil)
    }

    /// "Reasoning, not counted" is a sentence about a build, not a size: 0 of this Mac's 14,462 requests on
    /// 2.1.224 and 2.1.227 carry the counter. It draws nothing and is named in the legend.
    @Test func aZeroTokenPartDrawsNoBandAndStaysInTheLegend() {
        let t = timeline([
            point(1, 1_000, [RequestPart(kind: .baseline, tokens: 1_000)], baseline: true),
            point(2, 2_000, [RequestPart(kind: .reasoningNotCounted, tokens: 0, label: "not counted before 2.1.235"),
                             RequestPart(kind: .said, tokens: 1_000)]),
        ])
        let columns = TimelineColumns.build(t)
        #expect(!columns.contains { $0.bands.contains { $0.kind == .reasoningNotCounted } })
        #expect(TimelineColumns.legendKinds(t).contains(.reasoningNotCounted))
        #expect(TimelineColumns.legendKinds(t) == [.baseline, .reasoningNotCounted, .said])
    }

    /// Codex writes one cumulative counter per turn, so its single part is already the whole context. Adding
    /// those together would draw the sum of every turn — 60K where the counter says 30K on a three-turn
    /// thread — instead of the shape the counter has.
    @Test func aCodexThreadsBarsAreItsCounterAndAreNotAccumulated() {
        let turns = [10_000, 20_000, 30_000].enumerated().map { index, tokens in
            point(index + 1, tokens, [RequestPart(kind: .baseline, tokens: tokens, label: "turn")],
                  baseline: index == 0)
        }
        let columns = TimelineColumns.build(timeline(turns, agent: .codex, hasParts: false))
        #expect(columns.map { $0.bands.map(\.tokens).reduce(0, +) } == [10_000, 20_000, 30_000])
        #expect(columns.map(\.context) == [10_000, 20_000, 30_000])
        #expect(columns[2].growth == 10_000)
        // The same points on a Claude session, where a part is what arrived since the last request, stack.
        let claude = TimelineColumns.build(timeline(turns))
        #expect(claude.map { $0.bands.map(\.tokens).reduce(0, +) } == [10_000, 30_000, 60_000])
    }

    // MARK: The readout

    @Test func theReadoutNamesTheLargestContributorAndTheFileItCameFrom() {
        let columns = TimelineColumns.build(threeRequests)
        let readout = TimelineReadout.build(columns[2], previous: columns[1])
        #expect(readout.heading.hasPrefix("#3 · "))
        #expect(readout.heading.hasSuffix("4.0K sent"))
        #expect(readout.change == "+1.0K since #2")
        #expect(readout.largest == "Read plan.md 900")
        #expect(readout.largestPath == "/tmp/plan.md")
        #expect(readout.residual == "100 unattributed")
    }

    /// 30 of this Mac's 321 sessions attribute more than the counter grew. A stack has no honest way to draw
    /// a negative segment, so the overshoot is a sentence and never a band.
    @Test func anOverAttributedRequestIsNamedAndNeverDrawnAsABand() {
        let t = timeline([
            point(1, 1_000, [RequestPart(kind: .baseline, tokens: 1_000)], baseline: true),
            point(2, 6_000, [RequestPart(kind: .toolResult, tokens: 7_000, label: "Bash")], unattributed: -2_000),
        ])
        let columns = TimelineColumns.build(t)
        #expect(columns.allSatisfy { $0.bands.allSatisfy { $0.tokens > 0 } })
        #expect(!columns.contains { $0.bands.contains { $0.kind == .unattributed } })
        let readout = TimelineReadout.build(columns[1], previous: columns[0])
        #expect(readout.residual == "parts run 2.0K above the counter")
        // The residual is the part Herdway could not name; it is never offered as a contributor.
        #expect(readout.largest == "Bash 7.0K")
    }

    // MARK: The header

    /// Inside the ±10 % band the split was measured in, the badge states a distance; outside it, a direction.
    @Test func theAgreementBadgeNamesADirectionOnlyOutsideTheMeasuredBand() {
        for endpoint in [90, 110] {
            let t = timeline([], measured: 100, attributed: endpoint)
            #expect(TimelinePaneCopy.agreement(t) == "parts within 10% of the counter")
            #expect(TimelinePaneCopy.uncertainSplitNote(t) == nil)
        }
        #expect(TimelinePaneCopy.agreement(timeline([], measured: 100_000, attributed: 103_000))
                == "parts within 3% of the counter")
        #expect(TimelinePaneCopy.agreement(timeline([], measured: 100_000, attributed: 118_000))
                == "parts run 18% above the counter")
        #expect(TimelinePaneCopy.agreement(timeline([], measured: 100_000, attributed: 80_000))
                == "parts run 20% below the counter")
        #expect(TimelinePaneCopy.agreement(timeline([], measured: 100_000, attributed: 80_000, complete: false))
                == "parts run 20% below the counter in the read portion")
        // A Codex thread has a counter and no split, so there is nothing to agree with and no badge.
        #expect(TimelinePaneCopy.agreement(timeline([], agent: .codex, hasParts: false)) == nil)
        #expect(TimelinePaneCopy.uncertainSplitNote(timeline([], measured: 100_000, attributed: 103_000)) == nil)
        #expect(TimelinePaneCopy.uncertainSplitNote(timeline([], measured: 100_000, attributed: 80_000))?.contains("do not explain") == true)
        #expect(TimelinePaneCopy.uncertainSplitNote(timeline([], agent: .codex, hasParts: false)) == nil)
    }

    @Test func offsettingRequestErrorsRemainVisibleWhenSessionTotalsAgree() throws {
        var t = timeline([
            point(1, 100, [.init(kind: .baseline, tokens: 100)], baseline: true),
            point(2, 200, [.init(kind: .said, tokens: 70), .init(kind: .unattributed, tokens: 30)], unattributed: 30),
            point(3, 300, [.init(kind: .said, tokens: 130)], unattributed: -30),
        ], measured: 200, attributed: 200)
        #expect(TimelinePaneCopy.agreement(t) == "parts within 0% of the counter")
        let summary = try #require(TimelinePaneCopy.attributionSummary(t))
        #expect(summary.contains("200 recorded"))
        #expect(summary.contains("200 in named estimates"))
        #expect(summary.contains("30 unattributed"))
        #expect(summary.contains("30 in overestimates"))
        let column = try #require(TimelineColumns.build(t, limit: 1).last)
        #expect(TimelineReadout.build(column, previous: nil).residual == "30 unattributed · parts run 30 above the counter")
        t.isComplete = false
        #expect(TimelinePaneCopy.attributionSummary(t)?.contains("in the read portion") == true)
        t.hasParts = false
        #expect(TimelinePaneCopy.attributionSummary(t) == nil)
        #expect(TimelinePaneCopy.attributionSummary(timeline([t.points[0]])) == nil)
    }

    @Test func thePaneQualifiesDeferredToolNamesNearUnattributedGrowth() {
        var incomplete = timeline([], measured: 800, attributed: 100)
        incomplete.deferredToolNameMentions = 2
        let note = TimelinePaneCopy.deferredToolNote(incomplete)
        #expect(note?.contains("2 deferred tool name mentions") == true)
        #expect(note?.contains("do not show whether the definitions entered context") == true)
        #expect(note?.contains("leaves that growth unattributed") == true)

        incomplete.deferredToolNameMentions = 0
        #expect(TimelinePaneCopy.deferredToolNote(incomplete) == nil)
    }

    @Test func theHeaderSaysWhereTheSessionStartedWhereItPeakedAndItsWindow() {
        let t = timeline([point(1, 29_760, [], baseline: true), point(2, 512_000), point(3, 400_000)],
                         window: 1_000_000)
        #expect(TimelinePaneCopy.range(t) == "29.8K → 512K of 1.00M")
        #expect(TimelinePaneCopy.requests(t) == "3 requests")
        // Codex bars are turns, not requests: one turn holds several API requests.
        #expect(TimelinePaneCopy.requests(timeline([point(1, 10)], agent: .codex)) == "1 turn")
    }

    /// Only a `compact_boundary` record may say "compacted". 7 of this Mac's 13 Claude context drops are a
    /// `/model` or `/effort`, and 4 carry no marker at all.
    @Test func aBreakIsCalledACompactionOnlyWhereTheBoundaryRecordSaysSo() {
        let compaction = TimelineGap(beforeIndex: 2, cause: .compaction(trigger: "auto", preTokens: 1_000_022, postTokens: 17_915, droppedTokens: 982_107), from: 1_000_022, to: 17_915)
        let command = TimelineGap(beforeIndex: 3, cause: .command("model"), from: 200_000, to: 12_000)
        let unexplained = TimelineGap(beforeIndex: 4, cause: .unexplained, from: 90_000, to: 40_000)
        #expect(compaction.label == "compacted · 1.00M → 17.9K")
        #expect(command.label == "context reset · /model")
        #expect(unexplained.label == "context reset")
        #expect(!command.label.contains("compact"))
        #expect(!unexplained.label.contains("compact"))
        // Codex writes the marker with no metadata: the counters either side are what there is.
        let codex = TimelineGap(beforeIndex: 5, cause: .compaction(trigger: "codex", preTokens: 0, postTokens: 0, droppedTokens: 0), from: 300_000, to: 25_000)
        #expect(codex.label == "compacted · 300K → 25.0K")

        let t = timeline([point(1, 10)], gaps: [compaction, command, unexplained])
        #expect(TimelinePaneCopy.gaps(t) == "1 compaction · 2 context resets, drawn as breaks")
        #expect(TimelinePaneCopy.gaps(timeline([point(1, 10)])) == nil)
    }

    /// The break is drawn on the bar that starts again, whatever bucket that bar fell in.
    @Test func theBreakIsPlacedOnTheBarThatStartsAgain() {
        let points = (1...600).map { point($0, 1_000, [RequestPart(kind: .said, tokens: 10)]) }
        let columns = TimelineColumns.build(timeline(points))
        let column = TimelineColumns.column(containing: 301, in: columns)
        #expect(column != nil)
        #expect((column?.firstIndex ?? 0) <= 301 && 301 <= (column?.lastIndex ?? 0))
        // A hover lands between two bars on a bucketed session; the nearest column answers it.
        #expect(TimelineColumns.nearest(to: 302, in: columns)?.id == column?.id)
        #expect(TimelineColumns.nearest(to: 10_000, in: columns)?.id == columns.last?.id)
    }

    // MARK: The largest inputs

    /// Read is 22.6 % of tool-result characters on this Mac against Bash's 74.9 %, and 0 % in 166 of the 321
    /// sessions. A table of files alone would not add up to the chart's tool-result band.
    @Test func sessionRowsCoverEveryToolResultNotOnlyTheOnesNamingAFile() {
        let t = timeline([
            point(1, 1_000, [RequestPart(kind: .baseline, tokens: 1_000)], baseline: true),
            point(2, 20_000, [RequestPart(kind: .toolResult, tokens: 12_000, label: "Bash"),
                              RequestPart(kind: .toolResult, tokens: 5_000, label: "Read", path: "/tmp/plan.md"),
                              RequestPart(kind: .image, tokens: 200, label: "Read", path: "/tmp/plan.md")]),
        ])
        let rows = LargestInputs.session(t)
        #expect(rows.count == 2)
        #expect(rows[0].label == "Bash")
        #expect(rows[0].path == nil)
        #expect(rows[0].tokens == 12_000)
        #expect(rows[1].path == "/tmp/plan.md")
        // The image came back on the result that carried it, so it is not a second read.
        #expect(rows[1].tokens == 5_200)
        #expect(rows[1].reads == 1)
        #expect(abs(LargestInputs.fileShare(rows) - 5_200.0 / 17_200.0) < 0.0001)
        #expect(LargestInputs.fileShare([]) == 0)
    }

    /// The window scope is the question `SessionRecord.fileReads` is indexed for: no parse of the one selected
    /// transcript can say how many sessions read a file.
    @Test func windowRowsSumEverySessionsReadsAndCountTheSessionsThatMadeThem() throws {
        let records = [
            record("a", reads: ["/p/plan.md": FileReadTally(reads: 3, chars: 25_000, imageTokens: 0),
                                "/p/small.swift": FileReadTally(reads: 1, chars: 500, imageTokens: 0)]),
            record("b", reads: ["/p/plan.md": FileReadTally(reads: 2, chars: 15_000, imageTokens: 0)]),
            // A spawned run's reads belong to the session that spawned it, counted once there.
            record("c", reads: ["/p/plan.md": FileReadTally(reads: 9, chars: 90_000, imageTokens: 0)], isChild: true),
            // No other agent's records name a path.
            record("d", reads: ["/p/plan.md": FileReadTally(reads: 4, chars: 40_000, imageTokens: 0)], agent: .codex),
        ]
        let inputs = LargestInputs.window(records, calibration: pinned)
        #expect(inputs.files == 2)
        #expect(inputs.sessions == 2)
        let plan = try #require(inputs.rows.first)
        #expect(plan.path == "/p/plan.md")
        #expect(plan.reads == 5)
        #expect(plan.sessions == 2)
        // 40,000 characters at the pinned 2.5 for Read, plus 30 tokens of framing on each of the 5 results.
        #expect(plan.tokens == 16_000 + 5 * ToolTokenCalibration.framingTokensPerResult)
    }

    /// 2,052 distinct paths across this Mac's window: the table shows the largest and the caption says how
    /// many there were, rather than becoming a second index.
    @Test func windowRowsAreCappedAndTheNoteStatesHowManyThereWere() {
        let reads = Dictionary(uniqueKeysWithValues: (1...250).map {
            ("/p/file-\(String(format: "%03d", $0)).md", FileReadTally(reads: 1, chars: $0 * 100, imageTokens: 0))
        })
        let inputs = LargestInputs.window([record("a", reads: reads)], calibration: pinned)
        #expect(inputs.rows.count == LargestInputs.limit)
        #expect(inputs.files == 250)
        // Largest first, so the cap drops the smallest and never an arbitrary 200.
        #expect(inputs.rows[0].path == "/p/file-250.md")
        let note = ScreenNote.largestInputsAcrossTheWindow(files: inputs.files, sessions: inputs.sessions,
                                                           shown: inputs.rows.count)
        #expect(note.text.hasPrefix("250 files read across 1 session in the window, largest 200 shown."))
        // Nothing dropped: no claim about a cap that did not bite.
        #expect(!ScreenNote.largestInputsAcrossTheWindow(files: 8, sessions: 3, shown: 8).text.contains("shown"))
    }

    // MARK: The pane's states

    /// The acceptance: a session with one request draws no chart and says why.
    @Test func aSessionWithOneRequestDrawsNoChartAndSaysWhy() {
        #expect(TimelinePaneCopy.state(timeline([point(1, 29_760)]), agent: .claude) == .singleRequest)
        #expect(TimelinePaneCopy.singleRequestDetail.contains("one request"))
        #expect(TimelinePaneCopy.state(threeRequests, agent: .claude) == .chart)
    }

    /// The pane never claims a shape it did not read: a transcript that has gone, and an agent that writes no
    /// per-request counter, each say so in their own words.
    @Test func aPaneWithNothingToDrawSaysWhatItCouldNotRead() {
        let gone = timeline([], complete: false, reason: "this transcript is no longer on disk")
        #expect(TimelinePaneCopy.state(gone, agent: .claude) == .nothingRead("this transcript is no longer on disk"))
        guard case .nothingRead(let sentence) = TimelinePaneCopy.state(timeline([], agent: .opencode), agent: .opencode) else {
            Issue.record("an agent with no per-request record should say so"); return
        }
        #expect(sentence.contains(AgentKind.opencode.displayName))
    }

    /// A rollout read from its tail keeps the sentence that says so beside the bars it did read: 1,243 of this
    /// Mac's Codex records are tail-only.
    @Test func aTailOnlyRolloutKeepsItsReasonAndSaysItHasNoSplit() throws {
        let t = timeline([point(1, 10_000, [RequestPart(kind: .baseline, tokens: 10_000, label: "turn")], baseline: true),
                          point(2, 20_000, [RequestPart(kind: .baseline, tokens: 20_000, label: "turn")])],
                         agent: .codex, complete: false,
                         reason: "read from the last 8 MB of a 413.1 MB rollout", hasParts: false)
        #expect(TimelinePaneCopy.state(t, agent: .codex) == .chart)
        #expect(t.truncationReason?.contains("413.1 MB") == true)
        let note = try #require(TimelinePaneCopy.splitNote(t))
        #expect(note.contains("one cumulative counter per turn"))
        #expect(TimelinePaneCopy.splitNote(threeRequests) == nil)
    }

    // MARK: The catalogue

    /// The pane's three sentences come from the catalogue, and the sessions screen still fits its budget of 6.
    @Test func thePanesNotesFitTheSessionsBudgetAndSayEachThingOnce() {
        let plan = ScreenNote.plan(for: .sessions, quotaWindows: [], commonDays: 30, calibration: "",
                                   imagesWithoutDimensions: 0, imageCount: 0, latencyFootnote: nil,
                                   spawnedRunCount: 0, skillBudgetFraction: 0.01, contextWindow: 1_000_000,
                                   expiredWindows: [], showsCosts: true, sessionsWithoutContext: 0,
                                   timeline: ScreenNote.TimelinePlan(gaps: 2, fileShare: 0.3))
        let inline = plan.filter { $0.placement == .inline && $0.scope == .screen }
        #expect(inline.count <= ScreenNote.Screen.sessions.inlineBudget)
        #expect(Set(plan.map(\.id)).count == plan.count)
        #expect(Set(plan.map(\.claim)).count == plan.count)
        #expect(plan.contains { $0.id == ScreenNote.timelineAttribution.id })
        #expect(plan.contains { $0.id == ScreenNote.timelineGap.id })
        #expect(plan.allSatisfy { !$0.anchor.isEmpty && $0.screen == .sessions })
        // The break note is printed only where there is a break to explain.
        let noGaps = ScreenNote.plan(for: .sessions, quotaWindows: [], commonDays: 30, calibration: "",
                                     imagesWithoutDimensions: 0, imageCount: 0, latencyFootnote: nil,
                                     spawnedRunCount: 0, skillBudgetFraction: 0.01, contextWindow: 1_000_000,
                                     expiredWindows: [], showsCosts: true, sessionsWithoutContext: 0,
                                     timeline: ScreenNote.TimelinePlan(scopeIsWindow: true))
        #expect(!noGaps.contains { $0.id == ScreenNote.timelineGap.id })
        #expect(noGaps.contains { $0.id == "sessions.largestInputs.window" })
    }

    /// Until a session is selected the screen is the table it always was: the pane's notes are not printed
    /// over an empty pane, which is what `ScreenNoteTests` pins for the sessions plan.
    @Test func theSessionsPlanIsTheCostLegendAloneUntilASessionIsSelected() {
        let plan = ScreenNote.plan(for: .sessions, quotaWindows: [], commonDays: 30, calibration: "",
                                   imagesWithoutDimensions: 0, imageCount: 0, latencyFootnote: nil,
                                   spawnedRunCount: 0, skillBudgetFraction: 0.01, contextWindow: 1_000_000,
                                   expiredWindows: [], showsCosts: true, sessionsWithoutContext: 0)
        #expect(plan.map(\.id) == [ScreenNote.costLegend.id])
    }

    /// The session-scope caption states the share it measured, because the table's shape depends on it.
    @Test func theCoverageCaptionStatesTheMeasuredFileShare() {
        #expect(ScreenNote.largestInputsInThisSession(fileShare: 0.302).text.contains("files are 30% of them here"))
        #expect(ScreenNote.largestInputsInThisSession(fileShare: 0).text.contains("files are 0% of them here"))
        #expect(ScreenNote.timelineAttribution.text.contains("badge compares named estimates with recorded growth"))
        #expect(!ScreenNote.timelineAttribution.text.contains("85%"), "a historical corpus result must not be a standing UI claim")
        #expect(ScreenNote.timelineAttribution.placement == .onDemand)
        #expect(ScreenNote.timelineGap.text.contains("compaction only where the transcript carries the boundary record"))
    }
}
