import Foundation
import MemoPierKit

/// Values come from vendor records, never from the configured agent or the `source` column.
enum MemoryHostSurface: String, Codable, CaseIterable, Sendable {
    case claudeTerminal, claudeDesktop, claudeNonInteractive, codexTerminal, codexDesktop, codexExec, antigravityCLI, antigravityApp, antigravityIDE, unknown
    var ordinary: Bool { [.claudeTerminal, .claudeDesktop, .codexTerminal, .codexDesktop, .antigravityCLI, .antigravityApp, .antigravityIDE].contains(self) }
    var title: String {
        switch self {
        case .claudeTerminal: "Claude Code terminal"
        case .claudeDesktop: "Claude Code desktop"
        case .claudeNonInteractive: "Claude Code non-interactive"
        case .codexTerminal: "Codex terminal"
        case .codexDesktop: "Codex Desktop"
        case .codexExec: "Codex exec"
        case .antigravityCLI: "Antigravity CLI"
        case .antigravityApp: "Antigravity App"
        case .antigravityIDE: "Antigravity IDE"
        case .unknown: "Unknown host"
        }
    }
    static func parse(_ raw: String?, agent: AgentKind) -> Self {
        if agent == .codex {
            switch raw { case "codex-tui": .codexTerminal; case "Codex Desktop", "codex_work_desktop": .codexDesktop; case "codex_exec": .codexExec; default: .unknown }
        } else if agent == .claude {
            switch raw { case "cli": .claudeTerminal; case "claude-desktop": .claudeDesktop; case "sdk-cli": .claudeNonInteractive; default: .unknown }
        } else if agent == .antigravity {
            switch raw { case "agy": .antigravityCLI; case "app": .antigravityApp; case "IDE": .antigravityIDE; default: .unknown }
        } else { .unknown }
    }
}
struct MemoryDelivery: Codable, Hashable, Sendable {
    var toolsListed: Bool?
    var startupText: Bool?
    var pickupLine: Bool? = nil
    var label: String {
        if toolsListed == nil { return "Start of session not read" }
        if toolsListed == false { return "No memory tools in this session" }
        if startupText == nil { return "Memory tools delivered; start-up text not read" }
        return startupText == true ? "Memory tools and start-up text delivered" : "Memory tools delivered; no start-up text"
    }
}
struct MemoryCall: Identifiable, Codable, Hashable, Sendable {
    var id: String
    var tool: String
    var at: Date?
    var durationMs: Double?
    var outcome: String = "unknown"
    var returned: [String] = []
    var expandedLater = false
    var strongCount: Int?
    var weakCount: Int?
    var ranker: String? = nil
    var pickupAgent: String? = nil
    var pickupAgeSeconds: Double? = nil
    var queryScript: String? = nil
    var outcomeLabel: String {
        if outcome == "strong" { return "\(strongCount ?? 0) clear matches, \(weakCount ?? 0) weak" }
        if outcome == "weakOnly" { return "No clear match · \(weakCount ?? 0) weak" }
        if outcome == "none" { return "No memory matches" }
        return outcome == "unknown" ? "Outcome not measured" : outcome.capitalized
    }
}

/// Streaming accumulator. Only counts, references and host identifiers escape into SessionRecord.
/// Query strings are transient, used only by the inspector's explicit on-demand read.
struct MemoryActivityReader {
    var hostRaw: String?
    var delivery = MemoryDelivery(toolsListed: nil, startupText: nil)
    var calls: [MemoryCall] = []
    var beyondCap = 0
    var queries: [String: String] = [:]
    var keepQueries = false
    private var recognisedTranscript = false
    private var malformedDelivery = false
    private var malformedStartup = false
    private var seen = Set<String>()
    private var expanded: [String: [String]] = [:]

