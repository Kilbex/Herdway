import SwiftUI

// MARK: - The Sessions table's columns

/// The Sessions table's columns, by the id each is customised under.
///
/// Fourteen columns were drawn at once, 1,640 pt of them in a pane of 1,130: Output, the two context columns, Effort and
/// Cost were off the right edge at the window's own default size, and a one-row result was cut in half by the
/// scroller that overflow brought. Seven are drawn now — what a session was, whose, when, how long, how big and what it
/// cost — and the rest are a right-click on the header, or the Columns menu, away. Title cannot be hidden.
enum SessionColumn: String, ChoosableColumn {
    case title, project, agent, started, duration, ended, files, turns, tokens, output, contextFirst, contextLast, effort, cost

    var id: String { rawValue }
    var isRequired: Bool { self == .title }

    var title: String {
        switch self {
        case .title: HerdwayL10n.string("Title")
        case .project: HerdwayL10n.string("Project")
        case .agent: HerdwayL10n.string("Agent")
        case .started: HerdwayL10n.string("Started")
        case .duration: HerdwayL10n.string("Duration")
        case .ended: HerdwayL10n.string("Ended")
        case .files: HerdwayL10n.string("Files")
        case .turns: HerdwayL10n.string("Turns")
        case .tokens: HerdwayL10n.string("Tokens")
        case .output: HerdwayL10n.string("Output tokens")
        case .contextFirst: HerdwayL10n.string("Context at the first turn")
        case .contextLast: HerdwayL10n.string("Context at the last turn")
        case .effort: HerdwayL10n.string("Effort")
        case .cost: HerdwayL10n.string("Cost")
        }
    }

    var isDefaultVisible: Bool {
        switch self {
        case .ended, .files, .turns, .output, .contextFirst, .contextLast, .effort: false
        case .title, .project, .agent, .started, .duration, .tokens, .cost: true
        }
    }

    /// The columns the Columns menu lists: every one but Title.
    static var optional: [SessionColumn] { allCases.filter { !$0.isRequired } }
}

/// Which Sessions columns the person showed or hid (`ColumnChoices`). The table's ideal widths are set for the narrowest
/// window (`SessionsView.sessionTable`), so only the choice of columns is remembered.
enum SessionColumnChoices {
    static let defaultsKey = "herdway.sessions.columnVisibility"

    static func encode<Row>(_ customization: TableColumnCustomization<Row>) -> String {
        ColumnChoices<SessionColumn>.encode(customization)
    }

    static func decode<Row>(_ text: String?) -> TableColumnCustomization<Row> {
        ColumnChoices<SessionColumn>.decode(text)
    }
}

/// The Columns menu: each optional column as a switch, and the way back to the seven the table opens with. The same
/// choices as the header's own right-click menu, where the person may not think to look.
struct SessionColumnsMenu: View {
    @Binding var customization: TableColumnCustomization<SessionRecord>
    var availableColumns: [SessionColumn] = SessionColumn.optional

    var body: some View {
        Menu {
            ForEach(availableColumns) { column in
                Toggle(column.title, isOn: Binding(
                    get: { column.isVisible(in: customization) },
                    set: { customization[visibility: column.id] = $0 ? .visible : .hidden }))
            }
            Divider()
            Button("Restore default columns") { customization = TableColumnCustomization() }
        } label: {
            Label("Columns", systemImage: "tablecells")
                .font(.callout)
        }
        .menuStyle(.button).buttonStyle(.bordered).controlSize(.small)
        .fixedSize()
        .help("Choose the table's columns. Right-click a column header for the same list.")
        .accessibilityLabel("Columns")
    }
}

// MARK: - The day, as a filter

/// The activity calendar as a filter (T77): thirteen weeks of days a click away, the chosen day in the button's title.
///
/// The calendar used to stand beside the page title above the table, 130 pt of the header that came and went with the
/// selection — so choosing a row moved the table under the pointer. It is the same view here, and a click on a day still
/// cuts the table to it and a second click lists every day again.
struct SessionDayFilter: View {
    let calendar: ActivityCalendar
    let day: Date?
    let onSelect: (Date) -> Void
    @State private var showing = false

    private var title: String {
        day.map { ActivityCalendarCopy.shortDay($0, calendar: calendar.calendar) } ?? HerdwayL10n.string("Any day")
    }

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "calendar")
                Text(title).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.callout).foregroundStyle(day == nil ? Color.secondary : HerdwayTheme.accentText)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .fixedSize()
        .help("Thirteen weeks of activity. Choose a day to list its sessions.")
        .accessibilityLabel("Day")
        .accessibilityValue(title)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            ActivityCalendarView(calendar: calendar, selection: day, onSelect: onSelect)
                .padding(16)
                // The readout under the grid is drawn in the margin below it.
                .padding(.bottom, ActivityCalendarView.readoutHeight + 4)
        }
    }
}

// MARK: - The status line

