import Foundation
import AppKit

/// Applies fixes. Every file write goes through AtomicWriter (backup + atomic replace) and uses the agent's own
/// configuration mechanism rather than moving the agent's files around.
enum FixExecutor {
    struct FixError: Error, CustomStringConvertible, LocalizedError {
        let description: String
        /// Without this, `localizedDescription` reports "the operation couldn't be completed" and the reason
        /// the writer refused — which is the whole point of refusing — never reaches the user.
        var errorDescription: String? { description }
    }

    /// Applies a fix and returns every file it changed.
    ///
    /// The whole switch runs inside a bound `WriteRecorder`, so `AtomicWriter` records what it wrote without
    /// any of the editor functions changing shape. Trash moves are recorded here instead, because they do not
    /// go through the writer.
    /// A fix that failed part-way, carrying what it had already written.
    ///
    /// `trashMany` writes file by file; if the fortieth throws, thirty-nine are already in the Trash. Losing
    /// the record of those would leave changes on disk that nothing in the app could name or undo, which is
    /// worse than the failure itself.
    struct PartialFailure: Error, CustomStringConvertible, LocalizedError {
        let underlying: any Error
        let writes: [FileWrite]
        var description: String { underlying.localizedDescription }
        var errorDescription: String? { description }
    }

    /// `plan` is the preview the user approved, when there was one: what it shows is what is written, and a
    /// file that moved on since is refused (`FixPlanner.commit`). Without one — a test, or an action that
    /// changes nothing — the plan is made and committed in one go, through the same functions.
    @discardableResult
    @MainActor
    static func apply(_ fix: FixAction, model: AppModel, plan: FixPlan? = nil) async throws -> [FileWrite] {
        let recorder = WriteRecorder()
        do {
            try await WriteJournal.$recorder.withValue(recorder) {
                try await run(fix, model: model, plan: plan)
            }
        } catch {
            throw PartialFailure(underlying: error, writes: recorder.recorded)
        }
        return recorder.recorded
    }

    @MainActor
    private static func run(_ fix: FixAction, model: AppModel, plan: FixPlan?) async throws {
        switch fix.kind {
        case .reveal(let p): model.reveal(p)
        case .openInEditor(let p): model.openInEditor(p)
        case .openURL(let u): if let url = URL(string: u) { NSWorkspace.shared.open(url) }
        case .copyCommand(let c):
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(c, forType: .string)
        case .openSessions(let ids, let label):
            model.openSessions(chip: nil, sessionIDs: ids, label: label, source: "Doctor")
        case .copyHandoffNote(let id):
            if let session = model.sessions.record(id: id) { await model.copyHandoffNote(for: session) }
        default:
            // Every kind that changes local state, previewed or not, takes one path: what a preview would
            // have shown is what gets written, because the same plan is what writes it.
            let plan = try plan ?? FixPlanner.plan(fix, finding: nil)
            try await FixPlanner.commit(plan)
        }
    }

    /// Records where the item landed, so an undo can say "in the Trash, here" rather than offering a button
    /// that cannot work.
    static func trash(_ item: FixPlan.TrashItem, at url: URL) throws {
        // Use the preview's size. A second directory walk here would separate the final
        // identity check from the move and could follow a parent that has since changed.
        let landed = try Trash.move(url)
        WriteJournal.record(FileWrite(path: item.path, change: .trashed, backupPath: nil, trashPath: landed?.path,
                                      shaBefore: nil, shaAfter: nil, bytesAfter: item.bytes))
    }
}

/// Sends SIGTERM to a process after confirming the PID still runs the command Herdway saw, so a recycled PID is never hit.
enum ProcessTerminator {
    /// One process-table sample for the whole batch, taken off the caller's actor.
    ///
    /// `apply` is `@MainActor` and this used to run a `ps` — a spawned process with a five-second timeout and a
    /// polling sleep — on the main thread, once per pid. Quitting eight orphaned servers meant eight of them
    /// back to back with the window frozen throughout.
    static func terminate(_ targets: [(pid: Int32, command: String)]) async throws {
        guard !targets.isEmpty else { return }
        let states = await Task.detached(priority: .userInitiated) { ProcessIdentity.states(targets) }.value
        var failures: [String] = []
        for (pid, _) in targets {
            guard pid > 1 else { failures.append("refusing to signal pid \(pid)"); continue }
            switch states[pid] ?? .exited {
            case .exited: failures.append("\(pid): process has already exited")
            case .different: failures.append("\(pid): now runs a different command; not signalled")
            case .same: if kill(pid, SIGTERM) != 0 { failures.append("\(pid): kill failed: \(String(cString: strerror(errno)))") }
            }
        }
        if !failures.isEmpty { throw FixExecutor.FixError(description: failures.joined(separator: "; ")) }
    }
}

