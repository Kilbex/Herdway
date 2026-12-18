import Foundation
import Testing
@testable import Herdway

/// The independent review of HANDOFF_PLAN T98, T99 and T101 (2026-10-12). One test per confirmed finding, each named
/// for what a person would read; every one of them failed on the tree as it was reviewed.
///
/// The git findings build real checkouts in the sandbox and run the exact arguments of `GitCommands` through
/// `GitPass.run`, as `GitStateTests` does. Three were answered otherwise than their first expectation asked, and say
/// so where they stand: a kept answer is asked again rather than kept; a partial clone reads *not checked* rather
/// than being fetched for; and a clean filter runs, because it is how git tells *modified*.
@Suite(.sandboxedWrites)
struct ReviewFindingsTests {
    // MARK: Fixtures

    private static let git: String? = {
        ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
         "/Library/Developer/CommandLineTools/usr/bin/git"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }()

    /// Runs git to build a fixture, in the test's own scratch folder. `at` stamps the commit it makes.
    @discardableResult
    private func build(_ repo: URL, _ args: [String], at: Date? = nil, mayFail: Bool = false) throws -> ShellResult {
        let git = try #require(Self.git, "no git on this Mac to build a fixture with")
        var env = ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "HOME": repo.path, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
                   "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com", "PATH": "/usr/bin:/bin"]
        if let at {
            env["GIT_AUTHOR_DATE"] = "@\(Int(at.timeIntervalSince1970)) +0000"
            env["GIT_COMMITTER_DATE"] = "@\(Int(at.timeIntervalSince1970)) +0000"
        }
        let result = try Shell.runSync(git, args, cwd: repo.path, env: env, timeout: 30, stdin: nil)
        if !mayFail { #expect(result.succeeded, "git \(args.joined(separator: " ")): \(result.stderrString)") }
        return result
    }
    private func write(_ text: String, _ relative: String, in repo: URL) {
        let url = repo.appending(path: relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }
    private func scratch(_ name: String) -> URL {
        let dir = TestSandbox.tempDirectory(name)
        return URL(fileURLWithPath: GitLocator.real(dir.path) ?? dir.path)
    }
    private func runner() throws -> GitRunner {
        let git = try #require(Self.git)
        let env = GitCommands.environment(["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "PATH": "/usr/bin:/bin"])
        return { arguments, folder, timeout in try? await Shell.run(git, arguments, cwd: folder, env: env, timeout: timeout) }
    }
    private func edit(at: Date?) -> FileEditTally {
        var t = FileEditTally()
        t.edits = 1; t.place = .insideProject; t.lastAt = at; t.changedAt = at
        return t
    }
    private let open: @Sendable (String, Bool) -> GitLocation = { path, _ in GitLocator.locate(path, canRead: { _ in nil }) }
    /// One pass over `paths`, all edited at `edited`, and the state of each.
    private func states(_ paths: [String], edited: Date) async throws -> [GitFileState] {
        let files = Dictionary(uniqueKeysWithValues: paths.map { ($0, edit(at: edited)) })
        let result = await GitPass.run([GitPass.Asking(session: "claude|s1", at: Date(), files: files)], previous: GitSnapshot(), force: true,
                                       run: try runner(), locate: open)
        return paths.map { result.snapshot.state(of: $0, tally: files[$0]!).state }
    }
    /// Everything under `.git`, with sizes and modification times.
    private func listing(_ repo: URL) -> [String] {
        let root = repo.appending(path: ".git")
        guard let walk = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return [] }
        var out: [String] = []
        for case let url as URL in walk {
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            if v?.isDirectory == true { continue }
            out.append("\(url.path.dropFirst(root.path.count)) \(v?.fileSize ?? -1) \(v?.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        return out.sorted()
    }

    // MARK: 1 · "clean, nothing committed since the edit" for an edit that was committed

    /// The agent resolves a merge conflict with its edit tool and the merge is committed. `git log --name-only` lists
    /// no file under a merge commit, so the one commit that holds the edit is not seen and the row reads *clean, nothing
    /// committed since the edit* a second after the commit.
    @Test func anEditCommittedByAMergeIsCommittedSince() async throws {
        let repo = scratch("review-merge")
        let week = Date().addingTimeInterval(-7 * 86_400)
        try build(repo, ["init", "-q", "-b", "main", "."])
        write("line\n", "f.txt", in: repo)
        try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"], at: week)
        try build(repo, ["checkout", "-q", "-b", "feature"])
        write("feature\n", "f.txt", in: repo); try build(repo, ["commit", "-q", "-am", "feature"], at: week)
        try build(repo, ["checkout", "-q", "main"])
        write("main\n", "f.txt", in: repo); try build(repo, ["commit", "-q", "-am", "main"], at: week)
        let merge = try build(repo, ["merge", "feature"], mayFail: true)
        #expect(!merge.succeeded, "the fixture needs a conflict")
        // The agent's Edit, an hour ago by its record; then the merge is committed, now.
        let edited = Date().addingTimeInterval(-3_600)
        write("resolved by the agent\n", "f.txt", in: repo)
        try build(repo, ["add", "f.txt"]); try build(repo, ["commit", "-q", "-m", "Merge branch 'feature'"])
        let state = try await states([repo.appending(path: "f.txt").path], edited: edited)[0]
        #expect(state == .committedSince, "a merge commit made after the edit holds it; the row read: \(HandoffCopy.word(state, agent: .claude))")
    }

    /// A commit stamped earlier than the window sits on top of the commit that holds the edit — a machine whose clock
    /// was behind, an imported patch. `git log --since` stops walking at the first commit older than its date, so the
    /// newer commit under it is never listed (git's own caveat; `--since-as-filter` is the option that does not stop).
    @Test func aCommitUnderAnOlderDatedOneIsStillACommitSince() async throws {
        let repo = scratch("review-since")
        try build(repo, ["init", "-q", "-b", "main", "."])
        write("a\n", "f.txt", in: repo); write("a\n", "other.txt", in: repo)
        try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"], at: Date().addingTimeInterval(-2 * 86_400))
        let edited = Date().addingTimeInterval(-3_600)
        write("a\nagent\n", "f.txt", in: repo)
        try build(repo, ["commit", "-q", "-am", "the agent's change"], at: Date().addingTimeInterval(-600))
        write("a\nb\n", "other.txt", in: repo)
        try build(repo, ["commit", "-q", "-am", "stamped a year ago"], at: Date().addingTimeInterval(-365 * 86_400))
        let state = try await states([repo.appending(path: "f.txt").path], edited: edited)[0]
        #expect(state == .committedSince, "the edit was committed ten minutes ago; the row read: \(HandoffCopy.word(state, agent: .claude))")
    }

    /// The time "since" is measured from is the last record of the file — and a call that failed is a record. An edit
    /// applied at 10:00 and committed at 10:10, then an Edit of the same file refused at 10:20, reads *clean, nothing
    /// committed since the edit*: the refused call changed nothing, and the change that was made is in a commit.
    @Test func aRefusedCallDoesNotMoveTheTimeOfTheEdit() {
        let applied = Date(timeIntervalSince1970: 1_791_000_000), committed = applied.addingTimeInterval(600), refused = applied.addingTimeInterval(1_200)
        var change = FileEditTally(); change.edits = 1
        var failure = FileEditTally(); failure.failed = 1
        var log = FileEditLog()
        log.add(change, path: "/p/a.swift", place: .insideProject, at: applied, line: 10)
        log.add(failure, path: "/p/a.swift", place: .insideProject, at: refused, line: 30)
        let tally = log.tallies["/p/a.swift"]!
        var checkout = GitCheckout(root: "/p", checkedAt: refused.addingTimeInterval(60), logSince: applied.addingTimeInterval(-86_400))
        checkout.asked = ["a.swift"]; checkout.tracked = ["a.swift"]; checkout.lastCommit = ["a.swift": committed]; checkout.logRead = true
        #expect(tally.lastAt == refused && tally.changedAt == applied, "the last record is the refused call; the last change is the one before it")
        var snapshot = GitSnapshot()
        snapshot.locations["/p/a.swift"] = Located(location: .checkout(root: "/p", relative: "a.swift", exists: true, folderExists: true), at: checkout.checkedAt)
        snapshot.checkouts["/p"] = checkout
        let state = snapshot.state(of: "/p/a.swift", tally: tally).state
        #expect(state == .committedSince, "the one applied edit is in the commit made after it; the row read: \(HandoffCopy.word(state, agent: .claude))")
    }

    // MARK: 2 · "ignored by git" for a file git tracks

    /// A tracked, clean, committed file whose name holds a composed character (é, a Hangul syllable), in a repository
    /// whose configuration does not set `core.precomposeunicode` — any repository macOS git did not initialise: one
    /// cloned inside a container onto a shared folder, made by libgit2, copied from Linux. `Process` hands git its
    /// arguments decomposed, git does not recompose them without that setting, `ls-files` matches nothing, and the row
    /// reads *ignored by git*.
    @Test func aTrackedFileWithAComposedNameIsNotIgnored() async throws {
        let repo = scratch("review-unicode")
        try build(repo, ["init", "-q", "-b", "main", "."])
        try build(repo, ["config", "--unset", "core.precomposeunicode"], mayFail: true)
        // Written with open(2), so the disk holds the composed bytes an agent's own write would leave.
        for name in ["caf\u{E9}.txt", "\u{D55C}\u{AE00}.md"] {
            let fd = repo.path.appending("/" + name.precomposedStringWithCanonicalMapping).withCString { Darwin.open($0, O_CREAT | O_WRONLY, 0o644) }
            #expect(fd >= 0)
            _ = "x\n".withCString { Darwin.write(fd, $0, 2) }
            close(fd)
        }
        try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"])
        #expect(try build(repo, ["status", "--porcelain"]).stdoutString.isEmpty, "the fixture is clean")
        let found = try await states([repo.path + "/caf\u{E9}.txt", repo.path + "/\u{D55C}\u{AE00}.md"], edited: Date().addingTimeInterval(-3_600))
        #expect(found == [.committedSince, .committedSince], "both are tracked and were committed after the edit; the rows read: \(found.map { HandoffCopy.word($0, agent: .claude) })")
    }

    // MARK: 3 · A kept answer paired with a fresh look at the disk

    /// A scan inside five minutes of the last keeps a checkout's answers — but looks at the disk again for every file.
    /// The old answer and the new look are then read together and stamped with the old time: a tracked file deleted
    /// since reads *file gone* ("nothing uncommitted about it") while `git status` would say it is an uncommitted
    /// deletion, and a file created since reads *ignored by git* while it is untracked.
    @Test func aKeptAnswerIsNotPairedWithALaterLookAtTheDisk() async throws {
        let repo = scratch("review-kept")
        try build(repo, ["init", "-q", "-b", "main", "."])
        write("one\n", "tracked.txt", in: repo)
        let edited = Date().addingTimeInterval(-3_600)
        try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"])
        let tracked = repo.appending(path: "tracked.txt").path, later = repo.appending(path: "later.txt").path
        let files = [tracked: edit(at: edited), later: edit(at: edited)]
        let asking = [GitPass.Asking(session: "claude|s1", at: Date(), files: files)]
        let t0 = Date()
        let first = await GitPass.run(asking, previous: GitSnapshot(), force: false, run: try runner(), locate: open, now: t0)
        #expect(first.snapshot.state(of: tracked, tally: files[tracked]!).state == .committedSince)
        #expect(first.snapshot.state(of: later, tally: files[later]!).state == .fileGone)
        // A minute later: the tracked file is removed and the other one written — by a shell command, by the person.
        try FileManager.default.removeItem(atPath: tracked)
        write("new\n", "later.txt", in: repo)
        let second = await GitPass.run(asking, previous: first.snapshot, force: false, run: try runner(), locate: open, now: t0.addingTimeInterval(60))
        // As fixed: the answer is a minute old, but the files no longer look on disk as they did when git gave it, so
        // it is not kept — git is asked again, and each row carries git's answer now with the time of that asking.
        #expect(second.kept == 0 && second.asked == 1, "a tree that has changed on disk is a tree git has not been asked about")
        let gone = second.snapshot.state(of: tracked, tally: files[tracked]!)
        #expect(gone.state == .modified(deleted: true) && gone.at == t0.addingTimeInterval(60),
                "the row read: \(HandoffCopy.wordWithTime(gone.state, at: gone.at, agent: .claude))")
        let made = second.snapshot.state(of: later, tally: files[later]!)
        #expect(made.state == .untracked && made.at == t0.addingTimeInterval(60),
                "the row read: \(HandoffCopy.wordWithTime(made.state, at: made.at, agent: .claude))")
        // Nothing changed on disk since: that answer is kept, with its own time.
        let third = await GitPass.run(asking, previous: second.snapshot, force: false, run: try runner(), locate: open, now: t0.addingTimeInterval(120))
        #expect(third.kept == 1 && third.asked == 0 && third.snapshot.state(of: later, tally: files[later]!).at == t0.addingTimeInterval(60))
    }

    /// One session's **Check again** asks only its own checkouts. Every other session's paths were looked for again all
    /// the same and paired with the older answer their checkout kept — and the next scan then kept that pair, since the
    /// stored look now matched the disk (review, 2026-10-18).
    @Test func checkingOneSessionLeavesEveryOtherCheckoutAsItWasRead() async throws {
        let other = scratch("review-only-other"), mine = scratch("review-only-mine")
        for repo in [other, mine] {
            try build(repo, ["init", "-q", "-b", "main", "."])
            write("one\n", "tracked.txt", in: repo)
            try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"])
        }
        let edited = Date().addingTimeInterval(-3_600)
        let tracked = other.appending(path: "tracked.txt").path, later = other.appending(path: "later.txt").path
        let theirs = [tracked: edit(at: edited), later: edit(at: edited)]
        let askings = [GitPass.Asking(session: "claude|s1", at: Date(), files: theirs),
                       GitPass.Asking(session: "claude|s2", at: Date(), files: [mine.appending(path: "tracked.txt").path: edit(at: edited)])]
        let t0 = Date()
        let first = await GitPass.run(askings, previous: GitSnapshot(), force: false, run: try runner(), locate: open, now: t0)
        #expect(first.snapshot.state(of: tracked, tally: theirs[tracked]!).state == .committedSince)
        #expect(first.snapshot.state(of: later, tally: theirs[later]!).state == .fileGone)
        try FileManager.default.removeItem(atPath: tracked)
        write("new\n", "later.txt", in: other)

        let second = await GitPass.run(askings, previous: first.snapshot, force: true, run: try runner(), only: ["claude|s2"],
                                       locate: open, now: t0.addingTimeInterval(60))
        #expect(second.asked == 1, "only s2's checkout")
        // s1's checkout was not asked: its rows read as they were read, the answer and its look at the disk together.
        let wasCommitted = second.snapshot.state(of: tracked, tally: theirs[tracked]!)
        #expect(wasCommitted.state == .committedSince && wasCommitted.at == t0,
                "the row read: \(HandoffCopy.wordWithTime(wasCommitted.state, at: wasCommitted.at, agent: .claude))")
        let wasGone = second.snapshot.state(of: later, tally: theirs[later]!)
        #expect(wasGone.state == .fileGone && wasGone.at == t0,
                "the row read: \(HandoffCopy.wordWithTime(wasGone.state, at: wasGone.at, agent: .claude))")

        // The next scan sees that s1's files no longer look as they did, and asks.
        let third = await GitPass.run(askings, previous: second.snapshot, force: false, run: try runner(), locate: open,
                                      now: t0.addingTimeInterval(120))
        #expect(third.snapshot.state(of: tracked, tally: theirs[tracked]!).state == .modified(deleted: true))
        #expect(third.snapshot.state(of: later, tally: theirs[later]!).state == .untracked)
    }

