import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Projects

enum HerdwayProject: String, CaseIterable, Identifiable, Hashable, Sendable {
    case herdway, mcpTare, quotaPier, memoPier

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .herdway: "Herdway"
        case .mcpTare: "MCPTare"
        case .quotaPier: "QuotaPier"
        case .memoPier: "MemoPier"
        }
    }

    var summary: String {
        switch self {
        case .herdway: HerdwayL10n.string("See what your agents are working on.")
        case .mcpTare: HerdwayL10n.string("Check MCP servers and estimate tool tokens.")
        case .quotaPier: HerdwayL10n.string("Track usage limits and reset times.")
        case .memoPier: HerdwayL10n.string("Share project notes across agents.")
        }
    }

    var symbol: String {
        switch self {
        case .herdway: "square.grid.2x2"
        case .mcpTare: "slider.horizontal.3"
        case .quotaPier: "gauge.with.dots.needle.67percent"
        case .memoPier: "book.closed.fill"
        }
    }

    var accent: Color {
        switch self {
        case .herdway: HerdwayTheme.accentText
        case .mcpTare: HerdwayTheme.info
        case .quotaPier: HerdwayTheme.positive
        case .memoPier: HerdwayTheme.violet
        }
    }

    var destination: NavDestination {
        switch self {
        case .herdway: NavDestination(section: .overview)
        case .mcpTare: NavDestination.inventory(.mcp)
        case .quotaPier: NavDestination(section: .overview)
        case .memoPier: NavDestination(section: .projects)
        }
    }
}

// MARK: - Shared marks and illustrations

struct HerdwayMark: View {
    var size: CGFloat = 22

