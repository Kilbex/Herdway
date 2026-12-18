import Foundation

/// Attribution depends on the session snapshot, agent and window start, not its percentage or display
/// clock. Retain a bounded set for that snapshot so quota cards and the verdict reuse the same run tree.
@MainActor
final class QuotaAttributionCache {
    private struct Key: Hashable {
        let agent: AgentKind
        let start: Date?
    }
    private var version: UInt64?
    private var entries: [Key: QuotaBurn] = [:]
    private var order: [Key] = []
    static let capacity = 16
    var count: Int { entries.count }

    func value(version: UInt64, records: [SessionRecord], window: QuotaWindow,
               build: ([SessionRecord], QuotaWindow) -> QuotaBurn = { QuotaBurn.build(sessions: $0, in: $1) }) -> QuotaBurn {
        if self.version != version {
            entries.removeAll(keepingCapacity: true)
            order.removeAll(keepingCapacity: true)
            self.version = version
        }
        let key = Key(agent: window.agent, start: window.windowStart)
        if let cached = entries[key] { return cached }
        let value = build(records, window)
        if order.count == Self.capacity { entries[order.removeFirst()] = nil }
        order.append(key)
        entries[key] = value
        return value
    }
}
