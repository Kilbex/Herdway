import Foundation
import Combine

/// User preferences persisted in UserDefaults.
@MainActor
final class Preferences: ObservableObject {
    nonisolated static let key = "herdway.preferences.v1"

    struct Stored: Codable, Equatable {
        var showMenuBarQuota = true
        var sessionHistoryDays = 90
        var mcpBenchTimeoutSeconds = 30.0
        var showEstimatedCosts = true
        var autoRefreshOnFileChange = true
        var runtimeSampleInterval = 2.0
        var externalEditor = "default"   // "default" | "vscode" | "cursor" | "zed" | "xcode"
        var includeTemporaryProjects = false
        var claudeContextWindow = 200_000
        var firstLaunchDone = false
        var showQuickStart = true
        var autoBenchStdio = true
        /// A notice when a quota window runs low or is nearly used up, and when a window that ran low resets.
        var globalLiveShortcut: Bool?
        var keepOnQuit: Bool?
        var notifyQuota = true
        /// A notice when a live session has stopped for the person and nobody has answered (T82).
        var notifyLiveWaiting = true
        /// A notice when a turn that ran at least `liveFinishedMinutes` ends.
        var notifyLiveFinished = true
        var liveFinishedMinutes = LiveNotifier.defaultTurnMinutes
        /// The newest What's New list this copy has shown (`WhatsNew.edition`); 0 before any.
        var whatsNewSeen = 0
        /// What stands beside the menu bar icon: `compact` ("68% · 5d") or `detailed` (the window's name, the
        /// percentage, the reset and the cache clock).
        var menuBarStyle = MenuBarStyle.compact.rawValue
        /// Whether a scan asks git, read-only, about the files the sessions changed (HANDOFF_PLAN T99). On by default:
        /// "is any of it still uncommitted" is the question the agents' own records cannot answer.
        var checkGitForEdits = true
        /// Event-driven Antigravity quota check via signed-in `agy --print /usage` (`numTurns == 0`,
        /// 15-minute cooldown, zero idle polling). Switch off for manual Check usage clicks only.
        var autoRefreshAntigravityQuota = true
        var weeklyUpdateChecks: Bool? = nil
        var updateOfferLaunchSeen = false
        var lastAutomaticUpdateCheck: Date? = nil
        /// User-selected display language ("system" or a BCP-47 tag from `HerdwayLanguage`).
        var appLanguage = AppLanguageSelection.system.rawValue

        init() {}

        /// `value` inside `range`, or `fallback` when it is missing or not a number at all.
        private static func clamped(_ value: Double?, fallback: Double, in range: ClosedRange<Double>) -> Double {
            guard let value, value.isFinite else { return fallback }
            return min(max(value, range.lowerBound), range.upperBound)
        }

