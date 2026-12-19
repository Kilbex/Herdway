import SwiftUI

struct RuntimeView: View {
    @EnvironmentObject private var model: AppModel
    @State private var runtime = RuntimeSnapshot()

    @State private var agent: AgentKind?
    @State private var scope: SessionScope = .all

    private enum SessionScope: String, CaseIterable {
        case all = "All sessions"
        case waiting = "Waiting for you"
        case working = "Working"

        var title: String { HerdwayL10n.string(rawValue) }

        func includes(_ family: LiveFamily) -> Bool {
            switch self {
            case .all: true
            case .waiting: family.parent.callsForYou || family.children.contains(where: \.callsForYou)
            case .working: family.parent.state.isWorking || family.children.contains { $0.state.isWorking }
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Metrics.sectionSpacing) {
                PageHeader(title: SidebarSection.runtime.title, subtitle: sampleDescription,
                           symbol: SidebarSection.runtime.symbol) {
                    LiveLegendButton()
                }
                sessions
                if !runtime.orphans.isEmpty { orphans }
                Divider()
                SectionHeading(title: "Agent processes") {
                    Text("\(Format.count(runtime.processes.count, "process", "processes")) · \(String(format: "%.0f", runtime.totalCPU))% CPU · \(Format.bytes(runtime.totalRSS)) RSS")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if runtime.processes.isEmpty {
                    Text(model.state(.runtime, hasValue: false) == .scanning ? ScanCopy.scanning(.runtime) : "No agent processes detected.").foregroundStyle(.secondary)
                } else {
                    Table(runtime.processes) {
                        // A process id is a name, not a quantity: "60761", never "60,761".
                        TableColumn("PID") { p in Text(verbatim: String(p.pid)).font(.herdwayMono.monospacedDigit()) }.width(60).alignment(.numeric)
                        TableColumn("Agent") { p in if let a = p.agent { AgentBadge(agent: a) } }.width(AgentBadge.columnWidth)
                        TableColumn("Role") { p in
                            HStack(spacing: 4) {
                                if p.depth > 0 { Text(String(repeating: "  ", count: p.depth) + "↳").font(.caption2).foregroundStyle(.secondary) }
                                Text(p.role == .mcpServer ? "MCP" + (p.matchedMCPServer.map { " · \($0)" } ?? "") : p.role.rawValue)
                                    .font(.caption)
                                    .foregroundStyle(p.role == .mcpServer ? HerdwayTheme.signal : p.role == .agent ? Color.primary : Color.secondary)
                            }
                            // How the role was decided, on the cell rather than as a paragraph under the
                            // table. A `TableColumn` is not a `View`, so its header cannot carry a tooltip.
                            .noteHelp(ScreenNote.roleInference)
                        }.width(min: 90, ideal: 160)
                        TableColumn("CPU %") { p in Text(String(format: "%.1f", p.cpuPercent)).font(.herdwayMono.monospacedDigit()).foregroundStyle(p.cpuPercent > 50 ? Color.caution : Color.primary) }.width(60).alignment(.numeric)
                        TableColumn("RSS") { p in Text(Format.bytes(p.rssBytes)).font(.herdwayMono.monospacedDigit()) }.width(80).alignment(.numeric)
                        TableColumn("Uptime") { p in Text(Format.duration(p.elapsedSeconds)).font(.herdwayMono.monospacedDigit()) }.width(70).alignment(.numeric)
                        TableColumn("Command") { p in Text(p.command).font(.herdwayMono).lineLimit(1).truncationMode(.middle).help(p.command) }.width(min: 120, ideal: 500)
                    }
                    // Every process, at its rows' height, inside the page's own scroll: twenty rows and a scroller of
                    // its own trapped the wheel inside the page. The agent badge lays a row out at 25 pt.
                    .tableFitsContent(rows: runtime.processes.count, estimatedRowHeight: 26, sizing: .exact)
                    .tableBleed()
                }

            }
            .pageGutter().padding(.vertical, 22)
            .frame(maxWidth: Metrics.readableWidth)
            .frame(maxWidth: .infinity)
        }
        .background(HerdwayTheme.canvas)
        .onAppear { runtime = model.runtime }
        .onReceive(model.runtimeUpdates) { runtime = $0 }
    }

    private var sampleDescription: String {
        guard let sampledAt = runtime.sampledAt else { return HerdwayL10n.string("Checking for running agents…") }
        let interval = ProcessMonitor.periodicInterval(preferred: model.preferences.runtimeSampleInterval,
                                                       hasAgentProcesses: !runtime.processes.isEmpty)
        return HerdwayL10n.format("Updated %@ · Every %lld s", Format.relative(sampledAt), Int(interval))
    }

