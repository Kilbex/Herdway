import Foundation
import Testing
@testable import Herdway

/// The capability workflow uses the existing planner, journal and Undo against isolated configuration
/// copies. Task-local destinations keep these tests independent of other suites' legacy overrides.
@Suite(.sandboxedWrites, .serialized)
struct CapabilityWriteTests {
    enum ClaudeOperation: String, CaseIterable {
        case disableSkill, enableSkill, disablePlugin, enablePlugin, disableMCP, enableMCP, setting, permission
    }

    enum CodexOperation: String, CaseIterable {
        case disableSkill, enableSkill, disableMCP, enableMCP, setting
    }

    @Test(arguments: ClaudeOperation.allCases)
    func everyAdvertisedClaudeEditCanBePreviewedRereadAndUndone(_ operation: ClaudeOperation) async throws {
        let root = TestSandbox.tempDirectory("capability-claude-\(operation.rawValue)")
        let shared = root.appending(path: "settings.json"), local = root.appending(path: "settings.local.json")
        let original = """
        {
          "unrelated": { "nested": [1, true, "keep"] },
          "skillOverrides": { "review": "off", "other": "off" },
          "enabledPlugins": { "review@fixture": \(operation == .enablePlugin ? "false" : "true"), "other@fixture": ["^1.0"] },
          "disabledMcpServers": ["other"\(operation == .enableMCP ? ", \"review\"" : "")],
          "skillListingBudgetFraction": 0.020
        }
        """ + "\n"
        // A disable starts with no override for this skill; the unrelated override must remain.
        let sharedBefore = operation == .disableSkill
            ? original.replacingOccurrences(of: "\"review\": \"off\", ", with: "") : original
        let localBefore = "{\n  \"model\": \"keep-local\",\n  \"permissions\": {\"allow\": [\"Bash(git status)\"]}\n}\n"
        try Data(sharedBefore.utf8).write(to: shared)
        try Data(localBefore.utf8).write(to: local)
        let kind: FixKind
        switch operation {
        case .disableSkill: kind = .claudeSkillOverride(name: "review", mode: "off")
        case .enableSkill: kind = .claudeSkillOverride(name: "review", mode: "on")
        case .disablePlugin: kind = .claudePluginEnabled(identifier: "review@fixture", enabled: false)
        case .enablePlugin: kind = .claudePluginEnabled(identifier: "review@fixture", enabled: true)
        case .disableMCP: kind = .claudeMCPDisabled(settingsFile: shared.path, key: "disabledMcpServers", name: "review", disabled: true)
        case .enableMCP: kind = .claudeMCPDisabled(settingsFile: shared.path, key: "disabledMcpServers", name: "review", disabled: false)
        case .setting: kind = .claudeSetting(file: shared.path, key: "skillListingBudgetFraction", jsonValue: "0.03")
        case .permission: kind = .claudePermissionAllow(settingsFile: local.path, rule: "Bash(git diff)")
        }
        let fix = FixAction(label: operation.rawValue, kind: kind)
        try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(shared.path) {
            let plan = try FixPlanner.plan(fix, finding: nil)
            #expect(!plan.changesNothing)
            #expect(plan.files.map(\.path) == [operation == .permission ? local.path : shared.path])
            #expect(try String(contentsOf: shared, encoding: .utf8) == sharedBefore, "Preview must not write")
            let record = try await apply(plan)
            #expect(record.writes.count == 1)
            let changed = try #require(plan.files.first)
            #expect(try String(contentsOfFile: changed.path, encoding: .utf8) == changed.after)
            let object = try #require(JSONC.object(at: shared))
            #expect((object.dict("unrelated")?["nested"] as? [Any])?.count == 3)
            #expect(try String(contentsOf: shared, encoding: .utf8).contains("\"unrelated\": { \"nested\": [1, true, \"keep\"] }"))
            #expect(object.dict("skillOverrides")?.string("other") == "off")
            #expect(object.dict("enabledPlugins")?["other@fixture"] as? [String] == ["^1.0"])
            #expect(object.stringArray("disabledMcpServers")?.contains("other") == true)
            switch operation {
            case .disableSkill: #expect(object.dict("skillOverrides")?.string("review") == "off")
            case .enableSkill: #expect(object.dict("skillOverrides")?["review"] == nil)
            case .disablePlugin: #expect(object.dict("enabledPlugins")?.bool("review@fixture") == false)
            case .enablePlugin: #expect(object.dict("enabledPlugins")?.bool("review@fixture") == true)
            case .disableMCP: #expect(object.stringArray("disabledMcpServers")?.contains("review") == true)
            case .enableMCP: #expect(object.stringArray("disabledMcpServers")?.contains("review") == false)
            case .setting: #expect(object.double("skillListingBudgetFraction") == 0.03)
            case .permission:
                #expect(JSONC.object(at: local)?.dict("permissions")?.stringArray("allow") == ["Bash(git status)", "Bash(git diff)"])
            }
            #expect(UndoExecutor.state(for: record) == .available)
            let restored = try UndoExecutor.undo(record)
            #expect(restored.applyFinished)
            #expect(try String(contentsOf: shared, encoding: .utf8) == sharedBefore)
            #expect(try String(contentsOf: local, encoding: .utf8) == localBefore)
        }
    }

