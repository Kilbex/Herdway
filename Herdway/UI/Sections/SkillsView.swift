import SwiftUI

enum SkillTableColumn: String, ChoosableColumn {
    case skill, visibleTo, state, scope, description, used, lastUsed, source
    var id: String { rawValue }
    var isDefaultVisible: Bool { ![.lastUsed, .source].contains(self) }
    var isRequired: Bool { self == .skill }
}

struct SkillsView: View {
    @EnvironmentObject private var model: AppModel
    private var agentFilter: AgentKind? { model.capabilityBrowser.agent }
    @AppStorage("herdway.inventory.skills.columns") private var columnChoices = ""
    @State private var columns = TableColumnCustomization<SkillGroup>()
    private var selection: Binding<SkillRecord.ID?> { Binding(get: { model.capabilityBrowser.selections[.skills] }, set: { model.capabilityBrowser.selections[.skills] = $0 }) }
    // Used descending, then name. Ordering by use makes "every skill with a count is on the first screen"
    // a property of the table rather than of alphabetical name prefixes.
    @State private var sortOrder = SkillsView.defaultSortOrder

    /// The order the table opens in, named so a test can read it: the `@State` above is otherwise
    /// unobservable from outside the view.
    static let defaultSortOrder = [KeyPathComparator(\SkillGroup.usageCount, order: .reverse)]

    /// Filter first, group second. A scope filter that leaves one copy of a skill should show one honest row,
    /// not a group claiming two.
    ///
    /// The name is appended as a second key here rather than left in `sortOrder`, because `Table` replaces
    /// that array with a single comparator on every header click: as a two-key default it would order the
    /// rows that share a count alphabetically exactly once, and by scan order from the first click onwards.
    private func tableSelection(in groups: [SkillGroup]) -> Binding<SkillRecord.ID?> {
        Binding(get: { groups.first { group in group.copies.contains { $0.id == selection.wrappedValue } }?.id },
                set: { selection.wrappedValue = $0 })
    }

    /// Grouping and ordering together, as the table draws them, so both can be asserted without a window.
    static func ordered(_ skills: [SkillRecord], using sortOrder: [KeyPathComparator<SkillGroup>]) -> [SkillGroup] {
        SkillGrouping.group(skills).sorted(using: sortOrder + [KeyPathComparator(\SkillGroup.primary.name)])
    }

    /// True while the table is still in the order the header sentence describes. A header click replaces
    /// `sortOrder`, and the sentence drops its first clause with it.
    private var usedFirstOrder: Bool {
        guard let primary = sortOrder.first else { return false }
        return primary.keyPath == \SkillGroup.usageCount && primary.order == .reverse
    }

