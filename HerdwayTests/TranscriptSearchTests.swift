import Testing
import Foundation
import SwiftUI
import AppKit
@testable import Herdway

// T83 · Find what was said. Fixtures are written the way each agent writes them — key order included, because
// the scan reads a record's kind off its first bytes — and every claim the strip makes is asserted as copy.

// MARK: - Fixtures

/// Transcript lines as Claude Code 2.1.287, Codex 0.160 and Antigravity 2.18.1 write them, with the text supplied.
enum SaidFixtures {
    /// A JSON string literal as `JSON.stringify` and `serde_json` write one: quotes, backslashes and control
    /// characters escaped, everything else — non-ASCII and the solidus included — left as it is.
    static func js(_ text: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }

    /// The same string from a writer that keeps its output ASCII (`json.dumps`' default): `\uXXXX`, lowercase.
    static func asciiJS(_ text: String) -> String {
        var out = "\""
        for unit in text.utf16 {
            switch unit {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x0A: out += "\\n"
            case 0x20...0x7E: out += String(UnicodeScalar(UInt8(unit)))
            default: out += String(format: "\\u%04x", unit)
            }
        }
        return out + "\""
    }

    static func stamp(_ minute: Int) -> String { String(format: "2026-09-30T10:%02d:00.000Z", minute) }
    static func date(_ minute: Int) -> Date { ClaudeTranscripts.date(stamp(minute))! }

    // MARK: Claude Code

    private static let claudeTail = #""userType":"external","entrypoint":"cli","cwd":"/w/flock-notes","sessionId":"s1","version":"2.1.287","gitBranch":"flock-fix""#

    static func claudePrompt(_ text: String, minute: Int = 0, flags: String = #""origin":{"kind":"human"},"promptSource":"typed","#) -> String {
        #"{"parentUuid":null,"isSidechain":false,"promptId":"p1","type":"user","message":{"role":"user","content":\#(js(text))},"uuid":"u\#(minute)","timestamp":"\#(stamp(minute))",\#(flags)\#(claudeTail)}"#
    }

