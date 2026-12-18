import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct CapabilityChangeTests {
    private func skillInventory() throws -> Inventory {
        let root = TestSandbox.tempDirectory("change-receipt")
        let directory = root.appending(path: "review")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "---\nname: review\ndescription: Review the changes.\n---\nReview.\n".write(to: directory.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        let skill = try #require(SkillScanner.parse(dir: directory, skillFile: directory.appending(path: "SKILL.md"),
            location: SkillLocation(url: root, scope: .shared, owner: nil, visibleTo: [.claude, .codex, .cursor]),
            claude: ClaudeConfig(home: root, userSettingsPath: root.appending(path: "settings.json").path, userSettings: [:]),
            codex: CodexConfig(home: root, configPath: root.appending(path: "config.toml").path, text: ""), lock: [:]))
        var inventory = Inventory(); inventory.skills = [skill]; inventory.capabilityPolicies = []
        return inventory
    }

    @Test func aSharedSkillPreviewNamesTheOtherConsumersWithoutChangingTheirPolicy() throws {
        let inventory = try skillInventory()
        let fix = FixAction(label: "Disable review", kind: .codexSkillEnabled(path: inventory.skills[0].path, enabled: false))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .user))
        #expect(change.agent == .codex && change.scope == .user)
        #expect(Set(change.sharedConsumers) == [.claude, .cursor])
        #expect(change.subjectIDs == [inventory.skills[0].id])
        let codexVerified = try #require(VerifiedVersions.entry(for: .codex)?.version)
        #expect(change.reloadInstruction.contains(codexVerified))
        #expect(change.reloadInstruction.contains("live reload is not verified"))
    }

    @Test(arguments: [CapabilityContext.all, .project("/fixture/work/other")])
    func projectDestinationRetainsItsContextIndependentlyOfTheBrowser(_ context: CapabilityContext) throws {
        let root = "/fixture/work/app"
        let server = MCPScanner.record(name: "docs", fields: MCPFields(json: ["command": "/usr/bin/true"]),
            agent: .claude, scope: .project, projectPath: root, pluginId: nil, sourceFile: root + "/.mcp.json", enabled: true, enabledReason: nil)
        var inventory = Inventory(); inventory.mcpServers = [server]; inventory.capabilityPolicies = []
        let fix = FixAction(label: "Disable docs", kind: .claudeMCPDisabled(settingsFile: root + "/.claude/settings.local.json", key: "disabledMcpjsonServers", name: "docs", disabled: true))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: context))
        #expect(change.scope == .project && change.project == root)
        #expect(change.subjectIDs == [server.id])
        #expect(change.affectedProjects == [root])
    }

    @Test func aggregateProjectSkillChangesRetainTheirFeedbackTargetWithoutClaimingUserAvailability() throws {
        var inventory = try skillInventory()
        var skill = inventory.skills[0]
        skill.sourceBindings = skill.sources.map { source in
            var result = source; result.scope = .project; result.projectPath = "/fixture/project"; return result
        }
        inventory.skills = [skill]
        let fix = FixAction(label: "Disable", kind: .codexSkillEnabled(path: skill.path, enabled: false))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .all))
        #expect(change.subjectIDs == [skill.id])
        #expect(change.scope == .user)
        let receipt = CapabilityChangeReceipt.verify(change, files: [], inventory: inventory, recordID: "fix")
        #expect(receipt.result == .couldNotVerify)
        #expect(receipt.detail.contains("Select its working directory"))
    }

    @Test func aUserMCPSwitchCannotClaimToChangeAProjectEnabledOverride() throws {
        let root = "/fixture/work/app"
        func server(_ project: String?, _ fields: [String: Any]) -> MCPServerRecord {
            MCPScanner.record(name: "docs", fields: MCPFields(json: fields), agent: .codex,
                scope: project == nil ? .user : .project, projectPath: project, pluginId: nil,
                sourceFile: (project ?? "/fixture/home") + "/.codex/config.toml", enabled: fields["enabled"] as? Bool ?? true, enabledReason: nil)
        }
        var inventory = Inventory(); inventory.capabilityPolicies = []
        inventory.mcpServers = [server(nil, ["command": "/usr/bin/true"]), server(root, ["enabled": false])]
        let fix = FixAction(label: "Enable docs", kind: .codexMCPEnabled(name: "docs", enabled: true))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .project(root)))
        #expect(change.scope == .user)
        #expect(change.blockedReason?.contains("project scope") == true)
    }

    @Test func verificationDistinguishesDisabledUnknownMissingAndUpdatedConfiguration() throws {
        var inventory = try skillInventory()
        let fix = FixAction(label: "Enable review", kind: .codexSkillEnabled(path: inventory.skills[0].path, enabled: true))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .user))
        #expect(CapabilityChangeReceipt.verify(change, files: [], inventory: inventory, recordID: "fix").result == .updated)
        inventory.capabilityPolicies = [.init(agent: .codex, sourceFile: "/fixture/config.toml", rules: [.init(key: "skills.config", selector: "review", value: "false")])]
        #expect(CapabilityChangeReceipt.verify(change, files: [], inventory: inventory, recordID: "fix").result == .stillDisabled)
        inventory.capabilityPolicies = [.init(agent: .codex, sourceFile: "/fixture/config.toml", issue: "Permission denied")]
        let unknown = CapabilityChangeReceipt.verify(change, files: [], inventory: inventory, recordID: "fix")
        #expect(unknown.result == .couldNotVerify && unknown.detail.contains("Permission denied"))
        inventory.skills = []; inventory.capabilityPolicies = []
        #expect(CapabilityChangeReceipt.verify(change, files: [], inventory: inventory, recordID: "fix").result == .couldNotVerify)
    }

    @Test func verificationRereadsExactBytesAndDoesNotTreatWriteSuccessAsReadSuccess() throws {
        let inventory = try skillInventory()
        let fix = FixAction(label: "Enable", kind: .codexSkillEnabled(path: inventory.skills[0].path, enabled: true))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .user))
        let file = TestSandbox.tempDirectory("verification-read").appending(path: "config.toml")
        let planned = FixPlan.FileChange(path: file.path, before: nil, after: "enabled = true\n", validation: .toml)
        #expect(CapabilityChangeReceipt.verify(change, files: [planned], inventory: inventory, recordID: nil).result == .couldNotVerify)
        try "enabled = false\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(CapabilityChangeReceipt.verify(change, files: [planned], inventory: inventory, recordID: nil).result == .couldNotVerify)
        try planned.after.write(to: file, atomically: true, encoding: .utf8)
        #expect(CapabilityChangeReceipt.verify(change, files: [planned], inventory: inventory, recordID: nil).result == .updated)
    }

    @Test func changedPolicyInputInvalidatesAWriteToAnotherFile() async throws {
        let root = TestSandbox.tempDirectory("policy-guard")
        let destination = root.appending(path: "settings.json"), policy = root.appending(path: "project/config.toml")
        try FileManager.default.createDirectory(at: policy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "{}\n".write(to: destination, atomically: true, encoding: .utf8)
        try "model = 'first'\n".write(to: policy, atomically: true, encoding: .utf8)
        var inventory = Inventory()
        inventory.capabilityPolicies = [.init(agent: .claude, sourceFile: policy.path, contentHash: FS.sha256(Data("model = 'first'\n".utf8)))]
        let fix = FixAction(label: "Set", kind: .claudeSetting(file: destination.path, key: "fastMode", jsonValue: "true"))
        let plan = try FixPlanner.withCapability(FixPlanner.plan(fix, finding: nil), inventory: inventory, context: .user)
        try "model = 'changed'\n".write(to: policy, atomically: true, encoding: .utf8)
        do { try await FixPlanner.commit(plan); Issue.record("A changed policy must invalidate the preview") }
        catch is FixPlanner.Stale { }
        #expect(try String(contentsOf: destination, encoding: .utf8) == "{}\n")
    }

    @Test(arguments: ["settings.json", "settings.local.json", "policy.json"], [false, true])
    func policyChangesBetweenScanAndPreviewRequireARescan(_ changedName: String, _ existed: Bool) throws {
        let root = TestSandbox.tempDirectory("policy-before-preview")
        let destination = root.appending(path: "settings.json")
        let changed = root.appending(path: changedName)
        if changed != destination { try "{}\n".write(to: destination, atomically: true, encoding: .utf8) }
        if existed { try "{}\n".write(to: changed, atomically: true, encoding: .utf8) }
        var inventory = Inventory()
        inventory.capabilityPolicies = ["settings.json", "settings.local.json", "policy.json"].map {
            CapabilityPolicyScanner.read(agent: .claude, file: root.appending(path: $0).path, strict: true)
        }
        let intervening = "{\"fastMode\": false}\n"
        try intervening.write(to: changed, atomically: true, encoding: .utf8)
        let fix = FixAction(label: "Set", kind: .claudeSetting(file: destination.path, key: "fastMode", jsonValue: "true"))
        let plan = try FixPlanner.plan(fix, finding: nil)
        do {
            _ = try FixPlanner.withCapability(plan, inventory: inventory, context: .user)
            Issue.record("A policy changed since scanning, so the capability preview must require a rescan")
        } catch let error as FixExecutor.FixError {
            #expect(error.description.contains("changed since the inventory was read"))
        }
        #expect(try String(contentsOf: changed, encoding: .utf8) == intervening)
    }

    @Test func receiptSurvivesTheLedgerAndOldRowsStillDecode() throws {
        let inventory = try skillInventory()
        let fix = FixAction(label: "Disable", kind: .codexSkillEnabled(path: inventory.skills[0].path, enabled: false))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .user))
        var record = FixRecord.applied(fix, label: fix.label, finding: nil, writes: [], metrics: [], before: [])
        record.capabilityReceipt = .init(change: change, result: .updated, detail: "Configuration re-read", checkedAt: Date(), recordID: record.id)
        let encoded = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(FixRecord.self, from: encoded).capabilityReceipt == record.capabilityReceipt)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "capabilityReceipt")
        #expect(try JSONDecoder().decode(FixRecord.self, from: JSONSerialization.data(withJSONObject: object)).capabilityReceipt == nil)
    }

    @Test func undoVerificationChecksAlreadyRestoredFilesAndDanglingLinks() throws {
        let inventory = try skillInventory()
        let fix = FixAction(label: "Enable", kind: .codexSkillEnabled(path: inventory.skills[0].path, enabled: true))
        let change = try #require(CapabilityChange.describe(fix, inventory: inventory, context: .user))
        let root = TestSandbox.tempDirectory("verify-partial-undo"), first = root.appending(path: "first"), second = root.appending(path: "second")
        try "before".write(to: first, atomically: true, encoding: .utf8)
        let writes = [FileWrite(path: first.path, change: .replaced, shaBefore: FS.sha256(Data("before".utf8))),
                      FileWrite(path: second.path, change: .created)]
        var record = FixRecord.applied(fix, label: fix.label, finding: nil, writes: writes, metrics: [], before: [])
        record.undoneWriteCount = 1
        #expect(CapabilityChangeReceipt.verifyUndo(change, original: record, inventory: inventory).result == .restored)
        try "intervening edit".write(to: first, atomically: true, encoding: .utf8)
        #expect(CapabilityChangeReceipt.verifyUndo(change, original: record, inventory: inventory).result == .couldNotVerify)
        try "before".write(to: first, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: root.appending(path: "missing"))
        #expect(CapabilityChangeReceipt.verifyUndo(change, original: record, inventory: inventory).result == .couldNotVerify)
    }
}
