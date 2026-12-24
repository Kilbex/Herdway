import Foundation
import MemoPierKit
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct SessionContinuationReviewTests {
    func resumable(_ row: SessionRecord, ended: Date? = nil) -> SessionRecord {
        var row = row
        row.resumeDirectorySource = .recorded
        row.resumeCommand = "codex resume " + Shell.quote(row.sessionId)
        row.finishedEnding = TurnEnding(kind: .finished, at: ended ?? row.endedAt, record: 2)
        if let ended { row.endedAt = ended }
        return row
    }
    @Test @MainActor func browsingFinishedRowsNeverWritesNotesAndPolicyChangesRemoveTheirActions() async throws {
        let (repo, client, original) = try await WorkNoteTests().fixture()
        let row = resumable(original, ended: Date().addingTimeInterval(-5))
        let input = WorkNoteTests().input([row])
        let locations = ContinueLocations()
        await locations.check(row, input: input, client: client, force: true)
        #expect(locations.entry(row) != nil) // Quiet-period candidate, not a report write.
        #expect(locations.entry(row)?.note == nil)
        let before = try await client.globalWorkNotesStatus()
        #expect(before["stored"]?.number == 0)
        try await client.setGlobalWorkNotes(false)
        await locations.check(row, input: input, client: client, force: true)
        #expect(locations.entry(row) == nil)
        try await client.setGlobalWorkNotes(true)
        let runner = WorkNoteRunner()
        let note = await runner.ensureNote(row, input: input, client: client, labels: MemoryLabels())
        #expect(note != nil)
        await locations.check(row, input: input, client: client, force: true)
        #expect(locations.entry(row)?.note == note?.id)
        let after = try await client.globalWorkNotesStatus()
        #expect(after["puts"]?.number == 1)
        try await client.excludeWorkNotes(path: repo.path, excluded: true)
        await locations.check(row, input: input, client: client, force: true)
        #expect(locations.entry(row) == nil)
    }
    @Test @MainActor func desktopAntigravityHandsOffFromItsRecordedFolderWithoutAResumeCommand() async throws {
        let (_, client, original) = try await WorkNoteTests().fixture()
        var row = resumable(original)
        row.agent = .antigravity
        row.hostSurface = .antigravityApp
        row.resumeCommand = nil
        let locations = ContinueLocations()
        #expect(SessionTerminal.command(for: row) == nil)
        await locations.check(row, input: WorkNoteTests().input([row]), client: client)
        #expect(locations.entry(row) != nil)
        #expect(try await client.globalWorkNotesStatus()["stored"]?.number == 0)

        // A cached menu choice cannot authorize launching after notes are switched off.
        try await client.setGlobalWorkNotes(false)
        #expect(await ContinueLocations.lookup(row, client: client) == nil)
        try await client.setGlobalWorkNotes(true)
        row.resumeDirectorySource = .inferred
        await locations.check(row, input: WorkNoteTests().input([row]), client: client, force: true)
        #expect(locations.entry(row) == nil)
    }

    @Test func activeWaitingChildAndResumedTurnsCannotBeContinued() async throws {
        let (_, client, original) = try await WorkNoteTests().fixture()
        var row = resumable(original)
        #expect(SessionContinue.finished(row, live: []))
        var live = LiveSession(agent: row.agent, sessionId: row.sessionId, name: "Fixture", cwd: row.projectPath,
                               status: "running", isProcessAlive: true)
        for phase in [LiveTurn.Phase.working, .waiting] {
            live.turn = LiveTurn(phase: phase, since: Date())
            #expect(!SessionContinue.finished(row, live: [live]))
            var input = WorkNoteTests().input([row]); input.live = [live]
            #expect(await WorkNoteRunner().ensureNote(row, input: input, client: client, labels: MemoryLabels()) == nil)
        }
        row.lastPromptAt = Date()
        #expect(!SessionContinue.finished(row, live: []))
        row = resumable(original); row.isSubagent = true
        #expect(!SessionContinue.finished(row, live: []))
        row = resumable(original); row.finishedEnding = nil
        #expect(!SessionContinue.finished(row, live: []))
    }

    @Test @MainActor func staleContinuationCannotUseANewerTurnOrARemovedSession() async throws {
        let (_, client, original) = try await WorkNoteTests().fixture()
        let row = resumable(original)
        let input = WorkNoteTests().input([row])
        let runner = WorkNoteRunner()
        #expect(await runner.ensureNote(row, input: input, client: client, labels: MemoryLabels()) != nil)
        let locations = ContinueLocations()
        await locations.check(row, input: input, client: client, force: true)
        #expect(locations.entry(row)?.note != nil)

        var resumed = row
        resumed.lastPromptAt = Date().addingTimeInterval(-2)
        var finishedAgain = resumed
        finishedAgain.finishedEnding = TurnEnding(kind: .finished, at: Date().addingTimeInterval(-1), record: 4)
        finishedAgain.endedAt = finishedAgain.finishedEnding?.at
        for records in [[resumed], [finishedAgain], []] {
            let changed = WorkNoteTests().input(records)
            await locations.check(row, input: changed, client: client, force: true)
            #expect(locations.entry(row) == nil)
            #expect(await runner.ensureNote(row, input: changed, client: client, labels: MemoryLabels()) == nil)
        }
        #expect(try await client.globalWorkNotesStatus()["puts"]?.number == 1)
    }

    @Test @MainActor func workNotesSettingAndLabelChangesInvalidateContinueLocationsCache() async throws {
        let (_, client, original) = try await WorkNoteTests().fixture()
        let row = resumable(original, ended: Date().addingTimeInterval(-5))
        let input = WorkNoteTests().input([row])
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("continue-cache-invalidate")))

        await model.continueLocations.check(row, input: input, client: client, force: true)
        #expect(model.continueLocations.entry(row) != nil)

        model.workNotesSettingChanged(enabled: false)
        #expect(model.continueLocations.entry(row) == nil)

        await model.continueLocations.check(row, input: input, client: client, force: true)
        #expect(model.continueLocations.entry(row) != nil)

        await model.memoryLabelsChanged()
        #expect(model.continueLocations.entry(row) == nil)
    }
}
