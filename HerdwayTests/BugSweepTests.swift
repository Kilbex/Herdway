import Testing
import Foundation
@testable import Herdway

/// Regressions for the 2026-09-22 sweep. Four defects, each one a number or a sentence that was wrong for an
/// input the agents on this Mac actually produce, so each test states that input rather than a synthetic
/// minimum. Every one of them fails against the code as it stood before its fix.

private let sweepNow = Date(timeIntervalSince1970: 1_790_000_000)

// MARK: - A window that ran low said so once per second the vendor moved its reset by

/// Codex rewrites `rate_limits` on every turn, and its `resets_at` moves by a second between consecutive
/// events — 13 s across one whole window on this Mac, which is what `QuotaTrend.resetTolerance` was measured
/// and named for. `QuotaNotifier.period` put that second in every notice id, so each jitter was a new period:
/// a window that had already said it was running low said so again on the next reading, and on the one after.
/// The two-minute quota poll means one notification every two minutes for as long as the window stays low.
@Suite struct QuotaNoticeJitterTests {
    /// The same window, read as a live Codex session writes it: the counter creeps, the reset second wobbles.
    private func codexWeekly(used: Double, resetIn: TimeInterval, fetchedAgo: TimeInterval) -> QuotaWindow {
        QuotaWindow(agent: .codex, label: "Weekly", usedPercent: used,
                    resetsAt: sweepNow.addingTimeInterval(resetIn), windowSeconds: 604_800,
                    fetchedAt: sweepNow.addingTimeInterval(-fetchedAgo), plan: "pro",
                    source: "~/.codex/sessions/…/rollout.jsonl", note: nil, key: "codex|10080|pro")
    }

    private func snapshot(_ w: QuotaWindow) -> QuotaSnapshot { QuotaSnapshot(windows: [w], readAt: sweepNow) }

    @Test func theVendorsOwnSecondOfJitterIsNotANewPeriod() throws {
        var ledger = QuotaNoticeLedger()
        let first = QuotaNotifier.decide(snapshot(codexWeekly(used: 84, resetIn: 3 * 3600, fetchedAgo: 30)),
                                         ledger: ledger, at: sweepNow)
        #expect(first.deliver.count == 1)
        #expect(first.schedule.count == 1)
        ledger = first.ledger

        // Thirteen further readings, the reset drifting a second at a time and the counter creeping, which is
        // what an hour of Codex turns looks like on disk. None of them is news.
        for step in 1...13 {
            let w = codexWeekly(used: 84 + Double(step) / 10, resetIn: 3 * 3600 + Double(step), fetchedAgo: 30)
            let d = QuotaNotifier.decide(snapshot(w), ledger: ledger, at: sweepNow)
            #expect(d.deliver.isEmpty, "said it again after \(step)s of jitter")
            #expect(d.schedule.isEmpty, "scheduled a second reset after \(step)s of jitter")
            #expect(d.cancel.isEmpty, "cancelled the reset it had scheduled after \(step)s of jitter")
            ledger = d.ledger
        }
        // And the ledger did not collect an entry per second either: one line said, one reset booked.
        #expect(ledger.delivered.count == 1)
        #expect(ledger.scheduled.count == 1)
    }

    /// The tolerance is a band, not a licence: a reset that moves by more than it is a real reset, and the
    /// next period speaks. This is `QuotaTrend`'s own measurement — the four real resets in September moved
    /// the time by 1.7 to 6.8 days.
    @Test func aRealResetIsStillANewPeriod() throws {
        let low = QuotaNotifier.decide(snapshot(codexWeekly(used: 84, resetIn: 3 * 3600, fetchedAgo: 30)),
                                       ledger: QuotaNoticeLedger(), at: sweepNow)
        let scheduled = try #require(low.schedule.first?.id)
        let moved = QuotaNotifier.decide(snapshot(codexWeekly(used: 84, resetIn: 7 * 86_400, fetchedAgo: 30)),
                                         ledger: low.ledger, at: sweepNow)
        #expect(moved.deliver.count == 1)
        #expect(moved.schedule.count == 1)
        #expect(moved.cancel == [scheduled])      // the notice booked for the old time is taken back
    }

