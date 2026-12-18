import Foundation

/// What a fix would do, computed without doing it.
///
/// The product's own loop is finding → evidence → chosen change → measured result → recovery, and until
/// round 7 the third step was a button whose confirmation said "Herdway writes a backup" and named neither
/// the file nor the line. A plan is the exact bytes each file would hold afterwards, from the same editor
/// functions the fix runs — split into *plan* and *commit* so the preview cannot drift from the write — plus
/// the SHA-256 of each file as it was read, so a file edited between preview and apply is refused rather than
/// overwritten. For a Trash move it is the paths and their sizes; for a process stop, the pids and commands.
struct FixPlan: Identifiable, Sendable, Hashable {
    struct SourceCheck: Sendable, Hashable {
        var path: String
        var shaBefore: String?
        var resolvedPath: String? = nil
    }
    struct FileChange: Identifiable, Sendable, Hashable {
        enum Validation: Sendable, Hashable { case json, toml, none }
        var path: String
        /// nil when the file does not exist yet.
        var before: String?
        var after: String
        var shaBefore: String?
        var validation: Validation
        /// The physical destination shown by this preview, including an absent file's resolved parent.
        var resolvedPath: String? = nil
        var id: String { path }
        var creates: Bool { before == nil }
        var changesBytes: Bool { before.map { !$0.utf8.elementsEqual(after.utf8) } ?? true }
        var diff: LineDiff { LineDiff.between(before ?? "", after) }
    }
    struct TrashItem: Identifiable, Sendable, Hashable {
        struct Stamp: Sendable, Hashable {
            var device: Int32
            var inode: UInt64
            var mode: UInt16
            var size: Int64
            var modifiedSeconds: Int
            var modifiedNanoseconds: Int

            init?(_ path: String) {
                var info = stat()
                // Identify the link itself, including a dangling link, rather than its target.
                guard lstat(path, &info) == 0 else { return nil }
                device = info.st_dev
                inode = info.st_ino
                mode = info.st_mode
                size = info.st_size
                modifiedSeconds = info.st_mtimespec.tv_sec
                modifiedNanoseconds = info.st_mtimespec.tv_nsec
            }
        }
        var path: String
        var bytes: Int64
        var isDirectory: Bool
        var exists: Bool
        var stamp: Stamp? = nil
        var location: CleanupLocation? = nil
        var id: String { path }

        func checkedEntry(afterMovingChild: Bool = false) throws -> URL? {
            guard exists, FixPlanner.isPresent(URL(fileURLWithPath: path)) else { return nil }
            guard let location, let stamp else { throw FixPlanner.Stale(path: path) }
            let entry = try location.entry(path)
            guard let current = Stamp(entry.path) else { throw FixPlanner.Stale(path: path) }
            // A child approved in this same batch may already have moved. The folder's
            // size and mtime can change in that case, but its identity must still match.
            let sameFolder = afterMovingChild && isDirectory && current.device == stamp.device
                && current.inode == stamp.inode && current.mode == stamp.mode
            guard current == stamp || sameFolder else { throw FixPlanner.Stale(path: path) }
            return entry
        }
    }
    struct ProcessItem: Identifiable, Sendable, Hashable {
        var pid: Int32
        var command: String
        var running: Bool
        var id: Int32 { pid }
    }
    /// A symbolic link the plan makes, at a path where nothing stands yet (`SkillLinks`).
    struct LinkItem: Identifiable, Sendable, Hashable {
        var path: String
        /// As written in the link: relative, so the link holds wherever the project is moved or cloned.
        var target: String
        var resolvedProject: String
        var id: String { path }
    }
    enum Recovery: Sendable, Hashable {
        /// A backup is written first and Undo restores it, through the same validation the fix used.
        case undo
        /// macOS owns the item from the Trash; Finder's Put Back restores it, Herdway does not.
        case finder
        case none(String)

        var text: String {
            switch self {
            case .undo: "Herdway backs the file up first. Undo restores that backup — on the finding's card, with ⌘Z, or in Settings ▸ Backups."
            case .finder: "Moved to the Trash, not deleted. Put it back from Finder; Herdway does not move it back for you."
            case .none(let why): why
            }
        }
        var symbol: String {
            switch self {
            case .undo: "arrow.uturn.backward.circle"
            case .finder: "trash.circle"
            case .none: "exclamationmark.circle"
            }
        }
    }

