import Foundation

// MARK: - Asking macOS for the folders Herdway reads
//
// Herdway scans project folders wherever the agents have been used, and on this Mac 2,293 of the files a launch
// opens live under `~/Desktop`. macOS guards Desktop, Documents and Downloads: the *first* access blocks inside
// `open()` until a person answers a dialog. Tripped over during a scan that is itself the reason the window has
// not appeared yet, that reads as a hang — which is exactly what four launches did.
//
// So Herdway asks first, on purpose, on a thread of its own, and says on screen that it is waiting. While a
// folder's answer is outstanding the scan does not touch it: it marks the files as waiting and carries on, and
// re-scans once the answer arrives.
//
// What this cannot do: skip or pre-answer the question. macOS asks it, a person answers it, and an ad-hoc
// signed build is asked again after every build because its code identity is the binary's hash — and after any
// other build of Herdway is answered, since macOS keeps one answer per app. See `CodeIdentity`, which is what lets
// the app say so rather than leaving it to be guessed.
//
// What it can do is not ask for a folder it has no reason to open. The agents record their own project roots
// in files that are not themselves guarded — `~/.claude.json`, Codex's `config.toml`, Antigravity's
// `~/.gemini/config/projects`, OpenCode's database — so the set of folders worth asking about is known before the first
// question is put. A dialog raised over a folder holding nothing Herdway reads is not a neutral cost: it is
// the kind a person answers "Don't Allow" to, and that refusal then stands for every later build too.

/// A macOS-protected folder Herdway reads during a scan.
enum ProtectedFolder: String, CaseIterable, Codable, Sendable, Identifiable {
    case desktop, documents, downloads

    var id: String { rawValue }
    /// Non-localized filesystem folder name under a home directory (`Desktop`, `Documents`, `Downloads`).
    var directoryName: String { rawValue.capitalized }
    var displayName: String { HerdwayL10n.string(directoryName) }
    var url: URL { FS.home.appending(path: directoryName) }

    /// System Settings ▸ Privacy & Security ▸ Files & Folders. macOS keeps a refusal as firmly as a grant and does
    /// not show the dialog again, and once every build carries one identity that refusal outlives rebuilds too,
    /// so this pane is the only way back in.
    static let privacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!
}

/// Whether macOS has let Herdway into one folder yet.
enum FolderAccessState: Codable, Sendable, Hashable {
    /// Not asked yet.
    case notProbed
    /// The call is outstanding. A consent dialog is probably on screen.
    case waiting(since: Date)
    case granted(seconds: TimeInterval)
    case denied(String)
    /// No such folder on this Mac; nothing to ask for.
    case absent
    /// The folder is there, but nothing Herdway reads lives under it, so it was never asked for.
    case notNeeded

    var isWaiting: Bool { if case .waiting = self { return true } else { return false } }
    var isDenied: Bool { if case .denied = self { return true } else { return false } }
    var isResolved: Bool {
        switch self { case .granted, .denied, .absent, .notNeeded: true; case .notProbed, .waiting: false }
    }
    var label: String {
        switch self {
        case .notProbed: HerdwayL10n.string("not checked")
        case .waiting(let since): HerdwayL10n.format("waiting %@", Format.duration(Date().timeIntervalSince(since)))
        case .granted(let s): HerdwayL10n.format("granted in %@", Format.duration(s))
        case .denied(let e): HerdwayL10n.format("denied · %@", e)
        case .absent: HerdwayL10n.string("no such folder")
        case .notNeeded: HerdwayL10n.string("not asked for — nothing Herdway reads is in it")
        }
    }
}

/// Asks macOS for each protected folder at most once per launch, when a scan first needs it, without blocking anything else.
///
/// A lock-protected singleton rather than an actor: `GuardedIO` consults it from synchronous scanner code that
/// runs on task-group threads all over the code base, and making every scanner `async` to reach an actor would
/// change their signatures for one lookup.
final class FolderAccessProbe: @unchecked Sendable {
    static let shared = FolderAccessProbe()

