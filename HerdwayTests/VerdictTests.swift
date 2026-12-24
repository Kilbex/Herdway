import Testing
import Foundation
@testable import Herdway

/// T21 of `docs/PRIORITIES-4.md`: the answer on the first screen.
///
/// The fixtures are the shape of the real input, measured on this Mac on 2026-09-08 by a script that shares no
/// code with Herdway (`~/.claude.json` → per-project `lastAPIDuration`, `lastToolDuration`, `lastDuration` and
/// the `hook_duration_ms` family). Two rules are asserted throughout, and they are the reason the strip exists
/// at all rather than a health score:
///
/// * a share is stated only where its denominator was recorded, and the projects without one are counted in
///   the sentence rather than dropped from it;
/// * a missing input removes a clause or a whole sentence — it never becomes a hedge, a zero or an "unknown".

// MARK: - Fixtures

private func breakdown(_ path: String, api: Double, tool: Double, wall: Double = 0,
                       hookMs: Double = 0, hookCount: Int = 0,
                       mcpColdStartMs: Double = 0, mcpMeasured: Int = 0,
                       apiKeyPresent: Bool = true) -> LatencyBreakdown {
    LatencyBreakdown(projectPath: path, sessionId: "s", when: nil,
                     apiMs: api, apiWithoutRetriesMs: api, toolMs: tool, wallMs: wall,
                     hookMs: hookMs, hookCount: hookCount,
                     mcpColdStartMs: mcpColdStartMs, mcpServersMeasured: mcpMeasured, mcpServersUnmeasured: 0,
                     apiDurationRecorded: apiKeyPresent)
}

/// 58 anonymized project timing fixtures as
/// `(apiMs, toolMs, wallMs, hookMs, hookCount)`, rounded to the millisecond and stripped of their paths.
/// 47 recorded API time and 11 did not; six carry hook timings, of which the largest is 10,547 ms over 405 hook
/// events against a session Claude Code recorded as 6,536 ms.
private let measuredEntries: [(Double, Double, Double, Double, Int)] = [
    (36_208_493, 7_991_002, 27_549_695, 0, 0), (28_462_176, 8_223_233, 23_341_475, 0, 0),
    (27_809_055, 3_455_912, 11_823_657, 50, 387), (22_246_622, 4_776_876, 27_986_474, 0, 0),
    (17_079_767, 2_171_221, 7_573_677, 0, 0), (15_387_012, 8_896_886, 13_676_599, 117, 976),
    (10_485_534, 1_939_289, 57_319_549, 0, 0), (9_797_168, 4_466_316, 8_691_782, 0, 0),
    (7_473_893, 2_969_650, 15_274_012, 0, 0), (5_459_800, 1_304_278, 9_200_429, 0, 0),
    (4_850_890, 134_582, 12_682_744, 0, 0), (4_850_738, 231_111, 7_470_659, 0, 0),
    (4_755_345, 1_177_492, 5_242_933, 0, 0), (4_473_662, 3_024_995, 34_865_276, 0, 0),
    (4_103_546, 7_434_652, 35_200_574, 0, 0), (3_956_742, 2_486_176, 33_475_785, 0, 0),
    (3_775_992, 329_679, 37_143_879, 0, 0), (3_733_692, 789_813, 11_546_617, 0, 0),
    (3_566_722, 1_158_295, 29_323_369, 0, 0), (3_285_613, 1_051_019, 4_920_257, 0, 0),
    (3_209_599, 2_534_423, 33_574_791, 0, 0), (3_125_819, 6_902_859, 33_544_049, 0, 0),
    (3_091_569, 16_421_533, 59_051_481, 0, 0), (2_944_181, 597_412, 6_789_664, 0, 0),
    (2_834_155, 494_950, 3_796_786, 0, 0), (2_255_628, 174_244, 3_868_044, 0, 0),
    (2_238_073, 5_899_461, 11_403_001, 0, 0), (2_017_325, 367_104, 109_093_251, 0, 0),
    (1_908_550, 742_043, 5_412_797, 0, 0), (1_900_350, 1_282_413, 9_474_819, 0, 0),
    (1_768_700, 567_095, 9_818_094, 6, 136), (1_750_857, 3_607_989, 10_438_362, 0, 0),
    (1_477_001, 414_684, 4_977_862, 0, 0), (1_462_568, 793_341, 22_884_997, 0, 0),
    (1_340_529, 1_213_151, 7_516_755, 0, 0), (1_324_061, 1_750_884, 3_088_926, 0, 0),
    (1_205_989, 67_332, 34_869_412, 0, 0), (1_058_613, 362_747, 2_499_250, 0, 0),
    (856_283, 111_742, 2_837_288, 0, 0), (801_766, 625_131, 1_662_269, 0, 0),
    (791_518, 3_918, 16_004_032, 0, 0), (315_746, 59_219, 1_004_975, 0, 0),
    (212_163, 3_247, 1_897_002, 42, 1), (186_101, 13_879, 265_207, 0, 0),
    (157_448, 39_577, 212_201, 39, 366), (80_935, 2_556, 120_476, 0, 0),
    (37_658, 2_522, 90_162, 0, 0),
    // The eleven whose last session recorded no API time. The second entry has 10.5 s of hooks.
    (0, 0, 17_941, 0, 0), (0, 0, 6_536, 10_547, 405), (0, 0, 20_615_141, 0, 0), (0, 0, 11_848, 0, 0),
    (0, 0, 9_948, 0, 0), (0, 0, 18_632, 0, 0), (0, 0, 7_139, 0, 0), (0, 0, 9_232, 0, 0),
    (0, 0, 15_126, 0, 0), (0, 0, 6_604, 0, 0), (0, 0, 25_595, 0, 0),
]

