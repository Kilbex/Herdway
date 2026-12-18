import Foundation

// MARK: - Claude Code's recap of a pause (RECORD_PLAN T96)
//
// Claude Code writes a recap into an interactive session's transcript when its person has been away:
//
//   {"type":"system","subtype":"away_summary","content":"…","timestamp":"2026-10-09T14:12:03.512Z",…}
//
// From the 2.1.294 binary (`_9o` @196548776, research/FACTS.md): interactive sessions only, about three minutes after a
// turn ends while the terminal is unfocused and idle, once the session has at least three real prompts and two new ones
// since the last recap; at most 400 characters, and the first three of a session carry " (disable recaps in /config)",
// so at most 428. On this Mac, 2026-10-09: 269 records in 90 of 808 transcripts, written by 2.1.257–2.1.294, 171–337
// characters once that note is off (median 245), 130 with the note, none with a line break, none in a sub-agent's file.
//
// A person back at a session that stopped reads it nowhere in Herdway. Here it is read — from the transcript, each time it
// is shown, and never written anywhere by Herdway (RECORD_PLAN §3 rule 4): not to the session cache, not to a snapshot,
// not to a notice. It is the agent's text and is always labelled as Claude Code's (`RecapCopy`).

/// Finds the recap that belongs to the pause a Claude Code session is in: the newest `away_summary` that no real prompt
/// of its person follows.
///
/// "Newer" is the order of the file, not of the timestamps. The transcript is appended to and never rewritten, so a record
/// after another was written after it; the clocks on two records can disagree, and the question is which came last.
enum RecapReader {
    /// What Claude Code appends to the first three recaps of a session. It is an instruction about Claude Code's own
    /// terminal — where `/config` is typed — and says nothing about the session, so it is the one thing taken off a recap.
    /// Nothing else is: no trimming, no rewording, no cut. A recap is shown as the agent wrote it.
    static let configNote = " (disable recaps in /config)"

    private static let forkNeedle = Array("\"forkedFrom\"".utf8)
    private static let toolResultNeedle = Array("\"tool_use_id\"".utf8)

    /// What one transcript line is to a walk back from the end of the file.
    enum Step: Equatable {
        /// A recap with words in it.
        case recap(LiveRecap)
        /// A prompt the person typed: a recap written before it belongs to an earlier pause.
        case prompt
        /// A record `/branch` copied in from the session this one branched from. Copies open the file, so nothing
        /// before one is this session's own either.
        case copied
        /// Anything else.
        case other
    }

    /// One line, as the walk sees it.
    ///
    /// Cheap byte tests first, as every reader of transcripts here does (`JSONL.contains`): a line is parsed only when it
    /// may be a recap or a prompt, and a tool result — the user record that can carry a whole file — is never parsed.
    static func step(_ line: Data) -> Step {
        if JSONL.contains(line, forkNeedle), let raw = JSONL.rawValue(line, topLevelKey: "forkedFrom"),
           JSONL.object(raw) != nil { return .copied }
        guard let rawType = JSONL.rawValue(line, topLevelKey: "type"),
              let type = (try? JSONSerialization.jsonObject(with: rawType, options: [.fragmentsAllowed])) as? String else { return .other }
        if type == "system" {
            guard let subtype = JSONL.rawValue(line, topLevelKey: "subtype"),
                  (try? JSONSerialization.jsonObject(with: subtype, options: [.fragmentsAllowed])) as? String == "away_summary" else { return .other }
            guard let d = JSONL.object(line), d.string("type") == "system", d.string("subtype") == "away_summary" else { return .other }
            guard let text = recapText(d["content"]) else { return .other }
            return .recap(LiveRecap(text: text, at: ClaudeTranscripts.date(d.string("timestamp"))))
        }
        // Field names typed as prompt text are not tool results. Inspect keys without decoding a potentially
        // large tool-output tree; JSON whitespace does not change the record's meaning either.
        guard type == "user",
              !JSONL.contains(line, toolResultNeedle) || JSONL.rawValues(line, key: "tool_use_id", limit: 1).isEmpty,
              let d = JSONL.object(line), d.string("type") == "user" else { return .other }
        guard !ClaudeTranscripts.isInjectedUserRecord(d),
              promptText(TranscriptRecords.claudeText(d)) != nil else { return .other }
        return .prompt
    }

