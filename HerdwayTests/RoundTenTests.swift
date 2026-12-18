import Testing
import Foundation
import AppKit
import SwiftUI
@testable import Herdway

// Round 10: the majority's first minute. A menu-bar title that fits beside a notch, a notice that arrives when a
// window runs low and when it comes back, a first line on the Overview that can be read without decoding the
// sentence under it, and a login item that keeps the first two alive. Every threshold asserted here is one the
// cards already draw; none is invented for the round.

private let now = Date(timeIntervalSince1970: 1_790_000_000)

private func window(_ agent: AgentKind = .claude, label: String = "7-day", used: Double, resetIn: TimeInterval? = 22 * 3600 + 360,
                    fetchedAgo: TimeInterval = 240, active: Bool = false, vendorSeverity: String? = nil,
                    spendControl: Bool = false, key: String? = nil) -> QuotaWindow {
    var w = QuotaWindow(agent: agent, label: label, usedPercent: used, resetsAt: resetIn.map { now.addingTimeInterval($0) },
                        windowSeconds: label == "5-hour" ? 18_000 : 604_800, fetchedAt: now.addingTimeInterval(-fetchedAgo),
                        plan: nil, source: "~/fixture/quota-cache", note: nil, key: key ?? label, isActive: active,
                        vendorSeverity: vendorSeverity)
    if spendControl { w.spendControlReached = true }
    return w
}

private func snapshot(_ windows: QuotaWindow...) -> QuotaSnapshot { QuotaSnapshot(windows: windows, readAt: now) }

// MARK: - T48 · A notice when a window runs low, and when it comes back

@Suite struct QuotaNoticeDecisionTests {

    @Test func crossingTheRunningLowLineIsSaidOnceAndNotAgain() throws {
        var ledger = QuotaNoticeLedger()
        let quiet = QuotaNotifier.decide(snapshot(window(used: 40)), ledger: ledger, at: now)
        #expect(quiet.deliver.isEmpty && quiet.schedule.isEmpty)
        ledger = quiet.ledger

        let low = QuotaNotifier.decide(snapshot(window(used: 85)), ledger: ledger, at: now)
        let notice = try #require(low.deliver.first)
        #expect(low.deliver.count == 1)
        #expect(notice.kind == .low)
        #expect(notice.title == "Claude 7-day window is running low")
        #expect(notice.body.contains("15% left"))
        #expect(notice.body.contains("Resets in 22h 6m"))
        #expect(notice.body.contains("As Claude Code reported at \(Format.clock(now.addingTimeInterval(-240)))"))
        #expect(!notice.body.lowercased().contains("will"))
        #expect(notice.deliverAt == nil)
        ledger = low.ledger

        // The same level in the same period, on the next reading and the one after: nothing.
        for used in [85.0, 88, 93] {
            let again = QuotaNotifier.decide(snapshot(window(used: used, fetchedAgo: 60)), ledger: ledger, at: now)
            #expect(again.deliver.isEmpty, "\(used)")
            ledger = again.ledger
        }
    }

    /// From 40 straight to 97 is one piece of news, not two: the "nearly used up" notice, with "running low"
    /// marked as said so the next reading does not say it late.
    @Test func jumpingPastBothLinesIsOneNotice() {
        let d = QuotaNotifier.decide(snapshot(window(used: 97)), ledger: QuotaNoticeLedger(), at: now)
        #expect(d.deliver.count == 1)
        #expect(d.deliver.first?.kind == .exhausted)
        #expect(d.deliver.first?.title == "Claude 7-day window is nearly used up")
        #expect(d.deliver.first?.body.contains("3% left") == true)
        let next = QuotaNotifier.decide(snapshot(window(used: 98)), ledger: d.ledger, at: now)
        #expect(next.deliver.isEmpty)
    }

    @Test func aLimitReachedAndSpendControlSayWhatTheyAre() {
        let reached = QuotaNotifier.decide(snapshot(window(label: "5-hour", used: 100)), ledger: QuotaNoticeLedger(), at: now)
        #expect(reached.deliver.first?.title == "Claude 5-hour window limit reached")
        #expect(reached.deliver.first?.body.hasPrefix("Resets in") == true)
        let paused = QuotaNotifier.decide(snapshot(window(.codex, label: "Weekly", used: 12, spendControl: true)), ledger: QuotaNoticeLedger(), at: now)
        #expect(paused.deliver.first?.title == "Codex Weekly window: spend control reached")
    }

    /// The vendor's own word wins where it says anything, as it does on the cards.
    @Test func theVendorsOwnWarningCountsAsRunningLow() {
        let d = QuotaNotifier.decide(snapshot(window(used: 55, vendorSeverity: "warning")), ledger: QuotaNoticeLedger(), at: now)
        #expect(d.deliver.first?.kind == .low)
    }

