import SwiftUI

/// Agents and their effective settings, behind one picker.
///
/// Switches was the one sidebar row nothing in the app ever navigated to; it is a tab here rather than a
/// destination of its own. The `agentRequest` an Overview card sets is consumed by this container — not by
/// the installed-agents pane, which is not built at all while the Switches tab is showing, so a click on an
/// agent card used to land on the wrong tab and leave the request behind to fire on some later visit.
struct AgentsView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var tab: AgentsTab
    @State private var selected: AgentKind?
    /// Set while `selected` is given the agent the page opens on rather than one somebody picked. Only a pick is carried
    /// to Inventory's tool filter, which the two pages share: carried, the default turned an Inventory set to "All
    /// tools" into Claude Code's alone, on every visit to this page, and its tabs and counts with it.
    @State private var openedOnDefault = false

    /// The agent the page opens on: the first one installed on this Mac (a folder or a CLI), in the list's own order.
    /// It was always Claude Code, so a Mac with only Codex or only Cursor opened the page on an agent marked "not
    /// installed" — the first thing a tester without Claude Code met there.
    nonisolated static func opening(_ agents: [AgentStatus]) -> AgentKind? {
        agents.first(where: \.isInstalled)?.kind ?? agents.first?.kind
    }

    var body: some View {
        // A list and its detail, like Projects: the toolbar names the page, so the tab row is the first thing in it.
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                SegmentedTabBar(tabs: AgentsTab.allCases, selection: $tab,
                                title: \.title, symbol: \.symbol,
                                count: { $0 == .switches && model.switchDisagreementCount > 0 ? model.switchDisagreementCount : nil })
                Spacer(minLength: 12)
                if tab == .installed, !model.inventory.agents.isEmpty {
                    let installed = model.inventory.agents.filter(\.isInstalled).count
                    Text("\(installed) of \(model.inventory.agents.count) installed")
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .pageGutter().padding(.vertical, 12)
            .background(HerdwayTheme.canvas)
            Divider()
            switch tab {
            case .installed: installed
            case .switches: SwitchesView()
            }
        }
        .background(HerdwayTheme.canvas)
        .onAppear {
            if selected == nil {
                if let chosen = model.capabilityBrowser.agent { selected = chosen } else { openOnDefault() }
            }
            consumeAgentRequest()
        }
        .onChange(of: selected) { _, value in
            if openedOnDefault { openedOnDefault = false; return }
            model.capabilityBrowser.agent = value
        }
        .onChange(of: model.agentRequest) { consumeAgentRequest() }
        // The page can open before the first scan has listed the agents.
        .onChange(of: model.inventory.agents.map(\.kind)) {
            if selected == nil { openOnDefault() }
        }
    }

    private func openOnDefault() {
        guard let first = Self.opening(model.inventory.agents) else { return }
        openedOnDefault = true
        selected = first
    }

    private func consumeAgentRequest() {
        guard let requested = model.agentRequest else { return }
        openedOnDefault = false
        selected = requested
        tab = .installed
        model.agentRequest = nil
    }

    private var installed: some View {
        HSplitView {
            List(model.inventory.agents, selection: $selected) { a in
                HStack(spacing: 10) {
                    AgentMonogram(agent: a.kind, size: 30)
                        .accessibilityHidden(true)
                        .opacity(a.isInstalled ? 1 : 0.45)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(a.kind.displayName)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(a.isInstalled ? .primary : .secondary)
                            .lineLimit(1)
                        Text(a.isInstalled ? (a.version.map { "v\($0)" } ?? HerdwayL10n.string("Installed")) : HerdwayL10n.string("Not installed"))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if a.isInstalled, let last = a.lastActivity {
                        Text(Format.relative(last))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help("Last active \(Format.date(last))")
                    }
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
                .tag(a.kind)
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .background(HerdwayTheme.surface)
            .frame(minWidth: 220, idealWidth: 240, maxWidth: 280)
            if let kind = selected, let status = model.inventory.agentStatus(kind) {
                AgentDetail(status: status)
                    .id(kind)
                    // The native split must use the pane it is given, not the ideal width of its menu or cards.
                    .takingOfferedSpace()
                    .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if model.state(.inventory, hasValue: !model.inventory.agents.isEmpty) == .scanning {
                    EmptyHint(title: "Finding your agents…", detail: "Their setup will appear here as the scan finishes.", symbol: "cpu")
                } else {
                    EmptyHint(title: "Select an agent", detail: "Installation, configuration files and data footprint.", symbol: "cpu")
                }
            }
        }
    }
}

private struct AgentDetail: View {
    @EnvironmentObject private var model: AppModel
    let status: AgentStatus
    @State private var configFiles: [String] = []
    var kind: AgentKind { status.kind }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                identity
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Capabilities").font(.herdwaySectionTitle)
                        Spacer()
                        CapabilityCoverageButton(agent: kind)
                    }
                    CapabilityContextControls(wraps: true)
                    if kind == .antigravity {
                        CapabilitySurfacePicker()
                    }
                    VStack(spacing: 0) {
                        ForEach(InventoryTab.allCases) { category in
                            if category != InventoryTab.allCases.first { Divider().padding(.leading, 40) }
                            capabilityRow(category)
                        }
                    }
                    .padding(4)
                    .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
                }
                usage
                DisclosureGroup("Installation and disk details · \(Format.bytes(status.dataSizeBytes))") {
                GroupBox("Paths") {
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent("Home") { PathLink(path: status.homePath) }
                        // `~` as every other path on the card has it; the whole path on the hover.
                        if let cli = status.cliPath { LabeledContent("CLI") { Text(FS.abbreviate(cli)).font(.herdwayMono).textSelection(.enabled).help(cli) } }
                        if status.kind == .antigravity {
                            ForEach((status.surfaceVersions ?? [:]).keys.sorted(), id: \.self) { name in KeyValue(name, status.surfaceVersions?[name] ?? "") }
                            ForEach((model.inventory.antigravitySidecars ?? [:]).keys.sorted(), id: \.self) { name in
                                KeyValue("Sidecar · " + name, model.inventory.antigravitySidecars?[name] ?? "")
                            }
                        }
                        ForEach(configFiles, id: \.self) { f in LabeledContent(URL(fileURLWithPath: f).lastPathComponent) { PathLink(path: f) } }
                    }
                }
                GroupBox("Disk footprint") {
                    let entries = model.disk.entries(for: kind)
                    if entries.isEmpty { Text(model.state(.disk, hasValue: false) == .scanning ? ScanCopy.scanning(.disk) : "Nothing measured.").foregroundStyle(.secondary) }
                    else {
                        Table(entries) {
                            TableColumn("Item") { e in Text(URL(fileURLWithPath: e.path).lastPathComponent).font(.herdwayMono) }
                            TableColumn("Category") { e in Text(e.category).font(.callout) }.width(100)
                            TableColumn("Size") { e in Text(Format.bytes(e.bytes) + (e.truncated ? "+" : "")).font(.herdwayMono.monospacedDigit()) }.width(90).alignment(.numeric)
                            TableColumn("Files") { e in Text(e.files.formatted()).font(.herdwayMono.monospacedDigit()) }.width(70).alignment(.numeric)
                            TableColumn("Reclaimable") { e in Image(systemName: e.reclaimable ? "checkmark.circle" : "minus").foregroundStyle(e.reclaimable ? Color.positive : Color.secondary) }.width(80)
                            TableColumn("Note") { e in Text(e.note ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        }
                        .tableFitsContent(rows: entries.count, estimatedRowHeight: 28, sizing: .exact)
                        .tableBleed()
                    }
                }
                }
                .font(.callout.weight(.medium))
            }
            .pageGutter().padding(.vertical, 20)
        }
        .background(HerdwayTheme.canvas)
        .task(id: "\(status.homePath)|\(model.lastRefresh?.timeIntervalSince1970 ?? 0)") {
            configFiles = []
            let candidates = configCandidates
            let worker = Task.detached(priority: .userInitiated) {
                candidates.filter { !Task.isCancelled && FS.exists(URL(fileURLWithPath: $0)) }
            }
            let found = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            configFiles = found
        }
    }

    private var identity: some View {
        HStack(spacing: 12) {
            AgentMonogram(agent: kind, size: 42)
                .opacity(status.isInstalled ? 1 : 0.45)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.displayName).font(.herdwayPageTitle)
                Text(status.isInstalled ? (status.version.map { HerdwayL10n.format("Installed · v%@", $0) } ?? HerdwayL10n.string("Installed")) : HerdwayL10n.string("Not installed"))
                    .font(.callout).foregroundStyle(.secondary)
                if let verified = VerifiedVersions.entry(for: kind, cliPath: status.cliPath) {
                    Text("Readers verified on v\(verified.version) (\(verified.verifiedOn))")
                        .font(.caption).foregroundStyle(.secondary)
                        .help(verified.covers)
                }
            }
            Spacer(minLength: 0)
            Menu {
                if !configFiles.isEmpty {
                    Section("Open in editor") {
                        ForEach(configFiles, id: \.self) { file in
                            Button(FS.abbreviate(file)) { model.openInEditor(file) }
                        }
                    }
                }
                if status.homeExists {
                    Button("Reveal folder in Finder") { model.reveal(status.homePath) }
                }
                Link("Settings guide", destination: CapabilityManagementActions.managementURL(kind))
            } label: {
                Label("Settings", systemImage: "folder")
            }
            .fixedSize()
            .accessibilityLabel("Settings for \(kind.displayName)")
        }
    }

    private func capabilityRow(_ category: InventoryTab) -> some View {
        let summary = model.inventory.capabilitySummary(category, agent: kind, surface: model.capabilityBrowser.surface,
                                                        context: model.capabilityContext)
        return HStack(spacing: 6) {
            Button { open(category, filter: .all) } label: {
                HStack(spacing: 10) {
                    Image(systemName: category.symbol)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            Text(category.title).font(.body.weight(.medium))
                            Spacer(minLength: 0)
                            availability(summary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(category.title).font(.body.weight(.medium))
                            availability(summary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(NavigationRowButtonStyle())
            .help(category.subtitle)
            .accessibilityLabel("Open \(category.title) for \(kind.displayName), \(summary.total) found, \(summary.available) available, \(summary.unknown) unknown")
            if summary.attention > 0 {
                Button { open(category, filter: .attention) } label: {
                    Label("Review \(summary.attention)", systemImage: "exclamationmark.triangle")
                        .font(.callout.weight(.medium)).foregroundStyle(Color.caution)
                }
                .buttonStyle(.borderless)
                .fixedSize()
                .padding(.trailing, 10)
                .accessibilityLabel("Review \(summary.attention) items needing attention in \(category.title) for \(kind.displayName)")
            }
        }
    }

    private func availability(_ summary: CapabilitySummary) -> some View {
        let unknown = summary.unknown > 0 ? " · \(summary.unknown) unknown" : ""
        return Text(summary.total == 0 ? "None found" : "\(summary.available) of \(summary.total) available" + unknown)
            .font(.callout.monospacedDigit())
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
    }

    private func open(_ category: InventoryTab, filter: CapabilityListFilter) {
        model.openCapabilities(category, agent: kind)
        model.capabilityBrowser.filters[category] = filter
        // The count includes both rule panes. Prefer the current pane unless only its sibling has matches.
        if category == .rules {
            if model.capabilityInstructionRows.isEmpty { model.capabilityBrowser.rulesMode = 1 }
            if model.capabilityCommandRows.isEmpty { model.capabilityBrowser.rulesMode = 0 }
        }
    }

    private var usage: some View {
        let tally = model.tally(for: kind)
        let depth = model.historyCoverage.agents.first { $0.agent == kind }
        let sessionsHelp = depth?.detail ?? (model.state(.sessions, hasValue: false) == .scanning
                                             ? ScanCopy.scanning(.sessions)
                                             : "Nothing from \(kind.displayName) inside the history window.")
        let period = tally.indexedSpanDays.map { "\($0)d indexed" } ?? HerdwayL10n.string("All indexed")
        let runs = tally.children > 0 ? " · \(Format.count(tally.children, "spawned run"))" : ""
        let tokens = tally.usageRecorded > 0 ? Format.tokens(tally.tokens) : "—"
        let coverage = tally.usageRecorded == 0 ? HerdwayL10n.string("Not recorded")
            : tally.usageUnrecorded + tally.usagePartial > 0 ? HerdwayL10n.string("Recorded subset") : HerdwayL10n.string("Includes spawned runs")

        return VStack(alignment: .leading, spacing: 10) {
            Text("Activity").font(.herdwaySectionTitle)
            BalancedGrid(minimumItemWidth: 145, spacing: 12, maxColumns: 3) {
                reading("Sessions", value: "\(tally.topLevel)", detail: period + runs)
                    .help(sessionsHelp)
                reading("Tokens", value: tokens, detail: coverage)
                reading("Last active", value: status.lastActivity.map { Format.relative($0) } ?? "—", detail: "")
            }
        }
    }

    private func reading(_ title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(HerdwayL10n.string(title)).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.title3.weight(.medium).monospacedDigit())
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .combine)
    }

    private var configCandidates: [String] {
        let h = status.homePath
        let candidates: [String]
        switch kind {
        case .claude: candidates = [h + "/settings.json", FS.home.path + "/.claude.json", h + "/CLAUDE.md"]
        case .codex: candidates = [h + "/config.toml", h + "/hooks.json", h + "/AGENTS.md"]
        case .cursor: candidates = [h + "/mcp.json", h + "/hooks.json"]
        case .antigravity: candidates = [h + "/mcp_config.json", h + "/hooks.json", h + "/config.json", AntigravityLayout.geminiFolder.path + "/GEMINI.md"]
        case .opencode: candidates = [h + "/opencode.jsonc", h + "/opencode.json"]
        case .copilot: candidates = [h + "/config.json", h + "/mcp-config.json", h + "/settings.json"]
        }
        return candidates
    }
}