    /// Exactly at the tolerance is still the same period; a second past it is not.
    @Test func theBandIsTheOneQuotaTrendMeasured() {
        #expect(QuotaNotifier.resetTolerance == QuotaTrend.resetTolerance)
        let base = codexWeekly(used: 84, resetIn: 3 * 3600, fetchedAgo: 30)
        let low = QuotaNotifier.decide(snapshot(base), ledger: QuotaNoticeLedger(), at: sweepNow)
        let edge = codexWeekly(used: 84, resetIn: 3 * 3600 + QuotaNotifier.resetTolerance, fetchedAgo: 30)
        #expect(QuotaNotifier.decide(snapshot(edge), ledger: low.ledger, at: sweepNow).deliver.isEmpty)
        let beyond = codexWeekly(used: 84, resetIn: 3 * 3600 + QuotaNotifier.resetTolerance + 1, fetchedAgo: 30)
        #expect(QuotaNotifier.decide(snapshot(beyond), ledger: low.ledger, at: sweepNow).deliver.count == 1)
    }

    /// A window the vendor publishes no reset for is one period for as long as it has none, which is what the
    /// `none` tail of the id has always meant — and a reset appearing later is a period of its own.
    @Test func aWindowWithNoResetIsOnePeriod() {
        var w = codexWeekly(used: 90, resetIn: 0, fetchedAgo: 30)
        w.resetsAt = nil
        let first = QuotaNotifier.decide(snapshot(w), ledger: QuotaNoticeLedger(), at: sweepNow)
        #expect(first.deliver.count == 1)
        #expect(first.schedule.isEmpty)           // nothing to wait for
        #expect(QuotaNotifier.decide(snapshot(w), ledger: first.ledger, at: sweepNow).deliver.isEmpty)
        let dated = QuotaNotifier.decide(snapshot(codexWeekly(used: 90, resetIn: 3 * 3600, fetchedAgo: 30)),
                                         ledger: first.ledger, at: sweepNow)
        #expect(dated.deliver.count == 1)
    }
}

// MARK: - Which model a session "is" was decided by a dictionary's iteration order

/// `models` is a `[String: Int]` tally and it was ranked with `sorted { $0.value > $1.value }` — a comparator
/// that calls two equally-used models equal and leaves them in the order the dictionary handed them over.
/// Swift seeds `Dictionary`'s hashing per process, so that order changes between launches. The first of the
/// list is `SessionRecord.primaryModel`: the model the Gemini CLI reader priced the *whole* session with, and the
/// name the Claude reader's 1M-window test reads. A session that used two models once each — the ordinary
/// shape of one that switched part-way — therefore changed its cost estimate, and its context window, between
/// launches with nothing on disk having moved.
@Suite struct ModelRankingTests {
    @Test func countDecidesFirstAndTheNameBreaksTheTie() {
        #expect(ModelRanking.ranked(["gemini-3-pro": 1, "gemini-3-flash": 1]) == ["gemini-3-flash", "gemini-3-pro"])
        #expect(ModelRanking.ranked(["gemini-3-flash": 1, "gemini-3-pro": 3]) == ["gemini-3-pro", "gemini-3-flash"])
        #expect(ModelRanking.ranked([:]).isEmpty)
        #expect(ModelRanking.ranked(["claude-opus-5[1m]": 4]) == ["claude-opus-5[1m]"])
    }
}

// MARK: - A run's own worktree matched a sibling worktree's run

/// A run handed its own git worktree reports that throwaway directory as its cwd, and the sidecar names it, so
/// the association stays unknown until its parent is resolved. The test was a bare `hasPrefix`, which is not a path
/// test: `/p/.claude/worktrees/wf_1` also prefixes `/p/.claude/worktrees/wf_10`, a different worktree owned by
/// a different run, whose own directory was then thrown away and whose project came out empty.
@Suite struct WorktreeBoundaryTests {
    @Test func aSiblingWorktreeKeepsItsOwnDirectory() throws {
        let dir = TestSandbox.tempDirectory("worktree-boundary")
        let transcript = dir.appending(path: "agent-a1.jsonl")
        let cwd = "/p/.claude/worktrees/wf_10"
        try ("{\"type\":\"assistant\",\"timestamp\":\"2026-09-20T10:00:00.000Z\",\"sessionId\":\"s1\",\"cwd\":\"\(cwd)\","
             + "\"requestId\":\"req1\",\"message\":{\"model\":\"claude-opus-5\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5,"
             + "\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}}}")
            .write(to: transcript, atomically: true, encoding: .utf8)
        try "{\"agentType\":\"explore\",\"worktreePath\":\"/p/.claude/worktrees/wf_1\"}"
            .write(to: dir.appending(path: "agent-a1.meta.json"), atomically: true, encoding: .utf8)

        let record = try #require(ClaudeTranscripts.parse(transcript, child: ClaudeTranscripts.ChildContext(parentSessionId: "s1")))
        #expect(record.projectPath == cwd)

        // Its own worktree is retained for file inspection, without inventing a project.
        try "{\"agentType\":\"explore\",\"worktreePath\":\"\(cwd)\"}"
            .write(to: dir.appending(path: "agent-a1.meta.json"), atomically: true, encoding: .utf8)
        let inItsOwn = try #require(ClaudeTranscripts.parse(transcript, child: ClaudeTranscripts.ChildContext(parentSessionId: "s1")))
        #expect(inItsOwn.projectPath == cwd)
        #expect(inItsOwn.associatedProjectPath == nil)
        #expect(inItsOwn.effectiveProjectAssociation.managedWorkingDirectory)
    }
}