    /// A reading two hours old is the agent's cache, not news: nothing is said, and nothing is marked, so the
    /// first fresh reading at that level is the one that speaks.
    @Test func aStaleReadingSaysNothingAndIsNotMarked() {
        let stale = QuotaNotifier.decide(snapshot(window(used: 85, fetchedAgo: 2 * 3600)), ledger: QuotaNoticeLedger(), at: now)
        #expect(stale.deliver.isEmpty)
        #expect(stale.ledger.delivered.isEmpty)
        let fresh = QuotaNotifier.decide(snapshot(window(used: 86, fetchedAgo: 30)), ledger: stale.ledger, at: now)
        #expect(fresh.deliver.count == 1)
    }

    @Test func anExpiredReadingSaysNothing() {
        let d = QuotaNotifier.decide(snapshot(window(used: 99, resetIn: -60)), ledger: QuotaNoticeLedger(), at: now)
        #expect(d.isEmpty)
    }

    /// A new period — the vendor moved the reset — is new news.
    @Test func aNewPeriodSpeaksAgain() {
        let first = QuotaNotifier.decide(snapshot(window(used: 85)), ledger: QuotaNoticeLedger(), at: now)
        #expect(first.deliver.count == 1)
        let later = now.addingTimeInterval(23 * 3600)
        var fresh = window(used: 85, resetIn: 7 * 86_400)
        fresh.fetchedAt = later.addingTimeInterval(-100)
        let next = QuotaNotifier.decide(QuotaSnapshot(windows: [fresh], readAt: later), ledger: first.ledger, at: later)
        #expect(next.deliver.count == 1)
    }

    /// The reset that matters is the one after a window ran low; a window at 40 % coming back is not news.
    @Test func theResetIsScheduledOnlyForAWindowThatRanLow() throws {
        let quiet = QuotaNotifier.decide(snapshot(window(used: 40)), ledger: QuotaNoticeLedger(), at: now)
        #expect(quiet.schedule.isEmpty)

        let low = QuotaNotifier.decide(snapshot(window(used: 85)), ledger: QuotaNoticeLedger(), at: now)
        let reset = try #require(low.schedule.first)
        #expect(low.schedule.count == 1)
        #expect(reset.kind == .reset)
        #expect(reset.deliverAt == now.addingTimeInterval(22 * 3600 + 360))
        #expect(reset.title == "Claude 7-day window: reset time reached")
        #expect(reset.body.contains("85% spent"))
        #expect(reset.body.contains("reset time Claude Code published has come"))
        #expect(low.ledger.scheduled.count == 1)

        // Same reading again: already scheduled, nothing new.
        let again = QuotaNotifier.decide(snapshot(window(used: 87, fetchedAgo: 60)), ledger: low.ledger, at: now)
        #expect(again.schedule.isEmpty && again.cancel.isEmpty)
    }

    /// The vendor moved the reset: the old notice is cancelled and the new time scheduled.
    @Test func aMovedResetIsCancelledAndRescheduled() throws {
        let first = QuotaNotifier.decide(snapshot(window(used: 85)), ledger: QuotaNoticeLedger(), at: now)
        let oldID = try #require(first.schedule.first?.id)
        let moved = QuotaNotifier.decide(snapshot(window(used: 85, resetIn: 30 * 3600, fetchedAgo: 60)), ledger: first.ledger, at: now)
        #expect(moved.cancel == [oldID])
        #expect(moved.schedule.count == 1)
        #expect(moved.schedule.first?.id != oldID)
        #expect(moved.ledger.scheduled.count == 1)
    }

    /// A reset whose time has passed fired on its own; it leaves the ledger without a cancel.
    @Test func aPassedResetLeavesTheLedgerQuietly() {
        let first = QuotaNotifier.decide(snapshot(window(used: 85)), ledger: QuotaNoticeLedger(), at: now)
        let after = now.addingTimeInterval(23 * 3600)
        let next = QuotaNotifier.decide(QuotaSnapshot(windows: [], readAt: after), ledger: first.ledger, at: after)
        #expect(next.cancel.isEmpty)
        #expect(next.ledger.scheduled.isEmpty)
    }

    @Test func theLedgerForgetsPeriodsOlderThanAWeek() {
        var ledger = QuotaNoticeLedger()
        ledger.delivered["low|old"] = now.addingTimeInterval(-10 * 86_400)
        ledger.delivered["low|recent"] = now.addingTimeInterval(-2 * 86_400)
        let d = QuotaNotifier.decide(QuotaSnapshot(), ledger: ledger, at: now)
        #expect(d.ledger.delivered.keys.sorted() == ["low|recent"])
    }

    /// A Codex window's key carries the vendor's own separators; the window id is recovered whole.
    @Test func theWindowIDSurvivesAVendorKeyWithSeparators() {
        let w = window(.codex, label: "Weekly", used: 85, key: "codex|10080|pro")
        let id = QuotaNotifier.noticeID(.reset, w)
        #expect(QuotaNotifier.windowID(of: id) == w.id)
        #expect(w.id == "codex|codex|10080|pro")
    }

