import SwiftUI

enum PluginTableColumn: String, ChoosableColumn {
    case plugin, agent, state, installedIn, components, version, size, used, lastUsed, notes
    var id: String { rawValue }
    var isDefaultVisible: Bool { ![.version, .size, .lastUsed, .notes].contains(self) }
    var isRequired: Bool { self == .plugin }
}

struct PluginsView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("herdway.inventory.plugins.columns") private var columnChoices = ""
    @State private var columns = TableColumnCustomization<PluginRecord>()
    private var selection: Binding<PluginRecord.ID?> { Binding(get: { model.capabilityBrowser.selections[.plugins] }, set: { model.capabilityBrowser.selections[.plugins] = $0 }) }
    @State private var sortOrder = [KeyPathComparator(\PluginRecord.identifier)]

    /// Matched on what the row shows as well as its identifier: the bold line is the manifest's name, and a search
    /// for "Code Review Toolkit" found nothing because only `code-review@…` was searched.
    private var rows: [PluginRecord] {
        model.capabilityPluginRows.sorted(using: sortOrder)
    }

    var body: some View {
        Group {
            if model.state(.inventory, hasValue: !model.inventory.plugins.isEmpty) == .scanning {
                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading plugin manifests and agent settings.", symbol: "puzzlepiece.extension")
            } else if rows.isEmpty {
                CapabilityEmptyView(tab: .plugins)
            } else {
                Table(rows, selection: selection, sortOrder: $sortOrder, columnCustomization: $columns) {
                    TableColumn("Plugin", value: \.identifier) { p in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 4) {
                                if !p.issues.isEmpty {
                                    Image(systemName: "exclamationmark.triangle")
                                        .foregroundStyle(.caution)
                                        .help(p.issues.joined(separator: "\n"))
                                }
                                Text(p.name).fontWeight(.medium).lineLimit(1)
                            }
                            Text(p.identifier).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .help(p.identifier)
                    }.width(min: 142, ideal: 172)
                        .customizationID(PluginTableColumn.plugin.id)
                        .disabledCustomizationBehavior(.visibility)
                    TableColumn("Agent") { p in AgentBadge(agent: p.agent) }.width(AgentBadge.columnWidth)
                        .customizationID(PluginTableColumn.agent.id)
                    TableColumn("State") { p in
                        let state = model.inventory.pluginState(p, context: model.capabilityContext)
                        CapabilityStateCell(state: state)
                    }.width(min: 84, ideal: 96)
                        .customizationID(PluginTableColumn.state.id)
                    TableColumn("Installed in") { p in Text(p.installLocation ?? p.scope.displayName).font(.caption).foregroundStyle(.secondary).lineLimit(1) }.width(min: 81, ideal: 99)
                        .customizationID(PluginTableColumn.installedIn.id)
                    TableColumn("Components") { p in
                        Text([p.skillCount > 0 ? Format.count(p.skillCount, "skill") : nil, p.agentCount > 0 ? Format.count(p.agentCount, "agent") : nil, p.commandCount > 0 ? Format.count(p.commandCount, "command") : nil, p.hookCount > 0 ? Format.count(p.hookCount, "hook") : nil, p.mcpServerCount > 0 ? "\(p.mcpServerCount) MCP" : nil].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.width(min: 106, ideal: 141)
                        .customizationID(PluginTableColumn.components.id)
                    TableColumn("Version") { p in Text(p.version ?? "—").font(.herdwayMono).lineLimit(1) }.width(90)
                        .customizationID(PluginTableColumn.version.id)
                        .defaultVisibility(PluginTableColumn.version.isDefaultVisible ? .visible : .hidden)
                    TableColumn("Size", value: \.sizeBytes) { p in Text(Format.bytes(p.sizeBytes)).font(.herdwayMono.monospacedDigit()) }.width(80).alignment(.numeric)
                        .customizationID(PluginTableColumn.size.id)
                        .defaultVisibility(PluginTableColumn.size.isDefaultVisible ? .visible : .hidden)
                    TableColumn("Used", value: \.usageCount) { p in Text(p.usageCount > 0 || p.agent == .claude ? String(p.usageCount) : "—").font(.herdwayMono.monospacedDigit()) }.width(60).alignment(.numeric)
                        .customizationID(PluginTableColumn.used.id)
                    TableColumn("Last used") { p in Text(Format.relative(p.lastUsed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }.width(80)
                        .customizationID(PluginTableColumn.lastUsed.id)
                        .defaultVisibility(PluginTableColumn.lastUsed.isDefaultVisible ? .visible : .hidden)
                    TableColumn("Notes") { p in Text(p.issues.joined(separator: " · ")).font(.caption).foregroundStyle(.caution).lineLimit(1) }.width(min: 120, ideal: 240)
                        .customizationID(PluginTableColumn.notes.id)
                        .defaultVisibility(PluginTableColumn.notes.isDefaultVisible ? .visible : .hidden)
                }
                // Two lines a row, the name over its identifier, which AppKit lays out at 37 pt. Sized for 26, the
                // table showed three of four plugins and nothing said there was a fourth.
                .tableFitsContent(rows: rows.count, estimatedRowHeight: 38)
                .tableGutter()
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
        .rememberColumns($columns, for: PluginTableColumn.self, in: $columnChoices)
        // The selected plugin's inspector is the page's (`InventoryInspector`).
    }
}

struct PluginInspector: View {
    @EnvironmentObject private var model: AppModel
    let plugin: PluginRecord
    private var state: CapabilityState { model.inventory.pluginState(plugin, context: model.capabilityContext) }
    var body: some View {
        Form {
            Section {
                if let d = plugin.description { Text(d).font(.callout) }
                LabeledContent("Agent") { AgentBadge(agent: plugin.agent) }
                KeyValue("Marketplace", plugin.marketplace ?? "—")
                KeyValue("Version", plugin.version ?? "—")
                KeyValue("State", state.label)
                KeyValue("Decided by", state.reason)
                if let source = state.sourceFile { LabeledContent("Policy source") { PathLink(path: source) } }
            } header: { Text(plugin.name).font(.herdwaySectionTitle) }
            if !plugin.issues.isEmpty { Section("Notes") { ForEach(plugin.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.caution) } } }
            Section("Actions") {
                Text("Changing this plugin affects all its included components.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    switch plugin.agent {
                    case _ where state.availability == .unknown:
                        Text(state.reason).font(.caption).foregroundStyle(.secondary)
                    case .antigravity where plugin.installLocation != "Antigravity IDE":
                        if let path = plugin.path {
                            Button(plugin.enabled ? "Disable" : "Enable") {
                                model.propose(FixAction(label: "Switch \(plugin.name)", kind: .antigravitySwitch(
                                    file: AgentKind.antigravity.homeDirectory.appending(path: "config.json").path,
                                    component: .plugin, name: URL(fileURLWithPath: path).lastPathComponent, enabled: !plugin.enabled)))
                            }
                        }
                    case .claude where state.policyScope == .project:
                        // Claude Code lets a project override the user's own settings, so editing
                        // ~/.claude/settings.json does not override a project-level setting. Direct
                        // the user to the project's own local settings file.
                        Text(Self.claudeProjectPolicyNote(isAvailable: state.isAvailable))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    case .claude:
                        Button(state.isAvailable ? "Disable" : "Enable") { model.propose(FixAction(label: "\(state.isAvailable ? "Disable" : "Enable") plugin \(plugin.identifier)", kind: .claudePluginEnabled(identifier: plugin.identifier, enabled: !state.isAvailable))) }
                    case .codex where state.policyScope == .project:
                        Text("The selected project's configuration controls this plugin. Open its policy source; Herdway's switch changes Codex user configuration.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    case .codex:
                        if let fix = Self.codexSwitch(for: plugin) {
                            Button(plugin.enabled ? "Disable" : "Enable") { model.propose(fix) }
                        } else if plugin.scope == .project {
                            Text("Switched in \(plugin.projectPath.map { FS.abbreviate($0) + "/" } ?? "").codex/config.toml, under [plugins]. Herdway's switch writes only ~/.codex/config.toml.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("No switch in ~/.codex/config.toml reaches this plugin, so Herdway offers none. Install, remove or switch it in Codex's own plugin settings.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    default: EmptyView()
                    }
                    if let p = plugin.path { Button("Reveal") { model.reveal(p) } }
                }.controlSize(.small)
                CapabilityManagementActions(agent: plugin.agent, sourceFile: state.sourceFile,
                    sourceKey: state.sourceKey, scope: state.policyScope ?? plugin.scope, projectPath: plugin.projectPath, operation: .plugin, subject: plugin.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? plugin.name, assetPath: plugin.path, enabled: plugin.enabled)
                CapabilityChangeFeedback(agent: plugin.agent, subjectID: plugin.id)
            }
            Section("Installation") {
                KeyValue("Cached", plugin.isCached ? "yes" : "no")
                KeyValue("Installed in", (plugin.installLocation ?? plugin.scope.displayName) + (plugin.projectPath.map { " · \(FS.abbreviate($0))" } ?? ""))
                KeyValue("Manifest", plugin.manifestFormat ?? "none found")
                if let p = plugin.path { LabeledContent("Path") { PathLink(path: p) } }
                KeyValue("Size", Format.bytes(plugin.sizeBytes))
                KeyValue("Usage", plugin.usageCount == 0 ? (plugin.agent == .claude ? "No recorded use" : "Usage unavailable") : "\(plugin.usageCount)× · last \(Format.relative(plugin.lastUsed))")
            }
            Section("Components") {
                KeyValue("Skills", "\(plugin.skillCount)"); KeyValue("Sub-agents", "\(plugin.agentCount)"); KeyValue("Commands", "\(plugin.commandCount)"); KeyValue("Hooks", "\(plugin.hookCount)"); KeyValue("MCP servers", "\(plugin.mcpServerCount)")
                if let sidecars = plugin.sidecars, !sidecars.isEmpty { KeyValue("Sidecars", sidecars.joined(separator: ", ")) }
                let skills = model.inventory.skills(context: model.capabilityContext, agent: plugin.agent).filter { $0.sources.contains { $0.agent == plugin.agent && $0.pluginId == plugin.identifier && $0.projectPath == plugin.projectPath } }
                ForEach(skills) { skill in Button("Inspect skill \(skill.name)") { model.open(.skill(skill.id)) }.buttonStyle(.inlineLink) }
                let servers = model.inventory.mcpServers.filter { $0.agent == plugin.agent && $0.pluginId == plugin.identifier && $0.projectPath == plugin.projectPath }
                ForEach(servers) { server in Button("Inspect MCP server \(server.name)") { model.open(.mcpServer(server.id)) }.buttonStyle(.inlineLink) }
                ForEach(model.inventory.subagents.filter { $0.agent == plugin.agent && $0.pluginId == plugin.identifier && $0.projectPath == plugin.projectPath }) { agent in
                    Button("Inspect sub-agent \(agent.name)") { model.open(.subagent(agent.id)) }.buttonStyle(.inlineLink)
                }
                ForEach(model.inventory.commands.filter { $0.agent == plugin.agent && $0.pluginId == plugin.identifier && $0.projectPath == plugin.projectPath }) { command in
                    Button("Inspect command \(command.name)") { model.open(.command(command.id)) }.buttonStyle(.inlineLink)
                }
                if plugin.hookCount > 0 {
                    Button("Inspect included hooks") {
                        model.openCapabilities(.hooks, agent: plugin.agent)
                        model.capabilityBrowser.searches[.hooks] = plugin.identifier
                    }
                    .buttonStyle(.inlineLink)
                }
            }
        }
        .formStyle(.grouped)
        .buttonStyle(CapabilityActionButtonStyle())
    }

    /// The Codex switch this inspector offers, or nil where it has none that would reach the plugin.
    ///
    /// `.codexSetKey` writes `~/.codex/config.toml`. A plugin installed in a project takes its state from that
    /// project's own `.codex/config.toml` — the only file `InventoryScanner.scanUnpackedPluginDirectories` reads
    /// it from — so the button wrote `[plugins."<name>@project"]`, an id Herdway made up, into the user's config,
    /// backed the file up, reported success, and the plugin stayed enabled on the next scan.
    ///
    /// The same failure awaits a plugin whose state the file does not decide at all (`configSwitches`): an
    /// account-installed plugin, whose entry Codex ignores in favour of the account, and an `openai-curated` one
    /// while Codex drops those entries for the account's catalog.
    nonisolated static func claudeProjectPolicyNote(isAvailable: Bool) -> String {
        isAvailable
            ? "A project's .claude/settings.json turns this plugin on, and Claude Code lets a project override your own settings, so switching it off in ~/.claude/settings.json would change nothing there. Set it to false in that project's .claude/settings.local.json."
            : "A project's .claude/settings.json turns this plugin off, and Claude Code lets a project override your own settings, so switching it on in ~/.claude/settings.json would change nothing there. Set it to true in that project's .claude/settings.local.json."
    }

    nonisolated static func codexSwitch(for plugin: PluginRecord) -> FixAction? {
        guard plugin.agent == .codex, plugin.scope != .project, plugin.configSwitches else { return nil }
        return FixAction(label: "\(plugin.enabled ? "Disable" : "Enable") plugin \(plugin.identifier)",
                         kind: .codexSetKey(table: "plugins.\(TOMLEditor.quote(plugin.identifier))", key: "enabled",
                                            literal: plugin.enabled ? "false" : "true"))
    }
}
