import AppKit
import SwiftUI

// MARK: - One leading edge
//
// Every page's text starts on the same vertical line: titles, search fields, filter rows, status lines, card edges and
// the first column of a table. It was 28 pt for the headers, 12 for the coverage strip, 16 for the cells, 20 for Live
// Runtime and five different values down Inventory — a page read as a stack of things that had each been placed on
// their own. `Metrics.pagePadding` is the line; these helpers are the only way a page reaches it.

extension View {
    /// The page's two edges: `Metrics.pagePadding` leading and trailing.
    func pageGutter() -> some View {
        padding(.horizontal, Metrics.pagePadding)
    }

    /// A table's container, inset so the text of its first column lands on the page gutter. AppKit draws a cell's
    /// content `Metrics.nativeTableTextInset` inside the scroll view, so the container takes the rest. The table keeps
    /// its own scrolling, selection and scrollers, which stay inside its bounds.
    func tableGutter() -> some View {
        padding(.horizontal, Metrics.tableInset)
    }

    /// The same for a table inside content that is already on the gutter — a scrolling page, a card's column: its scroll
    /// view reaches out by the cell inset, so the first column's text lands where the text above it starts.
    func tableBleed() -> some View {
        padding(.horizontal, -Metrics.nativeTableTextInset)
    }
}

// MARK: - A page beside an inspector

extension View {
    /// A viewport for a native split pane. Its size comes from the split, never from its contents.
    ///
    /// AppKit probes minimum, ideal and maximum sizes while updating split-view constraints. The old
    /// Layout forwarded partially unspecified proposals to its child, so loading/loaded content could
    /// still change those constraints during the same pass. Projects and inspector expansion triggered
    /// an Update Constraints loop and NSGenericException (2026-10-28 crash reports).
    /// GeometryReader keeps all sizing probes independent of the child, then offers the actual pane
    /// size during placement. Put explicit column-width constraints outside this boundary.
    func takingOfferedSpace() -> some View {
        GeometryReader { geometry in
            self.frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .clipped()
    }
}

/// The one-line status under a collection page's filters: what is listed, and the way to the detail behind the count.
/// Secondary ink, never more than a line — a status that wraps pushes the table down as the window narrows.
struct PageStatusLine<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        HStack(spacing: 10) {
            leading()
            Spacer(minLength: 12)
            trailing()
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension PageStatusLine where Trailing == EmptyView {
    init(@ViewBuilder leading: @escaping () -> Leading) {
        self.init(leading: leading, trailing: { EmptyView() })
    }
}

// MARK: - Columns a person chooses
//
// A table opens with the columns that fit the narrowest window, and the rest are a right-click on its header away.
// Sessions began it; Rules & Commands has two tables that do the same.

/// One of a table's columns, by the id it is customised under.
protocol ChoosableColumn: CaseIterable, Identifiable where ID == String {
    /// Whether the table opens with the column showing.
    var isDefaultVisible: Bool { get }
    /// A column the table is not without: it cannot be hidden, and a stored choice to hide it is not read back.
    var isRequired: Bool { get }
}

extension ChoosableColumn {
    /// Whether the column is drawn under `customization`: what the person chose, or the column's default.
    func isVisible<Row>(in customization: TableColumnCustomization<Row>) -> Bool {
        switch customization[visibility: id] {
        case .visible: true
        case .hidden: false
        default: isDefaultVisible
        }
    }
}

/// Which of a table's columns the person showed or hid, kept as text — visibility only.
///
/// `TableColumnCustomization` keeps widths and order as well, and SwiftUI lays the columns out at the widths it kept and
/// never narrows them to fit: widths saved in a wide window opened the table wider than a narrower window's pane, scroller
/// and all. A table's ideal widths are set for the narrowest window, so only the choice of columns is remembered and every
/// other part of the layout starts from them.
enum ColumnChoices<Column: ChoosableColumn> {
    /// "files=1,project=0": the columns whose visibility was chosen, and what was chosen.
    static func encode<Row>(_ customization: TableColumnCustomization<Row>) -> String {
        Column.allCases.compactMap { column in
            switch customization[visibility: column.id] {
            case .visible: "\(column.id)=1"
            case .hidden: "\(column.id)=0"
            default: nil
            }
        }.joined(separator: ",")
    }

