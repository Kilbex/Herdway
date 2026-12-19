import SwiftUI

// MARK: - What's new, said once
//
// Herdway reaches the people who try it as a disk image, and then as another. Nothing in the app said what the
// second one changed: a tester who replaced build 79 with the next opened the same Overview and had to notice for
// themselves that a session now says when it is waiting, or that Sessions has a calendar. The features that
// matter most in this build are also the least visible — a notice is not on any screen until it is sent (T84,
// docs/LIVE_PLAN.md).
//
// So a copy that has been opened before says, once, that this build is new: the sidebar pulse card, with a
// button that opens the list. Not a window that puts itself in front of the launch — a new build's first scan is
// also when macOS asks about folders again — and never on a first launch, which the welcome owns. Help ▸ What's
// New opens the same list at any time.

/// One change a person can go and see.
struct WhatsNewItem: Identifiable, Hashable, Sendable {
    let id: String
    let symbol: String
    let title: String
    /// What it is and where it comes from, in at most sixty words.
    let text: String
    /// Where it lives, and what the button that goes there says.
    let destination: NavDestination
    let action: String
}

enum WhatsNew {
    /// Which list this is. Raised when `items` changes, which is what makes a copy that has seen an older list say
    /// so again; a build that changes nothing a person would look for leaves it alone.
    static let edition = 8

    /// 2.3.0: carrying work between agents, skills every agent can use, and attention that is worth it.
    static var items: [WhatsNewItem] {
        [
            WhatsNewItem(id: "continue-other-agent", symbol: "arrow.triangle.branch", title: HerdwayL10n.string("Continue in another agent"),
                         text: HerdwayL10n.string("A finished session offers Continue in Claude Code, Codex or Antigravity, whichever you have installed. Herdway writes that session's work note, lets you edit a short prompt that points to it, and opens the next agent in the same folder in Terminal."),
                         destination: NavDestination(section: .sessions), action: HerdwayL10n.string("Open Sessions")),
            WhatsNewItem(id: "shared-skills", symbol: "square.stack.3d.up", title: HerdwayL10n.string("Skills every agent can use"),
                         text: HerdwayL10n.string("Codex and Antigravity read a project's .agents/skills; Claude Code does not. When a project has skills Claude Code cannot see, the Doctor offers to link them into .claude/skills. Herdway also knows that Claude Code 2.1.277 and later reads AGENTS.md when no CLAUDE.md applies."),
                         destination: NavDestination(section: .doctor), action: HerdwayL10n.string("Open Doctor")),
            WhatsNewItem(id: "needs-you", symbol: "bell.badge", title: HerdwayL10n.string("Needs you means you"),
                         text: HerdwayL10n.string("The badge counts what is yours to act on. A skill's security card quotes the file and line it is about, and a skill that quotes an attack phrase to warn against it is listed without a badge. Skills inside a vendor's plugin get no repair card."),
                         destination: NavDestination(section: .overview), action: HerdwayL10n.string("Open Overview")),
        ]
    }

    /// Whether this copy has something new to say. A first launch has not: the welcome is the introduction, and
    /// someone meeting Herdway for the first time has no earlier build to compare this one with.
    static func isDue(seen: Int, openedBefore: Bool, edition: Int = edition) -> Bool {
        openedBefore && seen < edition
    }

    /// Sidebar pulse card line while the list is unread, and the button under it.
    static var companionLine: String { HerdwayL10n.string("This build is new. Come and see what changed.") }
    static var companionAction: String { HerdwayL10n.string("See what's new") }
}

/// Help ▸ What's New: the list, each item with a way to go and see it.
struct WhatsNewView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                HerdwayMark(size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text("What's new in Herdway").font(.herdwayPageTitle).tracking(-0.5)
                    Text("This is Herdway \(BuildStamp.current.short)")
                        .font(.herdwayMono).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24).padding(.top, 22).padding(.bottom, 18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { HeroBackdrop() }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(WhatsNew.items.enumerated()), id: \.element.id) { index, item in
                        row(item).reveal(index)
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Text("Help ▸ What's New shows this again.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).controlSize(.large)
            }
            .padding(.horizontal, 20).padding(.vertical, 12)
            .background(HerdwayTheme.surface)
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 440, idealHeight: 620)
        .background(HerdwayTheme.canvas)
        .background(HerdwayNonRestoringWindow())
        // Opening the list marks it read so the sidebar pulse stops announcing it.
        .onAppear { model.markWhatsNewSeen() }
    }

    private func row(_ item: WhatsNewItem) -> some View {
        HStack(alignment: .top, spacing: 14) {
            IconTile(symbol: item.symbol, tint: .accentColor, size: 32)
            VStack(alignment: .leading, spacing: 5) {
                Text(item.title).font(.herdwaySectionTitle)
                Text(item.text).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
                Button(item.action + " →") {
                    model.navigate(to: item.destination)
                    openWindow(id: HerdwayWindow.main)
                }
                .buttonStyle(.inlineLink).font(.callout.weight(.medium))
                .padding(.top, 1)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
        .accessibilityElement(children: .contain)
    }
}
