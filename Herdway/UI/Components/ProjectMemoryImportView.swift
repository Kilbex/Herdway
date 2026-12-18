import AppKit
import MemoPierKit
import SwiftUI

struct ProjectMemoryImportView: View {
    let path: String
    let client: ProjectMemoryClient
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [ClaudeImportFolder] = []
    @State private var selected = Set<String>()
    @State private var additional: [String] = []
    @State private var mode = ClaudeImportMode.recallOnly
    @State private var busy = false
    @State private var error: String?
    @State private var report: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                SuiteBadge(project: .memoPier, suffix: "Import")
                Text("Import from Claude Code")
                    .font(.herdwayPageTitle)
                    .tracking(-0.5)
                Text("Choose this project's notes, including folders left behind after a move. Other folders are listed for review and are never selected automatically. Claude's original files stay in place.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                Text("Use Command-click to select additional folders.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Table(folders, selection: $selected) {
                    TableColumn("Folder") { folder in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(URL(fileURLWithPath: folder.path).deletingLastPathComponent().lastPathComponent)
                                .font(.callout.weight(.medium))
                                .lineLimit(1).truncationMode(.head)
                            Text(FS.abbreviate(folder.path))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }.help(folder.path)
                    }.width(min: 250, ideal: 440)
                    TableColumn("Notes") { folder in
                        Text("\(folder.entries)").font(.herdwayMono)
                    }.width(55).alignment(.numeric)
                    TableColumn("Source") { folder in
                        Text(folder.available == false ? "Unavailable" : folder.current ? "Current path" : "Other / moved")
                            .font(.caption)
                            .foregroundStyle(folder.available == false ? Color.caution : folder.current ? HerdwayTheme.positive : Color.secondary)
                    }.width(105)
                }
                .frame(minHeight: 165)
                .clipShape(RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous)
                        .strokeBorder(HerdwayTheme.border, lineWidth: 1)
                        .allowsHitTesting(false)
                }

                if !additional.isEmpty {
                    Text("Additional folders:\n" + additional.map(FS.abbreviate).joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .herdwayWell(radius: Metrics.controlRadius, padding: 10)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Picker("Import as", selection: $mode) {
                        Text("Recall only").tag(ClaudeImportMode.recallOnly)
                        Text("Save as drafts").tag(ClaudeImportMode.draft)
                        Text("Approve all for session start-up").tag(ClaudeImportMode.approveStartup)
                    }
                    Text(mode == .recallOnly ? "Every agent can recall these notes; they stay out of session start-up until you approve them."
                         : mode == .draft ? "Drafts stay out of recall until you publish them."
                         : "All notes become owner-approved; up to five may fit in the start-up digest.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .herdwayWell(radius: Metrics.tileRadius, padding: 12)

                if let error {
                    Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                }
                if let report {
                    ScrollView {
                        Text(report)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                    .herdwayWell(radius: Metrics.controlRadius, padding: 10)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack(spacing: 10) {
                Button("Choose another folder…") { chooseFolder() }
                    .buttonStyle(.bordered)
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Import selected notes") { Task { await importNotes() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.isEmpty && additional.isEmpty)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 760, height: 590)
        .background(HerdwayTheme.canvas)
        .disabled(busy).interactiveDismissDisabled(busy)
        .accessibilityIdentifier("project-memory-import")
        .task {
            busy = true
            defer { busy = false }
            do {
                let found = try await client.importFolders(path: path)
                guard !Task.isCancelled else { return }
                folders = found
                selected = Set(found.filter(\.current).map(\.path))
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Select Claude Code memory folders containing MEMORY.md, including notes from moved projects."
        guard panel.runModal() == .OK else { return }
        additional = Array(Set(additional + panel.urls.map(\.path))).sorted()
    }

    private func importNotes() async {
        busy = true; error = nil; report = nil
        defer { busy = false }
        do {
            let result = try await client.importClaude(path: path,
                folders: Array(selected.union(additional)).sorted(), mode: mode)
            let counts = result["counts"]?.object ?? [:]
            let summary = counts.keys.sorted().map { "\($0): \(Int(counts[$0]?.number ?? 0))" }.joined(separator: " · ")
            let skipped = (result["items"]?.array ?? []).filter { $0["outcome"]?.string?.hasPrefix("skipped") == true }
                .map { "\($0["outcome"]?.string ?? ""): \($0["file"]?.string ?? "")" }
            report = ([summary] + skipped).joined(separator: "\n")
        } catch { self.error = error.localizedDescription }
    }
}
