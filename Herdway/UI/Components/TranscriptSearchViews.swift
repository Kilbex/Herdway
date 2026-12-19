import SwiftUI

// MARK: - Find what was said (T83): the search as Sessions holds it
//
// `TranscriptSearch` reads files; this is what the screen keeps of it. One search at a time, owned by
// `SessionsView` and gone when it is closed — nothing here is written to disk, and nothing is on `AppModel`.

/// One search inside the transcripts of the listed sessions: what was asked, what has been read so far, and
/// whether the reading is still going.
///
/// A finding is kept per session, so the result is always "the listed sessions, joined with what was read":
/// narrowing the agent or the day filter drops rows without reading anything again, widening them reads only
/// the sessions that were not listed before, and a transcript that has grown since it was read is read again.
/// That is the rule that keeps a result from outliving the list it was made for.
@MainActor
final class TranscriptSearchController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case scanning
        case finished
        /// The person stopped it. What was read stands; the rest is counted as not searched until they continue.
        case stopped
    }

    @Published private(set) var query: TranscriptSearch.Query?
    @Published private(set) var phase: Phase = .idle
    /// Raised when findings land — at most ten times a second while a scan runs, so 3,700 files do not redraw
    /// the table 3,700 times. `findings` is read by whoever redraws.
    @Published private(set) var revision = 0

    private(set) var findings: [String: TranscriptSearch.Finding] = [:]
    /// One session's passages read again on selection, after the overall cap released them, at the size the
    /// transcript had then. One slot: it is the selected session's, and the next selection replaces it. A
    /// transcript that has grown since is read again: keyed by the session alone, the pane went on showing the
    /// passages of the shorter file under the longer file's count.
    private(set) var reread: (id: String, bytes: Int64, outcome: TranscriptSearch.Outcome, revision: String?)?

    let limits: TranscriptSearch.Limits
    typealias RereadSearch = @Sendable (String, AgentKind, TranscriptSearch.Query, TranscriptSearch.Limits,
                                      @Sendable () -> Bool) -> TranscriptSearch.Outcome
    private let rereadSearch: RereadSearch
    private var scope: [SessionRecord] = []
    private var task: Task<Void, Never>?
    private struct RereadKey: Equatable {
        let id: String
        let bytes: Int64
        let revision: String?
        let query: TranscriptSearch.Query
    }
    private var rereadTask: Task<Void, Never>?
    private var rereadingKey: RereadKey?
    /// Raised by everything that makes a running scan's findings unwanted; a finding from an older scan is dropped.
    private var generation = 0
    private var keptPassages = 0
    private var lastRevision = Date.distantPast
    private var revisionPending = false

    init(limits: TranscriptSearch.Limits = .standard,
         rereadSearch: @escaping RereadSearch = { path, agent, query, limits, cancelled in
             TranscriptSearch.search(path: path, agent: agent, query: query, limits: limits, isCancelled: cancelled)
         }) {
        self.limits = limits
        self.rereadSearch = rereadSearch
    }

    /// Leaving Sessions lets go of the search with the screen; its readers stop at their next block.
    deinit {
        task?.cancel()
        rereadTask?.cancel()
    }

    var isActive: Bool { query != nil }

    /// Starts `query` over `scope`. The same question again keeps what was already read.
    func start(_ query: TranscriptSearch.Query, scope: [SessionRecord]) {
        cancelScan()
        if self.query != query {
            cancelReread()
            findings = [:]
            keptPassages = 0
            reread = nil
        }
        self.query = query
        self.scope = scope
        run()
    }

    /// The list changed under a search — a filter, the spawned-run switch, a rescan. Reads what the new list
    /// holds that the old one did not; a search the person stopped stays stopped.
    func rescope(_ scope: [SessionRecord]) {
        guard isActive else { return }
        self.scope = scope
        if phase == .stopped { revision += 1; return }
        cancelScan()
        run()
    }

    /// Cancel: the readers stop at their next block, and every file already answered for keeps its answer.
    func stop() {
        guard phase == .scanning else { return }
        cancelScan()
        phase = .stopped
        revision += 1
    }

    func resume() {
        guard isActive, phase == .stopped else { return }
        run()
    }

    /// Ends the search and forgets it.
    func close() {
        cancelScan()
        cancelReread()
        query = nil
        findings = [:]
        reread = nil
        scope = []
        keptPassages = 0
        phase = .idle
        revision += 1
    }

    /// What was found in `record`'s transcript, when it has been read at the size the index now reports.
    func result(for record: SessionRecord) -> TranscriptSearch.SessionResult? {
        guard let finding = findings[record.id], finding.bytes == record.searchBytes, finding.revision == record.searchRevision,
              case .searched(let result) = finding.outcome else { return nil }
        return result
    }

    /// The passages to draw for `record`: the ones kept, or the ones read again; nil while that reading runs or
    /// when it could not read the file (`rereadFailure`).
    func passages(for record: SessionRecord) -> TranscriptSearch.SessionResult? {
        guard let result = result(for: record) else { return nil }
        guard result.passagesReleased else { return result }
        guard let reread = currentReread(for: record), case .searched(let fresh) = reread else { return nil }
        return fresh
    }

    /// Why `record`'s passages could not be read again — the file has gone, or cannot be read — so the pane can
    /// say so instead of waiting for a reading that has already ended.
    func rereadFailure(for record: SessionRecord) -> TranscriptSearch.NotSearched? {
        guard result(for: record)?.passagesReleased == true, let reread = currentReread(for: record),
              case .notSearched(let why) = reread else { return nil }
        return why
    }

    private func currentReread(for record: SessionRecord) -> TranscriptSearch.Outcome? {
        guard let reread, reread.id == record.id, reread.bytes == record.searchBytes, reread.revision == record.searchRevision else { return nil }
        return reread.outcome
    }

    /// A selection may move to a session whose passages were retained, so no replacement reader starts.
    func cancelReread(except selectedID: String? = nil) {
        guard let rereadingKey, rereadingKey.id != selectedID else { return }
        rereadTask?.cancel()
        rereadTask = nil
        self.rereadingKey = nil
    }

    /// Reads one session's passages again. Only needed for a session the overall cap took them from.
    func rereadPassages(for record: SessionRecord) {
        guard let query, let result = result(for: record), result.passagesReleased, currentReread(for: record) == nil else { return }
        let key = RereadKey(id: record.id, bytes: record.searchBytes, revision: record.searchRevision, query: query)
        if rereadingKey == key, rereadTask != nil { return }
        rereadTask?.cancel()
        rereadingKey = key
        let limits = limits, search = rereadSearch
        let path = record.transcriptPath, agent = record.agent, id = record.id, bytes = record.searchBytes
        let sourceRevision = record.searchRevision
        rereadTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                search(path, agent, query, limits) { Task.isCancelled }
            }
            let outcome = await withTaskCancellationHandler(operation: { await worker.value },
                                                            onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self, self.rereadingKey == key, self.query == query, outcome != .cancelled else { return }
            self.rereadingKey = nil
            self.rereadTask = nil
            self.reread = (id, bytes, outcome, sourceRevision)
            self.revision += 1
        }
    }

    /// Returns once the scan that is running, if any, has ended. For tests.
    func settled() async {
        await task?.value
        await rereadTask?.value
    }

    private func cancelScan() {
        generation += 1
        task?.cancel()
        task = nil
    }

    private func run() {
        guard let query else { return }
        let targets = TranscriptSearch.pending(in: scope, findings: findings)
        guard !targets.isEmpty else {
            phase = .finished
            revision += 1
            return
        }
        phase = .scanning
        revision += 1
        let generation = generation
        let stream = TranscriptSearch.scan(targets, query: query, limits: limits)
        task = Task { [weak self] in
            for await finding in stream {
                guard let self, self.generation == generation else { return }
                self.land(finding)
            }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.phase = .finished
            self.revision += 1
        }
    }

    private func land(_ finding: TranscriptSearch.Finding) {
        var finding = finding
        if case .searched(let earlier)? = findings[finding.id]?.outcome { keptPassages -= earlier.passages.count }
        if case .searched(var result) = finding.outcome {
            // Past the overall cap a session keeps its count and gives its passages back; see `rereadPassages`.
            if !result.passages.isEmpty, keptPassages + result.passages.count > limits.passagesOverall {
                result.passages = []
                result.passagesReleased = true
                finding.outcome = .searched(result)
            }
            keptPassages += result.passages.count
        }
        findings[finding.id] = finding
        // The first result of a burst is drawn at once; the rest of the burst a tenth of a second later.
        if Date().timeIntervalSince(lastRevision) >= 0.1 {
            lastRevision = Date()
            revision += 1
        } else if !revisionPending {
            revisionPending = true
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let self else { return }
                self.revisionPending = false
                self.lastRevision = Date()
                self.revision += 1
            }
        }
    }
}

