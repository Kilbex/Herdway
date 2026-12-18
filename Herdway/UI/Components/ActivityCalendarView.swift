import SwiftUI
import AppKit

// MARK: - The activity calendar, drawn (T77)
//
// One column per week, one row per weekday from the calendar's first weekday, the oldest week on the left — the
// shape Claude Code's own `/stats` heatmap and every contribution graph use, so it needs no explaining. What is new
// is what a cell may honestly be: shaded by the tokens its agents measured, patterned where its records carry no
// token counter, dashed where Herdway has no full record of the day. Nothing here is computed: every class and every
// sentence comes from `ActivityCalendar`, built once per scan.

/// The same grid heads the Sessions table and sits in the Overview's Your week card, where it is the compact copy
/// the plan asks for: a card beside three facts rather than a page of its own.
struct ActivityCalendarView: View {
    let calendar: ActivityCalendar
    var selection: Date? = nil
    /// Arrow keys move between days and Return or Space chooses one. Off on the Overview: a focusable view there
    /// takes the window's first focus and the page scrolls down to it, which is why `DailyTokensChart` opts out.
    var keyboard = true
    let onSelect: (Date) -> Void

    @FocusState private var focused: Bool
    @State private var cursor: Date?
    @State private var hovered: Date?

    private let cellSize: CGFloat = 10
    /// Each cell's hit target: the mark and half the gap on every side, so the gaps are part of a day too.
    private let pitch: CGFloat = 13
    private let weekdayWidth: CGFloat = 26
    private var gridWidth: CGFloat { CGFloat(calendar.weeks) * pitch }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                monthRow
                HStack(alignment: .top, spacing: 0) {
                    weekdayColumn
                    grid
                }
            }
            ActivityCalendarLegend().padding(.top, 14)
        }
        .fixedSize()
        // Drawn in the margin under the grid rather than given a row of its own: every point of the Sessions header
        // is a point less for the table, and the header and the Overview's card both leave at least 16 pt there.
        .overlay(alignment: .bottomLeading) {
            readout.offset(y: Self.readoutHeight + 1).padding(.leading, weekdayWidth)
        }
    }

    static let readoutHeight: CGFloat = 13

    // MARK: The grid

    private var monthRow: some View {
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: gridWidth, height: 11)
            ForEach(calendar.months, id: \.week) { label in
                Text(label.text)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: CGFloat(label.week) * pitch + (pitch - cellSize) / 2)
            }
        }
        .padding(.leading, weekdayWidth)
        .accessibilityHidden(true)
    }

    /// Every other weekday named, as a contribution graph does: seven names would be a column of text beside a
    /// column of squares.
    private var weekdayColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<7, id: \.self) { row in
                Text(row % 2 == 1 && row < calendar.weekdaySymbols.count ? calendar.weekdaySymbols[row] : "")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: weekdayWidth, height: pitch, alignment: .leading)
            }
        }
        .accessibilityHidden(true)
    }

    private var grid: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(0..<calendar.weeks, id: \.self) { week in
                VStack(spacing: 0) {
                    ForEach(0..<7, id: \.self) { row in
                        let index = week * 7 + row
                        if index < calendar.cells.count {
                            cell(calendar.cells[index])
                        } else {
                            Color.clear.frame(width: pitch, height: pitch).accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        // One tracking area for the grid rather than ninety-one, and a state change only when the day under the
        // pointer does: every pixel of movement used to redraw every cell.
        .onContinuousHover { phase in
            var day: Date?
            if case .active(let point) = phase, point.x >= 0, point.y >= 0 {
                let week = Int(point.x / pitch), row = Int(point.y / pitch), index = week * 7 + row
                if row < 7, week < calendar.weeks, index < calendar.cells.count, calendar.cells[index].kind != .future {
                    day = calendar.cells[index].day
                }
            }
            if hovered != day { hovered = day }
        }
        .modifier(CalendarKeyboard(enabled: keyboard, focused: $focused, onMove: move, onActivate: activate))
        .onChange(of: focused) { _, isFocused in
            if isFocused, cursor == nil { cursor = calendar.startingDay(selection: selection) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ActivityCalendarCopy.chartSentence(calendar))
    }

    @ViewBuilder
    private func cell(_ cell: ActivityCalendar.Cell) -> some View {
        if cell.kind == .future {
            Color.clear.frame(width: pitch, height: pitch).accessibilityHidden(true)
        } else {
            let selected = selection.map { calendar.calendar.isDate($0, inSameDayAs: cell.day) } ?? false
            let isCursor = focused && cursor.map { calendar.calendar.isDate($0, inSameDayAs: cell.day) } == true
            let isHovered = hovered == cell.day
            ActivityCellMark(kind: cell.kind, size: cellSize)
                .overlay {
                    // The chosen day wears a ring in text ink, inside the gap so it never covers a neighbour.
                    if selected {
                        RoundedRectangle(cornerRadius: cellSize * 0.3, style: .continuous)
                            .strokeBorder(Color.primary, lineWidth: 1.5)
                            .padding(-1.5)
                    } else if isHovered {
                        RoundedRectangle(cornerRadius: cellSize * 0.3, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.45), lineWidth: 1)
                            .padding(-1.5)
                    }
                }
                .overlay {
                    if isCursor {
                        RoundedRectangle(cornerRadius: cellSize * 0.34, style: .continuous)
                            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                            .padding(-2.5)
                    }
                }
                .frame(width: pitch, height: pitch)
                .contentShape(Rectangle())
                .onTapGesture { choose(cell.day) }
                .accessibilityElement()
                .accessibilityLabel(cell.spoken)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                .accessibilityHint(selected ? "Shows every day again" : "Lists this day's sessions")
                .accessibilityAction { choose(cell.day) }
        }
    }

    /// What the day under the pointer or the keyboard holds, in one line; the hint when neither is on a day.
    private var readout: some View {
        let day = focused ? (cursor ?? hovered) : hovered
        let text = day.flatMap { calendar.cell(for: $0) }?.help.replacingOccurrences(of: "\n", with: " · ")
        return Text(text ?? ActivityCalendarCopy.hint)
            .font(.system(size: 10))
            .foregroundStyle(text == nil ? .tertiary : .secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: readoutWidth, height: Self.readoutHeight, alignment: .leading)
            .accessibilityHidden(true)
    }

    /// As wide as the grid and its legend, so a long day does not reach past the calendar it describes.
    private var readoutWidth: CGFloat { gridWidth + 14 + ActivityCalendarLegend.width }

    // MARK: Choosing

    private func choose(_ day: Date) {
        if keyboard {
            cursor = day
            focused = true
        }
        onSelect(day)
    }

    private func move(_ direction: MoveCommandDirection) {
        guard let from = cursor ?? calendar.startingDay(selection: selection) else { return }
        let step: ActivityCalendar.Move
        switch direction {
        case .up: step = .previousDay
        case .down: step = .nextDay
        case .left: step = .previousWeek
        case .right: step = .nextWeek
        @unknown default: return
        }
        let next = calendar.moving(from, step)
        cursor = next
        // VoiceOver reads the element it is on, not this cursor; say where the arrows went.
        if NSWorkspace.shared.isVoiceOverEnabled, let cell = calendar.cell(for: next) {
            HerdwayAccessibility.announce(cell.spoken)
        }
    }

    private func activate() {
        guard let day = calendar.cursorDay(cursor, selection: selection) else { return }
        onSelect(day)
    }
}

// MARK: - One day

/// A day's mark: the inset well when nothing was started, the accent in four steps when tokens were measured, a
/// lattice when activity carried no token counter, a dashed outline when the day is not indexed.
///
/// The steps are the accent at rising opacity over the inset, so the ramp is one hue, light to dark on the ivory
/// canvas and dim to bright on the pine one — "more" reads as more in both appearances.
struct ActivityCellMark: View {
    let kind: ActivityCalendar.Kind
    var size: CGFloat = 10
    @Environment(\.colorSchemeContrast) private var contrast

    nonisolated static func opacity(level: Int, increased: Bool) -> Double {
        let steps = increased ? [0.38, 0.6, 0.82, 1.0] : [0.26, 0.48, 0.72, 1.0]
        return steps[max(0, min(3, level - 1))]
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
        let increased = contrast == .increased
        Group {
            switch kind {
            case .future:
                Color.clear
            case .notIndexed:
                shape.strokeBorder(Color.secondary.opacity(increased ? 0.85 : 0.5),
                                   style: StrokeStyle(lineWidth: 1, dash: [2, 1.6]))
            case .quiet:
                // The hairline is what keeps an empty day visible on the hero's light wash, where the inset alone
                // all but disappeared.
                shape.fill(HerdwayTheme.inset)
                    .overlay { shape.strokeBorder(HerdwayTheme.border, lineWidth: increased ? 1 : 0.75) }
            case .measured(let level):
                shape.fill(HerdwayTheme.inset)
                    .overlay { shape.fill(Color.accentColor.opacity(Self.opacity(level: level, increased: increased))) }
                    .overlay { if increased { shape.strokeBorder(HerdwayTheme.border, lineWidth: 1) } }
            case .unrecorded:
                // ▦, the plan's own glyph for it: a lattice in the accent over the inset, framed in the accent.
                shape.fill(HerdwayTheme.inset)
                    .overlay {
                        Lattice().stroke(Color.accentColor.opacity(increased ? 0.95 : 0.7), lineWidth: 0.8)
                            .clipShape(shape)
                    }
                    .overlay { shape.strokeBorder(Color.accentColor.opacity(increased ? 1 : 0.75), lineWidth: 1) }
            }
        }
        .frame(width: size, height: size)
    }

    /// Two lines each way, at the thirds.
    private struct Lattice: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            for third in [1.0 / 3, 2.0 / 3] {
                let x = rect.minX + rect.width * third, y = rect.minY + rect.height * third
                path.move(to: CGPoint(x: x, y: rect.minY)); path.addLine(to: CGPoint(x: x, y: rect.maxY))
                path.move(to: CGPoint(x: rect.minX, y: y)); path.addLine(to: CGPoint(x: rect.maxX, y: y))
            }
            return path
        }
    }
}

