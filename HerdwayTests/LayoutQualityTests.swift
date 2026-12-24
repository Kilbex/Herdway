import AppKit
import SwiftUI
import Testing
@testable import Herdway

// The layout the UI-quality pass set (docs/UI_QUALITY_PLAN.md), held to what AppKit actually lays out: one leading edge
// for a page's chrome and its table, tables that end at their last row whatever scroller the person has chosen, and the
// Sessions table's default columns fitting the narrowest window.

/// Defaults that live in memory only, for `@AppStorage` under `.defaultAppStorage`: the test host shares the app's
/// bundle id, so the standard domain is the person's own Settings.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var held: [String: Any] = [:]

    convenience init(_ values: [String: Any] = [:]) {
        self.init(suiteName: TestSandbox.defaultsDomain("layout"))!
        held = values
    }

    override func object(forKey defaultName: String) -> Any? { lock.lock(); defer { lock.unlock() }; return held[defaultName] }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func set(_ value: Any?, forKey defaultName: String) { lock.lock(); held[defaultName] = value; lock.unlock() }
    override func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
}

// MARK: - The arithmetic of a fitted table

@Suite struct TableFitMeasurementTests {
    /// What the probe read is exact for the rows it read, and an average row for any other count until it reads again.
    @Test func theHeightIsExactForTheRowsReadAndAveragedOtherwise() {
        let read = TableFitMeasurement(chrome: 38, rowsHeight: 78, rowCount: 3)
        #expect(read.height(rows: 3) == CGFloat(116))
        #expect(read.height(rows: 5) == CGFloat(38 + 5 * 26))
        // An empty table keeps its header and one row's worth, as `TableMetrics` does.
        #expect(read.height(rows: 0) == 38 + TableMetrics.defaultRowHeight)
    }

    /// A table read with no rows knows nothing about its rows or its padding, so the estimate stands in for both.
    @Test func aTableReadEmptyEstimatesItsRows() {
        let empty = TableFitMeasurement(chrome: 28, rowsHeight: 0, rowCount: 0)
        #expect(empty.height(rows: 2) == 28 + 2 * TableMetrics.defaultRowHeight + 2 * TableMetrics.insetPadding)
    }

    /// Readings that differ by less than half a point are the same reading: a frame that moved by rounding is not a
    /// reason to lay the page out again.
    @Test func readingsWithinHalfAPointAreTheSame() {
        let a = TableFitMeasurement(chrome: 38, rowsHeight: 78, rowCount: 3)
        #expect(a.isClose(to: TableFitMeasurement(chrome: 38.3, rowsHeight: 77.8, rowCount: 3)))
        #expect(!a.isClose(to: TableFitMeasurement(chrome: 55, rowsHeight: 78, rowCount: 3)), "a legacy scroller is 17 pt")
        #expect(!a.isClose(to: TableFitMeasurement(chrome: 38, rowsHeight: 78, rowCount: 4)))
    }
}

// MARK: - The Sessions table's columns

@Suite struct SessionColumnTests {
    /// Seven columns by default — what a session was, whose, when, how long, how big, what it cost — and the rest a
    /// choice away.
    @Test func sevenColumnsAreShownByDefault() {
        let shown = SessionColumn.allCases.filter { $0.isVisible(in: TableColumnCustomization<SessionRecord>()) }
        #expect(shown == [.title, .project, .agent, .started, .duration, .tokens, .cost])
        #expect(!SessionColumn.optional.contains(.title), "Title cannot be hidden")
    }

    /// Only the choice of columns is remembered, and it comes back as it was chosen.
    @Test func theChoiceRoundTrips() {
        var customization = TableColumnCustomization<SessionRecord>()
        customization[visibility: SessionColumn.files.id] = .visible
        customization[visibility: SessionColumn.project.id] = .hidden
        let text = SessionColumnChoices.encode(customization)
        #expect(text == "project=0,files=1")
        let back: TableColumnCustomization<SessionRecord> = SessionColumnChoices.decode(text)
        #expect(SessionColumn.files.isVisible(in: back))
        #expect(!SessionColumn.project.isVisible(in: back))
        #expect(SessionColumn.tokens.isVisible(in: back), "a column nobody chose keeps its default")
        #expect(!SessionColumn.turns.isVisible(in: back))
    }

