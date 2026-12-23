import Combine
import SwiftUI

/// Closing Herdway's last window leaves its menu bar dashboard and background readings available.
/// An explicit Quit (from the menu bar or the app menu) still terminates the process.
final class HerdwayApplicationDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) { LiveShortcut.shared.unregister() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
enum HerdwayMain {
    @MainActor static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--status-json"] || args == ["status", "--json"] {
            LocalStatus.printCached()
            return
        }
        HerdwayApp.main()
    }
}

struct HerdwayApp: App {
    @NSApplicationDelegateAdaptor(HerdwayApplicationDelegate.self) private var applicationDelegate
    @StateObject private var model = AppModel()

    /// Stamps the launch instant before any window exists, so `-herdway.readyFile` can report how long the
    /// window itself took as a separate number from how long the scan took.
    init() {
        Snapshotter.launchedAt = Date()
        // Before anything reads a setting: a copy that shipped under an earlier bundle identifier left the person's
        // settings in that identifier's domain (`EarlierSettings`). Not in the test host, which shares the app's
        // identifier and must leave the person's own domains alone.
        if !Self.isHostingTests && !Snapshotter.isScripted { EarlierSettings.importIfNeeded() }
        // Native forms resolve their initial text/control appearance while the window is created.
        // An explicit automation appearance must therefore be applied before any window exists.
        if !Self.isHostingTests, let scheme = Snapshotter.colorScheme {
            NSApplication.shared.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        }
        // Before any window: a click on a quota notice can be what launched the app, and the response reaches
        // only a delegate that was installed by the time the app finished launching. Not in the test host,
        // which must post nothing on the Mac running the suite.
        if !Self.isHostingTests { SystemNoticeDelivery.shared.install() }
        // macOS 27: a clicked table or list takes the keyboard again (see `TableClickFocus`).
        if !Self.isHostingTests { TableClickFocus.install() }
    }

