import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @SceneStorage("herdway.sidebar.selection") private var storedSelection: String = SidebarSection.overview.rawValue
    @SceneStorage("herdway.inventory.tab") private var storedInventoryTab: String = InventoryTab.skills.rawValue
    @SceneStorage("herdway.agents.tab") private var storedAgentsTab: String = AgentsTab.installed.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The window's undo stack, handed to the model so ⌘Z can take back the last change Herdway made.
    @Environment(\.undoManager) private var undoManager
    private struct PaletteSource: Equatable {
        var inventory: UInt64
        var sessions: UInt64
        var language: HerdwayLanguage
    }
    private static var basePalette: PaletteCatalog { PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands) }
    @State private var paletteCatalog = PaletteCatalog(items: PaletteCatalog.destinations + PaletteCatalog.commands)
    @State private var loadedPaletteSource: PaletteSource?

    private var paletteSource: PaletteSource? {
        guard model.showQuickNavigation else { return nil }
        return PaletteSource(inventory: model.inventoryRevision, sessions: model.sessionState.version, language: model.activeLanguage)
    }

    private var selection: Binding<SidebarSection?> {
        Binding(
            get: { SidebarSection(rawValue: storedSelection) ?? .overview },
            set: {
                model.showQuickNavigation = false
                storedSelection = ($0 ?? .overview).rawValue
            }
        )
    }

    private var inventoryTab: Binding<InventoryTab> {
        Binding(get: { InventoryTab(rawValue: storedInventoryTab) ?? .skills },
                set: { storedInventoryTab = $0.rawValue })
    }

    private var agentsTab: Binding<AgentsTab> {
        Binding(get: { AgentsTab(rawValue: storedAgentsTab) ?? .installed },
                set: { storedAgentsTab = $0.rawValue })
    }

    /// What a window restored from scene storage should show.
    ///
    /// The stored vocabulary is the launch-argument vocabulary, so one table serves both. A window that
    /// remembers "hooks" — a section that no longer exists — opens Inventory ▸ Hooks rather than a blank
    /// screen, and the canonical values are written back so it is only translated once. Pure, so a test can
    /// check every legacy name without a window.
    static func restore(selection: String, inventoryTab: String, agentsTab: String)
        -> (section: SidebarSection, inventory: InventoryTab, agents: AgentsTab) {
        var inventory = InventoryTab(rawValue: inventoryTab) ?? .skills
        var agents = AgentsTab(rawValue: agentsTab) ?? .installed
        guard let destination = NavDestination.resolve(selection) else { return (.overview, inventory, agents) }
        if let t = destination.inventoryTab { inventory = t }
        if let t = destination.agentsTab { agents = t }
        return (destination.section, inventory, agents)
    }

    private func apply(_ destination: NavDestination) {
        if let t = destination.inventoryTab { storedInventoryTab = t.rawValue }
        if let t = destination.agentsTab { storedAgentsTab = t.rawValue }
        storedSelection = destination.section.rawValue
    }

    var body: some View {
        let paletteSource = self.paletteSource
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(selection: selection)
                .navigationSplitViewColumnWidth(min: 210, ideal: 228, max: 272)
        } detail: {
            WorkspaceDetail(section: selection.wrappedValue ?? .overview, inventoryTab: inventoryTab, agentsTab: agentsTab)
        }
        .sheet(item: Binding(get: { model.pendingChange }, set: { if $0 == nil { model.pendingChange = nil } })) { plan in
            ChangePreviewSheet(plan: plan)
        }
        .sheet(item: $model.pendingContinuation) { request in SessionContinueSheet(request: request) }
        .safeAreaInset(edge: .bottom, spacing: 0) { UpdateOffer(schedule: model.updateSchedule) }
        .disabled(model.showQuickNavigation)
        .accessibilityHidden(model.showQuickNavigation)
        // Present the field immediately so a person can type straight after ⌘K.
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                if model.showQuickNavigation {
                    Color.black.opacity(0.16).ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { model.showQuickNavigation = false }
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    QuickNavigationView(catalog: paletteCatalog, isLoading: loadedPaletteSource != paletteSource,
                                        initialQuery: Snapshotter.paletteQuery ?? "",
                                        navigate: { destination in
                                            model.showQuickNavigation = false
                                            apply(destination)
                                        },
                                        perform: perform,
                                        sessionByID: { model.sessions.record(id: $0) },
                                        reveal: { location in
                                            model.showQuickNavigation = false
                                            model.reveal(location)
                                        },
                                        close: { model.showQuickNavigation = false })
                        .padding(.horizontal, 24).padding(.top, 48).padding(.bottom, 20)
                        .accessibilityAddTraits(.isModal)
                        .transition(.identity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.showQuickNavigation)
        }
        // Keep the open palette current as a scan publishes sessions and inventory. Its query and focus
        // stay in the search view while this catalogue is replaced.
        .task(id: paletteSource) {
            guard !Task.isCancelled, self.paletteSource == paletteSource else { return }
            guard let paletteSource else {
                paletteCatalog = Self.basePalette
                loadedPaletteSource = nil
                return
            }
            let inventory = model.inventory, sessions = model.sessions.sessions, language = paletteSource.language
            if loadedPaletteSource?.language != language {
                paletteCatalog = HerdwayLocalization.withLanguage(language) { Self.basePalette }
            }
            let work = Task.detached(priority: .userInitiated) {
                HerdwayLocalization.withLanguage(language) {
                    PaletteCatalog.build(inventory: inventory, sessions: sessions)
                }
            }
            let catalog = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, self.paletteSource == paletteSource else { return }
            paletteCatalog = catalog
            loadedPaletteSource = paletteSource
        }
        // Explicit navigation dismisses the palette in the sidebar binding, menu commands and
        // section-request handler. Scene restoration must not dismiss a ⌘K request that reopened
        // this window, even when it translates an old section or applies a launch destination.
        .overlay(alignment: .bottom) { ToastBanner() }
        // Reopening an already-key workspace restores its old responder after the search field appears.
        .focusedSceneValue(\.workspaceSearchPresented, $model.showQuickNavigation)
        .onAppear {
            // The window's own memory first — translated through the same table the launch argument uses —
            // then a launch argument, then an explicit request from a card or the menu bar.
            let restored = Self.restore(selection: storedSelection, inventoryTab: storedInventoryTab, agentsTab: storedAgentsTab)
            storedSelection = restored.section.rawValue
            storedInventoryTab = restored.inventory.rawValue
            storedAgentsTab = restored.agents.rawValue
            if let requested = model.sectionRequest {
                consumeTabRequests()
                storedSelection = requested.rawValue
                model.sectionRequest = nil
            } else if let d = Snapshotter.launchDestination { apply(d) }
            // The window is on screen. Nothing about the scan is claimed here: that is the `ready` line.
            Snapshotter.notePaint()
            model.undoManager = undoManager
        }
        .onChange(of: undoManager) { _, manager in model.undoManager = manager }
        // Cards and measured conclusions can open their supporting section. Keep the actual selection in
        // scene storage so a relaunch restores it; only the navigation request passes through the model.
        .onChange(of: model.sectionRequest) { _, requested in
            guard let requested else { return }
            model.showQuickNavigation = false
            consumeTabRequests()
            storedSelection = requested.rawValue
            model.sectionRequest = nil
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.showQuickNavigation = true } label: {
                    Label("Jump to…", systemImage: "command")
                }
                .help("Go anywhere, or find a project, session, skill or server (⌘K)")
                if model.isScanBusy {
                    ScanStatusButton()
                } else {
                    Button {
                        Task { await model.refreshAll(reason: .manual) }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .help("Rescan agent folders, sessions and running processes (⌘R)")
                }
            }
        }
    }

    /// What a palette row that is not a section does: open the thing in the section that shows it, or run it.
    private func perform(_ target: PaletteItem.Target) {
        model.showQuickNavigation = false
        switch target {
        case .destination(let d): apply(d)
        case .project(let path):
            model.projectRequest = path
            apply(NavDestination(section: .projects))
        case .session(let id):
            model.openSession(id: id)
        case .skill(let id):
            model.skillRequest = id
            apply(.inventory(.skills))
        case .server(let id):
            model.serverRequest = id
            apply(.inventory(.mcp))
        case .agent(let kind):
            model.agentRequest = kind
            apply(NavDestination(section: .agents, agentsTab: .installed))
        case .command(let command):
            switch command {
            case .refresh: Task { await model.refreshAll(reason: .manual) }
            case .usage: model.navigate(to: .overview, anchor: OverviewView.usageAnchor)
            case .quotas: model.navigate(to: .overview, anchor: OverviewVerdict.quotaCardAnchor)
            case .benchServers:
                apply(.inventory(.mcp))
                Task { await model.benchAll() }
            case .settings: model.openSettings()
            case .backups: model.openBackupsSettings()
            case .revealBackups: model.revealBackupsFolder()
            }
        }
    }

    private func consumeTabRequests() {
        if let t = model.inventoryTabRequest { storedInventoryTab = t.rawValue; model.inventoryTabRequest = nil }
        if let t = model.agentsTabRequest { storedAgentsTab = t.rawValue; model.agentsTabRequest = nil }
    }

}