    /// A customization holding the choices `text` records. Anything it does not recognise is left at the default.
    static func decode<Row>(_ text: String?) -> TableColumnCustomization<Row> {
        var customization = TableColumnCustomization<Row>()
        for pair in (text ?? "").split(separator: ",") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2, let column = Column.allCases.first(where: { $0.id == parts[0] }), !column.isRequired else { continue }
            switch parts[1] {
            case "1": customization[visibility: column.id] = .visible
            case "0": customization[visibility: column.id] = .hidden
            default: continue
            }
        }
        return customization
    }
}

extension View {
    /// Keep the user's column selections across Inventory tabs without restoring a different window's widths.
    func rememberColumns<Row, Column: ChoosableColumn>(_ columns: Binding<TableColumnCustomization<Row>>,
                                                      for _: Column.Type, in preference: Binding<String>) -> some View {
        onAppear {
            columns.wrappedValue = ColumnChoices<Column>.decode(preference.wrappedValue)
        }
        .onChange(of: columns.wrappedValue) { _, newValue in
            let text = ColumnChoices<Column>.encode(newValue)
            if preference.wrappedValue != text { preference.wrappedValue = text }
        }
    }
}

// MARK: - Tables that end at their last row

/// How a fitted table takes its height.
enum TableFitSizing: Equatable {
    /// At most its rows' height: a short list ends at its last row, a long one scrolls inside the pane it is given.
    case fitting
    /// Exactly its rows' height, scrolling off: a table inside a page that scrolls, which would otherwise trap the
    /// wheel in a second scroller.
    case exact
}

/// What the probe read off the `NSTableView` SwiftUI built: everything around the rows, and the rows themselves.
struct TableFitMeasurement: Equatable {
    /// The header, the inset style's padding above the first row and below the last, a legacy scroller or a
    /// border — everything the scroll view needs beside the rows.
    var chrome: CGFloat
    /// From the top of the first row to the bottom of the last.
    var rowsHeight: CGFloat
    var rowCount: Int

    /// The height for `rows` rows. Exact when the table has already laid those rows out; between a change in the
    /// row count and the next measurement, the measured average row stands in, so the frame moves with the data
    /// rather than a frame behind it. An empty table keeps one row's worth under its header, as `TableMetrics` does.
    func height(rows: Int) -> CGFloat {
        if rows == 0 { return chrome + TableMetrics.defaultRowHeight }
        if rows == rowCount { return chrome + rowsHeight }
        let average = rowCount > 0 ? rowsHeight / CGFloat(rowCount) : TableMetrics.defaultRowHeight
        return chrome + CGFloat(rows) * average + (rowCount > 0 ? 0 : TableMetrics.insetPadding * 2)
    }

    func isClose(to other: TableFitMeasurement) -> Bool {
        rowCount == other.rowCount && abs(chrome - other.chrome) < 0.5 && abs(rowsHeight - other.rowsHeight) < 0.5
    }
}

extension View {
    /// Sizes a `Table` to the rows it has.
    ///
    /// A `Table` fills whatever height it is offered and stripes all of it, so a short list read as a long list of blank
    /// rows. Capped by arithmetic — rows × a row height + a header — it was wrong whenever the arithmetic was: a row with a
    /// badge is taller than one without, and a legacy horizontal scroller (Show scroll bars: Always, or a mouse plugged
    /// in) takes 17 pt from the bottom, which cut a one-row result in half. This reads the table AppKit laid out — its
    /// last row, its header, its scrollers — whenever any of them changes. `estimatedRowHeight` only shapes the first
    /// frame, before there is a table to read.
    ///
    /// `keepsSelectionVisible` scrolls the selected row back into view when the table is made shorter under it, which
    /// is what opening the pane under the Sessions table does to a row near the bottom.
    func tableFitsContent(rows: Int, estimatedRowHeight: CGFloat = TableMetrics.defaultRowHeight,
                          sizing: TableFitSizing = .fitting, keepsSelectionVisible: Bool = false) -> some View {
        modifier(TableContentFit(rows: rows, estimatedRowHeight: estimatedRowHeight, sizing: sizing,
                                 keepsSelectionVisible: keepsSelectionVisible))
    }
}

private struct TableContentFit: ViewModifier {
    let rows: Int
    let estimatedRowHeight: CGFloat
    let sizing: TableFitSizing
    let keepsSelectionVisible: Bool
    @State private var measured: TableFitMeasurement?

