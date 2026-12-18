import Darwin
import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct NativeProcessSamplerTests {
    @Test func argumentsPreserveUnicodeSpacesAndEmptyArgumentsWithoutReadingEnvironment() {
        var argc: Int32 = 4
        var bytes = withUnsafeBytes(of: &argc) { Array($0) }
        // The 19-byte executable path and its NUL need four padding bytes to reach the kernel's boundary.
        bytes += Array("/tmp/项目/my tool".utf8) + [0, 0, 0, 0, 0]
        bytes += Array("/tmp/项目/my tool\0two words\0\0--stdio\0SECRET=must-not-appear\0".utf8)
        #expect(NativeProcessSampler.arguments(in: bytes[...]) == "/tmp/项目/my tool two words  --stdio")
        #expect(NativeProcessSampler.arguments(in: bytes.dropLast(bytes.count - 5)) == nil)
        #expect(NativeProcessSampler.arguments(in: [0, 0, 0, 0, 0][...]) == nil)
    }

    @Test func countersUseTheMachinesMachTimebaseAndHandleResets() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let ticksPerSecond = UInt64(1e9 * Double(info.denom) / Double(info.numer))
        #expect(abs(NativeProcessSampler.cpuPercent(before: 0, after: ticksPerSecond, seconds: 1) - 100) < 0.001)
        #expect(NativeProcessSampler.cpuPercent(before: 20, after: 10, seconds: 2) == 0)
        #expect(NativeProcessSampler.cpuPercent(before: 0, after: 10, seconds: 0) == 0)
        #expect(NativeProcessSampler.cpuPercent(before: 0, after: 10, seconds: .nan) == 0)
    }

    @Test func nativeRowsAgreeWithPSOnAnOwnedProcessAndNoticeExec() throws {
        let process = Process()
        let input = Pipe()
        let ready = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf ready; read -r line; exec /bin/sleep 20"]
        process.standardInput = input
        process.standardOutput = ready
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        try ready.fileHandleForWriting.close()
        // Process.run returning does not mean the interpreter has finished starting. During that gap
        // ps can return only "(sh)" while KERN_PROCARGS2 already has the complete argv.
        #expect(try ready.fileHandleForReading.read(upToCount: 5) == Data("ready".utf8))
        try ready.fileHandleForReading.close()
        let sampler = NativeProcessSampler()
        let query = ProcessMonitor.PSQuery.pids([process.processIdentifier])
        let native = try #require(sampler.rows(query: query).first)
        let ps = try #require(ProcessMonitor.psRows(query: query).first)
        #expect(native.pid == ps.pid)
        #expect(native.ppid == ps.ppid)
        #expect(native.args == ps.args)
        #expect(native.rss > 0)
        #expect(abs(native.elapsed - ps.elapsed) < 2)
        try input.fileHandleForWriting.write(contentsOf: Data("go\n".utf8))
        try input.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(3)
        var after: ProcessMonitor.PSRow?
        repeat {
            after = sampler.rows(query: query).first
            if after?.args == "/bin/sleep 20" { break }
            Thread.sleep(forTimeInterval: 0.01)
        } while Date() < deadline
        #expect(after?.args == "/bin/sleep 20", "an exec with the same pid must update the command")
        #expect(sampler.rows(query: .pids([])).isEmpty)
        #expect(sampler.rows(query: .all).contains { $0.pid == getpid() })
        // The system's privileged `ps` can read other users' processes which libproc denies to this app.
        // Native discovery must retain them via its selective fallback, including launchd (pid 1).
        let systemQuery = ProcessMonitor.PSQuery.pids([1])
        let systemRow = try #require(sampler.rows(query: systemQuery).first)
        let systemPS = try #require(ProcessMonitor.psRows(query: systemQuery).first)
        #expect(systemRow.pid == systemPS.pid && systemRow.ppid == systemPS.ppid)
        #expect(systemRow.args == systemPS.args)
    }
}

@Suite(.sandboxedWrites)
struct IdleQuotaCacheTests {
    private let now = Date(timeIntervalSince1970: 1_000)

    private func window(reset: Date? = nil) -> QuotaWindow {
        QuotaWindow(agent: .codex, label: "5-hour", usedPercent: 20, resetsAt: reset,
                    windowSeconds: 18_000, fetchedAt: now, plan: nil, source: "fixture", note: nil)
    }

