import AppKit
import SwiftUI
import Testing
@testable import Herdway

// The Inventory page after the macOS 27 pass (docs/MACOS27_DELIVERY.md): one inspector for the page, at its top rather
// than under its tabs and filters; Hooks divided without `NSSplitView`; the Rules & Commands tables fitting the narrowest
// window; and a clicked table taking the keyboard.

enum InventoryFixture {
    static func skill(_ name: String) -> SkillRecord {
        SkillRecord(agent: .claude, scope: .user, visibleTo: [.claude], projectPath: nil, pluginId: nil, name: name,
                    directoryName: name, description: "Does \(name).", whenToUse: nil,
                    path: "/h/.claude/skills/\(name)", skillFilePath: "/h/.claude/skills/\(name)/SKILL.md",
                    directoryBytes: 0, fileCount: 1, skillFileBytes: 0, bodyTokensEstimate: 0,
                    descriptionTokensEstimate: 0, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [],
                    scriptFiles: [], binaryFiles: [], isSymlink: false, symlinkTarget: nil, isGitRepo: false,
                    gitRemote: nil, hasHashManifest: false, contentHash: name, modified: nil,
                    usageCount: 0, lastUsed: nil, enabledState: .enabled, issues: [],
                    security: SecuritySummary(), frontmatterError: nil)
    }

    static func server(_ name: String) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio,
                        command: "x", args: [], envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true,
                        enabledReason: nil, sourceFile: "/h/.claude.json", startupTimeoutSec: nil, toolTimeoutSec: nil,
                        toolAllowList: [], toolDenyList: [], resolvedCommand: nil, commandFound: true, usageCount: 0,
                        outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    static func subAgent(_ name: String) -> SubAgentRecord {
        SubAgentRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name,
                       description: "Reviews code.", path: "/h/.claude/agents/\(name).md", tools: [],
                       disallowedTools: [], model: nil, permissionMode: nil, maxTurns: nil, skills: [], memory: nil,
                       effort: nil, color: nil, background: nil, isolation: nil, mcpServerCount: 0, hookCount: 0,
                       mode: nil, disabled: false, bodyBytes: 0, tokensEstimate: 0, descriptionTokensEstimate: 0,
                       modified: nil, usageCount: 0, lastUsed: nil, isValid: true, skipReason: nil, extras: [:],
                       security: SecuritySummary())
    }

    static func hook(_ index: Int) -> HookRecord {
        HookRecord(agent: index.isMultiple(of: 2) ? .claude : .opencode, scope: .user, projectPath: nil, pluginId: nil,
                   sourceFile: "/h/.claude/settings.json", index: index, event: "PreToolUse", matcher: "Bash", type: .command,
                   command: "/h/bin/hook-\(index).sh", timeoutSeconds: nil, isAsync: false, scriptPath: nil, scriptExists: nil,
                   scriptExecutable: nil, interpreter: nil, estimatedStartupMs: 0, firesOnEveryTool: false, enabled: true,
                   issues: [], security: SecuritySummary())
    }

    static func plugin(_ name: String) -> PluginRecord {
        PluginRecord(agent: .claude, identifier: "\(name)@acme-plugins", name: name, marketplace: "acme-plugins", version: "1.0.0",
                     path: "/h/.claude/plugins/cache/acme-plugins/\(name)", enabled: true, enabledScope: .user, sizeBytes: 20_000,
                     skillCount: 1, agentCount: 0, commandCount: 1, hookCount: 0, mcpServerCount: 0, description: nil,
                     usageCount: 3, lastUsed: nil, modified: nil, isCached: true, issues: [])
    }

    /// Files the way the persona's are: project instructions read by one agent or by five, a long one, one with a
    /// missing import.
    static func instruction(_ i: Int) -> InstructionFileRecord {
        let project = "/w/app-\(i)"
        return InstructionFileRecord(kind: i.isMultiple(of: 2) ? .claudeMd : .agentsMd,
                                     path: "\(project)/\(i.isMultiple(of: 2) ? "CLAUDE" : "AGENTS").md", projectPath: project,
                                     loadedBy: i.isMultiple(of: 2) ? [.claude] : Set(AgentKind.allCases.prefix(5)),
                                     loadPolicy: .always, lines: 20 + i * 12, bytes: 1_200, tokensEstimate: 300 * (i + 1),
                                     imports: [], missingImports: i == 3 ? ["docs/setup.md"] : [], description: nil, modified: nil,
                                     warnings: i == 0 ? ["262 lines; over the 200 Claude Code reads in full"] : [], unreadable: false)
    }

    static func command(_ i: Int) -> CommandRecord {
        CommandRecord(agent: i.isMultiple(of: 3) ? .codex : .claude, scope: .user, projectPath: nil, pluginId: nil, kind: .claudeCommand,
                      name: "release-step-\(i)", description: "Runs step \(i) of the weekly release train and reports what changed.",
                      argumentHint: nil, path: "/h/.claude/commands/release-step-\(i).md", bytes: 900, tokensEstimate: 220, modified: nil,
                      usageCount: i)
    }

    /// One record of each kind (or `rules` instruction files and commands), every scan phase landed.
    @MainActor static func model(rules: Int = 1) -> AppModel {
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.inventory.skills = [skill("release-train")]
        model.inventory.mcpServers = [server("linear")]
        model.inventory.subagents = [subAgent("code-reviewer")]
        model.inventory.hooks = (0..<8).map(hook)
        model.inventory.plugins = [plugin("commit-helpers")]
        model.inventory.instructionFiles = (0..<rules).map(instruction)
        model.inventory.commands = (0..<rules).map(command)
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = Date()
        return model
    }

    /// Selects the first record of `tab`'s kind, as a click in its table does; returns its id.
    @MainActor @discardableResult
    static func select(_ tab: InventoryTab, in model: AppModel) -> String {
        let id: String
        switch tab {
        case .skills: id = model.inventory.skills[0].id
        case .subagents: id = model.inventory.subagents[0].id
        case .mcp: id = model.inventory.mcpServers[0].id
        case .rules:
            id = model.inventory.instructionFiles[0].id
            model.capabilityBrowser.rulesMode = 0
            model.capabilityBrowser.instructionSelection = id
            return id
        case .hooks: id = model.inventory.hooks[0].id
        case .plugins: id = model.inventory.plugins[0].id
        }
        model.capabilityBrowser.selections[tab] = id
        return id
    }
}