// MARK: - The sentences

/// The search's own copy, apart from its views, as `SessionCoverageCopy` is — so every state's sentence can be
/// asserted, and above all the one that must never be said: that nobody mentioned the words, while something
/// went unread.
enum TranscriptSearchCopy {
    static let action = "Search inside transcripts"
    static let toolsSwitch = "Include tool calls and output"
    /// The same switch where the strip is short of room.
    static let toolsSwitchShort = "Tool calls too"
    /// Where the table would be while the first transcripts are read.
    static let searching = "Searching inside transcripts…"
    static let toolsSwitchHelp = "Off: what you typed and what the agent replied. On: also the tools the agent called, what it passed them and what they returned."

    private static func counted(_ n: Int, _ noun: String) -> String { "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")" }
    private static func quoted(_ query: TranscriptSearch.Query) -> String { "“\(query.text)”" }

    /// Beside the button, before anything has been read: what would be searched for, and where.
    static func offer(_ query: TranscriptSearch.Query, listed: Int) -> String {
        "for \(quoted(query)) in what you and the agents said · \(counted(listed, "listed session")) · or press Return"
    }

    /// "Searched 212 of 640 transcripts…"
    static func progress(_ s: TranscriptSearch.Summary) -> String {
        "Searched \(s.answered.formatted()) of \(counted(s.transcripts, "transcript"))…"
    }

