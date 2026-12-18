import Testing
import Foundation
@testable import Herdway

/// Set alongside `TestSandbox.root`; `atexit` takes a C function pointer, which cannot capture context.
private nonisolated(unsafe) var workNotesRootForCleanup = URL(fileURLWithPath: "/dev/null")
private nonisolated(unsafe) var sandboxRootForCleanup = URL(fileURLWithPath: "/dev/null")

/// One temporary Application Support root for the whole test process.
///
/// The suite used to write into `~/Library/Application Support/Herdway`: every `AtomicWriter.write` in
/// `EditorTests` left a copy of its temp file in the user's real Backups folder, and `SmokeTests` rewrote the
/// user's session cache. Referencing `root` installs the override exactly once — a `static let` initialiser
/// runs under `swift_once` — so tests running in parallel share one sandbox instead of racing on the global.
enum TestSandbox {
    /// Work notes deliberately refuse OS temporary roots; exercise them in a disposable non-temporary folder,
    /// falling back to a home-local folder when `/Users/Shared` is not writable (e.g. restricted CI).
    static let workNotesRoot: URL = {
        let fm = FileManager.default
        let name = "herdway-worknotes-tests-" + UUID().uuidString
        let preferredParent = URL(fileURLWithPath: "/Users/Shared")
        let fallbackParent = fm.homeDirectoryForCurrentUser.appending(path: ".herdway-test-worknotes")
        let root: URL
        let preferred = preferredParent.appending(path: name)
        if (try? fm.createDirectory(at: preferred, withIntermediateDirectories: true)) != nil {
            root = preferred
            removeStaleDirectories(in: preferredParent, prefix: "herdway-worknotes-tests-", except: root)
        } else {
            root = fallbackParent.appending(path: name)
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            removeStaleDirectories(in: fallbackParent, prefix: "herdway-worknotes-tests-", except: root)
        }
        workNotesRootForCleanup = root
        atexit { try? FileManager.default.removeItem(at: workNotesRootForCleanup) }
        return root
    }()

    static let root: URL = {
        let dir = FileManager.default.temporaryDirectory.appending(path: "herdway-tests-appsupport-\(UUID().uuidString)")
        sandboxRootForCleanup = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Snapshot the user's folder before redirecting, so a later test can prove the run touched nothing.
        _ = userBackupsAtInstall
        _ = userCacheAtInstall
        FS.applicationSupportOverride = dir
        // A hosted XCTest process is normally killed rather than returned from, so atexit does not fire and
        // every run used to leave a few megabytes of session cache in TMPDIR. Sweeping the previous runs'
        // roots on the way in is what actually keeps the count at one.
        removeStaleRoots(except: dir)
        atexit { try? FileManager.default.removeItem(at: sandboxRootForCleanup) }
        return dir
    }()

