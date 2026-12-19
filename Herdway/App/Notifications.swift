import Foundation
import AppKit
import UserNotifications

// MARK: - Delivering a notice
//
// `QuotaNotifier` and `LiveNotifier` decide; this posts. The two halves are separate so a decision can be asserted
// in a test without a notification center, and so the app's one use of `UserNotifications` is a page long and
// does nothing clever.

/// What macOS has said about notifications from Herdway, in the four words Settings and the report print.
enum NoticeAuthorization: String, Sendable {
    case notAsked = "not asked yet"
    case allowed
    case denied
    case unknown

    /// The sentence under the Settings toggle.
    var settingsLine: String {
        switch self {
        case .notAsked: HerdwayL10n.string("macOS has not been asked yet. It asks the first time a notice is due, and you can say no.")
        case .allowed: HerdwayL10n.string("Allowed in macOS. Low-limit warnings use readings from the last 30 minutes; reset reminders use the reset time your agent recorded.")
        case .denied: HerdwayL10n.string("Turned off in macOS. Allow Herdway under System Settings ▸ Notifications to receive them.")
        case .unknown: HerdwayL10n.string("macOS did not say whether notifications are allowed.")
        }
    }
}

protocol NoticeDelivery: Sendable {
    func authorization() async -> NoticeAuthorization
    /// Asks macOS once, when nothing has been decided. True when notices may be posted.
    func requestAuthorization() async -> Bool
    /// True only after macOS accepted the request. A refusal must remain retryable.
    func post(_ notice: QuotaNotice) async -> Bool
    /// A notice about a live session (T82). True only after macOS accepted it.
    func post(_ notice: LiveNotice) async -> Bool
    /// Takes notices that have been shown back out of Notification Center.
    func withdraw(_ ids: [String]) async
    func cancel(_ ids: [String]) async
}

extension NoticeDelivery {
    /// A delivery written before live notices existed posts none, and says so.
    func post(_ notice: LiveNotice) async -> Bool { false }
    /// Nothing to take back for a delivery that shows none.
    func withdraw(_ ids: [String]) async {}
}

/// The system notification center. Installed once at launch so a click on a notice reaches `onOpen` even when
/// the click is what launched the app.
final class SystemNoticeDelivery: NSObject, NoticeDelivery, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = SystemNoticeDelivery()
    /// What a click on a notice does: set by the model, which owns the window.
    ///
    /// The model sets it partway through its launch, after its stores have loaded, and the click that launched
    /// the app is delivered as soon as the app has finished launching — usually before that. A click that finds
    /// nothing set is kept and answered when the handler arrives; it used to be dropped, so the app opened on
    /// whatever section it was last on instead of the quota card the notice was about.
    var onOpen: (@MainActor @Sendable () -> Void)? {
        get { lock.withLock { handler } }
        set {
            let owed = lock.withLock { () -> Bool in
                handler = newValue
                guard newValue != nil, clickAwaitingHandler else { return false }
                clickAwaitingHandler = false
                return true
            }
            if owed, let newValue { Task { @MainActor in newValue() } }
        }
    }
    /// What a click on a live-session notice does, given the session it names (`LiveSession.watchKey`). Kept and
    /// answered when the handler arrives, for the same reason as `onOpen`.
    var onOpenLive: (@MainActor @Sendable (String) -> Void)? {
        get { lock.withLock { liveHandler } }
        set {
            let owed = lock.withLock { () -> String? in
                liveHandler = newValue
                guard newValue != nil, let session = liveClickAwaitingHandler else { return nil }
                liveClickAwaitingHandler = nil
                return session
            }
            if let owed, let newValue { Task { @MainActor in newValue(owed) } }
        }
    }
    private let lock = NSLock()
    private var handler: (@MainActor @Sendable () -> Void)?
    private var clickAwaitingHandler = false
    private var liveHandler: (@MainActor @Sendable (String) -> Void)?
    private var liveClickAwaitingHandler: String?
    private var installed = false

    func install() {
        guard !installed else { return }
        installed = true
        UNUserNotificationCenter.current().delegate = self
    }

    func authorization() async -> NoticeAuthorization {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return .notAsked
        case .authorized, .provisional: return .allowed
        case .denied: return .denied
        default: return .unknown
        }
    }

    func requestAuthorization() async -> Bool {
        switch await authorization() {
        case .allowed: return true
        case .denied, .unknown: return false
        case .notAsked:
            // Alerts only. No badge, no sound: a quota notice is a line to read, not an alarm, and the person
            // can add a sound in System Settings if they want one.
            return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
        }
    }

    func post(_ notice: QuotaNotice) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.threadIdentifier = notice.windowID
        var trigger: UNNotificationTrigger?
        if let at = notice.deliverAt {
            let seconds = at.timeIntervalSinceNow
            guard seconds.isFinite, seconds > 0 else { return false }
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        }
        let request = UNNotificationRequest(identifier: notice.id, content: content, trigger: trigger)
        do {
            try await UNUserNotificationCenter.current().add(request)
            return true
        } catch {
            return false
        }
    }

    func post(_ notice: LiveNotice) async -> Bool {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        // One thread per session, so a wait and the finish that follows it stack rather than scatter.
        content.threadIdentifier = notice.sessionID
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
            return true
        } catch {
            return false
        }
    }

    /// "Claude Code is waiting for you", left in Notification Center after the prompt was answered, is a sentence
    /// that stopped being true. Both lists are cleared: a notice macOS has not shown yet is as stale as one it has.
    func withdraw(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    func cancel(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    // MARK: Delegate

    /// Shown even while Herdway is the active app: the person asked for it, and the Overview may be scrolled past
    /// the card it is about.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        // A live notice names its session in its id; anything else is a quota notice.
        if let session = LiveNotifier.sessionID(ofNotice: response.notification.request.identifier) {
            await liveNoticeClicked(session)
        } else {
            await noticeClicked()
        }
    }

    /// A click on a live-session notice: handled now, or as soon as there is a handler.
    func liveNoticeClicked(_ session: String) async {
        let handler = lock.withLock { () -> (@MainActor @Sendable (String) -> Void)? in
            if liveHandler == nil { liveClickAwaitingHandler = session }
            return liveHandler
        }
        await handler?(session)
    }

    /// A click on a notice: handled now, or as soon as there is a handler.
    func noticeClicked() async {
        let handler = lock.withLock { () -> (@MainActor @Sendable () -> Void)? in
            if self.handler == nil { clickAwaitingHandler = true }
            return self.handler
        }
        await handler?()
    }

    static func openSystemSettings() {
        // This copy's own pane: macOS files notification permission under the bundle identifier.
        guard let id = Bundle.main.bundleIdentifier,
              let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") else { return }
        NSWorkspace.shared.open(url)
    }
}