private var thisMac: [LatencyBreakdown] {
    measuredEntries.enumerated().map { i, e in
        breakdown(String(format: "/w/p%02d", i), api: e.0, tool: e.1, wall: e.2, hookMs: e.3, hookCount: e.4)
    }
}

private func totals(total: Int, cacheRead: Int) -> ComparableTotals {
    var t = ComparableTotals()
    t.usage = TokenUsage(input: total - cacheRead, output: 0, cacheRead: cacheRead)
    return t
}

private func window(_ agent: AgentKind, _ label: String, percent: Double, active: Bool = false,
                    resetsIn: TimeInterval? = 5 * 86_400, scope: String? = nil) -> QuotaWindow {
    QuotaWindow(agent: agent, label: label, usedPercent: percent,
                resetsAt: resetsIn.map { Date().addingTimeInterval($0) }, windowSeconds: 7 * 86_400,
                fetchedAt: Date().addingTimeInterval(-600), plan: nil, source: "~/.claude.json",
                note: nil, key: label, isActive: active, scopeLabel: scope)
}

private func build(latency: [LatencyBreakdown] = [], startup: Int? = nil, split: (vendor: Int, yours: Int)? = nil,
                   contextWindow: Int = 1_000_000, totals: ComparableTotals = ComparableTotals(),
                   commonDays: Int = 30, quota: QuotaSnapshot = QuotaSnapshot(),
                   spender: OverviewVerdict.QuotaSpender? = nil, now: Date = Date()) -> OverviewVerdict {
    OverviewVerdict.build(latency: latency, startupMedian: startup, startupSplit: split,
                          contextWindow: contextWindow, totals: totals, commonDays: commonDays,
                          quota: quota, spender: spender, now: now)
}

// MARK: - The time sentence

@Suite(.sandboxedWrites)
struct VerdictTimeTests {

