import AppKit
import SwiftUI
import Testing
@testable import Herdway

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct AppModelSessionDetailsTests {
    private func model(_ home: SessionDetailReadTests.Home) -> AppModel {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("details"))!
        var stored = Preferences.Stored()
        stored.checkGitForEdits = false
        stored.autoBenchStdio = false
        stored.notifyQuota = false
        stored.notifyLiveWaiting = false
        stored.notifyLiveFinished = false
        defaults.set(try! JSONEncoder().encode(stored), forKey: "herdway.preferences.v1")
        let model = AppModel(preferences: Preferences(defaults: defaults), sessionIndexer: home.indexer())
        model.finder = RecordingFinder()
        return model
    }

    private func seed(_ model: AppModel) async throws -> SessionRecord {
        let pass = await model.sessionIndexer.pass(previous: SessionIndex(), historyDays: 90, progress: { _ in })
        model.sessions = pass.index
        model.sessionIndexRevision = pass.revision
        model.rebuildCoverage()
        return try #require(model.sessions.record(id: "codex|parent"))
    }

    @Test func aSelectedReadPublishesItsFactsEverywhereWithoutAdvancingWholeIndexCoverage() async throws {
        if let expected = ProcessInfo.processInfo.environment["HERDWAY_TEST_HOME"] {
            #expect(FS.home.resolvingSymlinksInPath().path == URL(fileURLWithPath: expected).resolvingSymlinksInPath().path,
                    "The fixture runner must use its declared synthetic home")
        }
        let home = SessionDetailReadTests.Home(); try home.write(beforeCommand: SessionDetailReadTests.contextRecords)
        let model = model(home)
        let selected = try await seed(model)
        let scanAt = model.sessions.indexedAt
        let initialRevision = model.sessionIndexRevision
        #expect(model.editFacts.reportFiles[.codex] == nil)
        model.loadSessionDetails(for: selected)
        let job = try #require(model.sessionDetails.task)
        await job.value
        let loaded = try #require(model.sessions.record(id: selected.id))
        #expect(loaded.transcriptFullyParsed && loaded.filesChanged == 2)
        #expect(model.sessionDetails.state(for: loaded)?.phase == .loaded)
        #expect(model.sessionIndexRevision > initialRevision)
        #expect(model.sessions.indexedAt == scanAt && model.activity.indexedThrough == scanAt)
        #expect(model.editFacts.reportFiles[.codex] == 2)
        #expect(model.editFacts.projects["/work/app"]?.files == 2)
        #expect(model.recordedFacts.commandsByKind[.gitPushForce] == 1)
        #expect(model.sessions.sessions.count == 1)
        #expect(model.git.unavailable == nil || model.git.unavailable == .switchedOff)
        #expect(model.benchResults.isEmpty && model.runtime.processes.isEmpty)
        // Queued progress deliveries must not replace the terminal state after completion.
        for _ in 0..<3 { await Task.yield() }
        #expect(model.sessionDetails.state?.phase == .loaded)
    }

    @Test func aScanQueuesAndCoalescesTheReadAndCancelPreventsItsLaterStart() async throws {
        let home = SessionDetailReadTests.Home(); try home.write()
        let model = model(home)
        let selected = try await seed(model)
        let cacheBefore = try Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName))
        model.isRefreshing = true
        model.loadSessionDetails(for: selected)
        let generation = model.sessionDetails.generation
        model.loadSessionDetails(for: selected)
        #expect(model.sessionDetails.generation == generation)
        #expect(model.sessionDetails.state?.phase == .queued && model.sessionDetails.task == nil)
        model.cancelSessionDetails()
        model.isRefreshing = false
        model.startQueuedSessionDetails()
        #expect(model.sessionDetails.state?.phase == .cancelled && model.sessionDetails.task == nil)
        #expect(model.sessions.record(id: selected.id)?.transcriptFullyParsed == false)
        #expect(try Data(contentsOf: home.cache.appending(path: SessionIndexer.cacheFileName)) == cacheBefore)
    }

    @Test func aRefreshPausesTheOldJobAndResumesOnlyTheStillSelectedRequest() async throws {
        let home = SessionDetailReadTests.Home(); try home.write(paddingBytes: 2_000_000)
        let model = model(home)
        let selected = try await seed(model)
        model.loadSessionDetails(for: selected)
        let first = model.sessionDetails.task
        model.isRefreshing = true
        model.pauseSessionDetailsForRefresh()
        await first?.value
        #expect(model.sessionDetails.state?.phase == .queued)
        #expect(model.sessions.record(id: selected.id)?.transcriptFullyParsed == false)
        model.isRefreshing = false
        model.startQueuedSessionDetails()
        await model.sessionDetails.task?.value
        #expect(model.sessions.record(id: selected.id)?.filesChanged == 2)
        #expect(model.sessionDetails.state?.phase == .loaded)
    }

    @Test func leavingTheSelectedSessionCancelsItsQueuedReadButKeepingItDoesNot() async throws {
        let home = SessionDetailReadTests.Home(); try home.write()
        let model = model(home)
        let selected = try await seed(model)
        model.isRefreshing = true
        model.loadSessionDetails(for: selected)
        model.cancelSessionDetails(except: selected.id)
        #expect(model.sessionDetails.state?.phase == .queued)
        model.cancelSessionDetails(except: "codex|different")
        #expect(model.sessionDetails.state?.phase == .cancelled)
        #expect(model.sessionDetails.requestedID == nil)
    }

    /// The environment revision can arrive before the inspector receives its new session value. Keep the
    /// same hosting view alive through both updates so an early "not read" render cannot hide recovered files.
    @Test func theOpenInspectorShowsRecoveredFilesAfterTheEnvironmentUpdatesFirst() async throws {
        let home = SessionDetailReadTests.Home(); try home.write()
        let model = model(home)
        let selected = try await seed(model)
        func content(_ session: SessionRecord) -> some View {
            Form { ChangedSection(session: session) { _ in } }
                .formStyle(.grouped).environmentObject(model)
        }
        let (window, host) = RightClick.host(content(selected), size: NSSize(width: 420, height: 760))
        defer { window.close() }
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(AXTree.words(in: host).contains { $0.contains("File changes: not read in full") })

        // The model publishes the new index/revision while this child's session parameter is still partial.
        model.loadSessionDetails(for: selected)
        await model.sessionDetails.task?.value
        let loaded = try #require(model.sessions.record(id: selected.id))
        #expect(loaded.transcriptFullyParsed && loaded.filesChanged == 2)
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(AXTree.words(in: host).contains { $0.contains("File changes: not read in full") },
                "The original session parameter must render under the newly published environment first")

        // Updating the parameter must refresh the existing Changed section, including its retained @State.
        host.rootView = content(loaded)
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if AXTree.words(in: host).contains(where: { $0.hasPrefix("Sources/A.swift, ") }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let words = AXTree.words(in: host)
        #expect(words.contains { $0.hasPrefix("Sources/A.swift, created") }, "\(words)")
        #expect(words.contains { $0.hasPrefix("Sources/B.swift, edited") }, "\(words)")
        #expect(!words.contains { $0.contains("File changes: not read in full") })
    }

    @Test func detailStatesRenderAtTheNarrowConversationWidth() throws {
        let home = SessionDetailReadTests.Home()
        let model = model(home)
        var selected = ActivityFixtures.record("review", agent: .codex, at: Date(),
                                               transcript: "/saved/history/session.jsonl")
        selected.transcriptFullyParsed = false
        selected.transcriptBytes = 100_000_000
        let states: [(String, SessionDetailController.State?)] = [
            ("available", nil),
            ("reading", .init(sessionID: selected.id, phase: .reading, progress: .init(bytesRead: 38_000_000, totalBytes: 100_000_000))),
            ("failed", .init(sessionID: selected.id, phase: .failed, message: SessionDetailRead.Failure.unsupportedRecord(12345).message)),
            ("cancelled", .init(sessionID: selected.id, phase: .cancelled)),
            ("loaded", .init(sessionID: selected.id, phase: .loaded, readAt: Date()))
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, state) in states {
                model.sessionDetails.state = state
                var session = selected
                if name == "loaded" { session.transcriptFullyParsed = true; session.detailsReadAt = state?.readAt }
                let view = SessionDetailsView(controller: model.sessionDetails, session: session, showDetails: {})
                    .environmentObject(model).preferredColorScheme(scheme).background(HerdwayTheme.canvas)
                try renderForReview(view, size: NSSize(width: 447, height: 160), name: "session-details-\(name)-\(scheme)")
            }
        }
    }

    @Test func anOpenInspectorReadsNewlyRecoveredWordsWithoutAFileSizeChange() async throws {
        let home = SessionDetailReadTests.Home()
        let message = "Recovered diagnostic from the saved conversation"
        let error = #"{"type":"event_msg","payload":{"type":"task_complete","error":{"codex_error_info":"server_overloaded","message":"\#(message)"}}}"#
        try home.write(extra: Data(error.utf8))
        let model = model(home)
        let selected = try await seed(model)
        let (window, host) = RightClick.host(SessionInspector(session: selected).environmentObject(model),
                                            size: NSSize(width: 600, height: 2200))
        defer { window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }

        model.loadSessionDetails(for: selected)
        await model.sessionDetails.task?.value
        let loaded = try #require(model.sessions.record(id: selected.id))
        #expect(loaded.transcriptBytes == selected.transcriptBytes)
        #expect(RecordWords.load(loaded, positions: RecordWords.positions(for: loaded)).sentences.values.contains(message))
        host.rootView = SessionInspector(session: loaded).environmentObject(model)
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if AXTree.words(in: host).contains(where: { $0.contains(message) }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.words(in: host).contains { $0.contains(message) })
    }

    private actor Signal {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    @Test func rebuildAfterSessionDetailsDoesNotOverwriteNewerInventoryFromConcurrentScan() async throws {
        let home = SessionDetailReadTests.Home(); try home.write()
        let model = model(home)
        let selected = try await seed(model)
        let revision = model.sessionIndexRevision
        let started = Signal()
        let release = Signal()

        let rebuild = Task {
            await model.runSessionDetailRebuild(revision: revision, selectedID: selected.id) { _, existingInventory, _ in
                await started.open()
                await release.wait()
                return (UsageSignals(), existingInventory)
            }
        }
        await started.wait()

        // Simulate a bookkeeping-only scan replacing inventory while sessionIndexRevision stays unchanged.
        var newer = Inventory()
        newer.plugins = [PluginRecord(agent: .claude, identifier: "fresh@scan", name: "Fresh",
                                      enabled: true, sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0,
                                      hookCount: 0, mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])]
        model.inventory = newer
        #expect(model.sessionIndexRevision == revision)
        #expect(!model.isRefreshing)

        await release.open()
        await rebuild.value
        #expect(model.inventory.plugins.map(\.identifier) == ["fresh@scan"])
    }

    @Test func pauseSessionDetailsForRefreshCancelsInFlightRebuildAfterLoaded() async throws {
        let home = SessionDetailReadTests.Home(); try home.write()
        let model = model(home)
        let selected = try await seed(model)
        let revision = model.sessionIndexRevision
        let started = Signal()
        let release = Signal()

        var stale = Inventory()
        stale.plugins = [PluginRecord(agent: .claude, identifier: "stale@rebuild", name: "Stale",
                                      enabled: true, sizeBytes: 1, skillCount: 0, agentCount: 0, commandCount: 0,
                                      hookCount: 0, mcpServerCount: 0, usageCount: 0, isCached: true, issues: [])]
        let staleCopy = stale
        let rebuild = Task {
            await model.runSessionDetailRebuild(revision: revision, selectedID: selected.id) { _, _, _ in
                await started.open()
                await release.wait()
                return (UsageSignals(), staleCopy)
            }
        }
        await started.wait()
        #expect(model.sessionDetails.requestedID == nil)
        #expect(model.sessionDetails.rebuildTask != nil)

        model.pauseSessionDetailsForRefresh()
        #expect(model.sessionDetails.rebuildTask == nil)
        await release.open()
        await rebuild.value
        #expect(model.inventory.plugins.isEmpty)
    }
}