    var body: some View {
        let rows = model.capabilitySkillRows
        let groups = Self.ordered(rows, using: sortOrder)
        Group {
            if model.state(.inventory, hasValue: !model.inventory.skills.isEmpty) == .scanning {
                EmptyHint(title: ScanCopy.scanning(.inventory), detail: "Reading installed skills and agent settings.", symbol: "sparkles")
            } else if groups.isEmpty {
                CapabilityEmptyView(tab: .skills)
            } else {
                VStack(spacing: 0) {
                    budgetHeader(rows: rows, groups: groups)
                    // One row per skill, not per folder: twelve skills installed under both ~/.claude/skills and
                    // ~/.codex/skills used to fill twenty-four rows differing in one column. No number changes —
                    // the usage counter is the agent's own, per name, so the row reports the maximum across copies
                    // and never a sum. The Table's ten columns are its maximum, so the copies live in the badge and
                    // in the inspector rather than in a column of their own.
                    Table(groups, selection: tableSelection(in: groups), sortOrder: $sortOrder, columnCustomization: $columns) {
                        TableColumn("Skill", value: \.primary.name) { g in
                            HStack(spacing: 6) {
                                if g.primary.security.high > 0 { Image(systemName: "exclamationmark.shield").foregroundStyle(.critical).help("Security review flagged") }
                                Text(g.primary.name).fontWeight(.medium).lineLimit(1).help(g.primary.name)
                                if g.primary.isSymlink { Image(systemName: "link").font(.caption).foregroundStyle(.secondary) }
                                if let badge = g.badge {
                                    Text(badge)
                                        .font(.caption.weight(.medium).monospacedDigit())
                                        .fixedSize()
                                        .foregroundStyle(g.isDiverged ? Color.caution : Color.secondary)
                                        .help(g.badgeHelp)
                                }
                            }
                        }.width(min: 124, ideal: 158)
                            .customizationID(SkillTableColumn.skill.id)
                            .disabledCustomizationBehavior(.visibility)
                        TableColumn("Visible to") { g in AgentBadges(agents: Array(g.visibleTo)) }.width(AgentStack.columnWidth)
                            .customizationID(SkillTableColumn.visibleTo.id)
                        TableColumn("State") { g in
                            let states = g.copies.map { model.inventory.skillState($0, agent: agentFilter) }
                            let evidence = zip(g.copies, states).map { skill, state in
                                "\(FS.abbreviate(skill.path)) · \(state.label)\n\(state.reason)"
                            }
                            CapabilityStateCell(state: states.first ?? model.inventory.skillState(g.primary, agent: agentFilter),
                                                label: stateLabel(g), evidence: evidence.joined(separator: "\n"),
                                                attention: states.contains(where: \.needsAttention))
                        }.width(min: 82, ideal: 104)
                            .customizationID(SkillTableColumn.state.id)
                        TableColumn("Scope", value: \.scopeLabel) { g in
                            Text(g.scopeLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                .help(g.isDuplicated ? g.copies.map { FS.abbreviate($0.path) }.joined(separator: "\n") : FS.abbreviate(g.primary.path))
                        }.width(min: 55, ideal: 72)
                            .customizationID(SkillTableColumn.scope.id)
                        TableColumn("Description") { g in
                            Text(g.primary.description).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(1).help(g.primary.description)
                        }.width(min: 115, ideal: 146)
                            .customizationID(SkillTableColumn.description.id)
                        TableColumn("Used", value: \.usageCount) { g in
                            Text(g.usageLabel).font(.herdwayMono.monospacedDigit()).help(g.usageDetail)
                                .accessibilityLabel(g.usageLabel == "—" ? "Usage unavailable" : g.usageLabel)
                        }.width(64).alignment(.numeric)
                            .customizationID(SkillTableColumn.used.id)
                        TableColumn("Last used") { g in Text(Format.relative(g.lastUsed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }.width(80)
                            .customizationID(SkillTableColumn.lastUsed.id)
                            .defaultVisibility(SkillTableColumn.lastUsed.isDefaultVisible ? .visible : .hidden)
                        TableColumn("Source") { g in
                            let source = model.inventory.skillState(g.primary, agent: agentFilter).sourceFile ?? g.primary.skillFilePath
                            Text(FS.abbreviate(source)).font(.herdwayMono).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .help(g.copies.map(\.skillFilePath).joined(separator: "\n"))
                        }.width(min: 130, ideal: 180)
                            .customizationID(SkillTableColumn.source.id)
                            .defaultVisibility(SkillTableColumn.source.isDefaultVisible ? .visible : .hidden)

                    }
                    .contextMenu(forSelectionType: SkillRecord.ID.self) { ids in
                        if let id = ids.first, let s = model.inventory.skills.first(where: { $0.id == id }) {
                            Button("Reveal in Finder") { model.reveal(s.path) }
                            Button("Open SKILL.md") { model.openInEditor(s.skillFilePath) }
                        }
                    }
                    // Stops at its last row (see `SessionsView.sessionTable`); a row with a restricted-skill icon or a
                    // "×2 · differs" capsule is taller than a plain one, which the fit reads off the table itself.
                    .tableFitsContent(rows: groups.count, estimatedRowHeight: 28)
                    .tableGutter()
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .rememberColumns($columns, for: SkillTableColumn.self, in: $columnChoices)
        // The selected skill's inspector is the page's (`InventoryInspector`).
        .onAppear { consumeSkillRequest() }
        .onChange(of: model.skillRequest) { consumeSkillRequest() }
    }

    private func stateLabel(_ group: SkillGroup) -> String {
        let labels = Set(group.copies.map { skill in agentFilter.map { skill.configuration(for: $0).label } ?? skill.configurationLabel })
        return labels.count == 1 ? labels.first! : "Varies by source"
    }

    /// Opens the skill the ⌘K palette asked for, with every filter that could hide its row cleared.
    private func consumeSkillRequest() {
        guard let id = model.skillRequest else { return }
        model.skillRequest = nil
        model.revealCapability(.skill(id))
        selection.wrappedValue = id
    }

    private func budgetHeader(rows: [SkillRecord], groups: [SkillGroup]) -> some View {
        let f = model.capabilityContext.projectPath.flatMap { model.forecast(agent: .claude, project: $0) } ?? model.mostRecentForecast
        return VStack(alignment: .leading, spacing: 8) {
            if let f, f.agent == .claude, agentFilter == .claude, model.capabilityContext.projectPath == f.projectPath {
                let frac = f.skillListingBudgetChars > 0 ? Double(f.skillListingChars) / Double(f.skillListingBudgetChars) : 0
                VStack(alignment: .leading, spacing: 4) {
                    FlowRow(spacing: 6) {
                        Text("Claude skill listing").font(.callout.weight(.semibold))
                        Text("\(f.skillListingChars.formatted()) of \(f.skillListingBudgetChars.formatted()) chars (\(Format.percent(frac)))")
                            .font(.herdwayMono.monospacedDigit()).foregroundStyle(.secondary)
                        if !f.culledSkills.isEmpty { Text(f.skillUsageOrderUncertain == true ? "· Drop order uncertain" : "· \(Format.count(f.culledSkills.count, "description")) dropped").font(.caption).foregroundStyle(.critical) }
                        if !f.truncatedSkillDescriptions.isEmpty { Text("· \(f.truncatedSkillDescriptions.count) truncated").font(.caption).foregroundStyle(.caution) }
                    }
                    UsageBar(value: frac, tint: .caution).frame(maxWidth: 320)
                        .noteHelp(ScreenNote.skillBudget(fraction: model.claudeSkillBudgetFraction, window: f.contextWindow))
                }
            }
            // Report assigned recorded use only after the usage phase; unknown history and ambiguous copies
            // retain their own labels and never become a claim that a skill was not used.
            if model.state(.usage, hasValue: groups.contains { $0.usageCount > 0 }) != .scanning {
                Text(SkillTableCopy.invoked(used: groups.filter { $0.usageCount > 0 }.count, total: groups.count,
                                            folders: rows.count, usedFirst: usedFirstOrder))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary).lineLimit(1)
                    .help("Recorded name use for the selected tool. Cumulative counters and indexed events overlap; ambiguous copies and unavailable history have no assigned count."
                          + (usedFirstOrder ? " They are the top rows of the table: it is sorted by that count." : ""))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.subheadline)
        .pageGutter().padding(.bottom, 8)
    }
}

/// The Skills header's one sentence.
///
/// Pure and separate from the view so the wording can be asserted, the way `AgentStripCopy` is on the Overview.
enum SkillTableCopy {
    /// "Most used first · 3 of 66 with recorded use · 71 folders".
    ///
    /// The order clause is printed only while the table is actually in that order. The count on its own
    /// described a set the alphabet put nowhere in particular; a sentence that went on claiming an order after
    /// a header click replaced it would be the same fault pointing the other way.
    static func invoked(used: Int, total: Int, folders: Int, usedFirst: Bool) -> String {
        (usedFirst && used > 0 ? "Most used first · " : "")
            + "\(used) of \(total) with recorded use"
            + (folders > total ? " · \(folders) folders" : "")
    }
}

struct SkillInspector: View {
    @EnvironmentObject private var model: AppModel
    let skill: SkillRecord
    @State private var tab = 0
    @State private var body_: String = ""
    /// Nil until the review has finished: "No patterns matched." is a result, and it was drawn before there was one.
    @State private var securityFindings: [SecurityFinding]?
    @State private var fileList: [String] = []
    /// False when the folder holds more files than `fileList` was allowed to keep.
    @State private var fileListComplete = true
    @State private var integrity: String?
    /// Moves with every selection and every Verify, so a `git status` still running for the skill selected
    /// before cannot write its answer under this one's name.
    @State private var verifyGeneration = 0
    @State private var verifyTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            Picker("Skill details", selection: $tab) { Text("Overview").tag(0); Text("SKILL.md").tag(1); Text("Files").tag(2); Text("Security").tag(3) }
                .pickerStyle(.segmented).labelsHidden().padding(10)
            switch tab {
            case 1: MarkdownPreview(text: body_)
            case 2: files
            case 3: security
            default: overview
            }
        }
        // A `View`'s `task` runs on the main actor, and the security pass walks up to 400 files running every
        // rule over each: selecting a large skill froze the window until it finished. The walk is detached and
        // only its result comes back.
        // Keyed on the SKILL.md's hash and date as well as the record's id, which is its path and does not change when
        // the file is edited: a saved edit left the old SKILL.md, file list and security review on their tabs beside
        // the new hash and size on the Overview. And on what the scan read of the rest of the folder, which the file
        // list and the security review walk: a script added beside an unchanged SKILL.md put the red shield on the row
        // while the Security tab still said "No patterns matched."
        .task(id: "\(skill.id)|\(skill.contentHash)|\(skill.modified?.timeIntervalSince1970 ?? 0)|\(skill.fileCount)|\(skill.directoryBytes)|\(skill.scriptFiles.hashValue)|\(skill.security.hashValue)") {
            // `body_` with the rest: the other three were cleared and it was not, so selecting a second
            // skill left the first one's SKILL.md on the tab under the second one's name until the
            // detached read returned.
            body_ = ""; securityFindings = nil; fileList = []; fileListComplete = true; integrity = nil
            verifyTask?.cancel(); verifyTask = nil; verifyGeneration += 1
            await Self.load(file: skill.skillFilePath, dir: skill.path) { loaded in
                switch loaded {
                case .text(let text): body_ = text
                case .files(let files, let complete): fileList = files; fileListComplete = complete
                case .findings(let findings): securityFindings = findings
                }
            }
        }
        .onDisappear {
            verifyTask?.cancel()
            verifyTask = nil
            verifyGeneration += 1
        }
    }

    /// One of the three reads behind the tabs, as it lands.
    enum Loaded: Sendable {
        case text(String)
        case files([String], complete: Bool)
        case findings([SecurityFinding])
    }

    /// SKILL.md, the folder's file list and the security review, started together off the main actor and handed
    /// back as each one finishes, in that order.
    ///
    /// They were one detached task, so SKILL.md — one file — waited on a review that walks up to 400 and that
    /// `SecurityScanner.scanBudget` lets run for 15 s, and its tab stayed blank for as long. A selection that moves
    /// on cancels all three workers; file walks and regex progress stop at their next cancellation check.
    /// What the SKILL.md tab shows. The preview parses its text as Markdown on the main thread, and a paragraph
    /// of 8 MB — the general read limit; a generated or minified file in a cloned skill repository — took 4.5 s
    /// there, again on every redraw. A skill's instructions are a few kilobytes; past the limit the tab says so.
    nonisolated static let previewLimit = 400_000
    nonisolated static func previewText(of file: String, limit: Int = previewLimit) -> String {
        guard !Task.isCancelled, limit > 0 else { return "" }
        let limit = min(limit, Int.max - 1)
        // An explicit preview keeps the IO deadline and outstanding-read cap, but is independent of
        // the scan's timeout budget. One extra byte detects truncation without a second metadata read.
        let result = GuardedIO.readData(URL(fileURLWithPath: file), maxBytes: limit + 1, budgeted: false)
        guard !Task.isCancelled else { return "" }
        guard let data = result.data else {
            return "This file couldn’t be opened. Open its path from Overview to check its location and permissions."
        }
        let text = String(decoding: data.prefix(limit), as: UTF8.self)
        guard data.count > limit else { return text }
        return text + "\n\n… Preview shortened to the first \(Format.bytes(Int64(limit))). Open the file to read the rest."
    }
    /// `review` is a parameter so a test can hold the review open and watch the other two arrive.
    static func load(file: String, dir: String,
                     review: @escaping @Sendable (String) -> [SecurityFinding] = { SecurityScanner.scan(path: $0) },
                     deliver: (Loaded) -> Void) async {
        guard !Task.isCancelled else { return }
        let findings = Task.detached(priority: .userInitiated) { review(dir) }
        let files = Task.detached(priority: .userInitiated) { SkillInspector.fileList(in: dir) }
        let text = Task.detached(priority: .userInitiated) { previewText(of: file) }
        await withTaskCancellationHandler {
            let body = await text.value
            guard !Task.isCancelled else { return }
            deliver(.text(body))
            let list = await files.value
            guard !Task.isCancelled else { return }
            deliver(.files(list.files, complete: list.complete))
            let found = await findings.value
            guard !Task.isCancelled else { return }
            deliver(.findings(found))
        } onCancel: {
            text.cancel(); files.cancel(); findings.cancel()
        }
    }

    /// The Security tab's line above its findings: that the review is still running, or that it matched nothing.
    /// "No patterns matched." was drawn from the moment a skill was selected, over a review still walking its
    /// folder, so a skill not yet read was described as clean.
    nonisolated static func securityStatus(_ findings: [SecurityFinding]?) -> String? {
        guard let findings else { return "Reviewing this skill's files…" }
        return findings.isEmpty ? "No patterns matched." : nil
    }

    private var overview: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text(skill.description).font(.callout).textSelection(.enabled)
                    HStack(spacing: 6) {
                        Text("Source").font(.caption).foregroundStyle(.secondary)
                        PathLink(path: model.capabilityBrowser.agent.flatMap { skill.configuration(for: $0).sourceFile } ?? skill.skillFilePath)
                    }
                }
            } header: { Text(skill.name).font(.herdwaySectionTitle) }
            Section("Visibility") {
                LabeledContent("Read by") { AgentBadges(agents: Array(skill.visibleTo)) }
                KeyValue("Scope", skill.pluginId.map { "Plugin \($0)" } ?? skill.scope.displayName)
                if let p = skill.projectPath { KeyValue("Project", FS.abbreviate(p), mono: true) }
                KeyValue("State", model.capabilityBrowser.agent.map { skill.configuration(for: $0).label } ?? skill.configurationLabel)
            }
            Section("Actions") {
                HStack {
                    toggleButton
                    Button("Reveal") { model.reveal(skill.path) }
                    if !skill.sources.contains(where: { $0.scope == .enterprise || $0.physicalPath.contains("/plugins/cache/") }) {
                        Button("Edit") { model.openInEditor(skill.skillFilePath) }
                    }
                }.controlSize(.small)
                if let agent = model.capabilityBrowser.agent {
                    let state = skill.configuration(for: agent)
                    CapabilityManagementActions(agent: agent, sourceFile: state.sourceFile ?? skill.skillFilePath,
                                                sourceKey: state.sourceKey, scope: state.policyScope ?? skill.scope, projectPath: skill.projectPath, operation: .skill, subject: skill.name)
                }
                let feedbackAgents = model.capabilityBrowser.agent.map { [$0] }
                    ?? AgentStack.ordered(Array(skill.visibleTo.union(skill.agent.map { [$0] } ?? []).union(skill.sources.map(\.agent))))
                ForEach(feedbackAgents) { agent in
                    CapabilityChangeFeedback(agent: agent, subjectID: skill.id)
                }
                NoteText(note: ScreenNote.skillToggleMechanism)
            }
            Section("Configuration by agent") {
                ForEach(skill.sources) { source in
                    let state = source.configuration ?? skill.configuration(for: source.agent)
                    VStack(alignment: .leading, spacing: 5) {
                        KeyValue(source.surface, state.label)
                        Text(state.reason).font(.caption).foregroundStyle(.secondary)
                        KeyValue("Source scope", source.projectPath.map { "\(source.scope.displayName) · \(FS.abbreviate($0))" } ?? source.scope.displayName)
                        PathLink(path: source.skillFilePath)
                        if let file = state.sourceFile, file != source.skillFilePath { PathLink(path: file) }
                        if let key = state.sourceKey { KeyValue("Key", key, mono: true) }
                    }
                }
            }
            Section("Cost") {
                if let value = skill.openCodeAutoinvoke, skill.visibleTo.contains(.opencode) {
                    KeyValue("OpenCode automatic invocation", value ? "Configured on" : "Configured off")
                    Text("OpenCode v2 reads metadata.opencode/autoinvoke. Local session records do not confirm invocation.").font(.caption).foregroundStyle(.secondary)
                }
                KeyValue("Description", "\(skill.descriptionChars) chars ≈ \(skill.descriptionTokensEstimate) tokens when listed")
                KeyValue("Body when invoked", "≈\(Format.tokens(skill.bodyTokensEstimate)) tokens (\(Format.bytes(Int64(skill.skillFileBytes))))")
                KeyValue("Folder", "\(Format.count(skill.fileCount, "file")) · \(Format.bytes(skill.directoryBytes))")
                KeyValue("Usage", skill.recordedUsage(for: model.capabilityBrowser.agent).label)
                Text(skill.recordedUsage(for: model.capabilityBrowser.agent).detail)
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Section("Front matter") {
                ForEach(skill.frontmatter.keys.sorted(), id: \.self) { k in KeyValue(k, skill.frontmatter[k] ?? "", mono: true) }
                if let e = skill.frontmatterError { Text(e).foregroundStyle(.critical).font(.caption) }
            }
            Section("Provenance") {
                LabeledContent("Location") { PathLink(path: skill.path) }
                if let t = skill.symlinkTarget { KeyValue("Symlink →", t, mono: true) }
                if let r = skill.gitRemote { KeyValue("Source", r, mono: true) }
                KeyValue("Modified", Format.date(skill.modified))
                KeyValue("SKILL.md hash", String(skill.contentHash.prefix(16)), mono: true)
                // Where the row's "×2" came from, with each copy's own hash: the row folds them, this says
                // which folders they are and whether they hold the same bytes.
                let copies = SkillGrouping.group(model.inventory.skills).first { $0.copies.contains(where: { $0.id == skill.id }) }?.copies ?? []
                if copies.count > 1 {
                    ForEach(copies) { c in
                        VStack(alignment: .leading, spacing: 2) {
                            PathLink(path: c.path)
                            Text(String(c.contentHash.prefix(16))).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            if c.id != skill.id {
                                Button("Inspect this copy") { model.open(.skill(c.id)) }.controlSize(.small)
                            }
                        }
                    }
                }
                if skill.hasHashManifest || skill.isGitRepo {
                    HStack {
                        Button("Verify integrity") { verify() }.controlSize(.small)
                        if let integrity { Text(integrity).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if !skill.issues.isEmpty {
                Section("Issues") { ForEach(skill.issues, id: \.self) { Text($0).font(.caption).foregroundStyle(.caution) } }
            }

        }
        .formStyle(.grouped)
        .buttonStyle(CapabilityActionButtonStyle())
    }

    @ViewBuilder private var toggleButton: some View {
        if (model.capabilityBrowser.agent == nil || model.capabilityBrowser.agent == .claude), skill.visibleTo.contains(.claude) || skill.agent == .claude {
            // `skillOverrides` is the only Claude switch Herdway writes, and it cannot reach a state made of
            // something else — front matter, a `skills-off` folder, Codex's own config. Offering to enable
            // one of those wrote a settings file, reported success and changed nothing.
            let overrideKey = skill.claudeOverrideKey
            switch skill.claudeSwitchAction {
            case .disable:
                Button("Disable for Claude") {
                    model.propose(FixAction(label: "Disable \(skill.name) for Claude", kind: .claudeSkillOverride(name: overrideKey, mode: "off")))
                }
            case .enable:
                Button("Enable for Claude") {
                    model.propose(FixAction(label: "Enable \(skill.name) for Claude", kind: .claudeSkillOverride(name: overrideKey, mode: "on")))
                }
            case .unavailable(let reason):
                Text("Held by \(reason); Claude's skillOverrides cannot change that.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .pluginSkill:
                Text("This skill comes from a plugin, and Claude Code ignores skillOverrides for a plugin's skills. Switch the plugin off on the Plugins page to stop Claude listing it.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        if (model.capabilityBrowser.agent == nil || model.capabilityBrowser.agent == .codex), skill.visibleTo.contains(.codex) || skill.agent == .codex {
            switch skill.codexSwitchAction {
            case .enable, .disable:
                let enable = skill.codexSwitchAction == .enable
                Button(enable ? "Enable for Codex" : "Disable for Codex") {
                    model.propose(FixAction(label: "\(enable ? "Enable" : "Disable") \(skill.name) for Codex", kind: .codexSkillEnabled(path: skill.path, enabled: enable)))
                }
            case .unavailable(let reason): Text(reason).font(.caption2).foregroundStyle(.secondary)
            case .pluginSkill: Text(ScreenNote.skillPluginControl).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func verify() {
        verifyTask?.cancel()
        verifyGeneration += 1
        let generation = verifyGeneration, path = skill.path, isGitRepo = skill.isGitRepo
        integrity = "Checking this skill…"
        verifyTask = Task {
            defer { if generation == verifyGeneration { verifyTask = nil } }
            // Hashing every manifest entry reads the skill's files and can wait on filesystem IO.
            let manifestWorker = Task.detached(priority: .userInitiated) {
                SkillScanner.verifyHashManifest(skillDir: URL(fileURLWithPath: path))
            }
            let manifest = await withTaskCancellationHandler {
                await manifestWorker.value
            } onCancel: {
                manifestWorker.cancel()
            }
            guard !Task.isCancelled, generation == verifyGeneration else { return }
            let result: String
            if let manifest {
                result = Self.manifestIntegrity(checked: manifest.checked, modified: manifest.modified, missing: manifest.missing)
            } else if isGitRepo {
                // The resolver avoids macOS's installer shim; the shared runner clears repository
                // overrides from the login environment and disables network access and prompts.
                let git = await model.resolveGitTool()
                guard !Task.isCancelled, generation == verifyGeneration else { return }
                let res: ShellResult?
                if let git { res = await GitPass.runner(git: git)(Self.gitStatusArguments, path, 10) }
                else { res = nil }
                result = Self.gitIntegrity(res)
            } else {
                result = "No manifest to verify against"
            }
            guard !Task.isCancelled, generation == verifyGeneration else { return }
            integrity = result
        }
    }

    /// What the install manifest check found. The files named are the modified ones, else the missing ones: with only
    /// missing files the line ended in "()", and one file read "1 file match".
    nonisolated static func manifestIntegrity(checked: Int, modified: [String], missing: [String]) -> String {
        guard checked > 0 else { return "No files were verified against the install manifest" }
        guard !modified.isEmpty || !missing.isEmpty else {
            return "\(Format.count(checked, "file")) \(checked == 1 ? "matches" : "match") the install manifest"
        }
        let named = (modified.isEmpty ? missing : modified).prefix(3).joined(separator: ", ")
        return "Modified: \(modified.count), missing: \(missing.count) of \(checked) (\(named))"
    }

    /// Read-only: plain `git status` refreshes the checkout's index as it goes, which is a write to the user's
    /// repository from an inspector that promises to change nothing.
    nonisolated static let gitStatusArguments = GitCommands.global + ["status", "--porcelain", "--ignore-submodules=all"]

    /// What `git status` said, and only what it said. Its output alone was read, so a status that failed — a
    /// folder gone since the scan (git then ran in `/`), a repository git refuses as "dubious ownership" —
    /// printed nothing and was reported as "Working tree clean".
    nonisolated static func gitIntegrity(_ res: ShellResult?) -> String {
        guard let res else { return "git could not be run to check this folder" }
        guard res.succeeded else {
            let why = res.outputLimitExceeded ? "output exceeded the read limit"
                : res.timedOut ? "timed out"
                : res.outputIncomplete ? "output did not finish"
                : res.stderrString.split(separator: "\n").first.map(String.init) ?? "exit status \(res.status)"
            return "git could not check this folder: \(why)"
        }
        let n = res.stdoutString.split(separator: "\n").count
        return n == 0 ? "Working tree clean" : "\(Format.count(n, "local change")) vs the git checkout"
    }

    private var files: some View {
        List {
            if !skill.scriptFiles.isEmpty {
                Section("Scripts (\(skill.scriptFiles.count))") { ForEach(skill.scriptFiles, id: \.self) { Text($0).font(.caption.monospaced()) } }
            }
            if !skill.binaryFiles.isEmpty {
                Section("Binaries (\(skill.binaryFiles.count))") { ForEach(skill.binaryFiles, id: \.self) { Text($0).font(.caption.monospaced()).foregroundStyle(.caution) } }
            }
            Section("All files") {
                ForEach(fileList.prefix(300), id: \.self) { Text($0).font(.caption.monospaced()).foregroundStyle(.secondary) }
                if fileList.count > 300 || !fileListComplete {
                    Text("… \(max(0, fileList.count - 300).formatted()) more" + (fileListComplete ? "" : ", and more past the first \(fileList.count.formatted()) files"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Walked once when the selection changes, off the main actor; as a computed property it re-enumerated the
    /// whole skill folder on every render of this tab.
    ///
    /// Folder by folder, shallowest first and each in name order, so the files kept under `limit` are the skill's own —
    /// `SKILL.md` and what sits beside it — and `complete` says whether there were more. The walk stopped at 2,001 files
    /// in the order the file system gave them and sorted only those: a vendored `node_modules` filled the list before
    /// `SKILL.md` was met, and "… 1,701 more" was all that was said of 2,702.
    nonisolated static func fileList(in path: String, limit: Int = 2_000) -> (files: [String], complete: Bool) {
        guard !Task.isCancelled else { return ([], false) }
        let base = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        var folders = [base], next = 0
        var out: [String] = []
        while next < folders.count {
            guard !Task.isCancelled else { return (out, false) }
            let folder = folders[next]
            next += 1
            let children = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for child in children {
                guard !Task.isCancelled else { return (out, false) }
                let values = try? child.resourceValues(forKeys: Set(keys))
                if values?.isRegularFile == true {
                    guard out.count < limit else { return (out, false) }
                    out.append(FS.relativePath(of: child, from: base))
                } else if values?.isDirectory == true, values?.isSymbolicLink != true {
                    folders.append(child)
                }
            }
        }
        return (out, true)
    }

    private var security: some View {
        List {
            Section {
                Text("Heuristic review of prompt-injection, exfiltration, destructive and obfuscation patterns. A clean result is not a guarantee; every public skill scanner has been bypassed. Read what you install.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let status = Self.securityStatus(securityFindings) {
                HStack(spacing: 6) {
                    if securityFindings == nil { ProgressView().controlSize(.small) }
                    Text(status).foregroundStyle(.secondary)
                }
            }
            ForEach((securityFindings ?? []).sorted { $0.severity > $1.severity }) { f in
                VStack(alignment: .leading, spacing: 3) {
                    HStack { SeverityBadge(severity: f.severity); Text(f.title).font(.callout.weight(.medium)) }
                    Text("\(FS.relativePath(of: URL(fileURLWithPath: f.file), from: URL(fileURLWithPath: skill.path))):\(f.line)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                    Text(SecurityScanner.cardExcerpt(f.excerpt)).font(.caption.monospaced()).lineLimit(3).textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
    }
}
