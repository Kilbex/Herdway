import AppKit
import MemoPierKit
import SwiftUI

struct WorkNotesConnectionStep: Sendable {
    var agent: AgentHost
    var plan: MemoryConnectionPlan?
    var message: String
}

extension ProjectMemoryClient {
    func globalWorkNotesStatus() throws -> MemoryJSON { try manager().workNotesStatus() }
    func globalAgentStatuses() throws -> [GlobalAgentStatus] { try manager().globalAgentStatuses(binary: helperPath()) }
    func globalWorkNotesPreview(agents: [AgentHost] = AgentHost.allCases) -> [WorkNotesConnectionStep] {
        let statuses = (try? globalAgentStatuses()) ?? []
        return agents.map { agent in
            do {
                if let status = statuses.first(where: { $0.agent == agent }),
                   status.state == "needs_attention", !status.repairable, let problem = status.problem {
                    return .init(agent: agent, message: problem)
                }
                if let status = statuses.first(where: { $0.agent == agent }), status.state != "needs_attention", status.configuration == "configured",
                   (["configured", "not_required"].contains(status.hookState) || (agent == .codex && status.hookState == "absent")) {
                    return .init(agent: agent, message: "Connection settings are usable. Existing settings will be kept.")
                }
                let plan = try manager().previewConnection(agent: agent, binary: helperPath(), digestHook: agent != .claudeCode)
                return .init(agent: agent, plan: plan, message: plan.preview)
            } catch { return .init(agent: agent, message: "Could not prepare this connection: " + error.localizedDescription) }
        }
    }
    func setGlobalWorkNotes(_ enabled: Bool) throws {
        try manager().setGlobalWorkNotes(enabled)
        scopeCache.invalidate()
        invalidateDerivedCaches()
    }
    func excludeWorkNotes(path: String, excluded: Bool) throws {
        try manager().excludeWorkNotes(root: path, excluded: excluded)
        scopeCache.invalidate()
        invalidateDerivedCaches()
    }
    func workNotesExcluded(path: String) throws -> Bool { try manager().workNotesExcluded(root: path) }
    func folderWorkNotes(path: String) throws -> MemoryJSON { try manager().workNoteRootStatus(path) }
}

