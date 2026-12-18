import Testing
import Foundation
import AppKit
@testable import Herdway

// Round-2 week-1 batch: the app must come up whatever a file does (T13), every cached quota window must be
// shown including the one that binds (T14), and tool-output tokens must be counted at the ratio the model
// actually charges (T15).

// MARK: - T13 · A read that never answers must not hold the app

@Suite(.sandboxedWrites)
struct GuardedReadTests {
    /// A FIFO with no writer is the reproducible stand-in for any blocking open: a stalled network volume, an
    /// evicted iCloud file and a macOS consent dialog all look the same from the caller's side — a call that
    /// does not return.
    private func makeFIFO(named name: String = "CLAUDE.md") throws -> URL {
        let dir = TestSandbox.tempDirectory("fifo")
        let url = dir.appending(path: name)
        #expect(mkfifo(url.path, 0o644) == 0, "mkfifo failed: \(String(cString: strerror(errno)))")
        return url
    }

    /// With no writer, `O_NONBLOCK` makes the FIFO answer end-of-file at once — which is the whole point of
    /// the flag, and is why the open cannot park. What must not happen is that the empty answer is recorded as
    /// an empty instruction file: nothing came back, and the item has to say so.
    @Test func aFifoWithNoWriterIsUnreadableRatherThanEmpty() throws {
        let fifo = try makeFIFO()
        let started = Date()
        let r = GuardedIO.readString(fifo, deadline: 0.4)
        let elapsed = Date().timeIntervalSince(started)
        #expect(r.text == nil)
        #expect(r.attempt.outcome == .failed("not a regular file"))
        #expect(r.attempt.outcome.isNoteworthy)
        #expect(elapsed < 1.0, "a FIFO with no writer took \(elapsed) s")
    }

    /// With a writer holding the pipe open and sending nothing, the read genuinely blocks. This is the case
    /// the deadline exists for, and the closest reproducible stand-in for the stall that kept the window off
    /// the screen for over two minutes.
    @Test func aReadThatBlocksIsGivenUpOnAtTheDeadline() throws {
        let fifo = try makeFIFO()
        // Opened write-only and non-blocking would fail with ENXIO until a reader arrives, so the writer is
        // opened read-write: that succeeds immediately and keeps the pipe from ever reporting end-of-file.
        let writer = fifo.path.withCString { open($0, O_RDWR | O_NONBLOCK) }
        #expect(writer >= 0, "could not hold the FIFO open: \(String(cString: strerror(errno)))")
        defer { close(writer) }

        let started = Date()
        let r = GuardedIO.readString(fifo, deadline: 0.4)
        let elapsed = Date().timeIntervalSince(started)
        #expect(r.text == nil)
        #expect(r.attempt.outcome == .timedOut(after: 0.4))
        #expect(elapsed >= 0.35, "gave up before the deadline, after \(elapsed) s")
        #expect(elapsed < 2.0, "a 0.4 s deadline took \(elapsed) s")
        #expect(r.attempt.outcome.explanation?.contains("could not be read within") == true)
    }

