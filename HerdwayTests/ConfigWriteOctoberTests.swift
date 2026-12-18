import Testing
import Foundation
@testable import Herdway

@Suite(.sandboxedWrites)
struct ConfigWriteOctoberTests {
    @Test(arguments: ["plugin", "skill", "server", "setting"])
    func aDuplicateInAHigherPriorityFileCannotHideTheActiveEntry(_ kind: String) throws {
        let root = TestSandbox.tempDirectory("preview-duplicate-precedence")
        let shared = root.appending(path: "settings.json")
        let local = root.appending(path: "settings.local.json")
        let key: String, value: String
        switch kind {
        case "plugin": key = "enabledPlugins"; value = #"{"fixture":false}"#
        case "skill": key = "skillOverrides"; value = #"{"fixture":"off"}"#
        case "server": key = "disabledMcpServers"; value = #"["fixture"]"#
        default: key = "model"; value = #""local-model""#
        }
        let empty = kind == "server" ? "[]" : kind == "setting" ? #""first-model""# : "{}"
        let localText = "{\"other\":1,\"other\":2,\"\(key)\":\(empty),\"\(key)\":\(value)}"
        let sharedText = kind == "skill" || kind == "server" ? "{\"\(key)\":\(value)}" : "{}"
        try Data(sharedText.utf8).write(to: shared)
        try Data(localText.utf8).write(to: local)

        #expect(throws: FixExecutor.FixError.self) {
            switch kind {
            case "plugin": _ = try ClaudeSettingsEditor.planPluginEnabled(file: shared.path, id: "fixture", enabled: true)
            case "skill": _ = try ClaudeSettingsEditor.planSkillOverride(file: shared.path, name: "fixture", mode: "on")
            case "server": _ = try ClaudeSettingsEditor.planListMembership(file: shared.path, key: key, value: "fixture", present: false)
            default: _ = try ClaudeSettingsEditor.planSet(file: shared.path, key: key, jsonValue: #""new-model""#)
            }
        }
        #expect(try String(contentsOf: shared, encoding: .utf8) == sharedText)
        #expect(try String(contentsOf: local, encoding: .utf8) == localText)
    }

    @Test func anUnrelatedDuplicateDoesNotBlockEditingAnotherSettingsFile() throws {
        let root = TestSandbox.tempDirectory("preview-unrelated-duplicate")
        let shared = root.appending(path: "settings.json")
        let local = root.appending(path: "settings.local.json")
        try Data("{}".utf8).write(to: shared)
        try Data(#"{"other":1,"other":2}"#.utf8).write(to: local)
        let plan = try ClaudeSettingsEditor.planPluginEnabled(file: shared.path, id: "fixture", enabled: true)
        #expect(plan.map(\.file) == [shared.path])
    }

    @Test func anIgnoredInvalidSiblingDoesNotBlockAnUnrelatedWrite() throws {
        let root = TestSandbox.tempDirectory("preview-ignored-invalid-sibling")
        let shared = root.appending(path: "settings.json")
        let local = root.appending(path: "settings.local.json")
        try Data("{}".utf8).write(to: shared)
        try Data(#"{"enabledPlugins":{},"enabledPlugins":{"fixture":false}, /* ignored by Claude */}"#.utf8).write(to: local)
        let plan = try ClaudeSettingsEditor.planPluginEnabled(file: shared.path, id: "fixture", enabled: true)
        #expect(plan.map(\.file) == [shared.path])
    }

    @Test func aLinkChainBeyondTheResolutionLimitCannotRedirectAPreviewedWrite() throws {
        let root = TestSandbox.tempDirectory("preview-long-link-chain")
        let target = root.appending(path: "target.md")
        try Data("before".utf8).write(to: target)
        let links = (0..<17).map { root.appending(path: "link-\($0)") }
        for index in links.indices {
            try FileManager.default.createSymbolicLink(at: links[index],
                                                       withDestinationURL: index + 1 < links.count ? links[index + 1] : target)
        }
        let fix = FixAction(label: "Update", kind: .writeFile(path: links[0].path, contents: "after"))
        #expect(throws: AtomicWriter.UnresolvedSymlink.self) { try FixPlanner.plan(fix, finding: nil) }
        #expect(throws: AtomicWriter.UnresolvedSymlink.self) { try AtomicWriter.write("after", to: links[0]) }
        #expect(try String(contentsOf: target, encoding: .utf8) == "before")
    }

    @Test func aCyclicLinkCannotBeReplacedByAWrite() throws {
        let root = TestSandbox.tempDirectory("preview-cyclic-link")
        let first = root.appending(path: "first"), second = root.appending(path: "second")
        try FileManager.default.createSymbolicLink(at: first, withDestinationURL: second)
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: first)
        #expect(throws: AtomicWriter.UnresolvedSymlink.self) { try AtomicWriter.write("after", to: first) }
        #expect(FS.isSymlink(first))
        #expect(FS.isSymlink(second))
    }

    @Test func anExistingTargetBehindALongChainIsNeverPreviewedAsNew() throws {
        let root = TestSandbox.tempDirectory("preview-long-existing-target")
        let target = root.appending(path: "target.md")
        try Data("before".utf8).write(to: target)
        let links = (0..<16).map { root.appending(path: "link-\($0)") }
        for index in links.indices {
            try FileManager.default.createSymbolicLink(at: links[index],
                                                       withDestinationURL: index + 1 < links.count ? links[index + 1] : target)
        }
        let fix = FixAction(label: "Update", kind: .writeFile(path: links[0].path, contents: "after"))
        if FS.exists(links[0]) {
            let plan = try FixPlanner.plan(fix, finding: nil)
            #expect(plan.files.first?.before == "before")
        } else {
            #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(fix, finding: nil) }
        }
        #expect(try String(contentsOf: target, encoding: .utf8) == "before")
    }

    @Test(arguments: ["file", "claude", "codex"], [false, true])
    func anUnchangedSymlinkCanApplyItsPreviewAndRecordsThePhysicalDestination(_ kind: String, _ exists: Bool) async throws {
        let root = TestSandbox.tempDirectory("preview-existing-link")
        let name = kind == "file" ? "rules.md" : kind == "claude" ? "settings.json" : "config.toml"
        let destination = root.appending(path: name), target = root.appending(path: "dotfiles/" + name)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if exists { try (kind == "claude" ? "{}\n" : "").write(to: target, atomically: true, encoding: .utf8) }
        try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: target)
        let action: FixKind = kind == "file" ? .writeFile(path: destination.path, contents: "Review changes.\n")
            : kind == "claude" ? .claudeSetting(file: destination.path, key: "fastMode", jsonValue: "true")
            : .codexSetKey(table: "features", key: "plugins", literal: "false")
        let recorder = WriteRecorder()
        try await CodexConfigEditor.$scopedConfigPath.withValue(destination.path) {
            let plan = try FixPlanner.plan(FixAction(label: "Change", kind: action), finding: nil)
            try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
            #expect(try Data(contentsOf: target) == Data(plan.files[0].after.utf8))
        }
        let write = try #require(recorder.recorded.first)
        #expect(recorder.recorded.count == 1)
        #expect(write.path == AtomicWriter.resolvingSymlinks(target).path)
        #expect(write.change == (exists ? .replaced : .created))
        #expect(FS.isSymlink(destination))
    }

