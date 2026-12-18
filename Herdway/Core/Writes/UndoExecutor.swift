import Foundation

/// Whether a fix can be taken back, and if not, why not in words.
enum UndoState: Hashable, Sendable {
    case available
    /// The file has changed since the fix ran. Restoring would discard that change, so it is confirmed first.
    case changedSinceFix(path: String)
    /// The file could not be read to check. Not offered as a one-click action: a read that did not answer is
    /// not evidence that the file is untouched.
    case unreadable(path: String)
    case undone(Date)
    case unavailable(String)
    /// Older than the newest records the last scan checked. Not "untracked": the record is there, its files
    /// were simply not hashed this time round.
    case unchecked

    var isAvailable: Bool { if case .available = self { return true } else { return false } }
    var reason: String? {
        switch self {
        case .available: nil
        case .changedSinceFix(let p): "\(FS.abbreviate(p)) has changed since this fix ran."
        case .unreadable(let p): "\(FS.abbreviate(p)) could not be read to check whether it changed."
        case .undone: "Already undone."
        case .unavailable(let why): why
        case .unchecked: "Not checked in the last scan; open the row to restore it."
        }
    }
}

/// Restores the backup a fix wrote, through the same writer and the same validation the fix used.
enum UndoExecutor {
    struct Refusal: Error, CustomStringConvertible, LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    /// A restore can fail after earlier files were restored. Carry both the recovery record and the
    /// original's progress so callers can persist them and a later attempt only visits unfinished files.
    struct PartialFailure: Error, CustomStringConvertible, LocalizedError {
        let underlying: any Error
        let original: FixRecord
        let restore: FixRecord
        var description: String {
            underlying.localizedDescription + " Undo did not finish; retry it to restore the remaining files. Completed restores are recorded in Backups."
        }
        var errorDescription: String? { description }
    }

    /// Where an undo sends a file the fix created: the Trash, in the app. A task-local so a test can hand its own mover
    /// for the one call it makes — a suite that undoes a created file then leaves nothing in the person's Trash, the rule
    /// `TestSandbox` holds every other write to — and no other task, test or not, sees it.
    @TaskLocal static var createdFileMover: (@Sendable (URL) throws -> URL?)? = nil

    /// What the card should offer. Reads files, so it is called off the main actor.
    nonisolated static func state(for record: FixRecord) -> UndoState {
        if let at = record.undoneAt { return .undone(at) }
        guard let writes = record.writesPendingUndo else {
            return .unavailable("the recorded Undo progress is invalid; no files will be restored")
        }
        if record.undoneWriteCount > 0 && writes.isEmpty { return .unavailable("Already undone.") }
        if record.writes.isEmpty {
            // Two different ways to write nothing, and they are not the same sentence. `trashMany` skips
            // paths that have already gone, so a stale card can run its loop zero times.
            switch record.fixKind {
            case .terminateProcess, .terminateProcesses:
                return .unavailable("this fix changed no file; a process Herdway stopped cannot be restarted — the agent starts its own MCP servers")
            case .trash, .trashMany:
                return .unavailable("nothing was moved: the files were already gone")
            default:
                return .unavailable("this fix changed no file")
            }
        }
        if let trashed = writes.first(where: { $0.change == .trashed }) {
            return .unavailable("moved to the Trash" + (trashed.trashPath.map { ", at \(FS.abbreviate($0))" } ?? "")
                                + ". Put it back from the Trash in Finder; Herdway does not move it for you.")
        }
        if writes.contains(where: { $0.change == .unlinked }) {
            return .unavailable("this removed links Herdway had made. Apply the fix again from Doctor to make them again.")
        }
        if writes.allSatisfy({ $0.change == .linked }),
           !writes.contains(where: { $0.linkTarget != nil && SkillLinks.target(of: $0.path) == $0.linkTarget }),
           writes.contains(where: { !SkillLinks.isUnchanged($0) }) {
            return .unavailable("every link Herdway made was replaced since this fix ran; move or remove them manually instead of undoing.")
        }
        for write in writes {
            // A link the fix made: still pointing where it was pointed, or gone, is undoable; anything else at that path
            // is someone's later change, which Undo leaves alone (`SkillLinks.remove`).
            if write.change == .linked {
                if redirectedDestinationReason(for: write) != nil { return .changedSinceFix(path: write.path) }
                if !SkillLinks.isUnchanged(write) { return .changedSinceFix(path: write.path) }
                continue
            }
            if write.change == .replaced {
                guard let backup = write.backupPath, FS.exists(URL(fileURLWithPath: backup)) else {
                    return .unavailable("the backup is no longer in \(FS.abbreviate(Backups.root.path))")
                }
            }
            if redirectedDestinationReason(for: write) != nil { return .changedSinceFix(path: write.path) }
            let url = URL(fileURLWithPath: write.path)
            // Writes record the physical destination. A link now at that path is an intervening
            // replacement, even if it is dangling or its target happens to hold the same bytes.
            if FS.isSymlink(url) { return .changedSinceFix(path: write.path) }
            if let gone = unsafeFileReason(for: write) { return .unavailable(gone) }
            if !FS.exists(url) { continue }                     // deleted since; the restore recreates it
            guard let current = FS.sha256(of: url, budgeted: false) else { return .unreadable(path: write.path) }
            if let after = write.shaAfter, current != after { return .changedSinceFix(path: write.path) }
        }
        return .available
    }