    mutating func antigravityCall(tool: String, id: String, at: Date?, result: String, failed: Bool, refs: [String] = []) {
        let name = tool.replacingOccurrences(of: "mcp__memopier__", with: "").replacingOccurrences(of: "mcp_memopier_", with: "")
        guard ["recall", "remember", "expand", "pickup"].contains(name) else { return }
        var call = MemoryCall(id: id, tool: name, at: at, returned: name == "expand" ? Self.refs(refs) : [])
        classify(&call, text: result, failed: failed)
        delivery.toolsListed = true
        add(call, query: nil)
    }
    mutating func antigravityStartup(_ text: String) {
        if text.contains(AgentSurface.pickupMarker) || text.contains("Project Memory is shared by the user") {
            delivery.startupText = true
            observePickupLine(text)
        }
    }

    mutating func consume(_ data: Data, agent: AgentKind) {
        // Avoid decoding ordinary records, especially large non-memory tool results.
        if agent == .claude, hostRaw == nil {
            hostRaw = JSONL.string(data, topLevelKey: "entrypoint")
            if hostRaw != nil { recognisedTranscript = true }
        }
        guard JSONL.contains(data, "memopier") || JSONL.contains(data, "session_meta")
                || JSONL.contains(data, "additional_tools") || JSONL.contains(data, "world_state")
                || JSONL.contains(data, "mcp_instructions_delta")
                || (JSONL.contains(data, "tool_use_id") && calls.contains(where: { JSONL.contains(data, $0.id) }))
                || JSONL.contains(data, "Project Memory")
                || JSONL.contains(data, AgentSurface.pickupMarker) else { return }
        guard let object = JSONL.object(data) else { return }
        consume(object, agent: agent)
    }
    mutating func consume(_ object: [String: Any], agent: AgentKind) {
        let type = object["type"] as? String
        let payload = object["payload"] as? [String: Any] ?? [:]
        let at = timestamp(object["timestamp"])
        if agent == .codex {
            if type == "session_meta" {
                if hostRaw == nil { hostRaw = payload["originator"] as? String }
                if payload["id"] is String || payload["originator"] is String { recognisedTranscript = true }
            }
            if type == "response_item", payload["type"] as? String == "additional_tools", !(payload["tools"] is [[String: Any]]) { malformedDelivery = true }
            if type == "world_state", !(payload["state"] is [String: Any]) { malformedDelivery = true }
            if type == "response_item", payload["type"] as? String == "message", payload["role"] as? String == "developer", !(payload["content"] is String) && !(payload["content"] is [[String: Any]]) { malformedStartup = true }
            if type == "world_state", let state = payload["state"] as? [String: Any], state["additional_tools"] != nil, !(state["additional_tools"] is [[String: Any]]) { malformedDelivery = true }
            if type == "world_state", let state = payload["state"] as? [String: Any], state["tools"] != nil, !(state["tools"] is [String: Any]) { malformedDelivery = true }
            if type == "response_item", payload["type"] as? String == "additional_tools",
               let tools = payload["tools"] as? [[String: Any]] {
                observeNamespaces(tools)
            }
            if type == "world_state", let state = payload["state"] as? [String: Any],
               let tools = state["additional_tools"] as? [[String: Any]] {
                observeNamespaces(tools)
            }
            if type == "world_state", let state = payload["state"] as? [String: Any], let tools = state["tools"] as? [String: Any] {
                if let raw = tools["mcp__memopier"] {
                    if let text = raw as? String { delivery.toolsListed = true; observePickupLine(text) }
                    else { malformedDelivery = true }
                } else if delivery.toolsListed != true { delivery.toolsListed = false }
            }
            if type == "response_item", payload["type"] as? String == "message", payload["role"] as? String == "developer" {
                let text = Self.text(payload["content"])
                if text.contains(AgentSurface.guidanceMarker) { delivery.startupText = true; observePickupLine(text) }
                else if text.contains(AgentSurface.pickupMarker) { observePickupLine(text) }
                for line in text.components(separatedBy: .newlines) {
                    if line.hasPrefix("- mcp__memopier: ") {
                        delivery.toolsListed = true; observePickupLine(String(line.dropFirst("- mcp__memopier: ".count)))
                    }
                }
            }
            guard type == "event_msg", let item = payload["item"] as? [String: Any],
                  item["type"] as? String == "McpToolCall", item["server"] as? String == "memopier",
                  let tool = item["tool"] as? String, ["recall", "expand", "remember", "pickup"].contains(tool),
                  let id = item["id"] as? String, !id.isEmpty else { return }
            let start = Self.milliseconds(item["started_at_ms"] ?? payload["started_at_ms"])
            let end = Self.milliseconds(item["completed_at_ms"] ?? payload["completed_at_ms"])
            let result = item["result"] as? [String: Any]
            let args = Self.arguments(item["arguments"])
            var call = MemoryCall(id: id, tool: tool, at: start.map { Date(timeIntervalSince1970: $0 / 1000) } ?? at,
                                  durationMs: start.flatMap { s in end.flatMap { $0 >= s ? $0 - s : nil } })
            classify(&call, text: Self.text(result?["content"]), failed: result?["isError"] as? Bool == true || item["status"] as? String == "failed")
            if tool == "expand" { call.returned = Self.refs(args["refs"]) }
            add(call, query: args["query"] as? String)
        } else if agent == .claude {
            if hostRaw == nil { hostRaw = object["entrypoint"] as? String }
            if object["entrypoint"] is String { recognisedTranscript = true }
            if type == "attachment", let attachment = object["attachment"] as? [String: Any],
               attachment["type"] as? String == "mcp_instructions_delta", !(attachment["addedNames"] is [String]) { malformedDelivery = true }
            if type == "attachment", let attachment = object["attachment"] as? [String: Any],
               attachment["type"] as? String == "mcp_instructions_delta", let names = attachment["addedNames"] as? [String] {
                if delivery.toolsListed != true {
                    let listed = names.contains("memopier")
                    delivery.toolsListed = listed; delivery.startupText = listed
                }
                if names.contains("memopier"), let blocks = attachment["addedBlocks"] as? [String] {
                    for block in blocks where block.hasPrefix("## memopier\n") { observePickupLine(block) }
                }
            }
            guard let message = object["message"] as? [String: Any], let blocks = message["content"] as? [[String: Any]] else { return }
            for block in blocks {
                if type == "assistant", block["type"] as? String == "tool_use",
                   let name = block["name"] as? String, name.hasPrefix("mcp__memopier__"),
                   let id = block["id"] as? String, !id.isEmpty {
                    let tool = String(name.dropFirst("mcp__memopier__".count))
                    guard ["recall", "expand", "remember", "pickup"].contains(tool) else { continue }
                    let args = block["input"] as? [String: Any] ?? [:]
                    let call = MemoryCall(id: id, tool: tool, at: at, returned: tool == "expand" ? Self.refs(args["refs"]) : [])
                    add(call, query: args["query"] as? String)
                } else if type == "user", block["type"] as? String == "tool_result",
                          let id = block["tool_use_id"] as? String, let index = calls.firstIndex(where: { $0.id == id }) {
                    classify(&calls[index], text: Self.text(block["content"]), failed: block["is_error"] as? Bool == true)
                }
            }
        }
    }
    private mutating func observePickupLine(_ text: String) {
        if delivery.pickupLine != true { delivery.pickupLine = text.contains(AgentSurface.pickupMarker) }
    }
    private mutating func observeNamespaces(_ tools: [[String: Any]]) {
        if delivery.toolsListed != true { delivery.toolsListed = tools.contains(where: Self.isMemoryNamespace) }
        for tool in tools where Self.isMemoryNamespace(tool) {
            if let text = tool["description"] as? String { observePickupLine(text) }
        }
    }
    private static func milliseconds(_ value: Any?) -> Double? {
        guard let n = value as? Double, n.isFinite, n >= 0, n < 253_402_300_800_000 else { return nil }
        return n
    }
    private static func isMemoryNamespace(_ tool: [String: Any]) -> Bool {
        [tool["name"] as? String, tool["namespace"] as? String].compactMap { $0 }.contains {
            $0 == "mcp__memopier" || $0.hasPrefix("mcp__memopier__")
        }
    }
    private static func arguments(_ value: Any?) -> [String: Any] {
        if let value = value as? [String: Any] { return value }
        if let string = value as? String, let data = string.data(using: .utf8) { return JSONL.object(data) ?? [:] }
        return [:]
    }
    private static func refs(_ value: Any?) -> [String] {
        (value as? [String] ?? []).filter { AgentSurface.references(in: $0) == [$0] }.prefix(16).map { $0 }
    }
    static func text(_ value: Any?) -> String {
        if let string = value as? String { return string }
        return (value as? [[String: Any]] ?? []).filter { ["text", "input_text", "output_text"].contains($0["type"] as? String ?? "") }
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
    private func timestamp(_ value: Any?) -> Date? {
        if let n = value as? Double, n.isFinite, n >= 0, n < 253_402_300_800 { return Date(timeIntervalSince1970: n) }
        return (value as? String).flatMap { ClaudeTranscripts.date($0) }
    }
    private mutating func add(_ call: MemoryCall, query: String?) {
        if let index = calls.firstIndex(where: { $0.id == call.id }) {
            // Claude's repeated streaming blocks must not erase a completed result.
            if call.outcome != "unknown" { calls[index] = call }
            return
        }
        guard seen.insert(call.id).inserted else { return }
        guard calls.count < 50 else { beyondCap += 1; return }
        calls.append(call)
        if keepQueries, let query { queries[call.id] = String(query.prefix(4096)) }
    }
    private func classify(_ call: inout MemoryCall, text: String, failed: Bool) {
        if failed { call.outcome = call.tool == "pickup" ? "unknown" : "error"; return }
        guard !text.isEmpty else { return }
        switch call.tool {
        case "recall":
            let parsed = AgentSurface.parseRecallText(text)
            call.returned = parsed.refs
            if parsed.strong >= 0 {
                call.strongCount = parsed.strong; call.weakCount = parsed.weak
                call.outcome = parsed.strong > 0 ? "strong" : parsed.weak > 0 ? "weakOnly" : "none"
            }
        case "pickup":
            let parsed = AgentSurface.parsePickupText(text)
            if let note = parsed.note {
                call.returned = [note]; call.outcome = parsed.stale ? "stale" : "found"
                let lines = text.components(separatedBy: "\n").drop(while: { !$0.hasPrefix("Work note " + note + " · ") })
                let first = lines.first ?? ""
                if first.contains(" · Codex") { call.pickupAgent = "Codex" }
                else if first.contains(" · Antigravity") { call.pickupAgent = "Antigravity" }
                else if first.contains(" · Claude Code") { call.pickupAgent = "Claude Code" }
                if let started = lines.dropFirst().first, let range = started.range(of: #"\([0-9]+ (?:min|h) ago\)"#, options: .regularExpression) {
                    let value = String(started[range]).dropFirst().dropLast().split(separator: " ")
                    if let first = value.first, let n = Double(first) {
                        let seconds = n * (value.dropFirst().first == "h" ? 3600 : 60)
                        // Vendor text can contain an oversized number. Infinity would make encoding the
                        // entire session index fail, so retain the note while leaving its age unknown.
                        if seconds.isFinite { call.pickupAgeSeconds = seconds }
                    }
                }
            } else if text == "Work notes are off for this project." { call.outcome = "off" }
            else if parsed.empty { call.outcome = "none" }
        case "remember":
            if text.hasPrefix("Already remembered as ") { call.outcome = "duplicate" }
            else if text.hasPrefix("Saved mem_") || text.hasPrefix("Revised as mem_") { call.outcome = "saved" }
        case "expand":
            if !AgentSurface.references(in: text).isEmpty { call.outcome = "found" }
        default: break
        }
    }
    func apply(to record: inout SessionRecord, full: Bool, fallbackHost: String? = nil) {
        record.hostSurfaceRaw = hostRaw ?? fallbackHost
        record.hostSurface = MemoryHostSurface.parse(record.hostSurfaceRaw, agent: record.agent)
        var observed = delivery
        if full, recognisedTranscript, !malformedDelivery, observed.toolsListed == nil {
            observed = MemoryDelivery(toolsListed: false, startupText: false)
        }
        if full, !malformedStartup, observed.toolsListed != nil, observed.startupText == nil { observed.startupText = false }
        record.memoryDelivery = full ? observed : MemoryDelivery(toolsListed: nil, startupText: nil)
        var complete = calls
        for i in complete.indices where complete[i].tool == "recall" {
            complete[i].expandedLater = complete.dropFirst(i + 1).contains { $0.tool == "expand" && $0.outcome == "found" && !Set($0.returned).isDisjoint(with: complete[i].returned) }
        }
        record.memoryCalls = complete
        record.memoryCallsBeyondCap = beyondCap
    }
    static func queries(for session: SessionRecord) -> [String: String] {
        if session.agent == .antigravity { return AntigravityDiagnostics.recallQueries(for: session) }
        var reader = MemoryActivityReader(); reader.keepQueries = true
        let path = HandoffGatherer.transcript(session.transcriptPath) ?? session.transcriptPath
        _ = JSONL.forEachLine(at: URL(fileURLWithPath: path)) { line in
            guard !Task.isCancelled else { return false }
            reader.consume(line, agent: session.agent); return true
        }
        return reader.queries
    }
}

struct MemoryHostActivity: Identifiable, Sendable {
    var surface: MemoryHostSurface
    var name: String? = nil
    var id: String { name ?? surface.rawValue }
    var sessions = 0, tools = 0, usedRecall = 0, recalls = 0, strong = 0, weak = 0, none = 0, unknown = 0, saves = 0
    var pickups = 0, pickupLines = 0, pickupCalls = 0, stalePickups = 0
    var recallsByScript: [String: [String: Int]] = [:]
    static let scriptKeys = MemoryQueryScript.measured + ["unmeasured"]
    var scriptCounts: MemoryJSON {
        .object(Dictionary(uniqueKeysWithValues: Self.scriptKeys.map { script in
            (script, .object(Dictionary(uniqueKeysWithValues: ["total", "strong", "weak_only", "none", "unknown"].map { ($0, .number(Double(recallsByScript[script]?[$0] ?? 0))) })))
        }))
    }
    var scriptSummary: String {
        let names = ["han": "Han", "latin": "Latin", "mixed": "Mixed", "other": "Other", "unmeasured": "Query not read"]
        return Self.scriptKeys.compactMap { key in
            guard let counts = recallsByScript[key], (counts["total"] ?? 0) > 0 else { return nil }
            return "\(names[key]!) \(counts["total"] ?? 0) (\(counts["strong"] ?? 0) clear, \(counts["weak_only"] ?? 0) weak, \(counts["none"] ?? 0) none, \(counts["unknown"] ?? 0) unmeasured)"
        }.joined(separator: "; ")
    }
    static func total(_ values: [Self]) -> Self {
        var total = Self(surface: .unknown, name: "Total")
        for row in values {
            total.sessions += row.sessions; total.tools += row.tools; total.usedRecall += row.usedRecall
            total.recalls += row.recalls; total.strong += row.strong; total.weak += row.weak
            total.none += row.none; total.unknown += row.unknown; total.saves += row.saves
            total.pickups += row.pickups; total.pickupLines += row.pickupLines; total.pickupCalls += row.pickupCalls; total.stalePickups += row.stalePickups
            for (script, counts) in row.recallsByScript { for (key, count) in counts { total.recallsByScript[script, default: [:]][key, default: 0] += count } }
        }
        return total
    }
    static func build(_ records: [SessionRecord], labels: MemoryLabels = MemoryLabels(), since: Date, pickupSources: [String: SessionRecord]? = nil) -> [Self] {
        let pickupIDs = Set((pickupSources ?? MemoryPickups.sources(records, labels: labels)).keys)
        var groups: [MemoryHostSurface: Self] = [:]
        for session in records where !session.isSubagent && (session.startedAt ?? .distantPast) >= since && !labels.excluded.contains(session.id) {
            let surface = session.hostSurface ?? .unknown
            var row = groups[surface] ?? Self(surface: surface)
            row.sessions += 1; if session.memoryDelivery?.toolsListed == true { row.tools += 1 }
            let calls = session.memoryCalls ?? []
            if pickupIDs.contains(session.id) {
                row.pickups += 1
                if session.memoryDelivery?.pickupLine == true { row.pickupLines += 1 }
                if calls.contains(where: { $0.tool == "pickup" }) { row.pickupCalls += 1 }
                if calls.contains(where: { $0.tool == "pickup" && $0.outcome == "stale" }) { row.stalePickups += 1 }
            }
            if calls.contains(where: { $0.tool == "recall" }) { row.usedRecall += 1 }
            for call in calls {
                if call.tool == "recall" {
                    row.recalls += 1
                    let script = call.queryScript.flatMap { MemoryQueryScript.measured.contains($0) ? $0 : nil } ?? "unmeasured"
                    row.recallsByScript[script, default: [:]]["total", default: 0] += 1
                    let outcome = call.outcome == "weakOnly" ? "weak_only" : ["strong", "none"].contains(call.outcome) ? call.outcome : "unknown"
                    row.recallsByScript[script, default: [:]][outcome, default: 0] += 1
                    switch call.outcome { case "strong": row.strong += 1; case "weakOnly": row.weak += 1; case "none": row.none += 1; default: row.unknown += 1 }
                } else if call.tool == "remember", call.outcome == "saved" { row.saves += 1 }
            }
            groups[surface] = row
        }
        return groups.values.sorted { $0.id < $1.id }
    }
}

struct MemoryDeliveryStatus: Identifiable, Sendable {
    enum State: String, Sendable { case verified = "Verified", toolsOnly = "Tools only", missing = "Missing", notSeen = "Not seen", notRead = "Not read" }
    var surface: MemoryHostSurface
    var state: State
    var sessionID: String?
    var at: Date?
    var count: Int
    var id: String { surface.rawValue }
    static func build(_ records: [SessionRecord], since: Date, surfaces: [MemoryHostSurface] = []) -> [Self] {
        var groups = Dictionary(grouping: records.filter { !$0.isSubagent && ($0.startedAt ?? .distantPast) >= since }, by: { $0.hostSurface ?? .unknown })
        for surface in surfaces where groups[surface] == nil { groups[surface] = [] }
        return groups.keys.sorted(by: { $0.rawValue < $1.rawValue }).map { surface in
            let group = groups[surface]!.sorted { ($0.startedAt ?? .distantPast) > ($1.startedAt ?? .distantPast) }
            guard let latest = group.first else { return Self(surface: surface, state: .notSeen, sessionID: nil, at: nil, count: 0) }
            let read = group.filter { $0.memoryDelivery?.toolsListed != nil }
            let state: State
            if latest.memoryDelivery?.toolsListed == nil { state = .notRead }
            else if latest.memoryDelivery?.toolsListed == true {
                if [.codexTerminal, .codexDesktop, .codexExec, .antigravityCLI, .antigravityApp, .antigravityIDE].contains(surface) {
                    state = latest.memoryDelivery?.startupText == nil ? .notRead : latest.memoryDelivery?.startupText == false ? .toolsOnly : .verified
                } else { state = .verified }
            } else if read.count >= 2 && !read.contains(where: { $0.memoryDelivery?.toolsListed == true }) { state = .missing }
            else { state = .notSeen }
            return Self(surface: surface, state: state, sessionID: latest.id, at: latest.startedAt, count: read.count)
        }
    }
}

/// The card's task identity includes changing evidence, not just call counts.
struct MemoryActivityInput: Hashable {
    struct Item: Hashable {
        var id: String
        var at: Date?
        var surface: MemoryHostSurface?
        var delivery: MemoryDelivery?
        var calls: [MemoryCall]
    }
    var items: [Item]
    var cutoffs: [String: Double]
    var revision: Int
    init(records: [SessionRecord], cutoffs: [String: Double], revision: Int = 0) {
        items = records.map { Item(id: $0.id, at: $0.startedAt, surface: $0.hostSurface, delivery: $0.memoryDelivery, calls: $0.memoryCalls ?? []) }
        self.cutoffs = cutoffs; self.revision = revision
    }
}
