import Foundation

// MARK: - What git says about a file now (HANDOFF_PLAN T99)
//
// "Is it saved?" is the question an agent's own record cannot answer and git can. For the files a session's edit tools
// changed, Herdway asks git three things in the checkout each file sits in, read-only, and shows what it said with the
// time it was asked:
//
//     git status --porcelain=v1 -z --untracked-files=all --no-renames --ignore-submodules=all   modified or untracked now
//     git ls-files -z -- <those files>                                     tracked at all (a file there that is neither is ignored)
//     git log -c --since-as-filter=<the oldest edit> --no-renames --name-only -z …   the newest commit that touches each
//
// Every call carries `--no-optional-locks` and `GIT_OPTIONAL_LOCKS=0`, the arguments Claude Code itself gives its own
// status call (2.1.294: `--no-optional-locks status --porcelain`), so git never writes a refreshed index; no hook runs
// for these three commands; `core.fsmonitor` and `log.showSignature` are switched off for the call, so the checkout's
// file-system monitor and gpg are not started; and no remote is reached (`GitCommands.environment`) — a partial clone
// that lacks what a question needs is answered *not checked*, never fetched for.
//
// One program a checkout's configuration names does run, as it does for the person's own `git status`: the clean
// filter of a tracked file whose stat changed — Git LFS is the everyday one. It is how git itself decides *modified*,
// and with it stopped a file under a filter would read *modified* when git says it is not. Herdway writes nothing to
// git, ever. What git itself touches while reading is one thing: with `core.splitIndex` set, the modification time of
// its shared index file, which it refreshes on every read.
//
// Two facts, two sources, never one cause (HANDOFF_PLAN §3 rule 1). What is here is the tree *now*, shared by every
// session and by the person: a modified file may be theirs, a clean one may have been reverted. No state names who
// changed a file, each carries the time it was read, and *ignored by git*, *gone* and *clean, nothing committed since*
// are their own words rather than "saved" or "deleted" (L33).

/// Why git was not asked about a file, in a form each surface can word. An `Error` only so a `Result` can carry it.
enum GitNotChecked: Hashable, Sendable, Error {
    /// Settings ▸ General ▸ Check git for files agents changed is off.
    case switchedOff
    /// No `git` that can be run without macOS offering to install the Command Line Tools.
    case gitMissing
    /// Outside what a scan asks about — an older session, or past the scan's cap — until its session is opened.
    case notAsked
    /// Some edit records or paths are missing, so checking the located files cannot settle the whole session.
    case incompleteRecords
    /// macOS has not granted Herdway the folder (Desktop, Documents, Downloads) the file is under.
    case folderAccess(String)
    /// Outside the session's project, in a place macOS asks a person about before an app may read it — another
    /// volume, a cloud-storage folder, another app's container. Herdway does not look there for one file.
    case guarded
    /// The checkout is not on a local volume.
    case notLocal
    /// The file is on a disk that is not connected now: neither gone nor there to be asked about.
    case volumeGone
    /// The file's checkout is the home folder itself, or a folder above it. Asking git there would walk everything
    /// the person keeps — Desktop, Documents, Photos — which no scan may do for one file.
    case wholeHome
    /// git answered with an error; its own first line.
    case failed(String)
    case timedOut
    /// Inside the repository's own `.git` folder, which git neither tracks nor ignores.
    case gitFolder
    /// The file is tracked and clean, and the edit's record carries no time, so "since" cannot be said.
    case undated
}

/// Git's word on one file, or why there is none.
enum GitFileState: Hashable, Sendable {
    /// Unchanged in the tree, and a commit at or after the edit touches it.
    case committedSince
    /// In `git status`, tracked: changed and not committed. `deleted` when the file is gone and git lists it as removed.
    case modified(deleted: Bool)
    case untracked
    /// There, not in `git status`, and not tracked: an ignore rule covers it.
    case ignored
    /// Tracked and unchanged in the tree, with no commit since the edit — reverted, restored, or committed before the
    /// record's time; git does not say which.
    case cleanNoCommitSince
    /// No such file now, and nothing uncommitted about it in a checkout.
    case fileGone
    /// The folder the file was in is no longer there.
    case folderGone
    case outsideCheckout
    case agentHome
    case temporary
    case notChecked(GitNotChecked)

    /// Still modified or untracked: what the *Edits uncommitted* chip, the Projects line and the Doctor's card count.
    var isUncommitted: Bool {
        switch self {
        case .modified, .untracked: true
        default: false
        }
    }
    /// Whether git itself answered about this file.
    var wasAnswered: Bool {
        switch self {
        case .committedSince, .modified, .untracked, .ignored, .cleanNoCommitSince: true
        default: false
        }
    }
}

/// Where a recorded path is, as far as the file system says: in which checkout, under what name there, and whether
/// the file and its folder still exist.
enum GitLocation: Hashable, Sendable {
    case checkout(root: String, relative: String, exists: Bool, folderExists: Bool)
    /// Not there, and no checkout above where it was.
    case gone(folderExists: Bool)
    case outsideCheckout
    case notChecked(GitNotChecked)

    var root: String? { if case .checkout(let root, _, _, _) = self { return root } else { return nil } }
}

/// A path's location with the time it was looked for: "file gone" is a fact about a moment too.
struct Located: Hashable, Sendable {
    var location: GitLocation
    var at: Date
}

