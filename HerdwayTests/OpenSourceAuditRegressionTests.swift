import CoreServices
import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct OpenSourceAuditRegressionTests {

    private func writeClaudeTranscript(at file: URL, cwd: String, sessionID: String, turns: Int, at date: Date) throws {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var lines: [String] = []
        for turn in 1...turns {
            let promptTime = iso.string(from: date.addingTimeInterval(Double((turn - 1) * 2)))
            let replyTime = iso.string(from: date.addingTimeInterval(Double((turn - 1) * 2 + 1)))
            let user: [String: Any] = [
                "type": "user", "sessionId": sessionID, "cwd": cwd, "timestamp": promptTime,
                "message": ["role": "user", "content": "Controlled turn \(turn)"]
            ]
            let assistant: [String: Any] = [
                "type": "assistant", "sessionId": sessionID, "cwd": cwd, "timestamp": replyTime,
                "message": [
                    "role": "assistant", "model": "claude-sonnet-4-6", "stop_reason": "end_turn",
                    "usage": ["input_tokens": 100, "output_tokens": 40],
                    "content": [["type": "text", "text": "Finished turn \(turn) cleanly."]]
                ]
            ]
            lines.append(String(decoding: try JSONSerialization.data(withJSONObject: user), as: UTF8.self))
            lines.append(String(decoding: try JSONSerialization.data(withJSONObject: assistant), as: UTF8.self))
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: file, options: .atomic)
    }

    private func inode(of url: URL) throws -> UInt64 {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
    }

    // MARK: - Fix 1: Session cache write throttling & no-op pass skipping

    @Test func refreshWorkNotesThrottlesDiskRewritesAndFlushesOnExit() async throws {
        let root = TestSandbox.tempDirectory("session-cache-throttle")
        let cacheDir = root.appending(path: "cache")
        let claudeRoot = root.appending(path: "claude-projects")
        let projectDir = root.appending(path: "work/demo")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let sessionID = UUID().uuidString
        let transcript = claudeRoot.appending(path: "proj/\(sessionID).jsonl")
        let t0 = Date().addingTimeInterval(-1200)
        try writeClaudeTranscript(at: transcript, cwd: projectDir.path, sessionID: sessionID, turns: 1, at: t0)

        let indexer = SessionIndexer(
            cacheDirectory: cacheDir,
            claudeProjectsRoot: claudeRoot,
            codexHome: root.appending(path: "none-codex"),
            antigravityRoots: [],
            openCodeDatabase: root.appending(path: "none-opencode.db"),
            copilotDatabase: root.appending(path: "none-copilot.db"),
            cursorUserDirectory: root.appending(path: "none-cursor"),
            audit: .off,
            workNoteCacheWriteInterval: 600
        )
        let source = SessionIndexer.WorkNoteSource(agent: .claude, sessionID: sessionID, path: transcript.path)
        let cacheFile = cacheDir.appending(path: SessionIndexer.cacheFileName)

        // First refresh creates the cache immediately when absent on disk.
        let first = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex(), now: t0))
        #expect(first.index.record(id: source.id)?.userMessages == 1)
        let firstInode = try inode(of: cacheFile)
        let firstBytes = try Data(contentsOf: cacheFile)

        // Second refresh within the 10-minute interval updates memory immediately without rewriting disk.
        let t1 = t0.addingTimeInterval(60)
        try writeClaudeTranscript(at: transcript, cwd: projectDir.path, sessionID: sessionID, turns: 2, at: t1)
        let second = try #require(await indexer.refreshWorkNotes([source], previous: first.index, now: t1))
        #expect(second.index.record(id: source.id)?.userMessages == 2)
        #expect(try inode(of: cacheFile) == firstInode)
        #expect(try Data(contentsOf: cacheFile) == firstBytes)

        // Orderly exit flushes the deferred update synchronously.
        indexer.flushPendingCacheSynchronously()
        let flushed = try #require(SessionIndexer.adoptableCache(try Data(contentsOf: cacheFile)))
        #expect(flushed.record(id: source.id)?.userMessages == 2)

        // A third refresh after the 10-minute interval writes automatically to disk.
        let t2 = t0.addingTimeInterval(605)
        try writeClaudeTranscript(at: transcript, cwd: projectDir.path, sessionID: sessionID, turns: 3, at: t2)
        let third = try #require(await indexer.refreshWorkNotes([source], previous: second.index, now: t2))
        #expect(third.index.record(id: source.id)?.userMessages == 3)
        let persisted = try #require(SessionIndexer.adoptableCache(try Data(contentsOf: cacheFile)))
        #expect(persisted.record(id: source.id)?.userMessages == 3)
    }

    @Test func noOpPassDoesNotRewriteUnchangedSessionCache() async throws {
        let root = TestSandbox.tempDirectory("session-pass-noop")
        let cacheDir = root.appending(path: "cache")
        let claudeRoot = root.appending(path: "claude-projects")
        let projectDir = root.appending(path: "work/demo")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let sessionID = UUID().uuidString
        let transcript = claudeRoot.appending(path: "proj/\(sessionID).jsonl")
        try writeClaudeTranscript(at: transcript, cwd: projectDir.path, sessionID: sessionID, turns: 1, at: Date().addingTimeInterval(-60))

        let indexer = SessionIndexer(
            cacheDirectory: cacheDir,
            claudeProjectsRoot: claudeRoot,
            codexHome: root.appending(path: "none-codex"),
            antigravityRoots: [],
            openCodeDatabase: root.appending(path: "none-opencode.db"),
            copilotDatabase: root.appending(path: "none-copilot.db"),
            cursorUserDirectory: root.appending(path: "none-cursor"),
            audit: .off
        )
        let cacheFile = cacheDir.appending(path: SessionIndexer.cacheFileName)

        let pass1 = await indexer.pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        #expect(pass1.reindexed == 1)
        let inodeAfterPass1 = try inode(of: cacheFile)

        let pass2 = await indexer.pass(previous: pass1.index, historyDays: 30, progress: { _ in })
        #expect(pass2.reindexed == 0)
        #expect(pass2.reused == 1)
        #expect(try inode(of: cacheFile) == inodeAfterPass1, "Unchanged no-op pass must not rewrite sessions-v19.json")
    }

    // MARK: - Fix 2: ProjectMemoryClient forecast caching & lightweight delivery diagnostics

    @Test func contextCostsCachesUnchangedStoreAndInvalidatesOnMutation() async throws {
        let (_, repo, client) = try MemoryWorkflowTests().fixture()
        _ = try await client.setEnabled(path: repo.path, enabled: true)

        let before = try await client.contextCosts(paths: [repo.path])
        let firstCost = try #require(before[repo.path])
        let cachedCount = await client.projectForecastCache.count
        #expect(cachedCount == 1)

        // Second call hits the stamp-validated cache and returns the same forecast.
        let repeated = try await client.contextCosts(paths: [repo.path])
        #expect(repeated[repo.path]?.tokens == firstCost.tokens)
        #expect(repeated[repo.path]?.bytes == firstCost.bytes)

        // Saving a memory invalidates the cache so the updated startup brief size is measured immediately.
        try await client.save(
            path: repo.path,
            item: nil,
            summary: "Cache invalidation architecture decision",
            content: String(repeating: "Always keep forecast caches invalidated on memory mutations. ", count: 8)
        )
        let afterCacheCount = await client.projectForecastCache.count
        #expect(afterCacheCount == 0)
        let after = try await client.contextCosts(paths: [repo.path])
        let updatedCost = try #require(after[repo.path])
        #expect(updatedCost.bytes > firstCost.bytes)
    }

    @Test func deliveryDiagnosticsReportsMissingDeliveryWithoutCallingFullSnapshot() async throws {
        let (_, repo, client) = try MemoryWorkflowTests().fixture()
        let snap = try await client.setEnabled(path: repo.path, enabled: true)
        #expect(snap.usable)
        let enabledAt = snap.project?.enabledAt ?? Date().timeIntervalSince1970
        let startBase = Date(timeIntervalSince1970: enabledAt + 10)
        let sessions = (0..<3).map { i -> SessionRecord in
            var record = SessionRecord(
                agent: .claude, sessionId: "missing-\(i)", projectPath: repo.path, title: "Fixture \(i)", firstPrompt: "Hi",
                startedAt: startBase.addingTimeInterval(Double(i) * 60),
                endedAt: startBase.addingTimeInterval(Double(i) * 60 + 30),
                models: [], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1,
                toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                transcriptPath: repo.appending(path: "s\(i).jsonl").path, transcriptBytes: 128,
                cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil
            )
            record.hostSurface = .claudeTerminal
            record.memoryDelivery = MemoryDelivery(toolsListed: false, startupText: false, pickupLine: false)
            return record
        }
        let diagnostics = try await client.deliveryDiagnostics(records: sessions)
        #expect(diagnostics.count == 1)
        #expect(diagnostics.first?.path == repo.path)
        #expect(diagnostics.first?.status.count == 3)
    }

    // MARK: - Fix 3: DirectoryWatcher non-recursive $HOME isolation, event flags, bookkeeping

    @Test func directoryWatcherNeverSubscribesHomeRecursivelyAndStillDetectsStandaloneFileEdits() async throws {
        let folder = TestSandbox.tempDirectory("watcher-nonrecursive-home")
        let resolvedPtr = try #require(realpath(folder.path, nil))
        let home = URL(fileURLWithPath: String(cString: resolvedPtr))
        free(resolvedPtr)

        let claudeDir = home.appending(path: ".claude")
        let missingCopilot = home.appending(path: ".copilot")
        let stateFile = home.appending(path: ".claude.json")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        try Data("{\"v\":1}\n".utf8).write(to: stateFile, options: .atomic)

        let (changes, sink) = AsyncStream<DirectoryWatcher.Change>.makeStream()
        let watcher = DirectoryWatcher(
            paths: [claudeDir.path, stateFile.path, missingCopilot.path],
            claudeStateFile: stateFile,
            claudeHome: claudeDir,
            onBurst: { sink.yield($0) }
        )

        #expect(watcher.watchedStreamRoots.contains(claudeDir.resolvingSymlinksInPath().path))
        #expect(!watcher.watchedStreamRoots.contains(home.path)
                && !watcher.watchedStreamRoots.contains(home.resolvingSymlinksInPath().path),
                "Home directory must never enter recursive FSEventStream roots")

        // Atomic replacement of standalone `.claude.json` still fires via kqueue.
        try await Task.sleep(for: .milliseconds(150))
        try Data("{\"v\":2,\"updated\":true}\n".utf8).write(to: stateFile, options: .atomic)
        for _ in 0..<80 {
            if watcher.hasPendingChange { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(watcher.hasPendingChange, "Standalone file change must be detected via non-recursive kqueue")
        sink.finish()
        _ = changes
        withExtendedLifetime(watcher) {}
    }

    @Test func directoryWatcherFiltersAdministrativeAndRootMetadataFlagsAndThrottlesDrops() throws {
        let root = TestSandbox.tempDirectory("watcher-flags")
        let claudeDir = root.appending(path: ".claude")
        let stateFile = root.appending(path: ".claude.json")
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher(paths: [claudeDir.path], claudeStateFile: stateFile, claudeHome: claudeDir, onBurst: { _ in })

        // Administrative flags are ignored completely.
        for flag in [kFSEventStreamEventFlagHistoryDone, kFSEventStreamEventFlagEventIdsWrapped,
                     kFSEventStreamEventFlagMount, kFSEventStreamEventFlagUnmount] {
            #expect(watcher.classifyFSEvents([(claudeDir.path, FSEventStreamEventFlags(flag))]) == nil)
        }

        // Bare metadata-only dir event on a watched root is ignored.
        let metadataBump = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified)
        #expect(watcher.classifyFSEvents([(claudeDir.path, metadataBump)]) == nil)

        // Structural root removal/rename still triggers immediately.
        let rootRemoved = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRemoved)
        let structural = try #require(watcher.classifyFSEvents([(claudeDir.path, rootRemoved)]))
        #expect(!structural.onlyBookkeepingFiles)

        // Drop / MustScanSubDirs root notice is downgraded to bookkeeping cadence.
        let dropped = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped)
        let throttled = try #require(watcher.classifyFSEvents([(claudeDir.path, dropped)]))
        #expect(throttled.onlyBookkeepingFiles)

        // Combined with a concrete non-bookkeeping settings edit, the burst remains immediate.
        let settings = claudeDir.appending(path: "settings.json").path
        let fileModified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        let mixed = try #require(watcher.classifyFSEvents([(claudeDir.path, dropped), (settings, fileModified)]))
        #expect(!mixed.onlyBookkeepingFiles)
    }

    @Test func directoryWatcherClassifiesNewClaudeAndCodexBookkeepingPaths() {
        let claudeHome = URL(fileURLWithPath: "/configured/claude")
        let codexHome = URL(fileURLWithPath: "/configured/codex")
        for relative in [
            "plugins/plugin-directory-cache-v2.json",
            "plugins/plugin-directory-cache-v2.json.lock",
            "plugins/plugin-directory-cache-v2.json.tmp.9a0bc12e",
            "skills/synced/acct/.staging",
            "skills/synced/acct/.staging/new-skill/SKILL.md",
            "plugins/synced/acct/.staging/pkg/plugin.json",
            "skills/synced/acct/.replaced-1790000000/SKILL.md",
            "plugins/synced/acct/.replaced-abc/plugin.json"
        ] {
            #expect(DirectoryWatcher.Change.isClaudeBookkeeping(claudeHome.appending(path: relative).path, home: claudeHome),
                    "Expected bookkeeping: \(relative)")
        }
        for relative in [
            "plugins/known_marketplaces.json",
            "plugins/plugin-directory-cache-v2.json.tmp.nothex",
            "skills/synced/acct/my-skill/SKILL.md",
            "plugins/synced/acct/my-plugin/plugin.json"
        ] {
            #expect(!DirectoryWatcher.Change.isClaudeBookkeeping(claudeHome.appending(path: relative).path, home: claudeHome),
                    "Unexpected bookkeeping: \(relative)")
        }
        #expect(DirectoryWatcher.Change.isCodexManagedUpdate(codexHome.appending(path: "plugins/.plugin-appserver/state.json").path, home: codexHome))
        #expect(!DirectoryWatcher.Change.isCodexManagedUpdate(codexHome.appending(path: "plugins/custom/plugin.json").path, home: codexHome))
    }

    // MARK: - Fix 4: BenchStore stale-entry pruning

    @Test func benchStorePrunesOnlyObsoleteEntriesPastRetention() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func result(_ id: String, daysAgo: Double) -> MCPBenchResult {
            MCPBenchResult(
                serverId: id, date: now.addingTimeInterval(-daysAgo * 86_400), ok: true, error: nil,
                initializeMs: 10, toolsListMs: 5, totalMs: 20, toolCount: 1, resourceCount: 0, promptCount: 0,
                schemaBytes: 10, schemaTokensEstimate: 3, serverName: id, serverVersion: nil,
                protocolVersion: nil, tools: [], stderrTail: "", resolvedCommand: nil
            )
        }
        let stored: [String: MCPBenchResult] = [
            "active-old": result("active-old", daysAgo: 45),
            "removed-recent": result("removed-recent", daysAgo: 5),
            "removed-stale": result("removed-stale", daysAgo: 20)
        ]
        let pruned = BenchStore.pruned(stored, keeping: ["active-old"], now: now)
        #expect(Set(pruned.keys) == ["active-old", "removed-recent"])
    }

    // MARK: - Fix 5: JSONSplice multi-level indentation

    @Test func jsonSplicePreservesMultiLevelFourSpaceAndTabIndentation() throws {
        let nestedValue: [String: Any] = [
            "outer": [
                "inner": 1,
                "items": ["a", "b"]
            ]
        ]

        let fourSpace = "{\n    \"existing\": true\n}\n"
        let fourOut = try #require(JSONSplice.apply([.set(path: ["added"], value: nestedValue)], to: fourSpace))
        #expect(fourOut.contains("\n        \"outer\": {"))
        #expect(fourOut.contains("\n            \"inner\": 1"))
        #expect(fourOut.contains("\n                \"a\""))
        #expect(!fourOut.contains("\n      \""), "Must not produce misaligned 6-space indents")
        let fourParsed = try #require(try JSONSerialization.jsonObject(with: Data(fourOut.utf8)) as? [String: Any])
        #expect((fourParsed["added"] as? [String: Any])?["outer"] != nil)

        let tabDoc = "{\n\t\"existing\": true\n}\n"
        let tabOut = try #require(JSONSplice.apply([.set(path: ["added"], value: nestedValue)], to: tabDoc))
        #expect(tabOut.contains("\n\t\t\"outer\": {"))
        #expect(tabOut.contains("\n\t\t\t\"inner\": 1"))
        #expect(tabOut.contains("\n\t\t\t\t\"a\""))
        #expect(!tabOut.contains("\t  "), "Must not mix tabs with leftover 2-space indents")
        let tabParsed = try #require(try JSONSerialization.jsonObject(with: Data(tabOut.utf8)) as? [String: Any])
        #expect((tabParsed["added"] as? [String: Any])?["outer"] != nil)
    }

    // MARK: - Verifier follow-ups (#41): LoginEnvironment, DirectoryWatcher init race, LocalStatus SIGPIPE, cache retries

    @Test func loginEnvironmentBalancesDispatchGroupOnLaunchFailureAndOpenPipeTimeout() throws {
        // Launch failure (missing shell binary) must leave the DispatchGroup balanced and return nil.
        #expect(LoginEnvironment.readLoginShellEnvironment(shell: "/nonexistent/herdway-missing-shell", timeout: 1, drainTimeout: 0.1) == nil)

        // A shell that exits while a background child still holds stdout open must time out cleanly,
        // balance its DispatchGroup without trapping, and still parse the complete env block.
        let root = TestSandbox.tempDirectory("login-env-open-pipe")
        let fakeShell = root.appending(path: "fake-shell.sh")
        let script = """
        #!/bin/sh
        printf '__HERDWAY_ENV_BEGIN__HERDWAY_PROBE_KEY=probe_ok\\0__HERDWAY_ENV_END__\\0'
        (sleep 1.2) &
        exit 0
        """
        try Data(script.utf8).write(to: fakeShell, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeShell.path)
        let parsed = LoginEnvironment.readLoginShellEnvironment(shell: fakeShell.path, timeout: 1, drainTimeout: 0.2)
        #expect(parsed?["HERDWAY_PROBE_KEY"] == "probe_ok")
    }

    @Test func directoryWatcherInitSynchronizesKqueueSetupUnderConcurrentWrites() async throws {
        let root = TestSandbox.tempDirectory("watcher-init-race")
        let stateFile = root.appending(path: ".claude.json")
        let missingDir = root.appending(path: ".copilot")
        try Data("{\"n\":0}\n".utf8).write(to: stateFile, options: .atomic)

        let writer = Task.detached {
            for i in 1...40 {
                if Task.isCancelled { break }
                try? Data("{\"n\":\(i)}\n".utf8).write(to: stateFile, options: .atomic)
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        defer { writer.cancel() }
        for _ in 0..<8 {
            let watcher = DirectoryWatcher(paths: [stateFile.path, missingDir.path], claudeStateFile: stateFile, onBurst: { _ in })
            #expect(watcher.isRelevant([stateFile.path]))
            try await Task.sleep(for: .milliseconds(10))
        }
        writer.cancel()
        _ = await writer.value
    }

    @Test func localStatusWriteOutputDoesNotAbortOnBrokenPipe() throws {
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        defer { try? pipe.fileHandleForWriting.close() }
        LocalStatus.writeOutput(Data(repeating: 0x61, count: 4096), to: pipe.fileHandleForWriting)
    }

    @Test func passWriteFailureRetriesOnSubsequentNoOpPass() async throws {
        let root = TestSandbox.tempDirectory("session-pass-write-retry")
        let cacheDir = root.appending(path: "cache")
        let claudeRoot = root.appending(path: "claude-projects")
        let projectDir = root.appending(path: "work/demo")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let sessionID = UUID().uuidString
        let transcript = claudeRoot.appending(path: "proj/\(sessionID).jsonl")
        try writeClaudeTranscript(at: transcript, cwd: projectDir.path, sessionID: sessionID, turns: 1, at: Date().addingTimeInterval(-60))

        let indexer = SessionIndexer(
            cacheDirectory: cacheDir,
            claudeProjectsRoot: claudeRoot,
            codexHome: root.appending(path: "none-codex"),
            antigravityRoots: [],
            openCodeDatabase: root.appending(path: "none-opencode.db"),
            copilotDatabase: root.appending(path: "none-copilot.db"),
            cursorUserDirectory: root.appending(path: "none-cursor"),
            audit: .off
        )
        let cacheFile = cacheDir.appending(path: SessionIndexer.cacheFileName)

        // Make cacheDir read-only so pass #1 fails to write sessions-v19.json.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cacheDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path) }
        let pass1 = await indexer.pass(previous: SessionIndex(), historyDays: 30, progress: { _ in })
        #expect(pass1.reindexed == 1)
        #expect(!FileManager.default.fileExists(atPath: cacheFile.path))

        // Restore permissions; the next pass with no transcript changes must still retry the failed write.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path)
        let pass2 = await indexer.pass(previous: pass1.index, historyDays: 30, progress: { _ in })
        #expect(pass2.reindexed == 0)
        #expect(FileManager.default.fileExists(atPath: cacheFile.path))
        let persisted = try #require(SessionIndexer.adoptableCache(try Data(contentsOf: cacheFile)))
        #expect(persisted.sessions.count == 1)
    }

    @Test func applyReviewInvalidatesProjectForecastCache() async throws {
        let (_, repo, client) = try MemoryWorkflowTests().fixture()
        _ = try await client.setEnabled(path: repo.path, enabled: true)
        _ = try await client.contextCosts(paths: [repo.path])
        #expect(await client.projectForecastCache.count == 1)
        _ = try await client.applyReview(path: repo.path, choices: [:])
        #expect(await client.projectForecastCache.isEmpty)
    }
}