        /// Keep valid preferences when a single field is missing or damaged.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func read<T: Decodable>(_ key: CodingKeys) -> T? { try? c.decode(T.self, forKey: key) }
            showMenuBarQuota = read(.showMenuBarQuota) ?? showMenuBarQuota
            // Each number is held to a range a person could have chosen. The steppers stop at 7...365 days, 5...120 s
            // and 1...30 s, but a stored value is decoded as it was written, and one far outside them reaches
            // `Int(cutoff.timeIntervalSince1970)` in the session queries, `Int(timeout)` in a message and the Settings
            // labels, where the conversion traps — on every launch, for as long as the preference stays.
            sessionHistoryDays = min(max(read(.sessionHistoryDays) ?? sessionHistoryDays, 1), 3_650)
            mcpBenchTimeoutSeconds = Self.clamped(read(.mcpBenchTimeoutSeconds), fallback: mcpBenchTimeoutSeconds, in: 1...3_600)
            showEstimatedCosts = read(.showEstimatedCosts) ?? showEstimatedCosts
            autoRefreshOnFileChange = read(.autoRefreshOnFileChange) ?? autoRefreshOnFileChange
            runtimeSampleInterval = Self.clamped(read(.runtimeSampleInterval), fallback: runtimeSampleInterval, in: 1...3_600)
            externalEditor = read(.externalEditor) ?? externalEditor
            includeTemporaryProjects = read(.includeTemporaryProjects) ?? includeTemporaryProjects
            claudeContextWindow = min(max(read(.claudeContextWindow) ?? claudeContextWindow, 1_000), 100_000_000)
            firstLaunchDone = read(.firstLaunchDone) ?? firstLaunchDone
            showQuickStart = read(.showQuickStart) ?? showQuickStart
            autoBenchStdio = read(.autoBenchStdio) ?? autoBenchStdio
            globalLiveShortcut = read(.globalLiveShortcut)
            keepOnQuit = read(.keepOnQuit)
            notifyQuota = read(.notifyQuota) ?? notifyQuota
            notifyLiveWaiting = read(.notifyLiveWaiting) ?? notifyLiveWaiting
            notifyLiveFinished = read(.notifyLiveFinished) ?? notifyLiveFinished
            // Held to a length a turn can have: the value becomes seconds, and Settings offers 1 to 10 minutes.
            liveFinishedMinutes = min(max(read(.liveFinishedMinutes) ?? liveFinishedMinutes, 1), 240)
            whatsNewSeen = read(.whatsNewSeen) ?? whatsNewSeen
            menuBarStyle = read(.menuBarStyle) ?? menuBarStyle
            checkGitForEdits = read(.checkGitForEdits) ?? checkGitForEdits
            autoRefreshAntigravityQuota = read(.autoRefreshAntigravityQuota) ?? autoRefreshAntigravityQuota
            weeklyUpdateChecks = read(.weeklyUpdateChecks)
            updateOfferLaunchSeen = read(.updateOfferLaunchSeen) ?? updateOfferLaunchSeen
            lastAutomaticUpdateCheck = read(.lastAutomaticUpdateCheck)
            appLanguage = AppLanguageSelection.parse(read(.appLanguage)).rawValue
        }
    }

    @Published private var stored: Stored {
        didSet { if stored != oldValue { persist() } }
    }

    /// Where the preferences live. The app's own domain, except in a test that answers the welcome and must not
    /// leave `firstLaunchDone` or the bench answer behind in the preferences of the person running the suite.
    private let defaults: UserDefaults

    /// Test hosts and scripted previews share the installed app's identifier. cfprefsd does not respect
    /// CFFIXED_USER_HOME: even a synthetic preview must keep edits (including What's New) in memory.
    /// The same store backs SwiftUI's AppStorage so column and pane choices are isolated too.
    static let store = makeStore(defaults: .standard, hostingTests: HerdwayApp.isHostingTests,
                                scripted: Snapshotter.isScripted)

    static func makeStore(defaults: UserDefaults, hostingTests: Bool, scripted: Bool) -> UserDefaults {
        guard hostingTests || scripted else { return defaults }
        let memory = MemoryOnlyDefaults()
        // Tests start empty. Previews retain effective launch arguments and saved Herdway choices,
        // but subsequent writes never reach the underlying domain.
        if scripted && !hostingTests {
            for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix("herdway.") {
                memory.set(value, forKey: key)
            }
        }
        return memory
    }

    init(defaults: UserDefaults = Preferences.store) {
        self.defaults = defaults
        if let d = defaults.data(forKey: Self.key), let s = try? JSONDecoder().decode(Stored.self, from: d) {
            stored = s
        } else {
            stored = Stored()
        }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(stored) { defaults.set(d, forKey: Self.key) }
    }

    var showMenuBarQuota: Bool { get { stored.showMenuBarQuota } set { stored.showMenuBarQuota = newValue } }
    var weeklyUpdateChecks: Bool? { get { stored.weeklyUpdateChecks } set { stored.weeklyUpdateChecks = newValue } }
    var updateOfferLaunchSeen: Bool { get { stored.updateOfferLaunchSeen } set { stored.updateOfferLaunchSeen = newValue } }
    var lastAutomaticUpdateCheck: Date? { get { stored.lastAutomaticUpdateCheck } set { stored.lastAutomaticUpdateCheck = newValue } }
    var sessionHistoryDays: Int { get { stored.sessionHistoryDays } set { stored.sessionHistoryDays = newValue } }
    var mcpBenchTimeoutSeconds: Double { get { stored.mcpBenchTimeoutSeconds } set { stored.mcpBenchTimeoutSeconds = newValue } }
    var showEstimatedCosts: Bool { get { stored.showEstimatedCosts } set { stored.showEstimatedCosts = newValue } }
    var autoRefreshOnFileChange: Bool { get { stored.autoRefreshOnFileChange } set { stored.autoRefreshOnFileChange = newValue } }
    var runtimeSampleInterval: Double { get { stored.runtimeSampleInterval } set { stored.runtimeSampleInterval = newValue } }
    var externalEditor: String { get { stored.externalEditor } set { stored.externalEditor = newValue } }
    var includeTemporaryProjects: Bool { get { stored.includeTemporaryProjects } set { stored.includeTemporaryProjects = newValue } }
    var claudeContextWindow: Int { get { stored.claudeContextWindow } set { stored.claudeContextWindow = newValue } }
    var firstLaunchDone: Bool { get { stored.firstLaunchDone } set { stored.firstLaunchDone = newValue } }
    var showQuickStart: Bool { get { stored.showQuickStart } set { stored.showQuickStart = newValue } }
    var autoBenchStdio: Bool { get { stored.autoBenchStdio } set { stored.autoBenchStdio = newValue } }
    var globalLiveShortcut: Bool { get { stored.globalLiveShortcut == true } set { stored.globalLiveShortcut = newValue } }
    var keepOnQuit: Bool? { get { stored.keepOnQuit } set { stored.keepOnQuit = newValue } }
    var notifyQuota: Bool { get { stored.notifyQuota } set { stored.notifyQuota = newValue } }
    var notifyLiveWaiting: Bool { get { stored.notifyLiveWaiting } set { stored.notifyLiveWaiting = newValue } }
    var notifyLiveFinished: Bool { get { stored.notifyLiveFinished } set { stored.notifyLiveFinished = newValue } }
    var liveFinishedMinutes: Int { get { stored.liveFinishedMinutes } set { stored.liveFinishedMinutes = min(max(newValue, 1), 240) } }
    var whatsNewSeen: Int { get { stored.whatsNewSeen } set { stored.whatsNewSeen = newValue } }
    var checkGitForEdits: Bool { get { stored.checkGitForEdits } set { stored.checkGitForEdits = newValue } }
    var autoRefreshAntigravityQuota: Bool { get { stored.autoRefreshAntigravityQuota } set { stored.autoRefreshAntigravityQuota = newValue } }
    /// The two switches and the threshold, as the notifier takes them.
    var liveNoticeSettings: LiveNotifier.Settings {
        LiveNotifier.Settings(waiting: notifyLiveWaiting, finished: notifyLiveFinished, minimumTurn: TimeInterval(liveFinishedMinutes * 60))
    }
    /// Read through the enum, so a value written by a build that knew more styles falls back to the compact one.
    var menuBarStyle: MenuBarStyle {
        get { MenuBarStyle(rawValue: stored.menuBarStyle) ?? .compact }
        set { stored.menuBarStyle = newValue.rawValue }
    }
    var appLanguageSelection: AppLanguageSelection {
        get { AppLanguageSelection.parse(stored.appLanguage) }
        set { stored.appLanguage = newValue.rawValue }
    }
}