// MARK: - The key

/// Less ░▒▓█ More, then the two marks that are not a quantity: "no token counters" and "not indexed".
struct ActivityCalendarLegend: View {
    static let width: CGFloat = 132

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            scale
            entry(.unrecorded, ActivityCalendarCopy.unrecordedLegend)
            entry(.notIndexed(.beforeWindow), ActivityCalendarCopy.notIndexedLegend)
        }
        .frame(width: Self.width, alignment: .leading)
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .help(ActivityCalendarCopy.legendHelp)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ActivityCalendarCopy.legendSpoken)
    }

    private var scale: some View {
        HStack(spacing: 3) {
            Text(ActivityCalendarCopy.less).padding(.trailing, 2)
            ActivityCellMark(kind: .quiet, size: 9)
            ForEach(1...4, id: \.self) { ActivityCellMark(kind: .measured(level: $0), size: 9) }
            Text(ActivityCalendarCopy.more).padding(.leading, 2)
        }
        .fixedSize()
    }

    private func entry(_ kind: ActivityCalendar.Kind, _ label: String) -> some View {
        HStack(spacing: 5) {
            ActivityCellMark(kind: kind, size: 9)
            Text(label).lineLimit(1)
        }
        .fixedSize()
    }
}

// MARK: - The chosen day, as a filter

