import Testing
import Foundation
@testable import Herdway

/// Regressions for the file-system layer: symlinked configuration, symlinked skill folders, and the path
/// arithmetic that used to assume a directory enumerator keeps the caller's spelling of a path.
@Suite(.sandboxedWrites)
struct FilesystemTests {
    private func temp(_ name: String) -> URL { TestSandbox.tempDirectory(name) }

    // MARK: Enumeration

    @Test func childrenKeepTheSpellingOfThePathTheyWereAskedFor() throws {
        // `contentsOfDirectory(at:)` answers a /var/… question with /private/var/… paths, which is what broke
        // `child.path.dropFirst(parent.path.count)` in every scanner.
        let dir = temp("children-spelling")
        try Data("x".utf8).write(to: dir.appending(path: "a.md"))
        let child = try #require(FS.children(of: dir).first)
        #expect(child.path.hasPrefix(dir.path + "/"))
        #expect(FS.relativePath(of: child, from: dir) == "a.md")
    }

    @Test func childrenFollowADirectorySymlink() throws {
        let dir = temp("children-symlink")
        let real = dir.appending(path: "real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("body".utf8).write(to: real.appending(path: "SKILL.md"))
        let link = dir.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(FS.children(of: link).map(\.lastPathComponent) == ["SKILL.md"])
        #expect(FS.directoryStats(link).files == 1)
    }

    @Test func relativePathSurvivesASymlinkedBase() throws {
        let dir = temp("relative")
        let real = dir.appending(path: "real/sub")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: real.appending(path: "f.txt"))
        let link = dir.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir.appending(path: "real"))
        // The child comes back under the resolved directory while the base is spelled through the link.
        #expect(FS.relativePath(of: real.appending(path: "f.txt"), from: link) == "sub/f.txt")
    }

    @Test func nestedCommandNamesAreNotCorruptedByTheEnumeratorsPath() throws {
        // Under a /var temp root this produced names like "1E2E0D3F:group:cmd".
        let dir = temp("commands")
        let sub = dir.appending(path: "group")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("---\ndescription: d\n---\nbody".utf8).write(to: sub.appending(path: "cmd.md"))
        let cmds = CommandScanner.scanMarkdown(dir, agent: .claude, kind: .claudeCommand, scope: .user, projectPath: nil, pluginId: nil)
        #expect(cmds.map(\.name) == ["group:cmd"])
    }

    // MARK: Skill folders

    @Test func aSymlinkedSkillIsMeasured() throws {
        let dir = temp("symlinked-skill")
        let store = dir.appending(path: "store/mine")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try Data("---\nname: mine\ndescription: d\n---\nbody".utf8).write(to: store.appending(path: "SKILL.md"))
        try Data("print(1)".utf8).write(to: store.appending(path: "run.py"))
        let skills = dir.appending(path: "skills")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: skills.appending(path: "mine"), withDestinationURL: store)

        let loc = SkillLocation(url: skills, scope: .user, owner: .claude, visibleTo: [.claude], projectPath: nil, pluginId: nil, disabledReason: nil)
        let r = SkillScanner.scan(location: loc, claude: ClaudeConfig(), codex: CodexConfig(), lock: [:])
        let s = try #require(r.skills.first)
        #expect(s.name == "mine")
        #expect(s.isSymlink)
        #expect(s.fileCount == 2)          // reported 0 while the enumerator refused to descend the link
        #expect(s.directoryBytes > 0)
        #expect(s.scriptFiles == ["run.py"])
    }

    @Test func aSymlinkBackToAnAncestorTerminatesAndIsNotAStray() throws {
        let dir = temp("skill-cycle")
        let skills = dir.appending(path: "skills")
        let group = dir.appending(path: "group/inner")
        try FileManager.default.createDirectory(at: skills, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        try Data("---\nname: inner\ndescription: d\n---\n".utf8).write(to: group.appending(path: "SKILL.md"))
        // skills/grouplink -> group, and group/loop -> skills: walking it naively never ends.
        try FileManager.default.createSymbolicLink(at: skills.appending(path: "grouplink"), withDestinationURL: dir.appending(path: "group"))
        try FileManager.default.createSymbolicLink(at: dir.appending(path: "group/loop"), withDestinationURL: skills)

        let loc = SkillLocation(url: skills, scope: .user, owner: .claude, visibleTo: [.claude], projectPath: nil, pluginId: nil, disabledReason: nil)
        let r = SkillScanner.scan(location: loc, claude: ClaudeConfig(), codex: CodexConfig(), lock: [:])
        #expect(r.skills.map(\.name) == ["inner"])
        // A legitimate symlink must never be offered up for the Trash as "a folder without SKILL.md".
        #expect(r.strays.isEmpty)
    }

    // MARK: Writing configuration

    @Test func writingThroughASymlinkKeepsTheLinkAndUpdatesTheRealFile() throws {
        let dir = temp("write-symlink")
        let real = dir.appending(path: "dotfiles/settings.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"a":1}"#.utf8).write(to: real)
        let link = dir.appending(path: "settings.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        // This used to throw "the file doesn't exist" and apply nothing.
        try ClaudeSettingsEditor.set(file: link.path, key: "b", jsonValue: "2")
        #expect(FS.isSymlink(link))
        let written = try #require(JSONC.object(at: real))
        #expect(written.int("a") == 1 && written.int("b") == 2)
    }

    @Test func writingThroughADanglingSymlinkCreatesWhatItPointsAt() throws {
        let dir = temp("write-dangling")
        let link = dir.appending(path: "settings.json")
        let target = dir.appending(path: "target.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try ClaudeSettingsEditor.set(file: link.path, key: "c", jsonValue: "3")
        #expect(FS.isSymlink(link))
        #expect(JSONC.object(at: target)?.int("c") == 3)
    }

    @Test func undoRestoresTheOriginalFileAfterItsParentSymlinkMoves() throws {
        let dir = temp("undo-linked-parent")
        let first = dir.appending(path: "first/settings.json")
        let second = dir.appending(path: "second/settings.json")
        let original = Data("{\"value\":0}\n".utf8)
        let edited = Data("{\"value\":1}\n".utf8)
        for file in [first, second] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try original.write(to: first)
        try edited.write(to: second)
        let link = dir.appending(path: ".claude")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first.deletingLastPathComponent())
        let recorder = WriteRecorder()
        try WriteJournal.$recorder.withValue(recorder) {
            try AtomicWriter.write(edited, to: link.appending(path: "settings.json"))
        }
        let record = FixRecord(id: UUID().uuidString, appliedAt: Date(), fixID: "linked-parent",
                               fixLabel: "Change setting", findingID: nil, findingTitle: nil, agent: .claude,
                               writes: recorder.recorded, metrics: [], before: [], after: [])
        #expect(record.writes.first?.path == first.resolvingSymlinksInPath().path)

        // A different dotfiles checkout can contain the same bytes. The hash check then passes even if
        // Undo follows the old folder alias into that new checkout instead of the file the fix changed.
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: second.deletingLastPathComponent())
        _ = try UndoExecutor.undo(record)
        #expect(try Data(contentsOf: first) == original)
        #expect(try Data(contentsOf: second) == edited)
        #expect(FS.isSymlink(link))
    }

    @Test func aBackupHoldsContentNotTheSymlink() throws {
        let dir = temp("backup-symlink")
        let real = dir.appending(path: "real.json")
        try Data(#"{"a":1}"#.utf8).write(to: real)
        let link = dir.appending(path: "link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let b = try #require(try Backups.backup(link))
        #expect(!FS.isSymlink(b))
        #expect(FS.readString(b) == #"{"a":1}"#)
    }

    @Test func aBackupOfADeeplyNestedFileFitsTheFileNameLimit() throws {
        let dir = temp("backup-long")
        var deep = dir
        for _ in 0..<4 { deep = deep.appending(path: String(repeating: "a", count: 60)) }
        try FileManager.default.createDirectory(at: deep, withIntermediateDirectories: true)
        let file = deep.appending(path: "settings.json")
        try Data("{}".utf8).write(to: file)
        // Flattened, this path is well over 255 bytes; `copyItem` used to fail with ENAMETOOLONG and the fix
        // button reported "the file name is invalid" having changed nothing.
        let first = try #require(try Backups.backup(file))
        let second = try #require(try Backups.backup(file))
        #expect(first.lastPathComponent.utf8.count <= 255)
        #expect(first.lastPathComponent != second.lastPathComponent)
        #expect(FS.readString(first) == "{}")
    }

    @Test func fitNameKeepsShortNamesUntouched() {
        #expect(Backups.fitName("2026-01-01__settings.json") == "2026-01-01__settings.json")
        let long = String(repeating: "z", count: 400)
        #expect(Backups.fitName(long).utf8.count <= 255)
        #expect(Backups.fitName(long) != Backups.fitName(String(repeating: "y", count: 400)))
    }

    @Test func targetFileSizeFollowsSymlinksForBudgetsAndEmptyConfigs() throws {
        let dir = temp("symlink-filesize")
        let target = dir.appending(path: "CLAUDE.md")
        let body = String(repeating: "a", count: 40_000)
        try Data(body.utf8).write(to: target)
        let link = dir.appending(path: "AGENTS.md")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(FS.targetFileSize(link) == 40_000)
        #expect(FS.fileSize(link) < 40_000)

        let emptyTarget = dir.appending(path: "empty.json")
        try Data().write(to: emptyTarget)
        let emptyLink = dir.appending(path: "mcp_config.json")
        try FileManager.default.createSymbolicLink(at: emptyLink, withDestinationURL: emptyTarget)
        #expect(FS.targetFileSize(emptyLink) == 0)

        // Codex forecast must truncate symlinked AGENTS.md at project_doc_max_bytes (32 KiB) using target size.
        let codex = CodexConfig(home: dir.appending(path: ".codex"), configPath: dir.appending(path: ".codex/config.toml").path, text: "")
        var cache = ContextForecaster.FileTokenCache()
        let items = ContextForecaster.projectItems(agent: .codex, project: dir.path, inv: Inventory(), bench: [:],
                                                   claude: ClaudeConfig(), codex: codex, claudeWindow: 200_000, cache: &cache).items
        let agentsItem = try #require(items.first { $0.path == link.path })
        #expect(agentsItem.bytes == 40_000)
        #expect(agentsItem.note?.contains("Truncated by project_doc_max_bytes") == true)
    }

    @Test func scanSyncedDoesNotFlagManagedFilesOrFoldersAsTopLevelStrays() throws {
        let dir = temp("synced-depth")
        let claudeHome = dir.appending(path: ".claude")
        let skills = claudeHome.appending(path: "skills")
        let bucket = skills.appending(path: "synced/org_acct")
        let skillDir = bucket.appending(path: "docs")
        let helperDir = bucket.appending(path: "cache")
        try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helperDir, withIntermediateDirectories: true)
        try Data("---\nname: docs\ndescription: Docs skill\n---\nbody".utf8).write(to: skillDir.appending(path: "SKILL.md"))
        try Data("temp".utf8).write(to: bucket.appending(path: "manifest.json.tmp.123"))
        try Data("cached".utf8).write(to: helperDir.appending(path: "state.bin"))

        let claude = ClaudeConfig(home: claudeHome, userSettingsPath: claudeHome.appending(path: "settings.json").path,
                                  userSettings: [:], state: ["oauthAccount": ["organizationUuid": "org", "accountUuid": "acct"]])
        let loc = SkillLocation(url: skills, scope: .user, owner: .claude, visibleTo: [.claude], projectPath: nil, pluginId: nil, disabledReason: nil)
        let scanned = SkillScanner.scan(location: loc, claude: claude, codex: CodexConfig(), lock: [:])
        #expect(scanned.skills.map(\.name) == ["anthropic-skills:docs"])
        #expect(scanned.strays.isEmpty, "managed synced/ contents must not become top-level strays: \(scanned.strays)")
    }
}