    /// Why a backup cannot go back to its path: the folder that held the file is gone. A file deleted since the fix is
    /// written again, but a missing folder is a project moved or renamed — the file the fix changed went with it and
    /// still has the change — and the restore built the old folder chain again, wrote the backup into it, and said
    /// "Undid …". Nothing a person confirms makes that the right file, so it is a refusal `force` does not pass.
    /// Something else standing where the folder was is not this case: the write fails there, and says so.
    private nonisolated static func unsafeFileReason(for write: FileWrite) -> String? {
        guard write.change == .created || write.change == .replaced else { return nil }
        // Confirmation can discard edits to a file, but it cannot authorize moving a whole
        // replacement folder to the Trash or restoring over a special file. Check the entry
        // itself so a created file replaced by a link can still be moved without its target.
        var entry = stat()
        if lstat(write.path, &entry) == 0 {
            let kind = entry.st_mode & S_IFMT
            if kind != S_IFREG && kind != S_IFLNK {
                return "\(FS.abbreviate(write.path)) is no longer a regular file. Move the replacement aside before undoing this fix."
            }
        } else if errno != ENOENT {
            return "Cannot check the destination at \(FS.abbreviate(write.path)). Restore access to it before undoing this fix."
        }
        guard write.change == .replaced else { return nil }
        let folder = URL(fileURLWithPath: write.path).deletingLastPathComponent()
        guard !FS.exists(folder) else { return nil }
        return "the folder that held \(FS.abbreviate(write.path)) is gone; if it was moved or renamed, the file there still has this change. Undo would create the folder again, so it is not offered."
    }

    /// The journal names the physical destination, so a new link in that path cannot identify the
    /// file the fix wrote. AtomicWriter deliberately follows configuration links; an undo must not
    /// use that behavior to replace a different file, even after permission to discard later edits.
    /// A created file's final link is safe to move to the Trash, but a redirected parent is never safe.
    private nonisolated static func redirectedDestinationReason(for write: FileWrite) -> String? {
        let url = URL(fileURLWithPath: write.path)
        let parent = url.deletingLastPathComponent().standardizedFileURL
        if parent.resolvingSymlinksInPath().standardizedFileURL.path != parent.path {
            return "\(FS.abbreviate(write.path)) now goes through a symbolic link to another folder. Restore its original folder before undoing this fix."
        }
        if write.change == .replaced, FS.isSymlink(url) {
            return "\(FS.abbreviate(write.path)) is now a symbolic link. Move the link aside before restoring this backup; its target will not be changed."
        }
        return nil
    }

    /// The syntax gate a restore must pass, which is the writers' own.
    ///
    /// Deliberately narrower than `ClaudeSettingsEditor.load` in one respect, stated on the card rather than
    /// hidden: a JSON file carrying comments is restored. The editor refuses to *rewrite* such a file because
    /// `JSONSerialization` would drop the comments; a restore writes the backup's own bytes, so nothing can be
    /// dropped, and refusing here would make a fix irreversible on exactly the files the editor already
    /// declines to touch.
    nonisolated static func validate(_ data: Data, for path: String) throws {
        switch (path as NSString).pathExtension.lowercased() {
        case "toml":
            try CodexConfigEditor.validate(String(decoding: data, as: UTF8.self))
        case "json", "jsonc":
            try ClaudeSettingsEditor.validateObject(data, file: path)
        default:
            return
        }
    }

    /// A note the card carries after a restore, when the restored file is one the editors will not rewrite.
    nonisolated static func note(for record: FixRecord) -> String? {
        for write in record.writes where ["json", "jsonc"].contains((write.path as NSString).pathExtension.lowercased()) {
            guard let data = FS.readData(URL(fileURLWithPath: write.path)) else { continue }
            if JSONC.hasComments(String(decoding: data, as: UTF8.self)) {
                return "The restored \(URL(fileURLWithPath: write.path).lastPathComponent) has comments; Herdway's settings editor will refuse to rewrite it until they are removed."
            }
        }
        return nil
    }

