import Foundation

struct ShellResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
    let duration: TimeInterval
    var outputLimitExceeded = false
    /// A descendant may still hold a pipe after the command exits; its remaining output is unknown.
    var outputIncomplete = false

    var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    var stderrString: String { String(decoding: stderr, as: UTF8.self) }
    var succeeded: Bool { status == 0 && !timedOut && !outputLimitExceeded && !outputIncomplete }
}

/// Runs external processes with a timeout, capturing output without pipe deadlocks.
enum Shell {
    /// A timeout alone still lets a noisy CLI or git command retain gigabytes of output.
    /// Both streams share this ceiling; a truncated answer must never be treated as complete.
    static let maximumOutputBytes = 16 << 20
    struct NotFound: Error, CustomStringConvertible { let name: String; var description: String { "executable not found: \(name)" } }

    private static let processQueue = DispatchQueue(label: "herdway.shell.process", qos: .userInitiated, attributes: .concurrent)

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    static func run(_ executable: String, _ args: [String] = [], cwd: String? = nil, env: [String: String]? = nil,
                    timeout: TimeInterval = 20, stdin: Data? = nil) async throws -> ShellResult {
        try Task.checkCancellation()
        let cancel = CancelFlag()
        let result = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ShellResult, Error>) in
                processQueue.async {
                    do {
                        if cancel.isCancelled { continuation.resume(throwing: CancellationError()); return }
                        let exe: String
                        if executable.hasPrefix("/") { exe = executable }
                        else if let found = LoginEnvironment.shared.which(executable) { exe = found }
                        else { throw NotFound(name: executable) }
                        if cancel.isCancelled { continuation.resume(throwing: CancellationError()); return }
                        let environment = env ?? LoginEnvironment.shared.environment
                        let output = try runSync(exe, args, cwd: cwd, env: environment, timeout: timeout, stdin: stdin,
                                                 isCancelled: { cancel.isCancelled })
                        continuation.resume(returning: output)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }, onCancel: {
            cancel.cancel()
        })
        try Task.checkCancellation()
        return result
    }

    /// Walks live descendants of `rootPID` via `proc_listallpids` / `PROC_PIDTBSDINFO` so killing a timed-out
    /// or cancelled command also stops grandchildren holding stdout/stderr pipes open.
    static func terminateProcessTree(rootPID: Int32, process: Process, grace: TimeInterval = 0.3) {
        let targets = descendantPIDs(of: rootPID) + [rootPID]
        for pid in targets { _ = kill(pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(max(0.05, grace))
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        let remaining = descendantPIDs(of: rootPID) + (process.isRunning ? [rootPID] : [])
        for pid in remaining { _ = kill(pid, SIGKILL) }
    }

    /// Every live PID on the host via `proc_listallpids`.
    /// Note: `proc_listallpids` takes its buffer size in bytes but returns the number of PIDs (not bytes).
    static func allPIDs() -> [pid_t] {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        let capacity = Int(estimated) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard actualCount > 0 else { return [] }
        return pids[0..<min(Int(actualCount), pids.count)].filter { $0 > 0 }
    }

    static func descendantPIDs(of root: Int32) -> [Int32] {
        guard root > 1 else { return [] }
        var children: [Int32: [Int32]] = [:]
        for pid in allPIDs() {
            guard pid > 1 else { continue }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: info))
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size {
                let ppid = Int32(info.pbi_ppid)
                if ppid != pid { children[ppid, default: []].append(pid) }
            }
        }
        var out: [Int32] = []
        var visited: Set<Int32> = [root]
        var stack = [root]
        while let current = stack.popLast() {
            for child in children[current] ?? [] where visited.insert(child).inserted {
                out.append(child)
                stack.append(child)
            }
        }
        return out.reversed()
    }

    static func runSync(_ exe: String, _ args: [String], cwd: String?, env: [String: String], timeout: TimeInterval, stdin: Data?) throws -> ShellResult {
        try runSync(exe, args, cwd: cwd, env: env, timeout: timeout, stdin: stdin, isCancelled: { Task.isCancelled })
    }

    private static func runSync(_ exe: String, _ args: [String], cwd: String?, env: [String: String], timeout: TimeInterval,
                                stdin: Data?, isCancelled: () -> Bool) throws -> ShellResult {
        if isCancelled() { throw CancellationError() }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        proc.environment = env
        // An explicit working directory is part of the command. Let launch fail if it disappeared
        // or is not a directory; inheriting Herdway's folder can query an unrelated checkout instead.
        if let cwd { proc.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let inPipe = Pipe()
        proc.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        let drains = (out: PipeDrain(outPipe.fileHandleForReading), err: PipeDrain(errPipe.fileHandleForReading))
        let group = DispatchGroup()
        var drainCompletions: [OnceFlag] = []
        // Clear handlers and close both ends even when Process.run throws. The parent never needs its
        // copy of the child's pipe ends after launch.
        defer {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            drains.out.close()
            drains.err.close()
            for pipe in [inPipe, outPipe, errPipe] {
                try? pipe.fileHandleForReading.close()
                try? pipe.fileHandleForWriting.close()
            }
            // A cancelled read or a failed launch may never deliver EOF to its detached handlers.
            for finished in drainCompletions where finished.claim() { group.leave() }
        }
        let inputFD = inPipe.fileHandleForWriting.fileDescriptor
        if stdin != nil {
            let flags = fcntl(inputFD, F_GETFL)
            guard flags != -1, fcntl(inputFD, F_SETFL, flags | O_NONBLOCK) != -1,
                  fcntl(inputFD, F_SETNOSIGPIPE, 1) != -1 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        let collector = OutputCollector()
        // Event-driven draining. A blocking read per pipe would hold a libdispatch worker thread for the whole
        // run, and Herdway starts six of these at once (one per agent); once the pool throttles, a reader can be
        // scheduled seconds late and a bounded wait then returns empty output for a process that exited fine.
        for (pipe, drain, isErr) in [(outPipe, drains.out, false), (errPipe, drains.err, true)] {
            group.enter()
            let finished = OnceFlag()
            drainCompletions.append(finished)
            pipe.fileHandleForReading.readabilityHandler = { h in
                switch drain.read() {
                case .data(let d): collector.append(d, isErr: isErr)
                case .wouldBlock: break
                case .ended:
                    h.readabilityHandler = nil
                    if finished.claim() { group.leave() }
                }
            }
        }
        let started = Date()
        if isCancelled() { throw CancellationError() }
        try proc.run()
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        var inputOffset = 0
        var inputClosed = stdin == nil
        let deadline = started.addingTimeInterval(timeout)
        var timedOut = false
        var terminated = false
        while proc.isRunning {
            if isCancelled() || collector.outputLimitExceeded || Date() > deadline {
                timedOut = !isCancelled() && !collector.outputLimitExceeded
                terminated = true
                terminateProcessTree(rootPID: proc.processIdentifier, process: proc, grace: 0.3)
                break
            }
            if let stdin, !inputClosed {
                // A blocking FileHandle.write can fill the pipe before the timeout loop ever starts.
                // Feed only what the child accepts, checking the deadline between bounded writes. A
                // child that closes stdin early must not raise SIGPIPE in Herdway.
                while inputOffset < stdin.count, Date() <= deadline, !isCancelled(), !collector.outputLimitExceeded {
                    let count = stdin.withUnsafeBytes { bytes in
                        Darwin.write(inputFD, bytes.baseAddress! + inputOffset, min(64 << 10, stdin.count - inputOffset))
                    }
                    if count > 0 { inputOffset += count }
                    else if count < 0, errno == EINTR { continue }
                    else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK { break }
                    else { inputClosed = true; break }
                }
                if inputOffset == stdin.count || inputClosed {
                    try? inPipe.fileHandleForWriting.close()
                    inputClosed = true
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        try? inPipe.fileHandleForWriting.close()
        proc.waitUntilExit()
        let drainDeadline = Date().addingTimeInterval(terminated ? 0.3 : 5)
        var drained = false
        while !isCancelled() {
            if group.wait(timeout: .now() + 0.05) == .success { drained = true; break }
            if Date() >= drainDeadline { break }
        }
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        if isCancelled() { throw CancellationError() }
        return ShellResult(status: proc.terminationStatus, stdout: collector.out, stderr: collector.err,
                           timedOut: timedOut, duration: Date().timeIntervalSince(started),
                           outputLimitExceeded: collector.outputLimitExceeded, outputIncomplete: !drained)
    }

    /// `text` as one word a POSIX shell reads back as exactly those characters.
    ///
    /// Herdway prints commands for a person to paste into a terminal, and the names and paths in them come from
    /// files an agent or a cloned repository wrote: an MCP server called `x; rm -rf ~`, a project folder called
    /// `a$(cmd)b`. Inside double quotes `$( )`, backticks and `\` still run, so a name is quoted with single
    /// quotes, in which nothing does, and a `'` in it is closed, escaped and reopened. A word made only of
    /// characters no shell treats specially is left as it is, so an ordinary command reads as it always did.
    static func quote(_ text: String) -> String {
        if !text.isEmpty, text.unicodeScalars.allSatisfy(plainScalars.contains) { return text }
        return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Letters, digits and the punctuation a shell reads literally anywhere in a word. Not `~` (home), `#`
    /// (comment), `=` (assignment), `!` (history), or anything that starts a substitution, a list or a redirect.
    private static let plainScalars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_@%+:,./-")

    final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private let maximumBytes: Int
        private var _out = Data(), _err = Data()
        private var exceeded = false
        init(maximumBytes: Int = Shell.maximumOutputBytes) { self.maximumBytes = max(0, maximumBytes) }
        var out: Data { lock.lock(); defer { lock.unlock() }; return _out }
        var err: Data { lock.lock(); defer { lock.unlock() }; return _err }
        var outputLimitExceeded: Bool { lock.lock(); defer { lock.unlock() }; return exceeded }
        func append(_ d: Data, isErr: Bool) {
            lock.lock(); defer { lock.unlock() }
            guard !exceeded else { return }
            let remaining = maximumBytes - _out.count - _err.count
            if d.count > remaining { exceeded = true }
            let retained = d.prefix(remaining)
            if isErr { _err.append(retained) } else { _out.append(retained) }
        }
    }

    /// A pipe's read end, drained from its readability handler one non-blocking read at a time.
    ///
    /// `read(upToCount:)` waits for its whole count or end of file. A child that printed its version and exited while
    /// a helper it started still held the pipe — `agy` starts an updater — left that line inside the pending read: the
    /// drain wait gave up, and the run reported success with empty output five seconds late. `availableData` returns
    /// what is there but raises an Objective-C exception on a handle cleanup has closed, and so does `fileDescriptor`
    /// itself. So the descriptor is taken once, while it is open, and each read and the close are serialised: no late
    /// callback reads a number cleanup has given up, which the next open could have been handed.
    final class PipeDrain: @unchecked Sendable {
        enum Read { case data(Data), wouldBlock, ended }
        private let lock = NSLock()
        private let fd: Int32
        private var closed = false

        init(_ handle: FileHandle) {
            fd = handle.fileDescriptor
            // Only Herdway's end: the child writes through a descriptor of its own, which this does not change.
            let flags = fcntl(fd, F_GETFL)
            if flags != -1 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        }

        func read() -> Read {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return .ended }
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count > 0 { return .data(Data(buffer[..<count])) }
                if count == 0 { return .ended }
                if errno == EINTR { continue }
                return errno == EAGAIN || errno == EWOULDBLOCK ? .wouldBlock : .ended
            }
        }

        /// Before the handle closes: no read after this touches the descriptor.
        func close() { lock.lock(); closed = true; lock.unlock() }
    }

    /// One-shot latch so an EOF that arrives twice cannot unbalance a DispatchGroup.
    final class OnceFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }
}