    static func claudeReply(_ text: String, thinking: String = "", tool: (name: String, input: String)? = nil, minute: Int = 1) -> String {
        var blocks = [#"{"type":"thinking","thinking":\#(js(thinking)),"signature":"EuYBCkYIflockAAAA"}"#, #"{"type":"text","text":\#(js(text))}"#]
        if let tool { blocks.append(#"{"type":"tool_use","id":"toolu_flock\#(minute)","name":"\#(tool.name)","input":\#(tool.input)}"#) }
        return #"{"parentUuid":"u0","isSidechain":false,"message":{"model":"claude-fable-5-1","id":"msg_\#(minute)","type":"message","role":"assistant","content":[\#(blocks.joined(separator: ","))],"stop_reason":"end_turn","usage":{"input_tokens":3,"output_tokens":120,"cache_read_input_tokens":40000,"cache_creation_input_tokens":0}},"requestId":"req_\#(minute)","type":"assistant","uuid":"a\#(minute)","timestamp":"\#(stamp(minute))",\#(claudeTail)}"#
    }

    static func claudeToolResult(_ output: String, minute: Int = 2) -> String {
        #"{"parentUuid":"a1","isSidechain":false,"promptId":"p1","type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_flock1","type":"tool_result","content":\#(js(output)),"is_error":false}]},"uuid":"r\#(minute)","timestamp":"\#(stamp(minute))","toolUseResult":{"stdout":\#(js(output)),"stderr":"","interrupted":false},"sourceToolAssistantUUID":"a1",\#(claudeTail)}"#
    }

    static func claudeAttachment(_ body: String, minute: Int = 3) -> String {
        #"{"parentUuid":"a1","isSidechain":false,"attachment":\#(body),"type":"attachment","uuid":"t\#(minute)","timestamp":"\#(stamp(minute))",\#(claudeTail)}"#
    }

    static func claudeBookkeeping(_ type: String, _ key: String, _ value: String) -> String {
        #"{"type":"\#(type)","\#(key)":\#(js(value)),"sessionId":"s1"}"#
    }

    // MARK: Codex

    static func codexMeta(instructions: String = "You are Codex.") -> String {
        #"{"timestamp":"\#(stamp(0))","type":"session_meta","payload":{"id":"t1","timestamp":"\#(stamp(0))","cwd":"/w/flock-notes","originator":"codex_cli_rs","cli_version":"0.160.0","base_instructions":{"text":\#(js(instructions))}}}"#
    }

    static func codexItem(role: String, _ text: String, minute: Int = 1) -> String {
        let part = role == "assistant" ? "output_text" : "input_text"
        return #"{"timestamp":"\#(stamp(minute))","type":"response_item","payload":{"type":"message","role":"\#(role)","content":[{"type":"\#(part)","text":\#(js(text))}]}}"#
    }

    static func codexUserEvent(_ text: String, minute: Int = 1) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"event_msg","payload":{"type":"item_completed","thread_id":"t1","turn_id":"turn1","item":{"type":"UserMessage","id":"i\#(minute)","content":[{"type":"text","text":\#(js(text)),"text_elements":[]}]},"started_at_ms":1,"completed_at_ms":2}}"#
    }

    static func codexReplyEvent(_ text: String, minute: Int = 2) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"event_msg","payload":{"type":"item_completed","thread_id":"t1","turn_id":"turn1","item":{"type":"AgentMessage","id":"i\#(minute)","phase":"final","content":[{"type":"text","text":\#(js(text))}]},"started_at_ms":1,"completed_at_ms":2}}"#
    }

    /// The older event forms: `user_message` and `agent_message`, text under `message`.
    static func codexLegacyEvent(_ type: String, _ text: String, minute: Int = 1) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"event_msg","payload":{"type":"\#(type)","message":\#(js(text))}}"#
    }

    /// `arguments` is JSON carried as a string, so its quotes are escaped twice on disk.
    static func codexCall(_ name: String, arguments: String, minute: Int = 3) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"response_item","payload":{"type":"function_call","name":"\#(name)","arguments":\#(js(arguments)),"call_id":"call_\#(minute)"}}"#
    }

    static func codexOutput(_ text: String, minute: Int = 4) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"response_item","payload":{"type":"function_call_output","call_id":"call_3","output":[{"type":"input_text","text":\#(js(text))}]}}"#
    }

    /// The event family's copy of a command: its output three times in one record.
    static func codexCommandEvent(_ output: String, minute: Int = 4) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"event_msg","payload":{"type":"item_completed","thread_id":"t1","turn_id":"turn1","item":{"type":"CommandExecution","id":"c\#(minute)","command":"grep -rn flock .","cwd":"/w/flock-notes","aggregated_output":\#(js(output)),"stdout":\#(js(output)),"stderr":"","formatted_output":\#(js(output)),"exit_code":0,"status":"completed"},"started_at_ms":1,"completed_at_ms":2}}"#
    }

    static func codexReasoning(minute: Int = 2) -> String {
        #"{"timestamp":"\#(stamp(minute))","type":"response_item","payload":{"type":"reasoning","summary":[],"encrypted_content":"gAAAAABflockflockflock"}}"#
    }

    // MARK: Antigravity

    /// One line of `brain/<id>/.system_generated/logs/transcript_full.jsonl`, keys in the order Antigravity writes them.
    static func antigravityStep(_ index: Int, source: String = "MODEL", type: String, content: String? = nil, thinking: String? = nil,
                                toolCalls: [(name: String, args: [String: String])] = [], minute: Int = 0) -> String {
        var fields = [#""step_index":\#(index)"#, #""source":"\#(source)""#, #""type":"\#(type)""#, #""status":"DONE""#,
                      #""created_at":"\#(String(format: "2026-09-30T10:%02d:00Z", minute))""#]
        if let content { fields.append(#""content":\#(js(content))"#) }
        if let thinking { fields.append(#""thinking":\#(js(thinking))"#) }
        if !toolCalls.isEmpty {
            let calls = toolCalls.map { call -> String in
                let args = call.args.sorted { $0.key < $1.key }.map { "\(js($0.key)):\(js($0.value))" }.joined(separator: ",")
                return #"{"name":"\#(call.name)","args":{\#(args)}}"#
            }
            fields.append(#""tool_calls":[\#(calls.joined(separator: ","))]"#)
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    /// The prompt as Antigravity records it: the typed words in `<USER_REQUEST>`, then what it adds.
    static func antigravityPrompt(_ index: Int, _ typed: String, minute: Int = 0) -> String {
        antigravityStep(index, source: "USER_EXPLICIT", type: "USER_INPUT",
                        content: "<USER_REQUEST>\n\(typed)\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe current local time is: 2026-09-30T03:00:00-07:00. flock metadata.\n</ADDITIONAL_METADATA>",
                        minute: minute)
    }

    /// A conversation as the index names it, `<data>/conversations/<id>.db`, with its transcript beside it when given.
    static func antigravity(_ id: String = "c1", lines: [String]?, name: String = "transcript_full.jsonl", in directory: URL? = nil) -> URL {
        let data = directory ?? TestSandbox.tempDirectory("said-antigravity")
        let conversation = data.appending(path: "conversations/\(id).db")
        try! FileManager.default.createDirectory(at: conversation.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data("SQLite format 3\u{0}".utf8).write(to: conversation)
        if let lines {
            let logs = data.appending(path: "brain/\(id)/.system_generated/logs")
            try! FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            _ = write(lines, name, in: logs)
        }
        return conversation
    }

    // MARK: Files and records

    static func write(_ lines: [String], _ name: String = "transcript.jsonl", in directory: URL? = nil, newline: Bool = true) -> URL {
        let folder = directory ?? TestSandbox.tempDirectory("said")
        let url = folder.appending(path: name)
        try! Data((lines.joined(separator: "\n") + (newline ? "\n" : "")).utf8).write(to: url)
        return url
    }

    static func record(_ id: String, agent: AgentKind = .claude, path: String, minutesAgo: Double = 0, parent: String? = nil,
                       title: String? = nil, now: Date = Date(timeIntervalSince1970: 1_790_000_000)) -> SessionRecord {
        let started = now.addingTimeInterval(-minutesAgo * 60)
        var r = SessionRecord(agent: agent, sessionId: id, projectPath: "/w/app", title: title ?? "Session \(id)", firstPrompt: "",
                              startedAt: started, endedAt: started.addingTimeInterval(600), models: ["m"], usage: TokenUsage(input: 100),
                              costEstimate: nil, turns: 2, userMessages: 1, toolCalls: [:], toolResultChars: [:], skillsInvoked: [:],
                              agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil,
                              contextWindow: nil, transcriptPath: path,
                              transcriptBytes: path.hasPrefix("/") ? FS.fileSize(URL(fileURLWithPath: path)) : 0,
                              cliVersion: nil, gitBranch: nil, isSubagent: parent != nil, source: nil, resumeCommand: nil)
        r.parentSessionId = parent
        return r
    }

    /// Searches one transcript and returns what was found; a transcript that was not searched fails the test.
    static func search(_ url: URL, agent: AgentKind = .claude, for text: String, tools: Bool = false,
                       limits: TranscriptSearch.Limits = .standard) throws -> TranscriptSearch.SessionResult {
        let query = try #require(TranscriptSearch.Query(text, includeTools: tools))
        guard case .searched(let result) = TranscriptSearch.search(path: url.path, agent: agent, query: query, limits: limits) else {
            Issue.record("the transcript was not searched")
            return TranscriptSearch.SessionResult()
        }
        return result
    }
}

private typealias Said = SaidFixtures

// MARK: - The pattern

@Suite struct TranscriptSearchPatternTests {
    private func found(_ text: String, inTranscript raw: String) -> Bool {
        TranscriptSearch.Query(text)?.transcript.matches(Data(raw.utf8)) ?? false
    }
    private func found(_ text: String, inText decoded: String) -> Bool {
        TranscriptSearch.Query(text).map { TranscriptSearch.find($0, in: decoded) != nil } ?? false
    }

    @Test func aQueryUnderTwoCharactersIsNotOne() {
        #expect(TranscriptSearch.Query("a") == nil)
        #expect(TranscriptSearch.Query("  a \n") == nil)
        #expect(TranscriptSearch.Query("") == nil)
        #expect(TranscriptSearch.Query("ab") != nil)
        #expect(TranscriptSearch.Query("锁文") != nil)
        // The words, single-spaced: what the strip quotes and what "the field changed" is tested against.
        #expect(TranscriptSearch.Query("  flock \t\n  storage ")?.text == "flock storage")
        #expect(TranscriptSearch.Query.normalized(" Flock ") == "Flock")
    }

    @Test func lettersMatchInEitherCase() {
        #expect(found("flock", inTranscript: #"{"text":"We call FLOCK here"}"#))
        #expect(found("FLOCK", inTranscript: #"{"text":"we call flock here"}"#))
        #expect(found("Flock", inText: "the fLoCk call"))
        #expect(!found("flock", inTranscript: #"{"text":"a flick of the wrist"}"#))
        #expect(!found("flock", inText: "floc k"))
    }

    @Test func aQuoteABackslashAndALineBreakAreFoundInTheirEscapedForms() {
        // On disk the reply `say "hi" to C:\new` is `say \"hi\" to C:\\new`.
        let raw = Said.js(#"say "hi" to C:\new"#)
        #expect(found(#"say "hi""#, inTranscript: raw))
        #expect(found(#"C:\new"#, inTranscript: raw))
        #expect(found(#"to C:\new"#, inTranscript: raw))
        // `\\n` on disk is a backslash and the letter n here, not a line break inside nested JSON: the run of
        // whitespace has to stop in front of it.
        #expect(found(#"see \new"#, inTranscript: Said.js(#"see \new here"#)))
        #expect(found(#"see \new"#, inText: #"see   \new here"#))
        #expect(found("first second", inTranscript: Said.js("first\nsecond")))
        #expect(found("first second", inTranscript: Said.js("first \n\n\t  second")))
        #expect(found("first second", inTranscript: Said.js("first\r\nsecond")))
        #expect(!found("first second", inTranscript: Said.js("firstsecond")))
        // And once more escaped, as inside the JSON a Codex tool call carries as a string.
        let nested = Said.js(#"{"command":"echo \"hi\"\nls C:\\new"}"#)
        #expect(found(#"echo "hi""#, inTranscript: nested))
        #expect(found("\"hi\" ls", inTranscript: nested))
        #expect(found(#"C:\new"#, inTranscript: nested))
        // The decoded text is matched as it reads.
        #expect(found(#"say "hi""#, inText: #"they say "hi" back"#))
        #expect(found("first second", inText: "first\n\n   second"))
        #expect(found(#"C:\new"#, inText: #"open C:\new now"#))
    }

    @Test func nonASCIITextIsFoundRawAndEscaped() {
        #expect(found("锁文件", inTranscript: Said.js("先检查锁文件是否存在")))
        #expect(found("锁文件", inTranscript: Said.asciiJS("先检查锁文件是否存在")), "\\uXXXX from an ASCII-only writer")
        #expect(found("锁文件", inTranscript: Said.asciiJS("先检查锁文件是否存在").uppercased().replacingOccurrences(of: "\\U", with: "\\u")),
                "hex digits in either case")
        #expect(!found("锁文件", inTranscript: Said.js("先检查文件锁")))
        #expect(found("锁文件", inText: "先检查锁文件是否存在"))
        // An accented word: either case, either normal form, raw or escaped.
        #expect(found("café", inTranscript: Said.js("Le CAFÉ est fermé")))
        #expect(found("café", inTranscript: Said.asciiJS("le café est fermé")))
        #expect(found("café", inTranscript: Said.js("le cafe\u{301} est fermé")), "decomposed é")
        #expect(found("café", inText: "Le CAFÉ est fermé"))
        #expect(found("café", inText: "le cafe\u{301} noir"))
        #expect(!found("café", inText: "le cafe noir"), "the search is not accent-blind")
        // Outside the BMP an escaping writer uses a surrogate pair.
        #expect(found("ok 🚀", inTranscript: Said.asciiJS("all ok 🚀 shipped")))
        #expect(found("ok 🚀", inTranscript: Said.js("all ok 🚀 shipped")))
    }

    @Test func aSolidusAndHTMLSensitiveCharactersAreFoundEscapedToo() {
        #expect(found("src/lock.c", inTranscript: #"{"text":"see src\/lock.c"}"#))
        #expect(found("a<b && c", inTranscript: #"{"text":"if a\u003cb \u0026\u0026 c"}"#))
        #expect(found("a<b && c", inTranscript: #"{"text":"if a<b && c"}"#))
    }

    @Test func aMatchIsCountedOncePerPlaceAndIsWholeCharacters() throws {
        let query = try #require(TranscriptSearch.Query("lock"))
        let found = try #require(TranscriptSearch.find(query, in: "lock, Lock and LOCK; unlocked"))
        #expect(found.count == 4)
        #expect(String(found.text[found.range]) == "lock")
        // "cafe" stops between the e and its combining accent in a decomposed "café", and a match that ends inside
        // a character is not one: widened, it found the decomposed spelling and not the precomposed one, while the
        // search says accents are not ignored.
        let plain = try #require(TranscriptSearch.Query("cafe"))
        #expect(TranscriptSearch.find(plain, in: "un cafe\u{301} noir") == nil)
        #expect(TranscriptSearch.find(plain, in: "un café noir") == nil)
        let mixed = try #require(TranscriptSearch.find(plain, in: "cafe\u{301}, CAFE, cafe au lait"))
        #expect(mixed.count == 2 && String(mixed.text[mixed.range]) == "CAFE")
        // The accented word still finds itself in both forms.
        let accented = try #require(TranscriptSearch.Query("café"))
        #expect(TranscriptSearch.find(accented, in: "cafe\u{301} or café")?.count == 2)
        let capped = try #require(TranscriptSearch.find(query, in: String(repeating: "lock ", count: 500), limit: 100))
        #expect(capped.count == 100)
    }
}

// MARK: - Snippets

@Suite struct TranscriptSearchSnippetTests {
    private func snippet(_ text: String, _ query: String) throws -> TranscriptSearch.Snippet {
        let asked = try #require(TranscriptSearch.Query(query))
        let found = try #require(TranscriptSearch.find(asked, in: text))
        return TranscriptSearch.snippet(of: found.text, around: found.range)
    }

    @Test func aMatchAtTheStartOrTheEndOfAShortTextIsNotClipped() throws {
        let start = try snippet("flock takes the lock", "flock")
        #expect(start == TranscriptSearch.Snippet(before: "", match: "flock", after: " takes the lock", clippedStart: false, clippedEnd: false))
        #expect(start.text == "flock takes the lock")
        let end = try snippet("the call is flock", "flock")
        #expect(end == TranscriptSearch.Snippet(before: "the call is ", match: "flock", after: "", clippedStart: false, clippedEnd: false))
        let whole = try snippet("flock", "flock")
        #expect(whole.text == "flock")
    }

    @Test func whitespaceIsDrawnAsOneSpaceAndAMatchMaySpanIt() throws {
        let s = try snippet("we take\n\n   the   flock\tlock  here\n", "flock")
        #expect(s.text == "we take the flock lock here")
        #expect(s.before == "we take the ")
        #expect(!s.clippedStart && !s.clippedEnd, "whitespace beyond the text is not more text")
        let spanning = try snippet("then call the\n    flock wrapper", "the flock")
        #expect(spanning.match == "the flock")
        #expect(spanning.text == "then call the flock wrapper")
    }

    @Test func aLongTextIsClippedOnWordsAndSaysSo() throws {
        let words = (1...120).map { "word\($0)" }
        let text = (words[0..<60] + ["flock"] + words[60...]).joined(separator: " ")
        let s = try snippet(text, "flock")
        #expect(s.clippedStart && s.clippedEnd)
        #expect(s.text.hasPrefix("…word") && s.text.hasSuffix("…"))
        #expect(s.match == "flock")
        // Opened and closed on whole words: every word shown is one of the text's own.
        let shown = (s.before + s.match + s.after).split(separator: " ").map(String.init)
        #expect(shown.allSatisfy { $0 == "flock" || words.contains($0) }, "half a word at an edge: \(shown.first ?? "") … \(shown.last ?? "")")
        #expect(s.before.hasSuffix("word60 ") && s.after.hasPrefix(" word61"))
        #expect(s.text.count <= 70 + 150 + 5 + 2)
        // Text with no spaces to break on is cut where the window falls rather than not at all.
        let unbroken = try snippet(String(repeating: "锁", count: 200) + "文件" + String(repeating: "表", count: 400), "文件")
        #expect(unbroken.clippedStart && unbroken.clippedEnd && unbroken.before.count == 70 && unbroken.after.count == 150)
    }
}

// MARK: - Claude Code

@Suite(.sandboxedWrites) struct TranscriptSearchClaudeTests {
    /// One session in which the word is everywhere: said by the person, said by the agent, passed to a tool,
    /// returned by a tool — and in six places nobody said it.
    private var transcript: [String] {
        [Said.claudeBookkeeping("ai-title", "aiTitle", "Flock call question"),
         Said.claudePrompt("Why does the flock call block here?", minute: 0),
         Said.claudeReply("Because flock takes an exclusive lock by default.", thinking: "the user asks about flock",
                          tool: ("Bash", #"{"command":"man flock | head","description":"Read the manual"}"#), minute: 1),
         Said.claudeToolResult("FLOCK(2)\n\nNAME\n     flock – apply or remove an advisory lock", minute: 2),
         Said.claudeAttachment(#"{"type":"total_tokens_reminder","text":"flock budget reminder"}"#, minute: 3),
         Said.claudeAttachment(#"{"type":"edited_text_file","filename":"/w/flock-notes/lock.c","snippet":"flock(fd, LOCK_EX);"}"#, minute: 3),
         Said.claudePrompt("<local-command-caveat>Caveat: flock output below was generated locally.</local-command-caveat>", minute: 4,
                           flags: #""isMeta":true,"#),
         Said.claudePrompt("<task-notification>\n<summary>Agent finished the flock audit</summary>\n</task-notification>", minute: 5,
                           flags: #""origin":{"kind":"task-notification"},"promptSource":"system","#),
         Said.claudePrompt("This session is being continued. Earlier the user asked about flock.", minute: 6,
                           flags: #""isCompactSummary":true,"isVisibleInTranscriptOnly":true,"#),
         Said.claudeBookkeeping("last-prompt", "lastPrompt", "Why does the flock call block here?")]
    }

    @Test func aPromptAndAReplyAreFoundAndNothingElseIs() throws {
        let result = try Said.search(Said.write(transcript), for: "flock")
        #expect(result.total == 2)
        #expect(result.passages.map(\.speaker) == [.you, .agent])
        #expect(result.passages[0].snippet.text == "Why does the flock call block here?")
        #expect(result.passages[0].snippet.match == "flock")
        #expect(result.passages[1].snippet.text == "Because flock takes an exclusive lock by default.")
        #expect(result.passages.map(\.at) == [Said.date(0), Said.date(1)])
        #expect(result.bytesRead == FS.fileSize(Said.write(transcript)))
    }

    @Test func toolCallsAndToolOutputAreFoundOnlyWithTheSwitchOn() throws {
        let url = Said.write(transcript)
        let result = try Said.search(url, for: "flock", tools: true)
        #expect(result.total == 4)
        #expect(result.passages.map(\.speaker) == [.you, .agent, .toolCall("Bash"), .toolOutput(nil)])
        #expect(result.passages[2].snippet.text == "man flock | head Read the manual")
        #expect(result.passages[3].snippet.text == "FLOCK(2) NAME flock – apply or remove an advisory lock")
        #expect(result.passages[3].occurrences == 2)
        // The result is written twice on its line (`toolUseResult`); it is one passage.
        #expect(try Said.search(url, for: "advisory lock", tools: true).total == 1)
        #expect(try Said.search(url, for: "advisory lock").total == 0)
    }

    /// The word in the project path, the branch, a key, a signature, the thinking, an attachment and the title —
    /// and in nothing anybody said.
    @Test func aMatchOnlyInMetadataIsNotAPassage() throws {
        let lines = [Said.claudeBookkeeping("ai-title", "aiTitle", "Flock call question"),
                     Said.claudePrompt("Why does this call block here?", minute: 0, flags: #""flockMode":"flock","origin":{"kind":"human"},"#),
                     Said.claudeReply("It takes an exclusive lock.", thinking: "flock, obviously", tool: ("Bash", #"{"command":"man 2 open"}"#)),
                     Said.claudeToolResult("OPEN(2)"),
                     Said.claudeAttachment(#"{"type":"skill_listing","content":"flock: file locking helpers","names":["flock"],"skillCount":1}"#)]
        let url = Said.write(lines)
        #expect(TranscriptSearch.Query("flock")!.transcript.matches(try Data(contentsOf: url)), "the fixture holds the word")
        #expect(try Said.search(url, for: "flock").total == 0)
        #expect(try Said.search(url, for: "flock", tools: true).total == 0)
        #expect(try Said.search(url, for: "gitBranch").total == 0, "a key name")
        #expect(try Said.search(url, for: "EuYBCkYI", tools: true).total == 0, "a signature")
    }

    @Test func whatClaudeCodeWrapsAroundTypedTextIsKeptAndWhatItInjectsIsNot() throws {
        #expect(TranscriptSearch.claudeUserWords("<command-message>plan</command-message>\n<command-name>/plan</command-name>\n<command-args>move the flock call</command-args>")
                == "/plan move the flock call")
        #expect(TranscriptSearch.claudeUserWords("<pasted_content lines=\"2\">flock(fd)\nclose(fd)</pasted_content>\nwhy twice?")
                == "flock(fd)\nclose(fd) why twice?")
        #expect(TranscriptSearch.claudeUserWords("<local-command-stdout>flock: ok</local-command-stdout>") == "")
        #expect(TranscriptSearch.claudeUserWords("<system-reminder>flock rules</system-reminder>\n\nand then?") == "and then?")
        #expect(TranscriptSearch.claudeUserWords("<div> does not close, why") == "<div> does not close, why", "an unterminated tag is the person's own text")
        #expect(TranscriptSearch.claudeUserWords("[Request interrupted by user]") == "")
        #expect(TranscriptSearch.claudeUserWords("  plain words  ") == "plain words")

        let lines = [Said.claudePrompt("<command-message>plan</command-message>\n<command-name>/plan</command-name>\n<command-args>move the flock call</command-args>",
                                       minute: 0, flags: ""),
                     Said.claudePrompt("<local-command-stdout>flock: ok</local-command-stdout>", minute: 1, flags: ""),
                     // Typed while a turn was running: Claude Code keeps it as an attachment, not as a user record.
                     Said.claudeAttachment(#"{"type":"queued_command","prompt":"also check flock on NFS","commandMode":"prompt","origin":{"kind":"human"},"timestamp":"\#(Said.stamp(7))"}"#, minute: 2),
                     Said.claudeAttachment(#"{"type":"queued_command","prompt":"<task-notification>flock agent done</task-notification>","commandMode":"task-notification","timestamp":"\#(Said.stamp(8))"}"#, minute: 3)]
        let result = try Said.search(Said.write(lines), for: "flock")
        #expect(result.passages.map(\.snippet.text) == ["/plan move the flock call", "also check flock on NFS"])
        #expect(result.passages.allSatisfy { $0.speaker == .you })
        #expect(result.passages[1].at == Said.date(7), "the time it was typed, not the time it was delivered")
    }

    /// A line past a megabyte is read through its `message` alone; the result is the same passage.
    @Test func aVeryLongRecordIsReadWithoutItsDuplicate() throws {
        let long = String(repeating: "lorem ipsum dolor sit amet ", count: 45_000) + "then flock appears once"
        let url = Said.write([Said.claudePrompt("read the log", minute: 0), Said.claudeToolResult(long, minute: 1),
                              Said.claudeReply("The log mentions flock at the end.", minute: 2)])
        #expect(FS.fileSize(url) > 2 << 20)
        let result = try Said.search(url, for: "flock", tools: true)
        #expect(result.passages.map(\.speaker) == [.toolOutput(nil), .agent])
        #expect(result.passages[0].snippet.clippedStart && result.passages[0].snippet.text.hasSuffix("then flock appears once"))
        #expect(try Said.search(url, for: "flock").total == 1)
    }

    /// The first-bytes test only rules out lines the readers would discard anyway.
    @Test func noLineThatHoldsAPassageIsRuledOutByItsFirstBytes() {
        for tools in [false, true] {
            for line in transcript {
                let data = Data(line.utf8)
                let kept = data.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: tools) }
                if !kept { #expect(TranscriptSearch.claudeSegments(data, includeTools: tools).isEmpty) }
            }
        }
        let result = Data(Said.claudeToolResult("flock").utf8)
        #expect(!result.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: false) })
        #expect(result.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: true) })
    }
}

// MARK: - Codex

@Suite(.sandboxedWrites) struct TranscriptSearchCodexTests {
    private let envelope = "<environment_context>\n  <cwd>/w/flock-notes</cwd>\n  <shell>zsh</shell>\n</environment_context>"

    /// A top-level thread on a current build: every turn in both families.
    private var rollout: [String] {
        [Said.codexMeta(instructions: "You are Codex. Never call flock without a timeout."),
         Said.codexItem(role: "developer", "<permissions instructions>flock is allowed</permissions instructions>", minute: 0),
         Said.codexItem(role: "user", envelope, minute: 0),
         Said.codexItem(role: "user", "Where is flock used in this repo?", minute: 1),
         Said.codexUserEvent("Where is flock used in this repo?", minute: 1),
         Said.codexReasoning(minute: 2),
         Said.codexCall("shell", arguments: #"{"command":["bash","-lc","grep -rn \"flock\" ."]}"#, minute: 3),
         Said.codexOutput("src/lock.c:12: flock(fd, LOCK_EX);", minute: 4),
         Said.codexCommandEvent("src/lock.c:12: flock(fd, LOCK_EX);", minute: 4),
         Said.codexItem(role: "assistant", "flock is used once, in src/lock.c.", minute: 5),
         Said.codexReplyEvent("flock is used once, in src/lock.c.", minute: 5)]
    }

    @Test func aTurnWrittenInBothFamiliesIsOnePassage() throws {
        let result = try Said.search(Said.write(rollout), agent: .codex, for: "flock")
        #expect(result.total == 2, "a prompt and a reply, each written twice")
        #expect(result.passages.map(\.speaker) == [.you, .agent])
        #expect(result.passages.map(\.snippet.text) == ["Where is flock used in this repo?", "flock is used once, in src/lock.c."])
        #expect(result.passages.map(\.at) == [Said.date(1), Said.date(5)])
        // Whichever family is written first.
        var swapped = rollout
        swapped.swapAt(3, 4); swapped.swapAt(9, 10)
        #expect(try Said.search(Said.write(swapped), agent: .codex, for: "flock").total == 2)
        // The older event names.
        var older = rollout
        older[4] = Said.codexLegacyEvent("user_message", "Where is flock used in this repo?")
        older[10] = Said.codexLegacyEvent("agent_message", "flock is used once, in src/lock.c.", minute: 5)
        #expect(try Said.search(Said.write(older), agent: .codex, for: "flock").total == 2)
        // Said twice is two passages, each still counted once.
        let twice = rollout + [Said.codexItem(role: "assistant", "flock is used once, in src/lock.c.", minute: 6),
                               Said.codexReplyEvent("flock is used once, in src/lock.c.", minute: 6)]
        #expect(try Said.search(Said.write(twice), agent: .codex, for: "flock").total == 3)
    }

    @Test func aGoalAfterAnOrdinaryTurnIsSearchableAndIsTheHandoffPrompt() throws {
        let goal = """
        <codex_internal_context source="user_goal">
        User set the goal: "Check the file lock.\\nVerify the deadline."
        User set goal status: "active".
        </codex_internal_context>
        """
        let change = """
        <codex_internal_context source="user_goal">
        User set goal status: "paused".
        </codex_internal_context>
        """
        let url = Said.write(rollout + [Said.codexItem(role: "user", goal, minute: 6),
                                       Said.codexItem(role: "user", change, minute: 7)])
        let result = try Said.search(url, agent: .codex, for: "Verify the deadline")
        #expect(result.passages.map(\.speaker) == [.you])
        #expect(result.passages.first?.at == Said.date(6))
        #expect(try Said.search(url, agent: .codex, for: "goal status").total == 0)
        let last = LastWordsReader.read(Said.record("t1", agent: .codex, path: url.path))
        #expect(last.prompt?.text == "Check the file lock.\nVerify the deadline.")
    }

    @Test func toolCallsAndOutputComeFromOneFamilyWithTheSwitchOn() throws {
        let url = Said.write(rollout)
        let result = try Said.search(url, agent: .codex, for: "flock", tools: true)
        #expect(result.passages.map(\.speaker) == [.you, .toolCall("shell"), .toolOutput(nil), .agent])
        #expect(result.total == 4, "the command's event repeats its output three times and adds nothing")
        // What was passed, as it reads — not as it is escaped inside the `arguments` string.
        #expect(result.passages[1].snippet.text == #"bash -lc grep -rn "flock" ."#)
        #expect(try Said.search(url, agent: .codex, for: #"grep -rn "flock""#, tools: true).total == 1)
        #expect(try Said.search(url, agent: .codex, for: "LOCK_EX").total == 0)
        #expect(try Said.search(url, agent: .codex, for: "LOCK_EX", tools: true).total == 1)
    }

    @Test func instructionsAndInjectedContextAreNotWhatYouSaid() throws {
        let url = Said.write(rollout)
        // The base instructions, the developer message, the environment envelope, the encrypted reasoning.
        #expect(try Said.search(url, agent: .codex, for: "timeout", tools: true).total == 0)
        #expect(try Said.search(url, agent: .codex, for: "permissions instructions", tools: true).total == 0)
        #expect(try Said.search(url, agent: .codex, for: "flock-notes", tools: true).total == 0)
        #expect(try Said.search(url, agent: .codex, for: "gAAAAAB", tools: true).total == 0)
        // A plain-text hand-over Codex put in the user role: the thread records the person's turns as events,
        // so a user item with no event is not the person.
        let handover = rollout + [Said.codexItem(role: "user", "Another language model started this task. Summary: the flock audit is half done.", minute: 7)]
        let result = try Said.search(Said.write(handover), agent: .codex, for: "flock")
        #expect(result.total == 2)
        #expect(!result.passages.contains { $0.snippet.text.contains("Another language model") })
    }

    /// A thread Codex spawned has no user events at all: its task is a `user` item behind the envelope.
    @Test func aSpawnedThreadsTaskIsFoundInItsUserItem() throws {
        let lines = [Said.codexMeta(),
                     Said.codexItem(role: "user", envelope + "\n\nAudit every flock call and report back.", minute: 1),
                     Said.codexItem(role: "assistant", "Three flock calls, all with LOCK_NB.", minute: 2),
                     Said.codexReplyEvent("Three flock calls, all with LOCK_NB.", minute: 2)]
        let result = try Said.search(Said.write(lines), agent: .codex, for: "flock")
        #expect(result.passages.map(\.speaker) == [.you, .agent])
        #expect(result.passages[0].snippet.text == "Audit every flock call and report back.", "the envelope is taken off")
        #expect(TranscriptSearchCopy.speaker(.you, agent: .codex, isChild: true) == "Prompt")
        #expect(!TranscriptSearch.codexHasUserEvents(Data(lines.joined(separator: "\n").utf8)))
        #expect(TranscriptSearch.codexHasUserEvents(Data(rollout.joined(separator: "\n").utf8)))
        // The needle is structure: a transcript that merely quotes it has escaped quotes.
        #expect(!TranscriptSearch.codexHasUserEvents(Data(Said.codexOutput(#"{"type":"UserMessage"}"#).utf8)))
    }

    @Test func noLineThatHoldsAPassageIsRuledOutByItsFirstBytes() {
        for tools in [false, true] {
            for line in rollout + [Said.codexLegacyEvent("user_message", "flock"), Said.codexLegacyEvent("agent_message", "flock")] {
                let data = Data(line.utf8)
                let kept = data.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .codex, includeTools: tools) }
                let segments = TranscriptSearch.codexSegments(data, includeTools: tools)
                if !kept { #expect(segments.isEmpty, "ruled out a line with a segment: \(line.prefix(120))") }
            }
        }
        func kept(_ line: String, tools: Bool) -> Bool {
            Data(line.utf8).withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .codex, includeTools: tools) }
        }
        // Tool output is most of a rollout; without the switch it is never tested, and the event copy never is.
        #expect(!kept(Said.codexOutput("flock"), tools: false) && kept(Said.codexOutput("flock"), tools: true))
        #expect(!kept(Said.codexCommandEvent("flock"), tools: true))
        #expect(!kept(Said.codexReasoning(), tools: true))
        #expect(kept(Said.codexItem(role: "assistant", "flock"), tools: false))
        // A layout this does not recognise is tested rather than skipped.
        #expect(kept(#"{"payload":{"content":[{"text":"flock","type":"output_text"}],"role":"assistant","type":"message"},"timestamp":"t","type":"response_item"}"#, tools: false))
    }
}

// MARK: - Antigravity

@Suite(.sandboxedWrites) struct TranscriptSearchAntigravityTests {
    private var steps: [String] {
        [Said.antigravityPrompt(0, "Is flock safe on NFS?", minute: 1),
         Said.antigravityStep(1, source: "SYSTEM", type: "CONVERSATION_HISTORY", content: "earlier: flock discussion", minute: 1),
         Said.antigravityStep(2, type: "PLANNER_RESPONSE", content: "On NFS, flock is emulated with byte-range locks.", thinking: "flock semantics",
                              toolCalls: [("run_command", ["CommandLine": "man flock", "Cwd": "/w/app"])], minute: 2),
         Said.antigravityStep(3, type: "RUN_COMMAND", content: "flock – apply or remove an advisory lock", minute: 2),
         Said.antigravityStep(4, type: "GENERIC", content: "flock(2) manual page", minute: 3),
         Said.antigravityStep(5, source: "SYSTEM", type: "EPHEMERAL_MESSAGE", content: "flock reminder from Antigravity", minute: 3),
         Said.antigravityPrompt(6, "thanks", minute: 4)]
    }

    @Test func promptsAndRepliesAreFoundAndNothingAntigravityAddedIs() throws {
        let url = Said.antigravity(lines: steps)
        let result = try Said.search(url, agent: .antigravity, for: "flock")
        #expect(result.passages.map(\.speaker) == [.you, .agent])
        #expect(result.passages.map(\.snippet.text) == ["Is flock safe on NFS?", "On NFS, flock is emulated with byte-range locks."])
        #expect(result.passages.map(\.at) == [Said.date(1), Said.date(2)])
        let withTools = try Said.search(url, agent: .antigravity, for: "flock", tools: true)
        #expect(withTools.passages.map(\.speaker) == [.you, .agent, .toolCall("run_command"), .toolOutput("run_command"), .toolOutput(nil)])
        #expect(try Said.search(url, agent: .antigravity, for: "step_index").total == 0, "a key name")
        #expect(try Said.search(url, agent: .antigravity, for: "semantics", tools: true).total == 0, "thinking is not searched")
        #expect(try Said.search(url, agent: .antigravity, for: "metadata", tools: true).total == 0, "the blocks around the prompt are Antigravity's")
    }

    /// `transcript_full.jsonl` holds what `transcript.jsonl` truncates; it is read when it is there.
    @Test func theFullTranscriptIsPreferredAndTheCompactOneIsEnough() throws {
        let folder = TestSandbox.tempDirectory("said-antigravity-pair")
        let both = Said.antigravity("both", lines: [Said.antigravityPrompt(0, "the full flock prompt")], in: folder)
        _ = Said.write([Said.antigravityPrompt(0, "the cut prompt")], "transcript.jsonl", in: folder.appending(path: "brain/both/.system_generated/logs"))
        #expect(try Said.search(both, agent: .antigravity, for: "flock").total == 1)
        let compact = Said.antigravity("compact", lines: [Said.antigravityPrompt(0, "a flock prompt")], name: "transcript.jsonl", in: folder)
        #expect(try Said.search(compact, agent: .antigravity, for: "flock").total == 1)
    }

    /// An older conversation has no transcript beside it; one whose file has gone is gone.
    @Test func aConversationWithNoTranscriptSaysSo() throws {
        let query = try #require(TranscriptSearch.Query("flock"))
        let bare = Said.antigravity("old", lines: nil)
        #expect(TranscriptSearch.search(path: bare.path, agent: .antigravity, query: query) == .notSearched(.noTranscript))
        let gone = bare.deletingLastPathComponent().appending(path: "gone.db")
        #expect(TranscriptSearch.search(path: gone.path, agent: .antigravity, query: query) == .notSearched(.missing))
        #expect(AntigravityConversations.transcript(forConversation: "/elsewhere/x.db") == nil, "only a conversations folder has a brain beside it")
    }

    /// The first-bytes test only rules out lines the reader would discard anyway.
    @Test func noLineThatHoldsAPassageIsRuledOutByItsFirstBytes() {
        for tools in [false, true] {
            for line in steps {
                let data = Data(line.utf8)
                let kept = data.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .antigravity, includeTools: tools) }
                if !kept { #expect(TranscriptSearch.antigravitySegments(data, includeTools: tools).isEmpty, "\(line)") }
            }
        }
        let output = Data(steps[3].utf8)
        #expect(!output.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .antigravity, includeTools: false) })
        #expect(output.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .antigravity, includeTools: true) })
        let system = Data(steps[5].utf8)
        #expect(!system.withUnsafeBytes { TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .antigravity, includeTools: true) })
    }
}

// MARK: - Scans: caps, coverage, cancellation, order

@Suite(.sandboxedWrites) struct TranscriptSearchScanTests {
    @Test func oversizedRecordsAreSkippedRegardlessOfChunkAndNewlinePlacement() throws {
        let short = Said.claudePrompt("flock in the retained prompt")
        let long = Said.claudePrompt("flock " + String(repeating: "x", count: 2_000))
        let miss = Said.claudePrompt(String(repeating: "z", count: 2_000))
        for newline in [true, false] {
            let url = Said.write([short, long, short, miss], newline: newline)
            for chunk in [512, 2_048, 16_384] {
                var limits = TranscriptSearch.Limits.standard
                limits.chunkBytes = chunk
                limits.maxLineBytes = 1_024
                let result = try Said.search(url, for: "flock", limits: limits)
                #expect(result.total == 2, "chunk \(chunk), final newline \(newline)")
                #expect(result.oversizeRecords == 2, "both matching and nonmatching oversized records are gaps")
                #expect(result.bytesRead == FS.fileSize(url))

                // The raw reader without an agent-specific prefilter has the same limit.
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var candidates = 0
                let end = TranscriptSearch.scanLines(handle, pattern: TranscriptSearch.BytePattern("flock", mode: .transcript),
                                                      limits: limits, isCancelled: { false }) { _ in candidates += 1 }
                #expect(candidates == 2)
                #expect(end == .complete(bytes: FS.fileSize(url), oversizeRecords: 2))
            }
        }
    }

    @MainActor @Test func repeatingASearchRetriesFilesThatBecomeReadableWithoutChangingSize() async throws {
        let folder = TestSandbox.tempDirectory("said-retry-read")
        let url = Said.write([Said.claudePrompt("flock is here")], "retry.jsonl", in: folder)
        let record = Said.record("retry", path: url.path)
        let query = try #require(TranscriptSearch.Query("flock"))
        let controller = TranscriptSearchController()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        controller.start(query, scope: [record])
        await controller.settled()
        #expect(controller.findings[record.id]?.outcome == .notSearched(.unreadable))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        controller.start(query, scope: [record])
        await controller.settled()
        #expect(controller.result(for: record)?.total == 1)
    }

    @MainActor @Test func refreshingASearchRetriesARestoredTranscript() async throws {
        let folder = TestSandbox.tempDirectory("said-retry-missing")
        let url = Said.write([Said.claudePrompt("flock is back")], "retry.jsonl", in: folder)
        let record = Said.record("retry", path: url.path)
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        let query = try #require(TranscriptSearch.Query("flock"))
        let controller = TranscriptSearchController()
        controller.start(query, scope: [record])
        await controller.settled()
        #expect(controller.findings[record.id]?.outcome == .notSearched(.missing))
        try data.write(to: url)
        controller.rescope([record])
        await controller.settled()
        #expect(controller.result(for: record)?.total == 1)
    }

    @Test func aSessionKeepsItsFirstTwentyPassagesAndItsTrueTotal() throws {
        let lines = (0..<57).map { Said.claudePrompt("turn \($0): is flock held?", minute: $0 % 60) }
        let result = try Said.search(Said.write(lines), for: "flock")
        #expect(result.total == 57)
        #expect(result.passages.count == 20)
        #expect(result.passages.first?.snippet.text == "turn 0: is flock held?")
        #expect(result.passages.last?.snippet.text == "turn 19: is flock held?")
        #expect(Set(result.passages.map(\.id)).count == 20)
        #expect(TranscriptSearchCopy.passageCount(shown: result.passages.count, total: result.total) == "first 20 of 57 passages")
        #expect(TranscriptSearchCopy.capNote(shown: result.passages.count, total: result.total)
                == "These are the first 20 of 57 passages in this session, oldest first. A longer phrase finds fewer; Reveal in Finder opens the whole transcript.")
        #expect(TranscriptSearchCopy.passageCount(shown: 3, total: 3) == "3 passages")
        #expect(TranscriptSearchCopy.passageCount(shown: 1, total: 1) == "1 passage")
    }

    /// The same answer whatever the read size: lines that straddle reads, a last line with no newline, and a
    /// record too long to buffer, which is skipped and counted while the lines around it are still read.
    @Test func theBufferNeitherLosesNorInventsLines() throws {
        let lines = (0..<40).map { $0 % 4 == 0 ? Said.claudePrompt("turn \($0): flock again", minute: $0) : Said.claudeReply("nothing here \($0)", minute: $0) }
        let url = Said.write(lines, newline: false)
        let whole = try Said.search(url, for: "flock")
        #expect(whole.total == 10)
        for chunk in [61, 256, 4_096] {
            var limits = TranscriptSearch.Limits.standard
            limits.chunkBytes = chunk
            let result = try Said.search(url, for: "flock", limits: limits)
            #expect(result.total == 10 && result.passages == whole.passages, "a \(chunk)-byte read changed the answer")
            #expect(result.bytesRead == FS.fileSize(url))
        }
        var limits = TranscriptSearch.Limits.standard
        limits.chunkBytes = 512
        limits.maxLineBytes = 8_192
        let long = Said.claudePrompt("flock " + String(repeating: "padding ", count: 4_000), minute: 9)
        let withLong = Said.write([lines[0], long, lines[4], long, lines[8]])
        let result = try Said.search(withLong, for: "flock", limits: limits)
        #expect(result.total == 3, "the lines on either side of the long record are still found")
        #expect(result.oversizeRecords == 2)

        // A long line whose first bytes rule it out — a tool result, with the switch off — is let go as it arrives:
        // not held, and not counted as unread. With the switch on the same line is held and searched to its end.
        let output = String(repeating: "log line without the word\n", count: 3_000) + "flock at the very end"
        let mixed = Said.write([lines[0], Said.claudeToolResult(output, minute: 1), lines[4]])
        limits.maxLineBytes = 64_000
        let off = try Said.search(mixed, for: "flock", limits: limits)
        #expect(off.total == 2 && off.oversizeRecords == 0, "the tool result is twice the longest line this may hold, and was never held")
        limits.maxLineBytes = TranscriptSearch.Limits.standard.maxLineBytes
        let on = try Said.search(mixed, for: "flock", tools: true, limits: limits)
        #expect(on.total == 3 && on.passages.map(\.speaker) == [.you, .toolOutput(nil), .you])
        #expect(on.passages[1].snippet.text.hasSuffix("flock at the very end"))
    }

    @Test func databaseBackedAndUnreadableSessionsAreNotSearchedAndSaySo() throws {
        let folder = TestSandbox.tempDirectory("said-coverage")
        let readable = Said.write([Said.claudePrompt("is flock held?")], "a.jsonl", in: folder)
        let locked = Said.write([Said.claudePrompt("is flock held?")], "b.jsonl", in: folder)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        let old = Said.antigravity("old", lines: nil, in: folder)
        let query = try #require(TranscriptSearch.Query("flock"))

        #expect(TranscriptSearch.search(path: "db:opencode:ses_1", agent: .opencode, query: query) == .notSearched(.database))
        #expect(TranscriptSearch.search(path: "db:copilot:abc", agent: .copilot, query: query) == .notSearched(.database))
        #expect(TranscriptSearch.search(path: folder.appending(path: "gone.jsonl").path, agent: .claude, query: query) == .notSearched(.missing))
        #expect(TranscriptSearch.search(path: locked.path, agent: .claude, query: query) == .notSearched(.unreadable))
        #expect(TranscriptSearch.search(path: old.path, agent: .antigravity, query: query) == .notSearched(.noTranscript))
        #expect(TranscriptSearch.search(path: folder.appending(path: "conversations/gone.db").path, agent: .antigravity, query: query) == .notSearched(.missing))

        let scope = [Said.record("a", path: readable.path, minutesAgo: 1), Said.record("b", path: locked.path, minutesAgo: 2),
                     Said.record("c", path: folder.appending(path: "gone.jsonl").path, minutesAgo: 3),
                     Said.record("d", agent: .opencode, path: "db:opencode:ses_1", minutesAgo: 4),
                     Said.record("e", agent: .copilot, path: "db:copilot:abc", minutesAgo: 5),
                     Said.record("f", agent: .copilot, path: "db:copilot:def", minutesAgo: 6)]
        var findings: [String: TranscriptSearch.Finding] = [:]
        for target in TranscriptSearch.pending(in: scope, findings: [:]) {
            findings[target.id] = .init(id: target.id, bytes: target.bytes,
                                        outcome: TranscriptSearch.search(path: target.path, agent: target.agent, query: query))
        }
        let summary = TranscriptSearch.summary(scope: scope, findings: findings)
        #expect(summary.transcripts == 3 && summary.searched == 1 && summary.sessionsMatched == 1 && summary.passages == 1)
        #expect(summary.database == [.opencode: 1, .copilot: 2] && summary.missing == 1 && summary.unreadable == 1)
        #expect(summary.notSearched == 5 && summary.pending == 0 && !summary.coveredEverything)
        #expect(TranscriptSearchCopy.gaps(summary, phase: .finished) == "5 not searched")
        let why = TranscriptSearchCopy.explanation(summary, query: query, phase: .finished)
        #expect(why.contains("1 OpenCode session is kept in OpenCode’s database rather than in a transcript file. Herdway does not search inside it."))
        #expect(why.contains("2 Copilot CLI sessions are kept in Copilot CLI’s database rather than in a transcript file. Herdway does not search inside it."))
        #expect(why.contains("1 transcript could not be read."))
        #expect(why.contains("1 transcript is no longer on disk — deleted or moved since Herdway last scanned."))
        // Before anything is read, a database-backed session is already known not to be searchable.
        let untouched = TranscriptSearch.summary(scope: scope, findings: [:])
        #expect(untouched.pending == 3 && untouched.database == [.opencode: 1, .copilot: 2])
    }

    @Test func aStoppedReadReturnsNothingRatherThanHalfAFile() throws {
        let lines = (0..<400).map { Said.claudePrompt("turn \($0): flock again", minute: $0 % 60) }
        let url = Said.write(lines)
        let query = try #require(TranscriptSearch.Query("flock"))
        var limits = TranscriptSearch.Limits.standard
        limits.chunkBytes = 2_048
        var asked = 0
        let stopped = TranscriptSearch.search(path: url.path, agent: .claude, query: query, limits: limits) { asked += 1; return asked > 3 }
        #expect(stopped == .cancelled)
        #expect(asked == 4, "the stop is honoured at the next read, not at the end of the file")
        // Every line a candidate: the stop is also asked inside a block.
        limits.chunkBytes = 1 << 20
        asked = 0
        #expect(TranscriptSearch.search(path: url.path, agent: .claude, query: query, limits: limits) { asked += 1; return asked > 1 } == .cancelled)
        guard case .searched(let whole) = TranscriptSearch.search(path: url.path, agent: .claude, query: query, limits: limits) else {
            Issue.record("not searched"); return
        }
        #expect(whole.total == 400)
    }

    /// Sessions for the controller tests: `count` Claude transcripts, the even ones holding the word.
    private func corpus(_ count: Int, folder: URL = TestSandbox.tempDirectory("said-corpus")) -> [SessionRecord] {
        (0..<count).map { index in
            let said = index % 2 == 0 ? "session \(index): flock is held" : "session \(index): nothing to see"
            let url = Said.write([Said.claudePrompt(said), Said.claudeReply("noted")], "s\(index).jsonl", in: folder)
            return Said.record("s\(index)", path: url.path, minutesAgo: Double(index))
        }
    }

    @Test func aScanReadsNewestFirstAndTheRowsKeepTheTablesOrder() async throws {
        let records = corpus(9).shuffled()
        let targets = TranscriptSearch.pending(in: records, findings: [:])
        #expect(targets.map(\.id) == (0..<9).map { "claude|s\($0)" }, "newest session first, whatever order the index holds them in")
        let query = try #require(TranscriptSearch.Query("flock"))
        var findings: [String: TranscriptSearch.Finding] = [:]
        // One reader: the order findings arrive in is the order they were asked for.
        var arrived: [String] = []
        for await finding in TranscriptSearch.scan(targets, query: query, workers: 1) {
            arrived.append(finding.id)
            findings[finding.id] = finding
        }
        #expect(arrived == targets.map(\.id))
        let byDate = [KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]
        let listed = SessionsView.rowSet(records, search: "", agent: nil, hideChildRuns: true, showEmpty: true, sortOrder: byDate)
        let rows = SessionsView.rows(found: findings, in: listed).rows
        #expect(rows.map(\.sessionId) == ["s0", "s2", "s4", "s6", "s8"], "the sessions with a passage, newest first")
        // Several readers answer out of order and say the same.
        var parallel: [String: TranscriptSearch.Finding] = [:]
        for await finding in TranscriptSearch.scan(targets, query: query, workers: 4) { parallel[finding.id] = finding }
        #expect(parallel == findings)
    }

    @MainActor @Test func cancellingMidScanLeavesWhatWasReadAndNothingHalfRead() async throws {
        let records = corpus(60)
        let query = try #require(TranscriptSearch.Query("flock"))
        let controller = TranscriptSearchController()
        // The newest twenty are read to the end; then the list widens to all sixty and the search is stopped
        // while the readers for the other forty are at work.
        controller.start(query, scope: Array(records.prefix(20)))
        #expect(controller.phase == .scanning)
        await controller.settled()
        #expect(controller.phase == .finished && controller.findings.count == 20)
        let landed = controller.findings
        controller.rescope(records)
        #expect(controller.phase == .scanning)
        controller.stop()
        #expect(controller.phase == .stopped)
        await controller.settled()
        try await Task.sleep(for: .milliseconds(200))
        #expect(controller.findings == landed, "a finding from the stopped scan landed after the stop")
        #expect(controller.phase == .stopped)
        #expect(!controller.findings.values.contains { $0.outcome == .cancelled })
        let stopped = TranscriptSearch.summary(scope: records, findings: controller.findings)
        #expect(stopped.answered == 20 && stopped.pending == 40 && stopped.sessionsMatched == 10)
        #expect(TranscriptSearchCopy.headline(stopped, query: query, phase: .stopped) == "Stopped after 20 of 60 transcripts · 10 passages in 10 sessions")
        #expect(TranscriptSearchCopy.gaps(stopped, phase: .stopped) == "40 not searched")
        // A filter changed while it is stopped: it stays stopped, and nothing is read behind the person's back.
        controller.rescope(Array(records.prefix(30)))
        await controller.settled()
        #expect(controller.phase == .stopped && controller.findings == landed)
        controller.rescope(records)
        // Continuing reads only what was not reached, and ends where an uninterrupted search ends.
        controller.resume()
        await controller.settled()
        #expect(controller.phase == .finished)
        let fresh = TranscriptSearchController()
        fresh.start(query, scope: records)
        await fresh.settled()
        #expect(controller.findings == fresh.findings)
        #expect(TranscriptSearch.summary(scope: records, findings: fresh.findings).sessionsMatched == 30)
        // Closing forgets everything.
        controller.close()
        #expect(controller.query == nil && controller.findings.isEmpty && controller.phase == .idle)
    }

    @MainActor @Test func changingTheListedSessionsNeverLeavesAStaleResult() async throws {
        let folder = TestSandbox.tempDirectory("said-rescope")
        let claude = corpus(6, folder: folder)
        let codexURL = Said.write([Said.codexItem(role: "user", "flock in codex"), Said.codexUserEvent("flock in codex")], "rollout-x.jsonl", in: folder)
        let codex = Said.record("cx", agent: .codex, path: codexURL.path, minutesAgo: 30)
        let everything = claude + [codex]
        let query = try #require(TranscriptSearch.Query("flock"))
        let byDate = [KeyPathComparator(\SessionRecord.startedAt, order: .reverse)]
        func rows(_ agent: AgentKind?, _ controller: TranscriptSearchController) -> [String] {
            let listed = SessionsView.rowSet(everything, search: "", agent: agent, hideChildRuns: true, showEmpty: true, sortOrder: byDate)
            return SessionsView.rows(found: controller.findings, in: listed).rows.map(\.sessionId)
        }
        func scope(_ agent: AgentKind?) -> [SessionRecord] {
            SessionsView.searchScope(everything, agent: agent, hideChildRuns: true, showEmpty: true).sessions
        }

        // Searched with the agent filter on Claude Code: the Codex session was never read.
        let controller = TranscriptSearchController()
        controller.start(query, scope: scope(.claude))
        await controller.settled()
        #expect(controller.findings.count == 6 && controller.findings["codex|cx"] == nil)
        #expect(rows(.claude, controller) == ["s0", "s2", "s4"])
        // The filter is cleared. Until the Codex session is read the summary counts it as pending, never as "no match".
        let widened = TranscriptSearch.summary(scope: scope(nil), findings: controller.findings)
        #expect(widened.pending == 1 && !widened.coveredEverything)
        #expect(TranscriptSearch.pending(in: scope(nil), findings: controller.findings).map(\.id) == ["codex|cx"], "only the session not read before")
        controller.rescope(scope(nil))
        await controller.settled()
        #expect(controller.phase == .finished)
        #expect(rows(nil, controller) == ["s0", "s2", "s4", "cx"])
        // Narrowing reads nothing: the rows follow the list.
        #expect(TranscriptSearch.pending(in: scope(.codex), findings: controller.findings).isEmpty)
        #expect(rows(.codex, controller) == ["cx"])
        #expect(TranscriptSearch.summary(scope: scope(.codex), findings: controller.findings).transcripts == 1)

        // A transcript that grew since it was read — a session still running. What was found in the shorter file
        // is not shown as what the file holds: its row leaves until it is read again, and it is read again.
        let grown = folder.appending(path: "s0.jsonl")
        let handle = try FileHandle(forWritingTo: grown)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((Said.claudePrompt("and flock once more", minute: 9) + "\n").utf8))
        try handle.close()
        var reindexed = everything
        reindexed[0].transcriptBytes = FS.fileSize(grown)
        let listed = SessionsView.rowSet(reindexed, search: "", agent: nil, hideChildRuns: true, showEmpty: true, sortOrder: byDate)
        #expect(SessionsView.rows(found: controller.findings, in: listed).rows.map(\.sessionId) == ["s2", "s4", "cx"],
                "a row standing on a reading of the shorter file")
        #expect(controller.result(for: reindexed[0]) == nil && controller.result(for: everything[0])?.total == 1)
        #expect(TranscriptSearch.pending(in: listed.rows, findings: controller.findings).map(\.id) == ["claude|s0"])
        let stale = TranscriptSearch.summary(scope: listed.rows, findings: controller.findings)
        #expect(stale.pending == 1 && stale.sessionsMatched == 3 && stale.passages == 3)
        controller.rescope(listed.rows)
        await controller.settled()
        #expect(SessionsView.rows(found: controller.findings, in: listed).rows.map(\.sessionId) == ["s0", "s2", "s4", "cx"])
        #expect(controller.result(for: reindexed[0])?.total == 2)

        // Another question starts from nothing.
        let other = try #require(TranscriptSearch.Query("nothing to see"))
        controller.start(other, scope: scope(nil))
        #expect(controller.findings.isEmpty, "the last question's findings do not answer this one")
        await controller.settled()
        #expect(rows(nil, controller) == ["s1", "s3", "s5"])
        #expect(controller.findings.count == 7 && !controller.findings.values.contains { $0.outcome == .cancelled })
    }

    /// Spawned runs the table hides are not listed, so they are not read — and the result says how many.
    @Test func hiddenSpawnedRunsAreCountedBesideTheResult() throws {
        let folder = TestSandbox.tempDirectory("said-runs")
        let parentURL = Said.write([Said.claudePrompt("start the audit")], "p.jsonl", in: folder)
        let childURL = Said.write([Said.claudePrompt("audit flock"), Said.claudeReply("flock is fine")], "agent-1.jsonl", in: folder)
        let parent = Said.record("p", path: parentURL.path, minutesAgo: 5)
        let child = Said.record("p:agent-1", path: childURL.path, minutesAgo: 4, parent: "p")
        let hidden = SessionsView.searchScope([parent, child], agent: nil, hideChildRuns: true, showEmpty: true)
        #expect(hidden.sessions.map(\.sessionId) == ["p"] && hidden.hiddenRuns == 1)
        let shown = SessionsView.searchScope([parent, child], agent: nil, hideChildRuns: false, showEmpty: true)
        #expect(Set(shown.sessions.map(\.sessionId)) == ["p", "p:agent-1"] && shown.hiddenRuns == 0)

        let query = try #require(TranscriptSearch.Query("flock"))
        let finding = TranscriptSearch.Finding(id: parent.id, bytes: parent.transcriptBytes,
                                               outcome: TranscriptSearch.search(path: parent.transcriptPath, agent: .claude, query: query))
        let summary = TranscriptSearch.summary(scope: hidden.sessions, findings: [parent.id: finding], hiddenRuns: hidden.hiddenRuns)
        #expect(!summary.coveredEverything)
        #expect(TranscriptSearchCopy.gaps(summary, phase: .finished) == "1 spawned run hidden")
        #expect(!TranscriptSearchCopy.headline(summary, query: query, phase: .finished).contains("mentions"))
        #expect(TranscriptSearchCopy.explanation(summary, query: query, phase: .finished)
            .contains("1 spawned run is hidden by Hide spawned runs, so it was not listed and not searched. Show spawned runs to search it too."))
        // In a spawned run the prompt came from the session that spawned it.
        let result = try Said.search(childURL, for: "flock")
        #expect(TranscriptSearchCopy.speaker(result.passages[0].speaker, agent: .claude, isChild: child.isChild) == "Prompt")
        #expect(TranscriptSearchCopy.speaker(result.passages[0].speaker, agent: .claude, isChild: parent.isChild) == "You")
    }

    /// Past the overall cap a session keeps its count and gives its passages up; selecting it reads them again.
    @MainActor @Test func theOverallCapReleasesPassagesAndSelectingASessionReadsThemAgain() async throws {
        let folder = TestSandbox.tempDirectory("said-cap")
        let records = (0..<4).map { index -> SessionRecord in
            let url = Said.write((0..<3).map { Said.claudePrompt("flock \(index).\($0)", minute: $0) }, "c\(index).jsonl", in: folder)
            return Said.record("c\(index)", path: url.path, minutesAgo: Double(index))
        }
        var limits = TranscriptSearch.Limits.standard
        limits.passagesOverall = 7
        let controller = TranscriptSearchController(limits: limits)
        let query = try #require(TranscriptSearch.Query("flock"))
        controller.start(query, scope: records)
        await controller.settled()
        let results = records.compactMap { controller.result(for: $0) }
        #expect(results.count == 4 && results.allSatisfy { $0.total == 3 }, "every session keeps its true count")
        #expect(results.filter(\.passagesReleased).count == 2 && results.reduce(0) { $0 + $1.passages.count } == 6)
        let summary = TranscriptSearch.summary(scope: records, findings: controller.findings)
        #expect(summary.passages == 12 && summary.sessionsMatched == 4 && summary.released == 2)
        #expect(TranscriptSearchCopy.explanation(summary, query: query, phase: .finished, limits: limits)
            .contains("Passages are kept for the first 7 found. 2 sessions beyond that show their count, and their passages are read again when you select them."))
        let released = try #require(records.first { controller.result(for: $0)?.passagesReleased == true })
        #expect(controller.passages(for: released) == nil, "being read again")
        controller.rereadPassages(for: released)
        await controller.settled()
        #expect(controller.passages(for: released)?.passages.count == 3)
        let kept = try #require(records.first { controller.result(for: $0)?.passagesReleased == false })
        #expect(controller.passages(for: kept)?.passages.count == 3)
    }
}

// MARK: - What the strip says

@Suite struct TranscriptSearchCopyTests {
    private let query = TranscriptSearch.Query("flock")!
    private let withTools = TranscriptSearch.Query("flock", includeTools: true)!

    private func summary(transcripts: Int = 640, searched: Int = 640, bytes: Int64 = 2_100_000_000, sessions: Int = 0, passages: Int = 0,
                         database: [AgentKind: Int] = [:], unreadable: Int = 0, pending: Int = 0, hiddenRuns: Int = 0) -> TranscriptSearch.Summary {
        var s = TranscriptSearch.Summary()
        s.transcripts = transcripts; s.searched = searched; s.searchedBytes = bytes
        s.sessionsMatched = sessions; s.passages = passages
        s.database = database; s.unreadable = unreadable; s.pending = pending; s.hiddenRuns = hiddenRuns
        return s
    }

    @Test func theOfferSaysWhatWouldBeSearched() {
        #expect(TranscriptSearchCopy.action == "Search inside transcripts")
        #expect(TranscriptSearchCopy.offer(query, listed: 640) == "for “flock” in what you and the agents said · 640 listed sessions · or press Return")
        #expect(TranscriptSearchCopy.offer(query, listed: 1) == "for “flock” in what you and the agents said · 1 listed session · or press Return")
    }

    @Test func progressIsInPlainWords() {
        let early = summary(searched: 0, bytes: 0, pending: 428)
        #expect(TranscriptSearchCopy.headline(early, query: query, phase: .scanning) == "Searched 212 of 640 transcripts…")
        let some = summary(searched: 212, sessions: 3, passages: 9, pending: 428)
        #expect(TranscriptSearchCopy.headline(some, query: query, phase: .scanning) == "Searched 212 of 640 transcripts… · 9 passages in 3 sessions so far")
        #expect(TranscriptSearchCopy.gaps(some, phase: .scanning) == nil, "nothing is called unread while it is still being read")
        #expect(TranscriptSearchCopy.coverageTail(some, phase: .scanning) == nil)
    }

    @Test func aFinishedReaderDoesNotAnnounceAPartialSummaryAsFinal() {
        let partial = summary(transcripts: 3, searched: 1, database: [.copilot: 1], pending: 2)
        #expect(TranscriptSearchCopy.headline(partial, query: query, phase: .finished) == "Searched 1 of 3 transcripts…")
        #expect(TranscriptSearchCopy.gaps(partial, phase: .finished) == nil)
        #expect(TranscriptSearchCopy.emptyDetail(partial, query: query, phase: .finished)
                == TranscriptSearchCopy.emptyDetail(partial, query: query, phase: .scanning))
        let complete = summary(transcripts: 3, searched: 3, database: [.copilot: 1])
        #expect(TranscriptSearchCopy.headline(complete, query: query, phase: .finished)
                .hasPrefix("No match for “flock” in the 3 transcripts searched"))
    }

    @Test func aResultStatesItsCoverage() {
        let all = summary(sessions: 7, passages: 42)
        #expect(TranscriptSearchCopy.headline(all, query: query, phase: .finished) == "42 passages in 7 sessions")
        #expect(TranscriptSearchCopy.coverageTail(all, phase: .finished) == "searched 640 transcripts (2.1 GB)")
        #expect(TranscriptSearchCopy.gaps(all, phase: .finished) == nil)
        let partial = summary(transcripts: 643, sessions: 7, passages: 42, database: [.opencode: 8, .copilot: 1], unreadable: 3)
        #expect(TranscriptSearchCopy.headline(partial, query: query, phase: .finished) == "42 passages in 7 sessions")
        #expect(TranscriptSearchCopy.gaps(partial, phase: .finished) == "12 not searched")
        let one = summary(transcripts: 1, searched: 1, bytes: 4_096, sessions: 1, passages: 1)
        #expect(TranscriptSearchCopy.headline(one, query: query, phase: .finished) == "1 passage in 1 session")
        #expect(TranscriptSearchCopy.coverageTail(one, phase: .finished) == "searched 1 transcript (4 KB)")
    }

    /// The sentence the screen must not say while anything went unread.
    @Test func nobodySaidItIsOnlyClaimedWhenEverythingListedWasRead() {
        let complete = summary()
        #expect(TranscriptSearchCopy.headline(complete, query: query, phase: .finished) == "No prompt or reply in the listed sessions mentions “flock”")
        #expect(TranscriptSearchCopy.headline(complete, query: withTools, phase: .finished) == "No prompt, reply or tool record in the listed sessions mentions “flock”")
        #expect(TranscriptSearchCopy.coverageTail(complete, phase: .finished) == "searched 640 transcripts (2.1 GB)")
        #expect(TranscriptSearchCopy.emptyDetail(complete, query: query, phase: .finished)
                == "Herdway searched 640 transcripts (2.1 GB). Tool calls and their output were not part of this search.")

        let gaps: [TranscriptSearch.Summary] = [
            summary(transcripts: 643, database: [.opencode: 12]),
            summary(transcripts: 641, unreadable: 1),
            summary(hiddenRuns: 1_388),
            { var s = summary(); s.missing = 2; s.transcripts = 642; return s }(),
            { var s = summary(); s.noTranscript = 1; s.transcripts = 641; return s }(),
            { var s = summary(); s.oversizeRecords = 1; return s }(),
        ]
        for s in gaps {
            for q in [query, withTools] {
                let said = TranscriptSearchCopy.headline(s, query: q, phase: .finished)
                #expect(said == "No match for “flock” in the 640 transcripts searched (2.1 GB)")
                #expect(!said.lowercased().contains("mention"), "claimed nobody said it with something unread")
                #expect(TranscriptSearchCopy.gaps(s, phase: .finished) != nil, "the gap is on the strip, not only behind the ⓘ")
            }
        }
        #expect(TranscriptSearchCopy.gaps(gaps[0], phase: .finished) == "12 not searched")
        #expect(TranscriptSearchCopy.gaps(gaps[2], phase: .finished) == "\(1_388.formatted()) spawned runs hidden")
        #expect(TranscriptSearchCopy.gaps(gaps[5], phase: .finished) == "1 transcript read in part")
        #expect(TranscriptSearchCopy.explanation(gaps[4], query: query, phase: .finished)
            .contains("1 Antigravity conversation has no plain-text transcript beside it, which Antigravity did not write for older conversations, and was not searched."))
        #expect(TranscriptSearchCopy.explanation(gaps[5], query: query, phase: .finished)
            .contains("1 transcript holds a record over 256 MB; that record was skipped and the rest was searched."))
        // What a search reads at all is said once, behind the same ⓘ.
        let scope = TranscriptSearchCopy.explanation(complete, query: query, phase: .finished)
        #expect(scope == ["Searched: what you typed and what the agent replied. Tool calls, their output and what one agent sent another are behind the switch.",
                          "Not searched: the agent’s thinking, system prompts, and context the agent added on its own. A passage is one prompt, reply or tool record that holds the words; upper and lower case are the same.",
                          "Nothing is indexed or copied. Herdway reads the transcripts when you ask and forgets the passages when you close the search."])
        #expect(TranscriptSearchCopy.explanation(complete, query: withTools, phase: .finished).first
                == "Searched: what you typed, what the agent replied, the tools it called with what they returned, and what one agent sent another.")
        #expect(TranscriptSearchCopy.emptyDetail(gaps[0], query: query, phase: .finished)
                == "12 not searched — the ⓘ above says which, and why. Tool calls and their output were not part of this search.")
        #expect(TranscriptSearchCopy.emptyDetail(gaps[0], query: withTools, phase: .finished) == "12 not searched — the ⓘ above says which, and why.")
        #expect(TranscriptSearchCopy.emptyDetail(gaps[0], query: query, phase: .scanning) == "Sessions appear here as passages are found.")
        // Nothing readable at all: only database-backed sessions are listed.
        let none = summary(transcripts: 0, searched: 0, bytes: 0, database: [.copilot: 45])
        #expect(TranscriptSearchCopy.headline(none, query: query, phase: .finished) == "Nothing could be searched for “flock”")
        #expect(TranscriptSearchCopy.gaps(none, phase: .finished) == "45 not searched")
        // Stopped early is a gap too.
        let stopped = summary(searched: 212, pending: 428)
        #expect(TranscriptSearchCopy.headline(stopped, query: query, phase: .stopped) == "Stopped after 212 of 640 transcripts · no match so far")
        #expect(TranscriptSearchCopy.gaps(stopped, phase: .stopped) == "428 not searched")
        #expect(TranscriptSearchCopy.explanation(stopped, query: query, phase: .stopped).contains("428 transcripts had not been reached when you stopped the search."))
    }

    @Test func aPassageSaysWhoAndWhen() {
        #expect(TranscriptSearchCopy.speaker(.you, agent: .claude, isChild: false) == "You")
        #expect(TranscriptSearchCopy.speaker(.agent, agent: .claude, isChild: false) == "Claude Code")
        #expect(TranscriptSearchCopy.speaker(.agent, agent: .antigravity, isChild: false) == "Antigravity")
        #expect(TranscriptSearchCopy.speaker(.toolCall("Bash"), agent: .claude, isChild: false) == "Tool call · Bash")
        #expect(TranscriptSearchCopy.speaker(.toolOutput(nil), agent: .codex, isChild: false) == "Tool output")
        #expect(TranscriptSearchCopy.speaker(.toolOutput("run_command"), agent: .antigravity, isChild: false) == "Tool output · run_command")

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let snippet = TranscriptSearch.Snippet(before: "is ", match: "flock", after: " held?", clippedStart: false, clippedEnd: false)
        let untimed = TranscriptSearch.Passage(id: 0, speaker: .you, at: nil, snippet: snippet, occurrences: 1)
        #expect(TranscriptSearchCopy.caption(untimed) == "time not recorded")
        let many = TranscriptSearch.Passage(id: 1, speaker: .agent, at: nil, snippet: snippet, occurrences: 3)
        #expect(TranscriptSearchCopy.caption(many) == "time not recorded · 3 matches in this reply")
        let capped = TranscriptSearch.Passage(id: 2, speaker: .toolOutput(nil), at: nil, snippet: snippet, occurrences: 100)
        #expect(TranscriptSearchCopy.caption(capped) == "time not recorded · 99+ matches in this tool output")
        #expect(TranscriptSearchCopy.spoken(untimed, agent: .claude, isChild: false) == "You, time not recorded: is flock held?")
        #expect(String(SessionPassagesPane.emphasised(snippet).characters) == "is flock held?")
        #expect(TranscriptSearchCopy.rowBadgeHelp(12) == "12 passages in this session’s transcript")
    }
}

// MARK: - Renders, and the screen itself

@MainActor @Suite(.sandboxedWrites) struct TranscriptSearchScreenTests {
    private func summary(sessions: Int, passages: Int, database: [AgentKind: Int] = [:], unreadable: Int = 0, pending: Int = 0,
                         searched: Int = 640) -> TranscriptSearch.Summary {
        var s = TranscriptSearch.Summary()
        s.transcripts = 640; s.searched = searched; s.searchedBytes = Int64(searched) * 3_300_000
        s.sessionsMatched = sessions; s.passages = passages; s.database = database; s.unreadable = unreadable; s.pending = pending
        return s
    }

    /// Every state of the strip, at the narrowest window's pane width, in both appearances. One line each.
    @Test func theStripRendersInEveryState() throws {
        let query = try #require(TranscriptSearch.Query("flock"))
        let states: [(String, TranscriptSearchController.Phase, TranscriptSearch.Summary)] = [
            ("offer", .idle, TranscriptSearch.Summary()),
            ("scanning", .scanning, summary(sessions: 3, passages: 9, pending: 428, searched: 212)),
            ("found", .finished, summary(sessions: 7, passages: 42, database: [.opencode: 8, .copilot: 1], unreadable: 3)),
            ("none", .finished, summary(sessions: 0, passages: 0)),
            ("none-partial", .finished, summary(sessions: 0, passages: 0, database: [.opencode: 12])),
            ("stopped", .stopped, summary(sessions: 3, passages: 9, pending: 428, searched: 212)),
        ]
        for scheme in [ColorScheme.light, .dark] {
            for (name, phase, summary) in states {
                let strip = TranscriptSearchStrip(query: query, phase: phase, summary: summary, listed: 640, includeTools: .constant(false))
                    .padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
                    .preferredColorScheme(scheme)
                // 867 pt is the main pane of the narrowest window (1100 × 760).
                let height = try layout(strip, width: 867, dark: scheme == .dark, name: "transcript-strip-\(name)-\(scheme)")
                #expect(height > 10, "the strip did not lay out at all (\(height) pt)")
                #expect(height < 40, "the \(name) strip is taller than one line at 867 pt (\(height) pt)")
            }
        }
    }

    /// The sentence that says what was not read is never the part that is cut short: at the narrowest pane the
    /// switch's name gives way first.
    @Test func theStrippedSentenceFitsAtTheNarrowestPane() throws {
        let query = try #require(TranscriptSearch.Query("flock"))
        let stopped = summary(sessions: 3, passages: 9, pending: 428, searched: 212)
        func words(width: CGFloat) -> [String] {
            let strip = TranscriptSearchStrip(query: query, phase: .stopped, summary: stopped, listed: 640, includeTools: .constant(false))
                .padding(.horizontal, 12).padding(.vertical, 6)
            let (window, host) = RightClick.host(strip, size: NSSize(width: width, height: 40))
            defer { window.close() }
            return AXTree.words(in: host)
        }
        let roomy = words(width: 1207), narrow = words(width: 867)
        for said in [roomy, narrow] {
            #expect(said.contains("Stopped after 212 of 640 transcripts · 9 passages in 3 sessions"))
            #expect(said.contains("· 428 not searched"))
            #expect(said.contains(TranscriptSearchCopy.toolsSwitch), "the switch keeps its full name for VoiceOver")
        }
    }

    private var passages: [TranscriptSearch.Passage] {
        func snippet(_ before: String, _ after: String, start: Bool = false, end: Bool = false) -> TranscriptSearch.Snippet {
            .init(before: before, match: "flock", after: after, clippedStart: start, clippedEnd: end)
        }
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        return [
            .init(id: 0, speaker: .you, at: at, snippet: snippet("Why does the ", " call block here when the daemon is already running?"), occurrences: 1),
            .init(id: 1, speaker: .agent, at: at.addingTimeInterval(40),
                  snippet: snippet("the daemon opens the pid file and takes an exclusive ", " on it, so a second copy waits until the first exits. Passing LOCK_NB makes the call return at once with EWOULDBLOCK instead, which is what the", start: true, end: true), occurrences: 3),
            .init(id: 2, speaker: .toolCall("Bash"), at: at.addingTimeInterval(55), snippet: snippet("man ", " | head -40 Read the manual page"), occurrences: 1),
            .init(id: 3, speaker: .toolOutput(nil), at: nil, snippet: snippet("FLOCK(2) NAME ", " – apply or remove an advisory lock on an open file SYNOPSIS #include <sys/file.h>", end: true), occurrences: 100),
        ]
    }

    @Test func thePassagesPaneRenders() throws {
        let model = FinderFixtures.model(finder: RecordingFinder())
        let query = try #require(TranscriptSearch.Query("flock", includeTools: true))
        let session = Said.record("s1", path: "/t/s1.jsonl", title: "Fix the pid-file race in the daemon")
        let spawned = Said.record("s1:agent-2", agent: .codex, path: "/t/agent-2.jsonl", parent: "s1", title: "explorer · audit")
        for scheme in [ColorScheme.light, .dark] {
            let result = TranscriptSearch.SessionResult(passages: passages, total: 57, bytesRead: 4_096)
            try renderForReview(SessionPassagesPane(session: session, query: query, result: result, total: 57,
                                                    now: Date(timeIntervalSince1970: 1_790_003_600))
                                    .environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 860, height: 340), name: "transcript-passages-\(scheme)")
            try renderForReview(SessionPassagesPane(session: spawned, query: query,
                                                    result: .init(passages: Array(passages.prefix(2)), total: 2, bytesRead: 512), total: 2,
                                                    now: Date(timeIntervalSince1970: 1_790_003_600))
                                    .environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 860, height: 220), name: "transcript-passages-spawned-\(scheme)")
            // A session whose passages the overall cap released, while they are read again.
            try renderForReview(SessionPassagesPane(session: session, query: query, result: nil, total: 57)
                                    .environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 860, height: 240), name: "transcript-passages-rereading-\(scheme)")
            // And one whose transcript had gone by then: said, not waited for.
            try renderForReview(SessionPassagesPane(session: session, query: query, result: nil, total: 57, unreadable: .missing)
                                    .environmentObject(model).background(HerdwayTheme.canvas).preferredColorScheme(scheme),
                                size: NSSize(width: 860, height: 240), name: "transcript-passages-gone-\(scheme)")
        }
    }

    // MARK: The whole screen

    private func settle(_ until: @escaping () -> Bool) async throws {
        for _ in 0..<250 where !until() { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func table(in host: NSView) -> NSTableView? {
        func tables(_ view: NSView) -> [NSTableView] { ((view as? NSTableView).map { [$0] } ?? []) + view.subviews.flatMap(tables) }
        return tables(host).first { $0.tableColumns.count > 5 }
    }

    /// The Passages / Timeline control over the pane, as AppKit holds it.
    private func paneSwitch(in host: NSView) -> NSSegmentedControl? {
        func controls(_ view: NSView) -> [NSSegmentedControl] { ((view as? NSSegmentedControl).map { [$0] } ?? []) + view.subviews.flatMap(controls) }
        return controls(host).first { $0.segmentCount == 2 && $0.label(forSegment: 0) == "Passages" }
    }

    /// Four sessions: two say the word in a prompt or a reply, one only in a tool's output, one lives in a database.
    private func screenModel() -> AppModel {
        let folder = TestSandbox.tempDirectory("said-screen")
        let now = Date()
        func record(_ id: String, agent: AgentKind = .claude, _ lines: [String]?, minutesAgo: Double, title: String) -> SessionRecord {
            let path = lines.map { Said.write($0, "\(id).jsonl", in: folder).path } ?? "db:copilot:\(id)"
            return Said.record(id, agent: agent, path: path, minutesAgo: minutesAgo, title: title, now: now)
        }
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.sessions.sessions = [
            record("pidfile", [Said.claudePrompt("Why does the flock call block here when the daemon is already running?", minute: 0),
                               Said.claudeReply("The daemon takes an exclusive flock on its pid file, so a second copy waits. Pass LOCK_NB to make flock return at once.",
                                                tool: ("Bash", #"{"command":"man flock | head -40"}"#), minute: 1),
                               Said.claudeToolResult("FLOCK(2)\n\nNAME\n     flock – apply or remove an advisory lock on an open file", minute: 2)],
                   minutesAgo: 30, title: "Fix the pid-file race in the daemon"),
            record("rollout", agent: .codex, [Said.codexMeta(), Said.codexItem(role: "user", "Where is flock used in this repo?"),
                                              Said.codexUserEvent("Where is flock used in this repo?"),
                                              Said.codexItem(role: "assistant", "Once, in src/lock.c.", minute: 2), Said.codexReplyEvent("Once, in src/lock.c.", minute: 2)],
                   minutesAgo: 90, title: "Audit file locking"),
            record("grep", [Said.claudePrompt("list the lock helpers", minute: 0), Said.claudeReply("Listing them now.", tool: ("Bash", #"{"command":"ls src"}"#), minute: 1),
                            Said.claudeToolResult("flock.c\nlockf.c", minute: 2)],
                   minutesAgo: 200, title: "Flock helpers inventory"),
            record("copilot1", agent: .copilot, nil, minutesAgo: 300, title: "Review the flock patch"),
        ]
        model.sessions.indexedAt = now
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        return model
    }

    /// With "flock" in the field the table is the title filter's, as it always was, and a strip offers to read
    /// the transcripts. Pressing it lists the sessions with a passage instead; the strip states what was read
    /// and what was not; a selected row shows its passages; and the ✕ gives the table back to the title filter.
    @Test func theScreenListsTheSessionsThatSaidItAndShowsWhatTheySaid() async throws {
        let model = screenModel()
        let (window, host) = RightClick.host(SessionsView(search: "flock").environmentObject(model)
                                                .background(HerdwayTheme.canvas), size: NSSize(width: 1207, height: 852))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return self.table(in: host)?.numberOfRows == 2 }
        #expect(table(in: host)?.numberOfRows == 2, "the title filter: the two sessions titled with the word")
        #expect(!AXTree.words(in: host).contains { $0.contains("passages in") || $0.hasPrefix("Searched ") }, "nothing is read until asked")
        let offer = "Search conversations"
        #expect(AXTree.press(offer, in: host), "no offer to search inside transcripts: \(AXTree.words(in: host).suffix(30))")
        try await settle { AXTree.words(in: host).contains { $0.hasPrefix("3 passages in 2 sessions") } }
        host.layoutSubtreeIfNeeded()
        #expect(table(in: host)?.numberOfRows == 2, "the two sessions where it was said; not the tool-output one, not the database one")
        try await settle { AXTree.words(in: host).contains { $0.hasPrefix("3 passages in 2 sessions") } }
        let words = AXTree.words(in: host)
        #expect(words.contains("3 passages in 2 sessions"), "\(words.filter { $0.contains("passage") || $0.contains("search") })")
        #expect(words.contains { $0.contains("1 not searched") }, "the Copilot session is stated as not searched")

        // Selecting the newest row shows its passages under the table, without the inspector.
        let rows = try #require(table(in: host))
        rows.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains { $0.hasPrefix("You, ") && $0.contains("flock call block") } }
        let spoken = Set(AXTree.words(in: host).filter { $0.contains("flock") && ($0.hasPrefix("You, ") || $0.hasPrefix("Claude Code, ")) })
        #expect(spoken.count == 2, "a prompt and a reply: \(spoken)")

        // The timeline stays one click away, and the passages one click back.
        let panes = try #require(paneSwitch(in: host), "no Passages / Timeline switch under the table")
        #expect(panes.label(forSegment: 1) == "Timeline")
        panes.selectedSegment = 1
        panes.sendAction(panes.action, to: panes.target)
        try await settle { host.layoutSubtreeIfNeeded(); return !AXTree.words(in: host).contains { $0.hasPrefix("You, ") } }
        #expect(!AXTree.words(in: host).contains { $0.hasPrefix("You, ") }, "the timeline took the pane")
        #expect(table(in: host)?.numberOfRows == 2, "and the search is still on")
        panes.selectedSegment = 0
        panes.sendAction(panes.action, to: panes.target)
        try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains { $0.hasPrefix("You, ") } }
        #expect(AXTree.words(in: host).contains { $0.hasPrefix("You, ") })

        // The ✕ ends it: the field still says "flock", so the title filter lists the two sessions titled with it.
        #expect(AXTree.press("End the transcript search", in: host))
        try await settle { host.layoutSubtreeIfNeeded(); return !AXTree.contains("End the transcript search", in: host) && self.table(in: host)?.numberOfRows == 2 }
        #expect(!AXTree.words(in: host).contains { $0.contains("passages in") })
        #expect(AXTree.words(in: host).contains(offer), "the offer is back")
    }

    /// One character matches nearly every transcript and answers nothing: no offer, and Return has nothing to start.
    @Test func aSingleCharacterIsNotOfferedASearch() async throws {
        let model = screenModel()
        let (window, host) = RightClick.host(SessionsView(search: "f", searchingTranscripts: true).environmentObject(model)
                                                .background(HerdwayTheme.canvas), size: NSSize(width: 1207, height: 852))
        defer { window.close() }
        try await settle { host.layoutSubtreeIfNeeded(); return self.table(in: host) != nil }
        try await Task.sleep(for: .milliseconds(200))
        let words = AXTree.words(in: host)
        #expect(!words.contains { $0.hasPrefix(TranscriptSearchCopy.action) || $0.hasPrefix("Searched ") || $0.contains("transcripts searched") })
        #expect(table(in: host)?.numberOfRows == 4, "the title filter alone: all four sessions have an f in their title")
    }

    /// With the passages open, at the 1100 × 760 window's pane size, in both appearances.
    @Test func theScreenRendersWithPassagesOpen() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let model = screenModel()
            let (window, host) = RightClick.host(SessionsView(search: "flock", searchingTranscripts: true).environmentObject(model)
                                                    .background(HerdwayTheme.canvas).preferredColorScheme(scheme), size: NSSize(width: 867, height: 708))
            defer { window.close() }
            try await settle { host.layoutSubtreeIfNeeded(); return self.table(in: host)?.numberOfRows == 2 }
            try #require(table(in: host)).selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            try await settle { host.layoutSubtreeIfNeeded(); return AXTree.words(in: host).contains { $0.hasPrefix("You, ") } }
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
            if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
                let folder = URL(fileURLWithPath: path)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try #require(Snapshotter.capture(window)).write(to: folder.appending(path: "transcript-screen-passages-\(scheme).png"))
            }
        }
    }

    /// Nothing said anywhere readable, and one session nobody could read: the empty table says so in the same words.
    @Test func aSearchWithNoMatchSaysWhatItReadAndOffersTheToolSwitch() async throws {
        let model = screenModel()
        let (window, host) = RightClick.host(SessionsView(search: "zebra crossing", searchingTranscripts: true).environmentObject(model)
                                                .background(HerdwayTheme.canvas), size: NSSize(width: 1207, height: 852))
        defer { window.close() }
        try await settle { AXTree.words(in: host).contains { $0.hasPrefix("No match for “zebra crossing”") } }
        let words = AXTree.words(in: host)
        #expect(words.contains { $0.hasPrefix("No match for “zebra crossing” in the 3 transcripts searched") }, "\(words.suffix(30))")
        #expect(!words.contains { $0.contains("mentions") }, "a database-backed session was not read")
        #expect(!words.contains("No matching sessions"), "the title filter's empty state is not this search's")
        #expect(words.contains(TranscriptSearchCopy.toolsSwitch))
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            for _ in 0..<4 { host.layoutSubtreeIfNeeded(); window.updateConstraintsIfNeeded() }
            try #require(Snapshotter.capture(window)).write(to: URL(fileURLWithPath: path).appending(path: "transcript-screen-none.png"))
        }
    }

    /// The word is only in a spawned run, which the table hides. The empty table says a run went unread and offers
    /// to read it; pressing that lists the run — the list changed under the search, and the search followed it.
    @Test func searchingSpawnedRunsTooReadsWhatTheListGained() async throws {
        let folder = TestSandbox.tempDirectory("said-screen-runs")
        let now = Date()
        let parent = Said.write([Said.claudePrompt("start the audit"), Said.claudeReply("Spawning a helper.")], "p.jsonl", in: folder)
        let child = Said.write([Said.claudePrompt("audit flock usage", flags: ""), Said.claudeReply("flock is called once.")], "agent-1.jsonl", in: folder)
        let model = FinderFixtures.model(finder: RecordingFinder())
        model.sessions.sessions = [Said.record("p", path: parent.path, minutesAgo: 20, title: "Audit the locks", now: now),
                                   Said.record("p:agent-1", path: child.path, minutesAgo: 19, parent: "p", title: "explorer", now: now)]
        model.sessions.indexedAt = now
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = now
        model.rebuildCoverage()
        let (window, host) = RightClick.host(SessionsView(search: "flock", searchingTranscripts: true).environmentObject(model)
                                                .background(HerdwayTheme.canvas), size: NSSize(width: 1207, height: 852))
        defer { window.close() }
        try await settle { AXTree.words(in: host).contains { $0.hasPrefix("No match for “flock” in the 1 transcript searched") } }
        let before = AXTree.words(in: host)
        #expect(before.contains { $0.hasPrefix("No match for “flock” in the 1 transcript searched") }, "\(before.suffix(20))")
        #expect(before.contains { $0.contains("1 spawned run hidden") }, "the run nobody read is on the strip")
        #expect(AXTree.press("Search spawned runs too", in: host))
        try await settle { host.layoutSubtreeIfNeeded(); return self.table(in: host)?.numberOfRows == 1 }
        #expect(table(in: host)?.numberOfRows == 1)
        try await settle { AXTree.words(in: host).contains("2 passages in 1 session") }
        let after = AXTree.words(in: host)
        #expect(after.contains("2 passages in 1 session"))
        #expect(!after.contains { $0.contains("spawned run hidden") || $0.contains("not searched") }, "everything listed was read")
    }

    /// Lays the view out at a fixed width through auto layout and returns AppKit's height, writing the window out
    /// when `HERDWAY_UI_REVIEW_DIR` asks for it — the same measure `SessionCoverageStripView`'s tests take.
    private func layout(_ root: some View, width: CGFloat, dark: Bool, name: String) throws -> CGFloat {
        let host = NSHostingView(rootView: root)
        host.translatesAutoresizingMaskIntoConstraints = false
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // The host is not the window's content view here, so the scheme it prefers does not reach the window.
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { window.close() }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 120))
        window.contentView = container
        container.addSubview(host)
        NSLayoutConstraint.activate([host.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                                     host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                                     host.topAnchor.constraint(equalTo: container.topAnchor)])
        container.layoutSubtreeIfNeeded()
        if let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] {
            let folder = URL(fileURLWithPath: path)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            window.setContentSize(NSSize(width: width, height: max(host.frame.height, 10)))
            container.layoutSubtreeIfNeeded()
            if let png = Snapshotter.capture(window) { try png.write(to: folder.appending(path: "\(name).png")) }
        }
        return host.frame.height
    }
}

// MARK: - Added when T83 was merged

/// `scanLines` manages its own buffer: it grows it, slides what is left of a line to the front, and hands lines over
/// without copying them. Its line handling is held here to a plain reading of the same file — a few hundred seeded
/// random files, every read size from smaller than a line to larger than the file, with and without the per-line
/// filter — so a slip in that arithmetic fails a test rather than reading past a buffer on someone's transcript.
@Suite(.sandboxedWrites) struct TranscriptScanBufferTests {
    /// Seeded, so a failure names a file that can be built again.
    private struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            var z = state
            z = (z ^ (z >> 33)) &* 0xFF51_AFD7_ED55_8CCD
            return z ^ (z >> 33)
        }
    }

    @Test func everyLineThatHoldsThePatternIsHandedOverOnceAndWhole() throws {
        var generator = Generator(state: 0x9E37_79B9_7F4A_7C15)
        let folder = TestSandbox.tempDirectory("said-buffer")
        let pattern = TranscriptSearch.BytePattern("needle", mode: .transcript)
        for round in 0..<60 {
            var lines: [String] = []
            for _ in 0..<Int.random(in: 0...30, using: &generator) {
                let length = [0, 1, 6, 40, 300, 2_047, 2_048, 2_500].randomElement(using: &generator)!
                var line = Array(repeating: Character("x"), count: length)
                if length >= 6, Bool.random(using: &generator) {
                    let at = Int.random(in: 0...(length - 6), using: &generator)
                    line.replaceSubrange(at..<(at + 6), with: Bool.random(using: &generator) ? "needle" : "NeEdLe")
                }
                lines.append(String(line))
            }
            let text = lines.joined(separator: "\n") + (Bool.random(using: &generator) && !lines.isEmpty ? "\n" : "")
            let url = folder.appending(path: "round-\(round).jsonl")
            try Data(text.utf8).write(to: url)
            let expected = lines.filter { $0.lowercased().contains("needle") }
            for chunk in [17, 256, 4_096, 1 << 16] {
                for filtered in [false, true] {
                    var limits = TranscriptSearch.Limits.standard
                    limits.chunkBytes = chunk
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    var handed: [String] = []
                    let end = TranscriptSearch.scanLines(handle, pattern: pattern, limits: limits,
                                                         mayMatter: filtered ? { _ in true } : nil,
                                                         isCancelled: { false }) { handed.append(String(decoding: $0, as: UTF8.self)) }
                    #expect(end == .complete(bytes: Int64(text.utf8.count), oversizeRecords: 0), "round \(round), \(chunk)-byte reads")
                    #expect(handed == expected, "round \(round), \(chunk)-byte reads, filter \(filtered): \(handed.count) lines for \(expected.count)")
                }
            }
        }
    }

    /// A line longer than the buffer may hold is skipped whole, however the reads fall across it, and the lines on
    /// either side are still read — including when the long line is the last and has no newline.
    @Test func aLineTooLongToHoldIsSkippedWholeWhereverTheReadsFall() throws {
        let folder = TestSandbox.tempDirectory("said-buffer")
        let pattern = TranscriptSearch.BytePattern("needle", mode: .transcript)
        let long = "needle " + String(repeating: "y", count: 5_000)
        for (name, lines, newline) in [("middle", ["a needle", long, "b needle"], true), ("last", ["a needle", long], false),
                                       ("first", [long, "b needle"], true), ("only", [long], false)] {
            let url = folder.appending(path: "\(name).jsonl")
            try Data((lines.joined(separator: "\n") + (newline ? "\n" : "")).utf8).write(to: url)
            for chunk in [13, 100, 999, 4_096] {
                var limits = TranscriptSearch.Limits.standard
                limits.chunkBytes = chunk
                limits.maxLineBytes = 1_000
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                var handed: [String] = []
                let end = TranscriptSearch.scanLines(handle, pattern: pattern, limits: limits, isCancelled: { false }) {
                    handed.append(String(decoding: $0, as: UTF8.self))
                }
                // The short lines are always handed over, in order, and nothing that is not a line of the file is.
                let short = lines.filter { $0.count < 1_000 }
                #expect(handed.filter { $0.count < 1_000 } == short, "\(name), \(chunk)-byte reads")
                #expect(handed.allSatisfy(lines.contains), "\(name), \(chunk)-byte reads handed over something that is not a line")
                guard case .complete(_, let oversize) = end else { Issue.record("\(name), \(chunk)-byte reads ended \(end)"); continue }
                // The limit bounds what is held, not what is read: with reads much smaller than it the long line
                // outgrows the buffer before it ends, and is skipped and counted. A read large enough to bring its
                // newline in with it makes it a line like any other, and it is searched.
                if chunk <= 100 {
                    #expect(handed == short && oversize == 1, "\(name), \(chunk)-byte reads: \(handed.count) lines, \(oversize) skipped")
                } else {
                    #expect(oversize + handed.filter { $0.count >= 1_000 }.count == 1, "\(name), \(chunk)-byte reads")
                }
            }
        }
    }
}


// MARK: - 2026-10-04 · what a second reader found (docs/LIVE_PLAN.md §8, T83)

/// Text that is in a transcript but is not anyone speaking to the session, and speech the scan missed. Each was
/// found by an independent reading of this Mac's own transcripts against the rules above.
@Suite(.sandboxedWrites) struct TranscriptSearchSecondReadingTests {
    private final class CancellableReread: @unchecked Sendable {
        private let lock = NSLock()
        private var didStart = false
        private var didCancel = false
        var started: Bool { lock.lock(); defer { lock.unlock() }; return didStart }
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return didCancel }

        func read(isCancelled: () -> Bool) -> TranscriptSearch.Outcome {
            lock.lock(); didStart = true; lock.unlock()
            let deadline = Date().addingTimeInterval(3)
            while !isCancelled(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
            let cancelled = isCancelled()
            lock.lock(); didCancel = cancelled; lock.unlock()
            return cancelled ? .cancelled : .notSearched(.unreadable)
        }
    }

    @MainActor @Test(arguments: ["close", "query", "selection"])
    func leavingAQueryCancelsItsPassageReader(_ change: String) async throws {
        let file = SaidFixtures.write([SaidFixtures.claudePrompt("needle")])
        let record = SaidFixtures.record("cancel-reread", path: file.path)
        let reader = CancellableReread()
        var limits = TranscriptSearch.Limits.standard
        limits.passagesOverall = 0
        let controller = TranscriptSearchController(limits: limits, rereadSearch: { _, _, _, _, cancelled in
            reader.read(isCancelled: cancelled)
        })
        controller.start(try #require(TranscriptSearch.Query("needle")), scope: [record])
        await controller.settled()
        #expect(controller.result(for: record)?.passagesReleased == true)
        controller.rereadPassages(for: record)
        for _ in 0..<100 where !reader.started { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reader.started)
        // Keeping the same row selected must not interrupt its reader.
        controller.cancelReread(except: record.id)
        #expect(!reader.cancelled)
        if change == "query" {
            controller.start(try #require(TranscriptSearch.Query("absent")), scope: [record])
        } else if change == "selection" {
            controller.cancelReread(except: "another-session")
        } else { controller.close() }
        for _ in 0..<100 where !reader.cancelled { try await Task.sleep(for: .milliseconds(10)) }
        #expect(reader.cancelled, "Closing or replacing a search must stop the underlying file reader")
        await controller.settled()
        #expect(controller.reread == nil)
    }

    /// Codex's `agent_message` item is one thread writing to another, in an envelope, its payload mostly
    /// encrypted. It was read as the agent's reply: the envelope's words were passages, and a sub-agent's answer
    /// stood as the parent's own.
    @Test func aMessageBetweenAgentsIsNotTheAgentReplying() throws {
        let envelope = "Message Type: FINAL_ANSWER\nTask name: /root/flock_review\nSender: /root/flock_review\nPayload:\nThe flock parser drops a field."
        let message = #"{"timestamp":"\#(Said.stamp(5))","type":"response_item","payload":{"type":"agent_message","id":"m1","author":"/root/flock_review","recipient":"/root","content":[{"type":"input_text","text":\#(Said.js(envelope))},{"type":"encrypted_content","encrypted_content":"gAAAAB"}]}}"#
        let url = Said.write([Said.codexMeta(), Said.codexUserEvent("review the parser"), message])
        #expect(try Said.search(url, agent: .codex, for: "flock").total == 0, "not speech")
        #expect(try Said.search(url, agent: .codex, for: "Sender", tools: true).total == 0, "the envelope is not what was said")
        let withTools = try Said.search(url, agent: .codex, for: "flock parser", tools: true)
        #expect(withTools.total == 1)
        #expect(withTools.passages.first?.speaker == .toolOutput("message from /root/flock_review"))
        #expect(withTools.passages.first?.snippet.text == "The flock parser drops a field.")
    }

    /// What a Codex client writes above the person's request — the file in the editor, its open tabs, the files
    /// attached — and what an automation writes in a block, are not the person's words.
    @Test func aClientsManifestAndAnAutomationsBlockAreNotThePersonsWords() throws {
        let ide = "# Context from my IDE setup:\n\n## Active file: Sources/Flock.swift\n\n## Open tabs:\n- Flock.swift: Sources/Flock.swift\n\n## My request for Codex:\nrename the parser"
        let files = "# Files mentioned by the user:\n\n## flock.png: /tmp/flock.png\n\n## My request:\nwhy is the chart blank"
        let heartbeat = "<heartbeat>\n<automation_id>flock-nightly</automation_id>\n<instructions>check the flock</instructions>\n</heartbeat>"
        let url = Said.write([Said.codexMeta(),
                              Said.codexItem(role: "user", ide, minute: 1), Said.codexUserEvent(ide, minute: 1),
                              Said.codexLegacyEvent("user_message", files, minute: 3),
                              Said.codexUserEvent(heartbeat, minute: 5)])
        #expect(try Said.search(url, agent: .codex, for: "flock").total == 0)
        let request = try Said.search(url, agent: .codex, for: "rename the parser")
        #expect(request.total == 1, "the request, once, though Codex wrote it twice")
        #expect(request.passages.first?.speaker == .you && request.passages.first?.snippet.text == "rename the parser")
        #expect(try Said.search(url, agent: .codex, for: "chart blank").total == 1)
        // A manifest whose request heading is missing holds nothing typed.
        #expect(TranscriptSearch.codexUserWords("# Files pasted by the user:\n\n## a.txt: /tmp/a.txt") == "")
        #expect(TranscriptSearch.codexUserWords("# A heading I typed\nand a question") == "# A heading I typed\nand a question")
    }

    /// Claude Code hands a fork its directive as a text block beside a tool result. With tool output off the
    /// whole record was let go, and "No prompt or reply mentions…" was said of a run whose prompt did.
    @Test func aForksDirectiveIsAPromptWithToolOutputOff() throws {
        let directive = "<fork-boilerplate>\nYou are a fork.\n</fork-boilerplate>\n\nYour directive: trim the flock parser"
        let record = #"{"parentUuid":"a1","isSidechain":true,"promptId":"p1","type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"Fork started."},{"type":"text","text":\#(Said.js(directive))}]},"uuid":"f1","timestamp":"\#(Said.stamp(1))","userType":"external","cwd":"/w/flock-notes","sessionId":"s1","version":"2.1.287"}"#
        let url = Said.write([record, Said.claudeReply("Trimmed it.")])
        let result = try Said.search(url, for: "flock")
        #expect(result.total == 1)
        #expect(result.passages.first?.speaker == .you)
        #expect(result.passages.first?.snippet.text == "Your directive: trim the flock parser")
        // The tool result beside it stays behind the switch.
        #expect(try Said.search(url, for: "Fork started").total == 0)
        #expect(try Said.search(url, for: "Fork started", tools: true).total == 1)
    }

    @Test func textBesideAToolResultIsSearchableRegardlessOfBlockOrder() throws {
        let text = #"{"type":"text","text":"Please repair the flock parser"}"#
        let result = #"{"tool_use_id":"toolu_1","type":"tool_result","content":"Fork started."}"#
        for blocks in [[text, result], [result, text]] {
            let record = #"{"type":"user","message":{"role":"user","content":[\#(blocks.joined(separator: ","))]},"timestamp":"\#(Said.stamp(1))"}"#
            let line = Data(record.utf8)
            #expect(line.withUnsafeBytes {
                TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: false)
            })
            #expect(TranscriptSearch.claudeSegments(line, includeTools: false).map(\.text) == ["Please repair the flock parser"])
            let url = Said.write([record])
            let found = try Said.search(url, for: "flock")
            #expect(found.total == 1 && found.passages.first?.speaker == .you)
            #expect(try Said.search(url, for: "Fork started").total == 0)
            #expect(try Said.search(url, for: "Fork started", tools: true).total == 1)
        }
    }

    @Test func nestedMCPTextBlocksStayBehindTheToolSwitchAndOutOfTheGapCount() throws {
        let body = #"flock } ] { "type":"text" \\ literal bytes"#
        let nested = #"{"type":"text","text":\#(Said.js(body))}"#
        for blocks in [[nested], [nested, nested]] {
            let result = #"{"tool_use_id":"toolu_1","type":"tool_result","content":[\#(blocks.joined(separator: ","))]}"#
            let record = #"{"type":"user","message":{"role":"user","content":[\#(result)]}}"#
            let line = Data(record.utf8)
            #expect(!line.withUnsafeBytes {
                TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: false)
            })
            #expect(TranscriptSearch.claudeSegments(line, includeTools: false).isEmpty)
            let url = Said.write([record])
            #expect(try Said.search(url, for: "flock").total == 0)
            #expect(try Said.search(url, for: "flock", tools: true).total == 1)
        }

        let long = body + String(repeating: "padding ", count: 2_000)
        let record = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":[{"type":"text","text":\#(Said.js(long))}]}]}}"#
        for newline in [true, false] {
            let url = Said.write([Said.claudePrompt("flock in my prompt"), record], newline: newline)
            for chunk in [512, 8_192, 32_768] {
                var limits = TranscriptSearch.Limits.standard
                limits.chunkBytes = chunk
                limits.maxLineBytes = 4_096
                let off = try Said.search(url, for: "flock", limits: limits)
                #expect(off.total == 1 && off.oversizeRecords == 0, "chunk \(chunk), final newline \(newline)")
                let on = try Said.search(url, for: "flock", tools: true, limits: limits)
                #expect(on.total == 1 && on.oversizeRecords == 1)
            }
        }
    }

    @Test func anUnfamiliarJSONKeySpellingRemainsASpeechCandidate() throws {
        let record = #"{"type":"user","m\u0065ssage":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"Fork started."},{"type":"text","text":"Please repair the flock parser"}]}}"#
        let line = Data(record.utf8)
        #expect(line.withUnsafeBytes {
            TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: false)
        })
        #expect(TranscriptSearch.claudeSegments(line, includeTools: false).map(\.text) == ["Please repair the flock parser"])
        #expect(try Said.search(Said.write([record]), for: "flock").total == 1)
    }

    @Test func aDirectiveBeyondTheBoundedHeadStillFollowsNestedMCPTextBlocks() throws {
        let padding = String(repeating: "x", count: 3_000)
        let directive = "Your directive: repair the flock parser"
        let record = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":[{"type":"text","text":"Fork started."},{"type":"text","text":\#(Said.js(padding))}]},{"type":"text","text":\#(Said.js(directive))}]}}"#
        let line = Data(record.utf8)
        let position = try #require(line.range(of: Data(directive.utf8)))
        #expect(position.lowerBound > TranscriptSearch.claudeHeadBytes)
        #expect(line.withUnsafeBytes {
            TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: false)
        })
        #expect(TranscriptSearch.claudeSegments(line, includeTools: false).map(\.text) == [directive])
        for chunk in [512, 2_048, 8_192] {
            var limits = TranscriptSearch.Limits.standard
            limits.chunkBytes = chunk
            let result = try Said.search(Said.write([record]), for: "flock", limits: limits)
            #expect(result.total == 1 && result.passages.first?.speaker == .you)
            #expect(result.passages.first?.snippet.text == directive)
        }
    }

    @Test func aDirectiveAfterALongPlainStringToolResultIsNeverDropped() throws {
        let padding = String(repeating: "x", count: 3_500)
        let directive = "Your directive: repair the flock parser"
        let record = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":\#(Said.js(padding))},{"type":"text","text":\#(Said.js(directive))}]},"timestamp":"\#(Said.stamp(1))"}"#
        let line = Data(record.utf8)
        let position = try #require(line.range(of: Data(directive.utf8)))
        #expect(position.lowerBound > TranscriptSearch.claudeHeadBytes)
        #expect(line.withUnsafeBytes {
            TranscriptSearch.lineMayMatter($0.bindMemory(to: UInt8.self), agent: .claude, includeTools: false)
        })
        #expect(TranscriptSearch.claudeSegments(line, includeTools: false).map(\.text) == [directive])
        for chunk in [512, 2_048, 8_192] {
            var limits = TranscriptSearch.Limits.standard
            limits.chunkBytes = chunk
            let result = try Said.search(Said.write([record]), for: "flock", limits: limits)
            #expect(result.total == 1 && result.passages.first?.speaker == .you)
            #expect(result.passages.first?.snippet.text == directive)
        }
        // When an oversize record genuinely holds a sibling text directive past maxLineBytes, it is
        // accounted as an oversize gap rather than silently treated as tool-only.
        var tight = TranscriptSearch.Limits.standard
        tight.chunkBytes = 512
        tight.maxLineBytes = 2_048
        let withDirective = try Said.search(Said.write([record]), for: "flock", limits: tight)
        #expect(withDirective.oversizeRecords == 1)
        let toolOnly = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":\#(Said.js(padding))}]},"timestamp":"\#(Said.stamp(1))"}"#
        let withoutDirective = try Said.search(Said.write([toolOnly]), for: "flock", limits: tight)
        #expect(withoutDirective.oversizeRecords == 0)
    }

    /// Claude Code appends its own notes to a tool's output; they are context it added, which the search says it
    /// does not read.
    @Test func aSystemReminderInAToolResultIsNotToolOutput() throws {
        let output = "3 files changed\n\n<system-reminder>This memory about flock is 3 days old.</system-reminder>"
        let url = Said.write([Said.claudePrompt("commit it"), Said.claudeReply("Committing.", minute: 1), Said.claudeToolResult(output)])
        #expect(try Said.search(url, for: "flock", tools: true).total == 0)
        let changed = try Said.search(url, for: "files changed", tools: true)
        #expect(changed.total == 1 && changed.passages.first?.snippet.text == "3 files changed")
        #expect(TranscriptSearch.withoutTaggedBlocks("a <system-reminder>x</system-reminder> b <system-reminder>y", named: "system-reminder")
                == "a  b <system-reminder>y", "an unclosed tag is left as written")
    }

    @MainActor @Test func aSessionsPassagesAreReadAgainWhenItsTranscriptGrowsOrSaysWhyNot() async throws {
        let folder = TestSandbox.tempDirectory("said-reread")
        let first = Said.write([Said.claudePrompt("flock 1", minute: 0), Said.claudePrompt("flock 2", minute: 1)], "a.jsonl", in: folder)
        let second = Said.write([Said.claudePrompt("flock 3", minute: 0)], "b.jsonl", in: folder)
        var limits = TranscriptSearch.Limits.standard
        limits.passagesOverall = 1
        let controller = TranscriptSearchController(limits: limits)
        let query = try #require(TranscriptSearch.Query("flock"))
        var records = [Said.record("b", path: second.path, minutesAgo: 0), Said.record("a", path: first.path, minutesAgo: 1)]
        controller.start(query, scope: records)
        await controller.settled()
        var released = try #require(records.first { controller.result(for: $0)?.passagesReleased == true })
        #expect(released.sessionId == "a")
        controller.rereadPassages(for: released)
        await controller.settled()
        #expect(controller.passages(for: released)?.passages.count == 2)

        // Two more prompts; the index reports the new size and the list is searched again.
        let handle = try FileHandle(forWritingTo: first)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((Said.claudePrompt("flock 4", minute: 2) + "\n" + Said.claudePrompt("flock 5", minute: 3) + "\n").utf8))
        try handle.close()
        records[1] = Said.record("a", path: first.path, minutesAgo: 1)
        released = records[1]
        controller.rescope(records)
        await controller.settled()
        #expect(controller.result(for: released)?.total == 4)
        #expect(controller.passages(for: released) == nil, "the shorter file's passages are not shown for the longer one")
        controller.rereadPassages(for: released)
        await controller.settled()
        #expect(controller.passages(for: released)?.passages.count == 4)

        #expect(controller.rereadFailure(for: released) == nil)
    }

    @MainActor @Test func aSessionWhoseTranscriptHasGoneSaysSoInsteadOfWaiting() async throws {
        let folder = TestSandbox.tempDirectory("said-gone")
        let first = Said.write([Said.claudePrompt("flock 1", minute: 0), Said.claudePrompt("flock 2", minute: 1)], "a.jsonl", in: folder)
        let second = Said.write([Said.claudePrompt("flock 3", minute: 0)], "b.jsonl", in: folder)
        var limits = TranscriptSearch.Limits.standard
        limits.passagesOverall = 1
        let controller = TranscriptSearchController(limits: limits)
        let records = [Said.record("b", path: second.path, minutesAgo: 0), Said.record("a", path: first.path, minutesAgo: 1)]
        controller.start(try #require(TranscriptSearch.Query("flock")), scope: records)
        await controller.settled()
        let released = try #require(records.first { controller.result(for: $0)?.passagesReleased == true })
        try FileManager.default.removeItem(at: first)
        controller.rereadPassages(for: released)
        await controller.settled()
        #expect(controller.passages(for: released) == nil)
        #expect(controller.rereadFailure(for: released) == .missing)
        #expect(TranscriptSearchCopy.rereadFailed(.missing) == "This session’s transcript is no longer on disk, so its passages cannot be shown.")
        // Asked again, it does not read again at the same size.
        controller.rereadPassages(for: released)
        await controller.settled()
        #expect(controller.rereadFailure(for: released) == .missing)
    }
}

