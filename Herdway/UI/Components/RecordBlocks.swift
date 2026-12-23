import SwiftUI

// MARK: - A session's record blocks: Ended, Prompts, Commands worth a look, Lost time (RECORD_PLAN T89–T92)
//
// The inspector's new sections, each drawn only when it has something to say. What they show comes from two places:
// the index, which keeps kinds, counts, places and line offsets, and the transcript itself, read when the block is
// opened for the agent's own words — an error's sentence, the command a row is about — which the index never holds
// (RECORD_PLAN §3 rule 4).

/// The agent's own words for a session's endings and commands, read from its transcript on demand.
struct RecordWords: Sendable, Equatable {
    /// A recovered index can name new lines without changing the transcript's size.
    struct ReadKey: Hashable {
        let id: String
        let path: String
        let bytes: Int64
        let revision: String?
        let detailsReadAt: Date?
        let positions: Set<Int>

        init(session: SessionRecord, positions: Set<Int>) {
            id = session.id; path = session.transcriptPath; bytes = session.transcriptBytes
            revision = session.searchRevision; detailsReadAt = session.detailsReadAt
            self.positions = positions
        }
    }

    /// Record line → the agent's sentence for an ending: Claude Code's error text, Codex's error message.
    var sentences: [Int: String] = [:]
    /// Record line → the command lines that record asked to run, in order.
    var commands: [Int: [String]] = [:]
    /// Record line → the record's own time.
    var times: [Int: Date] = [:]
    /// Record line → the folder the record says it ran in, where it says one.
    var cwds: [Int: String] = [:]
    /// Whether the transcript could not be read, or no longer held the lines the index named.
    var unreadable = false
    /// The lines found and read: one of these with no sentence never carried one (a Codex abort, an error with no
    /// message), where a line not found may have been rewritten since it was indexed.
    var read: Set<Int> = []

    /// The lines an inspector needs for `session`: every ending but the person's own, and every command note.
    static func positions(for session: SessionRecord) -> Set<Int> {
        var out = Set<Int>()
        for e in session.endings ?? [] where e.kind != .stoppedByYou { out.insert(e.record) }
        for n in session.commandNotes ?? [] { out.insert(n.record) }
        return out
    }

    static func loadInBackground(_ session: SessionRecord, positions: Set<Int>) async -> RecordWords {
        let worker = Task.detached(priority: .userInitiated) { load(session, positions: positions) }
        return await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
    }