    private let lock = NSLock()
    private var states: [ProtectedFolder: FolderAccessState] = [:]

    func snapshot() -> [ProtectedFolder: FolderAccessState] {
        lock.lock(); defer { lock.unlock() }
        return states
    }

    func state(of folder: ProtectedFolder) -> FolderAccessState {
        lock.lock(); defer { lock.unlock() }
        return states[folder] ?? .notProbed
    }

    /// True while at least one folder's answer is still outstanding.
    var isWaitingForAnyone: Bool { snapshot().values.contains { $0.isWaiting } }

    /// The sentence to show while a dialog may be on screen, or nil when nothing is outstanding.
    var waitingMessage: String? { Self.waitingMessage(for: waitingFolders) }

    /// The same sentence for a set of folders the caller already holds, so a state and the sentence about it can
    /// come from one snapshot rather than two reads an answer could land between.
    static func waitingMessage(for folders: Set<ProtectedFolder>) -> String? {
        let waiting = folders.map(\.displayName).sorted()
        guard !waiting.isEmpty else { return nil }
        // "Desktop, Documents and Downloads": all three are outstanding on a first launch, and joining each pair
        // with "and" read "Desktop and Documents and Downloads".
        if waiting.count == 1 {
            return HerdwayL10n.format("Waiting for macOS to grant access to your %@ folder", waiting[0])
        }
        return HerdwayL10n.format("Waiting for macOS to grant access to your %@ folders", Format.list(waiting))
    }

    /// Why a read of `path` should not be attempted right now, or nil.
    ///
    /// This is what keeps a single pending dialog from costing the scan a deadline per file: with 2,293 files
    /// under `~/Desktop` and a 2 s deadline each, waiting on every one of them would be far worse than the
    /// stall it replaces.
    func reasonToSkip(path: String) -> String? {
        guard let folder = Self.folder(containing: path) else { return nil }
        guard state(of: folder).isWaiting else { return nil }
        return HerdwayL10n.format("waiting for macOS to grant access to your %@ folder", folder.displayName)
    }

    static func folder(containing path: String) -> ProtectedFolder? {
        ProtectedFolder.allCases.first { path == $0.url.path || path.hasPrefix($0.url.path + "/") }
    }

    /// The protected folders at least one of `paths` lives under — the only ones worth a dialog.
    ///
    /// On this Mac the agents' records named 61 project roots for Claude, 358 for Codex, 33 for Gemini CLI and one
    /// for OpenCode; 188 of Codex's are under `~/Documents` and six under `~/Downloads`, so all three are
    /// asked for here. On a Mac that keeps its work in one place, two of the three questions are never put.
    static func needed(for paths: some Sequence<String>) -> Set<ProtectedFolder> {
        var out: Set<ProtectedFolder> = []
        for p in paths {
            if let f = folder(containing: p) { out.insert(f) }
            if out.count == ProtectedFolder.allCases.count { break }
        }
        return out
    }

    /// Asks for each folder in `needed`, concurrently, returning once each has answered or `settle` seconds
    /// have passed. A folder outside `needed` is never opened, so no dialog is raised for it.
    ///
    /// Returning early is the point: a folder whose dialog is still on screen leaves its state `.waiting`, the
    /// scan skips it and says so, and `awaitAnswers(for:)` triggers the rescan when the answer finally arrives.
    ///
    /// `needed` defaults to all three so that a caller with no project list — the smoke scan, a test — keeps
    /// the old behaviour of asking for everything.
    func probe(needed: Set<ProtectedFolder> = Set(ProtectedFolder.allCases), settle: TimeInterval = 1.2) async {
        for folder in claim(needed: needed) {
            let started = DispatchTime.now()
            let thread = Thread { [weak self] in
                let path = folder.url.path
                let fd = path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9
                if fd >= 0 {
                    close(fd)
                    self?.set(folder, .granted(seconds: seconds))
                } else {
                    self?.set(folder, .denied(String(cString: strerror(errno))))
                }
            }
            thread.stackSize = 256 * 1024
            thread.name = "herdway.folder-probe"
            thread.start()
        }
        await settleWait(settle)
    }