// MARK: - The page's inspector

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct InventoryInspectionTests {
    /// Each tab's inspector shows the record its table selected, and nothing before a row is selected.
    @Test(arguments: InventoryTab.allCases)
    func theInspectorShowsTheSelectedRecord(tab: InventoryTab) {
        let model = InventoryFixture.model()
        #expect(model.inventoryInspection(tab) == nil, "nothing is selected yet")
        let id = InventoryFixture.select(tab, in: model)
        #expect(model.inventoryInspection(tab)?.recordID == id)
        // Another tab's selection is not this one's.
        for other in InventoryTab.allCases where other != tab {
            #expect(model.inventoryInspection(other) == nil, "\(other) has nothing selected")
        }
    }

    /// A record the table no longer lists — a search that hides it, a rescan that took it away — leaves no inspector
    /// open; a server stays inspected under a search that hides its row, as it always did.
    @Test func aRecordTheTableNoLongerListsIsNotInspected() {
        let model = InventoryFixture.model()
        InventoryFixture.select(.skills, in: model)
        model.capabilityBrowser.searches[.skills] = "nothing like it"
        #expect(model.inventoryInspection(.skills) == nil)
        InventoryFixture.select(.hooks, in: model)
        model.inventory.hooks = []
        #expect(model.inventoryInspection(.hooks) == nil)
        let server = InventoryFixture.select(.mcp, in: model)
        model.capabilityBrowser.searches[.mcp] = "nothing like it"
        #expect(model.inventoryInspection(.mcp)?.recordID == server)
    }

    /// Rules & Commands has two lists; the inspector shows the selection of the one on screen, and closing it lets both go.
    @Test func rulesInspectsTheListOnScreenAndClosingLetsBothSelectionsGo() {
        let model = InventoryFixture.model()
        let file = InventoryFixture.select(.rules, in: model)
        let command = model.inventory.commands[0].id
        model.capabilityBrowser.selections[.rules] = command
        #expect(model.inventoryInspection(.rules)?.recordID == file)
        model.capabilityBrowser.rulesMode = 1
        #expect(model.inventoryInspection(.rules)?.recordID == command)
        model.endInventoryInspection(.rules)
        #expect(model.capabilityBrowser.instructionSelection == nil && model.capabilityBrowser.selections[.rules] == nil)
        #expect(model.inventoryInspection(.rules) == nil)
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct InventoryInspectorPlacementTests {
    private static func splitViews(_ view: NSView) -> [NSSplitView] {
        ((view as? NSSplitView).map { [$0] } ?? []) + view.subviews.flatMap(splitViews)
    }

    /// The inspector belongs to the page: its split view spans the page from its top edge — directly under the toolbar,
    /// where macOS draws the toolbar's band — and is the page's only one. Attached to each tab's table it started under
    /// the tabs, filters and status line, and drew a toolbar-high white band across the table's header and first row,
    /// which the page could only hide by hiding the toolbar's own background. Hooks' latency pane is divided by SwiftUI,
    /// so no `VSplitView` adds a second.
    @Test(arguments: InventoryTab.allCases)
    func theInspectorSpansThePageFromItsTop(tab: InventoryTab) async throws {
        let model = InventoryFixture.model()
        InventoryFixture.select(tab, in: model)
        let view = InventoryView(tab: .constant(tab)).environmentObject(model).defaultAppStorage(InMemoryDefaults())
        let (window, host) = RightClick.host(view, size: NSSize(width: 1_128, height: 840))
        defer { window.close() }
        var splits: [NSSplitView] = []
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            splits = Self.splitViews(host)
            if !splits.isEmpty, splits.allSatisfy({ $0.arrangedSubviews.count == 2 }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0..<5 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        #expect(splits.count == 1, "\(tab): \(splits.count) split views")
        let split = try #require(splits.first)
        let frame = split.convert(split.bounds, to: host)
        #expect(abs(frame.minY - host.bounds.minY) < 1 && abs(frame.maxY - host.bounds.maxY) < 1,
                "\(tab): the inspector's split spans \(frame.minY)–\(frame.maxY) of a \(host.bounds.height) pt page")
        let inspector = try #require(split.arrangedSubviews.last)
        #expect(inspector.frame.width >= 320, "\(tab): the inspector is open, \(inspector.frame.width) pt wide")
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct NarrowWindowInspectorTests {
    /// The window around the page as `ContentView` builds it: the sidebar, the page as the detail, the toolbar's items.
    struct Shell: View {
        let tab: InventoryTab
        var body: some View {
            NavigationSplitView {
                SidebarView(selection: .constant(.inventory)).navigationSplitViewColumnWidth(min: 210, ideal: 232, max: 280)
            } detail: {
                InventoryView(tab: .constant(tab)).navigationTitle(tab.title)
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { } label: { Label("Jump to…", systemImage: "command") }
                    Button { } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
            }
            .frame(minWidth: 1_040, minHeight: 680)
        }
    }

    nonisolated static let cases: [(InventoryTab, Int)] = [(.skills, 0), (.subagents, 0), (.mcp, 0), (.rules, 0), (.rules, 1), (.hooks, 0), (.plugins, 0)]

    private static func splitViews(_ view: NSView) -> [NSSplitView] {
        ((view as? NSSplitView).map { [$0] } ?? []) + view.subviews.flatMap(splitViews)
    }

    /// A row selected at the narrowest window opens the inspector inside it. Beside the inspector the page used to ask for
    /// more room than the window had left, and macOS 27.0.1 either grew the window (to 1,200 pt) or went round its layout
    /// until AppKit raised and the app quit — on Rules before the inspector moved to the page, on Skills after. Every tab,
    /// and Rules' commands: the window keeps its size, and the page's controls stay inside its pane.
    @Test(arguments: NarrowWindowInspectorTests.cases)
    func theNarrowestWindowKeepsItsSizeWithTheInspectorOpen(tab: InventoryTab, mode: Int) async throws {
        let model = InventoryFixture.model(rules: 3)
        InventoryFixture.select(tab, in: model)
        if mode == 1 {
            model.capabilityBrowser.rulesMode = 1
            model.capabilityBrowser.selections[.rules] = model.inventory.commands[0].id
        }
        let controller = NSHostingController(rootView: Shell(tab: tab).environmentObject(model).defaultAppStorage(InMemoryDefaults()))
        let window = NSWindow(contentRect: NSRect(x: -8_000, y: -8_000, width: 1_440, height: 900),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.toolbarStyle = .unified
        window.orderFront(nil)
        defer { window.close() }
        func settle() async throws { for _ in 0..<20 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(25)) } }
        try await settle()
        window.setContentSize(NSSize(width: 1_040, height: 680))
        try await settle()
        let size = window.contentRect(forFrameRect: window.frame).size
        #expect(abs(size.width - 1_040) < 1, "\(tab): the window became \(size.width) pt wide")
        // The page's controls end where the inspector begins. (The panes themselves run under the sidebar and the
        // inspector on macOS 26 and later, so the inspector's edge is the one to measure against.)
        let root = try #require(window.contentView?.superview)
        let inspectorSplit = try #require(Self.splitViews(root).first {
            $0.arrangedSubviews.count == 2 && (320...600).contains($0.arrangedSubviews[1].frame.width)
        }, "\(tab): no open inspector")
        let inspector = inspectorSplit.arrangedSubviews[1].convert(inspectorSplit.arrangedSubviews[1].bounds, to: controller.view)
        #expect(inspector.maxX <= 1_041, "\(tab): the inspector ends at \(inspector.maxX)")
        let choose = try #require(AXFrames.frame(of: "Choose working directory…", in: controller.view), "\(tab): no context button")
        #expect(choose.maxX <= inspector.minX + 0.5, "\(tab): the context button ends at \(choose.maxX), the inspector begins at \(inspector.minX)")
        if tab == .rules {
            func segmented(_ view: NSView) -> [NSSegmentedControl] {
                ((view as? NSSegmentedControl).map { [$0] } ?? []) + view.subviews.flatMap(segmented)
            }
            let modes = try #require(segmented(root).first { ($0.label(forSegment: 0) ?? "").hasPrefix("Instruction files") },
                                     "no Instruction files / Commands control")
            let frame = modes.convert(modes.bounds, to: controller.view)
            #expect(frame.maxX <= inspector.minX + 0.5, "the Rules control ends at \(frame.maxX), the inspector begins at \(inspector.minX)")
        }
    }

    /// The page asks for no room of its own beside the inspector: what the window must keep for it is the inspector's,
    /// whatever the tab's controls and table would like.
    @Test(arguments: InventoryTab.allCases)
    func thePageAsksForNoRoomOfItsOwn(tab: InventoryTab) async throws {
        let model = InventoryFixture.model(rules: 3)
        InventoryFixture.select(tab, in: model)
        let controller = NSHostingController(rootView: InventoryView(tab: .constant(tab)).environmentObject(model)
            .defaultAppStorage(InMemoryDefaults()))
        let window = NSWindow(contentRect: NSRect(x: -7_000, y: -7_000, width: 1_200, height: 800), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        defer { window.close() }
        for _ in 0..<10 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        let minimum = controller.sizeThatFits(in: NSSize(width: 10, height: 10))
        // The widest inspector's ideal width is 420 pt; the page adds nothing to it.
        #expect(minimum.width <= 421, "\(tab): the page with its inspector needs \(minimum.width) pt")
    }
}

// MARK: - Hooks

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct HooksPanesTests {
    /// The hooks over their measured latency, divided by a handle SwiftUI draws — a slider to VoiceOver, named for the
    /// two panes — rather than an `NSSplitView`, and halved until someone drags it.
    @Test func theHooksAndTheirLatencyAreDividedWithoutASplitView() async throws {
        let model = InventoryFixture.model()
        let metrics: [String: Any] = ["hook_duration_ms_count": 57, "hook_duration_ms_avg": 610.0, "hook_duration_ms_p50": 378.0,
                                      "hook_duration_ms_p95": 1_480.0, "hook_duration_ms_p99": 2_100.0, "hook_duration_ms_max": 2_350.0,
                                      "pre_tool_hook_duration_ms_count": 27, "pre_tool_hook_duration_ms_avg": 48.0]
        model.hookMetrics = (0..<3).map { ProjectHookMetrics(project: "/h/code/app-\($0)", families: HookFamilies(metrics: metrics)) }
        let (window, host) = RightClick.host(HooksView().environmentObject(model), size: NSSize(width: 1_128, height: 700))
        defer { window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        func splits(_ view: NSView) -> [NSSplitView] { ((view as? NSSplitView).map { [$0] } ?? []) + view.subviews.flatMap(splits) }
        #expect(splits(host).isEmpty)
        let divider = try #require(AXTree.describe("Divider between the hooks and their measured latency", in: host))
        #expect(divider.role == "AXSlider")
        #expect(divider.value == "50 percent for the latency")
        let tables = TableFit.tables(host)
        let hooks = try #require(tables.first { $0.tableColumns.first?.title == "Event" })
        let latency = try #require(tables.first { $0.tableColumns.first?.title == "Project" })
        #expect(hooks.convert(hooks.bounds, to: host).midY < latency.convert(latency.bounds, to: host).midY)
    }
}

// MARK: - Rules & Commands at the narrowest window

@Suite struct RulesColumnTests {
    @Test func inventoryTablesRememberOptionalColumnsWithoutHidingTheirNames() {
        func check<Column: ChoosableColumn>(_ required: Column, _ optional: Column) {
            let text = "\(required.id)=0,\(optional.id)=1"
            let columns: TableColumnCustomization<SkillGroup> = ColumnChoices<Column>.decode(text)
            #expect(required.isRequired && required.isVisible(in: columns))
            #expect(!optional.isDefaultVisible && optional.isVisible(in: columns))
            #expect(ColumnChoices<Column>.encode(columns) == "\(optional.id)=1")
        }
        check(SkillTableColumn.skill, .lastUsed)
        check(SubAgentTableColumn.agent, .promptTok)
        check(HookTableColumn.event, .runtime)
        check(PluginTableColumn.plugin, .version)
    }

    /// State and Source are a choice away; File and Command cannot be hidden.
    @Test func theDefaultColumns() {
        #expect(InstructionColumn.allCases.filter(\.isDefaultVisible) == [.kind, .file, .readBy, .when, .lines, .tokens, .notes])
        #expect(CommandColumn.allCases.filter(\.isDefaultVisible) == [.command, .agent, .scope, .description, .state, .tokens, .used])
        #expect(InstructionColumn.allCases.filter(\.isRequired) == [.file])
        #expect(CommandColumn.allCases.filter(\.isRequired) == [.command])
    }

    /// Only the choice of columns is kept, it comes back as chosen, and nothing stored can hide a required column.
    @Test func theChoiceRoundTripsAndCannotHideARequiredColumn() {
        var chosen = TableColumnCustomization<InstructionFileRecord>()
        chosen[visibility: InstructionColumn.state.id] = .visible
        chosen[visibility: InstructionColumn.notes.id] = .hidden
        let text = ColumnChoices<InstructionColumn>.encode(chosen)
        #expect(text == "state=1,notes=0")
        let back: TableColumnCustomization<InstructionFileRecord> = ColumnChoices<InstructionColumn>.decode(text)
        #expect(InstructionColumn.state.isVisible(in: back) && !InstructionColumn.notes.isVisible(in: back))
        #expect(InstructionColumn.kind.isVisible(in: back), "a column nobody chose keeps its default")
        let tampered: TableColumnCustomization<CommandRecord> = ColumnChoices<CommandColumn>.decode("command=0,source=1,gone=1,state=maybe")
        #expect(CommandColumn.command.isVisible(in: tampered) && CommandColumn.source.isVisible(in: tampered))
        #expect(CommandColumn.state.isVisible(in: tampered), "what is not a choice leaves the default")
    }

    /// The Read by column holds every agent's monogram: at 70 pt a file five agents read drew its last ones over State.
    @MainActor @Test func everyAgentFitsTheReadByColumn() {
        let stack = NSHostingView(rootView: AgentStack(agents: AgentKind.allCases)).fittingSize.width
        #expect(stack <= AgentStack.columnWidth, "six monograms are \(stack) pt in a \(AgentStack.columnWidth) pt column")
        #expect(abs(AgentStack.width(count: AgentKind.allCases.count) - stack) < 1, "the arithmetic is the stack's own width")
    }
}

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct RulesTableFitTests {
    /// The detail column at the narrowest window (1,040 pt less the sidebar), at 1,100 pt, and at the default size.
    nonisolated static let panes = [NSSize(width: 808, height: 640), NSSize(width: 868, height: 660), NSSize(width: 1_128, height: 840)]

    private func layOut(commands: Bool, size: NSSize, legacy: Bool, choices: [String: String] = [:],
                        _ check: (NSTableView, NSScrollView) throws -> Void) async throws {
        let model = InventoryFixture.model(rules: 21)
        model.capabilityBrowser.rulesMode = commands ? 1 : 0
        let store = InMemoryDefaults(choices)
        let (window, host) = RightClick.host(RulesCommandsView().environmentObject(model).defaultAppStorage(store), size: size)
        defer { window.close() }
        let first = commands ? "Command" : "Kind"
        var found: NSTableView?
        for _ in 0..<150 {
            host.layoutSubtreeIfNeeded()
            found = TableFit.tables(host).first { $0.tableColumns.first?.title == first }
            if found?.numberOfRows == 21 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let table = try #require(found, "no \(first) table")
        let scroll = try #require(table.enclosingScrollView)
        if legacy { scroll.scrollerStyle = .legacy }
        for _ in 0..<15 {
            scroll.tile()
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(table, scroll)
    }

    private static func shown(_ table: NSTableView) -> [String] { table.tableColumns.filter { !$0.isHidden }.map(\.title) }

    /// Eight columns needed 906 pt at their narrowest in a 784 pt pane: the table opened wider than its pane with a
    /// scroller under it, at 1,100 pt as well as 1,040. The default columns fit, with either kind of scroller.
    @Test(arguments: RulesTableFitTests.panes, [false, true])
    func theInstructionFilesFitThePane(size: NSSize, legacy: Bool) async throws {
        try await layOut(commands: false, size: size, legacy: legacy) { table, scroll in
            #expect(Self.shown(table) == ["Kind", "File", "Read by", "When", "Lines", "≈Tokens", "Notes"])
            #expect(table.frame.width <= scroll.contentView.frame.width + 0.5,
                    "\(table.frame.width) pt of columns in a \(scroll.contentView.frame.width) pt pane at \(Int(size.width)) pt")
            let readBy = try #require(table.tableColumns.first { $0.title == "Read by" })
            #expect(readBy.width >= AgentStack.width(count: AgentKind.allCases.count))
        }
    }

    @Test(arguments: RulesTableFitTests.panes, [false, true])
    func theCommandsFitThePane(size: NSSize, legacy: Bool) async throws {
        try await layOut(commands: true, size: size, legacy: legacy) { table, scroll in
            #expect(Self.shown(table) == ["Command", "Agent", "Scope", "Description", "State", "≈Tokens", "Used"])
            #expect(table.frame.width <= scroll.contentView.frame.width + 0.5,
                    "\(table.frame.width) pt of columns in a \(scroll.contentView.frame.width) pt pane at \(Int(size.width)) pt")
        }
    }

    /// The Instruction files / Commands control keeps its counts wherever they fit — the narrowest window's pane with no
    /// inspector open — and drops them only in a pane too narrow for them, beside an open inspector.
    @Test(arguments: [(808.0, true), (868.0, true), (380.0, false)])
    func theModeControlKeepsItsCountsWhereTheyFit(width: Double, counted: Bool) async throws {
        let model = InventoryFixture.model(rules: 21)
        let (window, host) = RightClick.host(RulesCommandsView().environmentObject(model).defaultAppStorage(InMemoryDefaults()),
                                             size: NSSize(width: width, height: 500))
        defer { window.close() }
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        func segmented(_ view: NSView) -> [NSSegmentedControl] {
            ((view as? NSSegmentedControl).map { [$0] } ?? []) + view.subviews.flatMap(segmented)
        }
        let modes = try #require(segmented(host).first)
        let labels = (0..<modes.segmentCount).map { modes.label(forSegment: $0) ?? "" }
        #expect(labels == (counted ? ["Instruction files & rules (21)", "Commands (21)"] : ["Instruction files & rules", "Commands"]),
                "\(labels) at \(Int(width)) pt")
    }

    /// A column the person showed comes back with the table.
    @Test func aShownColumnComesBack() async throws {
        try await layOut(commands: false, size: Self.panes[2], legacy: false, choices: [InstructionColumn.defaultsKey: "state=1"]) { table, _ in
            #expect(Self.shown(table).contains("State"))
        }
        try await layOut(commands: true, size: Self.panes[2], legacy: false, choices: [CommandColumn.defaultsKey: "source=1,used=0"]) { table, _ in
            #expect(Self.shown(table).contains("Source") && !Self.shown(table).contains("Used"))
        }
    }
}

// MARK: - A clicked table takes the keyboard (macOS 27)

@MainActor
@Suite(.serialized)
struct TableClickFocusTests {
    struct Row: Identifiable { let id: Int; let name: String }

    /// A search field over a table, as on Sessions and Inventory, and a text field of the table's own in each row.
    struct Page: View {
        @State private var search = ""
        @State private var note = ""
        @State private var selection: Int?
        private let rows = (0..<6).map { Row(id: $0, name: "row \($0)") }
        var body: some View {
            VStack {
                TextField("Search", text: $search).padding()
                Table(rows, selection: $selection) {
                    TableColumn("Name", value: \.name)
                    TableColumn("Note") { _ in TextField("Note", text: $note) }
                }
            }
        }
    }

    private func page() async throws -> (NSWindow, NSView, NSTableView, NSTextField) {
        let host = NSHostingView(rootView: Page())
        let window = NSWindow(contentRect: NSRect(x: -6_000, y: -6_000, width: 520, height: 420), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        for _ in 0..<10 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
        func fields(_ view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
        let table = try #require(TableFit.tables(host).first)
        let search = try #require(fields(host).first { $0.isEditable && $0.enclosingScrollView == nil })
        window.makeFirstResponder(search)
        return (window, host, table, search)
    }

    private func click(_ point: NSPoint, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: modifiers,
                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    }

    private func centre(_ rect: NSRect, of view: NSView) -> NSPoint {
        view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
    }

    /// A click in a row hands the keyboard to the table, which SwiftUI stopped doing on macOS 27: the row was drawn in the
    /// unfocused grey and the arrow keys went on moving the search field's caret.
    @Test func aClickInARowGivesTheTableTheKeyboard() async throws {
        let (window, _, table, search) = try await page()
        defer { window.close() }
        #expect(window.firstResponder === search.currentEditor() || window.firstResponder === search)
        let row = try click(centre(table.frameOfCell(atColumn: 0, row: 2), of: table), in: window)
        #expect(TableClickFocus.table(for: row) === table)
        TableClickFocus.focus(for: row)
        #expect(window.firstResponder === table)
        // Below the last row is still the table.
        let below = try click(centre(NSRect(x: 20, y: table.rect(ofRow: 5).maxY + 30, width: 1, height: 1), of: table), in: window)
        #expect(TableClickFocus.table(for: below) === table)
    }

    /// The header sorts and a control in a cell takes the keyboard itself; a control-click opens a menu; a click outside
    /// any table is AppKit's business. None of them moves the keyboard.
    @Test func otherClicksLeaveTheKeyboardWhereItIs() async throws {
        let (window, _, table, search) = try await page()
        defer { window.close() }
        let header = try #require(table.headerView)
        #expect(TableClickFocus.table(for: try click(centre(header.headerRect(ofColumn: 0), of: header), in: window)) == nil)
        func fields(_ view: NSView) -> [NSTextField] { ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
        let note = try #require(fields(table).first)
        #expect(TableClickFocus.table(for: try click(centre(note.bounds, of: note), in: window)) == nil)
        let row = centre(table.frameOfCell(atColumn: 0, row: 1), of: table)
        #expect(TableClickFocus.table(for: try click(row, in: window, modifiers: .control)) == nil)
        #expect(TableClickFocus.table(for: try click(centre(search.bounds, of: search), in: window)) == nil)
        TableClickFocus.focus(for: try click(row, in: window, modifiers: .control))
        #expect(window.firstResponder !== table)
    }
}
