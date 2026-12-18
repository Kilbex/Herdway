import Testing
import SwiftUI
@testable import Herdway

private let quotaNow = Date(timeIntervalSince1970: 1_788_850_000)

private func quotaFixture(_ agent: AgentKind = .claude, label: String = "7-day", used: Double = 36,
                          reset: TimeInterval? = 7200, active: Bool = false, family: String? = nil,
                          spendControl: Bool = false, fetchedAgo: TimeInterval = 240) -> QuotaWindow {
    var w = QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: reset.map { quotaNow.addingTimeInterval($0) },
                        windowSeconds: label == "5-hour" ? 18000 : 604800, fetchedAt: quotaNow.addingTimeInterval(-fetchedAgo),
                        plan: nil, source: "~/fixture/quota-cache", note: nil,
                        key: label + (family ?? ""), isActive: active, limitName: family)
    if spendControl { w.spendControlReached = true }
    return w
}

/// The four snapshots on which the two old comparators — `summaries(at:)` per agent and the clock-free
/// `ordered` — named different windows. Each is a shape the readers can actually produce: Claude's windows
/// are mapped out of `limits[]` without an expiry filter, an agent later in `AgentKind.allCases` can hold the
/// active window, `agent.rawValue` and `allCases` disagree about copilot and cursor, and a percentage read
/// from a file can be NaN.
private let divergingSnapshots: [(name: String, snapshot: QuotaSnapshot)] = [
    ("expired-active vs current",
     QuotaSnapshot(windows: [quotaFixture(label: "7-day · Fable", used: 32, reset: -60, active: true),
                             quotaFixture(label: "5-hour", used: 12)], readAt: quotaNow)),
    ("active window on the second agent",
     QuotaSnapshot(windows: [quotaFixture(label: "7-day", used: 20),
                             quotaFixture(.codex, label: "Weekly", used: 95, active: true)], readAt: quotaNow)),
    ("agent order, neither active",
     QuotaSnapshot(windows: [quotaFixture(.cursor, label: "Weekly", used: 10),
                             quotaFixture(.copilot, label: "Monthly", used: 90)], readAt: quotaNow)),
    ("an unreadable percentage",
     QuotaSnapshot(windows: [quotaFixture(label: "7-day", used: .nan),
                             quotaFixture(label: "5-hour", used: 40)], readAt: quotaNow)),
]