    /// The headline of T21, on the data that produced it. The independent script reads
    /// median 0.799127 over 47 projects, range 0.1584–0.9951, 11 without API time, and a largest setup figure
    /// of 10,547 ms; the sentence must say exactly that and nothing more.
    @Test func thisMacsLastSessionsReadAsMeasured() throws {
        let v = build(latency: thisMac)
        let a = v.time
        #expect(a.withAPITime == 47)
        #expect(a.withoutAPITime == 11)
        #expect(a.projects == 58)
        let median = try #require(a.medianAPIShare)
        #expect(abs(median - 0.799127) < 0.000_01)
        #expect(abs((a.lowestAPIShare ?? 0) - 0.158_45) < 0.001)
        #expect(abs((a.highestAPIShare ?? 0) - 0.995_05) < 0.001)
        #expect(a.atOrAbove60 == 36)
        // Six projects carry hook timings and none carries a benched server in this fixture.
        #expect(a.setupProjects == 6)
        #expect(a.setupHookProjects == 6)
        #expect(a.setupBenchProjects == 0)
        #expect(a.setupWorstMs == 10_547)
        #expect(a.setupWorstExceedsWallClock)          // 10,547 ms of hooks in a 6,536 ms session
        #expect(a.toolWorstMs == 16_421_533)           // 4.6 h of the user's own commands

        let s = try #require(v.sentence(.time))
        #expect(s.text == "In the last Claude Code session of 47 projects recorded API requests took a median 80% of API + tool time; "
                + "tool execution accounts for the rest; recorded hooks reached at most 10.5 s "
                + "where it was measured (6 projects); 11 recorded no API time.")
        #expect(s.destination == .section(.projects))
        // The working carries the spread the median hides, and the caveat on the bound.
        // 99.51 % is the highest share here, and `Format.percent` would round it to the one number the strip
        // is never allowed to print.
        #expect(s.working.contains("Range 16% to over 99%"))
        #expect(!s.working.contains("100%"))
        #expect(s.working.contains("36 of 47 at or above 60%"))
        #expect(s.working.contains("more than the length Claude Code recorded"))
        #expect(s.working.contains("4.6 h"))
    }

    /// The acceptance case: a machine whose Claude Code recorded no API time anywhere states that, and states
    /// no share of anything.
    @Test func withNoAPITimeAnywhereThereIsNoShare() throws {
        let none = (0..<4).map { breakdown("/w/p\($0)", api: 0, tool: 0, wall: 12_000, hookMs: 40, hookCount: 12) }
        let v = build(latency: none)
        let s = try #require(v.sentence(.time))
        #expect(s.text.hasPrefix("API time not recorded in any project's last Claude Code session"))
        #expect(s.text.contains("4 projects recorded one without it"))
        #expect(s.text.contains("no share to take"))
        #expect(!s.text.contains("%"))
        #expect(v.time.medianAPIShare == nil)
        // What *was* measured is still stated: the hook figure needs no API time to mean something.
        #expect(s.text.contains("recorded hooks reached at most 40 ms"))
    }

    /// `lastAPIDuration: 0` and a missing key are different facts, and neither may become a share. Both land in
    /// the same count, because in both cases the model's own time is not in the record.
    @Test func aZeroAPIDurationIsNotAZeroShare() {
        let v = build(latency: [breakdown("/w/a", api: 0, tool: 5_000, wall: 9_000),                       // wrote 0
                                breakdown("/w/b", api: 0, tool: 5_000, wall: 9_000, apiKeyPresent: false), // wrote nothing
                                breakdown("/w/c", api: 8_000, tool: 2_000, wall: 12_000)])
        #expect(v.time.withAPITime == 1)
        #expect(v.time.withoutAPITime == 2)
        #expect(v.time.medianAPIShare == 0.8)
    }

    /// The rule T21 states as what it will not claim: hours of tool time are the user's own commands, and are
    /// never reported as setup overhead or judged.
    @Test func hoursOfToolTimeAreNeverCalledSetupOverhead() throws {
        let v = build(latency: [breakdown("/w/CleanSift", api: 3_091_569, tool: 16_421_533, wall: 59_051_481)])
        let s = try #require(v.sentence(.time))
        #expect(v.time.setupProjects == 0)
        #expect(!s.text.contains("setup overhead"))      // nothing measured it: the clause is absent, not zero
        #expect(s.working.contains("Longest tool execution: CleanSift at 4.6 h"))
        #expect(s.working.contains("does not judge"))
    }

    /// A project with no hooks still has a measured setup figure when Herdway benched a server it loads, and the
    /// tooltip says which of the two counts each project is in.
    @Test func aBenchedColdStartCountsAsMeasuredSetup() throws {
        let v = build(latency: [breakdown("/w/a", api: 8_000, tool: 2_000, mcpColdStartMs: 420, mcpMeasured: 3),
                                breakdown("/w/b", api: 8_000, tool: 2_000, hookMs: 90, hookCount: 30),
                                breakdown("/w/c", api: 8_000, tool: 2_000)])
        #expect(v.time.setupProjects == 1)
        #expect(v.time.setupHookProjects == 1)
        #expect(v.time.setupBenchProjects == 1)
        #expect(v.time.setupWorstMs == 90)
        #expect(v.time.benchWorstMs == 420)
        let s = try #require(v.sentence(.time))
        #expect(s.text.contains("at most 90 ms where it was measured (1 project)"))
        #expect(s.text.contains("Separately, Herdway benched MCP initialization at up to 420 ms"))
        #expect(s.working.contains("Claude Code timed hooks in 1"))
        #expect(s.working.contains("The other 1 project measured neither"))
    }

    /// A machine with no project timings at all produces no time sentence — not an empty one.
    @Test func nothingMeasuredProducesNoSentence() {
        #expect(build(latency: []).sentence(.time) == nil)
    }

    /// The median is the median, not the upper middle sample: two projects at 20 % and 80 % are 50 %, and the
    /// sentence must not report the larger of the two as typical.
    @Test func anEvenCountTakesBothMiddleSamples() {
        let v = build(latency: [breakdown("/w/a", api: 2_000, tool: 8_000), breakdown("/w/b", api: 8_000, tool: 2_000)])
        #expect(v.time.medianAPIShare == 0.5)
    }

    /// One project is its own share. "A median 94%" over a single number read, to a person with one project, as
    /// if Herdway had averaged something; two or more still say "a median".
    @Test func oneProjectIsNotCalledAMedian() throws {
        let one = try #require(build(latency: [breakdown("/w/a", api: 9_400, tool: 600)]).sentence(.time))
        #expect(one.text.hasPrefix("In the last Claude Code session of 1 project recorded API requests took 94% of API + tool time"))
        #expect(!one.text.contains("median"))
        let two = try #require(build(latency: [breakdown("/w/a", api: 9_400, tool: 600),
                                                breakdown("/w/b", api: 5_000, tool: 5_000)]).sentence(.time))
        #expect(two.text.contains("of 2 projects recorded API requests took a median 72%"))
    }

    /// 99.7 % rounds to "100 %", which is the exact sentence that used to mean "the model's time was never
    /// counted". `LatencyBreakdown.shareText` is the one place that rule lives, and the strip uses it.
    @Test func aShareIsNeverStatedAsAWholeHundred() throws {
        let v = build(latency: [breakdown("/w/a", api: 99_700, tool: 300)])
        let s = try #require(v.sentence(.time))
        #expect(s.text.contains("took over 99% of API + tool time"))
        #expect(!s.text.contains("100%"))
    }

    /// The breakdowns arrive from a dictionary keyed by path. Ties among them must not be broken by hash order,
    /// or the sentence changes between launches with no change in the data.
    @Test func theSentenceDoesNotDependOnInputOrder() {
        let rows = thisMac
        let a = build(latency: rows).sentence(.time)?.text
        let b = build(latency: rows.shuffled()).sentence(.time)?.text
        let c = build(latency: rows.reversed()).sentence(.time)?.text
        #expect(a == b)
        #expect(a == c)
    }

    /// The strip is rebuilt at the end of every scan, on the main actor. On this Mac's shape it must cost
    /// nothing a person could see: T21's acceptance is 50 ms, and this is the whole build minus the quota
    /// spender, which the model computes from the session index.
    @Test func buildingTheStripIsCheap() {
        let rows = thisMac
        let t = totals(total: 15_950_000_000, cacheRead: 15_742_650_000)
        let q = QuotaSnapshot(windows: [window(.claude, "7-day · Fable", percent: 32, active: true)], readAt: Date())
        let started = Date()
        for _ in 0..<20 {
            _ = build(latency: rows, startup: 38_400, split: (34_000, 4_200), totals: t, quota: q,
                      spender: .init(project: "atlas-web", share: 0.27))
        }
        let each = Date().timeIntervalSince(started) / 20
        #expect(each < 0.05, "one build took \(Format.duration(each))")
    }

    @Test func emptyAndTrailingSlashProjectPathsUsePurePathNames() {
        let empty = build(latency: [breakdown("", api: 1_000, tool: 5_000, wall: 6_000, hookMs: 250, hookCount: 2)])
        #expect(empty.time.setupWorstProject == "")
        #expect(empty.time.toolWorstProject == "")

        let trailing = build(latency: [breakdown("/w/CleanSift/", api: 1_000, tool: 5_000, wall: 6_000, hookMs: 250, hookCount: 2)])
        #expect(trailing.time.setupWorstProject == "CleanSift")
        #expect(trailing.time.toolWorstProject == "CleanSift")
    }
}