/// The production detail column, also hosted by navigation regression tests without SceneStorage.
struct WorkspaceDetail: View {
    @EnvironmentObject private var model: AppModel
    let section: SidebarSection
    @Binding var inventoryTab: InventoryTab
    @Binding var agentsTab: AgentsTab

    var body: some View {
        page
        .navigationTitle(title)
        .background(HerdwayTheme.canvas)
        .tint(HerdwayTheme.accent)
        .groupBoxStyle(HerdwayCardStyle())
        .overlay(alignment: .top) { ScanHairline() }
        // Separate from the change-preview sheet on the navigation split.
        .sheet(isPresented: Binding(get: { model.showWelcome }, set: { if !$0 { model.welcomeClosedWithoutAnswer() } })) {
            WelcomeSheet()
        }
    }

    private var title: String {
        switch section {
        case .inventory: inventoryTab.title
        case .agents: agentsTab == .switches ? AgentsTab.switches.title : SidebarSection.agents.title
        default: section.title
        }
    }

    @ViewBuilder private var page: some View {
        switch section {
        case .overview: OverviewView()
        case .doctor: DoctorView()
        case .projects: ProjectsView()
        case .sessions: SessionsView()
        case .runtime: RuntimeView()
        case .inventory: InventoryView(tab: $inventoryTab)
        case .agents: AgentsView(tab: $agentsTab)
        }
    }
}