struct GlobalWorkNotesView: View {
    @EnvironmentObject private var model: AppModel
    @State private var enabled = false
    @State private var showingSetup = false
    @State private var error: String?
    @State private var statuses: [GlobalAgentStatus] = []
    @State private var busy = false
    @State private var loadToken = UUID()
    @State private var connection: ConnectionSelection?
    private let client: ProjectMemoryClient
    private let installedOverride: [AgentHost]?
    private struct ConnectionSelection: Identifiable {
        let agent: AgentHost
        var id: String { agent.rawValue }
    }
    init(client: ProjectMemoryClient = ProjectMemoryClient(), installedAgents: [AgentHost]? = nil) {
        self.client = client; installedOverride = installedAgents
    }
    private var installed: [AgentHost] {
        installedOverride ?? AgentHost.allCases.filter { model.inventory.agentStatus($0.herdwayAgent)?.isInstalled == true }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Let each agent read how the last session in a folder ended", isOn: Binding(get: { enabled }, set: { value in
                if value { showingSetup = true } else { Task { await turnOff() } }
            }))
                .accessibilityIdentifier("global-work-notes-toggle")
                .disabled(busy)
            Text("Quotes from your agents’ own records, kept on this Mac for 14 days, outside your projects.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Herdway must be running. Herdway reads local Claude Code, Codex, and Antigravity sessions.")
                .font(.caption).foregroundStyle(.secondary)
            if enabled {
                ForEach(statuses.filter { installed.contains($0.agent) }, id: \.agent) { status in
                    connectionRow(status)
                    if status.state == "needs_attention", !status.repairable, let problem = status.problem {
                        Text(problem).font(.caption).foregroundStyle(.caution)
                    }
                    if let reason = status.readUnavailableReason {
                        Text(reason).font(.caption).foregroundStyle(.caution)
                    }
                }
                HStack {
                    Button("Recheck", systemImage: "arrow.clockwise") { Task { await load() } }
                        .accessibilityIdentifier("work-notes-recheck")
                        .help("Read connection settings and observed activity without changing settings")
                    if busy { ProgressView().controlSize(.small) }
                }.controlSize(.small).disabled(busy)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.critical) }
        }
        .task(id: installed) { await load() }
        .sheet(isPresented: $showingSetup, onDismiss: { Task { await load() } }) { WorkNotesSetupView(client: client) }
        .sheet(item: $connection, onDismiss: { Task { await load() } }) { selection in
            ProjectMemorySetupView(path: "", client: client, installedAgents: [selection.agent], autoPreview: true)
        }
    }
    private func connectionRow(_ status: GlobalAgentStatus) -> some View {
        HStack(alignment: .top, spacing: 12) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    if status.repairable, let problem = status.problem { Text(problem).foregroundStyle(.caution) }
                    Text("Startup hook: " + Self.hookLabel(status.hookState, agent: status.agent))
                    if let client = status.client {
                        Text("Observed client: " + client + (status.clientVersion.map { " " + $0 } ?? ""))
                    }
                    if let at = status.lastRead ?? status.lastSeen {
                        Text(Date(timeIntervalSince1970: at).formatted(date: .abbreviated, time: .shortened))
                    }
                    if let file = status.configurationSource { Text(FS.abbreviate(file)).textSelection(.enabled) }
                    Text("Saved settings do not prove a connection. Restart the agent after changes, then Recheck.")
                }.font(.caption).foregroundStyle(.secondary).padding(.top, 4)
            } label: {
                Text(status.agent.displayName + " · " + Self.statusLabel(status.state))
                    .font(.callout)
            }
            Spacer(minLength: 0)
            if status.repairable {
                Button(status.configuration == "absent" ? "Connect…" : "Repair…") {
                    connection = ConnectionSelection(agent: status.agent)
                }
                .accessibilityLabel((status.configuration == "absent" ? "Connect " : "Repair ") + status.agent.displayName)
            } else if status.state == "needs_attention", let file = status.configurationSource,
                      FileManager.default.fileExists(atPath: file) {
                Button("Open settings") { NSWorkspace.shared.open(URL(fileURLWithPath: file)) }
                    .accessibilityLabel("Open " + status.agent.displayName + " settings")
            }
        }.controlSize(.small).disabled(busy)
    }
    static func statusLabel(_ state: String) -> String {
        switch state {
        case "settings_saved": "Settings saved"
        case "connection_observed": "Connection observed"
        case "report_read": "Report read"
        case "needs_attention": "Needs attention"
        default: "Not connected"
        }
    }
    static func hookLabel(_ state: String, agent: AgentHost? = nil) -> String {
        if agent == .codex, state == "absent" {
            return "not installed (optional for Work Notes; needed for /clear or Project Memory digest)"
        }
        return switch state {
        case "not_required": "not required"
        case "configured": "settings saved"
        case "disabled": "disabled"
        case "invalid": "invalid settings"
        case "unusable": "helper unavailable"
        default: "not installed"
        }
    }
    private func load() async {
        let token = UUID(); loadToken = token; busy = true; error = nil
        defer { if loadToken == token { busy = false } }
        do {
            let value = try await client.workNotesEnabled()
            let rows = try await client.globalAgentStatuses()
            guard !Task.isCancelled, loadToken == token else { return }
            // Loading an already-enabled setting must not open the confirmation sheet.
            if value != enabled { enabled = value }
            statuses = rows
        } catch { if !Task.isCancelled, loadToken == token { self.error = error.localizedDescription } }
    }
    private func turnOff() async {
        let token = UUID(); loadToken = token; busy = true; error = nil
        defer { if loadToken == token { busy = false } }
        do {
            try await client.setGlobalWorkNotes(false)
            guard loadToken == token else { return }
            enabled = false
            model.workNotesSettingChanged(enabled: false)
            await WorkNoteRunner.shared.settingsChanged(client: client)
        }
        catch { if loadToken == token { self.error = error.localizedDescription } }
    }
}

