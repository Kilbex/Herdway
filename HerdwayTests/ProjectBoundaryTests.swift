import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct ProjectBoundaryTests {
    private let original = #"{"group":{"enabled":true}}"#
    private let key = "disabledMcpjsonServers"

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func link(_ url: URL, to target: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    private func action(_ file: URL) -> FixAction {
        let kind: FixKind = file.lastPathComponent == "hooks.json"
            ? .antigravitySwitch(file: file.path, component: .hook, name: "group", enabled: false)
            : .claudeMCPDisabled(settingsFile: file.path, key: key, name: "test", disabled: true)
        return FixAction(label: "Disable", kind: kind)
    }

    @Test(arguments: [".claude"] + AntigravityLayout.workspaceRoots, [false, true])
    func anExternalSettingsFileOrParentIsRefused(folder: String, parent: Bool) throws {
        let dir = TestSandbox.tempDirectory("external-settings")
        let name = folder == ".claude" ? "settings.local.json" : "hooks.json"
        let file = dir.appending(path: "project/\(folder)/\(name)")
        let target = dir.appending(path: "project-other/\(name)")
        try write(original, to: target)
        try link(parent ? file.deletingLastPathComponent() : file,
                 to: parent ? target.deletingLastPathComponent() : target)
        #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(action(file), finding: nil) }
        #expect(FS.readString(target) == original)
    }

    @Test(arguments: [".claude", ".agents"], [false, true])
    func internalLinksAreApprovedOnlyForThePreviewedTarget(folder: String, retarget: Bool) async throws {
        let dir = TestSandbox.tempDirectory("internal-settings")
        let project = dir.appending(path: "project")
        let name = folder == ".claude" ? "settings.local.json" : "hooks.json"
        let file = project.appending(path: "\(folder)/\(name)")
        let target = project.appending(path: "configs/\(name)")
        let other = dir.appending(path: "other/\(name)")
        try write(original, to: target)
        try write(original, to: other)
        try link(file, to: target)
        let plan = try FixPlanner.plan(action(file), finding: nil)
        #expect(plan.files.first?.resolvedPath == AtomicWriter.resolvingSymlinks(target).path)
        #expect(plan.projectBoundary?.resolvedRoot == GitLocator.real(project.path))
        #expect(CapabilityChange.describe(plan.fix, inventory: Inventory(), context: .user)?.scope == .project)
        if retarget {
            try FileManager.default.removeItem(at: file)
            try link(file, to: other)
            await #expect(throws: FixPlanner.Stale.self) { try await FixPlanner.commit(plan) }
            #expect(FS.readString(target) == original)
        } else {
            try await FixPlanner.commit(plan)
            #expect(FS.readString(target) == plan.files.first?.after)
            #expect(FS.readString(target) != original)
        }
        #expect(FS.isSymlink(file))
        #expect(FS.readString(other) == original)
    }

    @Test func changingTheProjectLinkInvalidatesEvenAnUnchangedFileTarget() async throws {
        let dir = TestSandbox.tempDirectory("project-root-retarget")
        let project = dir.appending(path: "project")
        let first = dir.appending(path: "first")
        let second = dir.appending(path: "second")
        let file = first.appending(path: ".agents/hooks.json")
        try write(original, to: file)
        try link(second.appending(path: ".agents/hooks.json"), to: file)
        try link(project, to: first)
        let logical = project.appending(path: ".agents/hooks.json")
        let plan = try FixPlanner.plan(action(logical), finding: nil)
        try FileManager.default.removeItem(at: project)
        try link(project, to: second)
        #expect(try AtomicWriter.checkedDestination(logical).path == plan.files.first?.resolvedPath)
        await #expect(throws: FixPlanner.Stale.self) { try await FixPlanner.commit(plan) }
        #expect(FS.readString(file) == original)
    }

    @Test func userDotfilesKeepTheirScopeWhenHomeIsAlsoAProject() async throws {
        let dir = TestSandbox.tempDirectory("user-dotfiles")
        let home = dir.appending(path: "home")
        let file = home.appending(path: ".claude/settings.json")
        let target = dir.appending(path: "dotfiles/claude.json")
        try write(original, to: target)
        try link(file, to: target)
        var inventory = Inventory()
        inventory.capabilityPolicies = [.init(agent: .codex, projectPath: home.path, sourceFile: home.appending(path: ".codex/config.toml").path)]
        let fix = FixAction(label: "Set preference", kind: .claudeSetting(file: file.path, key: "fastMode", jsonValue: "true"))
        try await ClaudeSettingsEditor.$scopedUserSettingsPath.withValue(file.path) {
            let plan = try FixPlanner.withCapability(FixPlanner.plan(fix, finding: nil), inventory: inventory, context: .project(home.path))
            #expect(plan.projectBoundary == nil)
            #expect(plan.capabilityChange?.scope == .user)
            #expect(plan.files.first?.resolvedPath == AtomicWriter.resolvingSymlinks(target).path)
            try await FixPlanner.commit(plan)
            #expect(FS.readString(target) == plan.files.first?.after)
            #expect(FS.isSymlink(file))
        }
    }

    @Test func aSecondClaudeCarrierCannotRedirectPartOfAnEdit() throws {
        let dir = TestSandbox.tempDirectory("second-settings")
        let local = dir.appending(path: "project/.claude/settings.local.json")
        let other = dir.appending(path: "other/settings.json")
        let data = #"{"disabledMcpjsonServers":["test"]}"#
        try write(data, to: local)
        try write(data, to: other)
        try link(local.deletingLastPathComponent().appending(path: "settings.json"), to: other)
        let fix = FixAction(label: "Enable", kind: .claudeMCPDisabled(settingsFile: local.path, key: key, name: "test", disabled: false))
        #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(fix, finding: nil) }
        #expect(throws: FixExecutor.FixError.self) {
            try ClaudeSettingsEditor.setListMembership(file: local.path, key: key, value: "test", present: false)
        }
        #expect(FS.readString(local) == data)
        #expect(FS.readString(other) == data)
    }

    @Test func permissionEditsCannotCreateFilesOutsideTheProject() throws {
        let dir = TestSandbox.tempDirectory("absent-settings")
        let project = dir.appending(path: "project")
        let local = project.appending(path: ".claude/settings.local.json")
        let other = dir.appending(path: "elsewhere/new/settings.json")
        try link(local, to: other)
        let fix = FixAction(label: "Allow", kind: .claudePermissionAllow(settingsFile: local.path, rule: "Bash(git status)"),
                            projectPath: project.path)
        #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(fix, finding: nil) }
        #expect(!FS.exists(other))
    }

    @Test func aHardLinkAddedAfterPreviewDoesNotChangeAnotherName() async throws {
        let dir = TestSandbox.tempDirectory("project-hard-link")
        let local = dir.appending(path: "project/.claude/settings.local.json")
        let other = dir.appending(path: "other.json")
        try write(original, to: local)
        let plan = try FixPlanner.plan(action(local), finding: nil)
        try FileManager.default.linkItem(at: local, to: other)
        await #expect(throws: FixExecutor.FixError.self) { try await FixPlanner.commit(plan) }
        #expect(throws: FixExecutor.FixError.self) { try FixPlanner.plan(action(local), finding: nil) }
        #expect(FS.readString(other) == original)
    }

    private func scan(_ project: URL) -> (skills: [SkillRecord], strays: [StrayItem]) {
        let dir = project.appending(path: ".agents/skills")
        let location = SkillLocation(url: dir, scope: .shared, owner: nil, visibleTo: [.codex], projectPath: project.path, pluginId: nil)
        let claude = ClaudeConfig(home: project, userSettingsPath: project.appending(path: "settings.json").path, userSettings: [:])
        let codex = CodexConfig(home: project, configPath: project.appending(path: "config.toml").path, text: "")
        return SkillScanner.scan(location: location, claude: claude, codex: codex, lock: [:])
    }

    private func cleanup(_ project: URL) async throws -> FixAction {
        var inventory = Inventory()
        inventory.strays = scan(project).strays
        let findings = await DoctorEngine().diagnose(inventory: inventory, sessions: SessionIndex(), forecasts: [:],
                                                    bench: [:], disk: DiskReport(), offerPromptRules: false)
        return try #require(findings.flatMap(\.fixes).first { if case .trash = $0.kind { true } else { false } })
    }

    @Test func externalSharedSkillsAreDiscoverableButNeverOfferedForCleanup() throws {
        let dir = TestSandbox.tempDirectory("outside-skills")
        let project = dir.appending(path: "project")
        let outside = dir.appending(path: "project-copy")
        try write("keep", to: outside.appending(path: "notes.txt"))
        try write("keep", to: outside.appending(path: "ordinary/document"))
        try write("---\nname: review\ndescription: Review\n---\n", to: outside.appending(path: "review/SKILL.md"))
        try link(outside.appending(path: "gone"), to: dir.appending(path: "missing"))
        try link(project.appending(path: ".agents/skills"), to: outside)
        let result = scan(project)
        #expect(result.skills.contains { $0.name == "review" })
        #expect(result.strays.isEmpty)
    }

    @Test func cleanupKeepsTheScannedParentEvenWhenTheEntryHasTheSameInode() async throws {
        let dir = TestSandbox.tempDirectory("skills-retarget")
        let project = dir.appending(path: "project")
        let inside = project.appending(path: "library")
        let outside = dir.appending(path: "elsewhere")
        let skills = project.appending(path: ".agents/skills")
        let file = inside.appending(path: "notes.txt")
        let other = outside.appending(path: "notes.txt")
        try write("keep", to: file)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.linkItem(at: file, to: other)
        try link(skills, to: inside)
        let fix = try await cleanup(project)
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(fix.cleanupLocation?.project?.resolvedRoot == GitLocator.real(project.path))
        try FileManager.default.removeItem(at: skills)
        try link(skills, to: outside)
        #expect(throws: FixPlanner.Stale.self) { try FixPlanner.plan(fix, finding: nil) }
        await #expect(throws: FixPlanner.Stale.self) { try await FixPlanner.commit(plan) }
        #expect(FS.readString(file) == "keep")
        #expect(FS.readString(other) == "keep")
    }

    @Test(arguments: [false, true])
    func cleanupMovesOnlyTheBrokenLinkAtTheApprovedLocation(targetAppears: Bool) async throws {
        let project = TestSandbox.tempDirectory("skills-dangling")
        let library = project.appending(path: "library")
        let entry = library.appending(path: "gone")
        let other = project.appending(path: "missing")
        try link(entry, to: other)
        try link(project.appending(path: ".agents/skills"), to: library)
        let fix = try await cleanup(project)
        let plan = try FixPlanner.plan(fix, finding: nil)
        #expect(plan.trash.first?.bytes == 0)
        if targetAppears { try write("keep", to: other) }
        let recorder = WriteRecorder()
        defer {
            for write in recorder.recorded {
                if let path = write.trashPath { try? FileManager.default.removeItem(atPath: path) }
            }
        }
        try await WriteJournal.$recorder.withValue(recorder) { try await FixPlanner.commit(plan) }
        #expect(recorder.recorded.count == 1)
        #expect(!FS.isSymlink(entry))
        #expect(FS.readString(other) == (targetAppears ? "keep" : nil))
    }
}
