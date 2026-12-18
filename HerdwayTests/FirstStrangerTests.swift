import Testing
import Foundation
import SwiftUI
@testable import Herdway

// The manual update path is a publisher address and a browser link, never an installer. These checks use
// injected answers, so they exercise failure/cancellation without contacting a host or changing a setting.
@Suite struct ManualUpdateDeliveryTests {
    @Test func previewsAndCandidatesCannotBecomeStableUpdateOffers() throws {
        for channel in ["preview", "candidate", "unknown", NSNull(), 1] as [Any] {
            let data = try JSONSerialization.data(withJSONObject: ["build": 999, "channel": channel])
            #expect(UpdateFeed.decode(data) == .failure(.unqualifiedChannel))
        }
        for object in [["build": 2], ["build": 2, "channel": "stable"]] as [[String: Any]] {
            let data = try JSONSerialization.data(withJSONObject: object)
            #expect(try UpdateFeed.decode(data).get().build == 2)
        }
    }

    @Test func publisherAndDownloadAddressesRejectAmbiguousOrCredentialedURLs() throws {
        let invalid = ["https://", "https://?feed=1", "https://host/path with space", "https://host/path\nnext",
                       "https://user:password@host/feed", "https://host/feed#other", "https://host:0/feed",
                       "https://host:65536/feed", "https://host:wrong/feed", "https://host\\other/feed"]
        for address in invalid {
            #expect(UpdateFeedAddress.parse(address) == .refused(.invalidAddress), "accepted \(address)")
            let data = try JSONSerialization.data(withJSONObject: ["build": 2, "dmg": address])
            let feed = try UpdateFeed.decode(data).get()
            #expect(feed.dmg == nil, "offered \(address)")
        }
        for address in ["https://example.org/feed.json", "HTTPS://example.org/feed.json?channel=stable", "https://[::1]:8443/feed"] {
            guard case .feed = UpdateFeedAddress.parse(address) else { Issue.record("refused \(address)"); continue }
        }
        #expect(UpdateFeedAddress.parse("http://example.org/feed") == .refused(.notHTTPS(host: "example.org")))
    }

    @Test func feedUsesOnlyASCIIHexForAnImageChecksum() throws {
        for digest in [String(repeating: "a", count: 64), String(repeating: "F", count: 64)] {
            let data = try JSONSerialization.data(withJSONObject: ["build": 2, "sha256": digest])
            #expect(try UpdateFeed.decode(data).get().sha256 == digest.lowercased())
        }
        for digest in [String(repeating: "Ａ", count: 64), String(repeating: "1", count: 63), String(repeating: "g", count: 64)] {
            let data = try JSONSerialization.data(withJSONObject: ["build": 2, "sha256": digest])
            #expect(try UpdateFeed.decode(data).get().sha256 == nil)
        }
    }