    var fix: FixAction
    var finding: DoctorFinding?
    var files: [FileChange] = []
    var trash: [TrashItem] = []
    var processes: [ProcessItem] = []
    var links: [LinkItem] = []
    /// Policy inputs can change the effective result without changing the file the preview writes.
    var sourceChecks: [SourceCheck] = []
    var projectBoundary: ProjectBoundary? = nil
    var capabilityChange: CapabilityChange? = nil
    /// One sentence on what the switch does — and does not — do.
    var effect: String
    var recovery: Recovery
    var id: String { fix.id }

    /// The way back in the sheet's words. A plan that only creates files has nothing to back up, and the sheet said
    /// "Herdway backs the file up first. Undo restores that backup" over a file that did not exist; Undo moves such a file
    /// to the Trash (`UndoExecutor`), so that is what it says.
    var recoveryText: String {
        if !links.isEmpty {
            return "Undo removes these links, each only while it still points at its skill, and restores any file shown above from its backup — on the finding's card, with ⌘Z, or in Settings ▸ Backups. The skill folders themselves are never changed."
        }
        if case .undo = recovery, !files.isEmpty, files.allSatisfy(\.creates) {
            return "The file is new, so there is nothing to back up. Undo moves it to the Trash — on the finding's card, with ⌘Z, or in Settings ▸ Backups."
        }
        return recovery.text
    }

    /// A plan that would write, move or signal nothing: the state is already what the fix asks for.
    var changesNothing: Bool {
        files.allSatisfy { !$0.changesBytes } && trash.allSatisfy { !$0.exists } && processes.allSatisfy { !$0.running } && links.isEmpty
    }
    var trashBytes: Int64 { trash.reduce(0) { $0 + $1.bytes } }
}

enum FixPlanner {
    struct Stale: Error, CustomStringConvertible, LocalizedError {
        let path: String
        var description: String { "\(FS.abbreviate(path)) changed after the preview was made; nothing was written. Review the new preview." }
        var errorDescription: String? { description }
    }