/// Whether a pid still runs the command Herdway saw it running, read the way that command was read.
///
/// The monitor reads a command line from the kernel (`NativeProcessSampler`) and through `ps` only for a process it
/// may not read, and the two spell some bytes differently: `ps` writes a newline in an argument as `\012` and a tab
/// as `\011`, the kernel hands back the byte. The check before a signal — and the preview's "still running" — asked
/// `ps` alone, so an orphaned server started as `bash -c "cd …⏎exec node …"` or `python3 -c "…⏎…"` never matched the
/// command it was listed under: Quit answered "now runs a different command" for a process that had not changed.
enum ProcessIdentity {
    enum State: Sendable, Equatable { case same, different, exited }

    static func states(_ targets: [(pid: Int32, command: String)]) -> [Int32: State] {
        func commands(_ rows: [ProcessMonitor.PSRow]) -> [Int32: String] {
            Dictionary(rows.map { ($0.pid, $0.args) }, uniquingKeysWith: { first, _ in first })
        }
        let native = commands(NativeProcessSampler().rows(query: .pids(targets.map(\.pid))))
        var out: [Int32: State] = [:]
        // Asked of `ps` only where the kernel's reading does not settle it: a command listed from a `ps` row.
        let unsettled = targets.filter { native[$0.pid] != $0.command }
        for target in targets where native[target.pid] == target.command { out[target.pid] = .same }
        guard !unsettled.isEmpty else { return out }
        let listed = commands(ProcessMonitor.psRows(query: .pids(unsettled.map(\.pid))))
        for target in unsettled {
            if listed[target.pid] == target.command { out[target.pid] = .same }
            else { out[target.pid] = native[target.pid] == nil && listed[target.pid] == nil ? .exited : .different }
        }
        return out
    }
}

enum ClaudeSettingsEditor {
    /// Overridable for tests; nil means the real ~/.claude/settings.json. Two fix kinds write the user's
    /// settings file without being told which one, and a test that exercised them would otherwise edit the
    /// developer's own Claude configuration. Locked, because suites run in parallel.
    private nonisolated(unsafe) static var _userSettingsPathOverride: String?
    private static let overrideLock = NSLock()
    static var userSettingsPathOverride: String? {
        get { overrideLock.lock(); defer { overrideLock.unlock() }; return _userSettingsPathOverride }
        set { overrideLock.lock(); defer { overrideLock.unlock() }; _userSettingsPathOverride = newValue }
    }
    /// A scoped destination for a fixture or an explicitly bound action, without changing another task's file.
    @TaskLocal static var scopedUserSettingsPath: String? = nil
    static var userSettingsPath: String { scopedUserSettingsPath ?? userSettingsPathOverride ?? ClaudeConfig.defaultUserSettingsPath }

    // MARK: - Which of the two settings files a switch actually lives in
    //
    // Claude Code merges `settings.local.json` over `settings.json` at every scope, and Herdway reads them that
    // way: `ClaudeConfig.userSetting(_:)` takes the nearer file, `skillOverrides` and `enabledPlugins` merge key
    // by key, and the server lists are a *union* of the two (`ClaudeProjectMCPSwitches`). Every fix below was
    // handed one of the pair by its call site and wrote
    // only that one — so whenever the entry holding a skill, a server or a plugin lived in the other file, the
    // fix rewrote a file that did not carry it, backed that file up, `AppModel.apply` reported "toggle
    // complete", and nothing changed.
    //
    // This is the same defect `MCPServerRecord.awaitsProjectApproval` and `SkillRecord.claudeSwitchAction` were
    // added to stop, one level down: those ask whether the *key* can reach the state at all, this asks which
    // *file* holds it.

    /// `settings.local.json` and `settings.json` beside `file`, nearest first — the pair Claude Code merges.
    /// Any other file stands alone.
    static func settingsPair(_ file: String) -> [String] {
        let name = (file as NSString).lastPathComponent
        guard name == "settings.json" || name == "settings.local.json" else { return [file] }
        let dir = (file as NSString).deletingLastPathComponent
        return [(dir as NSString).appendingPathComponent("settings.local.json"),
                (dir as NSString).appendingPathComponent("settings.json")]
    }