struct SidebarView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selection: SidebarSection?
    @FocusState private var focusedRow: SidebarSection?

    private var selectedBackground: Color {
        Color(light: 0xFADCCB, dark: 0x623222)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                HerdwayMark(size: 32)
                Text("Herdway")
                    .font(.system(size: 21, weight: .bold))
                    .tracking(-0.7)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 17).padding(.top, 8).padding(.bottom, 17)

            Button { model.showQuickNavigation = true } label: {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("Search Herdway")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    ShortcutKey(text: "⌘K")
                }
                .padding(.leading, 9).padding(.trailing, 6)
                .frame(height: 30)
                .background(HerdwayTheme.surface.opacity(0.78),
                            in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        .strokeBorder(HerdwayTheme.border, lineWidth: contrast == .increased ? 1.25 : 0.85)
                }
                .contentShape(RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            }
            .buttonStyle(NavigationRowButtonStyle())
            .padding(.horizontal, 14).padding(.bottom, 14)
            .help("Go anywhere, or find a project, session, skill or server (⌘K)")

            // Keep one native list row per numbered shortcut. The separate recent folders use
            // the same project-request route as the search palette, even when Projects is open.
            List {
                ForEach(SidebarSection.allCases) { section in
                    let selected = selection == section
                    let rowShape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                    VStack(alignment: .leading, spacing: 0) {
                        Button {
                            selection = section
                            focusedRow = section
                        } label: {
                            HStack(spacing: 11) {
                                Image(systemName: section.symbol)
                                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                                    .symbolRenderingMode(.hierarchical)
                                    .symbolVariant(selected ? .fill : .none)
                                    .foregroundStyle(selected ? HerdwayTheme.accentText : .secondary)
                                    .frame(width: 18)
                                Text(section.title)
                                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.86))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                badge(for: section)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 33)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(selected ? selectedBackground : .clear, in: rowShape)
                            .overlay {
                                if selected && contrast == .increased {
                                    rowShape.strokeBorder(HerdwayTheme.accent, lineWidth: 1.5)
                                }
                            }
                            .contentShape(rowShape)
                        }
                        .buttonStyle(NavigationRowButtonStyle())
                        .focused($focusedRow, equals: section)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityHint(section.navigationHint)
                        .help("\(section.navigationHint) — \(section.subtitle)" + (NavDestination(section: section).shortcutLabel.map { " (\($0))" } ?? ""))
                    }
                    .listRowInsets(EdgeInsets(top: 1, leading: 12, bottom: 1, trailing: 12))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .frame(maxHeight: 257)
            .environment(\.defaultMinListRowHeight, 30)
            .onMoveCommand { direction in
                guard let current = focusedRow ?? selection,
                      let index = SidebarSection.allCases.firstIndex(of: current) else { return }
                let next: Int
                switch direction {
                case .up: next = max(0, index - 1)
                case .down: next = min(SidebarSection.allCases.count - 1, index + 1)
                default: return
                }
                let section = SidebarSection.allCases[next]
                focusedRow = section
                selection = section
            }

            RecentFolders()
            WorkspacePulseCard(currentSection: selection)
                .padding(.horizontal, 12).padding(.bottom, 8)
            SidebarFooter()
        }
        .background(Color(light: 0xF3EFE9, dark: 0x201F25).opacity(0.86).ignoresSafeArea())
    }

    @ViewBuilder
    private func badge(for section: SidebarSection) -> some View {
        let count = model.sidebarBadge(for: section)
        if let count, count > 0 {
            let waiting = section == .runtime ? model.waitingForYou.count : 0
            let shown = waiting > 0 ? waiting : count
            let meaning = Self.badgeMeaning(section, count: count, waiting: waiting)

            Group {
                if section == .doctor && model.needsYouCount > 0 {
                    Text(shown.formatted())
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6.5).padding(.vertical, 1.5)
                        .background(Color(light: 0xB13A16, dark: 0xB5370C), in: Capsule())
                } else if section == .runtime && waiting > 0 {
                    Text(shown.formatted())
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.caution)
                        .padding(.horizontal, 6.5).padding(.vertical, 1.5)
                        .background(Color.caution.opacity(0.16), in: Capsule())
                        .overlay { Capsule().strokeBorder(Color.caution.opacity(0.35), lineWidth: 0.75) }
                } else if section == .runtime {
                    HStack(spacing: 5) {
                        Circle().fill(Color.positive).frame(width: 6, height: 6)
                        Text(shown.formatted())
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(shown.formatted())
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .contentTransition(.numericText())
            .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: shown)
            .help(meaning)
            .accessibilityLabel(meaning)
        }
    }

    /// What a sidebar badge counts, in one clause. Pure, so a test can hold each section to having one.
    nonisolated static func badgeMeaning(_ section: SidebarSection, count: Int, waiting: Int = 0) -> String {
        switch section {
        case .doctor:
            if count == 1 {
                return HerdwayL10n.format("%@ needs you: high priority, not yet reviewed", Format.count(1, "finding"))
            }
            return HerdwayL10n.format("%@ need you: high priority, not yet reviewed", Format.count(count, "finding"))
        case .projects: return Format.count(count, "project")
        case .sessions: return HerdwayL10n.format("%@, not counting the runs they spawned", Format.count(count, "session"))
        case .runtime:
            if waiting > 0 {
                if waiting == 1 {
                    return HerdwayL10n.format("%lld of %@ live now is waiting for you", waiting, Format.count(count, "agent session"))
                }
                return HerdwayL10n.format("%lld of %@ live now are waiting for you", waiting, Format.count(count, "agent session"))
            }
            return HerdwayL10n.format("%@ live now", Format.count(count, "agent session"))
        case .overview, .inventory, .agents: return ""
        }
    }
}