    /// Everything a test writes to disk lives under here, so one sweep removes all of it.
    static func tempDirectory(_ purpose: String) -> URL {
        let dir = root.appending(path: "scratch/\(purpose)-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A fixture must explicitly opt into every source it reads. Production's omitted parameters
    /// mean the real home; that made cache/recovery tests scan unrelated stores even without SmokeTests.
    static func sessionIndexer(cacheDirectory: URL? = nil, claudeProjectsRoot: URL? = nil,
                               codexHome: URL? = nil, antigravityRoots: [URL]? = nil,
                               openCodeDatabase: URL? = nil, copilotDatabase: URL? = nil,
                               cursorUserDirectory: URL? = nil,
                               audit: SessionAudit.Policy = .standard) -> SessionIndexer {
        let absent = root.appending(path: "absent-agent-stores")
        return SessionIndexer(cacheDirectory: cacheDirectory,
                              claudeProjectsRoot: claudeProjectsRoot ?? absent.appending(path: "claude/projects"),
                              codexHome: codexHome ?? absent.appending(path: "codex"),
                              antigravityRoots: antigravityRoots ?? [],
                              openCodeDatabase: openCodeDatabase ?? absent.appending(path: "opencode.db"),
                              copilotDatabase: copilotDatabase ?? absent.appending(path: "copilot.db"),
                              cursorUserDirectory: cursorUserDirectory ?? absent.appending(path: "cursor"),
                              audit: audit)
    }

    /// A preferences domain no other test, run or copy of the app uses: the test bundle's own identifier, which
    /// project.yml derives from the app's, then `purpose` and a UUID. cfprefsd ignores CFFIXED_USER_HOME, so a
    /// `UserDefaults` written under it is a plist in the real ~/Library/Preferences until the test removes it.
    static func defaultsDomain(_ purpose: String? = nil) -> String {
        [Bundle(for: BundleToken.self).bundleIdentifier ?? "herdway.tests", purpose, UUID().uuidString]
            .compactMap { $0 }.joined(separator: ".")
    }

    private final class BundleToken {}

    /// Removes the sandbox roots earlier runs left behind, and only those.
    ///
    /// Two traps, both hit in practice. `temporaryDirectory` yields `/var/folders/…` while the directory
    /// listing yields `/private/var/folders/…`, so comparing the URLs let the sweep delete the root it had
    /// just created; the comparison is on resolved paths. And the prefix has to be the full
    /// `herdway-tests-appsupport-`, not `herdway-`, or a concurrent run's fixtures go with it.
    private static func removeStaleRoots(except current: URL) {
        removeStaleDirectories(in: FileManager.default.temporaryDirectory, prefix: "herdway-tests-appsupport-", except: current)
    }

    private static func removeStaleDirectories(in parent: URL, prefix: String, except current: URL) {
        let fm = FileManager.default
        let keep = current.resolvingSymlinksInPath().standardizedFileURL.path
        let cutoff = Date().addingTimeInterval(-3600)   // a root younger than this may belong to a live run
        for u in (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where u.lastPathComponent.hasPrefix(prefix) {
            guard u.resolvingSymlinksInPath().standardizedFileURL.path != keep else { continue }
            let modified = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < cutoff else { continue }
            try? fm.removeItem(at: u)
        }
    }

    /// The folder the app itself uses. Tests assert this stays untouched.
    static var userApplicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appending(path: "Herdway")
    }

    /// Names in the user's real backup folder before the sandbox took over. Files left there by *earlier*
    /// runs are history, not something this run can assert about; only new entries are a failure.
    static let userBackupsAtInstall: Set<String> = Set(userBackupNames())

    static func userBackupNames() -> [String] {
        FS.children(of: userApplicationSupport.appending(path: "Backups")).map(\.lastPathComponent)
    }

    /// Entries this run added to the user's real backup folder. Must always be empty.
    static func strayTestBackups() -> [String] {
        userBackupNames().filter { !userBackupsAtInstall.contains($0) }
    }

    /// name → modification time of the user's real cache files, before the sandbox took over. The session
    /// index and the MCP bench store live here; a test run must not rewrite either.
    static let userCacheAtInstall: [String: Date] = userCacheStamps()

    static func userCacheStamps() -> [String: Date] {
        Dictionary(FS.children(of: userApplicationSupport.appending(path: "Cache")).map {
            ($0.lastPathComponent, FS.modificationDate($0) ?? .distantPast)
        }, uniquingKeysWith: { a, _ in a })
    }

    /// Cache files this run created or rewrote. Must always be empty.
    static func touchedUserCacheFiles() -> [String] {
        userCacheStamps().filter { userCacheAtInstall[$0.key] != $0.value }.keys.sorted()
    }
}

/// Redirects everything Herdway persists — config backups, the session cache, MCP bench results — into
/// `TestSandbox.root` for every test in the suite it is applied to.
struct SandboxedWrites: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: () async throws -> Void) async throws {
        _ = TestSandbox.root
        // `GuardedIO`'s timeout budget is process-global and is cleared by `InventoryScanner.scan()`, which is
        // right for the app — every scan starts there — and wrong for a test process, where the suites run in
        // parallel. A live scan that meets a pending macOS folder-consent dialog spends its eight timeouts on
        // `~/Desktop` instruction files, and from then on every read anywhere in the process is skipped: a
        // fixture test's read of a file it had just written comes back empty and the failure looks like a
        // parser bug. Each test starts with the clean budget the app gives each scan.
        GuardedIO.state.beginScan()
        try await TestDefaults.withScope { try await function() }
    }
}

