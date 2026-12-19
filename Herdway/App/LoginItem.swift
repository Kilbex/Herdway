import Foundation
import ServiceManagement

// MARK: - Open at login
//
// A menu-bar reading and a notice that a window ran low are only worth anything while Herdway is running, and a
// person who quits it at the end of the day does not reopen it at the start of the next. `SMAppService` is the
// one supported way for an app to put itself in Login Items, and macOS shows it there, where it can be turned
// off without Herdway.

enum LoginItem {
    enum State: Equatable, Sendable {
        case on, off
        /// Registered, but macOS wants the person to approve it in System Settings ▸ General ▸ Login Items & Extensions.
        case requiresApproval
        /// Cannot be registered from where this copy runs.
        case unavailable(String)
    }

    static var state: State {
        if let reason = LoginItemCopy.unavailableReason(InstallLocation.current) { return .unavailable(reason) }
        switch SMAppService.mainApp.status {
        case .enabled: return .on
        case .requiresApproval: return .requiresApproval
        case .notFound, .notRegistered: return .off
        @unknown default: return .off
        }
    }

    static func set(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }

    static func openSystemSettings() { SMAppService.openSystemSettingsLoginItems() }
}

/// The sentences, as functions of the state, so a test can hold each without a login item.
enum LoginItemCopy {
    /// A copy running from the disk image, or the temporary folder macOS moves an unnotarized download to, is not
    /// the copy anyone means to open at login. Measured on macOS 27 (docs/OPEN_QUESTIONS.md Q26): macOS *accepts*
    /// a translocated copy and records the folder it was opened from, so the refusal is Herdway's, not the
    /// system's — and it stays, because a disk image's folder is gone once the image is ejected and a download
    /// folder is not where Herdway lives. The sentence says what to do rather than asserting a macOS limit.
    static func unavailableReason(_ location: InstallLocation) -> String? {
        guard location.isTemporary else { return nil }
        return HerdwayL10n.string("Herdway is running from the disk image or a temporary copy. Move it to Applications, open it from there, and turn this on.")
    }

    /// The pane's name as macOS 15 and later print it. "Login Items" alone was the name before macOS 15; the
    /// item itself is listed under Open at Login in that pane.
    static var settingsPane: String {
        if #available(macOS 15, *) { return HerdwayL10n.string("System Settings ▸ General ▸ Login Items & Extensions") }
        return HerdwayL10n.string("System Settings ▸ General ▸ Login Items")
    }

    static func line(_ state: LoginItem.State) -> String {
        switch state {
        case .on: HerdwayL10n.format("Herdway opens when you log in, so the menu bar reading and quota notices are there from the start. macOS lists it under %@.", settingsPane)
        case .off: HerdwayL10n.string("Herdway opens only when you open it. The menu bar reading and quota notices exist only while it is running.")
        case .requiresApproval: HerdwayL10n.format("macOS is holding this until you approve Herdway under %@.", settingsPane)
        case .unavailable(let reason): reason
        }
    }
}
