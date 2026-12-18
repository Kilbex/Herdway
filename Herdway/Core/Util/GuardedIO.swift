import Foundation

// MARK: - Reading a file that might never answer
//
// Herdway did not come up. Four launches through LaunchServices in a row failed to populate for 150 s to more
// than 180 s, and every `sample` frame sat in `__open`, called from `FS.readString` under
// `InstructionScanner.record`, while scanning one project's `CLAUDE.md`. The same build launched from a shell —
// which inherits the terminal's folder permissions — populated in 15 s with 38,324 successful opens and the
// slowest at 53 ms. The pattern fits a macOS protected-folder consent dialog waiting for an answer at the
// screen; the privacy database cannot be read from a shell and the unified log showed no consent-daemon lines
// at all, so the cause stays unproven.
//
// Whatever the cause, one `open()` must not be able to hold the whole app. That is what this file is for, and
// it stands on its own: a FIFO, a stalled network mount, an evicted iCloud file and a consent dialog all look
// the same from here — a call that does not return.
//
// What it cannot do: make a blocked open fast, or answer macOS's consent question. When a read gives up, the
// item says so and the scan carries on.

/// A file read with a wall-clock deadline, plus the record of what every read cost.
enum GuardedIO {
    /// How long a single read on the scan path may take before Herdway stops waiting for it.
    static let defaultDeadline: TimeInterval = 2.0

    /// After this many reads have timed out in one scan, the rest fail immediately instead of each paying the
    /// deadline again. A consent dialog blocks every file under the folder it guards — 2,293 of them under
    /// `~/Desktop` here — and a scan that waited 2 s for each would be far worse than the stall it replaces.
    static let timeoutBudget = 8

    /// Threads still parked in a read that has already been given up on. `open()` cannot be cancelled, so the
    /// helper stays where it is until macOS returns; the cap stops a pathological tree from spawning hundreds.
    static let maxOutstanding = 24

    /// Why a read produced no bytes, or that it produced some.
    enum Outcome: Sendable, Hashable, Codable {
        case ok(bytes: Int)
        /// The open or the read did not finish within the deadline.
        case timedOut(after: TimeInterval)
        /// The budget above was spent; this read was not attempted.
        case skipped(reason: String)
        /// `open`/`fstat`/`read` failed outright (EACCES, EIO, …).
        case failed(String)
        /// There is no such file. Half the scan's reads are speculative — `settings.local.json` in every
        /// project, `.mcp.json`, `AGENTS.override.md` — so a missing file is the normal case, not a defect,
        /// and it is neither recorded nor reported.
        case absent

        var isOK: Bool { if case .ok = self { return true } else { return false } }
        /// Worth a row in Diagnostics and worth telling the user about.
        var isNoteworthy: Bool {
            switch self { case .ok, .absent: false; case .timedOut, .skipped, .failed: true }
        }
        /// The sentence the item carries in the UI. Kept here so the Doctor, the project row and Diagnostics
        /// all say the same thing about the same file.
        var explanation: String? {
            switch self {
            case .ok, .absent: nil
            case .timedOut(let t): "The file could not be read within \(Format.duration(t)); the scan carried on without it."
            case .skipped(let r): "The file was not read: \(r)"
            case .failed(let e): "The file could not be read: \(e)"
            }
        }
    }

    /// One read, and what it cost.
    struct Attempt: Sendable, Hashable, Codable, Identifiable {
        var path: String
        var seconds: TimeInterval
        var outcome: Outcome
        /// Position in the scan, stamped by the recorder. It is part of the identity because two reads of one
        /// path can be identical in every other field: a read that is *skipped* is never attempted, so it
        /// takes exactly zero seconds and carries the same reason as the next one, and one scan constructs
        /// `ClaudeConfig` five times — five reads of `~/.claude/settings.json`. Keyed on path and duration
        /// alone those five shared an id, and Diagnostics' `ForEach` drew one of them: the same defect
        /// `QuotaWindow.id` and `SwitchRecord.rowID` were given discriminators for. Defaulted so nothing that
        /// constructs an `Attempt` outside the recorder has to know about it.
        var sequence: Int = 0
        var id: String { "\(sequence)|\(path)" }
        var isSlow: Bool { seconds >= 0.25 }
    }