    /// The files an edit has to touch.
    ///
    /// Removing an entry has to reach *every* file that carries one: left in `settings.local.json`, Claude Code
    /// goes on merging it over the file the fix rewrote. Setting one only has to reach the nearest file that
    /// carries it — that is the one whose value is in force — or `file` when neither does, which is where a new
    /// entry belongs. A file that carries nothing is never written, and never created.
    ///
    /// Read tolerantly, and only here. This decides *which* files an edit touches, which is a question, not a
    /// rewrite: `load` refuses a settings file carrying comments, and that gate belongs on the write — a
    /// commented `settings.local.json` holding nothing relevant must not be able to refuse an edit to the file
    /// beside it. Every file this returns still goes through `load` before it is written.
    ///
    /// A file that is there and could not be read is not a file that carries nothing. Read through the scan's
    /// timeout budget, a spent budget answered "nothing" for `settings.local.json`: a plugin's `true` then went into
    /// `settings.json` under the local `false` that still won, and re-enabling a server was refused as "not
    /// something Herdway writes". This is a person's own action, so it keeps the deadline, not the budget
    /// (`GuardedIO.readData`), and an unreadable file stops the edit and says which file.
    static func targets(_ file: String, removing: Bool, relevantKey: String? = nil,
                        carries: ([String: Any]) -> Bool) throws -> [String] {
        var carriers: [String] = []
        for candidate in settingsPair(file) {
            let read = GuardedIO.readData(URL(fileURLWithPath: candidate), budgeted: false)
            guard let data = read.data else {
                if case .absent = read.attempt.outcome { continue }
                throw FixExecutor.FixError(description: "cannot read \(FS.abbreviate(candidate)), so Herdway cannot tell which settings file holds this entry; nothing was changed")
            }
            // Foundation keeps the first duplicate key; Claude Code keeps the last. A duplicate in
            // this setting can therefore hide a higher-priority entry from `carries`, even when this
            // sibling is not the file we would otherwise edit. Invalid JSON is ignored by Claude Code.
            if let relevantKey, JSONC.strictError(data) == nil,
               let duplicate = JSONC.duplicateKey(in: String(decoding: data, as: UTF8.self), withinRoot: relevantKey) {
                throw FixExecutor.FixError(description: "\(FS.abbreviate(candidate)) gives “\(duplicate)” twice, and Claude Code uses the last one; remove the other by hand before changing it here")
            }
            guard let object = JSONC.parse(data) as? [String: Any], carries(object) else { continue }
            carriers.append(candidate)
        }
        if removing { return carriers }
        return [carriers.first ?? file]
    }