struct QuotaPresentationTests {
    @Test(arguments: ["0", "-1", "253402300800", "1e300", "true", #""invalid""#])
    func invalidCodexResetKeepsUsageWithoutSchedulingAReminder(_ encodedReset: String) throws {
        func merge(reset: Any) -> (windows: [QuotaWindow], expired: [String]) {
            let limits: [String: Any] = ["primary": ["used_percent": 86, "window_minutes": 300, "resets_at": reset]]
            return QuotaReader.mergeCodex([.init(rateLimits: limits, at: quotaNow, source: "fixture")], now: quotaNow)
        }
        let reset = try JSONSerialization.jsonObject(with: Data(encodedReset.utf8), options: .fragmentsAllowed)
        let merged = merge(reset: reset)
        let window = try #require(merged.windows.first)
        #expect(merged.expired.isEmpty)
        #expect(window.resetsAt == nil && window.windowStart == nil)
        let reading = QuotaReading(window: window, now: quotaNow)
        #expect(reading.remaining == 14 && reading.resetLabel == "Reset time unavailable")
        #expect(QuotaSample(window) == nil)
        let snapshot = QuotaSnapshot(windows: [window])
        let decision = QuotaNotifier.decide(snapshot, ledger: .init(), at: quotaNow)
        #expect(decision.deliver.map(\.kind) == [.low])
        #expect(decision.schedule.isEmpty)

        let valid = QuotaSnapshot(windows: merge(reset: quotaNow.addingTimeInterval(7200).timeIntervalSince1970).windows)
        let scheduled = QuotaNotifier.decide(valid, ledger: .init(), at: quotaNow)
        #expect(scheduled.schedule.count == 1)
        let after = QuotaNotifier.decide(snapshot, ledger: scheduled.ledger, at: quotaNow)
        #expect(after.cancel.isEmpty && after.ledger.scheduled == scheduled.ledger.scheduled)
    }

    @Test func claudeDistinguishesAMissingResetFromAnUnreadableOne() {
        for raw in [NSNull(), "unreadable"] as [Any] {
            let legacy = ["utilization": 86, "resets_at": raw] as [String: Any]
            let modern = ["kind": "session", "percent": 86, "resets_at": raw] as [String: Any]
            for payload in [["five_hour": legacy, "seven_day_opus": legacy], ["limits": [modern]]] as [[String: Any]] {
                let windows = QuotaReader.parseClaude(["fetchedAtMs": quotaNow.timeIntervalSince1970 * 1000,
                                                       "utilization": payload], source: "fixture")
                #expect(!windows.isEmpty)
                for window in windows {
                    #expect((window.hasInvalidResetTimestamp == true) == (raw is String))
                    #expect((QuotaSample(window) != nil) == (raw is NSNull))
                }
            }
        }
    }

    @Test(arguments: ["0", "-30", "5256000", "1e308"])
    func invalidCodexWindowLengthsKeepAttributionUnknownAndWindowsDistinct(_ minutes: String) throws {
        let payload = Data("""
        {"primary":{"used_percent":10,"window_minutes":\(minutes),"resets_at":1788857200},
         "secondary":{"used_percent":20,"window_minutes":\(minutes),"resets_at":1788857200}}
        """.utf8)
        let limits = try #require(JSONC.parse(payload) as? [String: Any])
        let windows = QuotaReader.parseCodexRateLimits(limits, fetchedAt: quotaNow, source: "fixture")
        #expect(windows.map(\.label) == ["Primary", "Secondary"])
        #expect(Set(windows.map(\.id)).count == 2, "Unknown lengths must not collapse two distinct quota windows")
        for window in windows {
            #expect(window.windowStart == nil)
            #expect(!QuotaBurn.build(sessions: [], in: window).windowStartKnown,
                    "An invalid duration cannot establish the attribution period")
        }
        // A finite JSON number can overflow when converted from minutes to seconds.
        _ = try JSONEncoder().encode(QuotaSnapshot(windows: windows))
    }

    @Test func freshnessAgesFromTheSourceClockAndRecoversWithANewReading() {
        let w = quotaFixture(fetchedAgo: 1800)
        let atBoundary = QuotaReading(window: w, now: quotaNow)
        let later = QuotaReading(window: w, now: quotaNow.addingTimeInterval(1))
        #expect(atBoundary.isFresh)
        #expect(!later.isFresh)
        #expect(atBoundary.verdictKey != later.verdictKey)
        let rescanned = QuotaSnapshot(windows: [w], readAt: quotaNow.addingTimeInterval(1))
        #expect(rescanned.lead(at: quotaNow.addingTimeInterval(1))?.isFresh == false)
        let renewed = QuotaReading(window: quotaFixture(fetchedAgo: 0), now: quotaNow.addingTimeInterval(1))
        #expect(renewed.isFresh)
        #expect(renewed.remainingCaption == "remaining capacity")
    }

    @Test func historicalQuotaStaysVisibleWithoutLookingLikeALiveBalance() {
        let w = quotaFixture(used: 95, fetchedAgo: 3600)
        let reading = QuotaReading(window: w, now: quotaNow)
        #expect(reading.percentLabel == "5%")
        #expect(reading.remainingCaption == "left at last reading")
        #expect(reading.remainingLabel == "5% left at last reading")
        #expect(reading.alert == "Last reported: Limit needs attention")
        #expect(reading.tint == .secondary)
        let snapshot = QuotaSnapshot(windows: [w], readAt: quotaNow)
        let compact = MenuQuota.build(snapshot, at: quotaNow, style: .compact)
        #expect(compact.title == "5% cached")
        #expect(compact.remaining == nil)
        #expect(compact.severity == .info)
        #expect(MenuQuota.build(snapshot, at: quotaNow).title.contains("left at last reading"))
        #expect(OverviewVerdict.quotaHeadline(reading).contains("left at last reading"))
        #expect(!OverviewVerdict.quotaHeadline(reading).contains("is nearly used up"))
    }

    @Test func missingOrFutureCacheTimesCannotLookFresh() {
        for date in [nil, quotaNow.addingTimeInterval(61), Date(timeIntervalSince1970: .infinity)] as [Date?] {
            var w = quotaFixture()
            w.fetchedAt = date
            let reading = QuotaReading(window: w, now: quotaNow)
            #expect(!reading.isFresh)
            #expect(reading.menuCompactTitle == "64% cached")
            #expect(reading.remainingCaption == "left at last reading")
        }
        #expect(QuotaReading(window: quotaFixture(fetchedAgo: -61), now: quotaNow).cacheLabel == "Cache time is in the future")
        #expect(QuotaReading(window: quotaFixture(fetchedAgo: -60), now: quotaNow).isFresh)
    }

    @Test func expiredOrUnreadableQuotasStillTakePrecedenceOverTheirAge() {
        let expired = QuotaReading(window: quotaFixture(reset: -1, fetchedAgo: 3600), now: quotaNow)
        #expect(expired.menuCompactTitle == "expired")
        #expect(expired.remainingCaption == "Awaiting update")
        let invalid = QuotaReading(window: quotaFixture(used: .nan, fetchedAgo: 3600), now: quotaNow)
        #expect(invalid.menuCompactTitle == "no reading")
        #expect(invalid.remainingCaption == "Awaiting update")
    }

    @Test func anOldActiveWindowCannotHideAFreshLimitOnAnotherAgent() {
        let old = quotaFixture(used: 99, active: true, fetchedAgo: 3600)
        let recent = quotaFixture(.codex, used: 85)
        for windows in [[old, recent], [recent, old]] {
            let snapshot = QuotaSnapshot(windows: windows, readAt: quotaNow)
            #expect(snapshot.lead(at: quotaNow)?.id == recent.id)
            #expect(snapshot.summaries(at: quotaNow).first?.agent == .codex)
            #expect(snapshot.orderedWindows(at: quotaNow).first?.id == recent.id)
            #expect(MenuQuota.build(snapshot, at: quotaNow, style: .compact).title == "15% · 2h")
        }
    }

    @Test func unrepresentableQuotaTimesHaveExplicitLabels() {
        for seconds in [1e300, -1e300, Double.infinity, -.infinity, .nan] {
            var window = quotaFixture()
            window.resetsAt = Date(timeIntervalSince1970: seconds)
            window.fetchedAt = Date(timeIntervalSince1970: seconds)
            let reading = QuotaReading(window: window, now: quotaNow)
            #expect(reading.resetLabel == "Reset time unavailable")
            #expect(reading.cacheLabel == "Cache time unavailable")
        }
    }

    @Test func remainingIsNotUsageAndSmallBalancesAreNotRoundedToZero() {
        #expect(QuotaReading(window: quotaFixture(used: 36), now: quotaNow).percentLabel == "64%")
        #expect(QuotaReading(window: quotaFixture(used: 99.8), now: quotaNow).percentLabel == "<1%")
        #expect(QuotaReading(window: quotaFixture(used: 100), now: quotaNow).percentLabel == "0%")
        #expect(QuotaReading(window: quotaFixture(used: 114), now: quotaNow).remaining == 0)
    }

    @Test func expiredReadingNeverBecomesAvailableQuota() {
        for seconds in [-1.0, 0.0] {
            let reading = QuotaReading(window: quotaFixture(used: 0, reset: seconds, active: true), now: quotaNow)
            #expect(reading.hasReset)
            #expect(reading.remaining == nil)
            #expect(reading.percentLabel == "—")
            #expect(reading.remainingLabel == "Awaiting update")
            #expect(reading.alert == nil)
            #expect(!reading.menuLabel.contains("100"))
        }
        let window = quotaFixture(used: 50, reset: 30)
        #expect(QuotaReading(window: window, now: quotaNow).remaining == 50)
        #expect(QuotaReading(window: window, now: quotaNow.addingTimeInterval(31)).remaining == nil)
    }

    @Test func invalidPercentagesAndUnknownDatesRemainExplicit() {
        for used in [Double.nan, .infinity, -.infinity, -1] {
            #expect(QuotaReading(window: quotaFixture(used: used), now: quotaNow).remaining == nil)
        }
        var window = quotaFixture(reset: nil)
        window.fetchedAt = nil
        let reading = QuotaReading(window: window, now: quotaNow)
        #expect(reading.remaining == 64)
        #expect(reading.resetLabel == "Reset time not recorded")
        #expect(reading.cacheLabel == "Cache time not recorded")
    }

    @Test func currentActiveLimitLeadsAndFamiliesStaySeparate() throws {
        let active = quotaFixture(used: 36, active: true)
        let highest = quotaFixture(label: "5-hour", used: 90)
        let spark = quotaFixture(.codex, label: "Weekly", used: 0, family: "Spark")
        let general = quotaFixture(.codex, label: "Weekly", used: 72, family: "General")
        let snapshot = QuotaSnapshot(windows: [spark, highest, active, general])
        let summaries = snapshot.summaries(at: quotaNow)
        #expect(summaries.count == 2)
        #expect(summaries[0].primary?.id == active.id)
        #expect(summaries[1].primary?.id == general.id)
        #expect(Set(summaries.flatMap(\.readings).map(\.id)).count == 4)
        #expect(summaries[1].readings.map(\.scopeDetail) == ["General", "Spark"])
        #expect(snapshot.windows.count == 4)
    }

    @Test func expiredActiveWindowCannotMaskCurrentLimits() {
        let expired = quotaFixture(used: 99, reset: -10, active: true)
        let current = quotaFixture(label: "5-hour", used: 12)
        let summary = QuotaSnapshot(windows: [expired, current]).summaries(at: quotaNow).first
        #expect(summary?.primary?.id == current.id)
        #expect(summary?.readings.last?.hasReset == true)
    }

    @Test func aRescanDoesNotClaimTheQuotaCacheWasRefreshed() throws {
        let snapshot = QuotaSnapshot(windows: [quotaFixture()], readAt: quotaNow)
        let reading = try #require(snapshot.summaries(at: quotaNow).first?.primary)
        #expect(reading.cacheLabel == "Cached 4m ago")
        #expect(reading.resetLabel == "Resets in 2h")
        #expect(reading.help.contains("Source: ~/fixture/quota-cache"))
    }

    @Test func spendControlIsVisibleEvenWithPositiveQuota() {
        var window = quotaFixture(used: 12)
        window.spendControlReached = true
        let reading = QuotaReading(window: window, now: quotaNow)
        #expect(reading.remaining == 88)
        #expect(reading.alert == "Spend control reached")
        #expect(!reading.menuLabel.contains("88% left"))
    }

    /// The header's one-line status led with "88% left" for that same reading (review, 2026-10-18).
    @Test func theHeaderNamesSpendControlRatherThanWhatIsLeft() throws {
        var window = quotaFixture(used: 12)
        window.spendControlReached = true
        let headline = try #require(QuotaRunway.headline([QuotaReading(window: window, now: quotaNow)]))
        #expect(!headline.contains("88% left"), "the header read: \(headline)")
        #expect(headline.hasSuffix(": spend control reached"))
        // Without it the same window is named by what is left, as before.
        window.spendControlReached = nil
        window.usedPercent = 97
        #expect(QuotaRunway.headline([QuotaReading(window: window, now: quotaNow)])?.hasSuffix(": 3% left") == true)
    }
}

/// T24. One ranking rule for every surface that shows a quota window, and a status-bar title that carries
/// which window it is, what is left of it, when it resets and when the agent cached it.
@Suite(.sandboxedWrites)
struct MenuBarQuotaTitleTests {