    /// Text that is not a choice — an old value, a column since removed, a hand edit — leaves the defaults alone, and
    /// nothing in it can hide the title.
    @Test func whatIsNotAChoiceIsIgnored() {
        let decoded: TableColumnCustomization<SessionRecord> = SessionColumnChoices.decode("title=0,gone=1,files=yes,,cost")
        for column in SessionColumn.allCases {
            #expect(column.isVisible(in: decoded) == column.isDefaultVisible, "\(column)")
        }
        #expect(SessionColumnChoices.encode(SessionColumnChoices.decode(nil) as TableColumnCustomization<SessionRecord>).isEmpty)
    }
}

// MARK: - Hosted: the Sessions table at the window's sizes

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct SessionsTableLayoutTests {
    /// The detail column at the narrowest window HerdwayApp allows (1,040 pt less the sidebar) and at its default size.
    nonisolated static let narrowestPane = NSSize(width: 808, height: 620)
    nonisolated static let defaultPane = NSSize(width: 1_128, height: 840)

    private func model(sessions count: Int) -> AppModel {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let now = Date()
        model.sessions.sessions = (0..<count).map { i in
            var record = FinderFixtures.session("s\(i)", agent: i.isMultiple(of: 3) ? .codex : .claude, project: "/w/atlas-web",
                                                transcript: "/t/s\(i).jsonl")
            record.title = "Investigate the dashboard layout shift after the tokenizer change, take \(i)"
            record.startedAt = now.addingTimeInterval(-Double(i + 1) * 3_600)
            record.endedAt = record.startedAt?.addingTimeInterval(1_500)
            return record
        }
        model.sessions.indexedAt = now
        model.sessions.coverage = [.claude: SessionCoverage(filesSeen: count, filesIndexed: count)]
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        return model
    }

    private static func sessionsTable(in view: NSView) -> NSTableView? {
        func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        return tables(view).first { $0.tableColumns.count > 5 }
    }

    /// The table SwiftUI built for `count` sessions in a pane of `size`, with the person's choice of columns `choices`,
    /// after the fit has had its say — with the scroll view's scrollers forced to the legacy style when `legacy` is set,
    /// as "Show scroll bars: Always" or a plugged-in mouse makes them.
    private func layOut(sessions count: Int, size: NSSize, choices: String = "", legacy: Bool,
                        _ check: (NSTableView, NSScrollView, NSView) throws -> Void) async throws {
        let store = InMemoryDefaults([SessionColumnChoices.defaultsKey: choices])
        let (window, host) = RightClick.host(SessionsView().environmentObject(model(sessions: count)).defaultAppStorage(store), size: size)
        defer { window.close() }
        var found: NSTableView?
        for _ in 0..<150 {
            host.layoutSubtreeIfNeeded()
            found = Self.sessionsTable(in: host)
            if found?.numberOfRows == count { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let table = try #require(found, "no sessions table")
        let scroll = try #require(table.enclosingScrollView)
        if legacy { scroll.scrollerStyle = .legacy }
        // The probe measures on the next turn of the run loop after a frame changes; give it several.
        for _ in 0..<15 {
            scroll.tile()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(table, scroll, host)
    }

    private static func hiddenOfLastRow(_ table: NSTableView, _ scroll: NSScrollView) -> CGFloat {
        let clip = scroll.contentView
        let shown = clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom
        return max(0, table.rect(ofRow: table.numberOfRows - 1).maxY - shown)
    }

    /// The defect this pass began with: a one-row result under a legacy horizontal scroller lost 14 of its 24 pt,
    /// because the table was capped at rows × 26 + 34 and the scroller is 17. Every column showing, the narrowest window:
    /// the table is wider than its pane, the scroller is there, and the last row is not under it.
    @Test(arguments: [1, 2, 6])
    func aShortResultIsNotCutByALegacyScroller(rows: Int) async throws {
        let every = SessionColumn.optional.map { "\($0.id)=1" }.joined(separator: ",")
        try await layOut(sessions: rows, size: Self.narrowestPane, choices: every, legacy: true) { table, scroll, _ in
            #expect(table.frame.width > scroll.contentView.frame.width, "every column is meant to overflow this pane")
            #expect(scroll.horizontalScroller?.isHidden == false, "the legacy horizontal scroller is meant to show")
            #expect(Self.hiddenOfLastRow(table, scroll) < 0.5,
                    "\(Self.hiddenOfLastRow(table, scroll)) pt of the last of \(rows) rows hidden under the scroller")
        }
    }

    /// The default columns fit the pane at the narrowest window and at the default one, scrollers and all, so the table
    /// opens with nothing off its right edge.
    @Test(arguments: [SessionsTableLayoutTests.narrowestPane, SessionsTableLayoutTests.defaultPane], [false, true])
    func theDefaultColumnsFitThePane(size: NSSize, legacy: Bool) async throws {
        try await layOut(sessions: 30, size: size, legacy: legacy) { table, scroll, _ in
            let shown = table.tableColumns.filter { !$0.isHidden }.map(\.title)
            #expect(shown.count == 7, "\(shown)")
            #expect(table.frame.width <= scroll.contentView.frame.width + 0.5,
                    "\(table.frame.width) pt of columns in a \(scroll.contentView.frame.width) pt pane at \(Int(size.width)) pt")
        }
    }

    /// Title takes the width the other columns do not need: at the default size it is the widest column by far.
    @Test func theTitleTakesTheSpareWidth() async throws {
        try await layOut(sessions: 8, size: Self.defaultPane, legacy: false) { table, _, _ in
            let widths = Dictionary(uniqueKeysWithValues: table.tableColumns.filter { !$0.isHidden }.map { ($0.title, $0.width) })
            let title = try #require(widths["Title"])
            #expect(title > 300, "\(widths)")
            #expect(widths.filter { $0.key != "Title" }.values.allSatisfy { $0 < title * 0.6 }, "\(widths)")
        }
    }

    /// The page's chrome and the table's first column start on one line: the search, the filters and the status line
    /// at the page gutter, and the text of the first column at the same place.
    @Test func theTableAndThePageShareOneLeadingEdge() async throws {
        try await layOut(sessions: 4, size: Self.defaultPane, legacy: false) { table, _, host in
            let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let cellX = cell.convert(cell.bounds, to: host).minX
            #expect(abs(cellX - Metrics.pagePadding) < 1, "the first column's text starts at \(cellX) pt")
            let scope = try #require(AXFrames.frame(of: "Conversation scope", in: host), "no scope picker")
            #expect(abs(scope.minX - Metrics.pagePadding) < 1, "the filters start at \(scope.minX) pt")
            let coverage = try #require(AXFrames.frame(of: "Coverage", in: host), "no status line")
            #expect(coverage.minX > Metrics.pagePadding, "the status line's link sits after its text, on the same line")
        }
    }
}

// MARK: - Hosted: the gutter on the other pages

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct PageGutterTests {
    /// The value `Metrics.tableInset` is derived from: where AppKit's inset-style table draws a cell, measured from its
    /// scroll view's leading edge. If a macOS release moves it, this says so before the pages drift off their gutter.
    @Test func theNativeCellInsetIsTheOneTheLayoutAssumes() throws {
        struct Row: Identifiable { let id: Int }
        let view = Table([Row(id: 0)]) { TableColumn("Name") { (_: Row) in Text("one") } }
        let (window, host) = RightClick.host(view, size: NSSize(width: 600, height: 200))
        defer { window.close() }
        for _ in 0..<6 { host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        let table = try #require(tables(host).first)
        let scroll = try #require(table.enclosingScrollView)
        let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let x = cell.convert(cell.bounds, to: scroll).minX
        #expect(abs(x - Metrics.nativeTableTextInset) < 0.5, "AppKit draws the cell \(x) pt in")
    }

    /// Live Runtime's process table sits in the page's own scroll, its first column on the gutter the header and the
    /// section titles start on — not 16 pt inside it — and its process ids are names, not quantities.
    @Test func theProcessTableIsOnTheGutterAndItsIdsAreNotGrouped() async throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        var snapshot = RuntimeSnapshot()
        snapshot.sampledAt = Date()
        snapshot.processes = [LiveProcess(pid: 60_761, ppid: 1, cpuPercent: 3.0, rssBytes: 450_000_000, elapsedSeconds: 6_000,
                                          command: "claude --resume", executable: "claude", agent: .claude, role: .agent,
                                          matchedMCPServer: nil, children: [], depth: 0)]
        model.runtime = snapshot
        let (window, host) = RightClick.host(RuntimeView().environmentObject(model), size: NSSize(width: 1_128, height: 900))
        defer { window.close() }
        var table: NSTableView?
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
            table = tables(host).first { $0.tableColumns.first?.title == "PID" }
            if table?.numberOfRows == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let found = try #require(table)
        let cell = try #require(found.view(atColumn: 0, row: 0, makeIfNecessary: true))
        let cellX = cell.convert(cell.bounds, to: host).minX
        #expect(abs(cellX - Metrics.pagePadding) < 1, "the process table's first column starts at \(cellX) pt")
        // The cell's own words: a table hosted off screen does not list its rows to the page's accessibility tree.
        let words = AXTree.words(in: cell)
        #expect(words.contains("60761"), "\(words)")
        #expect(!words.contains("60,761"))
    }

    @Test(arguments: [false, true]) func rulesCommandsExposesColumnsMenu(_ commands: Bool) async throws {
        #expect(!InstructionColumn.optional.contains(.file))
        #expect(!CommandColumn.optional.contains(.command))
        let model = InventoryFixture.model(rules: 3)
        model.capabilityBrowser.rulesMode = commands ? 1 : 0
        let store = InMemoryDefaults()
        let (window, host) = RightClick.host(RulesCommandsView().environmentObject(model).defaultAppStorage(store),
                                             size: NSSize(width: 868, height: 660))
        defer { window.close() }
        var hasColumns = false
        for _ in 0..<80 {
            host.layoutSubtreeIfNeeded()
            if AXTree.controls(in: host).contains(where: { $0.words.contains("Columns") }) {
                hasColumns = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(hasColumns, "RulesCommandsView must expose a Columns menu for \(commands ? "commands" : "instruction files")")
    }
}

/// Accessibility frames, relative to the view they are found under: what a person's pointer meets, found by the words
/// the element carries, so a test can place a SwiftUI control without an `NSView` of its own.
@MainActor
enum AXFrames {
    static func frame(of label: String, in root: NSView) -> NSRect? {
        guard let window = root.window else { return nil }
        let rootOnScreen = window.convertToScreen(root.convert(root.bounds, to: nil))
        func words(_ element: AnyObject) -> [String] {
            ["accessibilityLabel", "accessibilityTitle"].compactMap { name in
                let selector = NSSelectorFromString(name)
                guard let object = element as? NSObject, object.responds(to: selector),
                      let raw = object.perform(selector)?.takeUnretainedValue() else { return nil }
                return (raw as? NSAttributedString)?.string ?? (raw as? String)
            }
        }
        func search(_ element: AnyObject, depth: Int) -> NSRect? {
            guard depth < 80 else { return nil }
            if words(element).contains(label), let frame = (element as? NSAccessibilityElementProtocol)?.accessibilityFrame() {
                // Screen coordinates rise upwards; the view's own run downwards from its top.
                return NSRect(x: frame.minX - rootOnScreen.minX, y: rootOnScreen.maxY - frame.maxY, width: frame.width, height: frame.height)
            }
            for child in (element.accessibilityChildren?() ?? nil) ?? [] {
                if let found = search(child as AnyObject, depth: depth + 1) { return found }
            }
            return nil
        }
        return AXTree.with { search(root, depth: 0) }
    }
}
