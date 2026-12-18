import Foundation

/// A project's own skills, where every agent used in the project can find them.
///
/// Codex and Antigravity read a project's `.agents/skills`; Claude Code reads its `.claude/skills` and never `.agents`
/// (its skills docs: the user's folder, the project's from the working directory up to the repository root, nested folders
/// on first touch, plugins). On this Mac, 19 Claude Code sessions in 30 days ran in projects whose skills were in
/// `.agents/skills` alone, so Claude Code worked there without the skills Codex had. The remedy is the convention the
/// skills installer already follows in the user's own folders: one relative link per skill, `.claude/skills/<name>` →
/// `../../.agents/skills/<name>`, so one folder serves every agent and an edit reaches all of them. Nothing is copied.
///
/// The links are new entries in the project, and some of these repositories are pushed to a shared host, so each one is
/// listed in the repository's own `.git/info/exclude`: Git shows none of them and they cannot be committed by accident.
/// That file belongs to this clone and is never pushed.
enum SkillLinks {
    static let claudeFolder = ".claude/skills"
    static let sharedFolder = ".agents/skills"
    static let excludeHeader = "# Claude Code links to .agents/skills, made by Herdway"
    /// How recent a Claude Code session must be for a project to be offered the links.
    static let recentDays = 30

    /// A project whose `.agents/skills` holds skills Claude Code cannot see, where Claude Code was used recently.
    struct Gap {
        var project: String
        /// One per folder name, sorted by it.
        var skills: [SkillRecord]
        var sessions: Int
        var lastSession: Date?
    }

    /// Projects with Claude Code sessions in the last `recentDays` whose `.agents/skills` holds skills Claude Code cannot
    /// see. A skill counts as seen when Claude Code already has its name from any folder it reads in that project — the
    /// user's, a plugin's or the project's own — or when something already stands at its `.claude/skills` path.
    static func gaps(inventory inv: Inventory, sessions: [SessionRecord], now: Date = Date()) -> [Gap] {
        guard inv.installedAgents.contains(.claude) else { return [] }
        let since = now.addingTimeInterval(-Double(recentDays) * 86_400)
        let recent = sessions.filter { $0.agent == .claude && !$0.isSubagent && ($0.startedAt ?? .distantPast) >= since }
        guard !recent.isEmpty else { return [] }
        let shared = Dictionary(grouping: inv.skills.filter { s in
            guard let project = s.projectPath, s.scope != .plugin, !s.visibleTo.contains(.claude) else { return false }
            return URL(fileURLWithPath: s.path).deletingLastPathComponent().standardizedFileURL.path
                == URL(fileURLWithPath: project).appending(path: sharedFolder).standardizedFileURL.path
        }, by: { $0.projectPath ?? "" })
        guard !shared.isEmpty else { return [] }
        var repositories: [String: String] = [:]
        func repository(_ path: String) -> String? {
            if let known = repositories[path] { return known.isEmpty ? nil : known }
            let found = GitRoots.of(path).map { ProjectAssembler.normalize($0.repository) }
            repositories[path] = found ?? ""
            return found
        }
        var out: [Gap] = []
        for (project, skills) in shared {
            let seen = Set(inv.skills.filter { $0.visibleTo.contains(.claude) && ($0.projectPath == nil || $0.projectPath == project) }
                .flatMap { [$0.name, $0.directoryName] })
            let folder = URL(fileURLWithPath: project).appending(path: claudeFolder)
            var names = Set<String>()
            let unseen = skills.sorted { $0.directoryName < $1.directoryName }.filter { s in
                !seen.contains(s.name) && !seen.contains(s.directoryName) && isValidName(s.directoryName)
                    && !isOccupied(folder.appending(path: s.directoryName).path) && names.insert(s.directoryName).inserted
            }
            guard !unseen.isEmpty else { continue }
            // Claude Code looks for skills from the folder it starts in up to the repository's root, so a session in a
            // subfolder counts when no repository of its own lies between that folder and the project.
            let root = ProjectAssembler.normalize(project)
            let here = recent.filter { s in
                let cwd = ProjectAssembler.normalize(s.projectPath)
                if cwd == root { return true }
                guard cwd.hasPrefix(root + "/"), let repo = repository(cwd) else { return false }
                return repo == root || root.hasPrefix(repo + "/")
            }
            guard !here.isEmpty else { continue }
            out.append(Gap(project: project, skills: unseen, sessions: here.count, lastSession: here.compactMap(\.startedAt).max()))
        }
        return out.sorted { $0.project < $1.project }
    }

