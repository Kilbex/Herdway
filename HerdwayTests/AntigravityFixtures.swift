import Foundation
import SQLite3
@testable import Herdway

/// A protocol-buffer message written field by field: the inverse of `ProtoMessage`, for building Antigravity's rows.
struct ProtoWriter {
    private(set) var bytes: [UInt8] = []

    mutating func varint(_ number: Int, _ value: UInt64) { key(number, 0); raw(value) }
    mutating func int(_ number: Int, _ value: Int) { varint(number, UInt64(bitPattern: Int64(value))) }
    mutating func data(_ number: Int, _ payload: [UInt8]) { key(number, 2); raw(UInt64(payload.count)); bytes += payload }
    mutating func string(_ number: Int, _ text: String) { data(number, Array(text.utf8)) }
    mutating func message(_ number: Int, _ build: (inout ProtoWriter) -> Void) {
        var inner = ProtoWriter()
        build(&inner)
        data(number, inner.bytes)
    }
    mutating func timestamp(_ number: Int, _ date: Date) {
        message(number) { t in
            t.int(1, Int(date.timeIntervalSince1970))
            t.int(2, Int((date.timeIntervalSince1970.truncatingRemainder(dividingBy: 1)) * 1e9))
        }
    }

    private mutating func key(_ number: Int, _ wire: Int) { raw(UInt64(number << 3 | wire)) }
    private mutating func raw(_ value: UInt64) {
        var v = value
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { b |= 0x80 }
            bytes.append(b)
        } while v != 0
    }

    var hex: String { bytes.map { String(format: "%02X", $0) }.joined() }
}

/// Antigravity's stores, built the way Antigravity 2.18.1 lays them out (see `AntigravityStore.swift`): one data folder
/// with `conversation_summaries.db`, `conversations/<id>.db` and `brain/<id>/.system_generated/logs/transcript*.jsonl`.
enum AntigravityFixture {
    /// One model request, as a `gen_metadata` row records it.
    struct Request {
        var input = 0, output = 0, cacheRead = 0, thinking = 0, cacheWrite = 0
        var model: String? = "Gemini 3.5 Flash (High)"
        var responseModel: String? = "gemini-3-flash-a"
        var window = 256_000
        /// Usage per attempt when the request was retried; `usage` itself is then their sum, as Antigravity writes it.
        var attempts: [(input: Int, cacheRead: Int, output: Int)] = []
        /// False for a request that never reached a model: no `usage` message at all.
        var recorded = true
    }

    static func usage(_ w: inout ProtoWriter, input: Int, output: Int, cacheRead: Int, thinking: Int, cacheWrite: Int = 0) {
        w.int(1, 1016)
        if input != 0 { w.int(2, input) }
        if output != 0 { w.int(3, output) }
        if cacheWrite != 0 { w.int(4, cacheWrite) }
        if cacheRead != 0 { w.int(5, cacheRead) }
        w.int(6, 24)   // API_PROVIDER_GOOGLE_GEMINI
        if thinking != 0 { w.int(9, thinking) }
        if output - thinking > 0 { w.int(10, output - thinking) }
    }

    /// A `CortexStepGeneratorMetadata` row.
    static func generation(_ r: Request) -> ProtoWriter {
        var w = ProtoWriter()
        w.data(2, [1, 2])
        w.message(1) { chat in
            chat.string(1, "You are Antigravity.")
            chat.int(3, 1016)
            if r.recorded {
                chat.message(4) { usage(&$0, input: r.input, output: r.output, cacheRead: r.cacheRead, thinking: r.thinking, cacheWrite: r.cacheWrite) }
            }
            chat.message(9) { start in
                start.message(10) { cw in cw.int(1, 18_000); cw.int(4, r.window) }
            }
            for a in r.attempts {
                chat.message(17) { retry in retry.message(2) { usage(&$0, input: a.input, output: a.output, cacheRead: a.cacheRead, thinking: 0) } }
            }
            if let m = r.responseModel { chat.string(19, m) }
            if let m = r.model { chat.string(21, m) }
        }
        return w
    }

