import Testing
import Foundation
import AppKit
import SwiftUI
@testable import Herdway

// Reveal in Finder, in Projects and Sessions. The rules — where a record is on disk, where Finder is sent when it
// has gone, how a path is shortened for a menu, how the trail folds — are pure and asserted without a window. The
// menus are asserted as the NSMenu SwiftUI actually builds for a right-click on the real list and the real table,
// and their items are performed against a recording Finder: the suite opens no Finder window on the Mac running
// it and leaves that person's clipboard alone.

/// Finder and the pasteboard, as a test sees them.
final class RecordingFinder: FinderBridge, @unchecked Sendable {
    private let present: Set<String>
    /// How long each existence check takes, to stand in for a consent dialog on screen.
    private let stall: TimeInterval
    @MainActor private(set) var selected: [URL] = []
    @MainActor private(set) var opened: [URL] = []
    @MainActor private(set) var copied: [String] = []

    init(present: Set<String> = [], stall: TimeInterval = 0) {
        self.present = present
        self.stall = stall
    }

    func exists(_ path: String) -> Bool {
        if stall > 0 { Thread.sleep(forTimeInterval: stall) }
        return present.contains(path)
    }
    @MainActor func select(_ url: URL) { selected.append(url) }
    @MainActor func open(folder: URL) { opened.append(folder) }
    @MainActor func copy(_ string: String) { copied.append(string) }
}

enum FinderFixtures {
    static func project(_ path: String, exists: Bool = true) -> ProjectRecord {
        ProjectRecord(path: path, name: URL(fileURLWithPath: path).lastPathComponent, exists: exists, isGitRepo: true,
                      agents: [.claude: ProjectAgentUsage(sessions: 3)], localSkillCount: 0, localAgentCount: 0,
                      localCommandCount: 0, localHookCount: 0, localMCPCount: 0, instructionFileCount: 0,
                      hasProjectMCPJson: false, lastUsed: Date())
    }

    static func session(_ id: String, agent: AgentKind = .claude, project: String, transcript: String) -> SessionRecord {
        SessionRecord(agent: agent, sessionId: id, projectPath: project, title: "Session \(id)", firstPrompt: "",
                      startedAt: Date(), endedAt: Date(), models: ["claude-opus-5"], usage: TokenUsage(input: 10),
                      costEstimate: 0.01, turns: 2, userMessages: 1, toolCalls: [:], toolResultChars: [:],
                      skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: 1_000,
                      lastContextTokens: 2_000, contextWindow: 200_000, transcriptPath: transcript, transcriptBytes: 4_096,
                      cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
    }

    /// A model whose preferences live in a throwaway domain — the test host shares the app's bundle id, so the
    /// standard domain is the person's own Settings — and whose Finder is `finder`.
    ///
    /// The editor is seeded in the suite's registration domain, which is memory only. Set through `Preferences` it
    /// was written to ~/Library/Preferences, and removing the domain afterwards still left an empty file there.
    @MainActor static func model(finder: RecordingFinder, editor: String = "default") -> AppModel {
        let defaults = MemoryDefaults(suiteName: TestSandbox.defaultsDomain("finder"))!
        var stored = Preferences.Stored()
        stored.externalEditor = editor
        defaults.set((try? JSONEncoder().encode(stored)) ?? Data(), forKey: Preferences.key)
        let model = AppModel(preferences: Preferences(defaults: defaults))
        model.finder = finder
        return model
    }
}

// MARK: - Where a record is on disk

@Suite struct DiskLocationTests {
    @Test func aSessionIsItsTranscriptOrTheDatabaseThatHoldsIt() throws {
        let claude = FinderFixtures.session("a", project: "/w/app", transcript: "/h/.claude/projects/-w-app/a.jsonl")
        #expect(DiskLocation.transcript(of: claude) == DiskLocation(kind: .transcript, path: "/h/.claude/projects/-w-app/a.jsonl"))

        let opencode = FinderFixtures.session("b", agent: .opencode, project: "/w/app", transcript: "db:opencode:ses_1")
        let store = try #require(DiskLocation.transcript(of: opencode))
        #expect(store.kind == .sessionStore(.opencode))
        #expect(store.path == SessionStores.openCodeDatabase.path)

        let copilot = FinderFixtures.session("c", agent: .copilot, project: "/w/app", transcript: "db:copilot:7")
        #expect(DiskLocation.transcript(of: copilot)?.path == SessionStores.copilotDatabase.path)

        // A store Herdway cannot name, or no path at all: nothing to send Finder to.
        #expect(DiskLocation.transcript(of: FinderFixtures.session("d", project: "/w", transcript: "db:somethingelse:1")) == nil)
        #expect(DiskLocation.transcript(of: FinderFixtures.session("e", project: "/w", transcript: "")) == nil)
    }