    /// The object check, extracted so a restore refuses exactly what a write refuses, in the same words.
    static func validateObject(_ d: Data, file: String) throws {
        if d.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return }
        guard JSONC.parse(d) as? [String: Any] != nil else {
            throw FixExecutor.FixError(description: "\(file) is not a JSON object; refusing to overwrite it")
        }
    }

    static func load(_ file: String) throws -> [String: Any] {
        try loadSnapshot(file).object
    }

    /// The parsed settings and the preview must come from the same complete read. A second read can see
    /// an agent's newer settings, then fingerprint those bytes while rendering the older object over them.
    private static func loadSnapshot(_ file: String) throws -> (object: [String: Any], text: String?) {
        let url = URL(fileURLWithPath: file)
        guard FS.exists(url) else { return ([:], nil) }
        guard let d = FS.readData(url, budgeted: false) else { throw FixExecutor.FixError(description: "cannot read \(file)") }
        guard String(data: d, encoding: .utf8) != nil else {
            throw FixExecutor.FixError(description: "cannot read all of \(FS.abbreviate(file)) as UTF-8; refusing to replace it")
        }
        // Decoded, not built by `String(data:encoding:)`, which drops a leading byte-order mark: the plan fingerprints these
        // bytes and `commit` hashes the file's own, so a file that starts with one could never be applied ("changed after the preview").
        let text = String(decoding: d, as: UTF8.self)
        // An empty file is an empty object, not a refusal.
        if d.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return ([:], text) }
        try validateObject(d, file: file)
        guard let obj = JSONC.parse(d) as? [String: Any] else { throw FixExecutor.FixError(description: "\(file) is not a JSON object; refusing to overwrite it") }
        // Claude Code reads settings with `JSON.parse` and ignores a file that fails it (`JSONC.strictError`). A
        // comment would be dropped by the rewrite, and a trailing comma kept by a splice or dropped by a render —
        // one leaves the fix inert, the other switches on every setting in a file the agent was ignoring. Either
        // way the file is the user's to repair.
        if let reason = JSONC.strictError(d) {
            throw FixExecutor.FixError(description: "\(FS.abbreviate(file)) is not valid JSON (\(reason)), so Claude Code ignores every setting in it; fix it by hand before changing it here")
        }
        // Claude Code keeps a repeated key's last value and this object holds its first, so any edit — spliced into
        // the first copy, or rendered with the first value as the only one — would miss or change the setting.
        if let key = JSONC.duplicateKey(in: text) {
            throw FixExecutor.FixError(description: "\(FS.abbreviate(file)) gives “\(key)” twice, and Claude Code uses the last one; remove the other by hand before changing it here")
        }
        return (obj, text)
    }

    /// One file an edit would rewrite: the object after the change, rendered in the order the file already
    /// had, beside the text it was read from — the two sides of the preview's diff.
    struct PlannedFile: Sendable {
        var file: String
        var originalText: String?
        var renderedText: String
    }

    /// Reads a target, applies `mutate` and renders the result without writing it.
    ///
    /// `mutate` changes the object and returns the same change as text edits. The edits are spliced into the
    /// file's own text so only the member that changes moves (`JSONSplice`); the object is what proves the
    /// splice right — the spliced text must parse back to exactly the mutated object, or the whole object is
    /// rendered instead. Either way the bytes the preview shows are the bytes the commit writes.
    private static func planned(_ file: String, _ mutate: (inout [String: Any]) throws -> [JSONSplice.Edit]) throws -> PlannedFile {
        let snapshot = try loadSnapshot(file)
        var obj = snapshot.object
        let original = snapshot.text
        let edits = try mutate(&obj)
        // An equal value can have a different spelling (0.020 and 0.02, for example). Preserve the file's
        // own spelling when the requested state already holds, without creating a backup or ledger write.
        // Canonical rendering distinguishes true from 1, unlike NSDictionary's NSNumber equality.
        // Foundation reads an exponent such as -1e999 as infinity, then raises an Objective-C exception
        // if asked to serialize it. OrderedJSON already preserves those values without that unsafe call.
        let canonical = OrderedJSON.render(obj, like: nil)
        // JSON strings compare by code point. Swift's canonically equivalent String equality
        // otherwise turns a requested change from composed to decomposed Unicode into a no-op.
        if let original, canonical.utf8.elementsEqual(OrderedJSON.render(snapshot.object, like: nil).utf8) {
            return PlannedFile(file: file, originalText: original, renderedText: original)
        }
        var rendered = OrderedJSON.render(obj, like: original)
        if let original, !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           var spliced = JSONSplice.apply(edits, to: original),
           let back = JSONC.parse(Data(spliced.utf8)) as? [String: Any],
           OrderedJSON.render(back, like: nil).utf8.elementsEqual(canonical.utf8),
           // `JSONC.parse` forgives a trailing comma, and so does Foundation beneath it; Claude Code does not.
           // A splice that leaves one is not the object it parses back to, as far as the agent is concerned.
           !JSONC.hasTrailingCommas(spliced) {
            // By scalar: a CRLF file ends in the one `Character` "\r\n", which `hasSuffix("\n")` does not match,
            // and every edit to one added a stray line.
            // Only for a splice that changed something: a no-op on a file with no final newline otherwise
            // differed from it by that newline, and was offered — and backed up and recorded — as a change.
            if !spliced.utf8.elementsEqual(original.utf8), spliced.unicodeScalars.last != "\n" { spliced += spliced.contains("\r\n") ? "\r\n" : "\n" }
            rendered = spliced
        }
        return PlannedFile(file: file, originalText: original, renderedText: rendered)
    }

    /// Writes in the key order the file had, so a one-key change is a one-line diff (`OrderedJSON`).
    static func save(_ obj: [String: Any], to file: String) throws {
        let url = URL(fileURLWithPath: file)
        let original = FS.exists(url) ? FS.readString(url) : nil
        try AtomicWriter.write(OrderedJSON.render(obj, like: original), to: url)
    }

    private static func commit(_ files: [PlannedFile]) throws {
        let destinations = try files.map { file in
            let boundary = try ProjectBoundary.claudeRoot(for: file.file).map(ProjectBoundary.init)
            let target = try AtomicWriter.checkedDestination(URL(fileURLWithPath: file.file))
            try boundary?.check(destination: target)
            return (boundary, target)
        }
        for (f, (boundary, target)) in zip(files, destinations) where f.originalText.map({ !$0.utf8.elementsEqual(f.renderedText.utf8) }) ?? true {
            let data = Data(f.renderedText.utf8)
            try validateObject(data, file: f.file)
            try AtomicWriter.write(data, to: URL(fileURLWithPath: f.file)) { destination in
                guard destination.path == target.path else { throw FixPlanner.Stale(path: f.file) }
                try boundary?.check(destination: destination)
            }
        }
    }

    static func planSet(file: String, key: String, jsonValue: String) throws -> [PlannedFile] {
        // Into the file whose value is in force: `ClaudeConfig.userSetting(_:)` takes `settings.local.json`
        // over `settings.json`, so a value written to the shared file under an entry in the local one is a
        // number nothing reads. The Doctor's own "Raise budget to 2 %" is exactly that fix.
        let value = try JSONSerialization.jsonObject(with: Data(jsonValue.utf8), options: [.fragmentsAllowed])
        return try targets(file, removing: false, relevantKey: key, carries: { $0[key] != nil }).map { target in
            try planned(target) { obj in
                obj[key] = value
                return [.set(path: [key], value: value)]
            }
        }
    }

    static func set(file: String, key: String, jsonValue: String) throws {
        try commit(try planSet(file: file, key: key, jsonValue: jsonValue))
    }

    static func planSkillOverride(file: String, name: String, mode: String) throws -> [PlannedFile] {
        // "on" removes the override, which is the direction that used to fail: `skillOverrides` merges key by
        // key with the local file winning, so an entry left there survives a rewrite of `settings.json`.
        let removing = mode == "on"
        let files = try targets(file, removing: removing, relevantKey: "skillOverrides", carries: { ($0["skillOverrides"] as? [String: Any])?[name] != nil })
        if removing && files.isEmpty {
            throw FixExecutor.FixError(description: "no settings file beside \(FS.abbreviate(file)) has a skillOverrides entry for “\(name)”; whatever is holding it is not something Herdway writes")
        }
        return try files.map { target in
            try planned(target) { obj in
                if let existing = obj["skillOverrides"], !(existing is [String: Any]) {
                    throw FixExecutor.FixError(description: "skillOverrides in \(FS.abbreviate(target)) is not an object; refusing to rewrite it")
                }
                var overrides = (obj["skillOverrides"] as? [String: Any]) ?? [:]
                if removing { overrides.removeValue(forKey: name) } else { overrides[name] = mode }
                if overrides.isEmpty { obj.removeValue(forKey: "skillOverrides") } else { obj["skillOverrides"] = overrides }
                if overrides.isEmpty { return [.remove(path: ["skillOverrides"])] }
                return removing ? [.remove(path: ["skillOverrides", name])] : [.set(path: ["skillOverrides", name], value: mode)]
            }
        }
    }

    static func setSkillOverride(file: String, name: String, mode: String) throws {
        try commit(try planSkillOverride(file: file, name: name, mode: mode))
    }

    static func planAntigravity(file: String, component: AntigravitySwitch, name: String, enabled: Bool) throws -> PlannedFile {
        guard URL(fileURLWithPath: file).lastPathComponent == component.filename, !name.isEmpty else {
            throw FixExecutor.FixError(description: "The selected component has no matching configuration file.")
        }
        return try planned(file) { object in
            let collection = component.collection
            if let collection, let value = object[collection], !(value is [String: Any]) {
                throw FixExecutor.FixError(description: "The configured \(collection) value is not an object.")
            }
            var members = collection.flatMap { object[$0] as? [String: Any] } ?? (collection == nil ? object : [:])
            guard members[name] is [String: Any] || (component == .plugin && members[name] == nil) else {
                throw FixExecutor.FixError(description: "The selected \(component.rawValue) definition is missing or malformed.")
            }
            var definition = members[name] as? [String: Any] ?? [:]
            let field = component == .mcp ? "disabled" : "enabled"
            guard definition[field] == nil || (definition[field] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true else {
                throw FixExecutor.FixError(description: "The existing \(field) setting must be a boolean.")
            }
            let path = [collection, name, field].compactMap { $0 }
            let edit: JSONSplice.Edit
            if component == .mcp && enabled {
                definition.removeValue(forKey: field)
                edit = .remove(path: path)
            } else {
                let value = component == .mcp || enabled
                definition[field] = value
                edit = .set(path: path, value: value)
            }
            members[name] = definition
            if let collection { object[collection] = members } else { object = members }
            return [edit]
        }
    }

    static func planPluginEnabled(file: String, id: String, enabled: Bool) throws -> [PlannedFile] {
        // Never a removal: the value is set either way, so it goes in the file whose value is in force —
        // `enabledPlugins` merges with the local file winning, and `true` written to `settings.json` under a
        // `false` in `settings.local.json` left the plugin disabled.
        try targets(file, removing: false, relevantKey: "enabledPlugins", carries: { ($0["enabledPlugins"] as? [String: Any])?[id] != nil }).map { target in
            try planned(target) { obj in
                if let existing = obj["enabledPlugins"], !(existing is [String: Any]) {
                    throw FixExecutor.FixError(description: "enabledPlugins in \(FS.abbreviate(target)) is not an object; refusing to rewrite it")
                }
                var plugins = (obj["enabledPlugins"] as? [String: Any]) ?? [:]
                plugins[id] = enabled
                obj["enabledPlugins"] = plugins
                return [.set(path: ["enabledPlugins", id], value: enabled)]
            }
        }
    }

    static func setPluginEnabled(file: String, id: String, enabled: Bool) throws {
        try commit(try planPluginEnabled(file: file, id: id, enabled: enabled))
    }

    static func planListMembership(file: String, key: String, value: String, present: Bool) throws -> [PlannedFile] {
        // The disabled-server lists are read as a union of the two files, so removing a name from one of them
        // leaves the server disabled by the other. Adding one is safe in either — a name in either file
        // disables — so it goes where a new entry belongs.
        func matches(_ item: Any) -> Bool { (item as? String)?.utf8.elementsEqual(value.utf8) == true }
        let files = try targets(file, removing: !present, relevantKey: key, carries: { ($0[key] as? [Any])?.contains(where: matches) == true })
        if !present && files.isEmpty {
            throw FixExecutor.FixError(description: "no settings file beside \(FS.abbreviate(file)) lists “\(value)” under \(key); whatever is disabling it is not something Herdway writes")
        }
        return try files.map { target in
            try planned(target) { obj in
                // Kept as the file has it. Read as `[String]`, a list holding anything else — a `null`, a number —
                // was taken for an empty one, and adding a name replaced every entry already there.
                if let existing = obj[key], !(existing is [Any]) {
                    throw FixExecutor.FixError(description: "\(key) in \(FS.abbreviate(target)) is not a list; refusing to rewrite it")
                }
                var list = (obj[key] as? [Any]) ?? []
                let had = list.contains(where: matches)
                if present { if !had { list.append(value) } } else { list.removeAll(where: matches) }
                if list.isEmpty { obj.removeValue(forKey: key) } else { obj[key] = list }
                if present { return had ? [] : [.append(path: [key], value: value)] }
                return list.isEmpty ? [.remove(path: [key])] : [.removeElement(path: [key], value: value)]
            }
        }
    }

    static func setListMembership(file: String, key: String, value: String, present: Bool) throws {
        try commit(try planListMembership(file: file, key: key, value: value, present: present))
    }

    /// One allow rule appended to `permissions.allow` in exactly `file` — never the settings.json beside it: the local
    /// file is where Claude Code's own "don't ask again" writes (RECORD_PLAN T93), and a rule in the shared file would go
    /// into the repository with it.
    ///
    /// Spliced in place, so an existing list gains the rule's line (and the comma JSON needs on the line before it); an
    /// absent file is created whole, in the two-space shape Claude Code writes. A `permissions` that is not an object, or
    /// an `allow` that is not a list, is refused rather than replaced, and a rule Claude Code would read the same way
    /// already in the list (`PromptRule.isEquivalent`) plans no change at all, which the preview reports.
    static func planPermissionAllow(file: String, rule: String) throws -> [PlannedFile] {
        [try planned(file) { obj in
            if let existing = obj["permissions"], !(existing is [String: Any]) {
                throw FixExecutor.FixError(description: "permissions in \(FS.abbreviate(file)) is not an object; refusing to rewrite it")
            }
            var permissions = (obj["permissions"] as? [String: Any]) ?? [:]
            if let existing = permissions["allow"], !(existing is [Any]) {
                throw FixExecutor.FixError(description: "permissions.allow in \(FS.abbreviate(file)) is not a list; refusing to rewrite it")
            }
            var allow = (permissions["allow"] as? [Any]) ?? []
            if allow.contains(where: { ($0 as? String).map { PromptRule.isEquivalent($0, rule) } ?? false }) { return [] }
            allow.append(rule)
            permissions["allow"] = allow
            obj["permissions"] = permissions
            return [.append(path: ["permissions", "allow"], value: rule)]
        }]
    }
}

