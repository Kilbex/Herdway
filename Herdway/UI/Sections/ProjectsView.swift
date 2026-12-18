import SwiftUI
import MemoPierKit

struct ProjectsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var selected: String? = UserDefaults.standard.string(forKey: "herdway.launchProject")
    /// The project this window last showed, so coming back to Projects comes back to it.
    @SceneStorage("herdway.projects.selection") private var storedSelection = ""
    @State private var search = ""
    @State private var hideMissing = true

    private var rows: [ProjectRecord] { Self.rows(model.inventory.projects, search: search, hideMissing: hideMissing) }

    /// Which projects the list is given. Separate from the view so a test can state the second half of what
    /// went wrong on 2026-09-05: the list held every project the assembler returned and showed three of them.
    /// The filter was never the cause, and neither was the assembler; the split view's height was.
    ///
    /// `nonisolated` because it reads no view state: `View` conformance puts the type on the main actor, and
    /// a test calling this from swift-testing's own thread trapped in `dispatch_assert_queue` instead.
    nonisolated static func rows(_ projects: [ProjectRecord], search: String, hideMissing: Bool) -> [ProjectRecord] {
        projects.filter { (!hideMissing || $0.exists) && matches($0, search) }
    }

    /// The path as stored or as the list prints it: a row reads `~/code/atlas`, and searching for that found nothing.
    nonisolated static func matches(_ project: ProjectRecord, _ search: String) -> Bool {
        search.isEmpty || project.path.localizedStandardContains(search) || FS.abbreviate(project.path).localizedStandardContains(search)
    }

    /// How many rows the *hide-missing* half of that filter removed — inside whatever the search already
    /// matched, so the header is true with a search term as well as without one.
    ///
    /// Deliberately not `badge − rows`. The sidebar badge counts every project the assembler returned and
    /// applies neither predicate, so subtracting it would file every search miss under "missing folder" the
    /// moment anything is typed. Counted from the filter's own predicate instead, which gives the identity
    /// `rows(p, s, true) + hiddenMissing(p, s, true) == rows(p, s, false)` for every search string, and with
    /// no search string that right-hand side is the badge.
    nonisolated static func hiddenMissing(_ projects: [ProjectRecord], search: String, hideMissing: Bool) -> Int {
        guard hideMissing else { return 0 }
        return projects.filter { !$0.exists && matches($0, search) }.count
    }

    var body: some View {
        let visible = rows
        let selectedProject = selected.flatMap { path in visible.first { $0.path == path } }
        HSplitView {
                VStack(spacing: 0) {
                    let hidden = Self.hiddenMissing(model.inventory.projects, search: search, hideMissing: hideMissing)
                    projectListHeader(count: visible.count, hidden: hidden)
                    Divider()
                    List(visible, selection: $selected) { project in
                        ProjectListRow(project: project, selected: selected == project.path)
                            .tag(project.path)
                    }
                    .scrollContentBackground(.hidden)
                    // The row that was right-clicked, which need not be the one selected: the same rule Finder keeps.
                    .contextMenu(forSelectionType: String.self) { paths in
                        if let path = paths.first, let project = model.inventory.projects.first(where: { $0.path == path }) {
                            FinderMenuItems(location: .project(project))
                        }
                    }
                    .overlay {
                        if visible.isEmpty {
                            // "No projects found" over an inventory that has not been assembled yet is the same
                            // claim the Overview stopped making: nothing has been established, so nothing is said.
                            // `.usage`, not `.inventory`: the inventory scan does not build this list at all —
                            // `ProjectAssembler.assemble` does, inside the usage phase (`AppModel.runRefresh`), and it
                            // replaces `inventory.projects` wholesale. Keyed on the inventory, the screen would say
                            // "No projects found" for the seconds between the two phases of the first scan.
                            if model.state(.usage, hasValue: !model.inventory.projects.isEmpty) == .scanning {
                                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Every project any agent has a record of appears here.", symbol: "folder")
                            } else if model.inventory.projects.isEmpty, model.noProjectConversationCount > 0 {
                                EmptyHint(title: "Your conversations are in Sessions", detail: "Conversations without a project stay easy to find by their titles.", symbol: "bubble.left.and.bubble.right",
                                          actionTitle: "Open conversations", action: { model.openSessions(scope: .noProject) })
                            } else if model.inventory.projects.isEmpty {
                                EmptyHint(title: "No projects yet",
                                          detail: "Run a supported coding agent in a project folder, then refresh Herdway. Conversations without a project appear in Sessions.",
                                          symbol: "folder.badge.plus", actionTitle: "See supported agents",
                                          action: { model.sectionRequest = .agents })
                            } else {
                                VStack {
                                    EmptyHint(title: "No matching projects", detail: "Try a different name or include missing folders.", symbol: "folder.badge.questionmark")
                                    Button("Clear filters") { search = ""; hideMissing = false }
                                        .buttonStyle(.bordered).padding(.bottom, 24)
                                }
                            }
                        }
                    }
                    if model.noProjectConversationCount > 0 {
                        Divider()
                        unassignedConversations
                    }
                }
                .background(HerdwayTheme.surface)
                // Bound each pane's contents, not the native split itself. An outer viewport makes the
                // split start at the window's origin, underneath the NavigationSplitView sidebar.
                .takingOfferedSpace()
                .frame(minWidth: 260, idealWidth: 296, maxWidth: 380)
                .herdwaySearchable(text: $search, prompt: "Filter projects")
                .onAppear { consumeProjectRequest() }
                .onChange(of: model.projectRequest) { consumeProjectRequest() }
                .onChange(of: model.inventory.projects.isEmpty) { consumeProjectRequest() }
                .onChange(of: selected) { _, path in if let path { storedSelection = path } }
                // Arriving at Projects lands on a project: the one this window last showed, or failing that the one
                // used most recently — the first row. The list arrives a phase after the window does, so this waits
                // for it rather than running once on an empty list.
                .task(id: visible.map(\.path)) {
                    if consumeProjectRequest() { return }
                    selectDefaultProject(in: visible)
                }
                // File ▸ Reveal in Finder (⌥⌘R) and Edit ▸ Copy Path (⌥⌘C) act on the project on screen.
                .focusedSceneValue(\.finderSelection, selectedProject.map(DiskLocation.project))
                if let p = selectedProject {
                    ProjectDetail(project: p).takingOfferedSpace()
                } else {
                    // The same fill as the detail branch, and for the list's sake rather than the placeholder's.
                    // `HSplitView` sizes itself to its tallest child; `ContentUnavailableView` is a few hundred
                    // points tall, and the `List` beside it has no height of its own, so with nothing selected the
                    // whole split view collapsed to the placeholder and the list scrolled 382 projects through the
                    // three rows that fit. Open since 2026-09-05, and recorded in `CORE.md` §3 item 10 as a data
                    // problem: the assembler, the filter and the capture timing were all correct.
                    EmptyHint(title: model.inventory.projects.isEmpty && model.noProjectConversationCount > 0 ? "Work starts with a conversation" : "Select a project",
                              detail: model.inventory.projects.isEmpty && model.noProjectConversationCount > 0 ? "Your independent conversations are together in Sessions." : "Choose a folder to open recent sessions, review shared memory, or check the agent setup.", symbol: "folder",
                              actionTitle: visible.first.map { "Open \($0.name)" } ?? (model.noProjectConversationCount > 0 ? "Open conversations" : nil),
                              action: { if let first = visible.first { selected = first.path } else { model.openSessions(scope: .noProject) } },
                              artwork: .projects)
                        .background(HerdwayTheme.canvas)
                        .takingOfferedSpace()
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                MemoryReachHeadline(sessions: model.sessions.sessions, scanID: model.sessions.indexedAt, client: model.projectMemoryClient)
            }
    }

    private func projectListHeader(count: Int, hidden: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Folders")
                    .font(.herdwaySectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Text(count.formatted()).monospacedDigit().foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Toggle("Hide missing", isOn: $hideMissing)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .help("Hide projects whose folders are no longer on this Mac")
            }
            if hidden > 0 {
                Text("\(Format.count(hidden, "missing folder")) hidden")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var unassignedConversations: some View {
        Button { model.openSessions(scope: .noProject) } label: {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.bubble.right")
                Text("No project").fontWeight(.medium)
                Spacer(minLength: 4)
                Text(model.noProjectConversationCount.formatted()).monospacedDigit()
                Image(systemName: "arrow.right").font(.caption)
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(NavigationRowButtonStyle())
        .accessibilityLabel("No project, \(Format.count(model.noProjectConversationCount, "conversation"))")
        .help("Open conversations without an associated project in Sessions")
    }
}

private struct ProjectListRow: View {
    let project: ProjectRecord
    let selected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(project.name)
                    .font(.body.weight(selected ? .semibold : .medium))
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if let used = project.lastUsed {
                    Text(Format.relative(used)).font(.caption).foregroundStyle(.secondary).fixedSize()
                }
            }
            Text(project.displayPath)
                .font(.callout)
                .foregroundStyle(.secondary)
                .truncationMode(.middle)
                .help(project.displayPath)
            HStack(spacing: 7) {
                let sessions = project.agents.values.reduce(0) { $0 + $1.sessions }
                if !project.agents.isEmpty {
                    AgentStack(agents: Array(project.agents.keys), size: 17)
                }
                if sessions > 0 {
                    Text(Format.count(sessions, "session")).foregroundStyle(.secondary)
                }
                if !project.exists {
                    Label("Missing", systemImage: "folder.badge.questionmark").foregroundStyle(.critical)
                }
                if !project.unreadableFiles.isEmpty {
                    Label("\(project.unreadableFiles.count)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.caution)
                        .accessibilityLabel(Format.count(project.unreadableFiles.count, "unreadable file"))
                        .help(project.unreadableFiles.map(FS.abbreviate).joined(separator: "\n"))
                }
            }
            .font(.caption)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
    }
}

extension ProjectsView {
    /// Opens the project the ⌘K palette asked for, clearing whatever filter would hide it.
    @discardableResult
    fileprivate func consumeProjectRequest() -> Bool {
        guard let path = model.projectRequest, !model.inventory.projects.isEmpty else { return false }
        model.projectRequest = nil
        model.projectPage = .activity
        search = ""
        if model.inventory.projects.first(where: { $0.path == path })?.exists == false { hideMissing = false }
        selected = path
        return true
    }

    fileprivate func selectDefaultProject(in visible: [ProjectRecord]) {
        guard !model.inventory.projects.isEmpty, model.projectRequest == nil else { return }
        guard !visible.contains(where: { $0.path == selected }) else { return }
        if visible.isEmpty {
            selected = nil
        } else if !storedSelection.isEmpty, visible.contains(where: { $0.path == storedSelection }) {
            selected = storedSelection
        } else {
            selected = visible.first?.path
        }
    }
}

struct ProjectDetail: View {
    @EnvironmentObject private var model: AppModel
    let project: ProjectRecord
    @State private var agent: AgentKind = .claude

    private var availableAgents: [AgentKind] { AgentKind.allCases.filter { model.forecast(agent: $0, project: project.path) != nil } }
    private var configurationKey: ProjectConfiguration.Key {
        .init(path: project.path, inventoryRevision: model.inventoryRevision)
    }
    private var configuration: ProjectConfiguration? {
        guard let entry = model.projectConfiguration.entry, entry.key.path == project.path else { return nil }
        return entry.value
    }
    private var latency: LatencyBreakdown? { model.latency[project.path] ?? model.latency.first { ProjectAssembler.normalize($0.key) == project.path }?.value }

    enum Page: String, CaseIterable {
        case activity = "Activity"
        case memory = "Memory & notes"
        case setup = "Agent setup"
    }


    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ProjectIdentityHeader(project: project)
                .pageGutter().padding(.top, 16)
            Picker("Project view", selection: $model.projectPage) {
                ForEach(Page.allCases, id: \.self) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 400)
            .pageGutter()

            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        // Use the recorded reason, including skipped reads while waiting for folder consent.
                        ForEach(project.unreadableFiles, id: \.self) { path in
                            Label {
                                Text("\(FS.abbreviate(path)) — \(model.scanIO.outcome(for: path)?.explanation ?? "the file could not be read.") Its contents are not counted below.")
                            } icon: {
                                Image(systemName: "exclamationmark.triangle")
                            }
                            .font(.callout).foregroundStyle(.caution)
                        }
                        switch model.projectPage {
                        case .activity:
                            recentSessions(width: viewport.size.width)
                            projectActivity
                            if let latency {
                                LatencyCard(breakdown: latency, retries: RecordCopy.projectRetries(model.recordedFacts.projects[project.path] ?? ProjectRecordFacts()))
                            }
                        case .memory:
                            memory
                        case .setup:
                            contextStack
                            localConfig
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .pageGutter()
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                }
                .id(project.path + "|" + model.projectPage.rawValue)
            }
        }
        .background(HerdwayTheme.canvas)
        // Forecasts land a phase after the project list, so a detail pane opened during the first scan starts
        // with no agents at all and has to pick one once they arrive.
        .onChange(of: availableAgents, initial: true) { _, agents in
            if let first = agents.first, !agents.contains(agent) { agent = first }
        }
    }

    private var memory: some View {
        ProjectMemoryCard(path: project.path, exists: project.exists,
                          client: model.projectMemoryClient,
                          sessions: MemorySessionGrouping.records(model.sessions.sessions, path: project.path, scopes: model.memoryScopes),
                          scanID: model.sessions.indexedAt, scanRevision: model.memoryRevision,
                          installedAgents: AgentHost.allCases.filter { model.inventory.agentStatus($0.herdwayAgent)?.isInstalled == true },
                          onConfigurationChanged: { Task { await model.refreshAll(reason: .manual) } })
            .id(project.path)
    }

    private var projectActivity: some View {
        VStack(alignment: .leading, spacing: 8) {
            let facts = model.recordedFacts.projects[project.path] ?? ProjectRecordFacts()
            if let prompts = RecordCopy.projectPrompts(facts) {
                Label(prompts, systemImage: "hand.raised").font(.caption).foregroundStyle(.secondary)
                    .help(RecordCopy.promptsNote)
            }
            if let commands = RecordCopy.projectCommands(facts) {
                Button { model.openSessions(chip: .commandsWorthALook, project: project.path) } label: {
                    Label(commands, systemImage: "terminal").font(.caption)
                }
                .buttonStyle(.inlineLink)
                .help("Lists this project's sessions that asked to run a command worth a look. " + RecordCopy.commandsNote(.claude))
            }
            // What its agents changed over the same 30 days, and what git says is still uncommitted (HANDOFF_PLAN T98, T99).
            ProjectChangedLine(project: project)
            if !project.agents.isEmpty {
                Text("Activity by agent")
                    .font(.herdwaySectionTitle)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, 4)
                ForEach(AgentStack.ordered(Array(project.agents.keys))) { kind in
                    if let usage = project.agents[kind] {
                        Divider()
                        usageRow(kind: kind, usage: usage)
                    }
                }
            }
        }
    }

    private func usageRow(kind: AgentKind, usage: ProjectAgentUsage) -> some View {
        HStack(spacing: 10) {
            AgentMonogram(agent: kind, size: 26).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(kind.displayName).font(.body.weight(.medium))
                Text(usageSummary(usage)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if usage.sessions > 0 {
                Button {
                    // The project count includes empty sessions. Show those when following this count.
                    model.openSessions(SessionQuery(agent: kind, project: .folder(project.path), showEmpty: true, source: "Projects"))
                } label: {
                    Label(Format.count(usage.sessions, "session"), systemImage: "arrow.up.right")
                        .font(.callout.monospacedDigit())
                }
                .buttonStyle(.inlineLink)
                .accessibilityLabel("Show \(Format.count(usage.sessions, "session")) from \(kind.displayName) in \(project.name)")
                .help("Show this agent’s sessions in this project, including empty runs")
            } else {
                Text("No sessions").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func usageSummary(_ usage: ProjectAgentUsage) -> String {
        var parts = [String]()
        if usage.sessions + usage.childRuns > 0 {
            parts.append(usage.usageText)
        }
        if usage.childRuns > 0 { parts.append("Includes \(Format.count(usage.childRuns, "spawned run"))") }
        if model.preferences.showEstimatedCosts, let cost = usage.costText { parts.append(cost) }
        if let lastUsed = usage.lastUsed { parts.append(Format.relative(lastUsed)) }
        if usage.trusted == true { parts.append("Trusted") }
        return parts.joined(separator: " · ")
    }

    /// What loads before the first prompt, as the stack you can act on (`ContextStackCard`). The old preflight's
    /// three figure blocks — estimated, measured, deferred — are the sentence, the marker and the legend now, and
    /// their detail is one click away in the ⓘ.
    @ViewBuilder
    private var contextStack: some View {
        if let f = model.forecast(agent: agent, project: project.path) {
            ContextStackCard(forecast: f, agents: availableAgents, agent: $agent)
                .herdwayCard()
        } else if model.state(.forecast, hasValue: !availableAgents.isEmpty) == .scanning {
            // The first scan reaches the forecast a few phases after the project list: say what is happening rather
            // than that there is nothing.
            VStack(alignment: .leading, spacing: 6) {
                Text("Startup context").font(.herdwaySectionTitle)
                Label(ScanCopy.scanning(.forecast), systemImage: "hourglass")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .herdwayCard()
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Startup context").font(.herdwaySectionTitle)
                Text("No startup forecast for this project.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .herdwayCard()
        }
    }

    private var localConfig: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Project configuration").font(.herdwaySectionTitle)
            if let configuration {
                let skills = configuration.skills, agents = configuration.agents, cmds = configuration.commands
                let hooks = configuration.hooks, mcp = configuration.servers, instr = configuration.instructions
                VStack(alignment: .leading, spacing: 0) {
                    if skills.isEmpty && agents.isEmpty && cmds.isEmpty && hooks.isEmpty && mcp.isEmpty && instr.isEmpty {
                        Text("Only user-level configuration applies to this project.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(instr) { r in
                        HStack(spacing: 8) {
                            Image(systemName: r.unreadable ? "exclamationmark.triangle" : "doc.text")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(r.unreadable ? Color.caution : Color.secondary)
                                .frame(width: 16)
                            Text(r.kind.displayName).font(.callout.weight(.medium))
                            Text(r.unreadable ? (r.warnings.first ?? "could not be read") : "≈\(Format.tokens(r.tokensEstimate)) tok · \(r.loadPolicy.label)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(r.unreadable ? Color.caution : Color.secondary)
                            Spacer(minLength: 8)
                            PathLink(path: r.path)
                        }
                        .padding(.vertical, 6)
                        Divider().opacity(0.45)
                    }
                    ForEach(skills) { s in
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 16)
                            Text(s.name).font(.callout.weight(.medium))
                            AgentBadges(agents: Array(s.visibleTo))
                            Spacer(minLength: 8)
                            Text(s.configurationLabel).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                        Divider().opacity(0.45)
                    }
                    ForEach(agents) { a in
                        HStack(spacing: 8) {
                            Image(systemName: "person.2").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 16)
                            Text(a.name).font(.callout.weight(.medium))
                            AgentBadge(agent: a.agent, compact: true)
                            Spacer(minLength: 8)
                            Text(a.isValid ? "" : a.skipReason ?? "").font(.caption).foregroundStyle(.caution)
                        }
                        .padding(.vertical, 6)
                        Divider().opacity(0.45)
                    }
                    ForEach(cmds) { c in
                        HStack(spacing: 8) {
                            Image(systemName: "command").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 16)
                            Text("/" + c.name).font(.herdwayMono)
                            AgentBadge(agent: c.agent, compact: true)
                            Spacer(minLength: 8)
                        }
                        .padding(.vertical, 6)
                        Divider().opacity(0.45)
                    }
                    ForEach(hooks) { h in
                        HStack(spacing: 8) {
                            Image(systemName: "link").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 16)
                            Text("\(h.event) \(h.matcher)").font(.callout.weight(.medium))
                            AgentBadge(agent: h.agent, compact: true)
                            Spacer(minLength: 8)
                            Text(h.issues.first ?? "").font(.caption).foregroundStyle(.critical)
                        }
                        .padding(.vertical, 6)
                        Divider().opacity(0.45)
                    }
                    ForEach(mcp) { m in
                        HStack(spacing: 8) {
                            Image(systemName: "server.rack").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 16)
                            Text(m.server.name).font(.callout.weight(.medium))
                            AgentBadge(agent: m.server.agent, compact: true)
                            Spacer(minLength: 8)
                            Text(m.state.label).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                        Divider().opacity(0.45)
                    }
                }
            } else {
                Label("Preparing local configuration…", systemImage: "hourglass")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .herdwayCard()
        .task(id: configurationKey) {
            let key = configurationKey, inventory = model.inventory
            await model.projectConfiguration.prepare(key: key) {
                try ProjectConfiguration.build(inventory: inventory, path: key.path)
            }
        }
    }

    /// Sessions a person started, not the runs they spawned. Listing both crowded the table out — 11 of 12
    /// rows were spawned runs in the busiest projects — and showed own-usage numbers next to a Sessions view
    /// that showed subtree totals for the same record.
    private func recentSessions(width: CGFloat) -> some View {
        let summary = model.sessionState.snapshot.presentation.projectSessions[project.path] ?? ProjectSessionSummary()
        let s = summary.recent, spawned = summary.spawned
        return VStack(alignment: .leading, spacing: 12) {
            if let recent = RecentSessions.select(from: s, limit: 1).first {
                FeaturedRecentSession(session: recent, projectScope: project.path)
            }
            HStack(alignment: .center, spacing: 8) {
                Text("Recent sessions").font(.herdwaySectionTitle).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("All sessions", systemImage: "arrow.up.right") { model.openSessions(in: project.path) }
                    .buttonStyle(.inlineLink).font(.callout.weight(.medium))
                    .help("Browse and search this project's full indexed session history")
            }
            if s.isEmpty {
                if model.state(.sessions, hasValue: !model.sessions.sessions.isEmpty) == .scanning {
                    Label(ScanCopy.scanning(.sessions), systemImage: "hourglass")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("No sessions in the indexed history for this project.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Table(s) {
                    TableColumn("When") { r in Text(Format.shortDate(r.startedAt)).font(.callout.monospacedDigit()).help(Format.date(r.startedAt)) }.width(min: 117, ideal: 125, max: 138)
                    TableColumn("Agent") { r in AgentBadge(agent: r.agent) }.width(AgentBadge.columnWidth)
                    TableColumn("Title") { r in
                        HStack(spacing: 4) {
                            Button {
                                model.openSessions(scope: .folder(project.path), reveal: r.id)
                            } label: {
                                Text(RecentSessions.title(r)).font(.callout.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                            }
                            .buttonStyle(NavigationRowButtonStyle())
                            .help("Open \(RecentSessions.title(r)) in Sessions")
                            .task(id: r) {
                                await model.resumeLocations.check(r)
                                await model.prepareContinuation(r)
                            }
                            if r.childCount > 0 { Text("+\(r.childCount)↳").font(.caption2.monospacedDigit()).foregroundStyle(.secondary).help(Format.count(r.childCount, "spawned run")) }
                        }
                    }.width(min: 96, ideal: 116)
                    if width >= 640 {
                        TableColumn("Turns") { r in Text(r.turnsText).font(.callout.monospacedDigit()) }.width(50).alignment(.numeric)
                    }
                    // The ⊕ explanation sits on the cell, which is the repo's own pattern: a TableColumn is
                    // not a View and cannot carry a tooltip on its header.
                    if width >= 530 {
                        TableColumn("Tokens ⊕") { r in
                            // As the Sessions table prints it: "—" for a session whose agent kept no counters, "recorded
                            // subset" for a partial one, where the bare number said 0.
                            if r.hasRecordedUsageWithChildren {
                                Text(Format.tokens(r.usageWithChildren.total) + (r.usageWithChildrenIsSubset ? "+" : ""))
                                    .font(.callout.monospacedDigit())
                                    .noteHelp(ScreenNote.spawnedRuns(spawned))
                            } else {
                                Text("—").font(.callout).foregroundStyle(.secondary)
                                    .help("\(r.agent.displayName) recorded no token counts for this session.")
                            }
                        }.width(90).alignment(.numeric)
                    }
                    if width >= 920 {
                        TableColumn("Ctx first → last") { r in Text("\(r.firstTurnContextTokens.map(Format.tokens) ?? "—") → \(r.lastContextTokens.map(Format.tokens) ?? "—")").font(.callout.monospacedDigit()) }.width(130).alignment(.numeric)
                    }
                    if width >= 744 && model.preferences.showEstimatedCosts {
                        TableColumn("Cost ⊕") { r in
                            Text(r.bestCost.map(Format.usd) ?? "—").font(.callout.monospacedDigit())
                                .foregroundStyle(r.bestCost == nil ? Color.secondary : Color.primary)
                                .help(r.bestCost == nil ? "No public price covers this session's model." : r.costSourceNote)
                        }.width(72).alignment(.numeric)
                    }
                }
                // Resume where the agent recorded a way back in, then the session's own file; the project is this
                // page already.
                .contextMenu(forSelectionType: SessionRecord.ID.self) { ids in
                    if let id = ids.first, let session = model.sessions.record(id: id) {
                        SessionRowMenu(session: session, includesProject: false)
                    }
                }
                // At its rows' height, inside the page's scroll: the agent badge lays a row out at 25 pt, and sized by
                // arithmetic at 24 the twelfth session sat half under the card's edge.
                .tableFitsContent(rows: s.count, estimatedRowHeight: 26, sizing: .exact)
                .tableBleed()
            }
        }
    }
}

/// Where the last Claude Code session's time went: API vs tools vs hooks vs MCP cold start.
struct LatencyCard: View {
    let breakdown: LatencyBreakdown
    /// The project's median retry time over its recorded sessions (`RecordCopy.projectRetries`), under the last session's bar.
    var retries: String? = nil

    /// Says where each number came from. Built in steps: the type checker gives up on it as one expression.
    static func footnote(_ b: LatencyBreakdown) -> String {
        var parts: [String] = [b.apiTimeRecorded
            ? "API and tool time are recorded by Claude Code in ~/.claude.json"
            : "API and tool time come from Claude Code's own ~/.claude.json, and it recorded no API time for this session"]
        if b.hookCount > 0 {
            // `hookSource` is a phrase, not a noun, so it cannot follow a count.
            let noun = b.hookSource == "pre-tool hooks only" ? "pre-tool check" : "recorded hook event"
            var hook = "hook time is \(b.hookCount) \(noun)\(b.hookCount == 1 ? "" : "s") × their average"
            if b.preToolHookCount > 0, b.hookSource == "all hook events" {
                hook += " (its separate per-tool-call pre-tool check cost \(Format.millis(b.preToolHookMs)) over \(Format.count(b.preToolHookCount, "call")))"
            }
            parts.append(hook)
        } else {
            parts.append("Claude Code recorded no hook timings for this session")
        }
        var mcp = "MCP initialization is Herdway's separate bench of the servers this project loads, not observed blocking time in this session"
        if b.mcpServersUnmeasured > 0 { mcp += " (\(b.mcpServersUnmeasured) not measured)" }
        parts.append(mcp)
        var text = parts.joined(separator: "; ") + "."
        if b.wallMs > 0 {
            text += " Wall-clock of the session was \(Format.duration(b.wallMs / 1000)) including your own typing and reading."
            // Claude Code writes the hook percentiles and the wall clock independently, and on this Mac one
            // project's hooks total more than its recorded session length. Say so rather than draw it as 100 %.
            // Where the API time was not recorded the verdict above has already said it, in the same breath as
            // the numbers it is comparing; repeating it here made the card state it twice.
            if b.hookTimeExceedsWallClock, b.apiTimeRecorded {
                text += " Hook time here exceeds that wall clock, so the two were recorded for different sessions or the hooks ran concurrently."
            }
        }
        return text
    }
    /// The segments of the bar, in order.
    ///
    /// With no API time the five recorded components summed to the hook time alone, so Hooks filled the whole
    /// bar: the "100 %" the verdict no longer states, still drawn. A sixth segment stands for the part of the
    /// session Claude Code left unaccounted, measured against the length it did record, so the bar's
    /// denominator is the session rather than whichever components happen to be non-zero.
    static func segments(_ b: LatencyBreakdown) -> [(label: String, ms: Double, tint: Color)] {
        var parts: [(String, Double, Color)] = [
            ("API requests", b.apiWithoutRetriesMs, HerdwayTheme.accent),
            ("API retries", b.retryMs, HerdwayTheme.violet),
            ("Tool execution", b.toolMs, Color(light: 0x128F5E, dark: 0x2DC486)),
            ("Hooks", b.hookMs, HerdwayTheme.caution),
        ]
        if !b.apiTimeRecorded, b.wallMs > b.accountedMs {
            parts.append(("Not recorded", b.wallMs - b.accountedMs, Color.secondary.opacity(0.45)))
        }
        return parts.map { (label: $0.0, ms: $0.1, tint: $0.2) }
    }

    /// Whether the bar can be drawn as shares of a whole at all.
    ///
    /// It is a picture of a ratio, so it needs a denominator that means something. With every component
    /// recorded, that is the accounted time. Without the API time it is the session length Claude Code
    /// recorded, with the remainder drawn as unrecorded — for example, 39 ms of hooks against 12.9 s, and the
    /// bar shows it. But when the hook time exceeds that length — such as 10.5 s of hooks against 6.5 s — the two
    /// counters do not describe one run and there is no whole to take shares of: hooks filled the bar and
    /// drew the "100 %" the sentence is no longer allowed to say. Then the durations stand on their own.
    static func barIsMeaningful(_ b: LatencyBreakdown) -> Bool {
        b.apiTimeRecorded || (b.wallMs > b.accountedMs)
    }

    var body: some View {
        let b = breakdown
        let parts = Self.segments(b)
        let activeParts = parts.filter { $0.ms > 0 }
        let total = max(1, parts.reduce(0) { $0 + $1.ms })
        let barShape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 8) {
                    Text("Claude Code timing").font(.herdwaySectionTitle)
                    Spacer(minLength: 8)
                    // Never a bare duration: "0 ms" beside a session Claude Code says lasted 12.9 s is a
                    // number whose label describes nothing that was measured.
                    Text(b.accountedMs > 0 ? "\(Format.duration(b.accountedMs / 1000)) accounted" : "nothing accounted")
                        .font(.herdwayMono)
                        .foregroundStyle(.secondary)
                        .help(b.wallMs > 0 ? "Of a session Claude Code recorded as \(Format.duration(b.wallMs / 1000)) long." : "Claude Code recorded no length for this session.")
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // The three-line provenance paragraph, unchanged in wording, one hover from the header
                    // it belongs to. `LatencyCard.footnote` still builds it, and its tests are untouched.
                    Text("Last session · \(b.when.map { Format.relative($0) } ?? "date not recorded")")
                        .noteHelp(ScreenNote.latencyProvenance(LatencyCard.footnote(b)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if Self.barIsMeaningful(b) && !activeParts.isEmpty {
                GeometryReader { geo in
                    let gap: CGFloat = 1.5
                    let usable = max(0, geo.size.width - gap * CGFloat(max(0, activeParts.count - 1)))
                    HStack(spacing: gap) {
                        ForEach(Array(activeParts.enumerated()), id: \.offset) { _, p in
                            Rectangle()
                                .fill(p.tint)
                                .frame(width: max(3, usable * p.ms / total))
                        }
                    }
                }
                .frame(height: 14)
                .background(HerdwayTheme.inset)
                .clipShape(barShape)
                .overlay {
                    barShape.strokeBorder(HerdwayTheme.border.opacity(0.65), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
            }

            FlowRow(spacing: 12, rowSpacing: 5) {
                ForEach(Array(activeParts.enumerated()), id: \.offset) { _, p in
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(p.tint)
                            .frame(width: 8, height: 8)
                        Text(p.label)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary.opacity(0.88))
                        Text(Self.barIsMeaningful(b)
                             ? "\(Format.duration(p.ms / 1000)) (\(Int((p.ms / total * 100).rounded()))%)"
                             : Format.duration(p.ms / 1000))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(FigureEmphasis.attributed(b.verdict + ".", font: .callout))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            if let retries {
                Text(retries)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(RecordCopy.projectRetriesHelp)
            }
            if b.mcpServersMeasured > 0 {
                Text("Separate MCP bench: \(Format.duration(b.mcpColdStartMs / 1000)) initialization across \(Format.count(b.mcpServersMeasured, "server")); this was not timed in the session and may overlap with other work.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .herdwayCard()
    }
}
