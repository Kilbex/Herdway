import Darwin
import Foundation
@testable import MemoPierKit
import MemoPierWire
import Testing
@testable import Herdway

// Fixtures seed existing notes directly. Application submissions must carry the
// original request and session through the exclusion check.
extension ProjectMemoryClient {
    func putWorkNote(root: String, note: MemoryJSON) throws -> MemoryJSON { try manager().putWorkNote(root: root, note: note) }
    func putWorkNote(project: String, note: MemoryJSON) throws -> MemoryJSON { try manager().putWorkNote(project, note: note) }
}

actor RecordingWorkNoteClient: WorkNoteClient {
    let engine: ProjectMemoryClient
    private var calls = 0
    private var refuse = false
    private var nextSettingsRead: (@Sendable () async throws -> Void)?
    private var beforePut: (@Sendable () async throws -> Void)?
    private var afterPut: (@Sendable () async throws -> Void)?
    init(_ engine: ProjectMemoryClient) { self.engine = engine }
    func count() -> Int { calls }
    func refusing(_ value: Bool) { refuse = value }
    func beforeNextSettingsRead(_ action: @escaping @Sendable () async throws -> Void) { nextSettingsRead = action }
    func beforeNextPut(_ action: @escaping @Sendable () async throws -> Void) { beforePut = action }
    func afterNextPut(_ action: @escaping @Sendable () async throws -> Void) { afterPut = action }
    func workNotesEnabled() async throws -> Bool {
        let action = nextSettingsRead
        nextSettingsRead = nil
        try await action?()
        return try await engine.workNotesEnabled()
    }
    func workNoteTargets(paths: [String]) async throws -> [String: WorkNoteTarget] { try await engine.workNoteTargets(paths: paths) }
    func sessionScopes(records: [SessionRecord]) async throws -> [String: SessionMemoryScope] { try await engine.sessionScopes(records: records) }
    func workNotes(project: String) async throws -> MemoryJSON { try await engine.workNotes(project: project) }
    func putWorkNote(root: String, note: MemoryJSON, submission: WorkNoteSubmission) async throws -> MemoryJSON? {
        let before = beforePut, after = afterPut
        beforePut = nil
        afterPut = nil
        try await before?()
        defer { calls += 1 }
        if refuse { throw ProjectMemoryFailure(code: "fixture_refusal", message: "Fixture engine refusal") }
        let written = try await engine.putWorkNote(root: root, note: note, submission: submission)
        try await after?()
        return written
    }
}

private actor WorkNoteGitReadCount {
    private var value = 0
    func add() { value += 1 }
    func count() -> Int { value }
}

private extension ProjectMemoryClient {
    func deliveryDiagnosticsAndSpawnCount(records: [SessionRecord]) throws -> ([MemoryDeliveryDiagnostic], Int) {
        var spawns = 0
        Run.spawnObserver = { spawns += 1 }
        defer { Run.spawnObserver = nil }
        return (try deliveryDiagnostics(records: records), spawns)
    }
}

@Suite(.sandboxedWrites, .serialized)
struct WorkNoteTests {
    private func gitFixture() async throws -> (URL, ProjectMemoryClient, SessionRecord) {
        let (repo, engine, original) = try await fixture()
        try "before\n".write(to: repo.appending(path: "existing.txt"), atomically: true, encoding: .utf8)
        #expect(try Run.command("/usr/bin/git", ["-C", repo.path, "add", "existing.txt"]).status == 0)
        #expect(try Run.command("/usr/bin/git", ["-C", repo.path, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
            "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "baseline"]).status == 0)
        try "after\n".write(to: repo.appending(path: "existing.txt"), atomically: true, encoding: .utf8)
        try "created\n".write(to: repo.appending(path: "created.txt"), atomically: true, encoding: .utf8)
        var row = original
        row.fileEdits = [repo.appending(path: "existing.txt").path: FileEditTally(edits: 1, changedAt: Date(), place: .insideProject),
                         repo.appending(path: "created.txt").path: FileEditTally(creates: 1, changedAt: Date(), place: .insideProject)]
        return (repo, engine, row)
    }