    /// The defect this task found: two comparators. `summaries(at:)` sorted per agent and the Overview's
    /// `ordered` sorted globally with no clock, no finiteness guard and no tie-break, so the menu bar and the
    /// card could name different windows. Every surface now derives from `precedes`.
    @Test func everySurfaceLeadsWithTheSameWindow() throws {
        for (name, snapshot) in divergingSnapshots {
            let lead = try #require(snapshot.lead(at: quotaNow), "\(name)")
            #expect(snapshot.orderedWindows(at: quotaNow).first?.id == lead.id, "\(name): grid")
            #expect(snapshot.summaries(at: quotaNow).first?.primary?.id == lead.id, "\(name): dropdown")
            #expect(MenuQuota.build(snapshot, at: quotaNow).leadID == lead.id, "\(name): menu bar")
            #expect(snapshot.readings(at: quotaNow).count == snapshot.windows.count, "\(name): none dropped")
        }
    }

    /// The ordering has a clock. An active window whose own reset has passed is not the window that will cut
    /// you off first; it is a reading waiting to be replaced, and it goes last.
    @Test func anExpiredActiveWindowNeverLeadsAndOneSecondEarlierItDoes() throws {
        let snapshot = divergingSnapshots[0].snapshot
        let lead = try #require(snapshot.lead(at: quotaNow))
        #expect(lead.window.label == "5-hour")
        #expect(snapshot.orderedWindows(at: quotaNow).last?.label == "7-day · Fable")
        // One second before the reset the same snapshot leads with the active window.
        let before = quotaNow.addingTimeInterval(-61)
        #expect(snapshot.lead(at: before)?.window.label == "7-day · Fable")
    }