    /// Whether a record can be restored without a fresh check. `.unchecked` is not a refusal: `undo` re-runs
    /// `state(for:)` itself, so a row the scan did not reach is still restorable.
    /// Restores every file the record wrote, and records the restore as a fix of its own.
    ///
    /// Validates all backups before writing any of them, so a multi-file fix cannot half-restore because the
    /// second file would not parse. The restore itself goes through `AtomicWriter`, so it is backed up too and
    /// can be undone in turn.
    nonisolated static func undo(_ record: FixRecord, force: Bool = false, now: Date = Date()) throws -> FixRecord {
        let state = state(for: record)
        switch state {
        case .available, .unchecked: break
        case .changedSinceFix(let path):
            guard force else {
                throw Refusal(description: "\(FS.abbreviate(path)) has changed since this fix ran; restoring the backup would discard that change.")
            }
        case .unreadable(let path):
            guard force else {
                throw Refusal(description: "\(FS.abbreviate(path)) could not be read to check whether it changed.")
            }
        case .undone, .unavailable:
            throw Refusal(description: state.reason ?? "This fix cannot be undone.")
        }

        // Validate everything first.
        var payloads: [(write: FileWrite, data: Data?)] = []
        guard let writes = record.writesPendingUndo else {
            throw Refusal(description: "the recorded Undo progress is invalid; no files will be restored")
        }
        for write in writes {
            if let reason = redirectedDestinationReason(for: write) ?? unsafeFileReason(for: write) {
                throw Refusal(description: reason)
            }
            switch write.change {
            case .replaced:
                guard let backup = write.backupPath, let data = FS.readData(URL(fileURLWithPath: backup), budgeted: false) else {
                    throw Refusal(description: "the backup for \(FS.abbreviate(write.path)) could not be read")
                }
                try validate(data, for: write.path)
                if let expected = write.shaBefore, FS.sha256(data) != expected {
                    throw Refusal(description: "the backup for \(FS.abbreviate(write.path)) has changed since this fix ran; refusing to restore it")
                }
                payloads.append((write, data))
            case .created, .linked:
                payloads.append((write, nil))
            case .trashed:
                throw Refusal(description: "\(FS.abbreviate(write.path)) is in the Trash; put it back from Finder.")
            case .unlinked:
                throw Refusal(description: "\(FS.abbreviate(write.path)) was a link an undo removed; apply the fix again from Doctor.")
            }
        }

        // Then write, in reverse order, inside a recorder so the restore is itself a record.
        let recorder = WriteRecorder()
        func restoreRecord(finished: Bool) -> FixRecord {
            FixRecord(id: UUID().uuidString, appliedAt: now, origin: .undo(of: record.id),
                      fixID: "undo|" + record.fixID,
                      fixLabel: "Undo “\(record.fixLabel)”" + (finished ? "" : " (did not finish)"),
                      fixKind: record.fixKind,
                      findingID: record.findingID, findingTitle: record.findingTitle, agent: record.agent,
                      writes: recorder.recorded, metrics: record.metrics,
                      before: record.after, after: [],
                      // Said in the record as well as the label: the recheck reads this, and a restore that
                      // stopped part-way was otherwise judged like a finished one ("Check complete").
                      applyFinished: finished)
        }
        var completed = 0
        do {
            try WriteJournal.$recorder.withValue(recorder) {
                for (write, data) in payloads.reversed() {
                    if let reason = redirectedDestinationReason(for: write) ?? unsafeFileReason(for: write) { throw Refusal(description: reason) }
                    if write.change == .linked {
                        try SkillLinks.remove(write)
                    } else if let data {
                        try AtomicWriter.write(data, to: URL(fileURLWithPath: write.path)) { target in
                            if let reason = redirectedDestinationReason(for: write) ?? unsafeFileReason(for: write) {
                                throw Refusal(description: reason)
                            }
                            guard target.path == write.path else {
                                throw Refusal(description: "\(FS.abbreviate(write.path)) changed destination before restoring this backup; nothing was written.")
                            }
                        }
                    } else if FixPlanner.isPresent(URL(fileURLWithPath: write.path)) {
                        // The fix created this file; the undo puts it in the Trash, which is recoverable,
                        // rather than deleting something the user may have edited since.
                        let url = URL(fileURLWithPath: write.path)
                        let trashed = try createdFileMover.map { try $0(url) } ?? Trash.move(url)
                        WriteJournal.record(FileWrite(path: write.path, change: .trashed, backupPath: nil,
                                                      trashPath: trashed?.path, shaBefore: write.shaAfter,
                                                      shaAfter: nil, bytesAfter: nil))
                    }
                    // An already-absent created file is completed too; a retry must not trash a new file
                    // someone puts at that path after this attempt.
                    completed += 1
                }
            }
        } catch {
            guard completed > 0 else { throw error }
            var original = record
            original.undoneWriteCount += completed
            throw PartialFailure(underlying: error, original: original, restore: restoreRecord(finished: false))
        }

        return restoreRecord(finished: true)
    }
}