    /// The session's own spelling is matched the way the Projects list matches it, so a project whose folder has
    /// gone is offered with that said.
    @Test func aSessionsProjectCarriesWhatTheScanFoundThere() throws {
        let projects = [FinderFixtures.project("/tmp/gone", exists: false), FinderFixtures.project("/w/app")]
        let gone = try #require(DiskLocation.project(of: FinderFixtures.session("a", project: "/private/tmp/gone/", transcript: "/t"), in: projects))
        #expect(gone.path == "/tmp/gone")
        #expect(gone.knownMissing)
        #expect(DiskLocation.project(of: FinderFixtures.session("b", project: "/w/app", transcript: "/t"), in: projects)?.knownMissing == false)
        // A folder the list does not know is offered as it is, and asked about when it is revealed.
        #expect(DiskLocation.project(of: FinderFixtures.session("c", project: "/w/other", transcript: "/t"), in: projects)?.knownMissing == false)
        // No folder recorded, or the root: no project item.
        #expect(DiskLocation.project(of: FinderFixtures.session("d", project: "", transcript: "/t"), in: projects) == nil)
        #expect(DiskLocation.project(of: FinderFixtures.session("e", project: "/", transcript: "/t"), in: projects) == nil)
    }

    @Test func theMenuSaysWhereFinderIsAboutToGo() {
        let home = FS.home.path
        #expect(DiskLocation(kind: .projectFolder, path: home + "/code/app").menuSubtitle == "~/code/app")
        #expect(DiskLocation(kind: .projectFolder, path: home + "/code/app", knownMissing: true).menuSubtitle == "No longer on disk · ~/code/app")
        #expect(DiskLocation(kind: .sessionStore(.opencode), path: home + "/.local/share/opencode/opencode.db").menuSubtitle
                == "OpenCode’s session database · ~/.local/share/opencode/opencode.db")
        // ⌥ opens a folder that is there; a file, a store or a folder that has gone has nothing to open onto.
        #expect(DiskLocation(kind: .projectFolder, path: "/w/app").opensAsFolder)
        #expect(!DiskLocation(kind: .projectFolder, path: "/w/app", knownMissing: true).opensAsFolder)
        #expect(!DiskLocation(kind: .transcript, path: "/w/a.jsonl").opensAsFolder)
        // No editor opens a database.
        #expect(!DiskLocation(kind: .sessionStore(.copilot), path: "/c.db").opensInEditor)
        #expect(DiskLocation(kind: .transcript, path: "/w/a.jsonl").opensInEditor)
    }

    /// A transcript's path is 90-odd characters, and a menu that wide is a wall. The head and the whole file name
    /// survive the shortening, because they are what the path is read for.
    @Test func aLongPathKeepsItsHeadAndItsWholeName() {
        let home = FS.home.path
        let transcript = home + "/.claude/projects/-Users-someone-Desktop-workspace-example-app/fb597e67-c7f8-4487-8f79-491a0110f4f2.jsonl"
        let short = FinderPathText.compact(transcript)
        #expect(short == "~/.claude/…/fb597e67-c7f8-4487-8f79-491a0110f4f2.jsonl")
        #expect(short.count <= 60)
        #expect(FinderPathText.compact(home + "/code/app") == "~/code/app")
        // Outside home the root stays a slash.
        #expect(FinderPathText.compact("/Volumes/Work/" + String(repeating: "deep/", count: 12) + "leaf.txt") == "/Volumes/Work/deep/deep/deep/deep/deep/deep/deep/…/leaf.txt")
        // A name longer than the limit on its own is cut in its middle, keeping its extension.
        let long = FinderPathText.compact("/" + String(repeating: "n", count: 80) + ".jsonl")
        #expect(long.count == 60)
        #expect(long.hasSuffix(".jsonl") && long.contains("…"))
        #expect(FinderPathText.truncatingMiddle("abcdefghij", limit: 5) == "ab…ij")
        #expect(FinderPathText.truncatingMiddle("abc", limit: 5) == "abc")
    }
}

