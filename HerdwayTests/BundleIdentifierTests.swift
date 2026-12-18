import Foundation
import Testing
@testable import Herdway

// The bundle identifier is written once, as project.yml's HERDWAY_BUNDLE_IDENTIFIER. macOS keeps a copy's
// settings under its identifier, so the first launch brings an earlier copy's settings across (`EarlierSettings`).

@Suite struct BundleIdentifierTests {
    private let preferences = Data(#"{"firstLaunchDone":true,"menuBarStyle":"detailed"}"#.utf8)

    /// The built app carries what project.yml says: a project file generated before the line changed does not.
    @Test func theAppCarriesTheIdentifierProjectYmlSets() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let project = try String(contentsOf: root.appending(path: "project.yml"), encoding: .utf8)
        let line = try #require(project.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("HERDWAY_BUNDLE_IDENTIFIER:") })
        let declared = line.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let app = try #require(Bundle.main.bundleIdentifier)
        #expect(app == declared)
        #expect(TestSandbox.defaultsDomain("probe").hasPrefix(app + ".tests.probe."))
        #expect(!EarlierSettings.domains.contains(app))
    }

    @Test func aCopyWithNoPreferencesTakesEverythingTheEarlierCopySaved() {
        let earlier: [String: Any] = [Preferences.key: preferences, "herdway.sessions.detailHeight": 312.0, "NSWindow Frame main": "0 0 1360 900"]
        let found = EarlierSettings.imports(current: [:], earlier: [earlier])
        #expect(Set(found.keys) == Set(earlier.keys))
        #expect(found[Preferences.key] as? Data == preferences)
    }

    /// Once this copy has preferences, nothing; before, it has not been set up, and a frame AppKit kept gives way.
    @Test func itHappensOnceAndOnlyBeforeThisCopyIsSetUp() {
        let earlier: [String: Any] = [Preferences.key: preferences, "NSWindow Frame main": "earlier"]
        #expect(EarlierSettings.imports(current: [Preferences.key: Data()], earlier: [earlier]).isEmpty)
        let found = EarlierSettings.imports(current: ["NSWindow Frame main": "kept by AppKit"], earlier: [earlier])
        #expect(found["NSWindow Frame main"] as? String == "earlier")
        #expect(found[Preferences.key] as? Data == preferences)
    }

    /// A model a test builds with the default preferences keeps them in memory. The test host shares the app's
    /// identifier, so through the standard domain a test wrote into the person's own settings, where its preferences
    /// would also have stopped the first launch from bringing an earlier copy's across.
    @MainActor @Test func defaultPreferencesInTheTestHostStayInMemory() {
        let probe = TestSandbox.defaultsDomain("probe")
        Preferences.store.set(Data([1]), forKey: probe)
        #expect(Preferences.store.data(forKey: probe) == Data([1]))
        #expect(UserDefaults.standard.object(forKey: probe) == nil)
    }

    @Test func onlyAnEarlierCopyThatSavedPreferencesIsBroughtAcross() {
        #expect(EarlierSettings.imports(current: [:], earlier: [nil, ["NSWindow Frame main": "earlier"]]).isEmpty)
        let newest: [String: Any] = [Preferences.key: preferences]
        let older: [String: Any] = [Preferences.key: Data(), "herdway.sessions.detailHeight": 200.0]
        #expect(EarlierSettings.imports(current: [:], earlier: [nil, newest, older]).keys.sorted() == [Preferences.key])
    }

    /// The way the app runs it: what `Preferences` then reads, that a second launch copies nothing, and that the
    /// earlier domain keeps everything it had.
    @MainActor @Test func theFirstLaunchReadsTheEarlierCopysSettings() throws {
        let defaults = try #require(DomainsInMemory(suiteName: TestSandbox.defaultsDomain("domains")))
        defaults.writes = "current"
        defaults.held["earlier"] = [Preferences.key: preferences, "herdway.sessions.detailHeight": 312.0]

        #expect(EarlierSettings.importIfNeeded(into: defaults, domain: "current", from: ["earlier", "current"]) == 2)
        let read = Preferences(defaults: defaults)
        #expect(read.firstLaunchDone && read.menuBarStyle == .detailed)
        #expect(EarlierSettings.importIfNeeded(into: defaults, domain: "current", from: ["earlier"]) == 0)
        #expect(defaults.held["earlier"]?.count == 2)
    }

    /// A scripted run that passes its preferences at launch reads those and writes nothing (README, Automation hooks).
    @Test func preferencesGivenAtLaunchLeaveNothingToImport() throws {
        let defaults = try #require(DomainsInMemory(suiteName: TestSandbox.defaultsDomain("domains")))
        defaults.writes = "current"
        defaults.arguments = [Preferences.key: Data()]
        defaults.held["earlier"] = [Preferences.key: preferences]
        #expect(EarlierSettings.importIfNeeded(into: defaults, domain: "current", from: ["earlier"]) == 0)
        #expect(defaults.held["current"] == nil)
    }
}

/// Named domains held in memory: what `EarlierSettings` reads by name and writes through `set`. A test must not leave
/// a plist in the preferences of the person running the suite.
private final class DomainsInMemory: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var domains: [String: [String: Any]] = [:]
    /// The domain `set` writes to, as a suite writes to its own.
    var writes = ""
    /// What the launch arguments say, which a read sees before the domain `set` writes to.
    var arguments: [String: Any] = [:]
    var held: [String: [String: Any]] {
        get { lock.lock(); defer { lock.unlock() }; return domains }
        set { lock.lock(); domains = newValue; lock.unlock() }
    }
    override func persistentDomain(forName domainName: String) -> [String: Any]? { held[domainName] }
    override func set(_ value: Any?, forKey defaultName: String) { held[writes, default: [:]][defaultName] = value }
    override func object(forKey defaultName: String) -> Any? { arguments[defaultName] ?? held[writes]?[defaultName] }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
}