    /// The level is the cards' own: 80 is running low, 95 nearly used up, 79.9 nothing.
    @Test func theLevelsAreTheCardsOwnLines() {
        func level(_ used: Double) -> QuotaNotice.Kind? { QuotaNotifier.level(QuotaReading(window: window(used: used), now: now)) }
        #expect(level(79.9) == nil)
        #expect(level(80) == .low)
        #expect(level(94.9) == .low)
        #expect(level(95) == .exhausted)
        #expect(level(.nan) == nil)
        #expect(QuotaWindow(agent: .claude, label: "x", usedPercent: 80, resetsAt: nil, windowSeconds: nil, fetchedAt: nil, plan: nil, source: "").severity == .medium)
        #expect(QuotaWindow(agent: .claude, label: "x", usedPercent: 95, resetsAt: nil, windowSeconds: nil, fetchedAt: nil, plan: nil, source: "").severity == .high)
    }
}

@Suite(.sandboxedWrites) struct QuotaNoticeStoreTests {
    @Test func unchangedPollsKeepTheLedgerOnDiskAndFailedWritesRetry() async throws {
        let directory = TestSandbox.tempDirectory("notice-writes").appending(path: "cache")
        let file = directory.appending(path: "notices.json")
        let store = QuotaNoticeStore(file: file)
        var ledger = QuotaNoticeLedger()
        ledger.delivered["low|fixture"] = now
        // Place a regular file where the cache directory belongs so the first save fails even though
        // `QuotaNoticeStore.save` creates missing intermediate directories.
        try Data("blocker".utf8).write(to: directory, options: .atomic)
        await store.save(ledger)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        await store.save(ledger)
        let initial = try Data(contentsOf: file)
        let observer = directory.appending(path: "original.json")
        try FileManager.default.linkItem(at: file, to: observer)
        let inode = try FileManager.default.attributesOfItem(atPath: observer.path)[.systemFileNumber] as? NSNumber
        // A relaunched app reads the existing ledger before its first quota poll.
        let relaunched = QuotaNoticeStore(file: file)
        #expect(await relaunched.load() == ledger)
        await relaunched.save(ledger)
        let afterPoll = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
        #expect(afterPoll == inode)
        try Data("truncated".utf8).write(to: file, options: .atomic)
        await relaunched.save(ledger)
        #expect(await relaunched.load() == ledger)
        ledger.delivered.removeAll()
        await relaunched.save(ledger)
        #expect(try Data(contentsOf: file) != initial)
        #expect(await relaunched.load() == ledger)
    }

    @Test func theLedgerRoundTripsThroughDisk() async {
        let file = FS.cachesDirectory.appending(path: "quota-notices-test-\(UUID().uuidString).json")
        let store = QuotaNoticeStore(file: file)
        var ledger = QuotaNoticeLedger()
        ledger.delivered["low|claude|7-day|1"] = now
        ledger.scheduled["reset|claude|7-day|1"] = now.addingTimeInterval(3600)
        await store.save(ledger)
        let back = await store.load()
        #expect(back == ledger)
        #expect(await QuotaNoticeStore(file: file.appending(path: "missing")).load() == QuotaNoticeLedger())
    }
}

/// A delivery that records instead of posting, so the model's gate can be asserted without a notification center.
final class RecordingNoticeDelivery: NoticeDelivery, @unchecked Sendable {
    var status: NoticeAuthorization = .notAsked
    var requests = 0
    var posted: [QuotaNotice] = []
    var cancelled: [String] = []
    var rejectedKinds: Set<QuotaNotice.Kind> = []
    var beforePost: (@Sendable (QuotaNotice) async -> Void)?
    func authorization() async -> NoticeAuthorization { status }
    func requestAuthorization() async -> Bool {
        requests += 1
        if status == .notAsked { status = .allowed }
        return status == .allowed
    }
    func post(_ notice: QuotaNotice) async -> Bool {
        await beforePost?(notice)
        posted.append(notice)
        return !rejectedKinds.contains(notice.kind)
    }
    func cancel(_ ids: [String]) async { cancelled += ids }
}

@MainActor
@Suite(.sandboxedWrites) struct QuotaNoticeModelTests {
    private func isolated(firstLaunchDone: Bool, notify: Bool = true) -> (AppModel, RecordingNoticeDelivery, UserDefaults, String) {
        let suite = TestSandbox.defaultsDomain()
        let defaults = TestDefaults.make(domain: suite)
        let prefs = Preferences(defaults: defaults)
        prefs.firstLaunchDone = firstLaunchDone
        prefs.notifyQuota = notify
        let model = AppModel(preferences: prefs)
        let delivery = RecordingNoticeDelivery()
        model.noticeDelivery = delivery
        model.noticeStore = QuotaNoticeStore(file: FS.cachesDirectory.appending(path: "notices-\(UUID().uuidString).json"))
        model.quotaDisplayDate = now
        return (model, delivery, defaults, suite)
    }