/// What git said in one checkout, about the files it was asked for.
struct GitCheckout: Hashable, Sendable {
    var root: String
    var checkedAt: Date
    /// Relative path → the two-letter status code, for the files asked about. A file absent from here is clean or ignored.
    var status: [String: String] = [:]
    /// The files `ls-files` was asked about and answered for, and those among them it tracks. A file it was not asked
    /// about is *not checked*, never *ignored*.
    var asked: Set<String> = []
    var tracked: Set<String> = []
    /// Relative path → the newest commit touching it, no older than `logSince`.
    var lastCommit: [String: Date] = [:]
    var logSince: Date
    var logRead = false
    /// The whole checkout could not be asked.
    var failure: GitNotChecked? = nil
    /// Why `ls-files` or `log` gave no answer, where one of them failed after `status` had succeeded.
    var listFailure: GitNotChecked? = nil
    var logFailure: GitNotChecked? = nil
    /// What the sessions asking looked like when it was asked (`GitPass.signature`), so a scan can tell whether to ask again.
    var signature = ""
}

/// Everything the last passes learned, by path and by checkout. Kept in memory only: git's state is *now*, and a cache
/// on disk would make it *then*.
struct GitSnapshot: Sendable, Equatable {
    /// Where each path was found, and when the file system was asked.
    var locations: [String: Located] = [:]
    var checkouts: [String: GitCheckout] = [:]
    /// When the last scan's pass ended; nil before the first.
    var checkedAt: Date? = nil
    /// Nothing was asked at all, and why: the switch is off, or there is no git to run.
    var unavailable: GitNotChecked? = nil

    /// One file's state and the time it was read.
    func state(of path: String, tally: FileEditTally) -> (state: GitFileState, at: Date?) {
        GitState.state(path: path, place: tally.place, editedAt: tally.changedAt, snapshot: self)
    }
}

enum GitState {
    /// A commit stamped this much before an edit's record still counts as "since": `%ct` is whole seconds and the
    /// record's time has milliseconds, so a commit made in the same second reads as earlier than the edit it holds.
    static let commitSlack: TimeInterval = 2

    // MARK: Parsing git's answers

    /// `status --porcelain=v1 -z`: entries `XY path`, NUL-separated; a rename or copy is followed by the path it came
    /// from, which is skipped. Only the paths in `wanted` are kept — the rest of the tree is not Herdway's to hold.
    static func parseStatus(_ data: Data, wanted: Set<String>? = nil) -> [String: String] {
        var out: [String: String] = [:]
        let parts = data.split(separator: 0, omittingEmptySubsequences: false)
        var i = 0
        while i < parts.count {
            let entry = parts[i]
            i += 1
            guard entry.count >= 4 else { continue }
            let code = String(decoding: entry.prefix(2), as: UTF8.self)
            let path = String(decoding: entry.dropFirst(3), as: UTF8.self).precomposedStringWithCanonicalMapping
            if code.contains("R") || code.contains("C") { i += 1 }
            if wanted?.contains(path) ?? true { out[path] = code }
        }
        return out
    }

    /// `ls-files -z`: the tracked paths among those asked for.
    static func parseTracked(_ data: Data) -> Set<String> {
        Set(data.split(separator: 0).map { String(decoding: $0, as: UTF8.self).precomposedStringWithCanonicalMapping })
    }

    /// `log --name-only --format=%x01%ct -z`: a `\u{1}<seconds>` token per commit, then its paths, the first behind a
    /// newline — or, under a merge commit's combined diff, behind an empty token. The newest commit touching each
    /// wanted path.
    ///
    /// A commit's token is the separator and digits and nothing else: a file whose own name begins with U+0001 is a
    /// name, and reading it as a commit would drop every name after it.
    static func parseLog(_ data: Data, wanted: Set<String>? = nil) -> [String: Date] {
        var out: [String: Date] = [:]
        var at: Date? = nil
        // Whether the next name is the first under its commit: that one alone is behind a newline that is git's and
        // not the name's — a file may be named with a newline of its own.
        var first = false
        for token in data.split(separator: 0, omittingEmptySubsequences: false) {
            if token.first == 1, token.count > 1, token.count <= 20, token.dropFirst().allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) {
                at = Double(String(decoding: token.dropFirst(), as: UTF8.self))
                    .flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                first = true
                continue
            }
            // The empty token a combined diff puts before a merge's names, which then carry no newline.
            if token.isEmpty { first = false; continue }
            guard let at else { continue }
            var name = token
            if first, name.first == 0x0A { name = name.dropFirst() }
            first = false
            guard !name.isEmpty else { continue }
            let path = String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping
            guard wanted?.contains(path) ?? true else { continue }
            if out[path].map({ $0 < at }) ?? true { out[path] = at }
        }
        return out
    }

    // MARK: One file

    /// The state of `path`, from where the file system put it and what its checkout answered.
    static func state(path: String, place: EditPlace, editedAt: Date?, snapshot: GitSnapshot) -> (state: GitFileState, at: Date?) {
        switch place {
        case .temporary: return (.temporary, nil)
        case .agentHome: return (.agentHome, nil)
        case .unknown: return (.notChecked(.notAsked), nil)
        case .insideProject, .home, .elsewhere: break
        }
        if let why = snapshot.unavailable { return (.notChecked(why), nil) }
        guard let located = snapshot.locations[path] else { return (.notChecked(.notAsked), nil) }
        switch located.location {
        case .gone(let folderExists): return (folderExists ? .fileGone : .folderGone, located.at)
        case .outsideCheckout: return (.outsideCheckout, located.at)
        case .notChecked(let why): return (.notChecked(why), nil)
        case .checkout(let root, let relative, let exists, let folderExists):
            guard let checkout = snapshot.checkouts[root] else { return (.notChecked(.notAsked), nil) }
            return (state(relative: relative, exists: exists, folderExists: folderExists, editedAt: editedAt, checkout: checkout),
                    checkout.checkedAt)
        }
    }

    static func state(relative: String, exists: Bool, folderExists: Bool, editedAt: Date?, checkout: GitCheckout) -> GitFileState {
        if let why = checkout.failure { return .notChecked(why) }
        if relative == ".git" || relative.hasPrefix(".git/") { return .notChecked(.gitFolder) }
        if let code = checkout.status[relative] {
            return code == "??" ? .untracked : .modified(deleted: !exists)
        }
        // Not in `git status`: nothing uncommitted about it. A file that is not there was never tracked, or its
        // removal is committed.
        guard exists else { return folderExists ? .fileGone : .folderGone }
        guard checkout.asked.contains(relative) else { return .notChecked(checkout.listFailure ?? .notAsked) }
        guard checkout.tracked.contains(relative) else { return .ignored }
        guard checkout.logRead else { return .notChecked(checkout.logFailure ?? .failed("git log could not be read")) }
        guard let editedAt else { return .notChecked(.undated) }
        if let commit = checkout.lastCommit[relative], commit >= editedAt.addingTimeInterval(-commitSlack) { return .committedSince }
        // The log looked back only as far as the oldest edit it was asked about.
        guard editedAt >= checkout.logSince else { return .notChecked(.notAsked) }
        return .cleanNoCommitSince
    }
}