    var body: some View {
        Image("HerdwayMark")
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.245, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct SuiteMarkView: View {
    let project: HerdwayProject
    var size: CGFloat = 28

    var body: some View {
        if project == .herdway {
            HerdwayMark(size: size)
        } else {
            Image(systemName: project.symbol)
                .font(.system(size: size * (size < 22 ? 0.85 : 0.58), weight: .medium))
                .foregroundStyle(project.accent)
                .frame(width: size, height: size)
                .background(project.accent.opacity(size < 22 ? 0 : 0.1),
                            in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

/// The original transparent illustrations remain available for export.
enum HerdwayArtwork: String, CaseIterable, Identifiable, Sendable {
    case welcome, projects, inspect

    var id: String { rawValue }

    var asset: String {
        switch self {
        case .welcome: "HerdwayIllusWelcome"
        case .projects: "HerdwayIllusProjects"
        case .inspect: "HerdwayIllusInspect"
        }
    }

    var title: String {
        switch self {
        case .welcome: HerdwayL10n.string("Harbour")
        case .projects: HerdwayL10n.string("Projects")
        case .inspect: HerdwayL10n.string("Inspect")
        }
    }

    @MainActor
    func pngData() throws -> Data {
        guard let image = NSImage(named: asset), let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return png
    }
}

struct HerdwayIllustration: View {
    var artwork: HerdwayArtwork = .welcome
    var size: CGFloat? = nil

    var body: some View {
        let side = min(size ?? 44, 54)
        switch artwork {
        case .welcome:
            HerdwayMark(size: side)
        case .projects, .inspect:
            Image(systemName: artwork == .projects ? "folder" : "doc.text.magnifyingglass")
                .font(.system(size: side * 0.72, weight: .regular))
                .foregroundStyle(HerdwayTheme.accentText)
                .frame(width: side, height: side)
                .accessibilityHidden(true)
        }
    }
}

/// The left edge stays opaque beneath the text in both appearances.
struct HerdwayRangeHeader: View {
    let title: String
    let subtitle: String
    var height: CGFloat = 160

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HerdwayMark(size: 36)
                .padding(.bottom, 4)
            Text(HerdwayL10n.string(title))
                .font(.herdwayPageTitle)
                .foregroundStyle(.primary)
            Text(HerdwayL10n.string(subtitle))
                .font(.body)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 260, alignment: .leading)
        .padding(.horizontal, 28)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
        .background {
            Image("HerdwayRange")
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                .overlay {
                    LinearGradient(stops: [
                        .init(color: HerdwayTheme.canvas, location: 0.24),
                        .init(color: HerdwayTheme.canvas.opacity(0.93), location: 0.42),
                        .init(color: .clear, location: 0.60)
                    ], startPoint: .leading, endPoint: .trailing)
                }
                .accessibilityHidden(true)
        }
        .clipped()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

struct SuiteBadge: View {
    let project: HerdwayProject
    var suffix: String? = nil
    var showMark: Bool = true

    // Older call sites still pass their labels in all caps.
    private var detail: String? {
        guard let suffix, !suffix.isEmpty else { return nil }
        switch suffix {
        case "SERVER CALIBRATION & HEALTH": return HerdwayL10n.string("Server checks")
        case "EXPLICIT CHECK REVIEW": return HerdwayL10n.string("Review server check")
        case "RUNWAY": return HerdwayL10n.string("Usage pace")
        default:
            guard suffix == suffix.uppercased() else { return HerdwayL10n.string(suffix) }
            return HerdwayL10n.string(String(suffix.prefix(1)) + suffix.dropFirst().lowercased())
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if showMark { SuiteMarkView(project: project, size: 15) }
            Text(project.displayName)
                .font(.callout.weight(.semibold))
                .foregroundStyle(project.accent)
            if let detail {
                Text("·").accessibilityHidden(true)
                Text(detail).font(.callout.weight(.medium))
            }
        }
        .foregroundStyle(.secondary)
        .textCase(nil)
        .lineLimit(1)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Suite

/// Settings and the suite sheet open the same destinations and use the same local readings.
struct SuiteDirectory: View {
    @EnvironmentObject private var model: AppModel
    var onOpen: () -> Void

    private var version: String {
        let stamp = BuildStamp.current
        let base = HerdwayL10n.format("Version %@ · Build %@", stamp.version, stamp.buildText)
        return stamp.revision.map { "\(base) · \($0)" } ?? base
    }

    var body: some View {
        VStack(spacing: 0) {
            HerdwayRangeHeader(title: "Herdway suite", subtitle: version, height: 148)
            VStack(spacing: 0) {
                ForEach(HerdwayProject.allCases) { project in
                    if project != .herdway { Divider().padding(.leading, 58) }
                    projectRow(project)
                }
            }
            .padding(4)
            .modifier(WorkspaceSurface())
            .padding(20)
        }
    }

    private func projectRow(_ project: HerdwayProject) -> some View {
        let metric = liveMetric(for: project)
        let destination = project == .quotaPier ? HerdwayL10n.string("Quota windows") : project.destination.title
        return Button {
            if project == .quotaPier {
                model.navigate(to: .overview, anchor: OverviewVerdict.quotaCardAnchor)
            } else if project == .memoPier {
                model.openProjectMemory()
            } else {
                model.navigate(to: project.destination)
            }
            onOpen()
        } label: {
            HStack(spacing: 12) {
                SuiteMarkView(project: project, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(project.displayName).font(.herdwaySectionTitle)
                    Text(project.summary).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(metric)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(CardButtonStyle(tint: project.accent, radius: Metrics.tileRadius))
        .accessibilityLabel("\(project.displayName). \(project.summary)")
        .accessibilityValue(metric)
        .accessibilityHint("Opens \(destination)")
        .help("Open \(destination)")
    }

    private func liveMetric(for project: HerdwayProject) -> String {
        if model.isScanBusy && !model.hasLanded(project == .quotaPier ? .quota : .inventory) {
            return HerdwayL10n.string("Scanning…")
        }
        return switch project {
        case .herdway:
            Format.count(model.inventory.agents.filter(\.isInstalled).count, "agent")
        case .mcpTare:
            Format.count(model.inventory.mcpServers.count, "server")
        case .quotaPier:
            model.quota.windows.isEmpty ? HerdwayL10n.string("No readings") : Format.count(model.quota.windows.count, "window")
        case .memoPier:
            Format.count(model.inventory.projects.filter(\.exists).count, "project")
        }
    }
}

struct HerdwayArtworkDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct SuiteShowcaseSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var selectedArtwork: HerdwayArtwork = .welcome
    @State private var exportDocument: HerdwayArtworkDocument?
    @State private var exporting = false
    @State private var exportNotice: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                SuiteDirectory { dismiss() }
                if let exportNotice {
                    Text(exportNotice).font(.callout).textSelection(.enabled)
                        .padding(.horizontal, 20).padding(.bottom, 12)
                }
            }
            Divider()
            HStack(spacing: 12) {
                Menu("Export artwork", systemImage: "square.and.arrow.down") {
                    ForEach(HerdwayArtwork.allCases) { art in
                        Button("Save \(art.title) as PNG…") { prepareExport(art) }
                    }
                }
                .fixedSize()
                Spacer()
                Button("Settings…") {
                    dismiss()
                    model.openSettings()
                }
                Button("Open \(SidebarSection.doctor.title)") {
                    model.navigate(to: .doctor)
                    dismiss()
                }
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Close Herdway Suite")
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 560, height: 540)
        .background(HerdwayTheme.canvas)
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .png,
                      defaultFilename: "Herdway-\(selectedArtwork.rawValue)") { result in
            switch result {
            case .success: exportNotice = "PNG saved."
            case .failure(let error): exportNotice = "Couldn’t save the PNG. \(error.localizedDescription)"
            }
        }
    }

    private func prepareExport(_ artwork: HerdwayArtwork) {
        do {
            selectedArtwork = artwork
            exportDocument = HerdwayArtworkDocument(data: try artwork.pngData())
            exportNotice = nil
            exporting = true
        } catch {
            exportNotice = "Couldn’t load this artwork."
        }
    }
}

// MARK: - Sidebar status

struct WorkspacePulseCard: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var currentSection: SidebarSection? = nil
    /// Render even in the quiet state (used for review snapshots). In the sidebar this stays `false`.
    var alwaysShow: Bool = false

    private var attentionCount: Int { model.needsYouCount }

    nonisolated static func isActionable(scanning: Bool, waiting: Int, whatsNew: Bool,
                                         needYou: Int, currentSection: SidebarSection?) -> Bool {
        if scanning { return true }
        if waiting > 0 { return currentSection != .runtime }
        if whatsNew { return true }
        if needYou > 0 { return currentSection != .doctor }
        return false
    }

    nonisolated static func destination(waiting: Int = 0, needYou: Int, projects: Int,
                                        hasSetup: Bool) -> (title: String, section: SidebarSection) {
        if waiting > 0 { return (HerdwayL10n.string("See who is waiting"), .runtime) }
        if needYou > 0 { return (HerdwayL10n.format("Open %@", SidebarSection.doctor.title), .doctor) }
        if projects > 0 { return (HerdwayL10n.string("Explore projects"), .projects) }
        if hasSetup { return (HerdwayL10n.string("Explore your setup"), .inventory) }
        return (HerdwayL10n.string("See supported agents"), .agents)
    }

    nonisolated static func line(scanning: String?, attention: Int?, live: Int?,
                                 waiting: [String] = [], whatsNew: Bool = false) -> String {
        if let scanning { return scanning.isEmpty ? HerdwayL10n.string("Reading your agents' records…") : HerdwayL10n.string(scanning) }
        if let headline = LiveStateCopy.headline(waiting: waiting) { return headline + "." }
        if whatsNew { return WhatsNew.companionLine }
        if let attention, attention > 0 { return OverviewGreeting.needsYouPhrase(attention) + "." }
        if let live, live > 0 { return HerdwayL10n.format("Watching %@.", Format.count(live, "live session")) }
        return HerdwayL10n.string("All quiet. Workspace ready.")
    }

    nonisolated static func artwork(scanning: Bool, attention: Int?, waiting: Int = 0,
                                    whatsNew: Bool = false) -> HerdwayArtwork {
        if scanning || waiting > 0 { return .inspect }
        if whatsNew { return .welcome }
        return (attention ?? 0) > 0 ? .inspect : .welcome
    }

    private var destination: (title: String, section: SidebarSection) {
        let inv = model.inventory
        let hasSetup = !inv.skills.isEmpty || !inv.mcpServers.isEmpty || !inv.instructionFiles.isEmpty
            || !inv.hooks.isEmpty || !inv.plugins.isEmpty || !inv.subagents.isEmpty || !inv.commands.isEmpty
        return Self.destination(waiting: model.waitingForYou.count, needYou: attentionCount,
                                projects: inv.projects.count, hasSetup: hasSetup)
    }

    var body: some View {
        let scanning = model.isScanBusy
        let attention = model.hasLanded(.doctor) ? attentionCount : nil
        let waitingCount = model.waitingForYou.count
        let actionable = Self.isActionable(scanning: scanning, waiting: waitingCount,
                                           whatsNew: model.whatsNewDue,
                                           needYou: attention ?? 0,
                                           currentSection: currentSection)
        if actionable || alwaysShow {
            let text = Self.line(
                scanning: scanning ? "Scanning local setup. You can keep exploring." : nil,
                attention: attention,
                live: model.hasLanded(.runtime) ? model.liveSessionCount : nil,
                waiting: model.waitingForYou,
                whatsNew: model.whatsNewDue
            )
            let offersWhatsNew = model.whatsNewDue && !scanning && waitingCount == 0
            let symbol = scanning ? "arrow.triangle.2.circlepath" : waitingCount > 0 ? "hand.raised" :
                offersWhatsNew ? "sparkles" : (attention ?? 0) > 0 ? "stethoscope" : "checkmark.circle"

            if scanning {
                Label(text, systemImage: symbol)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel(text)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let target = destination
                let action = offersWhatsNew ? WhatsNew.companionAction : target.title
                Button {
                    if offersWhatsNew {
                        openWindow(id: HerdwayWindow.whatsNew)
                    } else {
                        model.navigate(to: target.section)
                    }
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: symbol)
                            .foregroundStyle(waitingCount > 0 ? HerdwayTheme.caution : HerdwayTheme.accentText)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(text).font(.callout.weight(.medium)).lineLimit(2)
                            Text(action).font(.caption).foregroundStyle(HerdwayTheme.accentText)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10).padding(.vertical, 9)
                }
                .buttonStyle(CardButtonStyle(radius: Metrics.tileRadius))
                .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
                .accessibilityLabel("\(text) \(action)")
                .help("\(text) \(action)")
            }
        }
    }
}
