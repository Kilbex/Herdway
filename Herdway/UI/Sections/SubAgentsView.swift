import SwiftUI

enum SubAgentTableColumn: String, ChoosableColumn {
    case agent, host, state, scope, runs, description, source, model, tools, promptTok
    var id: String { rawValue }
    var isDefaultVisible: Bool { ![.source, .tools, .promptTok].contains(self) }
    var isRequired: Bool { self == .agent }
}

struct SubAgentsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("herdway.inventory.subagents.columns") private var columnChoices = ""
    @State private var columns = TableColumnCustomization<SubAgentRecord>()
    private var selection: Binding<SubAgentRecord.ID?> { Binding(get: { model.capabilityBrowser.selections[.subagents] }, set: { model.capabilityBrowser.selections[.subagents] = $0 }) }
    // Runs descending, then name, as on Skills. The session index here holds 347 spawns under 70 distinct
    // sub-agent names, and seven of those names account for 281 of them: a roster in name order buries the
    // rows that answer "what actually runs" among the ones that never have.
    @State private var sortOrder = SubAgentsView.defaultSortOrder

    /// The order the table opens in, named so a test can read it.
    static let defaultSortOrder = [KeyPathComparator(\SubAgentRecord.usageCount, order: .reverse)]

    private var rows: [SubAgentRecord] {
        Self.ordered(model.capabilitySubagentRows, using: sortOrder)
    }

    /// The name is a second key applied here rather than a second entry in `sortOrder`: `Table` replaces that
    /// array with one comparator on every header click, so a two-key default survives exactly one click.
    static func ordered(_ agents: [SubAgentRecord], using sortOrder: [KeyPathComparator<SubAgentRecord>]) -> [SubAgentRecord] {
        agents.sorted(using: sortOrder + [KeyPathComparator(\SubAgentRecord.name)])
    }

    var body: some View {
        Group {
            if model.state(.inventory, hasValue: !model.inventory.subagents.isEmpty) == .scanning {
                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading sub-agent definitions and permissions.", symbol: "person.2.badge.gearshape")
            } else if rows.isEmpty {
                CapabilityEmptyView(tab: .subagents)
            } else {
                Table(rows, selection: selection, sortOrder: $sortOrder, columnCustomization: $columns) {
                    TableColumn("Agent", value: \.name) { a in
                        HStack(spacing: 6) {
                            if !a.isValid { Image(systemName: "exclamationmark.triangle").foregroundStyle(.caution).help(a.skipReason ?? "") }
                            if a.disabled { Image(systemName: "pause.circle").foregroundStyle(.secondary) }
                            Text(a.name).fontWeight(.medium).lineLimit(1).help(a.name)
                        }
                    }.width(min: 110, ideal: 130)
                        .customizationID(SubAgentTableColumn.agent.id)
                        .disabledCustomizationBehavior(.visibility)
                    TableColumn("Host") { a in AgentBadge(agent: a.agent) }.width(AgentBadge.columnWidth)
                        .customizationID(SubAgentTableColumn.host.id)
                    TableColumn("State") { a in
                        let state = model.inventory.subagentState(a, context: model.capabilityContext)
                        CapabilityStateCell(state: state)
                    }.width(min: 84, ideal: 94)
                        .customizationID(SubAgentTableColumn.state.id)
                    // Sorted by the text it prints — a plugin, a project's folder, or the scope's name — not by the
                    // scope's raw case, which grouped every project together whatever the column called it.
                    TableColumn("Scope", value: \.scopeLabel) { a in Text(a.scopeLabel).font(.caption).foregroundStyle(.secondary) }.width(min: 66, ideal: 75)
                        .customizationID(SubAgentTableColumn.scope.id)
                    TableColumn("Runs", value: \.usageCount) { a in Text("\(a.usageCount)").font(.herdwayMono.monospacedDigit()) }.width(50).alignment(.numeric)
                        .customizationID(SubAgentTableColumn.runs.id)
                    TableColumn("Description") { a in
                        Text(a.description).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).help(a.description)
                    }.width(min: 100, ideal: 136)
                        .customizationID(SubAgentTableColumn.description.id)
                    TableColumn("Source") { a in Text(FS.abbreviate(a.path)).font(.herdwayMono).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }.width(min: 120, ideal: 200)
                        .customizationID(SubAgentTableColumn.source.id)
                        .defaultVisibility(SubAgentTableColumn.source.isDefaultVisible ? .visible : .hidden)
                    TableColumn("Model") { a in Text(a.model ?? "inherit").font(.herdwayMono).foregroundStyle(a.model == nil ? .secondary : .primary) }.width(76)
                        .customizationID(SubAgentTableColumn.model.id)
                    TableColumn("Tools") { a in Text(a.tools.isEmpty ? "all" : a.tools.joined(separator: ", ")).font(.caption).lineLimit(1) }.width(min: 80, ideal: 160)
                        .customizationID(SubAgentTableColumn.tools.id)
                        .defaultVisibility(SubAgentTableColumn.tools.isDefaultVisible ? .visible : .hidden)
                    TableColumn("Prompt ≈tok", value: \.tokensEstimate) { a in Text(Format.tokens(a.tokensEstimate)).font(.herdwayMono.monospacedDigit()) }.width(80).alignment(.numeric)
                        .customizationID(SubAgentTableColumn.promptTok.id)
                        .defaultVisibility(SubAgentTableColumn.promptTok.isDefaultVisible ? .visible : .hidden)

                }
                .tableFitsContent(rows: rows.count, estimatedRowHeight: 26)
                .tableGutter()
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .rememberColumns($columns, for: SubAgentTableColumn.self, in: $columnChoices)
        // The selected sub-agent's inspector is the page's (`InventoryInspector`).
        .onAppear { consumeSubAgentRequest() }
        .onChange(of: model.subagentRequest) { consumeSubAgentRequest() }
    }

    /// Opens the sub-agent a Projects context row asked for, with the search that could hide its row cleared.
    private func consumeSubAgentRequest() {
        guard let id = model.subagentRequest else { return }
        model.subagentRequest = nil
        model.revealCapability(.subagent(id))
        selection.wrappedValue = id
    }
}

