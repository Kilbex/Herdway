import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Herdway

// T96 (docs/RECORD_PLAN.md §5.2): Claude Code's own recap of a pause — the newest `away_summary` no prompt of its person
// follows — on the Live Runtime card, in the menu bar panel and in the session inspector. Every record below is written
// the way Claude Code 2.1.294 writes it: an `away_summary` carrying the keys all 269 of this Mac's carry, prompts as text
// and as text blocks, tool calls and their results, and the bookkeeping Claude Code appends after a turn.

private let atlas = "/Users/ana/code/atlas-web"
private let noon = Date(timeIntervalSince1970: 1_791_128_400)   // 2026-10-04 12:00:00 UTC

/// A recap as long as this Mac's (171–337 characters once the /config note is off), and so longer than the live line.
private let words = "You asked me to move the billing tables to the new schema. I wrote migration 0042, ran it against the staging copy and all 42 tests pass. The diff is ready for your review in src/db/migrations."
private let writtenAt = "2026-10-09T14:12:03.512Z"
private let written = ClaudeTranscripts.date(writtenAt)!

/// A JSON string literal as Claude Code writes one: slashes left as they are.
private func quoted(_ s: String) -> String {
    String(decoding: (try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
}

enum RecapFixtures {
    static func recap(_ content: String, at timestamp: String? = writtenAt, uuid: String = "r1") -> String {
        let time = timestamp.map { #","timestamp":"\#($0)""# } ?? ""
        return #"{"parentUuid":"a1","isSidechain":false,"type":"system","subtype":"away_summary","content":\#(quoted(content))\#(time),"uuid":"\#(uuid)","isMeta":false,"userType":"external","entrypoint":"cli","cwd":"\#(atlas)","sessionId":"s1","version":"2.1.294","gitBranch":"main"}"#
    }
    static func prompt(_ text: String, blocks: Bool = false) -> String {
        let content = blocks ? #"[{"type":"text","text":\#(quoted(text))}]"# : quoted(text)
        return #"{"parentUuid":"r1","isSidechain":false,"promptId":"p1","type":"user","message":{"role":"user","content":\#(content)},"uuid":"u1","timestamp":"2026-10-09T14:20:00.000Z","permissionMode":"default","userType":"external","entrypoint":"cli","cwd":"\#(atlas)","sessionId":"s1","version":"2.1.294","gitBranch":"main"}"#
    }
    static let assistant = #"{"parentUuid":"u1","isSidechain":false,"message":{"model":"claude-opus-5","id":"msg_1","type":"message","role":"assistant","content":[{"type":"text","text":"The migration is in place and the tests pass."}],"stop_reason":"end_turn","usage":{"input_tokens":5,"cache_read_input_tokens":12000,"output_tokens":100}},"requestId":"req_1","type":"assistant","uuid":"a1","timestamp":"2026-10-09T14:08:00.000Z"}"#
    static let toolUse = #"{"parentUuid":"u1","isSidechain":false,"message":{"model":"claude-opus-5","id":"msg_2","type":"message","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"npm test","description":"Run the tests"}}],"usage":{"input_tokens":5,"cache_read_input_tokens":12400,"output_tokens":40}},"requestId":"req_2","type":"assistant","uuid":"a2","timestamp":"2026-10-09T14:13:00.000Z"}"#
    static let toolResult = #"{"parentUuid":"a2","isSidechain":false,"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_1","type":"tool_result","content":"42 passing","is_error":false}]},"uuid":"u2","timestamp":"2026-10-09T14:13:05.000Z","toolUseResult":{"stdout":"42 passing","stderr":""},"sourceToolAssistantUUID":"a2"}"#
    static let meta = #"{"parentUuid":"a2","isSidechain":false,"type":"user","message":{"role":"user","content":"Base directory for this skill: /Users/ana/.claude/skills/review"},"isMeta":true,"uuid":"u3","timestamp":"2026-10-09T14:13:06.000Z"}"#
    static let compactSummary = #"{"parentUuid":null,"isSidechain":false,"type":"user","message":{"role":"user","content":"This session is being continued from a previous conversation that ran out of context."},"isCompactSummary":true,"isVisibleInTranscriptOnly":true,"uuid":"u4","timestamp":"2026-10-09T14:14:00.000Z"}"#
    static let command = #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"role":"user","content":"<command-name>/compact</command-name>\n            <command-message>compact</command-message>\n            <command-args></command-args>"},"uuid":"u5","timestamp":"2026-10-09T14:14:00.000Z"}"#
    static let taskNotification = #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"role":"user","content":"<task-notification>\n<task-id>bq1</task-id>\n<status>completed</status>\n</task-notification>"},"uuid":"u6","timestamp":"2026-10-09T14:15:00.000Z"}"#
    static let interruption = #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"uuid":"u7","timestamp":"2026-10-09T14:16:00.000Z"}"#
    static let emptyPrompt = #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"role":"user","content":""},"uuid":"u8","timestamp":"2026-10-09T14:16:30.000Z"}"#
    static let bookkeeping = [#"{"parentUuid":"a1","isSidechain":false,"type":"system","subtype":"turn_duration","durationMs":90000,"timestamp":"2026-10-09T14:08:01.000Z","uuid":"d1","isMeta":false}"#,
                              #"{"type":"last-prompt","lastPrompt":"Run the migration","sessionId":"s1"}"#,
                              #"{"type":"cost-state","totalCostUSD":1.2,"sessionId":"s1"}"#]
    /// A record `/branch` copied in from the session it branched from.
    static func copied(_ line: String) -> String {
        String(line.dropLast()) + #","forkedFrom":{"sessionId":"older","messageUuid":"m1"}}"#
    }

    static func data(_ lines: [String], trailingNewline: Bool = true) -> Data {
        Data((lines.joined(separator: "\n") + (trailingNewline ? "\n" : "")).utf8)
    }

    static func write(_ lines: [String], trailingNewline: Bool = true, name: String = "s1") throws -> URL {
        let url = TestSandbox.tempDirectory("recap").appending(path: "\(name).jsonl")
        try data(lines, trailingNewline: trailingNewline).write(to: url)
        return url
    }
}

private typealias F = RecapFixtures

// MARK: - The reader

@Suite struct RecapReaderTests {
    private func newest(_ lines: [String]) -> LiveRecap? { RecapReader.newest(in: F.data(lines)) }

    @Test(arguments: ["away_summary", "tool_use_id"], [false, true])
    func promptsNamedAfterRecordFieldsStillRetireAnEarlierRecap(_ text: String, _ blocks: Bool) {
        let prompt = F.prompt(text, blocks: blocks)
        #expect(RecapReader.step(Data(prompt.utf8)) == .prompt)
        #expect(newest([F.recap(words), prompt]) == nil)
    }

    @Test func whitespaceAroundStructuralKeysDoesNotKeepAnObsoleteRecap() {
        let prompt = #"{"type" : "user", "message": {"role":"user", "content":"Continue the task"}}"#
        #expect(RecapReader.step(Data(prompt.utf8)) == .prompt)
        #expect(newest([F.recap(words), prompt]) == nil)
        let copied = #"{"type":"system","subtype":"away_summary","content":"A different conversation","forkedFrom" : {"sessionId":"original"}}"#
        #expect(RecapReader.step(Data(copied.utf8)) == .copied)
        #expect(newest([copied]) == nil)
    }

    @Test func aTranscriptWithNoRecapHasNone() {
        #expect(newest([F.prompt("Run the migration"), F.toolUse, F.toolResult, F.assistant] + F.bookkeeping) == nil)
        #expect(newest([]) == nil)
        #expect(RecapReader.newest(in: Data()) == nil)
    }

    @Test func aRecapIsReadWithItsOwnTime() {
        let recap = newest([F.prompt("Run the migration"), F.assistant, F.bookkeeping[0], F.recap(words)] + F.bookkeeping.dropFirst())
        #expect(recap == LiveRecap(text: words, at: written))
        // A record without a time still has its words.
        #expect(newest([F.prompt("Run the migration"), F.assistant, F.recap(words, at: nil)]) == LiveRecap(text: words, at: nil))
    }

    /// A recap written before the person's last prompt is about a pause that has ended.
    @Test func aRecapOlderThanTheLastPromptIsNotShown() {
        #expect(newest([F.prompt("Run the migration"), F.assistant, F.recap(words), F.prompt("Now the docs"), F.assistant]) == nil)
        #expect(newest([F.prompt("Run the migration"), F.assistant, F.recap(words), F.prompt("Now the docs", blocks: true)]) == nil)
    }

    @Test(.sandboxedWrites) func aSkillRequestCountsInTheIndexAndHandoff() throws {
        let request = "<command-message>review:check</command-message>\n<command-name>/review:check</command-name>\n<command-args>check the release notes</command-args>"
        let local = "<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>opus</command-args>"
        let lines = [F.recap(words), F.prompt(request, blocks: true), F.meta, F.assistant, F.prompt(local)]
        let session = try #require(ClaudeTranscripts.parse(try F.write(lines)))
        #expect(session.commandsInvoked == ["review:check": 1, "model": 1])
        #expect(session.userMessages == 1)
        #expect(session.firstPrompt == "/review:check check the release notes")
        #expect(session.firstPromptCharacters == "/review:check check the release notes".count)
        #expect(LastWordsReader.read(session).prompt?.text == "/review:check check the release notes")
        #expect(newest(lines) == nil)
        let timeline = TimelineCollector(calibration: ToolTokenCalibration())
        timeline.userText(index: 1, text: request, isMeta: false)
        let item = try #require(timeline.items.first)
        #expect(item.command == "review:check")
        #expect(item.parts.contains { $0.kind == .prompt && $0.tokens > 0 })
        #expect(item.parts.reduce(0) { $0 + $1.tokens } == TokenEstimator.estimate(request))
    }

    @Test(.sandboxedWrites) func aPromptStartingWithPastedContentKeepsThePersonsWords() throws {
        let paste = #"<pasted_content lines="2">first line</pasted_content>"# + "\nexplain this"
        let lines = [F.recap(words), F.prompt(paste), F.taskNotification, F.assistant]
        let session = try #require(ClaudeTranscripts.parse(try F.write(lines)))
        #expect(session.userMessages == 1)
        #expect(session.firstPrompt == "first line explain this")
        #expect(LastWordsReader.read(session).prompt?.text == session.firstPrompt)
        #expect(newest(lines) == nil)
    }

    @Test func theNewestOfSeveralIsTheOne() {
        let first = F.recap("The first recap.", uuid: "r1")
        let second = F.recap("The second recap.", uuid: "r2")
        let third = F.recap("The third recap.", uuid: "r3")
        #expect(newest([F.prompt("a"), F.assistant, first, F.prompt("b"), F.assistant, second, F.assistant, third] + F.bookkeeping)?.text == "The third recap.")
        #expect(newest([F.prompt("a"), F.assistant, first, F.assistant, second])?.text == "The second recap.")
        #expect(newest([F.prompt("a"), first, F.prompt("b"), second, F.prompt("c")]) == nil)
    }

    /// The first three recaps of a session end in an instruction about Claude Code's own terminal. That, and only that,
    /// is taken off.
    @Test func onlyTheTrailingConfigNoteIsTakenOff() {
        func text(_ content: String) -> String? { newest([F.prompt("a"), F.recap(content)])?.text }
        #expect(text(words + RecapReader.configNote) == words)
        #expect(text(words) == words)
        // Anywhere but the end it is the agent's text.
        #expect(text("Before \(RecapReader.configNote) after.") == "Before \(RecapReader.configNote) after.")
        // Once, from the end.
        #expect(text("Done." + RecapReader.configNote + RecapReader.configNote) == "Done." + RecapReader.configNote)
        // Nothing else is trimmed or rewritten.
        #expect(text("  Done.  ") == "  Done.  ")
        #expect(text("Done.  " + RecapReader.configNote) == "Done.  ")
        #expect(text("Done. (disable recaps in /config) ") == "Done. (disable recaps in /config) ")
    }

    /// None of these is a prompt the person typed, so none of them retires the recap before it.
    @Test(arguments: [F.meta, F.compactSummary, F.toolResult, F.toolUse, F.command, F.taskNotification, F.interruption,
                      F.emptyPrompt, F.assistant] + F.bookkeeping)
    func aRecordThatIsNotAPromptLeavesTheRecapStanding(_ after: String) {
        #expect(newest([F.prompt("Run the migration"), F.assistant, F.recap(words), after]) == LiveRecap(text: words, at: written))
    }

    /// A recap with no words in it is passed by, and the one before it — still newer than the last prompt — is shown.
    @Test func aRecapWithNoWordsIsPassedBy() {
        let older = F.recap("The older recap.", uuid: "r1")
        for empty in [F.recap(""), F.recap("   "), F.recap(RecapReader.configNote),
                      #"{"type":"system","subtype":"away_summary","content":42,"timestamp":"2026-10-09T14:12:03.512Z"}"#,
                      #"{"type":"system","subtype":"away_summary","timestamp":"2026-10-09T14:12:03.512Z"}"#] {
            #expect(newest([F.prompt("a"), older, empty])?.text == "The older recap.", "\(empty)")
        }
    }

    /// The words alone are not a record: a prompt that quotes `away_summary` is a prompt, and a record must be a system
    /// record with that subtype. An assistant record whose tool input happens to hold `"type":"user"` is not a prompt.
    @Test func aRecordThatOnlyMentionsARecapIsNotOne() {
        let quoting = F.prompt(#"what is an "away_summary" record?"#)
        #expect(RecapReader.step(Data(quoting.utf8)) == .prompt)
        #expect(newest([F.prompt("a"), F.recap(words), quoting]) == nil)
        let wrongFamily = #"{"type":"attachment","subtype":"away_summary","content":"not a recap"}"#
        #expect(RecapReader.step(Data(wrongFamily.utf8)) == .other)
        let nested = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t9","name":"Write","input":{"content":{"type":"user","text":"x"}}}]}}"#
        #expect(RecapReader.step(Data(nested.utf8)) == .other)
        #expect(newest([F.prompt("a"), F.recap(words), nested])?.text == words)
    }

    /// `/branch` starts a transcript with a copy of the conversation it branched from. A recap in the copy is the other
    /// session's; one the branch wrote itself is its own.
    @Test func aBranchShowsOnlyARecapItWroteItself() {
        let copies = [F.copied(F.prompt("Run the migration")), F.copied(F.assistant), F.copied(F.recap("The older session's recap."))]
        #expect(RecapReader.step(Data(copies[2].utf8)) == .copied)
        #expect(newest(copies) == nil)
        #expect(newest(copies + F.bookkeeping) == nil)
        #expect(newest(copies + [F.prompt("Carry on"), F.assistant, F.recap(words)])?.text == words)
    }

    /// The prompts the reader stops at are the ones the indexer counts, on one fixture with one of every kind of user
    /// record — so the live line, the inspector and Sessions' prompt count cannot disagree about what a prompt is.
    @Test(.sandboxedWrites) func theReaderAndTheIndexerAgreeOnWhatAPromptIs() throws {
        let lines = [F.prompt("Run the migration"), F.toolUse, F.toolResult, F.meta, F.compactSummary, F.command, F.taskNotification,
                     F.interruption, F.emptyPrompt, F.prompt("Now the docs", blocks: true), F.assistant, F.recap(words)] + F.bookkeeping
        let record = try #require(ClaudeTranscripts.parse(try F.write(lines)))
        let prompts = lines.filter { RecapReader.step(Data($0.utf8)) == .prompt }.count
        #expect(prompts == 2)
        #expect(record.userMessages == prompts)
    }
}

// MARK: - Reading a whole transcript backward

@Suite(.sandboxedWrites) struct RecapFileTests {
    private let long = #"{"type":"user","message":{"role":"user","content":[{"tool_use_id":"toolu_9","type":"tool_result","content":"\#(String(repeating: "x", count: 5_000))"}]}}"#

    /// Every line the forward reader hands over, in reverse — whatever the chunk size, across a line longer than a chunk,
    /// a blank line, and a file with or without its last newline.
    @Test(arguments: [1, 7, 64, 1_000, 65_536])
    func theBackwardWalkHandsOverEveryLineTheForwardOneDoes(_ chunk: Int) throws {
        let lines = [F.prompt("Run the migration"), F.toolUse, long, "", F.toolResult, F.recap(words), long] + F.bookkeeping
        for trailing in [true, false] {
            let url = try F.write(lines, trailingNewline: trailing, name: "walk-\(chunk)-\(trailing)")
            var forward: [Data] = []
            #expect(JSONL.forEachLine(at: url) { forward.append(Data($0)); return true })
            var backward: [Data] = []
            #expect(RecapReader.forEachLineBackward(at: url, firstChunk: chunk, maxChunk: chunk * 4) { backward.append(Data($0)); return true })
            #expect(backward == Array(forward.reversed()), "chunk \(chunk), trailing newline \(trailing)")
        }
    }

    @Test func theWalkStopsWhereItIsToldTo() throws {
        let url = try F.write([F.prompt("a"), F.assistant, F.recap(words)])
        var seen = 0
        #expect(RecapReader.forEachLineBackward(at: url) { _ in seen += 1; return false })
        #expect(seen == 1)
    }

    @Test(arguments: [1, 7, 64, 65_536], [false, true])
    func aByteBudgetNeverDeliversAPartialOldestLine(_ chunk: Int, _ trailing: Bool) throws {
        let lines = ["older", "a record crossing the boundary", "newest"]
        let url = try F.write(lines, trailingNewline: trailing)
        let suffixBytes = "newest".utf8.count + (trailing ? 1 : 0)
        for extra in [0, 1, 10] {
            var seen: [String] = []
            let outcome = RecapReader.readBackward(at: url, firstChunk: chunk, maxChunk: chunk,
                                                    byteLimit: suffixBytes + extra) {
                seen.append(String(decoding: $0, as: UTF8.self)); return true
            }
            #expect(outcome == .byteLimit)
            #expect(seen == ["newest"])
        }
        var seen: [String] = []
        let full = RecapReader.readBackward(at: url, firstChunk: chunk, byteLimit: Int(FS.fileSize(url))) {
            seen.append(String(decoding: $0, as: UTF8.self)); return true
        }
        #expect(full == .complete)
        #expect(seen == Array(lines.reversed()))
    }

    @Test func theByteBudgetStopsBeforeAssemblingAnOversizedLine() throws {
        let url = try F.write([String(repeating: "x", count: 1 << 20), "newest"])
        var sizes: [Int] = []
        let outcome = RecapReader.readBackward(at: url, byteLimit: 1_024) {
            sizes.append($0.count); return true
        }
        #expect(outcome == .byteLimit)
        #expect(sizes == [6])
        for limit in [-1, 0] {
            #expect(RecapReader.readBackward(at: url, byteLimit: limit) { _ in
                Issue.record("a zero byte budget delivered a record"); return true
            } == .byteLimit)
        }
    }

    @Test func cancellationInsideAChunkStopsBeforeAnotherRecordIsDelivered() async throws {
        let url = try F.write(["one", "two", "three"])
        let (outcome, count) = await Task.detached {
            var count = 0
            let outcome = RecapReader.readBackward(at: url) { _ in
                count += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
            return (outcome, count)
        }.value
        #expect(outcome == .cancelled)
        #expect(count == 1)
    }

    /// A walk whose task is cancelled stops at its next chunk and says it did not finish.
    @Test func aCancelledWalkStops() async throws {
        let url = try F.write([F.prompt("a")] + Array(repeating: long, count: 40))
        let finished = await Task.detached { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return RecapReader.forEachLineBackward(at: url, firstChunk: 1_024) { _ in true }
        }.value
        #expect(!finished)
    }

    /// The inspector's reading of a whole file is the live reading of a tail that holds all of it.
    @Test func theWholeFileAndAWholeTailAgree() throws {
        let cases: [[String]] = [
            [F.prompt("a"), F.assistant, F.recap(words)] + F.bookkeeping,
            [F.prompt("a"), F.assistant, F.recap(words), F.prompt("b")],
            [F.prompt("a"), F.recap("one"), F.toolUse, F.toolResult, F.recap("two" + RecapReader.configNote), long, long],
            [F.copied(F.recap("theirs")), F.copied(F.prompt("x"))],
            [],
        ]
        for (i, lines) in cases.enumerated() {
            let url = try F.write(lines, name: "agree-\(i)")
            #expect(RecapReader.newest(at: url) == RecapReader.newest(in: F.data(lines)), "case \(i)")
        }
    }

    /// The recap a long session's last turn sits on top of: a megabyte of tool output after it, read back to it.
    @Test func aRecapUnderAMegabyteOfLaterRecordsIsFound() throws {
        let url = try F.write([F.prompt("Run the migration"), F.assistant, F.recap(words)] + Array(repeating: long, count: 210))
        #expect(FS.fileSize(url) > 1_000_000)
        #expect(RecapReader.newest(at: url) == LiveRecap(text: words, at: written))
    }

    @Test func aFileThatCannotBeReadHasNoRecap() {
        #expect(RecapReader.newest(at: TestSandbox.tempDirectory("recap").appending(path: "missing.jsonl")) == nil)
        #expect(!RecapReader.forEachLineBackward(at: TestSandbox.tempDirectory("recap").appending(path: "missing.jsonl")) { _ in true })
    }
}

// MARK: - The words

@Suite struct RecapCopyTests {
    @Test func aRecapThatFitsIsShownWhole() {
        #expect(RecapCopy.cut("Done.") == ("Done.", false))
        let exactly = String(repeating: "a", count: RecapCopy.lineLimit)
        #expect(RecapCopy.cut(exactly) == (exactly, false))
    }

    /// At most 160 characters with the "…", ending on a whole word where one ends near the limit.
    @Test func theLiveLineIsCutAt160Characters() {
        let cut = RecapCopy.cut(words)
        #expect(cut.isCut)
        #expect(cut.text.count <= RecapCopy.lineLimit)
        #expect(cut.text.hasSuffix("…"))
        let kept = String(cut.text.dropLast())
        #expect(words.hasPrefix(kept))
        // On a word boundary: the next character of the recap is a space, and no word is broken.
        #expect(words.dropFirst(kept.count).first == " ")
        #expect(cut.text == "You asked me to move the billing tables to the new schema. I wrote migration 0042, ran it against the staging copy and all 42 tests pass. The diff is ready…")
        // One character over is cut.
        let over = String(repeating: "word ", count: 32) + "x"
        #expect(over.count == RecapCopy.lineLimit + 1)
        #expect(RecapCopy.cut(over).isCut)
    }

    /// A run with no space near the limit — Chinese, Japanese, a long path — is cut at the limit; characters are
    /// counted as a person sees them.
    @Test func aCutWithNoWordBoundaryFallsAtTheLimit() {
        let han = String(repeating: "迁移完成测试通过", count: 30)
        let cut = RecapCopy.cut(han)
        #expect(cut.text.count == RecapCopy.lineLimit)
        #expect(cut.text == String(han.prefix(RecapCopy.lineLimit - 1)) + "…")
        let flags = String(repeating: "🇯🇵", count: 200)
        #expect(RecapCopy.cut(flags).text.count == RecapCopy.lineLimit)
        #expect(RecapCopy.cut(flags).text.hasPrefix("🇯🇵🇯🇵"))
        // A comma or a space before the cut is not left hanging on the "…".
        let listy = String(repeating: "a", count: 150) + ", bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        #expect(RecapCopy.cut(listy).text == String(repeating: "a", count: 150) + "…")
    }

    @Test func theLabelComesFirstEverywhere() throws {
        let recap = LiveRecap(text: words, at: written)
        let now = written.addingTimeInterval(600)
        #expect(RecapCopy.line("Done.") == "Claude Code's recap: Done.")
        #expect(RecapCopy.caption(recap, now: now) == "Claude Code's recap · " + Format.shortDate(written, now: now))
        // Inside a sentence, "today" is a word like any other.
        let when = try #require(RecapCopy.written(recap, now: now))
        #expect(when.hasPrefix("today, ") && Format.shortDate(written, now: now) == "T" + when.dropFirst())
        #expect(RecapCopy.spoken(recap, now: now) == "Claude Code's recap, written \(when): " + words)
        #expect(RecapCopy.about(recap, now: now).hasPrefix("Claude Code's own words, written \(when). "))
        let lastWeek = written.addingTimeInterval(-8 * 86_400)
        #expect(RecapCopy.written(LiveRecap(text: "x", at: lastWeek), now: now) == Format.shortDate(lastWeek, now: now))
        #expect(RecapCopy.caption(LiveRecap(text: "x", at: nil), now: now) == "Claude Code's recap")
        #expect(RecapCopy.spoken(LiveRecap(text: "x", at: nil), now: now) == "Claude Code's recap: x")
        for sentence in [RecapCopy.line("x"), RecapCopy.caption(recap, now: now), RecapCopy.spoken(recap, now: now),
                         RecapCopy.about(recap, now: now), RecapCopy.showAllSpoken, RecapCopy.showLessSpoken] {
            #expect(sentence.contains("Claude Code"), "\(sentence)")
        }
    }

    /// The plan's third rule — no cause, no verdict — and the live surfaces' own: nothing diagnosed, nothing promised.
    @Test func noSentenceJudgesOrPromises() {
        let recap = LiveRecap(text: "x", at: written)
        let sentences = [RecapCopy.label, RecapCopy.heading, RecapCopy.showAll, RecapCopy.showLess, RecapCopy.showAllSpoken,
                         RecapCopy.showLessSpoken, RecapCopy.line("x"), RecapCopy.caption(recap, now: noon), RecapCopy.spoken(recap, now: noon),
                         RecapCopy.about(recap, now: noon), RecapCopy.about(LiveRecap(text: "x", at: nil), now: noon)]
        let banned = ["outage", "down", "unsafe", "dangerous", "safe", "harmless", "stuck", "hung", "frozen", "crashed", "because",
                      "will", "should"]
        for sentence in sentences {
            let lower = sentence.lowercased()
            let wordsIn = Set(lower.split { !$0.isLetter && $0 != "'" }.map(String.init))
            for word in banned { #expect(!wordsIn.contains(word), "\"\(sentence)\" says \"\(word)\"") }
            #expect(!sentence.contains("!"), "\"\(sentence)\"")
        }
    }
}

// MARK: - Live: the sampler, and who sees it

private func live(_ agent: AgentKind = .claude, phase: LiveTurn.Phase?, recap: LiveRecap?) -> LiveSession {
    LiveSession(agent: agent, sessionId: "s1", pid: 4242, name: "Move the billing tables", cwd: atlas, status: "running", startedAt: nil,
                version: nil, transcriptPath: nil, contextTokens: nil, contextWindow: 200_000, usage: nil, costEstimate: nil,
                lastActivity: nil, model: nil, isProcessAlive: true, turn: phase.map { LiveTurn(phase: $0, since: noon) }, recap: recap)
}

@Suite(.sandboxedWrites) struct RecapLiveTests {
    private func claude(status: [String: Any], transcript lines: [String]) throws -> (monitor: ProcessMonitor, transcript: URL) {
        let root = TestSandbox.tempDirectory("recap-live")
        let home = root.appending(path: "claude")
        let sessions = home.appending(path: "sessions")
        let project = home.appending(path: "projects/\(ClaudeConfig.projectDirectoryName(for: root.path))")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        var file: [String: Any] = ["pid": 424_242, "sessionId": "live", "cwd": root.path, "name": "Move the billing tables"]
        file.merge(status) { $1 }
        try JSONSerialization.data(withJSONObject: file).write(to: sessions.appending(path: "424242.json"))
        let transcript = project.appending(path: "live.jsonl")
        try F.data(lines).write(to: transcript)
        let row = ProcessMonitor.PSRow(pid: 424_242, ppid: 1, cpu: 0, rss: 1024, elapsed: 3600, args: "claude")
        return (ProcessMonitor(rows: { _ in [row] }, claudeHome: home, codexHome: root.appending(path: "codex")), transcript)
    }
    private func sample(_ monitor: ProcessMonitor) async throws -> LiveSession {
        try #require(await monitor.sample(inventory: Inventory(), sessions: SessionIndex()).liveSessions.first)
    }
    private let session = [F.prompt("Move the billing tables"), F.toolUse, F.toolResult, F.assistant, F.bookkeeping[0],
                           F.recap(words + RecapReader.configNote)] + F.bookkeeping.dropFirst()

    /// The tail the sampler already reads carries the recap, the /config note taken off, onto a ready session's card.
    @Test func aReadyClaudeSessionCarriesItsRecap() async throws {
        let live = try await sample(try claude(status: ["status": "idle"], transcript: session).monitor)
        #expect(live.recap == LiveRecap(text: words, at: written))
        #expect(live.shownRecap == live.recap)
        let waiting = try await sample(try claude(status: ["status": "waiting", "waitingFor": "permission prompt"], transcript: session).monitor)
        #expect(waiting.shownRecap == LiveRecap(text: words, at: written))
    }

    /// While a turn runs the card shows none, and the prompt that started the turn retires the recap from the reading
    /// as soon as it is in the transcript — read again because the file moved.
    @Test func aWorkingSessionShowsNoneAndItsNextPromptRetiresIt() async throws {
        let fixture = try claude(status: ["status": "busy"], transcript: session)
        let working = try await sample(fixture.monitor)
        #expect(working.recap != nil, "the reading is the transcript's; the state decides what is shown")
        #expect(working.shownRecap == nil)
        let handle = try FileHandle(forWritingTo: fixture.transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((F.prompt("Now the docs") + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: fixture.transcript.path)
        #expect(try await sample(fixture.monitor).recap == nil)
    }

    @Test func aSessionWithNoRecapCarriesNone() async throws {
        let live = try await sample(try claude(status: ["status": "idle"], transcript: [F.prompt("a"), F.assistant] + F.bookkeeping).monitor)
        #expect(live.recap == nil)
        #expect(live.shownRecap == nil)
    }

    /// Codex writes no recap and none is read for it, whatever its rollout holds.
    @Test func noOtherAgentCarriesARecap() async throws {
        let root = TestSandbox.tempDirectory("recap-codex")
        let home = root.appending(path: "codex")
        let locks = home.appending(path: "thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let id = String(repeating: "b", count: 32)
        try "".write(to: locks.appending(path: "\(id).lock"), atomically: true, encoding: .utf8)
        let rollout = home.appending(path: "rollout.jsonl")
        try F.data([#"{"timestamp":"2026-10-09T14:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","duration_ms":1000}}"#,
                    F.recap(words)]).write(to: rollout)
        var index = SessionIndex()
        index.sessions = [FinderFixtures.session(id, agent: .codex, project: "/p/orbit-cli", transcript: rollout.path)]
        let monitor = ProcessMonitor(rows: { _ in [] }, claudeHome: root.appending(path: "claude"), codexHome: home)
        let thread = try #require(await monitor.sample(inventory: Inventory(), sessions: index).liveSessions.first)
        #expect(thread.agent == .codex)
        #expect(thread.recap == nil)
        // And a recap on another agent's session is never shown, however it got there.
        #expect(live(.codex, phase: .ready, recap: LiveRecap(text: words, at: written)).shownRecap == nil)
        #expect(live(.antigravity, phase: nil, recap: LiveRecap(text: words, at: written)).shownRecap == nil)
    }

    /// A recap describes a pause: Ready and Waiting for you show it; Working, and a state Herdway does not know, do not.
    @Test func onlyAStoppedClaudeSessionShowsItsRecap() {
        let recap = LiveRecap(text: words, at: written)
        #expect(live(phase: .ready, recap: recap).shownRecap == recap)
        #expect(live(phase: .waiting, recap: recap).shownRecap == recap)
        #expect(live(phase: .working, recap: recap).shownRecap == nil)
        #expect(live(phase: nil, recap: recap).shownRecap == nil)
        #expect(live(phase: .ready, recap: nil).shownRecap == nil)
    }

    /// Never in a notice: a long turn's end and a wait are announced about a session carrying a recap, and neither
    /// notice holds a word of it.
    @Test func noNoticeCarriesARecap() {
        let recap = LiveRecap(text: words, at: written)
        var watch = LiveNotifier.decide([], watch: LiveWatch(), settings: .init(), now: noon.addingTimeInterval(-60)).watch
        var said: [LiveNotice] = []
        for t in stride(from: 0.0, through: 700, by: 2) {
            let phase: LiveTurn.Phase = t < 400 ? .working : t < 600 ? .ready : .waiting
            let since = noon.addingTimeInterval(t < 400 ? 0 : t < 600 ? 400 : 600)
            var session = live(phase: phase, recap: recap)
            session.turn = LiveTurn(phase: phase, since: since, waitingFor: phase == .waiting ? "permission prompt" : nil)
            let decision = LiveNotifier.decide([session], watch: watch, settings: .init(), now: noon.addingTimeInterval(t))
            watch = decision.watch
            said += decision.deliver
        }
        #expect(said.map(\.kind) == [.finished, .waiting])
        for notice in said {
            #expect(!notice.title.contains("recap") && !notice.body.contains("recap"))
            #expect(!notice.body.contains("0042") && !notice.title.contains("0042"), "\(notice)")
        }
    }

    /// Nothing stores a snapshot today; if one is ever kept, the recap is not in it (RECORD_PLAN §3 rule 4).
    @Test func aRecapIsNeverEncoded() throws {
        var snapshot = RuntimeSnapshot()
        snapshot.liveSessions = [live(phase: .ready, recap: LiveRecap(text: words, at: written))]
        let encoded = try JSONEncoder().encode(snapshot)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains("0042"))
        #expect(text.contains(#""recap":null"#))
        let decoded = try JSONDecoder().decode(RuntimeSnapshot.self, from: encoded)
        #expect(decoded.liveSessions.first?.recap == nil)
        #expect(decoded.liveSessions.first?.name == "Move the billing tables")
    }
}

// MARK: - The surfaces, rendered and walked as VoiceOver walks them

@MainActor
@Suite(.sandboxedWrites, .serialized)
struct RecapSurfaceTests {
    private func host<V: View>(_ view: V, size: NSSize) -> (NSWindow, NSView) {
        let (window, host) = RightClick.host(view, size: size)
        pump(host)
        return (window, host)
    }
    private func pump(_ host: NSView) {
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }
    private func settle(_ host: NSView, until done: () -> Bool) async throws {
        for _ in 0..<150 where !done() {
            pump(host)
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    /// With `HERDWAY_UI_REVIEW_DIR` set, the window as it stands, as a PNG beside the other suites' renders.
    private func keep(_ window: NSWindow, _ name: String) throws {
        guard let path = ProcessInfo.processInfo.environment["HERDWAY_UI_REVIEW_DIR"] else { return }
        let folder = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try #require(Snapshotter.capture(window)).write(to: folder.appending(path: name + ".png"))
    }
    private var readyWithRecap: LiveSession {
        var session = live(phase: .ready, recap: LiveRecap(text: words, at: written))
        session.turn = LiveTurn(phase: .ready, since: noon.addingTimeInterval(-185), ranFor: 845)
        session.contextTokens = 40_500
        session.contextSeries = [12_000, 18_000, 26_000, 40_500]
        return session
    }

    /// The card says whose words these are before the words, to the eye and to VoiceOver; "Show all" is a named control,
    /// and pressing it shows the rest in place.
    @Test func theLiveCardSaysWhoseWordsBeforeTheWords() async throws {
        let model = AppModel()
        let card = LiveSessionCard(session: readyWithRecap, now: noon).environmentObject(model).frame(width: 360).padding(20)
            .background(HerdwayTheme.canvas)
        let (window, root) = host(card, size: NSSize(width: 400, height: 420))
        defer { window.close() }
        let cut = RecapCopy.cut(words).text
        var spoken = AXTree.words(in: root)
        #expect(spoken.contains(RecapCopy.line(cut)), "\(spoken)")
        // No element reads the recap's words without the label before them.
        #expect(spoken.filter { $0.contains("billing tables to the new schema") }.allSatisfy { $0.hasPrefix(RecapCopy.label) }, "\(spoken)")
        #expect(AXTree.controls(in: root).map(\.words).contains([RecapCopy.showAllSpoken]))
        #expect(AXTree.press(RecapCopy.showAllSpoken, in: root))
        try await settle(root) { AXTree.words(in: root).contains(RecapCopy.line(words)) }
        spoken = AXTree.words(in: root)
        #expect(spoken.contains(RecapCopy.line(words)), "\(spoken)")
        #expect(AXTree.controls(in: root).map(\.words).contains([RecapCopy.showLessSpoken]))
        // A working session's card has no recap line, whatever the transcript held.
        var working = readyWithRecap
        working.turn = LiveTurn(phase: .working, since: noon.addingTimeInterval(-60))
        let (other, otherRoot) = host(LiveSessionCard(session: working, now: noon).environmentObject(model).frame(width: 360), size: NSSize(width: 360, height: 300))
        defer { other.close() }
        #expect(!AXTree.words(in: otherRoot).contains { $0.hasPrefix(RecapCopy.label) })
    }

    @Test func theLiveCardRendersInBothAppearances() async throws {
        let model = AppModel()
        for scheme in [ColorScheme.light, .dark] {
            let card = BalancedGrid(minimumItemWidth: 320, spacing: 12) {
                LiveSessionCard(session: readyWithRecap, now: noon)
                LiveSessionCard(session: live(phase: .working, recap: nil), now: noon)
            }
            .padding(20).frame(width: 720).background(HerdwayTheme.canvas).environmentObject(model).preferredColorScheme(scheme)
            try renderForReview(card, size: NSSize(width: 720, height: 340), name: "recap-live-card-\(scheme == .light ? "light" : "dark")")
            // Expanded in place.
            let (window, root) = host(LiveSessionCard(session: readyWithRecap, now: noon).frame(width: 340).padding(20)
                                        .background(HerdwayTheme.canvas).environmentObject(model).preferredColorScheme(scheme),
                                      size: NSSize(width: 380, height: 420))
            defer { window.close() }
            #expect(AXTree.press(RecapCopy.showAllSpoken, in: root))
            try await settle(root) { AXTree.words(in: root).contains(RecapCopy.line(words)) }
            try keep(window, "recap-live-card-expanded-\(scheme == .light ? "light" : "dark")")
        }
    }

    /// The menu bar panel: the recap under its session's row, its "Show all" a control VoiceOver can name and reach.
    @Test func theMenuPanelShowsTheRecapUnderItsRow() async throws {
        let reviewNow = Date(timeIntervalSince1970: 1_790_280_000)
        for scheme in [ColorScheme.light, .dark] {
            // No quota windows, so the Live block is inside the panel's first 600 pt and in the picture.
            let model = AppModel()
            for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
            model.lastRefresh = reviewNow
            model.quotaDisplayDate = reviewNow
            var ready = readyWithRecap
            ready.turn = LiveTurn(phase: .ready, since: reviewNow.addingTimeInterval(-185), ranFor: 845)
            var other = live(phase: .ready, recap: nil)
            other.sessionId = "s2"
            other.pid = 4243
            other.name = "Fix one-cent drift"
            other.cwd = "/Users/ana/code/ledger-api"
            other.turn = LiveTurn(phase: .ready, since: reviewNow.addingTimeInterval(-600))
            var snapshot = RuntimeSnapshot()
            snapshot.liveSessions = [ready, other]
            snapshot.sampledAt = reviewNow
            model.frontmostApp = { 999 }
            // No real process is asked which app it runs in: pids 4242 and 4243 are a fixture's.
            model.hostResolver = { _ in nil }
            model.applyRuntime(snapshot, now: reviewNow)
            let menu = MenuBarDashboard(now: reviewNow, openSection: { _ in }, openQuota: {}, rescan: {}, showingCacheInfo: .constant(false))
                .environmentObject(model).preferredColorScheme(scheme)
            try renderForReview(menu, size: NSSize(width: 392, height: 600), name: "recap-menu-\(scheme == .light ? "light" : "dark")")
            let (window, root) = host(menu, size: NSSize(width: 392, height: 600))
            defer { window.close() }
            let spoken = AXTree.words(in: root)
            #expect(spoken.contains(RecapCopy.line(RecapCopy.cut(words).text)), "\(spoken)")
            // Under its own row: after that session's sentence and before the next one's.
            let row = try #require(spoken.firstIndex { $0.hasPrefix("Move the billing tables, Claude Code: Ready") }, "\(spoken)")
            let recap = try #require(spoken.firstIndex { $0.hasPrefix(RecapCopy.label) })
            let next = try #require(spoken.firstIndex { $0.hasPrefix("Fix one-cent drift, Claude Code: Ready") }, "\(spoken)")
            #expect(row < recap && recap < next, "\(spoken)")
            let controls = AXTree.controls(in: root)
            #expect(controls.map(\.words).contains([RecapCopy.showAllSpoken]))
            #expect(controls.filter(\.words.isEmpty).isEmpty, "controls VoiceOver can only call by their role: \(controls.filter(\.words.isEmpty))")
        }
    }

    private func inspector(_ session: SessionRecord) -> some View {
        Form {
            Section { Text("Move the billing tables to the new schema") } header: { Text("Session") }
            SessionRecapBlock(session: session)
            Section("Tokens") { KeyValue("Total", "1.2M") }
        }
        .formStyle(.grouped)
    }

    /// The inspector reads the transcript when the block is shown and draws the whole recap, its time and the label,
    /// spoken label first.
    @Test func theInspectorBlockShowsTheWholeRecap() async throws {
        let url = try F.write([F.prompt("Move the billing tables"), F.toolUse, F.toolResult, F.assistant,
                               F.recap(words + RecapReader.configNote)] + F.bookkeeping, name: "inspector")
        let session = FinderFixtures.session("s1", project: atlas, transcript: url.path)
        for scheme in [ColorScheme.light, .dark] {
            let (window, root) = host(inspector(session).frame(width: 420).environmentObject(AppModel()).preferredColorScheme(scheme),
                                      size: NSSize(width: 420, height: 560))
            defer { window.close() }
            let isSpoken: (String) -> Bool = { $0.hasPrefix(RecapCopy.label + ", written ") && $0.hasSuffix(": " + words) }
            try await settle(root) { AXTree.words(in: root).contains(where: isSpoken) }
            let spoken = AXTree.words(in: root)
            #expect(spoken.contains(where: isSpoken), "\(spoken)")
            #expect(spoken.contains(RecapCopy.heading), "\(spoken)")
            #expect(spoken.filter { $0.contains("billing tables to the new schema. I wrote") }.allSatisfy { $0.hasPrefix(RecapCopy.label) }, "\(spoken)")
            #expect(!spoken.contains { $0.contains("disable recaps") })
            try keep(window, "recap-inspector-\(scheme == .light ? "light" : "dark")")
        }
    }

    /// Nothing for a session whose last prompt came after its recap, for a spawned run, and for every other agent —
    /// even when its file holds a line shaped like a recap.
    @Test func theInspectorBlockDrawsNothingWithoutAQualifyingRecap() async throws {
        let older = try F.write([F.prompt("a"), F.assistant, F.recap(words), F.prompt("b"), F.assistant], name: "older")
        let withRecap = try F.write([F.prompt("a"), F.assistant, F.recap(words)], name: "with")
        var spawned = FinderFixtures.session("k1", project: atlas, transcript: withRecap.path)
        spawned.parentSessionId = "s1"
        spawned.isSubagent = true
        let cases = [FinderFixtures.session("s1", project: atlas, transcript: older.path),
                     FinderFixtures.session("c1", agent: .codex, project: atlas, transcript: withRecap.path),
                     spawned]
        for session in cases {
            let (window, root) = host(inspector(session).frame(width: 420).environmentObject(AppModel()), size: NSSize(width: 420, height: 400))
            defer { window.close() }
            try await settle(root) { AXTree.words(in: root).contains("Total") }
            for _ in 0..<10 { pump(root); try await Task.sleep(for: .milliseconds(20)) }
            let spoken = AXTree.words(in: root)
            #expect(spoken.contains("Total"), "the inspector was read: \(spoken)")
            #expect(!spoken.contains(RecapCopy.heading), "\(session.id): \(spoken)")
            #expect(!spoken.contains { $0.hasPrefix(RecapCopy.label) }, "\(session.id): \(spoken)")
        }
        #expect(!SessionRecapBlock.reads(cases[1]) && !SessionRecapBlock.reads(cases[2]) && SessionRecapBlock.reads(cases[0]))
    }
}