// MARK: - The tokens sentence

@Suite(.sandboxedWrites)
struct VerdictTokensTests {

    /// Startup and cache reads, in the window the two tiles below the strip are taken over.
    @Test func startupAndCacheReadsReadAsMeasured() throws {
        let v = build(startup: 38_400, split: (34_000, 4_200),
                      totals: totals(total: 15_950_000_000, cacheRead: 15_742_650_000), commonDays: 30)
        let s = try #require(v.sentence(.tokens))
        #expect(s.text == "Before your first prompt Claude Code loads a median 38.4K of its 1.00M window; "
                + "estimated named setup components are ≈4.2K; of the 15.95B tokens your agents spent in the last 30 days, 98.7% were cache reads "
                + "— context the sessions had already sent.")
        #expect(s.destination == .section(.sessions))
        // The two numbers are not shares of one total, and the tooltip has to say so: startup is charged once
        // per session and a cache read on every turn.
        #expect(s.working.contains("startup is charged once per session, a cache read on every turn"))
    }

    /// Each half stands alone. No forecast yet: the cache clause is still stated, and nothing is invented for
    /// the missing one.
    @Test func aMissingHalfRemovesItsClauseOnly() throws {
        let cacheOnly = try #require(build(totals: totals(total: 2_000_000, cacheRead: 1_000_000)).sentence(.tokens))
        // Capitalised because it leads, not because it was written twice.
        #expect(cacheOnly.text == "Of the 2.00M tokens your agents spent in the last 30 days, 50.0% were cache reads "
                + "— context the sessions had already sent.")
        #expect(!cacheOnly.text.contains("first prompt"))

        let startupOnly = try #require(build(startup: 20_000).sentence(.tokens))
        #expect(startupOnly.text.contains("a median 20.0K of its 1.00M window"))
        #expect(!startupOnly.text.contains("cache reads"))
        // No split measured: the "typically … yours" clause is absent rather than guessed at.
        #expect(!startupOnly.text.contains("yours"))
    }

    /// Nothing indexed and nothing forecast: no sentence at all.
    @Test func noTokensAndNoForecastProducesNoSentence() {
        #expect(build().sentence(.tokens) == nil)
        #expect(build(startup: nil, totals: totals(total: 0, cacheRead: 0)).sentence(.tokens) == nil)
    }
}