// MARK: - Where Finder is sent

@Suite struct FinderLandingTests {
    @Test func somethingThereIsSelectedWhereItIs() {
        #expect(FinderHandoff.landing(for: "/w/app/", exists: { $0 == "/w/app" }) == .item(URL(fileURLWithPath: "/w/app")))
    }

    /// A project renamed or moved since the scan: Finder opens the folder it was in, where its new name is.
    @Test func somethingGoneOpensTheNearestFolderStillThere() {
        let disk: Set<String> = ["/", "/w"]
        #expect(FinderHandoff.landing(for: "/w/app/src/main.swift", exists: disk.contains)
                == .nearest(folder: URL(fileURLWithPath: "/w", isDirectory: true), missing: URL(fileURLWithPath: "/w/app/src/main.swift")))
        #expect(FinderHandoff.landing(for: "/Volumes/Unplugged/app", exists: { $0 == "/" })
                == .nearest(folder: URL(fileURLWithPath: "/", isDirectory: true), missing: URL(fileURLWithPath: "/Volumes/Unplugged/app")))
    }

    @Test func somethingThatIsNotAPathGoesNowhere() {
        #expect(FinderHandoff.landing(for: "", exists: { _ in true }) == .nowhere)
        #expect(FinderHandoff.landing(for: "db:opencode:1", exists: { _ in true }) == .nowhere)
        #expect(FinderHandoff.landing(for: "/a/b", exists: { _ in false }) == .nowhere)
    }

    /// A consent dialog on screen holds a `stat` for as long as nobody answers it. Past the deadline Finder is
    /// asked for the item regardless: it has its own access.
    @Test func aDiskThatDoesNotAnswerIsNotWaitedOn() async {
        let started = Date()
        let landing = await FinderHandoff.resolve("/w/app", exists: { _ in Thread.sleep(forTimeInterval: 3); return false },
                                                  deadline: 0.2)
        #expect(landing == .item(URL(fileURLWithPath: "/w/app")))
        #expect(Date().timeIntervalSince(started) < 2)
    }

    @Test func theNoticeSaysWhereFinderWentInstead() {
        let parent = FinderNotice.nearest(missing: URL(fileURLWithPath: FS.home.path + "/code/old-app"),
                                          folder: URL(fileURLWithPath: FS.home.path + "/code", isDirectory: true))
        #expect(parent == "“old-app” is no longer on disk. Finder is showing the folder it was in, ~/code.")
        let higher = FinderNotice.nearest(missing: URL(fileURLWithPath: FS.home.path + "/code/gone/old-app"),
                                          folder: URL(fileURLWithPath: FS.home.path + "/code", isDirectory: true))
        #expect(higher == "“old-app” is no longer on disk. Finder is showing ~/code, the nearest folder that still exists.")
    }
}

// MARK: - The model's side

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct FinderModelTests {
    @Test func revealSelectsTheThingAndOpenShowsItsContents() async {
        let finder = RecordingFinder(present: ["/w/app"])
        let model = FinderFixtures.model(finder: finder)
        let app = DiskLocation(kind: .projectFolder, path: "/w/app")
        #expect(await model.handOff(app) == .item(URL(fileURLWithPath: "/w/app")))
        #expect(finder.selected == [URL(fileURLWithPath: "/w/app")])
        await model.handOff(app, opening: true)
        #expect(finder.opened == [URL(fileURLWithPath: "/w/app")])
        // Nothing to say when Finder shows exactly what was asked for.
        #expect(model.actionNotice == nil && model.lastError == nil)
    }

    @Test func somethingGoneOpensItsFolderAndSaysSo() async {
        let finder = RecordingFinder(present: ["/", "/w"])
        let model = FinderFixtures.model(finder: finder)
        await model.handOff(DiskLocation(kind: .projectFolder, path: "/w/old-app", knownMissing: true))
        #expect(finder.selected.isEmpty)
        #expect(finder.opened == [URL(fileURLWithPath: "/w", isDirectory: true)])
        #expect(model.actionNotice == "“old-app” is no longer on disk. Finder is showing the folder it was in, /w.")
    }

    /// The whole path, as Finder's own Copy as Pathname gives it, and a notice that names it — without the Undo of
    /// whatever change the notice before it was about.
    @Test func copyPathCopiesTheWholePathAndSaysSo() {
        let finder = RecordingFinder()
        let model = FinderFixtures.model(finder: finder)
        model.noticeRecordID = "an-earlier-fix"
        model.copyPath(DiskLocation(kind: .transcript, path: FS.home.path + "/.claude/projects/p/a.jsonl"))
        #expect(finder.copied == [FS.home.path + "/.claude/projects/p/a.jsonl"])
        #expect(model.actionNotice == "Copied \(FS.home.path)/.claude/projects/p/a.jsonl")
        #expect(model.noticeRecordID == nil)
    }

    @Test func thePathsEveryPathLinkRevealsGoTheSameWay() async throws {
        let finder = RecordingFinder(present: ["/", "/etc"])
        let model = FinderFixtures.model(finder: finder)
        model.reveal("/etc/gone.conf")
        for _ in 0..<100 where finder.opened.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(finder.opened == [URL(fileURLWithPath: "/etc", isDirectory: true)])
    }
}