// MARK: - Finding the checkout a path is in

enum GitLocator {
    /// The canonical spelling of an existing path: symlinks resolved and, on a case-insensitive volume, each name as
    /// the disk has it — which is how git's index has it too.
    static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Where `path` is. `canRead` says whether macOS lets Herdway look under a folder at all: asking about a file in a
    /// Desktop folder that was never granted raises the consent dialog, and one that was refused answers "no such
    /// file" for a file that is there.
    ///
    /// `insideProject` is whether the file is under its session's own project folder. That folder the scan has read
    /// already — its instruction files, its settings — so whatever macOS asks about it has been asked. A file anywhere
    /// else is a path an agent happened to write to, and looking for it must not be the first thing that makes macOS
    /// put a dialog in front of someone: see `isGuarded`.
    static func locate(_ spelled: String, insideProject: Bool = true, canRead: (String) -> GitNotChecked? = GitLocator.folderAccess,
                       mounted: () -> Set<String> = GitLocator.mountedVolumes, home: String = FS.home.path) -> GitLocation {
        guard spelled.hasPrefix("/") else { return .notChecked(.notAsked) }
        // A disk that is not connected, told from the mount table without touching it. Its files are not *gone*: that
        // word is for a folder someone removed, and a person would read it as work that no longer exists.
        // Not a link in `/Volumes`, though: `Macintosh HD -> /` is the startup disk's own entry there, which the mount table
        // lists as `/`, and every path spelled through it read "the disk this file is on is not connected". Its link is
        // followed below like any other; `lstat` reads the entry in `/Volumes`, on the startup disk, not the volume.
        if let volume = volume(of: spelled), !mounted().contains(volume), !isLink(volume) { return .notChecked(.volumeGone) }
        let path: String
        switch followingLinks(spelled, insideProject: insideProject, canRead: canRead, home: home) {
        case .failure(let why): return .notChecked(why)
        case .success(let resolved): path = resolved
        }
        // From the string alone: `URL(fileURLWithPath:)` asks the disk whether the path is a folder, which is one more
        // look than is needed.
        let folder = (path as NSString).deletingLastPathComponent
        let leaf = (path as NSString).lastPathComponent
        // `lstat`, not `fileExists`: a dangling symlink is a file git tracks, and it is there. And an answer other
        // than "no such file" — no permission to look, an I/O error — is not "gone": saying so of a file that is
        // there would be a false claim about someone's work.
        func look(_ p: String, follow: Bool) -> (found: Bool, mode: mode_t, refused: String?) {
            var info = stat()
            let rc = follow ? stat(p, &info) : lstat(p, &info)
            if rc == 0 { return (true, info.st_mode, nil) }
            let code = errno
            return (false, 0, code == ENOENT || code == ENOTDIR ? nil : String(cString: strerror(code)))
        }
        let file = look(path, follow: false)
        if let refused = file.refused { return .notChecked(.failed("the file could not be looked for: \(refused)")) }
        let exists = file.found
        let parent = look(folder, follow: true)
        if let refused = parent.refused { return .notChecked(.failed("the file could not be looked for: \(refused)")) }
        let folderExists = parent.found && (parent.mode & S_IFMT) == S_IFDIR
        // The nearest folder above the path that is still there: where a checkout, if any, is looked for.
        var anchor = folder
        var missing: [String] = [leaf]
        if !folderExists {
            var current = folder
            for _ in 0..<64 {
                let here = look(current, follow: true)
                if let refused = here.refused { return .notChecked(.failed("the file could not be looked for: \(refused)")) }
                if here.found, (here.mode & S_IFMT) == S_IFDIR { break }
                missing.insert((current as NSString).lastPathComponent, at: 0)
                let up = (current as NSString).deletingLastPathComponent
                if up == current || up.isEmpty { break }
                current = up
            }
            anchor = current
        }
        guard let realAnchor = real(anchor) else { return .gone(folderExists: false) }
        let found: String
        switch searchCheckout(above: realAnchor) {
        case .found(let root): found = root
        case .unreadable: return .notChecked(.failed("the .git file of the checkout it is in could not be read"))
        case .none: return exists ? .outsideCheckout : .gone(folderExists: folderExists)
        }
        guard let root = real(found) else { return exists ? .outsideCheckout : .gone(folderExists: folderExists) }
        // A linked worktree keeps its git folder in the checkout it was made from, and git reads there whatever
        // folder the worktree is in: one whose git folder is somewhere Herdway may not read is not asked.
        if let elsewhere = gitFolder(of: root) {
            if let vol = volume(of: elsewhere), !mounted().contains(vol), !isLink(vol) { return .notChecked(.volumeGone) }
            let sameRoot = elsewhere == root || elsewhere.hasPrefix(root == "/" ? "/" : root + "/")
            if case .failure(let why) = followingLinks(elsewhere + "/HEAD", insideProject: insideProject && sameRoot, canRead: canRead, home: home) {
                return .notChecked(why)
            }
        }
        // A checkout that is the home folder, or holds it: `git status` there walks every folder a person has.
        for base in Set([home, accountHome]) where root == "/" || root == base || base.hasPrefix(root + "/") {
            return .notChecked(.wholeHome)
        }
        // A file that is there is spelled as the disk spells it, unless it is itself a link — git tracks the link.
        let isLink = exists && (file.mode & S_IFMT) == S_IFLNK
        let full = (exists && !isLink ? real(path) : nil)
            ?? ([realAnchor] + missing).joined(separator: "/").replacingOccurrences(of: "//", with: "/")
        guard full == root || full.hasPrefix(root == "/" ? "/" : root + "/") else {
            return exists ? .outsideCheckout : .gone(folderExists: folderExists)
        }
        let relative = String(full.dropFirst(root == "/" ? 1 : root.count + 1)).precomposedStringWithCanonicalMapping
        guard !relative.isEmpty else { return .outsideCheckout }
        return .checkout(root: root, relative: relative, exists: exists, folderExists: folderExists)
    }