    /// Reads files and, for a process stop, the process table; call it off the main actor.
    static func plan(_ fix: FixAction, finding: DoctorFinding?) throws -> FixPlan {
        let boundary = try fix.writeProjectPath.map(ProjectBoundary.init)
        let settingsFile: String?
        switch fix.kind {
        case .claudeSkillOverride, .claudePluginEnabled: settingsFile = ClaudeSettingsEditor.userSettingsPath
        case .claudeSetting(let file, _, _), .claudeMCPDisabled(let file, _, _, _), .claudePermissionAllow(let file, _): settingsFile = file
        default: settingsFile = nil
        }
        let dependencies: [FixPlan.SourceCheck] = try settingsFile.map { file in
            let url = URL(fileURLWithPath: file)
            guard ["settings.json", "settings.local.json"].contains(url.lastPathComponent) else { return [] }
            return try ["settings.json", "settings.local.json"].map { try sourceCheck(url.deletingLastPathComponent().appendingPathComponent($0).path) }
        } ?? []
        var plan = FixPlan(fix: fix, finding: finding, effect: fix.effect ?? effect(for: fix.kind), recovery: recovery(for: fix.kind))
        plan.projectBoundary = boundary
        switch fix.kind {
        case .reveal, .openInEditor, .openURL, .copyCommand, .openSessions, .copyHandoffNote:
            break
        case .trash(let path):
            plan.trash = [try trashItem(path, location: fix.cleanupLocation)]
        case .trashMany(let paths):
            plan.trash = try paths.map { try trashItem($0) }
        case .claudeSetting(let file, let key, let json):
            plan.files = try ClaudeSettingsEditor.planSet(file: file, key: key, jsonValue: json).map(jsonChange)
        case .claudeSkillOverride(let name, let mode):
            plan.files = try ClaudeSettingsEditor.planSkillOverride(file: ClaudeSettingsEditor.userSettingsPath, name: name, mode: mode).map(jsonChange)
        case .antigravitySwitch(let file, let component, let name, let enabled):
            plan.files = [jsonChange(try ClaudeSettingsEditor.planAntigravity(file: file, component: component, name: name, enabled: enabled))]
        case .claudePluginEnabled(let id, let enabled):
            plan.files = try ClaudeSettingsEditor.planPluginEnabled(file: ClaudeSettingsEditor.userSettingsPath, id: id, enabled: enabled).map(jsonChange)
        case .claudeMCPDisabled(let file, let key, let name, let disabled):
            plan.files = try ClaudeSettingsEditor.planListMembership(file: file, key: key, value: name, present: disabled).map(jsonChange)
        case .claudePermissionAllow(let file, let rule):
            plan.files = try ClaudeSettingsEditor.planPermissionAllow(file: file, rule: rule).map(jsonChange)
            // Said from what the plan found: a new file says it is new, what Claude Code does about git when it writes this
            // file itself, and the line to add; a rule already there says which one.
            if fix.effect == nil {
                if plan.changesNothing {
                    plan.effect = PromptRuleCopy.alreadyAllowed(rule: rule, existing: plan.files.first.flatMap { PromptRule.equivalentRule(to: rule, inSettingsText: $0.after) }, file: file)
                } else {
                    plan.effect = PromptRuleCopy.effect(rule: rule, file: file, creates: plan.files.contains { $0.creates },
                                                        inGit: PromptRule.gitRoot(from: PromptRule.root(ofSettingsFile: file)) != nil)
                }
            }
        case .codexMCPEnabled(let name, let enabled):
            plan.files = [tomlChange(try CodexConfigEditor.planMCPEnabled(name: name, enabled: enabled))]
        case .codexSkillEnabled(let path, let enabled):
            plan.files = [tomlChange(try CodexConfigEditor.planSkillEnabled(path: path, enabled: enabled))]
        case .codexSetKey(let table, let key, let literal):
            plan.files = [tomlChange(try CodexConfigEditor.planSet(table: table, key: key, literal: literal))]
        case .terminateProcess(let pid, let command):
            plan.processes = processItems([(pid, command)])
        case .terminateProcesses(let pids, let commands):
            plan.processes = processItems(Array(zip(pids, commands)))
        case .writeFile(let path, let contents):
            let url = URL(fileURLWithPath: path)
            var before: String?
            var shaBefore: String?
            if FS.exists(url) {
                // The preview and its fingerprint must describe the same complete read. `readString` caps
                // at 8 MB and replaces invalid UTF-8; neither is an exact preview of what will be replaced.
                guard let data = FS.readData(url, budgeted: false), String(data: data, encoding: .utf8) != nil else {
                    throw FixExecutor.FixError(description: "cannot read all of \(FS.abbreviate(path)) as UTF-8; refusing to replace it")
                }
                before = String(decoding: data, as: UTF8.self)
                shaBefore = FS.sha256(data)
            }
            plan.files = [FixPlan.FileChange(path: path, before: before, after: contents,
                                             shaBefore: shaBefore, validation: .none)]
        case .linkSkills(let project, let names):
            let planned = try SkillLinks.plan(project: project, names: names)
            plan.links = planned.links
            plan.sourceChecks = planned.sources
            plan.files = planned.exclude.map { [$0] } ?? []
            if let gitCommonDir = planned.gitCommonDir {
                plan.projectBoundary = try ProjectBoundary(gitCommonDir)
            }
            if fix.effect == nil, !planned.links.isEmpty {
                plan.effect = "Claude Code lists \(planned.links.count == 1 ? "this skill" : "these skills") from its next session in this project. \(planned.links.count == 1 ? "It stays" : "They stay") in .agents/skills, where the other agents read \(planned.links.count == 1 ? "it" : "them"); nothing is copied or moved."
                    + (planned.gitCommonDir != nil ? " Each link is listed in this repository's .git/info/exclude, which stays on this Mac, so Git shows none of them." : "")
            }
        }
        let activeBoundary = plan.projectBoundary ?? boundary
        for index in plan.files.indices {
            let file = plan.files[index]
            let resolved = try AtomicWriter.checkedDestination(URL(fileURLWithPath: file.path))
            try activeBoundary?.check(destination: resolved)
            // A long chain can exceed the OS's link-following limit even when our bounded resolver
            // reaches its target. The failed logical read is not evidence that the target is new.
            if file.shaBefore == nil, FS.exists(resolved) {
                throw FixExecutor.FixError(description: "cannot read \(FS.abbreviate(file.path)) to preview its existing target; nothing was changed")
            }
            plan.files[index].resolvedPath = resolved.path
        }
        // A sibling settings file can acquire a higher-priority override after a preview. Its absence
        // matters too, even though that file is not part of the diff or the write journal.
        for before in dependencies {
            guard try sourceCheck(before.path) == before else { throw Stale(path: before.path) }
            if let file = plan.files.first(where: { $0.path == before.path }) {
                guard file.shaBefore == before.shaBefore, file.resolvedPath == before.resolvedPath else { throw Stale(path: before.path) }
            } else { plan.sourceChecks.append(before) }
        }
        return plan
    }

