import AppKit
import Combine
import Observation
import SwiftUI
import Testing
@testable import Herdway

@MainActor @Suite(.sandboxedWrites, .serialized)
struct SmoothnessTests {
    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var entered = false
        private var released = false
        var hasEntered: Bool { condition.lock(); defer { condition.unlock() }; return entered }
        func hold() {
            condition.lock()
            entered = true
            while !released { condition.wait() }
            condition.unlock()
        }
        func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    }
    private final class LockedCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
    }
    private final class Counts { var clock = 0; var selection = 0; var inventory = 0 }
    private struct ClockReader: View {
        @EnvironmentObject var model: AppModel
        let counts: Counts
        var body: some View {
            counts.clock += 1
            return Text(String(model.quotaDisplayDate.timeIntervalSince1970))
        }
    }
    private struct SelectionReader: View {
        @EnvironmentObject var model: AppModel
        let counts: Counts
        var body: some View {
            counts.selection += 1
            return Text(model.sessionSelection ?? "none")
                .onChange(of: model.sectionRequest) { _, next in
                    if next != nil { model.sectionRequest = nil }
                }
        }
    }
    private struct InventoryReader: View {
        @EnvironmentObject var model: AppModel
        let counts: Counts
        var body: some View {
            counts.inventory += 1
            return Text(String(model.inventory.skills.count))
        }
    }

    @Test func nativeReadersReceiveTheirUpdatesWithoutRedrawingUnrelatedModules() async throws {
        let model = AppModel(), counts = Counts()
        let host = NSHostingView(rootView: VStack {
            ClockReader(counts: counts)
            SelectionReader(counts: counts)
            InventoryReader(counts: counts)
        }.environmentObject(model))
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await settle(host)
        let inventoryBefore = counts.inventory, clockBefore = counts.clock, selectionBefore = counts.selection
        var broadcasts = 0
        let subscription = model.objectWillChange.sink { broadcasts += 1 }
        for i in 1...4 {
            model.quotaDisplayDate = Date(timeIntervalSince1970: Double(i * 30))
            model.quota.readAt = model.quotaDisplayDate
            model.rebuildVerdict()
            model.sessionSelection = "fixture-\(i)"
            model.capabilityBrowser.searches[.skills] = "skill \(i)"
            model.isRefreshing.toggle()
            model.navigate(to: .projects)
            try await settle(host)
            #expect(model.sectionRequest == nil, "Native onChange must consume routes through scoped observation")
        }
        #expect(broadcasts == 0)
        #expect(counts.inventory == inventoryBefore)
        #expect(counts.clock > clockBefore && counts.selection > selectionBefore)
        // Ordinary inventory publications still reach the same EnvironmentObject readers.
        model.inventory.scannedAt = Date()
        try await settle(host)
        #expect(broadcasts == 1 && counts.inventory > inventoryBefore)
        withExtendedLifetime(subscription) {}
    }

    @Test func nestedBindingsAndRepeatedNoticesStayObservable() {
        let model = AppModel()
        let queryChanged = Shell.OnceFlag(), browserChanged = Shell.OnceFlag(), noticeChanged = Shell.OnceFlag()
        withObservationTracking { _ = model.sessionQuery.search } onChange: { _ = queryChanged.claim() }
        withObservationTracking { _ = model.capabilityBrowser.selections } onChange: { _ = browserChanged.claim() }
        let query = Binding(get: { model.sessionQuery.search }, set: { model.sessionQuery.search = $0 })
        query.wrappedValue = "review"
        model.capabilityBrowser.selections[.skills] = "fixture"
        #expect(!queryChanged.claim() && !browserChanged.claim())
        model.actionNotice = "Copied"
        let serial = model.noticeSerial
        withObservationTracking { _ = model.noticeSerial } onChange: { _ = noticeChanged.claim() }
        model.actionNotice = "Copied"
        #expect(model.noticeSerial == serial + 1 && !noticeChanged.claim())
    }

    @Test func liveDiagnosisRunsOffMainAndCannotOverwriteANewerPublication() async throws {
        let model = AppModel(), gate = Gate()
        defer { gate.release() }
        let stale = DoctorFinding(id: "stale", severity: .medium, category: .performance, agent: .claude,
                                  title: "Old result", detail: "", evidence: [], paths: [], fixes: [])
        var newer = stale
        newer.id = "newer"
        let task = Task {
            await model.refreshLiveFindings { _, _, _, _ in
                #expect(!Thread.isMainThread)
                gate.hold()
                return [stale]
            }
        }
        for _ in 0..<200 where !gate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.hasEntered)
        model.navigate(to: .sessions)
        #expect(model.sectionRequest == .sessions)
        model.findings = [newer]
        gate.release()
        await task.value
        #expect(model.findings == [newer])
    }

    @Test(arguments: ["opt-out", "inventory-change"])
    func automaticBenchCandidateResolutionYieldsAndRejectsObsoleteWork(_ interruption: String) async throws {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("bench-candidate-snapshot"))!
        let preferences = Preferences(defaults: defaults)
        preferences.firstLaunchDone = true
        preferences.autoBenchStdio = true
        let model = AppModel(preferences: preferences), gate = Gate()
        defer { gate.release() }
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": "/usr/bin/true"]),
                                       agent: .codex, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/fixture/config.toml", enabled: true, enabledReason: nil)
        model.inventory.mcpServers = [server]
        model.benchCandidatesBuilder = { inventory, _ in
            #expect(!Thread.isMainThread)
            gate.hold()
            return CapabilityResolver.benchCandidates(in: inventory)
        }
        var starts = 0
        model.benchRunner = { server, _, _ in
            starts += 1
            return MCPBenchResult(serverId: server.id, date: Date(), ok: true, initializeMs: 1,
                                  toolsListMs: 0, totalMs: 1, toolCount: 0, resourceCount: 0,
                                  promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
                                  tools: [], stderrTail: "")
        }
        let task = Task { await model.autoBenchIfNeeded() }
        for _ in 0..<200 where !gate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.hasEntered)
        model.navigate(to: .sessions)
        #expect(model.sectionRequest == .sessions)
        if interruption == "opt-out" { preferences.autoBenchStdio = false }
        else { model.inventory.mcpServers = [] }
        gate.release()
        await task.value
        #expect(starts == 0)
    }

    @Test(arguments: ["opt-out", "scan", "inventory-change"])
    func automaticBenchRevalidatesAfterSuspendedPreflight(_ interruption: String) async throws {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("bench-preflight-snapshot"))!
        let preferences = Preferences(defaults: defaults)
        preferences.firstLaunchDone = true
        preferences.autoBenchStdio = true
        let model = AppModel(preferences: preferences), gate = Gate(), calls = LockedCounter()
        defer { gate.release() }
        let server = MCPScanner.record(name: "fixture", fields: MCPFields(json: ["command": "/usr/bin/true"]),
                                       agent: .codex, scope: .user, projectPath: nil, pluginId: nil,
                                       sourceFile: "/fixture/config.toml", enabled: true, enabledReason: nil)
        model.inventory.mcpServers = [server]
        model.benchCandidatesBuilder = { inventory, _ in
            if calls.next() == 2 { gate.hold() }
            return CapabilityResolver.benchCandidates(in: inventory)
        }
        var starts = 0
        model.benchRunner = { server, _, _ in
            starts += 1
            return MCPBenchResult(serverId: server.id, date: Date(), ok: true, initializeMs: 1,
                                  toolsListMs: 0, totalMs: 1, toolCount: 0, resourceCount: 0,
                                  promptCount: 0, schemaBytes: 0, schemaTokensEstimate: 0,
                                  tools: [], stderrTail: "")
        }
        let task = Task { await model.autoBenchIfNeeded() }
        for _ in 0..<200 where !gate.hasEntered { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.hasEntered && model.isBenching)
        switch interruption {
        case "opt-out": preferences.autoBenchStdio = false
        case "scan": model.isRefreshing = true
        default: model.inventory.mcpServers = []
        }
        gate.release()
        await task.value
        #expect(starts == 0 && !model.isBenching)
    }

    @Test func attributionReusesOnlyMatchingSnapshotsAndWindowBoundaries() {
        let model = AppModel()
        var index = ScanInteractionResourceTests.index(count: 4)
        model.sessions = index
        var quota = window()
        let first = model.burn(in: quota)
        #expect(first.tokenTotal == 400)
        quota.usedPercent = 80
        quota.fetchedAt = Date()
        quota.label = "same period"
        #expect(model.burn(in: quota).rows.map(\.session.id) == first.rows.map(\.session.id))
        #expect(model.quotaAttribution.count == 1)
        // Same record count, changed content: the session snapshot's version must invalidate the cache.
        index.sessions[0].usage.input = 500
        model.sessions = index
        #expect(model.burn(in: quota).tokenTotal == 800)
        quota.resetsAt = Date().addingTimeInterval(20 * 86_400)
        #expect(model.burn(in: quota).isEmpty)
        quota.agent = .codex
        #expect(model.burn(in: quota).isEmpty)
        quota.resetsAt = nil
        #expect(!model.burn(in: quota).windowStartKnown)
    }

    @Test func attributionCacheIsBoundedAndDoesNotRebuildForDisplayChanges() {
        let cache = QuotaAttributionCache(), records = ScanInteractionResourceTests.index(count: 2).sessions
        var quota = window(), builds = 0
        func read(_ version: UInt64 = 1) -> QuotaBurn {
            cache.value(version: version, records: records, window: quota) { records, window in
                builds += 1
                return QuotaBurn.build(sessions: records, in: window)
            }
        }
        for i in 0..<20 { quota.usedPercent = Double(i); #expect(read().tokenTotal == 200) }
        #expect(builds == 1)
        for i in 0..<(QuotaAttributionCache.capacity + 4) {
            quota.resetsAt = Date(timeIntervalSince1970: Double(i * 86_400))
            _ = read()
            #expect(cache.count <= QuotaAttributionCache.capacity)
        }
        _ = read(2)
        #expect(cache.count == 1)
    }

    @Test func inventoryRowsInvalidateForFiltersContextAndSameCountPublications() {
        let model = AppModel()
        func server(_ name: String, project: String? = nil) -> MCPServerRecord {
            MCPScanner.record(name: name, fields: MCPFields(json: ["command": "/usr/bin/true"]), agent: .cursor,
                              scope: project == nil ? .user : .project, projectPath: project, pluginId: nil,
                              sourceFile: (project ?? "/fixture") + "/mcp.json", enabled: true, enabledReason: nil)
        }
        model.inventory.mcpServers = [server("lookup"), server("local", project: "/fixture/project")]
        for context in [CapabilityContext.all, .user, .project("/fixture/project")] {
            model.capabilityContext = context
            for agent in [AgentKind?.none, .some(.cursor), .some(.claude)] {
                model.capabilityBrowser.agent = agent
                for filter in CapabilityListFilter.allCases {
                    model.capabilityBrowser.filters[.mcp] = filter
                    for search in ["", "lookup", "missing"] {
                        model.capabilityBrowser.searches[.mcp] = search
                        let expected = model.inventory.mcpRows(browser: model.capabilityBrowser, context: context)
                        #expect(model.capabilityMCPRows == expected)
                        #expect(model.capabilityCount(.mcp) == expected.count)
                    }
                }
            }
        }
        model.capabilityBrowser = CapabilityBrowserState()
        model.capabilityContext = .all
        model.capabilityBrowser.selections[.mcp] = model.inventory.mcpServers[0].id
        #expect(model.capabilityCount(.mcp) == 2)
        model.inventory.mcpServers[0].name = "changed"
        #expect(model.capabilityMCPRows.first?.server.name == "changed")
        model.capabilityBrowser.searches[.mcp] = "missing"
        #expect(model.capabilityCount(.mcp) == 0)
    }

    private func window() -> QuotaWindow {
        let now = Date()
        return QuotaWindow(agent: .claude, label: "7-day", usedPercent: 40,
                           resetsAt: now.addingTimeInterval(86_400), windowSeconds: 7 * 86_400,
                           fetchedAt: now, plan: nil, source: "/fixture/quota", note: nil)
    }

    private func settle(_ host: NSView) async throws {
        try await Task.sleep(for: .milliseconds(30))
        host.layoutSubtreeIfNeeded()
    }
}
