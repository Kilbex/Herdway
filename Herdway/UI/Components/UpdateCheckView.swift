import SwiftUI
import AppKit

/// Help ▸ Check for Updates…: which build this is, and — only once a person has asked — whether the feed this copy
/// was built with lists a newer one.
///
/// Every sentence is `UpdateCheckCopy`'s, so the words are tested without a window; this file only lays them out,
/// with the workspace's surfaces and buttons and nothing of its own. Opening the window asks nothing: the menu item
/// and the Settings button start the check as they open it, and a window reached any other way — the Window menu —
/// shows what is known and waits for Check Now.
struct UpdateCheckView: View {
    @EnvironmentObject private var checker: UpdateChecker
    @State private var copied = false

    var body: some View {
        let state = checker.state
        VStack(alignment: .leading, spacing: 0) {
            // One scrolling column and a footer that stays put, the report window's shape: release notes can be
            // long, and a window sized to its content would grow past the screen with them.
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 14) {
                        symbol(state)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(UpdateCheckCopy.headline(state)).font(.herdwayPageTitle).tracking(-0.4)
                            Text(UpdateCheckCopy.sentence(state, current: checker.current))
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                    if let feed = state.feed {
                        group("The feed") { feedRows(feed) }
                    }
                    group("This copy") { copyRows }
                    if let line = UpdateCheckCopy.requestLine(state) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: "network").accessibilityHidden(true)
                            Text(line).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            footer(state)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 420, idealHeight: 540)
        .background(HerdwayTheme.canvas)
        .background(HerdwayNonRestoringWindow())
        // Closing the window withdraws the question; a late answer would otherwise land in a window nobody has open.
        .onDisappear { checker.cancel() }
    }

    // MARK: Parts

    private func symbol(_ state: UpdateCheckState) -> some View {
        let look = Self.look(state)
        return Group {
            if state.isChecking {
                ProgressView().controlSize(.small)
                    .frame(width: 32, height: 32)
            } else {
                IconTile(symbol: look.symbol, tint: look.tint, size: 32)
            }
        }
        .accessibilityHidden(true)
    }

    /// The symbol beside the headline. Decorative: the headline says the same thing in words.
    nonisolated static func look(_ state: UpdateCheckState) -> (symbol: String, tint: Color) {
        switch state {
        case .notConfigured: ("shippingbox", .info)
        case .notChecked, .checking: ("arrow.triangle.2.circlepath", HerdwayTheme.accentText)
        case .upToDate: ("checkmark.seal", .positive)
        case .updateAvailable: ("arrow.down.circle", HerdwayTheme.accentText)
        case .newerThanFeed: ("arrow.up.circle", .info)
        case .failed(let failure): (failure.madeRequest ? "exclamationmark.triangle" : "lock.slash", .caution)
        }
    }

    @ViewBuilder
    private func feedRows(_ feed: UpdateFeed) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
            row("Newest", feed.label)
            if let revision = feed.revision { row("Source", revision) }
            if let published = feed.published {
                row("Published", published.formatted(date: .abbreviated, time: .shortened))
            }
            if let needed = feed.minimumSystemVersion { row("Needs", "macOS \(needed) or later") }
            // Integrity of the downloaded bytes; Developer ID/notarization establish the app's distribution identity.
            if let sha = feed.sha256 { row("SHA-256", sha, mono: true) }
        }
        if let notes = feed.notes {
            // Plain text as written: the feed is the publisher's, but a link in it is not Herdway's to make clickable.
            Text(notes)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var copyRows: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
            row("Version", checker.current.short)
            row("Source", checker.current.revision ?? "not recorded")
            row("Update address", addressText)
        }
    }

    /// The whole address here, where the person reads what will be asked. Anything that leaves the Mac — the copied
    /// details, the diagnostic report — names the server only.
    private var addressText: String {
        switch checker.address {
        case .notConfigured: "none built in"
        case .refused(let why): why == .invalidAddress ? "refused: not a usable address" : "refused: not HTTPS"
        case .feed(let url): url.absoluteString
        }
    }

    private func row(_ key: String, _ value: String, mono: Bool = false) -> some View {
        GridRow {
            Text(HerdwayL10n.string(key)).font(.callout).foregroundStyle(.secondary)
            Text(value)
                .font(mono ? .caption.monospaced() : .callout)
                .textSelection(.enabled)
                .lineLimit(mono ? 2 : 3)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func group<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: title, tint: .secondary)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
        }
    }

    // MARK: Actions

    @ViewBuilder
    private func footer(_ state: UpdateCheckState) -> some View {
        let download = UpdateCheckCopy.download(state)
        let canCheck: Bool = { if case .feed = checker.address { true } else { false } }()
        HStack(spacing: 10) {
            // The action the not-configured sentence points at: tell whoever sends the builds which one this is.
            if canCheck {
                Button("Copy Build Details") { copy() }
            } else {
                Button("Copy Build Details") { copy() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            if copied { Text("Copied").font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if canCheck {
                let title = { if case .notChecked = state { HerdwayL10n.string("Check Now") } else { HerdwayL10n.string("Check Again") } }()
                if download == nil {
                    Button(title) { checker.check() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(state.isChecking)
                } else {
                    Button(title) { checker.check() }.disabled(state.isChecking)
                }
            }
            if let download {
                // Opens the image's address in the browser. Herdway downloads and installs nothing itself.
                Button("Download") { NSWorkspace.shared.open(download) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(download.absoluteString)
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 24).padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HerdwayTheme.surface)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(UpdateCheckCopy.buildDetails(checker.current, address: checker.address), forType: .string)
        copied = true
    }
}