enum CodexConfigEditor {
    /// Overridable for tests; nil means the real ~/.codex/config.toml.
    nonisolated(unsafe) static var configPathOverride: String?
    /// Task-local injection keeps simultaneous fixtures from sharing a mutable process-wide override.
    @TaskLocal static var scopedConfigPath: String? = nil

    static func read() throws -> (String, String) {
        let snapshot = try readSnapshot()
        return (snapshot.path, snapshot.text)
    }

    private static func readSnapshot() throws -> (path: String, text: String, exists: Bool) {
        let path = scopedConfigPath ?? configPathOverride ?? CodexConfig().configPath
        let url = URL(fileURLWithPath: path)
        guard FS.exists(url) else { return (path, "", false) }
        // A write preview needs every byte, including keys past the scanner's 8 MB readString cap.
        guard let data = FS.readData(url, budgeted: false), String(data: data, encoding: .utf8) != nil else {
            throw FixExecutor.FixError(description: "cannot read all of \(FS.abbreviate(path)) as UTF-8; refusing to replace it")
        }
        // As in `ClaudeSettingsEditor.loadSnapshot`: the byte-order mark stays, so the fingerprint is of the bytes on disk.
        return (path, String(decoding: data, as: UTF8.self), true)
    }

    /// Refuse to write something the parser cannot read back, or that Codex's stricter parser would reject.
    /// Extracted so a restore is held to the same gate, and refused in the same sentence.
    static func validate(_ text: String) throws {
        let doc = TOMLParser.parse(text)
        // The two the parser also reports as its error, said in the editor's own words first.
        if !doc.redefinedTables.isEmpty {
            throw FixExecutor.FixError(description: "edit would define [\(doc.redefinedTables.joined(separator: "], ["))] twice, which Codex rejects; nothing written")
        }
        if let extended = doc.inlineExtendedTables.first {
            throw FixExecutor.FixError(description: "edit would add [\(extended)] to a table or array config.toml writes inline, which Codex rejects; nothing written")
        }
        if let e = doc.error { throw FixExecutor.FixError(description: "edit would produce invalid TOML (\(e)); nothing written") }
    }