    /// A recap's words: `content` with only the trailing `configNote` taken off. Nil when there are no words to show — a
    /// content that is not text, or is empty or blank once the note is off — so the walk looks at the recap before it.
    static func recapText(_ content: Any?) -> String? {
        guard let raw = content as? String else { return nil }
        let text = raw.hasSuffix(configNote) ? String(raw.dropLast(configNote.count)) : raw
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// The request used for the session count, recap boundary and handoff. Callers first exclude
    /// tool results and injected records. Claude wraps a skill request or paste as well as local commands.
    static func promptText(_ text: String) -> String? {
        if text.hasPrefix("<") {
            let skill = text.hasPrefix("<command-message>") && TranscriptRecords.claudeCommandName(text) != nil
            guard skill || text.hasPrefix("<pasted_content>") || text.hasPrefix("<pasted_content ") else { return nil }
            return TranscriptSearch.claudeUserWords(text).nonEmpty
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              TurnEnding.claudeInterruption(text: text, at: nil, line: 0) == nil else { return nil }
        return text
    }

    /// The newest recap in a run of whole transcript lines, oldest first — a tail the live sampler read — that no prompt
    /// follows; nil when there is none. The walk starts at the end and stops at the first recap or prompt it meets.
    ///
    /// Exact as far as the run reaches: everything after a recap inside the run is inside the run too, so a prompt after
    /// it cannot be missed. A recap further back than the run begins is missed, and nothing is shown rather than
    /// something wrong.
    static func newest(in lines: Data) -> LiveRecap? {
        var found: LiveRecap?
        JSONL.forEachLine(in: lines, reversed: true) { line in
            switch step(line) {
            case .recap(let recap): found = recap; return false
            case .prompt, .copied: return false
            case .other: return true
            }
        }
        return found
    }

    /// The same question for a whole transcript, read backward from its end: what the session inspector shows.
    ///
    /// A transcript can be 79 MB here, and the answer sits near its end: the file is read backward in chunks that start
    /// at 64 KB and double to 4 MB, and the walk stops at the first recap or prompt it meets. Over this Mac's 379
    /// top-level transcripts (2026-10-09) that walk reads a median 195 KB — the last turn's tool output, back to the
    /// prompt that started it — p90 0.9 MB, p99 18 MB and at worst 36 MB: a median 0.7 ms, p99 52 ms and at worst 0.1 s
    /// in a Release build, so it runs off the main actor (`SessionRecapBlock`). A qualifying recap itself starts a median
    /// 2.4 KB from the end of its file. The walk's answer equals a forward reading of the whole file on all 379. Nil when
    /// there is no recap, when the file cannot be read, and when the task reading it is cancelled.
    static func newest(at url: URL) -> LiveRecap? {
        var found: LiveRecap?
        forEachLineBackward(at: url) { line in
            switch step(line) {
            case .recap(let recap): found = recap; return false
            case .prompt, .copied: return false
            case .other: return true
            }
        }
        return found
    }

    /// Every non-empty line of the file at `url`, newest first, up to the size the file had when the walk began — a
    /// session still being written grows behind it, and those bytes are the next reading's. `body` returns false to stop.
    ///
    /// A line longer than a chunk is gathered piece by piece and joined once, when its start is found; joining at every
    /// chunk would copy a 20 MB tool result a few dozen times. The line after the last newline is handed over too, as
    /// `JSONL.forEachLine` hands over a file's last line: a record still being written fails to parse and is passed by.
    /// False when the file cannot be read, shrinks under the walk, or the task running it is cancelled.
    @discardableResult
    static func forEachLineBackward(at url: URL, firstChunk: Int = 64 << 10, maxChunk: Int = 4 << 20,
                                    _ body: (Data) -> Bool) -> Bool {
        let outcome = readBackward(at: url, firstChunk: firstChunk, maxChunk: maxChunk, body)
        return outcome == .complete || outcome == .stopped
    }

    enum ReadOutcome: Equatable { case complete, stopped, byteLimit, cancelled, readFailed }

    /// Enforce a caller's byte budget before gathering a line. One preceding byte establishes whether
    /// the oldest allowed record starts at a newline; a partial record at that boundary is never emitted.
    @discardableResult
    static func readBackward(at url: URL, firstChunk: Int = 64 << 10, maxChunk: Int = 4 << 20,
                             byteLimit: Int = .max, _ body: (Data) -> Bool) -> ReadOutcome {
        if Zstd.isCompressed(url) { return readBackwardCompressed(at: url, byteLimit: byteLimit, body) }
        guard let handle = FS.openForReading(url) else { return .readFailed }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return .readFailed }
        let budget = UInt64(max(0, byteLimit))
        let floor = size > budget ? size - budget : 0
        let lowerBound = floor > 0 ? floor - 1 : 0
        var end = size
        let ceiling = UInt64(max(1, maxChunk))
        var chunk = min(UInt64(max(1, firstChunk)), ceiling)
        // The line being gathered across chunks, newest piece first.
        var pending: [Data] = []
        // Hands over the line whose oldest piece is `head`: the pieces gathered so far follow it in the file.
        func emit(_ head: Data) -> Bool {
            var line = head
            if !pending.isEmpty {
                line = Data(capacity: head.count + pending.reduce(0) { $0 + $1.count })
                line.append(head)
                for piece in pending.reversed() { line.append(piece) }
                pending.removeAll()
            }
            return line.isEmpty ? true : autoreleasepool { body(line) }
        }
        while end > lowerBound {
            if Task.isCancelled { return .cancelled }
            let start = end - min(chunk, end - lowerBound)
            let data: Data
            do {
                try handle.seek(toOffset: start)
                data = try autoreleasepool { try handle.read(upToCount: Int(end - start)) } ?? Data()
            } catch {
                return .readFailed
            }
            guard data.count == Int(end - start) else { return .readFailed }
            var lineEnd = data.endIndex
            while let newline = data[data.startIndex..<lineEnd].lastIndex(of: 0x0A) {
                if Task.isCancelled { return .cancelled }
                if !emit(data[(newline + 1)..<lineEnd]) { return .stopped }
                lineEnd = newline
            }
            // Before the chunk's first newline: the newest piece of a line that began in an earlier chunk — or, when the
            // chunk held no newline at all, one more piece of the line already being gathered.
            if lineEnd > data.startIndex { pending.append(data[data.startIndex..<lineEnd]) }
            end = start
            chunk = min(chunk * 2, ceiling)
        }
        if Task.isCancelled { return .cancelled }
        if floor > 0 { return .byteLimit }
        // The file's first line.
        return emit(Data()) ? .complete : .stopped
    }

    /// `readBackward` for a rollout Codex compressed, which has no end to seek to: its content is decoded from the start,
    /// keeping the last `byteLimit` bytes and the byte before them (`Zstd.suffix`), and those are walked backward with
    /// the same boundary rule.
    private static func readBackwardCompressed(at url: URL, byteLimit: Int, _ body: (Data) -> Bool) -> ReadOutcome {
        let budget = max(0, byteLimit)
        let data: Data, total: Int
        do { (data, total) = try Zstd.suffix(of: url, count: budget, isCancelled: { Task.isCancelled }) }
        catch is CancellationError { return .cancelled }
        catch { return .readFailed }
        var lineEnd = data.endIndex
        while let newline = data[data.startIndex..<lineEnd].lastIndex(of: 0x0A) {
            if Task.isCancelled { return .cancelled }
            let line = data[(newline + 1)..<lineEnd]
            if !line.isEmpty, !autoreleasepool(invoking: { body(line) }) { return .stopped }
            lineEnd = newline
        }
        if Task.isCancelled { return .cancelled }
        if total > budget { return .byteLimit }
        let first = data[data.startIndex..<lineEnd]
        return first.isEmpty || autoreleasepool(invoking: { body(first) }) ? .complete : .stopped
    }
}

extension LiveSession {
    /// The recap a live surface shows: Claude Code's, while the session is Ready or Waiting for you, and nil otherwise.
    ///
    /// A recap describes a pause. While a turn is Working, the one in the transcript is about a pause that has ended — the
    /// prompt that began the turn retires it from the reading once the sampler reads the transcript again, and the state
    /// keeps it off the card until then — and a session whose state Herdway does not know (`running`) is not known to be
    /// paused. Every other agent writes none, and none is read for it.
    var shownRecap: LiveRecap? {
        guard agent == .claude, let recap else { return nil }
        switch state {
        case .ready, .waiting: return recap
        case .working, .running: return nil
        }
    }
}
