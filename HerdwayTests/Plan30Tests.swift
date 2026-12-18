import Combine
import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct Plan30Tests {
    @Test @MainActor func headlessRuntimeTicksSkipHiddenBroadcastAndResyncOnVisible() {
        let prefs = Preferences(defaults: TestDefaults.make("plan30-headless-runtime"))
        let model = AppModel(preferences: prefs)
        var emissions: [Date?] = []
        let sub = model.runtimeUpdates.dropFirst().sink { emissions.append($0.sampledAt) }
        defer { withExtendedLifetime(sub) {} }

        let t1 = Date(timeIntervalSince1970: 1_796_150_000)
        let t2 = t1.addingTimeInterval(2)
        let t3 = t1.addingTimeInterval(4)

        // Default mainWindowVisible == true publishes immediately.
        model.runtime = RuntimeSnapshot(sampledAt: t1)
        #expect(emissions == [t1])

        // Closing the main window suppresses hidden SwiftUI broadcasts while keeping `model.runtime` current.
        model.setMainWindowVisible(false)
        #expect(!model.hasVisibleUISurface)
        model.runtime = RuntimeSnapshot(sampledAt: t2)
        model.runtime = RuntimeSnapshot(sampledAt: t3)
        #expect(emissions == [t1])
        #expect(model.runtime.sampledAt == t3)

        // Opening the menu-bar popover immediately delivers the latest snapshot.
        model.setMenuPopoverVisible(true)
        #expect(model.hasVisibleUISurface)
        #expect(emissions == [t1, t3])

        // Closing the popover returns to headless mode; reopening the main window resyncs again.
        let t4 = t1.addingTimeInterval(6)
        model.setMenuPopoverVisible(false)
        model.runtime = RuntimeSnapshot(sampledAt: t4)
        #expect(emissions == [t1, t3])
        model.setMainWindowVisible(true)
        #expect(emissions == [t1, t3, t4])
    }

    @Test func headlessActivePollingWidensToFiveSecondsAndRestoresTwoSecondsWhenVisible() {
        #expect(ProcessMonitor.periodicInterval(preferred: 2, hasAgentProcesses: true, uiVisible: true) == 2)
        #expect(ProcessMonitor.periodicInterval(preferred: 2, hasAgentProcesses: true, uiVisible: false) == 5)
        #expect(ProcessMonitor.periodicInterval(preferred: 8, hasAgentProcesses: true, uiVisible: false) == 8)
        #expect(ProcessMonitor.periodicInterval(preferred: 2, hasAgentProcesses: false, uiVisible: true) == ProcessMonitor.fullListInterval)
        #expect(ProcessMonitor.periodicInterval(preferred: 2, hasAgentProcesses: false, uiVisible: false) == ProcessMonitor.fullListInterval)
    }

    @Test @MainActor func unchangedRefreshFollowupsDoesNotMutateSessionSnapshot() async {
        let prefs = Preferences(defaults: TestDefaults.make("plan30-followups"))
        let model = AppModel(preferences: prefs)
        await model.refreshFollowups(now: Date(timeIntervalSince1970: 1_796_150_000))
        let v1 = model.sessionState.version
        await model.refreshFollowups(now: Date(timeIntervalSince1970: 1_796_150_060))
        #expect(model.sessionState.version == v1)
    }

    @Test func fastRFC3339ParserMatchesISO8601DateFormatterAcrossShapes() {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoPlain = ISO8601DateFormatter()

        let validSamples = [
            "2026-12-01T15:00:00Z",
            "2026-12-01T15:00:00.5Z",
            "2026-12-01T15:00:00.12Z",
            "2026-12-01T15:00:00.123Z",
            "2026-12-01T15:00:00.123456Z",
            "2026-12-01T15:00:00.123999Z",
            "2026-12-01T15:00:00.000+05:30",
            "2026-12-01T15:00:00.250-05:00",
            "2026-12-01T15:00:00+0000",
            "2024-02-29T23:59:59.999Z",
            "2000-02-29T00:00:00Z",
            "1970-01-01T00:00:00Z",
        ]
        for sample in validSamples {
            let expected = isoFrac.date(from: sample) ?? isoPlain.date(from: sample)
            let actual = QuotaReader.parseRFC3339(sample)
            #expect(expected != nil, "Reference parser failed on \(sample)")
            #expect(actual == expected, "Mismatch on \(sample): actual=\(String(describing: actual)) expected=\(String(describing: expected))")
        }

        let invalidSamples = [
            "",
            "unknown",
            "2026-02-29T00:00:00Z", // non-leap year
            "2026-13-01T00:00:00Z",
            "2026-12-32T00:00:00Z",
            "2026-12-01T24:00:00Z",
            "2026-12-01T15:00:00.",
            "2026-12-01T15:00:00",
            "2026-12-01T15:00:00Zextra",
        ]
        for bad in invalidSamples {
            #expect(QuotaReader.parseRFC3339(bad) == nil, "Expected nil for \(bad)")
        }
    }

    @Test func bookkeepingOnlyScanSkipsSessionPassWhileConfigAndManualStillIndex() {
        var policy = ClaudeStateRefreshPolicy()
        let t0 = Date(timeIntervalSince1970: 1_000)
        // Before any scan, never skip.
        #expect(!policy.shouldSkipSessionPass(reason: .fileChange, onlyBookkeepingFiles: true,
                                              containsClaudeStateFile: true, fingerprint: "fp1"))
        policy.didScan(fingerprint: "fp1", at: t0)

        // Unchanged Claude bookkeeping burst skips the full session walk.
        #expect(policy.shouldSkipSessionPass(reason: .fileChange, onlyBookkeepingFiles: true,
                                             containsClaudeStateFile: true, fingerprint: "fp1"))
        // Managed sync/staging bookkeeping burst without ~/.claude.json also skips the full session walk.
        #expect(policy.shouldSkipSessionPass(reason: .fileChange, onlyBookkeepingFiles: true,
                                             containsClaudeStateFile: false, fingerprint: nil))
        // Changed or unreadable Claude inventory fingerprint still runs full indexing.
        #expect(!policy.shouldSkipSessionPass(reason: .fileChange, onlyBookkeepingFiles: true,
                                              containsClaudeStateFile: true, fingerprint: "fp2"))
        #expect(!policy.shouldSkipSessionPass(reason: .fileChange, onlyBookkeepingFiles: true,
                                              containsClaudeStateFile: true, fingerprint: nil))
        // Mixed burst with non-bookkeeping files still runs full indexing.
        #expect(!policy.shouldSkipSessionPass(reason: .fileChange, onlyBookkeepingFiles: false,
                                              containsClaudeStateFile: true, fingerprint: "fp1"))
        // Manual, launch, permissionGranted, and timer refreshes never skip.
        for reason in [RefreshReason.manual, .launch, .permissionGranted, .timer] {
            #expect(!policy.shouldSkipSessionPass(reason: reason, onlyBookkeepingFiles: true,
                                                  containsClaudeStateFile: true, fingerprint: "fp1"))
        }
    }

    @Test func currentVerifiedBuildsRaiseZeroStaleDoctorFindings() {
        let agents: [AgentStatus] = [
            AgentStatus(kind: .claude, homeExists: true, cliPath: "/opt/homebrew/bin/claude", version: "2.1.331", homePath: "/.claude", dataSizeBytes: 0, lastActivity: nil),
            AgentStatus(kind: .codex, homeExists: true, cliPath: "/usr/local/bin/codex", version: "0.172.0", homePath: "/.codex", dataSizeBytes: 0, lastActivity: nil),
            AgentStatus(kind: .antigravity, homeExists: true, cliPath: "/Users/ana/.local/bin/agy", version: "1.5.21", homePath: "/.gemini", dataSizeBytes: 0, lastActivity: nil),
        ]
        #expect(VerifiedVersions.findings(agents: agents, sessions: []).isEmpty)
        let appOnly = [AgentStatus(kind: .antigravity, homeExists: true, cliPath: "/Applications/Antigravity.app", version: "2.36.0", homePath: "/.gemini", dataSizeBytes: 0, lastActivity: nil)]
        #expect(VerifiedVersions.findings(agents: appOnly, sessions: []).isEmpty)
    }
}