    func body(content: Content) -> some View {
        let height = measured?.height(rows: rows) ?? TableMetrics.height(rows: rows, rowHeight: estimatedRowHeight)
        let probed = content.background {
            TableFitProbe(keepsSelectionVisible: keepsSelectionVisible) { reading in
                if let measured, measured.isClose(to: reading) { return }
                measured = reading
            }
        }
        switch sizing {
        case .fitting: probed.frame(maxHeight: height)
        case .exact: probed.frame(height: height).scrollDisabled(true)
        }
    }
}

/// An empty view behind a `Table` that finds the `NSTableView` drawn over it and reports what that table needs.
///
/// It looks for the scroll view whose frame is its own frame — it is the table's background, so the two are laid out
/// as one — searching outwards from itself, so the next table on the page is never mistaken for this one. If SwiftUI
/// ever stops drawing `Table` with `NSTableView`, nothing is found and the estimate stays: the table is sized as it
/// was before this existed.
private struct TableFitProbe: NSViewRepresentable {
    let keepsSelectionVisible: Bool
    let report: (TableFitMeasurement) -> Void

    func makeNSView(context: Context) -> TableFitProbeView { TableFitProbeView() }

    func updateNSView(_ view: TableFitProbeView, context: Context) {
        view.report = report
        view.keepsSelectionVisible = keepsSelectionVisible
        view.setNeedsMeasure()
    }

    static func dismantleNSView(_ view: TableFitProbeView, coordinator: ()) {
        view.detach()
    }
}

final class TableFitProbeView: NSView {
    var report: ((TableFitMeasurement) -> Void)?
    var keepsSelectionVisible = false
    private weak var table: NSTableView?
    private weak var scrollView: NSScrollView?
    /// The table whose columns were fitted to its pane when it first appeared, so it is done once per table.
    private weak var columnsFitted: NSTableView?
    private var observers: [NSObjectProtocol] = []
    private var measurePending = false
    private var lastScrollHeight: CGFloat = 0

    override var isFlipped: Bool { true }
    /// Never in the way of a click: the table is drawn over it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func accessibilityChildren() -> [Any]? { [] }
    override func isAccessibilityElement() -> Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { detach() } else { setNeedsMeasure() }
    }

    override func layout() {
        super.layout()
        setNeedsMeasure()
    }