    // MARK: The deadline

    /// Runs `work` on a helper thread and stops waiting for it after `deadline` seconds.
    ///
    /// Synchronous on purpose. `FS.readString` is called from about sixty places, most of them inside
    /// synchronous scanner functions on an actor's executor; an `async` signature would turn every one of them
    /// — and every function that contains them — async for the sake of a timer.
    ///
    /// The helper is a bare `Thread` rather than a Dispatch work item because a blocked one never comes back:
    /// parked GCD workers would exhaust the pool that the rest of the scan is running on.
    private static func withDeadline<T: Sendable>(path: String, deadline: TimeInterval, budgeted: Bool = true,
                                                  _ work: @escaping @Sendable () -> (T?, Outcome)) -> (T?, Attempt) {
        if let reason = state.reasonToSkip(path: path, budgeted: budgeted) {
            let a = Attempt(path: path, seconds: 0, outcome: .skipped(reason: reason))
            state.record(a)
            return (nil, a)
        }
        let started = DispatchTime.now()
        let box = Box<T>()
        let sem = DispatchSemaphore(value: 0)
        pool.submit {
            let parked = box.set(work())
            sem.signal()
            if parked { state.endOutstanding() }
        }

        let elapsed = { Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9 }
        // A little slack over the deadline the helper itself uses, so a read that finishes right at the line is
        // reported as what it was rather than as a timeout.
        if sem.wait(timeout: .now() + deadline + 0.25) == .timedOut, box.abandon() {
            let a = Attempt(path: path, seconds: elapsed(), outcome: .timedOut(after: deadline))
            state.record(a)
            return (nil, a)
        }
        let (value, outcome) = box.take()
        let a = Attempt(path: path, seconds: elapsed(), outcome: outcome)
        state.record(a)
        return (value, a)
    }

    // MARK: The read

    /// Reads up to `maxBytes` of `url`, giving up after `deadline` seconds.
    ///
    /// The open uses `O_NONBLOCK`, which is what makes a FIFO — the reproducible stand-in for any blocking
    /// open — answer at once instead of parking forever. `O_NONBLOCK` does *not* cover a stalled mount or a
    /// consent dialog, where `open()` itself blocks, so the deadline above is what covers those.
    /// `maxBytes` defaults to no limit. It is a limit only where a caller states one: giving `readData` the
    /// 8 MB cap that `readString` has silently truncated Herdway's own 8.5 MB session cache, which then failed
    /// to decode, which re-parsed every transcript on every launch and cost 35 s.
    ///
    /// `budgeted: false` is for the reads a person's own action makes — the file a fix is about to replace, the one an
    /// undo checks. They keep the deadline but not the scan's timeout budget: spent by eight slow reads elsewhere, it
    /// refused them for the rest of the scan, and a fix on an untouched file reported "changed after the preview".
    static func readData(_ url: URL, maxBytes: Int = .max, deadline: TimeInterval = defaultDeadline,
                         budgeted: Bool = true) -> (data: Data?, attempt: Attempt) {
        let path = url.path
        let absolute = Date().addingTimeInterval(deadline)
        return withDeadline(path: path, deadline: deadline, budgeted: budgeted) {
            Self.blockingRead(path, maxBytes: maxBytes, until: absolute, deadline: deadline)
        }
    }

    static func readString(_ url: URL, maxBytes: Int = 8_000_000, deadline: TimeInterval = defaultDeadline) -> (text: String?, attempt: Attempt) {
        let (data, attempt) = readData(url, maxBytes: maxBytes, deadline: deadline)
        return (data.map { String(decoding: $0, as: UTF8.self) }, attempt)
    }

