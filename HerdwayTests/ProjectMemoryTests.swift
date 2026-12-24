import AppKit
import Foundation
import MemoPierKit
import MemoPierWire
import Testing
import SwiftUI
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct ProjectMemoryTests {
    @MainActor @Test func importFindsMovedNotesAndRequiresAnExplicitApproval() async throws {
        let (home, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        let folder = home.appending(path: ".claude/projects/-old-herdway/memory")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("Index".utf8).write(to: folder.appending(path: "MEMORY.md"))
        try Data("---\ndescription: Run the native fixture suite\n---\nVerified with tools/fixture_tests.sh".utf8)
            .write(to: folder.appending(path: "tests.md"))
        let found = try await client.importFolders(path: project.path)
        #expect(found.count == 1)
        #expect(found.first?.current == false)
        let report = try await client.importClaude(path: project.path, folders: [folder.path], publish: false)
        #expect(report["counts"]?["created"] == .number(1))
        let draft = try #require(try await client.memories(path: project.path, query: "", source: "").items.first)
        #expect(draft.state == "candidate")
        try await client.approve(path: project.path, item: draft)
        let approved = try #require(try await client.memories(path: project.path, query: "", source: "").items.first)
        #expect(approved.review == "user")
        #expect(approved.author == "claude-code")
        #expect(approved.version == draft.version + 1)
        let snapshot = try await client.snapshot(path: project.path)
        #expect(snapshot.usage?["recalls"] == .number(0))
        let controller = NSHostingController(rootView: ProjectMemoryImportView(path: project.path, client: client))
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 760, height: 590),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        controller.view.layoutSubtreeIfNeeded()
        let words = AXTree.words(in: controller.view)
        #expect(words.contains { $0.contains("Import from Claude Code") })
        #expect(words.contains { $0.contains("Use Command-click") })
        let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECT_MEMORY_REVIEW_DIR"].map { URL(fileURLWithPath: $0) } ?? TestSandbox.root
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(Snapshotter.capture(window)).write(to: output.appending(path: "project-memory-import.png"))
    }
    @MainActor @Test func disabledClaudeCardShowsReenableGuidance() async throws {
        let (home, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        let config: [String: Any] = ["projects": [project.path: ["disabledMcpServers": ["memopier"]]]]
        try JSONSerialization.data(withJSONObject: config).write(to: home.appending(path: ".claude.json"))
        let view = ScrollView { ProjectMemoryCard(path: project.path, exists: true, client: client, initiallyExpanded: true) }
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 700, height: 650),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            controller.view.layoutSubtreeIfNeeded()
            if AXTree.words(in: controller.view).contains(ProjectMemoryCard.disabledClaudeGuidance) { break }
        }
        #expect(AXTree.words(in: controller.view).contains(ProjectMemoryCard.disabledClaudeGuidance))
        #expect(try await client.snapshot(path: project.path).agents.first { $0.agent == .claudeCode }?.state == "disabled")
    }

    @Test func memoryExpiryRemainsAccurateAfterLoading() throws {
        let item = try ProjectMemoryItem(.object([
            "ref": .object(["id": .string("mem_expiry123"), "version": .number(2)]),
            "summary": .string("Temporary build rule"), "state": .string("approved"),
            "expires_at": .number(1), "expired": .bool(false)
        ]))
        #expect(item.expired)
        #expect(item.statusLabel == "Expired")
        #expect(item.expiresAt == Date(timeIntervalSince1970: 1))
    }

    @Test func corruptMemoryRevisionsCannotSelectADifferentRevision() {
        for version in [0.0, -1, 1.5, 1e300, .infinity] {
            let item: MemoryJSON = .object([
                "ref": .object(["id": .string("mem_fixture"), "version": .number(version)]),
                "summary": .string("Fixture memory")
            ])
            #expect(throws: ProjectMemoryFailure.self) { try ProjectMemoryItem(item) }
        }
    }

    @Test func memoryCrossCheckReadsAnUndatedSession() async throws {
        let (_, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        var record = ActivityFixtures.record("undated", at: Date(), project: project.path)
        record.startedAt = nil
        record.memoryCalls = [MemoryCall(id: "one", tool: "recall")]
        let check = try await client.crossCheck(path: project.path, sessions: [record], since: .distantPast)
        #expect(check.sessions == 1 && check.unmatchedSessions == 1)
    }

    @Test func memoryCrossCheckReusesTheInspectorQueriesAndHonorsCancellation() async throws {
        let (_, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        let now = Date()
        let transcript = project.appending(path: "history.jsonl")
        try Data(#"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"one","name":"mcp__memopier__recall","input":{"query":"fixture"}}]}}"#.utf8)
            .write(to: transcript)
        var record = ActivityFixtures.record("reuse", at: now, project: project.path, transcript: transcript.path)
        record.memoryCalls = [MemoryCall(id: "one", tool: "recall", at: now)]
        let key = record.id + "|one"
        let queries = MemoryActivityReader.queries(for: record)
        #expect(queries == ["one": "fixture"])
        try FileManager.default.removeItem(at: transcript)
        let check = try await client.crossCheck(path: project.path, sessions: [record], since: now, queriesBySession: [record.id: queries])
        #expect(check.corrected[key]?.queryScript == "latin")

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.crossCheck(path: project.path, sessions: [record], since: now)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @MainActor @Test func theMemoryEditorShowsItsExpiryAndScope() async throws {
        let (_, project, client) = try fixture()
        let item = try ProjectMemoryItem(.object([
            "ref": .object(["id": .string("mem_expiry123"), "version": .number(2)]),
            "summary": .string("Temporary build rule"), "state": .string("approved"),
            "expires_at": .number(1_900_000_000), "expired": .bool(false),
            "applicability": .object(["scope": .string("branch"), "branch": .string("feature")])
        ]))
        let controller = NSHostingController(rootView:
            ProjectMemoryEditor(path: project.path, client: client, item: item, onSaved: {})
                .padding(20).frame(width: 440, height: 480))
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 440, height: 480),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        controller.view.layoutSubtreeIfNeeded()
        let words = AXTree.words(in: controller.view)
        #expect(words.contains { $0.contains("Expires") })
        #expect(words.contains { $0.contains("Branch: feature") })
        let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECT_MEMORY_REVIEW_DIR"].map { URL(fileURLWithPath: $0) } ?? TestSandbox.root
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try #require(Snapshotter.capture(window)).write(to: output.appending(path: "project-memory-expiry.png"))
    }

    @Test func connectionSetupUsesTheScannersAgentHomes() async throws {
        let (home, project, _) = try fixture()
        let codex = home.appending(path: "custom-codex")
        let claude = home.appending(path: "custom-claude")
        let helper = home.appending(path: "memopier")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        let client = ProjectMemoryClient(home: home, helper: helper.path, agentEnvironment: [
            "CODEX_HOME": codex.path, "CLAUDE_CONFIG_DIR": claude.path
        ])
        _ = try await client.setEnabled(path: project.path, enabled: true)
        let steps = try await client.connectionSteps(path: project.path)
        #expect(steps.contains("custom-codex/config.toml"))
        #expect(steps.contains("custom-codex/hooks.json"))
        for (agent, config, original) in [
            (AgentHost.codex, codex.appending(path: "config.toml"), home.appending(path: ".codex/config.toml")),
            (.claudeCode, claude.appending(path: ".claude.json"), home.appending(path: ".claude.json"))
        ] {
            let plan = try await client.connectionPreview(path: project.path, agent: agent)
            let receipt = try #require(try await client.applyConnection(plan))
            #expect(FileManager.default.fileExists(atPath: config.path))
            #expect(!FileManager.default.fileExists(atPath: original.path))
            let snapshot = try await client.snapshot(path: project.path)
            #expect(snapshot.agents.first { $0.agent == agent }?.configuration == "configured")
            try await client.undoConnection(receipt)
            #expect(!FileManager.default.fileExists(atPath: config.path))
        }
    }

    private func fixture() throws -> (URL, URL, ProjectMemoryClient) {
        let root = TestSandbox.tempDirectory("project-memory")
        let home = root.appending(path: "home")
        let project = root.appending(path: "project")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        return (home, project, ProjectMemoryClient(home: home, helper: "/Applications/Herdway.app/Contents/MacOS/memopier"))
    }

    @Test func viewingAnUnregisteredProjectCreatesNothing() async throws {
        let (home, project, client) = try fixture()
        let snapshot = try await client.snapshot(path: project.path)
        #expect(!snapshot.enabled)
        #expect(snapshot.project == nil)
        #expect(!FileManager.default.fileExists(atPath: project.appending(path: "Herdway").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "Library").path))
    }

    @Test func ownerCanAddSearchEditDisableRestoreAndRevoke() async throws {
        let (_, project, client) = try fixture()
        let enabled = try await client.setEnabled(path: project.path, enabled: true)
        #expect(enabled.usable)
        #expect(enabled.project?.store == project.resolvingSymlinksInPath().path + "/.memopier")
        try await client.save(path: project.path, item: nil, summary: "Use staging for release previews", content: "Production needs owner approval.")
        let page = try await client.memories(path: project.path, query: "staging", source: "user")
        let row = try #require(page.items.first)
        #expect(row.sourceLabel == "User")
        let original = try await client.detail(path: project.path, item: row)
        #expect(original.content == "Production needs owner approval.")
        #expect(try await client.evidence(path: project.path, item: original).contains("Production needs owner approval."))
        try await client.save(path: project.path, item: original, summary: "Use staging before release", content: original.content)
        do {
            try await client.save(path: project.path, item: original, summary: "Stale overwrite", content: "")
            Issue.record("A stale editor overwrote the new revision")
        } catch let error as ProjectMemoryFailure { #expect(error.code == "version_conflict") }
        let updatedPage = try await client.memories(path: project.path, query: "", source: "")
        let updated = try #require(updatedPage.items.first)
        #expect(updated.version > original.version)
        try await client.setMemoryEnabled(path: project.path, item: updated, enabled: false)
        let retiredPage = try await client.memories(path: project.path, query: "", source: "")
        let retired = try #require(retiredPage.items.first)
        #expect(retired.statusLabel == "Disabled")
        try await client.setMemoryEnabled(path: project.path, item: retired, enabled: true)
        _ = try await client.setEnabled(path: project.path, enabled: false)
        #expect(FileManager.default.fileExists(atPath: project.appending(path: ".memopier/memopier.sqlite").path))
        do {
            _ = try await client.memories(path: project.path, query: "", source: "")
            Issue.record("Disabled memory remained readable")
        } catch let error as ProjectMemoryFailure { #expect(error.code == "project_disabled") }
    }

    @Test func agentsAndHerdwayUseTheSameCanonicalStore() async throws {
        let (home, project, client) = try fixture()
        let snapshot = try await client.setEnabled(path: project.path, enabled: true)
        let id = try #require(snapshot.project?.id)
        let claude = MemoryConnection(locations: Locations(home: home), path: project.path,
                                      actor: "claude-code", project: id, profile: .agent)
        let saved = claude.execute(MemoryRequest(operation: "remember", parameters: [
            "summary": .string("Blue builds use cache directory alpha"), "kind": .string("procedure"),
            "evidence": .string("Observed in the synthetic build fixture")
        ]))
        #expect(saved.ok)
        let page = try await client.memories(path: project.path, query: "cache", source: "claude-code")
        let item = try #require(page.items.first)
        #expect(item.sourceLabel == "Claude Code")
        let codex = MemoryConnection(locations: Locations(home: home), path: project.path,
                                     actor: "codex", project: id, profile: .agent)
        let recalled = codex.execute(MemoryRequest(operation: "recall", parameters: ["query": .string("blue builds")]))
        #expect(recalled.result?["text"]?.string?.contains(item.id) == true)
        let steps = try await client.connectionSteps(path: project.path)
        #expect(steps.contains("/Applications/Herdway.app/Contents/MacOS/memopier"))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".codex/config.toml").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".claude.json").path))
    }

    @Test func selectedSubprojectDoesNotToggleItsParent() async throws {
        let (_, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        let child = project.appending(path: "module")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        #expect(try await client.snapshot(path: child.path).project == nil)
        _ = try await client.setEnabled(path: child.path, enabled: false)
        #expect(try await client.snapshot(path: project.path).enabled)
        #expect(!FileManager.default.fileExists(atPath: child.appending(path: "Herdway").path))
    }

    @MainActor @Test func nativeMemoryCardRendersAtNarrowAndWideWidths() async throws {
        let (_, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        for summary in ["Release previews use staging", "Run swift test before publishing", "Store build artifacts outside the repository"] {
            try await client.save(path: project.path, item: nil, summary: summary, content: "Confirmed by the project owner.")
        }
        func tables(_ view: NSView) -> [NSTableView] {
            ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables)
        }
        for width in [480, 900] {
            let view = ScrollView { ProjectMemoryCard(path: project.path, exists: true, client: client, initiallyExpanded: true).padding(20) }
                .frame(width: CGFloat(width), height: 650)
            let controller = NSHostingController(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: width, height: 650),
                                  styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(NSSize(width: width, height: 650))
            window.orderFront(nil)
            for _ in 0..<50 {
                try await Task.sleep(for: .milliseconds(100))
                window.contentView?.layoutSubtreeIfNeeded()
                if tables(controller.view).contains(where: { $0.numberOfRows == 3 }) { break }
            }
            let feedback = try #require(AXTree.controls(in: controller.view).first {
                $0.role == "AXDisclosureTriangle" && $0.words.contains("Optional recall feedback")
            }?.words.first)
            try #require(AXTree.press(feedback, in: controller.view))
            let activityLoaded: @MainActor @Sendable () -> Bool = {
                AXTree.words(in: controller.view).contains { $0.hasPrefix("Engine counted 0 recalls;") }
            }
            try await MemoryReviewUITests().settle(activityLoaded)
            try #require(activityLoaded(), "Measure the card after the asynchronous activity cross-check finishes")
            try #require(AXTree.press(feedback, in: controller.view))
            try await MemoryReviewUITests().settle { !activityLoaded() }
            #expect(!activityLoaded(), "Activity diagnostics stay inside optional recall feedback")
            // AX removes the collapsed content before SwiftUI finishes animating its height.
            // Measure the actual viewport only after three consecutive settled, fitting frames.
            var previousViewport: NSRect?
            var settledFrames = 0
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(40))
                window.contentView?.layoutSubtreeIfNeeded()
                guard let table = tables(controller.view).first(where: { $0.numberOfRows == 3 }) else { continue }
                let viewport = table.visibleRect
                let fits = table.rect(ofRow: 2).maxY <= viewport.maxY + 1
                settledFrames = fits && viewport == previousViewport ? settledFrames + 1 : 0
                previousViewport = viewport
                if settledFrames >= 3 { break }
            }
            #expect(settledFrames >= 3, "The collapsed card must settle with all three memory rows visible")
            let table = try #require(tables(controller.view).first { $0.numberOfRows == 3 })
            #expect(table.tableColumns.count == 3)
            #expect(table.rect(ofRow: 2).maxY <= table.visibleRect.maxY + 1,
                    "All three rows must fit: last=\(table.rect(ofRow: 2)), visible=\(table.visibleRect)")
            let frame = table.convert(table.bounds, to: controller.view)
            #expect(frame.minX >= 0 && frame.maxX <= controller.view.bounds.maxX + 1,
                    "table=\(frame), host=\(controller.view.bounds)")
            let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECT_MEMORY_REVIEW_DIR"].map { URL(fileURLWithPath: $0) } ?? TestSandbox.root
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let screenshot = output.appending(path: "project-memory-\(width).png")
            try #require(Snapshotter.capture(window)).write(to: screenshot)
            print("PROJECT_MEMORY_SCREENSHOT \(screenshot.path)")
            window.close()
        }
    }

    @Test func connectionSetupIsPreviewedPersistentAndReversible() async throws {
        let (home, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        let plan = try await client.connectionPreview(path: project.path, agent: .codex)
        let config = home.appending(path: ".codex/config.toml")
        #expect(!FileManager.default.fileExists(atPath: config.path))
        #expect(plan.hasChanges)
        let receipt = try #require(try await client.applyConnection(plan))
        #expect(try String(contentsOf: config, encoding: .utf8).contains("mcp_servers.memopier"))
        let reopened = ProjectMemoryClient(home: home)
        #expect(try await reopened.lastConnectionReceipt(agent: .codex) == receipt)
        try await reopened.undoConnection(receipt)
        #expect(!FileManager.default.fileExists(atPath: config.path))
        #expect(try await client.snapshot(path: project.path).usable)
    }

    @Test func exportedBackupRecoversToNewFolderWithoutLosingLaterEdits() async throws {
        let (_, project, client) = try fixture()
        let state = try await client.setEnabled(path: project.path, enabled: true)
        let id = try #require(state.project?.id)
        try await client.save(path: project.path, item: nil, summary: "Use staging releases", content: "Owner-approved decision.")
        let backup = project.deletingLastPathComponent().appending(path: "backup.sqlite")
        #expect(try await client.exportMemory(path: project.path, destination: backup).records == 1)
        try await client.save(path: project.path, item: nil, summary: "Later change", content: "Keep this in the original store.")
        let destination = project.deletingLastPathComponent().appending(path: "restored")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let plan = try await client.recoveryPreview(project: id, destination: destination.path, backup: backup.path, adoptCopy: false)
        let restored = try await client.applyRecovery(plan)
        #expect(restored.id == id)
        #expect(!restored.enabled)
        #expect(FileManager.default.fileExists(atPath: project.appending(path: ".memopier/memopier.sqlite").path))
        #expect(try await client.snapshot(path: project.path).project == nil)
        _ = try await client.setEnabled(path: destination.path, enabled: true)
        let page = try await client.memories(path: destination.path, query: "", source: "")
        #expect(page.items.map(\.summary) == ["Use staging releases"])
    }

    @MainActor @Test func setupAndRecoverySheetsRenderNatively() async throws {
        let (_, project, client) = try fixture()
        _ = try await client.setEnabled(path: project.path, enabled: true)
        func capture<V: View>(_ view: V, name: String, size: NSSize) async throws {
            let controller = NSHostingController(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -8000, y: -8000), size: size),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(size)
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(500))
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(controller.view.fittingSize.width <= size.width + 1)
            #expect(controller.view.fittingSize.height <= size.height + 1)
            let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECT_MEMORY_REVIEW_DIR"].map { URL(fileURLWithPath: $0) } ?? TestSandbox.root
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let screenshot = output.appending(path: "project-memory-\(name).png")
            try #require(Snapshotter.capture(window)).write(to: screenshot)
            print("PROJECT_MEMORY_SCREENSHOT \(screenshot.path)")
            window.close()
        }
        try await capture(ProjectMemorySetupView(path: project.path, client: client), name: "setup", size: NSSize(width: 700, height: 570))
        try await capture(ProjectMemoryRecoveryView(path: project.path, client: client), name: "recovery", size: NSSize(width: 700, height: 480))
    }
}