    @Test(arguments: CodexOperation.allCases)
    func everyAdvertisedCodexEditPreservesCommentsAndCanBeUndone(_ operation: CodexOperation) async throws {
        let root = TestSandbox.tempDirectory("capability-codex-\(operation.rawValue)")
        let file = root.appending(path: "config.toml"), skill = root.appending(path: "skills/review")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try Data("---\nname: review\ndescription: Review changes.\n---\nReview carefully.\n".utf8).write(to: skill.appending(path: "SKILL.md"))
        let before = """
        # Keep the user's heading.
        model = 'keep-model' # keep model comment

        [features]
        multi_agent = true # keep feature comment

        [mcp_servers."odd name"] # keep server heading
        command = '/usr/bin/true'
        enabled = \(operation == .enableMCP ? "false" : "true") # keep switch comment

        [skills]
        max_context_tokens = 4_000 # keep budget comment

        [[skills.config]]
        path = \(TOMLEditor.quote(operation == .enableSkill ? skill.appending(path: "SKILL.md").path : root.appending(path: "other/SKILL.md").path))
        enabled = false
        """ + "\n"
        try Data(before.utf8).write(to: file)
        let kind: FixKind
        switch operation {
        case .disableSkill: kind = .codexSkillEnabled(path: skill.path, enabled: false)
        case .enableSkill: kind = .codexSkillEnabled(path: skill.path, enabled: true)
        case .disableMCP: kind = .codexMCPEnabled(name: "odd name", enabled: false)
        case .enableMCP: kind = .codexMCPEnabled(name: "odd name", enabled: true)
        case .setting: kind = .codexSetKey(table: "skills", key: "max_context_tokens", literal: "5000")
        }
        try await CodexConfigEditor.$scopedConfigPath.withValue(file.path) {
            let plan = try FixPlanner.plan(FixAction(label: operation.rawValue, kind: kind), finding: nil)
            #expect(plan.files.first?.before == before)
            #expect(!plan.changesNothing)
            #expect(try String(contentsOf: file, encoding: .utf8) == before)
            let record = try await apply(plan)
            let after = try String(contentsOf: file, encoding: .utf8)
            #expect(after == plan.files.first?.after)
            for comment in ["# Keep the user's heading.", "# keep model comment", "# keep feature comment", "# keep server heading", "# keep switch comment", "# keep budget comment"] {
                #expect(after.contains(comment))
            }
            let parsed = TOMLParser.parse(after)
            #expect(parsed.error == nil)
            #expect(parsed["model"]?.string == "keep-model")
            #expect(parsed.value(at: ["features", "multi_agent"])?.bool == true)
            switch operation {
            case .disableMCP: #expect(parsed.value(at: ["mcp_servers", "odd name", "enabled"])?.bool == false)
            case .enableMCP: #expect(parsed.value(at: ["mcp_servers", "odd name", "enabled"])?.bool == true)
            case .setting: #expect(parsed.value(at: ["skills", "max_context_tokens"])?.int == 5000)
            case .disableSkill, .enableSkill:
                let rule = CodexConfig(home: root, configPath: file.path, text: after)
                    .codexSkillRule(skillFile: skill.appending(path: "SKILL.md").path, directory: skill.path, name: "review")
                #expect((rule != nil) == (operation == .disableSkill))
            }
            #expect(record.writes.count == 1)
            _ = try UndoExecutor.undo(record)
            #expect(try String(contentsOf: file, encoding: .utf8) == before)
        }
    }

