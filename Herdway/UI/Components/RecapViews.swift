import SwiftUI

// MARK: - Claude Code's recap, drawn (RECORD_PLAN T96)
//
// Two places. On a live session that has stopped — Ready, or Waiting for you — one line on the Live Runtime card and in
// the menu bar panel: "Claude Code's recap: …", cut at 160 characters with the rest one click away, expanded in place.
// In the session inspector, under "While you were away", the whole recap with its time. Both say whose words they are
// before the words, to the eye and to VoiceOver; neither is ever a notice; and both are absent for every agent but
// Claude Code. The words are read from the transcript — the live line from the tail the sampler already reads, the
// inspector's when the block is shown — and Herdway saves no copy (RECORD_PLAN §3 rule 4).

/// The words around a recap, built here from values so they can be asserted without a window and held to the record
/// plan's third rule — no cause, no verdict — by `RecapTests`. Second person, conclusion first, no "will".
enum RecapCopy {
    /// Before a recap on every surface, so Claude Code's words are never read as Herdway's.
    static let label = "Claude Code's recap"
    /// The inspector block's heading.
    static let heading = "While you were away"
    /// How much of a recap the live line shows before the rest is one click away.
    ///
    /// Claude Code writes at most 400 characters (428 with its /config note). This Mac's recaps run 171–337 once the
    /// note is off — the 89 a session would show today, 171–299 — so every one of them is cut: at 160 the line is three
    /// lines on a Live Runtime card and in the menu bar panel at the widths they open at (`RecapTests` renders both),
    /// a glance, with the whole recap one click away.
    static let lineLimit = 160
    /// How far back from the limit a cut may move to end on a whole word. Further than this — a run with no space,
    /// as Chinese or Japanese text is — and the cut falls at the limit.
    static let wordSlack = 24

    static let showAll = "Show all"
    static let showLess = "Show less"
    /// What VoiceOver calls the two, which have to say what they show more or less of.
    static let showAllSpoken = "Show all of Claude Code's recap"
    static let showLessSpoken = "Show less of Claude Code's recap"

    /// `text` cut to at most `limit` characters ending in "…" — at the last space in its final `wordSlack` characters
    /// where there is one, so no word is broken — and whether anything was cut. Text that fits is returned whole.
    static func cut(_ text: String, limit: Int = lineLimit) -> (text: String, isCut: Bool) {
        guard limit > 1, text.count > limit else { return (text, false) }
        let hard = text.prefix(limit - 1)
        var kept = hard
        if let space = hard.lastIndex(where: \.isWhitespace), hard.distance(from: space, to: hard.endIndex) <= wordSlack {
            kept = hard[..<space]
        }
        while let last = kept.last, last.isWhitespace || last == "," || last == ";" || last == ":" { kept = kept.dropLast() }
        if kept.isEmpty { kept = hard }
        return (String(kept) + "…", true)
    }

    /// "Claude Code's recap: …" — the live line as it is drawn, and as VoiceOver reads it: the label first.
    static func line(_ text: String) -> String { "\(label): \(text)" }

    /// When Claude Code wrote it, inside a sentence: "today, 2:14 PM", "Wed, 9:12 PM", "Sep 3, 9:12 PM" — `Format.shortDate`
    /// with its "Today" and "Yesterday" in lower case, as the quota card's limit line has them. Nil when the record had no
    /// time.
    static func written(_ recap: LiveRecap, now: Date) -> String? {
        recap.at.map { at in
            let when = Format.shortDate(at, now: now)
            return when.hasPrefix("Today") || when.hasPrefix("Yesterday") ? when.prefix(1).lowercased() + when.dropFirst() : when
        }
    }

    /// The inspector's caption over the recap: "Claude Code's recap · Today, 2:14 PM".
    static func caption(_ recap: LiveRecap, now: Date) -> String {
        [label, recap.at.map { Format.shortDate($0, now: now) }].compactMap { $0 }.joined(separator: " · ")
    }

    /// What VoiceOver reads for the inspector's recap: "Claude Code's recap, written today, 2:14 PM: …" — whose words,
    /// and when, before the words.
    static func spoken(_ recap: LiveRecap, now: Date) -> String {
        label + (written(recap, now: now).map { ", written \($0)" } ?? "") + ": " + recap.text
    }

    /// The hover on both surfaces: whose words these are, when Claude Code writes them, and what Herdway did with them.
    static func about(_ recap: LiveRecap, now: Date) -> String {
        "Claude Code's own words" + (written(recap, now: now).map { ", written \($0)" } ?? "") + ". "
            + "It writes a recap about three minutes after a turn ends while its terminal is in the background. "
            + "Herdway shows it as written, without its note about turning recaps off in /config, reads it from the transcript each time and saves no copy."
    }
}

