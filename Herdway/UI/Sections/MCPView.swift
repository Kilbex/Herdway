import SwiftUI

/// The MCP Servers table's columns, by the id each is customised under.
///
/// Showing all thirteen columns forced Calls, Errors and Output ≈tok off the right edge even on a 1,440 pt window.
/// Eight default columns fit both 1,040 pt and 1,440 pt cleanly with inline MCPTare Schema Tare bars; Source, Scope,
/// Command / URL, Errors and Output ≈tok stay one click away via the column header menu or the Columns picker.
enum MCPColumn: String, ChoosableColumn {
    case server, agent, configuration, source, scope, transport, command, lastCheck, tools, schema, calls, errors, output

    static let defaultsKey = "herdway.mcp.columns"
    var id: String { rawValue }
    var isDefaultVisible: Bool {
        switch self {
        case .server, .agent, .configuration, .transport, .lastCheck, .tools, .schema, .calls: true
        case .source, .scope, .command, .errors, .output: false
        }
    }
    var isRequired: Bool { self == .server }

    var title: String {
        switch self {
        case .server: HerdwayL10n.string("Server")
        case .agent: HerdwayL10n.string("Agent")
        case .configuration: HerdwayL10n.string("Configuration")
        case .source: HerdwayL10n.string("Source")
        case .scope: HerdwayL10n.string("Scope")
        case .transport: HerdwayL10n.string("Transport")
        case .command: HerdwayL10n.string("Command / URL")
        case .lastCheck: HerdwayL10n.string("Last check")
        case .tools: HerdwayL10n.string("Tools")
        case .schema: HerdwayL10n.string("Schema ≈tok")
        case .calls: HerdwayL10n.string("Calls")
        case .errors: HerdwayL10n.string("Errors")
        case .output: HerdwayL10n.string("Output ≈tok")
        }
    }

    static var optional: [MCPColumn] { allCases.filter { !$0.isRequired } }
}

struct MCPColumnsMenu: View {
    @Binding var customization: TableColumnCustomization<MCPServerRecord>

    var body: some View {
        Menu {
            ForEach(MCPColumn.optional) { column in
                Toggle(column.title, isOn: Binding(
                    get: { column.isVisible(in: customization) },
                    set: { customization[visibility: column.id] = $0 ? .visible : .hidden }))
            }
            Divider()
            Button("Show default columns") { customization = TableColumnCustomization() }
        } label: {
            Label("Columns", systemImage: "tablecells")
                .font(.callout)
        }
        .menuStyle(.button).buttonStyle(.bordered).controlSize(.small)
        .fixedSize()
        .help("Choose the table's columns. Right-click a column header for the same list.")
        .accessibilityLabel("Columns")
    }
}

struct MCPView: View {
    @EnvironmentObject private var model: AppModel
    private var selection: Binding<MCPServerRecord.ID?> {
        Binding(get: { model.capabilityBrowser.selections[.mcp] }, set: { model.capabilityBrowser.selections[.mcp] = $0 })
    }
    // Calls descending, then name, as on Skills. Of everything configured across the agents on this Mac, two
    // server names carry all 303 MCP calls the session index holds; the rest are configuration that has never
    // been used, and the name order gave them the same prominence.
    @State private var sortOrder = MCPView.defaultSortOrder
    @State private var columnCustomization = TableColumnCustomization<MCPServerRecord>()
    @AppStorage(MCPColumn.defaultsKey) private var columnChoices = ""
    @State private var benching = false

    /// The order the table opens in, named so a test can read it.
    static let defaultSortOrder = [KeyPathComparator(\MCPServerRecord.usageCount, order: .reverse)]

    private var rows: [MCPServerRecord] {
        Self.ordered(model.capabilityMCPRows.map(\.server), using: sortOrder)
    }
    private var resolutions: [ResolvedMCP] { model.capabilityMCPRecords }
    private func applicableBench(_ server: MCPServerRecord) -> MCPBenchResult? {
        CapabilityResolver.benchResult(model.benchResults[server.id], for: server, requiresFingerprint: true)
    }