    /// The acceptance criterion for T13: the scan reaches the end, the item says the file could not be read,
    /// and the project row carries it. Every step from the blocking file to the row is exercised — a test that
    /// only checked `InstructionScanner.record` would pass while the row stayed silent.
    @Test func aProjectWhoseInstructionFileBlocksStillScansAndSaysSo() async throws {
        let fifo = try makeFIFO()
        let project = fifo.deletingLastPathComponent().path

        let started = Date()
        let record = InstructionScanner.record(fifo, kind: .claudeMd, loadedBy: [.claude], projectPath: project)
        let elapsed = Date().timeIntervalSince(started)

        #expect(elapsed < 3.0, "scanning one blocking file took \(elapsed) s")
        let r = try #require(record, "a file that blocks must stay on the record, not vanish from the inventory")
        #expect(r.unreadable)
        #expect(r.tokensEstimate == 0 && r.bytes == 0 && r.lines == 0)
        #expect(r.warnings.first?.contains("could not be read") == true)

        var inv = Inventory()
        inv.instructionFiles = [r]
        let projects = ProjectAssembler.assemble(inventory: inv, sessions: SessionIndex(), includeTemporary: true)
        let row = try #require(projects.first { $0.path == URL(fileURLWithPath: project).standardizedFileURL.path })
        #expect(row.unreadableFiles == [fifo.path])

        // And the Doctor names it, at high severity, separately from an oversized file.
        let findings = await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport())
        let f = try #require(findings.first { $0.id == "io.unreadable.instructions" })
        #expect(f.severity == .high)
        #expect(f.paths.contains(fifo.path))
    }

    /// Most of what a scan asks for is not there — `settings.local.json` in every project, `.mcp.json`,
    /// `AGENTS.override.md`. A missing file is the normal case and must not be reported as one that failed.
    @Test func aMissingFileIsAbsentNotUnreadable() {
        let missing = TestSandbox.tempDirectory("absent").appending(path: "nope.json")
        let r = GuardedIO.readData(missing)
        #expect(r.data == nil)
        #expect(r.attempt.outcome == .absent)
        #expect(!r.attempt.outcome.isNoteworthy)
        #expect(r.attempt.outcome.explanation == nil)
    }

    /// A directory is not a file Herdway failed to read either.
    @Test func aDirectoryIsAbsentNotUnreadable() {
        let dir = TestSandbox.tempDirectory("dir")
        #expect(GuardedIO.openForReading(dir) == nil)
        #expect(GuardedIO.readData(dir).attempt.outcome == .absent)
    }

    /// The regression that cost 35 s a launch: `readData` was given `readString`'s 8 MB cap, which silently
    /// truncated Herdway's own 8.5 MB session cache. The JSON then failed to decode, so every transcript was
    /// re-parsed on every launch — a cache that reported a hit rate of zero and said nothing about it.
    @Test func readDataDoesNotTruncateALargeFile() throws {
        let url = TestSandbox.tempDirectory("large").appending(path: "big.bin")
        let size = 9_000_000
        try Data(repeating: 0x41, count: size).write(to: url)
        let d = try #require(FS.readData(url))
        #expect(d.count == size)
        // …while `readString` keeps its documented cap, which callers pass deliberately.
        #expect(FS.readString(url, maxBytes: 1_000)?.count == 1_000)
    }

    @Test func aRegularFileStillReadsNormally() throws {
        let url = TestSandbox.tempDirectory("plain").appending(path: "a.txt")
        try "hello".write(to: url, atomically: true, encoding: .utf8)
        let r = GuardedIO.readString(url)
        #expect(r.text == "hello")
        #expect(r.attempt.outcome == .ok(bytes: 5))
    }

    @Test func aDeviceCannotBeReadAsAConfigurationFile() throws {
        let file = TestSandbox.tempDirectory("device-config").appending(path: "settings.json")
        try FileManager.default.createSymbolicLink(atPath: file.path, withDestinationPath: "/dev/zero")
        // A one-byte cap reproduces the former acceptance without allowing the unbounded reader
        // to consume memory indefinitely. Both bounded and whole-file reads must refuse the device.
        for limit in [1, Int.max] {
            let result = GuardedIO.readData(file, maxBytes: limit, deadline: 0.1, budgeted: false)
            #expect(result.data == nil)
            #expect(result.attempt.outcome == .failed("not a regular file"))
        }
    }

    @Test func anExpiredDeadlineStopsAReadEvenWhenBytesAreReady() throws {
        let file = TestSandbox.tempDirectory("expired-read").appending(path: "config.json")
        try Data("{}".utf8).write(to: file)
        let result = GuardedIO.readData(file, deadline: 0, budgeted: false)
        #expect(result.data == nil)
        #expect(result.attempt.outcome == .timedOut(after: 0))
    }

    @Test func aSparseFilesAdvertisedSizeIsNotAllocatedBeforeItsRead() throws {
        let file = TestSandbox.tempDirectory("sparse-read").appending(path: "config.json")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 1 << 40)
        // An expired deadline avoids reading the sparse contents, but reserving its full size
        // before checking the deadline used to attempt a terabyte allocation.
        let result = GuardedIO.readData(file, deadline: 0, budgeted: false)
        #expect(result.data == nil)
        #expect(result.attempt.outcome == .timedOut(after: 0))
    }

    /// A directory listing is an `open()` too — `opendir` is the call macOS holds for a consent dialog — so it
    /// goes through the same deadline. This pins that `FS.children` still returns what it always did.
    @Test func directoryListingKeepsItsContract() throws {
        let dir = TestSandbox.tempDirectory("listing")
        for name in ["b.md", "a.md", ".hidden"] { try "x".write(to: dir.appending(path: name), atomically: true, encoding: .utf8) }
        #expect(FS.children(of: dir).map(\.lastPathComponent) == ["a.md", "b.md"])
        #expect(FS.children(of: dir, includeHidden: true).map(\.lastPathComponent) == [".hidden", "a.md", "b.md"])
        #expect(FS.children(of: dir.appending(path: "nope")).isEmpty)
    }

    /// A consent dialog blocks every file under the folder it guards — 2,293 of them under `~/Desktop` here.
    /// Waiting the deadline for each would be far worse than the stall it replaces, so once a folder's answer
    /// is outstanding its files are refused immediately and say why.
    @Test func filesUnderAFolderAwaitingConsentAreSkippedNotWaitedOn() {
        let probe = FolderAccessProbe.shared
        let path = ProtectedFolder.desktop.url.appending(path: "some-project/CLAUDE.md").path
        #expect(probe.reasonToSkip(path: "/tmp/elsewhere.md") == nil)
        // Nothing is asserted about the live state of the real folder: the mapping from path to folder is what
        // this pins, and it is the part that decides whether a scan blocks.
        #expect(FolderAccessProbe.folder(containing: path) == .desktop)
        #expect(FolderAccessProbe.folder(containing: "/tmp/elsewhere.md") == nil)
        #expect(FolderAccessProbe.folder(containing: ProtectedFolder.documents.url.path) == .documents)
    }

    @Test func folderAccessStatesReadAsSentences() {
        #expect(FolderAccessState.granted(seconds: 0.01).label.hasPrefix("granted"))
        #expect(FolderAccessState.waiting(since: Date()).isWaiting)
        #expect(!FolderAccessState.waiting(since: Date()).isResolved)
        #expect(FolderAccessState.denied("Operation not permitted").isResolved)
        #expect(FolderAccessState.absent.isResolved)
    }

    /// A dialog raised over a folder Herdway has no reason to open is not a neutral cost: it is the kind a
    /// person answers "Don't Allow" to, and that refusal then stands for every later build as well. So the
    /// folders asked about are the ones the agents' own records point inside, and no others.
    @Test func onlyFoldersHoldingSomethingToReadAreAskedAbout() async {
        let home = FS.home.path
        #expect(FolderAccessProbe.needed(for: ["\(home)/Desktop/work/app"]) == [.desktop])
        #expect(FolderAccessProbe.needed(for: ["\(home)/Documents/Codex/a", "\(home)/Downloads/test"]) == [.documents, .downloads])
        #expect(FolderAccessProbe.needed(for: ["/tmp/x", "\(home)/code/app", "/Volumes/disk/work"]).isEmpty)
        // The boundary: a sibling whose name merely begins with a guarded folder's is a different folder.
        #expect(FolderAccessProbe.needed(for: ["\(home)/Desktop-old/app"]).isEmpty)

        // A fresh probe rather than the shared singleton, which the running app and the smoke scan use. What
        // this pins is what is *not* opened, so it asks for nothing and no real folder is touched.
        let probe = FolderAccessProbe()
        await probe.probe(needed: [], settle: 0.05)
        for f in ProtectedFolder.allCases { #expect(probe.state(of: f) == .notNeeded) }
        // Resolved, so the scan never waits on one of them...
        #expect(!probe.isWaitingForAnyone)
        #expect(probe.waitingMessage == nil)
        // ...and not *waiting*, so a read that does reach inside one is still attempted rather than refused.
        // Skipping those reads is what "waiting" means, and nothing here is waiting.
        #expect(probe.reasonToSkip(path: "\(home)/Documents/p/CLAUDE.md") == nil)
    }

    /// The dialog reads "Herdway would like to access files in your Documents folder." and nothing more unless
    /// the bundle supplies a reason. Asking a person for their Documents folder and giving no reason for it
    /// is a good way to be told no — and a refusal, unlike a grant, is not undone by answering again.
    @Test func theFolderDialogSaysWhatTheFolderIsFor() {
        for key in ["NSDesktopFolderUsageDescription", "NSDocumentsFolderUsageDescription", "NSDownloadsFolderUsageDescription"] {
            let text = Bundle.main.object(forInfoDictionaryKey: key) as? String
            #expect(text?.isEmpty == false, "\(key) is missing from Info.plist, so the dialog gives no reason")
            #expect(text?.contains("Herdway") == true)
        }
    }

    /// Why the same dialog keeps coming back is a property of how the build was signed, not of anything the
    /// app does while running. macOS stores the answer against the designated requirement, and an ad-hoc
    /// signature's requirement is the binary's own hash — so the next build is a different application to it.
    /// The app says which of the two it is rather than leaving a person to answer a fourth time wondering
    /// what they did wrong.
    @Test func theBuildSaysWhetherTheAnswerWillStick() {
        let adhoc = CodeIdentity.Signature(isAdHoc: true)
        #expect(!adhoc.survivesRebuild)
        #expect(adhoc.label == "ad-hoc (no certificate)")
        #expect(adhoc.folderConsentNote.contains("asks for these folders again"))

        let signed = CodeIdentity.Signature(authority: "Apple Development: Example Developer (ABCDE12345)")
        #expect(signed.survivesRebuild)
        #expect(signed.label.hasPrefix("Apple Development"))
        #expect(signed.folderConsentNote.contains("asks only once"))
        #expect(!signed.folderConsentNote.contains("again"))

        let unsigned = CodeIdentity.Signature(isUnsigned: true)
        #expect(!unsigned.survivesRebuild)
        #expect(unsigned.label == "unsigned")
        #expect(unsigned.folderConsentNote.contains("carries no signature"))

        // macOS keeps one answer per bundle id, so an installed copy that never changed is asked again once any
        // other build has been answered. Both notes say so, since it is the half of the story a signed copy can
        // still be caught by, and the ad-hoc one names the step that fixes it.
        #expect(signed.folderConsentNote.contains("one answer per app"))
        #expect(adhoc.folderConsentNote.contains("one answer per app"))
        #expect(adhoc.folderConsentNote.contains("tools/signing.sh pin"))

        // And the running copy answers, whichever of the three it is.
        #expect(!CodeIdentity.current.label.isEmpty)
    }

    /// Once every build carries one identity, a "Don't Allow" stands for every later build too, and macOS never
    /// shows the dialog again. The Files & Folders pane is the only way back, so the link has to reach System
    /// Settings and name that pane.
    @Test func aRefusedFolderHasAWayBack() {
        let url = ProtectedFolder.privacySettingsURL
        #expect(url.scheme == "x-apple.systempreferences")
        #expect(url.absoluteString.hasSuffix("com.apple.preference.security?Privacy_FilesAndFolders"))
        #expect(NSWorkspace.shared.urlForApplication(toOpen: url)?.lastPathComponent == "System Settings.app")

        #expect(FolderAccessState.denied("Operation not permitted").isDenied)
        #expect(!FolderAccessState.granted(seconds: 0.1).isDenied)
        #expect(!FolderAccessState.waiting(since: Date()).isDenied)
        #expect(!FolderAccessState.notNeeded.isDenied)
    }
}

