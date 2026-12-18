import SwiftUI

// MARK: - What it changed, and what git says now (HANDOFF_PLAN T98, T99)
//
// The Sessions table's Files cell, the inspector's Changed block and the pane a row's Show in conversation opens. What
// they show comes from three places, each said as its own: the index, which keeps how often and by how many lines the
// agent's edit tools changed each file; git, asked read-only and stamped with the time it answered; and the transcript
// itself, read when a row is opened for the change's own words, which the index never holds.

/// The Sessions table's Files cell: how many files the session's edit tools changed — with its spawned runs' when the
/// table hides them — empty for none, "—" where the record was not read.
struct FilesCell: View {
    let session: SessionRecord
    let inTree: Bool

    var body: some View {
        let cell = HandoffCopy.filesCell(session, inTree: inTree)
        // A space rather than nothing, so the cell keeps its element and VoiceOver its words.
        Text(cell.text.isEmpty ? " " : cell.text).font(.callout.monospacedDigit()).lineLimit(1)
            .foregroundStyle(cell.text == "—" ? Color.secondary : Color.primary)
            .help(cell.help ?? "")
            .accessibilityLabel(cell.spoken)
    }
}

/// Changed: the files this session's edit tools changed, most lines first, each with git's word and its time.
struct ChangedSection: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var onShow: (RecordFocus) -> Void

    /// Rows before "and N more".
    static let rowLimit = 50

    /// The session's files with its runs' folded in, kept while the index it was built from stands: the inspector is
    /// redrawn on every published change, and the fold walks every record.
    @State private var memo = Memo()
    private final class Memo {
        var key: String?
        var changed: (files: [ChangedFile], unreadRuns: Int, unplacedEdits: Int, beyondCap: Int, incomplete: Bool)?
    }
    private var changed: (files: [ChangedFile], unreadRuns: Int, unplacedEdits: Int, beyondCap: Int, incomplete: Bool)? {
        // The environment can publish a new revision before the inspector receives its updated session value.
        // Include that value's own read state so an early render cannot cache “not read” for the loaded record.
        let key = "\(session.id)|\(session.transcriptBytes)|\(session.transcriptFullyParsed)|\(session.detailsReadAt?.timeIntervalSince1970 ?? 0)|\(model.sessions.indexedAt?.timeIntervalSince1970 ?? 0)|\(model.sessionIndexRevision)|\(model.sessions.sessions.count)"
        if memo.key != key {
            memo.key = key
            memo.changed = model.changedFiles(of: session)
        }
        return memo.changed
    }

    var body: some View {
        if let changed, !changed.files.isEmpty || changed.unplacedEdits > 0 || changed.unreadRuns > 0 {
            let files = changed.files
            let spawned = files.filter { !$0.sources.contains(session.id) && $0.tally.wasChanged }.count
            Section {
                VStack(alignment: .leading, spacing: 3) {
                    Text(HandoffCopy.changedHeader(files, agent: session.agent, beyondCap: changed.beyondCap,
                                                   unplaced: changed.unplacedEdits, incomplete: changed.incomplete))
                        .font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    if let own = HandoffCopy.vendorLines(session) {
                        Text(own).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let runs = HandoffCopy.runsNote(spawnedFiles: spawned, unreadRuns: changed.unreadRuns) {
                        Text(runs).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let unplaced = HandoffCopy.unplacedEdits(changed.unplacedEdits) {
                        Text(unplaced).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    // Said once, not on every row: why git has no word at all.
                    if let why = model.git.unavailable {
                        Text(HandoffCopy.reason(why).prefix(1).uppercased() + HandoffCopy.reason(why).dropFirst() + ".")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                ForEach(files.prefix(Self.rowLimit)) { file in
                    ChangedRow(session: session, file: file, git: model.git.unavailable == nil ? model.git.state(of: file.path, tally: file.tally) : nil,
                               onShow: onShow)
                }
                if files.count > Self.rowLimit {
                    Text(HandoffCopy.moreRows(files.count - Self.rowLimit)).font(.caption).foregroundStyle(.secondary)
                }
                if model.git.unavailable == nil, files.contains(where: { $0.tally.wasChanged && $0.tally.place.isCheckedWithGit }) {
                    HStack(spacing: 8) {
                        Button { Task { await model.checkGit(for: session) } } label: { Label("Check again", systemImage: "arrow.clockwise") }
                            .buttonStyle(.inlineLink).font(.caption)
                            .disabled(model.gitChecksInFlight.contains(session.id))
                            .help("Ask git again about these files, read-only. Herdway changes nothing in git.")
                        if model.gitChecksInFlight.contains(session.id) { ProgressView().controlSize(.mini) }
                    }
                }
            } header: {
                SectionHeaderWithNote(title: "Changed", note: ScreenNote.changedBlock)
            }
            // An answer older than five minutes, or none yet — a session older than a scan's 30 days — is asked for as
            // the block opens. Nothing else here starts a process.
            .task(id: "\(session.id)|\(session.transcriptBytes)") {
                if model.gitIsStale(for: files) { await model.checkGit(for: session) }
            }
        } else if session.editsAreRead, session.fileEdits == nil || session.fileEditsUnread == true {
            Section("Changed") {
                Text(HandoffCopy.notReadReason(session)).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// One file of the Changed block.
private struct ChangedRow: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    let file: ChangedFile
    /// Git's word and when it was read; nil when git was not asked at all, which the block says once.
    let git: (state: GitFileState, at: Date?)?
    var onShow: (RecordFocus) -> Void

    var body: some View {
        let path = HandoffCopy.displayPath(file.path, project: session.projectPath)
        let detail = ([HandoffCopy.kind(file.tally)] + [HandoffCopy.lines(file.tally)].compactMap { $0 } + HandoffCopy.notes(file.tally, agent: session.agent))
            .joined(separator: " · ")
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(path).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let git, file.tally.wasChanged {
                    Text(HandoffCopy.wordWithTime(git.state, at: git.at, agent: session.agent, memory: file.tally.memory > 0))
                        .font(.caption)
                        .foregroundStyle(git.state.isUncommitted ? Color.primary : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(([file.path] + [HandoffCopy.rowHelp(file.tally, agent: session.agent)].filter { !$0.isEmpty }).joined(separator: "\n"))
            // One element: path, kind, lines, git's word, its time — in that order.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(git.map { HandoffCopy.rowSpoken(file, project: session.projectPath, agent: session.agent, git: $0) }
                                ?? ([path, detail].joined(separator: ", ")))
            Spacer(minLength: 4)
            Button { model.reveal(DiskLocation(kind: .item, path: file.path)) } label: { Image(systemName: FinderGlyph.finder) }
                .buttonStyle(.plain).foregroundStyle(HerdwayTheme.accentText)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal \(path) in Finder")
            if RecordFocus.canShowEdits(session) {
                Button {
                    onShow(RecordFocus(sessionID: session.id, kind: .edits(path: file.path, sources: file.sources), title: path, records: []))
                } label: { Image(systemName: "text.bubble") }
                    .buttonStyle(.plain).foregroundStyle(HerdwayTheme.accentText)
                    .help("Show in conversation")
                    .accessibilityLabel("Show the changes to \(path) in conversation")
            }
        }
        .padding(.vertical, 1)
    }
}

// MARK: - Show in conversation, for a file

/// Every recorded change to one file, under the table: the tool call's own words and the agent's confirmation, read
/// from the transcript now.
struct SessionEditsPane: View {
    let session: SessionRecord
    let path: String
    /// The session's and its runs' records whose transcripts hold a change to the file.
    let sources: [SessionRecord]
    var onClose: () -> Void
    @State private var loaded: EditRecords.Loaded?
    private struct ReadKey: Hashable {
        let path: String
        let sources: [RecordWords.ReadKey]
    }

    var body: some View {
        let display = HandoffCopy.displayPath(path, project: session.projectPath)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text(display).font(.headline.monospaced()).lineLimit(1).truncationMode(.middle)
                AgentBadge(agent: session.agent)
                if let loaded {
                    Text(HandoffCopy.editsPaneCount(loaded)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                RevealInFinderButton(location: DiskLocation(kind: .item, path: path), compact: true)
                SessionDetailCloseButton(close: onClose)
            }
            if let loaded {
                if loaded.records.isEmpty {
                    Text(HandoffCopy.editsPaneEmpty(loaded)).font(.callout).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(loaded.records) { record in
                                row(record)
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
        .task(id: ReadKey(path: path, sources: sources.map { RecordWords.ReadKey(session: $0, positions: []) })) {
            let path = path, sources = sources
            loaded = nil
            let worker = Task.detached(priority: .userInitiated) { EditRecords.load(path: path, sessions: sources) }
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled else { return }
            loaded = result
        }
    }

    @ViewBuilder
    private func row(_ record: EditRecord) -> some View {
        let isRun = record.source != session.id
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            PassageSpeakerBadge(speaker: .toolCall(record.tool), agent: session.agent, isChild: isRun).frame(width: 132, alignment: .leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(HandoffCopy.editRecordTitle(record)).font(.callout.weight(.medium))
                if let before = record.before {
                    Text(HandoffCopy.editBeforeLabel(record)).font(.caption).foregroundStyle(.secondary)
                    Text(before).font(.caption.monospaced()).lineLimit(12).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let after = record.after {
                    Text(HandoffCopy.editAfterLabel(record)).font(.caption).foregroundStyle(.secondary)
                    Text(after).font(.caption.monospaced()).lineLimit(12).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let fields = HandoffCopy.editRecordFields(record, agent: session.agent) {
                    Text(fields).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let said = record.said {
                    Text(RecordCopy.agentWords(said, agent: session.agent)).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(6).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if record.cut { Text(HandoffCopy.editCut).font(.caption2).foregroundStyle(.secondary) }
                Text(record.at.map(Format.date) ?? "This record carries no time.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString([record.before, record.after].compactMap { $0 }.joined(separator: "\n"), forType: .string)
            }
        }
        // Spelled out rather than merged: the texts are selectable, which `.combine` drops.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HandoffCopy.editRecordSpoken(record, agent: session.agent, isRun: isRun))
    }
}

// MARK: - Projects

/// One project's line: how many files its agents changed in 30 days, and how many are still uncommitted — a way into
/// Sessions when some are.
struct ProjectChangedLine: View {
    @EnvironmentObject private var model: AppModel
    let project: ProjectRecord

    var body: some View {
        if let facts = model.editFacts.projects[project.path], let line = HandoffCopy.projectLine(facts) {
            HStack(spacing: 8) {
                Label(line, systemImage: "doc.badge.gearshape").font(.caption).foregroundStyle(.secondary)
                    .noteHelp(ScreenNote.projectChanged(facts, project: project.path))
                if !facts.uncommittedSessions.isEmpty {
                    Button("Open those sessions") {
                        model.openSessions(chip: nil, sessionIDs: facts.uncommittedSessions, label: "Edits uncommitted in \(project.name)", source: "Projects")
                    }
                    .buttonStyle(.inlineLink).font(.caption)
                    .help("Lists the sessions with a changed file still modified or untracked here. " + HandoffCopy.uncommittedChipHelp)
                }
            }
        }
    }
}

// MARK: - The handoff note (HANDOFF_PLAN T101)

/// Copy a handoff note, beside Resume in a session's details. Drawn for every session and disabled with its reason
/// where no note can be written, so the way to one does not come and go with the agent.
struct HandoffNoteButton: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var compact = false
    var labelOverride: String? = nil
    var accessibilityLabelOverride: String? = nil
    @State private var copyingSessionID: String?
    @State private var copyTask: Task<Void, Never>?
    @State private var copyToken = UUID()

    var body: some View {
        let unavailable = HandoffNote.available(session)
        let copying = copyingSessionID == session.id
        let buttonTitle = copying ? "Reading records…" : (labelOverride ?? HandoffNote.title)
        HStack(spacing: 8) {
            if !compact {
                Text(unavailable ?? "For your next session: this one's own words and records, nothing generated.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
            Button {
                copyTask?.cancel()
                let target = session
                let targetID = target.id
                let token = UUID()
                copyToken = token
                copyingSessionID = targetID
                copyTask = Task {
                    await model.copyHandoffNote(for: target)
                    if copyToken == token {
                        copyingSessionID = nil
                        copyTask = nil
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if copying { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "doc.on.clipboard") }
                    Text(buttonTitle)
                }
            }
                .controlSize(.small)
                .disabled(unavailable != nil || copying)
                .help(HandoffNote.help(session))
                .accessibilityLabel(accessibilityLabelOverride ?? buttonTitle)
        }
        .onChange(of: session.id) {
            copyTask?.cancel()
            copyTask = nil
            copyToken = UUID()
            copyingSessionID = nil
        }
        .onDisappear {
            copyTask?.cancel()
            copyTask = nil
            copyToken = UUID()
            copyingSessionID = nil
        }
    }
}