    /// `path` with every link among its folders followed, one name at a time, each folder asked about before it is
    /// looked into.
    ///
    /// The guards are about where a file *is*, and a path says only how it is spelled: `~/work`, a link to a folder
    /// in Documents, is spelled outside every folder macOS guards. Resolving the whole path first would be the look
    /// the guard exists to prevent, so each name is vetted as the resolved path grows, and the walk stops before the
    /// first folder Herdway may not read. The last name is the file itself: a link there is what git tracks, and it is
    /// not followed.
    static func followingLinks(_ path: String, insideProject: Bool, canRead: (String) -> GitNotChecked?, home: String = FS.home.path) -> Result<String, GitNotChecked> {
        var pending = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var current = ""
        var hops = 0
        while !pending.isEmpty {
            let name = pending.removeFirst()
            if name == "." { continue }
            if name == ".." {
                current = (current as NSString).deletingLastPathComponent
                if current == "/" { current = "" }
                continue
            }
            let candidate = current + "/" + name
            if let why = canRead(candidate) { return .failure(why) }
            if isGuarded(candidate, insideProject: insideProject, home: home) { return .failure(.guarded) }
            guard !pending.isEmpty else { current = candidate; break }
            var info = stat()
            guard lstat(candidate, &info) == 0 else {
                // Not there, or not to be looked at: nothing below it is a link that could lead anywhere else.
                current = ([candidate] + pending).joined(separator: "/")
                break
            }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                hops += 1
                guard hops <= 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate) else {
                    return .failure(.failed("the file could not be looked for: too many links on the way to it"))
                }
                if target.hasPrefix("/") { current = "" }
                pending = target.split(separator: "/", omittingEmptySubsequences: true).map(String.init) + pending
                continue
            }
            current = candidate
        }
        return .success(current.isEmpty ? "/" : current)
    }

    /// The folder of the nearest checkout at or above `folder`: one holding a `.git` that git itself would take for
    /// one — a folder with a `HEAD` in it, or the file a linked worktree and a submodule have. An empty `.git` folder
    /// left in a subfolder is not a repository, and git looks past it; a root picked there would have the file read
    /// *ignored by git* in a checkout git never used.
    static func checkout(above folder: String) -> String? {
        if case .found(let root) = searchCheckout(above: folder) { return root }
        return nil
    }

    /// What the walk above a folder met: the nearest checkout, none, or a `.git` file it could not read.
    enum CheckoutSearch: Equatable { case found(String), none, unreadable(String) }

    /// `checkout(above:)`, saying when it could not tell. A worktree's or a submodule's `.git` file is read under the
    /// scan's guard, which gives up on a slow read and on every read once its budget is spent; walking on past it took
    /// the checkout above, where git lists the worktree as one untracked folder and nothing in a submodule — so its
    /// modified files read *ignored by git*. Git itself stops at that file, whatever it says.
    static func searchCheckout(above folder: String) -> CheckoutSearch {
        var dir = folder
        for _ in 0..<64 {
            let dotGit = dir == "/" ? "/.git" : dir + "/.git"
            var info = stat()
            if stat(dotGit, &info) == 0 {
                if (info.st_mode & S_IFMT) == S_IFDIR {
                    if FileManager.default.fileExists(atPath: dotGit + "/HEAD") { return .found(dir) }
                } else {
                    guard let text = FS.readString(URL(fileURLWithPath: dotGit), maxBytes: 4_096) else { return .unreadable(dotGit) }
                    if text.hasPrefix("gitdir:") { return .found(dir) }
                }
            }
            let up = (dir as NSString).deletingLastPathComponent
            if up == dir || up.isEmpty { return .none }
            dir = up
        }
        return .none
    }

    /// Where a checkout whose `.git` is a file keeps its git folder (`gitdir: <path>`), or nil for one that holds its own.
    static func gitFolder(of root: String) -> String? {
        let dotGit = root == "/" ? "/.git" : root + "/.git"
        var info = stat()
        // `stat`, as `checkout(above:)` looks: a `.git` that is a link to such a file is one too.
        guard stat(dotGit, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              let text = FS.readString(URL(fileURLWithPath: dotGit), maxBytes: 4_096), text.hasPrefix("gitdir:") else { return nil }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let named = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !named.isEmpty else { return nil }
        return named.hasPrefix("/") ? named : EditPaths.absolute(named, cwd: root)
    }

    /// `/Volumes/<name>` for a path on such a volume.
    static func volume(of path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let name = path.dropFirst("/Volumes/".count).prefix { $0 != "/" }
        return name.isEmpty ? nil : "/Volumes/" + name
    }

    static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    /// The volumes mounted now, from the system's own list: no file on any of them is touched.
    static func mountedVolumes() -> Set<String> {
        Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []).map(\.path))
    }

    /// Why Herdway may not look under the folder `path` is in, or nil. Only a folder macOS has granted is read.
    static func folderAccess(_ path: String) -> GitNotChecked? {
        guard let folder = FolderAccessProbe.folder(containing: path) else { return nil }
        if case .granted = FolderAccessProbe.shared.state(of: folder) { return nil }
        return .folderAccess(folder.displayName)
    }

    /// The account's own home folder, whatever `HOME` says: the folders macOS guards are this account's, and a copy of
    /// Herdway started with another home — a capture against a persona — is still asked about them.
    static let accountHome: String = {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return NSHomeDirectory() }
        return String(cString: dir)
    }()

    /// Whether looking for `path` could be the first thing that makes macOS ask a person something.
    ///
    /// macOS asks before an app reads Desktop, Documents and Downloads — which `folderAccess` answers from what was
    /// granted — and also before it reads a removable or network volume, a cloud-storage provider's folder, iCloud
    /// Drive, or another app's container. Inside the session's project none of these is new: the scan reads the
    /// project first. Outside it, a single recorded path is not worth a dialog, so it is not looked for. And the
    /// account's own three folders are never looked into from a copy running with another home, where nothing was
    /// asked for them and nothing granted.
    static func isGuarded(_ path: String, insideProject: Bool, home: String = FS.home.path, account: String = GitLocator.accountHome) -> Bool {
        func under(_ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }
        if account != home, ProtectedFolder.allCases.contains(where: { under(account + "/" + $0.directoryName) }) { return true }
        guard !insideProject else { return false }
        if under("/Volumes") || under("/Network") { return true }
        for base in Set([home, account]) {
            if ["Library/CloudStorage", "Library/Mobile Documents", "Library/Containers", "Library/Group Containers"].contains(where: { under(base + "/" + $0) }) { return true }
        }
        return false
    }

    /// Whether a checkout is on a local volume. A network share answers slowly or not at all, and a scan must not wait on it.
    static func isLocal(_ root: String) -> Bool {
        (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
    }
}

