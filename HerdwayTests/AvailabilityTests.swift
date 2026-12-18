import Foundation
import MemoPierKit
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct AvailabilityTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func record(_ id: String, ended: Date, seconds: Double = 240) -> SessionRecord {
        var row = MemoryWorkflowTests().record(id, path: "/fixture/quoted private project", at: ended.addingTimeInterval(-seconds))
        row.finishedEnding = TurnEnding(kind: .finished, at: ended, record: 20, turnStartedAt: ended.addingTimeInterval(-seconds))
        return row
    }
    @Test @MainActor func menuQuitRemembersTheDefaultAndBypassesItForAnExternalQuit() async throws {
        let defaults = TestDefaults.make("menu-quit")
        let prefs = Preferences(defaults: defaults)
        prefs.notifyLiveWaiting = false; prefs.notifyLiveFinished = false; prefs.notifyQuota = false
        let engine = ProjectManager(locations: .init(home: TestSandbox.workNotesRoot.appending(path: UUID().uuidString)))
        try engine.setGlobalWorkNotes(true)
        let model = AppModel(preferences: prefs)
        model.availability = HerdwayAvailability(defaults: defaults)
        model.startWriter(engine)
        model.terminate = {}
        var alerts = 0, closes = 0
        model.menuQuit(chooseKeep: { alerts += 1; return true }, closeWindows: { closes += 1 })
        model.menuQuit(chooseKeep: { alerts += 1; return false }, closeWindows: { closes += 1 })
        #expect(alerts == 1 && closes == 2 && !model.quitting)
        #expect(Preferences(defaults: defaults).keepOnQuit == true)
        let future = Date().addingTimeInterval(65)
        model.writerHeartbeat(now: future)
        #expect(try engine.workNotesStatus()["writer"]?["state"] == .string("running"))
        defaults.set("install:fixture", forKey: HerdwayAvailability.processMarkerKey)
        defaults.set("tooling", forKey: HerdwayAvailability.markerKey)
        model.recordOrderlyExit()
        #expect(defaults.object(forKey: HerdwayAvailability.processMarkerKey) == nil)
        #expect(defaults.string(forKey: HerdwayAvailability.markerKey) == "tooling")
        defaults.removeObject(forKey: HerdwayAvailability.markerKey)
        #expect(try engine.workNotesStatus()["writer"]?["state"] == .string("stopped"))
        #expect(defaults.string(forKey: "herdway.availability.exitReason") == "install")
        prefs.keepOnQuit = nil
        model.menuQuit(chooseKeep: { alerts += 1; return false }, closeWindows: { closes += 1 })
        #expect(alerts == 2 && closes == 2 && model.quitting)
        model.recordOrderlyExit()
        #expect(defaults.string(forKey: "herdway.availability.exitReason") == "owner_quit")
        try engine.setGlobalWorkNotes(false)
        prefs.keepOnQuit = nil
        model.menuQuit(chooseKeep: { Issue.record("Quit with all switches off asked"); return false }, closeWindows: {})
        #expect(prefs.keepOnQuit == nil)
    }
    @Test @MainActor func closedIntervalsRememberEachCauseAndTheActualExitTime() throws {
        for cause in [HerdwayAvailability.ExitCause.ownerQuit, .install, .tooling, .system, .other, .unexpected] {
            let defaults = TestDefaults.make("exit-cause")
            let before = now.addingTimeInterval(-1200)
            let old = HerdwayAvailability(defaults: defaults, now: before)
            if cause != .unexpected {
                if [.tooling, .install].contains(cause) { defaults.set(cause.rawValue, forKey: HerdwayAvailability.markerKey) }
                #expect(old.recordExit(ownerQuit: cause == .ownerQuit, system: cause == .system, now: before.addingTimeInterval(30)) == cause)
            }
            var opened = HerdwayAvailability(defaults: defaults, now: now)
            opened.indexed([record("one", ended: now.addingTimeInterval(-30))], labels: MemoryLabels(), now: now)
            let interval = try #require(opened.interval)
            #expect(interval.cause == cause)
            #expect(interval.start == before.addingTimeInterval(cause == .unexpected ? 0 : 30))
            #expect(HerdwayAvailability.counts(defaults: defaults, since: before, until: now, permission: .allowed)["closed_intervals_by_cause"]?[cause.rawValue] == .number(1))
            if cause == .ownerQuit { #expect(interval.line.hasPrefix("You quit Herdway at ")) }
            if cause == .unexpected { #expect(interval.line.hasPrefix("Herdway stopped unexpectedly at ")) }
        }
    }

    /// Review of round 20: a logout another app cancelled must not relabel the owner's later Quit.
    @Test func ownersQuitAfterACancelledLogoutIsTheOwners() {
        let defaults = TestDefaults.make("cancelled-logout")
        let availability = HerdwayAvailability(defaults: defaults, now: now)
        #expect(availability.recordExit(ownerQuit: true, system: true, now: now) == .ownerQuit)
        #expect(availability.recordExit(ownerQuit: false, system: true, now: now) == .system)
    }

    @Test @MainActor func lastOrderlyExitSurvivesAShortRestartAndDoesNotExplainALaterCrash() {
        let defaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        let first = HerdwayAvailability(defaults: defaults, now: now)
        _ = first.recordExit(ownerQuit: true, system: false, now: now.addingTimeInterval(1))
        let restarted = HerdwayAvailability(defaults: defaults, now: now.addingTimeInterval(10))
        #expect(restarted.pendingGap == nil)
        #expect(defaults.string(forKey: "herdway.availability.exitReason") == "owner_quit")
        let afterCrash = HerdwayAvailability(defaults: defaults, now: now.addingTimeInterval(1200))
        #expect(afterCrash.pendingGap?.cause == .unexpected)
    }

    @Test func permissionRowHasOneSharedConditionForOverviewAndMenu() {
        #expect(HerdwayAvailability.noticesBlocked(.denied, quota: true, waiting: false, finished: false))
        #expect(HerdwayAvailability.noticesBlocked(.denied, quota: false, waiting: true, finished: false))
        #expect(!HerdwayAvailability.noticesBlocked(.denied, quota: false, waiting: false, finished: false))
        #expect(!HerdwayAvailability.noticesBlocked(.allowed, quota: true, waiting: true, finished: true))
    }
    @Test @MainActor func closedIntervalCountsOnlyLongOrdinaryTurnsAndSurvivesRelaunchDismissal() throws {
        let defaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        defaults.set(now.addingTimeInterval(-1800).timeIntervalSince1970, forKey: HerdwayAvailability.heartbeatKey)
        var availability = HerdwayAvailability(defaults: defaults, now: now)
        var child = record("child", ended: now.addingTimeInterval(-120)); child.isSubagent = true
        let rows = [record("one", ended: now.addingTimeInterval(-600)), record("two", ended: now.addingTimeInterval(-300)),
                    record("short", ended: now.addingTimeInterval(-120), seconds: 90), child,
                    record("outside", ended: now.addingTimeInterval(-2100))]
        availability.indexed(rows, labels: MemoryLabels(), now: now)
        let row = try #require(availability.interval)
        #expect(row.turnEnds.count == 2)
        #expect(row.line.contains("2 turns finished without a notice and their notes were written late."))
        // Review of round 20: with notes off the row must not claim late notes.
        var off = row; off.notes = false
        #expect(off.line.hasSuffix("2 turns finished without a notice."))
        #expect(row.line.contains(row.start.formatted(date: .omitted, time: .shortened)))
        #expect(row.line.contains(row.end.formatted(date: .omitted, time: .shortened)))
        let counts = HerdwayAvailability.counts(defaults: defaults, since: now.addingTimeInterval(-86400), until: now, permission: .denied)
        #expect(counts["closed_intervals"] == .number(1))
        #expect(counts["closed_seconds"] == .number(1800))
        #expect(counts["turn_ends_while_closed"] == .number(2))
        #expect(counts["notice_permission"] == .string("denied"))
        let text = String(data: try JSONEncoder().encode(counts), encoding: .utf8)!
        #expect(!text.contains("private")); #expect(!text.contains("fixture"))
        var reopened = HerdwayAvailability(defaults: defaults, now: now.addingTimeInterval(60))
        #expect(reopened.interval == row)
        reopened.dismissInterval()
        #expect(HerdwayAvailability(defaults: defaults, now: now.addingTimeInterval(120)).interval == nil)
        #expect(HerdwayAvailability.counts(defaults: defaults, since: now.addingTimeInterval(-86400), until: now, permission: .allowed)["closed_intervals"] == .number(1))
    }
    @Test @MainActor func noTurnAndSleepOnlyGapsShowNothingAndHeartbeatWritesEveryMinute() {
        let defaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        defaults.set(now.addingTimeInterval(-1800).timeIntervalSince1970, forKey: HerdwayAvailability.heartbeatKey)
        var availability = HerdwayAvailability(defaults: defaults, now: now)
        availability.indexed([], labels: MemoryLabels(), now: now)
        #expect(availability.interval == nil)
        let tooSoon = availability.heartbeat(now: now.addingTimeInterval(59))
        let due = availability.heartbeat(now: now.addingTimeInterval(60))
        #expect(!tooSoon); #expect(due)
        // A sample after a long sleep advances the live heartbeat; it is not a launch and creates no gap.
        let afterSleep = availability.heartbeat(now: now.addingTimeInterval(3600))
        #expect(afterSleep)
        availability.indexed([record("during-sleep", ended: now.addingTimeInterval(1000))], labels: MemoryLabels(), now: now.addingTimeInterval(3600))
        #expect(availability.interval == nil)
    }
    @Test @MainActor func loginRegistrationHappensOnceAndUndoOrExplicitOffSurvivesRelaunch() {
        let defaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        var availability = HerdwayAvailability(defaults: defaults, now: now)
        #expect(!availability.shouldRegisterLogin(notesOn: false, state: .off))
        #expect(!availability.shouldRegisterLogin(notesOn: true, state: .on))
        #expect(availability.shouldRegisterLogin(notesOn: true, state: .off))
        availability.didAutoRegisterLogin()
        #expect(availability.autoLoginShown)
        #expect(!availability.shouldRegisterLogin(notesOn: true, state: .off))
        availability.ownerChoseLogin()
        #expect(!availability.autoLoginShown)
        let reopened = HerdwayAvailability(defaults: defaults, now: now.addingTimeInterval(60))
        #expect(!reopened.shouldRegisterLogin(notesOn: true, state: .off))
        let explicitDefaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        var explicit = HerdwayAvailability(defaults: explicitDefaults, now: now)
        explicit.ownerChoseLogin()
        #expect(!HerdwayAvailability(defaults: explicitDefaults, now: now.addingTimeInterval(60)).shouldRegisterLogin(notesOn: true, state: .off))
    }
    @Test @MainActor func rowExpiresAndWindowCountsClipIntervals() {
        let defaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        defaults.set(now.addingTimeInterval(-1800).timeIntervalSince1970, forKey: HerdwayAvailability.heartbeatKey)
        var availability = HerdwayAvailability(defaults: defaults, now: now)
        availability.indexed([record("one", ended: now.addingTimeInterval(-600)), record("two", ended: now.addingTimeInterval(-100))], labels: MemoryLabels(), now: now)
        let counts = HerdwayAvailability.counts(defaults: defaults, since: now.addingTimeInterval(-300), until: now.addingTimeInterval(-50), permission: .notAsked)
        #expect(counts["closed_seconds"] == .number(250))
        #expect(counts["turn_ends_while_closed"] == .number(1))
        #expect(counts["notice_permission"] == .string("not_asked"))
        _ = availability.heartbeat(now: now.addingTimeInterval(86400))
        #expect(availability.interval == nil)
    }
}
