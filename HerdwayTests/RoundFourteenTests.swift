import Foundation
import Testing
import SwiftUI
import AppKit
@testable import Herdway

private enum RoundFourteenFixture {
    static func skill(_ agent: AgentKind, path: String, name: String = "review", plugin: String? = nil) -> SkillRecord {
        SkillRecord(agent: agent, scope: plugin == nil ? .user : .plugin, visibleTo: [agent], projectPath: nil,
                    pluginId: plugin, name: name, directoryName: name, description: "Review a patch", whenToUse: nil,
                    path: path, skillFilePath: path + "/SKILL.md", directoryBytes: 30, fileCount: 1, skillFileBytes: 30,
                    bodyTokensEstimate: 5, descriptionTokensEstimate: 3, frontmatter: [:], disableModelInvocation: false,
                    userInvocable: true, allowedTools: [], model: nil, contextMode: nil, paths: [], scriptFiles: [], binaryFiles: [],
                    isSymlink: false, symlinkTarget: nil, isGitRepo: false, gitRemote: nil, hasHashManifest: false,
                    contentHash: path, modified: .distantPast, usageCount: 99, lastUsed: nil, enabledState: .enabled,
                    issues: [], security: SecuritySummary(), frontmatterError: nil)
    }
    static func session(_ agent: AgentKind = .claude, path: String = "/project", id: String = "session") -> SessionRecord {
        var session = ActivityFixtures.record(id, agent: agent, at: Date(timeIntervalSince1970: 1_700_000_000), project: path)
        session.resumeDirectorySource = .recorded
        switch agent {
        case .claude: session.resumeCommand = "claude --resume \(Shell.quote(id))"
        case .codex: session.resumeCommand = "codex resume \(Shell.quote(id))"
        case .opencode: session.resumeCommand = "opencode --session \(Shell.quote(id))"
        case .copilot: session.resumeCommand = "copilot --resume \(Shell.quote(id))"
        case .antigravity: session.resumeCommand = "agy --conversation=\(Shell.quote(id))"
        case .cursor: session.resumeCommand = nil
        }
        return session
    }
    static var claude: ClaudeConfig {
        ClaudeConfig(home: URL(fileURLWithPath: "/nonexistent-round14"), userSettingsPath: "/nonexistent-round14/settings.json", userSettings: [:], state: [:])
    }
}

@Suite(.sandboxedWrites) struct RoundFourteenUsageTests {
    @Test func toolIdentityNamespaceOverlapAndCacheRoundTripReachTheActualRows() throws {
        var inventory = Inventory()
        inventory.skills = [.claude, .cursor, .codex].map { RoundFourteenFixture.skill($0, path: "/skills/\($0.rawValue)/review") }
        inventory.skills.append(RoundFourteenFixture.skill(.claude, path: "/plugin/review", plugin: "kit@market"))
        var session = RoundFourteenFixture.session(); session.skillsInvoked = ["review": 4, "kit:review": 2]
        var index = SessionIndex(); index.sessions = [session]; index.coverage[.claude] = SessionCoverage(filesSeen: 1, filesIndexed: 1)
        let config = ClaudeConfig(home: URL(fileURLWithPath: "/nonexistent-round14"),
            userSettingsPath: "/nonexistent-round14/settings.json", userSettings: [:],
            state: ["skillUsage": ["review": ["usageCount": 7], "kit:review": ["usageCount": 3]]])
        let usage = UsageAggregator.aggregate(sessions: index, inventory: inventory, claude: config)
        let restored = try JSONDecoder().decode(UsageSignals.self, from: JSONEncoder().encode(usage))
        for signals in [usage, restored] {
            let applied = UsageAggregator.apply(usage: signals, to: inventory)
            #expect(applied.skills.map(\.usageCount) == [7, 0, 0, 3])
            #expect(applied.skills[1].recordedUsage().label == "Usage unavailable")
            #expect(applied.skills[0].recordedUsage().detail.contains("native cumulative counter"))
            #expect(applied.skills[0].recordedUsage().detail.contains("indexed session occurrences"))
            let cursorRows = applied.skillRows(browser: CapabilityBrowserState(agent: .cursor), context: .all)
            #expect(cursorRows.count == 1 && cursorRows[0].recordedUsage().count == nil)
            #expect(SkillGrouping.group(cursorRows)[0].usageLabel == "—")
        }
    }