// MARK: - Running git

/// The `git` Herdway may run without macOS interrupting the person.
enum GitTool {
    /// `/usr/bin/git` is a shim: without the Command Line Tools it opens an install dialog instead of running, which a
    /// stranger opening Herdway for the first time must never meet. So the shim is never run. A `git` elsewhere on the
    /// login PATH is used as it is; otherwise the developer folder `xcode-select -p` names must hold one.
    static func resolve(onPath: String?, developerFolder: String?, exists: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        if let onPath, onPath != "/usr/bin/git", exists(onPath) { return onPath }
        if let developerFolder {
            let inside = developerFolder + "/usr/bin/git"
            if exists(inside) { return inside }
        }
        return nil
    }

    /// The developer folder, as `xcode-select -p` prints it. That tool itself never raises the dialog.
    static func developerFolder() async -> String? {
        guard let result = try? await Shell.run("/usr/bin/xcode-select", ["-p"], timeout: 5), result.succeeded else { return nil }
        return result.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
    }

    static func resolve() async -> String? {
        resolve(onPath: LoginEnvironment.shared.which("git"), developerFolder: await developerFolder())
    }
}

/// The three questions, as arguments. One place, so what Herdway runs can be listed and tested.
enum GitCommands {
    /// In front of every command: never refresh the index on disk, never page, never start the file-system monitor
    /// the checkout's configuration may name, and compare names the way macOS git does.
    ///
    /// `core.precomposeunicode=true`: `Process` hands a program its arguments decomposed, and git puts them back
    /// together only where this is set — which a repository macOS git did not initialise (cloned in a container,
    /// made by libgit2, copied from Linux) does not have. Without it `ls-files` finds no tracked file whose name
    /// holds an é, and the file would read *ignored by git*.
    static let global = ["--no-optional-locks", "--no-pager", "-c", "core.fsmonitor=false", "-c", "core.quotepath=false",
                         "-c", "core.precomposeunicode=true"]

    /// `--no-renames`: a file moved with `git mv` is a deletion at the path the agent recorded, which is what a
    /// person asking about that path needs to hear — a rename entry names only where it went.
    /// `--ignore-submodules=all`: a submodule is its own checkout, asked about its own files; without this, status
    /// starts another git in every one of them.
    static let status = global + ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=all"]

    /// `--literal-pathspecs`: a folder named `[slug]` is a folder, not a character class.
    /// `decomposed`: for an index whose own names are decomposed — written by a git that did not put them together
    /// — the arguments are left as `Process` hands them over.
    static func tracked(_ paths: [String], decomposed: Bool = false) -> [String] {
        global + (decomposed ? ["-c", "core.precomposeunicode=false"] : []) + ["--literal-pathspecs", "ls-files", "-z", "--"] + paths
    }

    /// `-c` (after `log`): a merge commit lists the files it changed from every parent — the conflict an agent
    /// resolved with its edit tool is in that commit and in no other; without it a merge lists nothing.
    /// `--since-as-filter` rather than `--since`: `--since` stops walking at the first commit older than its date, so
    /// one commit stamped by a clock that was behind hides every newer commit under it. Git 2.37 and later; an older
    /// git refuses the word and is asked with `--since` (`asFilter: false`).
    static func log(since: Date, asFilter: Bool = true) -> [String] {
        global + ["-c", "log.showSignature=false", "log", "-c", "--since\(asFilter ? "-as-filter" : "")=\(since.timeIntervalSince1970.clampedInt)",
                  "--no-renames", "--name-only", "--format=%x01%ct", "-z"]
    }

