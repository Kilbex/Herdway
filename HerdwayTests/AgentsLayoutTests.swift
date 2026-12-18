import AppKit
import SwiftUI
import Testing
@testable import Herdway

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct AgentsLayoutTests {
    private static let longProject = "/work/" + String(repeating: "long-project-directory/", count: 12) + "workspace"

    private func model() -> AppModel {
        let model = InventoryFixture.model()
        model.inventory.agents = AgentKind.allCases.map {
            AgentStatus(kind: $0, homeExists: true, cliPath: nil, version: "1.0", homePath: "/h/\($0.rawValue)",
                        dataSizeBytes: 1_024, lastActivity: nil)
        }
        model.capabilityBrowser.additionalProjects = ["/work/app", Self.longProject]
        return model
    }

    private func contextPickerFrame(in view: NSView) throws -> NSRect {
        func search(_ element: AnyObject, depth: Int = 0) -> NSRect? {
            guard depth < 80 else { return nil }
            if (element.accessibilityRole?() ?? nil) == .popUpButton {
                return (element as? NSAccessibilityElementProtocol)?.accessibilityFrame()
            }
            for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                if let frame = search(child as AnyObject, depth: depth + 1) { return frame }
            }
            return nil
        }
        let found = AXTree.with { search(view) }
        let frame = try #require(found, "missing context picker")
        let window = try #require(view.window)
        return view.convert(window.convertFromScreen(frame), from: nil)
    }

    /// A menu's longest option must not set the width of its closed control, even before it is selected.
    @Test func contextControlsFitWithLongProjectPaths() async throws {
        let model = model()
        let (window, host) = RightClick.host(CapabilityContextControls(wraps: true).environmentObject(model),
                                             size: NSSize(width: 320, height: 160))
        defer { window.close() }
        for context in [CapabilityContext.all, .project(Self.longProject), .user] {
            model.capabilityContext = context
            for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(25)) }
            let pickerFrame = try contextPickerFrame(in: host)
            #expect(pickerFrame.minX >= -1 && pickerFrame.maxX <= 321, "picker: \(pickerFrame) in a 320 pt pane")
            let choose = AXFrames.frame(of: "Choose working directory…", in: host)
            let frame = try #require(choose)
            #expect(frame.minX >= -1 && frame.maxX <= 321, "directory button: \(frame) in a 320 pt pane")
        }
    }

    private struct Shell: View {
        @EnvironmentObject var model: AppModel
        var body: some View {
            NavigationSplitView {
                SidebarView(selection: .constant(.agents))
                    .navigationSplitViewColumnWidth(min: 210, ideal: 232, max: 280)
            } detail: {
                AgentsView(tab: .constant(.installed))
                    .navigationTitle("Agents")
                    .groupBoxStyle(HerdwayCardStyle())
            }
            .frame(minWidth: 1_040, minHeight: 680)
        }
    }

    /// Real native split panes, long menu entries, every agent, and both window widths. Neither the window nor the
    /// detail may grow to the picker's ideal width, and wrapping must keep the context actions and all six cards usable.
    @Test func agentsStayInsideTheWindow() async throws {
        let model = model()
        let controller = NSHostingController(rootView: Shell().environmentObject(model).defaultAppStorage(InMemoryDefaults()))
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: 1_360, height: 900),
                              styleMask: [.titled, .resizable, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.toolbarStyle = .unified
        window.orderFront(nil)
        defer { window.close() }
        for width in [1_040.0, 1_360.0] {
            window.setContentSize(NSSize(width: width, height: 900))
            for agent in AgentKind.allCases {
                model.agentRequest = agent
                model.capabilityContext = agent == .codex ? .project(Self.longProject) : .all
                for _ in 0..<12 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(25)) }
                #expect(abs(window.contentRect(forFrameRect: window.frame).width - width) < 1)
                let pickerFrame = try contextPickerFrame(in: controller.view)
                #expect(pickerFrame.minX >= 430 && pickerFrame.maxX <= width + 1, "picker: \(pickerFrame)")
                for label in ["Installed", "Choose working directory…", "Configuration coverage"] {
                    let found = AXFrames.frame(of: label, in: controller.view)
                    let frame = try #require(found, "missing \(label)")
                    #expect(frame.minX >= 210 && frame.maxX <= width + 1, "\(label): \(frame) in a \(width) pt window")
                }
                for category in InventoryTab.allCases {
                    let summary = model.inventory.capabilitySummary(category, agent: agent, context: model.capabilityContext)
                    let label = "Open \(category.title) for \(agent.displayName), \(summary.total) found, \(summary.available) available, \(summary.unknown) unknown"
                    let found = AXFrames.frame(of: label, in: controller.view)
                    let frame = try #require(found)
                    #expect(frame.minX >= 430 && frame.maxX <= width + 1 && frame.width >= 150,
                            "\(category): \(frame) in a \(width) pt window")
                }
            }
        }
    }
}
