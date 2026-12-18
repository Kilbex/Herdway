import AppKit
import SwiftUI

// MARK: - Where a thing is on disk
//
// Projects and Sessions list things that live on disk — a working folder, a transcript, the database an agent
// keeps its sessions in — and the only way to reach one was the path printed beside it and two small icons in
// the detail pane. A row could not be right-clicked at all. This file is the vocabulary every way of getting
// there now shares: the right-click menus on both lists, File ▸ Reveal in Finder (⌥⌘R) and Edit ▸ Copy Path
// (⌥⌘C), the button beside each pane's title, the path trail under a project's name and ⌘↵ in the ⌘K palette.
// One value, so the path a menu names, the item Finder selects and the string Copy Path puts on the pasteboard
// cannot drift apart.

/// Something Herdway lists that has a place on disk.
struct DiskLocation: Hashable, Sendable, Identifiable {
    enum Kind: Hashable, Sendable {
        /// A project's working folder.
        case projectFolder
        /// A session's own file: a Claude Code transcript, a Codex rollout, an Antigravity conversation.
        case transcript
        /// The one database an agent keeps every session in. OpenCode and Copilot CLI have no file per session,
        /// so Finder selects the whole store, and every menu that offers it says so.
        case sessionStore(AgentKind)
        /// Any other path Herdway prints: a config file, a skill's folder, a hook script.
        case item
    }

    let kind: Kind
    /// Absolute, in the spelling the record carries.
    let path: String
    /// The last scan found nothing here. Only a project's folder carries the scan's answer; every other kind is
    /// asked when it is revealed, which is also when a folder that came back is found again.
    var knownMissing = false

    var id: String { path }
    /// Built from the string alone. `URL(fileURLWithPath:)` without `isDirectory` asks the disk whether the path
    /// is a folder, and this is read while a view is drawn — for a project under Desktop, Documents or Downloads,
    /// a `stat` that waits for as long as that folder's consent dialog is on screen.
    var url: URL { URL(fileURLWithPath: path, isDirectory: kind == .projectFolder) }
    /// What a sentence calls it: the folder's or the file's own name.
    var name: String { (path as NSString).lastPathComponent }

    /// A project's folder, with what the last scan found there.
    static func project(_ project: ProjectRecord) -> DiskLocation {
        DiskLocation(kind: .projectFolder, path: project.path, knownMissing: !project.exists)
    }

    /// The folder a session ran in, when its agent recorded one.
    ///
    /// Matched to the project list the way the Projects screen matches it — an agent's own spelling of the path,
    /// `/private/tmp` or a trailing slash, is not the list's — so a session in a project whose folder has gone is
    /// offered with that said, rather than as a folder Finder will then fail to find.
    static func project(of session: SessionRecord, in projects: [ProjectRecord]) -> DiskLocation? {
        let raw = session.projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard raw.hasPrefix("/") || raw.hasPrefix("~") else { return nil }
        let path = ProjectAssembler.normalize(raw)
        guard path != "/" else { return nil }
        let record = projects.first { $0.path == path }
        return DiskLocation(kind: .projectFolder, path: path, knownMissing: record.map { !$0.exists } ?? false)
    }

    /// The file a session lives in: its transcript, or the database that holds it.
    ///
    /// Nil for a `db:` record of an agent Herdway does not know the store of: a path it cannot name is not one
    /// to send Finder to.
    static func transcript(of session: SessionRecord) -> DiskLocation? {
        let path = session.transcriptPath
        if path.hasPrefix("db:") {
            switch path.split(separator: ":").dropFirst().first.map(String.init) {
            case "opencode": return DiskLocation(kind: .sessionStore(.opencode), path: SessionStores.openCodeDatabase.path)
            case "copilot": return DiskLocation(kind: .sessionStore(.copilot), path: SessionStores.copilotDatabase.path)
            case "cursor":
                return CursorSessions.source(from: path).map { DiskLocation(kind: .sessionStore(.cursor), path: $0.db.path) }
            default: return nil
            }
        }
        guard path.hasPrefix("/") else { return nil }
        return DiskLocation(kind: .transcript, path: path)
    }
}

