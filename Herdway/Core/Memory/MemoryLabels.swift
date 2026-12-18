import Foundation

struct MemoryLabels: Codable, Sendable {
    struct Label: Codable, Sendable {
        var value: String
        var note: String?
        var updated: Date
    }
    struct Review: Codable, Sendable {
        var project: String
        var at: Date
        var seconds: Double
        var decisions: Int
    }
    var labels: [String: Label] = [:]
    var excluded: Set<String> = []
    var reexplained: Set<String> = []
    var pickups: [String: String]? = nil
    var pickupMarks: [String: String] {
        Dictionary(uniqueKeysWithValues: reexplained.map { ($0, "reexplained") }).merging(pickups ?? [:]) { _, value in value }
    }
    var reviews: [Review] = []
    static func key(_ session: SessionRecord, _ call: MemoryCall) -> String {
        session.id + "|" + (call.at.map { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0.timeIntervalSince1970) } ?? "undated") + "|" + call.id
    }
}
/// Durable owner judgements, separate from the disposable vendor index. All windows share
/// one serialized writer; tests inject a file under their fixture home.
actor MemoryLabelsStore {
    static let shared = MemoryLabelsStore()
    private let file: URL?
    // A later opt-in permits new requests only. Keep the change time even after the
    // owner removes the exclusion, so pending passes and quiet timers stay revoked.
    private var exclusionChanges: [String: ContinuousClock.Instant] = [:]
    init(file: URL? = nil) { self.file = file }
    private var url: URL { file ?? FS.applicationSupport.appending(path: "memory-labels-v1.json") }
    func load() throws -> MemoryLabels {
        guard FileManager.default.fileExists(atPath: url.path) else { return MemoryLabels() }
        return try JSONDecoder().decode(MemoryLabels.self, from: Data(contentsOf: url))
    }
    private func save(_ original: MemoryLabels) throws {
        var value = original
        value.pickups = value.pickupMarks
        value.reexplained = []
        let file = url
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(value).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    func label(session: SessionRecord, call: MemoryCall, value: String?, note: String? = nil) throws -> MemoryLabels {
        var state = try load()
        let key = MemoryLabels.key(session, call)
        if let value {
            guard ["helped", "notRelevant", "missed"].contains(value) else { throw CocoaError(.coderInvalidValue) }
            state.labels[key] = .init(value: value, note: note.map { String($0.prefix(512)) }, updated: Date())
        } else { state.labels.removeValue(forKey: key) }
        try save(state); return state
    }
    func exclude(_ session: SessionRecord, enabled: Bool) throws -> MemoryLabels {
        var state = try load()
        guard state.excluded.contains(session.id) != enabled else { return state }
        if enabled { state.excluded.insert(session.id) } else { state.excluded.remove(session.id) }
        try save(state)
        exclusionChanges[session.id] = .now
        return state
    }
    func workNoteLabels(requestedAt: ContinuousClock.Instant?, bySession: [String: ContinuousClock.Instant] = [:]) throws -> MemoryLabels {
        var labels = try load()
        for (id, changed) in exclusionChanges {
            if let request = bySession[id] ?? requestedAt, changed >= request { labels.excluded.insert(id) }
        }
        return labels
    }
    func exclusionUnchanged(_ id: String, since request: ContinuousClock.Instant) -> Bool {
        exclusionChanges[id].map { $0 < request } ?? true
    }
    /// Keep admission and the synchronous MemoPier transaction in the same actor turn
    /// as exclusion edits. A request queued on a busy client must check again here.
    func submitWorkNote<T: Sendable>(_ session: SessionRecord, requestedAt: ContinuousClock.Instant,
                                     write: @Sendable () throws -> T) rethrows -> T? {
        guard !Task.isCancelled, exclusionUnchanged(session.id, since: requestedAt),
              let labels = try? load(), WorkNoteRunner.eligible(session, labels: labels) else { return nil }
        return try write()
    }
    func reexplain(_ session: SessionRecord, enabled: Bool) throws -> MemoryLabels {
        try markPickup(session, value: enabled ? "reexplained" : nil)
    }
    func markPickup(_ session: SessionRecord, value: String?) throws -> MemoryLabels {
        guard value == nil || ["reexplained", "clean"].contains(value!) else { throw CocoaError(.coderInvalidValue) }
        var state = try load()
        state.pickups = state.pickupMarks
        state.reexplained = []
        state.pickups?[session.id] = value
        try save(state); return state
    }
    func review(project: String, seconds: Double, decisions: Int) throws {
        guard seconds.isFinite, seconds >= 0, decisions >= 0 else { throw CocoaError(.coderInvalidValue) }
        var state = try load()
        state.reviews.append(.init(project: project, at: Date(), seconds: seconds, decisions: decisions))
        try save(state)
    }
}
