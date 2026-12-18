import AppKit
import SwiftUI
import Testing
@testable import Herdway

/// Exercise the native constraint/display cycle, not just an offscreen image of each page in isolation.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct NavigationCrashTests {
    // SceneStorage requires a SwiftUI App scene. Use ordinary state for the test window's route while
    // keeping the production pages, native navigation split, toolbar and scan banner.
    private struct Shell: View {
        @EnvironmentObject var model: AppModel
        @State private var section: SidebarSection? = .projects
        var body: some View {
            NavigationSplitView {
                SidebarView(selection: $section)
                    .navigationSplitViewColumnWidth(min: 210, ideal: 232, max: 280)
            } detail: {
#if HERDWAY_NAVIGATION_BASELINE
                Group {
                    switch section {
                    case .projects: ProjectsView()
                    case .sessions: SessionsView()
                    case .inventory: InventoryView(tab: .constant(.skills))
                    default: DoctorView()
                    }
                }
                .navigationTitle(section?.title ?? "Herdway")
                .groupBoxStyle(HerdwayCardStyle())
                .safeAreaInset(edge: .top, spacing: 0) { ScanStatusBanner(section: section ?? .projects) }
#else
                WorkspaceDetail(section: section ?? .projects, inventoryTab: .constant(.skills), agentsTab: .constant(.installed))
#endif
            }
            .environment(\.colorScheme, model.isRefreshing ? .light : .dark)
            .onChange(of: model.sectionRequest) { _, next in
                if let next { section = next; model.sectionRequest = nil }
            }
        }
    }

    private func model() throws -> AppModel {
        let model = InventoryFixture.model()
        let count = ProcessInfo.processInfo.environment["HERDWAY_NAVIGATION_RECORDS"].flatMap(Int.init) ?? 120
        model.sessions = ScanInteractionResourceTests.index(count: max(120, count))
        // Open real chart content in the nested timeline split, not only the missing-file placeholder.
        let folder = TestSandbox.tempDirectory("navigation-transcripts")
        for i in 0..<12 {
            let lines = try (0..<3).map { request -> String in
                let object: [String: Any] = ["type": "assistant", "sessionId": "fixture-\(i)", "requestId": "r\(request)",
                    "timestamp": "2026-10-28T01:00:00.000Z",
                    "message": ["id": "m\(request)", "model": "claude-opus-5",
                                "usage": ["input_tokens": 1_000 + request * 300, "output_tokens": 50],
                                "content": [["type": "text", "text": "Fixture response"]]]]
                return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
            }
            let data = Data((lines.joined(separator: "\n") + "\n").utf8)
            let file = folder.appending(path: "\(i).jsonl")
            try data.write(to: file)
            model.sessions.sessions[i].transcriptPath = file.path
            model.sessions.sessions[i].transcriptBytes = Int64(data.count)
        }
        #expect(RequestTimeline.build(for: model.sessions.sessions[0], calibration: model.sessions.toolCalibration).points.count == 3)
        model.rebuildCoverage()
        model.isRefreshing = true
        model.phases[.sessions] = .init(state: .running, detail: "Indexing fixture sessions…")
        model.refreshStatus = "Indexing fixture sessions…"
        model.inventory.projects = (0..<40).map { i in
            ProjectRecord(path: "/fixture/project-\(i)", name: "Project \(i)", exists: true, isGitRepo: false,
                          agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0,
                          localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                          hasProjectMCPJson: false, lastUsed: nil)
        }
        return model
    }

    @Test func navigationAndInspectorDuringScanPublication() async throws {
        let model = try model()
        let firstIndex = model.sessions, firstProjects = model.inventory.projects
        model.sessions = SessionIndex()
        model.inventory.projects = []
        model.rebuildCoverage()
        let root = Shell().environmentObject(model).defaultAppStorage(InMemoryDefaults())
            .frame(minWidth: 1_040, minHeight: 680)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: 1_360, height: 900),
                              styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.toolbarStyle = .unified
        window.orderFront(nil)
        defer { window.close() }
        try await settle(window)
        #expect(await model.publishSessionIndex(firstIndex, revision: 1))
        model.inventory.projects = firstProjects
        try await settle(window)
        let initialFootprint = Memory.physicalFootprint()
        var peakFootprint = initialFootprint
        for round in 0..<12 {
            let width = round.isMultiple(of: 2) ? 1_040.0 : 1_360.0
            let height = round % 3 == 2 ? 680.0 : 900.0
            window.appearance = NSAppearance(named: round.isMultiple(of: 2) ? .aqua : .darkAqua)
            window.setContentSize(NSSize(width: width, height: height))
            for section in [SidebarSection.projects, .sessions, .inventory, .doctor, .sessions] {
                model.sectionRequest = section
                model.refreshStatus = round.isMultiple(of: 2) ? "Indexing…" : String(repeating: "Reading saved session history… ", count: 8)
                model.phases[.sessions] = .init(state: .running, detail: model.refreshStatus)
                if section == .sessions { model.sessionSelection = model.sessions.sessions[round].id }
                try await settle(window)
                if section == .sessions {
                    // The native toolbar lies outside the hosting controller's view.
                    let frame = try #require(window.contentView?.superview)
                    try #require(AXTree.press("Details", in: frame), "The Sessions inspector toggle must be exercised")
                    try await settle(window)
                    // Use the real publication path: replacement and derived summaries arrive while open.
                    var next = model.sessions
                    next.sessions[round].title = "Updated while Details is open: \(round)"
                    #expect(await model.publishSessionIndex(next, revision: model.sessionIndexRevision + 1))
                    try await settle(window)
                    // The native inspector animates for longer than a run-loop turn. Inspect its settled
                    // frame, while the earlier publication deliberately lands during the transition.
                    try await Task.sleep(for: .milliseconds(350))
                    try await settle(window)
                    // Native presentation is asynchronous; a busy Release build can outlast the
                    // nominal animation. Wait for the expected content, with a failure deadline,
                    // instead of treating 350 ms as proof that AppKit has published its AX tree.
                    let inspectorDeadline = ContinuousClock.now.advanced(by: .seconds(2))
                    var extraSettles = 0
                    while (!AXTree.contains("fixture-\(round)", in: controller.view)
                           || AXFrames.frame(of: "Copy handoff note", in: controller.view) == nil),
                          ContinuousClock.now < inspectorDeadline {
                        try await settle(window)
                        extraSettles += 1
                    }
                    if extraSettles > 0 {
                        print("NAVIGATION_INSPECTOR_SETTLE round=\(round) extraSettles=\(extraSettles) selection=\(model.sessionSelection ?? "nil")")
                    }
                    if round < 2, let output = ProcessInfo.processInfo.environment["HERDWAY_NAVIGATION_REVIEW_DIR"] {
                        let folder = URL(fileURLWithPath: output)
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "sessions-inspector-\(Int(width)).png"))
                    }
                    #expect(AXTree.contains("fixture-\(round)", in: controller.view))
                    let measured = AXFrames.frame(of: "Copy handoff note", in: controller.view)
                    let fieldFrame = try #require(measured)
                    #expect(fieldFrame.minX >= 0 && fieldFrame.maxX <= width + 1, "Inspector action must fit: \(fieldFrame)")
                    let scope = try #require(AXFrames.frame(of: "Conversation scope", in: controller.view))
                    #expect(scope.minX >= 210 && scope.minX <= 310 && scope.maxX < fieldFrame.minX,
                            "Timeline sizing must not displace the session filters: \(scope)")
                    let table = try #require(sessionTable(in: controller.view))
                    let scroll = try #require(table.enclosingScrollView)
                    let tableFrame = scroll.convert(scroll.bounds, to: controller.view)
                    #expect(tableFrame.minX >= 210 && tableFrame.minX <= 310 && tableFrame.maxX < fieldFrame.minX,
                            "The session table must stay in the main pane: \(tableFrame)")
                    #expect(AXTree.press("Details", in: frame))
                    try await settle(window)
                }
                #expect(abs(window.contentRect(forFrameRect: window.frame).width - width) < 1)
            }
            peakFootprint = max(peakFootprint, Memory.physicalFootprint())
            model.isRefreshing.toggle()
        }
        print("NAVIGATION_STRESS records=\(model.sessions.sessions.count) routes=60 inspectorToggles=48 publications=25 initialFootprint=\(initialFootprint) sampledPeakFootprint=\(peakFootprint) finalFootprint=\(Memory.physicalFootprint())")
    }

    private struct InspectorShell: View {
        @EnvironmentObject var model: AppModel
        let selected: Bool
        @Binding var shown: Bool
        var body: some View {
            Color.clear.herdwayInspector(isPresented: $shown) {
                Group {
                    if selected, let session = model.sessions.sessions.first { SessionInspector(session: session) }
                    else { EmptyHint(title: "No session selected", detail: "Select a row.", symbol: "sidebar.trailing") }
                }
                .takingOfferedSpace()
                .inspectorColumnWidth(min: 340, ideal: 420, max: 600)
            }
        }
    }

    @Test func inspectorHandlesEmptySelectionAndChangingContent() async throws {
        let model = try model()
        var shown = true
        let binding = Binding(get: { shown }, set: { shown = $0 })
        let makeRoot = { (selected: Bool) in
            InspectorShell(selected: selected, shown: binding).environmentObject(model)
        }
        let (window, host) = RightClick.host(makeRoot(false), size: NSSize(width: 808, height: 680))
        defer { window.close() }
        for selected in [false, true, false, true] {
            host.rootView = makeRoot(selected)
            try await settle(window)
            #expect(shown)
            #expect(abs(window.contentRect(forFrameRect: window.frame).width - 808) < 1)
            #expect(AXTree.contains(selected ? "Working folder" : "No session selected", in: host))
        }
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<3 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func sessionTable(in view: NSView) -> NSTableView? {
        if let table = view as? NSTableView, table.tableColumns.count > 5 { return table }
        return view.subviews.lazy.compactMap { sessionTable(in: $0) }.first
    }
}
