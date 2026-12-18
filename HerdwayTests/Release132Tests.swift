import Foundation
import Testing
@testable import Herdway

@Suite(.serialized, .sandboxedWrites)
struct Release132ProcessTests {
    @Test func anExcessiveCommandCannotReturnAnUnboundedSuccessfulAnswer() async throws {
        let result = try await Shell.run("/bin/dd", ["if=/dev/zero", "bs=65536", "count=272"],
                                         env: ["PATH": "/usr/bin:/bin"], timeout: 10)
        #expect(!result.succeeded)
        #expect(result.outputLimitExceeded)
        #expect(!result.timedOut)
        #expect(result.stdout.count + result.stderr.count <= 16 << 20)
    }

    @Test func stdoutAndStderrShareOneRetentionBudget() {
        let collector = Shell.OutputCollector()
        collector.append(Data(repeating: 65, count: 9 << 20), isErr: false)
        collector.append(Data(repeating: 66, count: 9 << 20), isErr: true)
        #expect(collector.out.count + collector.err.count <= 16 << 20)
        #expect(collector.outputLimitExceeded)
    }

    @Test func anExactLimitIsCompleteAndLaterBytesAreRefused() {
        let collector = Shell.OutputCollector(maximumBytes: 4)
        collector.append(Data([0, 1]), isErr: false)
        collector.append(Data([2, 3]), isErr: true)
        #expect(!collector.outputLimitExceeded)
        collector.append(Data([4]), isErr: true)
        collector.append(Data([5, 6]), isErr: false)
        #expect(collector.outputLimitExceeded)
        #expect(collector.out == Data([0, 1]))
        #expect(collector.err == Data([2, 3]))
    }

    @Test func smallCommandOutputIsUnchanged() async throws {
        let result = try await Shell.run("/bin/sh", ["-c", "printf 'answer'; printf 'diagnostic' >&2"],
                                         env: ["PATH": "/usr/bin:/bin"], timeout: 5)
        #expect(result.succeeded)
        #expect(result.stdoutString == "answer")
        #expect(result.stderrString == "diagnostic")
    }

    @Test func incompleteGitOutputNeverBecomesACleanCheckout() async throws {
        let root = TestSandbox.tempDirectory("git-output-limit")
        let checkout = await GitPass.ask(root: root.path, relatives: ["file.swift"], since: .distantPast,
                                        signature: "fixture", run: { _, _, _ in
            ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0,
                        outputLimitExceeded: true)
        })
        #expect(checkout.failure == .failed("git output exceeded the read limit; the check is incomplete"))
        #expect(checkout.asked.isEmpty)
        #expect(!checkout.logRead)
    }

    @Test func aTruncatedProcessListCannotProduceAnOrphanCandidate() {
        // A child printed before its parent is not evidence that its parent has exited.
        let child = Data("123 456 0.0 1024 00:10 /usr/bin/node server.js\n".utf8)
        let complete = ShellResult(status: 0, stdout: child, stderr: Data(), timedOut: false, duration: 0)
        #expect(ProcessMonitor.parsePS(complete).count == 1)
        let truncated = ShellResult(status: 0, stdout: child, stderr: Data(), timedOut: false, duration: 0,
                                    outputLimitExceeded: true)
        #expect(ProcessMonitor.parsePS(truncated).isEmpty)
        let timedOut = ShellResult(status: 0, stdout: child, stderr: Data(), timedOut: true, duration: 5)
        #expect(ProcessMonitor.parsePS(timedOut).isEmpty)
    }

    @Test func aDefaultFixtureIndexerReadsNoAgentHome() async {
        let root = TestSandbox.tempDirectory("isolated-indexer")
        let indexer = TestSandbox.sessionIndexer(cacheDirectory: root)
        let pass = await indexer.pass(previous: SessionIndex(), historyDays: 1, progress: { _ in })
        #expect(pass.index.sessions.isEmpty)
        #expect(pass.index.fileFingerprints.isEmpty)
    }
}

@MainActor
@Suite(.serialized, .sandboxedWrites)
struct Release132PreferenceTests {
    @Test func scriptedPreferencesAndViewChoicesNeverWriteThrough() throws {
        let domain = TestSandbox.defaultsDomain("preview-isolation")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        var original = Preferences.Stored()
        original.whatsNewSeen = 5
        original.autoBenchStdio = false
        let originalData = try JSONEncoder().encode(original)
        defaults.set(originalData, forKey: Preferences.key)
        defaults.set(240.0, forKey: "herdway.sessions.detailHeight")
        defaults.set("project=0", forKey: SessionColumnChoices.defaultsKey)
        // Supply the effective values in a private domain. NSArgumentDomain is process-wide even
        // on a suite instance; mutating it would override concurrent fixtures' preference reads.
        // The packaged preview check exercises actual launch-argument precedence separately.
        let store = Preferences.makeStore(defaults: defaults, hostingTests: false, scripted: true)
        let preferences = Preferences(defaults: store)
        #expect(!preferences.autoBenchStdio)
        #expect(store.double(forKey: "herdway.sessions.detailHeight") == 240)
        #expect(store.string(forKey: SessionColumnChoices.defaultsKey) == "project=0")
        preferences.whatsNewSeen = WhatsNew.edition
        store.set(300.0, forKey: "herdway.sessions.detailHeight")
        store.set("project=1", forKey: SessionColumnChoices.defaultsKey)
        #expect(Preferences(defaults: store).whatsNewSeen == WhatsNew.edition)
        #expect(store.double(forKey: "herdway.sessions.detailHeight") == 300)
        #expect(store.string(forKey: SessionColumnChoices.defaultsKey) == "project=1")
        let saved = try #require(defaults.persistentDomain(forName: domain))
        #expect(saved[Preferences.key] as? Data == originalData)
        #expect(saved["herdway.sessions.detailHeight"] as? Double == 240)
        #expect(saved[SessionColumnChoices.defaultsKey] as? String == "project=0")
    }

    @Test func ordinaryLaunchesStillPersistToTheirOriginalStore() {
        let defaults = MemoryDefaults()
        let store = Preferences.makeStore(defaults: defaults, hostingTests: false, scripted: false)
        #expect(store === defaults)
        Preferences(defaults: store).whatsNewSeen = WhatsNew.edition
        #expect(Preferences(defaults: defaults).whatsNewSeen == WhatsNew.edition)
    }

    @Test func testHostsIgnoreSavedOrScriptedPreferences() throws {
        let defaults = MemoryDefaults()
        var original = Preferences.Stored()
        original.firstLaunchDone = true
        defaults.set(try JSONEncoder().encode(original), forKey: Preferences.key)
        let store = Preferences.makeStore(defaults: defaults, hostingTests: true, scripted: true)
        #expect(store.data(forKey: Preferences.key) == nil)
        #expect(!Preferences(defaults: store).firstLaunchDone)
    }
}