    /// True when this process only exists to host the test bundle (`TEST_HOST` in project.yml). The suite
    /// drives the scanners itself; the app must not also scan, sample and rewrite its caches underneath them.
    nonisolated static var isHostingTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil || env["XCTestBundlePath"] != nil || env["XCTestSessionIdentifier"] != nil
    }

    var body: some Scene {
        // One window, not a group of them. The menu bar's links call `openWindow(id: "main")`, and on a
        // `WindowGroup` that opens another window every time rather than bringing back the one that is open:
        // measured with this scene shape and a menu-bar extra beside it, one window became three after two calls
        // (`main-AppWindow-1`…`-3`), while a `Window` stayed at one and still reopened from a Dock `reopen` event
        // once closed. Every extra window also drew the same change preview, since `pendingChange` is the
        // model's and not the window's.
        Window("Herdway", id: HerdwayWindow.main) {
            Group { if model.privacyMode { PrivacyDashboard() } else { ContentView() } }
                .environmentObject(model)
                .environment(\.locale, model.activeLocale)
                .defaultAppStorage(Preferences.store)
                .herdwaySettingsAccess(model)
                .preferredColorScheme(Snapshotter.colorScheme)
                .frame(minWidth: 1040, minHeight: 680)
                .background(WindowVisibilityObserver { model.setMainWindowVisible(Snapshotter.isScripted ? true : $0) })
                .task {
                    if !Self.isHostingTests {
                        if !Snapshotter.isScripted && model.preferences.globalLiveShortcut { model.setLiveShortcut(true) }
                        await model.bootstrap()
                        if !Snapshotter.isScripted { model.updateSchedule.start() }
                    }
                }
                .task { if !Self.isHostingTests { await Snapshotter.runIfRequested(model: model) } }
        }
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1360, height: 900)
        .commands { HerdwayCommands(model: model) }

        Settings {
            Group { if model.privacyMode { PrivacyDashboard() } else { SettingsView() } }
                .environmentObject(model)
                .environment(\.locale, model.activeLocale)
        }

        // Help ▸ Herdway Help. A window of its own rather than a sheet, so it can sit beside the screen it explains.
        Window("Herdway Help", id: HerdwayWindow.help) {
            HelpView(signature: model.codeSignature)
                .environment(\.locale, model.activeLocale)
        }
        .defaultSize(width: 860, height: 620)

        // Help ▸ Diagnostic Report, also reachable from Settings ▸ Diagnostics.
        Window("Diagnostic Report", id: HerdwayWindow.diagnosticReport) {
            Group { if model.privacyMode { PrivacyDashboard() } else { DiagnosticReportView() } }
                .environmentObject(model)
                .environment(\.locale, model.activeLocale)
        }
        .defaultSize(width: 760, height: 640)

        // Help ▸ Check for Updates…, also Settings ▸ General. A window of its own like the report: it has to work with
        // the main window closed, which a sheet cannot. Never restored at launch — nothing about the check happens
        // unless it was asked for, and a window that came back by itself would look as if it had been.
        Window("Check for Updates", id: HerdwayWindow.updates) {
            UpdateCheckView()
                .environmentObject(UpdateChecker.shared)
                .environment(\.locale, model.activeLocale)
        }
        .defaultSize(width: 560, height: 540)

        // Help ▸ What's New, and the sidebar pulse card the first time a new build is opened (T84). A window
        // of its own for the reason the report has one: it must open with the main window closed.
        Window("What's New", id: HerdwayWindow.whatsNew) {
            WhatsNewView()
                .environmentObject(model)
                .environment(\.locale, model.activeLocale)
        }
        .defaultSize(width: 560, height: 640)

        Window("Report a Problem", id: HerdwayWindow.reportProblem) {
            ReportProblemView()
                .environment(\.locale, model.activeLocale)
        }
            .windowResizability(.contentSize)

        MenuBarExtra {
            Group { if model.privacyMode { PrivacyDashboard(compact: true) } else { MenuBarContentView() } }
                .environmentObject(model)
                .environment(\.locale, model.activeLocale)
                .onAppear { model.setMenuPopoverVisible(true) }
                .onDisappear { model.setMenuPopoverVisible(false) }
        } label: {
            if model.privacyMode {
                Label("Herdway · Privacy Mode", systemImage: "eye.slash")
                    .environment(\.locale, model.activeLocale)
            } else {
                MenuBarQuotaLabel().environmentObject(model).environment(\.locale, model.activeLocale)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

/// Reports whether the hosting macOS `Window` is actually visible on screen (not closed, miniaturized,
/// or fully occluded), allowing background polling to skip invisible SwiftUI view updates.
private struct WindowVisibilityObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    final class TrackingView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private weak var observedWindow: NSWindow?
        private var observers = Set<AnyCancellable>()
        private var lastReported: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach(to: window)
        }

        private func attach(to window: NSWindow?) {
            guard observedWindow !== window else {
                report(window: window)
                return
            }
            observers.removeAll()
            observedWindow = window
            guard let window else {
                emit(false)
                return
            }
            let center = NotificationCenter.default
            let names: [NSNotification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.willCloseNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didBecomeKeyNotification,
                NSWindow.didBecomeMainNotification,
            ]
            for name in names {
                let isClose = (name == NSWindow.willCloseNotification)
                center.publisher(for: name, object: window)
                    .receive(on: RunLoop.main)
                    .sink { [weak self, weak window] _ in
                        guard let self else { return }
                        if isClose { self.emit(false) } else { self.report(window: window) }
                    }
                    .store(in: &observers)
            }
            report(window: window)
        }

        @MainActor private func report(window: NSWindow?) {
            guard let window else { emit(false); return }
            let visible = window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
            emit(visible)
        }

        @MainActor private func emit(_ value: Bool) {
            guard lastReported != value else { return }
            lastReported = value
            onChange?(value)
        }
    }

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onChange = onChange
    }
}


/// The ids of the app's windows, so a menu item and a button cannot open a window by a misspelt name.
enum HerdwayWindow {
    static let main = "main"
    static let help = "help"
    static let diagnosticReport = "diagnostic-report"
    static let updates = "updates"
    static let whatsNew = "whats-new"
    static let reportProblem = "report-problem"
}

extension FocusedValues {
    @Entry var workspaceSearchPresented: Binding<Bool>?
}

struct HerdwayCommands: Commands {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @FocusedValue(\.workspaceSearchPresented) private var workspaceSearchPresented
    /// The project selected in Projects, or the file of the session selected in Sessions; nil elsewhere.
    @FocusedValue(\.finderSelection) private var finderSelection