    /// A NaN percentage is a number some agent wrote into a file. It sorts last rather than sorting
    /// unpredictably, whichever order the windows arrive in.
    @Test func anUnreadablePercentageSortsLastWhicheverOrderItArrivesIn() {
        let a = quotaFixture(label: "7-day", used: .nan)
        let b = quotaFixture(label: "5-hour", used: 40)
        for windows in [[a, b], [b, a]] {
            let snapshot = QuotaSnapshot(windows: windows, readAt: quotaNow)
            #expect(snapshot.lead(at: quotaNow)?.window.label == "5-hour")
            #expect(snapshot.orderedWindows(at: quotaNow).last?.label == "7-day")
        }
    }

    /// The title T24 asks for: the window, what is left, the reset and the cache clock.
    @Test func theTitleCarriesTheWindowTheResetAndTheCacheTime() {
        let fetched = quotaNow.addingTimeInterval(-240)
        let snapshot = QuotaSnapshot(windows: [quotaFixture(label: "7-day · Fable", used: 32, reset: 5 * 86_400, active: true)],
                                     readAt: quotaNow)
        let menu = MenuQuota.build(snapshot, at: quotaNow)
        #expect(menu.title.hasPrefix("Claude 7-day Fable"))       // the vendor's inner separator is collapsed
        #expect(menu.title.contains("68% left"))
        #expect(menu.title.contains("resets in 5d"))
        // Compared against the formatter's own output, never a literal clock: the test must pass in any locale.
        #expect(menu.title.contains("cached \(Format.clock(fetched))"))
        #expect(!menu.isEmpty)
    }