    /// Opens the server the ⌘K palette asked for.
    private func consumeServerRequest() {
        guard let id = model.serverRequest else { return }
        model.revealCapability(.mcpServer(id))
        model.serverRequest = nil
        selection.wrappedValue = id
    }

    /// The name is a second key applied here rather than a second entry in `sortOrder`: `Table` replaces that
    /// array with one comparator on every header click, so a two-key default survives exactly one click.
    static func ordered(_ servers: [MCPServerRecord], using sortOrder: [KeyPathComparator<MCPServerRecord>]) -> [MCPServerRecord] {
        servers.sorted(using: sortOrder + [KeyPathComparator(\MCPServerRecord.name)])
    }

    private func startWeighing() {
        guard !benching, !model.isBenching else { return }
        benching = true
        let context = model.capabilityContext
        Task {
            defer { benching = false }
            await model.benchAll(context: context)
        }
    }

    var body: some View {
        let states: [MCPServerRecord.ID: CapabilityState] = Dictionary(resolutions.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        Group {
            if model.state(.inventory, hasValue: !model.inventory.mcpServers.isEmpty) == .scanning {
                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading server definitions from agent and project settings.", symbol: "server.rack")
            } else if rows.isEmpty {
                CapabilityEmptyView(tab: .mcp)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    checkSummary
                        .pageGutter()
                        .padding(.bottom, 10)
                    Table(rows, selection: selection, sortOrder: $sortOrder, columnCustomization: $columnCustomization) {
                        TableColumn("Server", value: \.name) { (s: MCPServerRecord) in
                            Text(s.name).fontWeight(.medium).lineLimit(1).help(s.name)
                        }
                        .width(min: 104, ideal: 128)
                        .customizationID(MCPColumn.server.id)
                        .disabledCustomizationBehavior(.visibility)

                        TableColumn("Agent") { (s: MCPServerRecord) in AgentBadge(agent: s.agent) }
                            .width(AgentBadge.columnWidth)
                            .customizationID(MCPColumn.agent.id)

                        TableColumn("Configuration") { (s: MCPServerRecord) in
                            if let state = states[s.id] {
                                CapabilityStateCell(state: state)
                            } else {
                                Text("Unknown").font(.caption).help("Rescan to resolve configuration.")
                            }
                        }
                        .width(min: 88, ideal: 108, max: 200)
                        .customizationID(MCPColumn.configuration.id)

                        Group {
                            TableColumn("Source") { (s: MCPServerRecord) in
                                Text(FS.abbreviate(s.sourceFile)).font(.herdwayMono).foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(s.sourceFile)
                            }
                            .width(min: 140, ideal: 210)
                            .customizationID(MCPColumn.source.id)
                            .defaultVisibility(.hidden)

                            TableColumn("Scope") { (s: MCPServerRecord) in
                                Text(s.pluginId ?? (s.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? s.scope.displayName))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .width(min: 60, ideal: 100)
                            .customizationID(MCPColumn.scope.id)
                            .defaultVisibility(.hidden)
                        }

                        Group {
                            TableColumn("Transport") { (s: MCPServerRecord) in
                                Text(s.transport.label).font(.caption).foregroundStyle(.secondary)
                            }
                            .width(58)
                            .customizationID(MCPColumn.transport.id)

                            TableColumn("Command / URL") { (s: MCPServerRecord) in
                                Text(MCPDiagnosticRedactor.command(s)).font(.herdwayMono).lineLimit(1).truncationMode(.middle)
                            }
                            .width(min: 160, ideal: 260)
                            .customizationID(MCPColumn.command.id)
                            .defaultVisibility(.hidden)

                            TableColumn("Last check") { (s: MCPServerRecord) in
                                if let b = applicableBench(s) {
                                    Text(b.ok ? Format.millis(b.initializeMs) : "failed")
                                        .font(.herdwayMono.monospacedDigit())
                                        .foregroundStyle(!b.ok ? Color.critical : b.initializeMs > 10_000 ? Color.critical : b.initializeMs > 3000 ? Color.caution : Color.primary)
                                        .help("MCPTare probe: \(Format.date(b.date)). Host connectivity is not observed.")
                                } else if model.benchResults[s.id] != nil {
                                    Text("Recheck").font(.caption).foregroundStyle(.secondary)
                                        .help("The saved check has a different or unknown configuration. Its history remains in the inspector.")
                                } else {
                                    Text("—").font(.herdwayMono).foregroundStyle(.secondary)
                                }
                            }
                            .width(72).alignment(.numeric)
                            .customizationID(MCPColumn.lastCheck.id)

                            // "—" for a bench that failed, as the Cold start column above says "failed" for it: a run that stopped before
                            // `tools/list` answered leaves both counts at zero, and "0 tools, 0 tok" read as a server with none.
                            TableColumn("Tools") { (s: MCPServerRecord) in
                                Text(applicableBench(s).flatMap { $0.ok ? "\($0.toolCount)" : nil } ?? "—")
                                    .font(.herdwayMono.monospacedDigit())
                            }
                            .width(44).alignment(.numeric)
                            .customizationID(MCPColumn.tools.id)

                            TableColumn("Schema ≈tok") { (s: MCPServerRecord) in
                                if let b = applicableBench(s), b.ok {
                                    let tier = SchemaTareBar.tier(for: b.schemaTokensEstimate)
                                    HStack(spacing: 6) {
                                        SchemaTareBar(tokens: b.schemaTokensEstimate)
                                        Text(Format.tokens(b.schemaTokensEstimate))
                                            .font(.herdwayMono.monospacedDigit())
                                            .foregroundStyle(tier == .heavy ? HerdwayTheme.signal : Color.primary)
                                            .frame(minWidth: 44, alignment: .trailing)
                                    }
                                    .help("\(tier.label): \(Format.bytes(Int64(b.schemaBytes))) ≈ \(Format.tokens(b.schemaTokensEstimate)) tokens")
                                } else {
                                    Text("—").font(.herdwayMono).foregroundStyle(.secondary)
                                }
                            }
                            .width(min: 124, ideal: 132, max: 152).alignment(.numeric)
                            .customizationID(MCPColumn.schema.id)
                        }

                        Group {
                            TableColumn("Calls", value: \.usageCount) { (s: MCPServerRecord) in
                                Text("\(s.usageCount)").font(.herdwayMono.monospacedDigit())
                            }
                            .width(48).alignment(.numeric)
                            .customizationID(MCPColumn.calls.id)

                            TableColumn("Errors", value: \.errorCount) { (s: MCPServerRecord) in
                                Text(s.usageCount > 0 ? "\(s.errorCount)" + (s.errorRate.map { $0 >= 0.05 ? " (\(Format.percent($0)))" : "" } ?? "") : "—")
                                    .font(.herdwayMono.monospacedDigit())
                                    .foregroundStyle((s.errorRate ?? 0) >= 0.2 && s.usageCount >= 5 ? Color.critical : Color.primary)
                            }
                            .width(76).alignment(.numeric)
                            .customizationID(MCPColumn.errors.id)
                            .defaultVisibility(.hidden)

                            TableColumn("Output ≈tok", value: \.outputTokensTotal) { (s: MCPServerRecord) in
                                Text(s.outputTokensTotal > 0 ? Format.tokens(s.outputTokensTotal) : "—")
                                    .font(.herdwayMono.monospacedDigit())
                                    .help(model.sessions.toolCalibration.label)
                            }
                            .width(82).alignment(.numeric)
                            .customizationID(MCPColumn.output.id)
                            .defaultVisibility(.hidden)
                        }
                    }
                    // Nine servers used to stripe empty rows down the whole pane: the table ends at its last row.
                    .tableFitsContent(rows: rows.count, estimatedRowHeight: 26)
                    .tableGutter()
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        // The selected server's inspector is the page's (`InventoryInspector`).
        .onAppear {
            columnCustomization = ColumnChoices<MCPColumn>.decode(columnChoices)
            consumeServerRequest()
        }
        .onChange(of: model.serverRequest) { consumeServerRequest() }
        .onChange(of: columnCustomization) { _, now in
            let choices = ColumnChoices<MCPColumn>.encode(now)
            if choices != columnChoices { columnChoices = choices }
        }
    }

    private var checkSummary: some View {
        let weighed = rows.compactMap { applicableBench($0) }
        let passed = weighed.filter(\.ok)
        let failed = weighed.filter { !$0.ok && !$0.isBenchLimit }.count
        let tokens = passed.map(\.schemaTokensEstimate).filter { $0 > 0 }.sorted()
        let median = tokens.isEmpty ? nil : tokens[tokens.count / 2]

        let stats = HStack(spacing: 8) {
            Text("\(passed.count) passed · \(rows.count - passed.count - failed) unconfirmed")
            if failed > 0 {
                Text("· \(failed) failed").foregroundStyle(.critical)
            }
            if let median {
                Text("· Median schema ≈\(Format.tokens(median)) tokens")
                    .foregroundStyle(SchemaTareBar.tier(for: median) == .heavy ? HerdwayTheme.signal : .secondary)
            }
        }
        .font(.callout.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .help("Recent MCPTare checks for the listed configurations. These checks are independent of the agent’s connection.")

        let isChecking = benching || model.isBenching
        let controls = HStack(spacing: 8) {
            MCPColumnsMenu(customization: $columnCustomization)
            Button(action: startWeighing) {
                Label(isChecking ? "Checking…" : "Check all agents", systemImage: "stethoscope")
            }
            .buttonStyle(.bordered).controlSize(.small)
            .disabled(isChecking)
            .help("Check eligible servers for all agents in this context, including filtered rows. This can contact services and start trusted local servers. Servers requiring approval are skipped.")
            .accessibilityHint("Checks eligible servers across all agents in the selected context, including filtered rows. Can contact services and start trusted local servers.")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                stats
                Spacer(minLength: 12)
                controls
            }
            VStack(alignment: .leading, spacing: 8) {
                controls
                stats
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MCPInspector: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let server: MCPServerRecord
    var resolution: ResolvedMCP? = nil
    /// The server a bench was started for from this pane. A flag said "Running…" on whichever server was selected
    /// while another's bench ran.
    @State private var running: String?
    @State private var checkTask: Task<Void, Never>?
    @State private var reviewPrepareTask: Task<Void, Never>?
    @State private var reviewPrepareToken = UUID()
    @State private var review: MCPCheckApproval?
    @State private var reviewRevision: UInt64 = 0
    @State private var cancelled = false

    private var diagnosis: MCPDiagnosis {
        MCPDiagnosis.inspect(server, resolution: resolution, result: model.benchResults[server.id])
    }
    private var checkKey: String { server.id + "|" + MCPBench.configFingerprint(server) }

    private var nativeInstructions: String {
        let context = (resolution?.workingDirectory).map { " in \(FS.abbreviate($0))" } ?? " with this user configuration"
        return switch server.agent {
        case .claude:
            "Open Claude Code\(context), type /mcp, then select \(server.name) to inspect connection status, approval and authentication."
        case .codex:
            "Open Codex\(context) and type /mcp to inspect its server status. Use Codex's native login flow for \(server.name) if it requests authentication; follow the MCP guide below."
        case .cursor:
            "Open Cursor\(context) and inspect \(server.name) in its MCP settings. Use the login or approval action shown by Cursor; follow the MCP guide below."
        case .opencode:
            "Open OpenCode\(context) and inspect \(server.name) with its native MCP status and authentication flow. The MCP guide below lists the supported commands."
        case .copilot:
            "Open Copilot CLI\(context) and inspect \(server.name) in its native MCP management flow. The MCP guide below describes approval and authentication."
        case .antigravity:
            "Open the selected project in Antigravity and inspect \(server.name) in its MCP settings. App, CLI and IDE credentials can differ; follow the MCP guide below."
        }
    }

    private var nativeGuide: URL {
        let address = switch server.agent {
        case .claude: "https://code.claude.com/docs/en/mcp"
        case .codex: "https://developers.openai.com/codex/mcp/"
        case .cursor: "https://cursor.com/docs/context/mcp"
        case .opencode: "https://opencode.ai/docs/mcp-servers/"
        case .copilot: "https://docs.github.com/en/copilot/how-tos/copilot-cli/customize-copilot/add-mcp-servers"
        case .antigravity: "https://antigravity.google/docs/mcp"
        }
        return URL(string: address)!
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Tool") { AgentBadge(agent: server.agent) }
                KeyValue("Configuration", (resolution?.state ?? server.configurationState).label)
                Text((resolution?.state ?? server.configurationState).reason).font(.caption).foregroundStyle(.secondary)
                LabeledContent("Source") { PathLink(path: server.sourceFile) }
                if let project = resolution?.workingDirectory { KeyValue("Working directory", FS.abbreviate(project), mono: true) }
            } header: { Text(server.name).font(.herdwaySectionTitle) }
            Section {
                Label(diagnosis.title, systemImage: diagnosis.passed ? "checkmark.circle" : "stethoscope")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(diagnosis.passed ? Color.positive : Color.primary)
                KeyValue("Step", diagnosis.stage.label)
                Text(diagnosis.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                diagnosisAction
                HStack {
                    Button(checkTitle) { requestCheck() }
                        .disabled(running != nil || model.isBenching || !(resolution?.state ?? server.configurationState).isAvailable
                                  || ![.stdio, .http, .sse].contains(server.transport)
                                  || (server.requiresCheckApproval && (!diagnosis.permitsCheck || model.isRefreshing)))
                        .accessibilityHint(server.requiresCheckApproval ? "Review what this check will access before allowing it once."
                                            : server.transport == .stdio ? "Starts only this server, then stops Herdway's test process." : "Contacts only this server's configured URL.")
                    if running == checkKey { Button("Cancel") { checkTask?.cancel(); cancelled = true }.keyboardShortcut(.cancelAction) }
                }
                Text(server.transport == .stdio
                     ? "An explicit check launches this command with Herdway's login environment, then stops its test process. It sends handshake and discovery requests only."
                     : "An explicit check contacts this URL with its configured headers. It sends handshake and discovery requests only.")
                    .font(.caption2).foregroundStyle(.secondary)
                if cancelled { Text("Check cancelled. Previous evidence is retained.").font(.caption).foregroundStyle(.secondary) }
                if let evidence = diagnosis.evidence {
                    DisclosureGroup("Diagnostic evidence (masked)") {
                        Text(evidence).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }
                if let b = model.benchResults[server.id] {
                    DisclosureGroup("Technical check details") {
                        KeyValue("Evidence", CapabilityResolver.benchResult(b, for: server, requiresFingerprint: true) == nil
                                 ? "Historical check: inputs changed, were not recorded, or the result is older than 24 hours."
                                 : "MCPTare connection probe for this configuration; host connectivity is not observed.")
                        if b.ok {
                            KeyValue("Initialize", Format.millis(b.initializeMs), mono: true)
                            KeyValue("tools/list", Format.millis(b.toolsListMs), mono: true)
                            KeyValue("Total", Format.millis(b.totalMs), mono: true)
                            KeyValue("Server", MCPDiagnosticRedactor.redact("\(b.serverName ?? "?") \(b.serverVersion ?? "") · protocol \(b.protocolVersion ?? "?")", server: server))
                            KeyValue("Tools / resources / prompts", "\(b.toolCount) / \(b.resourceCount) / \(b.promptCount)", mono: true)
                            LabeledContent("Schema tare") {
                                HStack(spacing: 8) {
                                    SchemaTareBar(tokens: b.schemaTokensEstimate)
                                    Text("\(Format.bytes(Int64(b.schemaBytes))) ≈ \(Format.tokens(b.schemaTokensEstimate)) tok")
                                        .font(.herdwayMono.monospacedDigit())
                                }
                            }
                            if let r = b.resolvedCommand { KeyValue("Executable", r, mono: true) }
                        } else {
                            Text(MCPDiagnosticRedactor.redact(b.error ?? "failed", server: server)).foregroundStyle(.critical).font(.callout).textSelection(.enabled)
                        }
                        if !b.stderrTail.isEmpty {
                            DisclosureGroup("stderr (masked)") { Text(MCPDiagnosticRedactor.redact(b.stderrTail, server: server)).font(.caption2.monospaced()).textSelection(.enabled) }
                        }
                        KeyValue("Measured", Format.date(b.date))
                        if !b.tools.isEmpty {
                            DisclosureGroup("Tools by schema size") {
                                ForEach(b.tools.prefix(60)) { t in
                                    HStack(alignment: .top) {
                                        Text(MCPDiagnosticRedactor.redact(t.name, server: server)).font(.caption.monospaced()).lineLimit(1)
                                        Spacer()
                                        Text("≈\(t.schemaTokensEstimate) tok").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                Button("Diagnostic report…") { openWindow(id: HerdwayWindow.diagnosticReport) }.controlSize(.small)
            } header: {
                Text("Connection check · MCPTare").font(.herdwaySectionTitle)
            }
            Section("Actions") {
                HStack {
                    if ![.unknown, .overridden, .merged].contains((resolution?.state ?? server.configurationState).availability) { toggle }
                    Button("Open config") { model.openInEditor(server.sourceFile) }
                }.controlSize(.small)
                if let remove = server.claudeRemoveCommand {
                    Text("CLI equivalent: \(remove)").font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                CapabilityChangeFeedback(agent: server.agent, subjectID: server.id)
                CapabilityManagementActions(agent: server.agent, sourceFile: (resolution?.state ?? server.configurationState).sourceFile ?? server.sourceFile,
                    sourceKey: (resolution?.state ?? server.configurationState).sourceKey, scope: server.scope, projectPath: resolution?.workingDirectory ?? server.projectPath, operation: .mcp, subject: server.name, enabled: server.enabled)
            }
            Section("Configuration details") {
                KeyValue("Scope", server.pluginId.map { "Plugin \($0)" } ?? (server.isClaudeLocalScope ? "Local (this project, in \(FS.abbreviate(server.sourceFile)))" : server.scope.displayName))
                if let p = server.projectPath { KeyValue("Project", FS.abbreviate(p), mono: true) }
                KeyValue("Transport", server.transport.label)
                if server.command != nil { KeyValue("Command", MCPDiagnosticRedactor.command(server), mono: true) }
                if let r = server.resolvedCommand { KeyValue("Resolves to", r, mono: true) }
                if let u = server.url { KeyValue("URL", MCPDiagnosticRedactor.endpoint(u), mono: true) }
                if !server.envKeys.isEmpty { KeyValue("Env", server.envKeys.joined(separator: ", "), mono: true) }
                if !server.headerKeys.isEmpty { KeyValue("Headers", server.headerKeys.joined(separator: ", "), mono: true) }
                if let st = server.startupTimeoutSec { KeyValue("Startup timeout", "\(st.clampedInt) s") }
                if let tt = server.toolTimeoutSec { KeyValue("Tool timeout", "\(tt.clampedInt) s") }
                if server.exposesNoTools { KeyValue("Allowed tools", "None (enabled_tools is empty)") }
                else if !server.toolAllowList.isEmpty { KeyValue("Allowed tools", server.toolAllowList.joined(separator: ", ")) }
                if !server.toolDenyList.isEmpty { KeyValue("Denied tools", server.toolDenyList.joined(separator: ", ")) }
                if let key = (resolution?.state ?? server.configurationState).sourceKey { KeyValue("Key", key, mono: true) }
                if let sources = resolution?.contributingSources, sources.count > 1 {
                    ForEach(sources, id: \.self) { PathLink(path: $0) }
                }
                KeyValue("Loading", DeferredToolsCopy.loadingRow(server, forecasts: model.forecasts))
            }
            if !server.issues.isEmpty { Section("Issues") { ForEach(server.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.caution) } } }
            Section("Usage in indexed sessions") {
                let hasHistory = model.sessions.coverage[server.agent] != nil && [.claude, .codex, .antigravity].contains(server.agent)
                KeyValue("Calls", server.usageCount > 0 ? String(server.usageCount) : hasHistory ? "No recorded use" : "Usage unavailable")
                KeyValue("Output returned", server.outputCharsTotal > 0 ? "\(server.outputCharsTotal.formatted()) chars in \(Format.count(server.outputResults, "result")) ≈ \(Format.tokens(server.outputTokensTotal)) tokens" : "none")
                KeyValue("Failed calls", server.usageCount > 0 ? "\(server.errorCount) of \(server.usageCount)" + (server.errorRate.map { " (\(Format.percent($0)))" } ?? "") + (server.timeoutCount > 0 ? " · \(Format.count(server.timeoutCount, "timeout"))" : "") : "—")
                KeyValue("Last call", Format.relative(server.lastUsed))
            }
        }
        .formStyle(.grouped)
        .buttonStyle(CapabilityActionButtonStyle())
        .sheet(item: $review) { request in
            MCPCheckReviewSheet(request: request, busy: model.isRefreshing || model.isBenching) {
                guard review?.id == request.id, reviewRevision == model.inventoryRevision,
                      !model.isRefreshing, !model.isBenching else {
                    model.noticeRecordID = nil
                    model.actionNotice = "The check did not start. Review the current configuration and try again."
                    return
                }
                startCheck(approval: request)
            }
        }
        .onDisappear {
            reviewPrepareTask?.cancel()
            reviewPrepareTask = nil
            reviewPrepareToken = UUID()
            review = nil
            checkTask?.cancel()
        }
        .onChange(of: model.inventoryRevision) {
            reviewPrepareTask?.cancel()
            reviewPrepareTask = nil
            reviewPrepareToken = UUID()
            if review != nil {
                review = nil
                model.noticeRecordID = nil
                model.actionNotice = "The inventory changed. Review the server again before checking it."
            }
        }
        .onChange(of: checkKey) {
            reviewPrepareTask?.cancel()
            reviewPrepareTask = nil
            reviewPrepareToken = UUID()
            review = nil
            checkTask?.cancel()
            running = nil
            cancelled = false
        }
    }

    private var checkTitle: String {
        if running == checkKey { return HerdwayL10n.string("Checking…") }
        if server.requiresCheckApproval { return HerdwayL10n.string("Review check…") }
        if !diagnosis.permitsCheck { return HerdwayL10n.string("Recheck prerequisites") }
        return HerdwayL10n.string(model.benchResults[server.id] == nil ? "Check this server" : "Retry this server")
    }

    private func requestCheck() {
        if server.requiresCheckApproval {
            reviewPrepareTask?.cancel()
            let target = server
            let key = checkKey
            let revision = model.inventoryRevision
            let token = UUID()
            reviewPrepareToken = token
            reviewRevision = revision
            reviewPrepareTask = Task {
                let approval = await MCPCheckApproval.prepare(target)
                guard !Task.isCancelled, reviewPrepareToken == token, checkKey == key, model.inventoryRevision == revision else { return }
                reviewPrepareTask = nil
                review = approval
                if review == nil {
                    model.noticeRecordID = nil
                    model.actionNotice = "This server needs a new scan before it can be checked."
                }
            }
        } else {
            startCheck()
        }
    }

    private func startCheck(approval: MCPCheckApproval? = nil) {
        let target = server
        let key = checkKey
        let revision = model.inventoryRevision
        running = key
        cancelled = false
        checkTask = Task {
            if revision == model.inventoryRevision {
                await model.bench(target, approval: approval)
            }
            if running == key { running = nil; checkTask = nil }
        }
    }

    @ViewBuilder private var diagnosisAction: some View {
        switch diagnosis.action {
        case .applicableDefinition(let id):
            Button("Open the applicable definition") { model.open(.mcpServer(id)) }.controlSize(.small)
        case .openConfiguration, .reviewToolPolicy:
            Button("Open exact configuration") { model.openInEditor((resolution?.state ?? server.configurationState).sourceFile ?? server.sourceFile) }.controlSize(.small)
        case .nativeManagement:
            Text(nativeInstructions).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Link("\(server.agent.displayName) MCP guide", destination: nativeGuide)
                .foregroundStyle(HerdwayTheme.accentText)
                .controlSize(.small)
        case .retry, .check:
            EmptyView()
        }
    }

    @ViewBuilder private var toggle: some View {
        switch server.agent {
        case .claude where server.scope == .plugin:
            Text("Bundled with a plugin; enable or disable the plugin in the Plugins section.").font(.caption).foregroundStyle(.secondary)
        case .claude where server.awaitsProjectApproval:
            // `disabledMcpjsonServers` is the wrong switch for this state: the server is not on that list,
            // and removing a name that is not there changed nothing while the button reported success.
            Text("Open this project in Claude Code and use its native MCP approval prompt for this server. Herdway does not change the project's trust policy.")
                .font(.caption).foregroundStyle(.secondary)
        case .claude where server.enabledReason == ClaudeProjectMCPSwitches.disabledReason:
            // Held by `/mcp disable`, in `~/.claude.json`: removing the name from a settings list reaches nothing.
            Text("Disabled for this project with `/mcp disable`, which Claude Code records in the project's entry in ~/.claude.json — a file Herdway reads and never writes. Run `/mcp enable \(server.name)` in that project.")
                .font(.caption).foregroundStyle(.secondary)
        case .claude where server.sourceFile.hasSuffix(".mcp.json"):
            if let project = server.projectPath {
                Button(server.enabled ? "Disable in project" : "Enable") {
                    model.propose(FixAction(label: "\(server.enabled ? "Disable" : "Enable") \(server.name) for Claude", kind: .claudeMCPDisabled(settingsFile: project + "/.claude/settings.local.json", key: "disabledMcpjsonServers", name: server.name, disabled: server.enabled), projectPath: project))
                }
            }
        case .claude:
            // A user- or local-scope server has no settings key that stops it: `/mcp disable` does, one project at
            // a time, in `~/.claude.json`. The `disabledMcpServers` this button used to write into a settings file
            // is a key Claude Code never reads (`ClaudeProjectMCPSwitches`).
            Text("Claude Code disables this server one project at a time with `/mcp disable \(server.name)`, and records it in that project's entry in ~/.claude.json — a file Herdway reads and never writes.")
                .font(.caption).foregroundStyle(.secondary)
        case .codex where server.scope == .user:
            if let project = resolution?.workingDirectory,
               let controlling = model.inventory.mcp(context: .project(project)).first(where: {
                   $0.server.agent == .codex && $0.server.name == server.name && $0.server.projectPath != nil
                       && $0.server.declaredFields?.contains("enabled") == true && $0.state.availability != .needsApproval
               }) {
                Text("This project's enabled key controls the result. A user-level switch would not change it.").font(.caption).foregroundStyle(.secondary)
                Button("Open controlling definition") { model.open(.mcpServer(controlling.id)) }.controlSize(.small)
            } else {
                Button(server.enabled ? "Disable (user configuration)" : "Enable (user configuration)") {
                    model.propose(FixAction(label: "\(server.enabled ? "Disable" : "Enable") \(server.name) for Codex", kind: .codexMCPEnabled(name: server.name, enabled: !server.enabled)))
                }
            }
        case .antigravity where server.pluginId == nil && server.sourceFile == AgentKind.antigravity.homeDirectory.appending(path: "mcp_config.json").path:
            Button(server.enabled ? "Disable server" : "Enable server") {
                model.propose(FixAction(label: "Switch \(server.name)", kind: .antigravitySwitch(file: server.sourceFile, component: .mcp, name: server.name, enabled: !server.enabled)))
            }
        default:
            Text("Toggle by editing the config file").font(.caption2).foregroundStyle(.secondary)
        }
    }
}
