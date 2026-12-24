import Foundation
import Testing
import MemoPierKit
@testable import Herdway

@Suite(.sandboxedWrites) struct SessionContinueTests {
    @Test func continuationsDeliverTheFolderAndLiteralPromptToEachAgent() throws {
        let root = TestSandbox.tempDirectory("continue-shell")
        let folder = root.appending(path: "project's $(touch should-not-exist) 雪")
        let bin = root.appending(path: "bin"), capture = root.appending(path: "capture")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let prompt = "Read \"quote\" 'single' `tick` $(touch bad)\n中文\tend"
        for target in [AgentKind.claude, .codex, .antigravity] {
            let executable = bin.appending(path: target.cliName)
            try "#!/bin/sh\nprintf '%s\\0' \"$PWD\" \"$#\" \"$@\" > \"$HERDWAY_CAPTURE\"\n".write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let command = try SessionContinue.command(target: target, prompt: prompt)
            let script = try SessionTerminal.prepare(projectPath: folder.path, command: command, directory: root.appending(path: "scripts"))
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = [script.path]
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "SHELL": "/usr/bin/true", "HERDWAY_CAPTURE": capture.path]
            try process.run(); process.waitUntilExit()
            let values = try String(contentsOf: capture, encoding: .utf8).split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            let expected = target == .antigravity ? [folder.path, "2", "-i", prompt] : [folder.path, "1", prompt]
            #expect(values == expected + [""])
            #expect(process.terminationStatus == 0)
            #expect(!FileManager.default.fileExists(atPath: script.path))
            #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "bad").path))
        }
    }
    @Test func editedTemplatesSurviveReloadResetAndKeepTheCurrentNotePlaceholder() throws {
        let defaults = TestDefaults.make("continue-template")
        let directions: [(AgentKind, AgentKind)] = [(.claude, .codex), (.codex, .claude), (.claude, .claude)]
        for (source, target) in directions {
            let text = SessionContinue.template(source: source).replacingOccurrences(of: "{session}", with: "work_123") + "\nThen inspect the tests."
            try SessionContinue.save(text, note: "work_123", source: source, target: target, defaults: defaults)
            let stored = SessionContinue.savedTemplate(source: source, target: target, defaults: defaults)
            #expect(stored.contains("{session}") && !stored.contains("work_123"))
            #expect(stored.replacingOccurrences(of: "{session}", with: "work_next").contains("work_next"))
            try SessionContinue.save(SessionContinue.template(source: source), note: "work_123", source: source, target: target, defaults: defaults)
            #expect(SessionContinue.savedTemplate(source: source, target: target, defaults: defaults) == SessionContinue.template(source: source))
        }
        #expect(throws: (any Error).self) { try SessionContinue.clean("before\0after") }
        #expect(throws: (any Error).self) { try SessionContinue.clean(String(repeating: "雪", count: 2001)) }
        #expect(try SessionContinue.clean("a\u{01}b\n\tc") == "ab\n\tc")
        #expect(try SessionContinue.command(target: .codex, prompt: "--danger") == "codex ' --danger'")
        #expect(try SessionContinue.command(target: .antigravity, prompt: "--version") == "agy -i ' --version'")
    }
    @Test func sameAgentContinuationTemplatesDoNotCollideAcrossAgents() throws {
        let defaults = TestDefaults.make("continue-same-agent-isolation")
        let claudeCustom = SessionContinue.template(source: .claude).replacingOccurrences(of: "{session}", with: "work_c") + "\nVerify Claude diff."
        try SessionContinue.save(claudeCustom, note: "work_c", source: .claude, target: .claude, defaults: defaults)

        let codexStored = SessionContinue.savedTemplate(source: .codex, target: .codex, defaults: defaults)
        let agyStored = SessionContinue.savedTemplate(source: .antigravity, target: .antigravity, defaults: defaults)
        #expect(codexStored == SessionContinue.template(source: .codex))
        #expect(agyStored == SessionContinue.template(source: .antigravity))
        #expect(!codexStored.contains("Claude Code") && !agyStored.contains("Claude Code"))

        let codexCustom = SessionContinue.template(source: .codex).replacingOccurrences(of: "{session}", with: "work_x") + "\nVerify Codex diff."
        try SessionContinue.save(codexCustom, note: "work_x", source: .codex, target: .codex, defaults: defaults)
        #expect(SessionContinue.savedTemplate(source: .claude, target: .claude, defaults: defaults).contains("Verify Claude diff."))
        #expect(SessionContinue.savedTemplate(source: .codex, target: .codex, defaults: defaults).contains("Verify Codex diff."))
        #expect(SessionContinue.direction(.claude, .claude) == "same_agent")
        #expect(SessionContinue.direction(.codex, .codex) == "same_agent")
    }
    @Test func pickupMeasurementMatchesRootActorWindowAndSelectionOnce() {
        let now = Date(), at = now.timeIntervalSince1970
        let launches = [ContinueActivity.Launch(at: at, root: "root-one", source: .claude, target: .codex),
                        .init(at: at + 5, root: "root-one", source: .claude, target: .codex),
                        .init(at: at, root: "root-two", source: .codex, target: .claude)]
        func pickup(_ root: String, _ actor: String, _ time: Double, _ selection: String = "session") -> MemoryJSON {
            .object(["workspace": .string(root), "actor": .string(actor), "timestamp": .number(time), "selection": .string(selection), "outcome": .string("found")])
        }
        let counts = ContinueActivity.counts(launches, since: now.addingTimeInterval(-1), until: now.addingTimeInterval(1000), pickups: [
            pickup("root-one", "codex", at + 10), pickup("root-two", "codex", at + 15),
            pickup("root-two", "claude-code", at + 601), pickup("root-two", "claude-code", at + 5, "default")])
        #expect(counts["continue_launches"]?["claude_to_codex"]?.number == 2)
        #expect(counts["continue_launches_read"]?["claude_to_codex"]?.number == 1)
        #expect(counts["continue_launches_read"]?["codex_to_claude"]?.number == 0)
        #expect(!String(describing: counts).contains("root-one"))
    }
    @Test func failedOrUnknownPickupsCannotProveAHandOffWasRead() {
        let now = Date(), at = now.timeIntervalSince1970
        let launch = ContinueActivity.Launch(at: at, root: "fixture-root", source: .claude, target: .codex)
        for outcome in ["none", "unavailable", "unknown", "", "found", "stale"] {
            var pickup: [String: MemoryJSON] = ["workspace": .string(launch.root), "actor": .string("codex"),
                "timestamp": .number(at + 1), "selection": .string("session")]
            if !outcome.isEmpty { pickup["outcome"] = .string(outcome) }
            let counts = ContinueActivity.counts([launch], since: now, until: now.addingTimeInterval(10), pickups: [.object(pickup)])
            #expect(counts["continue_launches_read"]?["claude_to_codex"]?.number == (["found", "stale"].contains(outcome) ? 1 : 0))
        }
    }
    @Test func userContinuationUsesOneWriterAndRefusesOffAndExcludedFolders() async throws {
        let (repo, client, original) = try await WorkNoteTests().fixture()
        var row = original; row.finishedEnding = TurnEnding(kind: .finished, at: row.endedAt, record: 2)
        let runner = WorkNoteRunner(quietSeconds: 1000)
        let input = WorkNoteTests().input([row])
        let result = await runner.ensureNote(row, input: input, client: client, labels: MemoryLabels())
        #expect(result?.id.hasPrefix("work_") == true)
        #expect(await runner.noteID(session: row.id) == result?.id)
        try await client.setGlobalWorkNotes(false)
        #expect(await runner.ensureNote(row, input: input, client: client, labels: MemoryLabels()) == nil)
        try await client.setGlobalWorkNotes(true)
        try await client.excludeWorkNotes(path: repo.path, excluded: true)
        #expect(await runner.ensureNote(row, input: input, client: client, labels: MemoryLabels()) == nil)
    }
    @MainActor @Test func pendingNotesStayOfferedAtThirtyAndNinetySecondsWithoutWriting() async throws {
        let (_, client, original) = try await WorkNoteTests().fixture()
        let locations = ContinueLocations()
        for age in [30.0, 90.0, 121.0] {
            var row = original
            row.resumeDirectorySource = .recorded
            row.resumeCommand = "codex resume " + Shell.quote(row.sessionId)
            row.endedAt = Date().addingTimeInterval(-age)
            row.finishedEnding = TurnEnding(kind: .finished, at: row.endedAt, record: 2)
            await locations.check(row, input: WorkNoteTests().input([row]), client: client, force: true)
            #expect((locations.entry(row) != nil) == (age < 120))
            #expect(try await client.globalWorkNotesStatus()["stored"]?.number == 0)
        }
    }

    private actor Signal {
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if opened { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func open() {
            opened = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
    }

    @MainActor @Test func lateContinuationOfferCannotOverwriteNewerSheetOrOpenDuringPrivacyOrQuit() async throws {
        let (_, client, original) = try await WorkNoteTests().fixture()
        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("continue-offer-race")))
        model.terminate = {}
        model.inventory.agents = [
            AgentStatus(kind: .claude, homeExists: true, cliPath: "/fixture/claude", version: "2.1.0",
                        homePath: "/fixture/.claude", dataSizeBytes: 0, lastActivity: nil),
            AgentStatus(kind: .codex, homeExists: true, cliPath: "/fixture/codex", version: "0.160.0",
                        homePath: "/fixture/.codex", dataSizeBytes: 0, lastActivity: nil)
        ]
        var sessionA = original
        sessionA.sessionId = "session-a"
        sessionA.resumeDirectorySource = .recorded
        sessionA.endedAt = Date().addingTimeInterval(-10)
        sessionA.finishedEnding = TurnEnding(kind: .finished, at: sessionA.endedAt, record: 2)
        var sessionB = sessionA
        sessionB.sessionId = "session-b"
        let input = WorkNoteTests().input([sessionA, sessionB])
        await model.continueLocations.check(sessionA, input: input, client: client, force: true)
        await model.continueLocations.check(sessionB, input: input, client: client, force: true)

        // 1. Slow offer for sessionA must not overwrite newer offer for sessionB.
        let gateA = Signal()
        let taskA = try #require(model.startContinuationOffer(sessionA, target: .claude) { _, _, _ in
            await gateA.wait()
            return (id: "work_a", root: "root_a")
        })
        let taskB = try #require(model.startContinuationOffer(sessionB, target: .codex) { _, _, _ in
            (id: "work_b", root: "root_b")
        })
        await taskB.value
        #expect(model.pendingContinuation?.note == "work_b")
        #expect(model.pendingContinuation?.target == .codex)
        await gateA.open()
        await taskA.value
        #expect(model.pendingContinuation?.note == "work_b")
        #expect(model.pendingContinuation?.target == .codex)

        // 2. Enabling Privacy Mode clears pendingContinuation and discards in-flight offers.
        let gatePrivacy = Signal()
        let taskPrivacy = try #require(model.startContinuationOffer(sessionA, target: .claude) { _, _, _ in
            await gatePrivacy.wait()
            return (id: "work_privacy", root: "root_a")
        })
        model.privacyMode = true
        #expect(model.pendingContinuation == nil)
        await gatePrivacy.open()
        await taskPrivacy.value
        #expect(model.pendingContinuation == nil)
        model.privacyMode = false

        // 3. Quitting clears pendingContinuation and discards in-flight offers.
        model.pendingContinuation = ContinueRequest(session: sessionB, target: .codex, note: "work_b", root: "root_b")
        let gateQuit = Signal()
        let taskQuit = try #require(model.startContinuationOffer(sessionA, target: .claude) { _, _, _ in
            await gateQuit.wait()
            return (id: "work_quit", root: "root_a")
        })
        model.quit()
        #expect(model.pendingContinuation == nil)
        await gateQuit.open()
        await taskQuit.value
        #expect(model.pendingContinuation == nil)
    }

}