// MARK: - The quota sentence

@Suite(.sandboxedWrites)
struct VerdictQuotaTests {

    /// The window the vendor marks active leads, even when another cached window is higher — it is the one
    /// that cuts you off first. Same order as the card below and the menu-bar title, from the one comparator
    /// in `QuotaSnapshot.precedes`.
    @Test func theActiveWindowLeadsEvenWhenItIsNotTheHighest() throws {
        let q = QuotaSnapshot(windows: [window(.claude, "7-day", percent: 61),
                                        window(.claude, "7-day · Fable", percent: 32, active: true),
                                        window(.codex, "Weekly", percent: 3)], readAt: Date())
        let v = build(quota: q, spender: .init(project: "atlas-web", share: 0.27))
        let s = try #require(v.sentence(.quota))
        #expect(s.text.hasPrefix("Claude's 7-day · Fable window, the one Claude Code marks active, is 32% spent"))
        // "the largest share", not "most of it": 27 % is the largest single share of the window and nothing
        // like most of it, and the strip may not carry an adjective the number beside it contradicts.
        #expect(s.text.contains("the largest share went to a session in atlas-web (27% of the window's tokens)"))
        #expect(!s.text.contains("most of it went to"))
        #expect(s.destination == .card(id: OverviewVerdict.quotaCardAnchor, label: "Quota windows"))
        #expect(s.working.contains("3 windows are cached"))
        #expect(s.working.contains("proxy"))               // tokens rank the sessions; they do not weigh the limit
        #expect(q.lead(at: Date())?.window.label == "7-day · Fable")
        #expect(q.orderedWindows(at: Date()).first?.label == "7-day · Fable")
    }

