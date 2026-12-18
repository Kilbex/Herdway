import Foundation
import XCTest
import Testing

/// Every disk-backed test preference suite has a teardown, even when its test throws.
/// Swift Testing uses the existing sandbox trait; XCTest callers register with their case.
enum TestDefaults {
    @TaskLocal private static var scope: Scope?

    static func make(_ family: String = "preferences") -> UserDefaults {
        make(domain: TestSandbox.defaultsDomain(family))
    }

    static func make(domain: String) -> UserDefaults {
        precondition(!domain.contains("/") && UUID(uuidString: String(domain.suffix(36))) != nil,
                     "Test defaults must use a unique UUID-suffixed domain")
        guard let scope else {
            preconditionFailure("TestDefaults requires .sandboxedWrites or an XCTestCase teardown")
        }
        let defaults = UserDefaults(suiteName: domain)!
        scope.append(defaults, domain: domain)
        return defaults
    }

    static func make(_ family: String, in test: XCTestCase) -> UserDefaults {
        let domain = TestSandbox.defaultsDomain(family)
        let defaults = UserDefaults(suiteName: domain)!
        let teardown = Scope()
        teardown.append(defaults, domain: domain)
        test.addTeardownBlock { teardown.cleanup() }
        return defaults
    }

    static func withScope(_ body: () async throws -> Void) async rethrows {
        let current = Scope()
        defer { current.cleanup() }
        try await $scope.withValue(current) { try await body() }
    }

    private static func cleanup(_ defaults: UserDefaults, domain: String) {
        defaults.removePersistentDomain(forName: domain)
        defaults.synchronize()
        // In-process removal can leave cfprefsd about to write an empty plist after unlink.
        // Delete through the preferences client before removing any leftover file, as the
        // standalone cleanup does, so the daemon also forgets this throwaway domain.
        let deletion = Process()
        deletion.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        deletion.arguments = ["delete", domain]
        deletion.standardOutput = FileHandle.nullDevice
        deletion.standardError = FileHandle.nullDevice
        do {
            try deletion.run()
            deletion.waitUntilExit()
        } catch {
            Issue.record("Could not delete test preference domain: \(error)")
        }
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Preferences/\(domain).plist")
        try? FileManager.default.removeItem(at: plist)
    }

    private final class Scope: @unchecked Sendable {
        private let lock = NSLock()
        private var suites: [(UserDefaults, String)] = []

        func append(_ defaults: UserDefaults, domain: String) {
            lock.lock()
            defer { lock.unlock() }
            suites.append((defaults, domain))
        }

        func cleanup() {
            lock.lock()
            let finished = suites
            suites.removeAll()
            lock.unlock()
            for (defaults, domain) in finished { TestDefaults.cleanup(defaults, domain: domain) }
        }
    }
}

@Suite(.sandboxedWrites)
struct TestDefaultsIsolationTests {
    private struct FixtureFailure: Error {}

    @Test func removesPersistentDomainAndPlistOnSuccessAndThrow() async throws {
        for shouldThrow in [false, true] {
            let domain = TestSandbox.defaultsDomain("teardown")
            do {
                try await TestDefaults.withScope {
                    let defaults = TestDefaults.make(domain: domain)
                    defaults.set("fixture", forKey: "test")
                    defaults.synchronize()
                    #expect(defaults.persistentDomain(forName: domain)?["test"] as? String == "fixture")
                    if shouldThrow { throw FixtureFailure() }
                }
                #expect(!shouldThrow)
            } catch is FixtureFailure {
                #expect(shouldThrow)
            }
            // The earlier immediate check passed while cfprefsd recreated every empty plist.
            try await Task.sleep(for: .milliseconds(300))
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Preferences/\(domain).plist")
            #expect(!FileManager.default.fileExists(atPath: plist.path))
        }
    }
}
