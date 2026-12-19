import Foundation

/// Why a place on the screen has no number in it.
///
/// Round 5 added a rule to the must-have class: *a screen that says it holds nothing while a scan is still
/// running is a defect*. For the first nine seconds of every launch the Overview said "Your first measured
/// session will appear here" and "No sessions indexed" over a 6.7 MB session cache that was on disk the whole
/// time, and four screens answered the same question with four different predicates — `lastRefresh == nil`,
/// `isRefreshing`, `disk.computedAt == nil`, `runtime.sampledAt == nil` — while the chart, the startup tile
/// and every inventory list answered it with nothing at all.
///
/// This is the one answer. Three states, one rule, resolved in one function.
enum DataState: String, Sendable, Equatable, CaseIterable {
    /// There is a value. Show it.
    case value
    /// There is no value yet and the phase that would produce one has not reported. Say what is happening.
    case scanning
    /// The phase reported and there is genuinely nothing. Say so.
    case empty

    /// The rule.
    ///
    /// Data first: a value that exists is shown whatever the scan is doing. That is not a nicety — `phases` is
    /// reset to `.pending` at the start of every rescan (`AppModel.beginPhases`), and `isRefreshing` is true
    /// for the whole of one, so any rule that let scan state outrank a value would blank every real number on
    /// the screen each time the file watcher fires or ⌘R is pressed.
    ///
    /// With no value: until a scan has finished, nothing has been established and the answer is `scanning` —
    /// which is what the plan asks for in as many words, "empty-state copy is shown only when a scan has
    /// finished and found nothing". After that, the phase behind *this* value decides. It has landed at least
    /// once in this process, so its emptiness is a measured fact; or it has not, and Herdway does not yet know.
    ///
    /// `isRefreshing` is deliberately not a parameter. A rescan cannot change any of these answers: a value
    /// still shows, and a phase that has ever landed keeps its verdict until it lands again with a new one.
    static func resolve(hasValue: Bool, hasEverScanned: Bool, phaseHasLanded: Bool) -> DataState {
        if hasValue { return .value }
        if !hasEverScanned { return .scanning }
        return phaseHasLanded ? .empty : .scanning
    }
}

/// What a screen says while it is waiting for a phase.
///
/// One sentence per phase, and the same words the status bar is already showing — these are the exact strings
/// `AppModel.runRefresh` passes to `phase(_:_:_:)`, so a tile and the status line under the sidebar cannot
/// describe the same moment differently. Kept as a table rather than read from `refreshStatus`, which holds
/// "Done in 12.4 s" once the scan ends and "" after a bench, and which is rewritten once per batch of eight
/// indexed transcripts — a view that read it would re-render the whole Overview hundreds of times per scan.
enum ScanCopy {
    static func status(_ text: String) -> String {
        text.isEmpty ? HerdwayL10n.string("Opening your saved workspace…") : HerdwayL10n.string(text)
    }

    static func scanning(_ phase: ScanPhase) -> String {
        switch phase {
        case .permissions: HerdwayL10n.string("Checking folder access…")
        case .inventory: HerdwayL10n.string("Scanning agent folders…")
        case .sessions: HerdwayL10n.string("Indexing sessions…")
        case .disk: HerdwayL10n.string("Measuring disk…")
        case .usage: HerdwayL10n.string("Computing usage…")
        case .git: HerdwayL10n.string("Asking git about changed files…")
        case .forecast: HerdwayL10n.string("Forecasting context…")
        case .quota: HerdwayL10n.string("Reading quota windows…")
        case .settings: HerdwayL10n.string("Reading switches and latency…")
        case .runtime: HerdwayL10n.string("Sampling processes…")
        case .doctor: HerdwayL10n.string("Running doctor…")
        }
    }

    /// Every word this catalogue may say while a scan is running. A phrase that asserts emptiness has no place
    /// in it, which is what `ScanCopyTests` checks: these are the sentences the acceptance capture at 3 s and
    /// 6 s is allowed to contain.
    static var allScanningSentences: [String] { ScanPhase.allCases.map(scanning) }

    /// Phrases that may only ever appear once a phase has reported and found nothing. Listed here so a test
    /// can prove none of them is reachable from `.scanning`, and so the launch script has something to grep
    /// for that is not a screenshot.
    static let emptyClaims = [
        "Your first measured session will appear here",
        "No sessions indexed",
        "Sessions appear after the first scan",
        "No quota cached yet",
        "No tool results indexed yet",
        "will appear here",
    ]
}

@MainActor
extension AppModel {
    /// The one call every screen makes instead of inventing its own predicate.
    ///
    /// `phase` is the phase that produces this particular value, not the phase that happens to be running.
    /// Passing `.inventory` for anything session-derived reintroduces a bug the agent strip's comment records:
    /// the inventory is published before the session index, so between those two moments every agent has zero
    /// indexed sessions and a screen keyed on `.inventory` would assert it.
    func state(_ phase: ScanPhase, hasValue: Bool) -> DataState {
        DataState.resolve(hasValue: hasValue,
                          hasEverScanned: lastRefresh != nil,
                          phaseHasLanded: completedPhases.contains(phase))
    }

    /// True once this phase has produced a result at least once in this process.
    func hasLanded(_ phase: ScanPhase) -> Bool { completedPhases.contains(phase) }

    /// Which phase the verdict is still waiting on, so the strip at the top of the Overview can say what it is
    /// waiting for rather than "loading". The three sentences are built from the session index (tokens), the
    /// project assembly (time), the forecast (startup context) and the quota cache, in that order.
    var verdictPendingPhase: ScanPhase {
        [.sessions, .usage, .forecast, .settings].first { !completedPhases.contains($0) } ?? .doctor
    }
}

/// Lets a progress line through a few times a second, and at once when it starts saying something new.
///
/// "Indexing Claude sessions (8/1,900)…" and "(16/1,900)…" are the same sentence with a different count, and a
/// reader cannot follow more than a few counts a second; "Indexing Codex threads…" after it is a different
/// sentence and is never held back. The part before the first "(" tells the two apart.
final class StatusThrottle: @unchecked Sendable {
    private let interval: TimeInterval
    private let lock = NSLock()
    private var lastStem: String?
    private var lastAt = Date.distantPast

    init(interval: TimeInterval = 0.2) { self.interval = interval }

    func admits(_ message: String, at now: Date = Date()) -> Bool {
        let stem = String(message.prefix { $0 != "(" })
        return lock.withLock {
            let elapsed = now.timeIntervalSince(lastAt)
            // A clock set back leaves `elapsed` negative; that is not "too soon".
            if stem == lastStem, elapsed >= 0, elapsed < interval { return false }
            lastStem = stem
            lastAt = now
            return true
        }
    }
}