    @Test func anAlreadyCorrectSettingPreservesItsSpellingAndCreatesNoJournalEntry() async throws {
        let root = TestSandbox.tempDirectory("capability-no-op")
        let json = root.appending(path: "settings.json"), toml = root.appending(path: "config.toml")
        let jsonBefore = "{\"skillListingBudgetFraction\":0.020,\"skillOverrides\":{\"review\":\"off\"},\"enabledPlugins\":{\"review@fixture\":false},\"disabledMcpServers\":[\"review\"]}"
        let tomlBefore = "[mcp_servers.review]\nenabled = false # keep\n[mcp_servers.implicit]\ncommand = '/usr/bin/true'\n[skills]\nmax_context_tokens = 4_000\n[[skills.config]]\npath = \(TOMLEditor.quote(root.appending(path: "already-disabled/SKILL.md").path))\nenabled = false"
        try Data(jsonBefore.utf8).write(to: json)
        try Data(tomlBefore.utf8).write(to: toml)
        let jsonActions: [FixKind] = [
            .claudeSetting(file: json.path, key: "skillListingBudgetFraction", jsonValue: "0.02"),
            .claudeSkillOverride(name: "review", mode: "off"),
            .claudePluginEnabled(identifier: "review@fixture", enabled: false),
            .claudeMCPDisabled(settingsFile: json.path, key: "disabledMcpServers", name: "review", disabled: true)
        ]
        try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(json.path) {
            for kind in jsonActions {
                let plan = try FixPlanner.plan(FixAction(label: "Already correct", kind: kind), finding: nil)
                #expect(plan.changesNothing)
                #expect(try await apply(plan).writes.isEmpty)
            }
        }
        try await CodexConfigEditor.$scopedConfigPath.withValue(toml.path) {
            for kind in [FixKind.codexMCPEnabled(name: "review", enabled: false),
                         .codexMCPEnabled(name: "implicit", enabled: true),
                         .codexSkillEnabled(path: root.appending(path: "already-disabled").path, enabled: false),
                         .codexSetKey(table: "skills", key: "max_context_tokens", literal: "4000")] {
                let plan = try FixPlanner.plan(FixAction(label: "Already correct", kind: kind), finding: nil)
                #expect(plan.changesNothing)
                #expect(try await apply(plan).writes.isEmpty)
            }
            let recorder = WriteRecorder()
            try WriteJournal.$recorder.withValue(recorder) {
                try CodexConfigEditor.setMCPEnabled(name: "review", enabled: false)
                try CodexConfigEditor.set(table: "skills", key: "max_context_tokens", literal: "4000")
                try CodexConfigEditor.setSkillEnabled(path: root.appending(path: "already-enabled").path, enabled: true)
            }
            #expect(recorder.recorded.isEmpty, "Direct editor entry points also avoid no-op writes")
        }
        #expect(try String(contentsOf: json, encoding: .utf8) == jsonBefore)
        #expect(try String(contentsOf: toml, encoding: .utf8) == tomlBefore)
    }

    @Test func aJSONBooleanIsNotTreatedAsTheNumberOne() async throws {
        let file = TestSandbox.tempDirectory("capability-json-value-types").appending(path: "settings.json")
        try Data("{\"value\":1,\"keep\":true}".utf8).write(to: file)
        let plan = try FixPlanner.plan(FixAction(label: "Set boolean", kind: .claudeSetting(file: file.path, key: "value", jsonValue: "true")), finding: nil)
        #expect(!plan.changesNothing)
        let record = try await apply(plan)
        #expect(record.writes.count == 1)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("\"value\":true"))
    }