// MARK: - Settings saved under an earlier identifier

/// macOS files an app's settings under its bundle identifier. A person using a copy previously built under
/// `github.Kilbex.herdway` would otherwise see the welcome again with every switch back at its default. So the first launch, before anything reads a setting,
/// copies across what the earlier copy saved: its preferences, column choices and window sizes. Nothing is removed
/// from the earlier domain, so going back to that copy finds its settings where it left them.
///
/// What macOS itself files under the identifier, permission to post notifications and access to Desktop, Documents
/// and Downloads, no app can carry across: macOS asks for those once more.
enum EarlierSettings {
    /// The identifiers earlier releases shipped under, newest first.
    static let domains = ["github.Kilbex.herdway"]

    /// Pure: what to copy into a domain holding `current`, given the earlier domains' contents, newest first.
    /// Nothing once this copy has preferences of its own, imported or chosen, so it happens once. Until then the copy
    /// has not been set up, and anything else in its domain — a window frame AppKit kept — gives way to what the
    /// newest earlier domain with preferences saved.
    static func imports(current: [String: Any], earlier: [[String: Any]?]) -> [String: Any] {
        guard current[Preferences.key] == nil else { return [:] }
        return earlier.lazy.compactMap { $0 }.first { $0[Preferences.key] != nil } ?? [:]
    }

    /// Copies an earlier copy's settings into `domain`, which `defaults` writes to. Returns how many keys it copied.
    @discardableResult
    static func importIfNeeded(into defaults: UserDefaults = .standard, domain: String? = Bundle.main.bundleIdentifier,
                               from earlierDomains: [String] = domains) -> Int {
        guard let domain else { return 0 }
        var current = defaults.persistentDomain(forName: domain) ?? [:]
        // Preferences given at launch (`-herdway.preferences.v1`, as the capture scripts pass them) count as this copy's
        // own: a scripted run reads those, and must write nothing.
        if current[Preferences.key] == nil, let given = defaults.object(forKey: Preferences.key) { current[Preferences.key] = given }
        // After the first launch, a copy reads nothing but its own domain.
        guard current[Preferences.key] == nil else { return 0 }
        let found = imports(current: current,
                            earlier: earlierDomains.filter { $0 != domain }.map { defaults.persistentDomain(forName: $0) })
        for (key, value) in found { defaults.set(value, forKey: key) }
        return found.count
    }
}

/// Values held in memory only, for test hosts and scripted previews.
private final class MemoryOnlyDefaults: UserDefaults {
    private let lock = NSLock()
    private var held: [String: Any] = [:]
    override func object(forKey defaultName: String) -> Any? { lock.lock(); defer { lock.unlock() }; return held[defaultName] }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func bool(forKey defaultName: String) -> Bool { (object(forKey: defaultName) as? NSNumber)?.boolValue ?? false }
    override func integer(forKey defaultName: String) -> Int { (object(forKey: defaultName) as? NSNumber)?.intValue ?? 0 }
    override func double(forKey defaultName: String) -> Double { (object(forKey: defaultName) as? NSNumber)?.doubleValue ?? 0 }
    override func set(_ value: Any?, forKey defaultName: String) { lock.lock(); held[defaultName] = value; lock.unlock() }
    override func set(_ value: Bool, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func set(_ value: Int, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func set(_ value: Double, forKey defaultName: String) { set(value as Any, forKey: defaultName) }
    override func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
}