    /// The environment every call runs in: the login shell's, with git told not to take optional locks, not to prompt
    /// for a credential, to answer in plain C-locale words — and to reach no remote. In a partial clone a `log` that
    /// needs a tree it does not have would otherwise fetch it and write the pack under `.git`: `GIT_NO_LAZY_FETCH`
    /// (git 2.45) says not to, and an empty `GIT_ALLOW_PROTOCOL` allows no transport at all, for the gits before it.
    /// The log then fails with git's own words, and the files read *not checked*.
    static func environment(_ base: [String: String]) -> [String: String] {
        var env = base
        // These variables override cwd or the repository's own storage/configuration (git's
        // `rev-parse --local-env-vars`). A login shell may export them for another checkout.
        // Keep user-wide settings such as GIT_CONFIG_GLOBAL, but ask each checkout about itself.
        let localKeys: Set<String> = ["GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_CONFIG", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT",
                                      "GIT_OBJECT_DIRECTORY", "GIT_DIR", "GIT_WORK_TREE", "GIT_IMPLICIT_WORK_TREE", "GIT_GRAFT_FILE",
                                      "GIT_INDEX_FILE", "GIT_NO_REPLACE_OBJECTS", "GIT_REPLACE_REF_BASE", "GIT_PREFIX", "GIT_SHALLOW_FILE", "GIT_COMMON_DIR"]
        env = env.filter { !localKeys.contains($0.key) && !$0.key.hasPrefix("GIT_CONFIG_KEY_") && !$0.key.hasPrefix("GIT_CONFIG_VALUE_") }
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_NO_LAZY_FETCH"] = "1"
        env["GIT_ALLOW_PROTOCOL"] = ""
        env["LC_ALL"] = "C"
        return env
    }

    static let statusTimeout: TimeInterval = 10
    static let trackedTimeout: TimeInterval = 10
    static let logTimeout: TimeInterval = 60
    /// Paths per `ls-files` call.
    static let batch = 200
    /// Any git command starts with one of these words after its global options. A test holds the list to it.
    static let subcommands: Set<String> = ["status", "ls-files", "log"]
}

/// Runs one command in one folder. A closure, so a test can count the calls or refuse them.
typealias GitRunner = @Sendable (_ arguments: [String], _ folder: String, _ timeout: TimeInterval) async -> ShellResult?

enum GitPass {
    /// Checkouts one scan asks, most recently worked in first.
    static let checkoutLimit = 50
    /// Checkouts asked at once.
    static let concurrency = 4
    /// A checkout's answers are asked for again once they are this old; until then a scan keeps them, with their time.
    static let staleAfter: TimeInterval = 300
    /// How far back a log may be asked to look, whatever the oldest edit.
    static let logReach: TimeInterval = 400 * 86_400
    /// How long one pass goes on starting new checkouts. Each call has its own timeout, but fifty checkouts that each
    /// ran theirs out would hold a scan for a quarter of an hour; past this, the checkouts not yet asked read "git did
    /// not answer in time" and are asked again by the next scan.
    static let budget: TimeInterval = 45

    /// One session's files, as the pass needs them: the session and its runs folded together.
    struct Asking: Sendable {
        var session: String
        var at: Date
        /// Path → the place it is in and the time of the last edit of it.
        var files: [String: FileEditTally]
    }

    /// What a checkout's sessions looked like: the paths asked for and the newest edit among them. A scan that finds
    /// the same signature and a fresh answer does not ask again.
    static func signature(paths: Set<String>, newest: Date?) -> String {
        "\(paths.count)|\(SessionIndexer.stableHash(paths.sorted().joined(separator: "\n")))|\((newest?.timeIntervalSince1970 ?? 0).clampedInt)"
    }

    static func runner(git: String) -> GitRunner {
        let environment = GitCommands.environment(LoginEnvironment.shared.environment)
        return { arguments, folder, timeout in
            try? await Shell.run(git, arguments, cwd: folder, env: environment, timeout: timeout)
        }
    }

    /// git's own first line for a call that failed, held to a length a row can show.
    static func reason(_ result: ShellResult?) -> GitNotChecked {
        guard let result else { return .failed("git could not be run") }
        if result.outputLimitExceeded { return .failed("git output exceeded the read limit; the check is incomplete") }
        if result.timedOut { return .timedOut }
        if result.outputIncomplete { return .failed("git output did not finish; the check is incomplete") }
        let said = result.stderrString
        // A partial clone was asked for an object it does not hold. With fetching switched off git says "unable to
        // read tree (<hash>)"; a git that knows no such switch tries, is allowed no transport, and names the
        // "promisor remote". Either way a hash is no reason a person can read.
        if said.contains("promisor") || said.contains("unable to read tree") || said.contains("unable to read blob")
            || said.contains("lazy fetching disabled") {
            return .failed("an object git needs is not on this Mac (a partial clone holds only some), and Herdway fetches nothing")
        }
        let line = said.split(whereSeparator: \.isNewline).first.map(String.init) ?? "exit status \(result.status)"
        let text = line.hasPrefix("fatal: ") ? String(line.dropFirst("fatal: ".count)) : line
        return .failed(String(text.prefix(160)))
    }