    @Test func unchangedPollsDoNoParsingButResetsAndBackwardsClocksDo() {
        let cache = QuotaReader.CodexCache()
        var reads = 0
        func read(at date: Date) -> [QuotaWindow] {
            cache.read(candidates: [], now: date) {
                reads += 1
                return ([window(reset: now.addingTimeInterval(30))], [])
            }.windows
        }
        #expect(read(at: now).count == 1)
        for _ in 0..<1_000 { #expect(read(at: now.addingTimeInterval(1)).count == 1) }
        #expect(reads == 1)
        _ = read(at: now.addingTimeInterval(30))
        #expect(reads == 2, "a passed reset cannot be hidden by an unchanged file")
        _ = read(at: now.addingTimeInterval(-1))
        #expect(reads == 3)
    }

    @Test func changedBytesCandidateAndFailedStatsInvalidateTheReading() throws {
        let root = TestSandbox.tempDirectory("quota-cache")
        let url = root.appending(path: "rollout.jsonl")
        try Data("a".utf8).write(to: url)
        let stamp = try #require(FS.modificationDate(url))
        var candidates = [QuotaReader.CodexCandidate(id: "thread", path: url.path, endedAt: now)]
        let cache = QuotaReader.CodexCache()
        var reads = 0
        func read() {
            _ = cache.read(candidates: candidates, now: now) { reads += 1; return ([], []) }
        }
        read(); read()
        #expect(reads == 1)
        try Data("longer".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
        read()
        #expect(reads == 2, "size must invalidate even when mtime is preserved")
        candidates[0].endedAt = now.addingTimeInterval(1)
        read()
        #expect(reads == 3, "a change to the indexed candidate invalidates the cache")
        try FileManager.default.removeItem(at: url)
        read(); read()
        #expect(reads == 5, "failed metadata reads must not pin an old result")
    }

    @Test func aWriteDuringParsingIsNotCached() throws {
        let url = TestSandbox.tempDirectory("quota-race").appending(path: "rollout.jsonl")
        try Data("a".utf8).write(to: url)
        let candidate = QuotaReader.CodexCandidate(id: "thread", path: url.path, endedAt: now)
        let cache = QuotaReader.CodexCache()
        var reads = 0
        _ = cache.read(candidates: [candidate], now: now) {
            reads += 1
            try? Data("changed during read".utf8).write(to: url)
            return ([], [])
        }
        _ = cache.read(candidates: [candidate], now: now) { reads += 1; return ([], []) }
        #expect(reads == 2)
    }

    @Test func cachedQuotaHasTheSameWindowsAndExpiryAsTheUncachedReader() throws {
        let url = TestSandbox.tempDirectory("quota-values").appending(path: "rollout.jsonl")
        let data = #"{"type":"event_msg","payload":{"rate_limits":{"plan_type":"pro","primary":{"used_percent":20,"window_minutes":300,"resets_at":1100},"secondary":{"used_percent":30,"window_minutes":10080,"resets_at":1200}}}}"# + "\n"
        try data.write(to: url, atomically: true, encoding: .utf8)
        let cache = QuotaReader.CodexCache()
        for offset in [0.0, 1, 100, 200, -1] {
            let at = now.addingTimeInterval(offset)
            let plain = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [url], now: at)
            let cached = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [url], now: at, cache: cache)
            #expect(cached.windows == plain.windows)
            #expect(cached.expired == plain.expired)
        }
    }

    @Test func anUnreadableRolloutIsRetriedEvenWhenItsMetadataHasNotChanged() throws {
        let url = TestSandbox.tempDirectory("quota-retry").appending(path: "rollout.jsonl")
        let data = #"{"type":"event_msg","payload":{"rate_limits":{"primary":{"used_percent":20,"window_minutes":300,"resets_at":1100}}}}"# + "\n"
        try data.write(to: url, atomically: true, encoding: .utf8)
        let cache = QuotaReader.CodexCache()
        defer { GuardedIO.state.endScan() }
        for i in 0..<GuardedIO.timeoutBudget {
            GuardedIO.state.record(.init(path: "blocked-\(i)", seconds: 2, outcome: .timedOut(after: 2)))
        }
        let blocked = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [url], now: now, cache: cache)
        #expect(blocked.windows.isEmpty)
        GuardedIO.state.endScan()
        let recovered = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [url], now: now, cache: cache)
        #expect(recovered.windows.count == 1, "a failed open must not cache an empty quota indefinitely")
    }
}

