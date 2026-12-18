import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct PromptClassificationAuditTests {
    private func prompt(_ text: String, flags: [String: Any] = [:], blocks: Bool = false) throws -> Data {
        var record = flags
        record["type"] = "user"
        record["parentUuid"] = "previous"
        record["uuid"] = UUID().uuidString
        record["sessionId"] = "prompt-audit"
        record["cwd"] = "/work/prompt-audit"
        record["timestamp"] = "2026-10-25T12:00:00.000Z"
        record["message"] = ["role": "user", "content": blocks ? [["type": "text", "text": text]] : text] as [String: Any]
        return try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    }

    private func indexed(_ line: Data) throws -> SessionRecord {
        let file = TestSandbox.tempDirectory("prompt-classification").appending(path: "prompt-audit.jsonl")
        try (line + Data([0x0A])).write(to: file)
        return try #require(ClaudeTranscripts.parse(file))
    }

    @Test(arguments: [false, true])
    func quotingAnInterruptionAtTheStartIsStillAPrompt(_ blocks: Bool) throws {
        let words = "[Request interrupted by user] — why does this appear?"
        let line = try prompt(words, blocks: blocks)
        #expect(TurnEnding.claudeInterruption(text: words, at: nil, line: 1) == nil)
        #expect(RecapReader.step(line) == .prompt)
        #expect(TranscriptSearch.claudeSegments(line, includeTools: false).map(\.text) == [words])
        #expect(!ProcessMonitor.endsInterrupted(line))
        let record = try indexed(line)
        #expect(record.userMessages == 1)
        #expect(record.firstPrompt == words)
        #expect(record.endings?.isEmpty == true)
        let last = LastWordsReader.read(record)
        #expect(last.prompt?.text == words)
    }

    @Test(arguments: ["system", "origin", "both"])
    func automatedUserRecordsDoNotBecomeHumanTurnsOrRetireRecaps(_ flag: String) throws {
        var flags: [String: Any] = [:]
        if flag != "origin" { flags["promptSource"] = "system" }
        if flag != "system" { flags["origin"] = ["kind": "task-notification"] }
        let line = try prompt("The background task completed.", flags: flags)
        #expect(RecapReader.step(line) == .other)
        let earlier = Data((RecapFixtures.recap("Paused after updating the parser.") + "\n").utf8)
        #expect(RecapReader.newest(in: earlier + line)?.text == "Paused after updating the parser.")
        #expect(TranscriptSearch.claudeSegments(line, includeTools: false).isEmpty)
        let record = try indexed(line)
        #expect(record.userMessages == 0)
        #expect(record.firstPrompt.isEmpty)
    }

    @Test(arguments: ["[Request interrupted by user]", "[Request interrupted by user for tool use]"])
    func actualInterruptionMarkersKeepTheirMeaning(_ marker: String) throws {
        let line = try prompt(marker)
        #expect(TurnEnding.claudeInterruption(text: marker, at: nil, line: 1)?.kind == .stoppedByYou)
        #expect(RecapReader.step(line) == .other)
        #expect(ProcessMonitor.endsInterrupted(line))
        #expect(try indexed(line).userMessages == 0)
        #expect(TranscriptSearch.claudeSegments(line, includeTools: false).isEmpty)
    }
}

@Suite(.sandboxedWrites)
struct HandoffCoverageAuditTests {
    @MainActor @Test(arguments: ["unread", "unplaced", "capped"])
    func copiedNotesExplainIncompleteFileCoverage(_ missing: String) async throws {
        var parent = HandoffFixtures.session("handoff-parent")
        parent.transcriptPath = TestSandbox.tempDirectory("handoff-coverage").appending(path: "missing.jsonl").path
        var child = HandoffFixtures.session("handoff-child", files: [:], ending: nil)
        child.parentSessionId = parent.sessionId
        child.isSubagent = true
        switch missing {
        case "unread": child.fileEdits = nil
        case "unplaced": child.fileEditsUnplaced = 2
        default:
            child.fileEditsBeyondCap = 3
            child.fileEdits = ["/code/atlas-web/child.swift": HandoffFixtures.tally(edits: 1)]
        }
        let model = AppModel()
        let finder = RecordingFinder()
        model.finder = finder
        model.sessions.sessions = [parent, child]
        model.rebuildCoverage()
        let note = try #require(await model.copyHandoffNote(for: parent))
        #expect(finder.copied == [note])
        #expect(note.contains("File coverage is incomplete"))
        switch missing {
        case "unread": #expect(note.contains("1 spawned run not read"))
        case "unplaced": #expect(note.contains("2 applied edits could not be located"))
        default: #expect(note.contains("path limit"))
        }
        #expect(note.contains("Sources/Index.swift"), "known changes stay useful")
        #expect(note.count <= HandoffNote.limit)
    }

    @Test func anEntirelyUnlocatedEditStillAppearsInTheNote() {
        var session = HandoffFixtures.session(files: [:])
        session.fileEditsUnplaced = 2
        let note = HandoffNote.build(HandoffInputs(session: session, files: [], now: HandoffFixtures.now))
        #expect(note.contains("2 applied edits could not be located"))
        #expect(note.contains("File coverage is incomplete"))
    }

    @MainActor @Test func aCancelledCopyLeavesThePasteboardAndFeedbackAlone() async {
        let model = AppModel()
        let finder = RecordingFinder()
        model.finder = finder
        let task = Task { await model.copyHandoffNote(for: HandoffFixtures.session()) }
        task.cancel()
        #expect(await task.value == nil)
        #expect(finder.copied.isEmpty)
        #expect(model.actionNotice == nil)
    }
}

@Suite(.sandboxedWrites)
struct ShellCancellationAuditTests {
    @Test func aCancelledTaskDoesNotLaunchACommand() async throws {
        let ready = TestSandbox.tempDirectory("shell-cancel-before-launch").appending(path: "ready")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await Shell.run("/usr/bin/touch", [ready.path], timeout: 2)
        }
        do {
            _ = try await task.value
            Issue.record("An already-cancelled subprocess read still launched")
        } catch is CancellationError {}
        #expect(!FS.exists(ready))
    }

    @Test func cancellingAReadStopsItsProcessAndReturnsCancellation() async throws {
        let ready = TestSandbox.tempDirectory("shell-cancel").appending(path: "ready")
        let task = Task {
            try await Shell.run("/bin/sh", ["-c", "printf ready > \"$1\"; exec /bin/sleep 3", "fixture", ready.path], timeout: 10)
        }
        for _ in 0..<200 where !FS.exists(ready) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(FS.exists(ready))
        let cancelledAt = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled subprocess read returned a successful result")
        } catch is CancellationError {
            #expect(cancelledAt.duration(to: .now) < .seconds(2))
        }
    }

    @Test func cancellationAlsoInterruptsWaitingForAnInheritedOutputPipe() async throws {
        let ready = TestSandbox.tempDirectory("shell-cancel-drain").appending(path: "ready")
        let task = Task {
            try await Shell.run("/bin/sh", ["-c", "(/bin/sleep 2) & printf ready > \"$1\"; exit 0", "fixture", ready.path], timeout: 10)
        }
        for _ in 0..<200 where !FS.exists(ready) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(FS.exists(ready))
        let cancelledAt = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled read kept waiting for its child's inherited output pipe")
        } catch is CancellationError {
            #expect(cancelledAt.duration(to: .now) < .seconds(1))
        }
    }
}