// MARK: - The trail

@Suite struct PathTrailModelTests {
    @Test func homeIsOneStepAndItsFoldersWearTheSidebarsSymbols() {
        let steps = PathTrailModel.segments(for: "/Users/sam/Desktop/project/app/", home: "/Users/sam", startupDisk: "Macintosh HD")
        #expect(steps.map(\.name) == ["sam", "Desktop", "project", "app"])
        #expect(steps.map(\.symbol) == ["house", "menubar.dock.rectangle", "folder", "folder.fill"])
        #expect(steps.map(\.role) == [.home, .folder, .folder, .leaf])
        #expect(steps.map(\.path) == ["/Users/sam", "/Users/sam/Desktop", "/Users/sam/Desktop/project", "/Users/sam/Desktop/project/app"])
    }

    @Test func aPathOutsideHomeStartsAtItsDisk() {
        let tmp = PathTrailModel.segments(for: "/private/tmp/scratch", home: "/Users/sam", startupDisk: "Macintosh HD")
        #expect(tmp.map(\.name) == ["Macintosh HD", "private", "tmp", "scratch"])
        #expect(tmp.first?.path == "/" && tmp.first?.symbol == "internaldrive")
        let volume = PathTrailModel.segments(for: "/Volumes/Work/app", home: "/Users/sam", startupDisk: "Macintosh HD")
        #expect(volume.map(\.name) == ["Work", "app"])
        #expect(volume.map(\.path) == ["/Volumes/Work", "/Volumes/Work/app"])
        #expect(volume.first?.symbol == "externaldrive")
        // Home itself is one step, and it is the thing.
        let only = PathTrailModel.segments(for: "/Users/sam", home: "/Users/sam", startupDisk: "Macintosh HD")
        #expect(only.map(\.role) == [.leaf] && only.first?.symbol == "house")
        // A path that shares home's prefix but is not inside it.
        #expect(PathTrailModel.segments(for: "/Users/samantha/app", home: "/Users/sam", startupDisk: "HD").first?.name == "HD")
        #expect(PathTrailModel.segments(for: "relative/path", home: "/Users/sam", startupDisk: "HD").isEmpty)
    }

    /// Narrower and narrower: the folders after the first step fold behind "…" one at a time, the first step and
    /// the thing itself last — and nothing is ever dropped, only folded.
    @Test func foldingKeepsWhereThePathStartsAndWhatItIs() {
        let steps = PathTrailModel.segments(for: "/Users/sam/Desktop/project/web/app", home: "/Users/sam", startupDisk: "HD")
        let layouts = PathTrailModel.layouts(steps)
        #expect(layouts.count == steps.count)
        for layout in layouts {
            var shown: [TrailSegment] = []
            for element in layout {
                switch element {
                case .segment(let s): shown.append(s)
                case .folded(let hidden): shown += hidden
                }
            }
            #expect(shown == steps, "a layout dropped or reordered a step")
            if case .segment(let last) = layout.last { #expect(last.role == .leaf) } else { Issue.record("the thing itself was folded") }
        }
        #expect(layouts[0].count == steps.count)
        #expect(layouts[1].count == steps.count, "folding one folder should swap it for the fold, not remove a slot")
        #expect(layouts.last?.count == 2)
        // Two steps or fewer have nothing to fold.
        #expect(PathTrailModel.layouts(Array(steps.prefix(2))).count == 1)
    }
}

// MARK: - ⌘↵ in the palette

@Suite struct PaletteRevealTests {
    @Test func onlyProjectsAndSessionsGoToFinder() {
        #expect(PaletteItem.Target.project(path: "/w").revealsInFinder)
        #expect(PaletteItem.Target.session(id: "claude|a").revealsInFinder)
        #expect(!PaletteItem.Target.skill(id: "s").revealsInFinder)
        #expect(!PaletteItem.Target.command(.refresh).revealsInFinder)
        #expect(!PaletteItem.Target.destination(NavDestination(section: .projects)).revealsInFinder)
    }