    static func write(_ text: String, to path: String, verifyDestination: ((URL) throws -> Void)? = nil) throws {
        try validate(text)
        try AtomicWriter.write(text, to: URL(fileURLWithPath: path), verifyDestination: verifyDestination)
    }

    /// `TOMLEditor.set` only knows `[header]` lines. A table written inline (`foo = { command = "x" }` under
    /// `[mcp_servers]`, or `mcp_servers.foo.command = "x"`) has no header to find, and appending one would
    /// redefine the table. Such a server is left to the user to edit by hand.
    ///
    /// A table that exists only because headers below it name it — `[skills]` implied by `[[skills.config]]` —
    /// is not written anywhere, and a `[skills]` header added after them is valid TOML that Codex loads. Taking
    /// any existing table without a header of its own for an inline one refused the budget fix on every
    /// `config.toml` where Herdway had already switched a skill off.
    static func set(key: String, literal: String, inTable header: String, text: String) throws -> String {
        let path = TOMLParser.parse("[\(header)]").headers.first?.path ?? []
        let existing = TOMLParser.parse(text)
        if let value = TOMLParser.parse("value = \(literal)")["value"],
           existing.value(at: path + [key]) == value {
            return text
        }
        let hasHeader = existing.headers.contains { !$0.isArray && $0.path == path }
        if !hasHeader, !path.isEmpty, existing.value(at: path)?.table != nil, writtenByAssignment(path, in: existing) {
            throw FixExecutor.FixError(description: "[\(header)] is written inline in config.toml rather than as a [table] section, so Herdway cannot edit it safely; set \(key) = \(literal) by hand")
        }
        return TOMLEditor.set(key: key, valueLiteral: literal, inTable: header, text: text)
    }