    @Test func aChangedSourceInvalidatesTheWholeMultiFilePreview() async throws {
        let root = TestSandbox.tempDirectory("capability-stale-preview")
        let shared = root.appending(path: "settings.json"), local = root.appending(path: "settings.local.json")
        let original = "{\"skillOverrides\":{\"review\":\"off\"},\"keep\":true}\n"
        try Data(original.utf8).write(to: shared)
        try Data(original.utf8).write(to: local)
        try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(shared.path) {
            let plan = try FixPlanner.plan(FixAction(label: "Enable review", kind: .claudeSkillOverride(name: "review", mode: "on")), finding: nil)
            #expect(plan.files.count == 2)
            let newer = original.replacingOccurrences(of: "true", with: "false")
            try Data(newer.utf8).write(to: shared)
            let recorder = WriteRecorder()
            do {
                try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
                Issue.record("A stale preview must be refused")
            } catch is FixPlanner.Stale {
                // The second target changed; preflight must also leave the first target untouched.
            }
            #expect(recorder.recorded.isEmpty)
            #expect(try String(contentsOf: shared, encoding: .utf8) == newer)
            #expect(try String(contentsOf: local, encoding: .utf8) == original)
        }
    }

    @Test(arguments: [false, true])
    func aNewHigherPriorityOverrideInvalidatesThePreviewEvenWhenItsFileWouldNotBeWritten(_ siblingAlreadyExists: Bool) async throws {
        let root = TestSandbox.tempDirectory("capability-stale-sibling")
        let shared = root.appending(path: "settings.json"), local = root.appending(path: "settings.local.json")
        let before = "{\"enabledPlugins\":{\"review@fixture\":true},\"keep\":42}\n"
        try Data(before.utf8).write(to: shared)
        if siblingAlreadyExists { try Data("{\"keep\":true}\n".utf8).write(to: local) }
        try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(shared.path) {
            let plan = try FixPlanner.plan(FixAction(label: "Disable plugin", kind: .claudePluginEnabled(identifier: "review@fixture", enabled: false)), finding: nil)
            #expect(plan.files.map(\.path) == [shared.path])
            let dependency = try #require(plan.sourceChecks.first { $0.path == local.path })
            #expect((dependency.shaBefore != nil) == siblingAlreadyExists)
            let newer = "{\"enabledPlugins\":{\"review@fixture\":true},\"keep\":true}\n"
            try Data(newer.utf8).write(to: local)
            let recorder = WriteRecorder()
            do {
                try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
                Issue.record("A changed policy source must invalidate the preview")
            } catch let stale as FixPlanner.Stale {
                #expect(stale.path == local.path)
            }
            #expect(recorder.recorded.isEmpty)
            #expect(try String(contentsOf: shared, encoding: .utf8) == before)
            #expect(try String(contentsOf: local, encoding: .utf8) == newer)
        }
    }

    @Test func aDanglingSymlinkAppearingAtANewDestinationInvalidatesThePreview() async throws {
        let root = TestSandbox.tempDirectory("capability-dangling-destination")
        let destination = root.appending(path: "settings.json"), otherTarget = root.appending(path: "unpreviewed.json")
        let fix = FixAction(label: "Set fast mode", kind: .claudeSetting(file: destination.path, key: "fastMode", jsonValue: "true"))
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(plan.files.first?.creates == true)
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: otherTarget)

