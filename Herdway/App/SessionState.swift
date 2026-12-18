import Observation

/// Records and the readings derived from them become visible together. Observation is scoped to readers
/// of session data, rather than broadcasting a dozen assignments to every workspace destination.
@MainActor @Observable
final class SessionState {
    struct Snapshot: Sendable {
        // No scan or cache has supplied these rows. Computing the signing hash here blocks the UI at launch.
        var index = SessionIndex(builtBy: "")
        var presentation = SessionPresentation.empty
        var revision: UInt64 = 0
    }

    var snapshot = Snapshot() { didSet { version &+= 1 } }
    private(set) var version: UInt64 = 0
}
