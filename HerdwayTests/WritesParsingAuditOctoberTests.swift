import Testing
import Foundation
@testable import Herdway

@Suite(.sandboxedWrites)
struct WritesParsingAuditOctoberTests {
    @Test(arguments: ["\"opus\"", "\"sonnet\""])
    func settingsWithOverflowingNumbersCanBePreviewed(_ value: String) throws {
        let file = TestSandbox.tempDirectory("overflowing-settings-number").appending(path: "settings.json")
        let before = "{\"model\":\"opus\",\"limits\":{\"minimum\":-1e999},\"enabled\":true}\n"
        try Data(before.utf8).write(to: file)

        let plan = try #require(try ClaudeSettingsEditor.planSet(file: file.path, key: "model", jsonValue: value).first)
        let object = try #require(JSONC.parse(Data(plan.renderedText.utf8)) as? [String: Any])
        #expect(object["model"] as? String == (value == "\"opus\"" ? "opus" : "sonnet"))
        #expect(object.dict("limits")?["minimum"] as? Double == -.infinity)
        #expect(plan.renderedText.contains("-1e999"))
        if value == "\"opus\"" { #expect(plan.renderedText == before) }
        #expect(try Data(contentsOf: file) == Data(before.utf8))
    }

    @Test func largeStrictSettingsStillRejectTrailingCommas() throws {
        let file = TestSandbox.tempDirectory("large-strict-json").appending(path: "settings.json")
        let padding = String(repeating: " ", count: JSONC.lenientLimit)
        for text in [#"{"skillOverrides":{"review":"off"},}"#,
                     #"{"permissions":{"allow":["Read",]}}"#] {
            let data = Data((text + padding).utf8)
            try data.write(to: file)
            #expect(JSONC.strictError(data) != nil)
            #expect(JSONC.strictObject(at: file) == nil)
            #expect(CapabilityPolicyScanner.read(agent: .claude, file: file.path, strict: true).issue != nil)
            #expect(throws: FixExecutor.FixError.self) {
                _ = try ClaudeSettingsEditor.planSet(file: file.path, key: "model", jsonValue: "\"test\"")
            }
            #expect(try Data(contentsOf: file) == data)
        }
        let valid = Data((#"{"text":"a,} and b,]","enabled":true}"# + padding).utf8)
        #expect(JSONC.strictError(valid) == nil)
    }

    @Test func oversizedCommentedConfigDoesNotReceiveASuccessfulValidation() throws {
        let file = TestSandbox.tempDirectory("large-commented-json").appending(path: "opencode.jsonc")
        let data = Data((#"{"mcp":{}} /* comment */"# + String(repeating: " ", count: JSONC.lenientLimit)).utf8)
        try data.write(to: file)
        #expect(JSONC.parse(data) == nil)
        #expect(JSONC.validationError(at: file) != nil, "Validation must explain why the scanner refused the file")
    }

    @Test func validationRefusesAFileAboveTheReadLimitBeforeReadingIt() throws {
        let file = TestSandbox.tempDirectory("json-validation-limit").appending(path: "config.json")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(JSONC.fileLimit) + 1)
        #expect(JSONC.validationError(at: file)?.contains("read limit") == true)
    }

    @Test func malformedTrailingContentDoesNotValidateAnAgentDefinition() throws {
        let file = TestSandbox.tempDirectory("agent-trailing-sequence").appending(path: "reviewer.md")
        let text = "---\nname: reviewer\ndescription: Reviews changes\n- unexpected sequence\n---\nReview the diff.\n"
        try Data(text.utf8).write(to: file)

        let parsed = FrontMatter.parse(text)
        #expect(parsed.parseError != nil)
        #expect(parsed.string("name") == "reviewer", "The last valid fields remain available for the inspector")
        let agent = try #require(SubAgentScanner.parse(file: file, agent: .claude, scope: .user,
                                                      projectPath: nil, pluginId: nil))
        #expect(!agent.isValid)
        #expect(agent.skipReason?.contains("unexpected content") == true)
    }

    @Test func malformedCodexPolicyFallsBackToImplicitInvocation() throws {
        let skill = TestSandbox.tempDirectory("malformed-skill-policy")
        let file = skill.appending(path: "agents/openai.yaml")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for text in [
            "policy:\n  allow_implicit_invocation: false\n- unexpected sequence\n",
            "  policy:\n    allow_implicit_invocation: false\nunexpected: outdent\n",
            "- unexpected root sequence\n"
        ] {
            #expect(throws: (any Error).self) { try MiniYAML(text: text).parseDocument() }
            try Data(text.utf8).write(to: file)
            #expect(SkillScanner.codexAllowsImplicitInvocation(skillDir: skill))
        }
    }

    @Test func aCompletePolicyMayContainCommentsAndAnIndentlessSequence() throws {
        let text = "# header\npolicy:\n  allow_implicit_invocation: false\ninterface:\n  display_name: Review\ndependencies:\n- Read\n- Grep\n# trailing comment\n\n"
        let doc = try MiniYAML(text: text).parseDocument()
        #expect(doc["policy"]?.mapValue?["allow_implicit_invocation"] == .bool(false))
        #expect(doc["dependencies"]?.stringList == ["Read", "Grep"])
    }

    @Test func aSkillSwitchRefusesToReplaceANonObjectOverrideField() throws {
        let file = TestSandbox.tempDirectory("override-field-shape").appending(path: "settings.json")
        for literal in ["null", "[]", "[\"keep-me\"]", "false", "\"keep-me\""] {
            let before = Data("{\"skillOverrides\":\(literal),\"model\":\"keep\"}\n".utf8)
            try before.write(to: file)
            #expect(throws: FixExecutor.FixError.self) {
                try ClaudeSettingsEditor.planSkillOverride(file: file.path, name: "review", mode: "off")
            }
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func aPluginSwitchRefusesToReplaceANonObjectPluginField() throws {
        let file = TestSandbox.tempDirectory("plugin-field-shape").appending(path: "settings.json")
        for literal in ["null", "[]", "[\"keep-me\"]", "false", "\"keep-me\""] {
            let before = Data("{\"enabledPlugins\":\(literal),\"model\":\"keep\"}\n".utf8)
            try before.write(to: file)
            #expect(throws: FixExecutor.FixError.self) {
                try ClaudeSettingsEditor.planPluginEnabled(file: file.path, id: "review@market", enabled: false)
            }
            #expect(try Data(contentsOf: file) == before)
        }
    }

    @Test func validPluginVersionConstraintsSurviveAnUnrelatedSwitch() throws {
        let file = TestSandbox.tempDirectory("plugin-version-constraint-edit").appending(path: "settings.json")
        let before = "{\"enabledPlugins\":{\"keep@market\":[\"^1.0.0\"],\"review@market\":true}}\n"
        try Data(before.utf8).write(to: file)
        let plan = try #require(try ClaudeSettingsEditor.planPluginEnabled(file: file.path,
            id: "review@market", enabled: false).first)
        let object = try #require(JSONC.parse(Data(plan.renderedText.utf8)) as? [String: Any])
        #expect(object.dict("enabledPlugins")?["keep@market"] as? [String] == ["^1.0.0"])
        #expect(object.dict("enabledPlugins")?.bool("review@market") == false)
    }
}