// MARK: - Two Overview sentences that contradicted their own numbers

@Suite struct OverviewVerdictClaimTests {
    /// The startup headline called the context "mostly Claude Code's own" on an absolute threshold — under
    /// 10K of your own — without looking at the share it was about to print beside it. The two figures are
    /// separate medians over the same projects, one measured and one forecast, so the forecast can stand
    /// above the measurement it is quoted against; `ContextForecast.unattributedStartup` records that case
    /// and the Doctor's heavy-startup detail already prints it.
    @Test func theStartupHeadlineDoesNotCallYourMajorityTheVendorsOwn() {
        let mostlyYours = OverviewVerdict.tokensHeadline(startupMedian: 12_000, startupSplit: (vendor: 3_000, yours: 9_000),
                                                         contextWindow: 200_000, totals: ComparableTotals(), commonDays: 30)
        #expect(!mostlyYours.contains("mostly Claude Code's own"), "\(mostlyYours)")
        #expect(mostlyYours.contains("9.0K") && mostlyYours.contains("12.0K"), "\(mostlyYours)")

        // The ordinary shape still keeps the measured and estimated numbers distinct.
        let mostlyTheirs = OverviewVerdict.tokensHeadline(startupMedian: 38_000, startupSplit: (vendor: 33_000, yours: 4_000),
                                                          contextWindow: 200_000, totals: ComparableTotals(), commonDays: 30)
        #expect(mostlyTheirs.lowercased().contains("measured") && mostlyTheirs.contains("estimated"), "\(mostlyTheirs)")

        // And a setup big enough to name leads with itself, whatever the share.
        let heavy = OverviewVerdict.tokensHeadline(startupMedian: 45_000, startupSplit: (vendor: 23_000, yours: 22_000),
                                                   contextWindow: 200_000, totals: ComparableTotals(), commonDays: 30)
        #expect(heavy.hasPrefix("Estimated named setup"), "\(heavy)")
    }

    /// A percentage Herdway cannot use is not a percentage of zero. `usedPercentWhole` clamps whatever it is
    /// handed, so a window whose cached reading is unusable came out of the verdict strip as "is 0% spent"
    /// under a headline reading "— left" — a full window, stated as measured. The menu bar has said "no
    /// reading" for this state since round 10.
    @Test func anUnreadablePercentagePrintsNoNumber() throws {
        let window = QuotaWindow(agent: .claude, label: "7-day", usedPercent: -1,
                                 resetsAt: sweepNow.addingTimeInterval(3 * 3600), windowSeconds: 604_800,
                                 fetchedAt: sweepNow.addingTimeInterval(-60), plan: nil,
                                 source: "~/.claude.json", note: nil, key: "weekly_all")
        let verdict = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil, contextWindow: 200_000,
                                            totals: ComparableTotals(), commonDays: 30,
                                            quota: QuotaSnapshot(windows: [window], readAt: sweepNow),
                                            spender: nil, now: sweepNow)
        let sentence = try #require(verdict.sentence(.quota))
        #expect(!sentence.text.contains("0% spent"), "\(sentence.text)")
        #expect(!sentence.headline.contains("— left"), "\(sentence.headline)")
        #expect(sentence.headline.contains("no reading"), "\(sentence.headline)")
        // The same reading, in the same words, wherever it is shown.
        #expect(QuotaReading(window: window, now: sweepNow).menuCompactTitle == "no reading")
    }
}
