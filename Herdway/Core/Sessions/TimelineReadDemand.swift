import Foundation

/// Cancellation handlers can run on any executor. A queued timeline should start only while a pane still
/// wants it. A read already started may finish and populate the bounded cache for a later visit.
final class TimelineReadDemand: @unchecked Sendable {
    private let lock = NSLock()
    private var readers: Set<UUID> = []

    func retain() -> UUID {
        lock.lock(); defer { lock.unlock() }
        let id = UUID()
        readers.insert(id)
        return id
    }

    func release(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        readers.remove(id)
    }

    func check() throws {
        lock.lock(); defer { lock.unlock() }
        if readers.isEmpty { throw CancellationError() }
    }
}