    @Test func ambiguousCopiesAndLegacyCountersNeverAcquireAnAssignedCount() throws {
        var inventory = Inventory()
        inventory.skills = [RoundFourteenFixture.skill(.claude, path: "/one/review"), RoundFourteenFixture.skill(.claude, path: "/two/review")]
        var session = RoundFourteenFixture.session(); session.skillsInvoked = ["review": 5]
        var index = SessionIndex(); index.sessions = [session]
        let usage = UsageAggregator.aggregate(sessions: index, inventory: inventory, claude: RoundFourteenFixture.claude)
        let applied = UsageAggregator.apply(usage: usage, to: inventory)
        for skill in applied.skills {
            #expect(skill.usageCount == 0 && skill.recordedUsage().count == nil)
            #expect(skill.recordedUsage().ambiguous.map(\.count) == [5])
        }
        #expect(SkillGrouping.group(applied.skills)[0].usageLabel == "Unassigned")
        var old = UsageSignals(); old.skillUsage["review"] = (99, Date())
        let legacy = try JSONDecoder().decode(UsageSignals.self, from: JSONEncoder().encode(old))
        #expect(legacy.skillUsage["review"]?.count == 99, "Legacy evidence remains unassigned, not erased")
        #expect(UsageAggregator.apply(usage: legacy, to: inventory).skills.allSatisfy { $0.recordedUsage().count == nil && $0.usageCount == 0 })
    }

    @Test func absentAndIncompleteHistoryHaveDifferentLabelsAndSharedFilesKeepToolSelection() {
        var inventory = Inventory(); var skill = RoundFourteenFixture.skill(.claude, path: "/shared/review")
        skill.visibleTo = [.claude, .codex]; skill.agent = nil
        inventory.skills = [skill]
        var index = SessionIndex(); index.sessions = [RoundFourteenFixture.session()]
        index.coverage[.claude] = SessionCoverage(filesSeen: 2, filesIndexed: 1, errors: 1)
        let applied = UsageAggregator.apply(usage: UsageAggregator.aggregate(sessions: index, inventory: inventory, claude: RoundFourteenFixture.claude), to: inventory)
        #expect(applied.skills[0].recordedUsage(for: .claude).label == "No recorded use (partial history)")
        let rows = applied.skillRows(browser: CapabilityBrowserState(agent: .codex), context: .all)
        #expect(rows[0].recordedUsage().label == "Usage unavailable")
    }

    @Test func intentionalStatesDoNotRaiseCountsButApplicableFailuresStillDo() {
        let states = [CapabilityState(invocation: .manual), CapabilityState(availability: .disabled),
                      CapabilityState(availability: .overridden), CapabilityState(availability: .merged),
                      CapabilityState(availability: .unknown), CapabilityState(availability: .needsApproval),
                      CapabilityState(availability: .unavailable)]
        #expect(states.map(\.needsAttention) == [false, false, false, false, true, true, true])
        #expect(CapabilitySummary(states).attention == states.filter { CapabilityListFilter.attention.includes($0) }.count)
        var manual = RoundFourteenFixture.skill(.claude, path: "/manual"); manual.disableModelInvocation = true
        var bad = RoundFourteenFixture.skill(.claude, path: "/bad"); bad.frontmatterError = "Missing closing delimiter"
        var unreadable = RoundFourteenFixture.skill(.claude, path: "/unreadable"); unreadable.sourceIssue = "Permission denied"
        var inventory = Inventory(); inventory.skills = [manual, bad, unreadable]
        var browser = CapabilityBrowserState(agent: .claude); browser.filters[.skills] = .attention
        let rows = inventory.skillRows(browser: browser, context: .all)
        #expect(Set(rows.map(\.id)) == Set([bad.id, unreadable.id]))
        #expect(inventory.capabilitySummary(.skills, agent: .claude, context: .all).attention == rows.count)
    }
}

