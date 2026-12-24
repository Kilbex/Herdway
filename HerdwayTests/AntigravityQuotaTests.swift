import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct AntigravityQuotaTests {
    // The command.data shape from agy 1.5.19. All balances, dates and IDs here are fixtures.
    static let report = #"""
    {"status":"SUCCESS","num_turns":0,"response":"unused","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[
        {"id":"short","window":"5h","remaining_fraction":0.58,"reset_time":"2026-12-01T15:00:00.000Z"},
        {"id":"weekly","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-07T12:00:00Z"}]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
        {"id":"short","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}
    ]}}}
    """#
    static let now = Date(timeIntervalSince1970: 1_796_126_400) // December 1, 2026, 12:00 UTC

    @Test func accountWindowsRetainTheirGroupBalanceResetAndCheckTime() throws {
        let windows = try AntigravityQuota.windows(in: Data(Self.report.utf8), checkedAt: Self.now)
        #expect(windows.count == 4 && Set(windows.map(\.id)).count == 4)
        #expect(windows.allSatisfy { $0.agent == .antigravity && $0.fetchedAt == Self.now && $0.isScoped })
        #expect(windows.map(\.windowSeconds) == [18_000, 604_800, 604_800, 18_000])
        #expect(windows.map { QuotaReading(window: $0, now: Self.now).percentLabel } == ["58%", "0%", "100%", "100%"])
        #expect(windows[0].resetsAt == Self.now.addingTimeInterval(3 * 3600))
        #expect(windows[2].resetsAt == nil)
        #expect(windows.compactMap(QuotaSample.init).isEmpty, "The report has no account key for connecting separate checks")
        let snapshot = QuotaSnapshot(windows: windows)
        let group = try #require(snapshot.summaries(at: Self.now).first)
        #expect(group.agent == .antigravity && group.primary?.window.label == "Weekly · Gemini Models")
        #expect(snapshot.lead(at: Self.now)?.isFresh == true)
        #expect(snapshot.lead(at: Self.now.addingTimeInterval(1801))?.isFresh == false)
        #expect(QuotaReading(window: windows[0], now: Self.now.addingTimeInterval(18_000)).remaining == nil)

        let file = TestSandbox.tempDirectory("antigravity-quota").appending(path: "quota.json")
        AntigravityQuota.save(windows, to: file)
        #expect(AntigravityQuota.lastCheck(from: file) == windows)
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("unused"))
        try Data("{}".utf8).write(to: file)
        #expect(AntigravityQuota.lastCheck(from: file).isEmpty)
    }

    @Test func onlyARecognizedReportCanReplaceThePreviousCheck() throws {
        for report in [Self.report.replacingOccurrences(of: #""num_turns":0"#, with: #""num_turns":1"#),
                       Self.report.replacingOccurrences(of: #""name":"usage""#, with: #""name":"model""#),
                       Self.report.replacingOccurrences(of: "SUCCESS", with: "ERROR"), "{}", ""] {
            #expect(throws: AntigravityQuota.Failure.unreadable) {
                try AntigravityQuota.windows(in: Data(report.utf8), checkedAt: Self.now)
            }
        }
        let empty = #"{"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[]}}}"#
        #expect(try AntigravityQuota.windows(in: Data(empty.utf8), checkedAt: Self.now).isEmpty)
        let incomplete = Self.report
            .replacingOccurrences(of: #""remaining_fraction":0.58"#, with: #""other":0.58"#)
            .replacingOccurrences(of: #""remaining_fraction":0,"#, with: #""remaining_fraction":1.4,"#)
            .replacingOccurrences(of: "1970-01-01T00:00:00Z", with: "unknown")
        let valid = try AntigravityQuota.windows(in: Data(incomplete.utf8), checkedAt: Self.now)
        #expect(valid.count == 2 && valid.allSatisfy { $0.scopeLabel == "Claude and GPT models" && $0.hasInvalidResetTimestamp == true })
    }

    @Test func theRunnerUsesTheNativeReportOnlyOnACapableCLI() async throws {
        let file = TestSandbox.tempDirectory("quota-cli").appending(path: "agy")
        func cli(version: String) throws {
            let script = #"""
            #!/bin/sh
            [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = 1 ] || exit 1
            if [ "$1" = --version ]; then echo '\#(version)'; exit 0; fi
            [ "$#" = 6 ] && [ "$1" = --settings ] && [ "$2" = '{"disableSlashCommands":false}' ] &&
              [ "$3" = --print ] && [ "$4" = /usage ] && [ "$5" = --output-format ] && [ "$6" = json ] || exit 1
            [ "$PWD" = / ] || exit 1
            cat <<'REPORT'
            \#(Self.report)
            REPORT
            """#
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        }
        try cli(version: "1.1.10")
        await #expect(throws: AntigravityQuota.Failure.unsupportedCLI) { try await AntigravityQuota.fetch(executable: file.path) }
        try cli(version: "1.5.19")
        #expect(try await AntigravityQuota.fetch(executable: file.path).count == 4)
    }

    @MainActor @Test func localPollsAndFailedOrOverlappingChecksPreserveTheLastReport() async throws {
        let prefs = Preferences(defaults: TestDefaults.make("antigravity-quota"))
        prefs.notifyQuota = false
        let model = AppModel(preferences: prefs)
        model.inventory.agents = [.init(kind: .antigravity, homeExists: false, cliPath: "/fixture/agy", version: "1.5.19",
                                        homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)]
        model.lastRefresh = Self.now
        model.noteLandedForTesting(.quota)
        model.noteLandedForTesting(.inventory)
        #expect(model.emptyQuotaCopy.detail?.contains("Check usage") == true)
        let windows = try AntigravityQuota.windows(in: Data(Self.report.utf8), checkedAt: Self.now)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        let check = Task {
            await model.checkAntigravityUsage { _ in
                signal.yield()
                for await _ in resume { break }
                return windows
            }
        }
        for await _ in started { break }
        #expect(model.antigravityCheck == .checking)
        await model.checkAntigravityUsage { _ in Issue.record("A check is already running"); return [] }
        var local = windows[0]
        local.agent = .codex
        let snapshot = QuotaSnapshot(windows: [local], readAt: Self.now)
        await model.applyQuota(snapshot)
        release.yield()
        await check.value
        #expect(model.quota.windows == [local] + windows)
        model.quotaPollReader = { _, _ in snapshot }
        await model.pollQuota()
        #expect(model.quota.windows == [local] + windows)
        await model.applyQuota(QuotaSnapshot())
        #expect(model.quota.windows == windows)
        // The opposite completion order must keep the new results from both sources as well.
        let changedAccount = Array(windows.suffix(2))
        model.quotaPollReader = { [weak model] _, _ in
            await model?.checkAntigravityUsage { _ in changedAccount }
            return snapshot
        }
        await model.pollQuota()
        #expect(model.quota.windows == [local] + changedAccount)
        await model.checkAntigravityUsage { _ in throw AntigravityQuota.Failure.timedOut }
        #expect(model.antigravityCheck == .failed(.timedOut) && model.quota.windows == [local] + changedAccount)
        await model.checkAntigravityUsage { _ in [] }
        #expect(model.quota.windows == [local] && model.antigravityCheck == .noQuota)
        model.inventory.agents = [.init(kind: .antigravity, homeExists: true, cliPath: "/Applications/Antigravity.app",
                                        version: "2.35.2", homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)]
        #expect(model.emptyQuotaCopy.detail?.contains("Check usage") == false)
        #expect(model.emptyQuotaCopy.detail?.contains("Antigravity Settings") == true)
        await model.checkAntigravityUsage { _ in Issue.record("An app bundle is not the quota CLI"); return [] }
    }

    @Test func eventPolicyEnforcesCooldownFailureBackoffAndGates() {
        var policy = AntigravityQuotaPolicy()
        let t0 = Self.now
        for trigger in [AntigravityQuotaTrigger.antigravityTurnEnded, .otherAgentHitLimit, .surfaceOpened] {
            #expect(policy.shouldRefresh(trigger: trigger, enabled: true, firstLaunchDone: true,
                                         privacyMode: false, hasExecutable: true, isChecking: false, now: t0))
        }
        // Disabled, pre-welcome, privacy mode, missing CLI, or in-flight check all block automatic refresh.
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: false, firstLaunchDone: true,
                                      privacyMode: false, hasExecutable: true, isChecking: false, now: t0))
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: false,
                                      privacyMode: false, hasExecutable: true, isChecking: false, now: t0))
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true,
                                      privacyMode: true, hasExecutable: true, isChecking: false, now: t0))
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true,
                                      privacyMode: false, hasExecutable: false, isChecking: false, now: t0))
        #expect(!policy.shouldRefresh(trigger: .surfaceOpened, enabled: true, firstLaunchDone: true,
                                      privacyMode: false, hasExecutable: true, isChecking: true, now: t0))

        // 15-minute cooldown after success.
        policy.recordSuccess(at: t0)
        #expect(!policy.shouldRefresh(trigger: .antigravityTurnEnded, enabled: true, firstLaunchDone: true,
                                      privacyMode: false, hasExecutable: true, isChecking: false,
                                      now: t0.addingTimeInterval(14 * 60 + 59)))
        #expect(policy.shouldRefresh(trigger: .antigravityTurnEnded, enabled: true, firstLaunchDone: true,
                                     privacyMode: false, hasExecutable: true, isChecking: false,
                                     now: t0.addingTimeInterval(15 * 60)))

        // 60-minute backoff after failure; subsequent success clears failure backoff.
        let tFail = t0.addingTimeInterval(20 * 60)
        policy.recordFailure(at: tFail)
        #expect(!policy.shouldRefresh(trigger: .otherAgentHitLimit, enabled: true, firstLaunchDone: true,
                                      privacyMode: false, hasExecutable: true, isChecking: false,
                                      now: tFail.addingTimeInterval(59 * 60)))
        #expect(policy.shouldRefresh(trigger: .otherAgentHitLimit, enabled: true, firstLaunchDone: true,
                                     privacyMode: false, hasExecutable: true, isChecking: false,
                                     now: tFail.addingTimeInterval(60 * 60)))
        policy.recordSuccess(at: tFail.addingTimeInterval(120))
        #expect(policy.lastFailureAt == nil)
    }

    @MainActor @Test func eventDrivenAntigravityRefreshHonorsCooldownBackoffAndOptOut() async throws {
        actor CallCounter {
            var count = 0
            func bump() { count += 1 }
        }
        let prefs = Preferences(defaults: TestDefaults.make("antigravity-event-quota"))
        prefs.notifyQuota = false
        prefs.firstLaunchDone = true
        prefs.autoRefreshAntigravityQuota = true
        let model = AppModel(preferences: prefs)
        model.inventory.agents = [.init(kind: .antigravity, homeExists: true, cliPath: "/fixture/agy", version: "1.5.21",
                                        homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)]
        let t0 = Self.now
        let windows0 = try AntigravityQuota.windows(in: Data(Self.report.utf8), checkedAt: t0)
        let counter = CallCounter()

        // An event queued before the user switches to manual checks must respect the new setting.
        let queued = model.scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: t0) { _ in
            await counter.bump()
            return windows0
        }
        prefs.autoRefreshAntigravityQuota = false
        await queued?.value
        let queuedCalls = await counter.count
        #expect(queuedCalls == 0)
        prefs.autoRefreshAntigravityQuota = true

        // First event refresh succeeds and records cooldown.
        let ran1 = await model.runEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: t0) { _ in
            await counter.bump()
            return windows0
        }
        let c1 = await counter.count
        #expect(ran1 && c1 == 1)

        // Second event inside 15 minutes is skipped.
        let ran2 = await model.runEventAntigravityQuotaCheck(trigger: .antigravityTurnEnded, now: t0.addingTimeInterval(300)) { _ in
            await counter.bump()
            return windows0
        }
        let c2 = await counter.count
        #expect(!ran2 && c2 == 1)

        // Manual refresh bypasses cooldown.
        await model.checkAntigravityUsage(now: t0.addingTimeInterval(300)) { _ in
            await counter.bump()
            return windows0
        }
        let c3 = await counter.count
        #expect(c3 == 2)

        // Failure triggers 60-minute backoff for automatic checks.
        let tFail = t0.addingTimeInterval(20 * 60)
        let ran3 = await model.runEventAntigravityQuotaCheck(trigger: .otherAgentHitLimit, now: tFail) { _ in
            await counter.bump()
            throw AntigravityQuota.Failure.timedOut
        }
        let c4 = await counter.count
        #expect(ran3 && c4 == 3)
        let ran4 = await model.runEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: tFail.addingTimeInterval(30 * 60)) { _ in
            await counter.bump()
            return windows0
        }
        let c5 = await counter.count
        #expect(!ran4 && c5 == 3)

        // Opting out in Settings disables automatic refresh completely.
        prefs.autoRefreshAntigravityQuota = false
        let ran5 = await model.runEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: tFail.addingTimeInterval(120 * 60)) { _ in
            await counter.bump()
            return windows0
        }
        let c6 = await counter.count
        #expect(!ran5 && c6 == 3)
    }

    @Test("Launch race: Overview appearing before inventory lands still refreshes once agy is discovered, never when headless")
    @MainActor func launchSurfaceRefreshWaitsForInventoryAndRespectsHeadless() async {
        let prefs = Preferences(defaults: TestDefaults.make())
        prefs.firstLaunchDone = true
        prefs.autoRefreshAntigravityQuota = true
        let model = AppModel(preferences: prefs)
        let t0 = Date(timeIntervalSince1970: 1_800_100_000)
        let windows0 = [
            QuotaWindow(agent: .antigravity, label: "5-hour · Gemini", usedPercent: 10,
                        resetsAt: nil, windowSeconds: 5 * 3600, fetchedAt: t0,
                        plan: nil, source: "agy /usage", note: nil, key: "g1")
        ]
        actor CallCounter {
            var count = 0
            func bump() { count += 1 }
        }
        let counter = CallCounter()

        // Overview appears before inventory has discovered agy: no call, no failure recorded.
        model.setMainWindowVisible(true)
        model.setOverviewVisible(true)
        model.refreshAntigravityQuotaIfSurfaceVisible(now: t0) { _ in
            await counter.bump()
            return windows0
        }
        try? await Task.sleep(for: .milliseconds(30))
        let cBefore = await counter.count
        #expect(cBefore == 0)
        #expect(model.antigravityQuotaPolicy.lastFailureAt == nil)

        // Headless inventory completion must never launch agy /usage.
        model.setMainWindowVisible(false)
        model.inventory.agents = [AgentStatus(kind: .antigravity, homeExists: true, cliPath: "/usr/local/bin/agy", version: "1.5.21", homePath: "/tmp", dataSizeBytes: 0)]
        model.refreshAntigravityQuotaIfSurfaceVisible(now: t0) { _ in
            await counter.bump()
            return windows0
        }
        try? await Task.sleep(for: .milliseconds(30))
        let cHeadless = await counter.count
        #expect(cHeadless == 0)

        // Visible Overview + discovered agy triggers once and respects cooldown on subsequent calls.
        model.setMainWindowVisible(true)
        model.refreshAntigravityQuotaIfSurfaceVisible(now: t0) { _ in
            await counter.bump()
            return windows0
        }
        try? await Task.sleep(for: .milliseconds(50))
        let cVisible = await counter.count
        #expect(cVisible == 1)

        // Immediate repeat while fresh is suppressed by 15-minute cooldown.
        model.refreshAntigravityQuotaIfSurfaceVisible(now: t0.addingTimeInterval(5 * 60)) { _ in
            await counter.bump()
            return windows0
        }
        try? await Task.sleep(for: .milliseconds(30))
        let cCooldown = await counter.count
        #expect(cCooldown == 1)
    }

    @MainActor @Test func hidingQuotaSurfacesCancelsSurfaceDeferredCheckButPreservesTurnEndDeferral() async throws {
        let prefs = Preferences(defaults: TestDefaults.make("antigravity-surface-defer"))
        prefs.notifyQuota = false
        prefs.firstLaunchDone = true
        prefs.autoRefreshAntigravityQuota = true
        let model = AppModel(preferences: prefs)
        model.inventory.agents = [
            AgentStatus(kind: .antigravity, homeExists: true, cliPath: "/fixture/agy", version: "1.5.21",
                        homePath: "/fixture", dataSizeBytes: 0, lastActivity: nil)
        ]
        let t0 = Self.now
        let windows0 = try AntigravityQuota.windows(in: Data(Self.report.utf8), checkedAt: t0)

        model.setMainWindowVisible(true)
        model.setOverviewVisible(true)
        let ran = await model.runEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: t0) { _ in windows0 }
        #expect(ran)

        // A surface trigger inside cooldown schedules a deferred check while the surface is visible.
        let deferred = model.scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: t0.addingTimeInterval(60)) { _ in windows0 }
        await deferred?.value
        #expect(model.hasDeferredAntigravityQuotaCheck)

        // Hiding all quota surfaces cancels the surface-only deferral so headless apps never spawn agy.
        model.setMainWindowVisible(false)
        #expect(!model.hasDeferredAntigravityQuotaCheck)

        // A non-surface trigger upgrades a parked surface deferral and survives hiding the popover.
        model.setMenuPopoverVisible(true)
        let popoverDeferred = model.scheduleEventAntigravityQuotaCheck(trigger: .surfaceOpened, now: t0.addingTimeInterval(90)) { _ in windows0 }
        await popoverDeferred?.value
        #expect(model.hasDeferredAntigravityQuotaCheck)

        let turnEndDeferred = model.scheduleEventAntigravityQuotaCheck(trigger: .antigravityTurnEnded, now: t0.addingTimeInterval(120)) { _ in windows0 }
        await turnEndDeferred?.value
        #expect(model.hasDeferredAntigravityQuotaCheck)

        model.setMenuPopoverVisible(false)
        #expect(model.hasDeferredAntigravityQuotaCheck)
    }
}