// MARK: - T14 · Every cached quota window, including the one that binds

@Suite(.sandboxedWrites)
struct QuotaWindowTests {
    @Test func anUndatedQuotaReadingCannotBorrowTheTimeOfALaterFileEdit() throws {
        let file = TestSandbox.tempDirectory("quota-undated").appending(path: "rollout.jsonl")
        let line = #"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":98,"window_minutes":10080},"plan_type":"pro"}}}"#
        try Data((line + "\n").utf8).write(to: file)
        let now = Date()
        let read = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [file], now: now)
        let undated = try #require(read.windows.first)
        #expect(undated.fetchedAt == nil && QuotaSample(undated) == nil)
        #expect(QuotaNotifier.decide(QuotaSnapshot(windows: read.windows), ledger: .init(), at: now).deliver.isEmpty)

        let dated = QuotaFixtures.tokenCount(at: now.addingTimeInterval(-3600), usedPercent: 36,
                                             resetsAt: now.addingTimeInterval(7200))
        try Data((dated + "\n" + line + "\n").utf8).write(to: file)
        let updated = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [file], now: now)
        #expect(updated.windows.map(\.usedPercent) == [98])
        #expect(updated.windows.first?.fetchedAt == nil)
    }

    @Test func currentUndatedQuotaSurvivesAnExpiredReadingInAnotherRollout() throws {
        let dir = TestSandbox.tempDirectory("quota-undated-rollover")
        let now = Date()
        let expired = QuotaFixtures.tokenCount(at: now.addingTimeInterval(-3600), usedPercent: 99,
                                               resetsAt: now.addingTimeInterval(-60))
        let old = dir.appending(path: "expired.jsonl")
        try Data((expired + "\n").utf8).write(to: old)
        var files = [old]
        for percent in [35, 40] {
            let line = QuotaFixtures.tokenCount(at: now, usedPercent: Double(percent), resetsAt: now.addingTimeInterval(7200))
                .replacingOccurrences(of: QuotaFixtures.iso.string(from: now), with: "missing")
            let url = dir.appending(path: "undated-\(percent).jsonl")
            try Data((line + "\n").utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(Double(percent))], ofItemAtPath: url.path)
            files.append(url)
        }
        for order in [files, Array(files.reversed())] {
            let read = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: order, now: now)
            #expect(read.windows.map(\.usedPercent) == [40] && read.expired.isEmpty)
            #expect(read.windows.first?.fetchedAt == nil)
        }
    }

    /// A tool result can push the latest quota block out of the short tail even in the only rollout.
    /// Recovery still stops at the existing 8 MB bound; polling must never become a whole-file scan.
    @Test(arguments: [600 * 1024, 9 * 1024 * 1024])
    func codexRecoversABuriedReadingWithinItsTailBudget(trailingOutputBytes: Int) throws {
        let file = TestSandbox.tempDirectory("quota-buried-reading").appending(path: "rollout.jsonl")
        let now = Date()
        let line = QuotaFixtures.tokenCount(at: now, usedPercent: 85, resetsAt: now.addingTimeInterval(86_400))
        let output: [String: Any] = ["type": "response_item", "payload": [
            "type": "function_call_output", "output": String(repeating: "x", count: trailingOutputBytes)
        ]]
        let data = Data((line + "\n").utf8) + (try JSONSerialization.data(withJSONObject: output)) + Data([0x0A])
        try data.write(to: file)

        let result = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [file])
        if trailingOutputBytes < 8 * 1024 * 1024 {
            let window = try #require(result.windows.first)
            #expect(result.windows.count == 1)
            #expect(window.usedPercent == 85)
            #expect(window.fetchedAt.map { abs($0.timeIntervalSince(now)) < 0.001 } == true)
            #expect(result.expired.isEmpty)
        } else {
            #expect(result.windows.isEmpty)
        }
    }

    /// A visible weekly block does not prove that the same rollout has no 5-hour window. If a long
    /// tool result separates them, the short tail contains a plausible but incomplete answer.
    @Test func codexRecoversASecondWindowBehindLongOutput() throws {
        let file = TestSandbox.tempDirectory("quota-partial-tail").appending(path: "rollout.jsonl")
        let now = Date()
        let fiveHour = QuotaFixtures.tokenCount(at: now.addingTimeInterval(-120), usedPercent: 83,
                                                resetsAt: now.addingTimeInterval(4 * 3600), windowMinutes: 300)
        let weekly = QuotaFixtures.tokenCount(at: now, usedPercent: 41,
                                              resetsAt: now.addingTimeInterval(86_400), windowMinutes: 10_080)
        let output: [String: Any] = ["type": "response_item", "payload": [
            "type": "function_call_output", "output": String(repeating: "x", count: 600 * 1024)
        ]]
        let data = Data((fiveHour + "\n").utf8) + (try JSONSerialization.data(withJSONObject: output))
            + Data(("\n" + weekly + "\n").utf8)
        try data.write(to: file)

        let result = QuotaReader.readCodex(sessions: SessionIndex(), recentRollouts: [file])
        #expect(result.windows.count == 2)
        #expect(result.windows.first { $0.windowSeconds == 300 * 60 }?.usedPercent == 83)
        #expect(result.windows.first { $0.windowSeconds == 10_080 * 60 }?.usedPercent == 41)
    }

    @Test func codexKeepsEarlierWindowsWithinTheSameRollout() throws {
        let dir = TestSandbox.tempDirectory("quota-window-history")
        let file = dir.appending(path: "rollout.jsonl")
        let reset = Date().addingTimeInterval(86400).timeIntervalSince1970
        let older = Date().addingTimeInterval(-120), newer = Date().addingTimeInterval(-60)
        let formatter = ISO8601DateFormatter()
        func line(at date: Date, limits: [String: Any]) throws -> String {
            let object: [String: Any] = ["timestamp": formatter.string(from: date), "type": "event_msg",
                                       "payload": ["type": "token_count", "rate_limits": limits]]
            return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }
        let lines = try [
            line(at: older, limits: ["limit_id": "codex",
                "primary": ["used_percent": 12, "window_minutes": 300, "resets_at": reset],
                "secondary": ["used_percent": 20, "window_minutes": 10080, "resets_at": reset]]),
            line(at: newer, limits: ["limit_id": "codex",
                "primary": ["used_percent": 35, "window_minutes": 10080, "resets_at": reset], "secondary": NSNull()])
        ]
        try lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        let session = SessionRecord(agent: .codex, sessionId: "quota-fixture", projectPath: "/p", title: "Quota fixture", firstPrompt: "",
            startedAt: older, endedAt: newer, models: [], usage: TokenUsage(), costEstimate: nil, turns: 0, userMessages: 0,
            toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
            firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil, transcriptPath: file.path,
            transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil)
        var index = SessionIndex()
        index.sessions = [session]
        let result = QuotaReader.readCodex(sessions: index)
        #expect(result.windows.count == 2)
        #expect(result.windows.first { $0.key == "codex|300" }?.usedPercent == 12)
        #expect(result.windows.first { $0.key == "codex|10080" }?.usedPercent == 35)
        #expect(result.windows.first { $0.key == "codex|300" }?.fetchedAt == formatter.date(from: formatter.string(from: older)))
    }

    /// Tonight's real cache, frozen. Claude Code now writes a `limits` array naming every window it tracks and
    /// marking the one in force — here the model-scoped weekly at 60 %, ten points above the all-models weekly
    /// the card used to show on its own.
    private var tonight: [String: Any] {
        ["fetchedAtMs": 1_788_653_064_826.0, "utilization": [
            "five_hour": ["utilization": 57, "resets_at": "2026-09-06T03:30:00.283766+00:00", "locked_reason": NSNull()],
            "seven_day": ["utilization": 50, "resets_at": "2026-09-06T07:00:00.283783+00:00", "locked_reason": NSNull()],
            "seven_day_opus": NSNull(),
            "limits": [
                ["kind": "session", "group": "session", "percent": 57, "severity": "normal",
                 "resets_at": "2026-09-06T03:30:00.283766+00:00", "scope": NSNull(), "is_active": false],
                ["kind": "weekly_all", "group": "weekly", "percent": 50, "severity": "normal",
                 "resets_at": "2026-09-06T07:00:00.283783+00:00", "scope": NSNull(), "is_active": false],
                ["kind": "weekly_scoped", "group": "weekly", "percent": 60, "severity": "normal",
                 "resets_at": "2026-09-06T07:00:00.283966+00:00",
                 "scope": ["model": ["id": NSNull(), "display_name": "Fable"], "surface": NSNull()], "is_active": true],
            ],
        ]]
    }

    @Test func everyCachedWindowIsShownAndTheActiveOneIsMarked() throws {
        let w = QuotaReader.parseClaude(tonight, source: "~/.claude.json")
        #expect(w.count == 3)

        let scoped = try #require(w.first { $0.isActive })
        #expect(scoped.usedPercent == 60)
        #expect(scoped.scopeLabel == "Fable")
        #expect(scoped.label == "7-day · Fable")
        #expect(scoped.isScoped)
        // A weekly window with no duration attributes no sessions at all, in the card and in the Doctor alike.
        #expect(scoped.windowSeconds == TimeInterval(7 * 86_400))
        #expect(scoped.windowStart != nil)

        let session = try #require(w.first { $0.key == "session" })
        #expect(session.label == "5-hour")
        #expect(session.usedPercent == 57)
        #expect(session.windowSeconds == TimeInterval(5 * 3_600))
        #expect(!session.isActive)

        // `percent` is a bare Int in the real file; `as? Double` would have dropped every window.
        #expect(w.allSatisfy { $0.usedPercent > 0 })
        #expect(w.allSatisfy { $0.fetchedAt?.timeIntervalSince1970 == 1_788_653_064.826 })
    }

    /// The array and the legacy keys describe the same windows — `five_hour` 57 % *is* `limits[session]` 57 %.
    /// Reading both would list every window twice and fire the Doctor's threshold finding twice for it.
    @Test func theLegacyKeysAreNotCountedAlongsideTheArray() {
        let w = QuotaReader.parseClaude(tonight, source: "~/.claude.json")
        #expect(w.count == 3)
        #expect(w.filter { $0.label == "5-hour" }.count == 1)
        #expect(Set(w.map(\.id)).count == 3, "duplicate ids drop rows from the card and collide as finding ids")
    }

    @Test func unusableLimitsArrayDoesNotHideReadableLegacyWindows() throws {
        var cached = tonight
        var utilization = try #require(cached["utilization"] as? [String: Any])
        utilization["limits"] = ["unreadable", ["kind": "session", "percent": NSNull()]] as [Any]
        cached["utilization"] = utilization

        let windows = QuotaReader.parseClaude(cached, source: "~/.claude.json")
        #expect(windows.map(\.label).sorted() == ["5-hour", "7-day"])
        #expect(windows.first { $0.label == "5-hour" }?.usedPercent == 57)
        #expect(windows.allSatisfy { $0.fetchedAt == nil }, "A newer, unreadable array cannot date the legacy values")
    }

    /// A Claude Code that writes no array still gets both windows.
    @Test func legacyKeysAreTheFallback() {
        let d: [String: Any] = ["fetchedAtMs": 1_788_598_160_252.0, "utilization": [
            "five_hour": ["utilization": 48, "resets_at": "2026-09-05T11:10:00.397794+00:00"],
            "seven_day": ["utilization": 13.0, "resets_at": "2026-09-06T07:00:00.397814+00:00"],
        ]]
        let w = QuotaReader.parseClaude(d, source: "~/.claude.json")
        #expect(w.count == 2)
        #expect(w.first { $0.label == "5-hour" }?.usedPercent == 48)
        #expect(w.allSatisfy { !$0.isActive })
    }

    /// Codex writes `primary`/`secondary` positionally: today's newest rollout puts the weekly in `primary`
    /// and leaves `secondary` null, yesterday's puts the 5-hour in `primary`. Keeping the newest *block* lost
    /// the 5-hour window entirely; each window is now carried forward on its own timestamp.
    @Test func codexKeepsTheNewestBlockPerWindowNotPerBlock() throws {
        let yesterday = Date(timeIntervalSince1970: 1_788_540_890)
        let today = Date(timeIntervalSince1970: 1_788_654_970)
        let soon = Date(timeIntervalSince1970: 1_789_112_559)     // both windows still open
        let blocks = [
            QuotaReader.CodexBlock(rateLimits: [
                "limit_id": "codex", "limit_name": NSNull(), "plan_type": "pro",
                "primary": ["used_percent": 12.0, "window_minutes": 300, "resets_at": soon.timeIntervalSince1970],
                "secondary": ["used_percent": 88.0, "window_minutes": 10080, "resets_at": soon.timeIntervalSince1970],
            ], at: yesterday, source: "rollout-yesterday.jsonl"),
            QuotaReader.CodexBlock(rateLimits: [
                "limit_id": "codex", "limit_name": NSNull(), "plan_type": "pro",
                "primary": ["used_percent": 95.0, "window_minutes": 10080, "resets_at": soon.timeIntervalSince1970],
                "secondary": NSNull(),
                "credits": ["has_credits": false, "unlimited": false, "balance": "0"],
                "spend_control_reached": NSNull(),
            ], at: today, source: "rollout-today.jsonl"),
        ]
        let merged = QuotaReader.mergeCodex(blocks, now: Date(timeIntervalSince1970: 1_788_660_000))
        #expect(merged.windows.count == 2)

        let weekly = try #require(merged.windows.first { $0.label == "Weekly" })
        #expect(weekly.usedPercent == 95, "the newer block must win for the window it reports")
        #expect(weekly.fetchedAt == today)

        let fiveHour = try #require(merged.windows.first { $0.label == "5-hour" })
        #expect(fiveHour.usedPercent == 12, "the 5-hour window survives a block that does not mention it")
        #expect(fiveHour.fetchedAt == yesterday, "and keeps its own timestamp, which is older")
        #expect(merged.expired.isEmpty)
    }

    /// Two limit families are live on this account and both publish a weekly. Merging on duration alone would
    /// present one family's percentage under the other's name.
    @Test func codexLimitFamiliesDoNotOverwriteEachOther() {
        let when = Date(timeIntervalSince1970: 1_788_540_890)
        let open = 1_789_140_884.0
        let blocks = [
            QuotaReader.CodexBlock(rateLimits: ["limit_id": "codex", "primary": ["used_percent": 95.0, "window_minutes": 10080, "resets_at": open]], at: when, source: "a"),
            QuotaReader.CodexBlock(rateLimits: ["limit_id": "codex_bengalfox", "limit_name": "GPT-5.3-Codex-Spark",
                                                "primary": ["used_percent": 0.0, "window_minutes": 10080, "resets_at": open]], at: when, source: "b"),
        ]
        let merged = QuotaReader.mergeCodex(blocks, now: Date(timeIntervalSince1970: 1_788_660_000))
        #expect(merged.windows.count == 2)
        #expect(merged.windows.contains { $0.usedPercent == 95 && $0.limitName == nil })
        #expect(merged.windows.contains { $0.usedPercent == 0 && $0.limitName == "GPT-5.3-Codex-Spark" })
        #expect(Set(merged.windows.map(\.id)).count == 2)
    }

    /// A window whose own reset time has passed describes a period that has ended. It is set aside and named,
    /// never silently dropped and never shown as a current number.
    @Test func aWindowPastItsResetIsNamedNotShown() {
        let blocks = [QuotaReader.CodexBlock(rateLimits: [
            "limit_id": "codex_bengalfox", "limit_name": "GPT-5.3-Codex-Spark",
            "primary": ["used_percent": 0.0, "window_minutes": 300, "resets_at": 1_788_554_084.0],
        ], at: Date(timeIntervalSince1970: 1_788_540_890), source: "b")]
        let merged = QuotaReader.mergeCodex(blocks, now: Date(timeIntervalSince1970: 1_788_660_000))
        #expect(merged.windows.isEmpty)
        #expect(merged.expired == ["Codex 5-hour · GPT-5.3-Codex-Spark"])
    }

    @Test func codexCreditsAndSpendControlAreRead() throws {
        let w = QuotaReader.parseCodexRateLimits([
            "limit_id": "codex", "plan_type": "pro",
            "primary": ["used_percent": 95.0, "window_minutes": 10080, "resets_at": 1_789_112_559],
            "credits": ["has_credits": true, "unlimited": false, "balance": "42"],
            "spend_control_reached": true,
        ], fetchedAt: Date(), source: "x")
        let first = try #require(w.first)
        #expect(first.creditsBalance == "42")          // a string in the rollout, not a number
        #expect(first.creditsUnlimited == false)
        #expect(first.spendControlReached == true)
    }

    /// Severity comes from the vendor's own field where it publishes one, and from the percentage otherwise.
    @Test func severityPrefersTheVendorsOwnWord() {
        func window(percent: Double, severity: String?) -> QuotaWindow {
            QuotaWindow(agent: .claude, label: "7-day", usedPercent: percent, resetsAt: nil, windowSeconds: nil,
                        fetchedAt: nil, plan: nil, source: "x", note: nil, vendorSeverity: severity)
        }
        #expect(window(percent: 10, severity: "critical").severity == .critical)
        #expect(window(percent: 10, severity: "warning").severity == .medium)
        #expect(window(percent: 10, severity: "normal").severity == .info)
        #expect(window(percent: 96, severity: nil).severity == .high)
        #expect(window(percent: 85, severity: nil).severity == .medium)
    }

    /// The T14 acceptance: the threshold finding fires on a scoped window that is over it while the all-models
    /// window beside it stays quiet.
    @Test func theDoctorFiresOnTheScopedWindowAlone() async throws {
        // The reset is in the future: a window whose own reset has passed carries no current percentage and
        // the Doctor no longer states one for it — see `aResetWindowIsNotReportedAsAPercentage` below. This
        // test is about scope, not expiry.
        var snap = QuotaSnapshot(); snap.windows = scopedFixture(resetsAt: "2099-09-06T07:00:00+00:00")
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), quota: snap)
        let quotaFindings = findings.filter { $0.id.hasPrefix("quota.") }
        #expect(quotaFindings.count == 1)
        let f = try #require(quotaFindings.first)
        #expect(f.title.contains("84%"))
        #expect(f.title.contains("the active window"))
        #expect(f.detail.contains("scoped to Fable"))
    }

    /// T24 made four surfaces agree that a window whose reset has passed is not a current percentage. The
    /// Doctor was the fifth, and stated "is 84 % used" for a reading the Overview was already calling
    /// awaiting-update. It now says nothing rather than something the other four contradict.
    @Test func aResetWindowIsNotReportedAsAPercentage() async throws {
        var snap = QuotaSnapshot(); snap.windows = scopedFixture(resetsAt: "2020-09-06T07:00:00+00:00")
        #expect(snap.windows.allSatisfy { $0.hasReset })
        let findings = await DoctorEngine().diagnose(inventory: Inventory(), sessions: SessionIndex(), forecasts: [:], bench: [:], disk: DiskReport(), quota: snap)
        #expect(findings.filter { $0.id.hasPrefix("quota.") }.isEmpty)
    }

    private func scopedFixture(resetsAt: String) -> [QuotaWindow] {
        QuotaReader.parseClaude(["fetchedAtMs": 1_788_653_064_826.0, "utilization": ["limits": [
            ["kind": "weekly_all", "group": "weekly", "percent": 50, "severity": "normal",
             "resets_at": resetsAt, "scope": NSNull(), "is_active": false],
            ["kind": "weekly_scoped", "group": "weekly", "percent": 84, "severity": "normal",
             "resets_at": resetsAt,
             "scope": ["model": ["display_name": "Fable"]], "is_active": true],
        ]]], source: "~/.claude.json")
    }
}

