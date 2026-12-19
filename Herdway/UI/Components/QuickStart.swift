import SwiftUI

/// Direct routes into the workspace. The guide can be restored from Help.
struct QuickStartCard: View {
    static let anchor = "overview-quick-start"
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text("Quick start").font(.herdwaySectionTitle).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("Herdway Help") { openWindow(id: HerdwayWindow.help) }
                    .buttonStyle(.inlineLink).font(.callout)
                Button("Hide guide", systemImage: "xmark") { model.preferences.showQuickStart = false }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Hide this guide. Open it again from Help ▸ Quick Start.")
            }
            .padding(.horizontal, 8)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    actions
                    Spacer(minLength: 0)
                    search
                }
                VStack(alignment: .leading, spacing: 2) {
                    actions
                    search
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface())
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var actions: some View {
        entry("Find a conversation", detail: "Search past sessions across agents.", section: .sessions)
        entry("Review setup issues", detail: "Inspect a finding and preview a fix.", section: .doctor)
        entry("Explore your agents", detail: "See installed agents, versions and settings.", section: .agents)
    }

    private var search: some View {
        Button { model.showQuickNavigation = true } label: {
            HStack(spacing: 8) {
                Text("Search").foregroundStyle(.secondary)
                ShortcutKey(text: "⌘K")
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
        }
        .buttonStyle(CardButtonStyle(radius: Metrics.controlRadius))
        .help("Find a project, session or setting (⌘K)")
        .accessibilityLabel("Search Herdway")
        .accessibilityHint("Press Command K from anywhere.")
    }

    private func entry(_ title: String, detail: String, section: SidebarSection) -> some View {
        let localizedTitle = HerdwayL10n.string(title)
        let localizedDetail = HerdwayL10n.string(detail)
        return Button {
            model.navigate(to: NavDestination(section: section, agentsTab: section == .agents ? .installed : nil))
        } label: {
            HStack(spacing: 8) {
                Image(systemName: section.symbol)
                    .foregroundStyle(HerdwayTheme.accentText)
                    .frame(width: 16)
                Text(localizedTitle).font(.body.weight(.medium))
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
        }
        .buttonStyle(CardButtonStyle(radius: Metrics.controlRadius))
        .accessibilityLabel(localizedTitle)
        .accessibilityHint(localizedDetail)
        .help(localizedDetail)
    }
}
