import Testing
import Foundation
@testable import Herdway

@Suite(.sandboxedWrites)
struct FlowCollectionReviewTests {
    @Test(arguments: [#""PreToolUse": ["Read", "Grep"]"#,
                      #"'PreToolUse': [Read, Grep]"#,
                      #"PreToolUse:   [Read, Grep]"#])
    func flowMapListsKeepTheirTypeAfterColonWhitespace(_ entry: String) throws {
        let doc = try MiniYAML(text: "hooks: {\(entry)}").parseDocument()
        #expect(doc["hooks"]?.mapValue?["PreToolUse"]?.stringList == ["Read", "Grep"])
    }

    @Test func flowMapValuesCanContainOtherFlowMaps() throws {
        let doc = try MiniYAML(text: #"metadata: {settings: {enabled: false, "tools": [Read, {name: Grep}]}}"#).parseDocument()
        let settings = try #require(doc["metadata"]?.mapValue?["settings"]?.mapValue)
        #expect(settings["enabled"] == .bool(false))
        #expect(settings["tools"]?.listValue == [.string("Read"), .map(["name": .string("Grep")])])
    }

    @Test func quotedCollectionTextRemainsAString() throws {
        let doc = try MiniYAML(text: #"metadata: {listText: "[Read, Grep]", mapText: '{enabled: false}', nested: ["[Read]", '{enabled: false}']}"#).parseDocument()
        let metadata = try #require(doc["metadata"]?.mapValue)
        #expect(metadata["listText"] == .string("[Read, Grep]"))
        #expect(metadata["mapText"] == .string("{enabled: false}"))
        #expect(metadata["nested"]?.listValue == [.string("[Read]"), .string("{enabled: false}")])
    }

    @Test func deeplyNestedFlowMapsStayBounded() throws {
        let text = "metadata: " + String(repeating: "{nested: ", count: 1_000) + "false" + String(repeating: "}", count: 1_000)
        var value = try MiniYAML(text: text).parseDocument()["metadata"]
        var levels = 0
        while let nested = value?.mapValue?["nested"] { levels += 1; value = nested }
        #expect(levels <= 33)
        #expect(value?.stringValue?.contains("false") == true)
    }

    @Test func agentHookCountIncludesAQuotedFlowMapKey() throws {
        let file = TestSandbox.tempDirectory("flow-map-agent-hooks").appending(path: "reviewer.md")
        let text = """
        ---
        name: reviewer
        description: Reviews code
        hooks: {"PreToolUse": [{matcher: Bash, hooks: [{type: command, command: echo}]}]}
        ---
        Review the changes.
        """
        try Data(text.utf8).write(to: file)
        let agent = try #require(SubAgentScanner.parse(file: file, agent: .claude, scope: .user,
                                                      projectPath: nil, pluginId: nil))
        #expect(agent.isValid)
        #expect(agent.hookCount == 1)
    }
}
