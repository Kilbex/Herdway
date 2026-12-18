import Darwin
import Foundation

/// Reads accessible processes directly from the kernel, using `ps` only for denied rows. A sampler keeps
/// CPU counters between readings; accessible command lines are read again so an `exec` is visible.
/// Denied rows on discovery passes are read at most once a minute; explicit pid queries always read them.
final class NativeProcessSampler: @unchecked Sendable {
    private struct CPUReading {
        var startedSeconds: UInt64
        var startedMicroseconds: UInt64
        var sampledAt: TimeInterval
        var ticks: UInt64
    }
    private let lock = NSLock()
    private var cpu: [Int32: CPUReading] = [:]
    private var restrictedRows = RestrictedRowsCache()

    /// Only discovery uses this cache. Pruning against each pass's denied pids drops exited processes
    /// and rows that became accessible; a newly denied pid is included at the next minute boundary.
    struct RestrictedRowsCache {
        private var sampledAt: TimeInterval?
        private var cached: [ProcessMonitor.PSRow] = []

        mutating func rows(pids: [Int32], uptime: TimeInterval,
                           read: ([Int32]) -> [ProcessMonitor.PSRow]) -> [ProcessMonitor.PSRow] {
            let wanted = Set(pids)
            cached.removeAll { !wanted.contains($0.pid) }
            guard !pids.isEmpty else { return [] }
            if sampledAt.map({ uptime < $0 || uptime - $0 >= 60 }) ?? true {
                cached = read(pids).filter { wanted.contains($0.pid) }
                sampledAt = uptime
            }
            return cached
        }
    }
    private static let nanosecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    func rows(query: ProcessMonitor.PSQuery) -> [ProcessMonitor.PSRow] {
        lock.lock()
        defer { lock.unlock() }
        let pids: [Int32]
        switch query {
        case .all:
            guard let listed = Self.allPids() else { return ProcessMonitor.psRows(query: query) }
            pids = listed
        case .pids(let selected): pids = selected
        }
        let now = Date().timeIntervalSince1970
        let uptime = ProcessInfo.processInfo.systemUptime
        var out: [ProcessMonitor.PSRow] = []
        out.reserveCapacity(pids.count)
        var alive: Set<Int32> = []
        var restricted: [Int32] = []
        for pid in pids where pid > 0 {
            // Foundation's temporary strings and data are drained per process, including on detached tasks.
            autoreleasepool {
                var info = proc_bsdinfo()
                // Cleared before each call that is asked why it failed: a success leaves `errno` alone, so an `ESRCH` from an earlier pid
                // made a later one whose argument block could not be read look like an exit, and it never reached the `ps` fallback.
                errno = 0
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout.size(ofValue: info))) == MemoryLayout.size(ofValue: info),
                      let parent = Int32(exactly: info.pbi_ppid) else {
                    if errno != ESRCH { restricted.append(pid) }
                    return
                }
                let elapsed = max(0, now - Double(info.pbi_start_tvsec) - Double(info.pbi_start_tvusec) / 1e6)
                var usage = rusage_info_v2()
                errno = 0
                let read = withUnsafeMutablePointer(to: &usage) {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                        proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                    }
                }
                guard read == 0 else {
                    if errno != ESRCH { restricted.append(pid) }
                    return
                }
                errno = 0
                guard let command = Self.command(pid: pid) else {
                    if errno != ESRCH { restricted.append(pid) }
                    return
                }
                let total = usage.ri_user_time &+ usage.ri_system_time
                let percent: Double
                if let previous = cpu[pid], previous.startedSeconds == info.pbi_start_tvsec,
                   previous.startedMicroseconds == info.pbi_start_tvusec, uptime > previous.sampledAt {
                    percent = Self.cpuPercent(before: previous.ticks, after: total, seconds: uptime - previous.sampledAt)
                } else {
                    percent = Self.cpuPercent(before: 0, after: total, seconds: elapsed)
                }
                cpu[pid] = CPUReading(startedSeconds: info.pbi_start_tvsec, startedMicroseconds: info.pbi_start_tvusec,
                                      sampledAt: uptime, ticks: total)
                alive.insert(pid)
                // `args` stays the space-joined line it always was: `ProcessIdentity` compares it before a Quit.
                // argv and the exec path travel beside it, for the readers that need to know where an argument ends.
                out.append(ProcessMonitor.PSRow(pid: pid, ppid: parent, cpu: percent,
                                               rss: Int64(clamping: usage.ri_resident_size / 1024), elapsed: elapsed,
                                               args: command.argv.joined(separator: " "), argv: command.argv, execPath: command.execPath))
            }
        }
        // macOS restricts libproc/argv access to some processes owned by other users. The system's `ps` is
        // setuid and can still read those rows. Query only denied pids so discovery and orphan detection keep
        // their original coverage, while ordinary agent trees require no child process between full passes.
        if query == .all {
            let fallback = restrictedRows.rows(pids: restricted, uptime: uptime) {
                ProcessMonitor.psRows(query: .pids($0), selectionLimit: 4_096)
            }
            out += fallback
            alive.formUnion(fallback.map(\.pid))
        } else if !restricted.isEmpty {
            // The fallback promotes an oversized PID query to a full list. Keep only the requested rows;
            // otherwise it would duplicate native rows and replace their interval CPU readings.
            let wanted = Set(restricted)
            let fallback = ProcessMonitor.psRows(query: .pids(restricted), selectionLimit: 4_096)
                .filter { wanted.contains($0.pid) }
            out += fallback
            alive.formUnion(fallback.map(\.pid))
        }
        // A full discovery pass is also the lifetime bound: exited processes cannot leave counters behind.
        if query == .all { cpu = cpu.filter { alive.contains($0.key) } }
        return out
    }

    static func cpuPercent(before: UInt64, after: UInt64, seconds: TimeInterval) -> Double {
        guard after >= before, seconds.isFinite, seconds > 0 else { return 0 }
        // rusage_info CPU times use Mach ticks (24 MHz on Apple Silicon), not nanoseconds.
        return Double(after - before) * nanosecondsPerTick / 1e9 / seconds * 100
    }

    private static func allPids() -> [Int32]? {
        let needed = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard needed > 0 else { return nil }
        // Leave room for processes starting between the size query and the reading. Retry a full buffer.
        var capacity = Int(needed) / MemoryLayout<Int32>.stride + 128
        for _ in 0..<3 {
            var pids = [Int32](repeating: 0, count: capacity)
            let bytes = pids.withUnsafeMutableBytes { proc_listpids(UInt32(PROC_ALL_PIDS), 0, $0.baseAddress, Int32($0.count)) }
            guard bytes > 0 else { return nil }
            let count = Int(bytes) / MemoryLayout<Int32>.stride
            if count < capacity { return Array(pids.prefix(count).filter { $0 > 0 }) }
            capacity *= 2
        }
        return nil
    }

    private static func command(pid: Int32) -> (execPath: String, argv: [String])? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var count = 0
        guard sysctl(&mib, 3, nil, &count, nil, 0) == 0, count > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = bytes.withUnsafeMutableBytes { sysctl(&mib, 3, $0.baseAddress, &count, nil, 0) }
        guard status == 0 else { return nil }
        return processArguments(in: bytes.prefix(count))
    }

    /// The command line as `ps` would print it: argv joined with spaces.
    static func arguments(in bytes: ArraySlice<UInt8>) -> String? {
        processArguments(in: bytes)?.argv.joined(separator: " ")
    }

    /// KERN_PROCARGS2: argc, executable path, padding NULs, exactly argc arguments, then environment.
    /// Stop at argc: environment variables never form part of a displayed or classified command line.
    ///
    /// The exec path is the path `execve` was given (`/opt/homebrew/bin/claude` for a `claude` typed in a shell, whose
    /// argv[0] is `claude`). It sits before argv in the same block, which is why a `process.title` that rewrites argv
    /// leaves it alone — what `ProcessMonitor.executable(argv:execPath:)` relies on to tell a retitled process from a
    /// path with a space in it.
    static func processArguments(in bytes: ArraySlice<UInt8>) -> (execPath: String, argv: [String])? {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc <= bytes.count else { return nil }
        let stringsStart = bytes.startIndex + MemoryLayout<Int32>.size
        var cursor = stringsStart
        guard let pathEnd = bytes[cursor...].firstIndex(of: 0) else { return nil }
        let execPath = String(decoding: bytes[cursor..<pathEnd], as: UTF8.self)
        // XNU pads the executable path, including its NUL, to an 8-byte boundary after argc. Compute that
        // boundary from the path, never from the first nonempty argument: eight empty arguments occupy a
        // whole alignment block and skipping them would expose environment values as arguments.
        let pathBytes = pathEnd - stringsStart + 1
        cursor = stringsStart + ((pathBytes + 7) / 8) * 8
        guard cursor <= bytes.endIndex, bytes[(pathEnd + 1)..<cursor].allSatisfy({ $0 == 0 }),
              argc <= bytes.endIndex - cursor else { return nil }
        var args: [String] = []
        for _ in 0..<argc {
            guard cursor < bytes.endIndex, let end = bytes[cursor...].firstIndex(of: 0) else { return nil }
            args.append(String(decoding: bytes[cursor..<end], as: UTF8.self))
            cursor = end + 1
        }
        return (execPath, args)
    }

}