    /// Whether an assignment reaches into the table at `path` from a section above it: `skills = { … }` or
    /// `skills.max_context_tokens = 1` at the top of the file, rather than a key under `[[skills.config]]`.
    static func writtenByAssignment(_ path: [String], in doc: TOMLDocument) -> Bool {
        doc.assignments.contains { a in
            guard a.path.count >= path.count, Array(a.path.prefix(path.count)) == path else { return false }
            let section = doc.headers.last(where: { $0.line < a.line })?.path ?? []
            return section.count < path.count
        }
    }

    static func tableName(forServer name: String) -> String {
        name.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil ? "mcp_servers.\(name)" : "mcp_servers.\(TOMLEditor.quote(name))"
    }

    /// `config.toml` before and after an edit, validated but not written: the preview's two sides.
    struct PlannedFile: Sendable {
        var path: String
        var exists: Bool
        var before: String
        var after: String
    }

    private static func planned(_ transform: (String) throws -> String) throws -> PlannedFile {
        let snapshot = try readSnapshot()
        let after = try transform(snapshot.text)
        try validate(after)
        return PlannedFile(path: snapshot.path, exists: snapshot.exists, before: snapshot.text, after: after)
    }

    static func planMCPEnabled(name: String, enabled: Bool) throws -> PlannedFile {
        try planned { text in
            // A declared server without a switch already uses Codex's enabled default. Adding an explicit
            // true would create a write for a state that is already correct.
            if enabled, let server = TOMLParser.parse(text).value(at: ["mcp_servers", name])?.table,
               server["enabled"] == nil { return text }
            return try set(key: "enabled", literal: enabled ? "true" : "false", inTable: tableName(forServer: name), text: text)
        }
    }