// MARK: - Hunt, 2026-10-04

@Suite struct TranscriptSearchHuntTests {
    private func finds(_ query: String, in text: String) throws -> Bool {
        let asked = try #require(TranscriptSearch.Query(query))
        let decoded = TranscriptSearch.find(asked, in: text) != nil
        // The pre-check reads the line as a JSON writer put it on disk; it must not rule out what the reading finds.
        let line = try #require(String(data: JSONSerialization.data(withJSONObject: ["text": text]), encoding: .utf8))
        let raw = asked.transcript.matches(Data(line.utf8))
        #expect(!decoded || raw, "pre-check missed \(query) in \(line)")
        return decoded
    }

    /// Every space the snippet draws as a space can be searched across: macOS writes "10:00 AM" and "32 GB" with a
    /// narrow no-break space.
    @Test func everyWhitespaceTheSnippetCollapsesIsSearchable() throws {
        for space in ["\u{202F}", "\u{2009}", "\u{2003}", "\u{2028}", "\u{0085}", "\u{0B}", "\u{0C}", "\u{1680}", "\u{205F}"] {
            #expect(try finds("10:00 AM", in: "starts at 10:00\(space)AM sharp"), "U+\(String(space.unicodeScalars.first!.value, radix: 16))")
        }
        #expect(try finds("only has 32 GB of memory", in: "this device only has 32\u{202F}GB of memory"))
        // And a pasted query holding one is single-spaced before it is matched.
        #expect(try finds("10:00\u{202F}AM", in: "starts at 10:00 AM sharp"))
    }