    static func sourceCheck(_ path: String) throws -> FixPlan.SourceCheck {
        let url = URL(fileURLWithPath: path)
        let resolved = try AtomicWriter.checkedDestination(url).path
        let read = GuardedIO.readData(url, budgeted: false)
        guard try AtomicWriter.checkedDestination(url).path == resolved else { throw Stale(path: path) }
        if let data = read.data { return .init(path: path, shaBefore: FS.sha256(data), resolvedPath: resolved) }
        if case .absent = read.attempt.outcome, !FS.isSymlink(URL(fileURLWithPath: resolved)) {
            return .init(path: path, shaBefore: nil, resolvedPath: resolved)
        }
        throw FixExecutor.FixError(description: "cannot read \(FS.abbreviate(path)) to validate configuration precedence; nothing was written")
    }

    static func withCapability(_ original: FixPlan, inventory: Inventory, context: CapabilityContext) throws -> FixPlan {
        var plan = original
        guard let change = CapabilityChange.describe(plan.fix, inventory: inventory, context: context) else { return plan }
        plan.capabilityChange = change
        if change.scope == .project, plan.projectBoundary?.root != change.project {
            throw Stale(path: change.project ?? plan.fix.label)
        }
        var paths = Set(plan.files.map(\.path) + plan.sourceChecks.map(\.path))
        for layer in inventory.capabilityPolicies ?? [] where layer.agent == change.agent && layer.issue == nil
            && CapabilityResolver.policyApplies(layer, to: change.project)
            && CapabilityResolver.applies(layer.projectPath, to: change.project, in: inventory) {
            // Files already in the diff or sibling checks must agree with the scan too. Their hashes
            // otherwise protect only preview-to-apply, while the capability description uses older policy.
            let check: FixPlan.SourceCheck
            if let file = plan.files.first(where: { $0.path == layer.sourceFile }) {
                check = .init(path: file.path, shaBefore: file.shaBefore, resolvedPath: file.resolvedPath)
            } else if let existing = plan.sourceChecks.first(where: { $0.path == layer.sourceFile }) {
                check = existing
            } else {
                check = try sourceCheck(layer.sourceFile)
            }
            // A successful scan with no hash captured absence. A newly created policy is a change too.
            if check.shaBefore != layer.contentHash {
                throw FixExecutor.FixError(description: "\(FS.abbreviate(layer.sourceFile)) changed since the inventory was read. Rescan before previewing this change.")
            }
            if paths.insert(layer.sourceFile).inserted { plan.sourceChecks.append(check) }
        }
        return plan
    }