/// "Tue, Sep 22 ✕ · 14 sessions · atlas-web, orbit-cli · 1.90M tokens measured": the day the table is cut to, the
/// way out of it, and what the day held.
struct ActivityDayChip: View {
    let day: Date
    let calendar: ActivityCalendar
    let onClear: () -> Void

    var body: some View {
        let cell = calendar.cell(for: day)
        let summary = ActivityCalendarCopy.summary(cell, in: calendar)
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "calendar").font(.system(size: 11, weight: .semibold)).foregroundStyle(HerdwayTheme.accentText)
                    .accessibilityHidden(true)
                Text(ActivityCalendarCopy.shortDay(day, calendar: calendar.calendar)).font(.callout.weight(.semibold))
                    .accessibilityHidden(true)
                Button(action: onClear) {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Show every day")
                .accessibilityLabel(ActivityDayChip.removeLabel(day, calendar: calendar.calendar))
            }
            .padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.11), in: Capsule())
            .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.35)) }
            Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .help(cell?.help ?? summary)
                // The cell's own spoken sentence — "about 1.9 million tokens" rather than "1.91M".
                .accessibilityLabel("Showing " + (cell?.spoken
                    ?? ActivityCalendarCopy.spokenDay(day, calendar: calendar.calendar) + ": " + summary))
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
    }

    /// The ✕'s name for VoiceOver, and what a test presses.
    nonisolated static func removeLabel(_ day: Date, calendar: Calendar) -> String {
        "Remove the " + ActivityCalendarCopy.shortDay(day, calendar: calendar) + " filter"
    }
}