    var body: some Commands {
        // Quit through the model, which closes an open sheet first: AppKit ignores a quit while one is attached.
        CommandGroup(replacing: .appTermination) {
            Button(model.keepOnMenuQuit ? "Close Window and Keep Running" : "Quit Herdway") { model.menuQuit() }
                .keyboardShortcut("q", modifiers: .command)
            if model.keepOnMenuQuit { Button("Quit Herdway Completely") { model.quit() } }
        }
        CommandGroup(after: .toolbar) {
            Toggle("Privacy Mode", isOn: $model.privacyMode).keyboardShortcut("p", modifiers: [.command, .shift])
        }
        CommandGroup(after: .newItem) {
            Button("Jump to…") {
                if let workspaceSearchPresented {
                    workspaceSearchPresented.wrappedValue = true
                    // Attach the palette's field editor before AppKit dispatches the next keystroke.
                    NSApp.keyWindow?.contentView?.layoutSubtreeIfNeeded()
                } else {
                    openWindow(id: HerdwayWindow.main)
                    let m = model
                    Task { @MainActor in m.showQuickNavigation = true }
                }
            }
                .keyboardShortcut("k", modifiers: .command)
            Divider()
            Button("Refresh Everything") { refresh() }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.isScanBusy)
            Divider()
            // The right-click menus' first item, for the selection, with the chord VS Code and Cursor give it —
            // the editors most people reading their agents' sessions already have in their fingers. Neither
            // ⌥⌘R nor ⌥⌘C is in AppKit's standard menus for a document-less app.
            Button("Reveal in Finder") { if let target = finderSelection { let m = model; Task { @MainActor in m.reveal(target) } } }
                .keyboardShortcut("r", modifiers: [.option, .command])
                .disabled(finderSelection == nil)
            Button("Reveal Herdway Backups in Finder") { revealBackups() }
        }
        // Beside Copy, where Finder keeps its own Copy as Pathname.
        CommandGroup(after: .pasteboard) {
            Button("Copy Path") { if let target = finderSelection { let m = model; Task { @MainActor in m.copyPath(target) } } }
                .keyboardShortcut("c", modifiers: [.option, .command])
                .disabled(finderSelection == nil)
        }
        // The seven sidebar rows in the order they are drawn, and the way back to the first of them. A menu
        // item is the only way a document-less SwiftUI app can own a chord, and Go is where a Mac user looks
        // for navigation; the ⌘K palette prints the same keys for anyone who looks there instead. None of
        // ⌘1–⌘7 or ⌥⌘← appears in the standard menus AppKit gives this app (File, Edit, View, Window, Help),
        // and neither is one of the two chords Herdway already answers.
        CommandMenu("Go") {
            ForEach(SidebarSection.allCases) { section in item(.section(section)) }
            Divider()
            item(.backToOverview)
        }
        // ⌘F sits in Edit, beside the Find group AppKit puts there. That group's items validate against the
        // first responder — they are enabled only while something is answering `performFindPanelAction:`,
        // which in this app means a text field is already being edited — so this item takes the chord in
        // every other case, which is the case it exists for: moving focus into a search field you are not in.
        CommandGroup(after: .textEditing) {
            item(.findInSection)
        }
        // The Help menu held one item, which opened the team's product brief bundled into the app (priorities,
        // open questions, pointers to files only the repository has). It now holds what a person who did not
        // build Herdway needs; see `HelpGuide`.
        CommandGroup(replacing: .help) {
            Button("Herdway Help") { openWindow(id: HerdwayWindow.help) }
                .keyboardShortcut("?", modifiers: .command)
            Button("Quick Start") {
                model.preferences.showQuickStart = true
                model.navigate(to: .overview, anchor: QuickStartCard.anchor)
                openWindow(id: HerdwayWindow.main)
            }
            Button("Welcome to Herdway") {
                openWindow(id: HerdwayWindow.main)
                let m = model
                Task { @MainActor in m.reopenWelcome() }
            }
            Button("What's New") { openWindow(id: HerdwayWindow.whatsNew) }
            Divider()
            Button("Diagnostic Report…") { openWindow(id: HerdwayWindow.diagnosticReport) }
            Button("Report a Problem…") { openWindow(id: HerdwayWindow.reportProblem) }
            // Manual checks start here, in Settings ▸ General, or in the update window.
            // UpdateSchedule uses the same feed reader only after explicit weekly opt-in.
            Button("Check for Updates…") {
                openWindow(id: HerdwayWindow.updates)
                Task { @MainActor in UpdateChecker.shared.check() }
            }
        }
    }

    /// One menu item per chord, built from `HerdwayShortcut` so the key, the title and what it does cannot
    /// drift apart from what the palette says about them.
    private func item(_ shortcut: HerdwayShortcut) -> some View {
        Button(shortcut.title) {
            switch shortcut {
            case .section, .backToOverview: openWindow(id: HerdwayWindow.main)
            case .findInSection: break
            }
            let m = model
            Task { @MainActor in shortcut.perform(on: m) }
        }
            .keyboardShortcut(shortcut.shortcut)
    }

    private func refresh() { let m = model; Task { @MainActor in await m.refreshAll(reason: .manual) } }
    private func revealBackups() { let m = model; Task { @MainActor in m.revealBackupsFolder() } }
}