    @Test func dueQuietTimerReadsOnlyThisNotesGitAndAnUnchangedFlushDoesNotReadAgain() async throws {
        let (repo, engine, original) = try await gitFixture()
        let count = WorkNoteGitReadCount(), client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0.2, minimumInterval: 0, readGit: { files, previous in
            await count.add()
            return await WorkNoteGit.read(files: files, previous: previous, resolve: { "/usr/bin/git" })
        })
        var row = original; row.endedAt = Date()
        try FileManager.default.setAttributes([.modificationDate: row.endedAt!], ofItemAtPath: row.transcriptPath)
        var run = input([row]); run.checkGitForEdits = true
        await runner.run(run, client: client, trigger: .turnEnd, labels: MemoryLabels())
        #expect(await count.count() == 0, "Git waits until the note is actually due")
        // Runtime keeps publishing the old global snapshot while the quiet timer runs.
        await runner.observe(run, client: client)
        for _ in 0..<100 { if await client.count() > 0, !(await runner.isBusy) { break }; try await Task.sleep(for: .milliseconds(50)) }
        let writes = await client.count(), reads = await count.count()
        #expect(writes == 1 && reads == 1)
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(preview.text.contains("existing.txt (modified)"))
        #expect(preview.text.contains("created.txt (untracked)"))
        #expect(run.git.checkouts.isEmpty, "A note-local reading never changes the supplied global snapshot")
        await runner.run(run, client: client, trigger: .turnEnd, labels: MemoryLabels())
        #expect(await count.count() == 1, "An unchanged note does not ask Git again")
    }

    @Test func gitOptOutAndToggleDuringReadOmitAnswers() async throws {
        for toggleDuringRead in [false, true] {
            let (repo, engine, row) = try await gitFixture()
            let count = WorkNoteGitReadCount()
            let (started, signal) = AsyncStream<Void>.makeStream()
            let (release, resume) = AsyncStream<Void>.makeStream()
            let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0, readGit: { files, previous in
                await count.add()
                let answer = await WorkNoteGit.read(files: files, previous: previous, resolve: { "/usr/bin/git" })
                signal.yield(); signal.finish()
                for await _ in release { break }
                return answer
            })
            var run = input([row]); run.checkGitForEdits = toggleDuringRead
            let original = run
            let writing = Task { await runner.run(original, client: engine, trigger: .turnEnd, labels: MemoryLabels()) }
            if toggleDuringRead {
                for await _ in started { break }
                run.checkGitForEdits = false
                await runner.gitSettingChanged(enabled: false)
                resume.yield(); resume.finish()
            }
            await writing.value
            let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
            #expect(preview.text.contains("Files it changed (2 of 2 shown)"))
            #expect(!preview.text.contains("(modified)") && !preview.text.contains("(untracked)"))
            #expect(await count.count() == (toggleDuringRead ? 1 : 0))
        }
    }

    @Test func timedOutGitDoesNotDelayOrInventWordsInTheWrittenNote() async throws {
        let (repo, engine, row) = try await gitFixture()
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0, readGit: { files, previous in
            await WorkNoteGit.read(files: files, previous: previous, resolve: {
                try? await Task.sleep(for: .milliseconds(150))
                return "/usr/bin/git"
            }, deadline: 0.02)
        })
        var run = input([row]); run.checkGitForEdits = true
        await runner.run(run, client: engine, trigger: .turnEnd, labels: MemoryLabels())
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(preview.text.contains("Files it changed (2 of 2 shown)"))
        #expect(!preview.text.contains("(modified)") && !preview.text.contains("(untracked)"))
    }

    @Test func backgroundDiagnosticsDeferProtectedStoresAndResumeAfterGrant() async throws {
        let base = TestSandbox.workNotesRoot.appending(path: UUID().uuidString)
        let home = base.appending(path: "home"), protected = home.appending(path: "Desktop/project")
        try MemoryWorkflowTests().gitRepository(protected)
        let probe = FolderAccessProbe()
        let client = ProjectMemoryClient(home: home, helper: "/fixture/memopier", folderProbe: probe)
        _ = try await client.setEnabled(path: protected.path, enabled: true)
        let rows = (0..<2).map { index in
            var row = MemoryWorkflowTests().record("missing-\(index)", path: protected.path, at: Date().addingTimeInterval(1))
            row.memoryDelivery = .init(toolsListed: false, startupText: false)
            return row
        }
        for state in [FolderAccessState.waiting(since: Date()), .granted(seconds: 0), .denied("fixture"), .granted(seconds: 0)] {
            probe.setForTesting(.desktop, state)
            let (diagnostics, spawns) = try await client.deliveryDiagnosticsAndSpawnCount(records: rows)
            if case .granted = state {
                #expect(diagnostics.count == 1 && diagnostics.first?.path == protected.path)
                #expect(diagnostics.first?.status.state == .missing)
                #expect(spawns > 0)
            } else {
                #expect(diagnostics.isEmpty)
                #expect(spawns == 0, "No Git-backed snapshot may open the deferred project")
            }
        }
    }

    @Test func protectedMemoryReadsRetryAfterGrantAndForgetReadableScopesAfterRevocation() async throws {
        let base = TestSandbox.workNotesRoot.appending(path: UUID().uuidString)
        let home = base.appending(path: "home"), protected = home.appending(path: "Desktop/project")
        let healthy = base.appending(path: "healthy")
        let linked = base.appending(path: "linked")
        try MemoryWorkflowTests().gitRepository(protected)
        try MemoryWorkflowTests().gitRepository(healthy)
        #expect(try Run.command("/usr/bin/git", ["-C", protected.path, "worktree", "add", "--detach", linked.path]).status == 0)
        let probe = FolderAccessProbe()
        let client = ProjectMemoryClient(home: home, helper: "/fixture/memopier", folderProbe: probe)
        _ = try await client.setEnabled(path: protected.path, enabled: true)
        _ = try await client.setEnabled(path: healthy.path, enabled: true)
        try await client.setWorkNotes(path: healthy.path, enabled: true)
        let paths = [protected.path, healthy.path, linked.path]
        for state in [FolderAccessState.waiting(since: Date()), .granted(seconds: 0), .denied("fixture"), .granted(seconds: 0)] {
            probe.setForTesting(.desktop, state)
            let allowed: Bool
            if case .granted = state { allowed = true } else { allowed = false }
            let scopes = try await client.sessionScopes(records: [], paths: paths, includeRegisteredBindings: true)
            #expect(scopes[healthy.path]?.readable == true)
            #expect(scopes[protected.path]?.readable == allowed)
            #expect(scopes[linked.path]?.readable == allowed)
            let targets = try await client.workNoteTargets(paths: paths)
            #expect(targets[healthy.path] != nil)
            #expect((targets[protected.path] != nil) == allowed)
            #expect((targets[linked.path] != nil) == allowed)
        }
    }

    @Test func memoryFolderGuardIsLexicalAndOnlyGrantedProtectedFoldersAreRead() {
        let home = "/fixture/home"
        for state in [FolderAccessState.notProbed, .notNeeded, .absent, .waiting(since: Date()), .denied("fixture"), .granted(seconds: 0)] {
            let access = MemoryFolderAccess(home: home, states: [.desktop: state])
            let allowed: Bool
            if case .granted = state { allowed = true } else { allowed = false }
            #expect(access.canRead(home + "/Desktop") == allowed)
            #expect(access.canRead(home + "/work/../Desktop/project/.git/project.json") == allowed)
            #expect(access.canRead(home + "/Desktop-other/project"))
            #expect(access.canRead("/Users/Shared/healthy"))
            #expect(!access.canRead(home + "/Documents/project"))
        }
    }

    func fixture(on: Bool = true) async throws -> (URL, ProjectMemoryClient, SessionRecord) {
        let base = TestSandbox.workNotesRoot.appending(path: UUID().uuidString)
        let home = base.appending(path: "home"), repo = base.appending(path: "project")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try MemoryWorkflowTests().gitRepository(repo)
        let client = ProjectMemoryClient(home: home, helper: "/fixture/memopier")
        _ = try await client.setEnabled(path: repo.path, enabled: true)
        if on { try await client.setWorkNotes(path: repo.path, enabled: true) }
        let at = Date().addingTimeInterval(-120)
        var row = MemoryWorkflowTests().record(UUID().uuidString, path: repo.path, at: at)
        row.endedAt = at.addingTimeInterval(60); row.userMessages = 1
        row.firstPrompt = "Please check this synthetic exporter."
        row.firstPromptCharacters = row.firstPrompt.count
        row.fileEdits = [:]
        row.transcriptPath = repo.appending(path: "fixture.jsonl").path
        let stamp = ISO8601DateFormatter().string(from: row.endedAt!)
        let lines: [[String: Any]] = [
            ["timestamp": stamp, "type": "response_item", "payload": ["type": "message", "role": "user", "content": [["type": "input_text", "text": row.firstPrompt]]]],
            ["timestamp": stamp, "type": "response_item", "payload": ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "SYNTHETIC_FINAL_REPORT: the exporter passed three fixture checks."]]]],
        ]
        try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n").appending("\n").write(toFile: row.transcriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: row.endedAt!], ofItemAtPath: row.transcriptPath)
        return (repo, client, row)
    }
    func input(_ rows: [SessionRecord]) -> WorkNoteRunInput {
        .init(records: rows, roots: Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.id) }), git: GitSnapshot())
    }
    @Test(arguments: [false, true])
    func aQueuedPassSurvivesASettingsFailureAndRespectsNewerObservations(_ settingsFail: Bool) async throws {
        let (_, engine, row) = try await fixture()
        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        await client.beforeNextSettingsRead {
            didStart.yield()
            didStart.finish()
            for await _ in release { break }
            if settingsFail { throw ProjectMemoryFailure(code: "fixture_read", message: "Settings read failed") }
        }
        let original = input([row])
        let writing = Task { await runner.run(original, client: client, trigger: .rescan, labels: MemoryLabels()) }
        for await _ in started { break }
        await runner.run(original, client: client, trigger: .rescan, labels: MemoryLabels())
        if !settingsFail {
            // The source disappeared after the queued rescan and before it could run.
            await runner.observe(input([]), client: client)
        }
        resume.yield()
        resume.finish()
        await writing.value
        #expect(await client.count() == (settingsFail ? 1 : 0))
    }

    @Test func aChangedSourceIsNotPublishedAfterAnAsynchronousEndRead() async throws {
        for change in ["resumed", "working", "removed"] {
            let (_, engine, row) = try await fixture()
            let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
            let original = input([row])
            let (started, didStart) = AsyncStream<Void>.makeStream()
            let (release, resume) = AsyncStream<Void>.makeStream()
            let writing = Task {
                await runner.run(original, client: client, trigger: .turnEnd, labels: MemoryLabels(), gather: { record, _, _, _, now in
                    didStart.yield(); didStart.finish()
                    for await _ in release { break }
                    return HandoffInputs(session: record, now: now)
                })
            }
            for await _ in started { break }
            var changed = original
            if change == "resumed" { changed.records[0].lastPromptAt = Date() }
            else if change == "removed" { changed.records = [] }
            else {
                var live = LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture", cwd: row.projectPath,
                                       status: "running", isProcessAlive: true)
                live.turn = LiveTurn(phase: .working, since: Date())
                changed.live = [live]
            }
            await runner.observe(changed, client: client)
            resume.yield(); resume.finish()
            await writing.value
            #expect(await client.count() == 0, "The source \(change) while its older note was being read")
            #expect(try await engine.globalWorkNotesStatus()["stored"]?.number == 0)
        }
    }
    @Test(arguments: [false, true])
    func excludingDuringGatherRevokesOnlyThatSessionsActiveAndQueuedNotes(_ reinclude: Bool) async throws {
        let (repo, engine, row) = try await fixture()
        var other = row
        other.sessionId = UUID().uuidString
        other.endedAt = row.endedAt?.addingTimeInterval(-1)
        let run = input([row, other])
        let labels = MemoryLabelsStore(file: repo.deletingLastPathComponent().appending(path: "labels.json"))
        let runner = WorkNoteRunner(quietSeconds: 0, labelsStore: labels)
        let client = RecordingWorkNoteClient(engine)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        let writing = Task {
            defer { signal.finish() }
            await runner.run(run, client: client, trigger: .turnEnd, gather: { record, members, _, _, now in
                if record.id == row.id {
                    signal.finish()
                    for await _ in release { break }
                }
                return HandoffGatherer.indexedInputs(session: record, members: members, now: now)
            })
        }
        for await _ in started { break }
        defer { resume.finish() }
        await runner.run(run, client: client, trigger: .rescan)
        _ = try await labels.exclude(row, enabled: true)
        if reinclude { _ = try await labels.exclude(row, enabled: false) }
        resume.finish()
        await writing.value

        #expect(await client.count() == 1)
        #expect(await runner.noteID(session: row.id) == nil)
        let stored = try await engine.folderWorkNotes(path: repo.path)["notes"]?.array
        #expect(stored?.compactMap { $0["id"]?.string } == [WorkNote.identifier(agent: other.agent.memoryActor, session: other.sessionId)])
        if reinclude {
            await runner.run(run, client: client, trigger: .rescan)
            #expect(await runner.noteID(session: row.id) != nil, "Only a fresh request may publish after the owner opts back in")
        }
    }

    @Test func aFreshTargetedRequestDoesNotReviveOtherRevokedSessionsInAQueuedRescan() async throws {
        let (repo, engine, row) = try await fixture()
        var other = row
        other.sessionId = UUID().uuidString
        let run = input([row, other])
        let labels = MemoryLabelsStore(file: repo.deletingLastPathComponent().appending(path: "labels.json"))
        let runner = WorkNoteRunner(quietSeconds: 0, labelsStore: labels)
        let client = RecordingWorkNoteClient(engine)
        await client.beforeNextSettingsRead {
            await runner.run(run, client: client, trigger: .rescan)
            for record in run.records {
                _ = try await labels.exclude(record, enabled: true)
                _ = try await labels.exclude(record, enabled: false)
            }
            await runner.run(run, client: client, trigger: .turnEnd, onlySessions: [row.id])
        }
        await runner.run(run, client: client, trigger: .launch)
        #expect(await client.count() == 1)
        #expect(await runner.noteID(session: row.id) != nil)
        #expect(await runner.noteID(session: other.id) == nil)
    }

    @Test func exclusionWhileTheClientIsBusyPreventsTheActualCommit() async throws {
        let (repo, engine, row) = try await fixture()
        let labels = MemoryLabelsStore(file: repo.deletingLastPathComponent().appending(path: "labels.json"))
        let runner = WorkNoteRunner(quietSeconds: 0, labelsStore: labels)
        let client = RecordingWorkNoteClient(engine)
        await client.beforeNextPut { _ = try await labels.exclude(row, enabled: true) }
        await runner.run(input([row]), client: client, trigger: .turnEnd)
        #expect(await client.count() == 1, "The request reached the client before exclusion")
        #expect(try await engine.globalWorkNotesStatus()["stored"]?.number == 0)
        #expect(await runner.noteID(session: row.id) == nil)
        _ = try await labels.exclude(row, enabled: false)
        await runner.run(input([row]), client: client, trigger: .rescan)
        #expect(try await engine.globalWorkNotesStatus()["stored"]?.number == 1, "A denied submission must not consume the rate limit")
    }

    @Test func exclusionAfterTheFirstDestinationPreventsCrossFiling() async throws {
        let (repo, engine, original) = try await fixture()
        let other = repo.deletingLastPathComponent().appending(path: "second-repository")
        try MemoryWorkflowTests().gitRepository(other)
        var changed = original
        changed.fileEdits = [other.appending(path: "Changed.swift").path: FileEditTally(edits: 1, changedAt: original.endedAt, place: .elsewhere)]
        let row = changed
        let labels = MemoryLabelsStore(file: repo.deletingLastPathComponent().appending(path: "labels.json"))
        let runner = WorkNoteRunner(quietSeconds: 0, labelsStore: labels)
        let client = RecordingWorkNoteClient(engine)
        await client.afterNextPut { _ = try await labels.exclude(row, enabled: true) }
        await runner.run(input([row]), client: client, trigger: .turnEnd)
        #expect(await client.count() == 1)
        #expect(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.count == 1)
        #expect(try await engine.folderWorkNotes(path: other.path)["notes"]?.array?.isEmpty == true)
    }

    @Test func exclusionWhileContinueWaitsRevokesItsOriginalRequest() async throws {
        let (repo, engine, original) = try await fixture()
        var finished = original
        finished.finishedEnding = TurnEnding(kind: .finished, at: original.endedAt, record: 2)
        let row = finished, run = input([finished])
        let labels = MemoryLabelsStore(file: repo.deletingLastPathComponent().appending(path: "labels.json"))
        let stale = try await labels.load()
        let runner = WorkNoteRunner(quietSeconds: 0, labelsStore: labels)
        let client = RecordingWorkNoteClient(engine)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        let writing = Task {
            defer { signal.finish() }
            await runner.run(run, client: client, trigger: .turnEnd, gather: { record, _, _, _, now in
                signal.finish()
                for await _ in release { break }
                return HandoffInputs(session: record, now: now)
            })
        }
        for await _ in started { break }
        let result = await runner.ensureNote(row, input: run, client: client, labels: stale, waitForWriter: {
            _ = try await labels.exclude(row, enabled: true)
            resume.finish()
            await writing.value
        })
        resume.finish()
        await writing.value
        #expect(try await labels.load().excluded.contains(row.id))
        #expect(result == nil)
        #expect(await client.count() == 0)
        #expect(try await engine.globalWorkNotesStatus()["stored"]?.number == 0)
    }

    @Test func aContinuationWaitingForTheWriterRetainsTheLatestSourceObservation() async throws {
        let (_, engine, original) = try await fixture()
        let row: SessionRecord = {
            var row = original
            row.finishedEnding = TurnEnding(kind: .finished, at: row.endedAt, record: 2)
            return row
        }()
        let run = input([row])
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let (release, resume) = AsyncStream<Void>.makeStream()
        let writing = Task {
            await runner.run(run, client: client, trigger: .turnEnd, labels: MemoryLabels(), gather: { record, _, _, _, now in
                didStart.yield(); didStart.finish()
                for await _ in release { break }
                return HandoffInputs(session: record, now: now)
            })
        }
        for await _ in started { break }
        let request = Task { await runner.ensureNote(row, input: run, client: client, labels: MemoryLabels()) }
        // Allow the existing 50 ms writer wait to suspend before the source changes.
        try await Task.sleep(for: .milliseconds(100))
        var resumed = row; resumed.lastPromptAt = Date()
        await runner.observe(input([resumed]), client: client)
        resume.yield(); resume.finish()
        await writing.value
        #expect(await request.value == nil)
        #expect(await client.count() == 0)
    }
    @Test func anIdleAgentKeepsItsPositivelyRecordedFinishInThePickup() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original
        row.finishedEnding = TurnEnding(kind: .finished, at: row.endedAt, record: 2)
        var live = LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture", cwd: row.projectPath,
                               status: "idle", isProcessAlive: true)
        live.turn = LiveTurn(phase: .ready, since: row.endedAt)
        var run = input([row]); run.live = [live]
        await WorkNoteRunner(quietSeconds: 0).run(run, client: engine, trigger: .turnEnd, labels: MemoryLabels())
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(preview.text.contains("Last turn: finished."))
        #expect(!preview.text.contains("Last turn: waiting."))
    }
    @Test func composerScreensBeforeEveryCutAndOmitsUnknownIndexedPrompt() async throws {
        let (repo, _, row) = try await fixture()
        let token = "npm_" + String(repeating: "a", count: 36)
        let text = String(repeating: "x ", count: 295) + token
        let firstText = String(repeating: "f ", count: 145) + token
        var record = row; record.userMessages = 2
        record.firstPrompt = String(firstText.prefix(300)); record.firstPromptCharacters = firstText.count
        let last = LastWords(prompt: .init(text: text, at: row.endedAt), reply: .init(text: String(repeating: "r ", count: 595) + token, at: row.endedAt))
        let note = WorkNoteComposer.make(HandoffInputs(session: record, files: [], last: last), root: repo.path, state: "waiting", filedAs: "started_here")
        for key in ["first_prompt", "last_prompt", "last_reply"] {
            let quoted = note[key]?["text"]?.string ?? ""
            #expect(!quoted.contains("npm_"))
        }
        #expect((note["writer_redactions"]?.number ?? 0) >= 3)
        record.firstPromptCharacters = nil
        let unknown = WorkNoteComposer.make(HandoffInputs(session: record), root: repo.path, state: "ended", filedAs: "started_here")
        #expect(unknown["first_prompt"] == nil)
        #expect(unknown["head"] == nil); #expect(unknown["commands"] == nil)
    }
    @Test func writesOneQuotedNoteAndOffMissingExcludedAndNonInteractiveWriteNothing() async throws {
        let (repo, engine, row) = try await fixture()
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner()
        await runner.run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        #expect(await client.count() == 1)
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(preview.text.contains("SYNTHETIC_FINAL_REPORT"))
        let id = try #require(try await engine.snapshot(path: repo.path).project?.id)
        try await engine.clearWorkNotes(path: repo.path)
        // A fresh runner simulates relaunch: clear cannot be silently undone.
        await WorkNoteRunner().run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        #expect(try await engine.workNotes(project: id).array?.isEmpty == true)
        try await engine.setWorkNotes(path: repo.path, enabled: false)
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels(), gather: { _, _, _, _, _ in
            Issue.record("Turning notes off must prevent transcript end reads")
            return nil
        })
        #expect(await client.count() == 1)
        var missing = row; missing.transcriptPath = repo.appending(path: "missing.jsonl").path
        #expect(!WorkNoteRunner.eligible(missing, labels: MemoryLabels()))
        var labels = MemoryLabels(); labels.excluded.insert(row.id)
        #expect(!WorkNoteRunner.eligible(row, labels: labels))
        var exec = row; exec.hostSurface = .codexExec
        #expect(!WorkNoteRunner.eligible(exec, labels: MemoryLabels()))
    }
    @Test func notesAreWrittenWithoutEnabledProjectMemory() async throws {
        let (repo, engine, row) = try await fixture()
        _ = try await engine.setEnabled(path: repo.path, enabled: false)
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner().run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        #expect(await client.count() == 1)
        #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").text.contains("SYNTHETIC_FINAL_REPORT"))
    }
    @Test func aBrokenNoteStorePublishesFailuresInsteadOfSilentlySkippingSessions() async throws {
        let (repo, engine, row) = try await fixture()
        let home = repo.deletingLastPathComponent().appending(path: "home")
        _ = try await engine.putWorkNote(root: repo.path, note: WorkNoteComposer.make(HandoffInputs(session: row), root: repo.path, state: "ended", filedAs: "started_here"))
        let file = home.appending(path: "Library/Application Support/MemoPierControl/worknotes.sqlite")
        try Data("not a SQLite database".utf8).write(to: file)
        let key = try WorkNoteRoot.resolve(repo.path, home: home).key
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        for _ in 0..<3 { await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels()) }
        #expect(await client.count() == 3)
        #expect(await runner.result(project: key)?.failures == 3)
        #expect(await runner.failedRoots() == [repo.path])
    }
    @Test func aNewerTurnIsDeferredThroughRateLimitWithoutAnotherTrigger() async throws {
        let (_, engine, original) = try await fixture()
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0.02, minimumInterval: 1)
        await runner.run(input([original]), client: client, trigger: .launch, labels: MemoryLabels())
        var newer = original; newer.endedAt = Date().addingTimeInterval(-0.05)
        await runner.run(input([newer]), client: client, trigger: .turnEnd, labels: MemoryLabels())
        for _ in 0..<80 { if await client.count() >= 2 { break }; try await Task.sleep(for: .milliseconds(50)) }
        #expect(await client.count() == 2)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await client.count() == 2)
        #expect(!WorkNoteRunner.due(now: Date(timeIntervalSince1970: 100), record: Date(timeIntervalSince1970: 90), lastAttempt: nil, storedRecord: nil))
        #expect(!WorkNoteRunner.due(now: Date(timeIntervalSince1970: 100), record: Date(timeIntervalSince1970: 60), lastAttempt: Date(timeIntervalSince1970: 41), storedRecord: nil))
    }
    @Test func unchangedTranscriptFollowsLiveStateThroughTheWriteInterval() async throws {
        let (repo, engine, row) = try await fixture()
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0.25)
        var live = LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture", cwd: row.projectPath,
                               status: "running", isProcessAlive: true)
        var run = input([row])
        live.turn = LiveTurn(phase: .working, since: row.endedAt)
        run.live = [live]
        await runner.observe(run, client: client)
        await runner.run(run, client: client, trigger: .launch, labels: MemoryLabels())
        for (phase, expected) in [(LiveTurn.Phase.waiting, "waiting"), (.ready, "ended")] {
            live.turn = LiveTurn(phase: phase, since: Date())
            run.live = [live]
            await runner.observe(run, client: client)
            var state: String?
            for _ in 0..<100 {
                state = try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.first?["state"]?.string
                if state == expected, !(await runner.isBusy) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(state == expected)
            #expect(!(await runner.isBusy))
        }
        await runner.run(run, client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 3)
    }
    @Test func recentHandoffGetsItsIndexedCommandCountsOnTheNextScan() async throws {
        let (repo, engine, original) = try await fixture()
        let initial = HandoffInputs(session: original, now: Date().addingTimeInterval(-10))
        _ = try await engine.putWorkNote(root: repo.path, note: WorkNoteComposer.make(initial, root: repo.path, state: "working", filedAs: "started_here"))
        var row = original
        row.commandExecutions = .init(run: 7, failed: 2)
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        var uncertain = input([row])
        uncertain.live = [LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture",
                                      cwd: row.projectPath, status: "running", isProcessAlive: true)]
        await runner.run(uncertain, client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 0)
        for _ in 0..<2 { await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels()) }
        #expect(await client.count() == 1)
        #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").text.contains("Commands: 7 run, 2 failed."))
    }
    @Test func correctedFilesRewriteAnUnchangedTranscriptOnce() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original
        row.fileEdits = [:]
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        await runner.run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        let changed = FileEditTally(edits: 1, place: .insideProject)
        for (index, name) in ["first.swift", "corrected.swift"].enumerated() {
            row.fileEdits = [repo.appending(path: name).path: changed]
            for _ in 0..<2 { await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels()) }
            #expect(await client.count() == index + 2)
            #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").text.contains(name))
        }
        row.fileEditsUnplaced = 1
        for _ in 0..<2 { await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels()) }
        #expect(await client.count() == 4)
        #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").startup?.contains("1 or more files changed") == true)
        row.fileEditsUnplaced = nil
        for _ in 0..<2 { await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels()) }
        #expect(await client.count() == 5)
        #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").startup?.contains("1 files changed") == true)
    }
    @Test func retainedOldNotesCanBeRepairedWithoutCreatingOldOrClearedNotes() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original
        row.startedAt = Date().addingTimeInterval(-6 * 86400)
        row.endedAt = Date().addingTimeInterval(-5 * 86400)
        row.fileEdits = [:]
        let old = HandoffGatherer.indexedInputs(session: row, members: [row], now: Date().addingTimeInterval(-10))
        _ = try await engine.putWorkNote(root: repo.path, note: WorkNoteComposer.make(old, root: repo.path, state: "working", filedAs: "started_here"))
        row.fileEdits = [repo.appending(path: "recovered.swift").path: FileEditTally(edits: 1, place: .insideProject)]
        var absent = row; absent.sessionId = "old-note-never-written"
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        var uncertain = input([row, absent])
        uncertain.live = [LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture",
                                      cwd: row.projectPath, status: "running", isProcessAlive: true)]
        await runner.run(uncertain, client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 0)
        for _ in 0..<2 { await runner.run(input([row, absent]), client: client, trigger: .rescan, labels: MemoryLabels()) }
        #expect(await client.count() == 1)
        #expect(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.count == 1)
        try await engine.clearWorkNotes(path: repo.path)
        await runner.run(input([row, absent]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 1)
        #expect(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.isEmpty == true)
    }
    @Test func correctedFilesSurviveTheWriteRateLimit() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original; row.fileEdits = [:]
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0.25)
        await runner.run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        row.fileEdits = [repo.appending(path: "late.swift").path: FileEditTally(edits: 1, place: .insideProject)]
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        for _ in 0..<100 { if await client.count() >= 2, !(await runner.isBusy) { break }; try await Task.sleep(for: .milliseconds(50)) }
        #expect(await client.count() == 2)
        #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").text.contains("late.swift"))
    }
    @Test func sessionsStillInTheirQuietPeriodLeaveWriteSlotsForReadyNotes() async throws {
        let (_, engine, ready) = try await fixture()
        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner()
        let now = Date()
        let quiet = (1...5).map { index in
            var row = ready
            row.sessionId = "quiet-\(index)"
            row.endedAt = now.addingTimeInterval(-1)
            return row
        }
        await runner.run(input([ready] + quiet), client: client, trigger: .rescan, now: now, labels: MemoryLabels())
        #expect(await client.count() == 1)
        #expect(await runner.noteID(session: ready.id) != nil)
    }
    @Test func engineRefusalIsPublishedAndDoesNotRetryItself() async throws {
        let (_, engine, row) = try await fixture()
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0.1)
        await client.refusing(true)
        await runner.run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        let project = try #require(try await engine.folderWorkNotes(path: row.projectPath)["key"]?.string)
        #expect(await runner.result(project: project)?.error?.contains("refusal") == true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(await client.count() == 1)
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 2)
    }
    @Test func secondaryFilingUsesCanonicalContainmentAndKeepsOnlyItsFiles() async throws {
        let (repo, engine, row) = try await fixture()
        let child = repo.appending(path: "child"); try MemoryWorkflowTests().gitRepository(child)
        _ = try await engine.setEnabled(path: child.path, enabled: true)
        try await engine.setWorkNotes(path: child.path, enabled: true)
        var changed = row, tally = FileEditTally(); tally.edits = 1; tally.place = .insideProject
        changed.fileEdits = [repo.appending(path: "local.swift").path: tally, child.appending(path: "member.swift").path: tally]
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner().run(input([changed]), client: client, trigger: .launch, labels: MemoryLabels())
        #expect(await client.count() == 2)
        let preview = try await engine.workNotePreview(path: child.path, actor: "claude-code")
        #expect(preview.text.contains("member.swift")); #expect(!preview.text.contains("local.swift"))
        try FileManager.default.createSymbolicLink(at: child.appending(path: "escape"), withDestinationURL: repo)
        let outside = [ChangedFile(path: child.path + "/../private.swift", tally: tally, sources: [row.id]),
                       ChangedFile(path: child.path + "/escape/private.swift", tally: tally, sources: [row.id])]
        #expect(WorkNoteComposer.changedFiles(outside, root: child.path).isEmpty)
    }
    @Test func secondaryFilingIncludesFilesChangedByAChildRun() async throws {
        let (repo, engine, parent) = try await fixture()
        let other = repo.deletingLastPathComponent().appending(path: "other-repository")
        try MemoryWorkflowTests().gitRepository(other)
        var child = parent, tally = FileEditTally()
        child.sessionId = "child-run"; child.parentSessionId = parent.sessionId
        child.isSubagent = true; tally.edits = 1; tally.place = .elsewhere
        child.fileEdits = [other.appending(path: "Changed.swift").path: tally]
        let client = RecordingWorkNoteClient(engine)
        var run = input([parent, child]); run.roots[child.id] = parent.id
        await WorkNoteRunner(quietSeconds: 0).run(run, client: client, trigger: .turnEnd, labels: MemoryLabels())
        #expect(await client.count() == 2)
        let preview = try await engine.workNotePreview(path: other.path, actor: "claude-code")
        #expect(preview.text.contains("Changed.swift"))
        #expect(preview.text.contains("SYNTHETIC_FINAL_REPORT"))
        #expect(try await engine.folderWorkNotes(path: other.path)["notes"]?.array?.count == 1)
    }
    @Test func nearestFilingIgnoresAncestorAgentFoldersAndRanksOtherRoots() async throws {
        let (repo, engine, original) = try await fixture()
        let base = repo.deletingLastPathComponent()
        let nested = repo.appending(path: "nested")
        try MemoryWorkflowTests().gitRepository(nested)
        var row = original, tally = FileEditTally()
        tally.edits = 1; tally.place = .insideProject
        row.projectPath = nested.path
        row.fileEdits = [nested.appending(path: "change").path: tally]
        var umbrella = original; umbrella.sessionId = "another-session"
        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        await runner.run(input([row, umbrella]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.count == 1)
        #expect(try await engine.folderWorkNotes(path: nested.path)["notes"]?.array?.count == 1)
        row = original; row.sessionId = "many-roots"
        var roots: [URL] = []
        for i in 1...5 {
            let target = base.appending(path: "other-\(i)")
            try MemoryWorkflowTests().gitRepository(target); roots.append(target)
            for j in 0..<i { row.fileEdits?[target.appending(path: "f\(j)").path] = tally }
        }
        let agentRoot = base.appending(path: "home/.claude/projects/memory")
        try FileManager.default.createDirectory(at: agentRoot, withIntermediateDirectories: true)
        for j in 0..<10 { row.fileEdits?[agentRoot.appending(path: "f\(j)").path] = tally }
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(try await engine.folderWorkNotes(path: agentRoot.path)["notes"]?.array?.isEmpty == true)
        for (index, target) in roots.enumerated() {
            #expect(try await engine.folderWorkNotes(path: target.path)["notes"]?.array?.count == (index >= 2 ? 1 : 0))
        }
    }

    /// Review of round 20: a nested root beyond the three cross-filed ones got no note, and
    /// the launch note dropped its files too, so those changes appeared in no note at all.
    @Test func filesOfNestedRootsBeyondTheCrossFiledThreeStayInTheLaunchNote() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original, tally = FileEditTally()
        tally.edits = 1; tally.place = .insideProject
        row.sessionId = "umbrella-four-nested"; row.fileEdits = [:]
        var nested: [URL] = []
        for i in 1...4 {
            let target = repo.appending(path: "nested-\(i)")
            try MemoryWorkflowTests().gitRepository(target); nested.append(target)
            for j in 0..<i { row.fileEdits?[target.appending(path: "n\(i)-file\(j).swift").path] = tally }
        }
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner(quietSeconds: 0, minimumInterval: 0).run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        for (index, target) in nested.enumerated() {
            #expect(try await engine.folderWorkNotes(path: target.path)["notes"]?.array?.count == (index >= 1 ? 1 : 0))
        }
        let launch = try await engine.workNotePreview(path: repo.path, actor: "claude-code").text
        #expect(launch.contains("n1-file0.swift"))
        #expect(launch.contains("n4-file0.swift"))
    }

    /// Bug check of 21 November: a session started in an umbrella folder whose changes were all in a
    /// nested repository got a launch note with no files, so its start-up line read "0 files changed".
    /// The umbrella reads its own copy of a note first, so the nested copy that listed them never showed.
    @Test func aLaunchNoteKeepsFilesItAlsoCrossFilesToANestedRepository() async throws {
        let (repo, engine, original) = try await fixture()
        let nested = repo.appending(path: "nested"); try MemoryWorkflowTests().gitRepository(nested)
        try FileManager.default.createDirectory(at: nested.appending(path: "Sources"), withIntermediateDirectories: true)
        var row = original, tally = FileEditTally()
        tally.edits = 1; tally.place = .insideProject
        row.sessionId = "umbrella-nested-only"
        row.fileEdits = [nested.appending(path: "Sources/Changed.swift").path: tally, nested.appending(path: "README.md").path: tally]
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner(quietSeconds: 0, minimumInterval: 0).run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 2)
        let child = try await engine.workNotePreview(path: nested.path, actor: "claude-code")
        #expect(child.text.contains("Sources/Changed.swift"))
        #expect(child.startup?.contains("changed 2 files here") == true)
        let launch = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(launch.text.contains("nested/Sources/Changed.swift") && launch.text.contains("nested/README.md"))
        #expect(launch.startup?.contains("2 files changed") == true)
    }

    /// Review of round 20: with ~/.claude linked into a dotfiles repository its folders resolve
    /// to that repository, an ancestor of the agent folder, and memory edits were cross-filed there.
    @Test func agentFolderLinkedIntoARepositoryIsNeverCrossFiled() async throws {
        let (repo, engine, original) = try await fixture()
        let base = repo.deletingLastPathComponent()
        let dotfiles = base.appending(path: "dotfiles")
        try MemoryWorkflowTests().gitRepository(dotfiles)
        try FileManager.default.createDirectory(at: dotfiles.appending(path: ".claude/projects/memory"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appending(path: "home/.claude"), withDestinationURL: dotfiles.appending(path: ".claude"))
        var row = original, tally = FileEditTally()
        tally.edits = 1; tally.place = .elsewhere
        row.sessionId = "edits-linked-agent-folder"
        row.fileEdits = [base.appending(path: "home/.claude/projects/memory/MEMORY.md").path: tally,
                         dotfiles.appending(path: "zshrc").path: tally]
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner(quietSeconds: 0, minimumInterval: 0).run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        let note = try await engine.workNotePreview(path: dotfiles.path, actor: "claude-code").text
        #expect(note.contains("zshrc"))
        #expect(!note.contains("MEMORY.md"))
    }

    /// Review of round 20: the rewrite was marked attempted before its gather. A cancelled
    /// gather (or a live change mid-pass) then left the "may be behind" mark for good.
    @Test func housekeepingRewriteRetriesAfterAGatherThatProducedNothing() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original
        row.agent = .claude; row.hostSurface = .claudeTerminal
        let first = Date().addingTimeInterval(-12)
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0, startedAt: first)
        await runner.run(input([row]), client: client, trigger: .launch, now: first, labels: MemoryLabels())
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: row.transcriptPath))
        try file.seekToEnd()
        try file.write(contentsOf: Data(#"{"type":"away_summary"}"#.utf8))
        try file.close()
        let after = Date()
        await runner.run(input([row]), client: client, trigger: .rescan, now: after, labels: MemoryLabels(), gather: { _, _, _, _, _ in nil })
        #expect(await client.count() == 1)
        await runner.run(input([row]), client: client, trigger: .rescan, now: after, labels: MemoryLabels())
        #expect(await client.count() == 2)
        #expect(!(try await engine.workNotePreview(path: repo.path, actor: "codex").text.contains("this note may be behind")))
    }

    @Test func aRefusedHousekeepingRewriteCanRecoverWithUnchangedBytes() async throws {
        let (repo, engine, row) = try await fixture()
        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        let before = Date().addingTimeInterval(-12)
        await runner.run(input([row]), client: client, trigger: .launch, now: before, labels: MemoryLabels())
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: row.transcriptPath)
        await client.refusing(true)
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        await client.refusing(false)
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == 3)
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(!preview.text.contains("this note may be behind"))
    }

    @Test func housekeepingRewritesOnceAndOnlyOldTurnsAreCatchUp() async throws {
        let (repo, engine, original) = try await fixture()
        var row = original
        row.agent = .claude; row.hostSurface = .claudeTerminal
        let first = Date().addingTimeInterval(-12)
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0, startedAt: first)
        await runner.run(input([row]), client: client, trigger: .launch, now: first, labels: MemoryLabels())
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: row.transcriptPath))
        try file.seekToEnd()
        try file.write(contentsOf: Data(#"{"type":"away_summary"}"#.utf8))
        try file.close()
        #expect(try await engine.workNotePreview(path: repo.path, actor: "codex").text.contains("this note may be behind"))
        let after = Date()
        for _ in 0..<2 { await runner.run(input([row]), client: client, trigger: .rescan, now: after, labels: MemoryLabels()) }
        #expect(await client.count() == 2)
        #expect(!(try await engine.workNotePreview(path: repo.path, actor: "codex").text.contains("this note may be behind")))
        let prompt = "<pasted_content id=\"fixture\">Keep these words</pasted_content>"
        let gathered = HandoffInputs(session: row, last: LastWords(prompt: .init(text: prompt, at: row.endedAt)))
        let old = WorkNoteComposer.make(gathered, root: repo.path, state: "ended", filedAs: "started_here", catchUp: true)
        #expect(old["first_prompt"]?["text"] == .string("Keep these words")); #expect(old["last_prompt"] == nil)
        #expect(old["catch_up"] == .bool(true))
        #expect(WorkNoteComposer.make(gathered, root: repo.path, state: "ended", filedAs: "started_here")["catch_up"] == nil)
    }
    @Test func fortyFiveFilesHaveAnAccurateTotalAndThirtyRows() async throws {
        let (repo, _, row) = try await fixture()
        var tally = FileEditTally(); tally.edits = 1
        let files = (0..<45).map { ChangedFile(path: repo.path + "/file\($0).swift", tally: tally, sources: [row.id]) }
        let note = WorkNoteComposer.make(HandoffInputs(session: row, files: files, fileCoverage: .init(incomplete: true)), root: repo.path, state: "ended", filedAs: "started_here")
        #expect(note["files"]?.array?.count == 30); #expect(note["files_total"] == .number(45)); #expect(note["files_incomplete"] == .bool(true))
    }
    @Test func previewPreservesUnknownMinimumAndLastSaidWording() async throws {
        let (repo, engine, original) = try await fixture()
        for count in [0, 3] {
            var row = original
            row.agent = .antigravity; row.hostSurface = .antigravityCLI
            row.fileEditsUnread = count == 0 ? true : nil
            let files = (0..<count).map { ChangedFile(path: repo.path + "/file\($0)", tally: FileEditTally(edits: 1), sources: [row.id]) }
            let note = WorkNoteComposer.make(HandoffInputs(session: row, files: files, fileCoverage: .init(incomplete: true)), root: repo.path, state: "ended", filedAs: "started_here")
            _ = try await engine.putWorkNote(root: repo.path, note: note)
            let preview = try await engine.workNotePreview(path: repo.path, actor: "codex")
            #expect(preview.startup?.contains(count == 0 ? "changed files not read" : "3 or more files changed") == true)
            #expect(!preview.text.contains("0 files changed"))
            if count == 0 { #expect(preview.text.contains("Files it changed: not read from that session's records.")) }
            else { #expect(preview.text.contains("File coverage is incomplete; these are a minimum.")) }
        }
        var stopped = original
        stopped.agent = .antigravity; stopped.sessionId = "stopped-preview"
        stopped.startedAt = original.startedAt?.addingTimeInterval(-600)
        stopped.endedAt = original.endedAt?.addingTimeInterval(-300)
        var earlier = WorkNoteComposer.make(HandoffInputs(session: stopped,
            last: LastWords(reply: .init(text: "The stopped turn's exact last words.", at: stopped.endedAt))),
            root: repo.path, state: "ended", filedAs: "started_here").object!
        earlier["ending"] = .object(["kind": .string("limit")])
        _ = try await engine.putWorkNote(root: repo.path, note: .object(earlier))
        var latest = WorkNoteComposer.make(HandoffInputs(session: original), root: repo.path,
            state: "ended", filedAs: "started_here").object!
        latest["ending"] = .object(["kind": .string("finished")])
        _ = try await engine.putWorkNote(root: repo.path, note: .object(latest))
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(preview.text.contains("    last said ("))
        #expect(preview.text.contains("The stopped turn's exact last words."))
    }
    @Test func linkedWorktreeNotesKeepFilesRelativeToTheirLaunchBoundary() async throws {
        let (repo, engine, original) = try await fixture()
        let tree = repo.deletingLastPathComponent().appending(path: "linked")
        #expect(try Run.command("/usr/bin/git", ["-C", repo.path, "worktree", "add", "--detach", tree.path]).status == 0)
        var row = original
        row.projectPath = tree.path
        var tally = FileEditTally(); tally.edits = 1; tally.place = .insideProject
        row.fileEdits = [tree.appending(path: "Sources/Export.swift").path: tally]
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner().run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        #expect(await client.count() == 1)
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code")
        #expect(preview.text.contains("Sources/Export.swift"))
        #expect(preview.startup?.contains("1 files changed") == true)
    }
    @Test func plainLaunchFolderKeepsChangesInItsSubdirectories() async throws {
        let (repo, engine, original) = try await fixture()
        let folder = repo.deletingLastPathComponent().appending(path: "plain")
        var row = original, tally = FileEditTally()
        row.projectPath = folder.path
        tally.edits = 1; tally.place = .insideProject
        for name in ["src", "tests"] {
            let part = folder.appending(path: name)
            try FileManager.default.createDirectory(at: part, withIntermediateDirectories: true)
            row.fileEdits?[part.appending(path: "Example.swift").path] = tally
        }
        let client = RecordingWorkNoteClient(engine)
        await WorkNoteRunner().run(input([row]), client: client, trigger: .launch, labels: MemoryLabels())
        #expect(await client.count() == 1)
        let preview = try await engine.workNotePreview(path: folder.path, actor: "claude-code")
        #expect(preview.text.contains("src/Example.swift") && preview.text.contains("tests/Example.swift"))
    }
    @Test func compressedRolloutUsesTheExistingReaders() async throws {
        let (repo, _, original) = try await fixture()
        var row = original
        row.transcriptPath = repo.appending(path: "compressed.jsonl.zst").path
        try ZstdFixtures.rollout.write(to: URL(fileURLWithPath: row.transcriptPath))
        let gathered = try #require(await HandoffGatherer.gather(session: row, members: [row], git: GitSnapshot()))
        #expect(gathered.last.reply?.text.contains("compressed rollout") == true)
    }
    @Test func diagnosticsRequireObservedEligibleEndsAndClearAfterAWrite() async throws {
        let (_, engine, original) = try await fixture()
        var project = try #require(try await engine.snapshot(path: original.projectPath).project)
        project.workNotes = true
        let now = Date(), since = now.addingTimeInterval(-25 * 3600)
        project.workNotesChangedAt = since.timeIntervalSince1970
        let rows = (0..<3).map { i -> SessionRecord in var row = original; row.sessionId = "ended-\(i)"; return row }
        let empty = MemoryJSON.object(["work_notes": .object(["last_written": .null])])
        #expect(WorkNoteDiagnostics.shouldWarn(project: project, usage: empty, sessions: rows, now: now))
        #expect(!WorkNoteDiagnostics.shouldWarn(project: project, usage: empty, sessions: Array(rows.prefix(2)), now: now))
        let written = MemoryJSON.object(["work_notes": .object(["last_written": .number(now.timeIntervalSince1970)])])
        #expect(!WorkNoteDiagnostics.shouldWarn(project: project, usage: written, sessions: rows, now: now))
        project.workNotesClearedAt = now.timeIntervalSince1970
        #expect(!WorkNoteDiagnostics.shouldWarn(project: project, usage: empty, sessions: rows, now: now))
        var row = original; row.startedAt = now; row.memoryDelivery = .init(toolsListed: true, startupText: true)
        let event = MemoryJSON.object(["operation": .string("session.open"), "actor": .string("codex"), "timestamp": .number(now.timeIntervalSince1970), "detail": .object(["client": .string("codex-tui"), "pickup_tool": .bool(false)])])
        #expect(WorkNoteDiagnostics.missingTool(events: [event], sessions: [row]) == [.codexTerminal])
        #expect(WorkNoteDiagnostics.missingTool(events: [event, event], sessions: [row]).isEmpty)
        #expect(WorkNoteDiagnostics.missingTool(events: [], sessions: [row]).isEmpty)
    }
    @Test func reportCountsPickupDeliveryAndNeverContainsQuotedText() async throws {
        let (repo, engine, original) = try await fixture()
        var prior = original; prior.agent = .claude; prior.sessionId = "previous"; prior.hostSurface = .claudeTerminal
        prior.startedAt = original.startedAt!.addingTimeInterval(-600)
        var picked = original
        picked.memoryDelivery = .init(toolsListed: true, startupText: true, pickupLine: true)
        picked.memoryCalls = [MemoryCall(id: "call", tool: "pickup", at: picked.startedAt, outcome: "stale", returned: ["work_0123456789abcdef"], pickupAgent: "Claude Code", pickupAgeSeconds: 600)]
        let report = try await engine.pilotReport(records: [prior, picked], days: 14)
        let host = report["pickups"]?["by_host"]?.array?.first { $0["surface"] == .string("codexTerminal") }
        #expect(report["pickups"]?["total"] == .number(1))
        #expect(host?["pickup_line_shown"] == .number(1)); #expect(host?["pickup_called"] == .number(1)); #expect(host?["pickup_stale"] == .number(1))
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        #expect(!json.contains("SYNTHETIC_FINAL_REPORT")); #expect(!json.contains(repo.path))
        #expect(report["pickups"]?["by_project"]?.array?.count == 1)
    }

    @Test func correctedCommandCountsSurviveTheWriteRateLimit() async throws {
        let (repo, engine, original) = try await fixture()
        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0.25)
        let now = Date()
        await runner.run(input([original]), client: client, trigger: .launch, now: now, labels: MemoryLabels())
        var updated = original
        updated.commandExecutions = .init(run: 7, failed: 2)
        await runner.run(input([updated]), client: client, trigger: .rescan, now: now, labels: MemoryLabels())
        for _ in 0..<100 {
            if try await engine.workNotePreview(path: repo.path, actor: "claude-code").text.contains("Commands: 7 run, 2 failed."),
               !(await runner.isBusy) { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(try await engine.workNotePreview(path: repo.path, actor: "claude-code").text.contains("Commands: 7 run, 2 failed."))
        #expect(!(await runner.isBusy))
        #expect(await client.count() == 2)
    }

    @Test func partialCommandCountsDoNotRewriteTheSameNoteOnEveryScan() async throws {
        let (_, engine, original) = try await fixture()
        var row = original
        row.transcriptFullyParsed = false
        row.commandExecutions = .init(run: 2, failed: 1)
        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        for _ in 0..<2 { await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels()) }
        #expect(await client.count() == 1)
    }

    @Test func awaySummaryRecapDoesNotAdvanceLastRecordPastSessionEndedAt() async throws {
        let (repo, engine, original) = try await fixture()
        let endedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 300)
        let recapAt = endedAt.addingTimeInterval(180)
        let iso = ISO8601DateFormatter()
        var row = original
        row.agent = .claude
        row.hostSurface = .claudeTerminal
        row.startedAt = endedAt.addingTimeInterval(-60)
        row.endedAt = endedAt
        row.finishedEnding = TurnEnding(kind: .finished, at: endedAt, record: 2)
        let lines: [[String: Any]] = [
            ["type": "user", "timestamp": iso.string(from: endedAt),
             "message": ["role": "user", "content": row.firstPrompt]],
            ["type": "assistant", "timestamp": iso.string(from: endedAt),
             "message": ["role": "assistant", "content": [["type": "text", "text": "SYNTHETIC_FINAL_REPORT: ready for review."]]]],
            ["type": "system", "subtype": "away_summary",
             "content": "Synthetic pause recap written while idle.",
             "timestamp": iso.string(from: recapAt)],
        ]
        try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
            .joined(separator: "\n").appending("\n")
            .write(toFile: row.transcriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: endedAt], ofItemAtPath: row.transcriptPath)

        let directInputs = HandoffInputs(
            session: row, files: [],
            last: LastWords(prompt: .init(text: row.firstPrompt, at: endedAt),
                            reply: .init(text: "SYNTHETIC_FINAL_REPORT: ready for review.", at: endedAt),
                            recap: LiveRecap(text: "Synthetic pause recap written while idle.", at: recapAt)),
            now: recapAt.addingTimeInterval(30)
        )
        let composed = WorkNoteComposer.make(directInputs, root: repo.path, state: "waiting", filedAs: "started_here")
        #expect(composed["last_record"] == .number(endedAt.timeIntervalSince1970))
        #expect(composed["recap"]?["at"] == .number(recapAt.timeIntervalSince1970))
        #expect(composed["recap"]?["text"] == .string("Synthetic pause recap written while idle."))

        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        var live = LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture", cwd: row.projectPath,
                               status: "running", isProcessAlive: true)
        live.turn = LiveTurn(phase: .waiting, since: endedAt)
        var waiting = input([row])
        waiting.live = [live]
        await runner.run(waiting, client: client, trigger: .launch, labels: MemoryLabels())
        let firstNote = try #require(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.first)
        #expect(firstNote["state"] == .string("waiting"))
        #expect(firstNote["last_record"] == .number(endedAt.timeIntervalSince1970))

        var endedRow = row
        let changedPath = repo.appending(path: "changed.swift").path
        endedRow.fileEdits = [changedPath: FileEditTally(edits: 1, changedAt: endedAt, place: .insideProject)]
        await runner.run(input([endedRow]), client: client, trigger: .rescan, labels: MemoryLabels())
        let updatedNote = try #require(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.first)
        #expect(updatedNote["state"] == .string("ended"))
        #expect(updatedNote["last_record"] == .number(endedAt.timeIntervalSince1970))
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code").text
        #expect(preview.contains("changed.swift"))
        #expect(preview.contains("Synthetic pause recap written while idle."))
        let ensured = await runner.ensureNote(endedRow, input: input([endedRow]), client: client)
        #expect(ensured != nil)
    }

    @Test func preExistingRecapInflatedWaitingNoteStillUpdatesAndPassesEnsureNote() async throws {
        let (repo, engine, original) = try await fixture()
        let endedAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 300)
        let recapAt = endedAt.addingTimeInterval(180)
        let iso = ISO8601DateFormatter()

        func makeClaudeSession(id: String, file: String, replyAt: Date = endedAt) throws -> SessionRecord {
            var r = original
            r.sessionId = id
            r.agent = .claude
            r.hostSurface = .claudeTerminal
            r.startedAt = endedAt.addingTimeInterval(-60)
            r.endedAt = endedAt
            r.finishedEnding = TurnEnding(kind: .finished, at: endedAt, record: 2)
            r.transcriptPath = repo.appending(path: file).path
            let lines: [[String: Any]] = [
                ["type": "user", "timestamp": iso.string(from: endedAt),
                 "message": ["role": "user", "content": r.firstPrompt]],
                ["type": "assistant", "timestamp": iso.string(from: replyAt),
                 "message": ["role": "assistant", "content": [["type": "text", "text": "SYNTHETIC_FINAL_REPORT: ready for review."]]]],
                ["type": "system", "subtype": "away_summary",
                 "content": "Legacy pause recap that inflated last_record.",
                 "timestamp": iso.string(from: recapAt)],
            ]
            try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
                .joined(separator: "\n").appending("\n")
                .write(toFile: r.transcriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: endedAt], ofItemAtPath: r.transcriptPath)
            return r
        }

        func seedLegacyWaitingNote(for session: SessionRecord, inflatedLast: Date) async throws {
            let base = WorkNoteComposer.make(HandoffInputs(session: session, files: [], now: inflatedLast.addingTimeInterval(10)),
                                             root: repo.path, state: "waiting", filedAs: "started_here")
            guard case .object(var fields) = base else {
                Issue.record("Expected work note object")
                return
            }
            fields["last_record"] = .number(inflatedLast.timeIntervalSince1970)
            _ = try await engine.putWorkNote(root: repo.path, note: .object(fields))
        }

        // 1. Pre-existing waiting note with `last_record == recapAt > endedAt` updates on rescan and does not loop.
        var row1 = try makeClaudeSession(id: "legacy-recap-1", file: "legacy-1.jsonl")
        try await seedLegacyWaitingNote(for: row1, inflatedLast: recapAt)
        row1.fileEdits = [repo.appending(path: "recovered.swift").path: FileEditTally(edits: 1, changedAt: endedAt, place: .insideProject)]
        row1.commandExecutions = .init(run: 4, failed: 1)

        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        for _ in 0..<2 {
            await runner.run(input([row1]), client: client, trigger: .rescan, labels: MemoryLabels())
        }
        #expect(await client.count() == 1)
        let note1ID = WorkNote.identifier(agent: row1.agent.memoryActor, session: row1.sessionId)
        let updated1 = try #require(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.first { $0["id"] == .string(note1ID) })
        #expect(updated1["state"] == .string("ended"))
        #expect(updated1["last_record"] == .number(recapAt.timeIntervalSince1970))
        let preview = try await engine.workNotePreview(path: repo.path, actor: "claude-code").text
        #expect(preview.contains("recovered.swift"))
        #expect(preview.contains("Commands: 4 run, 1 failed."))

        // 2. `ensureNote` (Continue) settles a pre-existing recap-inflated waiting note to `ended`.
        let row2 = try makeClaudeSession(id: "legacy-recap-2", file: "legacy-2.jsonl")
        try await seedLegacyWaitingNote(for: row2, inflatedLast: recapAt)
        let ensured = await runner.ensureNote(row2, input: input([row2]), client: client)
        #expect(ensured != nil)
        let note2ID = WorkNote.identifier(agent: row2.agent.memoryActor, session: row2.sessionId)
        let updated2 = try #require(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.first { $0["id"] == .string(note2ID) })
        #expect(updated2["state"] == .string("ended"))
        #expect(updated2["last_record"] == .number(recapAt.timeIntervalSince1970))

        // 3. A genuinely stale SessionRecord (where the transcript already holds a newer reply past `endedAt`) must not overwrite the newer note.
        let newerTurnAt = endedAt.addingTimeInterval(60)
        let staleRow = try makeClaudeSession(id: "stale-turn-3", file: "stale-3.jsonl", replyAt: newerTurnAt)
        try await seedLegacyWaitingNote(for: staleRow, inflatedLast: newerTurnAt)
        let beforeCount = await client.count()
        await runner.run(input([staleRow]), client: client, trigger: .rescan, labels: MemoryLabels())
        #expect(await client.count() == beforeCount)
        let note3ID = WorkNote.identifier(agent: staleRow.agent.memoryActor, session: staleRow.sessionId)
        let untouched3 = try #require(try await engine.folderWorkNotes(path: repo.path)["notes"]?.array?.first { $0["id"] == .string(note3ID) })
        #expect(untouched3["state"] == .string("waiting"))
    }

    @Test func workNoteDiagnosticsReportsWriteFailuresWithErrorAndRespectsExclusionAndIsolation() async throws {
        let (repo, engine, row) = try await fixture()
        let home = repo.deletingLastPathComponent().appending(path: "home")
        _ = try await engine.putWorkNote(root: repo.path, note: WorkNoteComposer.make(HandoffInputs(session: row), root: repo.path, state: "ended", filedAs: "started_here"))
        let dbFile = home.appending(path: "Library/Application Support/MemoPierControl/worknotes.sqlite")
        try Data("not a SQLite database".utf8).write(to: dbFile)

        let client = RecordingWorkNoteClient(engine)
        let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        for _ in 0..<3 {
            await runner.run(input([row]), client: client, trigger: .rescan, labels: MemoryLabels())
        }
        let details = await runner.failedRootDetails()
        let failed = try #require(details.first { $0.path == repo.path })
        #expect(failed.failures == 3)
        let expectedError = try #require(failed.error)
        #expect(!expectedError.isEmpty)

        // Immediately (before 24h) Doctor reports the concrete write failure rather than "No work notes have been written".
        let diagnostics = try await engine.workNoteDiagnostics(records: [], runner: runner)
        let item = try #require(diagnostics.first { $0.path == repo.path })
        #expect(item.reason == .writeFailures(count: 3, error: expectedError))

        // Even after 24h with three eligible sessions, `.writeFailures` takes precedence over `.noneWritten`.
        let futureNow = Date().addingTimeInterval(25 * 3600)
        let agedRows = (0..<3).map { i -> SessionRecord in
            var copy = row
            copy.sessionId = "\(row.sessionId)-aged-\(i)"
            copy.endedAt = futureNow.addingTimeInterval(-60 - Double(i))
            return copy
        }
        let after24h = try await engine.workNoteDiagnostics(records: agedRows, now: futureNow, runner: runner)
        let preferred = try #require(after24h.first { $0.path == repo.path })
        #expect(preferred.reason == .writeFailures(count: 3, error: expectedError))
        #expect(after24h.filter { $0.path == repo.path }.count == 1)

        let findings = await DoctorEngine().diagnose(
            inventory: Inventory(), sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(),
            environment: [:], autoBench: false, memoryClient: engine, workNoteRunner: runner
        )
        let finding = try #require(findings.first { $0.id.hasPrefix("memory.worknotes.") && $0.paths == [repo.path] })
        #expect(finding.title == "Work notes could not be written in \(repo.lastPathComponent)")
        #expect(finding.detail.contains("3 times in a row"))
        #expect(finding.detail.contains(expectedError))
        #expect(!finding.detail.contains("24 hours"))

        // Isolated custom-home clients do not inherit `WorkNoteRunner.shared` when no runner is injected.
        let isolated = try await engine.workNoteDiagnostics(records: [])
        #expect(isolated.isEmpty)

        // Excluding the root suppresses stale write-failure diagnostics.
        try ProjectManager(locations: Locations(home: home)).excludeWorkNotes(root: repo.path, excluded: true)
        #expect(try await engine.workNoteDiagnostics(records: [], runner: runner).isEmpty)
    }
}

