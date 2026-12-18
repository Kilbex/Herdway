import Testing
import Foundation
@testable import Herdway

@Suite(.sandboxedWrites)
struct WritesFilesystemReviewTests {
    @Test(arguments: [false, true])
    func aCacheSymlinkDoesNotClaimItsTargetsDiskSpace(_ directory: Bool) throws {
        let root = TestSandbox.tempDirectory("disk-cache-link")
        let target = root.appending(path: "target")
        let file: URL
        if directory {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            file = target.appending(path: "payload")
        } else { file = target }
        try Data(repeating: 1, count: 1_100_000).write(to: file)
        let link = root.appending(path: "cache")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let entry = DiskAudit.entry(for: link, agent: .claude, category: "Caches", reclaimable: true, note: "Cache")
        #expect(!entry.reclaimable)
        #expect(entry.bytes == FS.fileSize(link))
        #expect(entry.bytes < 1_000)
        #expect(entry.files == 1)
        #expect(entry.note?.contains("Symbolic link") == true)
        #expect(DiskReport(entries: [entry]).reclaimableBytes == 0)
        #expect(try Data(contentsOf: file).count == 1_100_000)

        let original = DiskAudit.entry(for: target, agent: .claude, category: "Caches", reclaimable: true, note: "Cache")
        #expect(original.reclaimable)
        #expect(original.bytes >= 1_100_000)
        #expect(original.note == "Cache")
    }

    @Test(arguments: [false, true])
    func atomicWriterSupportsMaximumLengthFilenames(existing: Bool) throws {
        let root = TestSandbox.tempDirectory("maximum-length-write")
        let file = root.appending(path: String(repeating: "a", count: 250) + ".json")
        let before = Data(#"{"before":true}"#.utf8)
        let after = Data(#"{"after":true}"#.utf8)
        if existing { try before.write(to: file) }
        let recorder = WriteRecorder()

        try WriteJournal.$recorder.withValue(recorder) { try AtomicWriter.write(after, to: file) }

        #expect(try Data(contentsOf: file) == after)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [file.lastPathComponent])
        let write = try #require(recorder.recorded.first)
        #expect(write.change == (existing ? .replaced : .created))
        #expect(write.shaAfter == FS.sha256(after))
        if existing {
            let backup = try #require(write.backupPath)
            #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == before)
        } else {
            #expect(write.backupPath == nil)
        }
    }

    @Test func recoveringAnotherUnreadableLedgerPreservesBothOriginals() async throws {
        let root = TestSandbox.tempDirectory("ledger-recovery-collision")
        let file = root.appending(path: "fix-ledger-v1.json")
        let older = Data("older unreadable ledger".utf8)
        let newer = Data("newer unreadable ledger".utf8)
        let second = Int(Date().timeIntervalSince1970)
        // Occupy the old timestamp-only name across a minute so crossing a second boundary cannot hide
        // the collision this regression covers.
        for timestamp in (second - 1)...(second + 60) {
            try older.write(to: root.appending(path: "fix-ledger-v1.unreadable-\(timestamp).json"))
        }
        try newer.write(to: file)

        let ledger = FixLedger(file: file)
        #expect(await ledger.load().isEmpty)
        #expect(!FS.exists(file))
        let record = FixRecord(id: "new", appliedAt: Date(), fixID: "fix", fixLabel: "Fix",
                               findingID: nil, findingTitle: nil, agent: nil,
                               writes: [], metrics: [], before: [], after: [])
        _ = await ledger.append(record)

        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".unreadable-") }
        let contents = try archives.map { try Data(contentsOf: $0) }
        #expect(contents.filter { $0 == older }.count == 62)
        #expect(contents.filter { $0 == newer }.count == 1)
        #expect(await FixLedger(file: file).load().map(\.id) == [record.id])
    }

    @Test func aFailedLedgerRecoveryIsRetriedBeforeSaving() async throws {
        let root = TestSandbox.tempDirectory("ledger-recovery-permission")
        let file = root.appending(path: "fix-ledger-v1.json")
        let original = Data("unreadable ledger to preserve".utf8)
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        let ledger = FixLedger(file: file)
        #expect(await ledger.load().isEmpty)
        #expect(try Data(contentsOf: file) == original)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let record = FixRecord(id: "new", appliedAt: Date(), fixID: "fix", fixLabel: "Fix",
                               findingID: nil, findingTitle: nil, agent: nil,
                               writes: [], metrics: [], before: [], after: [])
        _ = await ledger.append(record)

        let archives = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.contains(".unreadable-") }
        let archive = try #require(archives.first)
        #expect(try Data(contentsOf: archive) == original)
        #expect(await FixLedger(file: file).load().map(\.id) == [record.id])
    }
}

extension WritesFilesystemReviewTests {
    @Test(arguments: [false, true])
    func undoNeverMovesOrOverwritesAReplacementDirectory(_ created: Bool) throws {
        let root = TestSandbox.tempDirectory("undo-replacement-directory")
        let file = root.appending(path: "settings.json")
        if !created { try Data("{}".utf8).write(to: file) }
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) { try AtomicWriter.write(#"{"after":true}"#, to: file) }
        let record = FixRecord(id: "fixture", appliedAt: Date(), fixID: "change", fixLabel: "Change",
                               findingID: nil, findingTitle: nil, agent: nil, writes: recorder.recorded,
                               metrics: [], before: [], after: [])
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let child = file.appending(path: "later.txt")
        let later = Data("keep this".utf8)
        try later.write(to: child)

        if case .unavailable = UndoExecutor.state(for: record) {} else { Issue.record("Undo offered for a replacement directory") }
        #expect(throws: UndoExecutor.Refusal.self) {
            try UndoExecutor.$createdFileMover.withValue({ url in
                let trash = root.appending(path: "unexpected-trash")
                try FileManager.default.moveItem(at: url, to: trash)
                return trash
            }) { try UndoExecutor.undo(record, force: true) }
        }
        #expect(try Data(contentsOf: child) == later)
    }

    @Test(arguments: ["missing", "edited", "unignored"])
    func staleSkillLinkPreviewLeavesGitAndLinksAlone(_ change: String) async throws {
        let project = TestSandbox.tempDirectory("stale-skill-links")
        let manifest = project.appending(path: ".agents/skills/review/SKILL.md")
        let exclude = project.appending(path: ".git/info/exclude")
        for file in [manifest, exclude] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try Data("review".utf8).write(to: manifest)
        try Data((change == "unignored" ? "/.claude/skills/review\n" : "# mine\n").utf8).write(to: exclude)
        let fix = FixAction(label: "Link", kind: .linkSkills(project: project.path, names: ["review"]))
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(plan.links.count == 1)
        switch change {
        case "missing": try FileManager.default.removeItem(at: manifest)
        case "edited": try Data("changed".utf8).write(to: manifest)
        default: try Data().write(to: exclude)
        }
        let before = try Data(contentsOf: exclude)
        await #expect(throws: FixPlanner.Stale.self) { try await FixPlanner.commit(plan) }
        #expect(try Data(contentsOf: exclude) == before)
        #expect(!SkillLinks.isOccupied(project.appending(path: ".claude").path))
    }
}
