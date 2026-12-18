import SwiftUI

struct MemoryReachHeadline: View {
    let sessions: [SessionRecord]
    let scanID: Date?
    var client: ProjectMemoryClient = ProjectMemoryClient()
    @AppStorage("herdway.memoryReach.dismissed") private var dismissed = false
    @State private var reach: MemoryReach?
    @State private var reviewing = false
    @State private var error: String?
    @State private var reloadRevision = 0

    private struct LoadKey: Equatable {
        var scanID: Date?
        var reload: Int
    }

    var body: some View {
        VStack(spacing: 0) {
            if let reach, reach.total > 0 || !reach.rows.isEmpty, reach.everEnabled || !dismissed {
                HStack(spacing: 10) {
                    SuiteMarkView(project: .memoPier, size: 15)
                    Text(FigureEmphasis.attributed(
                        "Today’s settings cover \(reach.reached) of \(reach.total) recent sessions. (tools seen in \(reach.toolsSeen))",
                        font: .callout
                    ))
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 10)
                    Button("Review projects…") { reviewing = true }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    if !reach.everEnabled {
                        Button("Dismiss", systemImage: "xmark") { dismissed = true }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .foregroundStyle(.secondary)
                            .help("Dismiss")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HerdwayTheme.inset)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(HerdwayProject.memoPier.accent)
                        .frame(width: 2.5)
                }
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(HerdwayTheme.border)
                        .frame(height: 1)
                }
            }
            if let error {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.critical)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.critical)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HerdwayTheme.critical.opacity(0.08))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(HerdwayTheme.border).frame(height: 1)
                }
            }
        }
        .task(id: LoadKey(scanID: scanID, reload: reloadRevision)) { await load() }
        .sheet(isPresented: $reviewing, onDismiss: { reloadRevision &+= 1 }) {
            MemoryReachView(records: sessions, client: client)
        }
    }

    private func load() async {
        do {
            let labels = try await MemoryLabelsStore.shared.load()
            let value = try await client.reach(records: sessions, days: 14, labels: labels)
            if !Task.isCancelled { reach = value; error = nil }
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