    /// Waits until every folder has answered, the timeout expires, or the caller cancels.
    private func settleWait(_ seconds: TimeInterval) async {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, snapshot().values.contains(where: { !$0.isResolved }) {
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
        }
    }

    /// The folders whose answer is still outstanding.
    var waitingFolders: Set<ProtectedFolder> { Set(snapshot().filter { $0.value.isWaiting }.keys) }

    /// Waits (without a deadline) until none of `folders` is still waiting, or the caller cancels.
    /// Cancellation ends only this wait; the native probe still records macOS's eventual answer.
    ///
    /// Given the folders rather than reading them at the call: an answer that lands between the scan skipping a
    /// folder and this starting would otherwise leave nothing to wait for, and the caller would take that for
    /// "nothing was skipped" — the waiting line stayed on screen over an answer already given.
    func awaitAnswers(for folders: Set<ProtectedFolder>) async {
        while folders.contains(where: { state(of: $0).isWaiting }) {
            // A cancelled sleep throws immediately on every iteration. Ignoring that error spins
            // until the person answers the dialog instead of releasing the cancelled waiter.
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
        }
    }

    private func set(_ folder: ProtectedFolder, _ state: FolderAccessState) {
        lock.lock(); states[folder] = state; lock.unlock()
    }

    /// The folders this call asks for, marked waiting in the same critical section so two scans cannot both ask.
    /// Synchronous, because `NSLock` may not be taken from an async context — a lock held across a suspension
    /// point is a deadlock waiting to happen.
    private func claim(needed: Set<ProtectedFolder>) -> [ProtectedFolder] {
        lock.lock(); defer { lock.unlock() }
        let decision = Self.claim(states: states, needed: needed, now: Date()) { FS.isDirectory($0.url) }
        states = decision.states
        return decision.ask
    }

    /// Which folders to ask for, and every folder's state once they are being asked. Pure, so the rule can be
    /// held by a test without opening a protected folder.
    ///
    /// Each folder is asked for at most once per launch — but when a scan first needs it, not only at the first
    /// scan. The probe used to run once per process and settle everything then, so a folder the launch had no
    /// reason to open stayed "not needed" for good: when a later rescan found a project in `~/Documents`, its
    /// reads went ahead unguarded and met macOS's dialog mid-scan, each waiting out its deadline until the
    /// scan's budget refused every read left, with no waiting line on screen and nothing to rescan once the
    /// person had answered. A folder that has answered, or is waiting to, is left as it is.
    static func claim(states: [ProtectedFolder: FolderAccessState], needed: Set<ProtectedFolder>, now: Date,
                      exists: (ProtectedFolder) -> Bool) -> (states: [ProtectedFolder: FolderAccessState], ask: [ProtectedFolder]) {
        var out = states
        var ask: [ProtectedFolder] = []
        for folder in ProtectedFolder.allCases {
            switch out[folder] ?? .notProbed {
            case .notProbed, .notNeeded:
                if !needed.contains(folder) { out[folder] = .notNeeded }
                else if !exists(folder) { out[folder] = .absent }
                else { out[folder] = .waiting(since: now); ask.append(folder) }
            case .waiting, .granted, .denied, .absent:
                break
            }
        }
        return (out, ask)
    }

    /// Test seam: forget every answer so a suite can drive the probe itself.
    func resetForTesting() {
        lock.lock(); states = [:]; lock.unlock()
    }

    /// Test seam: stand in for macOS's answer, on a probe of the test's own rather than the shared one.
    func setForTesting(_ folder: ProtectedFolder, _ state: FolderAccessState) { set(folder, state) }
}