    /// A user-initiated resume must not wait forever on a disconnected project volume.
    static func isDirectory(_ path: String, deadline: TimeInterval = defaultDeadline) -> (exists: Bool?, attempt: Attempt) {
        withDeadline(path: path, deadline: deadline, budgeted: false) {
            var directory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: path, isDirectory: &directory)
            return (exists && directory.boolValue, exists ? .ok(bytes: 0) : .absent)
        }
    }

    /// Lists a directory with the same deadline.
    ///
    /// A listing is an `open()` too — `opendir` on a protected folder is the call macOS holds for a consent
    /// dialog — so `FS.children`, which every scanner walks the tree with, gets the same guard. The rebasing
    /// and symlink handling that `FS.children` needs are done here, on the helper thread, so the whole call is
    /// inside the deadline rather than only its first half.
    static func listDirectory(_ url: URL, includeHidden: Bool, deadline: TimeInterval = defaultDeadline) -> (urls: [URL]?, attempt: Attempt) {
        withDeadline(path: url.path, deadline: deadline) {
            var opts: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants, .skipsPackageDescendants]
            if !includeHidden { opts.insert(.skipsHiddenFiles) }
            let items: [URL]
            do {
                items = try FileManager.default.contentsOfDirectory(
                    at: url.resolvingSymlinksInPath(),
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                    options: opts)
            } catch {
                let e = error as NSError
                // A genuinely missing folder is ordinary. Permission and I/O errors must remain distinct
                // from a successful empty listing: the session index prunes files absent from a listing.
                let underlying = e.userInfo[NSUnderlyingErrorKey] as? NSError
                let absent = (e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError)
                    || ([e, underlying].compactMap { $0 }.contains {
                        $0.domain == NSPOSIXErrorDomain && ($0.code == Int(ENOENT) || $0.code == Int(ENOTDIR))
                    })
                return (nil, absent ? .absent : .failed("directory listing failed (\(e.domain) \(e.code))"))
            }
            // Every item shares one parent, so one comparison decides whether the answer came back under a
            // different spelling than the question (`/var/…` in, `/private/var/…` out).
            let rebase = items.first.map { $0.deletingLastPathComponent().path != url.path } ?? false
            // Decorated, because `lastPathComponent` is not a field read: it goes through `NSString`'s path
            // utilities and allocates an `NSPathStore2` every time. Called from inside the comparator it ran
            // 2·n·log n times per listing — on the 289-entry directories this walks, twenty-odd allocations
            // per entry — and the name is now taken once per entry instead.
            var decorated = items.map { item -> (name: String, url: URL) in
                let name = item.lastPathComponent
                return (name, rebase ? url.appending(path: name) : item)
            }
            decorated.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let out = decorated.map(\.url)
            return (out, .ok(bytes: out.count))
        }
    }

    /// Opens a file for reading with a deadline, for callers that stream rather than slurp.
    ///
    /// A transcript runs to hundreds of megabytes and is read line by line; loading it whole to protect the
    /// open would cost more than the stall it guards against. The deadline covers the `open()` — which is where
    /// every stalled sample sat — and the handle that comes back reads normally afterwards.
    ///
    /// A file that is not a regular file is refused rather than waited on: a FIFO is not a transcript, a skill
    /// or a config, and a streaming caller has nothing to do with one.
    static func openForReading(_ url: URL, deadline: TimeInterval = defaultDeadline) -> FileHandle? {
        let path = url.path
        if let reason = state.reasonToSkip(path: path) {
            state.record(Attempt(path: path, seconds: 0, outcome: .skipped(reason: reason)))
            return nil
        }
        let started = DispatchTime.now()
        let box = HandoffBox()
        let sem = DispatchSemaphore(value: 0)
        pool.submit {
            var outcome: Outcome = .failed("no result")
            var fd = path.withCString { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
            if fd < 0 {
                outcome = openFailure()
            } else {
                var st = stat()
                if fstat(fd, &st) != 0 {
                    outcome = .failed(errnoText()); close(fd); fd = -1
                } else if (st.st_mode & S_IFMT) == S_IFDIR {
                    outcome = .absent; close(fd); fd = -1
                } else if (st.st_mode & S_IFMT) != S_IFREG {
                    outcome = .failed("not a regular file"); close(fd); fd = -1
                } else {
                    let flags = fcntl(fd, F_GETFL)
                    if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
                    outcome = .ok(bytes: Int(st.st_size))
                }
            }
            let parked = box.deliver(fd: fd, outcome: outcome)
            sem.signal()
            if parked { state.endOutstanding() }
        }

        let elapsed = { Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1e9 }
        // The helper may still be inside `open()`. Whatever it eventually gets, nobody wants it: the box closes the
        // descriptor rather than leak it. One that delivered in the meantime is taken as delivered.
        if sem.wait(timeout: .now() + deadline + 0.25) == .timedOut, box.abandon() {
            state.record(Attempt(path: path, seconds: elapsed(), outcome: .timedOut(after: deadline)))
            return nil
        }
        let (fd, outcome) = box.take()
        state.record(Attempt(path: path, seconds: elapsed(), outcome: outcome))
        guard fd >= 0 else { return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Hands a descriptor from the helper thread to the waiter, and closes it instead if the waiter gave up.
    private final class HandoffBox: @unchecked Sendable {
        private let lock = NSLock()
        private var fd: Int32 = -1
        private var outcome: Outcome = .failed("no result")
        private var delivered = false
        private var abandoned = false

        /// True when the waiter had already given up, so this helper was counted as parked (`abandon`).
        func deliver(fd: Int32, outcome: Outcome) -> Bool {
            lock.lock(); defer { lock.unlock() }
            delivered = true
            if abandoned { if fd >= 0 { close(fd) }; return true }
            self.fd = fd; self.outcome = outcome
            return false
        }
        /// Gives up on the helper and counts it as parked — false when its answer arrived first, which is then taken.
        func abandon() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !delivered else { return false }
            abandoned = true
            GuardedIO.state.beginOutstanding()
            return true
        }
        func take() -> (Int32, Outcome) {
            lock.lock(); defer { lock.unlock() }
            let r = (fd, outcome)
            fd = -1
            return r
        }
    }

    /// The part that may never return. Runs on the helper thread only.
    private static func blockingRead(_ path: String, maxBytes: Int, until: Date, deadline: TimeInterval) -> (Data?, Outcome) {
        let fd = path.withCString { open($0, O_RDONLY | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { return (nil, openFailure()) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return (nil, .failed(errnoText())) }
        guard (st.st_mode & S_IFMT) != S_IFDIR else { return (nil, .absent) }
        let kind = st.st_mode & S_IFMT
        let isRegular = kind == S_IFREG
        // A device can produce bytes without ever reaching EOF (`/dev/zero`), so a configuration
        // symlink to one must not fill memory while the caller waits for its deadline. Keep FIFO
        // handling below: an open pipe is also the bounded stand-in for a stalled read.
        guard isRegular || kind == S_IFIFO else { return (nil, .failed("not a regular file")) }
        if isRegular {
            // A regular file never returns EAGAIN, and clearing the flag keeps the read identical to what
            // `FileHandle` did before. A stalled mount can still block here; the caller's deadline covers it.
            let flags = fcntl(fd, F_GETFL)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) }
        }
        var out = Data()
        // A sparse file can advertise terabytes without occupying any disk space. Reserve one read,
        // then grow as bytes arrive, instead of allocating that advertised size before the deadline.
        out.reserveCapacity(min(maxBytes, 64 * 1024, max(0, Int(st.st_size))))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while out.count < maxBytes {
            // Readable files and continuously fed pipes never return EAGAIN. The worker must stop
            // them too, rather than continue reading and retaining bytes after its caller gives up.
            guard until.timeIntervalSinceNow > 0 else { return (nil, .timedOut(after: deadline)) }
            let want = min(buffer.count, maxBytes - out.count)
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, want) }
            if n > 0 { out.append(contentsOf: buffer[0..<n]); continue }
            if n == 0 { break }                                   // end of file
            if errno == EINTR { continue }
            guard errno == EAGAIN || errno == EWOULDBLOCK else { return (nil, .failed(errnoText())) }
            // Nothing to read yet, and this is not a regular file: a FIFO with no writer, a device, a socket.
            // Wait for it, but only until the deadline the caller set.
            let remaining = until.timeIntervalSinceNow
            guard remaining > 0 else { return (nil, .timedOut(after: deadline)) }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, Int32(min(remaining, 30) * 1000))
            if ready == 0 { return (nil, .timedOut(after: deadline)) }
            if ready < 0, errno != EINTR { return (nil, .failed(errnoText())) }
        }
        // A FIFO with no writer reads end-of-file at once under `O_NONBLOCK` — POSIX says so — and reporting
        // that as an empty CLAUDE.md would put a zero-token instruction file in the inventory where there is
        // no instruction file at all. Nothing came back and nothing can be accounted for: say that.
        guard isRegular || !out.isEmpty else { return (nil, .failed("not a regular file")) }
        return (out, .ok(bytes: out.count))
    }

    private static func errnoText() -> String { String(cString: strerror(errno)) }

    /// Classifies a failed `open`. "No such file" is the expected answer for most of what a scan asks for.
    private static func openFailure() -> Outcome {
        switch errno {
        case ENOENT, ENOTDIR, EISDIR: .absent
        default: .failed(errnoText())
        }
    }

    private static let pool = WorkerPool()

    /// Threads that run the guarded syscalls, reused between calls.
    ///
    /// One thread per read was the obvious implementation and it is too expensive here: a launch makes 38,324
    /// reads on this Mac, and 50 µs of thread creation apiece is two seconds of overhead added to the very path
    /// this file exists to keep quick. Dispatch is not the alternative either — a work item parked in a blocked
    /// `open()` never comes back, and enough of them would exhaust the global pool the rest of the scan runs on.
    ///
    /// So: workers are reused, a worker lost to a blocked syscall simply never returns to the idle set (the
    /// pool grows around it), and an idle worker retires after a few seconds so a burst leaves nothing behind.
    final class WorkerPool: @unchecked Sendable {
        private let condition = NSCondition()
        private var queue: [@Sendable () -> Void] = []
        private var idle = 0
        /// How long a worker waits for more work before exiting.
        private let idleTimeout: TimeInterval = 5

        func submit(_ job: @escaping @Sendable () -> Void) {
            condition.lock()
            queue.append(job)
            // A signal is not a token: two submits that both find one idle worker wake that one worker, and
            // the second job waits until it finishes the first — which, when the first is the blocked open
            // this pool exists for, is never. Every queued job needs an idle worker of its own; otherwise a
            // new one is spawned, which finds the queue non-empty and starts on it at once.
            if idle >= queue.count {
                condition.signal()
                condition.unlock()
                return
            }
            condition.unlock()
            spawn()
        }

        private func spawn() {
            let t = Thread { [self] in
                while true {
                    condition.lock()
                    while queue.isEmpty {
                        idle += 1
                        // A live sampler can keep this worker alive for days. Drain Foundation's deadline
                        // objects too; they are created outside the job's autorelease pool below.
                        let signalled = autoreleasepool { condition.wait(until: Date().addingTimeInterval(idleTimeout)) }
                        idle -= 1
                        // A timed-out wait and a lost signal look the same from here, so the queue is
                        // re-checked under the lock before retiring; otherwise a job submitted in that window
                        // would sit in the queue with nobody left to run it.
                        if !signalled, queue.isEmpty { condition.unlock(); return }
                    }
                    let job = queue.removeFirst()
                    condition.unlock()
                    // One pool per job, because a bare `Thread` has none. Everything these jobs call is
                    // Foundation — `contentsOfDirectory`, `URL.lastPathComponent`, `resolvingSymlinksInPath`,
                    // `resourceValues` — and every one of those returns autoreleased objects. With no pool on
                    // the thread they were held until the worker retired, and a launch submits 38,324 jobs:
                    // 93,809 `NSPathStore2` and 115,055 `CFString` instances were still live four seconds
                    // after the scan finished, 29 MB of them, measured with `heap`.
                    autoreleasepool { job() }
                }
            }
            // A helper that may never return should not also cost a megabyte of stack.
            t.stackSize = 512 * 1024
            t.name = "herdway.guarded-io"
            // The caller is blocked on a semaphore waiting for this thread, and a semaphore donates no
            // priority: at the default QoS the handoff measured 14.3 µs against 10.4 µs here, on a path that
            // runs 38,324 times per launch.
            t.qualityOfService = .userInitiated
            t.start()
        }
    }

    /// Holds the helper thread's answer until the waiter takes it, or forever if the waiter gave up.
    ///
    /// Only a helper the waiter gave up on counts against `maxOutstanding`. Every read used to be counted from its
    /// start, so with 24 of them merely in flight — the scan's task groups on a Mac with that many cores — the 25th
    /// read of a local file was refused as "24 earlier reads are still blocked", and a fix or an undo reading its
    /// file at that moment reported it unreadable. The count is taken under this lock, so the helper's own check
    /// below cannot miss it.
    private final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (T?, Outcome) = (nil, .failed("no result"))
        private var finished = false
        private var abandoned = false
        /// True when the waiter had already given up, so this helper was counted as parked (`abandon`).
        func set(_ v: (T?, Outcome)) -> Bool {
            lock.lock(); defer { lock.unlock() }
            value = v; finished = true
            return abandoned
        }
        /// Gives up on the helper and counts it as parked — false when its answer arrived first, which is then taken.
        func abandon() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !finished else { return false }
            abandoned = true
            GuardedIO.state.beginOutstanding()
            return true
        }
        func take() -> (T?, Outcome) { lock.lock(); defer { lock.unlock() }; return value }
    }

    // MARK: Diagnostics

    static let state = Recorder()

    /// Every read of the current scan, and the budget that stops a blocked folder from costing minutes.
    ///
    /// A plain global with a lock rather than an actor: the scanners that read files are synchronous, run
    /// inside task groups, and are called from `nonisolated` statics all over the code base. Making them all
    /// `async` to reach an actor would change every scanner signature for a counter.
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        /// Reads that failed, timed out or were skipped: every one, up to `unreadableLimit`. `report().unreadable`
        /// names them per file to the project rows, so none may be ranked away.
        private var attempts: [Attempt] = []
        /// Reads that worked, slowly: ranked, and the fastest dropped past 400.
        private var slow: [Attempt] = []
        static let unreadableLimit = 5_000
        private var timeouts = 0
        /// The initial budget also protects startup reads. Once a scan closes, idle faults must not spend
        /// that scan's budget again and refuse every future read until a manual refresh.
        private var scanIsActive = true
        private var outstanding = 0
        private var started = Date()
        /// Totals over the whole scan, so the cost of guarding can be stated rather than assumed.
        private var operations = 0
        private var totalSeconds: TimeInterval = 0

        /// Clears the counters at the start of a scan. Attempts from the previous scan go with them: the
        /// Diagnostics list is about the scan that just ran.
        func beginScan() {
            lock.lock(); defer { lock.unlock() }
            attempts.removeAll(keepingCapacity: true)
            slow.removeAll(keepingCapacity: true)
            timeouts = 0
            scanIsActive = true
            operations = 0
            totalSeconds = 0
            started = Date()
        }

        /// Closes the scan's budget once its report has been taken.
        ///
        /// The budget exists so one blocked folder cannot cost a scan minutes. Left spent, it outlived the scan:
        /// after eight slow opens every guarded read in the app was refused until the next refresh — the live
        /// sampler's session files, the settings file a fix has to read ("cannot read settings.json"), an
        /// undo's backup — and on a Mac where every scan meets the same eight, that was every read between scans.
        /// Reads still blocked keep counting against `maxOutstanding`, which is about threads, not scans.
        func endScan() {
            lock.lock(); defer { lock.unlock() }
            timeouts = 0
            scanIsActive = false
        }

        func record(_ attempt: Attempt) {
            lock.lock(); defer { lock.unlock() }
            operations += 1
            totalSeconds += attempt.seconds
            if case .timedOut = attempt.outcome { timeouts += 1 }
            // Keep every read that failed or was slow, and enough of the rest to rank them; a scan makes tens of
            // thousands of successful or simply-absent reads and none of them is worth a row.
            guard attempt.outcome.isNoteworthy || attempt.isSlow else { return }
            var a = attempt
            a.sequence = operations
            // Ranking the two kinds together kept the 300 slowest, and a skipped read takes no time at all: past
            // 400, the unreadable files went first, and their projects stopped saying so.
            if a.outcome.isNoteworthy {
                if attempts.count < Self.unreadableLimit { attempts.append(a) }
            } else {
                slow.append(a)
                if slow.count > 400 {
                    slow.sort { $0.seconds > $1.seconds }
                    slow.removeLast(slow.count - 300)
                }
            }
        }

        func beginOutstanding() { lock.lock(); outstanding += 1; lock.unlock() }
        func endOutstanding() { lock.lock(); outstanding = max(0, outstanding - 1); lock.unlock() }

        /// nil when the read should be attempted; otherwise why it will not be.
        func reasonToSkip(path: String, budgeted: Bool = true) -> String? {
            // A protected folder whose consent dialog is still on screen: every file under it would block, so
            // none of them is attempted until macOS has answered.
            if let r = FolderAccessProbe.shared.reasonToSkip(path: path) { return r }
            lock.lock(); defer { lock.unlock() }
            if budgeted, scanIsActive, timeouts >= GuardedIO.timeoutBudget {
                return "\(timeouts) earlier reads in this scan did not return within \(Format.duration(GuardedIO.defaultDeadline)), so the rest are not attempted"
            }
            if outstanding >= GuardedIO.maxOutstanding {
                return "\(outstanding) earlier reads are still blocked"
            }
            return nil
        }

        func report() -> ScanIOReport {
            lock.lock(); defer { lock.unlock() }
            let unreadable = attempts.sorted { $0.seconds > $1.seconds }
            let sorted = (unreadable + slow).sorted { $0.seconds > $1.seconds }
            return ScanIOReport(slowest: Array(sorted.prefix(25)),
                                unreadable: unreadable,
                                timeouts: timeouts,
                                outstanding: outstanding,
                                operations: operations,
                                totalSeconds: totalSeconds,
                                deadline: GuardedIO.defaultDeadline,
                                startedAt: started)
        }
    }
}

/// What the last scan's file reads cost, shown in Settings ▸ Diagnostics.
struct ScanIOReport: Codable, Sendable, Hashable {
    var slowest: [GuardedIO.Attempt] = []
    var unreadable: [GuardedIO.Attempt] = []
    var timeouts: Int = 0
    var outstanding: Int = 0
    /// Every guarded read and listing of the scan, and what they cost in total, so the price of the deadline
    /// is a number in the app rather than an assumption.
    var operations: Int = 0
    var totalSeconds: TimeInterval = 0
    var deadline: TimeInterval = GuardedIO.defaultDeadline
    var startedAt: Date? = nil

    var isEmpty: Bool { slowest.isEmpty && unreadable.isEmpty }
    /// Files the scan could not read, by path.
    var unreadablePaths: Set<String> { Set(unreadable.map(\.path)) }
    func outcome(for path: String) -> GuardedIO.Outcome? { unreadable.first { $0.path == path }?.outcome }
}
