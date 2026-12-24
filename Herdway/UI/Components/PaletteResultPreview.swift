import SwiftUI

/// Details for the highlighted row. Only that session is looked up, from the in-memory index.
struct PalettePreviewContent {
    let item: PaletteItem
    var summary: String
    var path: String?
    var prompt: String?
    var finderLocation: DiskLocation?

    init(item: PaletteItem, sessionByID: (String) -> SessionRecord?) {
        self.item = item
        summary = item.subtitle
        path = item.sourcePath.map(FS.abbreviate)
        switch item.target {
        case .session(let id):
            guard let session = sessionByID(id) else { return }
            let date = item.recency?.formatted(date: .abbreviated, time: .shortened)
            summary = [session.agent.displayName, path == nil ? session.projectLabel : nil, date]
                .compactMap { $0 }.joined(separator: " · ")
            finderLocation = DiskLocation.transcript(of: session)
            // Search covers the first 160 characters. Show the same passage in its original case.
            let start = session.firstPrompt.prefix(160)
            let line = start.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !line.isEmpty && line != item.title {
                prompt = line + (start.endIndex < session.firstPrompt.endIndex ? "…" : "")
            }
        case .project(let folder):
            path = FS.abbreviate(folder)
            finderLocation = DiskLocation(kind: .projectFolder, path: folder, knownMissing: item.demoted)
            if item.demoted { summary = HerdwayL10n.string("Folder missing") }
            else { summary = item.recency.map { HerdwayL10n.format("Last used %@", $0.formatted(date: .abbreviated, time: .shortened)) } ?? "" }
        default: break
        }
    }
}

/// A reading surface beside the results, or a short strip below them in a smaller window.
struct PaletteResultPreview: View {
    let content: PalettePreviewContent
    let compact: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private var item: PaletteItem { content.item }
    private var role: String {
        Self.roleTitle(for: item.kind)
    }

    nonisolated static func roleTitle(for kind: PaletteItem.Kind) -> String {
        switch kind {
        case .destination: HerdwayL10n.string("Destination")
        case .command: HerdwayL10n.string("Action")
        case .project: HerdwayL10n.string("Project")
        case .session: HerdwayL10n.string("Conversation")
        case .skill: HerdwayL10n.string("Skill")
        case .server: HerdwayL10n.string("MCP server")
        case .agent: HerdwayL10n.string("Agent")
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: compact ? 6 : 12) {
                HStack(spacing: 9) {
                    if !compact { mark }
                    Eyebrow(text: role, tint: .secondary)
                    if compact && !content.summary.isEmpty {
                        Text("·").accessibilityHidden(true)
                        Text(content.summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(item.title)
                    .font(compact ? .herdwaySectionTitle : .system(size: 20, weight: .semibold))
                    .tracking(compact ? -0.15 : -0.4)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if !compact && !content.summary.isEmpty {
                    Text(content.summary).font(.callout).foregroundStyle(.secondary)
                }
                if let prompt = content.prompt {
                    if !compact { Divider() }
                    VStack(alignment: .leading, spacing: 4) {
                        Label("First prompt", systemImage: "quote.opening")
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                        Text(verbatim: prompt).font(.callout)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("First prompt, \(prompt)")
                    .accessibilityAddTraits(.isStaticText)
                    .help("First prompt")
                }
                if let path = content.path {
                    Label {
                        Text(verbatim: path).font(.caption.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: item.kind == .server ? "doc.text" : "folder")
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, compact ? 18 : 22).padding(.vertical, compact ? 10 : 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background {
            HerdwayTheme.canvas
            if contrast != .increased {
                LinearGradient(colors: [HerdwayTheme.accent.opacity(0.04), .clear],
                               startPoint: .topTrailing, endPoint: .bottomLeading)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Result preview")
        .id(item.id)
    }

    @ViewBuilder private var mark: some View {
        if let agent = item.agent, item.kind == .session || item.kind == .agent {
            AgentMonogram(agent: agent, size: 36).accessibilityHidden(true)
        } else {
            IconTile(symbol: item.symbol, tint: item.agent?.tileTint ?? HerdwayTheme.accentText, size: 34)
                .accessibilityHidden(true)
        }
    }
}
