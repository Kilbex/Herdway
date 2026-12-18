import AppKit
import SwiftUI

// MARK: - The menu bar icon
//
// The status item used to show one of four gauge symbols beside a title such as
// `Claude 7-day Fable 68% left · resets in 5d · cached 22:39` — a sentence, in a strip that a MacBook's notch
// leaves about half of for every app's status item together. The icon is now the same ring the Overview's
// cards draw, at 16 points: the arc is what is left of the leading window, so the number can be read from the
// shape before the title is, and the title beside it is two figures (`68% · 5d`) unless Settings asks for the
// sentence. Monochrome, as the system's own items are, until the window runs low — then amber, and red when it
// is nearly gone, which is what the battery item does at the same moment.

@MainActor
enum MenuBarRing {
    static let pointSize: CGFloat = 16
    private static var cache: [String: NSImage] = [:]

    /// The tint a reading's ring takes. Nil is the template (monochrome) ring, which follows the menu bar's
    /// own appearance.
    static func tint(severity: FindingSeverity, remaining: Double?) -> NSColor? {
        guard remaining != nil else { return nil }
        if severity >= .high { return NSColor(named: "ToneCritical") ?? .systemRed }
        if severity == .medium { return NSColor(named: "ToneCaution") ?? .systemOrange }
        return nil
    }

    /// The ring for one reading: the arc is the remaining share, clockwise from the top, as the cards draw it.
    /// A window with no current reading — expired, unreadable — is the track alone, which reads as "nothing to
    /// show" beside a title that says why.
    ///
    /// `attention` adds a dot at the ring's upper right: a live session has stopped for the person (T81). It is
    /// drawn in the ring's own ink — the template's, on an ordinary day — because a template image carries no
    /// colour of its own, and the ring must stay one: a coloured image would have to guess whether the menu bar
    /// behind it is light or dark. The ring is cut back around the dot so the two read as separate marks at 16 pt.
    static func image(remaining: Double?, severity: FindingSeverity, attention: Bool = false) -> NSImage {
        let share = remaining.map { min(1, max(0, $0 / 100)) }
        let tint = tint(severity: severity, remaining: remaining)
        // Keyed on the whole percent the description states, rounded down as the title rounds it, and on
        // whether any arc is drawn at all. Rounding to nearest filed 67.6 % under "68" with a description of
        // "67 %", which a later 68.2 % then read back to VoiceOver; and a 0.2 % reading's sliver of arc was
        // reused for an empty window.
        // From `remaining` itself, not from the share: `0.57 * 100` is 56.99999999999999, so a window with exactly 57 %
        // left read "56 %" here beside a title that said 57 — and so did 29 and 58, the only whole numbers it does that to.
        let whole = remaining.map { Int(min(100, max(0, $0)).rounded(.down)) }
        let key = "\(whole.map(String.init) ?? "none")\(share.map { $0 > 0 ? "" : "-empty" } ?? "")|\(tint == nil ? "template" : String(describing: severity))\(attention ? "|attention" : "")"
        if let cached = cache[key] { return cached }
        let image = NSImage(size: NSSize(width: pointSize, height: pointSize), flipped: false) { rect in
            let ink = tint ?? .black
            let lineWidth: CGFloat = 2.0
            let inset = lineWidth / 2 + 0.5
            let box = rect.insetBy(dx: inset, dy: inset)
            let track = NSBezierPath(ovalIn: box)
            track.lineWidth = lineWidth
            ink.withAlphaComponent(0.28).setStroke()
            track.stroke()
            if let share, share > 0 {
                let arc = NSBezierPath()
                let center = NSPoint(x: box.midX, y: box.midY)
                let radius = box.width / 2
                // AppKit angles run counter-clockwise from 3 o'clock; the cards run clockwise from 12.
                arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * share, clockwise: true)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                ink.setStroke()
                arc.stroke()
            }
            if attention {
                let radius: CGFloat = 3
                let dot = NSRect(x: rect.maxX - radius * 2, y: rect.maxY - radius * 2, width: radius * 2, height: radius * 2)
                // Clear a ring's width around the dot first, so it sits beside the arc rather than on it.
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                ink.setFill()
                NSBezierPath(ovalIn: dot).fill()
            }
            return true
        }
        image.isTemplate = tint == nil
        image.accessibilityDescription = (whole.map { "\($0)% of the leading quota window left" } ?? "no current quota reading")
            + (attention ? "; a live session is waiting for you" : "")
        cache[key] = image
        return image
    }
}