    @Test func theHintIsThereOnlyForARowItActsOn() {
        #expect(QuickNavigationView.keyHints(revealable: true).contains("⌘↵ to reveal in Finder"))
        #expect(!QuickNavigationView.keyHints(revealable: false).contains("⌘↵"))
        #expect(QuickNavigationView.keyHints(revealable: false) == "↑ ↓ to choose   ↵ to open   esc to close")
    }

    @Test func theKeyboardTopicNamesTheFinderChords() throws {
        let topic = try #require(HelpGuide.topics().first { $0.id == .shortcuts })
        let keys = topic.blocks.flatMap { block -> [String] in
            if case .keys(let rows) = block { return rows.map(\.keys) } else { return [] }
        }
        #expect(keys.contains("⌥⌘R") && keys.contains("⌥⌘C") && keys.contains("⌘↵"))
    }
}

// MARK: - The menus, as AppKit gets them

/// The NSMenu a right-click would pop up, asked of the same views AppKit asks. `menu(for:)` is what AppKit calls
/// on a right-click; SwiftUI fills the menu when it is about to open, which `menuNeedsUpdate` stands in for here.
@MainActor
enum RightClick {
    static func host<V: View>(_ root: V, size: NSSize) -> (NSWindow, NSHostingView<V>) {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        return (window, host)
    }

