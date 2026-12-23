import SwiftUI
import AppKit

/// The configuration context the capability views read — a cached selection; choosing one never starts a scan or a
/// process — and the way to add a project Herdway has not detected.
///
/// Long project paths stay in the menu and in the tooltip; they must not determine the closed picker's width.
struct CapabilityContextControls: View {
    @EnvironmentObject private var model: AppModel
    /// An open inspector can leave only 320 points for these controls.
    var wraps = false

    var body: some View {
        if wraps {
            FlowRow(spacing: 8, rowSpacing: 8) { controls }
        } else {
            HStack(spacing: 8) { controls }
        }
    }

    @ViewBuilder private var controls: some View {
        let pickerProjects = Self.pickerProjects(
            detected: model.inventory.capabilityProjects,
            additional: model.capabilityBrowser.additionalProjects,
            selected: model.capabilityContext
        )
        Picker("Context", selection: $model.capabilityContext) {
            Text("All detected projects").tag(CapabilityContext.all)
            Text("User configuration").tag(CapabilityContext.user)
            ForEach(pickerProjects, id: \.self) { path in
                Text(FS.abbreviate(path)).tag(CapabilityContext.project(path))
            }
        }
        .lineLimit(1)
        .truncationMode(.middle)
        .frame(minWidth: 0, idealWidth: 245, maxWidth: 370, alignment: .leading)
        .help("\(model.capabilityContext.label)\n\nChoose a project to include its overrides. All detected projects combines definitions across projects.")
        Button(action: chooseDirectory) {
            Label("Choose working directory…", systemImage: "folder.badge.plus")
                .labelStyle(.iconOnly)
        }
            .fixedSize()
            .accessibilityLabel("Choose working directory…")
            .help("Choose and scan a project that Herdway has not detected. This does not approve its configuration in an agent.")
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Choose a working directory"
        panel.prompt = "Scan this project"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let path = ProjectAssembler.normalize(url.path)
            if !model.capabilityBrowser.additionalProjects.contains(path) { model.capabilityBrowser.additionalProjects.append(path) }
            model.capabilityContext = .project(path)
            Task { await model.refreshAll(reason: .manual) }
        }
    }

    nonisolated static func pickerProjects(detected: [String], additional: [String], selected: CapabilityContext) -> [String] {
        var set = Set(detected + additional)
        if case .project(let current) = selected { set.insert(current) }
        return set.sorted()
    }
}

struct CapabilitySurfacePicker: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Picker("Surface", selection: $model.capabilityBrowser.surface) {
            ForEach(CapabilityBrowserState.Surface.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .fixedSize()
    }
}

/// Keep the full evidence on hover and in VoiceOver, even where only a compact state fits.
struct CapabilityStateCell: View {
    let state: CapabilityState
    var label: String? = nil
    var evidence: String? = nil
    var attention: Bool? = nil

    private var title: String {
        if let label, label != state.label { return HerdwayL10n.string(label) }
        switch state.availability {
        case .available:
            switch state.invocation {
            case .automatic, .nameOnly: return HerdwayL10n.string("Available")
            case .manual: return HerdwayL10n.string("Manual only")
            case .modelOnly: return HerdwayL10n.string("Model only")
            }
        case .disabled: return HerdwayL10n.string("Disabled")
        case .overridden: return HerdwayL10n.string("Overridden")
        case .merged: return HerdwayL10n.string("Merged")
        case .needsApproval: return HerdwayL10n.string("Needs approval")
        case .unknown: return HerdwayL10n.string("Unknown")
        case .unavailable: return HerdwayL10n.string("Unavailable")
        }
    }

    var body: some View {
        let flagged = attention ?? state.needsAttention
        let detail = evidence ?? state.reason
        HStack(spacing: 4) {
            if flagged {
                Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            }
            Text(title)
        }
        .font(.caption.weight(flagged ? .medium : .regular))
        .lineLimit(1)
        .foregroundStyle(flagged ? Color.caution : Color.secondary)
        .help((label ?? state.label) + "\n" + detail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? state.label)
        .accessibilityHint(detail)
    }
}

/// What the configuration context covers and which of its sources could not be read, behind a link that names the
/// shortfall when there is one. It was a disclosure row of its own under the context picker.
struct CapabilityCoverageButton: View {
    @EnvironmentObject private var model: AppModel
    var agent: AgentKind? = nil
    @State private var showing = false

