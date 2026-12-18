import Foundation

/// Completion evidence comes only from the event envelope. Nested examples, field order and JSON
/// whitespace cannot turn another record into an operation or hide one that actually completed.
enum CodexEvents {
    static func completedItem(in line: Data) -> Data? {
        guard line.first(where: { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }) == UInt8(ascii: "{"),
              JSONL.string(line, topLevelKey: "type") == "event_msg",
              let payload = JSONL.rawValue(line, topLevelKey: "payload"), payload.first == UInt8(ascii: "{"),
              JSONL.string(payload, topLevelKey: "type") == "item_completed",
              let item = JSONL.rawValue(payload, topLevelKey: "item"), item.first == UInt8(ascii: "{") else { return nil }
        return item
    }
}

/// Reads chosen records of a transcript back, for a block a person has opened.
///
/// The record plan's fourth rule (RECORD_PLAN §3): counts travel, contents do not. The session index keeps the kind
/// of an ended turn, a command or a recap and the line it sits on, never its words — no command line, error sentence or
/// recap is written to Herdway's cache — so the inspector reads those words from the agent's own file when it shows
/// them. A position is a line as the indexer counts it: `JSONL.forEachLine` hands over every non-empty line, and both
/// sides count with it, so a blank line Codex or Claude Code leaves between records cannot shift one against the other.
enum TranscriptRecords {
    /// The lines at `positions` (1-based), read in one pass that stops after the last one wanted. A position past the
    /// end of the file is simply missing from the answer; so is everything when the file cannot be read.
    static func lines(at url: URL, positions: Set<Int>) -> [Int: Data] {
        guard !Task.isCancelled, let last = positions.max(), last > 0 else { return [:] }
        var out: [Int: Data] = [:]
        var index = 0
        JSONL.forEachLine(at: url) { line in
            guard !Task.isCancelled else { return false }
            index += 1
            if positions.contains(index) { out[index] = Data(line) }
            return index < last
        }
        return out
    }

    /// The records at `positions`, parsed. A line that no longer parses — the file was rewritten since it was indexed —
    /// is missing from the answer like a line past the end.
    static func records(at url: URL, positions: Set<Int>) -> [Int: [String: Any]] {
        lines(at: url, positions: positions).compactMapValues { JSONL.object($0) }
    }

    /// The text blocks of a Claude Code record's message, joined: an assistant reply, an API error's sentence.
    static func claudeText(_ record: [String: Any]) -> String {
        guard let message = record["message"] as? [String: Any] else { return "" }
        if let s = message["content"] as? String { return s }
        return ((message["content"] as? [[String: Any]]) ?? []).compactMap { $0["type"] as? String == "text" ? $0.string("text") : nil }
            .joined(separator: "\n")
    }

    /// Claude writes the name first for local commands and after the message wrapper for skill invocations.
    static func claudeCommandName(_ text: String) -> String? {
        var rest = text[...]
        if rest.hasPrefix("<command-message>") {
            guard let end = rest.range(of: "</command-message>") else { return nil }
            rest = rest[end.upperBound...].drop(while: \.isWhitespace)
        }
        let open = "<command-name>"
        guard rest.hasPrefix(open), let end = rest.range(of: "</command-name>") else { return nil }
        return rest[..<end.lowerBound].dropFirst(open.count)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).nonEmpty
    }

    /// The `command` of the first `Bash` tool_use in a Claude Code assistant record, or the command of a Codex
    /// `exec_command` call. Nil when the record holds neither.
    static func command(_ record: [String: Any]) -> String? {
        if let message = record["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] {
            for b in blocks where b.string("type") == "tool_use" && b.string("name") == "Bash" {
                if let c = b.dict("input")?.string("command") { return c }
            }
        }
        if let payload = record["payload"] as? [String: Any] {
            return CodexCommands.command(payload)?.text
        }
        return nil
    }
}
