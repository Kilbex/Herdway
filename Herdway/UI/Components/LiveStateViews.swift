import SwiftUI

// MARK: - A live session's state, drawn
//
// One mark and one line, the same on Live Runtime, the Overview and the menu bar panel (T81). The mark differs by
// shape as well as colour — a raised hand, an ellipsis, a check, a ring — so the state reads without the colour,
// and nothing here animates: `StatusLight` records why a light that pulses for as long as a window is open is the
// most expensive pixel on the screen. The line's counter moves because a new sample arrives, not because a timer runs.

extension LiveState {
    /// Amber only for a session that has stopped for its person: colour is for what can be acted on now
    /// (EXPERIENCE_PLAN §4, principle 1). Working is slate, ready is sage, and a process Herdway knows nothing
    /// more about is grey.
    var tint: Color {
        switch self {
        case .waiting: .caution
        case .working: .info
        case .ready: .positive
        case .running: .secondary
        }
    }

    var symbol: String {
        switch self {
        case .waiting: "hand.raised.fill"
        case .working: "ellipsis.circle.fill"
        case .ready: "checkmark.circle.fill"
        case .running: "circle"
        }
    }
}

/// "✋ Waiting for you · permission prompt · 2 min": the mark, the word in the state's own weight, the rest quiet.
struct LiveStateLine: View {
    let state: LiveState
    let now: Date
    var font: Font = .caption
    /// The menu bar's rows have room for the word and the time, not the reason.
    var compact = false
    var lineLimit = 1

    var body: some View {
        let detail = LiveStateCopy.detail(state, now: now)
        let shown = compact ? Array(detail.suffix(1)) : detail
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: state.symbol)
                .font(font).imageScale(.small)
                .foregroundStyle(state.tint)
                .accessibilityHidden(true)
            (Text(LiveStateCopy.label(state)).fontWeight(.semibold).foregroundColor(state.isWaiting ? state.tint : .primary)
             + Text(shown.isEmpty ? "" : " · " + shown.joined(separator: " · ")).foregroundColor(.secondary))
                .font(font.monospacedDigit())
                .lineLimit(lineLimit)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(([LiveStateCopy.label(state)] + detail).joined(separator: ", "))
    }
}

/// A Live Runtime card's state line and, under a turn that ended on a limit, the other agent's cached window with its
/// age (HANDOFF_PLAN T100): "Codex: 71% of its Weekly window left, as it reported at 10:02 AM (18m ago)."
///
/// One element for VoiceOver, the ending and then the sentence — two elements would read the reading with nothing to
/// say what it stands beside. With no sentence it is the state line and nothing else, so every other card is unchanged.
struct LiveStateWithRoom: View {
    let state: LiveState
    let now: Date
    /// `AppModel.roomElsewhere(for:)`: nil unless the turn ended on a limit and the other agent is installed.
    let room: String?

    var body: some View {
        if let room {
            VStack(alignment: .leading, spacing: 3) {
                LiveStateLine(state: state, now: now)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(.caption).imageScale(.small).foregroundStyle(.secondary)
                    Text(room).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .noteHelp(ScreenNote.roomElsewhere(on: .runtime))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.spoken(state, now: now, room: room))
        } else {
            LiveStateLine(state: state, now: now)
        }
    }

    /// The state line's own label (`LiveStateLine`), then the sentence. `nonisolated`: a test reads it off the main actor.
    nonisolated static func spoken(_ state: LiveState, now: Date, room: String?) -> String {
        RoomElsewhere.spoken(ending: ([LiveStateCopy.label(state)] + LiveStateCopy.detail(state, now: now)).joined(separator: ", "), room: room)
    }
}

/// Brings the app that hosts a session to the front. Drawn only when there is one.
struct LiveJumpButton: View {
    @EnvironmentObject private var model: AppModel
    let session: LiveSession
    /// The one thing to do about a waiting session is go to it, so there the button is the prominent one.
    var prominent = false

    var body: some View {
        if let host = session.hostApp {
            let button = Button { model.jump(to: session) } label: {
                Label(LiveStateCopy.jumpTitle(host), systemImage: "arrow.up.forward.app")
                    .font(.caption.weight(.medium)).lineLimit(1)
            }
            .controlSize(.small)
            .help(LiveStateCopy.jumpHelp(host))
            .accessibilityLabel("\(LiveStateCopy.jumpTitle(host)), where \(session.name) is running")
            if prominent { button.buttonStyle(.borderedProminent).buttonBorderShape(.capsule) }
            else { button.buttonStyle(.bordered).buttonBorderShape(.capsule) }
        }
    }
}

/// The ⓘ beside "Live sessions": what each word means and where it comes from, said once.
struct LiveLegendButton: View {
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("What the live states mean")
        .help("What the live states mean")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("What each session is doing").font(.headline)
                ForEach(Self.rows, id: \.term) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Image(systemName: row.state.symbol).font(.callout).foregroundStyle(row.state.tint)
                            .frame(width: 18).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.term).font(.callout.weight(.semibold))
                            Text(row.meaning).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                Divider()
                Text(LiveStateCopy.legendLimit).font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .padding(18).frame(width: 380)
        }
    }

    /// The legend's rows with a state each, so the mark in the legend is the mark on the cards.
    private static var rows: [(term: String, meaning: String, state: LiveState)] {
        let states: [LiveState] = [.waiting(reason: nil, since: nil), .working(since: nil),
                                   .ready(since: nil, ranFor: nil, interrupted: false), .running(lastActivity: nil)]
        return zip(LiveStateCopy.legend, states).map { ($0.term, $0.meaning, $1) }
    }
}
