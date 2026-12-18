import SwiftUI

/// The six tables that used to be six sidebar rows, behind one picker.
///
/// A container that switches children: each table keeps its own toolbar items, selection and requests. The page has
/// one search field, filtering the tab that is showing, and one inspector, showing the record selected in it
/// (`InventoryInspector`).
struct InventoryView: View {
    @EnvironmentObject private var model: AppModel
    @Binding var tab: InventoryTab

    var body: some View {
        let counts = Dictionary(uniqueKeysWithValues: InventoryTab.allCases.map { ($0, model.capabilityCount($0)) })
        let summary = model.inventory.capabilitySummary(tab, agent: model.capabilityBrowser.agent,
                                                        surface: model.capabilityBrowser.surface, context: model.capabilityContext)
        VStack(alignment: .leading, spacing: 0) {
            ViewThatFits(in: .horizontal) {
                SegmentedTabBar(tabs: InventoryTab.allCases, selection: $tab,
                                title: \.title, symbol: \.symbol,
                                count: { counts[$0, default: 0] },
                                help: { "\($0.subtitle) · \(Format.count(counts[$0, default: 0], "item")) in the selected context" })
                    .frame(maxWidth: .infinity, alignment: .leading)
                SegmentedTabBar(tabs: InventoryTab.allCases, selection: $tab,
                                title: \.title, symbol: \.symbol,
                                help: { "\($0.subtitle) · \(Format.count(counts[$0, default: 0], "item")) in the selected context" })
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Picker("Inventory", selection: $tab) {
                        ForEach(InventoryTab.allCases) { t in
                            Text("\(t.title) · \(counts[t, default: 0])").tag(t)
                        }
                    }.labelsHidden().fixedSize()
                    Spacer()
                }
            }
            .pageGutter().padding(.vertical, 12)
            Divider()
            FlowRow(spacing: 12, rowSpacing: 8) {
                Picker("Agent", selection: $model.capabilityBrowser.agent) {
                    Text("All agents").tag(AgentKind?.none)
                    ForEach(AgentKind.allCases) { Text($0.displayName).tag(AgentKind?.some($0)) }
                }
                .fixedSize()
                if model.capabilityBrowser.agent == .antigravity {
                    CapabilitySurfacePicker()
                }
                CapabilityContextControls(wraps: true)
                if tab == .skills {
                    Picker("Scope", selection: $model.capabilityBrowser.skillScope) {
                        Text("All scopes").tag(ConfigScope?.none)
                        ForEach(ConfigScope.allCases, id: \.self) { Text($0.displayName).tag(ConfigScope?.some($0)) }
                    }
                    .fixedSize()
                }
            }
            .pageGutter().padding(.top, 12)
            HStack(spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    stateFilter(summary).pickerStyle(.segmented).fixedSize()
                    stateFilter(summary).pickerStyle(.menu)
                }
                .controlSize(.small)
                .help("Totals for this agent and context before search and scope filters. Availability comes from local configuration.")
                Spacer(minLength: 0)
                if summary.unknown > 0 {
                    Text("\(summary.unknown) unknown")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                CapabilityCoverageButton(agent: model.capabilityBrowser.agent)
            }
            .pageGutter().padding(.vertical, 12)
            if let notice = model.capabilityBrowser.routeNotice {
                HStack(spacing: 8) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .foregroundStyle(HerdwayTheme.accentText)
                    Text(notice)
                    Spacer(minLength: 8)
                    Button("Dismiss") { model.capabilityBrowser.routeNotice = nil }
                        .buttonStyle(.inlineLink)
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(HerdwayTheme.inset, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        .strokeBorder(HerdwayTheme.border, lineWidth: 0.75)
                }
                .pageGutter().padding(.bottom, 8)
                .accessibilityElement(children: .contain)
            }
            // A stable identity per tab: the six children own unlike tables and selections, and reusing one's state for
            // another is how a selection lands on a row that does not exist.
            content.id(tab)
        }
        .background(HerdwayTheme.canvas)
        // On the page, not on the table: see `InventoryInspector`. The toolbar keeps the system's own background, as on
        // every other page. The shared presentation bounds the page to the space beside its inspector.
        .herdwayInspector(isPresented: Binding(get: { model.inventoryInspection(tab) != nil },
                                              set: { if !$0 { model.endInventoryInspection(tab) } })) {
            InventoryInspector(tab: tab)
        }
        // One search field for the page, filtering the tab that is showing; each tab keeps its own words.
        .herdwaySearchable(text: Binding(get: { model.capabilityBrowser.search(tab) },
                                        set: { model.capabilityBrowser.searches[tab] = $0 }),
                          prompt: tab.searchPrompt)
    }

    private func stateFilter(_ summary: CapabilitySummary) -> some View {
        let filter = Binding(get: { model.capabilityBrowser.filter(tab) },
                             set: { model.capabilityBrowser.filters[tab] = $0 })
        return Picker("Configuration state", selection: filter) {
            Text("All found (\(summary.total))").tag(CapabilityListFilter.all)
            Text("Available (\(summary.available))").tag(CapabilityListFilter.available)
            Text("Needs attention (\(summary.attention))").tag(CapabilityListFilter.attention)
        }
        .labelsHidden()
        .accessibilityLabel("Configuration state")
    }

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .skills: SkillsView()
        case .subagents: SubAgentsView()
        case .mcp: MCPView()
        case .rules: RulesCommandsView()
        case .hooks: HooksView()
        case .plugins: PluginsView()
        }
    }
}

/// The record selected in the showing tab's table, in the page's one inspector.
///
/// Each tab used to attach its own `.inspector` to its table, under the page's tabs, filters and status line. macOS builds
/// an inspector as a split view that takes the window's toolbar to be directly above it, and from macOS 26 it draws the
/// toolbar's background band at its own top edge. Under the page's controls that was a toolbar's height of near-opaque
/// white across the table's header and first row (measured on macOS 27.0.1, with or without a record selected), which the
/// page could only hide by hiding the toolbar's background for the whole window — so Inventory was the one page without
/// the system's toolbar. At the top of the page the band is the toolbar's own, as it is on Sessions.
struct InventoryInspector: View {
    @EnvironmentObject private var model: AppModel
    let tab: InventoryTab

    var body: some View {
        switch model.inventoryInspection(tab) {
        case .skill(let skill): SkillInspector(skill: skill).takingOfferedSpace().inspectorColumnWidth(min: 320, ideal: 400, max: 560)
        case .subagent(let agent): SubAgentInspector(agent: agent).takingOfferedSpace().inspectorColumnWidth(min: 320, ideal: 400, max: 560)
        case .mcpServer(let resolved):
            MCPInspector(server: resolved.server, resolution: resolved).takingOfferedSpace().inspectorColumnWidth(min: 340, ideal: 420, max: 600)
        case .instructionFile(let file): InstructionInspector(file: file).takingOfferedSpace().inspectorColumnWidth(min: 320, ideal: 420, max: 600)
        case .command(let command): CommandInspector(command: command).takingOfferedSpace().inspectorColumnWidth(min: 320, ideal: 420, max: 600)
        case .hook(let hook): HookInspector(hook: hook).takingOfferedSpace().inspectorColumnWidth(min: 320, ideal: 420, max: 600)
        case .plugin(let plugin): PluginInspector(plugin: plugin).takingOfferedSpace().inspectorColumnWidth(min: 320, ideal: 400, max: 560)
        case nil: EmptyView()
        }
    }
}
