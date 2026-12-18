import Foundation
import Observation

/// One displayed answer per feature, retained across navigation. Preparation is serial, cancellable and
/// revision-keyed; a slow previous selection can neither replace the new one nor start parallel CPU work.
@MainActor @Observable
final class PreparedViewData<Key: Equatable & Sendable, Value: Sendable> {
    struct Entry {
        let key: Key
        let value: Value
    }

    private(set) var entry: Entry?
    private(set) var isPreparing = false
    private(set) var requestedKey: Key?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var task: Task<Value, Error>?
    @ObservationIgnored private let executor = PresentationExecutor()

    func prepare(key: Key, build: @escaping @Sendable () throws -> Value) async {
        guard !Task.isCancelled else { return }
        generation &+= 1
        let current = generation
        requestedKey = key
        task?.cancel()
        task = nil
        isPreparing = false
        guard entry?.key != key else { return }
        isPreparing = true
        let executor = executor
        let work = Task.detached(priority: .userInitiated) { try await executor.run(build) }
        task = work
        defer {
            if generation == current { task = nil; isPreparing = false }
        }
        do {
            let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, generation == current else { return }
            entry = Entry(key: key, value: value)
        } catch {
            // Preparation is pure computation. Cancellation preserves the last valid answer.
        }
    }

    func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
        isPreparing = false
        requestedKey = nil
    }
}

/// A separate actor keeps synchronous computation off the main actor and bounds it to one worker.
/// Superseded requests check cancellation before they begin, including requests waiting for this actor.
actor PresentationExecutor {
    func run<T: Sendable>(_ work: @Sendable () throws -> T) throws -> T {
        try Task.checkCancellation()
        let value = try work()
        try Task.checkCancellation()
        return value
    }
}