        let recorder = WriteRecorder()
        do {
            try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
            Issue.record("A destination that became a dangling link must invalidate the preview")
        } catch let stale as FixPlanner.Stale {
            #expect(stale.path == destination.path)
        }
        #expect(recorder.recorded.isEmpty)
        #expect(FS.isSymlink(destination))
        #expect(!FS.exists(otherTarget), "The unpreviewed link target must not be created")
    }

    @Test func aSharedSkillsSwitchChangesOnlyTheIntendedConsumer() async throws {
        let root = TestSandbox.tempDirectory("capability-shared-skill-writes")
        let dir = root.appending(path: "skills/review"), file = dir.appending(path: "SKILL.md")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let contents = "---\nname: review\ndescription: Review changes.\n---\nReview the patch carefully.\n"
        try Data(contents.utf8).write(to: file)
        let settings = root.appending(path: "settings.json"), config = root.appending(path: "config.toml")
        try Data("{\"model\":\"keep-claude\"}\n".utf8).write(to: settings)
        try Data("model = 'keep-codex'\n".utf8).write(to: config)
        func reread() throws -> SkillRecord {
            let claude = ClaudeConfig(home: root, userSettingsPath: settings.path,
                userSettings: JSONC.object(at: settings) ?? [:])
            let codex = CodexConfig(home: root, configPath: config.path, text: try String(contentsOf: config, encoding: .utf8))
            return try #require(SkillScanner.parse(dir: dir, skillFile: file,
                location: .init(url: dir.deletingLastPathComponent(), scope: .shared, owner: nil, visibleTo: [.claude, .codex, .cursor]),
                claude: claude, codex: codex, lock: [:]))
        }
        for selected in [AgentKind.claude, .codex] {
            let kind: FixKind = selected == .claude
                ? .claudeSkillOverride(name: "review", mode: "off") : .codexSkillEnabled(path: dir.path, enabled: false)
            try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(settings.path) {
                try await CodexConfigEditor.$scopedConfigPath.withValue(config.path) {
                    let plan = try FixPlanner.plan(FixAction(label: "Disable for \(selected.rawValue)", kind: kind), finding: nil)
                    let record = try await apply(plan)
                    let changed = try reread()
                    #expect(changed.configuration(for: selected).availability == .disabled)
                    #expect(changed.configuration(for: selected == .claude ? .codex : .claude).isAvailable)
                    #expect(changed.configuration(for: .cursor).isAvailable)
                    #expect(try String(contentsOf: file, encoding: .utf8) == contents)
                    _ = try UndoExecutor.undo(record)
                    let restored = try reread()
                    #expect(restored.configuration(for: .claude).isAvailable)
                    #expect(restored.configuration(for: .codex).isAvailable)
                }
            }
        }
    }

    @Test func claudeCommentsAndUnrelatedJSONCFilesArePreservedWithoutDroppingContent() throws {
        let root = TestSandbox.tempDirectory("capability-comments")
        let shared = root.appending(path: "settings.json"), local = root.appending(path: "settings.local.json")
        let commented = "{ // retain this note\n  \"skillOverrides\": {\"review\": \"off\"}\n}\n"
        let valid = "{\"skillOverrides\":{\"review\":\"off\"},\"keep\":42}\n"
        try Data(commented.utf8).write(to: shared)
        let recorder = WriteRecorder()
        #expect(throws: FixExecutor.FixError.self) {
            try WriteJournal.$recorder.withValue(recorder) {
                try ClaudeSettingsEditor.setSkillOverride(file: shared.path, name: "review", mode: "on")
            }
        }
        #expect(recorder.recorded.isEmpty)
        #expect(try String(contentsOf: shared, encoding: .utf8) == commented)
        // An unrelated commented sibling must not block a safe edit of strict JSON beside it.
        try Data(valid.utf8).write(to: shared)
        let unrelated = "{ // local note\n  \"model\": \"keep-local\"\n}\n"
        try Data(unrelated.utf8).write(to: local)
        try ClaudeSettingsEditor.setSkillOverride(file: shared.path, name: "review", mode: "on")
        #expect(try String(contentsOf: local, encoding: .utf8) == unrelated)
        #expect(JSONC.object(at: shared)?["skillOverrides"] == nil)
        #expect(JSONC.object(at: shared)?["keep"] as? Int == 42)
    }

    @Test func undoRefusesAnInterveningEditAndForcedRestoreBacksItUp() async throws {
        let file = TestSandbox.tempDirectory("capability-undo-conflict").appending(path: "settings.json")
        let before = "{\"enabledPlugins\":{\"review@fixture\":true},\"keep\":42}\n"
        try Data(before.utf8).write(to: file)
        try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(file.path) {
            let plan = try FixPlanner.plan(FixAction(label: "Disable plugin", kind: .claudePluginEnabled(identifier: "review@fixture", enabled: false)), finding: nil)
            let record = try await apply(plan)
            let edited = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "42", with: "43")
            try Data(edited.utf8).write(to: file)
            #expect(UndoExecutor.state(for: record) == .changedSinceFix(path: file.resolvingSymlinksInPath().path))
            #expect(throws: UndoExecutor.Refusal.self) { try UndoExecutor.undo(record) }
            #expect(try String(contentsOf: file, encoding: .utf8) == edited)
            let restore = try UndoExecutor.undo(record, force: true)
            #expect(try String(contentsOf: file, encoding: .utf8) == before)
            let backup = try #require(restore.writes.first?.backupPath)
            #expect(try String(contentsOfFile: backup, encoding: .utf8) == edited)
        }
    }

    private func apply(_ plan: FixPlan) async throws -> FixRecord {
        let recorder = WriteRecorder()
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        return FixRecord.applied(plan.fix, label: plan.fix.label, finding: nil, writes: recorder.recorded, metrics: [], before: [])
    }
}