    /// Reads `positions` of `session`'s transcript. Off the main actor: a transcript can be tens of megabytes, and the
    /// read stops at the last line wanted.
    static func load(_ session: SessionRecord, positions: Set<Int>) -> RecordWords {
        guard !positions.isEmpty, !session.transcriptPath.hasPrefix("db:") else { return RecordWords() }
        if session.agent == .antigravity {
            return AntigravityDiagnostics.recordWords(session, positions: positions)
        }
        let records = TranscriptRecords.records(at: URL(fileURLWithPath: session.transcriptPath), positions: positions)
        var out = RecordWords()
        if records.count < positions.count { out.unreadable = true }
        for (line, record) in records {
            out.read.insert(line)
            if let at = ClaudeTranscripts.date(record.string("timestamp")) { out.times[line] = at }
            if let cwd = record.string("cwd")?.nonEmpty { out.cwds[line] = cwd }
            switch session.agent {
            case .claude:
                if record.bool("isApiErrorMessage") == true {
                    let text = TranscriptRecords.claudeText(record)
                    if !text.isEmpty { out.sentences[line] = text }
                }
                let commands = ((record["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? [])
                    .filter { $0.string("type") == "tool_use" && $0.string("name") == "Bash" }
                    .compactMap { $0.dict("input")?.string("command") }
                if !commands.isEmpty { out.commands[line] = commands }
            default:
                guard let payload = record["payload"] as? [String: Any] else { continue }
                // Codex's message, from an error written as an object or as a bare string (`TurnEnding.codexError`).
                if let message = TurnEnding.codexError(payload["error"])?.message?.nonEmpty {
                    out.sentences[line] = message
                }
                if let item = payload["item"] as? [String: Any], let ran = CodexCommands.executed(item) {
                    out.commands[line] = [ran.command.text]
                    if let cwd = ran.command.workdir { out.cwds[line] = cwd }
                } else if let call = CodexCommands.command(payload) {
                    out.commands[line] = [call.text]
                    if let cwd = call.workdir { out.cwds[line] = cwd }
                } else if let named = CodexCommands.named(payload), !named.isEmpty {
                    out.commands[line] = named
                }
            }
        }
        return out
    }

    /// The targets of `kind` in the commands at `line`, as written, each with its own place: what the conversation pane
    /// lists under the record.
    func targets(of kind: CommandReview.Kind, at line: Int, session: SessionRecord) -> [CommandReview.Target] {
        let cwd = cwds[line] ?? session.projectPath
        return (commands[line] ?? []).flatMap { command in
            CommandReview.review(command, cwd: cwd, project: session.projectPath, home: FS.home.path)
                .filter { $0.kind == kind }.flatMap(\.targets)
        }
    }

    /// The targets of the last command at `line` that asked for `kind`: what a row puts in brackets after its place,
    /// which is that command's (`RecordCopy.commandRows`' last note). A line can hold two calls — an `exec` input naming
    /// two deletes, a record with two Bash calls — and with both commands' targets the row read "last target inside the
    /// project (~/old, dist)" for a delete in the home folder and one in the project.
    func lastTargets(of kind: CommandReview.Kind, at line: Int, session: SessionRecord) -> [CommandReview.Target] {
        let cwd = cwds[line] ?? session.projectPath
        for command in (commands[line] ?? []).reversed() {
            let matches = CommandReview.review(command, cwd: cwd, project: session.projectPath, home: FS.home.path).filter { $0.kind == kind }
            if !matches.isEmpty { return matches.flatMap(\.targets) }
        }
        return []
    }
}

/// What the pane under the table shows when a block's "Show in conversation" is pressed.
struct RecordFocus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case endings, commands(CommandReview.Kind)
        /// Every recorded change to one file (HANDOFF_PLAN T98), from the transcripts of the records in `sources` — the
        /// session's own and its spawned runs'. Read by `SessionEditsPane`, not by line: the index keeps one line a file.
        case edits(path: String, sources: [String])
    }
    var sessionID: SessionRecord.ID
    var kind: Kind
    var title: String
    var records: [Int]

    /// Whether a file's changes can be read back at all: only from a transcript that is a file.
    static func canShowEdits(_ session: SessionRecord) -> Bool {
        (session.agent == .claude || session.agent == .codex) && !session.transcriptPath.hasPrefix("db:")
    }
}

// MARK: - The Ended column

/// The Sessions table's Ended cell (T89): the last ending's kind and how many more, its count by kind on hover, and a
/// spoken form that names the column's meaning — an empty cell is no early end recorded, not "every turn finished".
struct EndedCell: View {
    let session: SessionRecord

    var body: some View {
        let cell = RecordCopy.endedCell(session)
        // A space rather than nothing, so the cell keeps its element and VoiceOver its words.
        Text(cell.text.isEmpty ? " " : cell.text).font(.caption).lineLimit(1)
            .foregroundStyle(cell.persons || cell.text == "—" ? Color.secondary : Color.primary)
            .help(cell.help ?? "")
            .accessibilityLabel(Self.spoken(cell.text))
    }

    /// "Ended: limit, and 2 more" for the cell "limit +2".
    nonisolated static func spoken(_ text: String) -> String {
        if text.isEmpty { return "No early end recorded" }
        if text == "—" { return "Not read" }
        if let plus = text.range(of: " +", options: .backwards), let more = Int(text[plus.upperBound...]) {
            return "Ended: \(text[..<plus.lowerBound]), and \(more) more"
        }
        return "Ended: \(text)"
    }
}

/// The Ended column's word as a badge beside a session's title, for while that column is hidden: drawn only for a
/// session a turn of which did not simply finish and that the person did not stop themselves — a limit, an error, a lost
/// connection — so a healthy history adds nothing to the row.
struct EndedBadge: View {
    let session: SessionRecord

    var body: some View {
        let cell = RecordCopy.endedCell(session)
        if !cell.text.isEmpty, cell.text != "—", !cell.persons {
            Text(cell.text)
                .font(.caption.weight(.medium)).lineLimit(1)
                .foregroundStyle(Color.caution)
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Color.caution.opacity(0.12), in: Capsule())
                .fixedSize()
                .help(cell.help ?? "")
                .accessibilityLabel(EndedCell.spoken(cell.text))
        }
    }
}

