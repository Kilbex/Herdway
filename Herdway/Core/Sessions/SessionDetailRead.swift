import Foundation

/// Progress delivery is bounded to 20 updates a second, including when a fixture uses tiny chunks.
final class DetailReadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private let body: @Sendable (SessionDetailRead.Progress) -> Void
    private let total: UInt64
    init(_ body: @escaping @Sendable (SessionDetailRead.Progress) -> Void, total: UInt64) {
        self.body = body; self.total = total
    }
    func update(_ bytes: UInt64) {
        lock.lock()
        let now = Date()
        let deliver = bytes == 0 || bytes == total || now.timeIntervalSince(last) >= 0.05
        if deliver { last = now }
        lock.unlock()
        if deliver { body(.init(bytesRead: bytes, totalBytes: total)) }
    }
}

/// UI-independent outcomes for reading one selected Codex rollout. Failure leaves the accepted index intact.
enum SessionDetailRead {
    struct Progress: Sendable, Equatable {
        var bytesRead: UInt64
        var totalBytes: UInt64
        var fraction: Double { totalBytes == 0 ? 1 : min(1, Double(bytesRead) / Double(totalBytes)) }
    }

    enum Failure: Sendable, Equatable {
        case notAvailable, sourceChanged, unreadable, cacheWrite, recordLimit, complexRecord
        case malformedRecord(Int), unsupportedRecord(Int), oversizedRecord

        var message: String {
            switch self {
            case .notAvailable: "This saved Codex session is no longer available. Rescan and try again."
            case .sourceChanged: "The saved session changed while its details were being read. Try again when Codex has finished writing."
            case .unreadable: "The saved session could not be fully read. Check access to its file and try again."
            case .cacheWrite: "The details were read, but Herdway could not save its session cache. Check available disk space and try again."
            case .malformedRecord(let line): "Record \(line.formatted()) could not be decoded. Previous details were kept; this session's history is still incomplete."
            case .unsupportedRecord(let line): "Record \(line.formatted()) uses a format Herdway cannot fully read. Previous details were kept; this session's history is still incomplete."
            case .oversizedRecord: "A saved record exceeds the 32 MiB read limit. Previous details were kept; this session's history is still incomplete."
            case .recordLimit: "This session exceeds the detail reader's record or identifier limits. Previous details were kept; its history is still incomplete."
            case .complexRecord: "A saved record exceeds the detail reader's structure limit (100,000 JSON elements). Previous details were kept; this session's history is still incomplete."
            }
        }
    }

    enum Result: Sendable {
        case loaded(index: SessionIndex, revision: UInt64, readAt: Date)
        case cancelled
        case failed(Failure)
    }

    /// A best-effort source generation includes inode/device and creation time, so replacing a path with
    /// equal-sized bytes and a restored mtime is still refused. The rotating cache audit remains necessary
    /// for in-place edits that preserve all metadata.
    struct Source: Equatable, Sendable {
        var path: String
        var length: UInt64
        var modified: Date
        var created: Date?
        var inode: UInt64
        var device: UInt64
        var row: String
        var build: String

        init?(thread: CodexSessions.Thread) {
            let url = URL(fileURLWithPath: thread.rolloutPath).resolvingSymlinksInPath().standardizedFileURL
            guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
                  a[.type] as? FileAttributeType == .typeRegular,
                  let length = a[.size] as? NSNumber, let modified = a[.modificationDate] as? Date else { return nil }
            path = url.path; self.length = length.uint64Value; self.modified = modified
            created = a[.creationDate] as? Date
            inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            device = (a[.systemNumber] as? NSNumber)?.uint64Value ?? 0
            row = thread.stateFingerprint; build = CodeIdentity.buildFingerprint
        }
    }

