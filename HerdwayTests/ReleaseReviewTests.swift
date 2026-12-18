import Foundation
import Darwin
import MemoPierKit
import Testing
@testable import Herdway

/// Regressions from the pre-release review of 2026-11-10 (docs/RELEASE_REVIEW_2026-11-10.md). Each failed on `59d0fd9`.
@Suite(.sandboxedWrites, .serialized)
struct ReleaseReviewTests {
    func folder(_ name: String) throws -> URL {
        let url = TestSandbox.root.appending(path: "release-review-\(UUID().uuidString)/\(name)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }
    func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    // The temporary copy of a 0600 config sat beside it, world-readable, until the replace.
    @Test func aPrivateFileIsNeverWrittenWiderThanItWas() throws {
        let dir = try folder("private")
        let staged = dir.appending(path: ".herdway-staged")
        try AtomicWriter.writeNew(Data("token = \"secret\"\n".utf8), to: staged, mode: 0o600)
        #expect(try mode(staged) == 0o600)
        #expect(throws: (any Error).self) { try AtomicWriter.writeNew(Data(), to: staged, mode: 0o600) }

        let config = dir.appending(path: "config.toml")
        try Data("a = 1\n".utf8).write(to: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
        try AtomicWriter.write(Data("a = 2\n".utf8), to: config, backup: false)
        #expect(try mode(config) == 0o600)
        #expect(try String(contentsOf: config, encoding: .utf8) == "a = 2\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == [".herdway-staged", "config.toml"])
    }

    // `/proj/../.ssh/authorized_keys` begins with the project's path and was filed inside the project.
    @Test func anAbsolutePathThatClimbsOutIsNotInsideTheProject() {
        #expect(EditPaths.absolute("/a/proj/../x", cwd: nil) == "/a/x")
        #expect(EditPaths.absolute("/a/proj/./src/../a.swift", cwd: "/elsewhere") == "/a/proj/a.swift")
        #expect(EditPaths.absolute("/private/tmp/p/a.swift", cwd: nil) == "/private/tmp/p/a.swift", "no respelling of a path that does not climb")
        #expect(EditPaths.absolute("../x", cwd: "/a/proj") == "/a/x")
        #expect(EditPaths.absolute("x", cwd: nil) == nil)
    }

    // A line of any length was gathered whole: 46 KB of zstd became 1.5 GB resident.
    @Test func aLinePastTheCeilingIsDroppedAndTheReadIsNotWhole() {
        var lines: [String] = []
        let pieces = [Data("{\"a\":1}\n".utf8), Data(repeating: 0x30, count: 600), Data(repeating: 0x30, count: 600),
                      Data("000\n{\"b\":2}\n{\"c\"".utf8), Data(":3}\n".utf8)]
        let whole = JSONL.forEachLine(pieces: pieces, maxLineBytes: 1_000) { lines.append(String(decoding: $0, as: UTF8.self)); return true }
        #expect(!whole)
        #expect(lines == ["{\"a\":1}", "{\"b\":2}", "{\"c\":3}"])
        lines = []
        #expect(JSONL.forEachLine(pieces: pieces, maxLineBytes: 10_000) { lines.append(String(decoding: $0, as: UTF8.self)); return true })
        #expect(lines.count == 4 && lines[1].utf8.count == 1_203)
    }

    @Test func bedrockIdentifiersArePricedLikeTheModelTheyName() {
        #expect(Pricing.price(for: "claude-sonnet-4-5") != nil)
        #expect(Pricing.price(for: "us.anthropic.claude-sonnet-4-5-20250929-v1:0") == Pricing.price(for: "claude-sonnet-4-5"))
        #expect(Pricing.price(for: "anthropic.claude-sonnet-4-5-20250929-v1:0") == Pricing.price(for: "claude-sonnet-4-5"))
    }

    // A checkout's own `core.worktree` sent `git status` to another folder.
    @Test func gitIsAskedAboutTheVettedFolderWhateverTheCheckoutConfigures() async throws {
        let repo = try folder("repo"), other = try folder("other")
        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid"] + arguments
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            #expect(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        }
        try git("init", "-q")
        try Data("tracked\n".utf8).write(to: repo.appending(path: "tracked.txt"))
        try git("add", "tracked.txt"); try git("commit", "-qm", "fixture")
        try Data("elsewhere\n".utf8).write(to: other.appending(path: "b.txt"))
        try git("config", "core.worktree", other.path)
        let checkout = await GitPass.ask(root: repo.path, relatives: ["tracked.txt", "b.txt"], since: .distantPast, signature: "fixture",
                                         run: GitPass.runner(git: "/usr/bin/git"))
        #expect(checkout.failure == nil)
        #expect(checkout.status["tracked.txt"] == nil, "a clean tracked file read as deleted")
        #expect(checkout.status["b.txt"] == nil, "the other folder's file was reported")
        #expect(checkout.tracked.contains("tracked.txt"))
    }

    // The watcher was rebuilt after every scan; a change it had seen and was debouncing was cancelled.
    @Test func anUnchangedRequestKeepsItsWatcherAndAReplacedOneStillDelivers() async throws {
        let folder = try folder("watched")
        // Foundation may keep /var even after resolvingSymlinksInPath; FSEvents uses realpath's /private spelling.
        let resolved = try #require(realpath(folder.path, nil))
        let dir = URL(fileURLWithPath: String(cString: resolved))
        free(resolved)
        try FileManager.default.createDirectory(at: dir.appending(path: "skills"), withIntermediateDirectories: true)
        let delivered = Delivered()
        var watcher: DirectoryWatcher? = DirectoryWatcher(paths: [dir.path]) { delivered.add() }
        #expect(watcher!.covers(paths: [dir.path], contentDirectories: []))
        #expect(!watcher!.covers(paths: [dir.path], contentDirectories: [dir.path]))
        #expect(!watcher!.covers(paths: [dir.path, "/elsewhere"], contentDirectories: []))
        try await Task.sleep(for: .milliseconds(500))
        try Data("x".utf8).write(to: dir.appending(path: "skills/SKILL.md"))
        // FSEvents latency is not a delivery deadline, especially during the full native suite.
        for _ in 0..<120 {
            if watcher!.hasPendingChange { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(watcher!.hasPendingChange, "macOS delivered the changed canonical path")
        #expect(delivered.count == 0)
        watcher = nil
        for _ in 0..<100 {
            if delivered.count > 0 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(delivered.count == 1, "the change the replaced watcher was holding was dropped")
    }
    final class Delivered: @unchecked Sendable {
        private let lock = NSLock(); private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @MainActor @Test func aPickUpFromASessionThatWentOnWorkingDoesNotReadZeroMilliseconds() {
        let started = Date(timeIntervalSince1970: 1_794_000_000)
        #expect(SessionPickupView.headline(agent: "Codex", started: started, sourceEnded: started.addingTimeInterval(900)) == "Started after Codex worked here, which went on working after this session started")
        #expect(SessionPickupView.headline(agent: "Codex", started: started, sourceEnded: started.addingTimeInterval(-1_800)).hasSuffix("after its last record"))
        #expect(!SessionPickupView.headline(agent: "Codex", started: started, sourceEnded: started.addingTimeInterval(900)).contains("0 ms"))
    }

    // The SKILL.md tab parsed up to 8 MB of Markdown on the main thread: 4.5 s for one paragraph.
    @Test func theSkillPreviewIsBoundedAndSaysSo() throws {
        let dir = try folder("skill")
        let large = dir.appending(path: "SKILL.md"), small = dir.appending(path: "small.md")
        try Data(String(repeating: "word ", count: 200_000).utf8).write(to: large)
        try Data("# Small\n".utf8).write(to: small)
        let text = SkillInspector.previewText(of: large.path, limit: 10_000)
        #expect(text.utf8.count < 10_200 && text.contains("Preview shortened"))
        #expect(SkillInspector.previewText(of: small.path) == "# Small\n")
    }

    // One entry this build cannot read discarded every result, and automatic checks started every server again.
    @Test func oneUnreadableBenchResultDoesNotDiscardTheOthers() async throws {
        let store = BenchStore()
        let good = MCPBenchResult(serverId: "good", date: Date(timeIntervalSince1970: 1_794_000_000), ok: true, error: nil, initializeMs: 1, toolsListMs: 1, totalMs: 2,
                                  toolCount: 3, resourceCount: 0, promptCount: 0, schemaBytes: 10, schemaTokensEstimate: 3, serverName: nil, serverVersion: nil,
                                  protocolVersion: nil, tools: [], stderrTail: "", resolvedCommand: nil)
        await store.save(["good": good])
        let url = FS.cachesDirectory.appending(path: "mcp-bench-v2.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var future = try #require(object["good"] as? [String: Any])
        future["failedStage"] = "a-stage-from-a-newer-build"
        object["future"] = future
        object["damaged"] = ["toolCount": "three"]
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        let loaded = await store.load()
        #expect(Array(loaded.keys) == ["good"])
        #expect(loaded["good"]?.toolCount == 3)
    }

    // No registry, no question to the engine: asking created MemoPierControl/policy.lock on every scan.
    @Test func askingForWorkNoteProjectsWithoutARegistryCreatesNothing() async throws {
        let home = try folder("home")
        let client = ProjectMemoryClient(home: home, helper: "/fixture/memopier")
        #expect(try await client.workNoteProjects().isEmpty)
        #expect(try await client.activity(path: home.path, since: 0).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path).isEmpty)
    }
}