    @Test func aCheckIsOneAnonymousRequestAndDoesNotFollowARedirect() async throws {
        let url = try #require(URL(string: "https://example.org/feed.json"))
        let state = await UpdateCheck.run(url: url, current: BuildStamp(version: "1.0.0", build: "1")) { request in
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "Herdway")
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(), HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil,
                                           headerFields: ["Location": "http://another.example/feed"])!)
        }
        #expect(state == .failed(.redirected(host: "example.org", to: "another.example")))
    }

    @Test func anOlderOSOrOlderBuildIsNeverOfferedADownload() throws {
        let url = try #require(URL(string: "https://example.org/Herdway.dmg"))
        let current = BuildStamp(version: "1.0.0", build: "5")
        let feed = UpdateFeed(build: 6, dmg: url, minimumSystemVersion: "14.0")
        let state = UpdateCheck.compare(feed, host: "example.org", current: current)
        #expect(UpdateCheckCopy.download(state, system: OperatingSystemVersion(majorVersion: 13, minorVersion: 7, patchVersion: 0)) == nil)
        #expect(UpdateCheckCopy.download(state, system: OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0)) == url)
        #expect(UpdateCheckCopy.download(UpdateCheck.compare(UpdateFeed(build: 4, dmg: url), host: "example.org", current: current)) == nil)
    }

    @MainActor @Test func missingOrRefusedAddressesMakeNoRequest() {
        for address in [UpdateFeedAddress.notConfigured, .refused(.invalidAddress)] {
            let checker = UpdateChecker(address: address, fetch: { _ in
                Issue.record("an unconfigured update check made a request")
                throw URLError(.badURL)
            })
            #expect(checker.check() == nil)
            #expect(checker.state == address.initialState)
        }
    }

    @MainActor @Test func cancellingAWindowDiscardsAnUncooperativeLateAnswer() async throws {
        let url = try #require(URL(string: "https://example.org/feed"))
        let checker = UpdateChecker(address: .feed(url), current: BuildStamp(version: "1.0.0", build: "1"), fetch: { _ in
            try? await Task.sleep(for: .milliseconds(20))
            return (Data(#"{"build":2}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let task = try #require(checker.check())
        checker.cancel()
        await task.value
        #expect(checker.state == .notChecked(host: "example.org"))
    }
}

// Round 8, the first stranger: what a person who did not build Herdway meets when a DMG reaches them — the welcome
// that says what is about to happen before macOS asks, the automatic bench that no longer starts anyone's servers
// before they have been asked, the Help menu, the diagnostic report, and the version a report names.

/// A model whose preferences live in a throwaway domain, so answering the welcome in a test does not answer it
/// for the person running the suite.
@MainActor
private func isolatedModel() -> (model: AppModel, prefs: Preferences, defaults: UserDefaults, suite: String) {
    let suite = TestSandbox.defaultsDomain()
    let defaults = TestDefaults.make(domain: suite)
    let prefs = Preferences(defaults: defaults)
    return (AppModel(preferences: prefs), prefs, defaults, suite)
}

@MainActor
private final class Flag { var value = false }

private func stdioServer(_ command: String = "/usr/bin/true") -> MCPServerRecord {
    MCPScanner.record(name: "probe", fields: MCPFields(json: ["command": command]),
                      agent: .claude, scope: .user, projectPath: nil, pluginId: nil,
                      sourceFile: "/nonexistent/.claude.json", enabled: true, enabledReason: nil)
}

// MARK: - The welcome holds the scan, and only until it is answered

@MainActor
@Suite(.sandboxedWrites) struct WelcomeGateTests {
    /// The launch scan parks on the welcome just before the folder probe, so the macOS dialogs come after the
    /// sentence that explains them, and the answer is what the rest of the launch acts on.
    @Test func theScanWaitsForTheWelcomeThenRecordsTheAnswer() async throws {
        let (model, prefs, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(model.needsWelcome, "a first launch with no recorded answer opens on the welcome")

        let passed = Flag()
        let scan = Task { @MainActor in
            await model.awaitWelcome(folders: [.documents, .desktop], agents: [.claude, .codex])
            passed.value = true
        }
        for _ in 0..<100 where !model.showWelcome { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.showWelcome)
        #expect(model.welcomeFolders == [.documents, .desktop])
        #expect(model.welcomeAgents == [.claude, .codex])
        try await Task.sleep(for: .milliseconds(150))
        #expect(!passed.value, "the scan went on to the folder probe while the welcome was still up")

        model.finishWelcome(autoBench: false)
        await scan.value
        #expect(passed.value)
        #expect(!model.showWelcome)
        #expect(prefs.firstLaunchDone && !prefs.autoBenchStdio)
        #expect(!model.needsWelcome, "the welcome came back after it had been answered")
        let reloaded = Preferences(defaults: defaults)
        #expect(reloaded.firstLaunchDone && !reloaded.autoBenchStdio, "the answer was not persisted")
    }

    /// The order is the feature: macOS's folder dialogs come after the sentence that explains them. The probe here
    /// is the test's own and is asked for no folder, so nothing is opened and no dialog is raised.
    @Test func macOSIsAskedForFoldersOnlyAfterTheWelcome() async throws {
        let (model, _, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = FolderAccessProbe()
        model.folderProbe = probe
        let scan = Task { @MainActor in await model.askForFolders([], agents: []) }
        for _ in 0..<100 where !model.showWelcome { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.showWelcome)
        try await Task.sleep(for: .milliseconds(100))
        #expect(probe.snapshot().isEmpty, "the folder probe ran while the welcome was still up")
        model.finishWelcome(autoBench: true)
        _ = await scan.value
        #expect(probe.snapshot().count == ProtectedFolder.allCases.count, "the probe never ran after the welcome")
    }

    /// AppKit ignores a quit while a sheet is attached, so a person at the welcome could not leave. Quitting now
    /// closes the sheet, records no answer, runs no folder probe on the way out, and then quits.
    @Test func quittingFromTheWelcomeProbesNothingAndQuits() async throws {
        let (model, prefs, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = FolderAccessProbe()
        model.folderProbe = probe
        let terminated = Flag()
        model.terminate = { terminated.value = true }
        let scan = Task { @MainActor in await model.askForFolders([], agents: []) }
        for _ in 0..<100 where !model.showWelcome { try await Task.sleep(for: .milliseconds(10)) }
        model.quit()
        _ = await scan.value
        #expect(probe.snapshot().isEmpty, "the folder probe ran on the way out")
        #expect(!model.showWelcome)
        #expect(!prefs.firstLaunchDone, "quitting was recorded as an answer")
        for _ in 0..<100 where !terminated.value { try await Task.sleep(for: .milliseconds(10)) }
        #expect(terminated.value, "quit never reached terminate")
    }

    /// Help ▸ Welcome over the first-launch welcome must not replace the folders it is about to ask for with the
    /// answers so far, of which there are none yet.
    @Test func reopeningOverTheFirstWelcomeKeepsItsFolders() async throws {
        let (model, _, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let scan = Task { @MainActor in await model.awaitWelcome(folders: [.documents], agents: [.claude]) }
        for _ in 0..<100 where !model.showWelcome { try await Task.sleep(for: .milliseconds(10)) }
        model.reopenWelcome()
        #expect(model.welcomeFolders == [.documents])
        model.finishWelcome(autoBench: false)
        await scan.value
    }

    /// Once per process, whatever the preferences say: a rescan must not put the sheet up again.
    @Test func aSecondScanDoesNotAskAgain() async {
        let (model, _, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = Task { @MainActor in await model.awaitWelcome(folders: [], agents: []) }
        for _ in 0..<100 where !model.showWelcome { try? await Task.sleep(for: .milliseconds(10)) }
        model.welcomeClosedWithoutAnswer()
        await first.value
        // Not answered, so a later launch asks again — but not this process.
        #expect(!model.needsWelcome)
        await model.awaitWelcome(folders: [], agents: [])
        #expect(!model.showWelcome)
    }

    /// The window closed under the sheet. The scan goes on — an empty window with nothing to say why would be
    /// worse — but nothing is recorded, so the welcome comes back next launch and no server is started meanwhile.
    @Test func closingTheWindowLetsTheScanGoOnButRecordsNothing() async {
        let (model, prefs, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let scan = Task { @MainActor in await model.awaitWelcome(folders: [.downloads], agents: []) }
        for _ in 0..<100 where !model.showWelcome { try? await Task.sleep(for: .milliseconds(10)) }
        model.welcomeClosedWithoutAnswer()
        await scan.value
        #expect(!prefs.firstLaunchDone)
        #expect(!AppModel.mayBenchOnItsOwn(prefs))
        #expect(!Preferences(defaults: defaults).firstLaunchDone)
    }

    /// The automatic bench started every configured stdio server after the first scan of the first launch,
    /// before anything on screen had said it would. It now needs the welcome's answer as well as the setting.
    @Test func noServerIsStartedBeforeTheWelcomeIsAnswered() async {
        let (model, prefs, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(prefs.autoBenchStdio, "the setting's default is on; the welcome is what makes it a choice")
        model.inventory.mcpServers = [stdioServer()]
        #expect(AppModel.benchIsDue(model.inventory.mcpServers[0], result: nil), "the fixture must be a server the bench would take")
        await model.autoBenchIfNeeded()
        #expect(model.benchResults.isEmpty, "a server was started before the welcome was answered")

        prefs.firstLaunchDone = true
        #expect(AppModel.mayBenchOnItsOwn(prefs))
        prefs.autoBenchStdio = false
        #expect(!AppModel.mayBenchOnItsOwn(prefs))
    }

    /// A card that says "Herdway benches stdio servers automatically after each scan" is a promise; with the
    /// automatic bench off it told a person to wait for a run that was never coming.
    @Test func anUnmeasuredServerSaysWhatWillHappenToIt() async {
        var inv = Inventory()
        inv.mcpServers = [stdioServer()]
        func detail(autoBench: Bool) async -> String? {
            await DoctorEngine().diagnose(inventory: inv, sessions: SessionIndex(), forecasts: [:], bench: [:],
                                          disk: DiskReport(), environment: [:], autoBench: autoBench)
                .first { $0.id.hasPrefix("mcp.unmeasured.") }?.detail
        }
        let on = await detail(autoBench: true), off = await detail(autoBench: false)
        #expect(on?.contains("automatically after each scan") == true)
        #expect(off?.contains("only when you ask") == true)
        #expect(off?.contains("automatically after each scan") == false)
    }
}

// MARK: - What the welcome says

@Suite struct WelcomeCopyTests {
    @Test func itNamesTheAgentsItFound() {
        #expect(WelcomeCopy.agents([.claude]).hasSuffix("Found on this Mac: Claude Code."))
        #expect(WelcomeCopy.agents([.claude, .codex, .antigravity]).hasSuffix("Found on this Mac: Claude Code, Codex and Antigravity."))
        let none = WelcomeCopy.agents([])
        #expect(none.contains("~/.claude") && !none.contains("Found on this Mac"))
    }

    /// The folders macOS is about to ask about, in the order the dialogs come, and never a folder it will not ask
    /// about — a sentence naming Downloads for a Mac whose projects are all in Documents would teach a person to
    /// expect a dialog that never comes.
    @Test func itNamesExactlyTheFoldersMacOSWillAskAbout() {
        #expect(WelcomeCopy.folders([]).contains("nothing to ask you about"))
        let one = WelcomeCopy.folders([.documents])
        #expect(one.contains("projects in Documents.") && one.contains("that folder, so it may ask you once"))
        #expect(!one.contains("Desktop") && !one.contains("Downloads"))
        let three = WelcomeCopy.folders([.downloads, .desktop, .documents])
        #expect(three.contains("projects in Desktop, Documents and Downloads."))
        #expect(three.contains("may ask you once about each"))
    }

    @Test func aCopyThatWillNotBeThereNextTimeSaysSo() {
        #expect(WelcomeCopy.location(.diskImage)?.contains("disk image") == true)
        #expect(WelcomeCopy.location(.translocated)?.contains("Applications") == true)
        #expect(WelcomeCopy.location(.applications) == nil)
        #expect(WelcomeCopy.location(.elsewhere("/Users/x/Tools/Herdway.app")) == nil)
    }

    @Test func installLocationsAreToldApart() {
        #expect(InstallLocation.classify("/Volumes/Herdway 1.0.0/Herdway.app", readOnlyVolume: true) == .diskImage)
        #expect(InstallLocation.classify("/private/var/folders/x1/abc/T/AppTranslocation/6F1E/d/Herdway.app", readOnlyVolume: true) == .translocated)
        #expect(InstallLocation.classify("/Applications/Herdway.app", readOnlyVolume: false) == .applications)
        #expect(InstallLocation.classify("/Users/x/Applications/Herdway.app", readOnlyVolume: false) == .applications)
        #expect(InstallLocation.classify("/Users/x/Downloads/Herdway.app", readOnlyVolume: false) == .elsewhere("/Users/x/Downloads/Herdway.app"))
        #expect(InstallLocation.diskImage.isTemporary && InstallLocation.translocated.isTemporary)
        #expect(!InstallLocation.applications.isTemporary)
    }

    /// A second disk is under `/Volumes` too. An installed copy there was called the disk image, and its sidebar
    /// said "Running a temporary copy" on every launch with nothing that could clear it.
    @Test func aCopyOnASecondDiskIsNotTheDiskImage() {
        #expect(InstallLocation.classify("/Volumes/SSD/Applications/Herdway.app", readOnlyVolume: false) == .applications)
        #expect(InstallLocation.classify("/Volumes/SSD/Tools/Herdway.app", readOnlyVolume: false) == .elsewhere("/Volumes/SSD/Tools/Herdway.app"))
        #expect(!InstallLocation.classify("/Volumes/SSD/Tools/Herdway.app", readOnlyVolume: false).isTemporary)
    }

    @Test func namesAreJoinedTheWayTheRestOfTheAppJoinsThem() {
        #expect(Format.list([]) == "")
        #expect(Format.list(["A"]) == "A")
        #expect(Format.list(["A", "B"]) == "A and B")
        #expect(Format.list(["A", "B", "C"]) == "A, B and C")
    }
}

// MARK: - The Overview with nothing to measure

@Suite struct OverviewEmptyCopyTests {
    /// Cursor's desktop history is supported without claiming token measurements or quota.
    @Test func aCursorOnlyMacIsToldWhichHistoryIsSupported() {
        let text = OverviewEmptyCopy.verdict(installed: [.cursor])
        #expect(text.hasPrefix("No local Cursor conversations indexed yet."))
        #expect(text.contains("desktop conversation history"))
        #expect(text.contains("token counts and quota are unavailable"))
        #expect(!text.contains("cannot read"))
    }

    /// Only the agents this Mac has, and as a choice: "run Claude Code or Codex", not all five.
    @Test func aMacWithAReadableAgentIsToldToRunOneOfItsOwn() {
        #expect(OverviewEmptyCopy.verdict(installed: [.claude, .cursor]) == "No sessions indexed yet. Use Claude Code or Cursor in a project, then refresh.")
        #expect(OverviewEmptyCopy.verdict(installed: [.claude, .codex]) == "No sessions indexed yet. Use Claude Code or Codex in a project, then refresh.")
        #expect(OverviewEmptyCopy.verdict(installed: []).hasPrefix("No local agent records yet."))
        #expect(AgentKind.allCases.filter { !$0.sessionsReadable }.isEmpty)
        #expect(Format.list(["A", "B", "C"], conjunction: "or") == "A, B or C")
    }
}

// MARK: - No local quota

@Suite struct QuotaEmptyCopyTests {
    /// Running an unsupported agent's usage view cannot make its quota appear in Herdway.
    @Test(arguments: [AgentKind.cursor, .opencode, .copilot])
    func unsupportedQuotaLeadsToUsefulConfiguration(_ agent: AgentKind) {
        let copy = QuotaEmptyCopy.make(installed: [agent], isScanning: false)
        #expect(copy.title == "Quota unavailable for \(agent.displayName)")
        #expect(copy.action == .inventory)
        #expect(copy.usageAgents.isEmpty)
        #expect(copy.detail?.contains("Claude Code and Codex") == true)
        #expect(copy.detail?.contains("rescan") == false)
    }

    @Test func supportedAgentsGetTheirOwnNextStepWithoutARefreshPromise() {
        let claude = QuotaEmptyCopy.make(installed: [.claude, .cursor], isScanning: false)
        #expect(claude.usageAgents == [.claude])
        #expect(claude.usageAgents.first?.quotaUsageURL?.absoluteString == "https://claude.ai/settings/usage")
        #expect(claude.detail?.contains("does not refresh that cache") == true)

        let codex = QuotaEmptyCopy.make(installed: [.codex], isScanning: false)
        #expect(codex.usageAgents == [.codex])
        #expect(codex.usageAgents.first?.quotaUsageURL?.absoluteString == "https://chatgpt.com/codex/settings/usage")

        let both = QuotaEmptyCopy.make(installed: [.claude, .codex], isScanning: false)
        #expect(both.usageAgents == [.claude, .codex])
        #expect(both.action == nil)
    }

    @Test func noAgentsLeadsToDetectionDetails() {
        let copy = QuotaEmptyCopy.make(installed: [], isScanning: false)
        #expect(copy.title == "No local quota source yet")
        #expect(copy.action == .agents)
        #expect(copy.usageAgents.isEmpty)
    }

    @Test func unfinishedScanNeverClaimsQuotaIsUnavailable() {
        let scenarios: [[AgentKind]] = [[], [.cursor], [.claude, .codex]]
        for agents in scenarios {
            let copy = QuotaEmptyCopy.make(installed: agents, isScanning: true)
            #expect(copy.title == ScanCopy.scanning(.quota))
            #expect(copy.detail == nil && copy.action == nil)
            #expect(copy.usageAgents.isEmpty)
        }
    }
}

// MARK: - Help

@Suite struct HelpGuideTests {
    @Test func everyTopicIsThereOnceWithSomethingToSay() {
        let topics = HelpGuide.topics()
        #expect(topics.map(\.id) == HelpTopic.ID.allCases)
        for topic in topics {
            #expect(!topic.title.isEmpty)
            #expect(!topic.blocks.isEmpty, "\(topic.id) is empty")
        }
    }

    /// The keys are read from the table the Go menu and the palette are built from, so a chord added there is
    /// documented here without anyone remembering to.
    @Test func theKeyboardTopicListsEveryChordTheMenusAnswer() throws {
        let topic = try #require(HelpGuide.topics().first { $0.id == .shortcuts })
        let keys = topic.blocks.flatMap { block -> [String] in
            if case .keys(let rows) = block { return rows.map(\.keys) } else { return [] }
        }
        for shortcut in HerdwayShortcut.all { #expect(keys.contains(shortcut.label), "\(shortcut.label) is not documented") }
        #expect(keys.contains("⌘K") && keys.contains("⌘R"))
    }

    /// The Help menu used to open the team's product brief, which pointed at files that exist only in the
    /// repository. Nothing a person with only the app can reach is allowed to do that again.
    @Test func theGuideNeverPointsAtTheRepository() {
        let text = HelpGuide.topics().flatMap(\.blocks).map { block -> String in
            switch block {
            case .paragraph(let s): s
            case .bullets(let items): items.joined(separator: "\n")
            case .keys(let rows): rows.map(\.action).joined(separator: "\n")
            }
        }.joined(separator: "\n")
        for forbidden in ["docs/", "PRIORITIES", "OPEN_QUESTIONS", "BUILD_BRIEF", "willingness to pay"] {
            #expect(!text.contains(forbidden), "the guide mentions \(forbidden)")
        }
        #expect(Bundle.main.url(forResource: "BUILD_BRIEF", withExtension: "md") == nil, "the brief is still in the app bundle")
    }

    /// Every paragraph renders as inline Markdown; a stray `**` would print its asterisks instead.
    @MainActor @Test func everyParagraphRendersWithoutLeftoverMarkup() {
        for topic in HelpGuide.topics() {
            for block in topic.blocks {
                let strings: [String]
                switch block {
                case .paragraph(let s): strings = [s]
                case .bullets(let items): strings = items
                case .keys: strings = []
                }
                for s in strings {
                    let rendered = String(HelpTopicView.markdown(s).characters)
                    #expect(!rendered.contains("**"), "unrendered emphasis in \(topic.id): \(s.prefix(60))")
                    #expect(!rendered.contains("`"), "unrendered code span in \(topic.id): \(s.prefix(60))")
                }
            }
        }
    }

    /// The limits are said in one set of words: the Doctor's sheet and the guide read the same table.
    @Test func theGuideAndTheDoctorStateTheSameLimits() throws {
        let topic = try #require(HelpGuide.topics().first { $0.id == .limits })
        let paragraphs = topic.blocks.compactMap { block -> String? in if case .paragraph(let s) = block { s } else { nil } }
        #expect(paragraphs.count == HerdwayLimits.all.count)
        for (paragraph, limit) in zip(paragraphs, HerdwayLimits.all) {
            #expect(paragraph.contains(limit.text))
        }
    }

    @Test func theFolderTopicSaysWhatThisCopysSignatureMeans() throws {
        func text(adHoc: Bool?) throws -> String {
            let topic = try #require(HelpGuide.topics(adHoc: adHoc).first { $0.id == .folders })
            return topic.blocks.compactMap { block -> String? in if case .paragraph(let s) = block { s } else { nil } }.joined()
        }
        #expect(try text(adHoc: true).contains("asks about the folders once more after an update"))
        #expect(try text(adHoc: false).contains("keeps your answers for later versions"))
        let pending = try text(adHoc: nil)
        #expect(pending.contains("Files & Folders"))
        #expect(!pending.contains("signed with a certificate"))
    }
}

// MARK: - The diagnostic report

@Suite struct DiagnosticReportTests {
    /// Every section on every machine, so two reports can be read side by side — "none" is said, not left out.
    @Test func anEmptyMachineStillHasEverySection() {
        let text = DiagnosticReport.render(DiagnosticReportInput())
        for heading in ["Herdway diagnostic report", "App", "Signed", "Running", "macOS", "Agents", "  none found",
                        "Inventory", "Sessions", "Folders", "Last scan has not finished", "Doctor      no findings",
                        "MCP bench", "Settings", "Memory", "none recorded by macOS"] {
            #expect(text.contains(heading), "missing: \(heading)")
        }
    }

    /// The kind of a finding says what was found without saying where. Two id shapes put a path or a name second.
    @Test func findingKindsCarryNoPath() {
        #expect(DiagnosticReport.kind(ofFindingID: "mcp.secret.claude|user|github.GITHUB_TOKEN") == "mcp.secret")
        #expect(DiagnosticReport.kind(ofFindingID: "stray./Users/you/work/client-x/notes.tmp") == "stray")
        #expect(DiagnosticReport.kind(ofFindingID: "context.instr./Users/you/work/client-x/CLAUDE.md") == "context.instr")
        #expect(DiagnosticReport.kind(ofFindingID: "quota.claude-seven_day") == "quota")
        #expect(DiagnosticReport.kind(ofFindingID: "runtime.orphans") == "runtime.orphans")
        #expect(DiagnosticReport.kind(ofFindingID: "") == "other")
    }

    @Test func theHomeFolderIsShortenedWhereverItIsQuoted() {
        let home = "/Users/someone"
        #expect(DiagnosticReport.shortenHome("server exited: cannot open /Users/someone/.config/x.json", home: home)
                == "server exited: cannot open ~/.config/x.json")
        #expect(DiagnosticReport.shortenHome("/Users/someone", home: home) == "~")
        #expect(DiagnosticReport.shortenHome("/Users/someoneelse/x", home: home) == "/Users/someoneelse/x")
    }

    /// A bench failure is the server's own text — its stderr, an HTTP body, a URL — so the report names its kind.
    @Test func benchFailuresAreReportedByKindNotByText() {
        let kind = DiagnosticReport.benchFailureKind
        #expect(kind("server exited with status 1: Error: Cannot find module '/Users/ana/work/acme-payroll/mcp/index.js'") == "server exited with status 1")
        #expect(kind("server killed by signal 9") == "server killed by signal 9")
        #expect(kind("timed out after 30 s waiting for initialize") == "timed out after 30 s waiting for initialize")
        #expect(kind("command not found: /Users/ana/work/acme-payroll/bin/mcp") == "command not found")
        #expect(kind("authentication required (HTTP 401); log in with the agent's own `mcp login`") == "authentication required (HTTP 401)")
        #expect(kind("HTTP 500: {\"error\":\"internal\",\"tenant\":\"acme\"}") == "HTTP 500")
        #expect(kind("Unknown tool: acme_lookup (code -32601)") == "JSON-RPC error -32601")
        #expect(kind(#"Error Domain=NSURLErrorDomain Code=-1003 "A server with the specified hostname could not be found." UserInfo={NSErrorFailingURLStringKey=https://mcp.acme.example/?api_key=sk-123}"#)
                == "network error -1003")
        #expect(kind("invalid JSON-RPC response") == "invalid JSON-RPC response")
        #expect(kind("something new: /Users/ana/secret") == "failed (other)")
        #expect(kind("") == "failed, no message")
    }

    /// Through the model, not only the classifier: the report must take its bench lines from the kind.
    @MainActor
    @Test func aModelsReportCarriesNoBenchErrorText() {
        let model = AppModel()
        let s = stdioServer()
        model.inventory.mcpServers = [s]
        // `BenchStore` keeps the result of a server since removed from its config; the report counts what is configured now.
        model.benchResults["removed-server"] = MCPBenchResult(
            serverId: "removed-server", date: Date(), ok: true, error: nil, initializeMs: 10, toolsListMs: 5, totalMs: 20,
            toolCount: 1, resourceCount: 0, promptCount: 0, schemaBytes: 10, schemaTokensEstimate: 3, serverName: nil,
            serverVersion: nil, protocolVersion: nil, tools: [], stderrTail: "", resolvedCommand: nil, configFingerprint: nil)
        model.benchResults[s.id] = MCPBenchResult(
            serverId: s.id, date: Date(), ok: false,
            error: "server exited with status 1: Error: Cannot find module '/Users/ana/work/acme-payroll/mcp/index.js'",
            initializeMs: 0, toolsListMs: 0, totalMs: 40, toolCount: 0, resourceCount: 0, promptCount: 0, schemaBytes: 0,
            schemaTokensEstimate: 0, serverName: nil, serverVersion: nil, protocolVersion: nil, tools: [],
            stderrTail: "Error: Cannot find module '/Users/ana/work/acme-payroll/mcp/index.js'", resolvedCommand: nil,
            configFingerprint: nil)
        let text = DiagnosticReport.render(model.diagnosticReportInput(crashes: []))
        #expect(text.contains("0 measured · 1 failed"))
        #expect(text.contains("  server exited with status 1\n"))
        #expect(!text.contains("acme-payroll"))
    }

    /// A login the bench cannot give is not a server that failed: the Doctor says nothing about it, and the report sent
    /// with a bug said "1 failed".
    @MainActor
    @Test func aBenchLimitIsNotReportedAsAFailure() {
        let model = AppModel()
        let s = stdioServer()
        model.inventory.mcpServers = [s]
        model.benchResults[s.id] = MCPBenchResult(
            serverId: s.id, date: Date(), ok: false, error: "authentication required (HTTP 401): run the agent's mcp login",
            initializeMs: 0, toolsListMs: 0, totalMs: 40, toolCount: 0, resourceCount: 0, promptCount: 0, schemaBytes: 0,
            schemaTokensEstimate: 0, serverName: nil, serverVersion: nil, protocolVersion: nil, tools: [],
            stderrTail: "", resolvedCommand: nil, configFingerprint: nil)
        #expect(model.benchResults[s.id]?.isBenchLimit == true)
        let text = DiagnosticReport.render(model.diagnosticReportInput(crashes: []))
        #expect(text.contains("0 measured · 0 failed · 1 beyond what the bench can measure"), "\(text)")
        #expect(text.contains("  beyond the bench: authentication required (HTTP 401)\n"))
        #expect(DiagnosticReport.benchFailureKind("tools/list limit reached (2000 tools); more pages remain, so the inventory is incomplete")
                == "tools/list limit reached (2000 tools)")
    }

    /// The last error is an action's label and the system's message, which name servers, skills and paths.
    @MainActor
    @Test func theLastErrorIsMentionedButNotQuoted() {
        let model = AppModel()
        model.lastError = "Disable acme-github for Claude failed: “settings.json” couldn’t be saved in the folder “acme-payroll”."
        let text = DiagnosticReport.render(model.diagnosticReportInput(crashes: []))
        #expect(text.contains("an action failed"))
        #expect(!text.contains("acme"))
    }

    @MainActor
    @Test func aModelsReportNamesNoFindingByItsPath() {
        let model = AppModel()
        model.findings = [
            DoctorFinding(id: "stray./Users/you/secret-client/a.tmp", severity: .low, category: .hygiene, agent: nil,
                          title: "Stray file", detail: "", evidence: [], paths: ["/Users/you/secret-client/a.tmp"], fixes: []),
            DoctorFinding(id: "context.instr./Users/you/secret-client/CLAUDE.md", severity: .high, category: .context, agent: .claude,
                          title: "CLAUDE.md is oversized", detail: "", evidence: [], paths: [], fixes: []),
        ]
        let text = DiagnosticReport.render(model.diagnosticReportInput(crashes: []))
        #expect(!text.contains("secret-client"))
        #expect(text.contains("2 findings · 1 high · 1 low"))
        #expect(text.contains("context.instr ×1") && text.contains("stray ×1"))
    }
}

// MARK: - Crash reports

@Suite struct CrashReportTests {
    /// The shape macOS writes: a one-line JSON header, a newline, a JSON body. Offsets and symbols are from a
    /// real report of this app (2026-09-15, the arithmetic-overflow trap in `TokenEstimator.imageTokens`).
    static let ips: String = {
        let header = #"{"app_name":"Herdway","timestamp":"2026-09-15 14:12:57.00 -0400","app_version":"1.0.0","slice_uuid":"9fa7da79-c495-35f8-a39e-9d2db47852e8","build_version":"40","bug_type":"309","os_version":"macOS 27.0 (26A5388g)","name":"Herdway"}"#
        let body = #"{"exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP","codes":"0x1, 0x2"},"termination":{"indicator":"Trace/BPT trap: 5"},"faultingThread":1,"usedImages":[{"name":"libsystem_kernel.dylib"},{"name":"Herdway"}],"threads":[{"frames":[{"imageIndex":0,"imageOffset":4096}]},{"triggered":true,"frames":[{"imageIndex":1,"imageOffset":8787352,"symbol":"Swift runtime failure: arithmetic overflow","sourceFile":"/<compiler-generated>"},{"imageIndex":1,"imageOffset":8787352,"symbol":"static TokenEstimator.imageTokens(width:height:)","sourceFile":"TokenEstimator.swift","sourceLine":94},{"imageIndex":1,"imageOffset":7346104}]}]}"#
        return header + "\n" + body
    }()

    @Test func aReportIsSummarisedFromItsOwnHeaderAndFaultingThread() throws {
        let c = try #require(CrashReports.parse(Self.ips, file: "Herdway-2026-09-15-141257.ips"))
        #expect(c.appVersion == "1.0.0 (40)")
        #expect(c.sliceUUID == "9fa7da79-c495-35f8-a39e-9d2db47852e8")
        #expect(c.exception == "EXC_BREAKPOINT (SIGTRAP)")
        #expect(c.reason == "Swift runtime failure: arithmetic overflow", "the trap's own words say more than 'Trace/BPT trap: 5'")
        #expect(c.frames == ["Herdway +0x861598 Swift runtime failure: arithmetic overflow",
                             "Herdway +0x861598 static TokenEstimator.imageTokens(width:height:) (TokenEstimator.swift:94)",
                             "Herdway +0x7017b8"])
        let date = try #require(c.date)
        #expect(abs(date.timeIntervalSince1970 - 1_789_495_977) < 1)
    }

    @Test func somethingElseIsNotACrashReport() {
        #expect(CrashReports.parse("not json\nat all", file: "x") == nil)
        #expect(CrashReports.parse(#"{"app_name":"Herdway"}"#, file: "x") == nil, "a header with no body")
        #expect(CrashReports.isHerdwayReport("Herdway-2026-09-15-141257.ips"))
        #expect(CrashReports.isHerdwayReport("Herdway-2026-09-15-141257.000.ips"))
        #expect(!CrashReports.isHerdwayReport("HerdwayHelper-2026-09-15.ips"))
        #expect(!CrashReports.isHerdwayReport("opencode-2026-09-05-021613.ips"))
    }

    /// A newest report that does not parse must not hide the readable one behind it, nor let the report say
    /// "none recorded".
    @Test func anUnreadableReportIsNamedAndDoesNotHideTheNextOne() throws {
        let home = TestSandbox.tempDirectory("crash-home-unreadable")
        let root = home.appending(path: "Library/Logs/DiagnosticReports")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let now = Date()
        let broken = root.appending(path: "Herdway-broken.ips"), good = root.appending(path: "Herdway-good.ips")
        try "{ not the format".write(to: broken, atomically: true, encoding: .utf8)
        try Self.ips.write(to: good, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: broken.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)], ofItemAtPath: good.path)
        let found = CrashReports.scan(limit: 1, now: now, home: home)
        #expect(found.summaries.map(\.file) == ["Herdway-good.ips"])
        #expect(found.unreadable == ["Herdway-broken.ips"])
        var input = DiagnosticReportInput()
        input.unreadableCrashReports = found.unreadable
        let text = DiagnosticReport.render(input)
        #expect(!text.contains("none recorded"))
        #expect(text.contains("could not be read: Herdway-broken.ips"))
    }

    /// Both folders macOS uses, newest first, only Herdway's, only the last 30 days.
    @Test func theNewestReportsAreFoundInBothFolders() throws {
        let home = TestSandbox.tempDirectory("crash-home")
        let root = home.appending(path: "Library/Logs/DiagnosticReports")
        let retired = root.appending(path: "Retired")
        try FileManager.default.createDirectory(at: retired, withIntermediateDirectories: true)
        let now = Date()
        func write(_ dir: URL, _ name: String, age days: Double) throws {
            let url = dir.appending(path: name)
            try Self.ips.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86_400)], ofItemAtPath: url.path)
        }
        try write(root, "Herdway-new.ips", age: 0.1)
        try write(retired, "Herdway-older.ips", age: 2)
        try write(retired, "Herdway-ancient.ips", age: 45)
        try write(root, "Other-new.ips", age: 0.1)
        let found = CrashReports.recent(limit: 3, days: 30, now: now, home: home)
        #expect(found.map(\.file) == ["Herdway-new.ips", "Herdway-older.ips"])
        #expect(CrashReports.recent(limit: 1, now: now, home: home).map(\.file) == ["Herdway-new.ips"])

        var input = DiagnosticReportInput()
        input.crashes = found
        let text = DiagnosticReport.render(input)
        #expect(text.contains("Herdway-new.ips") && text.contains("binary 9fa7da79-c495-35f8-a39e-9d2db47852e8"))
        #expect(text.contains("EXC_BREAKPOINT (SIGTRAP) · Swift runtime failure: arithmetic overflow"))
    }
}

// MARK: - Which build this is

@Suite struct BuildIdentityTests {
    /// The version keys are build settings now, filled in by xcodebuild. A literal `$(MARKETING_VERSION)` in About
    /// is what an Info.plist edit without the setting behind it would ship.
    @Test func theBundleSaysWhichBuildItIs() {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? ""
        let build = info["CFBundleVersion"] as? String ?? ""
        #expect(version.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil, "version \(version)")
        #expect(build.range(of: #"^\d+$"#, options: .regularExpression) != nil, "build \(build)")
        #expect(info["HerdwaySourceRevision"] is String, "the source revision key is missing")
    }

    @MainActor
    @Test func theReportNamesTheBuild() {
        let info = Bundle.main.infoDictionary ?? [:]
        let text = DiagnosticReport.render(AppModel().diagnosticReportInput(crashes: []))
        #expect(text.contains("Herdway \(info["CFBundleShortVersionString"] as? String ?? "?") (build \(info["CFBundleVersion"] as? String ?? "?"))"))
        #expect(text.contains(SystemDescription.system))
    }
}

// MARK: - The new screens, laid out

/// Each new screen laid out offscreen at the size it opens at, in both appearances where it has a canvas of its
/// own, and written out as a PNG when `HERDWAY_UI_REVIEW_DIR` asks for one — the same shape as the craft round's
/// renders. The assertion that runs regardless is that each fits its width.
@MainActor
@Suite(.sandboxedWrites) struct FirstStrangerLayoutTests {
    /// Drawn with the sheet actually up — folders and agents named — and asserted to fit its height as well as its
    /// width. A synchronous version of this drew the no-agents text: the task that puts the welcome up had not run.
    @Test func theWelcomeFitsInBothAppearances() async throws {
        let (model, _, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let wait = Task { @MainActor in await model.awaitWelcome(folders: [.desktop, .documents], agents: [.claude, .codex, .antigravity]) }
        for _ in 0..<100 where !model.showWelcome { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.showWelcome && model.welcomeFolders.count == 2)
        for scheme in [ColorScheme.light, .dark] {
            let fitting = try render(WelcomeSheet().environmentObject(model).preferredColorScheme(scheme),
                                     size: NSSize(width: 580, height: 760), name: "welcome-\(scheme)")
            #expect(fitting.height <= 760, "the welcome needs \(fitting.height) pt, more than the 760 it is given")
        }
        model.finishWelcome(autoBench: true)
        await wait.value
    }

    /// The sheet is sized from what its content asks for before its first draw. Its scroll area used to start at a
    /// guessed 360 pt and correct itself once `onGeometryChange` had measured the content, so the sheet opened at
    /// the wrong height and resized after it was already on screen — the menu bar panel's white bar, in a sheet.
    /// The guess happened to fit the copy run from Applications; translocated, as a DMG tester meets it first, the
    /// warning above the promises made it ask for 454 pt and settle at 537.5.
    @Test(arguments: [InstallLocation.applications, .translocated])
    func theWelcomeAsksForItsFinalHeightBeforeItsFirstLayout(location: InstallLocation) async throws {
        let (model, _, defaults, suite) = isolatedModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let wait = Task { @MainActor in await model.awaitWelcome(folders: [.desktop, .documents], agents: [.claude, .codex, .antigravity]) }
        for _ in 0..<100 where !model.showWelcome { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.showWelcome)
        let host = NSHostingView(rootView: WelcomeSheet(location: location).environmentObject(model))
        let asked = host.fittingSize.height
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 760), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        let settled = host.fittingSize.height
        window.close()
        // Within a point: the question is asked before pixel alignment, the answer after it.
        #expect(abs(asked - settled) <= 1, "asked \(asked), settled \(settled)")
        model.finishWelcome(autoBench: true)
        await wait.value
    }

    @Test func helpAndTheReportFit() throws {
        try render(HelpView().preferredColorScheme(.light), size: NSSize(width: 860, height: 620), name: "help-light")
        let model = AppModel()
        try render(DiagnosticReportView().environmentObject(model).preferredColorScheme(.light),
                   size: NSSize(width: 760, height: 640), name: "diagnostic-report-light")
    }

    @discardableResult
    private func render<V: View>(_ root: V, size: NSSize, name: String) throws -> NSSize {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<3 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
        #expect(host.frame.width.isFinite && host.frame.height.isFinite)
        #expect(abs(host.frame.width - size.width) < 1, "\(name) did not fit its width")
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
        }
        return host.fittingSize
    }
}