    /// A Devanagari vowel sign has no precomposed form: "बात" is a word inside "बातें". The decomposed "café" rule holds.
    @Test func aWordFollowedByAVowelSignIsFound() throws {
        #expect(try finds("बात", in: "ये बातें हैं"))
        #expect(try finds("किताब", in: "दो किताबें"))
        #expect(try finds("लिख", in: "उसने लिखा"))
        let hindi = try #require(TranscriptSearch.Query("बात"))
        let found = try #require(TranscriptSearch.find(hindi, in: "ये बातें हैं"))
        #expect(String(found.text[found.range]) == "बातें", "the highlight is whole characters")
        #expect(try !finds("cafe", in: "un cafe\u{301} noir"))
        #expect(try !finds("하하", in: "하\u{1112}\u{1161}\u{11AB}"), "a decomposed 한 is not 하")
        #expect(try finds("하한", in: "하\u{1112}\u{1161}\u{11AB}"))
    }

    /// Upper and lower case are the same where a letter changes length or form between them.
    @Test func caseIsTheSameForSharpSAndFinalSigma() throws {
        #expect(try finds("STRASSE", in: "die Straße"))
        #expect(try finds("strasse", in: "die Straße"))
        #expect(try finds("FUSSBALL", in: "Fußball"))
        #expect(try finds("Straße", in: "die STRASSE"))
        #expect(try finds("ΟΔΟΣ", in: "η οδος"))
        #expect(try finds("οδοσ", in: "η οδος"))
        #expect(try finds("class", in: "a CLASS"), "two s's are still two s's")
        #expect(try !finds("strase", in: "die Straße"))
    }