@Suite(.sandboxedWrites) struct RoundFourteenResumeTests {
    @Test func generatedScriptsPreserveArgumentsAndWorkingFoldersAndRemoveThemselves() throws {
        let root = TestSandbox.tempDirectory("round14-shell")
        let folder = root.appending(path: "project's $cash `tick` 雪")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bin = root.appending(path: "bin"); try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let capture = root.appending(path: "capture")
        let id = "session'$`雪"
        for agent in [AgentKind.claude, .codex, .opencode, .copilot, .antigravity] {
            let executable = bin.appending(path: agent.cliName)
            try "#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\" > \"$HERDWAY_RESUME_CAPTURE\"\n".write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let session = RoundFourteenFixture.session(agent, path: folder.path, id: id)
            let script = try SessionTerminal.prepare(session, directory: root.appending(path: "scripts"))
            let attributes = try FileManager.default.attributesOfItem(atPath: script.path)
            #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/bin/sh"); process.arguments = [script.path]
            process.environment = ["PATH": bin.path + ":/usr/bin:/bin", "SHELL": "/usr/bin/true", "HERDWAY_RESUME_CAPTURE": capture.path]
            try process.run(); process.waitUntilExit()
            let lines = try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").map(String.init)
            #expect(lines.first == folder.path)
            #expect(lines.last == (agent == .antigravity ? "--conversation=" + id : id))
            #expect(process.terminationStatus == 0 && !FileManager.default.fileExists(atPath: script.path))
        }
    }

    @Test func missingGuessedLegacyAndUnsupportedFoldersRemainCopyOnly() throws {
        let root = TestSandbox.tempDirectory("round14-resume-policy")
        var session = RoundFourteenFixture.session(path: root.path)
        #expect(SessionTerminal.problem(session) == nil)
        session.projectPath += "/missing"
        #expect(SessionTerminal.problem(session)?.contains("gone or unavailable") == true)
        session.projectPath = root.path; session.resumeDirectorySource = .inferred
        #expect(SessionTerminal.problem(session)?.contains("guessed") == true)
        session.resumeDirectorySource = nil
        #expect(SessionTerminal.problem(session)?.contains("no verified recorded folder") == true)
        session.resumeDirectorySource = .recorded; session.resumeCommand = "touch /tmp/should-not-run"
        #expect(SessionTerminal.command(for: session) == nil)
        #expect(SessionResume.line(for: session) != nil)
        session.resumeCommand = nil
        #expect(!SessionResume.isAvailable(session))
    }

