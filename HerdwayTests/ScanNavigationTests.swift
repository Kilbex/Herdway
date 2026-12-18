import AppKit
import Combine
import Observation
import SwiftUI
import Testing
@testable import Herdway

/// Holds only a background worker; the main actor must remain available to change routes and requests.
private final class ScanPreparationGate: @unchecked Sendable {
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

@MainActor @Suite(.sandboxedWrites, .serialized)
struct ScanNavigationTests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition(), "The fixture did not reach the expected state")
    }

    @Test func backgroundPreparationKeepsNavigationAvailableAndOnlyNewestRequestRuns() async throws {
        let model = AppModel(), cache = PreparedViewData<Int, Int>(), gate = ScanPreparationGate()
        defer { gate.release() }
        await cache.prepare(key: 0) { 0 }
        let first = Task { await cache.prepare(key: 1) { #expect(!Thread.isMainThread); gate.hold(); return 1 } }
        try await waitUntil { gate.hasEntered }
        let skipped = Shell.OnceFlag()
        let second = Task { await cache.prepare(key: 2) { _ = skipped.claim(); return 2 } }
        try await waitUntil { cache.requestedKey == 2 }
        let third = Task { await cache.prepare(key: 3) { 3 } }
        try await waitUntil { cache.requestedKey == 3 }
        model.navigate(to: .projects)
        #expect(model.sectionRequest == .projects)
        #expect(cache.entry?.value == 0 && cache.isPreparing)
        gate.release()
        await first.value; await second.value; await third.value
        #expect(cache.entry?.key == 3 && cache.entry?.value == 3)
        #expect(!cache.isPreparing)
        #expect(skipped.claim(), "A cancelled queued request must never start its calculation")
        await cache.prepare(key: 3) { Issue.record("Navigation back should reuse the prepared result"); return 99 }
        #expect(cache.entry?.value == 3)
    }

    @Test func leavingDuringPreparationPreservesLastAnswerAndAllowsRetry() async throws {
        let cache = PreparedViewData<Int, Int>(), gate = ScanPreparationGate()
        defer { gate.release() }
        await cache.prepare(key: 1) { 10 }
        let pending = Task { await cache.prepare(key: 2) { gate.hold(); return 20 } }
        try await waitUntil { gate.hasEntered }
        pending.cancel()
        cache.cancel()
        gate.release()
        await pending.value
        #expect(cache.entry?.key == 1 && !cache.isPreparing)
        await cache.prepare(key: 2) { 21 }
        #expect(cache.entry?.value == 21)
    }

    @Test func sessionSnapshotPublishesCoherentDataWithoutWorkspaceBroadcasts() async {
        let model = AppModel()
        var broadcasts = 0
        let subscription = model.objectWillChange.sink { broadcasts += 1 }
        let observed = Shell.OnceFlag()
        withObservationTracking { _ = model.sessions; _ = model.historyCoverage; _ = model.agentTallies }
            onChange: { _ = observed.claim() }
        let index = ScanInteractionResourceTests.index(count: 120)
        #expect(await model.publishSessionIndex(index, revision: 1))
        #expect(broadcasts == 0)
        #expect(!observed.claim())
        #expect(model.sessions.sessions.count == model.tally(for: .claude).records)
        #expect(model.sessionIndexRevision == 1)
        #expect(model.sessionState.snapshot.presentation.projectOptions.count == 40)
        withExtendedLifetime(subscription) {}
    }

    @Test func cancelledQueuedTimelineNeverReadsOrPopulatesTheCache() async throws {
        let executor = PresentationExecutor(), gate = ScanPreparationGate()
        defer { gate.release() }
        let occupied = Task.detached { try await executor.run { gate.hold() } }
        try await waitUntil { gate.hasEntered }
        let directory = TestSandbox.tempDirectory("queued-timeline")
        let store = TimelineStore(disk: TimelineCache(directory: directory), readExecutor: executor)
        let record = ScanInteractionResourceTests.index(count: 1).sessions[0]
        let load = Task { try await store.load(record, key: "cancelled", calibration: ToolTokenCalibration()) }
        try await waitUntil { store.pendingReadCount == 1 }
        load.cancel()
        gate.release()
        _ = try await occupied.value
        if case .failure(let error) = await load.result { #expect(error is CancellationError) }
        else { Issue.record("A cancelled selection must not receive a result") }
        #expect(store.pendingReadCount == 0 && store.built.isEmpty)
    }

    @Test func cancellingOneTimelineCallerDoesNotCancelAnotherCaller() async throws {
        let executor = PresentationExecutor(), gate = ScanPreparationGate()
        defer { gate.release() }
        let occupied = Task.detached { try await executor.run { gate.hold() } }
        try await waitUntil { gate.hasEntered }
        let directory = TestSandbox.tempDirectory("shared-timeline")
        let store = TimelineStore(disk: TimelineCache(directory: directory), readExecutor: executor)
        let record = ScanInteractionResourceTests.index(count: 1).sessions[0]
        let first = Task { try await store.load(record, key: "shared", calibration: ToolTokenCalibration()) }
        try await waitUntil { store.pendingReadCount == 1 }
        var joined = false
        let second = Task { joined = true; return try await store.load(record, key: "shared", calibration: ToolTokenCalibration()) }
        try await waitUntil { joined }
        first.cancel()
        gate.release()
        _ = try await occupied.value
        let answer = try await second.value
        #expect(answer.timeline.recordID == record.id)
        #expect(store.pendingReadCount == 0 && store.built["shared"] != nil)
        if case .failure(let error) = await first.result { #expect(error is CancellationError) }
        else { Issue.record("The cancelled caller must discard the shared result") }
    }

    @Test func projectsPrepareBoundedRecentListsAndNormalizePaths() {
        var records = ScanInteractionResourceTests.index(count: 60).sessions
        for i in records.indices { records[i].projectPath = i.isMultiple(of: 2) ? "/fixture/project/" : "/fixture/./project" }
        records[12].parentSessionId = records[0].sessionId
        let result = ProjectSessionSummary.build(records)
        #expect(result.count == 1)
        #expect(result["/fixture/project"]?.recent.map(\.id) == Array(records.prefix(12)).map(\.id))
        #expect(result["/fixture/project"]?.spawned == 1)
    }

    @Test func sessionQueriesMatchExistingFiltersSortsScopesAndChipCounts() throws {
        var index = ScanInteractionResourceTests.index(count: 160)
        for i in index.sessions.indices where i.isMultiple(of: 3) { index.sessions[i].commandCounts = ["gitPushForce": 1] }
        let prepared = SessionPresentation.build(.init(index: index, removed: [], git: GitSnapshot()))
        let snapshot = SessionState.Snapshot(index: index, presentation: prepared, revision: 1)
        for query in [SessionQuery(), SessionQuery(search: "conversation 1"),
                      SessionQuery(project: .folder("/fixture/project-1")),
                      SessionQuery(agent: .codex), SessionQuery(chip: .commandsWorthALook),
                      SessionQuery(exact: .init(ids: Set(index.sessions.prefix(8).map(\.id)), label: "Fixture", includeDescendants: false))] {
            let key = SessionListPresentation.Key(version: 1, query: query)
            let value = try SessionListPresentation.build(.init(key: key, snapshot: snapshot, findings: [:]))
            let chipIDs = query.chip.map { prepared.facts.chipMatches[$0] ?? [] }
            let allowed = chipIDs.map { ids in query.exact.map { ids.intersection($0.ids) } ?? ids } ?? query.exact?.ids
            let expected = SessionsView.rowSet(index.sessions, search: query.search, agent: query.agent,
                                               hideChildRuns: query.hideChildRuns, showEmpty: query.showEmpty,
                                               sortOrder: query.sortOrder, allowed: allowed, scope: query.project)
            #expect(value.rows == expected)
            for chip in SessionChip.allCases {
                let ids = prepared.facts.chipMatches[chip] ?? []
                let allowed = query.exact.map { ids.intersection($0.ids) } ?? ids
                let count = SessionsView.rowSet(index.sessions, search: query.search, agent: query.agent,
                                                hideChildRuns: true, showEmpty: true, sortOrder: [], allowed: allowed, scope: query.project).rows.count
                #expect(value.chips[chip] == count)
            }
        }
    }

    @Test func sameCountPublicationReplacesRowsAndNavigationDoesNotClearSelectionWhilePreparing() async throws {
        let model = AppModel()
        var index = ScanInteractionResourceTests.index(count: 120)
        #expect(await model.publishSessionIndex(index, revision: 1))
        model.sessionSelection = index.sessions[0].id
        let root = SessionsView().environmentObject(model)
        let (window, host) = RightClick.host(root, size: NSSize(width: 1_100, height: 800))
        defer { window.close() }
        #expect(model.sessionSelection == index.sessions[0].id)
        try await waitUntil { model.sessionList.entry != nil }
        let previousVersion = model.sessionState.version
        index.sessions[0].title = "Revised while scanning"
        model.isRefreshing = true
        #expect(await model.publishSessionIndex(index, revision: 2))
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if model.sessionList.entry?.key.version == model.sessionState.version { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.sessionState.version > previousVersion)
        #expect(model.sessionList.entry?.value.rows.rows.first { $0.id == index.sessions[0].id }?.title == "Revised while scanning")
        #expect(model.sessionSelection == index.sessions[0].id)
        if let output = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "sessions-during-scan.png"))
        }
    }
}
