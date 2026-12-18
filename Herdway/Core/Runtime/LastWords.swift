import Foundation

// MARK: - Where a session left off, in its own words (HANDOFF_PLAN T101)
//
// A handoff note needs three things the index does not keep: the last thing the person asked, the last thing the agent
// said, and — for Claude Code — its own recap of the pause. All three sit near the end of the transcript, so the file
// is read backward from its end, as `RecapReader` reads it, and the walk stops as soon as it has them. What is read is
// handed to the note and kept nowhere: not in the session cache, not in a snapshot (RECORD_PLAN §3 rule 4).

/// The last prompt, the last reply and the recap of one session, read when a note is asked for.
struct LastWords: Sendable, Equatable {
    struct Said: Sendable, Equatable {
        var text: String
        var at: Date?
    }
    /// The last thing the person typed, as transcript search reads "You": without what a client or the agent put
    /// around it.
    var prompt: Said?
    /// The model's last reply. Never the agent's own error sentence — that is the ending, said elsewhere.
    var reply: Said?
    /// Claude Code's recap, when it wrote one that no prompt follows.
    var recap: LiveRecap?
    /// The walk gave up — the reply or the prompt lies further back than `LastWordsReader.walkLimit` — so the note
    /// says "not read" rather than leaving the section out as if there were none.
    var promptNotRead = false
    var replyNotRead = false
    /// The transcript could not be read at all, or is a database row rather than a file.
    var unreadable = false
}

enum LastWordsReader {
    /// How far back from the end of a transcript the walk goes: a last reply or prompt further back than this is said
    /// to be not read. What lies between the end and the last prompt is the last turn's tool output: the same walk,
    /// as `RecapReader` measured it on 379 transcripts (2026-10-09), reads a median 195 KB and 0.9 MB at the 90th
    /// percentile to get there, and 18 MB at the 99th — so a few sessions in a hundred say "not read" here.
    static let walkLimit = 3_000_000
    /// How far back a handoff or work note walks. A note is written once, off the main actor, and its last prompt is what
    /// the next agent most needs; at `walkLimit`, 5 of the 113 work notes on this Mac without a last prompt had it 3.5 to
    /// 31 MB back (2026-12-13), and a work note leaves out what it did not read without a word.
    static let noteWalkLimit = 32_000_000

    static func read(_ session: SessionRecord, limit: Int = walkLimit) -> LastWords {
        if session.agent == .antigravity { return AntigravityDiagnostics.lastWords(session.transcriptPath, limit: limit) }
        guard !session.transcriptPath.hasPrefix("db:"), session.agent == .claude || session.agent == .codex else {
            return LastWords(unreadable: true)
        }
        let url = URL(fileURLWithPath: session.transcriptPath)
        var out = LastWords()
        // Codex writes a person's turn as an event; where a rollout has none — a thread Codex spawned itself — the
        // `user` item is the only record of the prompt (`TranscriptSearch.codexHasUserEvents`). Probed as far as search
        // probes, so the two agree on what the person typed: probed to 2 MB, a rollout whose first event lay further in
        // read its `user` items as prompts here, and an injected hand-over text became the note's last prompt.
        let itemsArePrompts = session.agent == .codex
            && !TranscriptSearch.codexHasUserEvents(at: url, limit: TranscriptSearch.Limits.standard.userEventProbeBytes)
        let outcome = RecapReader.readBackward(at: url, byteLimit: limit) { line in
            let segments: [TranscriptSearch.Segment]
            switch session.agent {
            case .claude:
                let step = RecapReader.step(line)
                // History `/branch` copied in: nothing at or before it is this session's own.
                if step == .copied { return false }
                if case .recap(let recap) = step {
                    // The recap of the pause the session is in: one that no prompt follows.
                    if out.recap == nil, out.prompt == nil { out.recap = recap }
                    return true
                }
                // Claude Code's own sentence for a turn that ended on an error is the ending, not a reply.
                if JSONL.contains(line, "\"isApiErrorMessage\""),
                   JSONL.rawValue(line, topLevelKey: "isApiErrorMessage") == Data("true".utf8) { return true }
                // A prompt is what the index counts as one (`RecapReader.promptText`), so the note's last prompt and its
                // first are the same kind of thing: a slash command — `/cost`, `/model` — is something typed, and not
                // a prompt. Its words are read as transcript search reads "You", without what a client put around them.
                segments = TranscriptSearch.claudeSegments(line, includeTools: false).filter { $0.speaker != .you || step == .prompt }
            default:
                segments = TranscriptSearch.codexSegments(line, includeTools: false)
                    .filter { $0.speaker != .you || $0.family == .events || itemsArePrompts }
            }
            if out.reply == nil {
                let said = segments.filter { $0.speaker == .agent }
                if let text = said.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
                    out.reply = LastWords.Said(text: text, at: ClaudeTranscripts.date(said.first?.stamp))
                }
            }
            if out.prompt == nil {
                let said = segments.filter { $0.speaker == .you }
                if let text = said.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty {
                    out.prompt = LastWords.Said(text: text, at: ClaudeTranscripts.date(said.first?.stamp))
                }
            }
            return out.prompt == nil || out.reply == nil
        }
        if outcome == .byteLimit {
            out.promptNotRead = out.prompt == nil
            out.replyNotRead = out.reply == nil
        } else if outcome == .cancelled {
            return LastWords(unreadable: true)
        } else if outcome == .readFailed {
            if out.prompt == nil && out.reply == nil && out.recap == nil {
                out.unreadable = true
            } else {
                out.promptNotRead = out.prompt == nil
                out.replyNotRead = out.reply == nil
            }
        }
        return out
    }
}