@Suite(.sandboxedWrites)
struct BackgroundLifetimeTests {
    @Test func idleReadFailuresDoNotExhaustAClosedScansBudget() {
        let recorder = GuardedIO.Recorder()
        recorder.beginScan()
        for i in 0..<GuardedIO.timeoutBudget {
            recorder.record(.init(path: "/tmp/fault-\(i)", seconds: 2, outcome: .timedOut(after: 2)))
        }
        #expect(recorder.reasonToSkip(path: "/tmp/recovered") != nil)
        recorder.endScan()
        for i in 0..<GuardedIO.timeoutBudget {
            recorder.record(.init(path: "/tmp/idle-fault-\(i)", seconds: 2, outcome: .timedOut(after: 2)))
        }
        #expect(recorder.reasonToSkip(path: "/tmp/recovered") == nil)
        for _ in 0..<GuardedIO.maxOutstanding { recorder.beginOutstanding() }
        #expect(recorder.reasonToSkip(path: "/tmp/recovered") != nil, "blocked worker threads remain capped")
        for _ in 0..<GuardedIO.maxOutstanding { recorder.endOutstanding() }
        #expect(recorder.reasonToSkip(path: "/tmp/recovered") == nil)
        recorder.beginScan()
        #expect(recorder.report().timeouts == 0)
    }

    @Test @MainActor func sleepingTasksDoNotKeepTheModelAndItsIndexAlive() async throws {
        let domain = "herdway-background-lifetime-\(UUID().uuidString)"
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        var model: AppModel? = AppModel(preferences: Preferences(defaults: defaults))
        weak let observed = model
        model?.preferences.runtimeSampleInterval = 3_600
        model?.startRuntimeSampling()
        model?.startQuotaPolling(every: 3_600)
        // Let both tasks reach their first sleep before releasing the only owner.
        try await Task.sleep(for: .milliseconds(20))
        model = nil
        for _ in 0..<10 where observed != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(observed == nil, "the sampler must not hold the entire session index while sleeping")
    }

    @Test func noiseUnderASkillsNamedParentDoesNotTriggerDetection() throws {
        let root = TestSandbox.tempDirectory("watch-noise").appending(path: "skills/.claude")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher(paths: [root.path]) {}
        #expect(!watcher.isRelevant([root.appending(path: "debug/live.log").path]))
        #expect(!watcher.isRelevant([root.appending(path: "projects/p/session.jsonl").path]))
        #expect(!watcher.isRelevant([root.appending(path: "plugins/cache/vendor/package/settings.json").path]))
        #expect(!watcher.isRelevant([root.appending(path: "skills/demo/node_modules/dependency/config.toml").path]))
        #expect(watcher.isRelevant([root.appending(path: "settings.json").path]))
        #expect(watcher.isRelevant([root.appending(path: "skills/demo/SKILL.md").path]))
    }
}

@Suite struct BoundedJSONLIterationTests {
    @Test func slicesEmptyLinesAndEarlyStopsMatchThePublicLineReader() throws {
        for text in ["", "\n", "a", "a\nb\n", "\na\n\nb\n\n", "\r\na\r\nb"] {
            let padded = Data(("prefix" + text + "suffix").utf8)
            let data = padded[6..<(padded.endIndex - 6)]
            let expected = JSONL.lines(in: data)
            for reversed in [false, true] {
                var got: [Data] = []
                JSONL.forEachLine(in: data, reversed: reversed) { got.append($0); return true }
                #expect(got == (reversed ? Array(expected.reversed()) : expected))
                var first: [Data] = []
                JSONL.forEachLine(in: data, reversed: reversed) { first.append($0); return false }
                #expect(first == Array(got.prefix(1)))
            }
        }
    }
}

@Suite struct IdleLiveSeriesTests {
    @Test func aFinalCounterReplacesAPlaceholderWithTheSameRequestID() {
        let held = [ProcessMonitor.ContextSample(key: "old", tokens: 100),
                    ProcessMonitor.ContextSample(key: "streaming", tokens: 1_000)]
        let final = [ProcessMonitor.ContextSample(key: "streaming", tokens: 2_000)]
        let updated = ProcessMonitor.appending(final, to: held, limit: 240, id: { $0.key })
        #expect(updated == [held[0], final[0]], "a repeated request ID can carry a corrected token count")
        #expect(ProcessMonitor.appending(final, to: updated, limit: 240, id: { $0.key }) == updated)
    }
}

