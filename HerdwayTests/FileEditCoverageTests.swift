import Foundation
import MemoPierKit
import Testing
@testable import Herdway

@Suite struct FileEditCoverageTests {
    let now = Date()

    func records(_ count: Int) -> [SessionRecord] {
        (0..<count).map { i in
            var record = MemoryWorkflowTests().record("coverage-\(i)", path: "/fixture/project", agent: .antigravity,
                surface: .antigravityCLI, at: now.addingTimeInterval(-600))
            record.endedAt = now.addingTimeInterval(-60)
            record.toolCalls = ["read_file": 20]
            record.fileEdits = [:]
            return record
        }
    }

    @Test func tenSubstantialSessionsMakeUnreadAndOneChangedSessionClearsIt() throws {
        let nine = records(9)
        #expect(FileEditCoverage.readings(nine, now: now)[.antigravity]?.unread == false)
        var ten = SessionIndexer.rollUpChildren(records(10))
        #expect(ten.allSatisfy { $0.fileEditsUnread == true && $0.filesChanged == nil })
        #expect(FileEditCoverage.isIncomplete(ten))
        #expect(ten[0].fileEdits == [:]) // Raw evidence is retained for recovery.
        #expect(EditRollup.files(of: ten[0], members: [ten[0]]) == nil)
        #expect(HandoffCopy.filesCell(ten[0], inTree: true).spoken == "File changes not read")
        let note = WorkNoteComposer.make(HandoffInputs(session: ten[0]), root: "/fixture/project", state: "ended", filedAs: "started_here")
        #expect(note["files_incomplete"] == .bool(true))
        #expect(note["files_total"] == .number(0))
        #expect(note["files"] == .array([]))
        #expect(FileEditCoverage.findings(ten, now: now).first?.detail.contains("last 10 Antigravity sessions") == true)
        ten[0].fileEdits = ["/fixture/project/file": FileEditTally(edits: 1)]
        let recovered = SessionIndexer.rollUpChildren(ten)
        #expect(recovered.allSatisfy { $0.fileEditsUnread == nil })
        #expect(recovered[0].filesChanged == 1)
        #expect(FileEditCoverage.findings(recovered, now: now).isEmpty)
    }

    @Test func onlyOrdinaryRecentSubstantialSessionsCount() {
        var rows = records(15)
        rows[0].isSubagent = true
        rows[1].parentSessionId = "parent"
        rows[2].endedAt = now.addingTimeInterval(-8 * 86400)
        rows[3].endedAt = now.addingTimeInterval(1)
        rows[4].hostSurface = .unknown
        rows[5].toolCalls = ["read_file": 19]
        rows[6].endedAt = nil
        let reading = FileEditCoverage.readings(rows, now: now)[.antigravity]
        #expect(reading?.sessions == 9)
        #expect(reading?.substantialSessions == 8)
        #expect(reading?.unread == false)
    }

    @Test func duplicateIdentitiesCountOnceAndKeepTheFirstRecord() {
        let first = records(1)[0]
        var later = first
        later.fileEdits = ["/fixture/project/file": FileEditTally(edits: 1)]
        later.unverifiedFileTools = ["patch_file"]
        let duplicates = Array(repeating: first, count: 10) + [later]
        let reading = FileEditCoverage.readings(duplicates, now: now)[.antigravity]
        #expect(reading?.sessions == 1 && reading?.substantialSessions == 1)
        #expect(reading?.sessionsWithChanges == 0 && reading?.unverifiedTools.isEmpty == true)
        #expect(reading?.unread == false)
        let rolled = SessionIndexer.rollUpChildren(duplicates)
        #expect(rolled.count == 1 && rolled[0].fileEditsUnread == nil && rolled[0].filesChanged == 0)
    }

    @Test func unverifiedToolsProduceOneAwarenessFindingPerAgent() {
        var rows = records(2)
        for i in rows.indices {
            rows[i].unverifiedFileTools = ["patch_file"]
            rows[i].fileEdits = ["/fixture/project/file": FileEditTally(edits: 1, linesKnown: false)]
        }
        let findings = FileEditCoverage.findings(rows, now: now)
        #expect(findings.count == 1)
        #expect(findings.first?.detail == "Antigravity used a file tool Herdway has not verified: patch_file. Its files are listed; line counts are not.")
        #expect(findings.first?.fixes.isEmpty == true)
    }

    @Test func unverifiedToolAwarenessIncludesWorkingChildAndOlderSessionsWithoutChangingAlarmCounts() {
        var rows = records(3)
        rows[0].endedAt = nil
        rows[0].unverifiedFileTools = ["patch_working"]
        rows[1].isSubagent = true
        rows[1].parentSessionId = "parent"
        rows[1].unverifiedFileTools = ["patch_child"]
        rows[2].endedAt = now.addingTimeInterval(-8 * 86400)
        rows[2].unverifiedFileTools = ["patch_older"]
        var duplicate = rows[0]
        duplicate.unverifiedFileTools = ["ignored_duplicate"]
        rows.append(duplicate)
        #expect(FileEditCoverage.readings(rows, now: now).isEmpty)
        let findings = FileEditCoverage.findings(rows, now: now)
        #expect(findings.count == 1)
        #expect(findings.first?.id == "files.unverified.antigravity")
        #expect(findings.first?.detail == "Antigravity used a file tool Herdway has not verified: patch_child, patch_older, patch_working. Its files are listed; line counts are not.")
    }
}
