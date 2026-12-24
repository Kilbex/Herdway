import AppKit
import SwiftUI
import MemoPierKit

struct ProjectMemoryCard: View {
    let path: String
    let exists: Bool
    var sessions: [SessionRecord] = []
    let installedAgents: [AgentHost]
    var scanID: Date?
    var scanRevision: Int
    @State private var refreshToken = UUID()
    var onConfigurationChanged: () -> Void
    @State private var followError: String?
    @State private var client: ProjectMemoryClient
    @State private var snapshot: ProjectMemorySnapshot?
    @State private var busy = false
    @State private var error: String?
    @State private var browsing: Bool
    @State private var confirmingEnable = false
    @State private var confirmingDisable = false
    @State private var sheet: MemorySheet?
    @State private var notice: String?
    @State private var refreshID = 0
    private enum MemorySheet: String, Identifiable {
        case connection, recovery, importClaude, sources, review
        var id: String { rawValue }
    }

    init(path: String, exists: Bool, client: ProjectMemoryClient = ProjectMemoryClient(), initiallyExpanded: Bool = false, sessions: [SessionRecord] = [], scanID: Date? = nil, scanRevision: Int = 0, installedAgents: [AgentHost] = AgentHost.allCases, onConfigurationChanged: @escaping () -> Void = {}) {
        self.installedAgents = installedAgents
        self.path = path; self.exists = exists; self.sessions = sessions; self.scanID = scanID; self.scanRevision = scanRevision; self.onConfigurationChanged = onConfigurationChanged
        _client = State(initialValue: client)
        _browsing = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            memoryDetailsColumn
            Divider()
            FolderWorkNotesView(revision: scanRevision, path: path, client: client)

            if let snapshot, snapshot.usable {
                Divider()
                ProjectMemoryActivityView(records: sessions, sinceByAgent: snapshot.deliverySince, path: path, client: client, revision: refreshID)
            }

            if browsing && snapshot?.usable == true {
                Divider()
                ProjectMemoryBrowser(path: path, client: client, refreshID: refreshID)
            }
        }
        .herdwayCard(padding: 14)
        .accessibilityIdentifier("project-memory-card")
        .task(id: "\(path)|\(scanID?.timeIntervalSince1970 ?? 0)|\(scanRevision)") { await refresh() }
        .confirmationDialog("Enable Project Memory?", isPresented: $confirmingEnable, titleVisibility: .visible) {
            Button("Enable") { Task { await enable(true) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Create a shared memory store in this repository's Git metadata, or a hidden .memopier folder outside Git. Linked worktrees share it automatically. Connected agents can save and recall memories. Agent setup is a separate step.")
        }
        .confirmationDialog("Disable Project Memory?", isPresented: $confirmingDisable, titleVisibility: .visible) {
            Button("Disable", role: .destructive) { Task { await enable(false) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Stops new memory reads and writes. Stored memories are kept. Context already sent to an agent remains in that session.")
        }
        .sheet(item: $sheet, onDismiss: { Task { await refresh() } }) { selection in
            switch selection {
            case .connection: ProjectMemorySetupView(path: path, client: client, installedAgents: installedAgents)
            case .recovery: ProjectMemoryRecoveryView(path: path, client: client)
            case .importClaude: ProjectMemoryImportView(path: path, client: client)
            case .sources: ProjectMemorySettingsView(path: path, client: client, onSaved: onConfigurationChanged)
            case .review: ProjectMemoryReviewView(path: path, client: client)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            SuiteBadge(project: .memoPier, suffix: "Project memory")
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let snapshot {
                Label(snapshot.enabled ? "Enabled" : "Disabled",
                      systemImage: snapshot.enabled ? "checkmark.circle" : "pause.circle")
                    .foregroundStyle(snapshot.enabled ? HerdwayTheme.positive : Color.secondary)
                    .font(.callout.weight(.medium))
            } else if error == nil {
                Text("Checking…").font(.callout).foregroundStyle(.secondary)
            }
            if busy { ProgressView().controlSize(.small) }
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .controlSize(.small)
                .foregroundStyle(.secondary)
                .disabled(busy)
                .help("Refresh memory and connection status")
        }
    }

    private var memoryDetailsColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let snapshot, let project = snapshot.project {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Agent connections")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    FlowRow(spacing: 14, rowSpacing: 6) {
                        agentConnections(snapshot.agents)
                    }
                    if snapshot.agents.contains(where: { $0.configuration == "disabled" }) {
                        Label(Self.disabledClaudeGuidance, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.caution)
                            .textSelection(.enabled)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(HerdwayTheme.caution.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                                    .strokeBorder(HerdwayTheme.caution.opacity(0.28), lineWidth: 0.75)
                            }
                    }
                }

                if snapshot.enabled && !snapshot.usable {
                    Label("Memory is unavailable at its registered location. Use Recover Memory to reconnect a moved folder or restore a backup.",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.caution)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 6) {
                    Image(systemName: "internaldrive")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text("Stored in \(FS.abbreviate(project.store))")
                        .font(.herdwayMono)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(project.store)
                        .textSelection(.enabled)
                }
            } else if snapshot != nil {
                Text("Enable memory to share decisions and lessons across agents. Memories stay in Git metadata or a hidden .memopier folder outside Git.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let project = snapshot?.project, snapshot?.usable == true {
                if !(project.includes ?? []).isEmpty {
                    HStack(spacing: 8) {
                        Text("Included memory: " + (snapshot?.included ?? []).map { ($0["name"]?.string ?? "Unknown project") + ($0["readable"] == .bool(true) ? "" : " (unavailable)") }.joined(separator: ", "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Edit…") { sheet = .sources }
                            .buttonStyle(.inlineLink)
                            .font(.caption.weight(.medium))
                    }
                }
                if let follow = project.claudeFollow {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Following " + Format.count(follow.folders.count, "Claude note folder"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Change…") { sheet = .sources }
                                .buttonStyle(.inlineLink)
                                .font(.caption.weight(.medium))
                        }
                        if let report = follow.lastReport {
                            Text(ClaudeFollowRunner.summary(report, since: report["since"]?.number))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ForEach(rejectedNotes(report)) { item in
                                Text(FS.abbreviate(item.file) + " · " + item.reason)
                                    .font(.caption)
                                    .foregroundStyle(.caution)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }

            if let followError {
                Text(followError).font(.caption).foregroundStyle(.critical)
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if snapshot?.enabled == true {
                Text("Connected agents can recall memories in new sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            FlowRow(spacing: 8, rowSpacing: 6) {
                if snapshot?.enabled == true {
                    Button(browsing ? "Hide memories" : "View memories", systemImage: "list.bullet") { browsing.toggle() }
                        .buttonStyle(.bordered)
                        .disabled(snapshot?.usable != true)
                } else {
                    Button("Enable Project Memory…") { confirmingEnable = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(!exists || snapshot == nil)
                }
                memoryOptions
            }
            .controlSize(.small)
            .disabled(busy)

            if snapshot?.enabled == true {
                DisclosureGroup("Startup context (optional)") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Review memories before adding them to future session starts. Nothing is promoted automatically.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Review memories (\(snapshot?.reviewCount ?? 0))…") { sheet = .review }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(snapshot?.usable != true)
                    }
                    .padding(.top, 5)
                }
                .font(.caption.weight(.medium))
            }
        }
    }

    private var memoryOptions: some View {
        Menu("Memory options", systemImage: "ellipsis.circle") {
            if snapshot?.usable == true {
                Button("Import from Claude Code…") { sheet = .importClaude }
                Button("Memory sources…") { sheet = .sources }
            }
            Button("Connect agents…") { sheet = .connection }
            Button("Recover Memory…") { sheet = .recovery }
            if snapshot?.project?.initialized == true {
                Button("Export backup…") { Task { await exportBackup() } }
            }
            if snapshot?.enabled == true {
                Divider()
                Button("Disable…", role: .destructive) { confirmingDisable = true }
            }
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Connections, sources, recovery and backups")
    }

    @ViewBuilder private func agentConnections(_ agents: [MemoPierKit.AgentStatus]) -> some View {
        ForEach(agents, id: \.id) { agent in
            let tint = agentPillTint(agent.state)
            let symbol = agent.state == "connected" ? "checkmark.circle.fill"
                : (agent.state == "disabled" || agent.state == "conflict") ? "exclamationmark.circle" : "circle.dotted"
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(tint)
                Text("\(agent.agent.displayName)\(agent.client.map { " · " + String($0.prefix(80)) } ?? "") · \(label(agent.state))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
            .help(agent.configuration == "disabled"
                  ? Self.disabledClaudeGuidance
                  : agent.state == "connected"
                  ? "Handshake verified with this Herdway version and configuration. This does not mean an agent is currently running or used a memory correctly."
                  : "Connect the agent, start a new session in this project, then Refresh. Configuration: \(agent.configuration).")
        }
    }

    private func agentPillTint(_ state: String) -> Color {
        switch state {
        case "connected": HerdwayTheme.positive
        case "disabled", "conflict": HerdwayTheme.caution
        case "unavailable": HerdwayTheme.critical
        default: Color.secondary
        }
    }

    static let disabledClaudeGuidance = "Disabled in Claude Code for this project. Run /mcp enable memopier there."

    private func rejectedNotes(_ report: MemoryJSON) -> [ClaudeRejectedNote] {
        (report["items"]?.array ?? []).filter { $0["outcome"] == .string("rejected") }.map {
            ClaudeRejectedNote(file: $0["file"]?.string ?? "Unknown file", reason: $0["reason"]?.string ?? "Rejected")
        }
    }
    private func label(_ state: String) -> String {
        switch state {
        case "connected": "Connected"
        case "disabled": "Disabled"
        case "unavailable": "Unavailable"
        case "conflict": "Needs attention"
        default: "Pending"
        }
    }

    private func refresh() async {
        let token = UUID(); refreshToken = token
        busy = true; error = nil; notice = nil
        defer { if refreshToken == token { busy = false } }
        do {
            let value = try await client.snapshot(path: path)
            let following = if let id = value.project?.id { await ClaudeFollowRunner.shared.result(project: id)?.error } else { nil as String? }
            guard !Task.isCancelled, refreshToken == token else { return }
            snapshot = value
            followError = following
            refreshID += 1
            if !value.usable { browsing = false }
        } catch { if !Task.isCancelled, refreshToken == token { self.error = error.localizedDescription } }
    }

    private func enable(_ enabled: Bool) async {
        let token = UUID(); refreshToken = token
        busy = true; error = nil; notice = nil
        defer { if refreshToken == token { busy = false } }
        do {
            let value = try await client.setEnabled(path: path, enabled: enabled)
            guard refreshToken == token else { return }
            snapshot = value
            browsing = enabled && value.usable
            onConfigurationChanged()
        } catch { if refreshToken == token { self.error = error.localizedDescription } }
    }

    private func exportBackup() async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Project-Memory-\(UUID().uuidString.prefix(8)).sqlite"
        panel.message = "Export all memories, revisions and evidence to a new SQLite backup. Existing files cannot be overwritten."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let token = UUID(); refreshToken = token
        busy = true; error = nil; notice = nil
        defer { if refreshToken == token { busy = false } }
        do {
            let backup = try await client.exportMemory(path: path, destination: destination)
            guard refreshToken == token else { return }
            notice = "Exported \(Format.count(backup.records, "memory", "memories")) and \(Format.count(backup.revisions, "revision")) to \(destination.path)."
        }
        catch { if refreshToken == token { self.error = error.localizedDescription } }
    }
}
