import AppKit
import MemoPierKit
import MemoPierWire
import SwiftUI

struct ProjectMemoryRecoveryView: View {
    let path: String
    let client: ProjectMemoryClient
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [ManagedProject] = []
    @State private var selected = ""
    @State private var destination = ""
    @State private var backup: String?
    @State private var adoptCopy = false
    @State private var plan: MemoryRecoveryPlan?
    @State private var busy = false
    @State private var error: String?
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                SuiteBadge(project: .memoPier, suffix: "Recovery")
                Text("Recover Project Memory")
                    .font(.herdwayPageTitle)
                    .tracking(-0.5)
                Text("Reconnect a moved folder, or restore a backup into a new folder. Existing stores are kept. Enable memory again after recovery.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Registered project", selection: $selected) {
                        Text("Use identity from backup").tag("")
                        ForEach(projects, id: \.id) { Text(FS.abbreviate($0.root)).tag($0.id) }
                    }
                    HStack(spacing: 8) {
                        TextField("Destination folder", text: $destination)
                            .textFieldStyle(.roundedBorder)
                        Button("Choose…") { chooseFolder() }
                            .buttonStyle(.bordered)
                    }
                    HStack(spacing: 8) {
                        Text(backup.map(FS.abbreviate) ?? "Rebind the memory already in this folder")
                            .font(backup == nil ? .callout : .herdwayMono)
                            .foregroundStyle(backup == nil ? .secondary : .primary)
                            .lineLimit(2).truncationMode(.middle).help(backup ?? "")
                        Spacer()
                        Button("Choose backup…") { chooseBackup() }
                            .buttonStyle(.bordered)
                        if backup != nil {
                            Button("Clear") { backup = nil }
                                .buttonStyle(.bordered)
                        }
                    }
                    if backup == nil {
                        Toggle("Adopt a copied folder as this project's canonical store", isOn: $adoptCopy)
                    }
                }
                .herdwayCard(radius: Metrics.cardRadius, padding: 14)
                .disabled(busy)

                if let error {
                    Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                }
                if let message {
                    Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }

                ScrollView {
                    Text(plan?.summary ?? "Choose the original registration and the destination, then preview recovery.")
                        .font(plan == nil ? .callout : .herdwayMono)
                        .foregroundStyle(plan == nil ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .herdwayWell(radius: Metrics.tileRadius, padding: 12)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            Divider()

            HStack(spacing: 10) {
                Button("Preview recovery") { Task { await preview() } }
                    .buttonStyle(.bordered)
                    .disabled((selected.isEmpty && backup == nil) || destination.isEmpty)
                if let plan {
                    Button("Apply recovery") { Task { await apply(plan) } }
                        .buttonStyle(.borderedProminent)
                }
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
            }
            .disabled(busy)
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(width: 700, height: 480)
        .background(HerdwayTheme.canvas)
        .interactiveDismissDisabled(busy)
        .accessibilityIdentifier("project-memory-recovery")
        .onChange(of: selected) { plan = nil }
        .onChange(of: destination) { plan = nil }
        .onChange(of: backup) { plan = nil }
        .onChange(of: adoptCopy) { plan = nil }
        .task {
            destination = path
            busy = true
            defer { busy = false }
            do {
                let loaded = try await client.recoveryProjects()
                guard !Task.isCancelled else { return }
                projects = loaded
                selected = Self.initialSelection(in: loaded, for: path)
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.message = "Select the moved project or a new folder with no Project Memory store."
        if panel.runModal() == .OK, let url = panel.url { destination = url.resolvingSymlinksInPath().path }
    }

    private func chooseBackup() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false; panel.canChooseFiles = true; panel.allowsMultipleSelection = false
        panel.message = "Select a SQLite backup exported by MemoPier."
        if panel.runModal() == .OK { backup = panel.url?.resolvingSymlinksInPath().path }
    }

    private func preview() async {
        busy = true; error = nil; message = nil; plan = nil
        defer { busy = false }
        do { plan = try await client.recoveryPreview(project: selected, destination: destination, backup: backup, adoptCopy: adoptCopy) }
        catch { self.error = error.localizedDescription }
    }

    private func apply(_ proposal: MemoryRecoveryPlan) async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let project = try await client.applyRecovery(proposal)
            plan = nil
            message = "Recovered to \(project.root). Open that project and enable Project Memory when ready."
        } catch { self.error = error.localizedDescription; plan = nil }
    }

    nonisolated static func initialSelection(in projects: [ManagedProject], for path: String) -> String {
        let canonical = Wire.canonical(path)
        return projects.first { project in
            Wire.canonical(project.root) == canonical
                || project.bindings.contains { $0.path == canonical || $0.path == path || Wire.canonical($0.path) == canonical }
        }?.id ?? ""
    }
}
