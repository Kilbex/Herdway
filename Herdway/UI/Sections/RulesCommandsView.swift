import SwiftUI

/// The instruction-file table's columns, by the id each is customised under.
///
/// Eight columns needed 906 pt at their narrowest, in a pane of 784 at the 1,040 pt window and 844 at 1,100, so the table
/// opened wider than its pane with a scroller under it. State is hidden until asked for: for a file it says only whether
/// the file could be read, which the dashes in Lines and ≈Tokens and the reason in Notes already say.
enum InstructionColumn: String, ChoosableColumn {
    case kind, file, readBy, state, when, lines, tokens, notes

    static let defaultsKey = "herdway.rules.instructionColumns"
    var id: String { rawValue }
    var isDefaultVisible: Bool { self != .state }
    var isRequired: Bool { self == .file }

    var title: String {
        switch self {
        case .kind: HerdwayL10n.string("Kind")
        case .file: HerdwayL10n.string("File")
        case .readBy: HerdwayL10n.string("Read by")
        case .state: HerdwayL10n.string("State")
        case .when: HerdwayL10n.string("When")
        case .lines: HerdwayL10n.string("Lines")
        case .tokens: HerdwayL10n.string("≈Tokens")
        case .notes: HerdwayL10n.string("Notes")
        }
    }

    static var optional: [InstructionColumn] { allCases.filter { !$0.isRequired } }
}

/// The command table's columns. Source is hidden until asked for: the inspector names the file, and Scope says where it is.
enum CommandColumn: String, ChoosableColumn {
    case command, agent, scope, description, state, source, tokens, used

    static let defaultsKey = "herdway.rules.commandColumns"
    var id: String { rawValue }
    var isDefaultVisible: Bool { self != .source }
    var isRequired: Bool { self == .command }

    var title: String {
        switch self {
        case .command: HerdwayL10n.string("Command")
        case .agent: HerdwayL10n.string("Agent")
        case .scope: HerdwayL10n.string("Scope")
        case .description: HerdwayL10n.string("Description")
        case .state: HerdwayL10n.string("State")
        case .source: HerdwayL10n.string("Source")
        case .tokens: HerdwayL10n.string("≈Tokens")
        case .used: HerdwayL10n.string("Used")
        }
    }

    static var optional: [CommandColumn] { allCases.filter { !$0.isRequired } }
}

struct RulesColumnsMenu<Row: Identifiable, Column: ChoosableColumn>: View {
    let columns: [Column]
    let title: (Column) -> String
    @Binding var customization: TableColumnCustomization<Row>