// MARK: - Your week's facts

/// At most three measured facts about the last seven days — the busiest day by sessions started, the longest
/// session, the skill used most — each opening what it names. A fact with nothing behind it is left out, never
/// printed as a zero.
struct WeekFactsView: View {
    let facts: WeekFacts
    let calendar: Calendar
    var onDay: (Date) -> Void = { _ in }
    var onSession: (SessionRecord.ID) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Eyebrow(text: ActivityCalendarCopy.factsEyebrow, tint: .secondary)
            if facts.isEmpty {
                Text(ActivityCalendarCopy.noSessionsThisWeek).font(.callout).foregroundStyle(.secondary)
            }
            if let busiest = facts.busiest {
                row(ActivityCalendarCopy.busiestLabel, ActivityCalendarCopy.busiest(busiest, calendar: calendar),
                    spoken: ActivityCalendarCopy.busiestSpoken(busiest, calendar: calendar),
                    help: ActivityCalendarCopy.busiestHelp) { onDay(busiest.day) }
            }
            if let longest = facts.longest {
                row(ActivityCalendarCopy.longestLabel, ActivityCalendarCopy.longest(longest),
                    spoken: ActivityCalendarCopy.longestLabel + ": " + ActivityCalendarCopy.longest(longest).replacingOccurrences(of: " · ", with: ", "),
                    help: ActivityCalendarCopy.longestHelp) { onSession(longest.sessionID) }
            }
            if let skill = facts.skill {
                row(ActivityCalendarCopy.skillLabel, ActivityCalendarCopy.skill(skill),
                    spoken: ActivityCalendarCopy.skillLabel + ": " + ActivityCalendarCopy.skill(skill).replacingOccurrences(of: " · ", with: ", "),
                    help: ActivityCalendarCopy.skillHelp, action: nil)
            }
        }
    }

    @ViewBuilder
    private func row(_ label: String, _ value: String, spoken: String, help: String, action: (() -> Void)?) -> some View {
        let content = HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).font(.callout).foregroundStyle(.secondary).frame(width: 124, alignment: .leading)
            Text(value).font(.callout.weight(.semibold).monospacedDigit()).foregroundStyle(.primary).lineLimit(1)
            if action != nil {
                Image(systemName: "arrow.up.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
        }
        if let action {
            // The button is the element already; its label is replaced, so VoiceOver says the spoken form of the
            // date rather than "Mon, Sep 21 · 6 sessions" read symbol by symbol.
            Button(action: action) { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .help(help)
                .accessibilityLabel(spoken)
        } else {
            content
                .help(help)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
        }
    }
}

// MARK: - Keys

/// Focus, arrows and Return/Space. The two keys go through `herdwayActivateKeys`, the context stack's: key-down only and
/// never in a ⌘, ⌥ or ⌃ chord. The calendar kept its own `onKeyPress(.return)` with no phases or modifiers — the code that
/// on the context stack's bar flipped the filter with each repeat of a held Return and toggled it on ⌥↩ (review,
/// 2026-10-04).
private struct CalendarKeyboard: ViewModifier {
    let enabled: Bool
    var focused: FocusState<Bool>.Binding
    let onMove: (MoveCommandDirection) -> Void
    let onActivate: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .focusable()
                .focusEffectDisabled()
                .focused(focused)
                .onMoveCommand(perform: onMove)
                .herdwayActivateKeys(activate: onActivate)
        } else {
            content
        }
    }
}