// MARK: - What the menus say

extension DiskLocation {
    /// The line under a menu item: where Finder is about to go, short enough that the menu stays a menu.
    var menuSubtitle: String {
        let place = FinderPathText.compact(path)
        switch kind {
        case .sessionStore(let agent): return "\(agent.displayName)’s session database · \(place)"
        default: return knownMissing ? "No longer on disk · \(place)" : place
        }
    }

    /// The symbol beside Reveal: the Finder face where the system draws one, a folder that asks where it went for
    /// a folder that has gone, and a database for a store.
    var revealSymbol: String {
        if knownMissing { return "folder.badge.questionmark" }
        switch kind {
        case .sessionStore: return "cylinder.split.1x2"
        case .transcript: return "doc.text.magnifyingglass"
        case .projectFolder, .item: return FinderGlyph.finder
        }
    }

    /// ⌥ turns Reveal into Open, as it does in Finder's own menus: the folder's contents rather than the folder
    /// selected among its neighbours. Only for a folder that is there — a file has no contents to open onto.
    var opensAsFolder: Bool { kind == .projectFolder && !knownMissing }

    /// Whether the editor Settings names is worth offering: not for a database, which no editor reads.
    var opensInEditor: Bool { if case .sessionStore = kind { false } else { true } }

    /// The hover on the buttons that reveal it, with the chord that does the same from the keyboard.
    var revealHelp: String {
        switch kind {
        case .sessionStore(let agent):
            return "Reveal \(agent.displayName)’s session database in Finder (⌥⌘R). It holds every \(agent.displayName) session, not only this one."
        case .transcript:
            return "Reveal this session’s transcript, \(name), in Finder (⌥⌘R)"
        case .projectFolder, .item:
            return knownMissing
                ? "“\(name)” is no longer on disk. Finder shows the nearest folder above it that still exists (⌥⌘R)."
                : "Reveal “\(name)” in Finder (⌥⌘R)"
        }
    }
}

/// Paths the way a menu prints them.
enum FinderPathText {
    /// `path` with the home folder as `~`, shortened in the middle to at most `limit` characters.
    ///
    /// The head of the path and the whole of the last name survive, because those are what a person reads a
    /// path for: where it starts, and what it is. A Claude Code transcript's is `~/.claude/…/<uuid>.jsonl`.
    static func compact(_ path: String, limit: Int = 60) -> String {
        let display = FS.abbreviate(path)
        guard display.count > limit else { return display }
        var parts = display.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let leaf = parts.removeLast()
        // The longest head that still leaves room for "/…/" and the whole leaf. The full head never fits: it is
        // the path itself, with two more characters.
        var head: [String] = []
        for part in parts {
            guard ((head + [part]).joined(separator: "/") + "/…/" + leaf).count <= limit else { break }
            head.append(part)
        }
        let shortened = head.isEmpty ? "…/" + leaf : head.joined(separator: "/") + "/…/" + leaf
        return truncatingMiddle(shortened, limit: limit)
    }

    /// `text` at most `limit` characters long, with an ellipsis where the middle was.
    static func truncatingMiddle(_ text: String, limit: Int) -> String {
        guard text.count > limit, limit > 1 else { return text }
        let tail = (limit - 1) / 2 + (limit - 1) % 2
        return String(text.prefix(limit - 1 - tail)) + "…" + String(text.suffix(tail))
    }
}

/// The Finder face, where the system has one.
enum FinderGlyph {
    /// SF Symbols draws Finder's own face from macOS 26; before that, a folder says the same thing.
    static let finder = NSImage(systemSymbolName: "finder", accessibilityDescription: nil) != nil ? "finder" : "folder"
}

// MARK: - Where Finder is sent

