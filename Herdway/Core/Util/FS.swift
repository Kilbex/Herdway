import Foundation
import CryptoKit

/// File-system helpers. Everything here is read-only except `AtomicWriter`, `Backups` and `Trash`.
enum FS {
    static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    static func expandTilde(_ path: String) -> String {
        if path == "~" { return home.path }
        if path.hasPrefix("~/") { return home.path + String(path.dropFirst(1)) }
        return path
    }

    /// Replaces the home prefix with `~` for display.
    static func abbreviate(_ path: String) -> String {
        let h = home.path
        if path == h { return "~" }
        if path.hasPrefix(h + "/") { return "~" + path.dropFirst(h.count) }
        return path
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func symlinkTarget(_ url: URL) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    /// Both of these read the file as it is now, not as the `URL` last saw it. A `URL` caches the resource values it has
    /// read — for the instance and for every copy of it — so asking one that was read earlier answered with the old
    /// size and time however much the file had changed since: the cache audit re-fingerprinted the very `URL` the
    /// walk had fingerprinted, could never see a transcript grow between the two, and read a file that was written to
    /// meanwhile as a wrong cache.
    static func modificationDate(_ url: URL) -> Date? {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return (try? fresh.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    }

    static func fileSize(_ url: URL) -> Int64 {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return Int64((try? fresh.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Size of the target file at `url`, following symlinks. Use for content budgets, empty-file checks,
    /// and read-size guards where a symlink's own path length is not the file's content size.
    static func targetFileSize(_ url: URL) -> Int64 {
        var st = stat()
        guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return 0 }
        return Int64(st.st_size)
    }

    /// What an item takes on disk, folder or file. `fileSize` has no answer for a folder — the resource value is
    /// nil and it reads 0 — and the Doctor's reclaimable items are almost all folders: a Trash fix's "On disk"
    /// line and its backup row said 0 B for a cache the preview had just called 400 MB.
    ///
    /// The same cap as `directoryStats`' own. A smaller one made the preview of a folder of 60,000 files say less than
    /// the Doctor had said of it a moment before, and less than the Trash then took.
    static func bytesOnDisk(_ url: URL, maxEntries: Int = 250_000) -> Int64 {
        isDirectory(url) ? directoryStats(url, maxEntries: maxEntries).bytes : fileSize(url)
    }

    /// Reads a file, giving up if it does not answer.
    ///
    /// Every read on the scan path goes through `GuardedIO`, because one that never returned is what kept
    /// Herdway's own window off the screen for two and a half minutes. `deadline` is a parameter so a caller
    /// that is deliberately waiting for the user — the protected-folder probe — can wait longer, and so a test
    /// can pin the behaviour without depending on the production number.
    static func readString(_ url: URL, maxBytes: Int = 8_000_000, deadline: TimeInterval = GuardedIO.defaultDeadline) -> String? {
        GuardedIO.readString(url, maxBytes: maxBytes, deadline: deadline).text
    }

    /// No size limit, deliberately: this is what `JSONC` and the session cache read through, and a cap here
    /// truncates rather than fails.
    static func readData(_ url: URL, deadline: TimeInterval = GuardedIO.defaultDeadline, budgeted: Bool = true) -> Data? {
        GuardedIO.readData(url, deadline: deadline, budgeted: budgeted).data
    }

    /// A handle for callers that stream rather than slurp (transcripts, rollouts, header sniffing). The
    /// deadline covers the open; see `GuardedIO.openForReading`.
    static func openForReading(_ url: URL, deadline: TimeInterval = GuardedIO.defaultDeadline) -> FileHandle? {
        GuardedIO.openForReading(url, deadline: deadline)
    }

    /// Immediate children (non-recursive), sorted by name. Hidden entries included when `includeHidden`.
    ///
    /// `contentsOfDirectory(at:)` does neither of the two things every caller here assumes. It refuses to
    /// traverse a URL that *is* a symlink to a directory and returns nothing — which silently emptied a
    /// `~/.claude/skills` symlinked into a dotfiles repo, the very layout the Doctor recommends — and it
    /// rewrites the caller's spelling of the path (`/var/…` comes back as `/private/var/…`), which broke every
    /// `child.path.dropFirst(parent.path.count)` in the scanners. Enumerating the resolved directory fixes the
    /// first; re-basing each child on the URL we were handed fixes the second and keeps `isSymlink` meaningful.
    ///
    /// The listing itself has a deadline: `opendir` on a protected folder is a call macOS holds until a person
    /// answers a dialog, and it is on the same launch path as the reads. See `GuardedIO.listDirectory`.
    static func children(of url: URL, includeHidden: Bool = false) -> [URL] {
        GuardedIO.listDirectory(url, includeHidden: includeHidden).urls ?? []
    }

    /// A recursive enumerator that also works when `url` is itself a symlink to a directory, which the plain
    /// `FileManager` one silently refuses to descend into.
    static func deepEnumerator(of url: URL, keys: [URLResourceKey]?, options: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]) -> FileManager.DirectoryEnumerator? {
        FileManager.default.enumerator(at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: keys, options: options)
    }

    /// The path of `url` relative to `base` ("group/cmd.md"), or the file name when it is not below it.
    ///
    /// Comparing raw path prefixes is not enough: a directory enumerator hands back `/private/var/…` for a
    /// `/var/…` base, and a symlinked skill folder yields children under the link while the base resolves
    /// elsewhere. Both spellings are tried, so the answer is the relative path in every case Herdway meets.
    static func relativePath(of url: URL, from base: URL) -> String {
        func below(_ child: String, _ parent: String) -> String? {
            child.hasPrefix(parent + "/") ? String(child.dropFirst(parent.count + 1)) : nil
        }
        if let r = below(url.standardizedFileURL.path, base.standardizedFileURL.path) { return r }
        if let r = below(url.resolvingSymlinksInPath().path, base.resolvingSymlinksInPath().path) { return r }
        return url.lastPathComponent
    }

    /// Recursive size and file count with a safety cap on visited entries.
    static func directoryStats(_ url: URL, maxEntries: Int = 250_000) -> (bytes: Int64, files: Int, truncated: Bool) {
        guard isDirectory(url) else { return (fileSize(url), 1, false) }
        // Resolved, for the same reason as `children`: an enumerator over a symlinked directory visits nothing,
        // which reported every symlinked skill as 0 bytes and 0 files.
        //
        // Package folders are walked like any other. `.skipsPackageDescendants` left every file inside an `.app`, a
        // `.bundle` or a `.framework` uncounted — `~/.codex/computer-use` is 73 MB by `du` and read as 20 KB, four files
        // of the 171 it holds — so a data-size figure, a Trash preview and its "On disk" line all came out short by
        // the size of whatever an agent had installed as a bundle.
        guard let en = FileManager.default.enumerator(at: url.resolvingSymlinksInPath(), includingPropertiesForKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey], options: []) else { return (0, 0, false) }
        var bytes: Int64 = 0, files = 0, visited = 0
        for case let f as URL in en {
            visited += 1
            if visited > maxEntries { return (bytes, files, true) }
            guard let v = try? f.resourceValues(forKeys: [.isRegularFileKey, .fileAllocatedSizeKey, .fileSizeKey]), v.isRegularFile == true else { continue }
            bytes += Int64(v.fileAllocatedSize ?? v.fileSize ?? 0)
            files += 1
        }
        return (bytes, files, false)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func sha256(of url: URL, budgeted: Bool = true) -> String? {
        guard let d = readData(url, budgeted: budgeted) else { return nil }
        return sha256(d)
    }

    /// Redirects everything Herdway persists (backups, caches, bench results) to another root. The test bundle
    /// points this at a temp directory so a test run never writes into the user's real Application Support
    /// folder; it is nil in the app. Locked because suites run in parallel and only some of them install it.
    private nonisolated(unsafe) static var _applicationSupportOverride: URL?
    private static let overrideLock = NSLock()
    static var applicationSupportOverride: URL? {
        get { overrideLock.lock(); defer { overrideLock.unlock() }; return _applicationSupportOverride }
        set { overrideLock.lock(); defer { overrideLock.unlock() }; _applicationSupportOverride = newValue }
    }

    /// Task-local override for parallel tests that need isolated Application Support directories without mutating shared globals.
    @TaskLocal static var scopedApplicationSupport: URL? = nil

    static var applicationSupport: URL {
        let dir = scopedApplicationSupport ?? applicationSupportOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appending(path: "Herdway")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var cachesDirectory: URL {
        let dir = applicationSupport.appending(path: "Cache")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

/// Copies a file into the Herdway backup folder before it is modified. Returns the backup location.
enum Backups {
    /// Follows `FS.applicationSupportOverride`, so a test run backs up into its own temp root.
    static var root: URL {
        let dir = FS.applicationSupport.appending(path: "Backups")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Backups Herdway's own test suite left behind, identified by the temp path recorded in the file name.
    ///
    /// Before the suite was sandboxed every `AtomicWriter.write` in the editor tests copied its fixture into
    /// the user's real backup folder; 96 files accumulated here. A user config can never live under a
    /// `herdway-tests-<uuid>` temp directory, so the match is unambiguous.
    static func testArtifacts() -> [(path: String, bytes: Int64)] {
        FS.children(of: root)
            .filter { $0.lastPathComponent.contains("herdway-tests-") }
            .map { ($0.path, FS.fileSize($0)) }
    }

    /// Longest file name HFS+/APFS accept, in bytes. A flattened deep path can exceed it, and `copyItem` then
    /// fails with ENAMETOOLONG — which surfaced as "the file name is invalid" from a fix button that had in
    /// fact changed nothing.
    private static let maxNameBytes = 255

    /// Shortens an over-long backup name from the middle, keeping the timestamp, a digest of what was dropped
    /// (so two different files never collide) and the tail, which is the part that identifies the file.
    static func fitName(_ name: String, limit: Int = maxNameBytes) -> String {
        guard name.utf8.count > limit else { return name }
        let digest = String(FS.sha256(Data(name.utf8)).prefix(8))
        let marker = "…\(digest)…"
        let budget = limit - marker.utf8.count
        var head = "", tail = ""
        var headBytes = 0, tailBytes = 0
        for ch in name {
            let n = String(ch).utf8.count
            if headBytes + n > budget / 3 { break }
            head.append(ch); headBytes += n
        }
        for ch in name.reversed() {
            let n = String(ch).utf8.count
            if tailBytes + n > budget - headBytes { break }
            tail.insert(ch, at: tail.startIndex); tailBytes += n
        }
        return head + marker + tail
    }

    @discardableResult
    static func backup(_ url: URL) throws -> URL? {
        guard FS.exists(url) else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let stamp = f.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let rel = FS.abbreviate(url.path).replacingOccurrences(of: "~/", with: "").replacingOccurrences(of: "/", with: "__")
        // Copy what the file *contains*. `copyItem` on a symlink copies the link, so a backup of a config
        // symlinked into a dotfiles repo used to hold no content at all.
        let source = AtomicWriter.resolvingSymlinks(url)
        guard FS.exists(source) else { return nil }
        var dest = root.appending(path: fitName("\(stamp)__\(rel)"))
        var n = 1
        while FS.exists(dest) { dest = root.appending(path: fitName("\(stamp)-\(n)__\(rel)")); n += 1 }
        try FileManager.default.copyItem(at: source, to: dest)
        return dest
    }
}

/// Atomic replace with backup. Never leaves a half-written config behind.
enum AtomicWriter {
    /// Where a chain of symlinks actually leads, resolved by hand rather than with
    /// `resolvingSymlinksInPath()` so a *dangling* link yields the path it points at — the file the user meant
    /// to create — instead of the link itself.
    static func resolvingSymlinks(_ url: URL, maxHops: Int = 16) -> URL {
        resolveComponents(of: url.path, maxHops: maxHops).url
    }

    /// Component-by-component symlink resolution that resolves symlinks before collapsing `..`,
    /// handles non-existent trailing paths and dangling final links, and flags ELOOP or hop exhaustion.
    private static func resolveComponents(of path: String, maxHops: Int) -> (url: URL, unresolved: Bool) {
        var current = "/"
        var pending = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        pending.reverse()
        var hops = 0
        var unresolved = false
        while let component = pending.popLast() {
            if component == "." || component.isEmpty { continue }
            if component == ".." {
                if current != "/" {
                    current = (current as NSString).deletingLastPathComponent
                    if current.isEmpty { current = "/" }
                }
                continue
            }
            let next = current == "/" ? "/" + component : current + "/" + component
            var st = stat()
            if lstat(next, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else {
                        unresolved = true
                        current = next
                        continue
                    }
                    // Preserve macOS root aliases (/var -> private/var, /tmp -> private/tmp, /etc -> private/etc)
                    // matching Foundation's URL.resolvingSymlinksInPath() and avoiding burning a symlink hop.
                    if current == "/", ["var", "tmp", "etc"].contains(component), dest == "private/" + component {
                        current = next
                        continue
                    }
                    guard hops < maxHops else {
                        unresolved = true
                        current = next
                        continue
                    }
                    hops += 1
                    if dest.hasPrefix("/") { current = "/" }
                    let targetParts = dest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
                    pending.append(contentsOf: targetParts.reversed())
                    continue
                }
            } else if errno == ELOOP {
                unresolved = true
            }
            current = next
        }
        return (URL(fileURLWithPath: current), unresolved)
    }

    struct UnresolvedSymlink: Error, LocalizedError {
        let path: String
        var errorDescription: String? {
            "Cannot resolve all symbolic links for \(FS.abbreviate(path)); the chain is too long or cyclic, so nothing was written."
        }
    }

    /// Do not hand an unresolved final link to another resolution pass: it could be retargeted
    /// after a preview, causing the eventual write to land somewhere the preview did not name.
    static func checkedDestination(_ url: URL) throws -> URL {
        let result = resolveComponents(of: url.path, maxHops: 16)
        if result.unresolved || FS.isSymlink(result.url) { throw UnresolvedSymlink(path: url.path) }
        var st = stat()
        if lstat(result.url.path, &st) != 0 && errno == ELOOP { throw UnresolvedSymlink(path: url.path) }
        return result.url
    }

    static func write(_ data: Data, to url: URL, backup: Bool = true,
                      verifyDestination: ((URL) throws -> Void)? = nil) throws {
        // Config files are commonly symlinks into a dotfiles repo. `replaceItemAt` on a link fails outright
        // ("the file doesn't exist"), so every fix that wrote a file failed for those setups; replacing the
        // link would also have destroyed it and left the real file untouched. Write through it instead.
        let url = try checkedDestination(url)
        try verifyDestination?(url)
        // Only while a fix is being applied: reading the file to hash it costs a read, and the scan path has
        // no use for the answer. The path recorded is the resolved one — the file that actually changed.
        let existed = FS.exists(url)
        let backupURL = backup ? try Backups.backup(url) : nil
        // Fingerprint the captured backup: an external writer can change the source between a
        // separate hash and the copy. Undo must validate against the bytes actually preserved.
        let shaBefore = WriteJournal.isRecording && existed ? FS.sha256(of: backupURL ?? url, budgeted: false) : nil
        // Taking a backup can take time. Recheck the approved target at the write boundary.
        try verifyDestination?(url)
        if existed, isHardLinked(url) {
            // A hard link is the same file under a second name — `~/.claude/settings.json` and
            // `~/dotfiles/claude/settings.json`. Replacing it gave this name a new file and left the other with the old
            // bytes, so the next dotfiles sync put the old value back. Written in place instead; the backup above is
            // what makes that safe.
            do {
                try writeInPlace(data, to: url)
            } catch let failure as InPlaceFailure {
                // Neither the new bytes nor the old ones are in the file. The backup holds the old ones, and only a
                // recorded write gives the person a row whose Undo puts them back.
                if WriteJournal.isRecording {
                    WriteJournal.record(FileWrite(path: url.path, change: .replaced, backupPath: backupURL?.path, trashPath: nil,
                                                  shaBefore: shaBefore, shaAfter: FS.sha256(of: url, budgeted: false) ?? "",
                                                  bytesAfter: FS.fileSize(url)))
                }
                throw failure.underlying
            }
        } else {
            try replace(url, with: data, verifyDestination: verifyDestination)
        }
        if WriteJournal.isRecording {
            WriteJournal.record(FileWrite(path: url.path, change: existed ? .replaced : .created,
                                          backupPath: backupURL?.path, trashPath: nil,
                                          shaBefore: shaBefore, shaAfter: FS.sha256(data),
                                          bytesAfter: Int64(data.count)))
        }
    }

    /// The in-place write failed and the file's former bytes could not be put back either.
    struct InPlaceFailure: Error { var underlying: any Error }

    /// Replaces the bytes of the file at `url` without giving it a new inode.
    ///
    /// There is no rename to make this atomic, so a write that stops part-way — a full disk, a quota, an I/O error —
    /// would leave a truncated file under every name it has: a `settings.json` that no longer parses, which Claude
    /// Code reads as no settings at all, deny rules and hooks included. The former bytes are held and written back
    /// when the new ones do not go in whole; the caller's error is then the write's own, with the file as it was.
    /// `put` is the write, a seam for the failure a test cannot ask a disk for.
    static func writeInPlace(_ data: Data, to url: URL,
                             put: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) throws {
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let former = try handle.readToEnd() ?? Data()
        do {
            try handle.truncate(atOffset: 0)
            try put(handle, data)
            try handle.synchronize()
        } catch let writeError {
            do {
                try handle.truncate(atOffset: 0)
                try handle.write(contentsOf: former)
                try handle.synchronize()
            } catch {
                throw InPlaceFailure(underlying: writeError)
            }
            throw writeError
        }
    }

    /// A regular file with more than one name.
    static func isHardLinked(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG && st.st_nlink > 1
    }

    private static func replace(_ url: URL, with data: Data, verifyDestination: ((URL) throws -> Void)?) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A valid destination name may already use all 255 bytes the filesystem allows. Appending a
        // suffix to it makes the temporary file invalid, so keep its name independent of the destination.
        let tmp = dir.appending(path: ".herdway-\(UUID().uuidString)")
        // The temporary copy holds everything the destination will — MCP `env` tokens in `~/.claude.json`, a
        // 0600 `config.toml` — and it sits beside it until the replace. Written with the default mode it was
        // readable by every account on the Mac for that time, and for good when the app died in between.
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let existingMode = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value
        try writeNew(data, to: tmp, mode: existingMode.map { mode_t($0) })
        // The replace below consumes `tmp` when it works and leaves it behind when it throws — beside the
        // user's own config, hidden, and never cleaned up by anything. A fix that failed for
        // a reason the user then repairs used to leave one of these per attempt in `~/.claude` or `~/.codex`.
        // On the success paths the file is already gone and this is one failed `unlink`.
        defer { try? FileManager.default.removeItem(at: tmp) }
        // The temporary file can itself take time to write. Revalidate before publishing it.
        try verifyDestination?(url)
        if FS.exists(url) {
            // Preserve permissions of the original file.
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp, backupItemName: nil, options: [])
            if let perms = attrs?[.posixPermissions] { try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path) }
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
    }

    /// Creates `url` — which must not exist — holding `data`. With a `mode`, the file never has wider permissions
    /// than that, not even before the first byte; without one it gets what any new file would (0666 less the umask).
    static func writeNew(_ data: Data, to url: URL, mode: mode_t?) throws {
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode ?? 0o666)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)]) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // `open` applied the umask, which can only narrow; `fchmod` makes it exactly the original's.
            if let mode, fchmod(fd, mode) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    static func write(_ string: String, to url: URL, backup: Bool = true,
                      verifyDestination: ((URL) throws -> Void)? = nil) throws {
        try write(Data(string.utf8), to: url, backup: backup, verifyDestination: verifyDestination)
    }
}

enum Trash {
    /// Moves the item to the macOS Trash (recoverable). Never deletes outright.
    ///
    /// Returns where it landed, so a fix can say "in the Trash, here" instead of "gone". macOS owns the item
    /// from that point: Herdway reveals it and does not move it back, because Finder's own Put Back is the
    /// restore the user already knows.
    @discardableResult
    static func move(_ url: URL) throws -> URL? {
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        return out as URL?
    }
}