    /// Before the welcome is answered nothing is said and macOS is not asked — but the ledger moves, so answering
    /// it later does not replay the week.
    @Test func nothingIsSaidBeforeTheWelcomeIsAnswered() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: false)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.notifyQuota(snapshot(window(used: 85)))
        #expect(delivery.posted.isEmpty && delivery.requests == 0)
        #expect(!model.noticeLedger.delivered.isEmpty)
    }

    @Test func theSettingOffSaysNothing() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true, notify: false)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.notifyQuota(snapshot(window(used: 85)))
        #expect(delivery.posted.isEmpty && delivery.requests == 0)
        #expect(!model.noticeLedger.delivered.isEmpty)
    }

    /// A refusal leaves the ledger where it was: allowing Herdway later in System Settings takes effect at the
    /// next fresh reading rather than never.
    @Test func aRefusalDoesNotAdvanceTheLedger() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        delivery.status = .denied
        await model.notifyQuota(snapshot(window(used: 85)))
        #expect(delivery.posted.isEmpty)
        #expect(model.noticeLedger.delivered.isEmpty)
        #expect(model.noticeAuthorization == .denied)
        delivery.status = .allowed
        await model.notifyQuota(snapshot(window(used: 86, fetchedAgo: 60)))
        #expect(delivery.posted.map(\.kind) == [.low, .reset])
        #expect(model.noticeAuthorization == .allowed)
    }

    @Test func aHeadlessPollCannotRetryAWarningAfterTheReadingGoesStale() async {
        let (model, delivery, _, _) = isolated(firstLaunchDone: true)
        model.setMainWindowVisible(false)
        var reading = snapshot(window(used: 85))
        delivery.status = .denied
        await model.notifyQuota(reading)
        delivery.status = .allowed
        reading.readAt = now.addingTimeInterval(QuotaNotifier.freshness + 1)
        await model.notifyQuota(reading)
        #expect(delivery.posted.isEmpty)
        #expect(delivery.requests == 1)
    }

    @Test func aFreshLowReadingIsPostedOnceWithItsReset() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.notifyQuota(snapshot(window(used: 85)))
        #expect(delivery.requests == 1)
        #expect(delivery.posted.map(\.kind) == [.low, .reset])
        #expect(delivery.posted.last?.deliverAt == now.addingTimeInterval(22 * 3600 + 360))
        await model.notifyQuota(snapshot(window(used: 88, fetchedAgo: 60)))
        #expect(delivery.posted.count == 2)
        // And the ledger reached disk, so a relaunch would not say it again.
        let saved = await model.noticeStore.load()
        #expect(saved == model.noticeLedger)
    }

    @Test func optingOutCancelsTheResetAlreadyHandedToMacOS() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        await model.notifyQuota(snapshot(window(used: 85)))
        let resetIDs = model.noticeLedger.scheduled.keys.sorted()
        #expect(resetIDs.count == 1)

        model.preferences.notifyQuota = false
        await model.quotaNoticePreferenceChanged()
        #expect(delivery.cancelled == resetIDs)
        #expect(model.noticeLedger.scheduled.isEmpty)
        #expect(await model.noticeStore.load() == model.noticeLedger)

        // Neither an unchanged reading nor a later warning may recreate a pending request while off.
        await model.notifyQuota(snapshot(window(used: 85)))
        await model.notifyQuota(snapshot(window(used: 97)))
        #expect(delivery.posted.count == 2)
        #expect(model.noticeLedger.scheduled.isEmpty)
    }

    @Test func aDisabledRefreshCancelsEvenWhenTheDecisionHasNothingNew() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        let reading = snapshot(window(used: 85))
        await model.notifyQuota(reading)
        let resetIDs = model.noticeLedger.scheduled.keys.sorted()
        #expect(QuotaNotifier.decide(reading, ledger: model.noticeLedger, at: now).isEmpty)

        // Covers a saved opt-out restored at launch, without depending on Settings being open.
        model.preferences.notifyQuota = false
        await model.notifyQuota(reading)
        #expect(delivery.cancelled == resetIDs)
        #expect(model.noticeLedger.scheduled.isEmpty)
    }

    @Test func rejectedWarningsAreRetriedWithoutDuplicatingAnAcceptedReset() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        delivery.rejectedKinds = [.exhausted]
        let reading = snapshot(window(used: 97))
        await model.notifyQuota(reading)
        #expect(model.noticeLedger.delivered.isEmpty)
        #expect(model.noticeLedger.scheduled.count == 1)

        delivery.rejectedKinds = []
        await model.notifyQuota(reading)
        #expect(delivery.posted.map(\.kind) == [.exhausted, .reset, .exhausted])
        #expect(model.noticeLedger.delivered.count == 2) // The accepted jump also covers "low".
        await model.notifyQuota(reading)
        #expect(delivery.posted.count == 3)
    }

    @Test func aRejectedResetIsRetriedWithoutRepeatingItsWarning() async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        delivery.rejectedKinds = [.reset]
        let reading = snapshot(window(used: 85))
        await model.notifyQuota(reading)
        #expect(model.noticeLedger.delivered.count == 1)
        #expect(model.noticeLedger.scheduled.isEmpty)

        delivery.rejectedKinds = []
        await model.notifyQuota(reading)
        #expect(delivery.posted.map(\.kind) == [.low, .reset, .reset])
        #expect(model.noticeLedger.scheduled.count == 1)
        #expect(await model.noticeStore.load() == model.noticeLedger)
    }

    @Test(arguments: [QuotaNotice.Kind.low, .reset])
    func optingOutWhileANoticeIsBeingPostedCancelsTheLateRequest(_ kind: QuotaNotice.Kind) async {
        let (model, delivery, defaults, suite) = isolated(firstLaunchDone: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        delivery.beforePost = { notice in
            guard notice.kind == kind else { return }
            await MainActor.run { model.preferences.notifyQuota = false }
            await model.quotaNoticePreferenceChanged()
        }
        await model.notifyQuota(snapshot(window(used: 85)))
        let late = delivery.posted.first { $0.kind == kind }
        #expect(late != nil)
        #expect(delivery.cancelled == late.map { [$0.id] } ?? [])
        #expect(model.noticeLedger.scheduled.isEmpty)
    }
}