    /// A `CortexStepMetadata` cell: when the step was made, and the tool it ran.
    static func stepMetadata(created: Date, tool: String?) -> ProtoWriter {
        var w = ProtoWriter()
        w.timestamp(1, created)
        if let tool { w.message(4) { $0.string(1, "call-\(tool)"); $0.string(2, tool) } }
        return w
    }

    /// A `CortexStepMetadata` cell for an edit tool's step, with the members the 77 such cells on one Mac carry: when the
    /// step was made, started and finished, and the `ChatToolCall` — id, name, `arguments_json` (3), `original_name` (9).
    static func stepMetadata(created: Date, completed: Date?, tool: String, arguments: [String: Any]) -> ProtoWriter {
        var w = ProtoWriter()
        w.timestamp(1, created)
        w.int(3, 2)
        w.message(4) { call in
            call.string(1, "call-\(tool)")
            call.string(2, tool)
            let json = (try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
            call.string(3, String(decoding: json, as: UTF8.self))
            call.string(9, tool)
        }
        if let completed { w.timestamp(8, completed) }
        w.timestamp(32, created)
        return w
    }

    /// One line of a `DiffBlock`'s unified diff (`UnifiedDiffLineType`): 1 inserted, 2 deleted, 3 unchanged.
    struct DiffLine {
        var type: Int
        var text: String
    }

    /// A `CortexStep` cell for a code action — type 5, with a `CortexStepCodeAction` (10) — as `write_to_file` and the
    /// replacement tools leave it: `action_result.edit` (`ActionResultEdit`) with the diff (2), the file's URI (8) and
    /// either the file as it was (10) or `create_file` (11). A step that ended in an error carries an empty result and
    /// the error (31) instead. A line with no text is written as its type alone, as Antigravity writes it.
    static func codeAction(status: Int = 3, target: String, created: Bool = false, diff: [DiffLine]?, hasResult: Bool = true,
                           acknowledgement: Int? = nil) -> ProtoWriter {
        var w = ProtoWriter()
        w.int(1, 5)
        w.int(4, status)
        w.message(10) { action in
            action.message(1) { spec in
                if created { spec.message(2) { $0.string(1, "write the file"); $0.int(4, 1) } }
                else { spec.message(1) { $0.string(1, "replace the block"); $0.int(2, 1) } }
            }
            action.message(2) { result in
                guard hasResult else { return }
                result.message(1) { edit in
                    if let diff {
                        edit.message(2) { block in
                            if !created { block.int(2, diff.count) }
                            block.message(3) { unified in
                                for line in diff {
                                    unified.message(3) { l in
                                        if !line.text.isEmpty { l.string(1, line.text) }
                                        l.int(2, line.type)
                                    }
                                }
                            }
                        }
                    }
                    edit.string(8, "file://" + target)
                    if created { edit.int(11, 1) } else { edit.string(10, "the file as it was") }
                }
            }
            if let acknowledgement { action.int(5, acknowledgement) }
            action.string(26, "what the change did")
        }
        if status == 7 { w.message(31) { $0.string(1, "the target content was not found"); $0.string(2, "not found") } }
        return w
    }

    /// One edit tool's step: the call in its metadata, the step's own status and type, and its payload.
    struct EditStep {
        var tool: String
        var arguments: [String: Any]
        /// `CortexStepStatus`: 3 done, 7 error.
        var status = 3
        /// `CortexStepType`: 5 a code action, 132 a generic step.
        var type = 5
        var payload: ProtoWriter?
        /// Seconds from the conversation's start to the step being made, and from there to its finishing; nil for a
        /// step with no `completed_at`.
        var madeAfter: TimeInterval = 100
        var finishedAfter: TimeInterval? = 5
    }

    /// A `CortexStep` cell holding a user input.
    static func userInput(_ text: String) -> ProtoWriter {
        var w = ProtoWriter()
        w.int(1, 14)
        w.int(4, 3)
        w.message(19) { $0.string(2, text) }
        return w
    }

    static func trajectory(workspace: String?, created: Date, parent: String?, project: String?, branch: String?) -> ProtoWriter {
        var w = ProtoWriter()
        if let workspace {
            w.message(1) { ws in
                ws.string(1, "file://" + workspace)
                ws.string(2, "file://" + workspace)
                if let branch { ws.string(4, branch) }
            }
        }
        w.timestamp(2, created)
        if let parent { w.string(5, parent) }
        if let workspace { w.string(7, "file://" + workspace) }
        if let project { w.string(18, project) }
        return w
    }

    static func exec(_ db: URL, _ sql: String) throws {
        try FileManager.default.createDirectory(at: db.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
        defer { sqlite3_close(handle) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: "AntigravityFixture", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(handle))])
        }
    }

    /// `<root>/conversations/<id>.db`: a user input, then for each request a planner response and, where `tools` names
    /// one, a tool step.
    @discardableResult
    static func conversation(_ id: String, in root: URL, requests: [Request], prompt: String = "Hello there", tools: [String?] = [],
                             workspace: String? = "/work/ag", created: Date = Date().addingTimeInterval(-3_600), parent: String? = nil,
                             project: String? = nil, branch: String? = "main", edits: [EditStep] = []) throws -> URL {
        let db = root.appending(path: "conversations/\(id).db")
        var sql = """
        CREATE TABLE trajectory_meta (trajectory_id text, cascade_id text, trajectory_type integer, source integer, PRIMARY KEY (trajectory_id));
        CREATE TABLE steps (idx integer, step_type integer NOT NULL DEFAULT 0, status integer NOT NULL DEFAULT 0, has_subtrajectory numeric NOT NULL DEFAULT false,
          metadata blob, error_details blob, permissions blob, task_details blob, render_info blob, step_payload blob, step_format integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
        CREATE TABLE gen_metadata (idx integer, data blob, size integer NOT NULL DEFAULT 0, PRIMARY KEY (idx));
        CREATE TABLE trajectory_metadata_blob (id text DEFAULT "main", data blob, PRIMARY KEY (id));
        INSERT INTO trajectory_meta VALUES ('t-\(id)', '\(id)', 4, 17);
        INSERT INTO trajectory_metadata_blob VALUES ('main', X'\(trajectory(workspace: workspace, created: created, parent: parent, project: project, branch: branch).hex)');
        INSERT INTO steps (idx, step_type, status, metadata, step_payload) VALUES (0, 14, 3, X'\(stepMetadata(created: created, tool: nil).hex)', X'\(userInput(prompt).hex)');

        """
        var step = 1
        for (i, r) in requests.enumerated() {
            let at = created.addingTimeInterval(Double(i + 1) * 10)
            sql += "INSERT INTO steps (idx, step_type, status, metadata) VALUES (\(step), 15, 3, X'\(stepMetadata(created: at, tool: nil).hex)');\n"
            step += 1
            if i < tools.count, let tool = tools[i] {
                sql += "INSERT INTO steps (idx, step_type, status, metadata) VALUES (\(step), 132, 3, X'\(stepMetadata(created: at.addingTimeInterval(2), tool: tool).hex)');\n"
                step += 1
            }
            let g = generation(r)
            sql += "INSERT INTO gen_metadata VALUES (\(i), X'\(g.hex)', \(g.bytes.count));\n"
        }
        for edit in edits {
            let made = created.addingTimeInterval(edit.madeAfter)
            let metadata = stepMetadata(created: made, completed: edit.finishedAfter.map { made.addingTimeInterval($0) }, tool: edit.tool, arguments: edit.arguments)
            let payload = edit.payload.map { "X'\($0.hex)'" } ?? "NULL"
            let error = edit.status == 7 ? "X'0A03626164'" : "NULL"
            sql += "INSERT INTO steps (idx, step_type, status, metadata, error_details, step_payload) VALUES (\(step), \(edit.type), \(edit.status), X'\(metadata.hex)', \(error), \(payload));\n"
            step += 1
        }
        try exec(db, sql)
        return db
    }

    struct Summary {
        var id: String
        var title = ""
        var preview = ""
        var steps = 3
        var modified = Date().addingTimeInterval(-1_800)
        var workspace: String?
        var parent = ""
        var project = ""
    }

    /// `<root>/conversation_summaries.db`, in Antigravity's own schema and datetime format.
    static func summaries(in root: URL, _ rows: [Summary]) throws {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSSSSS'+00:00'"
        var sql = """
        CREATE TABLE IF NOT EXISTS `conversation_summaries` (`conversation_id` text,`title` text NOT NULL DEFAULT "",`preview` text NOT NULL DEFAULT "",`step_count` integer NOT NULL DEFAULT 0,`last_modified_time` datetime NOT NULL,`workspace_uris` text NOT NULL,`status` text NOT NULL DEFAULT "",`source` text NOT NULL DEFAULT "",`project_id` text NOT NULL DEFAULT "",`agent_name` text NOT NULL DEFAULT "",`parent_conversation_id` text NOT NULL DEFAULT "",`nesting_depth` integer NOT NULL DEFAULT 0,`battle_id` text NOT NULL DEFAULT "",`winning_conversation_id` text NOT NULL DEFAULT "",`not_fully_idle` numeric NOT NULL DEFAULT false,`killed` numeric NOT NULL DEFAULT false,`last_user_input_time` datetime NOT NULL,`last_user_input_step_index` integer NOT NULL DEFAULT -1,`app_data_dir` text NOT NULL DEFAULT "",`raw_summary` blob, group_id TEXT NOT NULL DEFAULT '',PRIMARY KEY (`conversation_id`));

        """
        for r in rows {
            let uris = r.workspace.map { "[\"file://\($0)\"]" } ?? ""
            sql += "INSERT OR REPLACE INTO conversation_summaries (conversation_id, title, preview, step_count, last_modified_time, workspace_uris, status, project_id, parent_conversation_id, last_user_input_time) VALUES ('\(r.id)', '\(r.title)', '\(r.preview)', \(r.steps), '\(f.string(from: r.modified))', '\(uris)', 'CASCADE_RUN_STATUS_IDLE', '\(r.project)', '\(r.parent)', '\(f.string(from: r.modified))');\n"
        }
        try exec(root.appending(path: "conversation_summaries.db"), sql)
    }

    /// `<root>/conversations/<id>.pb`: what an older conversation leaves, bytes Herdway cannot read.
    @discardableResult
    static func encrypted(_ id: String, in root: URL) throws -> URL {
        let f = root.appending(path: "conversations/\(id).pb")
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<512).map { UInt8(truncatingIfNeeded: $0 &* 197 &+ 31) }).write(to: f)
        return f
    }

    /// `<root>/brain/<id>/.system_generated/logs/<name>`, one JSON object per line.
    @discardableResult
    static func transcript(_ id: String, in root: URL, name: String = "transcript_full.jsonl", lines: [[String: Any]]) throws -> URL {
        let f = root.appending(path: "brain/\(id)/.system_generated/logs/\(name)")
        try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = try lines.map { line -> String in
            // Keys in the order Antigravity writes them, which the line filter reads off the first bytes.
            let order = ["step_index", "source", "type", "status", "created_at", "content", "thinking", "tool_calls"]
            var parts: [String] = []
            for key in order + line.keys.filter({ !order.contains($0) }).sorted() {
                guard let value = line[key] else { continue }
                let encoded = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
                parts.append("\"\(key)\":" + String(decoding: encoded, as: UTF8.self))
            }
            return "{" + parts.joined(separator: ",") + "}"
        }.joined(separator: "\n") + "\n"
        try text.write(to: f, atomically: true, encoding: .utf8)
        return f
    }
}