    /// No cached window: the sentence is absent and the other two are untouched. T21's acceptance, verbatim.
    @Test func withNoQuotaCacheTheSentenceIsAbsentAndNothingElseMoves() throws {
        let t = totals(total: 15_950_000_000, cacheRead: 15_742_650_000)
        let withQuota = build(latency: thisMac, startup: 38_400, split: (34_000, 4_200), totals: t,
                              quota: QuotaSnapshot(windows: [window(.claude, "7-day", percent: 32, active: true)]),
                              spender: .init(project: "atlas-web", share: 0.27))
        let without = build(latency: thisMac, startup: 38_400, split: (34_000, 4_200), totals: t)
        #expect(withQuota.sentences.count == 3)
        #expect(without.sentences.count == 2)
        #expect(without.sentence(.quota) == nil)
        #expect(without.sentence(.time) == withQuota.sentence(.time))
        #expect(without.sentence(.tokens) == withQuota.sentence(.tokens))
    }

    /// A window with no attributable sessions still says what the vendor cached; it just names no spender.
    @Test func aWindowWithNoIndexedSessionsNamesNoSpender() throws {
        let v = build(quota: QuotaSnapshot(windows: [window(.codex, "Weekly", percent: 3)]))
        let s = try #require(v.sentence(.quota))
        #expect(s.text.hasPrefix("Codex's Weekly window is 3% spent and resets"))
        #expect(!s.text.contains("most of it went to"))
        #expect(!s.working.contains("proxy"))
    }

    /// A model-scoped window counts only part of what runs against the account, and the tooltip says so rather
    /// than letting the percentage stand for the whole.
    @Test func aScopedWindowSaysWhatItCounts() throws {
        let v = build(quota: QuotaSnapshot(windows: [window(.claude, "7-day · Fable", percent: 32, active: true, scope: "Fable")]))
        let s = try #require(v.sentence(.quota))
        #expect(s.working.contains("scoped to Fable"))
    }
}

// MARK: - The strip as a whole

@Suite(.sandboxedWrites)
struct VerdictStripTests {

    /// Three sentences at most, one per topic, in a fixed order, each with somewhere to check it.
    @Test func theStripIsThreeSentencesEachWithItsWorking() {
        let v = build(latency: thisMac, startup: 38_400, split: (34_000, 4_200),
                      totals: totals(total: 15_950_000_000, cacheRead: 15_742_650_000),
                      quota: QuotaSnapshot(windows: [window(.claude, "7-day · Fable", percent: 32, active: true)]),
                      spender: .init(project: "atlas-web", share: 0.27))
        #expect(v.sentences.map(\.topic) == [.time, .tokens, .quota])
        #expect(v.sentences.allSatisfy { !$0.text.isEmpty && !$0.working.isEmpty })
        #expect(v.sentences.allSatisfy { $0.text.hasSuffix(".") })
        // No sentence hedges, and none reports a share as a whole hundred.
        for s in v.sentences {
            #expect(!s.text.lowercased().contains("unknown"))
            #expect(!s.text.contains("100%") && !s.text.contains("100 %"))
            #expect(!s.text.contains("n/a"))
        }
    }

    /// A machine with nothing measured shows no strip at all rather than a card of empty statements.
    @Test func anEmptyMachineProducesNoStrip() {
        let v = build()
        #expect(v.isEmpty)
        #expect(v.sentences.isEmpty)
    }
}