@Suite(.sandboxedWrites, .serialized)
@MainActor
struct GlobalWorkNotesConnectionTests {
    @Test func offerAppearsForMultipleInstalledAgentsWithoutARecordedSwitch() {
        #expect(WorkNotesSuggestion.shouldOffer(decisionMade: false, dismissed: false, installedCount: 2, hasRecentSwitch: false))
        #expect(!WorkNotesSuggestion.shouldOffer(decisionMade: false, dismissed: false, installedCount: 1, hasRecentSwitch: false))
        #expect(!WorkNotesSuggestion.shouldOffer(decisionMade: true, dismissed: false, installedCount: 3, hasRecentSwitch: true))
        #expect(!WorkNotesSuggestion.shouldOffer(decisionMade: false, dismissed: true, installedCount: 3, hasRecentSwitch: true))
    }

    @Test func notesOnlyConnectionsRecheckRepairAndUndoWithoutRegisteringMemory() async throws {
        let home = TestSandbox.tempDirectory("global-connection-ui")
        let first = home.appending(path: "old/memopier"), current = home.appending(path: "current/memopier")
        for binary in [first, current] {
            try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
        }
        let client = ProjectMemoryClient(home: home, helper: first.path, agentEnvironment: [:])
        let manager = ProjectManager(locations: Locations(home: home, agentEnvironment: [:]), inspectionOnly: true)
        let empty = try await client.globalAgentStatuses()
        #expect(empty.count == 3 && empty.allSatisfy { $0.state == "not_connected" })
        #expect(!FileManager.default.fileExists(atPath: manager.directory.path))
        let plans = await client.globalWorkNotesPreview()
        #expect(plans.count == 3 && plans.allSatisfy { $0.plan?.hasChanges == true })
        for step in plans { _ = try await client.applyConnection(try #require(step.plan)) }
        #expect(try manager.registeredProjects().isEmpty)
        #expect(try await client.globalAgentStatuses().allSatisfy { $0.state == "settings_saved" })
        #expect(await client.globalWorkNotesPreview().allSatisfy { $0.plan == nil })
        try FileManager.default.removeItem(at: first)
        let replacement = ProjectMemoryClient(home: home, helper: current.path, agentEnvironment: [:])
        #expect(try await replacement.globalAgentStatuses().allSatisfy { $0.state == "needs_attention" && $0.repairable })
        let repair = try await replacement.connectionPreview(path: "", agent: .antigravity, digestHook: true)
        #expect(repair.hasChanges)
        let undo = try #require(try await replacement.applyConnection(repair))
        #expect(try await replacement.globalAgentStatuses().first { $0.agent == .antigravity }?.state == "settings_saved")
        try await replacement.undoConnection(undo)
        #expect(try await replacement.globalAgentStatuses().first { $0.agent == .antigravity }?.state == "needs_attention")
        #expect(try manager.registeredProjects().isEmpty)
    }

    @Test func enabledSettingsExposeAllAgentsAndAnAccessibleRecheck() async throws {
        let home = TestSandbox.tempDirectory("global-connection-view")
        let helper = home.appending(path: "memopier")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        let client = ProjectMemoryClient(home: home, helper: helper.path, agentEnvironment: [:])
        try await client.setGlobalWorkNotes(true)
        let model = AppModel()
        let ui = MemoryReviewUITests()
        let (window, view) = ui.host(GlobalWorkNotesView(client: client, installedAgents: AgentHost.allCases)
            .environmentObject(model).padding(), width: 700)
        defer { window.close(); window.contentViewController = nil }
        try await ui.settle { AXTree.words(in: view).contains { $0.contains("Antigravity") && $0.contains("Not connected") } }
        for name in ["Claude Code", "Codex", "Antigravity"] {
            #expect(AXTree.words(in: view).contains { $0.contains(name) && $0.contains("Not connected") })
            #expect(AXTree.enabled("Connect " + name, in: view))
        }
        #expect(AXTree.enabled("Recheck", in: view))
        #expect(AXTree.press("Recheck", in: view))
        // Give the button's Task a turn before testing its completed state.
        try await Task.sleep(for: .milliseconds(100))
        try await ui.settle { AXTree.enabled("Recheck", in: view) }
        #expect(AXTree.enabled("Recheck", in: view))
        #expect(try await client.snapshot(path: home.path).project == nil)
        try ui.capture(window, name: "global-work-notes-connections")
    }
}

extension ProjectMemoryTests {
    @MainActor @Test(arguments: [AgentHost.codex, .antigravity], [false, true])
    func plan28ConnectionButtonPreviewsSelectedAgent(_ agent: AgentHost, _ repair: Bool) async throws {
        let home = TestSandbox.tempDirectory("plan28-connection-sheet")
        let helper = home.appending(path: "memopier"), old = home.appending(path: "old/memopier")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: old)
        let client = ProjectMemoryClient(home: home, helper: helper.path, agentEnvironment: [:])
        try await client.setGlobalWorkNotes(true)
        if repair {
            let previous = ProjectMemoryClient(home: home, helper: old.path, agentEnvironment: [:])
            let plan = try await previous.connectionPreview(path: "", agent: agent, digestHook: true)
            _ = try await previous.applyConnection(plan)
            try FileManager.default.removeItem(at: old)
        }
        let expected = try await client.connectionPreview(path: "", agent: agent, digestHook: true)
        let model = AppModel(), ui = MemoryReviewUITests()
        let (window, view) = ui.host(GlobalWorkNotesView(client: client, installedAgents: [agent])
            .environmentObject(model).padding(), width: 740)
        defer { window.close(); window.contentViewController = nil }
        let action = (repair ? "Repair " : "Connect ") + agent.displayName
        try await ui.settle { AXTree.enabled(action, in: view) }
        try #require(AXTree.press(action, in: view))
        try await ui.settle { window.sheets.first?.contentView.map { AXTree.enabled("Apply changes", in: $0) } == true }
        let sheet = try #require(window.sheets.first), content = try #require(sheet.contentView)
        #expect(AXTree.enabled("Apply changes", in: content))
        #expect(AXTree.words(in: content).contains { $0.contains(expected.preview) })
        #expect(!AXTree.words(in: content).contains { $0.contains("Claude Code") })
        // Viewing the sheet is observational: it must not apply the reviewed plan.
        let after = try await client.connectionPreview(path: "", agent: agent, digestHook: true)
        #expect(after.preview == expected.preview && after.hasChanges)
        #expect(AXTree.press("Done", in: content))
    }

    @MainActor @Test func plan28MissingHelperShowsReinstallWithoutDeadButton() async throws {
        let home = TestSandbox.tempDirectory("plan28-missing-helper")
        let helper = home.appending(path: "memopier")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        let previous = ProjectMemoryClient(home: home, helper: helper.path, agentEnvironment: [:])
        let connection = try await previous.connectionPreview(path: "", agent: .codex, digestHook: false)
        _ = try await previous.applyConnection(connection)
        let client = ProjectMemoryClient(home: home, helper: home.appending(path: "absent-helper").path, agentEnvironment: [:])
        try await client.setGlobalWorkNotes(true)
        let steps = await client.globalWorkNotesPreview(agents: [.codex])
        #expect(steps.first?.plan == nil && steps.first?.message.contains("Reinstall Herdway") == true)
        let model = AppModel(), ui = MemoryReviewUITests()
        let (window, view) = ui.host(GlobalWorkNotesView(client: client, installedAgents: [.codex])
            .environmentObject(model).padding(), width: 740)
        defer { window.close(); window.contentViewController = nil }
        try await ui.settle { AXTree.words(in: view).contains { $0.contains("Reinstall Herdway") } }
        #expect(AXTree.words(in: view).contains { $0.contains("Needs attention") })
        #expect(AXTree.words(in: view).contains { $0.contains("Reinstall Herdway") })
        #expect(!AXTree.enabled("Open Codex settings", in: view))
        #expect(!AXTree.enabled("Connect Codex", in: view))
    }
}

extension ProjectMemoryTests {
    @MainActor @Test func plan28CodexOptionalHookDoesNotProposeUnneededRepair() async throws {
        let home = TestSandbox.tempDirectory("plan28-codex-optional-hook")
        let helper = home.appending(path: "memopier")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        let client = ProjectMemoryClient(home: home, helper: helper.path, agentEnvironment: [:])
        let proposal = try await client.connectionPreview(path: "", agent: .codex, digestHook: false)
        _ = try await client.applyConnection(proposal)
        let statuses = try await client.globalAgentStatuses()
        let codex = try #require(statuses.first { $0.agent == .codex })
        #expect(codex.state == "settings_saved")
        #expect(codex.hookState == "absent")
        #expect(await client.globalWorkNotesPreview(agents: [.codex]).allSatisfy { $0.plan == nil })
        #expect(GlobalWorkNotesView.hookLabel(codex.hookState, agent: .codex).contains("optional for Work Notes"))
    }

