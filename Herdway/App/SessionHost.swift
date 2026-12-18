import AppKit
import Darwin

// MARK: - Back to the session
//
// A notice that an agent is waiting is half an answer; the other half is getting there. A live session is a process,
// and above every process that a person can see there is an app with a window: Terminal, iTerm, Ghostty, an editor
// whose integrated terminal it is, or the agent's own desktop app. Herdway already knows the process. This finds
// the app above it, so a card and a notice can bring that app forward (T82, docs/LIVE_PLAN.md).
//
// It stops at the app. Which tab or pane holds the session is the terminal's knowledge, and asking it means
// scripting it, which macOS gates behind an Automation prompt per app. The notice names the project and the
// session; the person finds the tab.

enum SessionHost {
    /// How far up the process tree to look. A shell inside a multiplexer inside a login inside a terminal is five;
    /// an editor's helper chain is about the same.
    static let maximumDepth = 32

    /// Pure: walks up from `pid` — the process itself first — until `app` knows one of them as a regular app.
    ///
    /// Nil when the walk reaches launchd, loops, or runs out: a session under tmux or sshd has no app above it
    /// on this Mac, and saying "Open Terminal" for it would open the wrong window.
    nonisolated static func host(of pid: Int32, parent: (Int32) -> Int32?, app: (Int32) -> LiveHostApp?) -> LiveHostApp? {
        var current = pid
        var seen: Set<Int32> = []
        for _ in 0..<maximumDepth {
            guard current > 1, seen.insert(current).inserted else { return nil }
            if let found = app(current) { return found }
            guard let next = parent(current) else { return nil }
            current = next
        }
        return nil
    }

    /// The kernel's answer for a process's parent, or nil when it has gone or may not be asked about.
    nonisolated static func parentPID(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Int32(exactly: info.pbi_ppid)
    }

    /// The app that owns `pid`, when it is one a person can switch to. An editor's helper processes are
    /// applications too, as far as AppKit is concerned, but with no Dock icon and no window of their own; the
    /// regular app above them is the one to bring forward. Herdway itself is never a host.
    @MainActor static func regularApp(_ pid: Int32) -> LiveHostApp? {
        guard pid != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular else { return nil }
        let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "the app"
        return LiveHostApp(pid: pid, name: name, bundlePath: app.bundleURL?.path, bundleID: app.bundleIdentifier)
    }

    /// The app above a live process on this Mac.
    @MainActor static func resolve(_ pid: Int32) -> LiveHostApp? {
        host(of: pid, parent: parentPID(of:), app: regularApp)
    }

    /// Brings `host` to the front. True when macOS was asked to and the app is still there.
    ///
    /// Through the workspace when the bundle is known: since macOS 14 an app in the background may not simply
    /// activate another, and Herdway is in the background whenever this is reached from a notification. Opening an
    /// app that is already running brings it forward without starting a second copy.
    @MainActor @discardableResult static func activate(_ host: LiveHostApp) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: host.pid), !app.isTerminated else { return false }
        if let url = app.bundleURL ?? host.bundlePath.map({ URL(fileURLWithPath: $0) }) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            return true
        }
        return app.activate(options: [.activateAllWindows])
    }
}

extension LiveStateCopy {
    /// The button that brings a session's app forward: "Open Ghostty".
    static func jumpTitle(_ host: LiveHostApp) -> String { "Open \(host.name)" }
    /// What it does and does not do, on hover.
    static func jumpHelp(_ host: LiveHostApp) -> String {
        "Bring \(host.name) to the front. Herdway does not pick the tab or pane: that would need permission to control \(host.name)."
    }
}
