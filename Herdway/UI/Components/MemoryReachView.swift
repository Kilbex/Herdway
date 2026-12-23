import AppKit
import MemoPierKit
import SwiftUI
import UniformTypeIdentifiers

struct MemoryReachView: View {
    let records: [SessionRecord]
    let client: ProjectMemoryClient
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var days = 14
    @State private var reach: MemoryReach?
    @State private var enabling: MemoryReachRow?
    @State private var loading = false
    @State private var exporting = false
    @State private var error: String?
    @State private var reloadRevision = 0
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    SuiteBadge(project: .memoPier, suffix: "Memory reach")
                    Text("Memory reach")
                        .font(.herdwayPageTitle)
                        .tracking(-0.5)
                }
                Spacer()
                Picker("Window", selection: $days) {
                    Text("14 days").tag(14)
                    Text("30 days").tag(30)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 160)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                if let reach {
                    let showsAntigravity = reach.rows.contains { $0.antigravity > 0 }
                    VStack(alignment: .leading, spacing: 5) {
                        Text(FigureEmphasis.attributed(
                            "Today’s settings cover \(reach.reached) of \(reach.total) recent ordinary sessions. Tools seen in \(reach.toolsSeen).",
                            font: .callout
                        ))
                        .font(.callout)
                        Text(FigureEmphasis.attributed(
                            "\(reach.pickups) of \(reach.total) sessions started after the other agent worked here · \(reach.marked) marked"
                                + (reach.marked > 0 ? ": \(reach.reexplained) had to re-explain." : "."),
                            font: .callout
                        ))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        if showsAntigravity {
                            Text("Sessions: Codex / Claude / Antigravity · Claude notes: current path / moved folders")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        } else {
                            Text("Sessions: Codex / Claude · Claude notes: current path / moved folders")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .herdwayCard(radius: Metrics.cardRadius, padding: 14)

                    Table(reach.rows) {
                        TableColumn("Project") { row in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.name).font(.callout.weight(.medium))
                                Text(FS.abbreviate(row.path))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }.help(row.path)
                        }.width(min: 150, ideal: 200, max: 260)
                        TableColumn("Sessions") { row in
                            Text(showsAntigravity
                                 ? "\(row.sessions) (\(row.codex) / \(row.claude) / \(row.antigravity))"
                                 : "\(row.sessions) (\(row.codex) / \(row.claude))")
                                .font(.herdwayMono)
                                .help(showsAntigravity
                                      ? "\(AgentKind.codex.shortName) / \(AgentKind.claude.shortName) / \(AgentKind.antigravity.shortName)"
                                      : "\(AgentKind.codex.shortName) / \(AgentKind.claude.shortName)")
                        }.width(showsAntigravity ? 104 : 84)
                        TableColumn("Starts after") {
                            Text("\($0.pickups)").font(.herdwayMono)
                        }.width(72).alignment(.numeric)
                        TableColumn("Claude notes") {
                            Text("\($0.currentNotes) / \($0.movedNotes)")
                                .font(.herdwayMono)
                                .help("Current path / moved folders")
                        }.width(105)
                        TableColumn("Memory") {
                            Text($0.state)
                                .font(.caption)
                                .foregroundStyle($0.project?.enabled == true ? HerdwayTheme.positive : Color.secondary)
                                .lineLimit(2)
                                .help($0.state)
                                .accessibilityLabel($0.state)
                        }.width(min: 145, ideal: 185, max: 280)
                        TableColumn("Action") { row in
                            Button(row.project?.enabled == true ? "Settings…" : "Turn on…") { enabling = row }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(!row.exists)
                        }.width(95)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                            .strokeBorder(HerdwayTheme.border, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                } else if loading || error == nil {
                    ProgressView("Reading local session counts…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Text(error ?? "")
                            .font(.callout)
                            .foregroundStyle(.critical)
                            .textSelection(.enabled)
                        Button("Try again") { reloadRevision &+= 1 }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if reach != nil, let error {
                    Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack(spacing: 10) {
                Button("Export pilot report…") { Task { await exportReport() } }
                    .buttonStyle(.bordered)
                    .disabled(exporting)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(minWidth: 860, idealWidth: 1040, minHeight: 580, idealHeight: 680)
        .background(HerdwayTheme.canvas)
        .task(id: "\(days)|\(model.memoryRevision)|\(reloadRevision)") { await load() }
        .sheet(item: $enabling, onDismiss: { reloadRevision &+= 1 }) { row in
            if row.project?.enabled == true { ProjectMemorySettingsView(path: row.path, client: client, onSaved: { Task { await model.refreshAll(reason: .manual) } }) }
            else { MemoryEnableView(row: row, client: client, onApplied: { Task { await model.refreshAll(reason: .manual) } }) }
        }
    }
    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let labels = try await MemoryLabelsStore.shared.load()
            let value = try await client.reach(records: records, days: days, labels: labels)
            if !Task.isCancelled { reach = value; error = nil }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
    private func exportReport() async {
        guard !exporting else { return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = "memory-pilot.json"; panel.allowedContentTypes = [.json]
        panel.message = "Export local counts, dates, project names and references."
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        exporting = true
        error = nil
        defer { exporting = false }
        await model.refreshSystemStates()
        do { try await client.exportPilotReport(records: records, days: days, destination: destination, availability: model.availabilityReport(days: days)) }
        catch { self.error = error.localizedDescription }
    }
}