    @MainActor @Test func plan30AntigravityAppHookBoundaryReflectsAllThreeStates() async throws {
        let base = TestSandbox.workNotesRoot.appending(path: "plan30-antigravity-app-boundary-" + UUID().uuidString)
        let home = base.appending(path: "home"), repo = base.appending(path: "repo")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let helper = home.appending(path: "memopier")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: helper)
        let client = ProjectMemoryClient(home: home, helper: helper.path, agentEnvironment: [:])
        try await client.setGlobalWorkNotes(true)
        let proposal = try await client.connectionPreview(path: "", agent: .antigravity, digestHook: true)
        _ = try await client.applyConnection(proposal)

        func initialize(_ path: String, app: Bool) throws {
            let connection = MemoryConnection(locations: Locations(home: home), path: path, actor: "antigravity", project: "auto", profile: .agent)
            let caps: MemoryJSON = app
                ? .object(["extensions": .object(["com.google.antigravity/ui": .object(["entrypoints": .array([.string("global")])])])])
                : .object(["roots": .object(["listChanged": .bool(true)])])
            let req: MemoryJSON = .object(["jsonrpc": .string("2.0"), "id": .number(1), "method": .string("initialize"),
                "params": .object(["protocolVersion": .string("2025-11-25"), "capabilities": caps,
                    "clientInfo": .object(["name": .string("antigravity-client"), "version": .string("v1.0.0")])])])
            _ = MemoryMCP(connection).handle(try Wire.encode(req))
        }

