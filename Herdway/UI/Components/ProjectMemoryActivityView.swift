import SwiftUI
import MemoPierKit

struct ProjectMemoryActivityView: View {
    let records: [SessionRecord]
    var sinceByAgent: [String: Double] = [:]
    var path: String
    var client: ProjectMemoryClient
    var revision = 0
    @State private var missingPickupTools = Set<MemoryHostSurface>()
    @State private var rows: [MemoryHostActivity] = []
    @State private var statuses: [MemoryDeliveryStatus] = []
    @State private var labelSummary = ""
    @State private var crossCheck: String?
    @State private var error: String?
    @EnvironmentObject private var model: AppModel
    private struct ActivityTaskKey: Hashable {
        var path: String
        var input: MemoryActivityInput
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let ordinaryRows = rows.filter { $0.surface.ordinary }
            Eyebrow(text: "Last 14 days · ordinary sessions", tint: .secondary)
            activityTable(ordinaryRows)
            let scripts = MemoryHostActivity.total(ordinaryRows).scriptSummary
            if !scripts.isEmpty {
                Text("Recall queries by script: " + scripts)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if ordinaryRows.contains(where: { $0.pickups > 0 }) {
                Eyebrow(text: "Pick-up delivery", tint: .secondary)
                    .padding(.top, 2)
                Table(ordinaryRows) {
                    TableColumn("Host") { Text($0.surface.title).font(.caption) }.width(min: 90, ideal: 140)
                    TableColumn("Starts after") { Text("\($0.pickups)") }.width(60)
                    TableColumn("Line shown") { Text("\($0.pickupLines)") }.width(70)
                    TableColumn("Called pickup") { Text("\($0.pickupCalls)") }.width(80)
                }
                .font(.system(size: 11, design: .monospaced))
                .tableFitsContent(rows: ordinaryRows.count, estimatedRowHeight: 34, sizing: .exact)
            }
            if rows.contains(where: { !$0.surface.ordinary }) {
                DisclosureGroup("Non-interactive sessions and unknown hosts") {
                    activityTable(rows.filter { !$0.surface.ordinary })
                        .padding(.top, 6)
                }
                .font(.caption.weight(.medium))
            }
            DisclosureGroup("Optional recall feedback") {
                VStack(alignment: .leading, spacing: 4) {
                    Text(labelSummary).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text("Labels are optional and do not affect memory availability.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let crossCheck {
                        Text(crossCheck).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption.weight(.medium))
            ForEach(statuses) { status in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusLight(color: status.state == .toolsOnly || status.state == .missing ? HerdwayTheme.caution : HerdwayTheme.positive, size: 5)
                        Text(status.surface.title + " · " + status.state.rawValue)
                            .font(.caption.weight(.medium))
                        if let id = status.sessionID, let at = status.at {
                            // The route sets the selection: one made before it was cleared by it, and the row
                            // opened Sessions with nothing selected.
                            Button(at.formatted(date: .abbreviated, time: .shortened)) {
                                model.openSessions(scope: .folder(path), reveal: id)
                            }
                            .buttonStyle(.inlineLink)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                        }
                    }
                    if status.state == .toolsOnly {
                        Text("Start-up text did not arrive. Review the MemoPier hook's trust in Codex: /hooks in the terminal, or Settings ▸ Hooks in the desktop app.")
                            .font(.caption)
                            .foregroundStyle(.caution)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if status.state == .missing {
                        Text("Memory did not reach \(Format.count(status.count, "session")). Restart the agent after connecting; check Connect agents; in Codex Desktop check the session's project folder.")
                            .font(.caption)
                            .foregroundStyle(.caution)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (status.state == .toolsOnly || status.state == .missing ? HerdwayTheme.caution.opacity(0.08) : HerdwayTheme.inset),
                    in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                        .strokeBorder(status.state == .toolsOnly || status.state == .missing ? HerdwayTheme.caution.opacity(0.28) : HerdwayTheme.border.opacity(0.7), lineWidth: 0.75)
                }
            }
            ForEach(statuses.filter { missingPickupTools.contains($0.surface) }) { status in
                Text(status.surface.title + ": pickup was not listed: the session started before work notes were switched on, or the agent has not restarted.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.critical)
            }
        }
        .task(id: ActivityTaskKey(path: path, input: MemoryActivityInput(records: records, cutoffs: sinceByAgent, revision: revision))) { await load() }
    }
    private func activityTable(_ values: [MemoryHostActivity]) -> some View {
        let tableRows = values.isEmpty ? values : values + [MemoryHostActivity.total(values)]
        return Table(tableRows) {
            TableColumn("Host") { Text($0.name ?? $0.surface.title).font(.caption).lineLimit(2) }.width(min: 85, ideal: 120)
            TableColumn("Sessions") { Text("\($0.sessions)") }.width(50)
            TableColumn("Tools") { Text("\($0.tools)") }.width(35)
            TableColumn("Used recall") { Text("\($0.usedRecall)") }.width(52)
            TableColumn("Recalls") { Text("\($0.recalls)") }.width(42)
            TableColumn("Clear") { Text("\($0.strong)") }.width(35)
            TableColumn("Weak") { Text("\($0.weak)") }.width(35)
            TableColumn("None") { Text("\($0.none)") }.width(35)
            TableColumn("Saves") { Text("\($0.saves)") }.width(35)
        }
        .font(.system(size: 11, design: .monospaced))
        .tableFitsContent(rows: tableRows.count, estimatedRowHeight: 28, sizing: .exact)
        .accessibilityLabel("Memory activity by host")
    }
    private func load() async {
        error = nil
        var stagedRows: [MemoryHostActivity]?
        var stagedStatuses: [MemoryDeliveryStatus]?
        var stagedMissingPickupTools: Set<MemoryHostSurface>?
        var stagedLabelSummary: String?
        do {
            let labels = try await MemoryLabelsStore.shared.load()
            try Task.checkCancellation()
            let since = Date().addingTimeInterval(-14 * 86400)
            let scopes = try await client.sessionScopes(records: records)
            try Task.checkCancellation()
            let pickupSources = MemoryPickups.sources(records, scopes: scopes, labels: labels)
            let initialRows = MemoryHostActivity.build(records, labels: labels, since: since, pickupSources: pickupSources)
            let selected = records.filter { ($0.startedAt?.timeIntervalSince1970 ?? 0) >= (sinceByAgent[$0.agent.rawValue] ?? 0) }
            let initialStatuses = MemoryDeliveryStatus.build(selected, since: .distantPast, surfaces: Array(Set(records.compactMap(\.hostSurface))))
            stagedRows = initialRows
            stagedStatuses = initialStatuses
            let pickupDiagnostics = try await client.pickupToolDiagnostics(path: path, records: records, labels: labels)
            try Task.checkCancellation()
            stagedMissingPickupTools = pickupDiagnostics
            let ordinary = records.filter { ($0.hostSurface?.ordinary ?? false) && ($0.startedAt ?? .distantPast) >= since && !labels.excluded.contains($0.id) }
            let keys = Set(ordinary.flatMap { s in (s.memoryCalls ?? []).filter { $0.tool == "recall" }.map { MemoryLabels.key(s, $0) } })
            let values = labels.labels.filter { keys.contains($0.key) }.values
            let summary = "Labelled \(values.count) of \(keys.count) recalls: \(values.filter { $0.value == "helped" }.count) helped, \(values.filter { $0.value == "notRelevant" }.count) not relevant, \(values.filter { $0.value == "missed" }.count) missed."
            stagedLabelSummary = summary
            rows = initialRows
            statuses = initialStatuses
            missingPickupTools = pickupDiagnostics
            labelSummary = summary
            crossCheck = nil
            let check = try await client.crossCheck(path: path, sessions: records, since: since)
            guard !Task.isCancelled else { return }
            error = nil
            crossCheck = check.summary
            let corrected = records.map { record in
                var value = record
                value.memoryCalls = (record.memoryCalls ?? []).map { check.corrected[record.id + "|" + $0.id] ?? $0 }
                return value
            }
            rows = MemoryHostActivity.build(corrected, labels: labels, since: since, pickupSources: pickupSources)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            rows = stagedRows ?? []
            statuses = stagedStatuses ?? []
            missingPickupTools = stagedMissingPickupTools ?? []
            labelSummary = stagedLabelSummary ?? ""
            crossCheck = nil
            self.error = error.localizedDescription
        }
    }
}