    /// Does what the plan says, and nothing the plan does not say.
    ///
    /// Every file is re-hashed first: a plan whose file has moved on is refused whole, before any write, so a
    /// preview that showed one thing never applies another. Writes go through `AtomicWriter` and are recorded
    /// by the journal the caller bound, exactly as the un-previewed path records them.
    static func commit(_ plan: FixPlan) async throws {
        if let reason = plan.capabilityChange?.blockedReason { throw FixExecutor.FixError(description: reason) }
        // Check the whole cleanup before moving its first item. A pathname may now hold a different
        // file, or go through a retargeted parent link, despite still appearing in the approved preview.
        for item in plan.trash { _ = try item.checkedEntry() }
        for check in plan.sourceChecks {
            let current = try sourceCheck(check.path)
            guard current.shaBefore == check.shaBefore,
                  check.resolvedPath == nil || current.resolvedPath == check.resolvedPath else { throw Stale(path: check.path) }
        }
        for change in plan.files {
            let logical = URL(fileURLWithPath: change.path)
            if let resolved = change.resolvedPath,
               try AtomicWriter.checkedDestination(logical).path != resolved { throw Stale(path: change.path) }
            let url = change.resolvedPath.map { URL(fileURLWithPath: $0) } ?? logical
            try plan.projectBoundary?.check(destination: url)
            // Check the captured destination. An unchanged dangling link may intentionally create its
            // target; a newly introduced or retargeted link was refused by the identity check above.
            if isPresent(url) {
                // A failed read and an absent file both used to hash to nil, so an unreadable replacement
                // could pass a preview that had promised to create a new file.
                // Something now stands where the preview found nothing: that is a change, read or not.
                guard change.shaBefore != nil else { throw Stale(path: change.path) }
                // A file that cannot be read is not one that changed, and a fresh preview would not read it either.
                guard let current = FS.sha256(of: url, budgeted: false) else {
                    throw FixExecutor.FixError(description: "cannot read \(FS.abbreviate(change.path)) to check it is unchanged since the preview; nothing was written")
                }
                guard current == change.shaBefore else { throw Stale(path: change.path) }
            } else if change.shaBefore != nil {
                throw Stale(path: change.path)
            }
        }
        try SkillLinks.verify(plan.links)
        for change in plan.files where change.changesBytes {
            let destination = change.resolvedPath ?? change.path
            let verify: (URL) throws -> Void = { target in
                guard target.path == destination,
                      try AtomicWriter.checkedDestination(URL(fileURLWithPath: change.path)).path == destination else {
                    throw Stale(path: change.path)
                }
                try plan.projectBoundary?.check(destination: target)
            }
            switch change.validation {
            case .toml:
                try CodexConfigEditor.write(change.after, to: destination, verifyDestination: verify)
            case .json, .none:
                let data = Data(change.after.utf8)
                if change.validation == .json { try ClaudeSettingsEditor.validateObject(data, file: change.path) }
                try AtomicWriter.write(data, to: URL(fileURLWithPath: destination), verifyDestination: verify)
            }
        }
        try SkillLinks.make(plan.links)
        var movedParents = Set<String>()
        for item in plan.trash {
            guard let entry = try item.checkedEntry(afterMovingChild: movedParents.contains(item.path)) else { continue }
            try FixExecutor.trash(item, at: entry)
            movedParents.insert((item.path as NSString).deletingLastPathComponent)
        }
        // The ones the preview showed running, as the Trash takes only what the preview showed present: a pid listed as
        // already gone was signalled anyway, and its "process has already exited" failed the whole Quit — the others
        // stopped, nothing was recorded, and the before→after line never appeared.
        let running = plan.processes.filter(\.running)
        if !running.isEmpty {
            try await ProcessTerminator.terminate(running.map { ($0.pid, $0.command) })
        }
    }

    // MARK: - Pieces

    private static func jsonChange(_ planned: ClaudeSettingsEditor.PlannedFile) -> FixPlan.FileChange {
        FixPlan.FileChange(path: planned.file, before: planned.originalText, after: planned.renderedText,
                           shaBefore: planned.originalText.map { FS.sha256(Data($0.utf8)) }, validation: .json)
    }

    private static func tomlChange(_ planned: CodexConfigEditor.PlannedFile) -> FixPlan.FileChange {
        FixPlan.FileChange(path: planned.path, before: planned.exists ? planned.before : nil, after: planned.after,
                           shaBefore: planned.exists ? FS.sha256(Data(planned.before.utf8)) : nil, validation: .toml)
    }

    /// Whether there is anything at `url` to move. A symbolic link is there whether or not what it points at is:
    /// `FS.exists` follows it, and a dangling link — exactly what the Doctor's "Broken symlink" finding, and a
    /// dead link in a skills folder reported as a loose file, offer to trash — read as already gone. The sheet
    /// said nothing would change, Apply stayed greyed out, and the finding came back on every scan.
    static func isPresent(_ url: URL) -> Bool { FS.isSymlink(url) || FS.exists(url) }

    private static func trashItem(_ path: String, location: CleanupLocation? = nil) throws -> FixPlan.TrashItem {
        let logical = URL(fileURLWithPath: path)
        guard isPresent(logical) else { return .init(path: path, bytes: 0, isDirectory: false, exists: false) }
        let location = try location ?? CleanupLocation(directory: logical.deletingLastPathComponent(), projectPath: nil)
        let url = try location.entry(path)
        guard let stamp = FixPlan.TrashItem.Stamp(url.path) else { throw Stale(path: path) }
        // Only the link moves, so neither the folder it points at nor that folder's size is what is trashed.
        let link = FS.isSymlink(url)
        let isDir = !link && FS.isDirectory(url)
        let bytes: Int64 = link ? 0 : FS.bytesOnDisk(url)
        guard try FixPlan.TrashItem.Stamp(location.entry(path).path) == stamp else { throw Stale(path: path) }
        return FixPlan.TrashItem(path: path, bytes: bytes, isDirectory: isDir, exists: true, stamp: stamp, location: location)
    }

