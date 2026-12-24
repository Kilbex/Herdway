import Foundation
import Testing
@testable import Herdway

/// What it changed (HANDOFF_PLAN T98): Claude Code's Edit, Write and notebook results and Codex's `FileChange` items
/// through `ClaudeTranscripts.parse` and `CodexSessions.indexed` — every kind, status, note and place the plan reads, the
/// history a branch, a fork or a spawned child copies in, a rollout read from its end — and the cache, which holds
/// counts and offsets and never a patch.
@Suite(.sandboxedWrites)
struct FileEditTests {
    private let project = "/code/app"
    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    private func stamp(_ minute: Int) -> String { String(format: "2026-10-08T14:%02d:00.000Z", minute) }
    private func date(_ minute: Int) -> Date { ClaudeTranscripts.date(stamp(minute))! }
    private func usage() -> [String: Any] {
        ["input_tokens": 1000, "output_tokens": 50, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0]
    }
    private func call(_ minute: Int, id: String, tool: String, input: [String: Any], cwd: String? = nil) -> String {
        line(["type": "assistant", "parentUuid": "p", "uuid": "a\(minute)", "requestId": "r\(minute)", "cwd": cwd ?? project, "sessionId": "s1",
              "version": "2.1.294", "timestamp": stamp(minute),
              "message": ["model": "claude-opus-5", "id": "m\(minute)", "stop_reason": "tool_use", "usage": usage(),
                          "content": [["type": "tool_use", "id": id, "name": tool, "input": input]]]])
    }
    private func result(_ minute: Int, id: String, _ toolUseResult: Any?, error: Bool = false, text: String = "The file has been updated successfully.") -> String {
        var block: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": text]
        if error { block["is_error"] = true }
        var record: [String: Any] = ["type": "user", "parentUuid": "p", "uuid": "u\(minute)", "sessionId": "s1", "timestamp": stamp(minute),
                                     "message": ["role": "user", "content": [block]]]
        if let toolUseResult { record["toolUseResult"] = toolUseResult }
        return line(record)
    }
    private func hunk(_ lines: [String]) -> [String: Any] {
        ["oldStart": 1, "oldLines": lines.filter { !$0.hasPrefix("+") }.count, "newStart": 1, "newLines": lines.filter { !$0.hasPrefix("-") }.count, "lines": lines]
    }
    /// An Edit's result as 2.1.294 writes it, with a file whose own text must never reach the cache.
    private func edit(_ path: String, hunks: [[String: Any]], extra: [String: Any] = [:]) -> [String: Any] {
        var r: [String: Any] = ["filePath": path, "oldString": "let secretOldString = 1", "newString": "let secretNewString = 2",
                                "originalFile": "let secretOldString = 1\n", "structuredPatch": hunks, "userModified": false, "replaceAll": false]
        for (k, v) in extra { r[k] = v }
        return r
    }
    private func write(_ path: String, type: String, content: String, hunks: [[String: Any]] = [], extra: [String: Any] = [:]) -> [String: Any] {
        var r: [String: Any] = ["type": type, "filePath": path, "content": content, "structuredPatch": hunks,
                                "originalFile": type == "create" ? NSNull() : "old\n" as Any, "userModified": false]
        for (k, v) in extra { r[k] = v }
        return r
    }
    private func parse(_ lines: [String], _ name: String = "s1.jsonl") throws -> SessionRecord {
        try #require(ClaudeTranscripts.parse(SaidFixtures.write(lines, name, in: TestSandbox.tempDirectory("edits-claude"))))
    }
    private func opening() -> String {
        line(["type": "user", "parentUuid": "p", "uuid": "u0", "cwd": project, "sessionId": "s1", "version": "2.1.294",
              "timestamp": stamp(0), "message": ["role": "user", "content": "make the change"]])
    }

    // MARK: Claude Code

    @Test func anEditsPatchACreateAnUpdateAndAFailedCall() throws {
        let a = "\(project)/Sources/A.swift", b = "\(project)/docs/plan.md", c = "\(project)/Sources/C.swift"
        let r = try parse([
            opening(),
            call(1, id: "t1", tool: "Edit", input: ["file_path": a, "old_string": "x", "new_string": "y", "replace_all": false]),
            // Two hunks: +3 −1 and +1 −2. Context lines and a hunk's header count as neither.
            result(2, id: "t1", edit(a, hunks: [hunk([" keep", "-old", "+new", "+newer", "+newest"]), hunk(["-gone", "-gone too", "+back", " keep"])])),
            call(3, id: "t2", tool: "Write", input: ["file_path": b, "content": "one\ntwo\nthree\n"]),
            // A create carries an empty patch; its lines are the content's.
            result(4, id: "t2", write(b, type: "create", content: "one\ntwo\nthree\n")),
            call(5, id: "t3", tool: "Write", input: ["file_path": a, "content": "whole file\n"]),
            // A whole-file write over a file that existed: an edit, with its own patch.
            result(6, id: "t3", write(a, type: "update", content: "whole file\n", hunks: [hunk(["-a", "-b", "+whole file"])])),
            call(7, id: "t4", tool: "Edit", input: ["file_path": c, "old_string": "nope", "new_string": "y", "replace_all": false]),
            // A call the tool refused: a string where the record would be, and `is_error` on its block.
            result(8, id: "t4", "Error: String to replace not found in file.", error: true, text: "String to replace not found in file."),
            call(9, id: "t5", tool: "Edit", input: ["file_path": a, "old_string": "q", "new_string": "z", "replace_all": false]),
            result(10, id: "t5", "Error: File has not been read yet.", error: true),
        ])
        let edits = try #require(r.fileEdits)
        #expect(Set(edits.keys) == [a, b, c])
        let ta = try #require(edits[a])
        #expect(ta.edits == 2 && ta.creates == 0 && ta.linesAdded == 5 && ta.linesRemoved == 5 && ta.createdLines == 0)
        #expect(ta.failed == 1 && ta.linesKnown && ta.place == .insideProject && ta.wasChanged)
        #expect(ta.lastLine == 11 && ta.lastAt == date(10), "the last record of the file, failed or not, is where Show in conversation opens")
        let tb = try #require(edits[b])
        #expect(tb.creates == 1 && tb.edits == 0 && tb.createdLines == 3 && tb.linesAdded == 0 && tb.lastLine == 5)
        let tc = try #require(edits[c])
        #expect(tc.failed == 1 && !tc.wasChanged && tc.linesAdded == 0, "a refused call is a row that says failed, never a change")
        #expect(r.filesChanged == 2, "a file whose every call failed was not changed")
        let summary = try #require(r.editSummary)
        #expect(summary.files == 2 && summary.created == 1 && summary.linesAdded == 5 && summary.linesRemoved == 5 && summary.createdLines == 3)
        #expect(summary.failedCalls == 2 && summary.failedOnly == 1 && summary.outsideProject == 0)
    }

    /// A Write result that names no `type`: whether the file existed before is then what `originalFile` says — null
    /// for a file that was not there, its text for one that was.
    @Test func aWriteWithNoTypeIsACreateOnlyWhereThereWasNoFileBefore() throws {
        let fresh = "\(project)/fresh.md", over = "\(project)/over.md", silent = "\(project)/silent.md"
        func untyped(_ path: String, original: Any?) -> [String: Any] {
            var r: [String: Any] = ["filePath": path, "content": "one\ntwo\n", "structuredPatch": [[String: Any]](), "userModified": false]
            if let original { r["originalFile"] = original }
            return r
        }
        let r = try parse([
            opening(),
            call(1, id: "t1", tool: "Write", input: ["file_path": fresh, "content": "one\ntwo\n"]),
            result(2, id: "t1", untyped(fresh, original: NSNull())),
            call(3, id: "t2", tool: "Write", input: ["file_path": over, "content": "one\ntwo\n"]),
            result(4, id: "t2", untyped(over, original: "old\n")),
            call(5, id: "t3", tool: "Write", input: ["file_path": silent, "content": "one\ntwo\n"]),
            result(6, id: "t3", untyped(silent, original: nil)),
        ])
        let edits = try #require(r.fileEdits)
        #expect(edits[fresh]?.creates == 1 && edits[fresh]?.edits == 0 && edits[fresh]?.createdLines == 2, "no file before: created, its lines the content's")
        #expect(edits[over]?.creates == 0 && edits[over]?.edits == 1 && edits[over]?.createdLines == 0, "a file was there: an edit")
        #expect(edits[silent]?.creates == 0 && edits[silent]?.edits == 1, "a record that says neither is not called a create")
    }

