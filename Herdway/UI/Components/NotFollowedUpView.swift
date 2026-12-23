import MemoPierKit
import MemoPierWire
import SwiftUI

/// The quotation lives only in the visible view. No transcript content enters the index or exports.
struct LastReplyView: View {
    private enum ReplyState: Equatable { case quoted(String), unavailable }
    let session: SessionRecord
    var limit = 140
    @State private var loaded: (key: String, state: ReplyState)?

    private var taskKey: String {
        session.id + ":" + String(session.endedAt?.timeIntervalSince1970 ?? 0) + ":" + String(limit)
    }

    var body: some View {
        let state = loaded?.key == taskKey ? loaded?.state : nil
        let display: String = switch state {
        case .quoted(let text): "“" + text + "”"
        case .unavailable: "Last reply not readable."
        case nil: "Reading last reply…"
        }
        Text(display)
            .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            .task(id: taskKey) {
                let key = taskKey, record = session, bound = limit
                let worker = Task.detached(priority: .utility) { () -> ReplyState in
                    var readable = record
                    if record.agent != .antigravity, let path = HandoffGatherer.transcript(record.transcriptPath) { readable.transcriptPath = path }
                    guard let reply = LastWordsReader.read(readable).reply?.text else { return .unavailable }
                    let safe = TextSafety.redactQuoted(reply).text
                    let text = bound <= Self.shortQuoteLimit ? Self.excerpt(safe, limit: bound) : String(safe.prefix(bound))
                    return .quoted(text)
                }
                let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { loaded = (key, result) }
            }
    }

    /// Quotes up to this long are read on a card, as one line of prose; longer ones are the full reply, as written.
    nonisolated static let shortQuoteLimit = 300

    /// A reply's opening as a sentence a card can carry. The first 140 characters of the reply were quoted as
    /// they stood, so a report that opened "All test suites pass:" and then a table put `| Suite | Result |`
    /// `|---|---|` on the Overview. Tables, code blocks and rules are left out and marked with an ellipsis; heading,
    /// list and emphasis marks are dropped; the cut falls between words.
    nonisolated static func excerpt(_ text: String, limit: Int) -> String {
        var pieces: [String] = [], omitted = false, inFence = false, inTable = false
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence.toggle(); omitted = true; continue }
            if inFence || line.hasPrefix("|") { omitted = true; continue }
            if line.isEmpty { inTable = false; continue }
            // A table written without outer pipes: its separator row names it, and takes the header row with it.
            if line.contains("|"), line.range(of: #"^:?-{3,}:?(\s*\|\s*:?-{3,}:?)+$"#, options: .regularExpression) != nil {
                if let last = pieces.last, last.contains("|") { pieces.removeLast() }
                inTable = true; omitted = true; continue
            }
            if inTable, line.contains("|") { continue }
            if line.allSatisfy({ "-*_= ".contains($0) }) { continue }
            var plain = line.replacingOccurrences(of: #"^(#{1,6}\s+|[-*+]\s+|\d{1,3}[.)]\s+|>\s*)"#, with: "", options: .regularExpression)
            // Bold and code marks; `__` is left alone, since `__init__.py` is a file name more often than emphasis.
            plain = plain.replacingOccurrences(of: #"\*\*|`"#, with: "", options: .regularExpression)
            if omitted, !pieces.isEmpty { pieces.append("…") }
            omitted = false
            pieces.append(plain)
        }
        var joined = pieces.joined(separator: " ").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if omitted, !joined.isEmpty { joined += " …" }
        // A reply that is nothing but a code block or a table is quoted as it starts, not as an empty pair of quotes.
        if joined.isEmpty, !text.isEmpty {
            joined = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        guard joined.count > limit else { return joined }
        let cut = joined.prefix(limit)
        var atWord = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        while let last = atWord.last, " ,;:—–-…".contains(last) { atWord = atWord.dropLast() }
        if atWord.isEmpty || atWord.count < limit / 2 {
            atWord = cut
            while let last = atWord.last, " ,;:—–-…".contains(last) { atWord = atWord.dropLast() }
        }
        return String(atWord) + "…"
    }
}

struct LastReplyDisclosure: View {
    let session: SessionRecord
    @State private var expanded = false
    var body: some View {
        DisclosureGroup("Last reply", isExpanded: $expanded) {
            if expanded { LastReplyView(session: session, limit: 1200) }
        }
    }
}

struct NotFollowedUpCard: View {
    @EnvironmentObject private var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                SuiteBadge(project: .memoPier, suffix: "NOT FOLLOWED UP")
                Spacer(minLength: 8)
                Button("View all \(model.notFollowedUp.count)") { model.openSessions(chip: .notFollowedUp) }
                    .buttonStyle(.inlineLink).font(.caption.weight(.medium))
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.notFollowedUp.prefix(5).enumerated()), id: \.element.id) { index, session in
                    if index > 0 { Divider().padding(.horizontal, 14) }
                    FollowupSessionRow(session: session)
                }
            }
            .padding(4).modifier(WorkspaceSurface(radius: Metrics.cardRadius))
        }
    }
}

private struct FollowupSessionRow: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                AgentMonogram(agent: session.agent, size: 28)
                VStack(alignment: .leading, spacing: 5) {
                    Button { model.openSession(id: session.id) } label: {
                        HStack(spacing: 8) {
                            Text(RecentSessions.title(session)).font(.herdwaySectionTitle)
                                .lineLimit(2).multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right").font(.caption.weight(.medium))
                                .foregroundStyle(HerdwayTheme.accentText)
                        }
                        .foregroundStyle(.primary).contentShape(Rectangle())
                    }
                    .buttonStyle(NavigationRowButtonStyle())
                    .help("Open session details")
                    Text(session.projectLabel + " · " + session.agent.shortName + " · " + NotFollowedUp.phrase(session))
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                LastReplyView(session: session)
                if let count = session.filesChangedInTree ?? session.filesChanged {
                    Text(Format.count(count, "file") + " changed" + (model.editFacts.uncommitted.contains(session.id) ? ", uncommitted edits recorded" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { continuation; housekeeping }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) { continuation }
                        HStack(spacing: 8) { housekeeping }
                    }
                }
            }
            .padding(.leading, 40)
        }
        .padding(12)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var continuation: some View {
        SessionResumeButton(session: session)
        SessionContinueButton(session: session)
    }

    @ViewBuilder private var housekeeping: some View {
        HandoffNoteButton(session: session, compact: true)
        Button("Dismiss") { Task { await model.dismissFollowup(session) } }
            .buttonStyle(.inlineLink)
            .help("Dismiss the follow-up for \(RecentSessions.title(session))")
    }
}
