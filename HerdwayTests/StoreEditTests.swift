import Testing
import Foundation
import SQLite3
@testable import Herdway

/// Cursor's store with edit-tool bubbles in the shapes a copy of one Mac's `state.vscdb` holds (2026-10-12): the value
/// column is text, and a tool's `params`, `rawArgs` and `result` are each a JSON document written as a string.
enum CursorEditFixture {
    static let created: Int64 = 1_770_000_000_000
    /// Seconds after `created` a bubble with a time says it was made.
    static func at(_ seconds: Int) -> Date { Date(timeIntervalSince1970: Double(created) / 1_000 + Double(seconds)) }

    static func string(_ value: [String: Any]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8), as: UTF8.self)
    }

    /// `toolFormerData` with the members all 137 edit-tool bubbles there carry, and the ones only some do.
    static func tool(_ name: String, number: Int, status: String = "completed", decision: String? = nil, params: [String: Any],
                     rawArgs: [String: Any]? = nil, result: [String: Any]? = nil, error: String? = nil) -> [String: Any] {
        var tool: [String: Any] = ["tool": number, "toolIndex": 0, "modelCallId": "m-1", "toolCallId": "t-\(name)", "status": status, "name": name,
                                   "params": string(params), "additionalData": [String: Any]()]
        if let decision { tool["userDecision"] = decision }
        if let rawArgs { tool["rawArgs"] = string(rawArgs) }
        if let result { tool["result"] = string(result) }
        if let error { tool["error"] = error }
        return tool
    }

    /// An assistant bubble carrying one tool call. Without `seconds` it has no `createdAt`, as 23 of the 137 have none.
    static func bubble(_ id: String, seconds: Int?, tool: [String: Any]?, type: Int = 2, text: String = "") -> [String: Any] {
        var bubble: [String: Any] = ["_v": 3, "bubbleId": id, "type": type, "text": text, "humanChanges": [Any]()]
        if let seconds { bubble["createdAt"] = ISO8601DateFormatter().string(from: at(seconds)) }
        if let tool { bubble["toolFormerData"] = tool }
        return bubble
    }

    static func composer(_ id: String, name: String = "Tidy the parser", bubbles: [[String: Any]], updatedAfter: Int64 = 60_000) -> [String: Any] {
        ["_v": 13, "composerId": id, "name": name, "createdAt": created, "lastUpdatedAt": created + updatedAfter,
         "modelConfig": ["modelName": "test-model"], "newlyCreatedFiles": [Any](),
         "fullConversationHeadersOnly": bubbles.map { ["bubbleId": $0["bubbleId"] ?? "", "type": $0["type"] ?? 0] }]
    }

    /// The rows of one composer: its own, and one per bubble.
    static func rows(_ id: String, name: String = "Tidy the parser", bubbles: [[String: Any]]) -> [(String, [String: Any])] {
        [("composerData:\(id)", composer(id, name: name, bubbles: bubbles))] + bubbles.map { ("bubbleId:\(id):\($0["bubbleId"] as? String ?? "")", $0) }
    }

    /// Writes `rows` in one transaction: as text, the way Cursor writes them, or as a blob, the way the reader's older fixtures do.
    static func write(_ rows: [(String, [String: Any])], to db: URL, table: String = "cursorDiskKV", asText: Bool = true, raw: [(String, Data)] = []) throws {
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open(db.path, &handle) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, "CREATE TABLE IF NOT EXISTS \(table) (key TEXT UNIQUE ON CONFLICT REPLACE, value BLOB); BEGIN", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "INSERT INTO \(table) (key, value) VALUES (?, ?)", -1, &statement, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let encoded = try rows.map { ($0.0, try JSONSerialization.data(withJSONObject: $0.1, options: [.sortedKeys]), asText) } + raw.map { ($0.0, $0.1, true) }
        for (key, data, text) in encoded {
            sqlite3_reset(statement)
            sqlite3_bind_text(statement, 1, key, -1, transient)
            data.withUnsafeBytes { bytes in
                if text { _ = sqlite3_bind_text(statement, 2, bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(bytes.count), transient) }
                else { _ = sqlite3_bind_blob(statement, 2, bytes.baseAddress, Int32(bytes.count), transient) }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
        }
        guard sqlite3_exec(handle, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A Cursor user folder: the global store with `rows`, and one workspace that lists `composers` and opened `project`.
    static func home(_ purpose: String, rows: [(String, [String: Any])], project: String? = "/work/app", composers: [String] = ["c1"],
                     asText: Bool = true, raw: [(String, Data)] = []) throws -> URL {
        let root = TestSandbox.tempDirectory(purpose)
        try write(rows, to: root.appending(path: "globalStorage/state.vscdb"), asText: asText, raw: raw)
        if let project {
            let folder = root.appending(path: "workspaceStorage/ws")
            try write([("composer.composerData", ["allComposers": composers.map { ["composerId": $0, "createdAt": created] }])],
                      to: folder.appending(path: "state.vscdb"), table: "ItemTable", asText: asText)
            try Data(string(["folder": "file://" + project]).utf8).write(to: folder.appending(path: "workspace.json"))
        }
        return root
    }

    // The five tools, in the shapes the store holds. Strings a test greps the cache for are marked ZEBRA.

    /// 3.x: two content ids, no lines, nobody asked.
    static func editV2(_ path: String, status: String = "completed") -> [String: Any] {
        tool("edit_file_v2", number: 38, status: status,
             params: ["relativeWorkspacePath": path, "streamingContent": "ZEBRA-streaming-content", "noCodeblock": true, "cloudAgentEdit": false],
             result: status == "completed" ? ["beforeContentId": "composer.content.aa11", "afterContentId": "composer.content.bb22"] : nil,
             error: status == "error" ? "{\"clientVisibleErrorMessage\":\"File not found\"}" : nil)
    }

    static func chunk(added: Int, removed: Int) -> [String: Any] {
        var chunk: [String: Any] = ["diffString": (0..<removed).map { "-ZEBRA-old-\($0)" }.joined(separator: "\n") + "\n" + (0..<added).map { "+ZEBRA-new-\($0)" }.joined(separator: "\n"),
                                    "oldStart": 4, "newStart": 4, "oldLines": removed, "newLines": added, "linesAdded": added]
        // Protobuf JSON leaves a zero out: 13 of the 71 chunks there carry no `linesRemoved`.
        if removed > 0 { chunk["linesRemoved"] = removed }
        return chunk
    }

    /// The older shape of a replacement: number 7, `isApplied`, the person's decision.
    static func searchReplaceLegacy(_ path: String, chunks: [[String: Any]], applied: Bool? = true, status: String = "completed",
                                    decision: String? = "accepted", extra: [String: Any] = [:]) -> [String: Any] {
        var result: [String: Any] = ["diff": ["chunks": chunks], "numMatches": 1, "numLinesInFile": 80, "isSubagentEdit": false,
                                     "whitespaceInsensitiveFallbackFoundMatch": false, "noMatchFoundInLineRanges": false]
        if let applied, applied { result["isApplied"] = true }
        for (key, value) in extra { result[key] = value }
        return tool("search_replace", number: 7, status: status, decision: decision,
                    params: ["relativeWorkspacePath": path, "oldString": "ZEBRA-old-string", "newString": "ZEBRA-new-string", "blocking": true],
                    rawArgs: ["file_path": path, "old_string": "ZEBRA-old-string", "new_string": "ZEBRA-new-string"],
                    result: status == "completed" ? result : nil, error: status == "error" ? "{\"clientVisibleErrorMessage\":\"no match\"}" : nil)
    }

    /// The later shape of a replacement and of a write: number 38, the diff, the file after the edit.
    static func v2WithDiff(_ name: String, _ path: String, chunks: [[String: Any]], status: String = "completed", created: Bool = false) -> [String: Any] {
        var result: [String: Any] = ["contentsAfterEdit": "ZEBRA-contents-after", "diff": ["chunks": chunks, "editor": "EDITOR_AI"],
                                     "resultForModel": "ZEBRA-result-for-model", "shouldAutoFixLints": true]
        if created { result["fileWasCreated"] = true }
        let args: [String: Any] = name == "write" ? ["file_path": path, "contents": "ZEBRA-write-contents"]
            : ["file_path": path, "old_string": "ZEBRA-old-string", "new_string": "ZEBRA-new-string"]
        return tool(name, number: 38, status: status, decision: "accepted",
                    params: name == "write" ? ["relativeWorkspacePath": path, "code": ["code": "ZEBRA-write-contents"]] : ["relativeWorkspacePath": path],
                    rawArgs: args, result: status == "completed" ? result : nil)
    }

    static func editFile(_ path: String, chunks: [[String: Any]]) -> [String: Any] {
        tool("edit_file", number: 7, decision: "accepted",
             params: ["relativeWorkspacePath": path, "contents": "ZEBRA-edit-contents", "instructions": "ZEBRA-instructions", "blocking": true],
             rawArgs: ["target_file": path, "instructions": "ZEBRA-instructions", "code_edit": "ZEBRA-edit-contents"],
             result: ["diff": ["chunks": chunks], "isApplied": true, "numLinesInFile": 12, "isSubagentEdit": false])
    }

    static func deleteFile(_ path: String, result: [String: Any] = ["fileDeletedSuccessfully": true]) -> [String: Any] {
        tool("delete_file", number: 11, decision: "accepted", params: ["relativeWorkspacePath": path], rawArgs: ["target_file": path], result: result)
    }
}

@Suite(.sandboxedWrites)
struct StoreEditTests {
    private let home = "/Users/test"
    private let agentHomes = ["/Users/test/.cursor", "/Users/test/.gemini"]

    // MARK: Cursor, the pure reading

    private func call(_ name: String, tool: Int?, status: String? = "completed", decision: String? = nil, result: CursorEdits.Outcome? = nil) -> CursorEdits.Call {
        CursorEdits.Call(name: name, tool: tool, status: status, userDecision: decision, paths: ["a.swift"], at: nil, result: result)
    }

    @Test func aCursorCallIsAChangeOnlyWhenItsRecordSaysItCompleted() {
        let ids = CursorEdits.Outcome()
        // The current tool: two content ids and nothing to count.
        let v2 = CursorEdits.tally(call("edit_file_v2", tool: 38, result: ids))
        #expect(v2?.edits == 1 && v2?.linesKnown == false && v2?.failed == 0 && v2?.creates == 0)
        // Each status that is not `completed` is a call that changed nothing; `loading` has no outcome yet.
        for status in ["error", "cancelled", "something-newer"] {
            let t = CursorEdits.tally(call("edit_file_v2", tool: 38, status: status))
            #expect(t?.failed == 1 && t?.wasChanged == false, "\(status)")
        }
        #expect(CursorEdits.tally(call("edit_file_v2", tool: 38, status: nil))?.failed == 1)
        #expect(CursorEdits.tally(call("edit_file_v2", tool: 38, status: "loading")) == nil)
        // The person's decision, where there is one, has to be `accepted`.
        #expect(CursorEdits.tally(call("write", tool: 38, decision: "accepted", result: ids))?.edits == 1)
        #expect(CursorEdits.tally(call("write", tool: 38, decision: "rejected", result: ids))?.failed == 1)
        #expect(CursorEdits.tally(call("write", tool: 38, status: "cancelled", decision: "accepted"))?.failed == 1)
        // A result that says it was rejected is not a change, whatever the status.
        #expect(CursorEdits.tally(call("search_replace", tool: 38, result: CursorEdits.Outcome(rejected: true)))?.failed == 1)
        // A tool this reader does not read is nothing at all.
        #expect(CursorEdits.tally(call("read_file_v2", tool: 40)) == nil)
        #expect(CursorEdits.tally(call("apply_agent_diff", tool: 50)) == nil)
    }

    @Test func cursorLinesAreTheChunksOwnCountsAndUnknownWithoutThem() {
        let lines = CursorEdits.Outcome(lines: .init(added: 7, removed: 2))
        let withDiff = CursorEdits.tally(call("search_replace", tool: 38, decision: "accepted", result: lines))
        #expect(withDiff?.edits == 1 && withDiff?.linesAdded == 7 && withDiff?.linesRemoved == 2 && withDiff?.linesKnown == true)
        let write = CursorEdits.tally(call("write", tool: 38, decision: "accepted", result: lines))
        // A write the record does not call a create is an edit: "created" is never claimed without the record.
        #expect(write?.edits == 1 && write?.creates == 0 && write?.createdLines == 0 && write?.linesAdded == 7)
        var created = lines
        created.created = true
        let create = CursorEdits.tally(call("write", tool: 38, decision: "accepted", result: created))
        #expect(create?.creates == 1 && create?.edits == 0 && create?.createdLines == 7 && create?.linesAdded == 0 && create?.linesKnown == true)
        let createNoDiff = CursorEdits.tally(call("edit_file_v2", tool: 38, result: CursorEdits.Outcome(created: true)))
        #expect(createNoDiff?.creates == 1 && createNoDiff?.linesKnown == false)
        // No result at all on a completed call of the current tool: a change, with nothing to count.
        let bare = CursorEdits.tally(call("edit_file_v2", tool: 38))
        #expect(bare?.edits == 1 && bare?.linesKnown == false)
    }

    @Test func theOlderCursorResultHasToSayItWasApplied() {
        let lines = CursorEdits.Outcome.Lines(added: 3, removed: 1)
        let applied = CursorEdits.tally(call("edit_file", tool: 7, decision: "accepted", result: CursorEdits.Outcome(isApplied: true, lines: lines)))
        #expect(applied?.edits == 1 && applied?.linesAdded == 3 && applied?.linesRemoved == 1 && applied?.failed == 0)
        // Protobuf JSON leaves a false out, so a result without the key is one that was not applied.
        for outcome in [CursorEdits.Outcome(lines: lines), CursorEdits.Outcome(isApplied: false, lines: lines),
                        CursorEdits.Outcome(isApplied: true, applyFailed: true, lines: lines),
                        CursorEdits.Outcome(isApplied: true, becameNoOp: true, lines: lines)] {
            let t = CursorEdits.tally(call("search_replace", tool: 7, decision: "accepted", result: outcome))
            #expect(t?.failed == 1 && t?.wasChanged == false && t?.linesAdded == 0)
        }
        #expect(CursorEdits.tally(call("search_replace", tool: 7, decision: "accepted"))?.failed == 1)
        // The same name with the newer number carries no `isApplied` at all and is not held to it.
        #expect(CursorEdits.tally(call("search_replace", tool: 38, decision: "accepted", result: CursorEdits.Outcome(lines: lines)))?.edits == 1)
        // A record with no number: only `edit_file` was never anything but the older shape.
        #expect(CursorEdits.tally(call("edit_file", tool: nil, result: CursorEdits.Outcome(lines: lines)))?.failed == 1)
        #expect(CursorEdits.tally(call("search_replace", tool: nil, result: CursorEdits.Outcome(lines: lines)))?.edits == 1)
    }

    @Test func aCursorDeleteNeedsTheResultToSaySo() {
        let deleted = CursorEdits.tally(call("delete_file", tool: 11, decision: "accepted", result: CursorEdits.Outcome(deleted: true)))
        #expect(deleted?.deletes == 1 && deleted?.linesKnown == false && deleted?.edits == 0)
        // `fileNonExistent`, `rejected`, or a result that says none of the three.
        #expect(CursorEdits.tally(call("delete_file", tool: 11, decision: "accepted", result: CursorEdits.Outcome()))?.failed == 1)
        #expect(CursorEdits.tally(call("delete_file", tool: 11, decision: "accepted", result: CursorEdits.Outcome(rejected: true)))?.failed == 1)
        #expect(CursorEdits.tally(call("delete_file", tool: 11, decision: "accepted"))?.failed == 1)
    }

    @Test func aCursorPathIsAbsoluteAsWrittenOrJoinedToTheWorkspace() {
        func path(_ paths: [String], workspace: String?) -> String? {
            CursorEdits.path(CursorEdits.Call(name: "write", paths: paths), workspace: workspace)
        }
        #expect(path(["/work/app/a.swift"], workspace: "/work/app") == "/work/app/a.swift")
        #expect(path(["Sources/a.swift"], workspace: "/work/app") == "/work/app/Sources/a.swift")
        #expect(path(["./Sources/../b.swift"], workspace: "/work/app") == "/work/app/b.swift")
        // An absolute spelling among the three wins over a relative one, wherever it sits.
        #expect(path(["Sources/a.swift", "/else/where/a.swift"], workspace: "/work/app") == "/else/where/a.swift")
        #expect(path(["", "docs/b.md"], workspace: "/work/app") == "/work/app/docs/b.md")
        // A relative path with no workspace folder names no file Herdway could point at.
        #expect(path(["Sources/a.swift"], workspace: nil) == nil)
        #expect(path(["Sources/a.swift"], workspace: "") == nil)
        #expect(path([], workspace: "/work/app") == nil)
    }

    // MARK: Cursor, the store

    private func cursorRecords(_ root: URL) -> [String: SessionRecord] {
        let read = CursorSessions.sessions(root: root, cutoff: .distantPast, home: home, agentHomes: agentHomes)
        #expect(read.failedSources.isEmpty)
        return Dictionary(read.records.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    @Test func eachCursorToolAndStatusIsReadFromTheStore() throws {
        let F = CursorEditFixture.self
        let bubbles: [[String: Any]] = [
            F.bubble("u1", seconds: 0, tool: nil, type: 1, text: "Please tidy the parser"),
            F.bubble("b01", seconds: 10, tool: F.editV2("/work/app/Sources/Parser.swift")),
            F.bubble("b02", seconds: 20, tool: F.editV2("/work/app/Sources/Parser.swift")),
            F.bubble("b03", seconds: 30, tool: F.editV2("Sources/Lexer.swift")),
            F.bubble("b04", seconds: 40, tool: F.searchReplaceLegacy("Sources/Lexer.swift", chunks: [F.chunk(added: 4, removed: 1), F.chunk(added: 2, removed: 0)])),
            F.bubble("b05", seconds: 50, tool: F.searchReplaceLegacy("docs/notes.md", chunks: [], status: "error")),
            F.bubble("b06", seconds: 60, tool: F.v2WithDiff("search_replace", "/work/app/README.md", chunks: [F.chunk(added: 1, removed: 1)])),
            F.bubble("b07", seconds: 70, tool: F.v2WithDiff("write", "/Users/test/notes.txt", chunks: [F.chunk(added: 9, removed: 0)])),
            F.bubble("b08", seconds: 80, tool: F.v2WithDiff("write", "/tmp/scratch/out.txt", chunks: [], status: "cancelled")),
            F.bubble("b09", seconds: 90, tool: F.editFile("Tests/ParserTests.swift", chunks: [F.chunk(added: 12, removed: 3)])),
            F.bubble("b10", seconds: 100, tool: F.deleteFile("Sources/Old.swift")),
            F.bubble("b11", seconds: 110, tool: F.deleteFile("Sources/Gone.swift", result: ["fileNonExistent": true])),
            F.bubble("b12", seconds: nil, tool: F.editV2("/Users/test/.cursor/rules/style.mdc")),
            F.bubble("b13", seconds: 130, tool: F.editV2("/opt/shared/config.yml", status: "error")),
            F.bubble("b14", seconds: 140, tool: F.v2WithDiff("write", "/work/app/NEW.md", chunks: [F.chunk(added: 5, removed: 0)], created: true)),
            F.bubble("b15", seconds: 150, tool: F.editV2("/work/app/Sources/Pending.swift", status: "loading")),
            F.bubble("b16", seconds: 160, tool: F.tool("read_file_v2", number: 40, params: ["targetFile": "/work/app/Sources/Parser.swift"], result: ["contents": "ZEBRA-read"])),
        ]
        let root = try F.home("cursor-edits-each", rows: F.rows("c1", bubbles: bubbles))
        let record = try #require(cursorRecords(root)["c1"])
        #expect(record.projectPath == "/work/app" && record.editsAreRead)
        let edits = try #require(record.fileEdits)
        #expect(Set(edits.keys) == ["/work/app/Sources/Parser.swift", "/work/app/Sources/Lexer.swift", "/work/app/docs/notes.md", "/work/app/README.md",
                                    "/Users/test/notes.txt", "/tmp/scratch/out.txt", "/work/app/Tests/ParserTests.swift", "/work/app/Sources/Old.swift",
                                    "/work/app/Sources/Gone.swift", "/Users/test/.cursor/rules/style.mdc", "/opt/shared/config.yml", "/work/app/NEW.md"])
        #expect(record.fileEditsBeyondCap == nil && record.filesChanged == 8)

        let parser = try #require(edits["/work/app/Sources/Parser.swift"])
        #expect(parser.edits == 2 && parser.linesKnown == false && parser.place == .insideProject && parser.lastAt == F.at(20))
        // One file, named once relative to the workspace and once absolutely, with and without lines.
        let lexer = try #require(edits["/work/app/Sources/Lexer.swift"])
        #expect(lexer.edits == 2 && lexer.linesAdded == 6 && lexer.linesRemoved == 1 && lexer.linesKnown == false && lexer.lastAt == F.at(40))
        let notes = try #require(edits["/work/app/docs/notes.md"])
        #expect(notes.failed == 1 && !notes.wasChanged && notes.linesKnown)
        let readme = try #require(edits["/work/app/README.md"])
        #expect(readme.edits == 1 && readme.linesAdded == 1 && readme.linesRemoved == 1 && readme.linesKnown)
        let homeNotes = try #require(edits["/Users/test/notes.txt"])
        #expect(homeNotes.edits == 1 && homeNotes.creates == 0 && homeNotes.linesAdded == 9 && homeNotes.linesRemoved == 0 && homeNotes.place == .home)
        #expect(edits["/tmp/scratch/out.txt"]?.failed == 1 && edits["/tmp/scratch/out.txt"]?.place == .temporary)
        let tests = try #require(edits["/work/app/Tests/ParserTests.swift"])
        #expect(tests.edits == 1 && tests.linesAdded == 12 && tests.linesRemoved == 3)
        let old = try #require(edits["/work/app/Sources/Old.swift"])
        #expect(old.deletes == 1 && old.linesKnown == false && old.lastAt == F.at(100))
        #expect(edits["/work/app/Sources/Gone.swift"]?.failed == 1 && edits["/work/app/Sources/Gone.swift"]?.deletes == 0)
        // A bubble with no time of its own gives the file none.
        let rule = try #require(edits["/Users/test/.cursor/rules/style.mdc"])
        #expect(rule.edits == 1 && rule.place == .agentHome && rule.lastAt == nil)
        #expect(edits["/opt/shared/config.yml"]?.failed == 1 && edits["/opt/shared/config.yml"]?.place == .elsewhere)
        let new = try #require(edits["/work/app/NEW.md"])
        #expect(new.creates == 1 && new.createdLines == 5 && new.edits == 0 && new.linesAdded == 0)
        // Database rows are not transcript lines: there is nothing for Show in conversation to open on.
        #expect(edits.values.allSatisfy { $0.lastLine == nil })
        // A call still loading and a tool that is not an edit tool leave nothing.
        #expect(edits["/work/app/Sources/Pending.swift"] == nil)
        let summary = try #require(record.editSummary)
        #expect(summary.files == 8 && summary.created == 1 && summary.deleted == 1 && summary.failedCalls == 4 && summary.failedOnly == 4 && !summary.linesKnown)
        // Cursor records no turn ending Herdway reads (L35), and reading its edits adds neither one nor a branch.
        #expect(record.endings == nil && record.commandNotes == nil && record.gitBranch == nil)
    }

    @Test func readAndUnreadCursorComposersAreToldApart() throws {
        let F = CursorEditFixture.self
        var rows = F.rows("quiet", name: "Only talk", bubbles: [F.bubble("u1", seconds: 0, tool: nil, type: 1, text: "Hello"),
                                                               F.bubble("a1", seconds: 5, tool: nil, text: "Hello back")])
        // An agent's bubble the headers name and the store does not hold: a change may be missing.
        var missing = F.rows("missing", name: "A bubble short", bubbles: [F.bubble("u1", seconds: 0, tool: nil, type: 1, text: "Edit it"),
                                                                         F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/a.swift")),
                                                                         F.bubble("a2", seconds: 9, tool: F.editV2("/work/app/b.swift"))])
        missing.removeAll { $0.0 == "bubbleId:missing:a2" }
        rows += missing
        // A person's bubble that is missing hides no edit tool.
        var prompt = F.rows("prompt", name: "A prompt short", bubbles: [F.bubble("u1", seconds: 0, tool: nil, type: 1, text: "Edit it"),
                                                                       F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/a.swift"))])
        prompt.removeAll { $0.0 == "bubbleId:prompt:u1" }
        rows += prompt
        // A bubble row no header names — the conversation as Cursor holds it no longer has it.
        rows += F.rows("pruned", name: "One bubble gone", bubbles: [F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/kept.swift"))])
        rows.append(("bubbleId:pruned:orphan", F.bubble("orphan", seconds: 9, tool: F.editV2("/work/app/orphan.swift"))))
        // An agent's bubble that is not JSON.
        var broken = F.rows("garbled", name: "Not JSON", bubbles: [F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/a.swift")),
                                                                 F.bubble("a2", seconds: 9, tool: nil)])
        broken.removeAll { $0.0 == "bubbleId:garbled:a2" }
        rows += broken
        let root = try F.home("cursor-edits-read-or-not", rows: rows, composers: ["quiet", "missing", "prompt", "pruned", "garbled", "listed-only"],
                              raw: [("bubbleId:garbled:a2", Data("{\"toolFormerData\": {\"name\": \"edit_file_v2\"".utf8))])
        // A composer a workspace lists by title and no store holds.
        try F.write([("composer.composerData", ["allComposers": [["composerId": "listed-only", "name": "Title only", "createdAt": F.created]]])],
                    to: root.appending(path: "workspaceStorage/ws/state.vscdb"), table: "ItemTable")
        let records = cursorRecords(root)
        #expect(records.count == 6)
        // Read, and nothing changed: an empty map, never nil.
        #expect(records["quiet"]?.fileEdits == [:] && records["quiet"]?.filesChanged == 0)
        #expect(records["missing"]?.fileEdits == nil && records["missing"]?.filesChanged == nil)
        #expect(records["prompt"]?.fileEdits?.keys.sorted() == ["/work/app/a.swift"])
        #expect(records["pruned"]?.fileEdits?.keys.sorted() == ["/work/app/kept.swift"])
        #expect(records["garbled"]?.fileEdits == nil)
        #expect(records["listed-only"] != nil && records["listed-only"]?.fileEdits == nil)
    }

    @Test func aBubbleOverTheSizeCapLeavesTheComposerNotRead() throws {
        let F = CursorEditFixture.self
        let rows = F.rows("c1", bubbles: [F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/a.swift")),
                                          F.bubble("a2", seconds: 9, tool: nil, text: String(repeating: "x", count: 4_000))])
        let root = try F.home("cursor-edits-cap", rows: rows)
        let db = root.appending(path: "globalStorage/state.vscdb")
        let headers: [[String: Any]] = [["bubbleId": "a1", "type": 2], ["bubbleId": "a2", "type": 2]]
        let whole = try CursorEdits.read(db: db, table: "cursorDiskKV", composer: "c1", headers: headers, workspace: "/work/app", home: home, agentHomes: agentHomes).get()
        #expect(whole.edits?.keys.sorted() == ["/work/app/a.swift"])
        let capped = try CursorEdits.read(db: db, table: "cursorDiskKV", composer: "c1", headers: headers, workspace: "/work/app", home: home,
                                          agentHomes: agentHomes, maxBytes: 2_000).get()
        #expect(capped.edits == nil)
        // No headers: nothing to read, and so nothing changed.
        #expect(try CursorEdits.read(db: db, table: "cursorDiskKV", composer: "c1", headers: [], workspace: nil).get().edits == [:])
        // A store that does not answer is a failure, not an empty reading.
        let absent = CursorEdits.read(db: root.appending(path: "nowhere.vscdb"), table: "cursorDiskKV", composer: "c1", headers: headers, workspace: nil)
        #expect(throws: SQLite.ReadFailure.self) { try absent.get() }
    }

    @Test func migratedCursorStoresResolveEachEditBubbleWithTheSamePrecedenceAsSearch() throws {
        let F = CursorEditFixture.self
        let current = F.bubble("current", seconds: 10, tool: F.editV2("/work/app/current.swift"))
        let legacy = F.bubble("legacy", seconds: 20, tool: F.editV2("/work/app/legacy.swift"))
        let stale = F.bubble("current", seconds: 5, tool: F.editV2("/work/app/stale.swift"))
        let root = try F.home("cursor-mixed-bubble-tables", rows: [
            ("composerData:c1", F.composer("c1", bubbles: [current, legacy])),
            ("bubbleId:c1:current", current)
        ])
        let db = root.appending(path: "globalStorage/state.vscdb")
        try F.write([("bubbleId:c1:legacy", legacy), ("bubbleId:c1:current", stale)], to: db, table: "ItemTable")
        let record = try #require(cursorRecords(root)["c1"])
        #expect(record.fileEdits?.keys.sorted() == ["/work/app/current.swift", "/work/app/legacy.swift"])
        #expect(record.fileEdits?["/work/app/current.swift"]?.edits == 1)
        #expect(record.fileEdits?["/work/app/legacy.swift"]?.edits == 1)
        let speech = try CursorSessions.messages(path: record.transcriptPath).get()
        #expect(speech.skipped == 0)
        #expect(speech.messages.filter { $0.speaker == .toolCall("edit_file_v2") }.count == 2)
    }

    @Test func anUnreadableCurrentCursorBubbleCannotReviveItsLegacyEdit() throws {
        let F = CursorEditFixture.self
        let legacy = F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/stale.swift"))
        for content in [Data("{broken".utf8), Data(F.string(F.bubble("a1", seconds: 10, tool: nil,
                                                                    text: String(repeating: "x", count: 4_000))).utf8)] {
            let root = try F.home("cursor-unreadable-current-edit", rows: [
                ("composerData:c1", F.composer("c1", bubbles: [legacy]))
            ], raw: [("bubbleId:c1:a1", content)])
            let db = root.appending(path: "globalStorage/state.vscdb")
            try F.write([("bubbleId:c1:a1", legacy)], to: db, table: "ItemTable")
            let reading = try CursorEdits.read(db: db, table: "cursorDiskKV", fallbackTable: "ItemTable",
                composer: "c1", headers: [["bubbleId": "a1", "type": 2]], workspace: "/work/app", maxBytes: 2_000).get()
            #expect(reading.edits == nil)
            let speech = try CursorSessions.messages(path: CursorSessions.sourcePath(db: db, id: "c1"), maxMessageBytes: 2_000).get()
            #expect(speech.messages.isEmpty && speech.skipped == 1)
        }
    }

    @Test func blobValuesAndAWorkspaceThatIsNotKnownAreRead() throws {
        let F = CursorEditFixture.self
        let bubbles = [F.bubble("a1", seconds: 5, tool: F.editV2("/work/app/a.swift")),
                       F.bubble("a2", seconds: 9, tool: F.searchReplaceLegacy("Sources/b.swift", chunks: [F.chunk(added: 2, removed: 2)]))]
        // No workspace lists the composer and no bubble names one: a relative path cannot be placed.
        let root = try F.home("cursor-edits-blob", rows: F.rows("c1", bubbles: bubbles), project: nil, asText: false)
        let record = try #require(cursorRecords(root)["c1"])
        #expect(record.projectPath.isEmpty)
        #expect(record.fileEdits?.keys.sorted() == ["/work/app/a.swift"])
        #expect(record.fileEdits?["/work/app/a.swift"]?.place == .elsewhere)
        let reading = try CursorEdits.read(db: root.appending(path: "globalStorage/state.vscdb"), table: "cursorDiskKV", composer: "c1",
                                           headers: [["bubbleId": "a1", "type": 2], ["bubbleId": "a2", "type": 2]], workspace: nil).get()
        #expect(reading.unplaced == 1)
    }

    @Test func theFileCapIsTheOneClaudeCodeAndCodexUse() throws {
        let F = CursorEditFixture.self
        let bubbles = (0..<(FileEditLog.limit + 3)).map { F.bubble("a\($0)", seconds: $0, tool: F.editV2("/work/app/f\($0).swift")) }
        let root = try F.home("cursor-edits-file-cap", rows: F.rows("c1", bubbles: bubbles))
        let record = try #require(cursorRecords(root)["c1"])
        #expect(record.fileEdits?.count == FileEditLog.limit && record.fileEditsBeyondCap == 3)
        #expect(record.filesChanged == FileEditLog.limit + 3)
    }

    // MARK: Antigravity, the pure reading

    private func arguments(_ value: [String: Any]) -> String { CursorEditFixture.string(value) }
    private let write: [String: Any] = ["TargetFile": "/work/ag/a.py", "Overwrite": true, "CodeContent": "one\ntwo\nthree\n", "Description": "d",
                                        "IsArtifact": false, "toolAction": "Writing file", "toolSummary": "File write"]
    private let replace: [String: Any] = ["TargetFile": "/work/ag/a.py", "StartLine": 1, "EndLine": 3, "TargetContent": "one\ntwo", "ReplacementContent": "one\n2\ntwo",
                                          "AllowMultiple": false, "Instruction": "i", "Description": "d", "toolAction": "Editing file", "toolSummary": "File edit"]

    @Test func anAntigravityStepIsAChangeOnlyWhenItIsDone() {
        let applied = AntigravityEdits.Outcome(applied: true, created: false, lines: .init(added: 1, removed: 0))
        let done = AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: 3, outcome: applied)
        #expect(done?.target == "/work/ag/a.py" && done?.tally.edits == 1 && done?.tally.linesAdded == 1 && done?.tally.linesRemoved == 0 && done?.tally.linesKnown == true)
        // Error, canceled, invalid, interrupted: the call ended and the record shows no change.
        for status in [7, 6, 4, 12] {
            let t = AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: status, outcome: AntigravityEdits.Outcome())
            #expect(t?.tally.failed == 1 && t?.tally.wasChanged == false, "\(status)")
        }
        // Still on its way — pending, running, generating, waiting, queued — or cleared, unspecified, unknown: nothing either way.
        for status in [0, 1, 2, 5, 8, 9, 11, 99] {
            #expect(AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: status, outcome: applied) == nil, "\(status)")
        }
        #expect(AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: nil, outcome: applied) == nil)
        // The person turned the edit down.
        var rejected = applied
        rejected.rejected = true
        #expect(AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: 3, outcome: rejected)?.tally.failed == 1)
        // Not an edit tool, no arguments, arguments that name no file.
        #expect(AntigravityEdits.change(tool: "view_file", arguments: arguments(["AbsolutePath": "/work/ag/a.py"]), status: 3, outcome: nil) == nil)
        #expect(AntigravityEdits.change(tool: "write_to_file", arguments: nil, status: 3, outcome: applied) == nil)
        #expect(AntigravityEdits.change(tool: "write_to_file", arguments: "{\"CodeContent\":", status: 3, outcome: applied) == nil)
        #expect(AntigravityEdits.change(tool: "write_to_file", arguments: arguments(["CodeContent": "x"]), status: 3, outcome: applied) == nil)
    }

    @Test func whatAnAntigravityWriteDidIsTheResultsWordNotTheArguments() {
        // Asked with `Overwrite: true`, and the result says the file was created: 63 of 68 on one Mac.
        let created = AntigravityEdits.change(tool: "write_to_file", arguments: arguments(write), status: 3,
                                              outcome: AntigravityEdits.Outcome(applied: true, created: true, lines: .init(added: 4, removed: 0)))
        // The content's own three lines, not the four the diff lists (it counts the empty line after the last newline).
        #expect(created?.tally.creates == 1 && created?.tally.createdLines == 3 && created?.tally.edits == 0 && created?.tally.linesAdded == 0)
        let overwrote = AntigravityEdits.change(tool: "write_to_file", arguments: arguments(write), status: 3,
                                                outcome: AntigravityEdits.Outcome(applied: true, created: false, lines: .init(added: 2, removed: 5)))
        #expect(overwrote?.tally.edits == 1 && overwrote?.tally.creates == 0 && overwrote?.tally.linesAdded == 2 && overwrote?.tally.linesRemoved == 5)
        // Applied, and the diff was too large to be stored.
        let noDiff = AntigravityEdits.change(tool: "write_to_file", arguments: arguments(write), status: 3, outcome: AntigravityEdits.Outcome(applied: true))
        #expect(noDiff?.tally.edits == 1 && noDiff?.tally.linesKnown == false)
        // A step with no code action (the app's generic step): only the arguments are there.
        var fresh = write
        fresh["Overwrite"] = false
        let generic = AntigravityEdits.change(tool: "write_to_file", arguments: arguments(fresh), status: 3, outcome: nil)
        #expect(generic?.tally.creates == 1 && generic?.tally.createdLines == 3)
        let genericOverwrite = AntigravityEdits.change(tool: "write_to_file", arguments: arguments(write), status: 3, outcome: nil)
        #expect(genericOverwrite?.tally.edits == 1 && genericOverwrite?.tally.creates == 0 && genericOverwrite?.tally.linesKnown == false)
        let genericReplace = AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: 3, outcome: nil)
        #expect(genericReplace?.tally.edits == 1 && genericReplace?.tally.linesKnown == false && genericReplace?.tally.linesAdded == 0)
        // A code action with no result is no better than none.
        let empty = AntigravityEdits.change(tool: "replace_file_content", arguments: arguments(replace), status: 3, outcome: AntigravityEdits.Outcome())
        #expect(empty?.tally.edits == 1 && empty?.tally.linesKnown == false)
    }

    @Test func aMultiReplaceCountsItsChunksAsItsToolDefinitionShapesThem() {
        let chunk: [String: Any] = ["AllowMultiple": false, "TargetContent": "a", "ReplacementContent": "b", "StartLine": 1, "EndLine": 1]
        let multi: [String: Any] = ["TargetFile": "/work/ag/a.py", "Instruction": "i", "Description": "d", "ReplacementChunks": [chunk, chunk, chunk],
                                    "toolAction": "Editing file", "toolSummary": "File edit"]
        let done = AntigravityEdits.change(tool: "multi_replace_file_content", arguments: arguments(multi), status: 3,
                                           outcome: AntigravityEdits.Outcome(applied: true, lines: .init(added: 3, removed: 3)))
        #expect(done?.target == "/work/ag/a.py" && done?.tally.edits == 3 && done?.tally.linesAdded == 3 && done?.tally.linesRemoved == 3)
        #expect(AntigravityEdits.change(tool: "multi_replace_file_content", arguments: arguments(multi), status: 7, outcome: nil)?.tally.failed == 1)
        #expect(AntigravityEdits.change(tool: "multi_replace_file_content", arguments: arguments(multi), status: 3, outcome: nil)?.tally.edits == 3)
    }

    @Test func aCodeActionsPayloadGivesItsOutcome() throws {
        let F = AntigravityFixture.self
        let created = F.codeAction(target: "/work/ag/a.py", created: true, diff: [.init(type: 1, text: "one"), .init(type: 1, text: "two"), .init(type: 1, text: "")])
        #expect(AntigravityEdits.outcome(payload: Data(created.bytes)) == AntigravityEdits.Outcome(applied: true, created: true, lines: .init(added: 3, removed: 0)))
        let replaced = F.codeAction(target: "/work/ag/a.py", diff: [.init(type: 3, text: "one"), .init(type: 2, text: "two"), .init(type: 1, text: "2"), .init(type: 1, text: "3"), .init(type: 3, text: "")])
        #expect(AntigravityEdits.outcome(payload: Data(replaced.bytes)) == AntigravityEdits.Outcome(applied: true, created: false, lines: .init(added: 2, removed: 1)))
        let noDiff = F.codeAction(target: "/work/ag/a.py", diff: nil)
        #expect(AntigravityEdits.outcome(payload: Data(noDiff.bytes)) == AntigravityEdits.Outcome(applied: true))
        let failed = F.codeAction(status: 7, target: "/work/ag/a.py", diff: nil, hasResult: false)
        #expect(AntigravityEdits.outcome(payload: Data(failed.bytes)) == AntigravityEdits.Outcome())
        let turnedDown = F.codeAction(target: "/work/ag/a.py", diff: [.init(type: 1, text: "x")], acknowledgement: 2)
        #expect(AntigravityEdits.outcome(payload: Data(turnedDown.bytes))?.rejected == true)
        // A user input's payload, and bytes that are no message, carry no code action.
        #expect(AntigravityEdits.outcome(payload: Data(F.userInput("hello").bytes)) == nil)
        #expect(AntigravityEdits.outcome(payload: Data([0xFF, 0xFF, 0xFF])) == nil)
    }

    // MARK: Antigravity, the store

    private func antigravityRecord(_ db: URL, product: String = "antigravity-cli") -> (record: SessionRecord?, readFailed: Bool) {
        let source = AntigravityConversations.Source(file: db, product: product, summary: nil)
        let parsed = AntigravityConversations.parseDatabase(source, projects: [:])
        guard let record = parsed.record else { return parsed }
        // Placed against a fixed home, as the Cursor tests place theirs.
        let facts = (try? AntigravityEdits.stepFacts(path: db.path).get()) ?? nil
        let steps = SQLite.query(path: db.path, sql: "SELECT idx, step_type, metadata FROM steps ORDER BY idx")
        let generations = SQLite.query(path: db.path, sql: "SELECT data FROM gen_metadata ORDER BY idx").compactMap { $0["data"] as? Data }
        let trajectory = SQLite.query(path: db.path, sql: "SELECT data FROM trajectory_metadata_blob LIMIT 1").first?["data"] as? Data
        let placed = AntigravityConversations.record(source, generations: generations, steps: steps, trajectory: trajectory, firstInput: nil, projects: [:],
                                                     stepFacts: facts, home: home, agentHomes: agentHomes)
        #expect(placed?.fileEdits.map { Set($0.keys) } == record.fileEdits.map { Set($0.keys) })
        return (placed, parsed.readFailed)
    }

    @Test func eachAntigravityToolAndStatusIsReadFromItsDatabase() throws {
        let F = AntigravityFixture.self
        let root = TestSandbox.tempDirectory("antigravity-edits-each").appending(path: "antigravity-cli")
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        func write(_ file: String, overwrite: Bool, content: String, artifact: Bool = false) -> [String: Any] {
            ["TargetFile": file, "Overwrite": overwrite, "CodeContent": content, "Description": "ZEBRA-description", "IsArtifact": artifact,
             "toolAction": "Writing file", "toolSummary": "File write"]
        }
        func replace(_ file: String) -> [String: Any] {
            ["TargetFile": file, "StartLine": 1, "EndLine": 4, "TargetContent": "ZEBRA-target\nshared\n", "ReplacementContent": "ZEBRA-replacement\nshared\nmore\n",
             "AllowMultiple": false, "Instruction": "ZEBRA-instruction", "Description": "ZEBRA-description", "toolAction": "Editing file", "toolSummary": "File edit"]
        }
        let chunk: [String: Any] = ["AllowMultiple": false, "TargetContent": "ZEBRA-target", "ReplacementContent": "ZEBRA-replacement", "StartLine": 1, "EndLine": 1]
        let inserted = { (text: String) in AntigravityFixture.DiffLine(type: 1, text: text) }
        let deleted = { (text: String) in AntigravityFixture.DiffLine(type: 2, text: text) }
        let unchanged = { (text: String) in AntigravityFixture.DiffLine(type: 3, text: text) }
        let edits: [AntigravityFixture.EditStep] = [
            // Created, though asked with `Overwrite: true`: the content's three lines, and the diff's fourth, empty one.
            .init(tool: "write_to_file", arguments: write("/work/ag/new.py", overwrite: true, content: "ZEBRA-content\ntwo\nthree\n"),
                  payload: F.codeAction(target: "/work/ag/new.py", created: true, diff: [inserted("ZEBRA-content"), inserted("two"), inserted("three"), inserted("")]),
                  madeAfter: 100),
            // Written over a file that existed.
            .init(tool: "write_to_file", arguments: write("/work/ag/old.py", overwrite: true, content: "ZEBRA-content\n"),
                  payload: F.codeAction(target: "/work/ag/old.py", diff: [deleted("ZEBRA-was"), deleted("gone"), inserted("ZEBRA-content"), unchanged("")]),
                  madeAfter: 110),
            // A replacement: the diff keeps the line the two contents share.
            .init(tool: "replace_file_content", arguments: replace("/work/ag/new.py"),
                  payload: F.codeAction(target: "/work/ag/new.py", diff: [deleted("ZEBRA-target"), inserted("ZEBRA-replacement"), unchanged("shared"), inserted("more"), unchanged("")]),
                  madeAfter: 120, finishedAfter: 30),
            // A replacement that ended in an error: the step says so, and carries no result.
            .init(tool: "replace_file_content", arguments: replace("/work/ag/missing.py"), status: 7,
                  payload: F.codeAction(status: 7, target: "/work/ag/missing.py", diff: nil, hasResult: false), madeAfter: 130),
            .init(tool: "multi_replace_file_content",
                  arguments: ["TargetFile": "/work/ag/many.py", "Instruction": "ZEBRA-instruction", "Description": "d", "ReplacementChunks": [chunk, chunk],
                              "toolAction": "Editing file", "toolSummary": "File edit"],
                  payload: F.codeAction(target: "/work/ag/many.py", diff: [deleted("a"), inserted("b"), unchanged("c"), deleted("d"), inserted("e")]), madeAfter: 140),
            // The app's generic step: no code action at all.
            .init(tool: "write_to_file", arguments: write("/work/ag/generic.py", overwrite: true, content: "ZEBRA-content\n"), type: 132, payload: nil, madeAfter: 150),
            .init(tool: "write_to_file", arguments: write("/work/ag/fresh.py", overwrite: false, content: "ZEBRA-content\nb\n"), type: 132, payload: nil, madeAfter: 160),
            // One of Antigravity's own documents, and files in the home and a temporary folder.
            .init(tool: "write_to_file", arguments: write("/Users/test/.gemini/antigravity-cli/brain/c1/plan.md", overwrite: true, content: "ZEBRA-content\n", artifact: true),
                  payload: F.codeAction(target: "/Users/test/.gemini/antigravity-cli/brain/c1/plan.md", created: true, diff: [inserted("ZEBRA-content"), inserted("")]), madeAfter: 170),
            .init(tool: "write_to_file", arguments: write("/Users/test/notes.txt", overwrite: true, content: "ZEBRA-content\n"),
                  payload: F.codeAction(target: "/Users/test/notes.txt", created: true, diff: [inserted("ZEBRA-content"), inserted("")]), madeAfter: 180),
            .init(tool: "write_to_file", arguments: write("/tmp/ag/out.txt", overwrite: true, content: "ZEBRA-content\n"),
                  payload: F.codeAction(target: "/tmp/ag/out.txt", created: true, diff: [inserted("ZEBRA-content"), inserted("")]), madeAfter: 190, finishedAfter: nil),
            // Still running when the database was read.
            .init(tool: "write_to_file", arguments: write("/work/ag/running.py", overwrite: true, content: "ZEBRA-content\n"), status: 2, payload: nil, madeAfter: 200),
            // Not an edit tool.
            .init(tool: "view_file", arguments: ["AbsolutePath": "/work/ag/new.py"], type: 8, payload: nil, madeAfter: 210),
        ]
        let db = try F.conversation("c1", in: root, requests: [.init(input: 100, output: 20)], workspace: "/work/ag", created: created, edits: edits)
        let parsed = antigravityRecord(db)
        let record = try #require(parsed.record)
        #expect(!parsed.readFailed && record.projectPath == "/work/ag" && record.editsAreRead)
        let files = try #require(record.fileEdits)
        #expect(Set(files.keys) == ["/work/ag/new.py", "/work/ag/old.py", "/work/ag/missing.py", "/work/ag/many.py", "/work/ag/generic.py", "/work/ag/fresh.py",
                                    "/Users/test/.gemini/antigravity-cli/brain/c1/plan.md", "/Users/test/notes.txt", "/tmp/ag/out.txt"])
        let new = try #require(files["/work/ag/new.py"])
        #expect(new.creates == 1 && new.createdLines == 3 && new.edits == 1 && new.linesAdded == 2 && new.linesRemoved == 1 && new.linesKnown)
        // The time the step finished: 120 s in, and 30 s to run.
        #expect(new.lastAt == created.addingTimeInterval(150) && new.place == .insideProject)
        let old = try #require(files["/work/ag/old.py"])
        #expect(old.edits == 1 && old.creates == 0 && old.linesAdded == 1 && old.linesRemoved == 2 && old.lastAt == created.addingTimeInterval(115))
        #expect(files["/work/ag/missing.py"]?.failed == 1 && files["/work/ag/missing.py"]?.wasChanged == false)
        let many = try #require(files["/work/ag/many.py"])
        #expect(many.edits == 2 && many.linesAdded == 2 && many.linesRemoved == 2)
        let generic = try #require(files["/work/ag/generic.py"])
        #expect(generic.edits == 1 && generic.creates == 0 && generic.linesKnown == false)
        let fresh = try #require(files["/work/ag/fresh.py"])
        #expect(fresh.creates == 1 && fresh.createdLines == 2 && fresh.linesKnown)
        #expect(files["/Users/test/.gemini/antigravity-cli/brain/c1/plan.md"]?.place == .agentHome)
        #expect(files["/Users/test/notes.txt"]?.place == .home && files["/Users/test/notes.txt"]?.createdLines == 1)
        // A step with no `completed_at` is stamped with when it was made.
        #expect(files["/tmp/ag/out.txt"]?.place == .temporary && files["/tmp/ag/out.txt"]?.lastAt == created.addingTimeInterval(190))
        #expect(files["/work/ag/running.py"] == nil)
        #expect(files.values.allSatisfy { $0.lastLine == nil })
        #expect(record.filesChanged == 8 && record.fileEditsBeyondCap == nil)
        #expect(record.toolCalls["write_to_file"] == 8 && record.toolCalls["replace_file_content"] == 2 && record.toolCalls["view_file"] == 1)
        // Completed edit tools alone establish neither a turn ending nor a notable shell command.
        #expect(record.recordsAreRead && record.endings?.isEmpty == true && record.commandNotes?.isEmpty == true)
    }

    @Test func readAndUnreadAntigravityConversationsAreToldApart() throws {
        let F = AntigravityFixture.self
        let root = TestSandbox.tempDirectory("antigravity-edits-read-or-not").appending(path: "antigravity-cli")
        // Read, with no edit tool: an empty map.
        let quiet = try F.conversation("quiet", in: root, requests: [.init(input: 10, output: 2)], tools: ["view_file"])
        #expect(antigravityRecord(quiet).record?.fileEdits == [:])
        // Encrypted: listed from its index row, its steps never read.
        let encrypted = try F.encrypted("locked", in: root)
        let summary = AntigravitySummary(id: "locked", title: "An older conversation", stepCount: 4, lastModified: Date())
        let listed = AntigravityConversations.parse(AntigravityConversations.Source(file: encrypted, product: "antigravity", summary: summary), projects: [:])
        #expect(listed.record != nil && listed.record?.fileEdits == nil && listed.record?.editsAreRead == true)
        // A `steps` table from before the status column: the conversation is read, its edits are not.
        let older = root.appending(path: "conversations/older.db")
        let metadata = F.stepMetadata(created: Date(), completed: Date(), tool: "write_to_file", arguments: ["TargetFile": "/work/ag/a.py", "Overwrite": false, "CodeContent": "x\n"])
        try F.exec(older, """
        CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, metadata blob, step_payload blob, PRIMARY KEY (idx));
        CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
        CREATE TABLE trajectory_metadata_blob (id text DEFAULT "main", data blob, PRIMARY KEY (id));
        INSERT INTO steps (idx, step_type, metadata, step_payload) VALUES (0, 14, X'\(F.stepMetadata(created: Date(), tool: nil).hex)', X'\(F.userInput("Write it").hex)');
        INSERT INTO steps (idx, step_type, metadata) VALUES (1, 5, X'\(metadata.hex)');
        """)
        #expect(try AntigravityEdits.stepFacts(path: older.path).get() == nil)
        let unread = AntigravityConversations.parseDatabase(AntigravityConversations.Source(file: older, product: "antigravity-cli", summary: nil), projects: [:])
        #expect(!unread.readFailed && unread.record?.toolCalls["write_to_file"] == 1 && unread.record?.fileEdits == nil)
        // The pure builder without the facts beside the rows says not read too.
        let bare = AntigravityConversations.record(AntigravityConversations.Source(file: quiet, product: "antigravity-cli", summary: nil),
                                                   generations: [Data(F.generation(.init(input: 1, output: 1)).bytes)], steps: [], trajectory: nil, firstInput: nil, projects: [:])
        #expect(bare != nil && bare?.fileEdits == nil)
    }

    @Test func codeActionPayloadsAreReadInBatchesAndOverTheCapAreLeft() throws {
        let F = AntigravityFixture.self
        let root = TestSandbox.tempDirectory("antigravity-edits-batches").appending(path: "antigravity-cli")
        let edits = (0..<7).map { i in
            AntigravityFixture.EditStep(tool: "write_to_file", arguments: ["TargetFile": "/work/ag/f\(i).py", "Overwrite": true, "CodeContent": "a\nb\n"],
                                        payload: F.codeAction(target: "/work/ag/f\(i).py", created: true, diff: [.init(type: 1, text: "a"), .init(type: 1, text: "b"), .init(type: 1, text: "")]))
        }
        let db = try F.conversation("c1", in: root, requests: [.init(input: 10, output: 2)], edits: edits)
        let whole = try #require(try AntigravityEdits.stepFacts(path: db.path).get())
        let batched = try #require(try AntigravityEdits.stepFacts(path: db.path, batch: 3).get())
        #expect(whole == batched && whole.outcomes.count == 7 && whole.status.count == 9 && whole.status.values.allSatisfy { $0 == 3 })
        // A payload over the cap is not loaded; its step falls back to what the arguments say.
        let capped = try #require(try AntigravityEdits.stepFacts(path: db.path, maxPayloadBytes: 8).get())
        #expect(capped.outcomes.isEmpty && capped.status.count == 9)
        #expect(antigravityRecord(db).record?.fileEdits?.values.allSatisfy { $0.creates == 1 && $0.createdLines == 2 } == true)
    }

    // MARK: Both

    /// The one sentence these readers can put on screen is the coverage note for a store that did not answer.
    /// HANDOFF_PLAN §3 rule 1 names the words no sentence about a file change may carry.
    @Test func theOnlySentenceTheseReadersWriteCarriesNoCauseWord() {
        let failures: [SQLite.ReadFailure] = [
            .missing, .cannotOpen(code: 14, message: "unable to open database file"), .cannotPrepare(code: 1, message: "no such table: cursorDiskKV"),
            .interrupted(code: 5, message: "database is locked", rowsSoFar: 3), .rowLimitExceeded(limit: 200_000),
            .exhausted(.cannotOpen(code: 14, message: "unable to open database file"), tried: ["refused the same way on each of 3 attempts over 1.9 s"]),
        ]
        for failure in failures {
            let sentence = CursorEdits.unreadNote(failure)
            #expect(sentence.hasPrefix("Cursor history ") && sentence.hasSuffix("."))
            let words = Set(sentence.lowercased().split { !$0.isLetter }.map(String.init))
            for banned in ["broke", "damaged", "corrupted", "forgot", "lost", "safe"] {
                #expect(!words.contains(banned), "\(banned) in \(sentence)")
            }
        }
    }

    @Test func bothAgentsAreAmongTheOnesWhoseEditsAreRead() {
        #expect(FileEditCoverage.agents.isSuperset(of: [.claude, .codex, .cursor, .antigravity]))
        #expect(!FileEditCoverage.agents.contains(.opencode) && !FileEditCoverage.agents.contains(.copilot))
    }

    @Test func noContentReachesTheSessionCache() throws {
        let C = CursorEditFixture.self
        let cursorRoot = try C.home("cache-cursor", rows: C.rows("c1", bubbles: [
            C.bubble("a1", seconds: 5, tool: C.editV2("/work/app/Sources/Parser.swift")),
            C.bubble("a2", seconds: 6, tool: C.searchReplaceLegacy("Sources/Lexer.swift", chunks: [C.chunk(added: 4, removed: 2)])),
            C.bubble("a3", seconds: 7, tool: C.v2WithDiff("write", "/work/app/NEW.md", chunks: [C.chunk(added: 5, removed: 1)])),
            C.bubble("a4", seconds: 8, tool: C.editFile("Tests/ParserTests.swift", chunks: [C.chunk(added: 1, removed: 1)])),
            C.bubble("a5", seconds: 9, tool: C.deleteFile("Sources/Old.swift")),
        ]))
        let cursor = try #require(cursorRecords(cursorRoot)["c1"])
        let F = AntigravityFixture.self
        let agRoot = TestSandbox.tempDirectory("cache-antigravity").appending(path: "antigravity-cli")
        let db = try F.conversation("c1", in: agRoot, requests: [.init(input: 10, output: 2)], prompt: "Write the module", edits: [
            .init(tool: "write_to_file", arguments: ["TargetFile": "/work/ag/new.py", "Overwrite": true, "CodeContent": "ZEBRA-code-content\n", "Description": "ZEBRA-description"],
                  payload: F.codeAction(target: "/work/ag/new.py", created: true, diff: [.init(type: 1, text: "ZEBRA-diff-line"), .init(type: 1, text: "")])),
            .init(tool: "replace_file_content",
                  arguments: ["TargetFile": "/work/ag/new.py", "TargetContent": "ZEBRA-target-content", "ReplacementContent": "ZEBRA-replacement-content", "StartLine": 1, "EndLine": 1],
                  payload: F.codeAction(target: "/work/ag/new.py", diff: [.init(type: 2, text: "ZEBRA-diff-line"), .init(type: 1, text: "ZEBRA-diff-line-2")])),
        ])
        let antigravity = try #require(antigravityRecord(db).record)
        #expect(cursor.filesChanged == 5 && antigravity.filesChanged == 1)

        var index = SessionIndex()
        index.sessions = [cursor, antigravity]
        index.indexedAt = Date()
        let bytes = try #require(SessionIndexer.encodeCache(index))
        let text = String(decoding: bytes, as: UTF8.self)
        // The tallies are there, by path …
        #expect(text.contains("Parser.swift") && text.contains("new.py") && text.contains("fileEdits"))
        // … and nothing a tool was handed or handed back: every such string in both fixtures is marked.
        #expect(!text.contains("ZEBRA"))
        for word in ["diffString", "oldString", "newString", "streamingContent", "contentsAfterEdit", "CodeContent", "ReplacementContent", "TargetContent",
                     "beforeContentId", "composer.content."] {
            #expect(!text.contains(word), "\(word)")
        }
        // The cache reads back to the same tallies, with no line to open.
        let decoded = try JSONDecoder().decode(SessionIndex.self, from: bytes)
        #expect(decoded.sessions.first { $0.agent == .cursor }?.fileEdits == cursor.fileEdits)
        #expect(decoded.sessions.first { $0.agent == .antigravity }?.fileEdits == antigravity.fileEdits)
        #expect(decoded.sessions.allSatisfy { $0.fileEdits?.values.allSatisfy { $0.lastLine == nil } == true })
    }

    @Test func aRecordWithEditsRestoredFromTheCacheIsNotFlaggedByTheAudit() throws {
        let F = AntigravityFixture.self
        let root = TestSandbox.tempDirectory("antigravity-edits-audit").appending(path: "antigravity-cli")
        let db = try F.conversation("c1", in: root, requests: [.init(input: 10, output: 2)], edits: [
            .init(tool: "write_to_file", arguments: ["TargetFile": "/work/ag/new.py", "Overwrite": true, "CodeContent": "a\n"],
                  payload: F.codeAction(target: "/work/ag/new.py", created: true, diff: [.init(type: 1, text: "a"), .init(type: 1, text: "")])),
        ])
        let source = AntigravityConversations.Source(file: db, product: "antigravity-cli", summary: nil)
        let parsed = try #require(AntigravityConversations.parse(source, projects: [:]).record)
        // What the cache holds is the record after the pass's roll-up, which stamps the files changed in its tree.
        let cached = try #require(SessionIndexer.rollUpChildren([parsed]).first)
        #expect(cached.filesChangedInTree == 1 && parsed.filesChangedInTree == nil)
        let again = try #require(AntigravityConversations.parse(source, projects: [:]).record)
        #expect(SessionAudit.differences(cached: cached, fresh: again).isEmpty)
        // A real difference in what was read is still one.
        var other = again
        other.fileEdits?["/work/ag/new.py"]?.creates = 2
        #expect(!SessionAudit.differences(cached: cached, fresh: other).isEmpty)
    }

    @Test func aConversationThatWasNotReadStaysNilThroughTheCache() throws {
        var unread = SessionRecord(agent: .cursor, sessionId: "u", projectPath: "", title: "t", firstPrompt: "", startedAt: nil, endedAt: nil, models: [],
                                   usage: TokenUsage(), usageAvailability: .absent, costEstimate: nil, turns: 0, userMessages: 0, toolCalls: [:], toolResultChars: [:],
                                   skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil, lastContextTokens: nil, contextWindow: nil,
                                   transcriptPath: "db:cursor:u:/x", transcriptBytes: 0, cliVersion: nil, gitBranch: nil, isSubagent: false, source: "Cursor desktop", resumeCommand: nil)
        var read = unread
        read.sessionId = "r"
        read.transcriptPath = "db:cursor:r:/x"
        read.fileEdits = [:]
        unread.fileEdits = nil
        var index = SessionIndex()
        index.sessions = [unread, read]
        let decoded = try JSONDecoder().decode(SessionIndex.self, from: try #require(SessionIndexer.encodeCache(index)))
        #expect(decoded.sessions.first { $0.sessionId == "u" }?.fileEdits == nil)
        #expect(decoded.sessions.first { $0.sessionId == "r" }?.fileEdits == [:])
    }
}