    /// The second acceptance clause, verbatim: an expired window shows as expired, not as a number.
    @Test func anExpiredWindowReadsAsExpiredNotAsANumber() {
        let snapshot = QuotaSnapshot(windows: [quotaFixture(used: 99, reset: -10, active: true)], readAt: quotaNow)
        let menu = MenuQuota.build(snapshot, at: quotaNow)
        #expect(menu.title.contains("expired"))
        #expect(menu.title.contains("awaiting update"))
        #expect(!menu.title.contains("%"))
        #expect(!menu.title.contains("100"))
        #expect(QuotaReading(window: quotaFixture(used: 99, reset: -10), now: quotaNow).menuLabel.contains("expired"))
    }

    /// Spend control and a missing reset each say what they are. Neither hedges, and neither borrows the
    /// other's wording.
    @Test func spendControlAndAMissingResetHaveTheirOwnTitles() {
        let paused = QuotaSnapshot(windows: [quotaFixture(used: 12, spendControl: true)], readAt: quotaNow)
        let t1 = MenuQuota.build(paused, at: quotaNow).title
        #expect(t1.contains("spend control reached"))
        #expect(!t1.contains("88% left"))

        let noReset = QuotaSnapshot(windows: [quotaFixture(used: 36, reset: nil)], readAt: quotaNow)
        let t2 = MenuQuota.build(noReset, at: quotaNow).title
        #expect(t2.contains("64% left"))
        #expect(!t2.contains("resets in"))
        #expect(!t2.contains("—"))
        #expect(!t2.lowercased().contains("unknown"))
    }

    /// The menu bar is shared with every other app's status item. A vendor limit family long enough to eat it
    /// loses clauses in a stated order, and never the percentage.
    @Test func aLongWindowNameCannotEatTheMenuBar() {
        let snapshot = QuotaSnapshot(windows: [
            quotaFixture(.codex, label: "Weekly · GPT-5.3-Codex-Spark-Extended-Preview", used: 40, active: true),
            quotaFixture(.claude, label: "7-day", used: 10),
        ], readAt: quotaNow)
        let menu = MenuQuota.build(snapshot, at: quotaNow)
        #expect(menu.title.count <= 64)
        #expect(menu.title.contains("60% left"))
        #expect(menu.title.contains("…"))                       // the window name is what was shortened
        #expect(!menu.title.contains("Cl "))                    // the second agent's chip was dropped first
    }

    /// A gauge in every state, at the needle position the lead is actually at — an exhausted limit used to
    /// draw the full gauge.
    @Test func theIconIsAlwaysAGaugeAndTracksWhatIsLeft() {
        func symbol(_ used: Double, reset: TimeInterval? = 7200) -> String {
            MenuQuota.build(QuotaSnapshot(windows: [quotaFixture(used: used, reset: reset)], readAt: quotaNow), at: quotaNow).symbol
        }
        #expect(symbol(0) == "gauge.with.dots.needle.100percent")
        #expect(symbol(32) == "gauge.with.dots.needle.67percent")
        #expect(symbol(70) == "gauge.with.dots.needle.33percent")
        #expect(symbol(95) == "gauge.with.dots.needle.0percent")
        #expect(symbol(100) == "gauge.with.dots.needle.0percent")
        #expect(symbol(20, reset: -10).hasPrefix("gauge.with.dots.needle"))
        #expect(MenuQuota().symbol.hasPrefix("gauge.with.dots.needle"))
    }

    /// "Expired" is a measured state — the reset time passed. A percentage the agent wrote unreadably is not,
    /// and saying "expired" for it asserts a reset nobody observed.
    @Test func anUnreadablePercentageIsNotCalledExpired() {
        for used in [Double.nan, .infinity, -1] {
            let snapshot = QuotaSnapshot(windows: [quotaFixture(used: used, reset: 7200)], readAt: quotaNow)
            let title = MenuQuota.build(snapshot, at: quotaNow).title
            #expect(title.contains("no reading"), "\(used)")
            #expect(!title.contains("expired"), "\(used)")
            #expect(QuotaReading(window: quotaFixture(used: used, reset: 7200), now: quotaNow)
                        .menuLabel.contains("no reading"))
        }
        // A reset that has passed still reads "expired".
        let expired = QuotaSnapshot(windows: [quotaFixture(used: 20, reset: -10)], readAt: quotaNow)
        #expect(MenuQuota.build(expired, at: quotaNow).title.contains("expired"))
    }

    /// An empty snapshot is empty, and the label falls back to the bare gauge rather than to a stale title.
    @Test func anEmptySnapshotProducesNoTitle() {
        let menu = MenuQuota.build(QuotaSnapshot(), at: quotaNow)
        #expect(menu.isEmpty)
        #expect(menu.title.isEmpty)
        #expect(menu.leadID == nil)
        #expect(menu.symbol.hasPrefix("gauge.with.dots.needle"))
    }
}

