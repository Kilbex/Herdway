import Foundation
import Testing
@testable import Herdway

/// What git says now (HANDOFF_PLAN T99): the three read-only questions against real checkouts built in a scratch
/// folder — a modified, an untracked, an ignored, a committed-since and a clean file, a deleted and a moved one, a
/// submodule-style nested checkout, a linked worktree, a gone folder, a path outside any checkout — and the rules
/// around them: nothing is written, nothing a checkout configures is started, a failed call is never "ignored", and
/// every state carries the time it was read.
@Suite(.sandboxedWrites)
struct GitStateTests {
    @Test func workNoteGitReadsOnlySelectedFilesAndLeavesSharedCoverageUntouched() async throws {
        let fixture = try checkout(), calls = Calls()
        let run = try runner(counting: calls)
        let files = ["modified.swift", "untracked.swift"].map {
            ChangedFile(path: fixture.repo.appending(path: $0).path, tally: tally(at: fixture.edited), sources: [])
        }
        let other = "/unrelated/protected/file"
        let previous = GitSnapshot(locations: [other: Located(location: .notChecked(.guarded), at: Date())])
        let original = previous
        let located = Calls()
        let snapshot = await WorkNoteGit.read(files: files, previous: previous, resolve: { Self.git },
            runnerFactory: { _ in run }, locate: { path, inside in
                located.note([path])
                return GitLocator.locate(path, insideProject: inside, canRead: { _ in nil })
            })
        #expect(Set(located.list.flatMap { $0 }) == Set(files.map(\.path)))
        #expect(snapshot.state(of: files[0].path, tally: files[0].tally).state == .modified(deleted: false))
        #expect(snapshot.state(of: files[1].path, tally: files[1].tally).state == .untracked)
        #expect(!calls.list.isEmpty && snapshot.locations[other] == nil)
        #expect(previous == original)
    }