/// Where Finder is sent for a path, once the disk has been asked.
enum FinderLanding: Equatable, Sendable {
    /// It is there: Finder selects it in its folder.
    case item(URL)
    /// It has gone: Finder opens the nearest folder above it that is still there — where the missing thing was,
    /// or as close to it as the disk still goes.
    case nearest(folder: URL, missing: URL)
    /// There is nothing to go to: not a path on this Mac.
    case nowhere
}

enum FinderHandoff {
    /// Pure, so a test can hand it any disk it likes.
    nonisolated static func landing(for path: String, exists: (String) -> Bool) -> FinderLanding {
        guard path.hasPrefix("/") else { return .nowhere }
        let target = fileURL(path)
        if exists(target.path) { return .item(target) }
        var folder = (target.path as NSString).deletingLastPathComponent
        while !folder.isEmpty {
            if exists(folder) { return .nearest(folder: URL(fileURLWithPath: folder, isDirectory: true), missing: target) }
            guard folder != "/" else { break }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return .nowhere
    }

    /// `path` as a file URL, with `.` and `..` and a trailing slash taken out by string alone: every Foundation
    /// call that also resolves symlinks or tells a folder from a file asks the disk to.
    nonisolated static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: URL(fileURLWithPath: path, isDirectory: false).standardized.path, isDirectory: false)
    }

    /// How long Reveal waits for the disk before asking Finder anyway.
    static let deadline: TimeInterval = 1.5

    /// `landing(for:exists:)` on a thread of its own, with a deadline.
    ///
    /// A `stat` under Desktop, Documents or Downloads waits for as long as macOS's consent dialog for that folder
    /// is on screen — the stall `GuardedIO` exists for — and the folders people keep projects in are exactly
    /// those three. A bare `Thread` rather than the cooperative pool, for `GuardedIO`'s reason: a call that does
    /// not come back must not park one of the few threads everything else runs on. Past the deadline Finder is
    /// asked for the item regardless, since Finder has its own access and answers for itself.
    static func resolve(_ path: String, exists: @escaping @Sendable (String) -> Bool,
                        deadline: TimeInterval = FinderHandoff.deadline) async -> FinderLanding {
        await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            Thread.detachNewThread { answer.give(landing(for: path, exists: exists)) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + deadline) {
                answer.give(path.hasPrefix("/") ? .item(fileURL(path)) : .nowhere)
            }
        }
    }

    /// Whichever of the disk and the clock answers first; the other is dropped.
    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<FinderLanding, Never>?
        init(_ continuation: CheckedContinuation<FinderLanding, Never>) { self.continuation = continuation }
        func give(_ landing: FinderLanding) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: landing)
        }
    }
}

/// What Reveal, Open and Copy Path do to the rest of the Mac.
///
/// Finder and the general pasteboard in the app. A test installs a recorder, so the suite neither opens Finder
/// windows on the Mac running it nor replaces what that person last copied — the same arrangement as
/// `AppModel.noticeDelivery`.
protocol FinderBridge: Sendable {
    /// Asked off the main thread, by `FinderHandoff.resolve`.
    func exists(_ path: String) -> Bool
    /// Finder, with `url` selected in its folder.
    @MainActor func select(_ url: URL)
    /// Finder, opened onto a folder's contents.
    @MainActor func open(folder: URL)
    @MainActor func copy(_ string: String)
}

struct SystemFinder: FinderBridge {
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
    @MainActor func select(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    /// A viewer rooted at the folder rather than `open(_:)`, which would launch a folder that is a package.
    @MainActor func open(folder: URL) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) }
    @MainActor func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }
}

/// The lines Reveal and Copy Path leave at the foot of the window.
enum FinderNotice {
    /// The whole absolute path, which is what went on the pasteboard, rather than the `~` form on screen.
    static func copied(_ path: String) -> String { "Copied \(path)" }