/// The inventory is already ordered by last use. A short window shows fewer shortcuts,
/// leaving the numbered destinations, keyboard focus and scan status in place.
private struct RecentFolders: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        GeometryReader { bounds in
            let count = min(5, max(0, Int((bounds.size.height - 49) / 31)))
            let projects = Array(model.inventory.projects.lazy.filter {
                $0.exists && $0.lastUsed != nil && !$0.isTemporary
            }.prefix(count))
            if !projects.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    Divider().padding(.horizontal, 6)
                    Text("Recent projects")
                        .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.leading, 9).frame(height: 41)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(projects) { project in
                        let duplicate = projects.contains { $0.name == project.name && $0.path != project.path }
                        Button {
                            model.projectRequest = project.path
                            model.navigate(to: .projects)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder").foregroundStyle(.secondary).frame(width: 18)
                                Text(duplicate ? project.displayPath : project.name)
                                    .lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8).frame(height: 31)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NavigationRowButtonStyle())
                        .help("Open \(project.displayPath) in Projects")
                        .accessibilityLabel("Open project \(project.displayPath)")
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .layoutPriority(-1)
    }
}

/// Compact utility footer reporting local status, scan phase dots, Suite showcase, Help, and Settings.
private struct SidebarFooter: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var showingSuite = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Divider()
            if InstallLocation.current.isTemporary {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(.caution).font(.caption)
                    Text("Running a temporary copy. Move Herdway to Applications.").font(.caption).foregroundStyle(.caution)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .help(WelcomeCopy.location(InstallLocation.current) ?? "")
            }
            if let waiting = model.folderAccessMessage {
                HStack(spacing: 6) {
                    Image(systemName: "lock.open.trianglebadge.exclamationmark").foregroundStyle(.caution).font(.caption)
                    Text(waiting).font(.caption).foregroundStyle(.caution).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
            }
            if model.isScanBusy {
                HStack(spacing: 3) {
                    ForEach(ScanPhase.allCases) { p in
                        let state = model.phases[p]?.state ?? .pending
                        Circle()
                            .fill(state.isDone ? Color.positive : state.isRunning ? Color.caution : Color.secondary.opacity(0.25))
                            .frame(width: 5, height: 5)
                            .help("\(p.label): \(model.phases[p]?.detail ?? "")")
                    }
                }
                .padding(.horizontal, 12)
            }
            HStack(spacing: 7) {
                StatusLight(color: model.isScanBusy ? Color.caution : Color.positive, size: 5)
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    let age = model.lastRefreshDescription
                    let line = model.isScanBusy ? ScanCopy.status(model.refreshStatus) : HerdwayL10n.format("Local · %@", age)
                    let helpLine = model.isScanBusy ? ScanCopy.status(model.refreshStatus) : HerdwayL10n.format("Local only · %@", age)
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(helpLine)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.top, 6)
            HStack(spacing: 14) {
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                    .help("Settings (⌘,)").accessibilityLabel("Open Herdway Settings")
                Spacer(minLength: 0)
                Button { showingSuite = true } label: {
                    Image(systemName: "square.grid.2x2").frame(width: 22, height: 26)
                }
                .help("Explore the four projects").accessibilityLabel("Open Herdway Suite")
                Button { openWindow(id: HerdwayWindow.help) } label: {
                    Image(systemName: "questionmark.circle").frame(width: 22, height: 26)
                }
                .help("Herdway Help (⌘?)").accessibilityLabel("Herdway Help")
            }
            .font(.body).buttonStyle(.plain)
            .padding(.horizontal, 15).padding(.bottom, 10)
        }
        .sheet(isPresented: $showingSuite) { SuiteShowcaseSheet() }
    }
}