// MARK: - T49 · A menu bar title that fits beside a notch

@Suite(.sandboxedWrites) struct MenuBarCompactTests {
    @Test func theCompactTitleIsTwoFigures() {
        func title(used: Double = 32, resetIn: TimeInterval? = 5 * 86_400 + 3 * 3600) -> String {
            MenuQuota.build(snapshot(window(used: used, resetIn: resetIn)), at: now, style: .compact).title
        }
        #expect(title() == "68% · 5d")
        #expect(title(resetIn: 22 * 3600 + 6 * 60) == "68% · 22h 6m")
        #expect(title(resetIn: 3 * 3600) == "68% · 3h")
        #expect(title(resetIn: 45 * 60) == "68% · 45m")
        #expect(title(resetIn: 20) == "68% · 1m")
        #expect(title(resetIn: nil) == "68%")
        #expect(title(used: 99.5) == "<1% · 5d")
        for used in [0.0, 32, 85, 99.5] { #expect(title(used: used).count <= 12, "\(used)") }
    }

    @Test func compactStatesSayWhatTheyAre() {
        func title(_ w: QuotaWindow) -> String { MenuQuota.build(snapshot(w), at: now, style: .compact).title }
        #expect(title(window(used: 99, resetIn: -10)) == "expired")
        #expect(title(window(used: .nan)) == "no reading")
        #expect(title(window(used: 12, spendControl: true)) == "paused")
        #expect(MenuQuota.build(QuotaSnapshot(), at: now, style: .compact).isEmpty)
    }

    /// The compact title is the default in Settings and the sentence is still there for anyone who wants it,
    /// unchanged from what T24 built.
    @MainActor @Test func theDetailedTitleIsUnchangedAndCompactIsTheDefault() {
        let s = snapshot(window(used: 32, resetIn: 5 * 86_400 + 3 * 3600))
        #expect(MenuQuota.build(s, at: now, style: .detailed).title == MenuQuota.build(s, at: now).title)
        #expect(MenuQuota.build(s, at: now, style: .detailed).title.hasPrefix("Claude 7-day 68% left · resets in 5d 3h"))
        let suite = TestSandbox.defaultsDomain()
        let defaults = TestDefaults.make(domain: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        #expect(prefs.menuBarStyle == .compact)
        prefs.menuBarStyle = .detailed
        #expect(Preferences(defaults: defaults).menuBarStyle == .detailed)
        // A value written by a build that knew another style falls back to the compact one.
        defaults.set(Data(#"{"menuBarStyle":"banner"}"#.utf8), forKey: "herdway.preferences.v1")
        #expect(Preferences(defaults: defaults).menuBarStyle == .compact)
    }

    /// The ring reads the lead window: its arc is the remaining share, its colour the cards' own severity.
    @MainActor @Test func theRingReadsTheLeadWindow() {
        let calm = MenuQuota.build(snapshot(window(used: 32)), at: now, style: .compact)
        #expect(calm.remaining == 68 && calm.severity == .info)
        #expect(MenuBarRing.tint(severity: calm.severity, remaining: calm.remaining) == nil)
        let low = MenuQuota.build(snapshot(window(used: 85)), at: now, style: .compact)
        #expect(low.severity == .medium)
        #expect(MenuBarRing.tint(severity: low.severity, remaining: low.remaining) != nil)
        let expired = MenuQuota.build(snapshot(window(used: 85, resetIn: -10)), at: now, style: .compact)
        #expect(expired.remaining == nil)
        #expect(MenuBarRing.tint(severity: expired.severity, remaining: expired.remaining) == nil)
    }

    @MainActor @Test func theRingImageIsATemplateUntilTheWindowRunsLow() {
        let calm = MenuBarRing.image(remaining: 68, severity: .info)
        #expect(calm.isTemplate)
        #expect(calm.size == NSSize(width: 16, height: 16))
        let low = MenuBarRing.image(remaining: 15, severity: .medium)
        #expect(!low.isTemplate)
        #expect(MenuBarRing.image(remaining: nil, severity: .info).isTemplate)
        // Built once per reading, not per render.
        #expect(MenuBarRing.image(remaining: 68, severity: .info) === calm)
    }

    /// Measured with the menu bar's own font: the compact title takes about a fifth of the width the sentence
    /// took. A 14-inch MacBook Pro leaves each side of the notch about 400 pt for every status item together.
    @MainActor @Test func theCompactTitleTakesAFractionOfTheWidthTheSentenceTook() {
        let s = QuotaSnapshot(windows: [window(used: 32, resetIn: 5 * 86_400 + 3 * 3600, active: true),
                                        window(.codex, label: "Weekly", used: 59, key: "codex|10080|pro")], readAt: now)
        let font = NSFont.menuBarFont(ofSize: 0)
        func width(_ title: String) -> CGFloat { (title as NSString).size(withAttributes: [.font: font]).width }
        let compact = width(MenuQuota.build(s, at: now, style: .compact).title)
        let detailed = width(MenuQuota.build(s, at: now, style: .detailed).title)
        #expect(compact < 80, "compact title is \(compact) pt wide")
        #expect(detailed > 300, "the sentence is \(detailed) pt wide")
        #expect(compact < detailed / 4)
    }
}

// MARK: - T50 · The verdict leads with its conclusion

private func breakdown(_ path: String, api: Double, tool: Double, wall: Double = 0, hookMs: Double = 0, hookCount: Int = 0,
                       apiKeyPresent: Bool = true) -> LatencyBreakdown {
    LatencyBreakdown(projectPath: path, sessionId: "s", when: nil, apiMs: api, apiWithoutRetriesMs: api, toolMs: tool, wallMs: wall,
                     hookMs: hookMs, hookCount: hookCount, mcpColdStartMs: 0, mcpServersMeasured: 0, mcpServersUnmeasured: 0,
                     apiDurationRecorded: apiKeyPresent)
}

private func verdict(latency: [LatencyBreakdown] = [], startup: Int? = nil, split: (vendor: Int, yours: Int)? = nil,
                     contextWindow: Int = 1_000_000, totals: ComparableTotals = ComparableTotals(),
                     quota: QuotaSnapshot = QuotaSnapshot()) -> OverviewVerdict {
    OverviewVerdict.build(latency: latency, startupMedian: startup, startupSplit: split, contextWindow: contextWindow,
                          totals: totals, commonDays: 30, quota: quota, spender: nil, now: now)
}

@Suite struct VerdictHeadlineTests {
    /// The persona with two projects: model time 86 %, hooks 6 ms. The sentence said "a median" of two and "at
    /// most 6 ms"; the headline says that this is fine.
    @Test func aQuietSetupReadsAsGoodNews() throws {
        let v = verdict(latency: [breakdown("/w/app-one", api: 860, tool: 140, hookMs: 6, hookCount: 1), breakdown("/w/app-two", api: 900, tool: 100)])
        let s = try #require(v.sentence(.time))
        #expect(s.headline == "Recorded API requests account for most API + tool time; recorded hooks reached at most 6 ms")
        #expect(s.text.hasPrefix("In the last Claude Code session of 2 projects"))
    }

    @Test func noticeableSetupLeadsTheHeadline() throws {
        let v = verdict(latency: [breakdown("/w/Orbit", api: 0, tool: 0, wall: 6_536, hookMs: 10_547, hookCount: 405, apiKeyPresent: false),
                                  breakdown("/w/other", api: 800, tool: 200)])
        let s = try #require(v.sentence(.time))
        #expect(s.headline == "Recorded hooks reached 10.5 s in Orbit in the last session")
    }

    @Test func smallSetupIsCalledSmallAndToolsCanLead() throws {
        let small = try #require(verdict(latency: [breakdown("/w/p", api: 800, tool: 200, hookMs: 2_400, hookCount: 30)]).sentence(.time))
        #expect(small.headline.hasSuffix("recorded hooks reached at most 2.4 s"))
        let tools = try #require(verdict(latency: [breakdown("/w/p", api: 200, tool: 800)]).sentence(.time))
        #expect(tools.headline == "Recorded tool execution accounts for most API + tool time")
        let nothing = try #require(verdict(latency: [breakdown("/w/p", api: 0, tool: 0, wall: 100, apiKeyPresent: false)]).sentence(.time))
        #expect(nothing.headline == "No API timing recorded in the last sessions")
    }

    @Test func theTokensHeadlineSaysWhatPartOfStartupIsYours() throws {
        let mostlyVendor = try #require(verdict(startup: 38_400, split: (34_200, 4_200)).sentence(.tokens))
        #expect(mostlyVendor.headline == "Measured startup context is 38.4K median; named setup is estimated at ≈4.2K")
        let heavy = try #require(verdict(startup: 60_000, split: (34_200, 22_000)).sentence(.tokens))
        #expect(heavy.headline == "Estimated named setup is ≈22.0K tokens beside a 60.0K measured startup median")
        let noSplit = try #require(verdict(startup: 38_400, contextWindow: 200_000).sentence(.tokens))
        #expect(noSplit.headline == "Measured first-turn context is 38.4K median, 19% of the 200K window")
        var t = ComparableTotals()
        t.usage = TokenUsage(input: 500, output: 0, cacheRead: 9_500)
        let cache = try #require(verdict(totals: t).sentence(.tokens))
        #expect(cache.headline == "95.0% of the tokens your agents spent in the last 30 days were cache reads")
    }

    @Test func theQuotaHeadlineIsTheReadingWithItsLine() throws {
        func headline(_ w: QuotaWindow) throws -> String { try #require(verdict(quota: snapshot(w)).sentence(.quota)).headline }
        #expect(try headline(window(used: 34)).hasPrefix("Claude's 7-day window: 66% left, resets "))
        #expect(try headline(window(used: 85)).hasPrefix("Claude's 7-day window is running low: 15% left, resets "))
        #expect(try headline(window(used: 97)).hasPrefix("Claude's 7-day window is nearly used up: 3% left"))
        #expect(try headline(window(used: 100)).hasPrefix("Claude's 7-day window limit reached"))
        #expect(try headline(window(used: 40, resetIn: -60)) == "Claude's 7-day window: reset time passed — waiting for a newer reading")
        #expect(try headline(window(.codex, label: "Weekly", used: 12, spendControl: true)).hasPrefix("Codex's Weekly window: spend control reached"))
    }

    /// Every sentence carries a headline, and the headline never hedges.
    @Test func everySentenceHasAHeadline() {
        var t = ComparableTotals()
        t.usage = TokenUsage(input: 500, output: 0, cacheRead: 9_500)
        let v = verdict(latency: [breakdown("/w/p", api: 800, tool: 200)], startup: 38_400, split: (34_200, 4_200), totals: t,
                        quota: snapshot(window(used: 34)))
        #expect(v.sentences.count == 3)
        for s in v.sentences {
            #expect(!s.headline.isEmpty)
            #expect(!s.headline.lowercased().contains("unknown") && !s.headline.contains("n/a"))
            #expect(!s.headline.hasSuffix("."))
        }
    }

    /// The thresholds the headline's adjectives rest on are named, and they are the cards' own.
    @Test func theAdjectivesRestOnNamedThresholds() {
        #expect(OverviewVerdict.noticeableSetupMs == 5_000)
        #expect(OverviewVerdict.negligibleSetupMs == 1_000)
        #expect(OverviewVerdict.heavyOwnStartupTokens == 10_000)
    }
}

// MARK: - T51 · Open at login, and the words around it

@Suite struct LoginItemCopyTests {
    @Test func aTemporaryCopyCannotBeALoginItem() {
        #expect(LoginItemCopy.unavailableReason(.diskImage) != nil)
        #expect(LoginItemCopy.unavailableReason(.translocated) != nil)
        #expect(LoginItemCopy.unavailableReason(.applications) == nil)
        #expect(LoginItemCopy.unavailableReason(.elsewhere("/Users/x/Herdway.app")) == nil)
    }

    @Test func everyStateHasASentence() {
        for state in [LoginItem.State.on, .off, .requiresApproval, .unavailable("moved")] {
            #expect(!LoginItemCopy.line(state).isEmpty)
        }
        #expect(LoginItemCopy.line(.requiresApproval).contains("Login Items"))
        #expect(DiagnosticReport.loginItemWord(.requiresApproval) == "awaiting approval")
    }
}

@MainActor
@Suite(.sandboxedWrites) struct RoundTenSurfacesTests {
    /// The report carries the three new settings, so a tester's report says whether notices could have arrived.
    @Test func theReportNamesNoticesAndTheLoginItem() {
        let text = DiagnosticReport.render(AppModel().diagnosticReportInput(crashes: []))
        #expect(text.contains("quota notices on · macOS unknown"))
        #expect(text.contains("login item off"))
        #expect(text.contains("menu bar on · compact"))
    }

    /// The words in Settings, the welcome and the guide name the same two lines the code draws.
    @Test func theWordsNameTheThresholdsTheCodeDraws() throws {
        let topic = try #require(HelpGuide.topics().first { $0.id == .menuBar })
        let guide = topic.blocks.map { block -> String in
            if case .paragraph(let s) = block { return s } else { return "" }
        }.joined(separator: " ")
        for text in [guide, SettingsCopy.notices] {
            #expect(text.contains("80%") && text.contains("95%") && text.contains("30 minutes"))
        }
        #expect(WelcomeCopy.notices.contains("macOS asks you"))
        #expect(QuotaNotifier.freshness == 30 * 60)
        #expect(NoticeAuthorization.allowed.settingsLine.contains("30 minutes"))
    }
}

// MARK: - The freshest Codex reading is in a rollout the index has not seen

@Suite(.sandboxedWrites) struct RecentRolloutTests {
    private func home() throws -> URL {
        let home = FS.cachesDirectory.appending(path: "codex-home-\(UUID().uuidString)")
        let c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let day = home.appending(path: String(format: "sessions/%04d/%02d/%02d", c.year!, c.month!, c.day!))
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        return home
    }

    private func rollout(in home: URL, name: String, usedPercent: Double, resetsAt: Date, modified: Date) throws -> URL {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: now)
        let file = home.appending(path: String(format: "sessions/%04d/%02d/%02d/%@.jsonl", c.year!, c.month!, c.day!, name))
        let line = """
        {"timestamp":"2026-09-21T23:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{"limit_id":"codex","limit_name":"General","plan_type":"pro","primary":{"used_percent":\(usedPercent),"window_minutes":10080,"resets_at":\(Int(resetsAt.timeIntervalSince1970))},"secondary":null}}}
        """
        try (line + "\n").write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }

    @Test func theNewestFilesOfTodayAreFoundNewestFirst() throws {
        let home = try home()
        let older = try rollout(in: home, name: "rollout-a", usedPercent: 10, resetsAt: now.addingTimeInterval(86_400), modified: now.addingTimeInterval(-3600))
        let newer = try rollout(in: home, name: "rollout-b", usedPercent: 20, resetsAt: now.addingTimeInterval(86_400), modified: now.addingTimeInterval(-60))
        try "not a rollout".write(to: older.deletingLastPathComponent().appending(path: "notes.txt"), atomically: true, encoding: .utf8)
        let found = QuotaReader.recentRollouts(home: home, now: now)
        #expect(found.map(\.lastPathComponent) == [newer.lastPathComponent, older.lastPathComponent])
        #expect(QuotaReader.recentRollouts(home: home, now: now, limit: 1).count == 1)
        #expect(QuotaReader.recentRollouts(home: home.appending(path: "missing"), now: now).isEmpty)
    }

    /// A rollout the index does not know is read, and its reading is the one that counts when it is newer.
    @Test func anUnindexedRolloutSuppliesTheReading() throws {
        let home = try home()
        let reset = now.addingTimeInterval(3 * 86_400)
        let file = try rollout(in: home, name: "rollout-new", usedPercent: 41, resetsAt: reset, modified: now)
        let claude = ClaudeConfig(home: home, userSettingsPath: "", userSettings: [:])
        let local = QuotaReader.read(claude: claude, sessions: SessionIndex(), codexHome: home, now: now)
        #expect(local.windows.map(\.usedPercent) == [41])
        let read = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [file], now: now)
        #expect(read.windows.count == 1)
        #expect(read.windows.first?.usedPercent == 41)
        #expect(read.windows.first?.label == "Weekly")
        #expect(read.expired.isEmpty)
        // Twice in the list is once in the reading.
        #expect(QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [file, file], now: now).windows.count == 1)
    }
}

// MARK: - The menu bar item, drawn for review

/// The ring and its title, laid out the way the status item lays them out, at the menu bar's own size — written
/// out as a PNG when `HERDWAY_UI_REVIEW_DIR` asks for one (the same hook the craft round's renders use), and
/// asserted to draw something either way. The real bar cannot be photographed on this macOS (Q25); this is how
/// the arc's direction and the tints were checked.
@MainActor
@Suite(.sandboxedWrites) struct MenuBarItemRenderTests {
    @Test func theItemRendersInEveryState() throws {
        let states: [(String, Double?, FindingSeverity, String)] = [
            ("calm", 72, .info, "72% · 5d"), ("low", 15, .medium, "15% · 22h 6m"),
            ("critical", 3, .high, "3% · 1h 12m"), ("expired", nil, .info, "expired"),
        ]
        var strip: [NSImage] = []
        for (name, remaining, severity, title) in states {
            let ring = MenuBarRing.image(remaining: remaining, severity: severity)
            let view = NSHostingView(rootView:
                HStack(spacing: 5) {
                    Image(nsImage: ring)
                    Text(title).font(Font(NSFont.menuBarFont(ofSize: 0)))
                }
                .padding(.horizontal, 8).frame(height: 24)
                .background(Color(nsColor: .windowBackgroundColor)))
            view.frame = NSRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0, Comment(rawValue: name))
            let image = NSImage(size: view.bounds.size)
            image.addRepresentation(rep)
            strip.append(image)
        }
        guard let dir = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] else { return }
        let width = strip.reduce(0) { $0 + $1.size.width + 12 }
        let height = strip.map(\.size.height).max() ?? 24
        let sheet = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.windowBackgroundColor.setFill(); rect.fill()
            var x: CGFloat = 0
            for image in strip { image.draw(at: NSPoint(x: x, y: 0), from: .zero, operation: .sourceOver, fraction: 1); x += image.size.width + 12 }
            return true
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let tiff = sheet.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: dir).appending(path: "menubar-item-states.png"))
        }
    }
}