    var body: some View {
        Menu {
            ForEach(columns) { column in
                Toggle(title(column), isOn: Binding(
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

struct RulesCommandsView: View {
    @EnvironmentObject private var model: AppModel
    private var mode: Binding<Int> { $model.capabilityBrowser.rulesMode }
    private var instrSelection: Binding<InstructionFileRecord.ID?> { $model.capabilityBrowser.instructionSelection }
    private var cmdSelection: Binding<CommandRecord.ID?> { Binding(get: { model.capabilityBrowser.selections[.rules] }, set: { model.capabilityBrowser.selections[.rules] = $0 }) }
    @State private var instrSort = [KeyPathComparator(\InstructionFileRecord.tokensEstimate, order: .reverse)]
    @State private var cmdSort = [KeyPathComparator(\CommandRecord.name)]
    /// The columns each table shows: the defaults fit the narrowest window, the rest are a right-click on the header
    /// away, and only the choice outlives the window (`ColumnChoices`).
    @State private var instrColumns = TableColumnCustomization<InstructionFileRecord>()
    @State private var cmdColumns = TableColumnCustomization<CommandRecord>()
    @AppStorage(InstructionColumn.defaultsKey) private var instrColumnChoices = ""
    @AppStorage(CommandColumn.defaultsKey) private var cmdColumnChoices = ""

    // With a last key that tells every row apart, as the other tables have: rows tied on the chosen column — every
    // auto-memory MEMORY.md under Kind, unreadable files all at 0 tokens — came in the scan's dictionary order and
    // changed places from one launch to the next.
    private var instrRows: [InstructionFileRecord] {
        model.capabilityInstructionRows
            .sorted(using: instrSort + [KeyPathComparator(\InstructionFileRecord.path)])
    }
    private var cmdRows: [CommandRecord] {
        model.capabilityCommandRows
            .sorted(using: cmdSort + [KeyPathComparator(\CommandRecord.id)])
    }

    var body: some View {
        VStack(spacing: 0) {
            // The header's three numbers wait on the same phase its two panes do. "(0)", "(0)" and "≈0 tokens
            // across always-loaded files" over a body reading "Scanning agent folders…" is the header
            // asserting an empty setup the body has not finished looking for.
            let filesScanned = model.state(.inventory, hasValue: !model.inventory.instructionFiles.isEmpty) != .scanning
            let commandsScanned = model.state(.inventory, hasValue: !model.inventory.commands.isEmpty) != .scanning
            HStack(spacing: 10) {
                // Without the counts where the pane is too narrow for them: beside an open inspector at the narrowest
                // window, the counted control ran off the pane's edge.
                ViewThatFits(in: .horizontal) {
                    modePicker(files: filesScanned ? instrRows.count : nil, commands: commandsScanned ? cmdRows.count : nil)
                    modePicker(files: nil, commands: nil)
                }
                // Offered the row before the token total, which truncates: otherwise the counts went whenever the two
                // shared the row, at widths where both fit.
                .layoutPriority(1)
                Spacer()
                if mode.wrappedValue == 0, filesScanned {
                    let always = instrRows.filter { $0.loadPolicy == .always && !$0.loadedBy.isEmpty }.reduce(0) { $0 + $1.tokensEstimate }
                    // A file that would not open has no size here, and the total is without it: said, not left to a
                    // Notes cell, as the Projects list says it.
                    let unreadable = instrRows.filter(\.unreadable).count
                    let note = unreadable > 0 ? " · " + HerdwayL10n.format("%@ excluded", Format.count(unreadable, "unreadable file")) : ""
                    Text(HerdwayL10n.format("≈%@ tokens always loaded", Format.tokens(always)) + note)
                        .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                        .help(HerdwayL10n.string("Estimated tokens across all always-loaded files") + note)
                }
                if mode.wrappedValue == 0, !instrRows.isEmpty {
                    RulesColumnsMenu(columns: InstructionColumn.optional, title: \.title, customization: $instrColumns)
                } else if mode.wrappedValue == 1, !cmdRows.isEmpty {
                    RulesColumnsMenu(columns: CommandColumn.optional, title: \.title, customization: $cmdColumns)
                }
            }
            .pageGutter().padding(.bottom, 10)
            if mode.wrappedValue == 0 { instructions } else { commands }
        }
        // The selected file's or command's inspector is the page's (`InventoryInspector`).
        .onAppear {
            // Before the tables' first frame: the columns the person chose, not the defaults and then those.
            instrColumns = ColumnChoices<InstructionColumn>.decode(instrColumnChoices)
            cmdColumns = ColumnChoices<CommandColumn>.decode(cmdColumnChoices)
            consumeRequests()
        }
        .onChange(of: model.instructionRequest) { consumeRequests() }
        .onChange(of: model.commandRequest) { consumeRequests() }
        // What the person chose to show, and nothing else of the layout: SwiftUI reports a change on every layout pass,
        // widths and all, and only a different choice of columns is written.
        .onChange(of: instrColumns) { _, now in
            let choices = ColumnChoices<InstructionColumn>.encode(now)
            if choices != instrColumnChoices { instrColumnChoices = choices }
        }
        .onChange(of: cmdColumns) { _, now in
            let choices = ColumnChoices<CommandColumn>.encode(now)
            if choices != cmdColumnChoices { cmdColumnChoices = choices }
        }
    }

    private func modePicker(files: Int?, commands: Int?) -> some View {
        Picker("Instruction files or commands", selection: mode) {
            Text(HerdwayL10n.string("Instruction files & rules") + (files.map { " (\($0))" } ?? "")).tag(0)
            Text(HerdwayL10n.string("Commands") + (commands.map { " (\($0))" } ?? "")).tag(1)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
    }

    /// Opens the file or command a Projects context row asked for: its half of the picker, the search that could
    /// hide its row cleared, and the row selected so its inspector opens.
    private func consumeRequests() {
        if let id = model.instructionRequest {
            model.instructionRequest = nil
            model.revealCapability(.instructionFile(id))
            mode.wrappedValue = 0
            instrSelection.wrappedValue = id
        }
        if let id = model.commandRequest {
            model.commandRequest = nil
            model.revealCapability(.command(id))
            mode.wrappedValue = 1
            cmdSelection.wrappedValue = id
        }
    }

    private var instructions: some View {
        Group {
            if model.state(.inventory, hasValue: !model.inventory.instructionFiles.isEmpty) == .scanning {
                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading agent instructions, rules and memory indexes.", symbol: "text.book.closed")
            } else if instrRows.isEmpty, !cmdRows.isEmpty {
                EmptyHint(title: "No matching instruction files", detail: "There are matching commands in this context.",
                          symbol: "text.book.closed", actionTitle: "View commands") { mode.wrappedValue = 1 }
            } else if instrRows.isEmpty {
                CapabilityEmptyView(tab: .rules)
            } else {
                Table(instrRows, selection: instrSelection, sortOrder: $instrSort, columnCustomization: $instrColumns) {
                    // Each header sorts by what its column prints. Kind sorted by the raw case name and File by the
                    // absolute path, so a click on either put the rows in an order the visible text did not explain:
                    // "Project instructions" filed under c for `claudeMd`, and `atlas-web/CLAUDE.md` under /Users.
                    //
                    // The widths are set for the narrowest window, as the Sessions table's are: `Table` lays its columns
                    // out at their ideal widths and narrows them only when the window is resized afterwards. The ideals
                    // fit the 1,040 pt window's pane, the minimums fit it beside a legacy scroller, and File and Notes
                    // take most of what a wider window adds.
                    TableColumn("Kind", value: \.kindLabel) { r in Text(r.kindLabel).font(.callout).foregroundStyle(.secondary).lineLimit(1).help(r.kindLabel) }
                        .width(min: 80, ideal: 92, max: 160)
                        .customizationID(InstructionColumn.kind.id)
                    TableColumn("File", value: \.fileLabel) { r in Text(r.fileLabel).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle).help(r.path) }
                        .width(min: 136, ideal: 144)
                        .customizationID(InstructionColumn.file.id)
                        .disabledCustomizationBehavior(.visibility)
                    TableColumn("Read by") { r in AgentBadges(agents: Array(r.loadedBy)) }
                        .width(AgentStack.columnWidth)
                        .customizationID(InstructionColumn.readBy.id)
                    TableColumn("State") { r in
                        let state = model.inventory.instructionState(r)
                        CapabilityStateCell(state: state)
                    }
                    .width(min: 100, ideal: 155)
                    .customizationID(InstructionColumn.state.id)
                    .defaultVisibility(.hidden)
                    TableColumn("When") { r in Text(r.loadPolicy.label).font(.caption).foregroundStyle(r.loadPolicy == .always ? Color.primary : Color.secondary).lineLimit(1) }
                        .width(min: 80, ideal: 86, max: 200)
                        .customizationID(InstructionColumn.when.id)
                    TableColumn("Lines", value: \.lines) { r in Text(r.unreadable ? "—" : "\(r.lines)").font(.herdwayMono.monospacedDigit()).foregroundStyle(r.lines > 200 ? Color.caution : Color.primary) }
                        .width(48).alignment(.numeric)
                        .customizationID(InstructionColumn.lines.id)
                    TableColumn("≈Tokens", value: \.tokensEstimate) { r in Text(r.unreadable ? "—" : Format.tokens(r.tokensEstimate)).font(.herdwayMono.monospacedDigit()) }
                        .width(64).alignment(.numeric)
                        .customizationID(InstructionColumn.tokens.id)
                    TableColumn("Notes") { r in Text((r.warnings + r.missingImports.map { "missing @\($0)" }).joined(separator: " · ")).font(.caption).foregroundStyle(.caution).lineLimit(1) }
                        .width(min: 90, ideal: 100)
                        .customizationID(InstructionColumn.notes.id)
                }
                .tableFitsContent(rows: instrRows.count, estimatedRowHeight: 28)
                .tableGutter()
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }

    private var commands: some View {
        Group {
            if model.state(.inventory, hasValue: !model.inventory.commands.isEmpty) == .scanning {
                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading local commands, prompts and workflows.", symbol: "command")
            } else if cmdRows.isEmpty, !instrRows.isEmpty {
                EmptyHint(title: "No matching commands", detail: "There are matching instruction files in this context.",
                          symbol: "command", actionTitle: "View instruction files") { mode.wrappedValue = 0 }
            } else if cmdRows.isEmpty {
                CapabilityEmptyView(tab: .rules)
            } else {
                Table(cmdRows, selection: cmdSelection, sortOrder: $cmdSort, columnCustomization: $cmdColumns) {
                    // Set for the narrowest window, as the instruction files' are; Description takes most of a wider one.
                    TableColumn("Command", value: \.name) { c in Text("/" + c.name).font(.herdwayMono.weight(.medium)).lineLimit(1).help("/" + c.name) }
                        .width(min: 104, ideal: 120, max: 260)
                        .customizationID(CommandColumn.command.id)
                        .disabledCustomizationBehavior(.visibility)
                    TableColumn("Agent") { c in AgentBadge(agent: c.agent) }
                        .width(AgentBadge.columnWidth)
                        .customizationID(CommandColumn.agent.id)
                    TableColumn("Scope") { c in Text(c.pluginId ?? (c.projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? c.scope.displayName)).font(.caption).foregroundStyle(.secondary) }
                        .width(min: 64, ideal: 76, max: 180)
                        .customizationID(CommandColumn.scope.id)
                    TableColumn("Description") { c in Text(c.description).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                        .width(min: 140, ideal: 150)
                        .customizationID(CommandColumn.description.id)
                    TableColumn("State") { c in CapabilityStateCell(state: model.inventory.commandState(c, context: model.capabilityContext)) }
                        .width(min: 90, ideal: 96, max: 220)
                        .customizationID(CommandColumn.state.id)
                    TableColumn("Source") { c in Text(FS.abbreviate(c.path)).font(.herdwayMono).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                        .width(min: 120, ideal: 200)
                        .customizationID(CommandColumn.source.id)
                        .defaultVisibility(.hidden)
                    TableColumn("≈Tokens", value: \.tokensEstimate) { c in Text(Format.tokens(c.tokensEstimate)).font(.herdwayMono.monospacedDigit()) }
                        .width(64).alignment(.numeric)
                        .customizationID(CommandColumn.tokens.id)
                    TableColumn("Used", value: \.usageCount) { c in Text("\(c.usageCount)").font(.herdwayMono.monospacedDigit()) }
                        .width(46).alignment(.numeric)
                        .customizationID(CommandColumn.used.id)
                }
                // A description may take its two lines; the fit reads the rows AppKit laid out.
                .tableFitsContent(rows: cmdRows.count, estimatedRowHeight: 36)
                .tableGutter()
                .frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }
}

struct InstructionInspector: View {
    @EnvironmentObject private var model: AppModel
    let file: InstructionFileRecord
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Path") { PathLink(path: file.path) }
                    LabeledContent("Read by") { AgentBadges(agents: Array(file.loadedBy)) }
                    KeyValue("When", file.loadPolicy.label)
                    KeyValue("Working directory", model.capabilityContext.label)
                    if let agent = model.capabilityBrowser.agent {
                        CapabilityManagementActions(agent: agent, sourceFile: file.path, sourceKey: nil, scope: file.projectPath == nil ? .user : .project, projectPath: file.projectPath)
                    }
                    KeyValue("Size", file.unreadable ? "not read" : "\(Format.count(file.lines, "line")) · \(Format.bytes(Int64(file.bytes))) ≈ \(Format.tokens(file.tokensEstimate)) tokens")
                    if !file.imports.isEmpty { KeyValue("@imports", file.imports.joined(separator: ", "), mono: true) }
                    if !file.missingImports.isEmpty { KeyValue("Missing imports", file.missingImports.joined(separator: ", "), mono: true) }
                    ForEach(file.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.caution) }
                } header: { Text(file.kind.displayName).font(.herdwaySectionTitle) }
            }
            .formStyle(.grouped)
            .buttonStyle(CapabilityActionButtonStyle())
            .frame(maxHeight: 260)
            Divider()
            FilePreview(path: file.path, revision: "\(file.bytes)|\(file.modified?.timeIntervalSince1970 ?? 0)")
        }
    }
}

struct CommandInspector: View {
    @EnvironmentObject private var model: AppModel
    let command: CommandRecord
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    LabeledContent("Agent") { AgentBadge(agent: command.agent) }
                    LabeledContent("Path") { PathLink(path: command.path) }
                    KeyValue("Working directory", model.capabilityContext.label)
                    KeyValue("State", model.inventory.commandState(command, context: model.capabilityContext).label)
                    CapabilityManagementActions(agent: command.agent, sourceFile: command.path, sourceKey: nil, scope: command.scope, projectPath: command.projectPath)
                    if let h = command.argumentHint { KeyValue("Arguments", h, mono: true) }
                    KeyValue("Size", "≈\(Format.tokens(command.tokensEstimate)) tokens when invoked")
                    KeyValue("Used", "\(command.usageCount)×")
                } header: { Text("/" + command.name).font(.herdwaySectionTitle) }
            }
            .formStyle(.grouped)
            .buttonStyle(CapabilityActionButtonStyle())
            .frame(maxHeight: 220)
            Divider()
            FilePreview(path: command.path, revision: "\(command.bytes)|\(command.modified?.timeIntervalSince1970 ?? 0)")
        }
    }
}

extension InstructionFileRecord {
    /// What the Kind column prints, and therefore what its header sorts by.
    var kindLabel: String { kind.displayName }

    /// What the File column prints: project-relative when the file really lives in the project (an auto-memory
    /// index does not: it sits under ~/.claude/projects/<encoded>/memory), otherwise the abbreviated absolute path.
    var fileLabel: String {
        guard let p = projectPath, path.hasPrefix(p + "/") else { return FS.abbreviate(path) }
        return URL(fileURLWithPath: p).lastPathComponent + "/" + String(path.dropFirst(p.count + 1))
    }
}