// MARK: - The blocks

/// Ended: each turn that did not simply finish, newest first, in the agent's own words.
struct EndedSection: View {
    let session: SessionRecord
    let words: RecordWords?
    var room: ((TurnEnding) -> String?)? = nil
    var onShow: (RecordFocus) -> Void

    static let shownLimit = 6

    var body: some View {
        let endings = Array((session.endings ?? []).reversed())
        if !endings.isEmpty {
            Section {
                ForEach(Array(endings.prefix(Self.shownLimit).enumerated()), id: \.offset) { _, e in
                    let said = words?.sentences[e.record] ?? e.message
                    VStack(alignment: .leading, spacing: 3) {
                        Text(RecordCopy.endingTitle(e, agent: session.agent)).font(.callout.weight(.medium))
                        let details = RecordCopy.endingDetails(e)
                        if !details.isEmpty {
                            Text(details.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        }
                        if let said {
                            Text(RecordCopy.agentWords(said, agent: session.agent))
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                    // One element per ending, its sentence read once. `.combine` left the agent's words out: a selectable
                    // text is an element of its own, and the merge dropped it.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(RecordCopy.endingSpoken(e, agent: session.agent, words: said))
                    if e.kind == .limit, let room = room?(e) {
                        Text(room).font(.caption).foregroundStyle(.secondary)
                    }
                    if [.couldNotConnect, .overloaded, .error].contains(e.kind), let url = session.agent.providerStatusURL {
                        Link(session.agent == .antigravity ? "Google Cloud service status" : "Provider service status", destination: url)
                    }
                }
                if endings.count > Self.shownLimit {
                    Text("and \(endings.count - Self.shownLimit) earlier").font(.caption).foregroundStyle(.secondary)
                }
                Button {
                    onShow(RecordFocus(sessionID: session.id, kind: .endings, title: "How turns ended",
                                       records: (session.endings ?? []).filter { $0.kind != .stoppedByYou }.map(\.record)))
                } label: { Label("Show in conversation", systemImage: "text.bubble") }
                    .buttonStyle(.inlineLink).font(.caption)
                    .disabled((session.endings ?? []).allSatisfy { $0.kind == .stoppedByYou })
            } header: {
                SectionHeaderWithNote(title: "Ended", note: ScreenNote.endedBlock)
            }
        }
    }
}

/// Prompts: who decided this session's tool calls, as Claude Code recorded it (T90).
struct PromptsSection: View {
    let session: SessionRecord

    var body: some View {
        if session.recordsAreRead {
            Section {
                ForEach(Array(RecordCopy.promptLines(session).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let modes = session.permissionModes, !modes.isEmpty {
                    KeyValue("Mode as it ran", modes.joined(separator: ", "))
                }
            } header: {
                SectionHeaderWithNote(title: "Prompts", note: ScreenNote.promptsBlock)
            }
        }
    }
}

/// Commands worth a look: the kinds this session asked to run, with where their targets were (T91).
struct CommandsSection: View {
    let session: SessionRecord
    let words: RecordWords?
    var onShow: (RecordFocus) -> Void

    var body: some View {
        let rows = RecordCopy.commandRows(session)
        if !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    let last = row.records.last
                    let targets = last.map { words?.lastTargets(of: row.kind, at: $0, session: session) ?? [] } ?? []
                    let lastTarget = targets.map(\.text).filter { !$0.isEmpty }.prefix(3).joined(separator: ", ")
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(RecordCopy.commandRow(row, lastTarget: lastTarget.count > 80 ? String(lastTarget.prefix(79)) + "…" : lastTarget))
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                            .help(row.kind.explanation)
                            .accessibilityLabel(row.kind.explanation)
                        Button {
                            onShow(RecordFocus(sessionID: session.id, kind: .commands(row.kind), title: row.kind.label, records: row.records))
                        } label: { Image(systemName: "text.bubble") }
                            .buttonStyle(.plain).foregroundStyle(HerdwayTheme.accentText)
                            .help("Show in conversation")
                            .accessibilityLabel("Show \(row.kind.label) in conversation")
                            .disabled(row.records.isEmpty)
                    }
                }
                if let cap = RecordCopy.commandsCapNote(shown: session.commandNotes?.count ?? 0,
                                                        total: (session.commandCounts ?? [:]).values.reduce(0, +)) {
                    Text(cap).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                SectionHeaderWithNote(title: "Commands worth a look", note: ScreenNote.commandsBlock(session.agent))
            }
        }
    }
}

/// Lost time: retries, as the agent separated them, and each compaction (T92).
struct LostTimeSection: View {
    let session: SessionRecord

    var body: some View {
        let retries = LostTimeCopy.retries(apiMs: session.apiMs, withoutRetriesMs: session.apiWithoutRetriesMs)
        let compactions = LostTimeCopy.compactions(session.compactions ?? [], agent: session.agent)
        if retries != nil || compactions != nil {
            Section("Lost time") {
                if let retries { Text(retries).font(.callout) }
                if let compactions { Text(compactions.prefix(1).uppercased() + compactions.dropFirst()).font(.callout).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }
}

/// One line for an agent the readers do not read these records from (L30): said once, not once per block.
struct RecordsNotReadSection: View {
    let session: SessionRecord

    var body: some View {
        if !session.recordsAreRead {
            Section("How it went") {
                Text(HandoffCopy.recordsNotRead(session))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A section title with its note one hover away.
struct SectionHeaderWithNote: View {
    let title: String
    let note: ScreenNote

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
            Image(systemName: "info.circle").font(.caption2).foregroundStyle(.secondary)
                .noteHelp(note)
                .accessibilityLabel(note.text)
        }
    }
}

// MARK: - Show in conversation

/// The records a block pointed at, under the table where the timeline and the passages are: who wrote each, when, and
/// what it said — the agent's sentence, or the command it asked to run — read from the transcript now.
struct SessionRecordsPane: View {
    let session: SessionRecord
    let focus: RecordFocus
    var onClose: () -> Void
    @State private var words: RecordWords?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(session.title.isEmpty ? "(untitled)" : session.title).font(.headline).lineLimit(1)
                AgentBadge(agent: session.agent)
                Text(focus.title + " · " + Format.count(focus.records.count, "record")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                SessionResumeButton(session: session)
                if let file = DiskLocation.transcript(of: session) {
                    RevealInFinderButton(location: file, compact: true) { SessionFinderMenu(session: session) }
                }
                SessionDetailCloseButton(close: onClose)
            }
            if let words {
                if words.unreadable && words.sentences.isEmpty && words.commands.isEmpty {
                    Text("The transcript could not be read, or no longer holds these records. The counts above come from the index.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(focus.records, id: \.self) { line in
                                row(line, words: words)
                                Divider()
                            }
                        }
                        .padding(.trailing, 6)
                    }
                }
            } else {
                ProgressView("Reading the conversation…").frame(maxWidth: .infinity).frame(height: 120)
            }
        }
        .pageGutter().padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: RecordWords.ReadKey(session: session, positions: Set(focus.records))) {
            let s = session, positions = Set(focus.records)
            words = nil
            let loaded = await RecordWords.loadInBackground(s, positions: positions)
            guard !Task.isCancelled else { return }
            words = loaded
        }
    }

    @ViewBuilder
    private func row(_ line: Int, words: RecordWords) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            switch focus.kind {
            case .endings:
                PassageSpeakerBadge(speaker: .agent, agent: session.agent, isChild: session.isChild).frame(width: 132, alignment: .leading)
            case .commands:
                PassageSpeakerBadge(speaker: .toolCall(Self.commandBadgeLabel(for: session.agent)), agent: session.agent, isChild: session.isChild)
                    .frame(width: 132, alignment: .leading)
            case .edits:
                // A file's changes are `SessionEditsPane`'s; this pane is never given them.
                EmptyView()
            }
            VStack(alignment: .leading, spacing: 3) {
                switch focus.kind {
                case .endings:
                    Text(Self.sentence(at: line, words: words, agent: session.agent))
                        .font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                case .commands(let kind):
                    ForEach(Array((words.commands[line] ?? []).enumerated()), id: \.offset) { _, command in
                        Text(command).font(.callout.monospaced()).lineLimit(12).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    let targets = words.targets(of: kind, at: line, session: session)
                    if !targets.isEmpty {
                        Text(targets.map { "\($0.text.isEmpty ? "(from its input)" : $0.text) — \($0.place.label)" }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                case .edits:
                    EmptyView()
                }
                Text(words.times[line].map(Format.date) ?? "This record carries no time.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy") {
                let text = focus.kind == .endings ? (words.sentences[line] ?? "") : (words.commands[line] ?? []).joined(separator: "\n")
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            }
        }
        // Spelled out rather than merged: the sentence and the command are selectable texts, which `.combine` drops.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(session: session, focus: focus, line: line, words: words))
    }

    /// The agent's sentence at `line`; for a record read that carries none, that the agent wrote none — not that the
    /// record lost one, which is what a line no longer found may have done.
    nonisolated static func sentence(at line: Int, words: RecordWords, agent: AgentKind) -> String {
        if let said = words.sentences[line] { return said }
        return words.read.contains(line) ? "\(agent.displayName) wrote no words with this record." : "This record no longer carries a sentence."
    }

    nonisolated static func commandBadgeLabel(for agent: AgentKind) -> String {
        switch agent {
        case .codex: "command"
        case .antigravity: "run_command"
        default: "Bash"
        }
    }

    nonisolated static func commandSpokenLabel(for agent: AgentKind) -> String {
        switch agent {
        case .codex, .antigravity: "Command"
        default: "Bash"
        }
    }

    /// What VoiceOver reads for one record of the pane: who wrote it, what it said or asked to run, where, and when.
    nonisolated static func spoken(session: SessionRecord, focus: RecordFocus, line: Int, words: RecordWords) -> String {
        var parts: [String] = []
        switch focus.kind {
        case .endings:
            parts = [session.agent.displayName, sentence(at: line, words: words, agent: session.agent)]
        case .commands(let kind):
            parts = [commandSpokenLabel(for: session.agent)] + (words.commands[line] ?? [])
            let targets = words.targets(of: kind, at: line, session: session)
            if !targets.isEmpty {
                parts.append(targets.map { "\($0.text.isEmpty ? "(from its input)" : $0.text) — \($0.place.label)" }.joined(separator: " · "))
            }
        case .edits:
            break
        }
        parts.append(words.times[line].map(Format.date) ?? "This record carries no time.")
        return parts.joined(separator: ", ")
    }
}

// MARK: - The chips above the table

/// The three chips beside the project picker (RECORD_PLAN §4). One at a time: a second press clears it. Each states how
/// many sessions it would list under the other filters; a chip with none is dimmed, not hidden, so the list stays put.
struct SessionChipBar: View {
    @Binding var selection: SessionChip?
    let counts: [SessionChip: Int]
    /// The short words, for a header too narrow for the full ones (`SessionChip.shortTitle`).
    var compact = false
    var countsReady = true

    var body: some View {
        HStack(spacing: 6) {
            ForEach(SessionChip.allCases) { chip in
                let n = counts[chip] ?? 0
                let on = selection == chip
                let pillShape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                Button { selection = on ? nil : chip } label: {
                    HStack(spacing: 4) {
                        Text(compact ? chip.shortTitle : chip.title)
                            .foregroundStyle(on ? HerdwayTheme.accentText : Color.primary.opacity(0.84))
                        Text(countsReady ? n.formatted() : "—")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(on ? HerdwayTheme.accentText : Color.secondary)
                    }
                    .font(.caption.weight(on ? .semibold : .medium))
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .background(on ? HerdwayTheme.accent.opacity(0.12) : HerdwayTheme.surface, in: pillShape)
                    .overlay {
                        pillShape.strokeBorder(on ? HerdwayTheme.accent.opacity(0.45) : HerdwayTheme.border.opacity(0.85), lineWidth: 0.85)
                    }
                    .contentShape(pillShape)
                }
                .buttonStyle(.plain)
                .opacity(n == 0 && !on ? 0.58 : 1)
                .disabled(n == 0 && !on)
                .help(chip.help)
                .accessibilityLabel(countsReady ? "\(chip.title), \(Format.count(n, "session"))" : "\(chip.title), count updating")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .fixedSize()
    }
}

/// The exact list the table is cut to, from the Doctor's "Open those sessions", and the way out of it.
struct ExactListChip: View {
    let label: String
    let count: Int
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "list.bullet").font(.system(size: 11, weight: .semibold)).foregroundStyle(HerdwayTheme.accentText)
                    .accessibilityHidden(true)
                Text(label).font(.callout.weight(.semibold))
                Text(Format.count(count, "session")).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Button("Show every session", action: onClear).buttonStyle(.inlineLink).font(.caption)
            Spacer(minLength: 0)
        }
    }
}