    static func event(at point: NSPoint, in window: NSWindow) -> NSEvent? {
        NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    /// The menu for row `row` of the first table `pick` accepts.
    static func menu(row: Int, in host: NSView, window: NSWindow, pick: (NSTableView) -> Bool) -> NSMenu? {
        func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        guard let table = tables(host).first(where: pick), row < table.numberOfRows else { return nil }
        table.layoutSubtreeIfNeeded()
        let rect = table.rect(ofRow: row)
        guard let event = event(at: table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: window),
              let menu = table.menu(for: event) else { return nil }
        menu.delegate?.menuNeedsUpdate?(menu)
        return menu
    }

    static func menu(at point: NSPoint, in host: NSView, window: NSWindow) -> NSMenu? {
        guard let event = event(at: point, in: window) else { return nil }
        let menu = host.hitTest(point)?.menu(for: event) ?? host.menu(for: event)
        if let menu { menu.delegate?.menuNeedsUpdate?(menu) }
        return menu
    }

    /// Each item as "title — subtitle", separators as "—", alternates marked with ⌥.
    static func lines(_ menu: NSMenu?) -> [String] {
        (menu?.items ?? []).compactMap { item in
            if item.isSeparatorItem { return "—" }
            if item.isHidden { return nil }
            let subtitle = item.subtitle.map { " — \($0)" } ?? ""
            return (item.isAlternate ? "⌥ " : "") + item.title + subtitle
        }
    }

    /// Sonoma has ordinary Open items; macOS 15 adds the ⌥ alternates.
    static func expected(_ lines: [String]) -> [String] {
        lines.map { line in
            var result = line
            if #unavailable(macOS 15) { result = result.replacingOccurrences(of: "⌥ ", with: "") }
            return result
        }
    }

    /// Runs the item titled `title`, as choosing it would.
    static func choose(_ title: String, in menu: NSMenu?) {
        guard let menu, let index = menu.items.firstIndex(where: { $0.title == title && !$0.isAlternate }) else {
            Issue.record("no item titled \(title)")
            return
        }
        menu.performActionForItem(at: index)
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct FinderMenuTests {
    private func settle(_ until: @escaping () -> Bool) async throws {
        for _ in 0..<150 where !until() { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// The acceptance: right-click a project and Reveal it. The menu names the folder before anything is chosen,
    /// and the row that was clicked is the row that is revealed.
    @Test func rightClickingAProjectRevealsItsFolder() async throws {
        let home = FS.home.path
        let app = home + "/code/example-app", other = home + "/code/other"
        let finder = RecordingFinder(present: [app, other])
        let model = FinderFixtures.model(finder: finder)
        model.inventory.projects = [FinderFixtures.project(app), FinderFixtures.project(other)]
        let (window, host) = RightClick.host(ProjectsView().environmentObject(model), size: NSSize(width: 1100, height: 700))
        defer { window.close() }

        // The list is the table with one column; the detail's tables have several.
        let menu = RightClick.menu(row: 1, in: host, window: window) { $0.tableColumns.count == 1 }
        let lines = RightClick.lines(menu)
        #expect(Array(lines.prefix(3)) == RightClick.expected(["Reveal in Finder — ~/code/other", "⌥ Open in Finder — ~/code/other", "Copy Path"]),
                "\(lines)")
        #expect(!lines.contains { $0.contains("Open in VS Code") || $0.contains("Open in Cursor") },
                "with Settings on Default app there is no editor to name")

        RightClick.choose("Reveal in Finder", in: menu)
        try await settle { !finder.selected.isEmpty }
        #expect(finder.selected == [FinderHandoff.fileURL(other)])

        RightClick.choose("Copy Path", in: RightClick.menu(row: 0, in: host, window: window) { $0.tableColumns.count == 1 })
        #expect(finder.copied == [app])
        #expect(model.actionNotice == "Copied \(app)")
    }

    /// A session's own file first, then the folder it ran in — each with the path it will show.
    @Test func rightClickingASessionOffersItsTranscriptThenItsProject() async throws {
        let home = FS.home.path
        let project = home + "/code/example-app"
        let transcript = home + "/.claude/projects/-code-example-app/fb597e67-c7f8-4487-8f79-491a0110f4f2.jsonl"
        let finder = RecordingFinder(present: [project, transcript])
        let model = FinderFixtures.model(finder: finder)
        model.inventory.projects = [FinderFixtures.project(project)]
        model.sessions.sessions = [FinderFixtures.session("s1", project: project, transcript: transcript)]
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }

        try await settle {
            host.layoutSubtreeIfNeeded()
            return TableFit.tables(host).contains { $0.tableColumns.count > 5 && $0.numberOfRows == 1 }
        }
        _ = try #require(TableFit.tables(host).first { $0.tableColumns.count > 5 && $0.numberOfRows == 1 })
        let menu = RightClick.menu(row: 0, in: host, window: window) { $0.tableColumns.count > 5 }
        #expect(Array(RightClick.lines(menu).prefix(8)) == RightClick.expected([
            "\(HandoffNote.title) — \(HandoffNote.menuSubtitle)",
            "—",
            "Reveal in Finder — ~/.claude/…/fb597e67-c7f8-4487-8f79-491a0110f4f2.jsonl",
            "Copy Path",
            "—",
            "Reveal Working Folder in Finder — ~/code/example-app",
            "⌥ Open Working Folder in Finder — ~/code/example-app",
            "Copy Working Folder Path",
        ]), "\(RightClick.lines(menu))")

        RightClick.choose("Reveal in Finder", in: menu)
        try await settle { !finder.selected.isEmpty }
        #expect(finder.selected == [FinderHandoff.fileURL(transcript)])
        RightClick.choose("Reveal Working Folder in Finder", in: menu)
        try await settle { finder.selected.count == 2 }
        #expect(finder.selected.last == FinderHandoff.fileURL(project))
    }

    /// OpenCode keeps every session in one database, and the menu says that is what Finder will show.
    @Test func aSessionInADatabaseRevealsTheDatabaseAndSaysSo() async throws {
        let finder = RecordingFinder(present: [SessionStores.openCodeDatabase.path])
        let model = FinderFixtures.model(finder: finder)
        model.sessions.sessions = [FinderFixtures.session("ses_1", agent: .opencode, project: "", transcript: "db:opencode:ses_1")]
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        defer { window.close() }

        try await settle {
            host.layoutSubtreeIfNeeded()
            return TableFit.tables(host).contains { $0.tableColumns.count > 5 && $0.numberOfRows == 1 }
        }
        _ = try #require(TableFit.tables(host).first { $0.tableColumns.count > 5 && $0.numberOfRows == 1 })
        let menu = RightClick.menu(row: 0, in: host, window: window) { $0.tableColumns.count > 5 }
        #expect(RightClick.lines(menu).first == RightClick.expected(["Reveal in Finder — OpenCode’s session database · \(FinderPathText.compact(SessionStores.openCodeDatabase.path))"]).first)
        #expect(!RightClick.lines(menu).contains { $0.hasPrefix("Reveal Working Folder") }, "no folder was recorded, so none is offered")
        RightClick.choose("Reveal in Finder", in: menu)
        try await settle { !finder.selected.isEmpty }
        #expect(finder.selected == [FinderHandoff.fileURL(SessionStores.openCodeDatabase.path)])
    }