    @Test func claudeCodesOwnNotesAreCountedAsItsNotes() throws {
        let p = "\(project)/a.txt"
        func one(_ extra: [String: Any]) throws -> FileEditTally {
            let r = try parse([opening(), call(1, id: "t", tool: "Edit", input: ["file_path": p]),
                               result(2, id: "t", edit(p, hunks: [hunk(["+x"])], extra: extra))], "flags-\(UUID().uuidString).jsonl")
            return try #require(r.fileEdits?[p])
        }
        #expect(try one(["userModified": true]).userModified == 1)
        #expect(try one(["staleRecovered": true]).staleRecovered == 1)
        #expect(try one(["contentNotInModelContext": true]).contentNotInModelContext == 1)
        #expect(try one(["memdirStamped": true]).memory == 1)
        let plain = try one([:])
        #expect(plain.userModified == 0 && plain.staleRecovered == 0 && plain.contentNotInModelContext == 0 && plain.memory == 0)
        // Held for the machine's owner to review: "the file is unchanged" in the schema's own words.
        let held = try one(["staged": true, "stagedWording": "review"])
        #expect(held.held == 1 && !held.wasChanged && held.linesAdded == 0)
    }

    @Test func aMultiEditAndANotebookEditAsTheBinaryShapesThem() throws {
        let p = "\(project)/b.swift", nb = "\(project)/analysis.ipynb", other = "\(project)/missing.ipynb"
        let r = try parse([
            opening(),
            call(1, id: "m", tool: "MultiEdit", input: ["file_path": p, "edits": [["old_string": "a", "new_string": "b"], ["old_string": "c", "new_string": "d"], ["old_string": "e", "new_string": "f"]]]),
            result(2, id: "m", ["filePath": p, "edits": [], "originalFileContents": "a\nc\ne\n", "structuredPatch": [hunk(["-a", "+b", "-c", "+d", "-e", "+f"])], "userModified": false]),
            call(3, id: "n1", tool: "NotebookEdit", input: ["notebook_path": nb, "new_source": "print(1)", "edit_mode": "replace", "cell_id": "c1"]),
            // NotebookEdit's result (2.1.294 `ZFr`): the cell, the whole notebook before and after, and no patch.
            result(4, id: "n1", ["new_source": "print(1)", "cell_id": "c1", "cell_type": "code", "language": "python", "edit_mode": "replace",
                                 "notebook_path": nb, "original_file": "{}", "updated_file": "{\"cells\":[]}"], text: "Updated cell c1 with print(1)"),
            call(5, id: "n2", tool: "NotebookEdit", input: ["notebook_path": nb, "new_source": "x", "edit_mode": "replace", "cell_id": "zz"]),
            result(6, id: "n2", ["new_source": "x", "cell_type": "code", "language": "python", "edit_mode": "replace", "error": "Cell with ID \"zz\" not found in notebook.",
                                 "notebook_path": nb, "original_file": "", "updated_file": ""], error: true, text: "Cell with ID \"zz\" not found in notebook."),
            // The record's own `error` is enough: a result block that does not also carry `is_error` is still a failure.
            call(7, id: "n3", tool: "NotebookEdit", input: ["notebook_path": other, "new_source": "x", "edit_mode": "replace", "cell_id": "zz"]),
            result(8, id: "n3", ["new_source": "x", "cell_type": "code", "language": "python", "edit_mode": "replace", "error": "Notebook file does not exist.",
                                 "notebook_path": other, "original_file": "", "updated_file": ""], text: "Notebook file does not exist."),
        ])
        let multi = try #require(r.fileEdits?[p])
        #expect(multi.edits == 3 && multi.linesAdded == 3 && multi.linesRemoved == 3 && multi.linesKnown)
        let notebook = try #require(r.fileEdits?[nb])
        #expect(notebook.edits == 1 && notebook.failed == 1 && !notebook.linesKnown && notebook.linesAdded == 0)
        let missing = try #require(r.fileEdits?[other])
        #expect(missing.failed == 1 && missing.edits == 0 && !missing.wasChanged, "an error the record names is never a change")
    }