@Suite(.sandboxedWrites, .serialized)
struct WorkNoteFreshnessTests {
    struct Fixture {
        let root: URL
        init(root: URL = TestSandbox.tempDirectory("turn-end-index")) { self.root = root }
        var codex: URL { root.appending(path: "codex") }
        var claude: URL { root.appending(path: "claude/projects") }
        var antigravity: URL { root.appending(path: "gemini/antigravity-cli") }
        var cache: URL { root.appending(path: "cache") }
        func indexer() -> SessionIndexer {
            TestSandbox.sessionIndexer(cacheDirectory: cache, claudeProjectsRoot: claude,
                codexHome: codex, antigravityRoots: [antigravity], audit: .off)
        }
        func write(_ agent: AgentKind, id: String, turn: Int, at: Date) throws -> SessionIndexer.WorkNoteSource {
            let text = "Controlled turn \(turn)"
            let timestamp = at.ISO8601Format(.init(includingFractionalSeconds: true))
            let file: URL
            if agent == .antigravity {
                file = antigravity.appending(path: "conversations/\(id).db")
                var reply = ProtoWriter(); reply.message(20) { $0.string(1, "Report \(turn)") }
                if turn == 2, FileManager.default.fileExists(atPath: file.path) {
                    let prompt = AntigravityFixture.userInput(text)
                    let start = AntigravityFixture.stepMetadata(created: at.addingTimeInterval(-1), tool: nil)
                    let end = AntigravityFixture.stepMetadata(created: at, tool: nil)
                    let request = AntigravityFixture.generation(.init(input: 100, output: 10, cacheRead: 0))
                    try AntigravityFixture.exec(file, """
                        INSERT INTO steps (idx, step_type, status, metadata, step_payload) VALUES
                        (2, 14, 3, X'\(start.hex)', X'\(prompt.hex)'), (3, 15, 3, X'\(end.hex)', X'\(reply.hex)');
                        INSERT INTO gen_metadata VALUES (1, X'\(request.hex)', \(request.bytes.count));
                        """)
                } else {
                    try? FileManager.default.removeItem(at: file)
                    try AntigravityFixture.conversation(id, in: antigravity,
                        requests: [.init(input: 100, output: 10, cacheRead: 0)], prompt: text,
                        workspace: root.path, created: at.addingTimeInterval(-10))
                    try AntigravityFixture.exec(file, "UPDATE steps SET step_payload=X'\(reply.hex)' WHERE step_type=15")
                }
                try AntigravityFixture.summaries(in: antigravity, [.init(id: id, title: text, modified: at, workspace: root.path)])
            } else {
                if agent == .claude { file = claude.appending(path: "fixture/\(id).jsonl") }
                else {
                    let parts = QuotaReader.gregorianCalendar.dateComponents([.year, .month, .day], from: at)
                    file = codex.appending(path: String(format: "sessions/%04d/%02d/%02d/rollout-%@.jsonl", parts.year!, parts.month!, parts.day!, id))
                }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                let lines: [[String: Any]]
                if agent == .claude {
                    lines = [
                        ["type": "user", "entrypoint": "cli", "sessionId": id, "cwd": root.path, "timestamp": timestamp,
                         "message": ["role": "user", "content": text]],
                        ["type": "assistant", "sessionId": id, "cwd": root.path, "timestamp": timestamp,
                         "message": ["role": "assistant", "content": [["type": "text", "text": "Report \(turn)"]], "stop_reason": "end_turn"]]
                    ]
                } else {
                    lines = [
                        ["type": "session_meta", "timestamp": timestamp, "payload": ["id": id, "originator": "codex-tui", "cwd": root.path, "timestamp": timestamp]],
                        ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "user_message", "message": text]],
                        ["type": "response_item", "timestamp": timestamp, "payload": ["type": "message", "role": "assistant", "phase": "final_answer", "content": [["type": "output_text", "text": "Report \(turn)"]]]],
                        ["type": "event_msg", "timestamp": timestamp, "payload": ["type": "task_complete", "last_agent_message": "Report \(turn)"]]
                    ]
                }
                let appending = turn == 2 && FileManager.default.fileExists(atPath: file.path)
                let records = appending && agent == .codex ? Array(lines.dropFirst()) : lines
                let bytes = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n") + "\n"
                if appending {
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    try handle.seekToEnd(); try handle.write(contentsOf: Data(bytes.utf8))
                } else { try bytes.write(to: file, atomically: true, encoding: .utf8) }
                try FileManager.default.setAttributes([.modificationDate: at], ofItemAtPath: file.path)
            }
            return .init(agent: agent, sessionID: id, path: file.path)
        }
    }

    @Test(arguments: [AgentKind.claude, .codex, .antigravity])
    func fiveControlledTurnsRefreshNewAndExistingSessionsWithoutAScan(_ agent: AgentKind) async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), baseTime = Date().addingTimeInterval(-100)
        var index = SessionIndex()
        index.indexedAt = baseTime.addingTimeInterval(-1000)
        let firstID = UUID().uuidString
        for turn in 1...5 {
            let id = turn <= 2 ? firstID : UUID().uuidString
            let at = baseTime.addingTimeInterval(Double(turn) * 10)
            let source = try fixture.write(agent, id: id, turn: turn, at: at)
            let pass = try #require(await indexer.refreshWorkNotes([source], previous: index))
            let record = try #require(pass.index.record(id: source.id))
            #expect(record.firstPrompt == "Controlled turn \(turn == 2 ? 1 : turn)")
            #expect(record.projectPath == fixture.root.path)
            #expect(MemoryPickups.ordinary(record))
            #expect(abs((record.endedAt ?? .distantPast).timeIntervalSince(at)) < 1)
            #expect(pass.refreshedWorkNoteIDs == [source.id])
            #expect(pass.index.sessions.count == max(1, turn - 1))
            #expect(pass.index.indexedAt == index.indexedAt, "A targeted read must not advance whole-scan coverage")
            index = pass.index
        }
        let cache = fixture.cache.appending(path: SessionIndexer.cacheFileName)
        let before = try Data(contentsOf: cache)
        let stamp = try cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        #expect(await indexer.refreshWorkNotes([], previous: index, includeRecent: true) == nil)
        #expect(try Data(contentsOf: cache) == before)
        #expect(try cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == stamp)
    }

    @Test(arguments: [AgentKind.claude, .codex, .antigravity])
    func twoMinutePollDiscoversAShortRunAbsentFromTheLaunchIndex(_ agent: AgentKind) async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), at = Date().addingTimeInterval(-20)
        let source = try fixture.write(agent, id: UUID().uuidString, turn: 1, at: at)
        let pass = try #require(await indexer.refreshWorkNotes([], previous: SessionIndex(), includeRecent: true))
        #expect(pass.index.record(id: source.id)?.firstPrompt == "Controlled turn 1")
        #expect(pass.reindexed == 1)
        #expect(await indexer.refreshWorkNotes([], previous: pass.index, includeRecent: true) == nil)
    }

    @Test(arguments: [AgentKind.claude, .codex, .antigravity])
    func discoverySettlesOrphanFingerprintsWithoutRetry(_ agent: AgentKind) async throws {
        let fixture = Fixture(), at = Date().addingTimeInterval(-20)
        let source = try fixture.write(agent, id: UUID().uuidString, turn: 1, at: at)
        let original = try #require(await fixture.indexer().refreshWorkNotes([source], previous: SessionIndex()))
        var orphan = original.index
        orphan.sessions = []
        let indexer = fixture.indexer()
        #expect(await indexer.refreshWorkNotes([], previous: orphan, includeRecent: true) == nil)
        let explicit = try #require(await indexer.refreshWorkNotes([source], previous: orphan))
        #expect(explicit.retryWorkNoteSources.map(\.id) == [source.id])
        let retry = try #require(await indexer.refreshWorkNotes([source], previous: orphan, retrying: [source.id]))
        #expect(retry.retryWorkNoteSources.isEmpty)
        #expect(retry.refreshedWorkNoteIDs == [source.id])
    }

    @Test func stableEmptyDiscoverySettlesButExplicitEndGetsOneRetry() async throws {
        let fixture = Fixture(), id = UUID().uuidString
        let source = try fixture.write(.claude, id: id, turn: 1, at: Date().addingTimeInterval(-20))
        try Data().write(to: URL(fileURLWithPath: source.path))
        let indexer = fixture.indexer()
        #expect(await indexer.refreshWorkNotes([], previous: SessionIndex(), includeRecent: true) == nil)
        let explicit = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        #expect(explicit.retryWorkNoteSources.map(\.id) == [source.id])
        let retry = try #require(await indexer.refreshWorkNotes([source], previous: explicit.index, retrying: [source.id]))
        #expect(retry.retryWorkNoteSources.isEmpty)
        #expect(retry.refreshedWorkNoteIDs == [source.id])
        // A later final flush is still discovered; settling an empty read never hides new bytes.
        _ = try fixture.write(.claude, id: id, turn: 1, at: Date())
        let recovered = try #require(await indexer.refreshWorkNotes([], previous: retry.index, includeRecent: true))
        #expect(recovered.index.record(id: source.id)?.firstPrompt == "Controlled turn 1")
    }

    @Test func liveEndFindsTheRolloutCodexArchivedAndCompressedAfterObservation() async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), id = "0199a6f0-0000-7000-8000-00000000c0de"
        let source = try fixture.write(.codex, id: id, turn: 1, at: Date())
        let original = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        let dayFile = URL(fileURLWithPath: source.path)
        let archive = fixture.codex.appending(path: "archived_sessions")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let compressed = archive.appending(path: dayFile.lastPathComponent + ".zst")
        try ZstdFixtures.rollout.write(to: compressed)
        try FileManager.default.removeItem(at: dayFile)

        let pass = try #require(await indexer.refreshWorkNotes([source], previous: original.index))
        #expect(pass.retryWorkNoteSources.isEmpty)
        #expect(pass.refreshedWorkNoteIDs == [source.id])
        #expect(pass.index.record(id: source.id)?.transcriptPath == compressed.path)
        #expect(pass.index.fileFingerprints[source.path] == nil)
    }

    @Test func turnEndRefreshResolvesNewAndReassignedCodexProjects() async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), id = UUID().uuidString
        let now = Date()
        let source = try fixture.write(.codex, id: id, turn: 1, at: now.addingTimeInterval(-30))
        let settings = fixture.codex.appending(path: ".codex-global-state.json")
        try JSONSerialization.data(withJSONObject: ["projectless-thread-ids": [id]]).write(to: settings)
        let first = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        #expect(first.index.record(id: source.id)?.effectiveProjectAssociation.location == .noProject)

        let project = fixture.root.appending(path: "assigned").path
        try JSONSerialization.data(withJSONObject: [
            "thread-project-assignments": [id: ["projectKind": "local", "projectId": "fixture"]],
            "local-projects": ["fixture": ["id": "fixture", "rootPaths": [project]]]
        ]).write(to: settings)
        _ = try fixture.write(.codex, id: id, turn: 2, at: now)
        let second = try #require(await indexer.refreshWorkNotes([source], previous: first.index))
        #expect(second.index.record(id: source.id)?.effectiveProjectAssociation.location == .folder(ProjectAssembler.normalize(project)))
        #expect(second.index.record(id: source.id)?.projectPath == fixture.root.path)
    }

    @Test func newBuildReclassifiesCachedWorkDesktopThreadForHandoffs() async throws {
        let fixture = Fixture(), id = UUID().uuidString
        let source = try fixture.write(.codex, id: id, turn: 1, at: Date())
        let file = URL(fileURLWithPath: source.path)
        let rollout = try String(contentsOf: file, encoding: .utf8)
        try rollout.replacingOccurrences(of: "codex-tui", with: "codex_work_desktop").write(to: file, atomically: true, encoding: .utf8)
        let old = try #require(await fixture.indexer().refreshWorkNotes([source], previous: SessionIndex()))
        var cache = old.index
        cache.builtBy = "previous-build"
        cache.sessions[0].hostSurface = .unknown
        try JSONEncoder().encode(cache).write(to: fixture.cache.appending(path: SessionIndexer.cacheFileName))
        let rescanned = await fixture.indexer().pass(previous: SessionIndex(), historyDays: 90) { _ in }
        let record = try #require(rescanned.index.record(id: source.id))
        #expect(rescanned.refusedCache == .otherBuild)
        #expect(record.hostSurface == .codexDesktop && record.hostSurfaceRaw == "codex_work_desktop")
        #expect(WorkNoteRunner.eligible(record, labels: MemoryLabels()))
    }

    @Test func turnEndRefreshCountsNewlySeenCodexChildren() async throws {
        let fixture = Fixture(), id = UUID().uuidString, now = Date()
        let source = try fixture.write(.codex, id: id, turn: 1, at: now)
        let file = URL(fileURLWithPath: source.path)
        let rollout = try String(contentsOf: file, encoding: .utf8)
        try rollout.replacingOccurrences(of: #""codex-tui""#, with: #""codex-tui","parent_thread_id":"parent""#)
            .write(to: file, atomically: true, encoding: .utf8)
        let pass = try #require(await fixture.indexer().refreshWorkNotes([source], previous: SessionIndex()))
        let coverage = try #require(pass.index.coverage[.codex])
        #expect(coverage.childFilesIndexed == 1 && coverage.childFilesSeen == 1)
        #expect(coverage.filesSeen == 1)
    }

    @Test func targetedRefreshLeavesUnseenRetainedSourcesOutOfCoverage() async throws {
        let fixture = Fixture(), now = Date()
        let retained = try fixture.write(.claude, id: UUID().uuidString, turn: 1, at: now)
        let other = try fixture.write(.codex, id: UUID().uuidString, turn: 1, at: now)
        let initial = try #require(await fixture.indexer().refreshWorkNotes([retained, other], previous: SessionIndex()))
        var partial = initial.index
        for agent in [AgentKind.claude, .codex] {
            partial.coverage[agent]?.sourceListingIncomplete = true
            partial.coverage[agent]?.filesSeen = 0
        }
        let added = try fixture.write(.claude, id: UUID().uuidString, turn: 1, at: now)
        let pass = try #require(await fixture.indexer().refreshWorkNotes([added], previous: partial))
        #expect(pass.index.coverage[.claude]?.filesSeen == 1)
        #expect(pass.index.coverage[.claude]?.filesIndexed == 2)
        #expect(pass.index.coverage[.codex] == partial.coverage[.codex])
    }

    @Test func turnEndRefreshKeepsAntigravityPlaygroundsProjectless() async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), id = UUID().uuidString
        let playground = fixture.antigravity.appending(path: "playground/example").path
        let file = try AntigravityFixture.conversation(id, in: fixture.antigravity,
            requests: [.init(input: 100, output: 10, cacheRead: 0)], workspace: playground)
        let source = SessionIndexer.WorkNoteSource(agent: .antigravity, sessionID: id, path: file.path)
        let pass = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        let record = try #require(pass.index.record(id: source.id))
        #expect(record.projectPath == playground)
        #expect(record.effectiveProjectAssociation.location == .noProject)
    }

    @Test func recentDiscoveryKeepsNewestAcrossAgentsBeforeCapping() throws {
        let fixture = Fixture(), now = Date()
        var newestCodex: String?
        for i in 0..<32 {
            _ = try fixture.write(.claude, id: UUID().uuidString, turn: 1, at: now.addingTimeInterval(-300 - Double(i)))
            _ = try fixture.write(.antigravity, id: UUID().uuidString, turn: 1, at: now.addingTimeInterval(-200 - Double(i)))
            newestCodex = try fixture.write(.codex, id: UUID().uuidString, turn: 1, at: now.addingTimeInterval(-32 + Double(i))).id
        }
        let sources = SessionIndexer.recentWorkNoteSources(claude: fixture.claude, codex: fixture.codex,
            antigravity: [fixture.antigravity], since: now.addingTimeInterval(-3600), now: now)
        #expect(sources.count == 64)
        #expect(sources.first?.id == newestCodex)
        #expect(sources.filter { $0.agent == .codex }.count == 32)
        #expect(sources.filter { $0.agent == .claude }.isEmpty)
        #expect(sources.filter { $0.agent == .antigravity }.allSatisfy { $0.antigravitySummary != nil })
        let ties: [SessionIndexer.WorkNoteSource] = [
            .init(agent: .codex, sessionID: "b", path: "/b", modifiedAt: now),
            .init(agent: .codex, sessionID: "a", path: "/a", modifiedAt: now)]
        #expect(SessionIndexer.newestWorkNoteSources(ties, limit: 1).first?.sessionID == "a")
    }

    @Test(arguments: [AgentKind.codex, .antigravity])
    func unchangedPrefetchedMetadataDoesNotNeedAnotherDatabaseRead(_ agent: AgentKind) async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), now = Date()
        let source = try fixture.write(agent, id: UUID().uuidString, turn: 1, at: now.addingTimeInterval(-10))
        let database: URL
        if agent == .codex {
            database = fixture.codex.appending(path: "state_5.sqlite")
            try AntigravityFixture.exec(database, """
                CREATE TABLE threads (id TEXT, rollout_path TEXT, created_at INTEGER, updated_at INTEGER, cwd TEXT, title TEXT);
                INSERT INTO threads VALUES ('\(source.sessionID)', '\(source.path)', \(Int(now.timeIntervalSince1970 - 10)),
                    \(Int(now.timeIntervalSince1970)), '\(fixture.root.path)', 'Prefetched title');
                """)
        } else { database = fixture.antigravity.appending(path: "conversation_summaries.db") }
        let first = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        let prefetched = try #require(SessionIndexer.recentWorkNoteSources(claude: fixture.claude, codex: fixture.codex,
            antigravity: [fixture.antigravity], since: now.addingTimeInterval(-3600), now: now).first)
        #expect(agent == .codex ? prefetched.codexThread != nil : prefetched.antigravitySummary != nil)
        // If the unchanged path queries SQLite again it loses the prefetched state fingerprint,
        // reparses, and this regression fails. No permanent instrumentation in the hot path.
        try FileManager.default.removeItem(at: database)
        let pass = try #require(await indexer.refreshWorkNotes([prefetched], previous: first.index, retrying: [source.id]))
        #expect(pass.reindexed == 0)
        #expect(pass.retryWorkNoteSources.isEmpty)
        #expect(pass.refreshedWorkNoteIDs == [source.id])
    }

    @Test(arguments: [AgentKind.claude, .codex, .antigravity])
    func unchangedLiveEndRetriesOnceButUnchangedDiscoveryNeverWrites(_ agent: AgentKind) async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), now = Date()
        let source = try fixture.write(agent, id: UUID().uuidString, turn: 1, at: now.addingTimeInterval(-30))
        let first = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        let waiting = try #require(await indexer.refreshWorkNotes([source], previous: first.index))
        #expect(waiting.refreshedWorkNoteIDs.isEmpty)
        #expect(waiting.retryWorkNoteSources.map(\.id) == [source.id])
        let settled = try #require(await indexer.refreshWorkNotes(waiting.retryWorkNoteSources, previous: waiting.index, retrying: [source.id]))
        #expect(settled.refreshedWorkNoteIDs == [source.id])
        #expect(settled.retryWorkNoteSources.isEmpty)
        #expect(settled.reindexed == 0)
        let added = try fixture.write(agent, id: UUID().uuidString, turn: 1, at: now.addingTimeInterval(-1))
        let discovered = try #require(await indexer.refreshWorkNotes([], previous: settled.index, includeRecent: true))
        #expect(discovered.refreshedWorkNoteIDs == [added.id], "onlySessions excludes the unchanged discovery")
    }

    @MainActor @Test func secondTurnFlushArrivingAfterLiveEndIsReadOnTheBoundedRetry() async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), id = UUID().uuidString
        let preferences = Preferences(defaults: TestDefaults.make("delayed-second-turn"))
        preferences.autoRefreshOnFileChange = false
        let model = AppModel(preferences: preferences, sessionIndexer: indexer)
        let manager = ProjectManager(locations: Locations(home: try #require(FS.applicationSupportOverride).appending(path: "memory-home")))
        try manager.setGlobalWorkNotes(true)
        model.startWriter(manager)
        defer { model.recordOrderlyExit() }
        let source = try fixture.write(.codex, id: id, turn: 1, at: Date().addingTimeInterval(-30))
        let first = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        _ = await model.publishSessionIndex(first.index, revision: first.revision)
        var live = LiveSession(agent: .codex, sessionId: id, name: "Fixture", cwd: fixture.root.path,
            status: "running", transcriptPath: source.path, isProcessAlive: true)
        live.turn = LiveTurn(phase: .working, since: Date().addingTimeInterval(-10))
        var snapshot = RuntimeSnapshot(); snapshot.liveSessions = [live]
        model.applyRuntime(snapshot)
        live.turn = LiveTurn(phase: .ready, since: Date()); snapshot.liveSessions = [live]
        model.applyRuntime(snapshot)
        try await Task.sleep(for: .milliseconds(250))
        #expect(model.workNoteRefreshTask != nil)
        #expect(model.workNoteInput().refreshing.contains(source.id))
        _ = try fixture.write(.codex, id: id, turn: 2, at: Date())
        await model.workNoteRefreshTask?.value
        #expect((model.sessions.record(id: source.id)?.endedAt ?? .distantPast) > (first.index.record(id: source.id)?.endedAt ?? .distantPast))
        #expect(!model.workNoteInput().refreshing.contains(source.id))
    }

    @MainActor @Test func eachLiveEndGetsItsOwnRetryWhileAnotherSourceKeepsTheQueueAlive() async throws {
        let fixture = Fixture(), indexer = fixture.indexer(), id = UUID().uuidString
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("repeat-live-end")), sessionIndexer: indexer)
        let manager = ProjectManager(locations: Locations(home: try #require(FS.applicationSupportOverride).appending(path: "memory-home")))
        try manager.setGlobalWorkNotes(true); model.startWriter(manager)
        defer { model.recordOrderlyExit() }
        let source = try fixture.write(.codex, id: id, turn: 1, at: Date().addingTimeInterval(-30))
        let first = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        _ = await model.publishSessionIndex(first.index, revision: first.revision)
        var live = LiveSession(agent: .codex, sessionId: id, name: "Fixture", cwd: fixture.root.path,
            status: "running", transcriptPath: source.path, isProcessAlive: true)
        live.turn = LiveTurn(phase: .working, since: Date())
        var missing = live; missing.sessionId = "missing"; missing.transcriptPath = fixture.root.appending(path: "missing.jsonl").path
        var snapshot = RuntimeSnapshot(); snapshot.liveSessions = [live, missing]
        model.applyRuntime(snapshot); model.applyRuntime(RuntimeSnapshot())
        // The first unchanged end settles on its retry, while the missing source keeps the
        // same task alive for its second retry. A new end must not inherit the old attempt.
        let deadline = Date().addingTimeInterval(10)
        while model.workNoteInput().refreshing.contains(source.id), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(!model.workNoteInput().refreshing.contains(source.id))
        try #require(model.workNoteRefreshTask != nil)
        snapshot.liveSessions = [live]
        model.applyRuntime(snapshot); model.applyRuntime(RuntimeSnapshot())
        try await Task.sleep(for: .milliseconds(2250))
        #expect(model.workNoteInput().refreshing.contains(source.id), "The new end still awaits its own flush retry")
        _ = try fixture.write(.codex, id: id, turn: 2, at: Date())
        await model.workNoteRefreshTask?.value
        #expect((model.sessions.record(id: source.id)?.endedAt ?? .distantPast) > (first.index.record(id: source.id)?.endedAt ?? .distantPast))
        #expect(!model.workNoteInput().refreshing.contains(source.id))
    }

    @MainActor @Test func workNoteSettingImmediatelyClearsPendingRefreshAndPublishesRevision() async throws {
        let fixture = Fixture(), model = AppModel(preferences: Preferences(defaults: TestDefaults.make("notes-toggle")), sessionIndexer: fixture.indexer())
        let manager = ProjectManager(locations: Locations(home: try #require(FS.applicationSupportOverride).appending(path: "memory-home")))
        try manager.setGlobalWorkNotes(true); model.startWriter(manager)
        defer { model.recordOrderlyExit() }
        var live = LiveSession(agent: .codex, sessionId: "missing", name: "Missing", cwd: fixture.root.path,
            status: "running", transcriptPath: fixture.root.appending(path: "missing.jsonl").path, isProcessAlive: true)
        live.turn = LiveTurn(phase: .working, since: Date())
        var snapshot = RuntimeSnapshot(); snapshot.liveSessions = [live]
        model.applyRuntime(snapshot); model.applyRuntime(RuntimeSnapshot())
        #expect(!model.workNoteInput().refreshing.isEmpty)
        let revision = model.memoryRevision
        model.workNotesSettingChanged(enabled: false)
        #expect(!model.notesEnabledForQuit)
        #expect(model.workNoteInput().refreshing.isEmpty)
        #expect(model.workNoteRefreshTask == nil)
        #expect(model.memoryRevision == revision + 1)
        model.workNotesSettingChanged(enabled: true)
        #expect(model.notesEnabledForQuit)
        #expect(model.memoryRevision == revision + 2)
        model.queueRecentWorkNoteRefresh()
        let restarted = model.workNoteRefreshTask
        await restarted?.value
        #expect(model.workNoteInput().refreshing.isEmpty)
        #expect(model.workNoteRefreshTask == nil)
    }

    @Test func duplicateIdleProcessesAndWaitingTurnsDoNotLookFinished() {
        var working = LiveSession(agent: .codex, sessionId: "fixture", name: "Fixture", cwd: "/fixture",
            status: "running", transcriptPath: "/fixture/rollout.jsonl", isProcessAlive: true)
        working.turn = LiveTurn(phase: .working, since: Date())
        var ready = working; ready.turn = LiveTurn(phase: .ready, since: Date())
        #expect(SessionIndexer.endedWorkNoteSources(previous: [working], current: [ready, working]).isEmpty)
        #expect(SessionIndexer.endedWorkNoteSources(previous: [working], current: [ready]).map(\.sessionID) == ["fixture"])
        #expect(SessionIndexer.endedWorkNoteSources(previous: [working], current: []).map(\.sessionID) == ["fixture"])
        #expect(SessionIndexer.endedWorkNoteSources(previous: [ready], current: [ready]).isEmpty)
    }

    @Test func pendingRefreshCannotWriteOrLaunchThePreviousTurn() async throws {
        let (_, engine, original) = try await WorkNoteTests().fixture()
        let client = RecordingWorkNoteClient(engine), runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
        var record = original
        record.finishedEnding = TurnEnding(kind: .finished, at: record.endedAt, record: 2)
        var input = WorkNoteTests().input([record]); input.refreshing = [record.id]
        await runner.run(input, client: client, trigger: .turnEnd, labels: MemoryLabels())
        #expect(await client.count() == 0)
        #expect(await runner.ensureNote(record, input: input, client: client, labels: MemoryLabels()) == nil)
    }

    @MainActor @Test func runtimeTurnEndRefreshesWithFileChangeRefreshOff() async throws {
        let fixture = Fixture(), id = UUID().uuidString
        let defaults = TestDefaults.make("turn-end-refresh-off")
        let preferences = Preferences(defaults: defaults)
        preferences.autoRefreshOnFileChange = false
        let model = AppModel(preferences: preferences, sessionIndexer: fixture.indexer())
        let manager = ProjectManager(locations: Locations(home: try #require(FS.applicationSupportOverride).appending(path: "memory-home")))
        try manager.setGlobalWorkNotes(true)
        model.startWriter(manager)
        defer { model.recordOrderlyExit() }
        // A full failed batch must not reject or leave the 66th source unsuppressed.
        let missing = (0..<65).map { offset -> LiveSession in
            var item = LiveSession(agent: .codex, sessionId: "missing-\(offset)", name: "Missing", cwd: fixture.root.path,
                status: "running", transcriptPath: fixture.root.appending(path: "missing-\(offset).jsonl").path, isProcessAlive: true)
            item.turn = LiveTurn(phase: .working, since: Date())
            return item
        }
        var busy = RuntimeSnapshot(); busy.liveSessions = missing
        model.applyRuntime(busy)
        model.applyRuntime(RuntimeSnapshot())
        let source = try fixture.write(.codex, id: id, turn: 1, at: Date().addingTimeInterval(-10))
        var live = LiveSession(agent: .codex, sessionId: id, name: "Fixture", cwd: fixture.root.path,
            status: "running", transcriptPath: source.path, isProcessAlive: true)
        live.turn = LiveTurn(phase: .working, since: Date().addingTimeInterval(-20))
        var snapshot = RuntimeSnapshot(); snapshot.liveSessions = [live]
        model.applyRuntime(snapshot)
        live.turn = LiveTurn(phase: .ready, since: Date())
        snapshot.liveSessions = [live]
        model.applyRuntime(snapshot)
        await model.workNoteRefreshTask?.value
        #expect(model.sessions.record(id: source.id)?.firstPrompt == "Controlled turn 1")
        #expect(!model.workNoteInput().refreshing.contains(source.id))
        #expect(model.workNoteInput().refreshing.count == 65)
        #expect(!preferences.autoRefreshOnFileChange)
    }
    @Test func failedShortRunDiscoveryReturnsItsIdentityForRetry() async throws {
        let fixture = Fixture(), indexer = fixture.indexer()
        let source = try fixture.write(.antigravity, id: UUID().uuidString, turn: 1, at: Date())
        let file = URL(fileURLWithPath: source.path), bytes = try Data(contentsOf: file)
        try Data("not a database".utf8).write(to: file)
        let failed = try #require(await indexer.refreshWorkNotes([], previous: SessionIndex(), includeRecent: true))
        #expect(failed.retryWorkNoteSources.map(\.id) == [source.id])
        #expect(failed.refreshedWorkNoteIDs.isEmpty)
        try bytes.write(to: file)
        let recovered = try #require(await indexer.refreshWorkNotes(failed.retryWorkNoteSources, previous: failed.index))
        #expect(recovered.refreshedWorkNoteIDs == [source.id])
        #expect(recovered.retryWorkNoteSources.isEmpty)
        // An index accepted by the actor but not published by the caller must be recoverable
        // without another parse or a whole scan.
        let republished = try #require(await indexer.refreshWorkNotes([source], previous: SessionIndex()))
        #expect(republished.index.record(id: source.id)?.firstPrompt == "Controlled turn 1")
        #expect(republished.reindexed == 0 && republished.revision == recovered.revision)
    }

    @Test func waitingDuplicateKeepsTheNoteWaitingRegardlessOfProcessOrder() async throws {
        for reversed in [false, true] {
            let (repo, client, row) = try await WorkNoteTests().fixture()
            var waiting = LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Waiting", cwd: repo.path,
                status: "running", isProcessAlive: true)
            waiting.turn = LiveTurn(phase: .waiting, since: Date())
            var ready = waiting; ready.turn = LiveTurn(phase: .ready, since: Date())
            var input = WorkNoteTests().input([row]); input.live = reversed ? [ready, waiting] : [waiting, ready]
            let runner = WorkNoteRunner(quietSeconds: 0, minimumInterval: 0)
            await runner.run(input, client: client, trigger: .turnEnd, labels: MemoryLabels())
            #expect(try await client.folderWorkNotes(path: repo.path)["notes"]?.array?.first?["state"]?.string == "waiting")
        }
    }

    /// Opt-in wall-clock qualification. Production quiet/rate-limit values, synthetic vendor files,
    /// real parser -> writer -> engine pickup; this is deliberately not a native-host claim.
    @Test func controlledEndToEndTimingQualification() async throws {
        guard let output = ProcessInfo.processInfo.environment["HERDWAY_WORKNOTE_TIMING_RECEIPT"] else { return }
        struct Sample: Codable {
            var agent: String; var turn: Int; var visibilitySeconds: Double
            var writerSeconds: Double; var totalSeconds: Double; var exactReport: Bool
        }
        struct Idle: Codable { var wallSeconds: Double; var cpuSeconds: Double; var percentOfCore: Double }
        struct Receipt: Codable {
            var scope = "Synthetic vendor records; production 20s quiet and 60s minimum interval. Not native host timing."
            var quietSeconds = 20; var minimumInterval = 60
            var samples: [Sample]; var idleBefore: Idle; var idleAfter: Idle
        }
        func cpu() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        let temporary = TestSandbox.workNotesRoot.appending(path: UUID().uuidString)
        let fixture = Fixture(root: temporary.appending(path: "project")), indexer = fixture.indexer()
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let manager = ProjectManager(locations: Locations(home: temporary.appending(path: "home")))
        try manager.setGlobalWorkNotes(true)
        let client = ProjectMemoryClient(home: temporary.appending(path: "home"), helper: "/fixture/memopier")
        _ = try #require(await client.workNoteTargets(paths: [fixture.root.path])[fixture.root.path])
        let runner = WorkNoteRunner()
        var index = SessionIndex()
        func idle(_ index: SessionIndex) async throws -> Idle {
            let begin = Date(), used = cpu()
            // One bounded check per window is stricter than the production two-minute cadence.
            _ = await indexer.refreshWorkNotes([], previous: index, includeRecent: true)
            try await Task.sleep(for: .seconds(60))
            let seconds = Date().timeIntervalSince(begin), consumed = cpu() - used
            return Idle(wallSeconds: seconds, cpuSeconds: consumed, percentOfCore: consumed / seconds * 100)
        }
        let before = try await idle(index)
        let agents: [AgentKind] = [.claude, .codex, .antigravity]
        let initialIDs = Dictionary(uniqueKeysWithValues: agents.map { ($0, UUID().uuidString) })
        var samples: [Sample] = []
        for turn in 1...5 {
            let ended = Date()
            var sources: [SessionIndexer.WorkNoteSource] = []
            for agent in agents {
                sources.append(try fixture.write(agent, id: turn <= 2 ? initialIDs[agent]! : UUID().uuidString, turn: turn, at: ended))
            }
            let pass = try #require(await indexer.refreshWorkNotes(sources, previous: index))
            index = pass.index
            for source in sources {
                let record = try #require(index.record(id: source.id))
                try #require(WorkNoteRunner.eligible(record, labels: MemoryLabels()), "Controlled vendor record must be ordinarily eligible")
            }
            let visible = Date()
            let input = WorkNoteRunInput(records: index.sessions, roots: Dictionary(uniqueKeysWithValues: index.sessions.map { ($0.id, $0.id) }), git: GitSnapshot())
            await runner.run(input, client: client, trigger: .turnEnd, labels: MemoryLabels())
            var unread = Set(agents)
            let deadline = ended.addingTimeInterval(turn == 2 ? 90 : 60)
            while !unread.isEmpty, Date() < deadline {
                for source in sources where unread.contains(source.agent) {
                    let note = WorkNote.identifier(agent: source.agent.memoryActor, session: source.sessionID)
                    let actor = source.agent == .codex ? "claude-code" : "codex"
                    let text = try manager.showWorkNote(root: fixture.root.path, note: note, actor: actor)
                    let selected = text.components(separatedBy: "Earlier sessions here, newest first:").first ?? text
                    guard selected.contains("Report \(turn)"), !selected.contains("Report \(turn - 1)") else { continue }
                    let read = Date()
                    samples.append(Sample(agent: source.agent.rawValue, turn: turn,
                        visibilitySeconds: visible.timeIntervalSince(ended), writerSeconds: read.timeIntervalSince(visible),
                        totalSeconds: read.timeIntervalSince(ended), exactReport: true))
                    unread.remove(source.agent)
                }
                if !unread.isEmpty { try await Task.sleep(for: .milliseconds(200)) }
            }
            for agent in unread {
                samples.append(Sample(agent: agent.rawValue, turn: turn, visibilitySeconds: visible.timeIntervalSince(ended),
                    writerSeconds: Date().timeIntervalSince(visible), totalSeconds: Date().timeIntervalSince(ended), exactReport: false))
            }
            #expect(unread.isEmpty, "Every current report must be readable inside the first/second-turn target")
        }
        let after = try await idle(index)
        let receipt = Receipt(samples: samples, idleBefore: before, idleAfter: after)
        let url = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(receipt).write(to: url)
        #expect(samples.count == 15 && samples.allSatisfy(\.exactReport))
        #expect(after.percentOfCore < 1.5)
    }

    @Test func recentWorkNoteSourcesDiscoversCompressedZstdCodexRollouts() throws {
        let fixture = Fixture(), now = Date()
        let id = "0199a6f0-0000-7000-8000-00000000c0de"
        let plain = try fixture.write(.codex, id: id, turn: 1, at: now)
        let plainURL = URL(fileURLWithPath: plain.path)
        let compressedURL = URL(fileURLWithPath: plain.path + ".zst")
        try ZstdFixtures.rollout.write(to: compressedURL)
        try FileManager.default.removeItem(at: plainURL)
        let sources = SessionIndexer.recentWorkNoteSources(claude: fixture.claude, codex: fixture.codex,
            antigravity: [fixture.antigravity], since: now.addingTimeInterval(-3600), now: now)
        let found = try #require(sources.first { $0.agent == .codex && $0.sessionID == id })
        #expect(found.path == compressedURL.path)
    }

    @Test func workNoteDiagnosticsUsesEndedAtForTailReadSessionsAndCapsFutureTimestamps() async throws {
        let base = TestSandbox.workNotesRoot.appending(path: "diag-endedat-" + UUID().uuidString).resolvingSymlinksInPath()
        let home = base.appending(path: "home")
        let repo = base.appending(path: "repo")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let manager = ProjectManager(locations: Locations(home: home))
        try manager.setGlobalWorkNotes(true)
        let client = ProjectMemoryClient(home: home, helper: "/fixture/memopier")
        let transcript = base.appending(path: "tail-read.jsonl")
        try Data("{}\n".utf8).write(to: transcript)
        let futureNow = Date().addingTimeInterval(25 * 3600)
        func tailReadSession(_ id: String, endedAt: Date) -> SessionRecord {
            var r = MemoryActivityTests().session(id, agent: .codex, at: endedAt.addingTimeInterval(-120))
            r.projectPath = repo.path
            r.hostSurface = .codexTerminal
            r.transcriptPath = transcript.path
            r.transcriptFullyParsed = false
            r.userMessages = 0
            r.usage = TokenUsage(input: 500, output: 100)
            r.endedAt = endedAt
            r.endings = []
            r.finishedEnding = nil
            return r
        }
        let validRows = (0..<3).map { tailReadSession("tail-\($0)", endedAt: futureNow.addingTimeInterval(-60 - Double($0))) }
        let diagnosed = try await client.workNoteDiagnostics(records: validRows, now: futureNow)
        #expect(diagnosed.contains { $0.path == repo.path })

        let futureRows = (0..<3).map { tailReadSession("future-\($0)", endedAt: futureNow.addingTimeInterval(3_600 + Double($0))) }
        let capped = try await client.workNoteDiagnostics(records: futureRows, now: futureNow)
        #expect(!capped.contains { $0.path == repo.path })
    }

}