    /// Several "space, backslash" pairs against a long run of literal `\n` backtracked for minutes.
    @Test func aQueryOfEscapesDoesNotBacktrackForever() throws {
        let asked = try #require(TranscriptSearch.Query(#"\n \n \n \n \n \n zz"#))
        let reply = String(repeating: #"\n"#, count: 400)
        let line = try #require(String(data: JSONSerialization.data(withJSONObject: ["text": reply]), encoding: .utf8))
        let started = Date()
        #expect(!asked.transcript.matches(Data(line.utf8)))
        #expect(TranscriptSearch.find(asked, in: reply) == nil)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    /// Antigravity records the typed words inside `<USER_REQUEST>` and adds its own blocks after them; a prompt with
    /// no such wrapper is taken whole.
    @Test func antigravityPromptsAreWhatThePersonTyped() {
        #expect(AntigravityConversations.typedText("<USER_REQUEST>\n fix the parser\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal time\n</ADDITIONAL_METADATA>") == "fix the parser")
        #expect(AntigravityConversations.typedText("  plain words  ") == "plain words")
        #expect(AntigravityConversations.typedText("<USER_REQUEST>unterminated") == "<USER_REQUEST>unterminated")
        let line = Data(Said.antigravityStep(0, source: "USER_EXPLICIT", type: "USER_INPUT", content: "<USER_REQUEST>\n \n</USER_REQUEST>").utf8)
        #expect(TranscriptSearch.antigravitySegments(line, includeTools: true).isEmpty, "an empty request says nothing")
    }
}

@Suite(.sandboxedWrites) struct TranscriptSearchJSONSpacingTests {
    private func spaced(_ text: String, sorted: Bool) throws -> String {
        let input: String
        if sorted {
            let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
            input = String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
        } else { input = text }
        var output = "", quoted = false, escaped = false
        for character in input {
            if quoted {
                output.append(character)
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == ":" { output += " \t: \t" }
            else {
                output.append(character)
                if character == "\"" { quoted = true }
            }
        }
        return output
    }

    @Test(arguments: [false, true]) func claudeSpeechAndToolsRemainSearchableWithJSONSpacing(_ sorted: Bool) throws {
        let F = SaidFixtures.self
        let lines = [F.claudePrompt("flock request"),
                     F.claudeReply("flock answer", tool: ("Read", #"{"path":"flock.swift"}"#)),
                     F.claudeToolResult("flock contents")]
        let file = F.write(try lines.map { try spaced($0, sorted: sorted) })
        #expect(try F.search(file, for: "flock").total == 2)
        #expect(try F.search(file, for: "flock", tools: true).total == 4)
    }

    @Test(arguments: [false, true]) func codexSpacingPreservesSpeechDeduplicationAndExcludesInjectedUserItems(_ sorted: Bool) throws {
        let F = SaidFixtures.self
        let lines = [F.codexMeta(), F.codexItem(role: "user", "flock injected context"),
                     F.codexUserEvent("flock request"), F.codexItem(role: "assistant", "flock answer"),
                     F.codexReplyEvent("flock answer"), F.codexCall("read_file", arguments: #"{"path":"flock.swift"}"#),
                     F.codexOutput("flock contents")]
        let spacedLines = try lines.map { try spaced($0, sorted: sorted) }
        #expect(TranscriptSearch.codexHasUserEvents(Data(spacedLines.joined(separator: "\n").utf8)))
        let file = F.write(spacedLines)
        #expect(try F.search(file, agent: .codex, for: "flock").total == 2)
        #expect(try F.search(file, agent: .codex, for: "flock", tools: true).total == 4)
    }

    @Test func aSpacedAntigravitySourceTagDoesNotHideToolOutput() throws {
        let F = SaidFixtures.self
        let tool = F.antigravityStep(1, type: "VIEW_FILE", content: "flock contents")
            .replacingOccurrences(of: #""source":"MODEL""#, with: "\"source\" \t: \t\"MODEL\"")
        let file = F.antigravity(lines: [tool])
        #expect(try F.search(file, agent: .antigravity, for: "flock", tools: true).total == 1)
        #expect(try F.search(file, agent: .antigravity, for: "flock").total == 0)
    }

    @Test func userEventSpacingCanCrossProbeChunksAndTheProbeHonorsItsByteLimit() {
        let prefix = #"{"type":"event_msg","payload":{"type""# + String(repeating: " ", count: 600_000)
        let record = prefix + #": "user_message", "message": "flock request"}}"#
        let file = SaidFixtures.write([record])
        #expect(TranscriptSearch.codexHasUserEvents(at: file, limit: record.utf8.count))
        #expect(!TranscriptSearch.codexHasUserEvents(at: file, limit: prefix.utf8.count))
    }
}