/// "Claude Code's recap: …" — one line on a live card and in the menu bar panel, cut at `RecapCopy.lineLimit` with the
/// rest one click away, expanded in place. Drawn for `LiveSession.shownRecap` only.
struct LiveRecapLine: View {
    let recap: LiveRecap
    var font: Font = .caption
    /// The sample's clock, so the hover's "written today, 2:14 PM" is said against the same instant as the card.
    var now: Date = Date()
    /// The recap shown whole, if any. Holding the recap rather than a flag means a new recap arrives cut, as a new
    /// line should, however the last one was left.
    @State private var expandedRecap: LiveRecap?

    var body: some View {
        let cut = RecapCopy.cut(recap.text)
        let expanded = expandedRecap == recap
        let shown = cut.isCut && !expanded ? cut.text : recap.text
        VStack(alignment: .leading, spacing: 2) {
            (Text(RecapCopy.label + ": ").fontWeight(.semibold).foregroundColor(.secondary) + Text(shown).foregroundColor(.primary))
                .font(font)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(RecapCopy.line(shown))
                .help(RecapCopy.about(recap, now: now))
            if cut.isCut {
                Button(expanded ? RecapCopy.showLess : RecapCopy.showAll) { expandedRecap = expanded ? nil : recap }
                    .buttonStyle(.inlineLink)
                    .font(font)
                    .accessibilityLabel(expanded ? RecapCopy.showLessSpoken : RecapCopy.showAllSpoken)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The session inspector's "While you were away": Claude Code's recap of the pause the session is in — or ended in — in
/// full, with its time and the label before its words. The lead places it in `SessionInspector`.
///
/// Self-contained: it reads the transcript when it is shown, off the main actor, walking back from the end and stopping
/// at the first recap or prompt (`RecapReader.newest(at:)`), and keeps what it read only while it is on screen. It draws
/// nothing for a session with no recap newer than its last prompt, for a spawned run (Claude Code writes recaps in the
/// interactive session itself — none of this Mac's 269 is in a sub-agent's file), and for any agent but Claude Code.
struct SessionRecapBlock: View {
    let session: SessionRecord

    /// A reading, with the transcript state it was taken at, so one session's recap is never drawn under another's.
    private struct Reading: Equatable {
        var key: String
        var recap: LiveRecap?
    }
    @State private var reading: Reading?

    /// The session and the size and end its transcript had when indexed: a session still running is read again when a
    /// scan finds it grown.
    private var readKey: String {
        "\(session.id)|\(session.transcriptPath)|\(session.transcriptBytes)|\(session.endedAt?.timeIntervalSince1970 ?? 0)|\(session.searchRevision ?? "")"
    }

    /// Whether the block reads this session's transcript at all.
    nonisolated static func reads(_ session: SessionRecord) -> Bool {
        session.agent == .claude && !session.isSubagent && !session.isChild && !session.transcriptPath.isEmpty
    }

    var body: some View {
        let recap = reading?.key == readKey ? reading?.recap : nil
        // Always a Section, so the reading has a view to run on: `.task` on a block that draws nothing never runs — a
        // `Group` around an `if` leaves it no view to attach to. In a grouped Form, as `SessionInspector` is, an empty
        // Section whose header is a zero-size view moves what follows by 1.9 pt; with no header at all, by 30 pt
        // (measured 2026-10-09 in a 420 pt Form on macOS 27).
        Section {
            if let recap {
                let now = Date()
                VStack(alignment: .leading, spacing: 6) {
                    Text(RecapCopy.caption(recap, now: now))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(recap.text)
                        .font(.callout)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(RecapCopy.spoken(recap, now: now))
                .help(RecapCopy.about(recap, now: now))
            }
        } header: {
            if recap != nil {
                Text(RecapCopy.heading)
            } else {
                Color.clear.frame(width: 0, height: 0).accessibilityHidden(true)
            }
        }
        .task(id: readKey) { await load() }
    }

    private func load() async {
        let key = readKey
        guard Self.reads(session) else {
            reading = Reading(key: key, recap: nil)
            return
        }
        let url = URL(fileURLWithPath: session.transcriptPath)
        // Detached, as every on-demand read here is, and cancelled with the block: a selection that moves on before a
        // long walk ends stops the walk at its next chunk.
        let walk = Task.detached(priority: .userInitiated) { RecapReader.newest(at: url) }
        let found = await withTaskCancellationHandler { await walk.value } onCancel: { walk.cancel() }
        guard !Task.isCancelled else { return }
        reading = Reading(key: key, recap: found)
    }
}
