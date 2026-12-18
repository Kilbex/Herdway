import Observation

/// Progress belongs to the views that display it, not the workspace's broad ObservableObject publisher.
/// In particular, indexing another batch must not invalidate tables, inspectors, or navigation.
@MainActor @Observable
final class ScanActivity {
    var phases: [ScanPhase: PhaseProgress] = [:]
    var status = ""
}
