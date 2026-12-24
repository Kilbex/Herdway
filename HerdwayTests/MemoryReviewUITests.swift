import AppKit
import Foundation
import MemoPierKit
import MemoPierWire
import SwiftUI
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
@MainActor
struct MemoryReviewUITests {
    func host<V: View>(_ view: V, width: Double) -> (NSWindow, NSView) {
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: width, height: 780), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = controller; window.orderFront(nil); window.setContentSize(NSSize(width: width, height: 780))
        return (window, controller.view)
    }
    func settle(_ check: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<100 { if check() { return }; try await Task.sleep(for: .milliseconds(40)) }
    }
    func capture(_ window: NSWindow, name: String) throws {
        let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECT_MEMORY_REVIEW_DIR"].map { URL(fileURLWithPath: $0) } ?? TestSandbox.root
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try autoreleasepool { try #require(Snapshotter.capture(window)).write(to: output.appending(path: name + ".png")) }
    }
    func key(_ window: NSWindow, characters: String, code: UInt16, modifiers: NSEvent.ModifierFlags = []) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return false }
        return window.performKeyEquivalent(with: event)
    }
    @Test(arguments: [1040.0, 1360.0]) func round16PickupSettingsAndExactPreview(_ width: Double) async throws {
        let (repo, client, row) = try await WorkNoteTests().fixture()
        let project = try #require(try await client.snapshot(path: repo.path).project)
        let child = repo.appending(path: "included-fixture")
        try MemoryWorkflowTests().gitRepository(child)
        let member = try #require(try await client.setEnabled(path: child.path, enabled: true).project)
        try await client.configureIncludes(path: repo.path, selected: [member.id], names: [member.id: "Member"])
        var previous = row; previous.agent = .claude; previous.hostSurface = .claudeTerminal; previous.sessionId = "earlier-fixture"
        previous.startedAt = row.startedAt!.addingTimeInterval(-1800)
        previous.endedAt = row.startedAt!.addingTimeInterval(-1200)
        var receiving = row
        receiving.memoryDelivery = .init(toolsListed: true, startupText: true, pickupLine: true)
        receiving.memoryCalls = [MemoryCall(id: "pickup", tool: "pickup", at: row.startedAt, outcome: "found", pickupAgent: "Claude Code", pickupAgeSeconds: 1800)]
        let (pickupWindow, pickupView) = host(Form { SessionPickupView(session: receiving, source: previous, selectSource: {}) }.padding(), width: width)
        try await settle { AXTree.words(in: pickupView).contains("Optional handoff feedback") }
        #expect(!AXTree.words(in: pickupView).contains("Had to re-explain"))
        let feedback = try #require(AXTree.controls(in: pickupView).first { $0.role == "AXDisclosureTriangle" && $0.words.contains("Optional handoff feedback") }?.words.first)
        try #require(AXTree.press(feedback, in: pickupView))
        try await settle { AXTree.words(in: pickupView).contains("Had to re-explain") }
        #expect(AXTree.words(in: pickupView).contains { $0.contains("Start-up line shown") && $0.contains("pickup called") })
        try capture(pickupWindow, name: "round16-pickup-\(Int(width))")
        pickupWindow.close(); pickupWindow.contentViewController = nil
        let (settingsWindow, settingsView) = host(ProjectMemorySettingsView(path: repo.path, client: client).frame(width: width, height: 780), width: width)
        try await settle { AXTree.enabled("Save", in: settingsView) }
        #expect(!AXTree.words(in: settingsView).contains { $0.contains("Work notes —") })
        #expect(abs(settingsView.bounds.width - width) < 1)
        try capture(settingsWindow, name: "round16-work-note-settings-\(Int(width))")
        settingsWindow.close(); settingsWindow.contentViewController = nil
        var source = row; source.agent = .claude; source.hostSurface = .claudeTerminal
        let gathered = HandoffInputs(session: source, last: LastWords(prompt: .init(text: "Check the synthetic exporter.", at: row.startedAt), reply: .init(text: "SYNTHETIC_PREVIEW_REPORT: the exporter passed its three fixture checks.", at: row.endedAt)))
        _ = try await client.putWorkNote(project: project.id, note: WorkNoteComposer.make(gathered, root: repo.path, state: "ended", filedAs: "started_here"))
        let (previewWindow, previewView) = host(ProjectWorkNotePreviewView(path: repo.path, client: client).frame(width: width, height: 780), width: width)
        try await settle { AXTree.words(in: previewView).contains { $0.contains("SYNTHETIC_PREVIEW_REPORT") } }
        #expect(AXTree.words(in: previewView).contains { $0.contains(AgentSurface.workNoteTrustHeader) })
        #expect(abs(previewView.bounds.width - width) < 1)
        try capture(previewWindow, name: "round16-work-note-preview-\(Int(width))")
        previewWindow.close(); previewWindow.contentViewController = nil
    }

    /// Round 21: a result that lists eight earlier sessions, each with what was asked, is longer than the sheet. The
    /// sheet keeps its size, the text scrolls until its last row is in view, and that row can be selected. Round 22:
    /// each row also says how its session's last reply began, so the last line is the eighth row's report.
    @Test func round21PreviewOfEightEarlierSessionsScrollsToTheLastRowAndSelectsIt() async throws {
        let (repo, client, row) = try await WorkNoteTests().fixture()
        let now = Date()
        var ids: [String] = []
        let requests = (0..<9).map { "Request \($0): check step \($0) of the synthetic exporter " + String(repeating: "against fixture \($0), ", count: 10) }
        let reports = (0..<9).map { "SYNTHETIC_ROW_REPORT \($0): step \($0) passed. " + String(repeating: "Checked fixture \($0) again. ", count: 12) }
        for index in 0..<9 {
            var session = row
            session.sessionId = "round21-\(index)"
            session.agent = index.isMultiple(of: 2) ? .codex : .claude
            session.hostSurface = session.agent == .codex ? .codexTerminal : .claudeTerminal
            session.endedAt = now.addingTimeInterval(Double(-300 * (index + 1)))
            session.startedAt = session.endedAt?.addingTimeInterval(-120)
            // A turn that finished: its reply is a report, and a two-minute session is not an abandoned start.
            session.finishedEnding = TurnEnding(kind: .finished, at: session.endedAt, record: 5)
            // Two requests, so each row prints what was asked first, what was asked last, then the report.
            let asked = requests[index]
            session.userMessages = 2; session.firstPrompt = asked; session.firstPromptCharacters = asked.count
            let gathered = HandoffInputs(session: session, last: LastWords(prompt: .init(text: "Later \(index): keep step \(index)'s output unchanged.", at: session.startedAt?.addingTimeInterval(60)),
                reply: .init(text: reports[index], at: session.endedAt)))
            let put = try await client.putWorkNote(root: repo.path, note: WorkNoteComposer.make(gathered, root: repo.path, state: "ended", filedAs: "started_here"))
            ids.append(try #require(put["id"]?.string))
        }
        // The engine's own result: the newest note in full, then the other eight, newest first, each with its request
        // and, cut to 300 characters, its report.
        let lines = try await client.workNotePreview(path: repo.path, actor: "codex").text.components(separatedBy: "\n")
        #expect(lines.first?.hasPrefix("Work note " + ids[0]) == true)
        #expect(lines.filter { $0.hasPrefix("work_") }.map { String($0.prefix(21)) } == Array(ids.dropFirst()))
        // Each row: its metadata, the request cut to 200, the later request, then the report cut to 300.
        let heading = try #require(lines.firstIndex { $0.hasPrefix("Earlier sessions here, newest first") })
        let rows = lines[(heading + 1)...].reduce(into: [[String]]()) { rows, line in
            if line.hasPrefix("work_") { rows.append([line]) } else if !rows.isEmpty { rows[rows.count - 1].append(line) }
        }
        #expect(rows.count == 8)
        for (offset, row) in rows.enumerated() {
            let index = offset + 1
            let labels = ["    asked (", "    later asked (", "    reported ("]
            #expect(row.count == 4 && row[0].hasPrefix(ids[index] + " · ") && zip(row.dropFirst(), labels).allSatisfy { $0.hasPrefix($1) }, "\(row)")
            let request = requests[index].trimmingCharacters(in: .whitespaces), report = reports[index].trimmingCharacters(in: .whitespaces)
            #expect(row.dropFirst().first?.hasSuffix("): " + request.prefix(200) + "… (\(request.count - 200) characters left out)") == true, "\(row)")
            #expect(row.last?.hasSuffix("): " + report.prefix(300) + "… (\(report.count - 300) characters left out)") == true, "\(row)")
        }
        let lastRow = try #require(lines.last)
        #expect(lastRow == rows.last?.last, "the eighth row's report ends the result")

        let (window, view) = host(ProjectWorkNotePreviewView(path: repo.path, client: client), width: 840)
        defer { window.close(); window.contentViewController = nil }
        // The selectable text can publish its value before AppKit exposes its screen frame.
        // Save the first laid-out frame so a second traversal cannot race the next layout pass.
        var initialFrame: NSRect?
        try await settle {
            view.layoutSubtreeIfNeeded()
            guard let frame = AXTree.frame(containing: lastRow, in: view), !frame.isEmpty else { return false }
            initialFrame = frame
            return true
        }
        #expect(view.fittingSize == NSSize(width: 840, height: 700))
        func scrollViews(_ view: NSView) -> [NSScrollView] { ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews) }
        let scroll = try #require(scrollViews(view).max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
        let document = try #require(scroll.documentView)
        #expect(document.frame.height > scroll.contentView.bounds.height, "the result is meant to be longer than the sheet")
        // Screen frames: the text's bottom edge, where the last row is, starts below the visible area.
        let area = scroll.accessibilityFrame()
        let before = try #require(initialFrame)
        #expect(before.minY < area.minY - 1, "text \(before) in visible area \(area)")
        // The user's wheel over the sheet: the view under the pointer receives it and passes it up
        // its responders, so a view that swallowed it would leave the last row out of reach.
        let pointer = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
        let under = try #require(window.contentView?.hitTest(pointer))
        let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -20000, wheel2: 0, wheel3: 0).flatMap(NSEvent.init(cgEvent:)))
        under.scrollWheel(with: wheel)
        try await settle { (AXTree.frame(containing: lastRow, in: view)?.minY ?? -.infinity) >= area.minY - 0.5 }
        let text = try #require(AXTree.frame(containing: lastRow, in: view))
        #expect(text.minY >= area.minY - 0.5 && text.minY < area.maxY, "text \(text) in visible area \(area)")
        #expect(AXTree.select(lastRow, in: view) == lastRow)
        try capture(window, name: "round21-work-note-preview-eight-rows")
    }

    @Test(arguments: [1040.0, 1360.0]) func round18SetupExplainsAllChangesBeforeApplyingAnything(_ width: Double) async throws {
        let (home, _, client) = try MemoryWorkflowTests().fixture()
        let model = InventoryFixture.model()
        let (window, view) = host(WorkNotesSetupView(client: client).environmentObject(model), width: width)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.enabled("Turn on", in: view) }
        let words = AXTree.words(in: view)
        #expect(words.contains { $0.contains("Keep work notes on this Mac") })
        #expect(words.contains { $0.contains("Open Herdway at login") })
        #expect(words.contains { $0.contains("Restart your agents") })
        #expect(try await client.workNotesEnabled() == false)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".claude.json").path))
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: ".codex/config.toml").path))
        try capture(window, name: "round18-work-note-setup-\(Int(width))")
        #expect(AXTree.press("Cancel", in: view))
        #expect(try await client.workNotesEnabled() == false)
    }

    @Test func workNotesSetupPublishesAfterConnectionsAreWritten() async throws {
        let (home, _, _) = try MemoryWorkflowTests().fixture()
        let helper = home.appending(path: "memopier")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let client = ProjectMemoryClient(home: home, helper: helper.path)
        let model = InventoryFixture.model()
        model.inventory.agents = [AgentStatus(kind: .claude, homeExists: true, cliPath: nil,
            version: "2.1", homePath: home.path, dataSizeBytes: 0, lastActivity: nil)]
        let (window, view) = host(WorkNotesSetupView(client: client).environmentObject(model), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.enabled("Turn on", in: view) }
        // Do not register a login item in a fixture; exercise the owner's unchecked choice.
        #expect(AXTree.press("3. Open Herdway at login", in: view))
        var connectionPresentAtRevision: [Bool] = []
        let subscription = model.$memoryRevision.dropFirst().sink { _ in
            let data = try? Data(contentsOf: home.appending(path: ".claude.json"))
            let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            connectionPresentAtRevision.append((json?["mcpServers"] as? [String: Any])?["memopier"] != nil)
        }
        #expect(AXTree.press("Turn on", in: view))
        try await settle { AXTree.words(in: view).contains("Done") }
        #expect(connectionPresentAtRevision.first == false)
        #expect(connectionPresentAtRevision.last == true)
        #expect(connectionPresentAtRevision.count >= 2)
        withExtendedLifetime(subscription) {}
    }

    @Test func round18ShowsAResultAndItsNativeActionsWithoutCachingTheReply() async throws {
        let (_, _, original) = try await WorkNoteTests().fixture()
        let now = Date()
        var session = original
        session.startedAt = now.addingTimeInterval(-600)
        session.lastTurnStartedAt = session.startedAt; session.lastPromptAt = session.startedAt
        session.finishedEnding = TurnEnding(kind: .finished, at: now.addingTimeInterval(-60), record: 2)
        session.endedAt = session.finishedEnding?.at
        let model = InventoryFixture.model()
        model.sessions.sessions = [session]; model.rebuildCoverage()
        #expect(model.notFollowedUp.map(\.id) == [session.id])
        #expect(model.chipMatches(.notFollowedUp) == [session.id])
        let (window, view) = host(NotFollowedUpCard().environmentObject(model).padding(), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.words(in: view).contains { $0.contains("SYNTHETIC_FINAL_REPORT") } }
        let words = AXTree.words(in: view)
        #expect(words.contains { $0.contains("finished") })
        #expect(words.contains("Dismiss"))
        #expect(!String(decoding: try JSONEncoder().encode(model.sessions), as: UTF8.self).contains("SYNTHETIC_FINAL_REPORT"))
        try capture(window, name: "round18-not-followed-up")
    }

    @Test(arguments: [440.0, 840.0])
    func workNoteStatusStaysVisibleWhileSettingsAreCollapsed(_ width: Double) async throws {
        let (repo, client, _) = try await WorkNoteTests().fixture()
        let (window, view) = host(FolderWorkNotesView(path: repo.path, client: client).padding(16)
            .frame(width: width, height: 320, alignment: .topLeading), width: width)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.words(in: view).contains("0 work notes, on for this folder") }
        #expect(!AXTree.words(in: view).contains("What the next agent gets…"))
        let disclosure = try #require(AXTree.controls(in: view).first {
            $0.role == "AXDisclosureTriangle" && $0.words.contains { $0.contains("Work notes for this folder") }
        }?.words.first)
        try #require(AXTree.press(disclosure, in: view))
        try await settle {
            view.layoutSubtreeIfNeeded()
            return AXTree.controls(in: view).contains { $0.words.contains("What the next agent gets…") }
        }
        for label in ["What the next agent gets…", "Clear notes…"] {
            #expect(AXTree.controls(in: view).contains { $0.role == "AXButton" && $0.words.contains(label) },
                    "The native action must remain reachable at \(width) points")
        }
        #expect(abs(view.bounds.width - width) < 1)
        try capture(window, name: "studio-work-notes-expanded-\(Int(width))")
        try #require(AXTree.press("What the next agent gets…", in: view))
        try await settle { window.attachedSheet?.contentView != nil }
        let preview = try #require(window.attachedSheet?.contentView)
        try #require(AXTree.press("Done", in: preview))
        try await settle { window.attachedSheet == nil }
        try #require(AXTree.press(disclosure, in: view))
        try await settle { !AXTree.words(in: view).contains("What the next agent gets…") }
        #expect(AXTree.words(in: view).contains("0 work notes, on for this folder"))
        #expect(try await client.folderWorkNotes(path: repo.path)["on"] == .bool(true),
                "Opening and closing settings must not change whether notes are kept")
    }
    @Test func shortNameEditorValidatesThenSavesThroughTheEngine() async throws {
        let (_, repo, client) = try MemoryWorkflowTests().fixture()
        _ = try await client.setEnabled(path: repo.path, enabled: true)
        let child = repo.appending(path: "engine-member"); try MemoryWorkflowTests().gitRepository(child)
        let member = try #require(try await client.setEnabled(path: child.path, enabled: true).project)
        try await client.configureIncludes(path: repo.path, selected: [member.id], names: [member.id: "Engine"])
        var saved = false
        let (window, view) = host(ProjectMemorySettingsView(path: repo.path, client: client, onSaved: { saved = true }), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.enabled("Save", in: view) }
        let label = "Short name for engine-member"
        try #require(AXTree.setText(label, value: "seventeen-letters-long", in: view))
        try await settle { !AXTree.enabled("Save", in: view) }
        #expect(AXTree.words(in: view).contains(ProjectIncludeNames.validationMessage))
        try #require(AXTree.setText(label, value: "EngineCore", in: view))
        try await settle { AXTree.enabled("Save", in: view) }
        try #require(AXTree.press("Save", in: view))
        try await settle { saved }
        #expect(try await client.snapshot(path: repo.path).project?.includeNames?[member.id] == "EngineCore")
    }
    @Test(arguments: [1040.0, 1360.0]) func reachSheetRendersAtBothWidths(_ width: Double) async throws {
        let fixture = MemoryWorkflowTests()
        let (_, parent, client) = try fixture.fixture()
        let child = parent.appending(path: "child"); try fixture.gitRepository(child)
        _ = try await client.setEnabled(path: child.path, enabled: true)
        let records = (0..<4).map { fixture.record("parent-\($0)", path: parent.path) } + (0..<3).map { fixture.record("child-\($0)", path: child.path) }
        let model = AppModel(); model.sessions.sessions = records
        let (window, view) = host(MemoryReachView(records: records, client: client).environmentObject(model), width: width)
        defer { window.close(); window.contentViewController = nil }
        try await settle { view.layoutSubtreeIfNeeded(); return TableFit.tables(view).first?.numberOfRows == 2 }
        let words = AXTree.words(in: view)
        #expect(words.contains { $0.contains("Today’s settings cover 3 of 7") })
        #expect(words.contains { $0.contains("Export pilot report") })
        let table = try #require(TableFit.tables(view).first)
        let cell = try #require(table.view(atColumn: 4, row: 0, makeIfNecessary: true))
        #expect(AXTree.words(in: cell).contains { $0.contains("Contains child") })
        #expect(table.rect(ofColumn: 5).maxX <= table.visibleRect.maxX + 1)
        try capture(window, name: "round15-memory-reach-\(Int(width))")
    }
    @Test func ownerRecallOnlyMemoryCanBeApprovedInEditor() async throws {
        let fixture = MemoryWorkflowTests()
        let (home, parent, client) = try fixture.fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let owner = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "user", project: project.id, profile: .agent)
        let saved = owner.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Owner kept this rule for recall"), "kind": .string("fact"), "evidence": .string("Verified fixture")]))
        let ref = try #require(saved.result?["text"]?.string.flatMap { AgentSurface.references(in: $0).first })
        let result = try ProjectManager(locations: Locations(home: home)).applyReview(project.id, items: [.object(["ref": .string(ref), "action": .string("keep_recall_only")])])
        let current = try #require(result["items"]?.array?.first?["current_ref"]?.string)
        let item = try await client.memory(path: parent.path, reference: current)
        #expect(item.review == "user"); #expect(!item.approvedForStartup)
        var savedInEditor = false
        let (window, view) = host(ProjectMemoryEditor(path: parent.path, client: client, item: item, onSaved: { savedInEditor = true }).padding(), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.words(in: view).contains("Approve for startup") }
        try #require(AXTree.press("Approve for startup", in: view))
        try await settle { savedInEditor }
        #expect(savedInEditor)
        #expect(try await client.startupPreview(path: parent.path, choices: [:])["lines_used"] == .number(1))
    }
    @Test func sessionMemoryLinksLoadTheSelectedRevisionIntoTheEditor() async throws {
        let fixture = MemoryWorkflowTests()
        let (home, parent, client) = try fixture.fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let agent = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "claude-code", project: project.id, profile: .agent)
        var refs: [String] = []
        let summaries = ["First session lesson", "Second session lesson"]
        for summary in summaries {
            let saved = agent.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string(summary),
                "kind": .string("fact"), "evidence": .string("Fixture evidence")]))
            refs.append(try #require(saved.result?["text"]?.string.flatMap { AgentSurface.references(in: $0).first }))
        }
        var session = fixture.record("editor-selection", path: parent.path)
        session.memoryCalls = [MemoryCall(id: "recall", tool: "recall", at: Date(), outcome: "strong", returned: refs)]
        let (window, view) = host(Form { SessionMemoryView(session: session, client: client) }.padding(), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.words(in: view).contains("Open memory " + refs[0]) }
        for index in [0, 1, 1] {
            let ref = refs[index], summary = summaries[index]
            try #require(AXTree.press("Open memory " + ref, in: view))
            try await settle { AXTree.describe("Memory summary", in: view)?.value == summary }
            #expect(AXTree.describe("Memory summary", in: view)?.value == summary)
        }
        try capture(window, name: "verified-session-memory-selection")
    }
    @Test(arguments: [1040.0, 1360.0]) func fiftyKeyboardChoicesApplyWithFiveStartupHighlights(_ width: Double) async throws {
        let fixture = MemoryWorkflowTests()
        let (home, parent, client) = try fixture.fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let agent = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "codex", project: project.id, profile: .agent)
        for i in 0..<50 {
            let result = agent.execute(MemoryRequest(operation: "remember", parameters: ["summary": .string("Short durable rule \(i)"), "kind": .string("fact"), "evidence": .string("Verified fixture")]))
            #expect(result.ok)
        }
        let model = AppModel()
        let (window, view) = host(ScrollView { ProjectMemoryCard(path: parent.path, exists: true, client: client) }.environmentObject(model), width: width)
        defer { window.close(); window.contentViewController = nil }
        try await settle { view.layoutSubtreeIfNeeded(); return AXTree.words(in: view).contains("Startup context (optional)") }
        #expect(!AXTree.words(in: view).contains("Review memories (50)…"))
        let startup = try #require(AXTree.controls(in: view).first { $0.role == "AXDisclosureTriangle" && $0.words.contains("Startup context (optional)") }?.words.first)
        try #require(AXTree.press(startup, in: view))
        try await settle { AXTree.words(in: view).contains("Review memories (50)…") }
        try #require(AXTree.press("Review memories (50)…", in: view), "Review control state: \(AXTree.words(in: view).joined(separator: " | "))")
        try await settle { window.attachedSheet?.contentView != nil }
        let sheet = try #require(window.attachedSheet), content = try #require(sheet.contentView)
        sheet.setContentSize(NSSize(width: width, height: 710))
        try await settle { AXTree.words(in: content).contains { $0.contains("Short durable rule") } }
        let start = Date()
        for i in 0..<50 {
            try #require(key(sheet, characters: i < 5 ? "a" : "k", code: i < 5 ? 0 : 40))
            if i < 49 { try #require(key(sheet, characters: String(UnicodeScalar(0xF701)!), code: 125)) }
            try await Task.sleep(for: .milliseconds(15))
        }
        try await settle { AXTree.words(in: content).contains { $0.contains("50 decisions ready") } }
        #expect(AXTree.words(in: content).contains { $0.contains("50 decisions ready") })
        let pendingChoices = Dictionary(uniqueKeysWithValues: try await client.reviewQueue(path: parent.path).items.prefix(5).map { ($0.ref, "approve_startup") })
        let pendingPreview = try await client.startupPreview(path: parent.path, choices: pendingChoices)
        let pendingText = try #require(pendingPreview["text"]?.string)
        #expect(pendingPreview["lines_used"] == .number(5))
        try await settle { AXTree.words(in: content).contains(pendingText) }
        #expect(AXTree.words(in: content).contains(pendingText))
        try capture(sheet, name: "round15-memory-review-pending-\(Int(width))")
        try #require(key(sheet, characters: "\r", code: 36, modifiers: .command))
        try await settle { AXTree.words(in: content).contains { $0.contains("Applied 50 decisions") } }
        #expect(AXTree.words(in: content).contains { $0.contains("Applied 50 decisions") })
        #expect(try await client.reviewQueue(path: parent.path).items.isEmpty)
        let preview = try await client.startupPreview(path: parent.path, choices: [:])
        #expect(preview["lines_used"] == .number(5))
        #expect(Date().timeIntervalSince(start) < 300)
        print("ROUND15_REVIEW width=\(Int(width)) decisions=50 seconds=\(Date().timeIntervalSince(start)) lines=5")
        try capture(sheet, name: "round15-memory-review-applied-\(Int(width))")
        try #require(AXTree.press("Done", in: content))
        try await settle { window.attachedSheet == nil }
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await MemoryLabelsStore.shared.load().reviews.contains { $0.project == project.id && $0.decisions == 50 })
    }

    @Test func reviewNavigationAndUndoStayEnabledAfterDeselection() async throws {
        #expect(ProjectMemoryReviewView.nextSelection(refs: ["a", "b", "c"], current: nil, step: 1) == "a")
        #expect(ProjectMemoryReviewView.nextSelection(refs: ["a", "b", "c"], current: nil, step: -1) == "c")
        #expect(ProjectMemoryReviewView.nextSelection(refs: ["a", "b", "c"], current: "a", step: -1) == "a")
        #expect(ProjectMemoryReviewView.nextSelection(refs: ["a", "b", "c"], current: "c", step: 1) == "c")
        #expect(ProjectMemoryReviewView.nextSelection(refs: [], current: nil, step: 1) == nil)

        let fixture = MemoryWorkflowTests()
        let (home, parent, client) = try fixture.fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let agent = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "codex", project: project.id, profile: .agent)
        for i in 0..<2 {
            let saved = agent.execute(MemoryRequest(operation: "remember", parameters: [
                "summary": .string("Reviewable rule \(i)"), "kind": .string("fact"), "evidence": .string("Verified fixture")
            ]))
            #expect(saved.ok)
        }
        let (window, view) = host(ProjectMemoryReviewView(path: parent.path, client: client), width: 1020)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.enabled("Approve for start-up (A)", in: view) }
        try #require(AXTree.press("Approve for start-up (A)", in: view))
        try await settle { AXTree.words(in: view).contains("1 decision ready") && AXTree.enabled("Undo", in: view) }

        let table = try #require(TableFit.tables(view).first)
        table.deselectAll(nil)
        try await settle { !AXTree.enabled("Approve for start-up (A)", in: view) }
        #expect(AXTree.enabled("Next memory", in: view))
        #expect(AXTree.enabled("Previous memory", in: view))
        #expect(AXTree.enabled("Undo", in: view))
        #expect(!AXTree.enabled("Keep for recall (K)", in: view))
        #expect(!AXTree.enabled("Disable (D)", in: view))

        try #require(AXTree.press("Undo", in: view))
        try await settle { AXTree.words(in: view).contains("0 decisions ready") && AXTree.enabled("Approve for start-up (A)", in: view) }
    }

    @Test func addMemoryDuringSearchDebounceStaysOpen() async throws {
        let fixture = MemoryWorkflowTests()
        let (home, parent, client) = try fixture.fixture()
        let project = try #require(try await client.setEnabled(path: parent.path, enabled: true).project)
        let agent = MemoryConnection(locations: Locations(home: home), path: parent.path, actor: "codex", project: project.id, profile: .agent)
        #expect(agent.execute(MemoryRequest(operation: "remember", parameters: [
            "summary": .string("Existing project rule"), "kind": .string("fact"), "evidence": .string("Fixture")
        ])).ok)

        let (window, view) = host(ProjectMemoryBrowser(path: parent.path, client: client).padding(), width: 880)
        defer { window.close(); window.contentViewController = nil }
        func fields(_ root: NSView) -> [NSTextField] {
            ((root as? NSTextField).map { [$0] } ?? []) + root.subviews.flatMap(fields)
        }
        try await settle {
            view.layoutSubtreeIfNeeded()
            return AXTree.words(in: view).contains("1 of 1 memory")
                && fields(view).contains(where: { $0.isEditable && $0.enclosingScrollView == nil })
        }

        let search = try #require(fields(view).first { $0.isEditable && $0.enclosingScrollView == nil })
        #expect(window.makeFirstResponder(search))
        if search.currentEditor() == nil { search.selectText(nil) }
        let editor = try #require((search.currentEditor() as? NSTextView) ?? (window.firstResponder as? NSTextView))
        editor.selectAll(nil)
        editor.insertText("unmatched-term", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await Task.sleep(for: .milliseconds(30))
        try #require(AXTree.press("Add memory", in: view))
        try await settle {
            view.layoutSubtreeIfNeeded()
            return AXTree.words(in: view).contains("New memory")
        }
        try await settle {
            view.layoutSubtreeIfNeeded()
            return AXTree.words(in: view).contains("No matching memories.")
        }
        #expect(AXTree.words(in: view).contains("New memory"))
    }

    @Test func memorySettingsEnforcesEightMemberCap() async throws {
        let fixture = MemoryWorkflowTests()
        let (_, repo, client) = try fixture.fixture()
        _ = try await client.setEnabled(path: repo.path, enabled: true)
        var names: [String] = []
        for index in 0..<9 {
            let name = "member-\(index)"
            let child = repo.appending(path: name)
            try fixture.gitRepository(child)
            _ = try await client.setEnabled(path: child.path, enabled: true)
            names.append(name)
        }
        var saved = false
        let (window, view) = host(ProjectMemorySettingsView(path: repo.path, client: client, onSaved: { saved = true }), width: 1040)
        defer { window.close(); window.contentViewController = nil }
        try await settle { AXTree.enabled("Save", in: view) && AXTree.words(in: view).contains("member-8") }
        #expect(AXTree.words(in: view).contains("Read memory from up to eight projects inside this folder"))

        for name in names.prefix(8) {
            try #require(AXTree.press(name, in: view))
        }
        try await settle { !AXTree.enabled("member-8", in: view) }
        #expect(!AXTree.enabled("member-8", in: view))
        #expect(AXTree.enabled("Save", in: view))

        try #require(AXTree.press("Save", in: view))
        try await settle { saved }
        #expect(try await client.snapshot(path: repo.path).project?.includes?.count == 8)
    }

    @Test func activityTableFitsRowsAndClearsStaleCrossCheckOnFailure() async throws {
        let fixture = MemoryWorkflowTests()
        let (_, repo, client) = try fixture.fixture()
        let project = try #require(try await client.setEnabled(path: repo.path, enabled: true).project)
        var record = fixture.record("activity-fit", path: repo.path)
        record.startedAt = Date()
        record.hostSurface = .codexTerminal
        record.memoryCalls = [MemoryCall(id: "r1", tool: "recall", at: Date(), outcome: "strong")]

        let model = InventoryFixture.model()
        let controller = NSHostingController(rootView: AnyView(
            ScrollView {
                ProjectMemoryActivityView(records: [record], path: repo.path, client: client, revision: 0)
                    .padding()
            }
            .environmentObject(model)
        ))
        let window = NSWindow(contentRect: NSRect(x: -8000, y: -8000, width: 760, height: 780),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        window.setContentSize(NSSize(width: 760, height: 780))
        defer { window.close(); window.contentViewController = nil }

        let view = controller.view
        try await settle {
            view.layoutSubtreeIfNeeded()
            return TableFit.tables(view).first(where: { $0.numberOfRows == 2 }) != nil
        }
        let table = try #require(TableFit.tables(view).first(where: { $0.numberOfRows == 2 }))
        let scroll = try #require(table.enclosingScrollView)
        try await settle {
            view.layoutSubtreeIfNeeded()
            let lastRow = table.rect(ofRow: table.numberOfRows - 1)
            return lastRow.maxY <= scroll.contentView.bounds.height + 1
        }
        #expect(table.rect(ofRow: table.numberOfRows - 1).maxY <= scroll.contentView.bounds.height + 1)

        // Expand optional recall feedback and verify cross-check text appears on the successful load.
        let feedback = try #require(AXTree.controls(in: view).first {
            $0.role == "AXDisclosureTriangle" && $0.words.contains("Optional recall feedback")
        }?.words.first)
        try #require(AXTree.press(feedback, in: view))
        try await settle { AXTree.words(in: view).contains { $0.contains("Engine counted") } }

        // Remove the project store so the next crossCheck fails; stale cross-check text must be cleared.
        try FileManager.default.removeItem(atPath: project.store)
        controller.rootView = AnyView(
            ScrollView {
                ProjectMemoryActivityView(records: [record], path: repo.path, client: client, revision: 1)
                    .padding()
            }
            .environmentObject(model)
        )
        try await settle { !AXTree.words(in: view).contains { $0.contains("Engine counted") } }
        #expect(!AXTree.words(in: view).contains { $0.contains("Engine counted") })
    }
}
