import SwiftUI
import AppKit

// The presentation helpers that carry Herdway's own behaviour, and the two that still bridge an OS release:
// `searchFocused` and `pointerStyle` arrived in macOS 15. Everything Sonoma has is used directly.
extension View {
    /// `.inspector`, with the window's appearance carried into it (see `HerdwayInspectorPresentation`).
    func herdwayInspector<Inspector: View>(isPresented: Binding<Bool>,
                                         @ViewBuilder content: () -> Inspector) -> some View {
        modifier(HerdwayInspectorPresentation(isPresented: isPresented, inspector: content()))
    }

    func herdwaySearchable(text: Binding<String>, prompt: String = "Search") -> some View {
        modifier(HerdwaySearchModifier(text: text, prompt: HerdwayL10n.string(prompt)))
    }

    @ViewBuilder
    func herdwayLinkPointer(enabled: Bool = true) -> some View {
        if #available(macOS 15, *) { pointerStyle(enabled ? .link : nil) }
        else { self }
    }

    func herdwaySettingsAccess(_ model: AppModel) -> some View {
        modifier(SettingsAccess(model: model))
    }

    /// Return and Space on a focusable control that is neither a button nor a text field — the context stack's
    /// bar, a calendar day. Key-down only and no ⌘/⌥/⌃: a held Return flipped the filter on and off with each
    /// repeat, and ⌥↩ toggled it (review, 2026-10-04); ⌘↩ belongs to the ⌘K palette.
    func herdwayActivateKeys(activate: @escaping () -> Void) -> some View {
        onKeyPress(keys: [.return, .space], phases: .down) { press in
            guard press.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
            activate()
            return .handled
        }
    }

}

/// The palette uses the window's field editor as soon as it attaches. A workspace search field or
/// table can already own first responder when the command presents this overlay.
struct PaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let focusRequest: Int
    let move: (Int) -> Void
    let open: () -> Void
    let reveal: () -> Bool
    let close: () -> Void

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // Accept the next key in this event cycle, even over a large conversation timeline.
            focusForSearch()
            // The hosting view can restore its previous responder while finishing the same update.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                focusForSearch()
            }
        }

        func focusForSearch() {
            guard let window, currentEditor() == nil else { return }
            window.makeFirstResponder(self)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: PaletteSearchField
        init(_ owner: PaletteSearchField) { self.owner = owner }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            owner.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.cancelOperation(_:)): owner.close()
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.command) == true && owner.reveal() { return true }
                owner.open()
            default: return false
            }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.font = .systemFont(ofSize: 18)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel("Search your workspace")
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        let refocus = context.coordinator.owner.focusRequest != focusRequest
        context.coordinator.owner = self
        field.placeholderString = prompt
        if field.stringValue != text { field.stringValue = text }
        if refocus { field.focusForSearch() }
    }
}

/// An inspector is a separate native presentation. Explicitly carry the containing window's appearance
/// into it so native Form labels and controls agree with their SwiftUI backgrounds, including forced
/// appearance captures and a system appearance change while an inspector is already open.
private struct HerdwayInspectorPresentation<Inspector: View>: ViewModifier {
    @Binding var isPresented: Bool
    let inspector: Inspector
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.takingOfferedSpace().inspector(isPresented: $isPresented) {
            inspector.environment(\.colorScheme, colorScheme).preferredColorScheme(colorScheme)
                .onAppear { Snapshotter.note("inspector-appearance \(colorScheme == .dark ? "dark" : "light")") }
        }
    }
}

/// Hands the model a way to open Settings: `openSettings` is an environment action, and the menu bar extra and
/// the model's own callers have no view of their own to read it from.
private struct SettingsAccess: ViewModifier {
    let model: AppModel
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear {
            let action = openSettings
            model.settingsOpener = { action() }
        }
    }
}

struct HerdwayNonRestoringWindow: NSViewRepresentable {
    final class WindowView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.isRestorable = false
        }
    }
    func makeNSView(context: Context) -> WindowView { WindowView() }
    func updateNSView(_ nsView: WindowView, context: Context) {}
}

/// The table or list a person clicks takes the keyboard, as it did before macOS 27.
///
/// From macOS 27 a SwiftUI `Table` or `List` selects the clicked row but no longer becomes first responder (FB25239926;
/// Finder's and Mail's sidebars show it too). The row was drawn in the unfocused grey, and the arrow keys, Return and
/// type-select went on to whatever had focus before — on Sessions and Inventory, the search field. A table built with
/// AppKit is unaffected: `NSTableView` makes itself first responder in its own `mouseDown`, which SwiftUI's clicks no
/// longer reach. This watches the app's left clicks and, when one lands in a table's rows, makes that table first
/// responder before the click is handled — the same table, at the same moment, that AppKit would have chosen.
@MainActor
enum TableClickFocus {
    private static var monitor: Any?

    /// Once, at launch. Only where the fault is: earlier systems move the focus themselves.
    static func install() {
        guard monitor == nil, #available(macOS 27, *) else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            focus(for: event)
            return event
        }
    }

    /// The table a click should give the keyboard to: a plain left click in its rows or below them. Not a click in its
    /// header, which sorts and leaves the focus where it was; not one on a control of its own in a cell, which takes the
    /// keyboard itself if it wants it; and not a control-click, which opens a menu.
    static func table(for event: NSEvent) -> NSTableView? {
        guard event.type == .leftMouseDown, !event.modifierFlags.contains(.control),
              let frame = event.window?.contentView?.superview,
              let hit = frame.hitTest(event.locationInWindow) else { return nil }
        var view: NSView? = hit
        while let current = view {
            if let table = current as? NSTableView { return table }
            // Below the last row, where the clip view shows through a short table.
            if let clip = current as? NSClipView, let table = clip.documentView as? NSTableView { return table }
            // The header, and anything above the table's own scroll view, is not a click in the table.
            if current is NSScrollView || current is NSControl || current is NSText { return nil }
            view = current.superview
        }
        return nil
    }

    static func focus(for event: NSEvent) {
        guard let table = table(for: event), table.acceptsFirstResponder, let window = table.window,
              window.firstResponder !== table else { return }
        window.makeFirstResponder(table)
    }
}

enum HerdwayAccessibility {
    @MainActor
    static func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}

private struct HerdwaySearchModifier: ViewModifier {
    @Binding var text: String
    let prompt: String
    @FocusState private var focused: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.searchable(text: $text, placement: .toolbar, prompt: Text(prompt))
                .searchFocused($focused)
                .onReceive(SearchFocus.shared.$requests.dropFirst()) { _ in focused = true }
        } else {
            content.searchable(text: $text, placement: .toolbar, prompt: Text(prompt))
                .onReceive(SearchFocus.shared.$requests.dropFirst()) { _ in
                    // NSSearchToolbarItem expands a collapsed toolbar search field before giving it focus.
                    if let item = NSApp.keyWindow?.toolbar?.items.first(where: { $0 is NSSearchToolbarItem }) as? NSSearchToolbarItem {
                        item.beginSearchInteraction()
                    } else if let window = NSApp.keyWindow {
                        // Some SwiftUI versions embed a search field in an ordinary toolbar item.
                        let roots = (window.toolbar?.items.compactMap(\.view) ?? []) + [window.contentView].compactMap { $0 }
                        if let field = roots.lazy.compactMap(Self.searchField(in:)).first {
                            window.makeFirstResponder(field)
                        }
                    }
                }
        }
    }

    private static func searchField(in view: NSView) -> NSSearchField? {
        if let field = view as? NSSearchField { return field }
        return view.subviews.lazy.compactMap(searchField(in:)).first
    }
}
