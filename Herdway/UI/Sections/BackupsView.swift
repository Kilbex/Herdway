import SwiftUI

/// Every fix Herdway has applied, with the backup it wrote and a Restore for each.
///
/// A Settings tab rather than a sidebar section: this round is removing places, not adding them, and the
/// backups affordance already lived in Settings ▸ General.
struct BackupsTab: View {
    @EnvironmentObject private var model: AppModel
    @State private var otherBackups: [OtherBackup] = []
    /// The record a forced restore is being confirmed for, and why it is not a one-click one — which the
    /// dialog states, since an unreadable file is not a changed one.
    @State private var confirmingForce: (record: FixRecord, state: UndoState)?
    /// Why the last Restore pressed here did not happen, shown on its row. The model reports it in the main
    /// window's notice, which this window does not have.
    @State private var restoreFailure: (recordID: String, message: String)?

    struct OtherBackup: Identifiable, Hashable, Sendable {
        var id: String { path }
        var path: String
        var name: String
        var bytes: Int64
        var modified: Date?
    }

    var body: some View {
        Form {
            Section("Fixes Herdway applied") {
                if model.fixRecords.isEmpty {
                    Text("Nothing yet. Every config change Herdway makes is recorded here with the backup it wrote, so you can put it back.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    // Every record the ledger keeps (`FixLedger.capacity`), not the first fifty: the rest were listed nowhere —
                    // "Other backups" counts a backup a ledger row names as traced — so their Restore buttons could not be reached.
                    ForEach(model.fixRecords) { record in
                        row(record)
                    }
                }
            }
            Section("Other backups") {
                if otherBackups.isEmpty {
                    Text("No backup files that Herdway cannot trace to a fix.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    // Deliberately not offered a Restore. The original path is flattened into the file name
                    // and elided from the middle when it is too long, so it cannot always be reconstructed —
                    // and a Restore that writes to a guessed path is worse than no button.
                    Text("Backup files with no matching fix: from an earlier version, or written before this record existed. Herdway reveals them; it does not guess where they came from.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(otherBackups.prefix(40)) { b in
                        HStack {
                            Text(b.name).font(.herdwayMono).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(Format.bytes(b.bytes)).font(.herdwayMono.monospacedDigit()).foregroundStyle(.secondary)
                            Button("Reveal") { model.reveal(b.path) }.controlSize(.small)
                        }
                    }
                    if otherBackups.count > 40 {
                        Text("… and \(otherBackups.count - 40) more.").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                LabeledContent("Folder") {
                    HStack {
                        Text(FS.abbreviate(Backups.root.path)).font(.herdwayMono)
                        Button("Reveal") { model.revealBackupsFolder() }.controlSize(.small)
                    }
                }
                Text("Herdway copies a file into this folder before it changes it, and never deletes anything from it. Deletions go to the Trash, where macOS's own Put Back restores them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // By content, not count: at the ledger's capacity a new fix evicts an old one and the count stands still.
        .task(id: model.fixRecords.map(\.id)) { await loadOthers() }
        .confirmationDialog("Restore the backup anyway?",
                            isPresented: Binding(get: { confirmingForce != nil }, set: { if !$0 { confirmingForce = nil } }),
                            titleVisibility: .visible,
                            presenting: confirmingForce) { pending in
            Button("Restore backup", role: .destructive) {
                restore(pending.record, force: true)
                confirmingForce = nil
            }
            Button("Cancel", role: .cancel) { confirmingForce = nil }
        } message: { pending in
            Text((pending.state.reason.map { $0 + " " } ?? "") + "Restoring writes the backup back; what is there now is backed up first.")
        }
    }

    @ViewBuilder
    private func row(_ record: FixRecord) -> some View {
        let outcome = model.outcomes.first { $0.recordID == record.id }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.fixLabel).font(.callout.weight(.medium))
                    if let title = record.findingTitle {
                        Text(title).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                Text(Format.date(record.appliedAt)).font(.herdwayMono.monospacedDigit()).foregroundStyle(.secondary)
                control(record, outcome: outcome)
            }
            ForEach(record.writes) { write in
                HStack(spacing: 6) {
                    Image(systemName: symbol(for: write.change)).font(.caption2).foregroundStyle(.secondary)
                    Text(FS.abbreviate(write.path)).font(.herdwayMono).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    if let b = write.bytesAfter { Text(Format.bytes(b)).font(.herdwayMono.monospacedDigit()).foregroundStyle(.secondary) }
                    Button("Reveal") { model.reveal(write.backupPath ?? write.trashPath ?? write.path) }
                        .controlSize(.small).buttonStyle(.inlineLink)
                }
            }
            if let failure = restoreFailure, failure.recordID == record.id {
                Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.caution)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let outcome, !outcome.lines.isEmpty {
                ForEach(Array(outcome.lines.enumerated()), id: \.offset) { _, line in
                    HStack(spacing: 6) {
                        Text(line.label).font(.caption2).foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        Text("\(line.before.text) → \(line.after?.text ?? "not measured")")
                            .font(.herdwayMono.monospacedDigit())
                    }
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private func control(_ record: FixRecord, outcome: FixOutcome?) -> some View {
        // The record's own field first: a row the scan did not reach still knows it was undone. No outcome
        // at all means the ledger row is there but this scan did not check it — not that it is untracked,
        // which the ledger contradicts.
        let state = record.undoneAt.map(UndoState.undone) ?? outcome?.undo ?? UndoState.unchecked
        switch state {
        case .available, .unchecked:
            Button("Restore") { restore(record) }.controlSize(.small)
        case .changedSinceFix, .unreadable:
            Button("Restore…") { confirmingForce = (record, state) }.controlSize(.small).tint(.caution)
        case .undone(let at):
            Text("undone \(Format.relative(at))").font(.caption2).foregroundStyle(.secondary)
        case .unavailable(let why):
            Image(systemName: "info.circle").foregroundStyle(.secondary).help(why)
        }
    }

    private func restore(_ record: FixRecord, force: Bool = false) {
        Task {
            restoreFailure = nil
            if !force {
                let liveState = await Task.detached(priority: .userInitiated) {
                    UndoExecutor.state(for: record)
                }.value
                switch liveState {
                case .changedSinceFix, .unreadable:
                    confirmingForce = (record, liveState)
                    return
                default:
                    break
                }
            }
            if let message = await model.undoReportingFailure(record, force: force) { restoreFailure = (record.id, message) }
        }
    }

    private func symbol(for change: FileWrite.Change) -> String {
        switch change {
        case .replaced: "arrow.triangle.2.circlepath"
        case .created: "plus.circle"
        case .trashed: "trash"
        case .linked: "link"
        case .unlinked: "minus.circle"
        }
    }

    /// Backup files with no ledger row. Enumerated off the main actor and capped, because the folder has no
    /// pruning and grows with every fix.
    private func loadOthers() async {
        let referenced = Set(model.fixRecords.flatMap { $0.writes.compactMap(\.backupPath) })
        let worker = Task.detached(priority: .utility) { () -> [OtherBackup] in
            guard !Task.isCancelled else { return [] }
            var out: [OtherBackup] = []
            for url in FS.children(of: Backups.root) {
                guard !Task.isCancelled else { return [] }
                guard !referenced.contains(url.path) else { continue }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                out.append(OtherBackup(path: url.path, name: url.lastPathComponent, bytes: FS.fileSize(url), modified: modified))
            }
            guard !Task.isCancelled else { return [] }
            return out.sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        }
        let loaded = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        otherBackups = loaded
    }
}