    static func nearest(missing: URL, folder: URL) -> String {
        let held = (missing.path as NSString).deletingLastPathComponent == folder.path
        return "“\(missing.lastPathComponent)” is no longer on disk. Finder is showing "
            + (held ? "the folder it was in, \(FS.abbreviate(folder.path))."
                    : "\(FS.abbreviate(folder.path)), the nearest folder that still exists.")
    }

    static func nowhere(_ path: String) -> String { "Finder has nothing to show for “\(path)”: it is not a path on this Mac." }
}

// MARK: - The editor Settings names

/// The editor Settings ▸ General ▸ Open files with names, as a menu offers it: by its own name and icon.
struct PreferredEditor: Hashable, Sendable {
    let name: String
    let bundleID: String

    /// Nil for "Default app", which is Finder for a folder — the item above it already — and whatever claims the
    /// file type otherwise, which a menu cannot name.
    static func named(_ key: String) -> PreferredEditor? {
        switch key {
        case "vscode": PreferredEditor(name: "VS Code", bundleID: "com.microsoft.VSCode")
        case "cursor": PreferredEditor(name: "Cursor", bundleID: "com.todesktop.230313mzl4w4u92")
        case "zed": PreferredEditor(name: "Zed", bundleID: "dev.zed.Zed")
        case "xcode": PreferredEditor(name: "Xcode", bundleID: "com.apple.dt.Xcode")
        default: nil
        }
    }

    /// The app's own icon at menu size, when it is installed. An editor that is not installed is not offered:
    /// `openInEditor` would fall back to the default app, and the item would have named the wrong one.
    @MainActor var installedIcon: NSImage? {
        if let cached = Self.icons[bundleID] { return cached }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        // A copy: the workspace may hand the same image to others, and this one is about to be resized.
        guard let icon = NSWorkspace.shared.icon(forFile: app.path).copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        Self.icons[bundleID] = icon
        return icon
    }
    @MainActor private static var icons: [String: NSImage] = [:]
}

// MARK: - The model's side

extension AppModel {
    /// Shows `location` in Finder: selected in its folder, or with `opening`, a folder opened onto its contents.
    /// When it has gone, Finder opens the nearest folder above it that is still there, and the window says so.
    @discardableResult
    func handOff(_ location: DiskLocation, opening: Bool = false) async -> FinderLanding {
        let finder = self.finder
        let landing = await FinderHandoff.resolve(location.path, exists: { finder.exists($0) })
        switch landing {
        case .item(let url):
            if opening { finder.open(folder: url) } else { finder.select(url) }
        case .nearest(let folder, let missing):
            finder.open(folder: folder)
            postFinderNotice(FinderNotice.nearest(missing: missing, folder: folder))
        case .nowhere:
            lastError = FinderNotice.nowhere(location.path)
        }
        return landing
    }

    func reveal(_ location: DiskLocation) { Task { await handOff(location) } }
    func openInFinder(_ location: DiskLocation) { Task { await handOff(location, opening: true) } }

    /// The absolute path, as Finder's own Copy as Pathname gives it: `~` means nothing inside quotes.
    func copyPath(_ location: DiskLocation) {
        finder.copy(location.path)
        postFinderNotice(FinderNotice.copied(location.path))
    }

    /// The editor to offer in a Finder menu, when Settings names one and it is installed.
    var installedEditor: (editor: PreferredEditor, icon: NSImage)? {
        guard let editor = PreferredEditor.named(preferences.externalEditor), let icon = editor.installedIcon else { return nil }
        return (editor, icon)
    }

    /// Not a change Herdway wrote a backup for, so the notice must not inherit the Undo of the one before it.
    private func postFinderNotice(_ notice: String) {
        noticeRecordID = nil
        actionNotice = notice
    }
}

// MARK: - The menu bar's side

extension FocusedValues {
    /// What File ▸ Reveal in Finder and Edit ▸ Copy Path act on: the project selected in Projects, or the file of
    /// the session selected in Sessions. Nil anywhere else, which is what greys the two items out.
    @Entry var finderSelection: DiskLocation?
}