        // 1. Hook configured + App MCP unbound -> truthful hook orientation note alongside CLI status.
        try initialize(repo.path, app: false)
        try initialize("/", app: true)
        let model = AppModel(), ui = MemoryReviewUITests()
        let (w1, v1) = ui.host(GlobalWorkNotesView(client: client, installedAgents: [.antigravity]).environmentObject(model).padding(), width: 740)
        try await ui.settle { AXTree.words(in: v1).contains { $0.contains("brief orientation via hook") } }
        #expect(AXTree.words(in: v1).contains { $0.contains("Antigravity · Connection observed") })
        #expect(AXTree.words(in: v1).contains { $0.contains("brief orientation via hook (MCP unbound in App)") })
        w1.close(); w1.contentViewController = nil

        // 2. Hook absent + App MCP unbound -> falls back to read-unavailable warning.
        let hooksFile = home.appending(path: ".gemini/config/hooks.json")
        let savedHooks = try Data(contentsOf: hooksFile)
        try Data("{}\n".utf8).write(to: hooksFile)
        try initialize("/", app: true)
        let (w2, v2) = ui.host(GlobalWorkNotesView(client: client, installedAgents: [.antigravity]).environmentObject(model).padding(), width: 740)
        try await ui.settle { AXTree.words(in: v2).contains { $0.contains("cannot read them yet") } }
        #expect(AXTree.words(in: v2).contains { $0.contains("Needs attention") })
        #expect(AXTree.words(in: v2).contains { $0.contains("Antigravity App: Writes notes; cannot read them yet.") })
        w2.close(); w2.contentViewController = nil