    /// Measures on the next turn of the run loop, once, however many changes arrive before it: the notifications
    /// that ask for it are posted from inside AppKit's layout, and SwiftUI may not be told of a new height there.
    func setNeedsMeasure() {
        guard !measurePending else { return }
        measurePending = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.measurePending = false
                self.measure()
            }
        }
    }

    func detach() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        table = nil
        scrollView = nil
    }

    private func measure() {
        guard window != nil else { return }
        if !isTracking { attach(Self.table(behind: self)) }
        guard let table, let scrollView else { return }
        fitColumnsOnce(table, in: scrollView)
        let reading = Self.measurement(of: table, in: scrollView)
        report?(reading)
        let height = scrollView.frame.height
        if keepsSelectionVisible, height < lastScrollHeight - 0.5, table.selectedRow >= 0 {
            table.scrollRowToVisible(table.selectedRow)
        }
        lastScrollHeight = height
    }

    /// Narrows a new table's columns to its pane, once. SwiftUI lays a table's columns out at their ideal widths and lets
    /// AppKit shrink them only when the window is resized afterwards, so a table whose ideals add up to more than its pane
    /// opened with its last columns off the right edge and a scroller under them — Rules & Commands' Notes at the default
    /// window size. `sizeToFit` is the resize that never happened: the flexible columns give up width evenly, down to
    /// their minimums, and fixed ones keep theirs. Once per table, so a column the person widens afterwards stays wide.
    private func fitColumnsOnce(_ table: NSTableView, in scrollView: NSScrollView) {
        guard columnsFitted !== table, scrollView.contentView.frame.width > 1 else { return }
        columnsFitted = table
        if table.columnAutoresizingStyle != .noColumnAutoresizing,
           table.frame.width > scrollView.contentView.frame.width + 0.5 {
            table.sizeToFit()
        }
    }

    /// Still holding the table drawn over this view: SwiftUI replaces a table outright when its identity changes.
    private var isTracking: Bool {
        guard let table, let scrollView, table.window === window, table.enclosingScrollView === scrollView else { return false }
        return Self.overlaps(scrollView, self)
    }

    private func attach(_ found: (NSTableView, NSScrollView)?) {
        detach()
        guard let (table, scrollView) = found else { return }
        self.table = table
        self.scrollView = scrollView
        lastScrollHeight = scrollView.frame.height
        let center = NotificationCenter.default
        let changed: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.setNeedsMeasure() }
        }
        table.postsFrameChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        observers = [
            center.addObserver(forName: NSView.frameDidChangeNotification, object: table, queue: .main, using: changed),
            center.addObserver(forName: NSView.frameDidChangeNotification, object: scrollView, queue: .main, using: changed),
            center.addObserver(forName: NSView.frameDidChangeNotification, object: scrollView.contentView, queue: .main, using: changed),
            center.addObserver(forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main, using: changed),
        ]
    }

    /// Everything the scroll view needs to show every row: what lies outside its clip view (a legacy horizontal
    /// scroller, a border), the clip view's own insets (the header), the padding the inset style leaves above the first
    /// row — and the same again below the last, so the table ends with the breathing room it starts with.
    static func measurement(of table: NSTableView, in scrollView: NSScrollView) -> TableFitMeasurement {
        let clip = scrollView.contentView
        let outside = max(0, scrollView.frame.height - clip.frame.height)
        let insets = clip.contentInsets.top + clip.contentInsets.bottom
        let rows = table.numberOfRows
        guard rows > 0 else { return TableFitMeasurement(chrome: outside + insets, rowsHeight: 0, rowCount: 0) }
        let first = table.rect(ofRow: 0), last = table.rect(ofRow: rows - 1)
        let padding = max(0, first.minY)
        return TableFitMeasurement(chrome: outside + insets + padding * 2, rowsHeight: last.maxY - first.minY, rowCount: rows)
    }

    /// The table whose scroll view is laid out over `probe`, searched for from the probe outwards.
    static func table(behind probe: NSView) -> (NSTableView, NSScrollView)? {
        var ancestor = probe.superview
        for _ in 0..<8 {
            guard let current = ancestor else { return nil }
            if let found = scrollViews(in: current).first(where: { overlaps($0, probe) }),
               let table = found.documentView as? NSTableView {
                return (table, found)
            }
            ancestor = current.superview
        }
        return nil
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        if let scroll = view as? NSScrollView, scroll.documentView is NSTableView { return [scroll] }
        return view.subviews.flatMap(scrollViews(in:))
    }

    /// The two frames in window coordinates agree to within a point.
    private static func overlaps(_ scroll: NSView, _ probe: NSView) -> Bool {
        let a = scroll.convert(scroll.bounds, to: nil), b = probe.convert(probe.bounds, to: nil)
        return abs(a.minX - b.minX) < 1 && abs(a.minY - b.minY) < 1 && abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
    }
}