    /// Conservative semantic guard for the selected-session operation. Unknown records cannot establish
    /// “no recorded edits”. Known non-outcome events are explicitly ignored; new shapes require a receipt.
    static func validate(_ object: [String: Any], line: Int) -> Failure? {
        guard let type = object.string("type") else { return .malformedRecord(line) }
        if type == "inter_agent_communication_metadata" { return nil }
        guard let p = object["payload"] as? [String: Any] else { return .malformedRecord(line) }
        let limits = ["name": 4096, "namespace": 4096, "call_id": 4096, "effort": 128, "reason": 256,
                      "thread_source": 256, "parent_thread_id": 4096, "forked_from_id": 4096, "model": 256]
        for (key, maximum) in limits {
            if let text = p.string(key), text.utf8.count > maximum { return .recordLimit }
        }
        if let effort = p.dict("thread_settings")?.string("reasoning_effort"), effort.utf8.count > 128 { return .recordLimit }
        if let error = p.dict("error")?["codex_error_info"] {
            let keys = (error as? String).map { [$0] } ?? Array((error as? [String: Any] ?? [:]).keys)
            if keys.contains(where: { $0.utf8.count > 256 }) { return .recordLimit }
        }
        if let arguments = p.string("arguments"), !JSONL.hasBoundedStructure(Data(arguments.utf8)) { return .complexRecord }
        switch type {
        case "session_meta":
            return p.string("id") == nil ? .malformedRecord(line) : nil
        case "turn_context", "compacted": return nil
        // Durable context/telemetry records in codex-rs rust-v0.163.0 (protocol/src/protocol.rs,
        // rollout/src/policy.rs). World state is a resume baseline, not a file-change ledger.
        // Per-response usage is already accounted for by token_count and compacted; counting it
        // again would double usage. Neither record changes the selected session's outcomes.
        case "world_state", "token_usage_record": return nil
        case "response_item":
            guard let kind = p.string("type") else { return .malformedRecord(line) }
            // Recognizing an old spelling is not the same as consuming its command/outcome semantics.
            if kind == "local_shell_call" { return .unsupportedRecord(line) }
            if kind == "function_call" || kind == "custom_tool_call" {
                guard let name = p.string("name"), !name.isEmpty else { return .malformedRecord(line) }
                if ["exec_command", "shell", "shell_command", "local_shell"].contains(name), CodexCommands.command(p) == nil {
                    return .unsupportedRecord(line)
                }
            }
            // Tool declarations and inter-agent messages are context, not tool invocations or replies
            // to the user (protocol/src/models.rs). Their presence must not abort a full detail read.
            // `configuration_update` (Codex 0.171 and later, often a thread's 15th record) carries the reasoning effort
            // the history ran at; the turn's own level is its `turn_context`. Refused, it stopped "Read details" on 116
            // of this Mac's eligible threads (2026-12-13).
            return ["message", "additional_tools", "agent_message", "function_call", "custom_tool_call", "function_call_output", "custom_tool_call_output",
                    "reasoning", "web_search_call", "local_shell_call", "image_generation_call", "compaction",
                    "configuration_update"].contains(kind) ? nil : .unsupportedRecord(line)
        case "event_msg":
            guard let kind = p.string("type") else { return .malformedRecord(line) }
            if kind == "error" || kind == "context_compacted" { return .unsupportedRecord(line) }
            if kind == "task_complete", let error = p["error"], !(error is NSNull), TurnEnding.codexError(error) == nil { return .unsupportedRecord(line) }
            if kind == "token_count", let info = p["info"], !(info is NSNull) {
                guard let info = info as? [String: Any], let total = info["total_token_usage"] as? [String: Any],
                      total.int("input_tokens") != nil, total.int("output_tokens") != nil else { return .malformedRecord(line) }
            }
            if kind == "item_completed" {
                guard let item = p["item"] as? [String: Any], let itemType = item.string("type") else { return .malformedRecord(line) }
                if let id = item.string("id"), id.utf8.count > 4096 { return .recordLimit }
                if itemType == "FileChange" {
                    guard let status = item.string("status"), ["completed", "failed", "declined"].contains(status),
                          let changes = item["changes"] as? [String: Any] else { return .unsupportedRecord(line) }
                    for (path, value) in changes {
                        guard !path.isEmpty, path.utf8.count <= FileEditLog.longestPath, !path.utf8.contains(0), let change = value as? [String: Any],
                              let changeType = change.string("type"), ["add", "delete", "update"].contains(changeType) else { return .unsupportedRecord(line) }
                        if let moved = change.string("move_path"), moved.utf8.count > FileEditLog.longestPath || moved.utf8.contains(0) { return .unsupportedRecord(line) }
                    }
                } else if itemType == "CommandExecution" {
                    guard let status = item.string("status"), ["completed", "failed", "declined"].contains(status) else { return .unsupportedRecord(line) }
                    guard CodexCommands.executed(item) != nil else { return .malformedRecord(line) }
                } else if itemType == "Extension" {
                    // These display items moved under Extension (ext/items/src/lib.rs). Do not
                    // accept arbitrary future extensions: one could introduce new outcome semantics.
                    guard let kind = item.string("kind") else { return .malformedRecord(line) }
                    guard ["web.search", "clock.sleep", "image_gen.generation"].contains(kind) else { return .unsupportedRecord(line) }
                } else if !["UserMessage", "AgentMessage", "Reasoning", "Plan", "McpToolCall", "DynamicToolCall", "WebSearch", "ImageView", "ImageGeneration", "CollabAgentToolCall", "SubAgentActivity", "ContextCompaction", "EnteredReviewMode", "ExitedReviewMode"].contains(itemType) {
                    return .unsupportedRecord(line)
                }
                return nil
            }
            return ["token_count", "task_complete", "turn_aborted", "task_started", "user_message", "agent_message",
                    "agent_reasoning", "agent_reasoning_raw_content", "thread_settings_applied", "thread_goal_updated", "item_started",
                    "context_compacted", "warning", "error", "shutdown_complete", "session_configured",
                    "turn_diff", "plan_update", "exec_command_begin", "exec_command_end", "exec_command_output_delta",
                    "mcp_tool_call_begin", "mcp_tool_call_end", "collab_agent_spawn_begin", "collab_agent_spawn_end",
                    "collab_agent_interaction_begin", "collab_agent_interaction_end", "collab_waiting_begin", "collab_waiting_end",
                    "collab_close_begin", "collab_close_end", "collab_resume_begin", "collab_resume_end"].contains(kind) ? nil : .unsupportedRecord(line)
        default: return .unsupportedRecord(line)
        }
    }
}
