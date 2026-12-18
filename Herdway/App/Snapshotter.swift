import AppKit
import SwiftUI

/// Debug/automation hook: `Herdway -herdway.launchSection skills -herdway.screenshot /tmp/skills.png [-herdway.windowSize 1440x900]`
/// opens the given section, waits for the first scan, writes a PNG of the window content and quits.
///
/// The argument keeps its name and its whole vocabulary: `skills`, `hooks`, `plugins`, `switches` and the
/// rest still resolve, now to a tab inside the section that holds them.
enum Snapshotter {
    static var launchDestination: NavDestination? {
        UserDefaults.standard.string(forKey: "herdway.launchSection").flatMap { NavDestination.resolve($0) }
    }
    static var screenshotPath: String? { UserDefaults.standard.string(forKey: "herdway.screenshot") }
    /// Appearance overrides only apply to an explicit automation run, never a normal launch.
    static var colorScheme: ColorScheme? {
        guard screenshotPath != nil || readyFile != nil else { return nil }
        switch UserDefaults.standard.string(forKey: "herdway.appearance") {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
    static var windowSize: NSSize {
        let s = UserDefaults.standard.string(forKey: "herdway.windowSize") ?? "1440x900"
        let p = s.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? NSSize(width: p[0], height: p[1]) : NSSize(width: 1440, height: 900)
    }

    static var readyFile: String? { UserDefaults.standard.string(forKey: "herdway.readyFile") }

    /// A session to select once the index has landed, so the timeline pane's own build can be timed on the
    /// shipped build. `SessionRecord.id` ("claude|<uuid>"), a bare session id, or `largest` for the biggest
    /// transcript the index holds — which is the one T3's acceptance is about.
    static var launchSession: String? { UserDefaults.standard.string(forKey: "herdway.launchSession") }

    /// Opens the ⌘K palette with this query once the first scan has landed, so a capture can show what it
    /// finds. An empty string opens it with nothing typed.
    static var paletteQuery: String? { UserDefaults.standard.string(forKey: "herdway.palette") }

    /// Leaves the app in the background for a scripted run, so a capture taken while someone is working does not
    /// take the keyboard from them. A scripted launch used to activate itself at `ready`, and whatever was being
    /// typed in another app went into Herdway instead — into the palette's search field, on one run here.
    /// `tools/first_screen_check.sh` needs the window key and does not pass it.
    static var staysInBackground: Bool { UserDefaults.standard.bool(forKey: "herdway.background") }

    /// True for a run a script started — one that writes a ready file or a screenshot. Such a run never opens on
    /// the first-launch welcome unless it asks for it: it is measuring a launch, and the welcome parks the scan.
    nonisolated static func hasOutputRequest(screenshot: Bool, ready: Bool, memoryReport: Bool) -> Bool { screenshot || ready || memoryReport }
    static var isScripted: Bool { hasOutputRequest(screenshot: screenshotPath != nil, ready: readyFile != nil, memoryReport: memoryReportPath != nil) }

    /// `-herdway.welcome YES` opens on the welcome whatever the preferences say, so the sheet can be photographed.
    /// The capture is taken while it is up; the scan it holds never runs in that process.
    static var forcesWelcome: Bool { UserDefaults.standard.bool(forKey: "herdway.welcome") }

    /// `-herdway.diagnosticReport <path>` writes Help ▸ Diagnostic Report's text to a file once the scan is done, so
    /// a report can be read from a scripted run on a machine nobody is sitting at.
    static var memoryReportPath: String? { UserDefaults.standard.string(forKey: "herdway.memoryReport") }
    static var diagnosticReportPath: String? { UserDefaults.standard.string(forKey: "herdway.diagnosticReport") }

    /// When this process started, stamped by `HerdwayApp.init` before any window exists. Everything the ready
    /// file reports is measured from here.
    nonisolated(unsafe) static var launchedAt = Date()

    /// True once `first-paint` has been written, so a re-render does not write it again.
    nonisolated(unsafe) private static var paintNoted = false

    /// Appends a line to the ready file, creating it if needed.
    ///
    /// The file gets a line per milestone rather than one word, because the two questions it has to answer are
    /// different: "is there a window?" and "has the scan finished?". Conflating them is how a stall that left
    /// the window blank for 150 s looked, from a script, exactly like a slow scan.
    private static func appendReadyLine(_ line: String) {
        guard let readyFile else { return }
        try? FileManager.default.createDirectory(atPath: (readyFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: readyFile) {
            FileManager.default.createFile(atPath: readyFile, contents: nil)
        }
        guard let h = FileHandle(forWritingAtPath: readyFile) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data((line + "\n").utf8))
    }

    /// A milestone, written the moment it happens rather than collected at the end.
    ///
    /// The phase block below is written after the scan has finished and after a settle, so it can say what a
    /// phase *cost* but not *when its result reached the screen* — and round 5's acceptance is about the
    /// second of those: the quota card within a second of first paint, the cached session numbers within a
    /// second and a half. Those instants are stamped here, by the code that publishes them.
    static func note(_ line: String) {
        guard readyFile != nil else { return }
        appendReadyLine(line)
    }

    /// Called from the window's first render. The window is on screen; nothing about the scan is claimed.
    @MainActor
    static func notePaint() {
        guard !paintNoted else { return }
        paintNoted = true
        // The pid, written by the process that owns it. `tools/launch_check.sh` measures idle CPU with
        // `ps -o cputime` and has to know which process to ask about; `pgrep -x Herdway` answers wrongly the
        // moment another copy is installed and running, and a wrong pid there does not fail — it reports a
        // number about somebody else.
        appendReadyLine("pid \(ProcessInfo.processInfo.processIdentifier)")
        appendReadyLine(String(format: "first-paint %.3f", Date().timeIntervalSince(launchedAt)))
    }

    @MainActor
    static func runIfRequested(model: AppModel) async {
        guard hasOutputRequest(screenshot: screenshotPath != nil, ready: readyFile != nil, memoryReport: memoryReportPath != nil) else { return }
        // Native Form text and inspector subwindows consult AppKit appearance. The SwiftUI-only override
        // paints dark backgrounds while some native labels retain light-mode ink. Match the native app
        // for an explicit capture; normal launches continue following the person's system appearance.
        if let colorScheme {
            NSApp.appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua)
        }
        // Wait for the first refresh to finish (bounded) — or for the welcome, which holds that refresh until a
        // person dismisses it and is itself what a `-herdway.welcome` run came to photograph.
        let deadline = Date().addingTimeInterval(400)
        while (model.isRefreshing || model.lastRefresh == nil) && !model.showWelcome && Date() < deadline { try? await Task.sleep(for: .milliseconds(300)) }
        // Select from the completed snapshot for repeatable capability UI checks. A normal launch never
        // reaches this hook; no new scan or process is started by selecting a context.
        if let project = UserDefaults.standard.string(forKey: "herdway.capabilityProject") {
            model.capabilityContext = project == "user" ? .user : .project(project)
        }
        if let raw = UserDefaults.standard.string(forKey: "herdway.capabilityAgent"), let agent = AgentKind(rawValue: raw) {
            model.capabilityBrowser.agent = agent
            if launchDestination?.section == .agents { model.agentRequest = agent }
        }
        // Resolve names against generated fixtures only when this explicit capture hook is requested.
        // Opening an inspector uses the real route and never starts an MCP check.
        if let target = UserDefaults.standard.string(forKey: "herdway.capabilityItem") {
            if target.hasPrefix("skill:"), let skill = model.inventory.skills(context: model.capabilityContext, agent: model.capabilityBrowser.agent)
                .first(where: { $0.name == String(target.dropFirst(6)) }) {
                model.open(.skill(skill.id))
            } else if target.hasPrefix("mcp:"), let server = model.capabilityMCPRecords
                .first(where: { $0.server.name == String(target.dropFirst(4)) && $0.state.availability != .overridden && $0.state.availability != .merged }) {
                model.open(.mcpServer(server.id))
            } else if target.hasPrefix("subagent:"), let agent = model.inventory.subagents.first(where: { $0.name == String(target.dropFirst(9)) }) {
                model.open(.subagent(agent.id))
            } else if target.hasPrefix("rule:"), let file = model.inventory.instructionFiles.first(where: { $0.path.hasSuffix(String(target.dropFirst(5))) }) {
                model.open(.instructionFile(file.id))
            } else if target.hasPrefix("command:"), let command = model.inventory.commands.first(where: { $0.name == String(target.dropFirst(8)) }) {
                model.open(.command(command.id))
            } else if target.hasPrefix("hook:"), let hook = model.inventory.hooks.first(where: { $0.event == String(target.dropFirst(5)) }) {
                // Hooks and plugins have no route of their own; the tab's selection is what opens the inspector.
                model.capabilityBrowser.selections[.hooks] = hook.id
            } else if target.hasPrefix("plugin:"), let plugin = model.inventory.plugins.first(where: { $0.name == String(target.dropFirst(7)) }) {
                model.capabilityBrowser.selections[.plugins] = plugin.id
            }
        }
        try? await Task.sleep(for: .seconds(2.5))
        if readyFile != nil {
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) { w.setContentSize(windowSize); w.center() }
            if !staysInBackground { NSApp.activate(ignoringOtherApps: true) }
            // What each phase cost, so a scripted run can see where a slow launch went without attaching a
            // sampler. The same numbers are on screen in Settings ▸ Diagnostics.
            for p in ScanPhase.allCases {
                guard let e = model.phases[p] else { continue }
                switch e.state {
                case .done(let s): appendReadyLine(String(format: "phase %-12@ %7.3f  %@", p.rawValue as NSString, s, e.detail as NSString))
                case .skipped(let why): appendReadyLine("phase \(p.rawValue) skipped  \(why)")
                case .pending, .running: appendReadyLine("phase \(p.rawValue) did not finish")
                }
            }
            appendReadyLine(String(format: "verdict %.3f  %d sentence(s): %@", model.verdictBuildSeconds,
                                   model.verdict.sentences.count,
                                   model.verdict.sentences.map(\.topic.rawValue).joined(separator: ",") as NSString))
            // What the status item would show, so a check script can hold the title to a width without a
            // screen capture of the menu bar.
            appendReadyLine("menu-title \(model.preferences.menuBarStyle.rawValue)  |\(model.menuQuota.title)|")
            // Q10 in the evidence ledger: the sidebar badge read 9, then 11, then 11, then 6 across launches
            // minutes apart, and no record of any launch said which findings those were — so whether the
            // movement was the live processes and the bench doing their job, or something else, could not be
            // told apart. One line per finding makes two ready files diff to the answer.
            appendReadyLine("findings \(model.needsYouCount) badged of \(model.findings.count) total · badge counts unreviewed high-priority findings · \(model.reviews.count) reviewed")
            for f in DoctorTriage.ranked(model.findings) { appendReadyLine("  finding \(f.severity.rawValue) \(f.id)") }
            let io = model.scanIO
            appendReadyLine(String(format: "reads ops=%d total=%.3f s slow=%d unreadable=%d timeouts=%d", io.operations, io.totalSeconds, io.slowest.count, io.unreadable.count, io.timeouts))
            for a in io.slowest.prefix(5) { appendReadyLine(String(format: "  read %6.3f s  %@", a.seconds, FS.abbreviate(a.path) as NSString)) }
            if paletteQuery != nil { model.showQuickNavigation = true }
            if let path = diagnosticReportPath {
                let found = await Task.detached { CrashReports.scan() }.value
                try? DiagnosticReport.render(model.diagnosticReportInput(crashes: found.summaries, unreadableCrashReports: found.unreadable))
                    .write(toFile: path, atomically: true, encoding: .utf8)
            }
            appendReadyLine(String(format: "ready %.3f", Date().timeIntervalSince(launchedAt)))
        }
        if let path = memoryReportPath {
            guard !model.isRefreshing, model.lastRefresh != nil, !model.showWelcome else { note("memory-report failed: scan did not complete"); return }
            await model.refreshSystemStates()
            do { try await ProjectMemoryClient().exportPilotReport(records: model.sessions.sessions, days: 14, destination: URL(fileURLWithPath: path), availability: model.availabilityReport(days: 14)) }
            catch { note("memory-report failed: " + error.localizedDescription) }
        }
        guard let path = screenshotPath else { return }
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && !($0.className.contains("StatusBar")) && $0.sheetParent == nil }) else { NSApp.terminate(nil); return }
        window.setContentSize(windowSize)
        window.center()
        if !staysInBackground { NSApp.activate(ignoringOtherApps: true) }
        try? await Task.sleep(for: .seconds(1.5))
        // A sheet is a window of its own, which `cacheDisplay` on the main window's view does not draw; the welcome
        // is photographed as the sheet it is.
        if let png = capture(window.attachedSheet ?? window) { try? png.write(to: URL(fileURLWithPath: path)) }
        // Through the model: a `-herdway.welcome` capture has the sheet up, and AppKit will not quit under it — the
        // first version of this left the process running after its screenshot.
        model.quit()
    }

    /// A PNG of the window's content, composited over the window background.
    ///
    /// `cacheDisplay(in:to:)` draws what the view hierarchy draws and nothing else: the window's own
    /// background material is not part of it, so the bitmap came back transparent, which a PNG stores as
    /// black. In dark mode that happened to look almost right; in light mode the whole capture was
    /// black-on-black with every primary label invisible and only the coloured text legible. Filling the
    /// window background first — under the window's own appearance, so a light window is captured light —
    /// gives the same image a person sees.
    ///
    /// One thing it still cannot do: the sidebar draws through an `NSVisualEffectView`, which `cacheDisplay`
    /// renders as nothing whatever the background is, so that column comes out empty. `tools/shot.sh` takes a
    /// real window capture (`screencapture -l`) and is the one to use when the sidebar has to be in the shot.
    @MainActor
    static func capture(_ window: NSWindow) -> Data? {
        guard let view = window.contentView else { return nil }
        let requestedAppearance = colorScheme.flatMap { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) }
        note("capture-appearance app=\(NSApp.effectiveAppearance.name.rawValue) window=\(window.effectiveAppearance.name.rawValue) view=\(view.effectiveAppearance.name.rawValue) requested=\(requestedAppearance?.name.rawValue ?? "system")")
        // SwiftUI can retain a distinct native presentation appearance. Resolve dynamic AppKit colors
        // under the explicit capture appearance as well as the SwiftUI color scheme.
        let drawingAppearance = requestedAppearance ?? window.effectiveAppearance
        if let requestedAppearance {
            window.appearance = requestedAppearance
            view.appearance = requestedAppearance
        }
        let bounds = view.bounds
        guard bounds.width >= 1, bounds.height >= 1,
              let content = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        // Native sidebar cells resolve dynamic colors while drawing. A scripted dark window can have a
        // different appearance from the process, so capture under the window's appearance as well.
        drawingAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: bounds, to: content)
        }
        // A rep of our own rather than a second `bitmapImageRepForCachingDisplay`: that call can hand back the
        // view's cached rep, so the two were the same object and compositing it over itself left the
        // transparent pixels transparent — which is the black this exists to remove.
        let scale = window.backingScaleFactor
        guard let composed = NSBitmapImageRep(bitmapDataPlanes: nil,
                                              pixelsWide: Int((bounds.width * scale).rounded()),
                                              pixelsHigh: Int((bounds.height * scale).rounded()),
                                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                              colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        composed.size = bounds.size
        guard let ctx = NSGraphicsContext(bitmapImageRep: composed) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        drawingAppearance.performAsCurrentDrawingAppearance {
            // Not `window.backgroundColor`: a SwiftUI window's is clear, so filling with it left the sidebar
            // — which draws through an `NSVisualEffectView` that `cacheDisplay` does not render either —
            // black while the content area came out light.
            NSColor.windowBackgroundColor.setFill()
            bounds.fill()
        }
        content.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        ctx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return composed.representation(using: .png, properties: [:])
    }
}