    @ViewBuilder
    private var sessions: some View {
        if model.state(.runtime, hasValue: !runtime.liveSessions.isEmpty) == .scanning {
            EmptyHint(title: ScanCopy.scanning(.runtime), detail: "Checking agents and their child processes.",
                      symbol: SidebarSection.runtime.symbol)
        } else if runtime.liveSessions.isEmpty {
            let unlinked = runtime.processes.contains { $0.role == .agent }
            EmptyHint(title: unlinked ? "No session linked yet" : "No agent sessions running",
                      detail: unlinked
                        ? "The agents below haven’t reported a session yet. You can still inspect their processes."
                        : "Start an agent in your terminal to follow its work here.",
                      symbol: SidebarSection.runtime.symbol)
        } else {
            // A matching child keeps its parent and siblings in view, including shared checkouts.
            let families = LiveFamily.group(runtime.liveSessions)
            let visible = families.filter { (agent == nil || $0.parent.agent == agent) && scope.includes($0) }
            let agents = Set(runtime.liveSessions.map(\.agent))
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Picker("Session status", selection: $scope) {
                        ForEach(SessionScope.allCases, id: \.self) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    Spacer(minLength: 0)
                    Picker("Agent", selection: $agent) {
                        Text("All agents").tag(AgentKind?.none)
                        ForEach(AgentKind.allCases.filter { agents.contains($0) || agent == $0 }) {
                            Text($0.displayName).tag(Optional($0))
                        }
                    }
                    .labelsHidden().fixedSize()
                }
                if visible.isEmpty {
                    EmptyHint(title: "No matching sessions", detail: "Other sessions are still running.",
                              symbol: "line.3.horizontal.decrease.circle", actionTitle: "Show all sessions") {
                        agent = nil
                        scope = .all
                    }
                } else {
                    let now = runtime.sampledAt ?? Date()
                    ForEach(visible) { family in
                        LiveSessionCard(session: family.parent, now: now, family: family)
                    }
                }
            }
        }
    }

    private var orphans: some View {
        let processes = runtime.orphans
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label(Format.count(processes.count, "orphaned MCP server process", "orphaned MCP server processes"),
                      systemImage: "exclamationmark.triangle")
                    .font(.herdwaySectionTitle).foregroundStyle(HerdwayTheme.signal)
                Text(Format.bytes(runtime.orphanRSS)).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                FixButtons(fixes: [FixAction(label: "Quit all", kind: .terminateProcesses(pids: processes.map(\.pid), commands: processes.map(\.command)), destructive: true)])
            }
            // Whole-machine checks run less often than the active process sampler.
            if let at = runtime.orphansSampledAt {
                Text("Last full check \(Format.relative(at))")
                    .font(.caption).foregroundStyle(.secondary)
                    .help("Agent processes are read every \(Int(model.preferences.runtimeSampleInterval)) s while active. With none running, Herdway samples every \(Int(ProcessMonitor.periodicInterval(preferred: model.preferences.runtimeSampleInterval, hasAgentProcesses: false))) s. Each full pass can find an orphan.")
            }
            NoteText(note: ScreenNote.orphanExplanation)
            ForEach(processes) { process in
                Divider()
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            if let agent = process.agent { AgentBadge(agent: agent) }
                            Text(process.matchedMCPServer ?? "Unmatched MCP process").font(.callout.weight(.medium)).lineLimit(1)
                            Text(verbatim: "PID \(process.pid)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text(process.command).font(.herdwayMono).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).help(process.command)
                    }
                    Spacer(minLength: 8)
                    Text("\(Format.bytes(process.rssBytes)) · up \(Format.duration(process.elapsedSeconds))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    FixButtons(fixes: [FixAction(label: "Quit", kind: .terminateProcess(pid: process.pid, command: process.command), destructive: true)])
                }
            }
        }
        .herdwayCard()
    }
}

struct LiveSessionCard: View {
    @EnvironmentObject private var model: AppModel
    let session: LiveSession
    var now: Date = Date()
    var family: LiveFamily? = nil