    /// The Projects line: one file answered as committed, the rest never asked about. "none uncommitted" is a claim
    /// about every file the line counts.
    @Test func aProjectWithFilesGitWasNotAskedAboutDoesNotReadNoneUncommitted() throws {
        let project = HandoffFixtures.project, now = HandoffFixtures.now
        let partial = HandoffFixtures.snapshot(["\(project)/docs/plan.md": .committed])
        let facts = EditFacts.build([HandoffFixtures.session("s1")], git: partial, now: now)
        #expect(facts.states["claude|s1"] == .notChecked(.notAsked), "the session itself is not called committed")
        let counted = try #require(facts.projects[project])
        let line = try #require(HandoffCopy.projectLine(counted, now: now))
        #expect(!line.contains("none uncommitted"), "three of the four changed files were never asked about; the line read: \(line)")
    }

    // MARK: 4 · Check again, past the scan's cap

    /// `AppModel.checkGit` asks for one session's checkouts with `only:` and the default cap. The cap is applied by
    /// each checkout's rank among *all* the checkouts of the last 30 days, so a session whose checkout ranks past the
    /// fiftieth is never asked, however often **Check again** is pressed, and reads "git not asked yet".
    @Test func checkAgainAsksACheckoutThatRanksPastTheCap() async throws {
        let base = scratch("review-cap")
        let count = GitPass.checkoutLimit + 1
        var askings: [GitPass.Asking] = []
        for i in 0..<count {
            let root = base.appending(path: "c\(i)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            askings.append(GitPass.Asking(session: "claude|s\(i)", at: Date().addingTimeInterval(-Double(i) * 3_600),
                                          files: [root.appending(path: "f.txt").path: edit(at: Date().addingTimeInterval(-Double(i) * 3_600 - 60))]))
        }
        let locate: @Sendable (String, Bool) -> GitLocation = { path, _ in
            .checkout(root: URL(fileURLWithPath: path).deletingLastPathComponent().path, relative: "f.txt", exists: true, folderExists: true)
        }
        // A git that answers every checkout: the one file is untracked.
        let run: GitRunner = { arguments, _, _ in
            ShellResult(status: 0, stdout: arguments.contains("status") ? Data("?? f.txt\u{0}".utf8) : Data(), stderr: Data(), timedOut: false, duration: 0)
        }
        let oldest = askings[count - 1]
        let path = oldest.files.keys.first!
        // Exactly the call `AppModel.checkGit` makes.
        let result = await GitPass.run(askings, previous: GitSnapshot(), force: true, run: run, only: [oldest.session], locate: locate)
        let state = result.snapshot.state(of: path, tally: oldest.files[path]!).state
        #expect(result.asked == 1 && state == .untracked, "Check again asked \(result.asked) checkouts and the row read: \(HandoffCopy.word(state, agent: .claude))")
    }

    // MARK: 5 · What a pass starts, and what it writes

    /// The review found Help saying "nothing a checkout's own configuration names is started" while `git status` runs
    /// `filter.<name>.clean` on every tracked file whose stat changed — Git LFS is the everyday case. The sentence was
    /// what was wrong: the filter is how git itself tells *modified*, and Help now says it runs. What this holds is
    /// the reason it is left to run: a file under a filter, touched and not changed, reads as git reads it for the
    /// person — clean — where a pass with the filter stopped would compare the file with what the filter stores and
    /// call it modified.
    @Test func aFileUnderACleanFilterReadsAsItDoesForThePersonsOwnStatus() async throws {
        let repo = scratch("review-filter")
        let marker = repo.appending(path: "filter-ran").path
        try build(repo, ["init", "-q", "-b", "main", "."])
        write("*.txt filter=mark\n", ".gitattributes", in: repo)
        write("one\n", "a.txt", in: repo); write("one\n", "b.txt", in: repo)
        // What the filter stores is the text in capitals: the file on disk never equals the blob byte for byte.
        let script = repo.appending(path: "mark.sh")
        try "#!/bin/sh\n/usr/bin/touch '\(marker)'\n/usr/bin/tr a-z A-Z\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try build(repo, ["config", "filter.mark.clean", script.path])
        try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"])
        try? FileManager.default.removeItem(atPath: marker)
        // The agent's edit of one file; the other is written again with the text it had.
        write("two\n", "a.txt", in: repo)
        write("one\n", "b.txt", in: repo)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: repo.appending(path: "b.txt").path)
        let found = try await states([repo.appending(path: "a.txt").path, repo.appending(path: "b.txt").path], edited: Date().addingTimeInterval(-3_600))
        #expect(found[0] == .modified(deleted: false))
        #expect(found[1] == .committedSince, "written again and not changed: git's own answer is clean; the row read: \(HandoffCopy.word(found[1], agent: .claude))")
        #expect(FileManager.default.fileExists(atPath: marker), "the filter is what told git so")
        // Nothing else the checkout's configuration names is started, and Help says which is which.
        let runs = try #require(HelpGuide.topics().flatMap(\.blocks).compactMap { block -> String? in
            if case .bullets(let items) = block { return items.first { $0.hasPrefix("**Runs**") } }
            return nil
        }.first)
        #expect(runs.contains("a clean filter your git configuration names") && runs.contains("file-system monitor is not started") && runs.contains("no fetch"))
        #expect(!runs.contains("nothing a checkout's own configuration names is started"))
    }

    /// "It never writes to git", and no command "can reach a remote". In a treeless partial clone (`--filter=tree:0`)
    /// `git log --name-only` has to compare trees it does not have, so git fetches them from the promisor remote and
    /// writes the packs into `.git/objects/pack` — during a scan nobody asked to touch the network.
    @Test func aPassFetchesNothingAndWritesNothingUnderDotGit() async throws {
        let source = scratch("review-promisor-src")
        try build(source, ["init", "-q", "-b", "main", "."])
        try build(source, ["config", "uploadpack.allowFilter", "true"])
        try build(source, ["config", "uploadpack.allowAnySHA1InWant", "true"])
        for i in 1...3 {
            write("\(i)\n", "f.txt", in: source); write("\(i)\n", "g\(i).txt", in: source)
            try build(source, ["add", "-A"]); try build(source, ["commit", "-q", "-m", "c\(i)"], at: Date().addingTimeInterval(-1_800 + Double(i)))
        }
        let parent = scratch("review-promisor")
        let clone = try build(parent, ["-c", "protocol.file.allow=always", "clone", "-q", "--filter=tree:0", "file://\(source.path)", "clone"], mayFail: true)
        try #require(clone.succeeded, "this git cannot make a partial clone: \(clone.stderrString)")
        let repo = parent.appending(path: "clone")
        let before = listing(repo)
        let state = try await states([repo.appending(path: "f.txt").path], edited: Date().addingTimeInterval(-3_600))[0]
        let after = listing(repo)
        // As fixed: nothing is fetched, so what the log needs is not there, and the row says so — it does not guess.
        #expect(state == .notChecked(.failed("an object git needs is not on this Mac (a partial clone holds only some), and Herdway fetches nothing")),
                "the row read: \(HandoffCopy.word(state, agent: .claude))")
        #expect(after == before, "the pass added \(Set(after).subtracting(before).count) files under .git (packs fetched from the remote)")
    }

    // MARK: 6 · "file gone" for a file that is there

    /// A folder the user cannot read — left by sudo, by a container. The file in it is there; `attributesOfItem` fails
    /// with a permission error, which is read as "no such file".
    @Test func aFileInAFolderThatCannotBeReadIsNotGone() async throws {
        let repo = scratch("review-locked")
        try build(repo, ["init", "-q", "-b", "main", "."])
        write("x\n", "locked/f.txt", in: repo)
        try build(repo, ["add", "-A"]); try build(repo, ["commit", "-q", "-m", "base"])
        write("x\ny\n", "locked/f.txt", in: repo)
        let folder = repo.appending(path: "locked").path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        try #require(getuid() != 0, "root reads every folder")
        let state = try await states([repo.appending(path: "locked/f.txt").path], edited: Date().addingTimeInterval(-3_600))[0]
        #expect(state != .fileGone && state != .folderGone, "the file is there and modified; the row read: \(HandoffCopy.word(state, agent: .claude))")
    }

    /// The guard that keeps a scan out of a folder macOS has not granted looks at the path as it is spelled. A path
    /// that reaches the folder through a symbolic link passes it, and the file behind it is then looked at — which,
    /// in a Desktop, Documents or Downloads folder that was never granted, is what raises the consent dialog, and in
    /// one that was refused answers "no such file".
    @Test func aPathThroughALinkIntoAFolderThatWasNotGrantedIsLeftAlone() throws {
        let base = scratch("review-link")
        let guarded = base.appending(path: "Guarded")
        write("x\n", "Guarded/project/f.txt", in: base)
        try FileManager.default.createSymbolicLink(atPath: base.appending(path: "work").path, withDestinationPath: guarded.path)
        let canRead: (String) -> GitNotChecked? = { $0 == guarded.path || $0.hasPrefix(guarded.path + "/") ? .folderAccess("Documents") : nil }
        #expect(GitLocator.locate(guarded.appending(path: "project/f.txt").path, canRead: canRead) == .notChecked(.folderAccess("Documents")))
        let through = GitLocator.locate(base.appending(path: "work/project/f.txt").path, canRead: canRead)
        #expect(through == .notChecked(.folderAccess("Documents")), "the same file by way of a link was looked at: \(through)")
    }

    // MARK: 7 · git's own output, read back

    /// `log -z --name-only` as git writes it: a `\u{1}<seconds>` token, then the names, only the first behind a
    /// newline. A second name that itself begins with U+0001 — two files in a folder so named — is read as a commit
    /// with no time, and every name after it in that commit is dropped: they read *clean, nothing committed since*.
    @Test func aNameThatBeginsWithTheSeparatorDoesNotHideTheRestOfItsCommit() {
        let log = Data("\u{1}1791808534\u{0}\n\u{1}dir/a.txt\u{0}\u{1}dir/b.txt\u{0}zz.txt\u{0}".utf8)
        let commits = GitState.parseLog(log)
        #expect(commits["zz.txt"] == Date(timeIntervalSince1970: 1_791_808_534), "names read: \(commits.keys.sorted().map { $0.unicodeScalars.map { $0.value < 32 ? "\\u{\($0.value)}" : String($0) }.joined() })")
    }

    // MARK: 8 · A patch Claude Code did not compute

    /// Claude Code's own schema for a Write's result (2.1.294 @192864712): `structuredPatch` is "empty when nothing
    /// changed, the diff timed out, or — with originalFile null on an update — the previous content was too large to
    /// diff". An update with an empty patch and no original is therefore a change whose lines were not recorded, and
    /// the reader books it as an edit of zero lines with its lines known — so the header adds the patches up as if they
    /// were all there and never says "lines not recorded for some".
    @Test func aWriteOverAFileTooLargeToDiffHasNoRecordedLines() throws {
        let line = Data(#"{"type":"user","toolUseResult":{"type":"update","filePath":"/p/data.json","content":"{}\n","structuredPatch":[],"originalFile":null,"userModified":false}}"#.utf8)
        let tally = ClaudeEdits.tally(tool: "Write", result: ClaudeEdits.result(inLine: line), isError: false)
        #expect(tally.edits == 1 && tally.creates == 0)
        #expect(!tally.linesKnown, "no patch and no original: the lines of this change are not in the record")
        var applied = tally
        applied.place = .insideProject
        let header = HandoffCopy.changedHeader([ChangedFile(path: "/p/data.json", tally: applied, sources: ["claude|s1"])], agent: .claude)
        #expect(header.contains("lines not recorded"), "the header read: \(header)")
    }

    // MARK: 9 · Words that are not the agent's, in its quotation marks

    /// Show in conversation, for a Codex patch: the line under the diff reads `Codex's words: “status: completed ·
    /// moved from ~/…”`. Codex wrote neither — `status` is a field of its item, and "moved from" is Herdway's phrase for
    /// `move_path` — and what Codex did say of the patch (`stdout`: "Success. Updated the following files: …") is not shown.
    @Test func aCodexPatchsStatusIsNotQuotedAsCodexsWords() throws {
        let lines = [
            #"{"timestamp":"2026-10-03T10:00:00.000Z","type":"session_meta","payload":{"id":"cx","cwd":"/code/atlas-web","timestamp":"2026-10-03T10:00:00.000Z"}}"#,
            #"{"timestamp":"2026-10-03T10:01:00.000Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"FileChange","id":"fc1","changes":{"/code/atlas-web/old.swift":{"type":"update","unified_diff":"@@ -1 +1 @@\n-a\n+b\n","move_path":"/code/atlas-web/new.swift"}},"status":"completed","stdout":"Success. Updated the following files:\nM new.swift\n","stderr":""}}}"#,
        ]
        let url = SaidFixtures.write(lines, "rollout-cx.jsonl", in: TestSandbox.tempDirectory("review-codex-pane"))
        let records = try #require(EditRecords.codex(url, path: "/code/atlas-web/new.swift", source: "codex|cx", cwd: "/code/atlas-web"))
        let record = try #require(records.first)
        let shown = HandoffCopy.editRecordSpoken(record, agent: .codex, isRun: false)
        // As fixed: what Codex's patch tool printed is what is quoted as Codex's; its status and where the file came
        // from are read out as fields of its record, outside the quotation.
        #expect(record.said == "Success. Updated the following files:\nM new.swift" && record.status == "completed")
        #expect(!shown.contains("Codex's words: “status:"), "the pane read: \(shown)")
        let quoted = RecordCopy.agentWords(try #require(record.said), agent: .codex)
        #expect(shown.contains(quoted) && !quoted.contains("moved from") && !quoted.contains("completed"))
        #expect(shown.contains("Codex recorded the patch as completed · moved from"))
    }

    // MARK: 10 · The note

    /// A spawned run's first "prompt" is the instruction the session that spawned it wrote. Its note — the button is
    /// drawn for every Claude Code and Codex row — quotes that instruction as "First prompt (you, …)".
    @Test func aSpawnedRunsNoteDoesNotCallItsInstructionYours() {
        var run = HandoffFixtures.session("run1")
        run.parentSessionId = "claude|s1"
        run.firstPrompt = "Audit the exporter and report what is missing"
        let last = LastWords(prompt: LastWords.Said(text: "Audit the exporter and report what is missing. Then list the callers.", at: HandoffFixtures.now))
        let note = HandoffNote.build(HandoffInputs(session: run, files: [], last: last, now: HandoffFixtures.now))
        #expect(run.isChild)
        #expect(!note.contains("First prompt (you") && !note.contains("Last prompt (you"),
                "the person typed neither; the note's labels: \(note.split(separator: "\n").filter { $0.contains("prompt (") })")
    }
}
