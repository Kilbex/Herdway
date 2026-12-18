import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct OctoberTwentyTwoWriteAuditTests {
    @Test func settingsPreserveRequestedUnicodeBytes() throws {
        let file = TestSandbox.tempDirectory("unicode-setting").appending(path: "settings.json")
        let before = "caf\u{00E9}"
        let after = "cafe\u{0301}"
        try Data("{\"model\":\"\(before)\"}\n".utf8).write(to: file)
        try ClaudeSettingsEditor.set(file: file.path, key: "model", jsonValue: "\"\(after)\"")
        let object = try #require(JSONC.parse(try Data(contentsOf: file)) as? [String: Any])
        #expect(object.string("model")?.utf8.elementsEqual(after.utf8) == true)
    }

    @Test func disabledServerListsDistinguishUnicodeSpellings() throws {
        let file = TestSandbox.tempDirectory("unicode-server-list").appending(path: "settings.json")
        let composed = "caf\u{00E9}", decomposed = "cafe\u{0301}"
        let original = "{\"disabledMcpjsonServers\": [\"\(composed)\"], \"other\": 1}\n"
        try Data(original.utf8).write(to: file)
        try ClaudeSettingsEditor.setListMembership(file: file.path, key: "disabledMcpjsonServers", value: decomposed, present: true)
        let both = try #require(JSONC.parse(try Data(contentsOf: file)) as? [String: Any])
        #expect(both.stringArray("disabledMcpjsonServers")?.map { Array($0.utf8) }
                == [Array(composed.utf8), Array(decomposed.utf8)])
        try ClaudeSettingsEditor.setListMembership(file: file.path, key: "disabledMcpjsonServers", value: decomposed, present: false)
        #expect(try Data(contentsOf: file) == Data(original.utf8))
    }

    @Test func undoRejectsModifiedBackup() throws {
        let file = TestSandbox.tempDirectory("backup-integrity").appending(path: "settings.json")
        try Data("{\"value\":0}".utf8).write(to: file)
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try AtomicWriter.write("{\"value\":1}", to: file)
        }
        let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "integrity", fixLabel: "Change setting",
                               findingID: nil, findingTitle: nil, agent: .claude, writes: recorder.recorded,
                               metrics: [], before: [], after: [])
        let backup = try #require(record.writes.first?.backupPath)
        try Data("{\"value\":99}".utf8).write(to: URL(fileURLWithPath: backup))
        let applied = try Data(contentsOf: file)
        #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(record, force: true) }
        #expect(try Data(contentsOf: file) == applied)
    }

    @Test func aDamagedBackupPreventsEveryWriteInAMultipleFileUndo() throws {
        let dir = TestSandbox.tempDirectory("multiple-backup-integrity")
        let first = dir.appending(path: "first.txt"), second = dir.appending(path: "second.txt")
        for file in [first, second] { try Data("original".utf8).write(to: file) }
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            for file in [first, second] { try AtomicWriter.write("applied", to: file) }
        }
        let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "integrity", fixLabel: "Change files",
                               findingID: nil, findingTitle: nil, agent: nil, writes: recorder.recorded,
                               metrics: [], before: [], after: [])
        let backup = try #require(record.writes.first?.backupPath)
        try Data("damaged".utf8).write(to: URL(fileURLWithPath: backup))
        #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(record) }
        for file in [first, second] { #expect(try Data(contentsOf: file) == Data("applied".utf8)) }
    }

    @Test(arguments: [false, true])
    func quotaHistoryRetriesAnUnchangedSampleAfterAWriteFailure(emptyRetry: Bool) async throws {
        let file = TestSandbox.tempDirectory("quota-save-retry").appending(path: "history.json")
        let store = QuotaHistory(file: file)
        _ = await store.load()
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: file) }
        let sample = QuotaSample(window: "fixture", at: Date(), usedPercent: 85, resetsAt: nil)
        #expect(await store.record([sample]).sampleCount == 1)
        try FileManager.default.removeItem(at: file)
        #expect(await store.record(emptyRetry ? [] : [sample]).sampleCount == 1)
        #expect(await QuotaHistory(file: file).load().sampleCount == 1)
    }

    @Test func codexShellArgvUsesTheActualScript() {
        let payload: [String: Any] = ["type": "function_call", "name": "shell",
                                    "arguments": #"{"command":["bash","-c","rm -rf build","-c","placeholder"]}"#]
        let command = CodexCommands.command(payload)
        #expect(command?.text.contains("rm -rf build") == true)
        let notes = CommandReview.review(command?.text ?? "", cwd: "/fixture", project: "/fixture", home: "/Users/fixture")
        #expect(notes.contains { $0.kind == .recursiveDelete })
    }

    @Test(arguments: [Int64(200_000_000), Int64(3_000_000_000)])
    func archivedCodexHistoryIsNotOfferedForCleanup(bytes: Int64) async throws {
        let classification = try #require(DiskAudit.classification(agent: .codex, name: "archived_sessions"))
        let path = "/fixture/.codex/archived_sessions"
        var disk = DiskReport()
        disk.entries = [DiskEntry(agent: .codex, path: path, bytes: bytes, files: 100, truncated: false,
                                  category: classification.category, reclaimable: classification.reclaimable,
                                  note: classification.note)]
        #expect(classification.category == "Transcripts")
        #expect(!classification.reclaimable)
        #expect(disk.reclaimableBytes == 0)
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(),
                                                     forecasts: [:], bench: [:], disk: disk, environment: [:])
        #expect(!findings.contains { finding in
            finding.paths.contains(path) && finding.fixes.contains { if case .trash = $0.kind { true } else { false } }
        })
        if bytes > 2_000_000_000 {
            #expect(findings.contains { $0.id == "disk.transcripts.\(path)" })
        }
    }
}