    @Test func parserAndCachePreserveGuessedVersusRecordedCwd() throws {
        let root = TestSandbox.tempDirectory("round14-cwd")
        let transcript = root.appending(path: "session.jsonl")
        for cwd in [nil, root.path] as [String?] {
            var record: [String: Any] = ["type": "user", "message": ["role": "user", "content": "hello"]]
            if let cwd { record["cwd"] = cwd }
            try JSONSerialization.data(withJSONObject: record).write(to: transcript)
            let parsed = try #require(ClaudeTranscripts.parse(transcript))
            let restored = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(parsed))
            #expect(restored.resumeDirectorySource == (cwd == nil ? .inferred : .recorded))
        }
    }

    @MainActor @Test func modelReportsOpenOnlyAfterSuccessAndCleansFailedScripts() async throws {
        let root = TestSandbox.tempDirectory("round14-open")
        let session = RoundFourteenFixture.session(path: root.path)
        let model = FinderFixtures.model(finder: RecordingFinder())
        let bridge = ResumeBridge(); model.sessionTerminal = bridge
        #expect(await model.resumeSession(session))
        #expect(model.actionNotice == "Opened in Terminal")
        #expect(bridge.scripts.count == 1 && model.resumingSessionIDs.isEmpty)
        bridge.fail = true
        #expect(!(await model.resumeSession(session)))
        #expect(model.actionNotice?.contains("Copy resume command") == true)
        #expect(!FileManager.default.fileExists(atPath: bridge.scripts.last!.path))
        for url in bridge.scripts { try? FileManager.default.removeItem(at: url) }
    }

    @MainActor private final class ResumeBridge: SessionTerminalBridge {
        var scripts: [URL] = []
        var fail = false
        func open(_ script: URL) async throws {
            scripts.append(script)
            if fail { throw SessionTerminal.LaunchProblem(reason: "Terminal refused the file.") }
        }
    }

    @MainActor @Test func liveSessionUsesItsHostEvenWithoutAResumeCommand() async {
        var session = RoundFourteenFixture.session(); session.resumeCommand = nil
        let model = FinderFixtures.model(finder: RecordingFinder())
        let bridge = ResumeBridge(); model.sessionTerminal = bridge
        var live = LiveSession(agent: .claude, sessionId: session.sessionId, pid: 123, name: "fixture", cwd: "/project",
            status: "running", startedAt: nil, version: nil, transcriptPath: nil, contextTokens: nil, contextWindow: nil,
            usage: nil, costEstimate: nil, lastActivity: nil, model: nil, isProcessAlive: true)
        live.hostApp = LiveHostApp(pid: 456, name: "Fixture Terminal", bundlePath: nil, bundleID: nil)
        model.runtime.liveSessions = [live]
        model.hostActivator = { $0.pid == 456 }
        #expect(model.resumeActionTitle(for: session) == "Open Fixture Terminal")
        #expect(await model.resumeSession(session))
        #expect(model.actionNotice == "Opened Fixture Terminal" && bridge.scripts.isEmpty)
        model.runtime.liveSessions[0].hostApp = nil
        #expect(await model.resumeSession(session))
        #expect(model.sectionRequest == .runtime && bridge.scripts.isEmpty)
    }

    @MainActor @Test func recordedFolderHasAVisibleLaunchInTheButtonAndRowMenu() async throws {
        let root = TestSandbox.tempDirectory("round14-visible-resume")
        let session = RoundFourteenFixture.session(path: root.path)
        let model = FinderFixtures.model(finder: RecordingFinder()); model.sessions.sessions = [session]
        let bridge = ResumeBridge(); model.sessionTerminal = bridge
        let (buttonWindow, buttonHost) = RightClick.host(SessionResumeButton(session: session).environmentObject(model),
                                                       size: NSSize(width: 480, height: 110))
        defer { buttonWindow.close() }
        for _ in 0..<100 where !AXTree.contains("Resume in Terminal", in: buttonHost) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(AXTree.press("Resume in Terminal", in: buttonHost))
        for _ in 0..<100 where bridge.scripts.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(bridge.scripts.count == 1)
        let rowSession = RoundFourteenFixture.session(path: TestSandbox.tempDirectory("round14-menu-project").path, id: "row")
        model.sessions.sessions = [rowSession]
        let (window, host) = RightClick.host(SessionsView().environmentObject(model), size: NSSize(width: 1300, height: 760))
        for _ in 0..<100 where !model.resumeLocations.isReady(rowSession) {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.resumeLocations.isReady(rowSession), "The visible row prepares its native menu")
        defer { window.close(); for url in bridge.scripts { try? FileManager.default.removeItem(at: url) } }
        let menu = RightClick.menu(row: 0, in: host, window: window) { $0.tableColumns.count > 5 }
        for _ in 0..<50 where !RightClick.lines(menu).contains("Resume in Terminal") {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(RightClick.lines(menu).contains("Resume in Terminal"), "\(RightClick.lines(menu))")
        #expect(RightClick.lines(menu).contains("Copy resume command"))
    }

    @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["HERDWAY_TERMINAL_PROBE_DIR"] != nil))
    func terminalRouteWithSyntheticClients() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HERDWAY_TERMINAL_PROBE_DIR"]!)
            .appending(path: UUID().uuidString)
        let project = root.appending(path: "project's $cash `tick` 雪")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let bin = root.appending(path: "bin"); try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for agent in [AgentKind.claude, .codex, .opencode, .copilot, .antigravity] {
            let marker = root.appending(path: "\(agent.rawValue).txt")
            let executable = bin.appending(path: agent.cliName)
            try "#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\" > \(Shell.quote(marker.path))\n".write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            let session = RoundFourteenFixture.session(agent, path: project.path, id: "probe'$`雪")
            let script = try SessionTerminal.prepare(session, directory: root.appending(path: "scripts"))
            let production = try String(contentsOf: script, encoding: .utf8)
            let environment = "PATH=\(Shell.quote(bin.path + ":/usr/bin:/bin")); export PATH\nSHELL=/usr/bin/true; export SHELL\n"
            try production.replacingOccurrences(of: "#!/bin/sh\n", with: "#!/bin/sh\n" + environment)
                .write(to: script, atomically: false, encoding: .utf8)
            try await SystemSessionTerminal().open(script)
            for _ in 0..<300 where !FileManager.default.fileExists(atPath: marker.path) {
                try await Task.sleep(for: .milliseconds(100))
            }
            let output = try String(contentsOf: marker, encoding: .utf8)
            #expect(output.hasPrefix(project.path + "\n"))
            #expect(output.contains(session.sessionId))
            #expect(!FileManager.default.fileExists(atPath: script.path))
            print("TERMINAL_ROUTE \(agent.rawValue): synthetic client received recorded folder and session ID")
        }
    }
}

