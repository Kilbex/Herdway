import SwiftUI

enum HookTableColumn: String, ChoosableColumn {
    case event, agent, status, matcher, command, scope, type, runtime, source
    var id: String { rawValue }
    var isDefaultVisible: Bool { ![.type, .runtime, .source].contains(self) }
    var isRequired: Bool { self == .event }
}

struct HooksView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("herdway.inventory.hooks.columns") private var columnChoices = ""
    @State private var columns = TableColumnCustomization<HookRecord>()
    private var selection: Binding<HookRecord.ID?> { Binding(get: { model.capabilityBrowser.selections[.hooks] }, set: { model.capabilityBrowser.selections[.hooks] = $0 }) }
    private var rows: [HookRecord] { model.capabilityHookRows }
    /// What the selected hook runs, so the selection follows that hook across a rescan. `HookRecord.id` ends in the
    /// hook's place in its group — it has to, so two identical hooks are two rows — and deleting a hook above the
    /// selected one moved the selection, and the inspector, onto its neighbour.
    private var selectedContent: String? { model.capabilityBrowser.hookSelectedContent }
    /// How tall the latency pane was last dragged to in this window; 0 until it has been, which is half the page.
    @SceneStorage("herdway.hooks.latencyHeight") private var latencyHeight: Double = 0

    /// A hook as what it runs and where it is configured, without its place in the group.
    nonisolated static func contentKey(_ h: HookRecord) -> String {
        "\(h.agent.rawValue)|\(h.sourceFile)|\(h.event)|\(h.matcher)|\(h.command)"
    }

    /// The id to select after a rescan: the same record if it still runs what was selected, otherwise the first that
    /// does, otherwise none.
    nonisolated static func reselect(_ id: HookRecord.ID?, content: String?, in hooks: [HookRecord]) -> HookRecord.ID? {
        guard let content else { return id }
        if let id, let same = hooks.first(where: { $0.id == id }), contentKey(same) == content { return id }
        return hooks.first { contentKey($0) == content }?.id
    }

    var body: some View {
        // The hooks over their measured latency. `StackedPanes`, not `VSplitView`, for the reason Sessions left it (T85):
        // SwiftUI's bridge to `NSSplitView` counts the window's toolbar into the split's layout, and between Sessions'
        // panes that was a toolbar-high band of bare canvas. Under this page's controls it drew none on macOS 27.0.1, but
        // whether it does depends on where the split sits; this is the same division drawn by SwiftUI, with nothing in it
        // that knows about the toolbar, and it keeps where it was dragged to for the window.
        StackedPanes(bottomHeight: Binding(get: { latencyHeight > 0 ? latencyHeight : nil }, set: { latencyHeight = $0 ?? 0 }),
                     topMinimum: 200, bottomMinimum: 140, bottomShare: 0.5,
                     dividerLabel: "Divider between the hooks and their measured latency", bottomName: "the latency",
                     showsBottom: true) {
            VStack(spacing: 0) {
                if rows.isEmpty {
                    // The metrics pane below already waits on its phase; this one asserted an empty setup
                    // for the seconds before the inventory landed, so one half of the screen said "scanning"
                    // while the other said "none".
                    let scanning = model.state(.inventory, hasValue: !model.inventory.hooks.isEmpty) == .scanning
                    if scanning {
                        EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading local hook configuration.", symbol: "link")
                    } else {
                        CapabilityEmptyView(tab: .hooks)
                    }
                } else {
                    // These rows carry an agent badge and measure 25 pt; at 24 the last of eight hooks was cut in
                    // half above an empty pane, which the fit now reads off the table itself.
                    hooksTable.tableFitsContent(rows: rows.count, estimatedRowHeight: 28).tableGutter()
                }
            }
            // The pane still takes its share of the window; only the table inside it stops at its last row.
            .frame(maxHeight: .infinity, alignment: .top)
        } bottom: {
            metrics.frame(maxHeight: .infinity, alignment: .top)
        }
        .rememberColumns($columns, for: HookTableColumn.self, in: $columnChoices)
        .onAppear {
            selection.wrappedValue = Self.reselect(selection.wrappedValue, content: selectedContent, in: model.inventory.hooks)
        }
        .onChange(of: selection.wrappedValue) { _, id in
            model.capabilityBrowser.hookSelectedContent = id.flatMap { id in model.inventory.hooks.first { $0.id == id } }.map(Self.contentKey)
        }
        .onChange(of: model.inventory.hooks) { _, hooks in
            let next = Self.reselect(selection.wrappedValue, content: selectedContent, in: hooks)
            if next != selection.wrappedValue { selection.wrappedValue = next }
        }
        // The selected hook's inspector is the page's (`InventoryInspector`).
    }

    private var hooksTable: some View {
        Table(rows, selection: selection, columnCustomization: $columns) {
            TableColumn("Event") { h in Text(h.event).font(.callout.weight(.medium)).lineLimit(1).help(h.event) }
                .width(min: 90, ideal: 124)
                .customizationID(HookTableColumn.event.id)
                .disabledCustomizationBehavior(.visibility)
            TableColumn("Agent") { h in AgentBadge(agent: h.agent) }.width(AgentBadge.columnWidth)
                .customizationID(HookTableColumn.agent.id)
            TableColumn("Status") { h in
                CapabilityStateCell(state: model.inventory.hookState(h, context: model.capabilityContext))
            }.width(min: 90, ideal: 105)
                .customizationID(HookTableColumn.status.id)
            TableColumn("Matcher") { h in Text(h.matcher.isEmpty ? "*" : h.matcher).font(.herdwayMono).lineLimit(1) }
                .width(min: 65, ideal: 83)
                .customizationID(HookTableColumn.matcher.id)
            TableColumn("Command") { h in Text(h.command).font(.herdwayMono).lineLimit(1).truncationMode(.middle) }
                .width(min: 116, ideal: 178)
                .customizationID(HookTableColumn.command.id)
            TableColumn("Scope") { h in
                Text(h.pluginId ?? (h.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? h.scope.displayName))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }.width(min: 62, ideal: 82)
                .customizationID(HookTableColumn.scope.id)
            TableColumn("Type") { h in Text(h.type.rawValue).font(.caption).foregroundStyle(.secondary) }.width(60)
                .customizationID(HookTableColumn.type.id)
                .defaultVisibility(HookTableColumn.type.isDefaultVisible ? .visible : .hidden)
            TableColumn("Runtime") { h in Text(h.interpreter ?? "binary").font(.caption) }.width(70)
                .customizationID(HookTableColumn.runtime.id)
                .defaultVisibility(HookTableColumn.runtime.isDefaultVisible ? .visible : .hidden)
            TableColumn("Source") { h in
                Text(FS.abbreviate(h.sourceFile)).font(.herdwayMono).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(h.sourceFile)
            }.width(min: 130, ideal: 220)
                .customizationID(HookTableColumn.source.id)
                .defaultVisibility(HookTableColumn.source.isDefaultVisible ? .visible : .hidden)

        }
    }

    private var metrics: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeading(title: "Hook timing",
                           subtitle: "Last Claude Code session in each project",
                           symbol: "timer", tint: HerdwayTheme.accentText)
                .pageGutter()
            let selectedProject = model.capabilityContext.projectPath.map(ProjectAssembler.normalize)
            let m = model.hookMetrics.filter { metric in
                (model.capabilityBrowser.agent == nil || model.capabilityBrowser.agent == .claude) &&
                (model.capabilityContext == .all || (selectedProject != nil && selectedProject == ProjectAssembler.normalize(metric.project)))
            }
            // `hookMetrics` is read in the quota phase, alongside everything else that comes out of
            // ~/.claude.json, so that is the phase this waits on.
            // Measurements the context or tool filter hides are not missing ones: "User configuration" has no project,
            // and only Claude Code records them.
            if m.isEmpty { Text(model.state(.settings, hasValue: false) == .scanning ? ScanCopy.scanning(.settings)
                                : model.hookMetrics.isEmpty ? "No measurements yet. Claude Code writes lastSessionMetrics to ~/.claude.json after each session."
                                : "None for this selection. Claude Code records them per project: \(Format.count(model.hookMetrics.count, "project")) under All detected projects.").font(.caption).foregroundStyle(.secondary).pageGutter() }
            else {
                Table(m) {
                    TableColumn("Project") { r in Text(FS.abbreviate(r.project)).font(.herdwayMono).lineLimit(1).truncationMode(.middle) }.width(min: 180, ideal: 280)
                    TableColumn("Hook runs") { r in stat(r.allHooks) { "\($0.count)" } }.width(75).alignment(.numeric)
                    TableColumn("p50") { r in stat(r.allHooks) { Format.millis($0.p50) } }.width(70).alignment(.numeric)
                    TableColumn("p95") { r in stat(r.allHooks, warn: { $0.p95 > 100 }) { Format.millis($0.p95) } }.width(70).alignment(.numeric)
                    TableColumn("max") { r in stat(r.allHooks, alert: { $0.max > 2000 }) { Format.millis($0.max) } }.width(70).alignment(.numeric)
                    TableColumn("Session time") { r in stat(r.allHooks, warn: { $0.totalMs > 5_000 }) { Format.millis($0.totalMs) } }.width(110).alignment(.numeric)
                    TableColumn("Pre-tool checks") { r in stat(r.preTool) { "\($0.count) · \(Format.millis($0.totalMs))" } }.width(140)
                }
                .tableFitsContent(rows: m.count)
                .tableGutter()
            }
            if !m.isEmpty {
                Text("Session time estimates total hook duration. Pre-tool checks include calls with no matching hook.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .help("Hook runs counts executed hooks. Session time multiplies the run count by average duration. Claude Code records pre-tool checks separately for every tool call.")
                    .pageGutter()
            }
        }
        .padding(.vertical, 12)
    }

    private func stat(_ f: HookFamilyStats?, warn: ((HookFamilyStats) -> Bool)? = nil, alert: ((HookFamilyStats) -> Bool)? = nil, _ text: (HookFamilyStats) -> String) -> some View {
        Group {
            if let f {
                Text(text(f)).font(.herdwayMono.monospacedDigit())
                    .foregroundStyle(alert?(f) == true ? Color.critical : warn?(f) == true ? Color.caution : Color.primary)
            } else {
                Text("—").font(.herdwayMono).foregroundStyle(.secondary)
            }
        }
    }
}

