import Foundation

/// What one fix did to one file.
///
/// The path is the one `AtomicWriter` actually wrote, after symlinks are resolved. A config symlinked into a
/// dotfiles repo is written *through* the link, and an undo that restored the link's own path would replace
/// the link with a regular file — the defect `AtomicWriter.resolvingSymlinks` exists to avoid, reintroduced
/// from the other end.
struct FileWrite: Codable, Hashable, Sendable, Identifiable {
    enum Change: String, Codable, Sendable {
        /// The file existed and was replaced. `backupPath` holds what it was.
        case replaced
        /// The file did not exist. Undoing it puts the new file in the Trash rather than deleting it.
        case created
        /// The file was moved to the Trash. macOS owns it from there; Herdway reveals it and does not move it back.
        case trashed
        /// A symbolic link the fix made, pointing at `linkTarget`. Undo removes the link alone, never what it points at,
        /// and only while it still points there.
        case linked
        /// A link an undo removed. Applying the fix again makes it again.
        case unlinked
    }

    var id: String { path + "|" + change.rawValue }
    var path: String
    var change: Change
    var backupPath: String?
    var trashPath: String?
    var shaBefore: String?
    var shaAfter: String?
    var bytesAfter: Int64?
    /// What a `linked` or `unlinked` path points at, as written in the link.
    var linkTarget: String? = nil
}

/// Collects the writes of one fix.
///
/// A lock-guarded class rather than an actor because `AtomicWriter.write` is a synchronous static called from
/// synchronous editor functions; an actor would make every one of them `async`. Same shape as
/// `FS.applicationSupportOverride` and `GuardedIO`'s recorder.
final class WriteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var writes: [FileWrite] = []

    func record(_ write: FileWrite) {
        lock.lock(); defer { lock.unlock() }
        writes.append(write)
    }

    var recorded: [FileWrite] {
        lock.lock(); defer { lock.unlock() }
        return writes
    }
}

/// The recorder in force for the current fix, if any.
///
/// A task-local rather than a global: two fixes applied from different tasks record into their own lists, and
/// a test running in parallel with another cannot see writes that are not its own. It is *not* inherited by
/// `Task.detached`, which is why nothing that writes a file may be moved into one — the only detached work on
/// the fix path is `ProcessTerminator`'s `ps` sample, which writes nothing.
enum WriteJournal {
    @TaskLocal static var recorder: WriteRecorder?

    /// True while a fix is being applied. Checked before hashing a file, so a write outside a fix — there are
    /// none today, but the check is what keeps it that way — costs exactly what it did before.
    static var isRecording: Bool { recorder != nil }

    static func record(_ write: FileWrite) { recorder?.record(write) }
}