@MainActor @Suite(.sandboxedWrites) struct RoundFourteenUpdateTests {
    @Test func onlyExplicitOptInAllowsRequestsAndAttemptsAreWeekly() async throws {
        let domain = TestSandbox.defaultsDomain("weekly"); let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        let url = URL(string: "https://example.org/feed")!
        let requests = RequestCounter()
        let checker = UpdateChecker(address: .feed(url), current: BuildStamp(version: "1.3.1", build: "1"), fetch: { request in
            await requests.increment()
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
            return (Data(#"{"build":2,"version":"1.3.2"}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        let schedule = UpdateSchedule(preferences: preferences, checker: checker)
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(!(await schedule.checkIfDue(now: now)))
        schedule.choose(weekly: false)
        #expect(!(await schedule.checkIfDue(now: now)))
        schedule.choose(weekly: true)
        #expect(await schedule.checkIfDue(now: now))
        #expect(schedule.available?.build == 2)
        #expect(!(await schedule.checkIfDue(now: now.addingTimeInterval(UpdateSchedule.interval - 1))))
        #expect(await schedule.checkIfDue(now: now.addingTimeInterval(UpdateSchedule.interval)))
        #expect(await requests.count == 2)
        #expect(Preferences(defaults: defaults).weeklyUpdateChecks == true)
        schedule.choose(weekly: false)
        #expect(schedule.available == nil)
    }

    @Test func offerWaitsForALaterLaunchAndIsNeverRepeatedAfterAnAnswer() {
        let domain = TestSandbox.defaultsDomain("offer"); let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults); preferences.firstLaunchDone = true
        let url = URL(string: "https://example.org/feed")!
        func schedule(_ address: UpdateFeedAddress = .feed(url)) -> UpdateSchedule {
            UpdateSchedule(preferences: preferences, checker: UpdateChecker(address: address, fetch: { _ in
                Issue.record("No request is authorized before the user opts in"); throw URLError(.cancelled)
            }))
        }
        let first = schedule(); first.start(); #expect(!first.offerDue)
        let second = schedule(); second.start(); #expect(second.offerDue)
        second.choose(weekly: false)
        let third = schedule(); third.start(); #expect(!third.offerDue)
        let absent = schedule(.notConfigured); absent.start(); #expect(!absent.offerDue)
    }

    @Test func oldPreferencesPreserveManualDefault() throws {
        let old = try JSONDecoder().decode(Preferences.Stored.self, from: Data(#"{"firstLaunchDone":true,"sessionHistoryDays":60}"#.utf8))
        #expect(old.weeklyUpdateChecks == nil && !old.updateOfferLaunchSeen && old.lastAutomaticUpdateCheck == nil)
        #expect(old.firstLaunchDone && old.sessionHistoryDays == 60)
    }

    @Test func unreachableFeedLeavesLocalBrowsingUsableAndWaitsAWeekToRetry() async throws {
        let domain = TestSandbox.defaultsDomain("offline-updates")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.weeklyUpdateChecks = true
        let outage = UpdateOutage()
        let checker = UpdateChecker(address: .feed(URL(string: "https://example.org/feed")!),
            current: BuildStamp(version: "1.3.1", build: "1"), fetch: { _ in try await outage.fetch() })
        let model = AppModel(preferences: preferences, updateChecker: checker)
        var record = RoundFourteenFixture.session(path: "/fixture/project")
        record.title = "Local work remains available"
        model.sessions.sessions = [record]
        model.sessions.indexedAt = Date(); model.lastRefresh = Date()
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.rebuildCoverage()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let attempt = Task { await model.updateSchedule.checkIfDue(now: now) }
        defer { attempt.cancel(); Task { await outage.release() } }
        for _ in 0..<100 {
            if await outage.count == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await outage.count == 1)
        try #require(checker.state.isChecking)

        // Exercise the native list while its actual model's update request is still waiting.
        model.openSessions(SessionQuery(search: "Local work"), reveal: record.id)
        let (window, host) = RightClick.host(SessionsView().environmentObject(model),
                                            size: NSSize(width: 1100, height: 760))
        defer { window.close() }
        for _ in 0..<100 where !AXTree.contains(record.title, in: host) {
            host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10))
        }
        #expect(AXTree.contains(record.title, in: host))
        #expect(model.sessionSelection == record.id)
        await outage.release()
        #expect(await attempt.value)
        #expect(checker.state == .failed(.unreachable(host: "example.org", .offline)))
        #expect(model.updateSchedule.available == nil)
        #expect(AXTree.contains(record.title, in: host))
        #expect(model.sessions.sessions.map(\.id) == [record.id])
        #expect(!(await model.updateSchedule.checkIfDue(now: now.addingTimeInterval(UpdateSchedule.interval - 1))))
        #expect(await outage.count == 1)
        #expect(await model.updateSchedule.checkIfDue(now: now.addingTimeInterval(UpdateSchedule.interval)))
        #expect(await outage.count == 2)
    }

    @Test func offerAndResumeActionsFitTheNativePane() async throws {
        let domain = TestSandbox.defaultsDomain("round14-layout"); let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.firstLaunchDone = true; preferences.updateOfferLaunchSeen = true
        let schedule = UpdateSchedule(preferences: preferences,
            checker: UpdateChecker(address: .feed(URL(string: "https://example.org/feed")!)))
        schedule.start()
        let model = FinderFixtures.model(finder: RecordingFinder())
        let folder = TestSandbox.tempDirectory("round14-layout-project")
        let ready = RoundFourteenFixture.session(path: folder.path)
        let missing = RoundFourteenFixture.session(path: folder.appending(path: "missing").path)
        for scheme in [ColorScheme.light, .dark] {
            let view = VStack(alignment: .leading, spacing: 16) {
                Text("Continue your work").font(.title2)
                SessionResumeButton(session: ready)
                SessionResumeButton(session: missing)
                UpdateOffer(schedule: schedule)
            }.padding().environmentObject(model).preferredColorScheme(scheme)
            let (window, host) = RightClick.host(view, size: NSSize(width: 808, height: 420))
            host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            defer { window.close() }
            for _ in 0..<50 where !AXTree.contains("Resume in Terminal", in: host) {
                host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20))
            }
            for title in ["Resume in Terminal", "Copy resume command", "Enable Weekly Checks", "Keep Manual Checks"] {
                let frame = try #require(AXFrames.frame(of: title, in: host), "Missing \(title)")
                #expect(frame.minX >= -1 && frame.maxX <= host.bounds.width + 1)
                #expect(frame.minY >= -1 && frame.maxY <= host.bounds.height + 1)
            }
            if let path = ProcessInfo.processInfo.environment["HERDWAY_ROUND14_SCREENSHOTS"] {
                let destination = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                try #require(Snapshotter.capture(window)).write(to: destination.appending(path: "round14-\(scheme).png"))
                let (reportWindow, reportHost) = RightClick.host(ReportProblemView().preferredColorScheme(scheme),
                                                               size: NSSize(width: 560, height: 420))
                reportHost.appearance = host.appearance
                defer { reportWindow.close() }
                reportHost.layoutSubtreeIfNeeded()
                #expect(AXTree.contains("Open Public Issue Form…", in: reportHost))
                #expect(AXTree.contains("Discussions", in: reportHost))
                try #require(Snapshotter.capture(reportWindow)).write(to: destination.appending(path: "report-\(scheme).png"))
            }
        }
    }

    @Test func viewUpdateBannerSeedsManualCheckerInsteadOfRecheckingScheduleChecker() async throws {
        let domain = TestSandbox.defaultsDomain("round14-view-update")
        let defaults = TestDefaults.make(domain: domain)
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        preferences.weeklyUpdateChecks = true
        let url = URL(string: "https://example.org/feed.json")!
        let scheduleRequests = RequestCounter()
        let manualRequests = RequestCounter()
        let feedJSON = Data(#"{"build":999,"version":"9.9.9","dmg":"https://example.org/Herdway-9.9.9.dmg"}"#.utf8)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let scheduleChecker = UpdateChecker(address: .feed(url), current: BuildStamp(version: "1.0.0", build: "1"), fetch: { _ in
            await scheduleRequests.increment()
            return (feedJSON, response)
        })
        let manualChecker = UpdateChecker(address: .feed(url), current: BuildStamp(version: "1.0.0", build: "1"), fetch: { _ in
            await manualRequests.increment()
            return (feedJSON, response)
        })
        let schedule = UpdateSchedule(preferences: preferences, checker: scheduleChecker)
        #expect(await schedule.checkIfDue(now: Date(timeIntervalSince1970: 1_700_000_000)))
        #expect(schedule.available?.build == 999)
        #expect(await scheduleRequests.count == 1)

        UpdateOffer.prepareUpdatesWindow(from: schedule, into: manualChecker)
        guard case .updateAvailable(let adopted, _) = manualChecker.state else {
            Issue.record("Expected manualChecker to adopt the scheduled update state, got \(manualChecker.state)")
            return
        }
        #expect(adopted.build == 999)
        #expect(await scheduleRequests.count == 1)
        #expect(await manualRequests.count == 0)

        // When the scheduled checker no longer holds `.updateAvailable`, trigger the manual checker rather than scheduleChecker.
        let fallbackManual = UpdateChecker(address: .feed(url), current: BuildStamp(version: "1.0.0", build: "1"), fetch: { _ in
            await manualRequests.increment()
            return (feedJSON, response)
        })
        let idleSchedule = UpdateSchedule(preferences: preferences, checker: UpdateChecker(address: .feed(url), fetch: { _ in
            await scheduleRequests.increment()
            return (feedJSON, response)
        }))
        UpdateOffer.prepareUpdatesWindow(from: idleSchedule, into: fallbackManual)
        for _ in 0..<50 where fallbackManual.state.isChecking {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await manualRequests.count == 1)
        #expect(await scheduleRequests.count == 1)
    }

    private actor RequestCounter {
        var count = 0
        func increment() { count += 1 }
    }

    private actor UpdateOutage {
        var count = 0
        private var continuation: CheckedContinuation<Void, Never>?
        private var released = false
        func fetch() async throws -> (Data, URLResponse) {
            count += 1
            if !released { await withCheckedContinuation { continuation = $0 } }
            throw URLError(.notConnectedToInternet)
        }
        func release() {
            released = true
            continuation?.resume(); continuation = nil
        }
    }
}

// Existing aggregation regressions inspect tool-scoped name evidence before physical-copy attribution.
extension UsageSignals {
    func observedSkill(_ name: String, agent: AgentKind = .claude) -> SkillUsageSummary {
        SkillUsageSummary(assigned: skillEvidence.filter { $0.agent == agent && $0.name == name })
    }
}