// MARK: - T15 · Tool output at the ratio the model actually charges

@Suite(.sandboxedWrites)
struct ToolTokenCalibrationTests {
    /// A pair is two consecutive requests whose only new input between them was one text tool result. Its cost
    /// is the second request's context minus the first's, minus what the first produced.
    private func transcript(_ records: [String]) throws -> URL {
        let url = TestSandbox.tempDirectory("calib").appending(path: "\(UUID().uuidString).jsonl")
        try records.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// `stopReason` is what the record written after the response ended carries; a record written while it
    /// streamed carries `null` and a placeholder output.
    private func assistant(id: String, tool: String, toolId: String, ctxRead: Int, output: Int, stopReason: String? = "tool_use") -> String {
        let stop = stopReason.map { "\"\($0)\"" } ?? "null"
        return """
        {"parentUuid":"p","type":"assistant","requestId":"\(id)","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-05T10:00:00.000Z","message":{"model":"claude-opus-5","stop_reason":\(stop),"usage":{"input_tokens":0,"cache_read_input_tokens":\(ctxRead),"cache_creation_input_tokens":0,"output_tokens":\(output)},"content":[{"type":"tool_use","id":"\(toolId)","name":"\(tool)","input":{}}]}}
        """
    }

    /// A record written while a response streamed: a thinking block, no stop reason, a placeholder output.
    private func streamed(id: String, ctxRead: Int, output: Int) -> String {
        """
        {"parentUuid":"p","type":"assistant","requestId":"\(id)","sessionId":"s1","cwd":"/tmp/p","timestamp":"2026-09-05T10:00:00.000Z","message":{"model":"claude-opus-5","stop_reason":null,"usage":{"input_tokens":0,"cache_read_input_tokens":\(ctxRead),"cache_creation_input_tokens":0,"output_tokens":\(output)},"content":[{"type":"thinking","thinking":""}]}}
        """
    }

    private func toolResult(_ toolId: String, chars: Int) -> String {
        """
        {"type":"user","sessionId":"s1","timestamp":"2026-09-05T10:00:01.000Z","message":{"role":"user","content":[{"tool_use_id":"\(toolId)","type":"tool_result","content":"\(String(repeating: "x", count: chars))","is_error":false}]}}
        """
    }

    @Test func aKnownDeltaReproducesTheRatio() throws {
        // 4,000 characters of Bash output between a request at context 1,000 that produced 100 tokens and a
        // request at context 3,000: the result cost 3,000 − 1,000 − 100 = 1,900 tokens.
        let url = try transcript([
            assistant(id: "req_A", tool: "Bash", toolId: "t1", ctxRead: 1_000, output: 100),
            toolResult("t1", chars: 4_000),
            assistant(id: "req_B", tool: "Bash", toolId: "t2", ctxRead: 3_000, output: 50),
        ])
        let rec = try #require(ClaudeTranscripts.parse(url))
        let sample = try #require(rec.toolCalibration["Bash"])
        #expect(sample.pairs == 1)
        #expect(sample.chars == 4_000)
        #expect(sample.tokens == 1_900)
        #expect(rec.toolResultCount["Bash"] == 1)
        #expect(rec.toolResultChars["Bash"] == 4_000)
    }

    /// The trap that destroys this measurement: one billed request's assistant records are interleaved with
    /// the tool results of its own loop. Treating each run of records as a request splits one request into
    /// several that all report the same context, and the cost comes out negative.
    @Test func aRequestThatLoopsOverSeveralToolsContributesNoPairs() throws {
        let url = try transcript([
            assistant(id: "req_A", tool: "Bash", toolId: "t1", ctxRead: 1_000, output: 800),
            toolResult("t1", chars: 4_000),
            assistant(id: "req_A", tool: "Bash", toolId: "t2", ctxRead: 1_000, output: 800),
            toolResult("t2", chars: 4_000),
            assistant(id: "req_B", tool: "Bash", toolId: "t3", ctxRead: 9_000, output: 10),
        ])
        let rec = try #require(ClaudeTranscripts.parse(url))
        // Both results are inside req_A's span, so the gap before req_B holds two records, not one.
        #expect(rec.toolCalibration["Bash"] == nil)
        #expect(rec.toolResultCount["Bash"] == 2)
    }

    /// Anything else arriving in the gap — a human turn, an attachment, a second result — makes the delta a
    /// sum of unknowns rather than the cost of one result.
    @Test func aGapWithAnythingElseInItIsNotAPair() throws {
        for other in [
            #"{"parentUuid":"p","type":"attachment","attachment":{"type":"edited_text_file","snippet":"let value = compute()"}}"#,
            #"{"parentUuid":"p","type":"system","subtype":"informational","content":"a note the model is shown"}"#,
            #"{"parentUuid":"p","type":"user","sessionId":"s1","message":{"role":"user","content":"and then this"}}"#,
        ] {
            let url = try transcript([
                assistant(id: "req_A", tool: "Bash", toolId: "t1", ctxRead: 1_000, output: 100),
                toolResult("t1", chars: 4_000),
                other,
                assistant(id: "req_B", tool: "Bash", toolId: "t2", ctxRead: 3_000, output: 50),
            ])
            let rec = try #require(ClaudeTranscripts.parse(url))
            #expect(rec.toolCalibration.isEmpty, "\(other)")
        }
    }

    /// What Claude Code writes for itself between two requests is not input. From 2.1.235 top-level
    /// transcripts follow their tool results with a `total_tokens_reminder`, which the next request's replaces,
    /// and around it the title, mode and last-prompt records, none of which joins the conversation. Counting
    /// them as content disqualified every top-level pair, and once retention deleted the older transcripts the
    /// ratio was fitted on sub-agent pairs alone — Bash 1.81 characters per token on this Mac against 2.31,
    /// which put the timeline's parts within ±10 % of the counter on 62 % of sessions instead of 91 %.
    @Test func bookkeepingAndATransientReminderDoNotDisqualifyAPair() throws {
        let url = try transcript([
            assistant(id: "req_A", tool: "Bash", toolId: "t1", ctxRead: 1_000, output: 100),
            toolResult("t1", chars: 4_000),
            #"{"parentUuid":"p","isSidechain":false,"attachment":{"type":"total_tokens_reminder","text":"<total_tokens>900 tokens left</total_tokens>"},"type":"attachment","uuid":"u2","rendered":[{"content":"<system-reminder>\n<total_tokens>900 tokens left</total_tokens>\n</system-reminder>"}]}"#,
            #"{"parentUuid":"p","attachment":{"type":"batching_reminder_sent","text":"Request every independent item in this one response."},"type":"attachment","uuid":"u3"}"#,
            #"{"type":"last-prompt","lastPrompt":"fix it","leafUuid":"u2","sessionId":"s1"}"#,
            #"{"type":"ai-title","aiTitle":"Fixing it","sessionId":"s1"}"#,
            #"{"type":"mode","mode":"normal","sessionId":"s1"}"#,
            #"{"type":"permission-mode","permissionMode":"default","sessionId":"s1"}"#,
            #"{"type":"file-history-delta","messageId":"m1","trackingPath":"a.swift","sessionId":"s1"}"#,
            #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-05T10:00:01.500Z","sessionId":"s1","content":"later"}"#,
            assistant(id: "req_B", tool: "Bash", toolId: "t2", ctxRead: 3_000, output: 50),
        ])
        let rec = try #require(ClaudeTranscripts.parse(url))
        let sample = try #require(rec.toolCalibration["Bash"])
        #expect(sample.pairs == 1)
        #expect(sample.tokens == 1_900)
    }

    /// The output subtracted has to be the final count. A sub-agent transcript from 2.1.241 or 2.1.257 often
    /// holds only the records written while the response streamed — `stop_reason: null`, an output of 1–20 —
    /// and the request's real output was then charged to the result: on this Mac, sub-agent pairs gave Bash
    /// 1.81 characters per token with those requests and 2.25 without.
    @Test func aPairNeedsThePreviousRequestsFinalRecord() throws {
        func sample(finalRecordWritten: Bool) throws -> ToolCalibrationSample? {
            // req_A really wrote 600 tokens; the streaming record says 3.
            let url = try transcript([
                streamed(id: "req_A", ctxRead: 1_000, output: 3),
                assistant(id: "req_A", tool: "Bash", toolId: "t1", ctxRead: 1_000, output: finalRecordWritten ? 600 : 3,
                          stopReason: finalRecordWritten ? "tool_use" : nil),
                toolResult("t1", chars: 4_000),
                assistant(id: "req_B", tool: "Bash", toolId: "t2", ctxRead: 3_500, output: 50),
            ])
            return try #require(ClaudeTranscripts.parse(url)).toolCalibration["Bash"]
        }
        // Without the final record the pair would say 3,500 − 1,000 − 3 = 2,497 tokens for 4,000 characters.
        #expect(try sample(finalRecordWritten: false) == nil)
        let measured = try #require(try sample(finalRecordWritten: true))
        #expect(measured.tokens == 1_900)
    }

    /// Each record carries its own pairs and the cache is keyed by file fingerprint, so a cache written under
    /// the old rule would keep every unchanged transcript's sub-agent-only pairs for as long as it stays on disk.
    @Test func cachedPairsFromTheOldRuleAreReindexed() async throws {
        let dir = TestSandbox.tempDirectory("old-pair-cache")
        let old = dir.appending(path: "sessions-v16.json")
        try JSONEncoder().encode(SessionIndex()).write(to: old)
        #expect(SessionIndexer.cacheFileName != "sessions-v16.json")
        let cached = await TestSandbox.sessionIndexer(cacheDirectory: dir).loadCache()
        #expect(cached == nil)
        #expect(!FS.exists(old))
    }

    /// Short results are excluded: below 400 characters the framing constant is most of the cost, and the
    /// ratio it implies is not about content at all.
    @Test func shortResultsAreNotUsedForTheRatio() throws {
        let url = try transcript([
            assistant(id: "req_A", tool: "Bash", toolId: "t1", ctxRead: 1_000, output: 100),
            toolResult("t1", chars: 100),
            assistant(id: "req_B", tool: "Bash", toolId: "t2", ctxRead: 1_200, output: 50),
        ])
        let rec = try #require(ClaudeTranscripts.parse(url))
        #expect(rec.toolCalibration.isEmpty)
        #expect(rec.toolResultCount["Bash"] == 1, "it still counts as a result, and still costs framing")
    }

    @Test func theRatioIsBuiltFromEveryPairAndFallsBackBelowTheThreshold() {
        func session(tool: String, pairs: Int, charsPerPair: Int, tokensPerPair: Int) -> SessionRecord {
            var r = SessionRecord(agent: .claude, sessionId: UUID().uuidString, projectPath: "/p", title: "t", firstPrompt: "",
                                  startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(), costEstimate: nil, turns: 0,
                                  userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                                  commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                                  transcriptPath: "/t", transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                                  source: nil, resumeCommand: nil)
            r.toolCalibration = [tool: ToolCalibrationSample(pairs: pairs, chars: charsPerPair * pairs, tokens: tokensPerPair * pairs)]
            return r
        }
        // Bash: 40 pairs of 2,000 chars costing 960 tokens each. Framing is 30 of those, so content is 930 and
        // the ratio is 2,000 / 930 ≈ 2.15 — the figure measured on this Mac.
        // Read: 3 pairs only, far below the threshold, so it must borrow the overall ratio rather than trust
        // a number built on three samples.
        let cal = ToolTokenCalibration.build(from: [
            session(tool: "Bash", pairs: 40, charsPerPair: 2_000, tokensPerPair: 960),
            session(tool: "Read", pairs: 3, charsPerPair: 3_000, tokensPerPair: 1_230),
        ])
        #expect(cal.isMeasured)
        #expect(cal.totalPairs == 43)
        #expect(abs((cal.perTool["Bash"] ?? 0) - 2.150) < 0.01)
        #expect(cal.perTool["Read"] == nil)
        #expect(cal.charsPerToken(for: "Read") == cal.overallCharsPerToken)
        #expect(cal.charsPerToken(for: "mcp__whatever__tool") == cal.overallCharsPerToken)
        #expect(cal.label.contains("43 request pairs"))
    }

    @Test func withNoPairsTheDefaultIsUsedAndSaidSo() {
        let cal = ToolTokenCalibration.build(from: [])
        #expect(!cal.isMeasured)
        #expect(cal.charsPerToken(for: "Bash") == ToolTokenCalibration.defaultCharsPerToken)
        #expect(cal.label.contains("published default"))
        // 2,100 characters at 2.1 is 1,000 tokens, plus 30 of framing for the one result.
        #expect(cal.tokens(chars: 2_100, results: 1, tool: "Bash") == 1_030)
    }

    /// The old arithmetic reported about half of what the model was charged. This is the difference stated as
    /// a number rather than as a claim.
    @Test func theCalibratedFigureIsAboutTwiceTheOldDivideByFour() {
        let cal = ToolTokenCalibration.build(from: [])
        let chars = 1_000_000
        #expect(cal.tokens(chars: chars, results: 0, tool: "Bash") > (chars / 4) * 18 / 10)
    }

    /// A result that carried no text — an image, a `tool_reference` — must not be charged framing tokens for a
    /// result the text path never saw.
    @Test func nothingIsChargedForNoResults() {
        let cal = ToolTokenCalibration.build(from: [])
        #expect(cal.tokens(chars: 0, results: 0, tool: "Read") == 0)
    }

    // MARK: Tool definitions loaded by reference (Q36)

    /// What a ToolSearch call returns: `tool_reference` blocks and no text.
    private func referenceResult(_ toolId: String, _ names: [String], siblingText: String? = nil) -> String {
        let refs = names.map { #"{"type":"tool_reference","tool_name":"\#($0)"}"# }.joined(separator: ",")
        let sibling = siblingText.map { #",{"type":"text","text":"\#($0)"}"# } ?? ""
        return """
        {"type":"user","sessionId":"s1","timestamp":"2026-09-05T10:00:01.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\(toolId)","content":[\(refs)]}\(sibling)]}}
        """
    }

    private func session(loads: [String: [Int]]) -> SessionRecord {
        var r = SessionRecord(agent: .claude, sessionId: UUID().uuidString, projectPath: "/p", title: "t", firstPrompt: "",
                              startedAt: nil, endedAt: nil, models: [], usage: TokenUsage(), costEstimate: nil, turns: 0,
                              userMessages: 0, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:],
                              commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                              transcriptPath: "/t", transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false,
                              source: nil, resumeCommand: nil)
        r.toolDefinitionLoads = loads.isEmpty ? nil : loads
        return r
    }

    /// A load is measured the way a result is: the second request's context minus the first's, minus the
    /// first's output. Monitor at this Mac's median: 33,038 − 30,000 − 100 = 2,938.
    @Test func aCleanSingleToolLoadIsADefinitionSample() throws {
        let url = try transcript([
            assistant(id: "req_A", tool: "ToolSearch", toolId: "t1", ctxRead: 30_000, output: 100),
            referenceResult("t1", ["Monitor"]),
            assistant(id: "req_B", tool: "Monitor", toolId: "t2", ctxRead: 33_038, output: 50),
        ])
        let rec = try #require(ClaudeTranscripts.parse(url))
        #expect(rec.toolDefinitionLoads == ["Monitor": [2_938]])
        #expect(rec.toolCalibration.isEmpty, "a load carries no text and is no tool-output pair")
    }

    /// Anything that makes the step more than one definition is not a sample: a load naming two tools (sized
    /// from the single-tool loads instead), a sibling text block, another record in the gap, or a previous
    /// request whose final output was never written.
    @Test func onlyACleanSingleToolLoadIsADefinitionSample() throws {
        let cases: [[String]] = [
            [assistant(id: "req_A", tool: "ToolSearch", toolId: "t1", ctxRead: 30_000, output: 100),
             referenceResult("t1", ["Monitor", "TaskStop"]),
             assistant(id: "req_B", tool: "Monitor", toolId: "t2", ctxRead: 33_359, output: 50)],
            [assistant(id: "req_A", tool: "ToolSearch", toolId: "t1", ctxRead: 30_000, output: 100),
             referenceResult("t1", ["Monitor"], siblingText: "Tool loaded."),
             assistant(id: "req_B", tool: "Monitor", toolId: "t2", ctxRead: 33_042, output: 50)],
            [assistant(id: "req_A", tool: "ToolSearch", toolId: "t1", ctxRead: 30_000, output: 100),
             referenceResult("t1", ["Monitor"]),
             #"{"parentUuid":"p","type":"attachment","attachment":{"type":"edited_text_file","snippet":"let value = compute()"}}"#,
             assistant(id: "req_B", tool: "Monitor", toolId: "t2", ctxRead: 33_050, output: 50)],
            [assistant(id: "req_A", tool: "ToolSearch", toolId: "t1", ctxRead: 30_000, output: 3, stopReason: nil),
             referenceResult("t1", ["Monitor"]),
             assistant(id: "req_B", tool: "Monitor", toolId: "t2", ctxRead: 33_038, output: 50)],
        ]
        for records in cases {
            let rec = try #require(ClaudeTranscripts.parse(try transcript(records)))
            #expect(rec.toolDefinitionLoads == nil, "\(records[1])")
        }
    }

    /// A definition is one fixed text per Claude Code version, so its cost is a constant: the median of its
    /// clean loads, once there are enough of them and their middle half agrees.
    @Test func aDefinitionIsSizedByTheMedianOfEnoughAgreeingLoads() {
        let sized = ToolTokenCalibration.definitionCosts(from: [
            // Monitor as measured here, 2.1.257 and 2.1.280 loads pooled.
            "Monitor": [2_937, 2_937, 2_938, 2_968, 2_969, 2_969],
            // Four loads: below the minimum, however well they agree.
            "TaskStop": [351, 351, 351, 352],
            // A definition that changed under the user: two costs, and a median that describes neither.
            "Changed": [400, 400, 400, 800, 800, 800],
        ])
        #expect(sized.tokens == ["Monitor": 2_953])
        #expect(sized.loads == ["Monitor": 6])
    }

    /// Loads from every session are pooled, and one load that carried something else does not move the
    /// median: TaskStop's largest clean load on this Mac was 747 tokens against a median of 351.
    @Test func definitionLoadsArePooledAcrossSessions() {
        let cal = ToolTokenCalibration.build(from: [
            session(loads: ["TaskStop": [351, 351, 352]]),
            session(loads: ["TaskStop": [351, 747]]),
            session(loads: [:]),
        ])
        #expect(cal.definitionTokens == ["TaskStop": 351])
        #expect(cal.definitionLoads == ["TaskStop": 5])
        let loaded = cal.definitions(for: ["TaskStop", "CronCreate"])
        #expect(loaded.tokens == 351)
        #expect(loaded.sized == ["TaskStop"])
        #expect(loaded.unsized == ["CronCreate"])
        #expect(cal.definitions(for: ["CronCreate"]).tokens == 0)
    }

    /// The calibration sits in the session cache's header and the samples in each cached record, and the
    /// calibration is rebuilt from cached records on every pass. A header written before the definition maps
    /// existed must still decode — otherwise a readable cache from an older build is reported as unreadable —
    /// and a record's loads must survive the round trip, or a launch that reuses the cache sizes nothing.
    @Test func definitionsSurviveTheCacheAndOlderCachesStillDecode() throws {
        let old = #"{"perTool":{"Bash":2.2},"pairs":{"Bash":40},"totalPairs":40,"overallCharsPerToken":2.2,"isMeasured":true}"#
        let decoded = try JSONDecoder().decode(ToolTokenCalibration.self, from: Data(old.utf8))
        #expect(decoded.perTool == ["Bash": 2.2])
        #expect(decoded.isMeasured)
        #expect(decoded.definitionTokens.isEmpty)
        var sized = decoded
        sized.definitionTokens = ["Monitor": 2_938]
        sized.definitionLoads = ["Monitor": 85]
        #expect(try JSONDecoder().decode(ToolTokenCalibration.self, from: try JSONEncoder().encode(sized)) == sized)

        let record = session(loads: ["Monitor": [2_938, 2_969]])
        let restored = try JSONDecoder().decode(SessionRecord.self, from: try JSONEncoder().encode(record))
        #expect(restored.toolDefinitionLoads == ["Monitor": [2_938, 2_969]])
        let without = try JSONDecoder().decode(SessionRecord.self, from: try JSONEncoder().encode(session(loads: [:])))
        #expect(without.toolDefinitionLoads == nil)
    }
}