    /// "42 passages in 7 sessions", or nil while there are none.
    static func matches(_ s: TranscriptSearch.Summary) -> String? {
        guard s.sessionsMatched > 0 else { return nil }
        return "\(counted(s.passages, "passage")) in \(counted(s.sessionsMatched, "session"))"
    }

    /// "searched 640 transcripts (2.1 GB)"
    static func coverage(_ s: TranscriptSearch.Summary) -> String {
        "searched \(counted(s.searched, "transcript")) (\(Format.bytes(s.searchedBytes)))"
    }

    // The reader can finish before SessionListPresentation publishes the last batch of findings.
    // Report the progress in the displayed summary until its final counts arrive.
    private static func displayPhase(_ s: TranscriptSearch.Summary, _ phase: TranscriptSearchController.Phase) -> TranscriptSearchController.Phase {
        phase == .finished && s.pending > 0 ? .scanning : phase
    }

    /// The first thing the strip says once a search has ended.
    ///
    /// With no match, "nothing mentions it" is only said when everything listed was read. Otherwise the sentence
    /// is about what was read: the words may be in a database-backed session, an unreadable file or a hidden run.
    static func headline(_ s: TranscriptSearch.Summary, query: TranscriptSearch.Query, phase: TranscriptSearchController.Phase) -> String {
        switch displayPhase(s, phase) {
        case .idle: return ""
        case .scanning:
            return progress(s) + (matches(s).map { " · \($0) so far" } ?? "")
        case .stopped:
            return "Stopped after \(s.answered.formatted()) of \(counted(s.transcripts, "transcript")) · " + (matches(s) ?? "no match so far")
        case .finished:
            if let matches = matches(s) { return matches }
            if s.searched == 0 { return "Nothing could be searched for \(quoted(query))" }
            guard s.coveredEverything else {
                return "No match for \(quoted(query)) in the \(counted(s.searched, "transcript")) searched (\(Format.bytes(s.searchedBytes)))"
            }
            return "No \(query.includeTools ? "prompt, reply or tool record" : "prompt or reply") in the listed sessions mentions \(quoted(query))"
        }
    }

    /// What follows the headline: how much was read, and — in the caution tone — what was not.
    static func coverageTail(_ s: TranscriptSearch.Summary, phase: TranscriptSearchController.Phase) -> String? {
        guard displayPhase(s, phase) == .finished, s.searched > 0 else { return nil }
        // The careful no-match sentence already carries the count.
        if s.sessionsMatched == 0, !s.coveredEverything { return nil }
        return coverage(s)
    }

