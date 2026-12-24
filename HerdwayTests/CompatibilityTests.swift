import Testing
import SwiftUI
import AppKit
import Combine
import Observation
@testable import Herdway

@MainActor
@Suite(.sandboxedWrites)
struct CompatibilityTests {
    @Test func aDamagedPreferenceKeepsOtherSavedChoices() {
        let defaults = TestDefaults.make("damaged-preferences")
        defaults.set(Data("""
        {"sessionHistoryDays":1e300,"runtimeSampleInterval":"invalid","firstLaunchDone":true,
         "weeklyUpdateChecks":false,"autoBenchStdio":false,"menuBarStyle":"detailed"}
        """.utf8), forKey: Preferences.key)
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.sessionHistoryDays == 90 && preferences.runtimeSampleInterval == 2)
        #expect(preferences.firstLaunchDone && preferences.weeklyUpdateChecks == false)
        #expect(!preferences.autoBenchStdio && preferences.menuBarStyle == .detailed)

        preferences.showEstimatedCosts = false
        let restored = Preferences(defaults: defaults)
        #expect(!restored.showEstimatedCosts && !restored.autoBenchStdio && restored.firstLaunchDone)
    }

    @Test func nestedPreferencesNotifyTheExistingRootModel() {
        let suite = "herdway.compatibility.\(UUID().uuidString)"
        let defaults = TestDefaults.make(domain: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = Preferences(defaults: defaults)
        let model = AppModel(preferences: prefs)
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        prefs.showEstimatedCosts.toggle()
        prefs.menuBarStyle = .detailed
        #expect(changes == 2)
        #expect(model.preferences.showEstimatedCosts == false)
        #expect(Preferences(defaults: defaults).menuBarStyle == .detailed)
        withExtendedLifetime(subscription) {}
    }

    @Test func mutationsInsideQuotaValuesReachScopedObservers() {
        let model = AppModel()
        let changed = Shell.OnceFlag()
        withObservationTracking { _ = model.quota.windows.count } onChange: { _ = changed.claim() }
        model.quota.windows.append(QuotaWindow(agent: .claude, label: "5-hour", usedPercent: 20,
                                              resetsAt: nil, windowSeconds: 18000, fetchedAt: nil,
                                              plan: nil, source: "/fixture/quota", note: nil))
        #expect(model.quota.windows.count == 1)
        #expect(!changed.claim())
    }

    @Test func processSamplesUpdateLiveViewsWithoutInvalidatingTheRoot() {
        let model = AppModel()
        var rootChanges = 0
        var sampleDate: Date?
        let root = model.objectWillChange.sink { rootChanges += 1 }
        let runtime = model.runtimeUpdates.sink { sampleDate = $0.sampledAt }
        let date = Date(timeIntervalSince1970: 1234)
        model.runtime.sampledAt = date
        #expect(sampleDate == date)
        #expect(model.runtime.sampledAt == date)
        #expect(rootChanges == 0)
        withExtendedLifetime((root, runtime)) {}
    }

    @Test func searchRequestsAreDeliveredWithoutObservation() {
        var requests = 0
        let subscription = SearchFocus.shared.$requests.dropFirst().sink { _ in requests += 1 }
        SearchFocus.shared.request()
        SearchFocus.shared.request()
        #expect(requests == 2)
        withExtendedLifetime(subscription) {}
    }

    @Test func updateWindowDisablesRestoration() {
        let host = NSHostingView(rootView: Text("Updates").background(HerdwayNonRestoringWindow()))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 540),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = true
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(window.isRestorable == false)
        window.close()
    }

    private struct ChangeProbe: View {
        let value: Int
        let related: String
        let record: (Int, String) -> Void
        var body: some View {
            Color.clear.onChange(of: value, initial: true) { _, next in record(next, related) }
        }
    }

    /// A change callback reads the view it belongs to now, not the one that registered it, and `initial` runs once.
    @Test func changeCallbacksUseTheCurrentViewAndDoNotRepeatInitialWork() async throws {
        var received: [(Int, String)] = []
        let record: (Int, String) -> Void = { received.append(($0, $1)) }
        let host = NSHostingView(rootView: ChangeProbe(value: 0, related: "before", record: record))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(30))
        host.rootView = ChangeProbe(value: 0, related: "after", record: record)
        try await Task.sleep(for: .milliseconds(30))
        #expect(received.count == 1)
        host.rootView = ChangeProbe(value: 1, related: "current", record: record)
        try await Task.sleep(for: .milliseconds(30))
        #expect(received.map { $0.0 } == [0, 1])
        #expect(received.map { $0.1 } == ["before", "current"])
    }

    @Test func programmaticSettingsRequestsUseTheSceneActionAndSelectTheRightTab() {
        let model = AppModel()
        var opened: [SettingsTab] = []
        model.settingsOpener = { [weak model] in
            if let tab = model?.settingsTab { opened.append(tab) }
        }
        model.openBackupsSettings()
        model.openSettings()
        #expect(opened == [.backups, .general])
        model.openSettings(pane: .scans)
        #expect(model.generalPane == .scans && model.settingsTab == .general)
        model.openProjectMemory()
        #expect(model.sectionRequest == .projects && model.projectPage == .memory)
    }

    @Test func verifiedVersionsChecksAllAntigravitySurfacesAndIDESurfaceNames() throws {
        #expect(VerifiedVersions.entry(for: .antigravity, cliPath: "Antigravity")?.version == "2.36.0")
        #expect(VerifiedVersions.entry(for: .antigravity, cliPath: "Antigravity IDE")?.version == "2.36.0")
        #expect(VerifiedVersions.entry(for: .antigravity, cliPath: "/Applications/Antigravity IDE.app")?.version == "2.36.0")

        // When both `agy` (verified) and `Antigravity` (newer) are installed, the app update must not be missed.
        let newerAppAlongsideAgy = AgentStatus(
            kind: .antigravity, homeExists: true, cliPath: "/Users/ana/.local/bin/agy", version: "1.5.21",
            homePath: "/.gemini/config", dataSizeBytes: 0, lastActivity: nil,
            surfaceVersions: ["agy": "1.5.21", "Antigravity": "2.40.0"]
        )
        let appFindings = VerifiedVersions.findings(agents: [newerAppAlongsideAgy], sessions: [])
        let appFinding = try #require(appFindings.first)
        #expect(appFinding.id == "version.unverified.antigravity")
        #expect(appFinding.title.contains("2.36.0"))
        #expect(appFinding.detail.contains("Antigravity is 2.40.0"))
        #expect(!appFinding.detail.contains("1.5.21"))

        // Verified Antigravity IDE app (2.36.0) must not false-positive against `agy` (1.5.21).
        let verifiedIDEFallback = AgentStatus(
            kind: .antigravity, homeExists: true, cliPath: "/Applications/Antigravity IDE.app", version: "2.36.0",
            homePath: "/.gemini/config", dataSizeBytes: 0, lastActivity: nil, surfaceVersions: nil
        )
        let verifiedIDESurface = AgentStatus(
            kind: .antigravity, homeExists: true, cliPath: "/Applications/Antigravity IDE.app", version: "2.36.0",
            homePath: "/.gemini/config", dataSizeBytes: 0, lastActivity: nil,
            surfaceVersions: ["Antigravity IDE": "2.36.0"]
        )
        #expect(VerifiedVersions.findings(agents: [verifiedIDEFallback], sessions: []).isEmpty)
        #expect(VerifiedVersions.findings(agents: [verifiedIDESurface], sessions: []).isEmpty)

        // Both surfaces newer produces one combined finding naming both builds and baselines.
        let bothNewer = AgentStatus(
            kind: .antigravity, homeExists: true, cliPath: "/Users/ana/.local/bin/agy", version: "1.6.0",
            homePath: "/.gemini/config", dataSizeBytes: 0, lastActivity: nil,
            surfaceVersions: ["agy": "1.6.0", "Antigravity": "2.40.0"]
        )
        let combined = try #require(VerifiedVersions.findings(agents: [bothNewer], sessions: []).first)
        #expect(combined.detail.contains("Antigravity is 2.40.0"))
        #expect(combined.detail.contains("agy is 1.6.0"))
        #expect(combined.title.contains("2.36.0") && combined.title.contains("1.5.21"))

        // Unparseable "installed" values or unused installs (homeExists == false) raise no findings.
        let unparseable = AgentStatus(
            kind: .antigravity, homeExists: true, cliPath: "/Users/ana/.local/bin/agy", version: "1.5.21",
            homePath: "/.gemini/config", dataSizeBytes: 0, lastActivity: nil,
            surfaceVersions: ["agy": "1.5.21", "Antigravity": "installed"]
        )
        let unused = AgentStatus(
            kind: .antigravity, homeExists: false, cliPath: "/Users/ana/.local/bin/agy", version: "1.5.21",
            homePath: "/.gemini/config", dataSizeBytes: 0, lastActivity: nil,
            surfaceVersions: ["agy": "1.5.21", "Antigravity": "2.40.0"]
        )
        #expect(VerifiedVersions.findings(agents: [unparseable], sessions: []).isEmpty)
        #expect(VerifiedVersions.findings(agents: [unused], sessions: []).isEmpty)
    }
}