@Suite(.sandboxedWrites)
struct LiveReadRecoveryTests {
    private final class SamplingState: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_000)
        private var sampledQueries: [ProcessMonitor.PSQuery] = []

        var now: Date { lock.lock(); defer { lock.unlock() }; return date }
        var queries: [ProcessMonitor.PSQuery] { lock.lock(); defer { lock.unlock() }; return sampledQueries }
        func move(to date: Date) { lock.lock(); self.date = date; lock.unlock() }
        func sample(_ query: ProcessMonitor.PSQuery) -> [ProcessMonitor.PSRow] {
            lock.lock(); sampledQueries.append(query); lock.unlock()
            return []
        }
    }

    private func setReadable(_ url: URL, _ readable: Bool) throws {
        try FileManager.default.setAttributes([.posixPermissions: readable ? 0o600 : 0o000], ofItemAtPath: url.path)
    }

    private func codexFixture() throws -> (home: URL, rollout: URL, names: URL, index: SessionIndex) {
        let home = TestSandbox.tempDirectory("live-codex-recovery")
        let locks = home.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let id = String(repeating: "a", count: 32)
        try Data().write(to: locks.appending(path: "\(id).lock"))
        let rollout = home.appending(path: "rollout.jsonl")
        try Data(#"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":20000}}}}"#.utf8).write(to: rollout)
        let names = home.appending(path: "session_index.jsonl")
        try Data("{\"id\":\"\(id)\",\"thread_name\":\"Recovered thread\"}\n".utf8).write(to: names)
        var index = SessionIndex()
        index.sessions = [SessionRecord(agent: .codex, sessionId: id, projectPath: "/p", title: "Indexed title",
                                       firstPrompt: "", startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(),
                                       costEstimate: nil, turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:],
                                       skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                                       lastContextTokens: nil, contextWindow: nil, transcriptPath: rollout.path,
                                       transcriptBytes: FS.fileSize(rollout), cliVersion: nil, gitBranch: nil,
                                       isSubagent: false, source: nil, resumeCommand: nil)]
        return (home, rollout, names, index)
    }

    private func claudeFixture() throws -> (monitor: ProcessMonitor, transcript: URL) {
        let root = TestSandbox.tempDirectory("live-claude-recovery")
        let claude = root.appending(path: "claude")
        let sessions = claude.appending(path: "sessions")
        let project = claude.appending(path: "projects/\(ClaudeConfig.projectDirectoryName(for: root.path))")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let session: [String: Any] = ["pid": 424242, "sessionId": "live", "cwd": root.path]
        try JSONSerialization.data(withJSONObject: session).write(to: sessions.appending(path: "live.json"))
        let transcript = project.appending(path: "live.jsonl")
        try Data(#"{"type":"assistant","requestId":"r1","message":{"model":"claude-opus-5","usage":{"input_tokens":500,"cache_read_input_tokens":12000,"output_tokens":100}}}"#.utf8).write(to: transcript)
        let row = ProcessMonitor.PSRow(pid: 424242, ppid: 1, cpu: 0, rss: 1024, elapsed: 3600, args: "claude")
        let monitor = ProcessMonitor(rows: { _ in [row] }, claudeHome: claude, codexHome: root.appending(path: "codex"))
        return (monitor, transcript)
    }

    @Test func unreadableClaudeTranscriptIsRetriedWithoutAnMTimeChange() async throws {
        let (monitor, transcript) = try claudeFixture()
        let stamp = try #require(FS.modificationDate(transcript))
        try setReadable(transcript, false)
        defer { try? setReadable(transcript, true) }
        #expect(JSONL.tail(of: transcript, bytes: 64 * 1024) == nil)
        let blocked = await monitor.sample(inventory: Inventory(), sessions: SessionIndex())
        #expect(blocked.liveSessions.first?.contextTokens == nil)
        try setReadable(transcript, true)
        #expect(FS.modificationDate(transcript) == stamp)
        let recovered = await monitor.sample(inventory: Inventory(), sessions: SessionIndex())
        #expect(recovered.liveSessions.first?.contextTokens == 12_500)
        #expect(recovered.liveSessions.first?.contextSeries == [12_500])
        #expect(recovered.liveSessions.first?.contextSeriesFromTail == false)
    }

    @Test func unreadableCodexRolloutIsRetriedWithoutAnMTimeChange() async throws {
        let fixture = try codexFixture()
        let stamp = try #require(FS.modificationDate(fixture.rollout))
        try setReadable(fixture.rollout, false)
        defer { try? setReadable(fixture.rollout, true) }
        #expect(JSONL.tail(of: fixture.rollout, bytes: 256 * 1024) == nil)
        let monitor = ProcessMonitor(rows: { _ in [] }, claudeHome: fixture.home.appending(path: "claude"), codexHome: fixture.home)
        let blocked = await monitor.sample(inventory: Inventory(), sessions: fixture.index)
        #expect(blocked.liveSessions.first?.contextTokens == nil)
        try setReadable(fixture.rollout, true)
        #expect(FS.modificationDate(fixture.rollout) == stamp)
        let recovered = await monitor.sample(inventory: Inventory(), sessions: fixture.index)
        #expect(recovered.liveSessions.first?.contextTokens == 20_000)
        #expect(recovered.liveSessions.first?.contextSeries == [20_000])
        #expect(recovered.liveSessions.first?.contextSeriesFromTail == false)
    }

    @Test func unreadableCodexNamesAreRetriedWithoutAnMTimeChange() async throws {
        let fixture = try codexFixture()
        let stamp = try #require(FS.modificationDate(fixture.names))
        try setReadable(fixture.names, false)
        defer { try? setReadable(fixture.names, true) }
        #expect(JSONL.tail(of: fixture.names, bytes: 200_000) == nil)
        let monitor = ProcessMonitor(rows: { _ in [] }, claudeHome: fixture.home.appending(path: "claude"), codexHome: fixture.home)
        let blocked = await monitor.sample(inventory: Inventory(), sessions: fixture.index)
        #expect(blocked.liveSessions.first?.name == "Indexed title")
        try setReadable(fixture.names, true)
        #expect(FS.modificationDate(fixture.names) == stamp)
        let recovered = await monitor.sample(inventory: Inventory(), sessions: fixture.index)
        #expect(recovered.liveSessions.first?.name == "Recovered thread")
    }

    @Test func aBackwardsClockForcesProcessDiscovery() async {
        let root = TestSandbox.tempDirectory("backwards-discovery-clock")
        let state = SamplingState()
        let monitor = ProcessMonitor(rows: { state.sample($0) }, now: { state.now },
                                     claudeHome: root.appending(path: "claude"), codexHome: root.appending(path: "codex"))
        for seconds in [1_000.0, 500, 505, 510] {
            state.move(to: Date(timeIntervalSince1970: seconds))
            _ = await monitor.sample(inventory: Inventory(), sessions: SessionIndex())
        }
        #expect(state.queries == [.all, .all, .pids([]), .all])
    }

    @Test(arguments: [AgentKind.claude, .codex])
    func aCappedSeriesDoesNotClaimToStartAtTheBeginning(agent: AgentKind) async throws {
        let monitor: ProcessMonitor
        let transcript: URL
        let index: SessionIndex
        if agent == .claude {
            (monitor, transcript) = try claudeFixture()
            index = SessionIndex()
        } else {
            let fixture = try codexFixture()
            monitor = ProcessMonitor(rows: { _ in [] }, claudeHome: fixture.home.appending(path: "claude"), codexHome: fixture.home)
            transcript = fixture.rollout
            index = fixture.index
        }
        func records(_ count: Int) -> Data {
            let lines = (1...count).map { n in
                agent == .claude
                    ? "{\"type\":\"assistant\",\"requestId\":\"r\(n)\",\"message\":{\"usage\":{\"input_tokens\":\(n),\"output_tokens\":1}}}"
                    : "{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":\(n)}}}}"
            }
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        }
        let limit = ProcessMonitor.liveSeriesLimit
        try records(limit).write(to: transcript)
        let full = await monitor.sample(inventory: Inventory(), sessions: index)
        #expect(full.liveSessions.first?.contextSeries == Array(1...limit))
        #expect(full.liveSessions.first?.contextSeriesFromTail == false)
        try records(limit + 1).write(to: transcript)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(1)], ofItemAtPath: transcript.path)
        let capped = await monitor.sample(inventory: Inventory(), sessions: index)
        #expect(capped.liveSessions.first?.contextSeries == Array(2...(limit + 1)))
        #expect(capped.liveSessions.first?.contextSeriesFromTail == true)
    }
}
