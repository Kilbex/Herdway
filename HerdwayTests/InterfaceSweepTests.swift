import Testing
import Foundation
import MemoPierKit
import MemoPierWire
@testable import Herdway

// MARK: - What the interface says, and what its controls actually do
//
// Three defects found by reading the screens rather than the scanners: a control that did nothing on the one
// launch it matters most, a count printed without its plural, and a glyph whose hover claimed a comparison
// that row never made.

@Suite(.sandboxedWrites)
struct InterfaceSweepTests {

    /// The menu-bar dropdown's Quit called `NSApp.terminate` directly.
    ///
    /// AppKit does not terminate while a sheet is attached to a window, which is why `AppModel.quit()` exists:
    /// it closes the sheets first, then terminates, and retries. ⌘Q and the welcome's own Quit button both go
    /// through it — `FirstStrangerTests.quittingFromTheWelcomeProbesNothingAndQuits` is what proves that path
    /// works. The dropdown did not, so on a first launch, with the welcome up, choosing Quit from the menu bar
    /// did nothing at all and said nothing, on the one screen a person is most likely to want out of.
    ///
    /// A source lint rather than a rendered menu, in the shape `ScreenNoteTests` and `SweepSixTests` already
    /// use: the read goes through `GuardedIO` because this repository lives under `~/Desktop`, and a read that
    /// does not answer is reported as a skip rather than as a pass.
    @Test func theMenuBarQuitGoesThroughTheModel() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Herdway/UI/Sections/MenuBarView.swift")
        let (maybe, _) = GuardedIO.readString(file, deadline: 1.0)
        guard let text = maybe else {
            print("SKIP theMenuBarQuitGoesThroughTheModel: MenuBarView.swift could not be read from the test host")
            return
        }
        // Comments are dropped first: the line that records this defect names the call it forbids.
        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        #expect(code.contains("model.quit()"), "the menu bar's Quit does not go through AppModel.quit()")
        #expect(!code.contains("NSApp.terminate("),
                "a view terminates the app behind the model; AppKit refuses while a sheet is attached")
    }

    /// "over 1 calls". The pre-tool check is charged once per tool call, and a session with one tool call
    /// printed the count without its plural — in the paragraph the latency card puts one hover from its
    /// header. `Format.count` is what the rest of the app uses for exactly this.
    @MainActor @Test func theLatencyFootnoteCountsOnePreToolCallInTheSingular() throws {
        func footnote(preToolCalls: Int) throws -> String {
            let entry: [String: Any] = [
                "lastAPIDuration": 2_000.0, "lastToolDuration": 100.0, "lastDuration": 9_000.0,
                "lastSessionMetrics": ["hook_duration_ms_count": 3, "hook_duration_ms_avg": 12.0,
                                       "pre_tool_hook_duration_ms_count": preToolCalls,
                                       "pre_tool_hook_duration_ms_avg": 0.1],
            ]
            let b = try #require(AppModel.latencyBreakdowns(inventory: Inventory(), bench: [:],
                                                            projectEntries: ["/p": entry])["/p"])
            #expect(b.preToolHookCount == preToolCalls)
            #expect(b.hookSource == "all hook events", "the clause is only printed for the all-hooks family")
            return LatencyCard.footnote(b)
        }
        let one = try footnote(preToolCalls: 1)
        #expect(one.contains("over 1 call)"))
        #expect(!one.contains("over 1 calls"))
        #expect(try footnote(preToolCalls: 2).contains("over 2 calls)"))
    }

    /// The glyph between the Switches columns has three states, and `agrees` is worded "the file and the
    /// records say the same thing". Transcript retention is not that comparison: the store is checked
    /// *against* the retention as a bound, and a shallower store is consistent with the setting rather than a
    /// second reading of the same number. So a 30-day setting over a store 0 days deep drew an equals sign
    /// whose hover said the two said the same thing — the same conflation the three glyphs were separated to
    /// stop. The state stays as it was; the sentence now says what was actually compared.
    @Test func theRetentionRowSaysWhatItActuallyCompared() throws {
        let home = TestSandbox.tempDirectory("interface-retention-home")
        try "{}".write(to: home.appending(path: "settings.json"), atomically: true, encoding: .utf8)

        func switches(storeDaysOld: Int) -> [SwitchRecord] {
            var cov = SessionCoverage()
            cov.storeOldest = Date().addingTimeInterval(-Double(storeDaysOld) * 86_400)
            var idx = SessionIndex()
            idx.coverage = [.claude: cov]
            return SwitchInventory.build(
                inventory: Inventory(), sessions: idx, bench: [:], forecasts: [:],
                claude: ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path,
                                     userSettings: [:]),
                codex: CodexConfig(home: URL(fileURLWithPath: "/fixture/.codex"),
                                   configPath: "/fixture/.codex/config.toml", text: ""),
                environment: [:])
        }
        func retention(_ rows: [SwitchRecord]) throws -> SwitchRecord {
            try #require(rows.first { $0.key == "cleanupPeriodDays" })
        }

        // A store inside the bound still agrees — that part of the rule is unchanged — but the hover names
        // the bound rather than claiming the two numbers are the same.
        let shallowRows = switches(storeDaysOld: 0)
        let shallow = try retention(shallowRows)
        #expect(shallow.agreement == .agrees)
        let detail = try #require(shallow.agreementDetail)
        #expect(detail.contains("bound"))
        #expect(detail.contains("0 days old"))
        #expect(!detail.contains("say the same thing"))

        // Past the bound is a disagreement, and it says which way round.
        let deep = try retention(switches(storeDaysOld: 90))
        #expect(deep.agreement == .disagrees)
        #expect(try #require(deep.agreementDetail).contains("do not agree"))

        // Only a row that knows better overrides the three generic sentences; every other row still uses them.
        #expect(shallowRows.filter { $0.agreementDetail != nil }.count == 1)
    }

    /// Project memory member discovery and recovery pre-selection canonicalize paths so `/tmp`, `/var`,
    /// and symlinked folders match MemoPier's `Wire.canonical` roots and bindings.
    @Test func projectMemoryPathMatchingCanonicalizesSymlinksAndPreservesUnavailableFollowFolders() throws {
        let root = TestSandbox.tempDirectory("memory-canonical-match")
        let realParent = root.appending(path: "real-parent")
        let realChild = realParent.appending(path: "member-child")
        try FileManager.default.createDirectory(at: realChild, withIntermediateDirectories: true)
        let linkParent = root.appending(path: "link-parent")
        try FileManager.default.createSymbolicLink(at: linkParent, withDestinationURL: realParent)

        func managed(id: String, rootPath: String, enabled: Bool = true) throws -> ManagedProject {
            let canonical = Wire.canonical(rootPath)
            let payload: [String: Any] = [
                "id": id,
                "root": canonical,
                "enabled": enabled,
                "initialized": true,
                "bindings": [["path": canonical, "identity": "id-\(id)"]],
                "storeIdentity": "store-\(id)",
                "generation": 1,
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return try JSONDecoder().decode(ManagedProject.self, from: data)
        }

        let parent = try managed(id: "proj_parent", rootPath: realParent.path)
        let child = try managed(id: "proj_child", rootPath: realChild.path)
        let outside = try managed(id: "proj_other", rootPath: root.appending(path: "elsewhere").path)

        let members = ProjectMemorySettingsView.candidateMembers(
            from: [parent, child, outside],
            path: linkParent.path,
            ownProject: parent,
            selectedMembers: []
        )
        #expect(members.map(\.id) == ["proj_child"])

        #expect(ProjectMemoryRecoveryView.initialSelection(in: [outside, parent], for: linkParent.path) == "proj_parent")

        let merged = ProjectMemorySettingsView.mergedImportFolders(
            importable: [ClaudeImportFolder(path: "/a/present", entries: 3, current: true, available: true)],
            selectedFolders: ["/a/present", "/a/missing"]
        )
        #expect(merged.map(\.path) == ["/a/present", "/a/missing"])
        #expect(merged.last?.available == false)
    }

    /// Sorting Sessions by Files with `hideChildRuns` must sort `fileEditsUnread == true` ("—") below read zero-file rows.
    @Test func sessionsFilesSortKeepsUnreadRecordsBelowZeroChangeRows() {
        func record(_ id: String, edits: [String: FileEditTally]?, unread: Bool? = nil, treeCount: Int? = nil) -> SessionRecord {
            var r = SessionRecord(
                agent: .claude, sessionId: id, projectPath: "/p", title: id, firstPrompt: "",
                startedAt: nil, endedAt: Date(timeIntervalSince1970: 1_790_000_000), models: [],
                usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:],
                toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:],
                firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                transcriptPath: "/t/\(id)", transcriptBytes: 1, cliVersion: nil, gitBranch: nil,
                isSubagent: false, source: nil, resumeCommand: nil
            )
            r.fileEdits = edits
            r.fileEditsUnread = unread
            r.filesChangedInTree = treeCount
            return r
        }

        let unreadWithRawEdits = record("unread", edits: [:], unread: true, treeCount: nil)
        let zeroRead = record("zero", edits: [:], unread: nil, treeCount: 0)
        let twoRead = record("two", edits: [:], unread: nil, treeCount: 2)
        let ordered = SessionsView.rows(
            [unreadWithRawEdits, twoRead, zeroRead],
            search: "", agent: nil, hideChildRuns: true,
            sortOrder: [KeyPathComparator(\SessionRecord.filesChanged, comparator: OptionalIntComparator(), order: .reverse)]
        )
        #expect(ordered.map(\.sessionId) == ["two", "zero", "unread"])
    }

    /// Small UI copy, label, picker-tag, and excerpt edge cases stay accurate.
    @Test func inspectorCopyQuietSummaryPickerTagsAndExcerptsHandleEdgeCases() {
        let onNote = PluginInspector.claudeProjectPolicyNote(isAvailable: true)
        let offNote = PluginInspector.claudeProjectPolicyNote(isAvailable: false)
        #expect(onNote.contains("turns this plugin on") && onNote.contains("false"))
        #expect(offNote.contains("turns this plugin off") && offNote.contains("true"))

        #expect(NextUpCard.quietSummary(findingsCount: 0, counts: [:]) == "No findings in this scan.")
        #expect(NextUpCard.quietSummary(findingsCount: 2, counts: [.forAwareness: 2]) == "2 for awareness in Doctor.")
        #expect(NextUpCard.quietSummary(findingsCount: 2, counts: [.whenYouHaveTime: 2]) == "2 when you have time in Doctor.")
        #expect(NextUpCard.quietSummary(findingsCount: 3, counts: [:]) == "All findings reviewed in Doctor.")

        #expect(SessionRecordsPane.commandBadgeLabel(for: .antigravity) == "run_command")
        #expect(SessionRecordsPane.commandSpokenLabel(for: .antigravity) == "Command")

        let pickerPaths = CapabilityContextControls.pickerProjects(
            detected: ["/a"], additional: ["/b"], selected: .project("/c")
        )
        #expect(pickerPaths == ["/a", "/b", "/c"])

        let longURL = "— " + String(repeating: "a", count: 200)
        let excerpt = LastReplyView.excerpt(longURL, limit: 60)
        #expect(excerpt.count >= 50 && excerpt != "…")
    }
}