@Suite(.sandboxedWrites, .serialized)
@MainActor
struct MenuBarExperienceTests {
    @Test func olderPreferencesKeepTheirValuesAndEnableQuotaByDefault() throws {
        // Old settings may explicitly hide the item; that key is now ignored so the dashboard stays available.
        let data = Data(#"{"showMenuBarExtra":false,"showEstimatedCosts":false,"sessionHistoryDays":30}"#.utf8)
        let stored = try JSONDecoder().decode(Preferences.Stored.self, from: data)
        #expect(stored.showMenuBarQuota)
        #expect(!stored.showEstimatedCosts)
        #expect(stored.sessionHistoryDays == 30)
    }

    @Test func closingTheLastWindowKeepsTheMenuBarDashboardRunning() {
        #expect(!HerdwayApplicationDelegate().applicationShouldTerminateAfterLastWindowClosed(NSApp))
    }

    @Test func navigationIntentSurvivesUntilAWindowConsumesIt() {
        let model = AppModel()
        model.navigate(to: .overview, anchor: OverviewVerdict.quotaCardAnchor)
        #expect(model.sectionRequest == .overview)
        #expect(model.overviewAnchorRequest == OverviewVerdict.quotaCardAnchor)
        model.navigate(to: .runtime)
        #expect(model.sectionRequest == .runtime)
        #expect(model.overviewAnchorRequest == nil)
    }

    /// The status item is invalidated only when its text changes, and it cannot go stale: the runtime
    /// sampler advances one clock every 30 s and the title is rebuilt from it.
    @Test func theTitleIsRebuiltOnlyWhenTheReadingChanges() {
        let model = AppModel()
        model.quota.windows = [quotaFixture(label: "7-day · Fable", used: 32, reset: 3600, active: true)]
        model.quotaDisplayDate = quotaNow
        model.refreshMenuQuota()
        let captured = model.menuQuota
        // The compact title since round 10: "68% · 1h". The sentence form still carries "68% left".
        #expect(captured.title.contains("68%"))
        model.refreshMenuQuota()
        #expect(model.menuQuota == captured)          // nothing changed, so nothing was assigned
        model.quotaDisplayDate = quotaNow.addingTimeInterval(3601)
        model.refreshMenuQuota()
        #expect(model.menuQuota != captured)
        #expect(model.menuQuota.title.contains("expired"))
    }

    /// An emptied snapshot clears the menu bar title instead of leaving a stale reading behind.
    @Test func theTitleClearsWhenReadingsDisappear() {
        let model = AppModel()
        model.quotaDisplayDate = quotaNow
        model.quota.windows = [quotaFixture(used: 36)]
        model.refreshMenuQuota()
        #expect(!model.menuQuota.isEmpty)
        model.quota.windows = []
        model.refreshMenuQuota()
        #expect(model.menuQuota.isEmpty)              // an emptied snapshot empties the title
        #expect(model.menuQuota.title.isEmpty)
    }

    /// With one cached window the lead's id never changes, so an id-only gate left the verdict sentence
    /// saying "is 36 % spent and resets in 30m" after the reset had passed.
    @Test func theVerdictIsRebuiltWhenTheLeadResetsEvenThoughItsIdIsUnchanged() {
        let window = quotaFixture(label: "5-hour", used: 36, reset: 1800, active: true)
        let snapshot = QuotaSnapshot(windows: [window], readAt: quotaNow)
        let before = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil,
                                           contextWindow: 200_000, totals: ComparableTotals(), commonDays: 30,
                                           quota: snapshot, spender: nil, now: quotaNow)
        let after = OverviewVerdict.build(latency: [], startupMedian: nil, startupSplit: nil,
                                          contextWindow: 200_000, totals: ComparableTotals(), commonDays: 30,
                                          quota: snapshot, spender: nil, now: quotaNow.addingTimeInterval(1801))
        #expect(before.quotaLeadID == after.quotaLeadID)          // the same window throughout
        #expect(before.quotaLeadKey != after.quotaLeadKey)        // but not the same state, so the gate fires
        #expect(before.sentence(.quota)?.text.contains("36% spent") == true)
        #expect(after.sentence(.quota)?.text.contains("reached its recorded reset time") == true)
        #expect(after.sentence(.quota)?.text.contains("%") == false)
    }