    private static func processItems(_ targets: [(Int32, String)]) -> [FixPlan.ProcessItem] {
        let states = ProcessIdentity.states(targets.map { (pid: $0.0, command: $0.1) })
        return targets.map { pid, command in
            FixPlan.ProcessItem(pid: pid, command: command, running: states[pid] == .same)
        }
    }

    /// What the switch does, in the agent's own terms, and what it leaves alone. Never "fixes".
    static func effect(for kind: FixKind) -> String {
        switch kind {
        case .reveal, .openInEditor, .openURL, .copyCommand:
            return "Opens something for you to look at. Nothing on disk changes."
        case .openSessions:
            return "Opens Sessions on these sessions. Nothing on disk changes."
        case .copyHandoffNote:
            return "Copies a note made of the session's own words and records. Nothing on disk changes."
        case .trash, .trashMany:
            return "Moves the items to the Trash. An agent that still has one open keeps using it until it quits, and the space is released when it does."
        case .claudeSetting(_, let key, let value):
            return "Sets \(key) to \(value) in the settings file Claude Code reads first. It applies to the next session; sessions already running keep their value."
        case .claudeSkillOverride(_, let mode):
            return mode == "on" ? "Removes the override, so Claude Code lists the skill again on its next start. The skill's files were never touched."
                                : "Claude Code stops listing this skill on its next start, so the model can no longer choose it. The skill's folder stays where it is, unchanged."
        case .antigravitySwitch(_, let component, let name, let enabled):
            return "Sets the \(component.rawValue) \(name) to \(enabled ? "enabled" : "disabled") for new Antigravity sessions."
        case .claudePluginEnabled(_, let enabled):
            return enabled ? "Claude Code loads the plugin's skills, servers and commands again on its next start."
                           : "Claude Code stops loading this plugin's skills, servers and commands on its next start. Its files stay in the cache."
        case .claudeMCPDisabled(_, let key, _, let disabled):
            return disabled ? "Claude Code stops starting this server in the scope \(key) covers, from its next start. The server's own entry stays in its config file, unchanged."
                            : "Claude Code starts this server again from its next start."
        case .claudePermissionAllow(let file, let rule):
            // `plan` replaces this with what it found on disk: a file created, or a rule already there.
            return PromptRuleCopy.effect(rule: rule, file: file, creates: false, inGit: false)
        case .codexMCPEnabled(_, let enabled):
            return enabled ? "Codex starts this server again on its next session."
                           : "Codex stops starting this server on its next session; its [mcp_servers] table stays in config.toml with enabled = false. This removes the server's tools; it does not repair a server that fails."
        case .codexSkillEnabled(_, let enabled):
            return enabled ? "Codex lists this skill again on its next session."
                           : "Codex stops listing this skill on its next session. The skill's folder stays where it is."
        case .codexSetKey(let table, let key, let literal):
            return "Sets \(key) = \(literal) under [\(table)] in config.toml. It applies to the next Codex session."
        case .terminateProcess, .terminateProcesses:
            return "Sends each process a quit signal (SIGTERM). Work it was doing stops. The agent that needs a server starts a fresh one."
        case .writeFile(let path, _):
            return "Replaces the contents of \(FS.abbreviate(path)) with what is shown. The previous contents are in the backup."
        case .linkSkills:
            return "Links each skill into .claude/skills, where Claude Code reads skills. Nothing is copied or moved."
        }
    }

    static func recovery(for kind: FixKind) -> FixPlan.Recovery {
        switch kind {
        case .reveal, .openInEditor, .openURL, .copyCommand, .openSessions, .copyHandoffNote: .none("Nothing to recover: nothing changes.")
        case .trash, .trashMany: .finder
        case .terminateProcess, .terminateProcesses: .none("Cannot be undone. A stopped process does not come back; the agent that needs it starts its own.")
        default: .undo
        }
    }
}