        // 3. Hook restored + future App binds workspace MCP -> limitation clears automatically.
        try savedHooks.write(to: hooksFile)
        try initialize(repo.path, app: true)
        let (w3, v3) = ui.host(GlobalWorkNotesView(client: client, installedAgents: [.antigravity]).environmentObject(model).padding(), width: 740)
        try await ui.settle { AXTree.words(in: v3).contains { $0.contains("Antigravity · Connection observed") } }
        #expect(!AXTree.words(in: v3).contains { $0.contains("Antigravity App:") })
        w3.close(); w3.contentViewController = nil
    }

    @Test func memoryFolderAccessBlocksProtectedFoldersUnderNonEnglishLocales() {
        for lang in HerdwayLanguage.allCases {
            HerdwayLocalization.withLanguage(lang) {
                let denied = MemoryFolderAccess(home: "/Users/fixture", states: [:])
                #expect(!denied.canRead("/Users/fixture/Desktop/repo"), "Desktop bypassed in \(lang.rawValue)")
                #expect(!denied.canRead("/Users/fixture/Documents/repo"), "Documents bypassed in \(lang.rawValue)")
                #expect(!denied.canRead("/Users/fixture/Downloads/repo"), "Downloads bypassed in \(lang.rawValue)")
                #expect(denied.canRead("/Users/fixture/Projects/repo"), "Unprotected folder blocked in \(lang.rawValue)")

                let desktopOnly = MemoryFolderAccess(home: "/Users/fixture", states: [.desktop: .granted(seconds: 0.1)])
                #expect(desktopOnly.canRead("/Users/fixture/Desktop/repo"))
                #expect(!desktopOnly.canRead("/Users/fixture/Documents/repo"))
                #expect(!desktopOnly.canRead("/Users/fixture/Downloads/repo"))
            }
        }
    }
}