    @Test func whereTheFileIsIsReadFromItsPathAlone() throws {
        let home = FS.home.path
        let memory = AgentKind.claude.homeDirectory.appending(path: "projects/-code-app/memory/notes.md").path
        let cases: [(String, EditPlace)] = [("\(project)/in.swift", .insideProject), (memory, .agentHome), ("/tmp/herdway-scratch/out.txt", .temporary),
                                             ("/private/var/folders/ab/T/x.log", .temporary), ("\(home)/notes/todo.md", .home), ("/opt/elsewhere/x.conf", .elsewhere)]
        var lines = [opening()]
        for (i, c) in cases.enumerated() {
            lines.append(call(i * 2 + 1, id: "t\(i)", tool: "Write", input: ["file_path": c.0, "content": "x\n"]))
            lines.append(result(i * 2 + 2, id: "t\(i)", write(c.0, type: "create", content: "x\n", extra: c.1 == .agentHome ? ["memdirStamped": true] : [:])))
        }
        // The tool refuses a relative path; one written by a build that did not is joined to the session's folder.
        lines.append(call(20, id: "rel", tool: "Edit", input: ["file_path": "Sources/Rel.swift"]))
        lines.append(result(21, id: "rel", ["filePath": "Sources/Rel.swift", "structuredPatch": [hunk(["+r"])], "userModified": false]))
        let r = try parse(lines)
        let edits = try #require(r.fileEdits)
        for c in cases { #expect(edits[c.0]?.place == c.1, "\(c.0)") }
        #expect(edits["\(project)/Sources/Rel.swift"]?.place == .insideProject)
        let summary = try #require(r.editSummary)
        #expect(summary.files == 7 && summary.inAgentHome == 1 && summary.inMemory == 1)
        #expect(summary.outsideProject == 4, "temporary ×2, the home folder, elsewhere — the agent's own folder is counted apart")
        // The order: the agent's own folder before the project, the project before a temporary folder.
        #expect(EditPlace.of("/tmp/proj/a", project: "/tmp/proj", home: home, agentHomes: []) == .insideProject)
        #expect(EditPlace.of("/h/.claude/x", project: "/h", home: "/h", agentHomes: ["/h/.claude"]) == .agentHome)
        #expect(EditPlace.of("/code/application/a", project: "/code/app", home: "/h", agentHomes: []) == .elsewhere, "a sibling folder is not inside the project")
        #expect(EditPlace.of("relative/a", project: "/code/app", home: "/h", agentHomes: []) == .unknown)
        #expect(EditPlace.of("/x/a", project: "/", home: "/h", agentHomes: []) == .elsewhere, "the root is no project")
        #expect(!EditPlace.temporary.isCheckedWithGit && !EditPlace.agentHome.isCheckedWithGit && EditPlace.home.isCheckedWithGit)
    }

    @Test func aLineWithTwoResultsGivesItsRecordToTheFileItNames() throws {
        let a = "\(project)/a.swift", b = "\(project)/b.swift"
        let both = line(["type": "assistant", "parentUuid": "p", "uuid": "a1", "requestId": "r1", "cwd": project, "sessionId": "s1", "timestamp": stamp(1),
                         "message": ["model": "claude-opus-5", "id": "m1", "usage": usage(),
                                     "content": [["type": "tool_use", "id": "ta", "name": "Edit", "input": ["file_path": a]],
                                                 ["type": "tool_use", "id": "tb", "name": "Edit", "input": ["file_path": b]]]]])
        let answers = line(["type": "user", "parentUuid": "p", "uuid": "u2", "sessionId": "s1", "timestamp": stamp(2),
                            "toolUseResult": edit(b, hunks: [hunk(["+one", "+two"])]),
                            "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "ta", "content": "ok"],
                                                                    ["type": "tool_result", "tool_use_id": "tb", "content": "ok"]]]])
        let r = try parse([opening(), both, answers])
        #expect(r.fileEdits?[b]?.linesAdded == 2 && r.fileEdits?[b]?.linesKnown == true)
        let other = try #require(r.fileEdits?[a])
        #expect(other.edits == 1 && other.linesAdded == 0 && !other.linesKnown, "an edit with no record of its own is counted, its lines not invented")
        // Two calls on one file answered on one line: the line's one record is the first's, and the second is an
        // edit whose lines are not recorded — never the one record booked twice.
        let twice = line(["type": "assistant", "parentUuid": "p", "uuid": "a1", "requestId": "r1", "cwd": project, "sessionId": "s1", "timestamp": stamp(1),
                          "message": ["model": "claude-opus-5", "id": "m1", "usage": usage(),
                                      "content": [["type": "tool_use", "id": "w1", "name": "Write", "input": ["file_path": b, "content": "one\ntwo\n"]],
                                                  ["type": "tool_use", "id": "w2", "name": "Write", "input": ["file_path": b, "content": "one\ntwo\n"]]]]])
        let once = line(["type": "user", "parentUuid": "p", "uuid": "u2", "sessionId": "s1", "timestamp": stamp(2),
                         "toolUseResult": write(b, type: "create", content: "one\ntwo\n"),
                         "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "w1", "content": "ok"],
                                                                 ["type": "tool_result", "tool_use_id": "w2", "content": "ok"]]]])
        let doubled = try #require(try parse([opening(), twice, once], "twice.jsonl").fileEdits?[b])
        #expect(doubled.creates == 1 && doubled.createdLines == 2 && doubled.edits == 1 && !doubled.linesKnown, "\(doubled)")
    }

    @Test func historyABranchCopiedInIsNotThisSessionsEdit() throws {
        let p = "\(project)/a.swift"
        let copiedCall = line(["type": "assistant", "parentUuid": "p", "uuid": "c1", "requestId": "c1", "cwd": project, "timestamp": stamp(1),
                               "forkedFrom": ["sessionId": "src", "messageUuid": "m0"],
                               "message": ["model": "claude-opus-5", "usage": usage(), "content": [["type": "tool_use", "id": "old", "name": "Edit", "input": ["file_path": p]]]]])
        let copiedResult = line(["type": "user", "parentUuid": "p", "uuid": "c2", "timestamp": stamp(2), "forkedFrom": ["sessionId": "src", "messageUuid": "m1"],
                                 "toolUseResult": edit(p, hunks: [hunk(["+copied"])]),
                                 "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "old", "content": "ok"]]]])
        let r = try parse([copiedCall, copiedResult, opening()])
        #expect(r.fileEdits == [:], "read, and nothing of its own")
        #expect(r.filesChanged == 0)
    }

    // MARK: Codex

    private func item(_ second: Int, changes: [String: Any], status: String? = "completed") -> String {
        var it: [String: Any] = ["type": "FileChange", "id": "fc\(second)", "changes": changes, "stdout": "Success. Updated the following files:\nM a", "stderr": ""]
        if let status { it["status"] = status }
        // The item's `type` first, as serde writes a tagged enum — which is where the reader looks for it.
        let body = String(decoding: try! JSONSerialization.data(withJSONObject: it, options: [.sortedKeys]), as: UTF8.self)
        let ordered = "{\"type\":\"FileChange\"," + body.dropFirst().replacingOccurrences(of: ",\"type\":\"FileChange\"", with: "")
        return String(format: "{\"timestamp\":\"2026-10-08T10:00:%02d.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"thread_id\":\"cx\",\"turn_id\":\"t1\",\"item\":%@}}", second, ordered)
    }
    private func meta(_ extra: String = "") -> String {
        #"{"timestamp":"2026-10-08T10:00:00.000Z","type":"session_meta","payload":{"id":"cx","cwd":"/code/app","timestamp":"2026-10-08T10:00:00.000Z","cli_version":"0.160.1""# + extra + "}}"
    }
    private func thread(_ lines: [String], id: String = "cx") throws -> CodexSessions.Thread {
        let f = SaidFixtures.write(lines, "rollout-2026-10-08T10-00-00-\(id).jsonl", in: TestSandbox.tempDirectory("edits-codex"))
        return CodexSessions.Thread(id: id, rolloutPath: f.path, createdAt: Date(), updatedAt: Date(), cwd: "/code/app", title: "t",
                                    tokensUsed: 0, model: "gpt-6-sol", gitBranch: nil, cliVersion: "0.160.1", firstUserMessage: "",
                                    archived: false, isSubagent: false, source: "cli")
    }
    private let diff = "@@ -1,3 +1,4 @@\n keep\n-old\n+new\n+newer\n--- a removed line that begins with two dashes\n+++ an added one that begins with two pluses\n\\ No newline at end of file\n"

    @Test func aCodexPatchPerKindAndStatus() throws {
        let lines = [
            meta(),
            #"{"timestamp":"2026-10-08T10:00:01.000Z","type":"turn_context","payload":{"model":"gpt-6-sol","cwd":"/code/app/web"}}"#,
            item(2, changes: ["/code/app/new.swift": ["type": "add", "content": "a\nb\n"],
                              "/code/app/old.swift": ["type": "delete", "content": "x\ny\nz\n"],
                              "/code/app/edit.swift": ["type": "update", "unified_diff": diff, "move_path": NSNull()]]),
            item(3, changes: ["/code/app/from.swift": ["type": "update", "unified_diff": "@@ -1 +1 @@\n-a\n+b\n", "move_path": "/code/app/to.swift"]]),
            // A relative path is relative to the folder the turn runs in.
            item(4, changes: ["src/rel.ts": ["type": "update", "unified_diff": "@@ -1 +1,2 @@\n a\n+b\n", "move_path": NSNull()]]),
            item(5, changes: ["/code/app/refused.swift": ["type": "update", "unified_diff": "@@ -1 +1 @@\n-a\n+b\n", "move_path": NSNull()]], status: "declined"),
            item(6, changes: ["/code/app/edit.swift": ["type": "update", "unified_diff": "@@ -1 +1 @@\n-a\n+b\n", "move_path": NSNull()]], status: "failed"),
            // An item with no status is the started form, which a rollout does not keep: not a change this vouches for.
            item(7, changes: ["/code/app/unknown.swift": ["type": "add", "content": "a\n"]], status: nil),
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines), readInFull: true).record)
        let edits = try #require(r.fileEdits)
        let added = try #require(edits["/code/app/new.swift"])
        #expect(added.creates == 1 && added.createdLines == 2 && added.linesAdded == 0)
        let deleted = try #require(edits["/code/app/old.swift"])
        #expect(deleted.deletes == 1 && deleted.linesRemoved == 3)
        let updated = try #require(edits["/code/app/edit.swift"])
        #expect(updated.edits == 1 && updated.linesAdded == 3 && updated.linesRemoved == 2, "a removed line that starts with -- is a line; git's no-newline marker is not")
        #expect(updated.failed == 1 && updated.lastLine == 7)
        #expect(edits["/code/app/from.swift"] == nil, "a moved file is where the patch moved it")
        let moved = try #require(edits["/code/app/to.swift"])
        #expect(moved.moves == 1 && moved.edits == 0 && moved.linesAdded == 1 && moved.linesRemoved == 1)
        #expect(edits["/code/app/web/src/rel.ts"]?.linesAdded == 1)
        #expect(edits["/code/app/refused.swift"]?.failed == 1 && edits["/code/app/refused.swift"]?.wasChanged == false)
        #expect(edits["/code/app/unknown.swift"]?.wasChanged == false)
        #expect(r.filesChanged == 5)
        #expect(edits.values.allSatisfy { $0.place == .insideProject })
    }

    @Test func aRolloutReadFromItsEndHasNoAccountOfItsEdits() throws {
        let lines = [meta(), item(2, changes: ["/code/app/a.swift": ["type": "add", "content": "a\n"]])]
        let tail = try #require(CodexSessions.indexed(try thread(lines, id: "tail"), readInFull: false).record)
        #expect(tail.fileEdits == nil && tail.filesChanged == nil, "not read is nil, never an empty list")
        #expect(HandoffCopy.filesCell(tail, inTree: true).text == "—")
        let full = try #require(CodexSessions.indexed(try thread(lines, id: "full"), readInFull: true).record)
        #expect(full.fileEdits?.count == 1)
        let none = try #require(CodexSessions.indexed(try thread([meta()], id: "none"), readInFull: true).record)
        #expect(none.fileEdits == [:], "read, and nothing changed")
        #expect(HandoffCopy.filesCell(none, inTree: true).text == "")
    }

    @Test func aParentsPatchReplayedIntoTheChildItSpawnedIsNotTheChilds() throws {
        let lines = [
            meta(#","parent_thread_id":"parent""#),
            // The parent's history, replayed under the child's first second.
            item(0, changes: ["/code/app/parents.swift": ["type": "add", "content": "a\n"]]),
            #"{"timestamp":"2026-10-08T10:00:01.000Z","type":"inter_agent_communication_metadata","payload":{}}"#,
            item(30, changes: ["/code/app/childs.swift": ["type": "add", "content": "a\n"]]),
        ]
        let r = try #require(CodexSessions.indexed(try thread(lines, id: "kid"), readInFull: true).record)
        #expect(r.fileEdits.map { Set($0.keys) } == ["/code/app/childs.swift"])
    }

    @Test func codexEditDetailsResolveRelativePathsAndMoves() throws {
        let patch = "@@ -1 +1 @@\n-old\n+new\n"
        let lines = [meta(),
                     #"{"timestamp":"2026-10-08T10:00:01.000Z","type":"turn_context","payload":{"cwd":"/code/app/web"}}"#,
                     item(3, changes: ["src/old.swift": ["type": "update", "unified_diff": patch, "move_path": "src/new.swift"]]),
                     #"{"timestamp":"2026-10-08T10:00:04.000Z","type":"turn_context","payload":{"cwd":"/code/app/api"}}"#,
                     item(5, changes: ["src/new.swift": ["type": "add", "content": "other\n"]])]
        let record = try #require(CodexSessions.indexed(try thread(lines), readInFull: true).record)
        let movedPath = "/code/app/web/src/new.swift"
        #expect(record.fileEdits?[movedPath]?.moves == 1)
        let moved = try #require(EditRecords.load(path: movedPath, sessions: [record]).records.first)
        #expect(moved.line == 3 && moved.after == patch && moved.tally.moves == 1)
        #expect(moved.movedFrom == "/code/app/web/src/old.swift")
        let created = try #require(EditRecords.load(path: "/code/app/api/src/new.swift", sessions: [record]).records.first)
        #expect(created.line == 5 && created.after == "other\n" && created.tally.creates == 1)
    }

    @Test(arguments: ["parent_thread_id", "forked_from_id"])
    func codexEditDetailsExcludeReplayedHistory(_ sourceKey: String) throws {
        let path = "/code/app/shared.swift"
        let lines = [meta(",\"\(sourceKey)\":\"parent\""),
                     item(0, changes: [path: ["type": "add", "content": "parent's content\n"]]),
                     #"{"timestamp":"2026-10-08T10:00:01.000Z","type":"inter_agent_communication_metadata","payload":{}}"#,
                     item(30, changes: [path: ["type": "update", "unified_diff": "@@ -1 +1 @@\n-parent\n+own\n"]])]
        let record = try #require(CodexSessions.indexed(try thread(lines), readInFull: true).record)
        #expect(record.fileEdits?[path]?.creates == 0 && record.fileEdits?[path]?.edits == 1)
        let details = EditRecords.load(path: path, sessions: [record])
        #expect(!details.unreadable && details.records.map(\.line) == [4])
        #expect(details.records.allSatisfy { $0.tally.creates == 0 })
    }

    @Test(arguments: ["failed", "declined"])
    func aFailedMoveIsListedAtItsSourceOnly(_ status: String) throws {
        let from = "/code/app/old.swift", to = "/code/app/new.swift"
        let lines = [meta(),
                     item(3, changes: [from: ["type": "update", "unified_diff": "@@ -1 +1 @@\n-a\n+b\n", "move_path": to]], status: status),
                     item(4, changes: [to: ["type": "add", "content": "created later\n"]])]
        let record = try #require(CodexSessions.indexed(try thread(lines), readInFull: true).record)
        #expect(record.fileEdits?[from]?.failed == 1 && record.fileEdits?[to]?.failed == 0)
        let source = try #require(EditRecords.load(path: from, sessions: [record]).records.first)
        #expect(source.tally.failed == 1 && source.status == status && source.movedFrom == nil)
        #expect(EditRecords.load(path: to, sessions: [record]).records.map(\.line) == [3])
    }

    @Test func aShortenedEditResultIsMarkedForBothAgents() throws {
        let path = "/code/app/a.swift"
        let long = String(repeating: "result ", count: 400)
        let claude = try parse([opening(), call(1, id: "t", tool: "Edit", input: ["file_path": path]),
                                result(2, id: "t", "error", error: true, text: long)])
        let failed = try #require(EditRecords.load(path: path, sessions: [claude]).records.first)
        #expect(failed.said?.count == EditRecords.excerptLimit && failed.cut)
        #expect(HandoffCopy.editRecordSpoken(failed, agent: .claude, isRun: false).contains(HandoffCopy.editCut))

        let changed = item(3, changes: [path: ["type": "add", "content": "a\n"]])
        let message = try #require(JSONL.object(Data(changed.utf8))?.dict("payload")?.dict("item")?.string("stdout"))
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: long, options: [.fragmentsAllowed]), as: UTF8.self)
        let old = String(decoding: try JSONSerialization.data(withJSONObject: message, options: [.fragmentsAllowed]), as: UTF8.self)
        let codex = try #require(CodexSessions.indexed(try thread([meta(), changed.replacingOccurrences(of: old, with: encoded)]), readInFull: true).record)
        let applied = try #require(EditRecords.load(path: path, sessions: [codex]).records.first)
        #expect(applied.said?.count == EditRecords.excerptLimit && applied.cut)
        #expect(HandoffCopy.editRecordSpoken(applied, agent: .codex, isRun: false).contains(HandoffCopy.editCut))
    }

    // MARK: Counting

    @Test func linesAreCountedAsAnEditorCountsThem() {
        #expect(EditLines.count("") == 0)
        #expect(EditLines.count("one") == 1)
        #expect(EditLines.count("one\n") == 1)
        #expect(EditLines.count("one\ntwo") == 2)
        #expect(EditLines.count("\n") == 1)
        #expect(EditLines.count("a\n\nb\n") == 3)
        // Headers before the first hunk are the diff's own; after it every + and − line is the file's.
        let withHeader = "--- a/x.sql\n+++ b/x.sql\n@@ -1,2 +1,2 @@\n--- a comment line removed\n+-- a comment line added\n keep\n"
        let headed = EditLines.unifiedDiff(withHeader)
        #expect(headed.added == 1 && headed.removed == 1)
        let empty = EditLines.unifiedDiff(""), headless = EditLines.unifiedDiff("+no hunk header, so nothing is a file's line\n")
        #expect(empty.added == 0 && empty.removed == 0 && headless.added == 0 && headless.removed == 0)
        let patch = EditLines.structuredPatch([["lines": ["+a", "-b", " c", "+d"]], ["lines": ["-e"]], "not a hunk"])
        #expect(patch.added == 2 && patch.removed == 2)
        // A file with Windows line ends: CR LF is one Character and two bytes, and a line ends at the LF.
        let windows = EditLines.unifiedDiff("@@ -1,3 +1,3 @@\r\n-a\r\n-b\r\n+c\r\n+d\r\n keep\r\n")
        #expect(windows.added == 2 && windows.removed == 2, "a CR LF diff is as many lines as an LF one: \(windows)")
        let mixed = EditLines.unifiedDiff("@@ -1,2 +1,2 @@\n-a\r\n+b\r\n c\r\n")
        #expect(mixed.added == 1 && mixed.removed == 1)
        // A line whose text opens with a combining mark still begins with its `+`: told by the byte, not the Character.
        let marked = EditLines.unifiedDiff("@@ -1 +1 @@\n-\u{301}old\n+\u{301}new\n+\u{FE0F}x\n")
        #expect(marked.added == 2 && marked.removed == 1)
        let hunks = EditLines.structuredPatch([["lines": ["+\u{301}a", "-\u{200D}b", " \u{301}c"]]])
        #expect(hunks.added == 1 && hunks.removed == 1)
        // An empty line inside a hunk, a `@` alone, and the no-newline marker are none of them the file's + or −.
        let odd = EditLines.unifiedDiff("@@ -1 +1 @@\n\n@\n\\ No newline at end of file\n+x")
        #expect(odd.added == 1 && odd.removed == 0)
        // A hunk header is two @: a line that opens with one is not where the file's lines begin.
        let oneAt = EditLines.unifiedDiff("@ one at is no hunk header\n+x\n-y\n")
        #expect(oneAt.added == 0 && oneAt.removed == 0)
    }

    /// A Codex update whose diff is empty says a patch was applied and holds no line of it: an edit, lines not recorded.
    @Test func aCodexUpdateWithAnEmptyDiffHasNoRecordedLines() throws {
        let changes = try #require(CodexEdits.changes(["type": "FileChange", "status": "completed",
                                                       "changes": ["/code/app/a.swift": ["type": "update", "unified_diff": "", "move_path": NSNull()],
                                                                   "/code/app/b.swift": ["type": "update", "unified_diff": "@@ -1 +1 @@\n-a\n+b\n", "move_path": NSNull()]]], cwd: "/code/app"))
        let empty = try #require(changes.first { $0.path == "/code/app/a.swift" }?.tally)
        #expect(empty.edits == 1 && !empty.linesKnown && empty.linesAdded == 0)
        #expect(changes.first { $0.path == "/code/app/b.swift" }?.tally.linesKnown == true)
    }

    /// A relative path is joined as it was written. Nothing is respelled: a project under `/private/tmp` finds its own
    /// file inside itself, under the key the same file has when it is named absolutely.
    @Test func aRelativePathIsJoinedAsWritten() {
        #expect(EditPaths.absolute("rel.py", cwd: "/private/tmp/x") == "/private/tmp/x/rel.py")
        #expect(EditPaths.absolute("./src/../rel.py", cwd: "/private/tmp/x/") == "/private/tmp/x/rel.py", "a trailing slash doubles nothing")
        #expect(EditPaths.absolute("../y/a b.txt", cwd: "/code/app") == "/code/y/a b.txt")
        #expect(EditPaths.absolute("../../../../x", cwd: "/a") == "/x", "nothing climbs above the root")
        #expect(EditPaths.absolute("/private/var/x/a", cwd: "/elsewhere") == "/private/var/x/a", "an absolute path is the record's own spelling")
        #expect(EditPaths.absolute("rel.py", cwd: nil) == nil && EditPaths.absolute("rel.py", cwd: "relative") == nil && EditPaths.absolute("", cwd: "/a") == nil)
        #expect(CodexEdits.absolute("rel.py", cwd: "/private/tmp/x") == "/private/tmp/x/rel.py")
        #expect(EditPlace.of("/private/tmp/x/rel.py", project: "/private/tmp/x", home: "/Users/dev", agentHomes: []) == .insideProject)
    }

    /// A relative path in a Claude Code record is relative to the folder that record names, which a session that
    /// changed folders no longer shares with its first record.
    @Test func aRelativeClaudePathIsUnderItsOwnRecordsFolder() throws {
        let other = "/code/other"
        var answer: [String: Any] = ["type": "user", "parentUuid": "p", "uuid": "u2", "sessionId": "s1", "timestamp": stamp(2), "cwd": other,
                                     "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": "ok"]]]]
        answer["toolUseResult"] = ["type": "create", "filePath": "notes/rel.md", "content": "a\n", "structuredPatch": [[String: Any]](), "originalFile": NSNull()]
        let r = try parse([opening(), call(1, id: "t1", tool: "Write", input: ["file_path": "notes/rel.md", "content": "a\n"], cwd: other), line(answer)])
        #expect(r.fileEdits?.keys.sorted() == ["\(other)/notes/rel.md"], "joined to the record's own folder, not the session's first: \(r.fileEdits?.keys.sorted() ?? [])")
        // The path that is booked is the record's own: relative there and absolute in the call is still relative.
        let asked = try parse([opening(), call(1, id: "t1", tool: "Write", input: ["file_path": "\(other)/notes/rel.md", "content": "a\n"], cwd: other), line(answer)], "asked.jsonl")
        #expect(asked.fileEdits?.keys.sorted() == ["\(other)/notes/rel.md"])
        // A record whose own folder is not an absolute path leaves the session's in place.
        answer["cwd"] = "somewhere"
        let unplaced = try parse([opening(), call(1, id: "t1", tool: "Write", input: ["file_path": "notes/rel.md", "content": "a\n"]), line(answer)], "unplaced.jsonl")
        #expect(unplaced.fileEdits?.keys.sorted() == ["\(project)/notes/rel.md"])
    }

    @Test func claudeEditDetailsResolveRelativePathsInTheResultsFolder() throws {
        func answer(_ minute: Int, _ id: String, folder: String, path: String, content: String) -> String {
            line(["type": "user", "parentUuid": "p", "uuid": "u\(minute)", "sessionId": "s1", "timestamp": stamp(minute), "cwd": folder,
                  "toolUseResult": write(path, type: "create", content: content),
                  "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": id, "content": "ok"]]]])
        }
        let record = try parse([
            opening(),
            call(1, id: "first", tool: "Write", input: ["file_path": "notes/rel.md", "content": "first\n"]),
            answer(2, "first", folder: project, path: "notes/rel.md", content: "first\n"),
            call(3, id: "second", tool: "Write", input: ["file_path": "/code/other/notes/rel.md", "content": "second\n"], cwd: "/code/other"),
            answer(4, "second", folder: "/code/other", path: "notes/rel.md", content: "second\n")])
        #expect(record.fileEdits?.keys.sorted() == ["/code/app/notes/rel.md", "/code/other/notes/rel.md"])
        let first = try #require(EditRecords.load(path: "/code/app/notes/rel.md", sessions: [record]).records.first)
        #expect(first.line == 3 && first.after == "first\n" && first.tally.creates == 1)
        let second = try #require(EditRecords.load(path: "/code/other/notes/rel.md", sessions: [record]).records.first)
        #expect(second.line == 5 && second.after == "second\n" && second.tally.creates == 1)
    }

    @Test func aTallyIsWrittenAsOnlyWhatDiffersFromEmpty() throws {
        var t = FileEditTally()
        t.edits = 1; t.linesAdded = 4; t.place = .insideProject; t.lastLine = 9
        let data = try JSONEncoder().encode(t)
        let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys.sorted()
        #expect(keys == ["edits", "lastLine", "linesAdded", "place"])
        #expect(try JSONDecoder().decode(FileEditTally.self, from: data) == t)
        var full = t
        full.creates = 2; full.deletes = 1; full.moves = 1; full.linesRemoved = 3; full.createdLines = 8; full.linesKnown = false; full.failed = 2; full.held = 1
        full.userModified = 1; full.staleRecovered = 1; full.contentNotInModelContext = 1; full.memory = 1; full.lastAt = Date(timeIntervalSince1970: 1_791_000_000)
        #expect(try JSONDecoder().decode(FileEditTally.self, from: JSONEncoder().encode(full)) == full)
        // A place a later build names, and a negative count, do not refuse the cache.
        let later = try JSONDecoder().decode(FileEditTally.self, from: Data(#"{"edits":-4,"place":"cloud"}"#.utf8))
        #expect(later.edits == 0 && later.place == .unknown && later.linesKnown)
        // The time of the last change is written only where it is not the last record's time.
        var same = t; same.lastAt = Date(timeIntervalSince1970: 1_791_000_000); same.changedAt = same.lastAt
        let sameKeys = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(same)) as? [String: Any]).keys.sorted()
        #expect(!sameKeys.contains("changedAt"))
        #expect(try JSONDecoder().decode(FileEditTally.self, from: JSONEncoder().encode(same)) == same)
        var apart = same; apart.failed = 1; apart.lastAt = Date(timeIntervalSince1970: 1_791_000_900)
        #expect(try JSONDecoder().decode(FileEditTally.self, from: JSONEncoder().encode(apart)) == apart)
        var unknown = same; unknown.changedAt = nil
        #expect(try JSONDecoder().decode(FileEditTally.self, from: JSONEncoder().encode(unknown)) == unknown, "a change with no time stays one")
        // A count near Int.max in a cache file is held to what one change can add: two of them add up without a trap.
        let huge = try JSONDecoder().decode(FileEditTally.self, from: Data(#"{"edits":1,"linesAdded":9223372036854775807,"createdLines":9223372036854775807,"failed":9223372036854775807}"#.utf8))
        #expect(huge.linesAdded == EditLines.limit && huge.createdLines == EditLines.limit && huge.failed == EditLines.limit)
        let summed = EditSummary(["/a": huge, "/b": huge])
        #expect(summed.linesAdded == 2 * EditLines.limit)
    }

    @Test func twoRecordsOfOneFileAddUpAndKeepTheLaterLine() {
        var a = FileEditTally(); a.edits = 1; a.linesAdded = 2; a.lastAt = Date(timeIntervalSince1970: 100); a.lastLine = 5; a.place = .insideProject
        var b = FileEditTally(); b.creates = 1; b.createdLines = 7; b.linesKnown = false; b.lastAt = Date(timeIntervalSince1970: 50); b.lastLine = 99; b.place = .home
        let sum = a + b
        #expect(sum.edits == 1 && sum.creates == 1 && sum.linesAdded == 2 && sum.createdLines == 7 && !sum.linesKnown)
        #expect(sum.lastLine == 5 && sum.lastAt == Date(timeIntervalSince1970: 100) && sum.place == .insideProject)
        #expect((b + a).lastLine == 5, "the later record's line whichever is added to which")
        var undated = FileEditTally(); undated.failed = 1; undated.lastLine = 12
        #expect((a + undated).lastLine == 5, "a record without a time does not displace one that has it")
        // Two records with no time: the later one's line, as the walk met them.
        var first = FileEditTally(); first.edits = 1; first.lastLine = 3
        var second = FileEditTally(); second.edits = 1; second.lastLine = 8
        #expect((first + second).lastLine == 8 && (first + undated).lastLine == 12)
        // The time git's "since" is measured from is the last call that changed the file, not the last record of it.
        var log = FileEditLog()
        let applied = Date(timeIntervalSince1970: 1_000), refusedAt = Date(timeIntervalSince1970: 2_000)
        var change = FileEditTally(); change.edits = 1
        var refusal = FileEditTally(); refusal.failed = 1
        log.add(change, path: "/p/a", place: .insideProject, at: applied, line: 1)
        log.add(refusal, path: "/p/a", place: .insideProject, at: refusedAt, line: 2)
        log.add(refusal, path: "/p/b", place: .insideProject, at: refusedAt, line: 3)
        #expect(log.tallies["/p/a"]?.lastAt == refusedAt && log.tallies["/p/a"]?.lastLine == 2 && log.tallies["/p/a"]?.changedAt == applied)
        #expect(log.tallies["/p/b"]?.changedAt == nil, "a file no call changed has no time of change")
        log.add(change, path: "/p/a", place: .insideProject, at: Date(timeIntervalSince1970: 3_000), line: 4)
        #expect(log.tallies["/p/a"]?.changedAt == Date(timeIntervalSince1970: 3_000))
    }

    @Test func theLogKeepsAThousandFilesAndCountsTheRest() {
        var log = FileEditLog()
        var t = FileEditTally(); t.edits = 1
        for i in 0..<(FileEditLog.limit + 25) { log.add(t, path: "/p/f\(i)", place: .insideProject, at: nil, line: i) }
        log.add(t, path: "/p/f3", place: .insideProject, at: nil, line: 9_999)
        log.add(t, path: "/p/f\(FileEditLog.limit + 3)", place: .insideProject, at: nil, line: 9_999)
        #expect(log.tallies.count == FileEditLog.limit && log.beyondCap == 25, "a file past the cap is counted once however often it is edited")
        #expect(log.tallies["/p/f3"]?.edits == 2)
        // Past the cap the count that goes on is of files changed: a path whose only call failed is not one — until
        // a call changes it.
        var refused = FileEditTally(); refused.failed = 1
        log.add(refused, path: "/p/refused", place: .insideProject, at: nil, line: 10_000)
        #expect(log.beyondCap == 25)
        log.add(t, path: "/p/refused", place: .insideProject, at: nil, line: 10_001)
        #expect(log.beyondCap == 26)
    }

    /// A record is not trusted to name a file this Mac could hold: a path longer than the system allows, or with a
    /// NUL in it, is not kept — it would be written to the cache whole and handed to git beside the real files.
    @Test func aPathNoFileCanHaveIsNotKept() {
        var log = FileEditLog()
        var t = FileEditTally(); t.edits = 1
        log.add(t, path: "/p/" + String(repeating: "x", count: 100_000), place: .insideProject, at: nil, line: 1)
        log.add(t, path: "/p/a\u{0}b", place: .insideProject, at: nil, line: 2)
        log.add(t, path: "/p/" + String(repeating: "é", count: 600), place: .insideProject, at: nil, line: 3)
        #expect(log.tallies.isEmpty && log.beyondCap == 0)
        let longest = "/" + String(repeating: "y", count: FileEditLog.longestPath - 1)
        #expect(longest.utf8.count == 1_023, "PATH_MAX is 1,024 with the byte that ends the string")
        log.add(t, path: longest + "y", place: .insideProject, at: nil, line: 4)
        #expect(log.tallies.isEmpty)
        log.add(t, path: longest, place: .insideProject, at: nil, line: 4)
        log.add(t, path: "/p/line\nbreak.txt", place: .insideProject, at: nil, line: 5)
        #expect(log.tallies.count == 2, "the longest path the system allows is kept, and a newline is a legal part of a name")
    }

    @Test func severalMembersOfAnObjectInOnePass() {
        let json = Data(#"{"a":{"b":1,"filePath":"inner"},"filePath":"/x/y","content":"has \"filePath\": inside","n":null,"list":[1,{"filePath":"deep"}],"last":true}"#.utf8)
        let found = JSONL.topLevelValues(json, keys: ["filePath", "n", "last", "absent", "b"])
        #expect(found["filePath"].map { String(decoding: $0, as: UTF8.self) } == "\"/x/y\"", "a member of a nested object, or a key named inside a string, is not this object's")
        #expect(found["n"].map { String(decoding: $0, as: UTF8.self) } == "null")
        #expect(found["last"].map { String(decoding: $0, as: UTF8.self) } == "true")
        #expect(found["absent"] == nil && found["b"] == nil)
        #expect(JSONL.topLevelValues(Data("[1,2]".utf8), keys: ["a"]).isEmpty)
        #expect(JSONL.topLevelValues(Data(#"{"a":1,"a":2}"#.utf8), keys: ["a"])["a"].map { String(decoding: $0, as: UTF8.self) } == "1")
    }

    // MARK: The cache

    @Test func theCacheHoldsCountsAndNeverAPatch() throws {
        let a = "\(project)/Sources/A.swift"
        let claude = try parse([opening(), call(1, id: "t1", tool: "Edit", input: ["file_path": a, "old_string": "let secretOldString = 1", "new_string": "let secretNewString = 2"]),
                                result(2, id: "t1", edit(a, hunks: [hunk(["-let secretOldString = 1", "+let secretNewString = 2"])])),
                                call(3, id: "t2", tool: "Write", input: ["file_path": "\(project)/b.txt", "content": "secretCreatedContent\n"]),
                                result(4, id: "t2", write("\(project)/b.txt", type: "create", content: "secretCreatedContent\n"))], "cache.jsonl")
        let codex = try #require(CodexSessions.indexed(try thread([meta(), item(2, changes: ["/code/app/c.swift": ["type": "update", "unified_diff": "@@ -1 +1 @@\n-secretDiffRemoved\n+secretDiffAdded\n", "move_path": NSNull()],
                                                                                                "/code/app/d.swift": ["type": "add", "content": "secretAddedContent\n"]])], id: "cache"), readInFull: true).record)
        var index = SessionIndex()
        index.sessions = [claude, codex]
        let data = try #require(SessionIndexer.encodeCache(index))
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["secretOldString", "secretNewString", "secretCreatedContent", "secretDiffRemoved", "secretDiffAdded", "secretAddedContent"] {
            #expect(!text.contains(secret), "\(secret) reached the session cache")
        }
        #expect(text.contains("Sources") && text.contains("fileEdits"), "the paths and their tallies are what is kept")
        let back = try JSONDecoder().decode(SessionIndex.self, from: data)
        #expect(back.sessions.first { $0.agent == .claude }?.fileEdits == claude.fileEdits)
        #expect(back.sessions.first { $0.agent == .codex }?.fileEdits == codex.fileEdits)
    }

    // MARK: A session and the runs it spawned

    private func record(_ id: String, parent: String? = nil, agent: AgentKind = .claude, edits: [String: FileEditTally]?) -> SessionRecord {
        var r = SessionRecord(agent: agent, sessionId: id, projectPath: project, title: id, firstPrompt: "", startedAt: Date(timeIntervalSince1970: 1_791_000_000),
                              endedAt: Date(timeIntervalSince1970: 1_791_000_600), models: [], usage: TokenUsage(), costEstimate: nil, turns: 1, userMessages: 1,
                              toolCalls: [:], toolResultChars: [:], skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
                              lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id).jsonl", transcriptBytes: 1, cliVersion: nil, gitBranch: nil,
                              isSubagent: parent != nil, source: nil, resumeCommand: nil)
        r.parentSessionId = parent
        r.fileEdits = edits
        return r
    }
    private func tally(edits: Int = 1, added: Int = 0, failed: Int = 0, at: TimeInterval = 0) -> FileEditTally {
        var t = FileEditTally()
        t.edits = edits; t.linesAdded = added; t.failed = failed; t.place = .insideProject
        t.lastAt = Date(timeIntervalSince1970: at)
        t.changedAt = t.wasChanged ? t.lastAt : nil
        return t
    }

    /// Git's answer is the tree now, and a cache would make it then (HANDOFF_PLAN T99): the cache has no member to hold
    /// one. The only thing in it named for git is the branch the agent's own record carries.
    @Test func theCacheHasNoPlaceForGitsAnswer() throws {
        var changed = record("root", edits: ["/code/app/a": tally(added: 2, at: 10)])
        changed.gitBranch = "main"
        var index = SessionIndex()
        index.sessions = [changed]
        var members: Set<String> = []
        func walk(_ value: Any) {
            if let object = value as? [String: Any] { for (name, inner) in object { members.insert(name); walk(inner) } }
            else if let list = value as? [Any] { list.forEach(walk) }
        }
        walk(try JSONSerialization.jsonObject(with: try #require(SessionIndexer.encodeCache(index))))
        let gits = members.filter { name in ["git", "commit", "untracked", "checkedat"].contains { name.lowercased().contains($0) } }
        #expect(gits == ["gitBranch"], "the session cache gained a member for what git said: \(gits.sorted())")
        #expect(members.contains("fileEdits"))
    }

    @Test func aSessionsFilesIncludeTheRunsItSpawnedEachFileOnce() throws {
        let root = record("root", edits: ["/code/app/a": tally(added: 2, at: 10), "/code/app/onlyFailed": tally(edits: 0, failed: 1)])
        let child = record("root:agent-1", parent: "root", edits: ["/code/app/a": tally(added: 5, at: 20), "/code/app/b": tally(added: 9, at: 30)])
        // The grandchild's second file is one every call to failed: it is listed, and it is not a file changed.
        let grandchild = record("root:agent-2", parent: "root:agent-1", edits: ["/code/app/c": tally(added: 1, at: 40), "/code/app/refused": tally(edits: 0, failed: 2)])
        let unread = record("root:agent-3", parent: "root", edits: nil)
        let other = record("other", edits: ["/code/app/z": tally()])
        let rolled = SessionIndexer.rollUpChildren([root, child, grandchild, unread, other])
        let byId = Dictionary(uniqueKeysWithValues: rolled.map { ($0.sessionId, $0) })
        #expect(byId["root"]?.filesChanged == 1 && byId["root"]?.filesChangedInTree == 3, "a, b and c — the file the session and its run both edited is one file")
        #expect(byId["root:agent-1"]?.filesChangedInTree == 3 && byId["root:agent-2"]?.filesChangedInTree == 1)
        #expect(byId["root:agent-3"]?.filesChangedInTree == nil && byId["other"]?.filesChangedInTree == 1)
        let members = rolled.filter { $0.sessionId.hasPrefix("root") }
        let files = try #require(EditRollup.files(of: byId["root"]!, members: members))
        #expect(files.map(\.path) == ["/code/app/b", "/code/app/a", "/code/app/c", "/code/app/onlyFailed", "/code/app/refused"], "most lines changed first, then by path")
        let a = try #require(files.first { $0.path == "/code/app/a" })
        #expect(a.tally.edits == 2 && a.tally.linesAdded == 7 && a.sources == ["claude|root", "claude|root:agent-1"])
        #expect(EditRollup.unreadRuns(of: byId["root"]!, members: members) == 1)
        #expect(EditRollup.files(of: unread, members: [unread]) == nil)
        // A parent read from its tail says "not read", whatever its runs hold.
        let tailParent = record("p", agent: .codex, edits: nil), readChild = record("k", parent: "p", agent: .codex, edits: ["/x": tally()])
        #expect(SessionIndexer.rollUpChildren([tailParent, readChild]).first { $0.sessionId == "p" }?.filesChangedInTree == nil)
    }

    @Test func theChipAndTheColumnCountWhatWasChanged() {
        let changed = record("a", edits: ["/code/app/a": tally()])
        let failedOnly = record("b", edits: ["/code/app/a": tally(edits: 0, failed: 2)])
        let nothing = record("c", edits: [:])
        let unread = record("d", agent: .opencode, edits: nil)
        #expect(SessionChip.changedFiles.matches(changed) && !SessionChip.changedFiles.matches(failedOnly))
        #expect(!SessionChip.changedFiles.matches(nothing) && !SessionChip.changedFiles.matches(unread))
        #expect(!SessionChip.editsUncommitted.matches(changed), "uncommitted is git's answer, which no record holds")
        #expect(HandoffCopy.filesCell(changed, inTree: false).text == "1" && HandoffCopy.filesCell(failedOnly, inTree: false).text == "")
        #expect(HandoffCopy.filesCell(unread, inTree: false).text == "—")
        #expect(HandoffCopy.filesCell(unread, inTree: false).help?.contains("only") == true)
        var beyond = changed
        beyond.fileEditsBeyondCap = 40
        #expect(beyond.filesChanged == 41)
    }

    // MARK: Where the session stopped

    @Test func theLastTurnsEndingIsTheNewestEndingWithNoReplyAfterIt() throws {
        let limit: [String: Any] = ["type": "assistant", "parentUuid": "p", "isApiErrorMessage": true, "error": "rate_limit", "timestamp": stamp(3),
                                     "quotaLimits": ["status": "rejected", "resetsAt": 1_791_489_600, "rateLimitType": "five_hour"],
                                     "message": ["model": "<synthetic>", "usage": ["input_tokens": 0, "output_tokens": 0],
                                                 "content": [["type": "text", "text": "You've hit your session limit · resets 2:20am (America/New_York)"]]]]
        let reply = line(["type": "assistant", "parentUuid": "p", "uuid": "a9", "requestId": "r9", "cwd": project, "timestamp": stamp(9),
                          "message": ["model": "claude-opus-5", "id": "m9", "stop_reason": "end_turn", "usage": usage(), "content": [["type": "text", "text": "Done."]]]])
        let stopped = try parse([opening(), line(limit)], "stopped.jsonl")
        #expect(stopped.lastTurnEnding?.kind == .limit)
        let resumed = try parse([opening(), line(limit),
                                 line(["type": "user", "parentUuid": "p", "uuid": "u8", "timestamp": stamp(8), "message": ["role": "user", "content": "carry on"]]), reply], "resumed.jsonl")
        #expect(resumed.endings?.count == 1 && resumed.lastTurnEnding?.kind == .finished, "a session picked up again did not stop on that limit")
        let finished = try parse([opening(), reply], "finished.jsonl")
        #expect(finished.lastTurnEnding?.kind == .finished && finished.lastReplyLine == 2)
        // Codex: an error, then a later turn's reply.
        let error = #"{"timestamp":"2026-10-08T10:02:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1","error":{"codex_error_info":"usage_limit_exceeded","message":"You’ve hit your usage limit."}}}"#
        let message = #"{"timestamp":"2026-10-08T10:09:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}}"#
        #expect(try #require(CodexSessions.indexed(try thread([meta(), error], id: "cs"), readInFull: true).record).lastTurnEnding?.kind == .limit)
        #expect(try #require(CodexSessions.indexed(try thread([meta(), error, message], id: "cr"), readInFull: true).record).lastTurnEnding == nil)
    }
}

@MainActor
@Suite(.sandboxedWrites)
struct CheckGitConcurrencyTests {
    private func makeRepo(_ name: String, file: String) throws -> (repo: String, filePath: String) {
        let dir = TestSandbox.tempDirectory(name)
        let gitDir = dir.appending(path: ".git")
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(to: gitDir.appending(path: "HEAD"), atomically: true, encoding: .utf8)
        let target = dir.appending(path: file)
        try "let x = 1\n".write(to: target, atomically: true, encoding: .utf8)
        let resolvedPath = GitLocator.real(dir.path) ?? dir.path
        let resolved = URL(fileURLWithPath: resolvedPath)
        return (resolvedPath, resolved.appending(path: file).path)
    }

    private func makeSession(_ id: String, project: String, files: [String]) -> SessionRecord {
        let now = Date()
        var tally = FileEditTally()
        tally.edits = 1
        tally.place = .insideProject
        tally.lastAt = now
        tally.changedAt = now
        var record = SessionRecord(
            agent: .claude, sessionId: id, projectPath: project, title: id, firstPrompt: "",
            startedAt: now.addingTimeInterval(-60), endedAt: now, models: [], usage: TokenUsage(),
            costEstimate: nil, turns: 1, userMessages: 1, toolCalls: [:], toolResultChars: [:],
            skillsInvoked: [:], agentsSpawned: [:], commandsInvoked: [:], firstTurnContextTokens: nil,
            lastContextTokens: nil, contextWindow: nil, transcriptPath: "/t/\(id).jsonl",
            transcriptBytes: 1, cliVersion: nil, gitBranch: nil, isSubagent: false, source: nil, resumeCommand: nil
        )
        record.fileEdits = Dictionary(uniqueKeysWithValues: files.map { ($0, tally) })
        return record
    }

    @Test func checkGitMarksInFlightBeforeToolResolutionAndReadsFreshSessionsInQueue() async throws {
        let (repo1, file1) = try makeRepo("checkgit-repo1", file: "a.swift")
        let (repo2, file2) = try makeRepo("checkgit-repo2", file: "b.swift")

        let model = AppModel(preferences: Preferences(defaults: TestDefaults.make("checkgit-race")))
        let sessionA = makeSession("sA", project: repo1, files: [file1])
        model.sessions.sessions = [sessionA]
        model.rebuildCoverage()

        actor Signal {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                if opened { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func open() {
                opened = true
                let pending = waiters
                waiters.removeAll()
                for waiter in pending { waiter.resume() }
            }
        }
        actor Recorder {
            var resolves = 0
            var folders: [String] = []
            func recordResolve() { resolves += 1 }
            func recordFolder(_ folder: String) { folders.append(folder) }
        }
        let recorder = Recorder()
        let resolveStarted = Signal()
        let resolveRelease = Signal()
        model.gitToolResolver = {
            await recorder.recordResolve()
            await resolveStarted.open()
            await resolveRelease.wait()
            return "/usr/bin/true"
        }
        model.gitRunnerFactory = { _ in
            { _, folder, _ in
                await recorder.recordFolder(folder)
                return ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0)
            }
        }

        // 1. Second concurrent call during resolveGitTool must be deduplicated via gitChecksInFlight.
        let first = Task { await model.checkGit(for: sessionA) }
        await resolveStarted.wait()
        #expect(model.gitChecksInFlight.contains(sessionA.id))

        let duplicate = Task { await model.checkGit(for: sessionA) }
        await duplicate.value
        #expect(await recorder.resolves == 1)

        await resolveRelease.open()
        await first.value
        #expect(!model.gitChecksInFlight.contains(sessionA.id))
        #expect(await recorder.folders.contains(repo1))

        // 2. A queued checkGit reads fresh sessions after waiting behind an earlier git pass.
        let queueStarted = Signal()
        let queueRelease = Signal()
        let sessionB = makeSession("sB", project: repo1, files: [file1])
        model.sessions.sessions = [sessionA, sessionB]
        model.rebuildCoverage()
        model.gitRunnerFactory = { _ in
            { _, folder, _ in
                await recorder.recordFolder(folder)
                return ShellResult(status: 0, stdout: Data(), stderr: Data(), timedOut: false, duration: 0)
            }
        }
        model.gitQueue = Task {
            await queueStarted.open()
            await queueRelease.wait()
        }
        await queueStarted.wait()

        let queuedCheck = Task { await model.checkGit(for: sessionB) }
        while !model.gitChecksInFlight.contains(sessionB.id) { await Task.yield() }

        let updatedB = makeSession("sB", project: repo1, files: [file1, file2])
        model.sessions.sessions = [sessionA, updatedB]
        model.rebuildCoverage()

        await queueRelease.open()
        await queuedCheck.value
        #expect(await recorder.folders.contains(repo2))
    }
}
