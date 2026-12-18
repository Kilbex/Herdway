import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct DirectoryWatcherReviewTests {
    @Test func antigravityProjectRegistrationChangesAreRelevant() throws {
        let directory = TestSandbox.tempDirectory("watch-project-registry").appending(path: ".gemini/config")
        let registry = directory.appending(path: "projects")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let file = registry.appending(path: "project-id.json")
        try #"{"id":"project-id","projectResources":{"resources":[{"folderUri":"file:///work/example"}]}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(AntigravityConfig.projectFolders(in: registry)["project-id"] == ["/work/example"])
        let watcher = DirectoryWatcher(paths: [directory.path]) {}
        #expect(watcher.isRelevant([file.path]), "The file supplying the scanned project list must trigger a rescan")
        #expect(watcher.isRelevant([registry.path]), "Removing the project registry changes the project list too")
        #expect(!watcher.isRelevant([registry.appending(path: "session/workflows/run.json").path]))
    }

    @Test func continuousWritesStillDeliverAnEarlierSettingsEdit() async throws {
        let folder = TestSandbox.tempDirectory("busy-watcher")
        let resolved = try #require(realpath(folder.path, nil))
        let root = URL(fileURLWithPath: String(cString: resolved))
        free(resolved)
        let settings = root.appending(path: "settings.json"), state = root.appending(path: ".claude.json")
        let (changes, sink) = AsyncStream<DirectoryWatcher.Change>.makeStream()
        let watcher = DirectoryWatcher(paths: [root.path], claudeStateFile: state, onBurst: { sink.yield($0) })
        try await Task.sleep(for: .milliseconds(500))
        try Data("{}".utf8).write(to: settings)
        for _ in 0..<120 {
            if watcher.hasPendingChange { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(watcher.hasPendingChange)
        // Continue writing past the ten-second maximum, without allowing a quiet-period callback.
        let clock = ContinuousClock(), until = clock.now.advanced(by: .seconds(13))
        while clock.now < until {
            try Data("{}".utf8).write(to: state)
            try await Task.sleep(for: .milliseconds(400))
        }
        sink.finish()
        var iterator = changes.makeAsyncIterator()
        let burst = try #require(await iterator.next())
        #expect(burst.triggerNames.contains("settings.json"))
        #expect(burst.containsClaudeStateFile)
        #expect(!burst.onlyBookkeepingFiles)
        withExtendedLifetime(watcher) {}
    }

    @Test func codexProjectAssignmentChangesAreRelevant() throws {
        let directory = TestSandbox.tempDirectory("watch-project-assignment").appending(path: ".codex")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let watcher = DirectoryWatcher(paths: [directory.path]) {}
        #expect(watcher.isRelevant([directory.appending(path: ".codex-global-state.json").path]))
        #expect(watcher.isRelevant([directory.appending(path: ".codex-global-state.sqlite").path]))
        #expect(watcher.isRelevant([directory.appending(path: ".codex-global-state.sqlite-wal").path]))
        #expect(!watcher.isRelevant([directory.appending(path: ".codex-global-state.sqlite-shm").path]))
        #expect(!watcher.isRelevant([directory.appending(path: "sessions/2026/11/01/rollout.jsonl").path]))
        #expect(!watcher.isRelevant([directory.appending(path: "state_5.sqlite-wal").path]))
    }
}