    /// On a project's own page its sessions offer their own files and not the project again.
    @Test func aRecentSessionOnAProjectsPageOffersOnlyItsOwnFile() throws {
        let home = FS.home.path
        let project = home + "/code/example-app", transcript = home + "/.claude/projects/p/a.jsonl"
        let model = FinderFixtures.model(finder: RecordingFinder())
        let record = FinderFixtures.project(project)
        model.inventory.projects = [record]
        model.sessions.sessions = [FinderFixtures.session("a", project: project, transcript: transcript)]
        model.rebuildCoverage()
        let (window, host) = RightClick.host(ProjectDetail(project: record).environmentObject(model).groupBoxStyle(HerdwayCardStyle()),
                                             size: NSSize(width: 1100, height: 1400))
        defer { window.close() }

        // The recent-sessions table is the one whose first column is "When".
        let menu = RightClick.menu(row: 0, in: host, window: window) { $0.tableColumns.first?.title == "When" }
        #expect(RightClick.lines(menu) == RightClick.expected([
            "\(HandoffNote.title) — \(HandoffNote.menuSubtitle)",
            "—",
            "Reveal in Finder — ~/.claude/projects/p/a.jsonl",
            "Copy Path",
        ]), "\(RightClick.lines(menu))")
    }

    /// A folder that had gone at the last scan says so in the menu, before Finder is sent anywhere.
    @Test func aMissingFolderSaysSoInItsMenu() throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let gone = DiskLocation.project(FinderFixtures.project(FS.home.path + "/code/old-app", exists: false))
        let view = Color.clear.frame(width: 300, height: 60).contentShape(Rectangle())
            .contextMenu { FinderMenuItems(location: gone) }.environmentObject(model)
        let (window, host) = RightClick.host(view, size: NSSize(width: 300, height: 60))
        defer { window.close() }
        let lines = RightClick.lines(RightClick.menu(at: NSPoint(x: 150, y: 30), in: host, window: window))
        #expect(lines == RightClick.expected(["Reveal in Finder — No longer on disk · ~/code/old-app", "Copy Path"]), "\(lines)")
    }

    /// With an editor named in Settings and installed, the menu offers it by name; a database is never offered.
    @Test func theEditorSettingsNamesIsOfferedWhenItIsInstalled() throws {
        let model = FinderFixtures.model(finder: RecordingFinder(), editor: "xcode")
        // This Mac builds Herdway, so Xcode is here; on a Mac without it the item is correctly absent.
        try #require(model.installedEditor != nil)
        func lines(_ location: DiskLocation) -> [String] {
            let view = Color.clear.frame(width: 300, height: 60).contentShape(Rectangle())
                .contextMenu { FinderMenuItems(location: location) }.environmentObject(model)
            let (window, host) = RightClick.host(view, size: NSSize(width: 300, height: 60))
            defer { window.close() }
            return RightClick.lines(RightClick.menu(at: NSPoint(x: 150, y: 30), in: host, window: window))
        }
        #expect(lines(DiskLocation(kind: .transcript, path: "/t/a.jsonl")).last == "Open Transcript in Xcode")
        #expect(lines(DiskLocation(kind: .projectFolder, path: "/w/app")).last == "Open in Xcode")
        #expect(!lines(DiskLocation(kind: .sessionStore(.opencode), path: "/o.db")).contains { $0.contains("Xcode") })
    }

    /// The menu bar the test host built from `HerdwayCommands`: both items are where a Mac user looks for them,
    /// and neither chord is answered by anything else — a second ⌥⌘R would make one of the two do nothing.
    @Test func theMenuBarCarriesBothChordsOnce() async throws {
        for _ in 0..<40 where (NSApp.mainMenu?.items.count ?? 0) < 3 { try await Task.sleep(for: .milliseconds(50)) }
        var chords: [(chord: String, path: String)] = []
        func walk(_ menu: NSMenu, _ path: String) {
            for item in menu.items {
                if !item.keyEquivalent.isEmpty {
                    let mask = item.keyEquivalentModifierMask.intersection([.control, .option, .shift, .command])
                    chords.append(("\(mask.rawValue)|\(item.keyEquivalent.lowercased())", path + " ▸ " + item.title))
                }
                if let submenu = item.submenu { walk(submenu, path + " ▸ " + item.title) }
            }
        }
        walk(try #require(NSApp.mainMenu), "")
        let reveal = "\(NSEvent.ModifierFlags([.option, .command]).rawValue)|r"
        let copy = "\(NSEvent.ModifierFlags([.option, .command]).rawValue)|c"
        #expect(chords.filter { $0.chord == reveal }.map(\.path) == [" ▸ File ▸ Reveal in Finder"])
        #expect(chords.filter { $0.chord == copy }.map(\.path) == [" ▸ Edit ▸ Copy Path"])
    }

    /// A path label answers a right-click with the Finder menu, not AppKit's text menu of Cut, Paste and Font.
    @Test func aPathLabelOffersTheFinderMenu() throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let view = PathLink(path: FS.home.path + "/.claude/settings.json").frame(width: 400, height: 40, alignment: .leading).environmentObject(model)
        let (window, host) = RightClick.host(view, size: NSSize(width: 400, height: 40))
        defer { window.close() }
        let lines = RightClick.lines(RightClick.menu(at: NSPoint(x: 60, y: 20), in: host, window: window))
        #expect(lines.first == RightClick.expected(["Reveal in Finder — ~/.claude/settings.json"]).first, "\(lines)")
        #expect(!lines.contains("Paste"))
    }
}