    @Test func workNoteGitKeepsFreshAnswersButRejectsANewerEditWithinTheSameSecond() async {
        let root = scratch("note-git-subsecond").path
        let path = root + "/file"
        let second = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 1)
        let oldEdit = second.addingTimeInterval(0.1), checked = second.addingTimeInterval(0.2)
        let newerEdit = second.addingTimeInterval(0.3)
        let location = GitLocation.checkout(root: root, relative: "file", exists: true, folderExists: true)
        var checkout = GitCheckout(root: root, checkedAt: checked, logSince: second.addingTimeInterval(-86400),
            signature: GitPass.signature(paths: [path], newest: oldEdit))
        checkout.status = ["file": "??"]
        let previous = GitSnapshot(locations: [path: Located(location: location, at: checked)], checkouts: [root: checkout])
        let calls = Calls()
        let run: GitRunner = { args, _, _ in
            calls.note(args)
            return ShellResult(status: 0, stdout: Data(" M file\0".utf8), stderr: Data(), timedOut: false, duration: 0)
        }
        let first = ChangedFile(path: path, tally: tally(at: oldEdit), sources: [])
        let kept = await WorkNoteGit.read(files: [first], previous: previous, resolve: { "/fixture/git" },
            runnerFactory: { _ in run }, locate: { _, _ in location }, isLocal: { _ in true })
        #expect(calls.list.isEmpty && kept.checkouts[root]?.checkedAt == checked)
        let changed = ChangedFile(path: path, tally: tally(at: newerEdit), sources: [])
        let fresh = await WorkNoteGit.read(files: [changed], previous: previous, resolve: { "/fixture/git" },
            runnerFactory: { _ in run }, locate: { _, _ in location }, isLocal: { _ in true })
        #expect(calls.list.count == 1)
        #expect(fresh.state(of: path, tally: changed.tally).state == .modified(deleted: false))
        #expect(previous.checkouts[root]?.status == ["file": "??"])
    }

    @Test func workNoteGitHonorsFolderGuardsAndMissingTools() async {
        let calls = Calls(), file = ChangedFile(path: "/fixture/protected/file", tally: tally(at: Date()), sources: [])
        let factory: @Sendable (String) -> GitRunner = { _ in { args, _, _ in calls.note(args); return nil } }
        let guarded = await WorkNoteGit.read(files: [file], previous: GitSnapshot(), resolve: { "/fixture/git" },
            runnerFactory: factory, locate: { _, _ in .notChecked(.folderAccess("Desktop")) })
        #expect(guarded.state(of: file.path, tally: file.tally).state == .notChecked(.folderAccess("Desktop")))
        let missing = await WorkNoteGit.read(files: [file], previous: GitSnapshot(), resolve: { nil },
            runnerFactory: factory, locate: { _, _ in calls.note(["locate"]); return .outsideCheckout })
        #expect(missing.unavailable == .gitMissing && calls.list.isEmpty)
    }

    @Test func workNoteGitDeadlineIncludesResolutionLocationAndCommands() async {
        let root = scratch("note-git-deadline").path
        let file = ChangedFile(path: root + "/file", tally: tally(at: Date()), sources: [])
        for stage in ["resolve", "locate", "command"] {
            let calls = Calls(), started = Date()
            let result = await WorkNoteGit.read(files: [file], previous: GitSnapshot(), resolve: {
                if stage == "resolve" { try? await Task.sleep(for: .milliseconds(80)) }
                return "/fixture/git"
            }, deadline: 0.02, runnerFactory: { _ in { _, _, timeout in
                calls.note([String(timeout)])
                try? await Task.sleep(for: .milliseconds(80))
                return nil
            } }, locate: { _, _ in
                if stage == "locate" { Thread.sleep(forTimeInterval: 0.08) }
                return .checkout(root: root, relative: "file", exists: true, folderExists: true)
            }, isLocal: { _ in true })
            #expect(result.unavailable == .timedOut)
            #expect(Date().timeIntervalSince(started) < 1)
            try? await Task.sleep(for: .milliseconds(100))
            if stage == "command" {
                #expect(calls.list.count == 1)
                #expect((calls.list.first?.first.flatMap(Double.init) ?? 1) <= 0.02)
            } else { #expect(calls.list.isEmpty) }
        }
    }

    /// A git these tests may run: never the `/usr/bin/git` shim, exactly as the app decides.
    private static let git: String? = {
        let candidates = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                          "/Library/Developer/CommandLineTools/usr/bin/git"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Runs git to *build* a fixture: the test's own writes, in its own scratch folder.
    @discardableResult
    private func build(_ repo: URL, _ args: String...) throws -> String {
        let git = try #require(Self.git, "no git on this Mac to build a fixture with")
        let env = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "HOME": repo.path, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "PATH": "/usr/bin:/bin"]
        let result = try Shell.runSync(git, args, cwd: repo.path, env: env, timeout: 30, stdin: nil)
        #expect(result.succeeded, "git \(args.joined(separator: " ")): \(result.stderrString)")
        return result.stdoutString
    }
    private func write(_ text: String, _ relative: String, in repo: URL) {
        let url = repo.appending(path: relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
    /// The spelling the disk has for a folder under the sandbox (`/private/var/…`), which is what git reports.
    private func scratch(_ name: String) -> URL {
        let dir = TestSandbox.tempDirectory(name)
        return URL(fileURLWithPath: GitLocator.real(dir.path) ?? dir.path)
    }
    private func runner(counting calls: Calls? = nil) throws -> GitRunner {
        let git = try #require(Self.git)
        let env = GitCommands.environment(["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "PATH": "/usr/bin:/bin"])
        return { arguments, folder, timeout in
            calls?.note(arguments)
            return try? await Shell.run(git, arguments, cwd: folder, env: env, timeout: timeout)
        }
    }
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [[String]] = []
        func note(_ arguments: [String]) { lock.lock(); all.append(arguments); lock.unlock() }
        var list: [[String]] { lock.lock(); defer { lock.unlock() }; return all }
    }
    private func tally(at: Date?, place: EditPlace = .insideProject, created: Bool = false) -> FileEditTally {
        var t = FileEditTally()
        if created { t.creates = 1 } else { t.edits = 1 }
        t.place = place
        t.lastAt = at
        t.changedAt = at
        return t
    }
    private func asking(_ files: [String: FileEditTally], session: String = "claude|s1", at: Date = Date()) -> GitPass.Asking {
        GitPass.Asking(session: session, at: at, files: files)
    }
    private let open: @Sendable (String, Bool) -> GitLocation = { path, inside in GitLocator.locate(path, insideProject: inside, canRead: { _ in nil }) }

    /// One checkout with a file in every state, edited "an hour ago" and partly committed since.
    private func checkout() throws -> (repo: URL, edited: Date) {
        let repo = scratch("git-states")
        try build(repo, "init", "-q", ".")
        write("build/\n*.log\n", ".gitignore", in: repo)
        for name in ["modified.swift", "clean.swift", "committed.swift", "deleted.swift", "moved.swift", "app/[slug]/page.tsx", "docs/sp ace.md"] { write("one\n", name, in: repo) }
        try build(repo, "add", "-A")
        // Committed two hours ago: before the edits.
        let before = Date().addingTimeInterval(-7_200)
        try build(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "first", "--date", "\(Int(before.timeIntervalSince1970)) +0000")
        _ = try build(repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--amend", "--no-edit", "--date", "\(Int(before.timeIntervalSince1970)) +0000")
        let edited = Date().addingTimeInterval(-3_600)
        write("two\n", "committed.swift", in: repo)
        write("two\n", "app/[slug]/page.tsx", in: repo)
        try build(repo, "add", "committed.swift", "app/[slug]/page.tsx")
        try build(repo, "commit", "-q", "-m", "second")
        write("changed\n", "modified.swift", in: repo)
        write("new\n", "untracked.swift", in: repo)
        write("out\n", "build/out.o", in: repo)
        write("x\n", "debug.log", in: repo)
        try FileManager.default.removeItem(at: repo.appending(path: "deleted.swift"))
        try build(repo, "mv", "moved.swift", "renamed.swift")
        return (repo, edited)
    }

    @Test func everyStateAFileCanBeIn() async throws {
        let (repo, edited) = try checkout()
        // The first commit carries the committer's "now", so "clean" is asserted against an edit made after it.
        let names = ["modified.swift", "untracked.swift", "build/out.o", "debug.log", "committed.swift", "clean.swift", "deleted.swift", "moved.swift",
                     "app/[slug]/page.tsx", "docs/sp ace.md", "never/was/here.swift", "gone.swift", ".git/config"]
        var files: [String: FileEditTally] = [:]
        for n in names { files[repo.appending(path: n).path] = tally(at: edited) }
        let later = Date().addingTimeInterval(60)
        files[repo.appending(path: "clean.swift").path] = tally(at: later)
        files[repo.appending(path: "docs/sp ace.md").path] = tally(at: nil)
        let before = try FileManager.default.attributesOfItem(atPath: repo.appending(path: ".git/index").path)[.modificationDate] as? Date
        let entries = try FileManager.default.contentsOfDirectory(atPath: repo.appending(path: ".git").path).sorted()
        let calls = Calls()
        let result = await GitPass.run([asking(files)], previous: GitSnapshot(), force: false, run: try runner(counting: calls), locate: open)
        func state(_ name: String) -> GitFileState {
            let path = repo.appending(path: name).path
            return result.snapshot.state(of: path, tally: files[path]!).state
        }
        #expect(state("modified.swift") == .modified(deleted: false))
        #expect(state("untracked.swift") == .untracked)
        #expect(state("build/out.o") == .ignored && state("debug.log") == .ignored, "there, not in status, not tracked: its own word, never clean")
        #expect(state("committed.swift") == .committedSince)
        #expect(state("app/[slug]/page.tsx") == .committedSince, "a folder named [slug] is a folder, not a character class")
        #expect(state("clean.swift") == .cleanNoCommitSince, "tracked and unchanged, with no commit since its edit")
        #expect(state("docs/sp ace.md") == .notChecked(.undated), "no time on the edit: since cannot be said")
        #expect(state("deleted.swift") == .modified(deleted: true), "an uncommitted deletion is uncommitted")
        #expect(state("moved.swift") == .modified(deleted: true), "a file git mv took away is a deletion at the path that was edited")
        #expect(state("gone.swift") == .fileGone && state("never/was/here.swift") == .folderGone)
        #expect(state(".git/config") == .notChecked(.gitFolder))
        #expect(result.asked == 1 && result.kept == 0)
        // Read-only: the index is not refreshed, nothing appears in .git, and only the three questions were asked.
        let after = try FileManager.default.attributesOfItem(atPath: repo.appending(path: ".git/index").path)[.modificationDate] as? Date
        #expect(before == after, "git status wrote a refreshed index")
        #expect(try FileManager.default.contentsOfDirectory(atPath: repo.appending(path: ".git").path).sorted() == entries)
        #expect(calls.list.count == 3)
        for rawCall in calls.list {
            #expect(rawCall.first == "--work-tree=" + repo.path)
            let call = Array(rawCall.dropFirst())
            #expect(call.starts(with: GitCommands.global), "\(call)")
            let verb = call.dropFirst(GitCommands.global.count).first { !$0.hasPrefix("-") && !$0.contains("=") }
            #expect(verb.map(GitCommands.subcommands.contains) == true, "\(call)")
        }
        // Every answer carries the time it was read.
        let answer = result.snapshot.state(of: repo.appending(path: "modified.swift").path, tally: tally(at: edited))
        #expect(answer.at != nil && abs(answer.at!.timeIntervalSinceNow) < 120)
        #expect(result.snapshot.state(of: repo.appending(path: "gone.swift").path, tally: tally(at: edited)).at != nil)
        // The session, as git has it now.
        let changed = files.map { ChangedFile(path: $0.key, tally: $0.value, sources: ["claude|s1"]) }
        #expect(EditsState.of(changed, snapshot: result.snapshot) == .someUncommitted(4), "modified, untracked, deleted and moved")
    }

    @Test func aSessionsEditsAsGitHasThem() async throws {
        let (repo, edited) = try checkout()
        func ask(_ names: [String], at: Date? = nil) async throws -> EditsState {
            var files: [String: FileEditTally] = [:]
            for n in names { files[n.hasPrefix("/") ? n : repo.appending(path: n).path] = tally(at: at ?? edited) }
            let result = await GitPass.run([asking(files)], previous: GitSnapshot(), force: false, run: try runner(), locate: open)
            return EditsState.of(files.map { ChangedFile(path: $0.key, tally: $0.value, sources: []) }, snapshot: result.snapshot)
        }
        #expect(try await ask(["committed.swift"]) == .everyCommitted)
        #expect(try await ask(["committed.swift", "clean.swift"], at: Date().addingTimeInterval(60)) == .noneUncommitted)
        #expect(try await ask(["build/out.o", "debug.log"]) == .onlyIgnored)
        #expect(try await ask(["gone.swift", "/nowhere-at-all/x.swift"]) == .nothingToCheck)
        #expect(try await ask(["committed.swift", "untracked.swift"]) == .someUncommitted(1))
        // A temporary folder and an agent's own folder are never asked about.
        var apart: [String: FileEditTally] = ["/tmp/x/a.txt": tally(at: edited, place: .temporary), "/h/.claude/memory/n.md": tally(at: edited, place: .agentHome)]
        let calls = Calls()
        let result = await GitPass.run([asking(apart)], previous: GitSnapshot(), force: false, run: try runner(counting: calls), locate: open)
        #expect(calls.list.isEmpty && result.asked == 0)
        #expect(result.snapshot.state(of: "/tmp/x/a.txt", tally: apart["/tmp/x/a.txt"]!).state == .temporary)
        #expect(result.snapshot.state(of: "/h/.claude/memory/n.md", tally: apart["/h/.claude/memory/n.md"]!).state == .agentHome)
        apart["/tmp/x/a.txt"]?.failed = 1
        #expect(EditsState.of(apart.map { ChangedFile(path: $0.key, tally: $0.value, sources: []) }, snapshot: result.snapshot) == .nothingToCheck)
    }

    @Test func aNestedCheckoutALinkedWorktreeAndAPathOutsideAnyCheckout() async throws {
        let outer = scratch("git-outer")
        try build(outer, "init", "-q", ".")
        write("x\n", "top.txt", in: outer)
        // A checkout inside a checkout, as a submodule or a vendored clone is: its files are its own checkout's.
        let inner = outer.appending(path: "vendor/lib")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        try build(inner, "init", "-q", ".")
        write("y\n", "vendor/lib/lib.c", in: outer)
        try build(outer, "add", "top.txt")
        try build(outer, "commit", "-q", "-m", "top")
        // A linked worktree is its own checkout.
        let tree = scratch("git-worktree")
        try FileManager.default.removeItem(at: tree)
        try build(outer, "worktree", "add", "-q", "-b", "side", tree.path)
        write("edited in the worktree\n", "top.txt", in: tree)
        let outside = scratch("no-git-here")
        write("z\n", "loose.txt", in: outside)
        let now = Date().addingTimeInterval(-60)
        let files = [inner.appending(path: "lib.c").path: tally(at: now), tree.appending(path: "top.txt").path: tally(at: now),
                     outer.appending(path: "top.txt").path: tally(at: now), outside.appending(path: "loose.txt").path: tally(at: now)]
        let result = await GitPass.run([asking(files)], previous: GitSnapshot(), force: false, run: try runner(), locate: open)
        func state(_ path: String) -> GitFileState { result.snapshot.state(of: path, tally: files[path]!).state }
        #expect(result.snapshot.locations[inner.appending(path: "lib.c").path]?.location.root == inner.path)
        #expect(state(inner.appending(path: "lib.c").path) == .untracked, "asked in the inner checkout, where it is an untracked file")
        #expect(result.snapshot.locations[tree.appending(path: "top.txt").path]?.location.root == tree.path)
        #expect(state(tree.appending(path: "top.txt").path) == .modified(deleted: false))
        #expect(state(outer.appending(path: "top.txt").path) == .committedSince || state(outer.appending(path: "top.txt").path) == .cleanNoCommitSince)
        #expect(state(outside.appending(path: "loose.txt").path) == .outsideCheckout)
        #expect(result.asked == 3)
    }

    @Test func aCallThatFailsIsNeverReadAsClean() async throws {
        let (repo, edited) = try checkout()
        let files = [repo.appending(path: "clean.swift").path: tally(at: edited), repo.appending(path: "build/out.o").path: tally(at: edited),
                     repo.appending(path: "modified.swift").path: tally(at: edited)]
        func failing(_ verb: String, _ stderr: String = "fatal: detected dubious ownership in repository at '/x'") throws -> GitRunner {
            let real = try runner()
            return { arguments, folder, timeout in
                if arguments.contains(verb) { return ShellResult(status: 128, stdout: Data(), stderr: Data(stderr.utf8), timedOut: false, duration: 0) }
                return await real(arguments, folder, timeout)
            }
        }
        func states(_ run: @escaping GitRunner) async -> [GitFileState] {
            let result = await GitPass.run([asking(files)], previous: GitSnapshot(), force: false, run: run, locate: open)
            return ["clean.swift", "build/out.o", "modified.swift"].map { result.snapshot.state(of: repo.appending(path: $0).path, tally: tally(at: edited)).state }
        }
        // git refuses the checkout: every file reads "not checked" with git's own reason.
        let refused = await states(try failing("status"))
        #expect(refused.allSatisfy { $0 == .notChecked(.failed("detected dubious ownership in repository at '/x'")) })
        // ls-files fails: a file it was not answered about is not "ignored".
        let unlisted = await states(try failing("ls-files", "fatal: bad pathspec"))
        #expect(unlisted[0] == .notChecked(.failed("bad pathspec")) && unlisted[1] == .notChecked(.failed("bad pathspec")))
        #expect(unlisted[2] == .modified(deleted: false), "what git status did say still stands")
        // The log fails: tracked and unchanged, and whether anything was committed since is not known.
        let unlogged = await states(try failing("log", "fatal: bad revision"))
        #expect(unlogged[0] == .notChecked(.failed("bad revision")) && unlogged[1] == .ignored)
        // No answer in time.
        let slow: GitRunner = { _, _, _ in ShellResult(status: 15, stdout: Data(), stderr: Data(), timedOut: true, duration: 10) }
        #expect(await states(slow).allSatisfy { $0 == .notChecked(.timedOut) })
        let unrunnable: GitRunner = { _, _, _ in nil }
        #expect(await states(unrunnable)[0] == .notChecked(.failed("git could not be run")))
    }

    @Test func aFolderMacOSHasNotGrantedAndAVolumeThatIsNotLocalAreNotAsked() async throws {
        let (repo, edited) = try checkout()
        let path = repo.appending(path: "modified.swift").path
        let calls = Calls()
        // Not granted: the file is not even looked for, so nothing raises the consent dialog.
        let refused = await GitPass.run([asking([path: tally(at: edited)])], previous: GitSnapshot(), force: false, run: try runner(counting: calls),
                                        locate: { path, _ in GitLocator.locate(path, canRead: { _ in .folderAccess("Desktop") }) })
        #expect(refused.snapshot.state(of: path, tally: tally(at: edited)).state == .notChecked(.folderAccess("Desktop")))
        #expect(calls.list.isEmpty)
        let remote = await GitPass.run([asking([path: tally(at: edited)])], previous: GitSnapshot(), force: false, run: try runner(counting: calls),
                                       locate: open, isLocal: { _ in false })
        #expect(remote.snapshot.state(of: path, tally: tally(at: edited)).state == .notChecked(.notLocal))
        #expect(calls.list.isEmpty, "a checkout on a network volume is not asked")
        // The protected folders are named from the path alone, and one macOS has not granted is not read: asked
        // about or not, anything but a grant is no grant.
        #expect(GitLocator.folderAccess("/var/tmp/x") == nil)
        for folder in ProtectedFolder.allCases {
            let inside = folder.url.appending(path: "project/a.swift").path
            var granted = false
            if case .granted = FolderAccessProbe.shared.state(of: folder) { granted = true }
            #expect(GitLocator.folderAccess(inside) == (granted ? nil : .folderAccess(folder.displayName)), "\(folder.displayName)")
            #expect(GitLocator.folderAccess(folder.url.path) == GitLocator.folderAccess(inside), "the folder itself is under itself")
        }
        // A file in a temporary folder or the agent's own, and a file no call changed, are never looked for: git has
        // nothing to say of them, and nothing is spent finding out where they are.
        let looked = Calls()
        let counting: @Sendable (String, Bool) -> GitLocation = { path, inside in looked.note([path]); return GitLocator.locate(path, insideProject: inside, canRead: { _ in nil }) }
        var refusedOnly = tally(at: edited); refusedOnly.edits = 0; refusedOnly.failed = 1
        let kinds = [path: tally(at: edited), repo.appending(path: "untracked.swift").path: tally(at: edited, place: .temporary),
                     repo.appending(path: "debug.log").path: tally(at: edited, place: .agentHome), repo.appending(path: "clean.swift").path: refusedOnly]
        let sorted = await GitPass.run([asking(kinds)], previous: GitSnapshot(), force: true, run: try runner(), locate: counting)
        #expect(looked.list == [[path]] && sorted.snapshot.locations.keys.sorted() == [path])
        #expect(sorted.snapshot.state(of: repo.appending(path: "untracked.swift").path, tally: tally(at: edited, place: .temporary)).state == .temporary)
        #expect(sorted.snapshot.state(of: repo.appending(path: "debug.log").path, tally: tally(at: edited, place: .agentHome)).state == .agentHome)
        #expect(GitLocator.locate("relative/path") == .notChecked(.notAsked))
        // Outside its session's project, a file in a place macOS asks about is not looked for at all: one recorded path
        // is not worth a dialog. Inside the project the scan has been there already.
        let h = "/Users/ana"
        for guarded in ["/Volumes/Work/notes/a.md", "/Volumes", "\(h)/Library/CloudStorage/Dropbox/a.md", "\(h)/Library/Mobile Documents/com~apple~CloudDocs/a.md",
                        "\(h)/Library/Containers/com.example.app/Data/a.plist", "\(h)/Library/Group Containers/group.x/a", "/Network/Servers/x/a"] {
            #expect(GitLocator.isGuarded(guarded, insideProject: false, home: h, account: h), "\(guarded)")
            #expect(!GitLocator.isGuarded(guarded, insideProject: true, home: h, account: h), "inside the project: \(guarded)")
        }
        for plain in ["\(h)/code/app/a.swift", "\(h)/Library/Application Support/x/a", "/opt/x/a", "/VolumesOther/a", "\(h)/Desktop/a.txt"] {
            #expect(!GitLocator.isGuarded(plain, insideProject: false, home: h, account: h), "\(plain)")
        }
        // A copy started with another home — a capture against a persona — never looks into the account's own three folders.
        for own in ["\(h)/Desktop/project/a.swift", "\(h)/Documents/a.md", "\(h)/Downloads/a.zip"] {
            #expect(GitLocator.isGuarded(own, insideProject: true, home: "\(h)/Library/Caches/Personas/demo", account: h), "\(own)")
            #expect(!GitLocator.isGuarded(own, insideProject: true, home: h, account: h), "its own home: the grant decides, as before")
        }
        #expect(!GitLocator.isGuarded("\(h)/Library/Caches/Personas/demo/Desktop/a", insideProject: true, home: "\(h)/Library/Caches/Personas/demo", account: h))
        // A volume that is connected, outside the project: guarded, and not looked at. One that is not connected is
        // said to be that, inside the project or out — never *folder gone*, which a person reads as work removed.
        let elsewhere = "/Volumes/Herdway Test Volume \(UUID().uuidString)/notes/a.md"
        let volume = try #require(GitLocator.volume(of: elsewhere))
        #expect(GitLocator.locate(elsewhere, insideProject: false, canRead: { _ in nil }, mounted: { ["/", volume] }) == .notChecked(.guarded))
        #expect(GitLocator.locate(elsewhere, insideProject: false, canRead: { _ in nil }, mounted: { ["/"] }) == .notChecked(.volumeGone))
        #expect(GitLocator.locate(elsewhere, insideProject: true, canRead: { _ in nil }, mounted: { ["/"] }) == .notChecked(.volumeGone))
        #expect(GitLocator.volume(of: "/Volumes") == nil && GitLocator.volume(of: "/Volumes/") == nil && GitLocator.volume(of: "/VolumesOther/x/a") == nil)
        #expect(GitLocator.mountedVolumes().contains("/"), "the system's own list of what is mounted")
        let unseen = Calls()
        let skipped = await GitPass.run([asking([elsewhere: tally(at: edited, place: .elsewhere)])], previous: GitSnapshot(), force: false,
                                        run: try runner(counting: unseen))
        #expect(skipped.snapshot.state(of: elsewhere, tally: tally(at: edited, place: .elsewhere)).state == .notChecked(.volumeGone))
        #expect(unseen.list.isEmpty && skipped.asked == 0)
        #expect(GitLocator.accountHome.hasPrefix("/"))
    }

    /// Where a checkout is, as git itself would find it — and the one checkout that is never asked.
    @Test func aCheckoutIsTheOneGitWouldUseAndTheHomeFolderIsNeverWalked() throws {
        let repo = scratch("git-roots")
        try build(repo, "init", "-q", "-b", "main", ".")
        write("x\n", "sub/f.txt", in: repo)
        try build(repo, "add", "-A"); try build(repo, "commit", "-q", "-m", "base")
        // An empty `.git` folder left in a subfolder is not a repository, and git looks past it.
        try FileManager.default.createDirectory(at: repo.appending(path: "sub/.git"), withIntermediateDirectories: true)
        let file = repo.appending(path: "sub/f.txt").path
        #expect(GitLocator.locate(file, canRead: { _ in nil }) == .checkout(root: repo.path, relative: "sub/f.txt", exists: true, folderExists: true))
        #expect(GitLocator.checkout(above: repo.appending(path: "sub").path) == repo.path)
        // A `.git` that is a file is the one a linked worktree and a submodule have.
        let linked = scratch("git-roots-linked")
        write("gitdir: \(repo.path)/.git/worktrees/linked\n", ".git", in: linked)
        #expect(GitLocator.checkout(above: linked.path) == linked.path)
        let stray = scratch("git-roots-stray")
        write("not a pointer\n", ".git", in: stray)
        #expect(GitLocator.checkout(above: stray.path) == nil, "a file named .git that points nowhere is not a checkout")
        // A checkout that is the home folder itself, or a folder above it: `git status` there would walk every folder
        // a person has, so it is never asked, whichever file brought the scan there.
        #expect(GitLocator.locate(file, canRead: { _ in nil }, home: repo.path) == .notChecked(.wholeHome))
        #expect(GitLocator.locate(file, canRead: { _ in nil }, home: repo.appending(path: "sub").path) == .notChecked(.wholeHome))
        #expect(GitLocator.locate(file, canRead: { _ in nil }, home: repo.path + "-other") == .checkout(root: repo.path, relative: "sub/f.txt", exists: true, folderExists: true))
        // A link among the folders is followed one name at a time; `..` in its target is resolved as the disk would.
        let base = scratch("git-roots-links")
        try FileManager.default.createSymbolicLink(atPath: base.appending(path: "way").path, withDestinationPath: "../" + repo.lastPathComponent + "/sub")
        #expect(GitLocator.locate(base.appending(path: "way/f.txt").path, canRead: { _ in nil })
                == .checkout(root: repo.path, relative: "sub/f.txt", exists: true, folderExists: true))
        // A linked worktree's git folder is in the checkout it was made from, and git reads there: a worktree outside
        // every guarded folder whose git folder is inside one is not asked.
        let main = scratch("git-roots-main"), tree = scratch("git-roots-tree")
        try build(main, "init", "-q", "-b", "main", ".")
        write("x\n", "f.txt", in: main)
        try build(main, "add", "-A"); try build(main, "commit", "-q", "-m", "base")
        try build(main, "worktree", "add", "-q", tree.appending(path: "wt").path, "-b", "side")
        let inTree = tree.appending(path: "wt/f.txt").path
        #expect(GitLocator.gitFolder(of: tree.appending(path: "wt").path)?.hasPrefix(main.path + "/.git/worktrees/") == true)
        #expect(GitLocator.gitFolder(of: main.path) == nil, "a checkout that holds its own git folder")
        #expect(GitLocator.locate(inTree, canRead: { _ in nil }) == .checkout(root: tree.appending(path: "wt").path, relative: "f.txt", exists: true, folderExists: true))
        let notGranted: (String) -> GitNotChecked? = { $0 == main.path || $0.hasPrefix(main.path + "/") ? .folderAccess("Documents") : nil }
        #expect(GitLocator.locate(inTree, canRead: notGranted) == .notChecked(.folderAccess("Documents")), "git would read the main checkout's .git")
        // The same worktree reached by a `.git` that is a link to its pointer file is vetted the same way.
        let linkedPointer = scratch("git-roots-linked-pointer")
        write("x\n", "f.txt", in: linkedPointer)
        try FileManager.default.createSymbolicLink(atPath: linkedPointer.appending(path: ".git").path, withDestinationPath: tree.appending(path: "wt/.git").path)
        #expect(GitLocator.gitFolder(of: linkedPointer.path)?.hasPrefix(main.path + "/.git/worktrees/") == true)
        #expect(GitLocator.locate(linkedPointer.appending(path: "f.txt").path, canRead: notGranted) == .notChecked(.folderAccess("Documents")))
        // Two links that point at each other end the walk with a reason, not a hang.
        try FileManager.default.createSymbolicLink(atPath: base.appending(path: "a").path, withDestinationPath: base.appending(path: "b").path)
        try FileManager.default.createSymbolicLink(atPath: base.appending(path: "b").path, withDestinationPath: base.appending(path: "a").path)
        #expect(GitLocator.locate(base.appending(path: "a/f.txt").path, canRead: { _ in nil })
                == .notChecked(.failed("the file could not be looked for: too many links on the way to it")))
    }

    @Test func aFreshAnswerIsKeptAndAStaleOrChangedOneIsAskedAgain() async throws {
        let (repo, edited) = try checkout()
        let path = repo.appending(path: "modified.swift").path
        let calls = Calls()
        let run = try runner(counting: calls)
        let t0 = Date()
        let first = await GitPass.run([asking([path: tally(at: edited)])], previous: GitSnapshot(), force: false, run: run, locate: open, now: t0)
        let asked = calls.list.count
        #expect(first.asked == 1 && asked >= 1)
        let again = await GitPass.run([asking([path: tally(at: edited)])], previous: first.snapshot, force: false, run: run, locate: open, now: t0.addingTimeInterval(60))
        #expect(again.asked == 0 && again.kept == 1 && calls.list.count == asked, "an answer a minute old is kept, with its own time")
        #expect(again.snapshot.state(of: path, tally: tally(at: edited)).at == t0)
        let stale = await GitPass.run([asking([path: tally(at: edited)])], previous: first.snapshot, force: false, run: run, locate: open,
                                      now: t0.addingTimeInterval(GitPass.staleAfter + 1))
        #expect(stale.asked == 1)
        let forced = await GitPass.run([asking([path: tally(at: edited)])], previous: first.snapshot, force: true, run: run, locate: open, now: t0.addingTimeInterval(60))
        #expect(forced.asked == 1, "Refresh asks again")
        // An answer that was a failure is never kept: the next scan asks again, a minute later or a second.
        let failing: GitRunner = { _, _, _ in ShellResult(status: 128, stdout: Data(), stderr: Data("fatal: index file corrupt".utf8), timedOut: false, duration: 0) }
        let failed = await GitPass.run([asking([path: tally(at: edited)])], previous: GitSnapshot(), force: false, run: failing, locate: open, now: t0)
        #expect(failed.snapshot.state(of: path, tally: tally(at: edited)).state == .notChecked(.failed("index file corrupt")))
        let retried = await GitPass.run([asking([path: tally(at: edited)])], previous: failed.snapshot, force: false, run: run, locate: open, now: t0.addingTimeInterval(60))
        #expect(retried.asked == 1 && retried.kept == 0, "a failure is not an answer to keep")
        #expect(retried.snapshot.state(of: path, tally: tally(at: edited)).state == .modified(deleted: false))
        // A session that edited another file there since: the checkout's sessions no longer look the same.
        let more = [path: tally(at: edited), repo.appending(path: "untracked.swift").path: tally(at: edited.addingTimeInterval(30))]
        let grown = await GitPass.run([asking(more)], previous: first.snapshot, force: false, run: run, locate: open, now: t0.addingTimeInterval(60))
        #expect(grown.asked == 1)
        // Past the cap, a checkout never asked reads "not asked yet" rather than nothing.
        let other = scratch("git-second")
        try build(other, "init", "-q", ".")
        write("x\n", "a.txt", in: other)
        let two = [asking([path: tally(at: edited)], session: "claude|new", at: Date()),
                   asking([other.appending(path: "a.txt").path: tally(at: edited)], session: "claude|old", at: Date().addingTimeInterval(-86_400))]
        let capped = await GitPass.run(two, previous: GitSnapshot(), force: false, run: run, limit: 1, locate: open)
        #expect(capped.asked == 1, "the most recently worked-in checkout is the one asked")
        #expect(capped.snapshot.state(of: path, tally: tally(at: edited)).state == .modified(deleted: false))
        #expect(capped.snapshot.state(of: other.appending(path: "a.txt").path, tally: tally(at: edited)).state == .notChecked(.notAsked))
        // Check again for one session asks only its checkouts, about every file any session names there.
        let only = await GitPass.run(two, previous: capped.snapshot, force: true, run: run, only: ["claude|old"], locate: open)
        #expect(only.asked == 1 && only.snapshot.state(of: other.appending(path: "a.txt").path, tally: tally(at: edited)).state == .untracked)
        #expect(only.snapshot.checkouts[repo.path] == capped.snapshot.checkouts[repo.path], "the other checkout is left exactly as it was")
    }

    @Test(arguments: ["ls-files", "log"])
    func supplementaryGitFailuresAreRetriedOnTheNextPass(_ verb: String) async throws {
        let (repo, edited) = try checkout()
        let path = repo.appending(path: "clean.swift").path
        let files = [asking([path: tally(at: edited)])]
        let real = try runner()
        let failing: GitRunner = { arguments, folder, timeout in
            if arguments.contains(verb) {
                return ShellResult(status: 15, stdout: Data(), stderr: Data(), timedOut: true, duration: 0)
            }
            return await real(arguments, folder, timeout)
        }
        let now = Date()
        let first = await GitPass.run(files, previous: GitSnapshot(), force: false, run: failing, locate: open, now: now)
        #expect(first.snapshot.state(of: path, tally: tally(at: edited)).state == .notChecked(.timedOut))
        let retried = await GitPass.run(files, previous: first.snapshot, force: false, run: real, locate: open, now: now.addingTimeInterval(1))
        #expect(retried.asked == 1 && retried.kept == 0)
        #expect(retried.snapshot.state(of: path, tally: tally(at: edited)).state.wasAnswered)
    }

    @Test func aFailedUnicodeIndexRetryDoesNotMeanTheFileIsIgnored() async throws {
        let repo = scratch("git-unicode-retry")
        let run: GitRunner = { arguments, _, _ in
            if arguments.contains("core.precomposeunicode=false") {
                return ShellResult(status: 15, stdout: Data(), stderr: Data(), timedOut: true, duration: 0)
            }
            return ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0)
        }
        let checked = await GitPass.ask(root: repo.path, relatives: ["café.md", "ignored.txt"], since: Date(), signature: "", run: run)
        #expect(GitState.state(relative: "café.md", exists: true, folderExists: true, editedAt: Date(), checkout: checked) == .notChecked(.timedOut))
        #expect(GitState.state(relative: "ignored.txt", exists: true, folderExists: true, editedAt: Date(), checkout: checked) == .ignored)
    }

    @Test func inheritedGitVariablesCannotRedirectTheCheckedRepository() async throws {
        let intended = scratch("git-environment-intended"), other = scratch("git-environment-other")
        for repo in [intended, other] {
            try build(repo, "init", "-q", ".")
            write("one\n", "a.txt", in: repo)
            try build(repo, "add", "a.txt")
            try build(repo, "commit", "-q", "-m", "base")
        }
        write("modified\n", "a.txt", in: intended)
        let git = try #require(Self.git)
        let env = GitCommands.environment(["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "PATH": "/usr/bin:/bin",
                                           "GIT_DIR": other.appending(path: ".git").path, "GIT_WORK_TREE": other.path,
                                           "GIT_INDEX_FILE": other.appending(path: ".git/index").path])
        let run: GitRunner = { arguments, folder, timeout in
            try? await Shell.run(git, arguments, cwd: folder, env: env, timeout: timeout)
        }
        let checked = await GitPass.ask(root: intended.path, relatives: ["a.txt"], since: Date(), signature: "", run: run)
        #expect(checked.status["a.txt"] == " M", "git must answer for the requested checkout, where the file is modified")
        #expect(env["GIT_DIR"] == nil && env["GIT_WORK_TREE"] == nil && env["GIT_INDEX_FILE"] == nil)
        #expect(env["PATH"] == "/usr/bin:/bin" && env["GIT_CONFIG_GLOBAL"] == "/dev/null")
    }

    /// A file Herdway may not look at is not a file that is gone.
    @Test func aFileThatCannotBeLookedForIsNotCalledGone() throws {
        let dir = scratch("git-locked")
        let locked = dir.appending(path: "locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        write("x\n", "locked/inside.txt", in: dir)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let location = GitLocator.locate(locked.appending(path: "inside.txt").path, canRead: { _ in nil })
        guard case .notChecked(.failed(let why)) = location else {
            Issue.record("a file behind a folder with no permission read as \(location)")
            return
        }
        #expect(why.hasPrefix("the file could not be looked for: "))
        // No such file, and no such folder, are still exactly that.
        #expect(GitLocator.locate(dir.appending(path: "absent.txt").path, canRead: { _ in nil }) == .gone(folderExists: true))
        #expect(GitLocator.locate(dir.appending(path: "no/such/folder/a.txt").path, canRead: { _ in nil }) == .gone(folderExists: false))
        // A path through a file is no folder: gone, not an error.
        write("x\n", "plain.txt", in: dir)
        #expect(GitLocator.locate(dir.appending(path: "plain.txt/under.txt").path, canRead: { _ in nil }) == .gone(folderExists: false))
        // A dangling link is there, as git has it.
        try FileManager.default.createSymbolicLink(atPath: dir.appending(path: "dangling").path, withDestinationPath: "/nowhere/at/all")
        try build(dir, "init", "-q", ".")
        #expect(GitLocator.locate(dir.appending(path: "dangling").path, canRead: { _ in nil })
                == .checkout(root: dir.path, relative: "dangling", exists: true, folderExists: true))
    }

    /// A pass that has run out of time starts no further checkout, and says of the rest that git did not answer —
    /// never that they are clean.
    @Test func aPassThatRunsOutOfTimeSaysSoOfWhatItDidNotAsk() async throws {
        let (repo, edited) = try checkout()
        let other = scratch("git-late")
        try build(other, "init", "-q", ".")
        write("x\n", "a.txt", in: other)
        let first = repo.appending(path: "modified.swift").path, second = other.appending(path: "a.txt").path
        let askings = [asking([first: tally(at: edited)], session: "claude|new", at: Date()),
                       asking([second: tally(at: edited)], session: "claude|old", at: Date().addingTimeInterval(-86_400))]
        let calls = Calls()
        let spent = await GitPass.run(askings, previous: GitSnapshot(), force: false, run: try runner(counting: calls), budget: 0, locate: open)
        #expect(calls.list.isEmpty && spent.asked == 0, "nothing was run, and nothing is said to have been asked")
        #expect(spent.snapshot.state(of: first, tally: tally(at: edited)).state == .notChecked(.timedOut))
        #expect(spent.snapshot.state(of: second, tally: tally(at: edited)).state == .notChecked(.timedOut))
        // And the next pass asks again: an unanswered checkout is never kept as an answer.
        let next = await GitPass.run(askings, previous: spent.snapshot, force: false, run: try runner(counting: calls), locate: open)
        #expect(next.asked == 2 && next.snapshot.state(of: first, tally: tally(at: edited)).state == .modified(deleted: false))
        // What a scan waits for: a value in time, or nothing — and it does not wait for work that never returns.
        #expect(await AppModel.within(seconds: 5) { 7 } == 7)
        let began = Date()
        let late: Int? = await AppModel.within(seconds: 0.2) { try? await Task.sleep(for: .seconds(30)); return 1 }
        #expect(late == nil && Date().timeIntervalSince(began) < 5)
    }

    // MARK: Parsing, and the git that may be run

    @Test func gitsAnswersAsItWritesThem() {
        let status = Data(" M sp ace.txt\0?? new.txt\0R  to.txt\0from.txt\0 D gone/a b.txt\0A  caf\u{65}\u{301}.md\0".utf8)
        let parsed = GitState.parseStatus(status)
        #expect(parsed == ["sp ace.txt": " M", "new.txt": "??", "to.txt": "R ", "gone/a b.txt": " D", "caf\u{E9}.md": "A "], "a rename's old path is skipped, and names are compared precomposed")
        #expect(GitState.parseStatus(status, wanted: ["new.txt"]) == ["new.txt": "??"], "only the files asked about are kept")
        #expect(GitState.parseStatus(Data()) == [:])
        #expect(GitState.parseTracked(Data("a.txt\0dir/b c.txt\0".utf8)) == ["a.txt", "dir/b c.txt"])
        // `log --name-only --format=%x01%ct -z`: a commit token, then its paths, the first behind a newline.
        let log = Data("\u{1}1791803300\0\na.txt\0dir/b.txt\0\u{1}1791803200\0\na.txt\0c.txt\0\u{1}1791803100\0\u{1}oops\0\nz.txt\0".utf8)
        let commits = GitState.parseLog(log)
        #expect(commits["a.txt"] == Date(timeIntervalSince1970: 1_791_803_300), "the newest commit touching it")
        #expect(commits["c.txt"] == Date(timeIntervalSince1970: 1_791_803_200) && commits["dir/b.txt"] != nil)
        #expect(commits["z.txt"] == nil, "a path under a commit token that is no time is not dated")
        #expect(GitState.parseLog(log, wanted: ["c.txt"]).keys.sorted() == ["c.txt"])
    }

    @Test func oneFilesStateFromItsCheckoutsAnswers() {
        let edited = Date(timeIntervalSince1970: 1_791_000_000)
        var c = GitCheckout(root: "/r", checkedAt: edited.addingTimeInterval(500), logSince: edited.addingTimeInterval(-86_400))
        c.status = ["m.txt": " M", "u.txt": "??", "d.txt": " D"]
        c.asked = ["t.txt", "i.txt", "old.txt", "edge.txt", "quiet.txt"]
        c.tracked = ["t.txt", "old.txt", "edge.txt", "quiet.txt"]
        c.lastCommit = ["t.txt": edited.addingTimeInterval(10), "old.txt": edited.addingTimeInterval(-10), "edge.txt": edited.addingTimeInterval(-GitState.commitSlack)]
        c.logRead = true
        func s(_ rel: String, exists: Bool = true, folder: Bool = true, at: Date? = edited) -> GitFileState {
            GitState.state(relative: rel, exists: exists, folderExists: folder, editedAt: at, checkout: c)
        }
        #expect(s("m.txt") == .modified(deleted: false) && s("u.txt") == .untracked && s("d.txt", exists: false) == .modified(deleted: true))
        #expect(s("t.txt") == .committedSince && s("old.txt") == .cleanNoCommitSince)
        #expect(s("edge.txt") == .committedSince, "a commit in the same second as the record is since it")
        #expect(s("i.txt") == .ignored && s("unasked.txt") == .notChecked(.notAsked))
        #expect(s("x.txt", exists: false) == .fileGone && s("x.txt", exists: false, folder: false) == .folderGone)
        // An edit older than the log looked back: "nothing committed since" would be a claim the log cannot make.
        #expect(s("quiet.txt") == .cleanNoCommitSince)
        #expect(s("quiet.txt", at: edited.addingTimeInterval(-200_000)) == .notChecked(.notAsked))
        #expect(s("old.txt", at: edited.addingTimeInterval(-200_000)) == .committedSince, "a commit the log did see is since an older edit too")
        #expect(s("old.txt", at: nil) == .notChecked(.undated))
        c.failure = .timedOut
        #expect(s("m.txt") == .notChecked(.timedOut))
        // A place git is never asked about, and a snapshot that asked nothing.
        var t = FileEditTally(); t.edits = 1; t.place = .temporary
        #expect(GitSnapshot().state(of: "/tmp/a", tally: t).state == .temporary)
        t.place = .insideProject
        #expect(GitSnapshot().state(of: "/p/a", tally: t).state == .notChecked(.notAsked))
        #expect(GitSnapshot(unavailable: .switchedOff).state(of: "/p/a", tally: t).state == .notChecked(.switchedOff))
        #expect(GitSnapshot(unavailable: .gitMissing).state(of: "/p/a", tally: t).state == .notChecked(.gitMissing))
        #expect(GitFileState.modified(deleted: true).isUncommitted && GitFileState.untracked.isUncommitted && !GitFileState.ignored.isUncommitted)
        #expect(!GitFileState.fileGone.wasAnswered && GitFileState.ignored.wasAnswered)
    }

    @Test func theShimIsNeverRunAndTheArgumentsAreTheReadOnlyOnes() {
        let present: (String) -> Bool = { ["/opt/homebrew/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git", "/usr/bin/git"].contains($0) }
        #expect(GitTool.resolve(onPath: "/opt/homebrew/bin/git", developerFolder: nil, exists: present) == "/opt/homebrew/bin/git")
        // Only the shim on the PATH: it is used only through the developer folder xcode-select names, never run itself.
        #expect(GitTool.resolve(onPath: "/usr/bin/git", developerFolder: "/Applications/Xcode.app/Contents/Developer", exists: present)
                == "/Applications/Xcode.app/Contents/Developer/usr/bin/git")
        #expect(GitTool.resolve(onPath: "/usr/bin/git", developerFolder: nil, exists: present) == nil, "without the Command Line Tools the shim opens an install dialog")
        #expect(GitTool.resolve(onPath: nil, developerFolder: nil, exists: present) == nil)
        #expect(GitTool.resolve(onPath: "/usr/bin/git", developerFolder: "/Library/Developer/CommandLineTools", exists: present) == nil)
        // What Herdway runs, and what it never does.
        let every = [GitCommands.status, GitCommands.tracked(["a", "b"]), GitCommands.log(since: Date(timeIntervalSince1970: 1_791_000_000))]
        for arguments in every {
            #expect(arguments.first == "--no-optional-locks", "\(arguments)")
            #expect(arguments.contains("core.fsmonitor=false"), "a checkout's own filesystem-monitor hook is not started")
        }
        #expect(GitCommands.status.contains("--no-renames") && GitCommands.status.contains("--untracked-files=all"))
        #expect(GitCommands.status.contains("--ignore-submodules=all"), "a submodule is its own checkout: status starts no git inside it")
        // A commit hidden under an older-dated one is still listed; a git that does not know the word is asked the old way.
        let since = Date(timeIntervalSince1970: 1_791_000_000)
        #expect(GitCommands.log(since: since).contains("--since-as-filter=1791000000") && !GitCommands.log(since: since).contains("--since=1791000000"))
        #expect(GitCommands.log(since: since, asFilter: false).contains("--since=1791000000"))
        // A merge commit lists what it changed from every parent: the `-c` after `log`, not git's own `-c name=value`.
        let log = GitCommands.log(since: since)
        #expect(log.firstIndex(of: "log").map { log[log.index(after: $0)] } == "-c")
        #expect(GitCommands.log(since: Date()).contains("log.showSignature=false"), "no gpg is started for a signed commit")
        #expect(GitCommands.tracked(["app/[id]/x"]).contains("--literal-pathspecs"))
        // Names are compared the way macOS git compares them, and an index that holds them decomposed is asked again.
        for arguments in every { #expect(arguments.contains("core.precomposeunicode=true"), "\(arguments)") }
        #expect(GitCommands.tracked(["caf\u{E9}.txt"], decomposed: true).contains("core.precomposeunicode=false"))
        let writes = ["add", "commit", "stash", "checkout", "restore", "reset", "clean", "push", "pull", "fetch", "merge", "rebase", "rm", "mv", "gc", "config", "update-index"]
        for arguments in every { #expect(Set(arguments).isDisjoint(with: writes), "\(arguments)") }
        let env = GitCommands.environment(["PATH": "/usr/bin"])
        #expect(env["GIT_OPTIONAL_LOCKS"] == "0" && env["GIT_TERMINAL_PROMPT"] == "0" && env["PATH"] == "/usr/bin")
        // No remote: a partial clone is not fetched for, by the newer gits' own switch and by allowing no transport.
        #expect(env["GIT_NO_LAZY_FETCH"] == "1" && env["GIT_ALLOW_PROTOCOL"] == "")
        for said in ["fatal: transport 'file' not allowed\nfatal: could not fetch 4b825dc from promisor remote", "fatal: unable to read tree (4b825dc642cb6eb9a060e54bf8d69288fbee4904)"] {
            #expect(GitPass.reason(ShellResult(status: 128, stdout: Data(), stderr: Data(said.utf8), timedOut: false, duration: 0))
                    == .failed("an object git needs is not on this Mac (a partial clone holds only some), and Herdway fetches nothing"), "a hash is no reason a person can read")
        }
        #expect(GitPass.reason(ShellResult(status: 128, stdout: Data(), stderr: Data("fatal: not a git repository (or any of the parent directories): .git\nhint".utf8), timedOut: false, duration: 0))
                == .failed("not a git repository (or any of the parent directories): .git"))
    }

    /// Account-home protected folder guards must match the real filesystem directory names (`Desktop`, `Documents`,
    /// `Downloads`) regardless of Herdway's active UI language.
    @Test func guardedAccountFoldersUseUnlocalizedDirectoryNamesAcrossLanguages() {
        let account = "/Users/ana"
        let personaHome = "\(account)/Library/Caches/Personas/demo"
        for language in HerdwayLanguage.allCases {
            HerdwayLocalization.withLanguage(language) {
                #expect(ProtectedFolder.desktop.directoryName == "Desktop")
                #expect(ProtectedFolder.documents.directoryName == "Documents")
                #expect(ProtectedFolder.downloads.directoryName == "Downloads")
                for own in ["\(account)/Desktop/project/a.swift", "\(account)/Documents/a.md", "\(account)/Downloads/a.zip"] {
                    #expect(GitLocator.isGuarded(own, insideProject: true, home: personaHome, account: account), "\(language.rawValue): \(own)")
                    #expect(!GitLocator.isGuarded(own, insideProject: true, home: account, account: account), "\(language.rawValue): \(own)")
                }
                #expect(!GitLocator.isGuarded("\(personaHome)/Desktop/a", insideProject: true, home: personaHome, account: account))
            }
        }
    }
}