    static func setMCPEnabled(name: String, enabled: Bool) throws {
        let p = try planMCPEnabled(name: name, enabled: enabled)
        guard !p.before.utf8.elementsEqual(p.after.utf8) else { return }
        try write(p.after, to: p.path)
    }

    static func planSet(table: String, key: String, literal: String) throws -> PlannedFile {
        try planned { try set(key: key, literal: literal, inTable: table, text: $0) }
    }

    static func set(table: String, key: String, literal: String) throws {
        let p = try planSet(table: table, key: key, literal: literal)
        guard !p.before.utf8.elementsEqual(p.after.utf8) else { return }
        try write(p.after, to: p.path)
    }

    /// Every `path` entry that names the skill is removed, however it spells the path, by the rule the scanner
    /// reads it with (`CodexConfig.pathRule`); a skill held by a `name` entry is enabled by a `path` entry after
    /// it, since Codex replays the entries in order and the last to select a skill decides. Matching the literal
    /// path alone left a `~/…` entry, or a `name` one, in place: the skill stayed disabled, and Apply was greyed
    /// out under "Nothing would change".
    static func planSkillEnabled(path skillPath: String, enabled: Bool) throws -> PlannedFile {
        try planned { skillEnabledEdit($0, path: skillPath, enabled: enabled) }
    }

    /// `planSkillEnabled`'s change to the text of `config.toml`, without reading or validating it.
    static func skillEnabledEdit(_ text: String, path skillPath: String, enabled: Bool) -> String {
        let skillFile = skillPath.hasSuffix("SKILL.md") ? skillPath : skillPath + "/SKILL.md"
        let directory = skillPath.hasSuffix("SKILL.md") ? (skillPath as NSString).deletingLastPathComponent : skillPath
        // Already in the state asked for: nothing to write. Disabling a disabled skill removed its entry and
        // appended the same one again, a blank line further down each time, and the no-op was offered as a change.
        let disabledNow = CodexConfig(home: FS.home, configPath: "", text: text)
            .codexSkillRule(skillFile: skillFile, directory: directory, name: skillName(directory: directory)) != nil
        if disabledNow != enabled { return text }
        var out = TOMLEditor.removeArrayTables("skills.config", text: text) { entry in
            guard entry["name"] == nil, let p = entry["path"]?.string else { return false }
            return CodexConfig.pathRule(FS.expandTilde(p), selects: skillFile)
        }
        let heldByName = CodexConfig(home: FS.home, configPath: "", text: out)
            .codexSkillRule(skillFile: skillFile, directory: directory, name: skillName(directory: directory)) != nil
        if !enabled || heldByName {
            out = TOMLEditor.appendArrayTable("skills.config", entries: [("path", TOMLEditor.quote(skillFile)), ("enabled", enabled ? "true" : "false")], text: out)
        }
        return out
    }

    /// The name Codex selects a skill by, as the scanner reads it: front matter `name`, else the folder's.
    private static func skillName(directory: String) -> String {
        let dir = URL(fileURLWithPath: directory)
        // Outside the scan's budget, as every read a fix makes: a skill held by its `name` read as held by its folder's.
        let fm = SkillScanner.skillFile(in: dir).flatMap { GuardedIO.readData($0, maxBytes: 8_000_000, budgeted: false).data }
            .map { FrontMatter.parse(String(decoding: $0, as: UTF8.self)) }
        return fm?.string("name")?.trimmingCharacters(in: .whitespaces).nonEmpty ?? dir.lastPathComponent
    }

    static func setSkillEnabled(path skillPath: String, enabled: Bool) throws {
        let p = try planSkillEnabled(path: skillPath, enabled: enabled)
        guard !p.before.utf8.elementsEqual(p.after.utf8) else { return }
        try write(p.after, to: p.path)
    }
}
