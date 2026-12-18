import AppKit
import SwiftUI
import Testing
@testable import Herdway

/// A small native-window fixture: a row can exist and still be clipped underneath the navigation sidebar.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct ProjectsLayoutTests {
    private struct Shell: View {
        @EnvironmentObject var model: AppModel
        @State private var section: SidebarSection? = .doctor

        var body: some View {
            NavigationSplitView {
                SidebarView(selection: $section)
                    .navigationSplitViewColumnWidth(min: 210, ideal: 232, max: 280)
            } detail: {
                WorkspaceDetail(section: section ?? .doctor, inventoryTab: .constant(.skills), agentsTab: .constant(.installed))
            }
            .onChange(of: model.sectionRequest) { _, next in
                if let next { section = next; model.sectionRequest = nil }
            }
        }
    }

    @Test(arguments: [1_040, 1_360])
    func projectRowsStayBesideTheNavigationSidebar(width: Int) async throws {
        let domain = TestSandbox.defaultsDomain("projects-layout")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let model = AppModel(preferences: Preferences(defaults: defaults))
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = Date()
        let projects = ["Atlas", "a-long-project-folder-name", "Tools"].map { name in
            ProjectRecord(path: "/fixture/projects/\(name)", name: name, exists: true, isGitRepo: false,
                          agents: [:], localSkillCount: 0, localAgentCount: 0, localCommandCount: 0,
                          localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                          hasProjectMCPJson: false, lastUsed: nil)
        }
        let root = Shell().environmentObject(model).defaultAppStorage(defaults)
            .frame(minWidth: 1_040, minHeight: 680)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: width, height: 680),
                              styleMask: [.titled, .resizable, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.toolbarStyle = .unified
        window.orderFront(nil)
        defer { window.close() }
        try await settle(window)
        window.setContentSize(NSSize(width: width, height: 680))

        // Enter empty, publish three projects, then leave and return with a selection already available.
        model.sectionRequest = .projects
        try await settle(window)
        model.inventory.projects = projects
        try await settle(window)
        try checkRows(in: controller.view, count: projects.count, width: width)
        let originalSize = window.contentView!.bounds.size
        // Exercise the real workspace while progress appears and changes, as well as when it goes away.
        model.isRefreshing = true
        model.phases[.sessions] = .init(state: .running, detail: "Indexing sessions…")
        model.refreshStatus = "Indexing sessions…"
        try await settle(window)
        print("SCAN_LAYOUT width=\(width) initial=\(originalSize) during=\(window.contentView!.bounds.size) frame=\(window.frame)")
        #expect(abs(window.contentView!.bounds.height - originalSize.height) <= 1,
                "Starting a scan must not resize the window")
        try checkRows(in: controller.view, count: projects.count, width: width)
        if let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECTS_LAYOUT_REVIEW_DIR"] {
            // Let the one-time scan-state transition finish before capturing the visual evidence.
            try await Task.sleep(for: .milliseconds(350))
            let folder = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "scan-projects-\(width).png"))
        }
        model.refreshStatus = "Indexing Claude sessions (1,200/9,000)…"
        try await settle(window)
        try checkRows(in: controller.view, count: projects.count, width: width)
        model.isRefreshing = false
        try await settle(window)
        try checkRows(in: controller.view, count: projects.count, width: width)
        model.sectionRequest = .doctor
        try await settle(window)
        model.sectionRequest = .projects
        try await settle(window)
        try checkRows(in: controller.view, count: projects.count, width: width)

        // A scan uses the same status control on every destination, including the pages with inspectors.
        // Check the native sidebar pane before, during and after progress changes so a scan cannot push
        // any part of the workspace beyond the window again.
        for section in SidebarSection.allCases where section != .projects {
            model.isRefreshing = false
            model.sectionRequest = section
            try await settle(window)
            let before = try sidebarFrame(in: controller.view)
            model.isRefreshing = true
            model.refreshStatus = "Indexing sessions…"
            try await settle(window)
            let during = try sidebarFrame(in: controller.view)
            model.refreshStatus = "Indexing Claude sessions (1,200/9,000)…"
            try await settle(window)
            let updated = try sidebarFrame(in: controller.view)
            #expect(abs(during.minY - before.minY) <= 1 && abs(during.maxY - before.maxY) <= 1,
                    "Starting a scan moved \(section.title): before=\(before), during=\(during)")
            #expect(abs(updated.minY - before.minY) <= 1 && abs(updated.maxY - before.maxY) <= 1,
                    "Progress moved \(section.title): before=\(before), updated=\(updated)")
            model.isRefreshing = false
            try await settle(window)
        }

        if let output = ProcessInfo.processInfo.environment["HERDWAY_PROJECTS_LAYOUT_REVIEW_DIR"] {
            model.sectionRequest = .projects
            try await settle(window)
            let folder = URL(fileURLWithPath: output)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "projects-\(width).png"))
        }
    }

    private func checkRows(in host: NSView, count: Int, width: Int) throws {
        let tables = tables(in: host)
        let sidebar = try #require(tables.first { $0.numberOfRows == SidebarSection.allCases.count })
        let sidebarPane = try #require(splitPane(containing: sidebar))
        let sidebarFrame = sidebarPane.convert(sidebarPane.safeAreaRect, to: host)
        let list = try #require(tables.first { $0.numberOfRows == count && $0.tableColumns.count == 1 })
        // Native panes may extend under the sidebar's glass. Measure their safe content area
        // and rendered cells, whose content must remain inside it, rather than that background.
        let pane = try #require(splitPane(containing: list))
        let listFrame = pane.convert(pane.safeAreaRect, to: host)
        #expect(sidebarFrame.minY >= host.bounds.minY - 1 && sidebarFrame.maxY <= host.bounds.maxY + 1,
                "The sidebar must remain inside the window while scanning: sidebar=\(sidebarFrame), host=\(host.bounds)")
        #expect(listFrame.minY >= host.bounds.minY - 1 && listFrame.maxY <= host.bounds.maxY + 1,
                "Projects must remain inside the window while scanning: list=\(listFrame), host=\(host.bounds)")
        #expect(abs(listFrame.minX - sidebarFrame.maxX) <= 2,
                "Projects must start beside the navigation sidebar, not underneath it: sidebar=\(sidebarFrame), list=\(listFrame)")
        #expect(listFrame.width >= 260 && listFrame.width <= 381)
        #expect(listFrame.maxX < host.bounds.maxX)
        #expect(abs(host.bounds.width - CGFloat(width)) <= 1)
        var leadingEdges: [CGFloat] = []
        for row in 0..<count {
            let cell = try #require(list.view(atColumn: 0, row: row, makeIfNecessary: true))
            let frame = cell.convert(cell.bounds, to: host)
            leadingEdges.append(frame.minX)
            #expect(frame.minX >= sidebarFrame.maxX && frame.minX <= listFrame.minX + 32,
                    "Project row \(row) is clipped or over-indented: \(frame)")
            #expect(frame.maxX <= listFrame.maxX + 1)
            #expect(frame.width >= listFrame.width - 40)
            #expect(frame.minY >= listFrame.minY && frame.maxY <= listFrame.maxY)
        }
        #expect((leadingEdges.max() ?? 0) - (leadingEdges.min() ?? 0) <= 1,
                "Short and long project names must share one leading edge")
        print("PROJECTS_LAYOUT width=\(width) sidebar=\(sidebarFrame) list=\(listFrame) rowLeadingEdges=\(leadingEdges)")
    }

    private func tables(in view: NSView) -> [NSTableView] {
        ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap { tables(in: $0) }
    }

    private func sidebarFrame(in host: NSView) throws -> NSRect {
        let sidebar = try #require(tables(in: host).first { $0.numberOfRows == SidebarSection.allCases.count })
        let pane = try #require(splitPane(containing: sidebar))
        return pane.convert(pane.safeAreaRect, to: host)
    }

    private func splitPane(containing view: NSView) -> NSView? {
        var child = view
        while let parent = child.superview {
            if let split = parent as? NSSplitView, split.isVertical { return child }
            child = parent
        }
        return nil
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<3 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
