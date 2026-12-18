import AppKit
import SwiftUI

// MARK: - Two panes, one above the other
//
// Sessions put its table over the selected session's timeline with `VSplitView`, and at the window's default size
// there was a band of bare canvas between them, as tall as the toolbar. Measured in a real window on 2026-10-04
// (macOS 27), with each pane writing its own frame into the ready file: the table's pane ended at y = 527, the
// timeline's began at y = 580 and stood at exactly its minimum height — 53 points belonged to neither. The split
// sits under a unified toolbar, and SwiftUI's bridge to `NSSplitView` counts the toolbar's 52 points for the first
// pane and then again when it places the second. `.ignoresSafeArea` on the pane, or on the split with the first
// pane padded by hand, lays the second pane out correctly for one pass and puts the band back on the next.
//
// An offscreen render has no toolbar and never showed it, which is why it survived three rounds as a note rather
// than a fix. This is the same arrangement drawn by SwiftUI itself: two frames and a handle between them, with
// nothing that could count the toolbar twice.

enum StackedPaneMetrics {
    /// The height of the grab area. The line drawn in it is one point; nine is what a pointer can find.
    static let handleHeight: CGFloat = 9

    /// What VoiceOver calls the divider, how far one VO-arrow moves it, and how it says where it stands. Sessions' panes
    /// are the table and the session's details; a page with other panes names its own (`StackedPanes.dividerLabel`).
    static let accessibilityLabel = "Divider between the table and the details"
    static let accessibilityStep: CGFloat = 40
    static func accessibilityValue(height: CGFloat, total: CGFloat, bottomName: String = "the details") -> String {
        "\(Int((height / max(total, 1) * 100).rounded())) percent for \(bottomName)"
    }

    /// The bottom pane's height for a container `total` points tall: what was asked for, or the default share,
    /// held to the two minimums — and to the bottom's own minimum first when the container cannot honour both,
    /// since the pane under the divider is the one a person just asked to see.
    static func bottomHeight(total: CGFloat, wanted: Double?, bottomShare: CGFloat = 0.4,
                             topMinimum: CGFloat = 180, bottomMinimum: CGFloat = 320) -> CGFloat {
        guard total.isFinite, total > 0 else { return bottomMinimum }
        let ceiling = max(bottomMinimum, total - topMinimum - handleHeight)
        let asked = wanted.flatMap { $0.isFinite ? CGFloat($0) : nil } ?? (total * bottomShare)
        return min(max(asked, bottomMinimum), min(ceiling, max(0, total - handleHeight)))
    }
}

/// A top pane and, when there is one, a bottom pane under a divider that can be dragged.
///
/// The bottom pane's height is the caller's to keep (`bottomHeight`, nil until the divider has been dragged), so
/// a session's timeline opens at the same height the last one was left at. It is always held between
/// `bottomMinimum` and what leaves `topMinimum` for the pane above.
struct StackedPanes<Top: View, Bottom: View>: View {
    @Binding var bottomHeight: Double?
    var topMinimum: CGFloat = 180
    var bottomMinimum: CGFloat = 320
    /// The share of the height the bottom pane takes before anyone has dragged the divider.
    var bottomShare: CGFloat = 0.4
    /// What VoiceOver calls the divider, and the bottom pane it reports the share of.
    var dividerLabel = StackedPaneMetrics.accessibilityLabel
    var bottomName = "the details"
    let showsBottom: Bool
    @ViewBuilder let top: () -> Top
    @ViewBuilder let bottom: () -> Bottom