    /// MenuBarExtra must receive its final size before the first layout, regardless of how much data has
    /// landed. The previous content-sized panel could still change height during a scan or quota expiry.
    @Test func thePanelAsksForItsFinalHeightBeforeItsFirstLayout() {
        let model = AppModel()
        model.lastRefresh = quotaNow
        model.quotaDisplayDate = quotaNow
        model.noteLandedForTesting(.quota)
        model.noteLandedForTesting(.inventory)
        func heights() -> (asked: CGFloat, settled: CGFloat) {
            let host = NSHostingView(rootView: MenuBarDashboard(now: quotaNow, openSection: { _ in }, openQuota: {}, rescan: {},
                                                                showingCacheInfo: .constant(false)).environmentObject(model))
            let asked = host.fittingSize.height
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 392, height: 612), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
            return (asked, host.fittingSize.height)
        }
        // Allow for pixel alignment, but never for a content-driven resize.
        let empty = heights()
        #expect(abs(empty.asked - empty.settled) <= 1, "asked \(empty.asked), settled \(empty.settled)")
        #expect(empty.settled == 600)
        // Longer content scrolls without changing the window's requested size.
        model.quota.windows = [quotaFixture(active: true), quotaFixture(label: "5-hour", used: 12),
            quotaFixture(.codex, label: "Weekly", used: 83, family: "General"),
            quotaFixture(.codex, label: "5-hour", used: 0, family: "Spark")]
        let full = heights()
        #expect(abs(full.asked - full.settled) <= 1, "asked \(full.asked), settled \(full.settled)")
        #expect(full.settled == empty.settled)
        #expect(full.settled <= 640)
    }

    /// Keep the same host alive as a scan lands and the view is detached/reattached. Testing a fresh
    /// host for each snapshot misses changes to the size of an already presented MenuBarExtra window.
    @Test(arguments: [ColorScheme.light, .dark])
    func liveUpdatesDoNotResizeThePanel(scheme: ColorScheme) async {
        let model = AppModel()
        model.quotaDisplayDate = quotaNow
        let host = NSHostingView(rootView: MenuBarDashboard(now: quotaNow, openSection: { _ in }, openQuota: {}, rescan: {},
                                                            showingCacheInfo: .constant(false)).environmentObject(model)
            .preferredColorScheme(scheme))
        let initialSize = host.fittingSize
        let window = NSPanel(contentRect: NSRect(origin: .zero, size: initialSize), styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        for pass in 0..<6 {
            let loaded = pass.isMultiple(of: 2)
            model.isRefreshing = !loaded
            model.refreshStatus = loaded ? "" : "Scanning agent folders…"
            model.quota.windows = loaded
                ? [quotaFixture(reset: pass == 4 ? -1 : 7200, active: true, fetchedAgo: pass == 2 ? 3600 : 240),
                   quotaFixture(label: "5-hour", used: 12),
                   quotaFixture(.codex, label: "Weekly", used: 83, family: "General"),
                   quotaFixture(.codex, label: "5-hour", used: 0, family: "Spark")]
                : []
            model.runtime.liveSessions = loaded ? (0..<3).map {
                LiveSession(agent: .claude, sessionId: "fixture-\($0)", name: "A running session", cwd: "/fixture",
                            status: "busy", contextTokens: 40_000, contextWindow: 100_000, isProcessAlive: true)
            } : []
            model.lastError = loaded ? String(repeating: "An agent folder could not be read. ", count: 12) : nil
            // Let Observation deliver the update to this existing view, rather than replacing its root.
            try? await Task.sleep(for: .milliseconds(20))
            host.layoutSubtreeIfNeeded()
            window.updateConstraintsIfNeeded()
            let size = host.fittingSize
            #expect(abs(size.width - initialSize.width) <= 1)
            #expect(abs(size.height - initialSize.height) <= 1,
                    "Live update changed the panel from \(initialSize) to \(size)")
            #expect(size.width.isFinite && size.height.isFinite && size.height > 350 && size.height <= 640)
            window.orderOut(nil)
            window.setContentSize(size)
            window.contentView = nil
            window.contentView = host
        }
    }

    /// Hover and press feedback must not move or filter the label. Compare actual rendered pixels, not
    /// just fittingSize: offset/scale/brightness can corrupt the presentation without changing layout size.
    @Test(arguments: [ColorScheme.light, .dark])
    func pointerFeedbackKeepsTheLabelPixelsStationary(scheme: ColorScheme) throws {
        var restingPixels: Set<Int>?
        var restingBackground: NSColor?
        // Compare with the renderer's own unstyled color. HDR/display color conversion can map sRGB red
        // to a device color with a nonzero green component; hard-coded RGB thresholds misidentify it.
        let marker = Color(red: 1, green: 0, blue: 0)
        let referenceRenderer = ImageRenderer(content: Rectangle().fill(marker).frame(width: 1, height: 1)
            .environment(\.colorScheme, scheme))
        let referenceBitmap = NSBitmapImageRep(cgImage: try #require(referenceRenderer.cgImage))
        let referenceColor = try #require(referenceBitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        let states: [(hovered: Bool, pressed: Bool)] = [(false, false), (true, false), (true, true), (false, false)]
        for state in states {
            let renderer = ImageRenderer(content:
                Rectangle().fill(marker)
                    .frame(width: 40, height: 20).padding(24)
                    .modifier(MenuBarCardChrome(tint: .accentColor, radius: 12,
                                                hovered: state.hovered, pressed: state.pressed))
                    .background(HerdwayTheme.canvas)
                    .environment(\.colorScheme, scheme))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            #expect(bitmap.pixelsWide == 176 && bitmap.pixelsHigh == 136)
            var labelPixels = Set<Int>()
            var translucentPixels = 0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    let color = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                    if color.alphaComponent < 1 { translucentPixels += 1 }
                    if abs(color.redComponent - referenceColor.redComponent) < 0.002,
                       abs(color.greenComponent - referenceColor.greenComponent) < 0.002,
                       abs(color.blueComponent - referenceColor.blueComponent) < 0.002 {
                        labelPixels.insert(y * bitmap.pixelsWide + x)
                    }
                }
            }
            #expect(translucentPixels == 0, "Every pixel must have an opaque background")
            #expect(labelPixels.count == 80 * 40, "The label must remain fully drawn, including while pressed")
            let background = try #require(bitmap.colorAt(x: 28, y: 28)?.usingColorSpace(.deviceRGB))
            if let restingPixels {
                #expect(labelPixels == restingPixels, "Pointer feedback moved or filtered the label")
                if state.hovered || state.pressed {
                    #expect(background != restingBackground, "Stationary feedback must still show which card is active")
                } else {
                    #expect(background == restingBackground, "Leaving the card must restore its resting appearance")
                }
            } else {
                restingPixels = labelPixels
                restingBackground = background
            }
        }
    }

    @Test func panelRendersWithinItsBoundsInLightDarkAndEmptyStates() throws {
        let model = AppModel()
        model.lastRefresh = quotaNow
        model.quotaDisplayDate = quotaNow
        model.noteLandedForTesting(.quota)
        model.noteLandedForTesting(.inventory)
        model.quota.windows = [quotaFixture(active: true), quotaFixture(label: "5-hour", used: 12),
            quotaFixture(.codex, label: "Weekly", used: 83, family: "General"),
            quotaFixture(.codex, label: "5-hour", used: 0, family: "Spark")]
        for scheme in [ColorScheme.light, .dark] {
            try render(model, scheme: scheme, name: "menu-quota-\(scheme)")
        }
        model.quota.windows = [quotaFixture(used: 100, reset: -1, active: true)]
        try render(model, scheme: .light, name: "menu-quota-expired")
        model.quota.windows = [quotaFixture(used: 36, fetchedAgo: 3600)]
        for scheme in [ColorScheme.light, .dark] {
            try render(model, scheme: scheme, name: "menu-quota-cached-\(scheme)")
        }
        model.quota.windows = []
        try render(model, scheme: .light, name: "menu-quota-empty")
        for agent in [AgentKind.claude, .codex, .cursor, .antigravity] {
            model.inventory.agents = [AgentStatus(kind: agent, homeExists: true, cliPath: nil, version: nil,
                                                  homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)]
            try render(model, scheme: .light, name: "menu-quota-empty-\(agent.rawValue)")
        }
        model.inventory.agents = [.init(kind: .antigravity, homeExists: false, cliPath: "/fixture/agy", version: "1.5.19",
                                        homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)]
        try render(model, scheme: .light, name: "menu-quota-antigravity-unchecked")
        model.quotaDisplayDate = AntigravityQuotaTests.now
        model.quota.windows = try AntigravityQuota.windows(in: Data(AntigravityQuotaTests.report.utf8), checkedAt: model.quotaDisplayDate)
        var codex = quotaFixture(.codex, label: "Weekly", used: 12)
        codex.fetchedAt = model.quotaDisplayDate.addingTimeInterval(-240)
        codex.resetsAt = model.quotaDisplayDate.addingTimeInterval(7200)
        model.quota.windows.append(codex)
        try render(model, scheme: .light, name: "menu-quota-antigravity-checked")
        try render(model, scheme: .dark, name: "menu-quota-antigravity-checked-dark")
    }

    private func render(_ model: AppModel, scheme: ColorScheme, name: String) throws {
        let root = MenuBarDashboard(now: model.quotaDisplayDate, openSection: { _ in }, openQuota: {}, rescan: {}, showingCacheInfo: .constant(false))
            .environmentObject(model).preferredColorScheme(scheme)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 392, height: 612), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        #expect(host.fittingSize.width == 392)
        #expect(host.fittingSize.height <= 640)
        #expect(host.fittingSize.height > 350)
        #expect(host.fittingSize.height == 600)
        window.setContentSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
        }
    }
}