struct WorkNotesSetupView: View {
    let client: ProjectMemoryClient
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var plans: [WorkNotesConnectionStep] = []
    @State private var login = true
    @State private var busy = false
    @State private var loaded = false
    @State private var applied = false
    @State private var error: String?
    @State private var steps: [String] = []
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SuiteBadge(project: .memoPier, suffix: "CROSS-AGENT WORK NOTES")
            Text("Carry work between your agents").font(.herdwayPageTitle).tracking(-0.4)
            Text("Let your connected agents read earlier session reports. Notes quote their records; check the files before relying on them. You can exclude folders or clear notes later.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. Keep work notes on this Mac for 14 days, outside your projects (up to 20 per folder).")
                    Text("2. Add any missing connections for your agents:")
                    ForEach(plans.indices, id: \.self) { index in
                        Text(plans[index].agent.displayName).font(.herdwaySectionTitle)
                        if let plan = plans[index].plan {
                            Text("Add MemoPier to this agent’s settings.").font(.callout)
                            DisclosureGroup("View exact connection changes") {
                                Text(plan.preview).font(.herdwayMono).textSelection(.enabled)
                                    .herdwayWell(radius: Metrics.tileRadius, padding: 10)
                                ForEach(plan.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                            }
                        } else {
                            Text(plans[index].message).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("3. Open Herdway at login", isOn: $login)
                    Text("Herdway writes the notes while it runs. Restart your agents after connecting; Codex may ask you to trust the startup hook.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(steps, id: \.self) { Text($0).font(.callout) }
                    if let error { Text(error).foregroundStyle(.critical).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if busy || !loaded { ProgressView().controlSize(.small) }
                Spacer()
                Button(applied ? "Done" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Turn on") { Task { await apply() } }.buttonStyle(.borderedProminent)
                    .disabled(!loaded || busy || applied)
            }.disabled(busy)
        }
        .padding(24).frame(width: 700, height: 560).background(HerdwayTheme.canvas).interactiveDismissDisabled(busy)
        .task {
            let installed = AgentHost.allCases.filter { model.inventory.agentStatus($0.herdwayAgent)?.isInstalled == true }
            plans = await client.globalWorkNotesPreview(agents: installed)
            loaded = true
        }
    }
    private func apply() async {
        busy = true; error = nil; steps = []
        defer { busy = false }
        // The checkbox is an explicit choice even when unchecked. Remember it before turning notes on,
        // so the availability tick cannot re-enable login while the connection steps are applying.
        model.availability.ownerChoseLogin()
        do {
            try await client.setGlobalWorkNotes(true)
            model.workNotesSettingChanged(enabled: true)
            steps.append("Work notes are on.")
        }
        catch { self.error = "Work-note switch: " + error.localizedDescription; return }
        for step in plans {
            guard let plan = step.plan else { steps.append("\(step.agent.rawValue): " + step.message); continue }
            do { if plan.hasChanges { _ = try await client.applyConnection(plan) }; steps.append("\(plan.agent.rawValue): connection settings saved.") }
            catch { steps.append("\(plan.agent.rawValue): " + error.localizedDescription) }
        }
        if login {
            model.setLoginItem(true)
            steps.append(model.loginItemMessage ?? LoginItemCopy.line(model.loginItemState))
        }
        await WorkNoteRunner.shared.settingsChanged(client: client)
        model.memoryDidSync()
        applied = true
    }
}

struct WorkNotesSuggestion: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("herdway.workNotes.offerDismissed") private var dismissed = false
    @State private var undecided = false
    @State private var showingSetup = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if Self.shouldOffer(decisionMade: !undecided, dismissed: dismissed, installedCount: installedCount, hasRecentSwitch: candidate != nil) {
                VStack(alignment: .leading, spacing: 10) {
                    SuiteBadge(project: .memoPier, suffix: "WORK NOTES")
                    Text("Let each agent read how the last session in a folder ended. Work notes stay on this Mac, and Herdway keeps them ready while it runs.")
                        .font(.callout)
                    HStack(spacing: 8) {
                        Button("Turn on") { showingSetup = true }.buttonStyle(.borderedProminent).controlSize(.small)
                        Button("Not now") { dismissed = true }.buttonStyle(.bordered).controlSize(.small)
                    }
                }.padding(14).modifier(WorkspaceSurface(radius: Metrics.cardRadius))
            }
        }
        .task(id: model.memoryRevision) {
            let made = (try? await model.projectMemoryClient.globalWorkNotesStatus()["decision_made"]?.bool)
            guard !Task.isCancelled else { return }
            undecided = made == false
        }
        .sheet(isPresented: $showingSetup) { WorkNotesSetupView(client: model.projectMemoryClient) }
    }
    static func shouldOffer(decisionMade: Bool, dismissed: Bool, installedCount: Int, hasRecentSwitch: @autoclosure () -> Bool) -> Bool {
        !decisionMade && !dismissed && (installedCount >= 2 || hasRecentSwitch())
    }
    private var installedCount: Int {
        AgentHost.allCases.filter { model.inventory.agentStatus($0.herdwayAgent)?.isInstalled == true }.count
    }
    private var candidate: (SessionRecord, SessionRecord)? {
        let sources = model.sessionState.snapshot.presentation.pickupSources
        guard let receiving = model.sessions.sessions.filter({ sources[$0.id] != nil }).max(by: { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }),
              let source = sources[receiving.id], let at = source.lastTurnEnding?.at,
              let started = receiving.startedAt, at <= started, Date().timeIntervalSince(at) <= 86400 else { return nil }
        return (receiving, source)
    }
}