    /// Asks git, in `root`, about `relatives`. Three calls, or one when the first fails.
    static func ask(root: String, relatives: Set<String>, since: Date, signature: String, run unconfined: GitRunner, now: Date = Date()) async -> GitCheckout {
        var checkout = GitCheckout(root: root, checkedAt: now, logSince: since, signature: signature)
        guard FileManager.default.fileExists(atPath: root) else {
            checkout.failure = .failed("the folder is no longer there")
            return checkout
        }
        // The checkout's own `core.worktree` can name any folder — an unpacked archive that ships a `.git`, a
        // hand-configured checkout. Git then reports on that folder: files of the vetted root read as deleted, and
        // `--untracked-files=all` walked the other tree (the home folder, a volume) that `GitLocator` exists to keep
        // git out of. Every call says which tree it is asking about.
        func run(_ arguments: [String], _ folder: String, _ timeout: TimeInterval) async -> ShellResult? {
            await unconfined(["--work-tree=" + root] + arguments, folder, timeout)
        }
        let status = await run(GitCommands.status, root, GitCommands.statusTimeout)
        guard let status, status.succeeded else {
            checkout.failure = reason(status)
            return checkout
        }
        checkout.status = GitState.parseStatus(status.stdout, wanted: relatives)
        // Only the files `git status` did not name need the other two questions.
        let quiet = relatives.subtracting(checkout.status.keys).sorted()
        for batch in quiet.chunked(GitCommands.batch) {
            let listed = await run(GitCommands.tracked(batch), root, GitCommands.trackedTimeout)
            // A batch that failed is not a batch of ignored files: its paths stay unasked.
            guard let listed, listed.succeeded else { checkout.listFailure = reason(listed); continue }
            checkout.asked.formUnion(batch)
            var found = GitState.parseTracked(listed.stdout)
            // A name with a letter outside ASCII that was not found may be in the index decomposed: asked once more,
            // spelled that way. Tracked under either spelling is tracked.
            let unmatched = batch.filter { !found.contains($0) && !$0.utf8.allSatisfy { $0 < 0x80 } }
            if !unmatched.isEmpty {
                let again = await run(GitCommands.tracked(unmatched, decomposed: true), root, GitCommands.trackedTimeout)
                if let again, again.succeeded {
                    found.formUnion(GitState.parseTracked(again.stdout))
                } else {
                    // The first spelling found nothing; the other spelling did not answer. Ignored is a claim
                    // neither read can make until both have succeeded.
                    checkout.asked.subtract(unmatched)
                    checkout.listFailure = reason(again)
                }
            }
            checkout.tracked.formUnion(found)
        }
        // The log is asked only when a tracked, unchanged file needs "since" answered.
        if !checkout.tracked.isEmpty {
            var log = await run(GitCommands.log(since: since), root, GitCommands.logTimeout)
            if let refused = log, !refused.succeeded, !refused.timedOut, refused.stderrString.contains("since-as-filter") {
                log = await run(GitCommands.log(since: since, asFilter: false), root, GitCommands.logTimeout)
            }
            if let log, log.succeeded {
                checkout.lastCommit = GitState.parseLog(log.stdout, wanted: checkout.tracked)
                checkout.logRead = true
            } else {
                checkout.logFailure = reason(log)
            }
        } else {
            checkout.logRead = true
        }
        return checkout
    }