    var body: some View {
        GeometryReader { geometry in
            let total = geometry.size.height
            if showsBottom {
                let height = StackedPaneMetrics.bottomHeight(total: total, wanted: bottomHeight, bottomShare: bottomShare,
                                                             topMinimum: topMinimum, bottomMinimum: bottomMinimum)
                VStack(spacing: 0) {
                    // A native table/split inside either pane must not widen their shared VStack when
                    // an inspector leaves less room. Each child gets exactly its allocated viewport.
                    top().takingOfferedSpace().frame(height: max(0, total - height - StackedPaneMetrics.handleHeight))
                    PaneDivider(height: height, total: total, topMinimum: topMinimum, bottomMinimum: bottomMinimum,
                                bottomShare: bottomShare, label: dividerLabel, bottomName: bottomName, stored: $bottomHeight)
                    bottom().takingOfferedSpace().frame(height: height)
                }
            } else {
                top().takingOfferedSpace()
            }
        }
    }
}

/// The line between the two panes: drag it to move it, double-click to put it back.
private struct PaneDivider: View {
    let height: CGFloat
    let total: CGFloat
    let topMinimum: CGFloat
    let bottomMinimum: CGFloat
    let bottomShare: CGFloat
    let label: String
    let bottomName: String
    @Binding var stored: Double?
    /// The bottom pane's height when the drag began; a drag is measured from there, not from the last event.
    @State private var dragStart: CGFloat?
    @State private var hovered = false
    /// Whether this divider has the resize cursor on the cursor stack, so it is taken off exactly once.
    @State private var cursorPushed = false

    var body: some View {
        Rectangle().fill(Color.clear)
            .frame(maxWidth: .infinity).frame(height: StackedPaneMetrics.handleHeight)
            .overlay { Rectangle().fill(hovered || dragStart != nil ? HerdwayTheme.accentText.opacity(0.75) : HerdwayTheme.border).frame(height: hovered || dragStart != nil ? 1.5 : 1) }
            .contentShape(Rectangle())
            .onHover { inside in
                hovered = inside
                if inside, !cursorPushed { NSCursor.resizeUpDown.push(); cursorPushed = true }
                else if !inside, cursorPushed { NSCursor.pop(); cursorPushed = false }
            }
            // The pane goes away under the pointer when the selection is cleared, and no hover-out follows: the
            // resize cursor stayed on over the table until something else set one.
            .onDisappear { if cursorPushed { NSCursor.pop(); cursorPushed = false } }
            .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let start = dragStart ?? height
                    if dragStart == nil { dragStart = start }
                    stored = Double(resolved(start - value.translation.height))
                }
                .onEnded { _ in dragStart = nil })
            // Back to the default division, as a split view's divider does.
            .onTapGesture(count: 2) { stored = nil }
            // To VoiceOver, a slider: the control it knows how to read a value from and move. A plain element with
            // an adjustable action reached it as an unknown role with no value, so it was announced as nothing in
            // particular and never said where the division stood.
            .accessibilityRepresentation {
                Slider(value: Binding(get: { Double(height) }, set: { stored = Double(resolved(CGFloat($0))) }),
                       in: accessibleRange, step: Double(StackedPaneMetrics.accessibilityStep)) {
                    Text(label)
                }
                .accessibilityValue(StackedPaneMetrics.accessibilityValue(height: height, total: total, bottomName: bottomName))
            }
            .help("Drag to resize; double-click to reset")
    }

    /// The heights the details can take in this container, as the slider's bounds — at least one step wide. A
    /// narrower range stops the app inside SwiftUI ("max stride must be positive"), and the first layout pass at
    /// zero height, or a window too short for both minimums, has none. A value past the real ceiling is held to
    /// it by `resolved` like any drag.
    private var accessibleRange: ClosedRange<Double> {
        let low = Double(resolved(0)), high = Double(resolved(total))
        return low...max(high, low + Double(StackedPaneMetrics.accessibilityStep))
    }

    private func resolved(_ wanted: CGFloat) -> CGFloat {
        StackedPaneMetrics.bottomHeight(total: total, wanted: Double(wanted), bottomShare: bottomShare,
                                        topMinimum: topMinimum, bottomMinimum: bottomMinimum)
    }
}