struct FolderWorkNotesView: View {
    var revision = 0
    let path: String
    let client: ProjectMemoryClient
    @State private var info: MemoryJSON?
    @State private var excluded = false
    @State private var preview = false
    @State private var clearing = false
    @State private var error: String?
    @State private var settingsExpanded = false
    @State private var busy = false
    @State private var mutating = false
    @State private var loadToken = UUID()
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let info {
                DisclosureGroup(isExpanded: $settingsExpanded) {
                    settings.padding(.top, 8)
                } label: {
                    HStack(spacing: 8) {
                        Label("Work notes for this folder", systemImage: "note.text")
                            .font(.callout.weight(.medium))
                        Spacer(minLength: 4)
                        Text("\(info["notes"]?.array?.count ?? 0) · " + (info["on"] == .bool(true) ? "On" : "Off"))
                            .font(.herdwayMono).foregroundStyle(.secondary)
                            .accessibilityLabel("\(info["notes"]?.array?.count ?? 0) work notes, " + (info["on"] == .bool(true) ? "on for this folder" : "off for this folder"))
                            .accessibilityIdentifier("work-notes-status")
                    }
                }
                .tint(HerdwayTheme.accentText)
                if let at = info["last_written"]?.number {
                    Text("Last written " + Format.relative(Date(timeIntervalSince1970: at)) + (info["last_read"]?.number.map { " · " + (info["last_read_actor"]?.string.flatMap(AgentHost.init(rawValue:))?.displayName ?? "Agent") + " read one " + Format.relative(Date(timeIntervalSince1970: $0)) } ?? ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.critical) }
        }.task(id: path + ":" + String(revision)) { await load() }
        .sheet(isPresented: $preview) { ProjectWorkNotePreviewView(path: path, client: client) }
        .confirmationDialog("Clear work notes for this folder?", isPresented: $clearing) {
            Button("Clear notes", role: .destructive) { Task { await clearNotes() } }
        }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Don’t keep notes for this folder", isOn: Binding(get: { excluded }, set: { value in
                guard !busy else { return }
                Task { await setExcluded(value) }
            }))
            .disabled(busy)
            HStack {
                Button("What the next agent gets…") { preview = true }
                    .accessibilityLabel("What the next agent gets…")
                Button("Clear notes…", role: .destructive) { clearing = true }
                    .accessibilityLabel("Clear notes…")
                    .disabled(busy)
            }
            .controlSize(.small)
        }
    }
    private func fetch(path targetPath: String) async throws -> (info: MemoryJSON, excluded: Bool, failure: String?) {
        let value = try await client.folderWorkNotes(path: targetPath)
        let excluded = try await client.workNotesExcluded(path: targetPath)
        let failure = await WorkNoteRunner.shared.result(project: value["key"]?.string ?? "")?.error
        return (value, excluded, failure)
    }
    private func load() async {
        let token = UUID(); loadToken = token; busy = true
        defer { if loadToken == token { busy = false } }
        let targetPath = path
        do {
            let state = try await fetch(path: targetPath)
            guard !Task.isCancelled, loadToken == token else { return }
            info = state.info; excluded = state.excluded; error = state.failure
        }
        catch { if !Task.isCancelled, loadToken == token { info = nil; self.error = error.localizedDescription } }
    }
    private func setExcluded(_ value: Bool) async {
        guard !mutating else { return }
        let token = UUID(); loadToken = token; busy = true; mutating = true; error = nil
        defer {
            mutating = false
            if loadToken == token { busy = false }
        }
        let targetPath = path
        do {
            try await client.excludeWorkNotes(path: targetPath, excluded: value)
            guard !Task.isCancelled, loadToken == token else { return }
            let state = try await fetch(path: targetPath)
            guard !Task.isCancelled, loadToken == token else { return }
            info = state.info; excluded = state.excluded; error = state.failure
        }
        catch { if !Task.isCancelled, loadToken == token { self.error = error.localizedDescription } }
    }
    private func clearNotes() async {
        guard !mutating else { return }
        let token = UUID(); loadToken = token; busy = true; mutating = true; error = nil
        defer {
            mutating = false
            if loadToken == token { busy = false }
        }
        let targetPath = path
        do {
            try await client.clearWorkNotes(path: targetPath)
            guard !Task.isCancelled, loadToken == token else { return }
            let state = try await fetch(path: targetPath)
            guard !Task.isCancelled, loadToken == token else { return }
            info = state.info; excluded = state.excluded; error = state.failure
        }
        catch { if !Task.isCancelled, loadToken == token { self.error = error.localizedDescription } }
    }
}