    /// What linking `names` in `project` would do: the links still to make, and the lines `.git/info/exclude` still lacks.
    /// Throws, changing nothing, when a link could not be made where the plan says.
    static func plan(project: String, names: [String]) throws -> (links: [FixPlan.LinkItem], exclude: FixPlan.FileChange?, sources: [FixPlan.SourceCheck], gitCommonDir: String?) {
        let root = URL(fileURLWithPath: project)
        try checkFolders(of: root)
        let resolvedProject = root.resolvingSymlinksInPath().path
        var links: [FixPlan.LinkItem] = []
        var sources: [FixPlan.SourceCheck] = []
        for name in Set(names).sorted() {
            guard isValidName(name) else {
                throw FixExecutor.FixError(description: "“\(name)” is not a skill folder name; nothing was changed")
            }
            let skill = root.appending(path: sharedFolder).appending(path: name)
            let manifest = skill.appending(path: "SKILL.md")
            guard FS.exists(manifest), !FS.isDirectory(manifest) else {
                throw FixExecutor.FixError(description: "\(FS.abbreviate(skill.path)) no longer holds a SKILL.md; rescan before linking. Nothing was changed.")
            }
            // Anything already there — this link, a copy, a folder of that name — stays as it is.
            let link = root.appending(path: claudeFolder).appending(path: name)
            if isOccupied(link.path) { continue }
            // A relative link follows both the project path and the shared skill. Refuse a
            // stale preview before editing Git's exclude file or making any of the links.
            let source = try FixPlanner.sourceCheck(manifest.path)
            guard source.shaBefore != nil else { throw FixPlanner.Stale(path: manifest.path) }
            sources.append(source)
            links.append(FixPlan.LinkItem(path: link.path, target: "../../" + sharedFolder + "/" + name, resolvedProject: resolvedProject))
        }
        guard !links.isEmpty, let git = gitExcludeLocation(for: project) else { return (links, nil, sources, nil) }
        let excludeURL = URL(fileURLWithPath: git.file)
        let infoDir = excludeURL.deletingLastPathComponent()
        if target(of: infoDir.path) != nil {
            throw FixExecutor.FixError(description: "\(FS.abbreviate(infoDir.path)) is a symbolic link; refusing to write outside the repository.")
        }
        if target(of: excludeURL.path) != nil || AtomicWriter.isHardLinked(excludeURL) {
            throw FixExecutor.FixError(description: "\(FS.abbreviate(git.file)) is a link; refusing to write outside the repository.")
        }
        var before: String?, shaBefore: String?
        if isOccupied(excludeURL.path) {
            guard let data = FS.readData(excludeURL, budgeted: false), let text = String(data: data, encoding: .utf8) else {
                throw FixExecutor.FixError(description: "cannot read \(FS.abbreviate(git.file)) as text; nothing was changed")
            }
            before = text
            shaBefore = FS.sha256(data)
        }
        let present = Set((before ?? "").split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        let top = URL(fileURLWithPath: git.topLevel)
        // `relativePath` answers with the bare name for a path not below the folder; such a pattern would match anywhere.
        let patterns = links.map { FS.relativePath(of: URL(fileURLWithPath: $0.path), from: top) }
            .filter { $0.contains("/") }
            .map { "/" + escaped($0) }
            .filter { !present.contains($0) }
        guard !patterns.isEmpty else {
            // Even when all patterns already exist, the preview relies on them remaining in place.
            sources.append(.init(path: git.file, shaBefore: shaBefore, resolvedPath: try AtomicWriter.checkedDestination(excludeURL).path))
            return (links, nil, sources, git.gitCommonDir)
        }
        var after = before ?? ""
        if !after.isEmpty && !after.hasSuffix("\n") { after += "\n" }
        if !present.contains(excludeHeader) { after += excludeHeader + "\n" }
        after += patterns.joined(separator: "\n") + "\n"
        return (links, FixPlan.FileChange(path: git.file, before: before, after: after, shaBefore: shaBefore, validation: .none), sources, git.gitCommonDir)
    }

    /// The commit's check, before anything is written: every link is still to make, in a folder that is still a folder.
    static func verify(_ links: [FixPlan.LinkItem]) throws {
        for link in links {
            let root = URL(fileURLWithPath: link.path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard root.resolvingSymlinksInPath().path == link.resolvedProject else { throw FixPlanner.Stale(path: root.path) }
            try checkFolders(of: root)
            if isOccupied(link.path) { throw FixPlanner.Stale(path: link.path) }
        }
    }

    /// Makes the links, recording each one for Undo under the folder's physical path, which is where Undo looks.
    static func make(_ links: [FixPlan.LinkItem]) throws {
        for link in links {
            let url = URL(fileURLWithPath: link.path)
            let root = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard root.resolvingSymlinksInPath().path == link.resolvedProject else { throw FixPlanner.Stale(path: root.path) }
            try checkFolders(of: root)
            if isOccupied(link.path) { throw FixPlanner.Stale(path: link.path) }
            let folder = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = folder.resolvingSymlinksInPath().appending(path: url.lastPathComponent).path
            try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: link.target)
            WriteJournal.record(FileWrite(path: path, change: .linked, backupPath: nil, trashPath: nil,
                                          shaBefore: nil, shaAfter: nil, bytesAfter: nil, linkTarget: link.target))
        }
    }

    /// Undo of one link: `unlink` removes the link alone and never what it points at — a Trash move of a path that
    /// resolves to a folder can take the folder — and only while the link still points where the fix pointed it.
    /// Anything else at that path, or nothing, is left as it is. A `.claude/skills` and `.claude` left empty go too.
    static func remove(_ write: FileWrite) throws {
        guard let expected = write.linkTarget, target(of: write.path) == expected else { return }
        guard unlink(write.path) == 0 else {
            throw FixExecutor.FixError(description: "could not remove the link \(FS.abbreviate(write.path)): \(String(cString: strerror(errno)))")
        }
        WriteJournal.record(FileWrite(path: write.path, change: .unlinked, backupPath: nil, trashPath: nil,
                                      shaBefore: nil, shaAfter: nil, bytesAfter: nil, linkTarget: expected))
        let skills = URL(fileURLWithPath: write.path).deletingLastPathComponent()
        let claude = skills.deletingLastPathComponent()
        if skills.lastPathComponent == "skills", claude.lastPathComponent == ".claude", rmdir(skills.path) == 0 { _ = rmdir(claude.path) }
    }

    /// Whether the link at `path` is still the one a write made, or gone; anything else there is a later change.
    static func isUnchanged(_ write: FileWrite) -> Bool {
        !isOccupied(write.path) || (write.linkTarget != nil && target(of: write.path) == write.linkTarget)
    }

    /// The repository's `info/exclude` and the folder its patterns are relative to, found from the nearest `.git` at or
    /// above `project` without running Git: a folder, or the file a linked worktree or submodule has, whose `gitdir` —
    /// and for a worktree its `commondir` — names the folder holding `info/exclude`. Nil outside a repository, or for a
    /// `.git` Herdway cannot read, where Git is left alone.
    static func gitExclude(for project: String) -> (file: String, topLevel: String)? {
        gitExcludeLocation(for: project).map { ($0.file, $0.topLevel) }
    }

    private static func looksLikeGitDirectory(_ dir: URL) -> Bool {
        guard target(of: dir.path) == nil, FS.isDirectory(dir) else { return false }
        if dir.lastPathComponent == ".git" || dir.pathExtension == "git" { return true }
        return FS.exists(dir.appending(path: "HEAD")) && FS.isDirectory(dir.appending(path: "objects"))
    }

    private static func ownedByCurrentUser(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && st.st_uid == geteuid()
    }

    private static func verifyWorktreeBackPointer(gitDir: URL, common: URL, dotGit: URL) -> Bool {
        guard gitDir.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
                == common.resolvingSymlinksInPath().appending(path: "worktrees").standardizedFileURL.path else { return false }
        let backFile = gitDir.appending(path: "gitdir")
        guard target(of: backFile.path) == nil, !AtomicWriter.isHardLinked(backFile),
              let back = FS.readString(backFile, maxBytes: 4_096)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !back.isEmpty else { return false }
        let backURL = back.hasPrefix("/") ? URL(fileURLWithPath: back) : gitDir.appending(path: back)
        return backURL.resolvingSymlinksInPath().standardizedFileURL.path
            == dotGit.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func verifySubmoduleBackPointer(gitDir: URL, projectDir: URL) -> Bool {
        let resolvedGit = gitDir.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedGit.contains("/.git/modules/") else { return false }
        let configFile = gitDir.appending(path: "config")
        guard target(of: configFile.path) == nil, !AtomicWriter.isHardLinked(configFile),
              let text = FS.readString(configFile, maxBytes: 65_536) else { return false }
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("worktree") else { continue }
            let rest = trimmed.dropFirst("worktree".count).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("=") else { continue }
            let val = rest.dropFirst().trimmingCharacters(in: .whitespaces)
            guard !val.isEmpty else { continue }
            let resolved = (val.hasPrefix("/") ? URL(fileURLWithPath: val) : gitDir.appending(path: val))
                .resolvingSymlinksInPath().standardizedFileURL.path
            if resolved == projectDir.resolvingSymlinksInPath().standardizedFileURL.path { return true }
        }
        return false
    }

    static func gitExcludeLocation(for project: String) -> (file: String, topLevel: String, gitCommonDir: String)? {
        var dir = URL(fileURLWithPath: project).standardizedFileURL
        for _ in 0..<64 {
            let dotGit = dir.appending(path: ".git")
            if target(of: dotGit.path) != nil { return nil }
            if FS.isDirectory(dotGit) {
                return (dotGit.appending(path: "info/exclude").path, dir.path, dotGit.path)
            }
            if isOccupied(dotGit.path) {
                guard !AtomicWriter.isHardLinked(dotGit),
                      let text = FS.readString(dotGit, maxBytes: 4_096),
                      let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return nil }
                let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !raw.isEmpty else { return nil }
                let gitDir = raw.hasPrefix("/") ? URL(fileURLWithPath: raw).standardizedFileURL : dir.appending(path: raw).standardizedFileURL
                guard target(of: gitDir.path) == nil, FS.isDirectory(gitDir), ownedByCurrentUser(gitDir) else { return nil }
                var common = gitDir
                let commondirFile = gitDir.appending(path: "commondir")
                if target(of: commondirFile.path) != nil { return nil }
                let hasCommonDir: Bool
                if let c = FS.readString(commondirFile, maxBytes: 4_096)?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                    common = c.hasPrefix("/") ? URL(fileURLWithPath: c).standardizedFileURL : gitDir.appending(path: c).standardizedFileURL
                    hasCommonDir = true
                } else {
                    hasCommonDir = false
                }
                guard looksLikeGitDirectory(common), ownedByCurrentUser(common) else { return nil }
                if hasCommonDir {
                    guard verifyWorktreeBackPointer(gitDir: gitDir, common: common, dotGit: dotGit) else { return nil }
                } else {
                    guard verifySubmoduleBackPointer(gitDir: gitDir, projectDir: dir) else { return nil }
                }
                return (common.appending(path: "info/exclude").path, dir.path, common.path)
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
        return nil
    }

    // MARK: - Pieces

    /// `.claude` and `.claude/skills` as folders, or absent. A link there would put these links in another folder, where
    /// `../../.agents/skills` points nowhere.
    private static func checkFolders(of root: URL) throws {
        for rel in [".claude", claudeFolder] {
            let path = root.appending(path: rel).path
            if target(of: path) != nil {
                throw FixExecutor.FixError(description: "\(FS.abbreviate(path)) is a symbolic link, so these links would land in another folder; nothing was changed")
            }
            if isOccupied(path) && !FS.isDirectory(URL(fileURLWithPath: path)) {
                throw FixExecutor.FixError(description: "\(FS.abbreviate(path)) is not a folder; nothing was changed")
            }
        }
    }

    static func isValidName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.unicodeScalars.contains("\0") && !name.unicodeScalars.contains("/") && !name.contains(where: \.isNewline)
    }

    /// Anything at `path`, a dangling link included: `lstat` does not follow the last component.
    static func isOccupied(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// What the link at `path` points at, as written in it; nil when `path` is not a link.
    static func target(of path: String) -> String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: path)
    }

    /// A path as a gitignore pattern matches it literally.
    static func escaped(_ path: String) -> String {
        var out = ""
        for c in path {
            if "\\*?[".contains(c) { out.append("\\") }
            out.append(c)
        }
        if out.hasSuffix(" ") { out = String(out.dropLast()) + "\\ " }
        return out
    }
}
