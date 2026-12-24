import MemoPierKit
import MemoPierWire
import SwiftUI

struct ProjectMemorySettingsView: View {
    let path: String
    let client: ProjectMemoryClient
    var onSaved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var folders: [ClaudeImportFolder] = []
    @State private var projects: [ManagedProject] = []
    @State private var selectedFolders = Set<String>()
    @State private var selectedMembers = Set<String>()
    @State private var ownProject: ManagedProject?
    @State private var shortNames: [String: String] = [:]
    @State private var following = false
    @State private var busy = false
    @State private var loaded = false
    @State private var error: String?
    nonisolated static let maxIncludedMembers = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                SuiteBadge(project: .memoPier, suffix: "Sources")
                Text("Memory sources")
                    .font(.herdwayPageTitle)
                    .tracking(-0.5)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Read memory from up to eight projects inside this folder")
                            .font(.herdwaySectionTitle)
                        if projects.isEmpty {
                            Text("No enabled member projects in this folder.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(projects, id: \.id) { project in
                            VStack(alignment: .leading, spacing: 6) {
                                Toggle(URL(fileURLWithPath: project.root).lastPathComponent, isOn: memberBinding(project.id))
                                    .help(project.root)
                                    .disabled(!selectedMembers.contains(project.id) && selectedMembers.count >= Self.maxIncludedMembers)
                                if selectedMembers.contains(project.id) {
                                    HStack(spacing: 8) {
                                        Text("Short name").font(.caption).foregroundStyle(.secondary)
                                        TextField("1–16 characters", text: nameBinding(project.id))
                                            .textFieldStyle(.roundedBorder)
                                            .font(.herdwayMono)
                                            .frame(maxWidth: 210)
                                            .accessibilityLabel("Short name for " + URL(fileURLWithPath: project.root).lastPathComponent)
                                    }
                                    .padding(.leading, 20)
                                }
                            }
                        }
                        if !projects.isEmpty {
                            Text("Short names appear in results, the remember project option and start-up text.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if memberLimitExceeded {
                            Text("Choose up to eight projects.").font(.caption).foregroundStyle(.critical)
                        }
                        if let nameError {
                            Text(nameError).font(.caption).foregroundStyle(.critical)
                        }
                    }
                    .herdwayCard(radius: Metrics.cardRadius, padding: 14)

                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("Follow Claude's note folders", isOn: $following)
                            .font(.herdwaySectionTitle)
                            .disabled(folders.isEmpty && !following)
                        Text("Herdway imports new and changed notes for recall. Your edits and start-up approvals are kept.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if folders.isEmpty {
                            Text("No Claude note folders found for this project.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(folders) { folder in
                                    Toggle("\(folder.entries) notes · \(folder.available == false ? "Unavailable · " : "")\(FS.abbreviate(folder.path))",
                                           isOn: folderBinding(folder.path))
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .disabled(!following)
                                }
                            }
                            .herdwayWell(radius: Metrics.tileRadius, padding: 10)
                            if following && selectedFolders.isEmpty {
                                Text("Select at least one note folder to save.")
                                    .font(.caption)
                                    .foregroundStyle(.caution)
                            }
                        }
                    }
                    .herdwayCard(radius: Metrics.cardRadius, padding: 14)

                    if let error {
                        Text(error).font(.callout).foregroundStyle(.critical).textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
            }

            Divider()

            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Save") { Task { await save() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || !loaded || ownProject == nil || memberLimitExceeded || nameError != nil || (following && selectedFolders.isEmpty))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .background(HerdwayTheme.surface)
        }
        .frame(minWidth: 720, minHeight: 560)
        .background(HerdwayTheme.canvas)
        .disabled(busy).interactiveDismissDisabled(busy)
        .task { await load() }
    }
    private var memberLimitExceeded: Bool { selectedMembers.count > Self.maxIncludedMembers }
    private var orderedMembers: [String] { (ownProject?.includes ?? []).filter(selectedMembers.contains) + selectedMembers.subtracting(ownProject?.includes ?? []).sorted() }
    private var proposedProject: ManagedProject? {
        guard var project = ownProject else { return nil }
        project.includes = orderedMembers; project.includeNames = shortNames.filter { selectedMembers.contains($0.key) }
        return project
    }
    private var nameError: String? {
        guard let project = proposedProject else { return nil }
        return (try? ProjectIncludeNames.resolve(project, projects: projects)) == nil ? ProjectIncludeNames.validationMessage : nil
    }
    private func nameBinding(_ id: String) -> Binding<String> { Binding(get: { shortNames[id] ?? "" }, set: { shortNames[id] = $0 }) }
    private func memberBinding(_ id: String) -> Binding<Bool> {
        Binding(get: { selectedMembers.contains(id) }, set: { selected in
            if selected {
                guard selectedMembers.contains(id) || selectedMembers.count < Self.maxIncludedMembers else { return }
                selectedMembers.insert(id)
                if let project = proposedProject, let resolved = try? ProjectIncludeNames.resolve(project, projects: projects) {
                    for member in selectedMembers where shortNames[member] == nil { shortNames[member] = resolved[member] }
                }
            } else { selectedMembers.remove(id) }
        })
    }
    private func folderBinding(_ path: String) -> Binding<Bool> { Binding(get: { selectedFolders.contains(path) }, set: { if $0 { selectedFolders.insert(path) } else { selectedFolders.remove(path) } }) }
    private func load() async {
        busy = true; loaded = false; error = nil
        defer { busy = false }
        do {
            let snapshot = try await client.snapshot(path: path)
            let registered = try await client.recoveryProjects()
            guard !Task.isCancelled else { return }
            ownProject = snapshot.project
            selectedMembers = Set(snapshot.project?.includes ?? [])
            selectedFolders = Set(snapshot.project?.claudeFollow?.folders ?? [])
            following = snapshot.project?.claudeFollow != nil
            projects = Self.candidateMembers(from: registered, path: path, ownProject: ownProject, selectedMembers: selectedMembers)
            if let project = ownProject { shortNames = try ProjectIncludeNames.resolve(project, projects: registered).filter { selectedMembers.contains($0.key) } }
            let importable = try await client.importFolders(path: path)
            guard !Task.isCancelled else { return }
            folders = Self.mergedImportFolders(importable: importable, selectedFolders: selectedFolders)
            loaded = true
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
    private func save() async {
        busy = true; defer { busy = false }
        do {
            try await client.configureIncludes(path: path, selected: selectedMembers, names: shortNames.filter { selectedMembers.contains($0.key) })
            try await client.followClaude(path: path, folders: selectedFolders.sorted(), enabled: following)
            await WorkNoteRunner.shared.settingsChanged(client: client)
            await ClaudeFollowRunner.shared.run(client: client, trigger: .rescan)
            onSaved()
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    nonisolated static func candidateMembers(from registered: [ManagedProject], path: String,
                                             ownProject: ManagedProject?, selectedMembers: Set<String>) -> [ManagedProject] {
        let canonicalRoot = ownProject.map { Wire.canonical($0.root) } ?? Wire.canonical(path)
        return registered.filter { candidate in
            guard candidate.id != ownProject?.id, Wire.canonical(candidate.root) != canonicalRoot else { return false }
            return (candidate.enabled && Wire.under(Wire.canonical(candidate.root), canonicalRoot)) || selectedMembers.contains(candidate.id)
        }
    }

    nonisolated static func mergedImportFolders(importable: [ClaudeImportFolder],
                                                selectedFolders: Set<String>) -> [ClaudeImportFolder] {
        let present = Set(importable.map(\.path))
        let missing = selectedFolders.subtracting(present).sorted().map {
            ClaudeImportFolder(path: $0, entries: 0, current: false, available: false)
        }
        return importable + missing
    }
}