/// The line under the Sessions filters: the window the table covers and how much of it is listed, the empty runs folded
/// out of it, how far back each agent's history reaches, and the key to the Cost column's colours.
///
/// It was a band of two or three lines on a material of its own, inset 12 pt where everything above it sat at 28: the
/// per-agent coverage is a popover now, and a read error still says so on the line itself.
struct SessionStatusLine: View {
    let strip: SessionCoverageStrip
    /// Whether the line naming the agents with nothing in the window may be drawn yet (see `SessionsView.header`).
    let showsQuiet: Bool
    let windowLine: String
    /// The runs the table folded away, and whether they are being drawn. Nothing is printed when there are none;
    /// when there are, the count is printed whether or not they are shown.
    var emptyFold = EmptyFold(count: 0, showing: false)
    var onToggleEmpty: () -> Void = {}
    let showsCostLegend: Bool
    let vendorTotals: Bool
    @State private var showingCoverage = false
    @State private var showingCosts = false

    struct EmptyFold: Equatable, Sendable {
        var count: Int
        var showing: Bool
    }

    private var readErrors: Int { strip.agents.reduce(0) { $0 + $1.errors } }

    var body: some View {
        PageStatusLine {
            Text(windowLine).monospacedDigit().help(windowLine)
            if emptyFold.count > 0 {
                // A link, as the Doctor's own "Clear filters" is: the fold is worth nothing if the reader cannot tell
                // that the count is the way back to the rows it stands for.
                Button(SessionCoverageCopy.emptyChip(emptyFold.count, showing: emptyFold.showing), action: onToggleEmpty)
                    .buttonStyle(.inlineLink)
                    .help(SessionCoverageCopy.emptyChipHelp(emptyFold.count, showing: emptyFold.showing))
                    .accessibilityLabel(SessionCoverageCopy.emptyChipAccessibility(emptyFold.count, showing: emptyFold.showing))
            }
            if !strip.agents.isEmpty || (showsQuiet && strip.quiet != nil) {
                coverageButton
            }
        } trailing: {
            // The colours in the Cost column, said once. Hidden when the column is, because a legend for numbers that
            // are not on screen is a footnote about nothing.
            if showsCostLegend {
                ViewThatFits(in: .horizontal) {
                    costLegend
                    Button("Costs", systemImage: "info.circle") { showingCosts.toggle() }
                        .buttonStyle(.inlineLink)
                        .help(ScreenNote.costLegend.text)
                        .popover(isPresented: $showingCosts, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                costLegend
                                Text(ScreenNote.costLegend.text)
                                    .font(.callout).foregroundStyle(.secondary)
                                    .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(14).frame(width: 320)
                        }
                }
            }
        }
    }

    private var coverageButton: some View {
        Button { showingCoverage.toggle() } label: {
            if readErrors > 0 {
                Label(Format.count(readErrors, "read error"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.critical)
            } else {
                Label("Coverage", systemImage: "info.circle")
            }
        }
        .buttonStyle(.inlineLink)
        .help("How far back each agent's history reaches, and what Herdway indexed from it")
        .accessibilityLabel(readErrors > 0 ? "Coverage, \(Format.count(readErrors, "read error"))" : "Coverage")
        .popover(isPresented: $showingCoverage, arrowEdge: .bottom) {
            SessionCoverageDetails(strip: strip, showsQuiet: showsQuiet)
        }
    }

    private var costLegend: some View {
        HStack(spacing: 5) {
            // Green is drawn only in the totalling mode, where the agent’s own published number is used; with spawned
            // runs shown as their own rows every cell is Herdway’s estimate, so a green swatch there would be a legend
            // for a colour the table cannot draw.
            if vendorTotals {
                Circle().fill(Color.positive).frame(width: 7, height: 7)
                Text("Agent total")
            }
            Circle().fill(Color.primary).frame(width: 7, height: 7)
            Text("Estimate")
            Text("— No price")
        }
        .font(.caption)
        .fixedSize()
        .help(ScreenNote.costLegend.text)
    }
}

/// The coverage popover: one line per agent with what it indexed and how deep its store goes, with the sentences that
/// explain the numbers, and the agents with nothing in the window named once.
struct SessionCoverageDetails: View {
    let strip: SessionCoverageStrip
    let showsQuiet: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("What Herdway indexed").font(.headline)
            ForEach(strip.agents) { line in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    AgentBadge(agent: line.agent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(line.text).font(.callout.monospacedDigit())
                        if line.errors > 0 {
                            Text("\(Format.count(line.errors, "file")) could not be read").font(.caption).foregroundStyle(Color.critical)
                        }
                        if !line.help.isEmpty {
                            Text(line.help).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            }
            if showsQuiet, let quiet = strip.quiet {
                Divider()
                VStack(alignment: .leading, spacing: 3) {
                    Text(quiet).font(.callout).foregroundStyle(.secondary)
                    if !strip.quietHelp.isEmpty {
                        Text(strip.quietHelp).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(16)
        .frame(width: 400, alignment: .leading)
    }
}