extension SuiteTrait where Self == SandboxedWrites {
    /// Use on any suite that exercises a code path which writes to disk.
    static var sandboxedWrites: Self { SandboxedWrites() }
}

extension TestTrait where Self == SandboxedWrites {
    static var sandboxedWrites: Self { SandboxedWrites() }
}

@Suite(.sandboxedWrites)
struct WriteIsolationTests {
    @Test func theHostedAppRecognizesTheTestRunner() {
        #expect(HerdwayApp.isHostingTests, "a test host must not run the app's own background scan")
    }

    @Test func herdwayWritesLandInTheSandboxNotTheUserFolder() throws {
        let sandbox = TestSandbox.root
        #expect(Backups.root.path.hasPrefix(sandbox.path), "Backups.root escaped the sandbox: \(Backups.root.path)")
        #expect(FS.cachesDirectory.path.hasPrefix(sandbox.path), "cachesDirectory escaped the sandbox: \(FS.cachesDirectory.path)")
        #expect(!Backups.root.path.hasPrefix(TestSandbox.userApplicationSupport.path))

        // A real backup of a real file must land in the sandbox.
        let source = sandbox.appending(path: "source-\(UUID().uuidString).json")
        try #"{"a":1}"#.write(to: source, atomically: true, encoding: .utf8)
        let dest = try #require(try Backups.backup(source))
        #expect(dest.path.hasPrefix(sandbox.path))
        #expect(FS.exists(dest))
    }

    /// The acceptance criterion for T7: a test run adds nothing to the user's backup folder. Entries left by
    /// runs before this change are history and are excluded; anything new is a regression.
    @Test func userBackupFolderGainsNothingFromThisRun() throws {
        // Force the write path the old suite polluted through.
        let f = TestSandbox.root.appending(path: "settings-\(UUID().uuidString).json")
        try #"{"model":"claude-opus-5"}"#.write(to: f, atomically: true, encoding: .utf8)
        try ClaudeSettingsEditor.set(file: f.path, key: "skillListingBudgetFraction", jsonValue: "0.02")
        let strays = TestSandbox.strayTestBackups()
        #expect(strays.isEmpty, "\(strays.count) file(s) written to \(FS.abbreviate(TestSandbox.userApplicationSupport.path))/Backups by this run: \(strays.prefix(3))")
    }

    /// The test host's own `AppModel` creates these shared stores before the sandbox is installed. The notice
    /// ledger's path was fixed then, so every test model saved its ledger over the owner's real one and the
    /// installed app forgot which quota warnings it had already given (bug check, 5 December 2026).
    @Test func sharedStoresCreatedBeforeTheSandboxResolveInsideIt() async {
        let sandbox = TestSandbox.root.path
        #expect(await QuotaNoticeStore.shared.file.path.hasPrefix(sandbox))
        #expect(await ContinueActivity.shared.file.path.hasPrefix(sandbox))
    }

    /// `SmokeTests` runs the real `SessionIndexer`, which persists its index. That index must land in the
    /// sandbox, not on top of the one the installed app is using.
    @Test func userCacheIsNotRewrittenByTheSuite() async {
        let idx = await TestSandbox.sessionIndexer().index(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(idx.indexedAt != nil)
        // Where the index actually landed is the property under test, and it is attributable to this process.
        let cache = FS.cachesDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let sandbox = TestSandbox.root.resolvingSymlinksInPath().standardizedFileURL.path
        #expect(cache.hasPrefix(sandbox), "the indexer wrote to \(cache), outside the sandbox at \(sandbox)")

        // The user's own folder is a shared resource: another Herdway — the installed app, or a second test run
        // — can rewrite it while this one is mid-flight, so a difference here is reported, not asserted.
        let touched = TestSandbox.touchedUserCacheFiles()
        if !touched.isEmpty {
            print("NOTE \(FS.abbreviate(TestSandbox.userApplicationSupport.path))/Cache changed during this run: \(touched). "
                  + "This run wrote to \(cache); if no other Herdway process was running, investigate.")
        }
    }
}