struct HookInspector: View {
    @EnvironmentObject private var model: AppModel
    let hook: HookRecord
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Agent") { AgentBadge(agent: hook.agent) }
                    KeyValue("Working directory", model.capabilityContext.label)
                    KeyValue("State", model.inventory.hookState(hook, context: model.capabilityContext).label)
                    ForEach(hook.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.critical) }
                    if hook.security.high > 0 { Text("\(Format.count(hook.security.high, "high-severity security pattern")) in the script").font(.caption).foregroundStyle(.critical) }
                    if hook.agent == .antigravity, hook.pluginId == nil, let name = hook.groupName {
                        Button(hook.enabled ? "Disable hook group" : "Enable hook group") {
                            model.propose(FixAction(label: "Switch \(name)", kind: .antigravitySwitch(file: hook.sourceFile, component: .hook, name: name, enabled: !hook.enabled), projectPath: hook.projectPath))
                        }
                        CapabilityChangeFeedback(agent: .antigravity, subjectID: hook.id)
                    }
                    CapabilityManagementActions(agent: hook.agent, sourceFile: hook.sourceFile, sourceKey: hook.event, scope: hook.scope, projectPath: hook.projectPath, operation: .hook, subject: hook.groupName)
                    KeyValue("Matcher", hook.matcher.isEmpty ? "* (every \(hook.event))" : hook.matcher, mono: true)
                    KeyValue("Type", hook.type.rawValue)
                    KeyValue("Command", hook.command, mono: true)
                    if let s = hook.scriptPath { LabeledContent("Script") { PathLink(path: s) } }
                    KeyValue("Runtime", hook.interpreter ?? "binary")
                    KeyValue("Start-up estimate", Format.millis(hook.estimatedStartupMs) + (hook.firesOnEveryTool ? " on every tool call" : ""))
                    if let t = hook.timeoutSeconds { KeyValue("Timeout", "\(t.clampedInt) s") }
                    KeyValue("Async", hook.isAsync ? "yes" : "no")
                    LabeledContent("Defined in") { PathLink(path: hook.sourceFile) }
                } header: { Text(hook.event).font(.herdwaySectionTitle) }
            }
            .formStyle(.grouped)
            .buttonStyle(CapabilityActionButtonStyle())
            .frame(maxHeight: 360)
            Divider()
            FilePreview(path: hook.scriptPath, revision: "\(model.lastRefresh?.timeIntervalSince1970 ?? 0)",
                        format: .script, emptyMessage: hook.scriptPath == nil ? Self.placeholder(scriptPath: nil) : "This script is empty.")
        }
    }

    /// What the pane under the form says when it has no script text. An inline command, a `prompt` hook and an
    /// `http` hook have no script file at all, and "(script not readable)" reported a read failure for them.
    nonisolated static func placeholder(scriptPath: String?) -> String {
        scriptPath == nil ? "(no script file — this hook runs what Command shows above)" : "(script not readable)"
    }
}