struct SubAgentInspector: View {
    @EnvironmentObject private var model: AppModel
    let agent: SubAgentRecord
    @State private var tab = 0

    var body: some View {
        VStack(spacing: 0) {
            Picker("Sub-agent details", selection: $tab) { Text("Overview").tag(0); Text("Prompt").tag(1) }.pickerStyle(.segmented).labelsHidden().padding(10)
            if tab == 1 {
                FilePreview(path: agent.path, revision: "\(agent.modified?.timeIntervalSince1970 ?? 0)", format: .prompt)
            } else { overview }
        }
    }

    private var overview: some View {
        Form {
            Section { Text(agent.description).font(.callout) } header: { HStack(spacing: 8) { AgentBadge(agent: agent.agent); Text(agent.name).font(.herdwaySectionTitle) } }
            if let r = agent.skipReason { Section("Problem") { Text(r).foregroundStyle(.caution).font(.callout) } }
            Section("Configuration") {
                KeyValue("Working directory", model.capabilityContext.label)
                let state = model.inventory.subagentState(agent, context: model.capabilityContext)
                KeyValue("State", state.label)
                Text(state.reason).font(.caption).foregroundStyle(.secondary)
                CapabilityManagementActions(agent: agent.agent, sourceFile: agent.path, sourceKey: nil, scope: agent.scope, projectPath: agent.projectPath, operation: .agent, subject: agent.name)
            }
            Section("Model and permissions") {
                KeyValue("Model", agent.model ?? "inherit")
                KeyValue("Tools", agent.tools.isEmpty ? "all available" : agent.tools.joined(separator: ", "))
                if !agent.disallowedTools.isEmpty { KeyValue("Disallowed", agent.disallowedTools.joined(separator: ", ")) }
                if let p = agent.permissionMode { KeyValue("Permission mode", p) }
                if let m = agent.maxTurns { KeyValue("Max turns", "\(m)") }
                if !agent.skills.isEmpty { KeyValue("Preloaded skills", agent.skills.joined(separator: ", ")) }
                if let m = agent.memory { KeyValue("Memory", m) }
                if let e = agent.effort { KeyValue("Effort", e) }
                if let m = agent.mode { KeyValue("Mode", m) }
                if agent.mcpServerCount > 0 { KeyValue("MCP servers", "\(agent.mcpServerCount)") }
                if agent.hookCount > 0 { KeyValue("Hooks", "\(agent.hookCount)") }
                ForEach(agent.extras.keys.sorted(), id: \.self) { k in KeyValue(k, agent.extras[k] ?? "", mono: true) }
            }
            Section("Usage and token estimates") {
                KeyValue("System prompt", "≈\(Format.tokens(agent.tokensEstimate)) tokens per spawn")
                KeyValue("Roster line", "≈\(agent.descriptionTokensEstimate + 8) tokens in every session")
                KeyValue("Spawned", agent.usageCount == 0 ? "never in indexed sessions" : "\(agent.usageCount)× · last \(Format.relative(agent.lastUsed))")
            }
            Section("File") {
                LabeledContent("Path") { PathLink(path: agent.path) }
                KeyValue("Modified", Format.date(agent.modified))
                if agent.security.high > 0 { Text("\(Format.count(agent.security.high, "high-severity security pattern")) in the prompt").foregroundStyle(.critical).font(.caption) }
            }
        }
        .formStyle(.grouped)
        .buttonStyle(CapabilityActionButtonStyle())
    }
}

extension SubAgentRecord {
    /// What the Scope column prints, and therefore what its header sorts by: the plugin that brought the agent,
    /// the project it belongs to, or the name of its scope.
    var scopeLabel: String {
        pluginId ?? (projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? scope.displayName)
    }
}