// MARK: - Rendered for review

/// The project header, the trail at the widths it folds at and the session pane's button, laid out and — with
/// `HERDWAY_UI_REVIEW_DIR` set — written out as PNGs beside the other surfaces the suite renders.
@MainActor
@Suite(.sandboxedWrites, .serialized)
struct FinderSurfaceLayoutTests {
    @Test func theHeaderTheTrailAndTheButtonFitTheirFrames() throws {
        let home = FS.home.path
        let model = FinderFixtures.model(finder: RecordingFinder())
        let project = FinderFixtures.project(home + "/Desktop/workspace/example-app")
        let gone = FinderFixtures.project(home + "/Documents/archive/old-experiment", exists: false)
        model.inventory.projects = [project, gone]
        for scheme in [ColorScheme.light, .dark] {
            for width in [760.0, 1180.0] {
                try render(ProjectDetail(project: project).environmentObject(model).groupBoxStyle(HerdwayCardStyle())
                            .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                           size: NSSize(width: width, height: 260), name: "finder-project-header-\(Int(width))-\(scheme)")
            }
            try render(ProjectDetail(project: gone).environmentObject(model).groupBoxStyle(HerdwayCardStyle())
                        .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                       size: NSSize(width: 900, height: 200), name: "finder-project-missing-\(scheme)")
        }
        // The trail folding, narrower and narrower.
        for width in [520.0, 340.0, 250.0, 150.0] {
            try render(PathTrail(location: .project(project)).environmentObject(model).padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading).background(HerdwayTheme.canvas),
                       size: NSSize(width: width, height: 48), name: "finder-trail-\(Int(width))")
        }
        // The pane's own header. Its transcript is a name in the temporary folder that nothing creates, so the
        // timeline it starts building finds nothing and draws its placeholder under the header.
        var session = FinderFixtures.session("s1", project: project.path,
                                             transcript: NSTemporaryDirectory() + "herdway-finder-review-\(UUID().uuidString).jsonl")
        session.title = "Refine Herdway workspace and harden session evidence"
        model.sessions.sessions = [session]
        for scheme in [ColorScheme.light, .dark] {
            try render(SessionTimelinePane(session: session).environmentObject(model)
                        .background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                       size: NSSize(width: 900, height: 290), name: "finder-session-pane-\(scheme)")
        }
    }

    private func render<V: View>(_ root: V, size: NSSize, name: String) throws {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        #expect(host.frame.width.isFinite && host.frame.height.isFinite)
        #expect(abs(host.frame.width - size.width) < 1, "\(name) did not fit its width")
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
        }
    }
}
