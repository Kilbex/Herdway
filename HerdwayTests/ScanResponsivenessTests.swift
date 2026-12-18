import AppKit
import Combine
import Observation
import SwiftUI
import Testing
@testable import Herdway

private actor PresentationGate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var observers: [CheckedContinuation<Void, Never>] = []
    func suspend() async {
        await withCheckedContinuation { waiting = $0; observers.forEach { $0.resume() }; observers.removeAll() }
    }
    func whenSuspended() async {
        if waiting != nil { return }
        await withCheckedContinuation { observers.append($0) }
    }
    func release() { waiting?.resume(); waiting = nil }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct ScanResponsivenessTests {
    private func model() -> AppModel {
        AppModel(preferences: Preferences(defaults: MemoryDefaults(suiteName: TestSandbox.defaultsDomain("scan-interaction"))!))
    }

    @Test func progressDoesNotInvalidateTheWorkspaceButRemainsObservable() {
        let model = model()
        var workspaceUpdates = 0
        let subscription = model.objectWillChange.sink { workspaceUpdates += 1 }
        let observed = Shell.OnceFlag()
        withObservationTracking { _ = model.phases; _ = model.refreshStatus } onChange: { _ = observed.claim() }
        for i in 1...200 {
            model.phases[.sessions] = PhaseProgress(state: .running, detail: "Indexing (\(i)/200)…")
            model.refreshStatus = "Indexing (\(i)/200)…"
        }
        #expect(workspaceUpdates == 0)
        #expect(!observed.claim(), "The progress views still receive changes through Observation")
        let paletteChanged = Shell.OnceFlag()
        withObservationTracking { _ = model.showQuickNavigation } onChange: { _ = paletteChanged.claim() }
        model.showQuickNavigation = true
        #expect(!paletteChanged.claim())
        #expect(workspaceUpdates == 0)
        withExtendedLifetime(subscription) {}
    }

    @Test func lateProgressCannotReopenAFinishedPhaseOrOverwriteANewerScan() {
        let model = model()
        model.phases[.sessions] = .init(state: .running, detail: "Start")
        model.reportSessionProgress("Current", generation: 0)
        #expect(model.refreshStatus == "Current")
        model.reportSessionProgress("Wrong scan", generation: 1)
        #expect(model.refreshStatus == "Current")
        model.phases[.sessions] = .init(state: .done(1), detail: "Finished")
        model.reportSessionProgress("Late", generation: 0)
        #expect(model.phases[.sessions]?.state == .done(1))
        #expect(model.phases[.sessions]?.detail == "Finished")
    }

    @Test func navigationWorksWhileSummariesWaitAndNewerResultsWin() async {
        let model = model(), gate = PresentationGate()
        let old = ScanInteractionResourceTests.index(count: 3)
        model.sessions = old
        model.rebuildCoverage()
        let pending = Task {
            await model.publishSessionIndex(ScanInteractionResourceTests.index(count: 10), revision: 1) { input in
                await gate.suspend()
                return SessionPresentation.build(input)
            }
        }
        await gate.whenSuspended()
        model.navigate(to: .agents)
        model.showQuickNavigation = true
        #expect(model.sectionRequest == .agents && model.showQuickNavigation)
        #expect(model.sessions.sessions.count == 3 && model.tally(for: .claude).records == 3)
        #expect(await model.publishSessionIndex(ScanInteractionResourceTests.index(count: 6), revision: 2))
        await gate.release()
        #expect(await pending.value == false)
        #expect(model.sessions.sessions.count == 6 && model.tally(for: .claude).records == 6)
        #expect(model.sessionIndexRevision == 2)
    }

    @Test func cancellingPreparationPreservesTheVisibleSnapshot() async {
        let model = model(), gate = PresentationGate()
        let pending = Task {
            await model.publishSessionIndex(ScanInteractionResourceTests.index(count: 8), revision: 1) { input in
                await gate.suspend()
                return SessionPresentation.build(input)
            }
        }
        await gate.whenSuspended()
        pending.cancel()
        await gate.release()
        #expect(await pending.value == false)
        #expect(model.sessions.sessions.isEmpty && model.sessionIndexRevision == 0)
    }

    @Test func unchangedWorkNotePassAcknowledgesWithoutRebuildingThePublishedSnapshot() async {
        let model = model(), prepared = Shell.OnceFlag()
        let index = ScanInteractionResourceTests.index(count: 3)
        #expect(await model.publishSessionIndex(index, revision: 1))
        let version = model.sessionState.version
        let pass = SessionIndexer.Pass(index: index, revision: 1, refreshedWorkNoteIDs: [index.sessions[0].id])
        #expect(await model.publishWorkNotePass(pass) { input in
            _ = prepared.claim()
            return SessionPresentation.build(input)
        })
        #expect(prepared.claim(), "An already-published no-op pass must not prepare all history summaries")
        #expect(model.sessionState.version == version)
        #expect(model.sessions.sessions.count == 3 && model.sessionIndexRevision == 1)
    }

    @Test func unchangedWorkNotePassStillPublishesANewerAcceptedIndex() async {
        let model = model(), prepared = Shell.OnceFlag()
        #expect(await model.publishSessionIndex(ScanInteractionResourceTests.index(count: 3), revision: 1))
        let version = model.sessionState.version
        // The actor can accept an index whose first publication was cancelled. Its retry
        // reuses those rows without parsing again, but the UI still needs that newer revision.
        let pass = SessionIndexer.Pass(index: ScanInteractionResourceTests.index(count: 6), revision: 2)
        #expect(await model.publishWorkNotePass(pass) { input in
            _ = prepared.claim()
            return SessionPresentation.build(input)
        })
        #expect(!prepared.claim())
        #expect(model.sessionState.version == version + 1)
        #expect(model.sessions.sessions.count == 6 && model.tally(for: .claude).records == 6)
        #expect(model.sessionIndexRevision == 2)
    }

    @Test func unversionedWorkNotePassStillPreparesTheSnapshot() async {
        let model = model(), prepared = Shell.OnceFlag()
        let pass = SessionIndexer.Pass(index: ScanInteractionResourceTests.index(count: 3))
        #expect(await model.publishWorkNotePass(pass) { input in
            _ = prepared.claim()
            return SessionPresentation.build(input)
        })
        #expect(!prepared.claim())
        #expect(model.sessions.sessions.count == 3 && model.tally(for: .claude).records == 3)
        #expect(model.sessionIndexRevision == 0)
    }

    @Test func staleAndCancelledWorkNotePassesDoNotAcknowledgeOrPrepare() async {
        let model = model(), prepared = Shell.OnceFlag(), gate = PresentationGate()
        let index = ScanInteractionResourceTests.index(count: 3)
        #expect(await model.publishSessionIndex(index, revision: 2))
        let version = model.sessionState.version
        #expect(await model.publishWorkNotePass(.init(index: index, revision: 1)) { input in
            _ = prepared.claim()
            return SessionPresentation.build(input)
        } == false)
        let pending = Task {
            await gate.suspend()
            return await model.publishWorkNotePass(.init(index: index, revision: 2)) { input in
                _ = prepared.claim()
                return SessionPresentation.build(input)
            }
        }
        await gate.whenSuspended()
        pending.cancel()
        await gate.release()
        #expect(await pending.value == false)
        #expect(prepared.claim())
        #expect(model.sessionState.version == version && model.sessionIndexRevision == 2)
    }

    @Test func unchangedWorkNoteAcknowledgementDoesNotCancelANewerPublication() async {
        let model = model(), gate = PresentationGate(), prepared = Shell.OnceFlag()
        let index = ScanInteractionResourceTests.index(count: 3)
        #expect(await model.publishSessionIndex(index, revision: 1))
        let version = model.sessionState.version
        let pending = Task {
            await model.publishSessionIndex(ScanInteractionResourceTests.index(count: 6), revision: 2) { input in
                await gate.suspend()
                return SessionPresentation.build(input)
            }
        }
        await gate.whenSuspended()
        #expect(await model.publishWorkNotePass(.init(index: index, revision: 1)) { input in
            _ = prepared.claim()
            return SessionPresentation.build(input)
        })
        #expect(prepared.claim())
        #expect(model.sessionState.version == version)
        await gate.release()
        #expect(await pending.value)
        #expect(model.sessions.sessions.count == 6 && model.sessionIndexRevision == 2)
    }

    @Test func preparingAScanCannotRestoreADismissedOrResumedResult() async {
        for change in 0..<3 {
            let model = model(), gate = PresentationGate(), first = Shell.OnceFlag()
            let now = Date()
            var record = MemoryWorkflowTests().record("followup-race", path: "/fixture/project", agent: .codex,
                                                      surface: .codexTerminal, at: now.addingTimeInterval(-600))
            record.lastPromptAt = record.startedAt; record.lastTurnStartedAt = record.startedAt
            record.finishedEnding = TurnEnding(kind: .finished, at: now.addingTimeInterval(-300), record: 5)
            record.endedAt = record.finishedEnding?.at
            var index = SessionIndex(); index.sessions = [record]
            model.sessions = index; model.rebuildCoverage()
            #expect(model.notFollowedUp.count == 1)
            let pending = Task {
                await model.publishSessionIndex(index, revision: 1) { input in
                    if first.claim() { await gate.suspend() }
                    return SessionPresentation.build(input)
                }
            }
            await gate.whenSuspended()
            switch change {
            case 0: await model.dismissFollowup(record)
            case 1:
                var live = LiveSession(agent: record.agent, sessionId: record.sessionId, name: "Fixture",
                                       cwd: record.projectPath, status: "working", isProcessAlive: true)
                live.turn = LiveTurn(phase: .working, since: now)
                model.runtime.liveSessions = [live]
            default: model.preferences.liveFinishedMinutes = 10
            }
            await gate.release()
            #expect(await pending.value)
            #expect(model.notFollowedUp.isEmpty)
            #expect(model.recordedFacts.chipMatches[.notFollowedUp]?.isEmpty == true)
        }
    }

    @Test func previewReadsAreBoundedAndKeepEmptyMissingAndPromptStatesDistinct() async throws {
        let folder = TestSandbox.tempDirectory("file-preview")
        let file = folder.appending(path: "prompt.md")
        try Data("---\nname: Test\n---\n# A useful prompt\nHello".utf8).write(to: file)
        let prompt = await FilePreview.load(path: file.path, format: .prompt)
        #expect(prompt.text?.contains("name: Test") == false)
        #expect(prompt.blocks.contains(.heading(1, "A useful prompt")))
        try Data(repeating: 0x61, count: 500_000).write(to: file)
        let large = await FilePreview.load(path: file.path, format: .markdown)
        #expect(large.truncated && large.text?.utf8.count == 400_000)
        let script = await FilePreview.load(path: file.path, format: .script)
        #expect(script.truncated && script.text?.count == 20_000)
        try Data().write(to: file)
        #expect(await FilePreview.load(path: file.path, format: .markdown).text == "")
        #expect(await FilePreview.load(path: folder.appending(path: "absent").path, format: .markdown).text == nil)
    }

    @Test func changingPreviewSelectionNeverShowsThePreviousFileAsTheNewOne() async throws {
        let folder = TestSandbox.tempDirectory("preview-selection")
        let old = folder.appending(path: "old.md"), latest = folder.appending(path: "latest.md")
        try Data(String(repeating: "# Earlier selection\n\nOld paragraph\n\n", count: 12_000).utf8).write(to: old)
        try Data("# Your selected file\n\nReady to read.".utf8).write(to: latest)
        let (window, host) = RightClick.host(FilePreview(path: old.path), size: NSSize(width: 440, height: 360))
        defer { window.close() }
        #expect(AXTree.words(in: host).contains { $0.contains("Opening preview…") })
        try await Task.sleep(for: .milliseconds(10))
        host.rootView = FilePreview(path: latest.path)
        for _ in 0..<15 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(AXTree.contains("Your selected file", in: host))
        #expect(!AXTree.contains("Earlier selection", in: host))
    }

    @Test func scanDetailsRemainAccessibleAndUpdateWithoutWorkspaceNotifications() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let model = model()
            model.isRefreshing = true
            model.phases[.quota] = .init(state: .done(0.1), detail: "Quota read")
            model.phases[.permissions] = .init(state: .done(0.1), detail: "Folders checked")
            model.phases[.sessions] = .init(state: .running, detail: "Indexing Claude sessions (320/1,900)…")
            model.refreshStatus = "Indexing Claude sessions (320/1,900)…"
            let button = ScanStatusButton().environmentObject(model).preferredColorScheme(scheme)
            let (buttonWindow, buttonHost) = RightClick.host(button, size: NSSize(width: 44, height: 44))
            defer { buttonWindow.close() }
            for _ in 0..<4 { buttonHost.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(AXFrames.frame(of: "Scan details", in: buttonHost) != nil)
            let description = try #require(AXTree.describe("Scan details", in: buttonHost))
            #expect(description.role == NSAccessibility.Role.button.rawValue)
            #expect(description.value?.contains("2 of 11 steps complete") == true)

            let root = ScanProgressDetails().environmentObject(model).preferredColorScheme(scheme)
            let (window, host) = RightClick.host(root, size: NSSize(width: 360, height: 460))
            defer { window.close() }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(AXTree.contains("Gathering your workspace", in: host))
            #expect(AXTree.contains("Indexing Claude sessions (320/1,900)…", in: host))
            #expect(AXTree.words(in: host).contains { $0.contains("2 of 11 steps complete") })
            #expect(AXTree.contains("Quota, Complete", in: host))
            #expect(AXTree.contains("Sessions, In progress", in: host))
            var workspaceUpdates = 0
            let subscription = model.objectWillChange.sink { workspaceUpdates += 1 }
            model.phases[.sessions] = .init(state: .running, detail: "Indexing Codex threads…")
            model.refreshStatus = "Indexing Codex threads…"
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
            #expect(AXTree.contains("Indexing Codex threads…", in: host))
            #expect(workspaceUpdates == 0)
            withExtendedLifetime(subscription) {}
            if let path = ProcessInfo.processInfo.environment["HERDWAY_SCAN_REVIEW_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "scan-details-\(scheme).png"))
            }
        }
    }

    @Test func toolbarExposesLiveScanDetailsAndRestoresRefreshWhenScanEnds() async throws {
        let model = model()
        model.isRefreshing = true
        model.phases[.sessions] = .init(state: .running, detail: "Indexing sessions…")
        model.refreshStatus = "Indexing sessions…"
        let root = ContentView().environmentObject(model).defaultAppStorage(InMemoryDefaults())
            .frame(minWidth: 1_040, minHeight: 680)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: 1_040, height: 680),
                              styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.toolbarStyle = .unified
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<8 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        let toolbarRoot = try #require(window.contentView?.superview)
        #expect(AXTree.contains("Scanning local setup. You can keep exploring.", in: controller.view))
        let item = try #require(window.toolbar?.items.first { $0.label == "Scan details" })
        let itemView = try #require(item.view)
        let initial = try #require(AXTree.describe("Scan details", in: itemView))
        #expect(initial.value?.contains("Indexing sessions…") == true)
        // AppKit's toolbar proxy does not forward in-process AX presses; its hosted button does.
        #expect(AXTree.press("Scan details", in: itemView))
        model.phases[.sessions] = .init(state: .running, detail: "Indexing Codex threads…")
        model.refreshStatus = "Indexing Codex threads…"
        for _ in 0..<4 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        let updated = try #require(AXTree.describe("Scan details", in: itemView))
        #expect(updated.value?.contains("Indexing Codex threads…") == true)
        #expect(AXTree.contains("Scanning local setup. You can keep exploring.", in: controller.view))
        if let path = ProcessInfo.processInfo.environment["HERDWAY_SCAN_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "scan-toolbar.png"))
        }
        model.isRefreshing = false
        for _ in 0..<8 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        #expect(AXTree.contains("Refresh", in: toolbarRoot))
        #expect(!AXTree.contains("Scan details", in: toolbarRoot))
    }

    @Test func menuBarExposesScanDetailsAndRestoresRescanWhenFinished() async throws {
        let model = model()
        model.isRefreshing = true
        model.phases[.sessions] = .init(state: .running, detail: "Indexing sessions…")
        model.refreshStatus = "Indexing sessions…"
        var rescans = 0
        let root = MenuBarDashboard(now: Date(), openSection: { _ in }, openQuota: {},
                                    rescan: { rescans += 1 }, showingCacheInfo: .constant(false))
            .environmentObject(model)
        let (window, host) = RightClick.host(root, size: NSSize(width: 392, height: 600))
        defer { window.close() }
        window.orderFrontRegardless()
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        let button = try #require(AXTree.describe("Scan details", in: host))
        #expect(button.role == NSAccessibility.Role.button.rawValue)
        #expect(button.value?.contains("Indexing sessions…") == true)
        try #require(AXTree.press("Scan details", in: host))
        var details: NSView?
        for _ in 0..<50 where details == nil {
            details = NSApp.windows.first {
                $0 !== window && $0.isVisible && String(describing: type(of: $0)).contains("Popover")
                    && $0.contentView.map { AXTree.contains("Scan steps complete", in: $0) } == true
            }?.contentView
            if details == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let detailsView = try #require(details, "The menu-bar scan control must open the scan details popover")
        #expect(AXTree.words(in: detailsView).contains("Indexing sessions…"))
        model.isRefreshing = false
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(AXTree.press("Rescan local data", in: host))
        #expect(rescans == 1)
    }
}