    var body: some View {
        let room = model.roomElsewhere(for: session)
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 24) {
                    identity(room: room)
                        .frame(minWidth: 320, idealWidth: 340, maxWidth: .infinity, alignment: .leading)
                    context.frame(width: 260)
                }
                VStack(alignment: .leading, spacing: 10) {
                    identity(room: room)
                    context
                }
            }
            if let family, family.overlap > 1 || !family.children.isEmpty {
                Divider()
                LiveFamilyDetails(family: family, showJump: true)
            }
        }
        .herdwayCard()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(RoomElsewhere.spoken(ending: LiveStateCopy.spoken(session, now: now), room: room))
    }

    private func identity(room: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                AgentBadge(agent: session.agent).fixedSize()
                Text(session.name).font(.herdwaySectionTitle).lineLimit(2)
                    .multilineTextAlignment(.leading).help(session.name)
                Spacer(minLength: 0)
                LiveJumpButton(session: session, prominent: session.callsForYou)
            }
            LiveStateWithRoom(state: session.state, now: now, room: room)
            if let recap = session.shownRecap { LiveRecapLine(recap: recap, now: now) }
            if let path = projectPath {
                Text(path).font(.herdwayMono).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(path).textSelection(.enabled)
            }
            HStack(spacing: 6) {
                FlowRow(spacing: 10, rowSpacing: 4) {
                    if let modelName = session.model { Text(Pricing.displayName(modelName)).fontWeight(.medium) }
                    if let usage = session.usage { Text("\(Format.tokens(usage.total)) tokens") }
                    if let cost = session.costEstimate, model.preferences.showEstimatedCosts {
                        Text("Est. \(Format.usd(cost))")
                    }
                    if let start = session.startedAt { Text("Up \(Format.duration(max(0, now.timeIntervalSince(start))))") }
                    if let pid = session.pid { Text(verbatim: "PID \(pid)") }
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if let path = session.transcriptPath {
                    Button { model.reveal(path) } label: {
                        Label("Reveal transcript", systemImage: "doc.text.magnifyingglass")
                            .labelStyle(.iconOnly).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.borderless).foregroundStyle(HerdwayTheme.accentText)
                    .help("Reveal transcript").accessibilityLabel("Reveal transcript")
                }
            }
        }
    }

    private var projectPath: String? {
        if let association = session.projectAssociation {
            return association.path.map(FS.abbreviate) ?? association.label
        }
        return session.cwd.isEmpty ? nil : FS.abbreviate(session.cwd)
    }

    @ViewBuilder
    private var context: some View {
        if let used = session.contextTokens, used > 0, let window = session.contextWindow, window > 0 {
            let proportion = Double(used) / Double(window)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Context").font(.callout.weight(.medium))
                    Text("\(Format.tokens(used)) / \(Format.tokens(window))")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(Format.percent(proportion)).font(.callout.weight(.semibold).monospacedDigit())
                }
                UsageBar(value: proportion, tint: session.agent.tint)
                if session.contextJustCompacted {
                    Text("Just compacted").font(.caption).foregroundStyle(.secondary)
                        .help("The agent compacted this thread. This is the history it kept before the next turn.")
                }
                if session.contextSeries.count >= 2 {
                    ContextSparkline(points: session.contextSeries, window: window, tint: session.agent.tint,
                                     breaks: Self.contextBreaks(in: session.contextSeries))
                    Text("\(session.contextSeries.count) \(session.agent == .codex ? "turns" : "requests")"
                         + (session.contextSeriesFromTail ? ", recent history" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                        .help(session.contextSeriesFromTail
                              ? "Each point shows context sent with one \(session.agent == .codex ? "turn" : "request"), oldest first. Earlier readings may be outside the transcript or no longer retained."
                              : "Each point shows context sent with one \(session.agent == .codex ? "turn" : "request"), oldest first, from the start of the session.")
                }
            }
        } else {
            Text("Context unavailable").font(.caption).foregroundStyle(.secondary)
                .noteHelp(ScreenNote.contextUnknown)
        }
    }

    /// Where the vendor's counter restarted, as indices into the series.
    ///
    /// A fall is the only signal either agent gives: Claude drops the counter when the session is compacted
    /// or a `/model` switch resets the cached prefix, and Codex reports the history it kept after a
    /// compaction, which is smaller than the turn before it. It is not a noisy signal — 13 falls in this
    /// Mac's 49,545 consecutive Claude request pairs, the smallest of them 3,812 tokens — so every one of
    /// them is drawn as a break rather than as a session that shrank.
    ///
    /// `nonisolated` because a `static func` on a `View` is `@MainActor` otherwise, and a test that calls one
    /// off the main actor traps in `dispatch_assert_queue`.
    nonisolated static func contextBreaks(in points: [Int]) -> Set<Int> {
        Set(points.indices.dropFirst().filter { points[$0] < points[$0 - 1] })
    }
}


struct LiveFamilyDetails: View {
    let family: LiveFamily
    var showJump = false
    @State private var expanded = false
    var body: some View {
        if family.overlap > 1 {
            Label("\(family.overlap) active sessions in this checkout", systemImage: "folder").font(.caption).foregroundStyle(.secondary)
        }
        if !family.children.isEmpty {
            DisclosureGroup(family.badge, isExpanded: $expanded) {
                ForEach(family.children) { child in
                    HStack(spacing: 8) {
                        Text(child.shortName).lineLimit(1).help(child.name)
                        Spacer()
                        Label(LiveStateCopy.label(child.state), systemImage: child.state.symbol)
                            .foregroundStyle(child.state.tint)
                        if showJump { LiveJumpButton(session: child, prominent: child.callsForYou) }
                    }
                }
            }.font(.caption)
        }
    }
}