    var body: some View {
        let issues = model.inventory.capabilityIssues(agent: agent, context: model.capabilityContext)
        Button { showing.toggle() } label: {
            if issues.isEmpty {
                Label("Coverage", systemImage: "info.circle")
            } else {
                Label(Format.count(issues.count, "incomplete source"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.caution)
            }
        }
        .buttonStyle(.inlineLink)
        .fixedSize()
        .help("What this context covers, and any configuration source that could not be read")
        .accessibilityLabel(issues.isEmpty ? "Configuration coverage" : "Configuration coverage, \(Format.count(issues.count, "incomplete source"))")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Configuration coverage").font(.herdwaySectionTitle)
                Text(model.capabilityContext == .all
                     ? "This is an aggregate of discovered sources. Select a project to see which definitions apply there."
                     : model.capabilityContext == .user
                     ? "User configuration excludes project overrides. It does not describe every project's effective setup."
                     : "Applies discovered user, plugin and ancestor project sources to the selected working directory.")
                Text(CapabilityResolver.coverageLimit).foregroundStyle(.secondary)
                if !issues.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(issue.issue ?? "").foregroundStyle(.caution)
                                    PathLink(path: issue.sourceFile)
                                }
                            }
                        }
                    }
                    .frame(height: min(240, CGFloat(issues.count) * 76))
                    .herdwayWell(padding: 10)
                } else if model.inventory.capabilityPolicies == nil {
                    Text("Rescan to capture configuration coverage.").foregroundStyle(.caution)
                } else {
                    Label("No read or format failures in the captured configuration sources.", systemImage: "checkmark.circle")
                        .foregroundStyle(.positive)
                }
                if let date = model.inventory.scannedAt {
                    Text("Scanned \(Format.relative(date))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 420, alignment: .leading)
            .background(HerdwayTheme.surface)
        }
    }
}

/// Empty discovery and incomplete discovery carry different actions; filtered tables never imply an absence.
struct CapabilityEmptyView: View {
    @EnvironmentObject private var model: AppModel
    let tab: InventoryTab
    var body: some View {
        let issues = model.inventory.capabilityIssues(agent: model.capabilityBrowser.agent, context: model.capabilityContext)
        let summary = model.inventory.capabilitySummary(tab, agent: model.capabilityBrowser.agent, surface: model.capabilityBrowser.surface, context: model.capabilityContext)
        let unsupported = CapabilityCoverage.unsupportedReason(tab, agent: model.capabilityBrowser.agent)
        let filtered = summary.total > 0
        let topic = tab == .mcp ? "MCP servers" : tab.title.lowercased()
        let title = filtered ? "No \(topic) match" : !issues.isEmpty ? "Some sources couldn’t be read"
            : unsupported != nil ? "Local coverage is unavailable" : "No \(topic) found here"
        let detail = filtered ? "Clear the search and filters to see all items in this context."
            : !issues.isEmpty ? "Open Coverage to find the affected files. Check folder access, then rescan."
            : unsupported ?? "Choose a different agent or project, or check the agent’s settings."
        ScrollView {
            VStack(spacing: 12) {
                EmptyHint(title: title, detail: detail, symbol: tab.symbol)
                if summary.total > 0 {
                    Button("Show all found") {
                        model.capabilityBrowser.searches[tab] = ""
                        model.capabilityBrowser.filters[tab] = .all
                        if tab == .skills { model.capabilityBrowser.skillScope = nil }
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Rescan configuration") { Task { await model.refreshAll(reason: .manual) } }
                        .buttonStyle(.bordered)
                    if let agent = model.capabilityBrowser.agent {
                        CapabilityManagementActions(agent: agent, sourceFile: nil, sourceKey: nil,
                                                    scope: model.capabilityContext.projectPath == nil ? .user : .project,
                                                    projectPath: model.capabilityContext.projectPath)
                            .frame(maxWidth: 460)
                            .herdwayWell(padding: 12)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum CapabilityCoverage {
    static func unsupportedReason(_ tab: InventoryTab, agent: AgentKind?) -> String? {
        switch (tab, agent) {
        case (.hooks, .opencode): "OpenCode's executable plugins and runtime hooks are not inspected by Herdway's local hook reader. Manage them in OpenCode."
        case (.hooks, .copilot): "Copilot CLI hook configuration is not covered by Herdway's local hook reader. Inspect this scope in Copilot CLI."
        default: nil
        }
    }
}
