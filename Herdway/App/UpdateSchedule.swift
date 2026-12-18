import Foundation
import Combine

/// Opt-in scheduling uses the same bounded, anonymous feed reader as a manual check, in a separate instance
/// so closing the manual window cannot cancel a scheduled request or erase its result.
@MainActor final class UpdateSchedule: ObservableObject {
    static let interval: TimeInterval = 7 * 86_400
    @Published private(set) var offerDue = false
    @Published private(set) var available: UpdateFeed?
    let checker: UpdateChecker
    private let preferences: Preferences
    private var timer: Task<Void, Never>?
    private var started = false

    init(preferences: Preferences, checker: UpdateChecker = UpdateChecker()) {
        self.preferences = preferences
        self.checker = checker
    }
    deinit { timer?.cancel() }

    func start() {
        guard !started else { return }
        started = true
        guard case .feed = checker.address else { return }
        let seen = preferences.updateOfferLaunchSeen
        preferences.updateOfferLaunchSeen = true
        offerDue = seen && preferences.firstLaunchDone && preferences.weeklyUpdateChecks == nil
        restart()
    }

    func choose(weekly: Bool) {
        preferences.weeklyUpdateChecks = weekly
        offerDue = false
        if !weekly { available = nil; checker.cancel() }
        restart()
    }

    static func isDue(enabled: Bool?, lastAttempt: Date?, now: Date) -> Bool {
        guard enabled == true else { return false }
        guard let lastAttempt else { return true }
        return now < lastAttempt || now.timeIntervalSince(lastAttempt) >= interval
    }

    @discardableResult
    func checkIfDue(now: Date = Date()) async -> Bool {
        guard case .feed = checker.address, !checker.state.isChecking,
              Self.isDue(enabled: preferences.weeklyUpdateChecks, lastAttempt: preferences.lastAutomaticUpdateCheck, now: now) else { return false }
        // Record attempts, not just successes: an offline launch cannot retry on every window activation.
        preferences.lastAutomaticUpdateCheck = now
        await checker.check()?.value
        guard !Task.isCancelled, preferences.weeklyUpdateChecks == true else { return false }
        switch checker.state {
        // The banner says "is available", so it is for a build this Mac can run; the Updates window explains the rest.
        case .updateAvailable(let feed, _): available = UpdateCheck.runs(feed, on: ProcessInfo.processInfo.operatingSystemVersion) ? feed : nil
        // A check that could not answer (offline, a malformed feed) is no news about an offer already found.
        case .failed: break
        default: available = nil
        }
        return true
    }

    private func restart() {
        timer?.cancel()
        timer = nil
        guard started, preferences.weeklyUpdateChecks == true, case .feed = checker.address else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkIfDue()
                // Re-evaluate after sleep/wake and wall-clock changes, without retaining the owner during sleep.
                try? await Task.sleep(for: .seconds(3_600))
            }
        }
    }
}
