import Foundation
import Testing
@testable import Herdway

@Suite(.sandboxedWrites)
struct SkillVerificationReviewTests {
    private func skill() throws -> URL {
        let directory = TestSandbox.tempDirectory("skill-verification").appending(path: "example")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "Example skill\n".write(to: directory.appending(path: "SKILL.md"), atomically: true, encoding: .utf8)
        try "echo example\n".write(to: directory.appending(path: "a script.sh"), atomically: true, encoding: .utf8)
        return directory
    }

    @Test(arguments: ["\n", "\r\n"])
    func aManifestChecksEveryLine(_ newline: String) throws {
        let directory = try skill()
        let names = ["SKILL.md", "a script.sh"]
        let lines = try names.map { name in
            let digest = try #require(FS.sha256(of: directory.appending(path: name)))
            return digest + "  " + name
        }
        try (lines.joined(separator: newline) + newline).write(to: directory.appending(path: "files.sha256"), atomically: true, encoding: .utf8)
        let result = try #require(SkillScanner.verifyHashManifest(skillDir: directory))
        #expect(result.checked == 2)
        #expect(result.modified.isEmpty)
        #expect(result.missing.isEmpty)
    }

    @Test func aBinaryModeChecksumNamesTheFileAfterTheMarker() throws {
        let directory = try skill()
        let digest = try #require(FS.sha256(of: directory.appending(path: "SKILL.md")))
        try (digest + " *SKILL.md\n").write(to: directory.appending(path: "files.sha256"), atomically: true, encoding: .utf8)
        let result = try #require(SkillScanner.verifyHashManifest(skillDir: directory))
        #expect(result.checked == 1)
        #expect(result.modified.isEmpty)
        #expect(result.missing.isEmpty)
    }

    @Test func checkingNoFilesDoesNotClaimTheManifestMatches() {
        #expect(SkillInspector.manifestIntegrity(checked: 0, modified: [], missing: []) == "No files were verified against the install manifest")
    }

    @Test func aManifestPreservesFilenameWhitespaceAndAcceptsUppercaseDigests() throws {
        let directory = try skill()
        let name = " a\u{2028}file "
        let file = directory.appending(path: name)
        try "example".write(to: file, atomically: true, encoding: .utf8)
        let digest = try #require(FS.sha256(of: file))
        try (digest.uppercased() + "  " + name + "\n").write(to: directory.appending(path: "files.sha256"), atomically: true, encoding: .utf8)
        let result = try #require(SkillScanner.verifyHashManifest(skillDir: directory))
        #expect(result.checked == 1)
        #expect(result.modified.isEmpty && result.missing.isEmpty)
    }

    @Test func aSharedInstallerManifestCanUseBinaryChecksums() throws {
        let directory = try skill()
        let installer = directory.deletingLastPathComponent().appending(path: ".installer")
        try FileManager.default.createDirectory(at: installer, withIntermediateDirectories: true)
        let digest = try #require(FS.sha256(of: directory.appending(path: "SKILL.md")))
        try (digest + " *example/SKILL.md\r\n").write(to: installer.appending(path: "files.sha256"), atomically: true, encoding: .utf8)
        let result = try #require(SkillScanner.verifyHashManifest(skillDir: directory))
        #expect(result.checked == 1)
        #expect(result.modified.isEmpty && result.missing.isEmpty)
    }

    @Test func gitVerificationDoesNotExecuteTheCheckoutsFileMonitor() async throws {
        let candidates = ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                          "/Library/Developer/CommandLineTools/usr/bin/git"]
        let git = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0) })
        let directory = try skill()
        let environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"]
        func fixture(_ arguments: [String]) throws {
            let result = try Shell.runSync(git, arguments, cwd: directory.path, env: environment, timeout: 10, stdin: nil)
            #expect(result.succeeded, "\(result.stderrString)")
        }
        try fixture(["init", "-q"])
        try fixture(["add", "SKILL.md"])
        let marker = directory.appending(path: ".git/monitor-ran")
        let hook = directory.appending(path: ".git/monitor")
        try ("#!/bin/sh\nprintf ran > " + Shell.quote(marker.path) + "\nprintf 'token\\0'\n")
            .write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        try fixture(["config", "core.fsmonitor", hook.path])

        let result = try await Shell.run(git, SkillInspector.gitStatusArguments, cwd: directory.path, env: environment, timeout: 10)
        #expect(result.succeeded)
        #expect(!FS.exists(marker), "Verifying a skill must not execute a repository-configured program")
        #expect(SkillInspector.gitIntegrity(result).contains("local change"))
    }
}