    /// One pass: where each file is, then git's answers for the checkouts that need asking.
    ///
    /// - Parameters:
    ///   - askings: the sessions asked about, any order.
    ///   - previous: the last snapshot. A checkout whose answers are younger than `staleAfter` and whose sessions look
    ///     the same is kept with its time, unless `force`.
    ///   - limit: the most checkouts to ask; the rest keep what they had, or read *not checked*.
    ///   - only: when given, only the checkouts these sessions' files are in are asked — each about every file any
    ///     asking names there — and every other checkout is left exactly as it was.
    ///   - budget: seconds after which no further checkout is started (`GitPass.budget`).
    static func run(_ askings: [Asking], previous: GitSnapshot, force: Bool, run: @escaping GitRunner, limit: Int = checkoutLimit,
                    only: Set<String>? = nil, budget: TimeInterval = GitPass.budget,
                    locate: @Sendable (_ path: String, _ insideProject: Bool) -> GitLocation = { GitLocator.locate($0, insideProject: $1) },
                    isLocal: @escaping @Sendable (String) -> Bool = GitLocator.isLocal, now: Date = Date()) async -> (snapshot: GitSnapshot, asked: Int, kept: Int) {
        // Git was asked, so whatever kept it from being asked before no longer holds.
        var snapshot = GitSnapshot(locations: previous.locations, checkouts: previous.checkouts)
        struct Need: Sendable {
            var relatives = Set<String>(), paths = Set<String>(), sessions = Set<String>()
            var oldest: Date?, newest: Date?, lastSession = Date.distantPast
        }
        var needs: [String: Need] = [:]
        // This pass's look at the disk, kept apart until it is known which checkouts git is asked about. A path whose
        // checkout keeps an older answer — another session's on **Check again**, one past the cap — keeps the look that
        // answer was given beside: today's look beside it was two moments read as one, a committed file deleted since
        // reading *file gone* and a file written since reading *ignored by git*, each under the old answer's time.
        var insideByPath: [String: Bool] = [:]
        for asking in askings {
            for (path, tally) in asking.files where tally.place.isCheckedWithGit && tally.wasChanged {
                if tally.place == .insideProject { insideByPath[path] = true }
                else if insideByPath[path] == nil { insideByPath[path] = false }
            }
        }
        var fresh: [String: Located] = [:]
        for asking in askings {
            for (path, tally) in asking.files where tally.place.isCheckedWithGit && tally.wasChanged {
                if fresh[path] == nil {
                    fresh[path] = Located(location: locate(path, insideByPath[path] ?? (tally.place == .insideProject)), at: now)
                }
                guard case .checkout(let root, let relative, _, _)? = fresh[path]?.location else { continue }
                var need = needs[root] ?? Need()
                need.relatives.insert(relative)
                need.paths.insert(path)
                need.sessions.insert(asking.session)
                if let at = tally.changedAt {
                    need.oldest = min(need.oldest ?? at, at)
                    need.newest = max(need.newest ?? at, at)
                }
                need.lastSession = max(need.lastSession, asking.at)
                needs[root] = need
            }
        }
        // Most recently worked in first, so the cap falls on the oldest — among the checkouts this pass is about: a
        // session's own **Check again** asks its checkouts however far down every other session's they rank.
        let ordered = needs.sorted { ($0.value.lastSession, $0.key) > ($1.value.lastSession, $1.key) }
            .filter { entry in only.map { !entry.value.sessions.isDisjoint(with: $0) } ?? true }
        var toAsk: [(root: String, need: Need, signature: String)] = []
        var kept = 0
        for (index, entry) in ordered.enumerated() {
            let signature = Self.signature(paths: entry.value.paths, newest: entry.value.newest)
            let desiredSince = max(now.addingTimeInterval(-logReach), (entry.value.oldest ?? now).addingTimeInterval(-86_400))
            // An answer is kept only while every file it is about looks on disk as it did when git gave it, and its
            // log window reaches at least as far back as the oldest edit asked about in this pass.
            let looksTheSame = entry.value.paths.allSatisfy { previous.locations[$0]?.location == fresh[$0]?.location }
            if let have = previous.checkouts[entry.key], !force, have.signature == signature, looksTheSame,
               have.logSince <= desiredSince,
               now.timeIntervalSince(have.checkedAt) < staleAfter, have.failure == nil, have.listFailure == nil, have.logFailure == nil {
                kept += 1
                continue
            }
            guard index < limit else {
                if previous.checkouts[entry.key] == nil {
                    var skipped = GitCheckout(root: entry.key, checkedAt: now, logSince: now, signature: "")
                    skipped.failure = .notAsked
                    snapshot.checkouts[entry.key] = skipped
                }
                continue
            }
            toAsk.append((entry.key, entry.value, signature))
        }
        // A look that needs no answer from git — gone, outside any checkout — stands on its own.
        let asked = Set(toAsk.map(\.root))
        for (path, look) in fresh where look.location.root.map(asked.contains) ?? true { snapshot.locations[path] = look }
        let started = Date()
        let (results, launched) = await withTaskGroup(of: GitCheckout.self, returning: ([GitCheckout], Int).self) { group in
            var out: [GitCheckout] = []
            var next = 0
            var launched = 0
            func add() {
                guard next < toAsk.count else { return }
                let item = toAsk[next]
                next += 1
                // Out of time: what is left is said to be unanswered, not left looking asked.
                guard Date().timeIntervalSince(started) < budget else {
                    var late = GitCheckout(root: item.root, checkedAt: now, logSince: now, signature: "")
                    late.failure = .timedOut
                    out.append(late)
                    add()
                    return
                }
                launched += 1
                group.addTask {
                    guard isLocal(item.root) else {
                        var remote = GitCheckout(root: item.root, checkedAt: now, logSince: now, signature: item.signature)
                        remote.failure = .notLocal
                        return remote
                    }
                    let since = max(now.addingTimeInterval(-logReach), (item.need.oldest ?? now).addingTimeInterval(-86_400))
                    return await ask(root: item.root, relatives: item.need.relatives, since: since, signature: item.signature, run: run, now: now)
                }
            }
            for _ in 0..<concurrency { add() }
            for await checkout in group {
                out.append(checkout)
                add()
            }
            return (out, launched)
        }
        for checkout in results { snapshot.checkouts[checkout.root] = checkout }
        snapshot.checkedAt = only == nil ? now : previous.checkedAt ?? now
        return (snapshot, launched, kept)
    }
}

// MARK: - A session's edits, as git has them now

/// What git says about the files one session (and the runs it spawned) changed.
enum EditsState: Hashable, Sendable {
    /// Some are still modified or untracked: how many.
    case someUncommitted(Int)
    /// Every file git answered about is unchanged in the tree with a commit since its edit.
    case everyCommitted
    /// Nothing uncommitted, and at least one file with no commit since its edit.
    case noneUncommitted
    /// Git answered only that the files are ignored.
    case onlyIgnored
    /// Nothing git can be asked about: gone, temporary, the agent's own folder, outside a checkout.
    case nothingToCheck
    case notChecked(GitNotChecked)

    var uncommitted: Int { if case .someUncommitted(let n) = self { return n } else { return 0 } }

    static func of(_ files: [ChangedFile], snapshot: GitSnapshot, incompleteRecords: Bool = false) -> EditsState {
        var uncommitted = 0, committed = 0, clean = 0, ignored = 0, unanswered: GitNotChecked? = nil
        for file in files where file.tally.wasChanged {
            switch snapshot.state(of: file.path, tally: file.tally).state {
            case .modified, .untracked: uncommitted += 1
            case .committedSince: committed += 1
            case .cleanNoCommitSince: clean += 1
            case .ignored: ignored += 1
            case .notChecked(let why): if unanswered == nil { unanswered = why }
            case .fileGone, .folderGone, .outsideCheckout, .agentHome, .temporary: break
            }
        }
        if uncommitted > 0 { return .someUncommitted(uncommitted) }
        if incompleteRecords { return .notChecked(.incompleteRecords) }
        // A file git was not asked about may be uncommitted: nothing is said for the session until it is.
        if let unanswered { return .notChecked(unanswered) }
        if committed + clean == 0 { return ignored > 0 ? .onlyIgnored : .nothingToCheck }
        return clean == 0 ? .everyCommitted : .noneUncommitted
    }
}