    @Test(arguments: [false, true])
    func aPreviewRefusesARetargetedSymlinkEvenWhenTheBytesMatch(_ parentLink: Bool) async throws {
        let root = TestSandbox.tempDirectory("preview-retarget")
        let first = root.appending(path: "first"), second = root.appending(path: "second")
        for directory in [first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "before\n".write(to: directory.appending(path: "rules.md"), atomically: true, encoding: .utf8)
        }
        let link = root.appending(path: parentLink ? "current" : "rules.md")
        let firstTarget = parentLink ? first : first.appending(path: "rules.md")
        let secondTarget = parentLink ? second : second.appending(path: "rules.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: firstTarget)
        let destination = parentLink ? link.appending(path: "rules.md") : link
        let fix = FixAction(label: "Update rules", kind: .writeFile(path: destination.path, contents: "after\n"))
        let plan = try FixPlanner.plan(fix, finding: nil)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: secondTarget)
        do {
            try await FixPlanner.commit(plan)
            Issue.record("A preview must not write a different physical destination")
        } catch is FixPlanner.Stale { }
        for directory in [first, second] {
            #expect(try String(contentsOf: directory.appending(path: "rules.md"), encoding: .utf8) == "before\n")
        }
        #expect(FS.isSymlink(link))
    }

    @Test func aDeclaredCodexRoleReportsItsMalformedConfigFile() throws {
        let home = TestSandbox.tempDirectory("declared-role-invalid")
        let roleFile = home.appending(path: "agents/reviewer.toml")
        try FileManager.default.createDirectory(at: roleFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("model = \"unfinished\n".utf8).write(to: roleFile)
        let config = CodexConfig(home: home, configPath: home.appending(path: "config.toml").path,
                                 text: "[agents.reviewer]\ndescription = \"Review changes\"\nconfig_file = \"agents/reviewer.toml\"\n")

        let invalid = try #require(SubAgentScanner.scanCodex(config: config, projectPath: nil, projectDoc: nil).first)
        #expect(!invalid.isValid)
        #expect(invalid.skipReason?.contains("newline in basic string") == true)
        #expect(invalid.path == roleFile.path)

        try Data("model = \"fixture-model\"\ndeveloper_instructions = \"Review carefully\"\n".utf8).write(to: roleFile)
        let valid = try #require(SubAgentScanner.scanCodex(config: config, projectPath: nil, projectDoc: nil).first)
        #expect(valid.isValid)
        #expect(valid.skipReason == nil)
        #expect(valid.model == "fixture-model")
        #expect(valid.bodyBytes == "Review carefully".utf8.count)
    }

    @Test func aDeclaredCodexRoleRequiresAReadableFile() throws {
        let home = TestSandbox.tempDirectory("declared-role-directory")
        let roleDirectory = home.appending(path: "agents/reviewer.toml")
        try FileManager.default.createDirectory(at: roleDirectory, withIntermediateDirectories: true)
        let config = CodexConfig(home: home, configPath: home.appending(path: "config.toml").path,
                                 text: "[agents.reviewer]\ndescription = \"Review changes\"\nconfig_file = \"agents/reviewer.toml\"\n")
        let role = try #require(SubAgentScanner.scanCodex(config: config, projectPath: nil, projectDoc: nil).first)
        #expect(!role.isValid)
        #expect(role.skipReason?.contains("could not be read") == true)
    }

    @Test func aDefaultDoesNotHideAnotherRequiredReferenceToTheSameVariable() {
        let variable = "HERDWAY_OCTOBER_UNSET_" + UUID().uuidString.replacingOccurrences(of: "-", with: "_")
        let optional = "${\(variable):-public}"
        #expect(EnvRefs.unresolved(in: [optional]).isEmpty)
        for required in ["${\(variable)}", "$\(variable)", "${env:\(variable)}"] {
            let mixed = required + "/" + optional
            #expect(EnvRefs.unresolved(in: [mixed]) == [variable])
            #expect(EnvRefs.unresolved(in: [mixed], defined: [variable]).isEmpty)
        }
    }
}