@Suite(.sandboxedWrites)
struct OctoberTwentyTwoMCPAuditTests {
    @Test func aCompleteReplyIsKeptWhenALaterMessageInTheSameReadIsTooLarge() async throws {
        let script = #"IFS= read -r line; payload=$(printf '%03000d' 0); printf '%s\n%s\n' '{"jsonrpc":"2.0","id":1,"result":{"complete":true}}' "$payload"; sleep 1"#
        let client = MCPStdioClient(executable: "/bin/sh", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"],
                                    cwd: nil, maximumResponseBytes: 1024)
        try client.start()
        defer { client.stop() }
        let reply = try await client.request("probe", timeout: 5)
        #expect(reply.bool("complete") == true)
    }

    @Test func aCompleteLargeReplyIsReadBeforeTheServerExitIsReported() async throws {
        let script = #"IFS= read -r line; printf '%s' '{"jsonrpc":"2.0","id":1,"result":{"tools":[],"payload":"'; /usr/bin/head -c 8000000 /dev/zero | /usr/bin/tr '\000' 'a'; printf '%s\n' '"}}'"#
        for _ in 0..<3 {
            let client = MCPStdioClient(executable: "/bin/sh", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
            try client.start()
            defer { client.stop() }
            let reply = try await client.request("tools/list", timeout: 10)
            #expect((reply["payload"] as? String)?.utf8.count == 8_000_000)
        }
    }

    @Test func aServerExitWithoutAReplyStillFailsPromptly() async throws {
        let script = "IFS= read -r line; exit 7"
        let client = MCPStdioClient(executable: "/bin/sh", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        let started = ContinuousClock.now
        do {
            _ = try await client.request("tools/list", timeout: 5)
            Issue.record("A server that exited without replying cannot answer")
        } catch {
            #expect(String(describing: error).contains("exited with status 7"))
            #expect(started.duration(to: .now) < .seconds(2))
        }
    }

    @Test func aFullInputPipeCannotOutliveTheRequestDeadline() async throws {
        let client = MCPStdioClient(executable: "/bin/sleep", args: ["3"], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        let started = ContinuousClock.now
        do {
            _ = try await client.request("probe", params: ["text": String(repeating: "x", count: 512 << 10)], timeout: 0.1)
            Issue.record("a non-reading process cannot answer")
        } catch { }
        #expect(started.duration(to: .now) < .seconds(1.5))
    }

    @Test(arguments: [false, true])
    func aBlockedWriterCanBeCancelledOrStopped(stop: Bool) async throws {
        let client = MCPStdioClient(executable: "/bin/sleep", args: ["3"], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        let request = Task {
            do {
                _ = try await client.request("probe", params: ["text": String(repeating: "x", count: 512 << 10)], timeout: 10)
                Issue.record("a non-reading process cannot answer")
            } catch { }
        }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        if stop { client.stop() } else { request.cancel() }
        await request.value
        #expect(started.duration(to: .now) < .seconds(1.5))
    }

    @Test func aQueuedRequestKeepsItsOwnDeadline() async throws {
        let client = MCPStdioClient(executable: "/bin/sleep", args: ["3"], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        let first = Task {
            _ = try? await client.request("first", params: ["text": String(repeating: "x", count: 512 << 10)], timeout: 10)
        }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        do {
            _ = try await client.request("second", timeout: 0.1)
            Issue.record("a non-reading process cannot answer")
        } catch { }
        #expect(started.duration(to: .now) < .seconds(1.5))
        first.cancel()
        await first.value
    }

    @Test func anInterruptedMessageCannotBeFollowedByAnotherMessage() async throws {
        let client = MCPStdioClient(executable: "/bin/sleep", args: ["3"], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        _ = try? await client.request("first", params: ["text": String(repeating: "x", count: 512 << 10)], timeout: 0.3)
        // A partial JSON line is already in the pipe. Reusing it must fail before the
        // next request's long timeout, rather than appending a second message to it.
        let started = ContinuousClock.now
        do {
            _ = try await client.request("second", timeout: 10)
            Issue.record("an interrupted input stream cannot accept another request")
        } catch { }
        #expect(started.duration(to: .now) < .seconds(1.5))
    }

    @Test func aLargeRequestIsDeliveredCompletelyWhenTheServerReads() async throws {
        let script = #"IFS= read -r line; case "$line" in *END*) printf '%s\n' '{"jsonrpc":"2.0","id":1,"result":{"complete":true}}';; esac; sleep 1"#
        let client = MCPStdioClient(executable: "/bin/sh", args: ["-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: nil)
        try client.start()
        defer { client.stop() }
        let reply = try await client.request("probe", params: ["text": String(repeating: "x", count: 512 << 10) + "END"], timeout: 5)
        #expect(reply.bool("complete") == true)
    }
}
