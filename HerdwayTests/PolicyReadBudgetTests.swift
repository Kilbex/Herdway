import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites, .serialized)
struct PolicyReadBudgetTests {
    private let project = "/fixture/project"

    /// Behave like GuardedIO, including returning a successful prefix when the caller sets a cap.
    private func reader(_ data: Data, limit: Int = ConfigurationScan.byteLimit) -> ConfigurationScan.Reader {
        { file, maximum in
            #expect(maximum == limit + 1)
            let bytes = data.prefix(maximum)
            return (bytes, .init(path: file.path, seconds: 0, outcome: .ok(bytes: bytes.count)))
        }
    }

    private func atLimit(_ text: String) -> Data {
        var data = Data(text.utf8)
        data.append(Data(repeating: 0x20, count: ConfigurationScan.byteLimit - data.count))
        return data
    }

    @Test func completePlainJSONAndCommentedPermissionsAtTheLimit() {
        let plain = atLimit(#"{"skillOverrides":{"レビュー":"off"}}"#)
        let layer = CapabilityPolicyScanner.read(agent: .claude, file: project + "/.claude/settings.json",
                                                project: project, strict: true, using: reader(plain))
        #expect(layer.issue == nil)
        #expect(layer.rules.map(\.selector) == ["レビュー"])
        #expect(layer.contentHash == FS.sha256(plain))

        let jsonc = atLimit(#"{"permission":{/* "skill":{} */"skill":{"review":"deny","\u002a":"allow",},},}"#)
        let openCode = CapabilityPolicyScanner.read(agent: .opencode, file: project + "/opencode.jsonc",
                                                   project: project, using: reader(jsonc))
        #expect(openCode.issue == nil)
        #expect(openCode.rules.map(\.selector) == ["review", "*"])
        #expect(openCode.rules.map(\.value) == ["deny", "allow"])
        #expect(openCode.contentHash == FS.sha256(jsonc))
    }

    @Test func aValidPrefixNeverVerifiesAnOversizedFile() {
        let files: [(AgentKind, String, String)] = [
            (.claude, ".claude/settings.json", #"{"enabledPlugins":{"review":true}}"#),
            (.claude, ".claude.json", #"{"skillOverrides":{"review":"off"}}"#),
            (.cursor, ".cursor/mcp.json", #"{"mcpServers":{}}"#),
            (.opencode, "opencode.json", #"{"permission":{"skill":{"*":"deny"}}}"#),
            (.opencode, "opencode.jsonc", #"/* note */ {"permission":{"skill":{"*":"allow",}}}"#)
        ]
        for (agent, name, prefix) in files {
            let data = atLimit(prefix) + Data([0x20])
            let layer = CapabilityPolicyScanner.read(agent: agent, file: project + "/" + name, project: project,
                                                    strict: name.hasSuffix("settings.json"), using: reader(data))
            #expect(layer.issue?.contains("scan limit") == true, "\(name)")
            #expect(layer.contentHash == nil && layer.rules.isEmpty && layer.pluginSwitches.isEmpty)
            #expect(layer.affectsMCP && layer.affectsSkills == (agent != .cursor))
            if agent == .opencode {
                let direct = CapabilityPolicyScanner.openCode(String(decoding: data, as: UTF8.self), source: name)
                #expect(direct.issue == layer.issue && direct.contentHash == nil)
            }
        }
    }

    @Test func skippedOpenCodeSourceCannotInheritDefinitionsFromAnotherFile() throws {
        let root = TestSandbox.tempDirectory("opencode-policy-precedence")
        let json = root.appending(path: "opencode.json")
        let jsonc = root.appending(path: "opencode.jsonc")
        try Data(#"{"agent":{"review":{}}}"#.utf8).write(to: json)
        #expect(OpenCodeConfig.projectConfig(root.path)?["agent"] != nil)
        try (atLimit("{}") + Data([0x20])).write(to: jsonc)
        #expect(OpenCodeConfig.projectConfig(root.path) == nil)
        let skipped = CapabilityPolicyScanner.read(agent: .opencode, file: jsonc.path, project: root.path)
        #expect(skipped.issue?.contains("scan limit") == true && skipped.contentHash == nil)
    }

    @Test func aDuplicateAfterLargeUserHistoryStillInvalidatesThePolicy() {
        let history = String(repeating: "x", count: ConfigurationScan.byteLimit)
        let data = Data(#"{"a":1,"history":"\#(history)","\u0061":2}"#.utf8)
        let layer = CapabilityPolicyScanner.read(agent: .claude, file: "/fixture/.claude.json",
                                                using: reader(data, limit: Int(JSONC.fileLimit)))
        #expect(layer.issue?.contains("Duplicate") == true)
        #expect(layer.contentHash == FS.sha256(data))

        let nested = #"{"x":1,"x":2,"permission":{"skill":{"review":"ask","rev\u0069ew":"deny"}}}"#
        #expect(JSONC.duplicateKey(in: nested, withinRoot: "permission") == "permission.skill.review")
        let openCode = CapabilityPolicyScanner.openCode(nested, source: "opencode.json")
        #expect(openCode.issue?.contains("Duplicate") == true && openCode.rules.isEmpty)
    }

    @Test func codexDoesNotApplyATruncatedTableEvenWhenItsPrefixParses() throws {
        let bytes = atLimit("[[skills.config]]\nname = \"review\"\nenabled = false\n")
        let file = project + "/.codex/config.toml"
        let exact = CapabilityPolicyScanner.read(agent: .codex, file: file, project: project, toml: true, using: reader(bytes))
        #expect(exact.issue == nil && exact.contentHash == FS.sha256(bytes))
        #expect(exact.rules.map(\.selector) == ["review"])

        let oversized = bytes + Data("[plugins.review]\nenabled = false\n".utf8)
        for trusted in [true, false] {
            let layer = CapabilityPolicyScanner.read(agent: .codex, file: file, project: project, toml: true,
                                                    trusted: trusted, using: reader(oversized))
            #expect(layer.trusted == trusted)
            #expect(layer.issue?.contains("scan limit") == true && layer.contentHash == nil)
            #expect(layer.rules.isEmpty && layer.pluginSwitches.isEmpty)
        }
        let document = try #require(CodexConfig.projectConfig(project, using: reader(oversized)))
        #expect(document.error?.contains("scan limit") == true && document.root.isEmpty)
        let missing = CodexConfig.projectConfig(project) { url, _ in
            (nil, .init(path: url.path, seconds: 0, outcome: .absent))
        }
        #expect(missing == nil)
    }

    @Test func skippedUntrustedCodexSettingsAndRolesRemainVisible() throws {
        let home = TestSandbox.tempDirectory("policy-read-budget")
        let repo = home.appending(path: "repo")
        let directory = repo.appending(path: ".codex")
        try FileManager.default.createDirectory(at: directory.appending(path: "agents"), withIntermediateDirectories: true)
        let data = atLimit("[agents.partial]\ndescription = \"incomplete\"\n") + Data([0x20])
        try data.write(to: directory.appending(path: "config.toml"))
        try data.write(to: directory.appending(path: "agents/reviewer.toml"))
        let claude = ClaudeConfig(home: home, userSettingsPath: home.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: home, configPath: home.appending(path: "config.toml").path, text: "")
        var inventory = Inventory()
        InventoryScanner().scanProject(repo.path, inv: &inventory, installed: [.codex], claude: claude, codex: codex,
                                       antigravity: AntigravityConfig(home: home), addLocation: { _, _, _, _, _ in }, home: home)
        #expect(inventory.warnings.contains { $0.contains(".codex/config.toml") && $0.contains("scan limit") })
        #expect(inventory.subagents.map(\.name) == ["reviewer"])
        let role = try #require(inventory.subagents.first)
        #expect(!role.isValid && role.disabled && role.skipReason?.contains("scan limit") == true)
    }
}
