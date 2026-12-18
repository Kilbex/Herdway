import AppKit
import MemoPierKit
import SwiftUI

struct MemoryEnableView: View {
    let row: MemoryReachRow
    let client: ProjectMemoryClient
    var onApplied: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var importNotes: Bool
    @State private var selectedFolders: Set<String>
    @State private var additional: [String] = []
    @State private var following: Bool
    @State private var selectedMembers: Set<String>
    @State private var busy = false
    @State private var result: MemoryEnableResult?
    init(row: MemoryReachRow, client: ProjectMemoryClient, onApplied: @escaping () -> Void = {}) {
        self.row = row; self.client = client; self.onApplied = onApplied
        _importNotes = State(initialValue: row.currentNotes > 0)
        _selectedFolders = State(initialValue: Set(row.folders.filter(\.current).map(\.path)))
        _following = State(initialValue: row.project?.claudeFollow != nil || row.project == nil)
        _selectedMembers = State(initialValue: Set(row.project?.includes ?? Array(row.members.prefix(8)).map(\.id)))
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                SuiteBadge(project: .memoPier, suffix: "Enable memory")
                Text("Turn on memory for \(row.name)")
                    .font(.herdwayPageTitle)
                    .tracking(-0.5)
                Text("Register and enable this folder. Store: \(FS.abbreviate(row.store))")
                    .font(.herdwayMono)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Import selected Claude notes for recall", isOn: $importNotes)
                            .font(.herdwaySectionTitle)
                        Text("Every agent can recall these notes. Only notes you approve later appear at session start.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !row.folders.isEmpty || !additional.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(row.folders) { folder in
                                    Toggle("\(folder.entries) notes · \(folder.current ? "Current path" : "Moved folder") · \(FS.abbreviate(folder.path))",
                                           isOn: folderBinding(folder.path))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .help(folder.path)
                                        .disabled(!importNotes)
                                }
                                ForEach(additional, id: \.self) {
                                    Text(FS.abbreviate($0))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .herdwayWell(radius: Metrics.tileRadius, padding: 10)
                        }
                        HStack {
                            Button("Choose another folder…") { chooseFolder() }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            Spacer()
                        }
                        Divider()
                        Toggle("Keep following the selected note folders", isOn: $following)
                            .disabled(!importNotes)
                    }
                    .herdwayCard(radius: Metrics.cardRadius, padding: 14)

                    if !row.members.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Read memory from up to eight projects inside this folder")
                                .font(.herdwaySectionTitle)
                            ForEach(row.members, id: \.id) { member in
                                Toggle(URL(fileURLWithPath: member.root).lastPathComponent, isOn: memberBinding(member.id))
                                    .disabled(!selectedMembers.contains(member.id) && selectedMembers.count >= 8)
                            }
                        }
                        .herdwayCard(radius: Metrics.cardRadius, padding: 14)
                    }

                    Text("Agent connections apply to every enabled project. Use Connect agents on the project card if an agent is pending.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if let result {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(result.steps) { step in
                                Label(step.text, systemImage: step.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                    .font(.callout)
                                    .foregroundStyle(step.succeeded ? HerdwayTheme.positive : HerdwayTheme.caution)
                            }
                        }
                        .herdwayWell(radius: Metrics.tileRadius, padding: 12)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }

            Divider()

            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(result?.completed == true ? "Done" : "Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Turn on") { Task { await apply() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(busy || result?.completed == true || !row.exists)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 720, height: 580)
        .background(HerdwayTheme.canvas)
        .disabled(busy).interactiveDismissDisabled(busy)
    }
    private func folderBinding(_ path: String) -> Binding<Bool> {
        Binding(get: { selectedFolders.contains(path) }, set: { if $0 { selectedFolders.insert(path) } else { selectedFolders.remove(path) } })
    }
    private func memberBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { selectedMembers.contains(id) }, set: { if $0 { selectedMembers.insert(id) } else { selectedMembers.remove(id) } })
    }
    private func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        additional = Array(Set(additional + panel.urls.map(\.path))).sorted(); importNotes = true
    }
    private func apply() async {
        busy = true; defer { busy = false }
        result = await client.enableProject(path: row.path,
            folders: importNotes ? Array(selectedFolders.union(additional)).sorted() : [],
            following: importNotes && following, includes: selectedMembers)
        await WorkNoteRunner.shared.settingsChanged(client: client)
        onApplied()
    }
}