    /// "12 not searched", "1,388 spawned runs hidden" — nil when a finished search read everything listed.
    static func gaps(_ s: TranscriptSearch.Summary, phase: TranscriptSearchController.Phase) -> String? {
        guard displayPhase(s, phase) == .finished || phase == .stopped else { return nil }
        var parts: [String] = []
        let unread = s.notSearched + (phase == .stopped ? s.pending : 0)
        if unread > 0 { parts.append("\(unread.formatted()) not searched") }
        if s.hiddenRuns > 0 { parts.append("\(counted(s.hiddenRuns, "spawned run")) hidden") }
        if s.oversizeRecords > 0 { parts.append("\(counted(s.oversizeRecords, "transcript")) read in part") }
        if s.unavailableRecords > 0 { parts.append("\(counted(s.unavailableRecords, "conversation record")) unavailable") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Under the headline where the table would be, when the search has no row to list.
    static func emptyDetail(_ s: TranscriptSearch.Summary, query: TranscriptSearch.Query, phase: TranscriptSearchController.Phase) -> String {
        switch displayPhase(s, phase) {
        case .idle: return ""
        case .scanning: return "Sessions appear here as passages are found."
        case .stopped, .finished:
            var sentences: [String] = []
            // Only where the headline above it has not already said how much was read.
            if let tail = coverageTail(s, phase: phase) { sentences.append("Herdway \(tail).") }
            if let gaps = gaps(s, phase: phase) {
                sentences.append(gaps.prefix(1).uppercased() + gaps.dropFirst() + " — the ⓘ above says which, and why.")
            }
            if !query.includeTools { sentences.append("Tool calls and their output were not part of this search.") }
            return sentences.joined(separator: " ")
        }
    }

    /// Behind the ⓘ: which were not searched and why, one sentence each, then what a search reads at all.
    static func explanation(_ s: TranscriptSearch.Summary, query: TranscriptSearch.Query, phase: TranscriptSearchController.Phase,
                            limits: TranscriptSearch.Limits = .standard) -> [String] {
        var lines: [String] = []
        for agent in AgentKind.allCases {
            guard let n = s.database[agent], n > 0 else { continue }
            lines.append("\(counted(n, "\(agent.displayName) session")) \(n == 1 ? "is" : "are") kept in \(agent.displayName)’s database rather than in a transcript file. Herdway does not search inside it.")
        }
        if s.missing > 0 { lines.append("\(counted(s.missing, "transcript")) \(s.missing == 1 ? "is" : "are") no longer on disk — deleted or moved since Herdway last scanned.") }
        if s.unreadable > 0 { lines.append("\(counted(s.unreadable, "transcript")) could not be read.") }
        if s.noTranscript > 0 { lines.append("\(counted(s.noTranscript, "Antigravity conversation")) \(s.noTranscript == 1 ? "has" : "have") no plain-text transcript beside \(s.noTranscript == 1 ? "it" : "them"), which Antigravity did not write for older conversations, and \(s.noTranscript == 1 ? "was" : "were") not searched.") }
        if s.oversizeRecords > 0 { lines.append("\(counted(s.oversizeRecords, "transcript")) \(s.oversizeRecords == 1 ? "holds" : "hold") a record over \(Format.bytes(Int64(limits.maxLineBytes))); that record was skipped and the rest was searched.") }
        if s.unavailableRecords > 0 { lines.append("\(counted(s.unavailableRecords, "conversation record")) could not be searched because the stored message was missing, malformed or too large to read. The remaining messages were searched.") }
        if phase == .stopped, s.pending > 0 { lines.append("\(counted(s.pending, "transcript")) had not been reached when you stopped the search.") }
        if s.hiddenRuns > 0 { lines.append("\(counted(s.hiddenRuns, "spawned run")) \(s.hiddenRuns == 1 ? "is" : "are") hidden by Hide spawned runs, so \(s.hiddenRuns == 1 ? "it was" : "they were") not listed and not searched. Show spawned runs to search \(s.hiddenRuns == 1 ? "it" : "them") too.") }
        if s.released > 0 { lines.append("Passages are kept for the first \(limits.passagesOverall.formatted()) found. \(counted(s.released, "session")) beyond that \(s.released == 1 ? "shows its" : "show their") count, and \(s.released == 1 ? "its" : "their") passages are read again when you select \(s.released == 1 ? "it" : "them").") }
        lines.append(query.includeTools
            ? "Searched: what you typed, what the agent replied, the tools it called with what they returned, and what one agent sent another."
            : "Searched: what you typed and what the agent replied. Tool calls, their output and what one agent sent another are behind the switch.")
        lines.append("Not searched: the agent’s thinking, system prompts, and context the agent added on its own. A passage is one prompt, reply or tool record that holds the words; upper and lower case are the same.")
        lines.append("Nothing is indexed or copied. Herdway reads the transcripts when you ask and forgets the passages when you close the search.")
        return lines
    }

    /// Who said it. A spawned run was prompted by the session that spawned it, not by the person.
    static func speaker(_ speaker: TranscriptSearch.Speaker, agent: AgentKind, isChild: Bool) -> String {
        switch speaker {
        case .you: isChild ? "Prompt" : "You"
        case .agent: agent.displayName
        case .toolCall(let name): "Tool call · \(name)"
        case .toolOutput(let name): name.map { "Tool output · \($0)" } ?? "Tool output"
        }
    }

    private static func kind(_ speaker: TranscriptSearch.Speaker) -> String {
        switch speaker {
        case .you: "prompt"
        case .agent: "reply"
        case .toolCall: "tool call"
        case .toolOutput: "tool output"
        }
    }

    /// Under a passage: when, and how many more times the words appear in the same message.
    static func caption(_ passage: TranscriptSearch.Passage, now: Date = Date(), calendar: Calendar = .current,
                        limits: TranscriptSearch.Limits = .standard) -> String {
        let when = passage.at.map { Format.shortDate($0, now: now, calendar: calendar) } ?? "time not recorded"
        guard passage.occurrences > 1 else { return when }
        let count = passage.occurrences >= limits.occurrencesPerMessage ? "\(limits.occurrencesPerMessage - 1)+" : "\(passage.occurrences)"
        return "\(when) · \(count) matches in this \(kind(passage.speaker))"
    }

    /// "12 passages", or "first 20 of 57 passages" where the session's cap was reached.
    static func passageCount(shown: Int, total: Int) -> String {
        shown < total ? "first \(shown.formatted()) of \(counted(total, "passage"))" : counted(total, "passage")
    }

    /// A session whose passages were let go by the overall cap and whose file could not be read for them again.
    static func rereadFailed(_ why: TranscriptSearch.NotSearched) -> String {
        switch why {
        case .missing: "This session’s transcript is no longer on disk, so its passages cannot be shown."
        case .unreadable: "This session’s transcript could not be read again, so its passages cannot be shown."
        case .noTranscript: "Antigravity kept no plain-text transcript for this conversation, so its passages cannot be shown."
        case .database: "This session is kept in a database Herdway does not search."
        }
    }

    /// Under the last passage a capped session shows: that there are more, and how to get at them.
    static func capNote(shown: Int, total: Int) -> String {
        "These are the first \(shown.formatted()) of \(counted(total, "passage")) in this session, oldest first. A longer phrase finds fewer; Reveal in Finder opens the whole transcript."
    }

    /// The chip in a table row.
    static func rowBadge(_ total: Int) -> String { total.formatted() }
    static func rowBadgeHelp(_ total: Int) -> String { "\(counted(total, "passage")) in this session’s transcript" }

    /// The whole passage as VoiceOver reads it and as Copy puts it on the pasteboard.
    static func spoken(_ passage: TranscriptSearch.Passage, agent: AgentKind, isChild: Bool, now: Date = Date()) -> String {
        "\(speaker(passage.speaker, agent: agent, isChild: isChild)), \(caption(passage, now: now)): \(passage.snippet.text)"
    }
}

// MARK: - The strip

/// One line under the day chip: the offer while only the instant filter is on, then the search's progress, then
/// what it found and what it covered. The same caption grammar as `SessionCoverageStripView` beneath it, and the
/// same chip-with-a-way-out as `ActivityDayChip` above.
struct TranscriptSearchStrip: View {
    let query: TranscriptSearch.Query
    let phase: TranscriptSearchController.Phase
    let summary: TranscriptSearch.Summary
    /// Sessions the table would list for the search to read, for the offer's sentence.
    var listed = 0
    @Binding var includeTools: Bool
    var limits = TranscriptSearch.Limits.standard
    var onSearch: () -> Void = {}
    var onStop: () -> Void = {}
    var onResume: () -> Void = {}
    var onClose: () -> Void = {}

    @State private var showingExplanation = false

    var body: some View {
        // One line at every width the pane has. Where the whole sentence and the switch's full name do not fit
        // — a stopped search at the 867 pt pane of the narrowest window — the switch gives up a word first,
        // because the sentence is the one that says what was not read.
        ViewThatFits(in: .horizontal) {
            line(switchTitle: TranscriptSearchCopy.toolsSwitch)
            line(switchTitle: TranscriptSearchCopy.toolsSwitchShort)
        }
        .accessibilityElement(children: .contain)
    }

    private func line(switchTitle: String) -> some View {
        HStack(spacing: 10) {
            if phase == .idle { offer } else { active }
            Spacer(minLength: 8)
            Toggle(switchTitle, isOn: $includeTools)
                .toggleStyle(.checkbox).controlSize(.small).font(.caption)
                .fixedSize()
                .help(TranscriptSearchCopy.toolsSwitchHelp)
                .accessibilityLabel(TranscriptSearchCopy.toolsSwitch)
        }
    }

    @ViewBuilder private var offer: some View {
        Image(systemName: "text.magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(HerdwayTheme.accentText)
            .accessibilityHidden(true)
        Button(TranscriptSearchCopy.action, action: onSearch)
            .buttonStyle(.inlineLink).font(.callout.weight(.medium)).fixedSize()
            .accessibilityLabel("\(TranscriptSearchCopy.action) for \(query.text)")
        Text(TranscriptSearchCopy.offer(query, listed: listed)).font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.tail)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var active: some View {
        HStack(spacing: 6) {
            Image(systemName: "text.magnifyingglass").font(.system(size: 11, weight: .semibold)).foregroundStyle(HerdwayTheme.accentText)
                .accessibilityHidden(true)
            Text("“\(query.text)”").font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 220)
                .accessibilityLabel("Searching inside transcripts for \(query.text)")
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 12, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("End the conversation search and return to matching titles")
            .accessibilityLabel("End the transcript search")
        }
        .padding(.leading, 10).padding(.trailing, 5).padding(.vertical, 3)
        .background(Color.accentColor.opacity(0.11), in: Capsule())
        .overlay { Capsule().strokeBorder(Color.accentColor.opacity(0.35)) }
        .fixedSize()

        if phase == .scanning {
            // A determinate bar: it moves because files were read, and stands still under Reduce Motion like any
            // other value. No spinner.
            ProgressView(value: Double(summary.answered), total: Double(max(summary.transcripts, 1)))
                .progressViewStyle(.linear).controlSize(.small).frame(width: 80)
                .accessibilityLabel("Transcripts searched")
                .accessibilityValue("\(summary.answered) of \(summary.transcripts)")
        }
        Text(TranscriptSearchCopy.headline(summary, query: query, phase: phase))
            .font(.callout).foregroundStyle(phase == .scanning ? .secondary : .primary)
            .lineLimit(1).truncationMode(.tail).layoutPriority(1)
            .monospacedDigit()
        if let tail = TranscriptSearchCopy.coverageTail(summary, phase: phase) {
            Text("· " + tail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        if let gaps = TranscriptSearchCopy.gaps(summary, phase: phase) {
            Text("· " + gaps).font(.caption).foregroundStyle(.caution).lineLimit(1)
        }
        if phase != .scanning {
            Button { showingExplanation.toggle() } label: {
                Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("What was searched, and what was not")
            .accessibilityLabel("What was searched, and what was not")
            .popover(isPresented: $showingExplanation, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("What this search read").font(.headline)
                    ForEach(TranscriptSearchCopy.explanation(summary, query: query, phase: phase, limits: limits), id: \.self) {
                        Text($0).font(.callout)
                    }
                }
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(18).frame(width: 400)
            }
        }
        switch phase {
        case .scanning:
            Button("Cancel", action: onStop).controlSize(.small)
                .help("Stop reading. What has been found stays.")
                .accessibilityLabel("Cancel the transcript search")
        case .stopped:
            Button("Continue", action: onResume).controlSize(.small)
                .help("Read the transcripts that were not reached")
                .accessibilityLabel("Continue the transcript search")
        case .idle, .finished:
            EmptyView()
        }
    }
}

// MARK: - The passages

/// Who a passage belongs to, at the size of `AgentBadge`.
struct PassageSpeakerBadge: View {
    let speaker: TranscriptSearch.Speaker
    let agent: AgentKind
    let isChild: Bool

    var body: some View {
        let tint: Color = switch speaker {
        case .you: .accentColor
        case .agent: agent.tint
        case .toolCall, .toolOutput: .violet
        }
        Text(TranscriptSearchCopy.speaker(speaker, agent: agent, isChild: isChild))
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.primary.opacity(0.84))
            .lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(0.24), lineWidth: 0.75) }
    }
}

/// The matching passages of one session, under the table: who said it, when, and the words around the match.
///
/// The pane the timeline otherwise has, so reading what was said needs neither the inspector nor another window.
/// A passage is selectable text, and copies whole from its menu.
struct SessionPassagesPane: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    let query: TranscriptSearch.Query
    /// Nil while a session whose passages the overall cap released is being read again.
    let result: TranscriptSearch.SessionResult?
    /// The session's true count, which a released or capped result does not show all of.
    let total: Int
    /// Set when that reading found the file gone or unreadable: then there is nothing to wait for.
    var unreadable: TranscriptSearch.NotSearched? = nil
    var onClose: (() -> Void)? = nil
    var now = Date()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            if let result {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(result.passages) { passage in
                            row(passage)
                            Divider()
                        }
                        if result.passages.count < total {
                            Text(TranscriptSearchCopy.capNote(shown: result.passages.count, total: total))
                                .font(.caption).foregroundStyle(.secondary).padding(.vertical, 8)
                        }
                    }
                    .padding(.trailing, 6)
                }
            } else if let unreadable {
                VStack(spacing: 8) {
                    Text(TranscriptSearchCopy.rereadFailed(unreadable)).font(.callout)
                    Text("When the search read it, it held \(TranscriptSearchCopy.passageCount(shown: total, total: total)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).frame(height: 160)
            } else {
                VStack(spacing: 8) {
                    ProgressView("Reading this session’s passages…")
                    Text("The search kept the first \(TranscriptSearch.Limits.standard.passagesOverall.formatted()) passages it found, so this session’s are read again now.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).frame(height: 160)
            }
        }
        .pageGutter().padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text(session.title.isEmpty ? "(untitled)" : session.title)
                .font(.system(size: 15, weight: .semibold)).tracking(-0.2).lineLimit(1)
            AgentBadge(agent: session.agent)
            Text(TranscriptSearchCopy.passageCount(shown: result?.passages.count ?? total, total: total) + " with “\(query.text)”")
                .font(.herdwayMono).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            SessionContinueButton(session: session, prominent: true)
            SessionResumeButton(session: session)
            if let file = DiskLocation.transcript(of: session) {
                RevealInFinderButton(location: file, compact: true) { SessionFinderMenu(session: session) }
            }
            if let onClose { SessionDetailCloseButton(close: onClose) }
        }
        .lineLimit(1)
    }

    private func row(_ passage: TranscriptSearch.Passage) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            PassageSpeakerBadge(speaker: passage.speaker, agent: session.agent, isChild: session.isChild)
                .frame(width: 132, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.emphasised(passage.snippet))
                    .font(.callout).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(TranscriptSearchCopy.caption(passage, now: now)).font(.caption).foregroundStyle(.secondary)
                    .help(passage.at.map(Format.date) ?? "This record carries no time.")
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Copy Passage") { Self.copy(passage.snippet.text) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(TranscriptSearchCopy.spoken(passage, agent: session.agent, isChild: session.isChild, now: now))
    }

    /// The snippet with the match set apart: heavier, and on a wash of the accent, so it does not rest on
    /// colour alone.
    nonisolated static func emphasised(_ snippet: TranscriptSearch.Snippet) -> AttributedString {
        var out = AttributedString((snippet.clippedStart ? "…" : "") + snippet.before)
        var match = AttributedString(snippet.match)
        match.font = .callout.weight(.bold)
        match.backgroundColor = Color.accentColor.opacity(0.22)
        out += match
        out += AttributedString(snippet.after + (snippet.clippedEnd ? "…" : ""))
        return out
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
