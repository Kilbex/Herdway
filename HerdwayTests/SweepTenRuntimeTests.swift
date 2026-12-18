import Testing
import Foundation
@testable import Herdway

/// Regressions for runtime monitoring and the low-level utilities, from the 2026-09-15 bug sweep. Each was
/// confirmed to fail without its fix.

// MARK: - Orphaned MCP servers

@Suite(.sandboxedWrites)
struct SweepTenOrphanTests {
    private func proc(_ pid: Int32, ppid: Int32 = 1, _ cmd: String) -> LiveProcess {
        LiveProcess(pid: pid, ppid: ppid, cpuPercent: 0, rssBytes: 50_000_000, elapsedSeconds: 3600, command: cmd,
                    executable: String(ProcessMonitor.firstToken(cmd)), agent: nil, role: .unknown, matchedMCPServer: nil, children: [], depth: 0)
    }

    private func server(_ name: String, command: String, args: [String]) -> MCPServerRecord {
        MCPServerRecord(agent: .claude, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio, command: command, args: args,
                        envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: "/x",
                        startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: "/opt/homebrew/bin/\(command)",
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// A server given a folder named every process that ran anything beneath it: 159 on this Mac for `$HOME`,
    /// Chrome's crash handler among them, each listed as an orphan with Quit beside it.
    @Test func aFolderArgumentNamesOnlyAProcessGivenThatFolder() {
        let fs = server("filesystem", command: "mcp-filesystem-server", args: ["/Users/me"])
        let procs = [
            proc(884, "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/chrome_crashpad_handler --monitor-self --database=/Users/me/Library/Application Support/Google/Chrome/Crashpad"),
            proc(128, "/Users/me/.cache/demo-tool/worker-0001/helper socket-fd:16"),
            proc(900, "/opt/homebrew/bin/mcp-filesystem-server /Users/me"),
        ]
        let orphans = ProcessMonitor.orphans(in: procs, servers: [fs], selfPid: 1, readsStdinFromAChannel: { _ in true })
        #expect(orphans.map(\.pid) == [900])
        #expect(orphans.first?.matchedMCPServer == "filesystem")
        #expect(!ProcessMonitor.matchesDistinctiveArg(fs, command: procs[0].command))
        // An argument that holds a space is still one argument.
        let spaced = server("local", command: "node", args: ["/Users/me/My Servers/index.js"])
        #expect(ProcessMonitor.matchesDistinctiveArg(spaced, command: "node /Users/me/My Servers/index.js --stdio"))
        #expect(!ProcessMonitor.matchesDistinctiveArg(spaced, command: "node /Users/me/My Servers/index.js.map"))
    }

    /// ppid 1 is every GUI app and launchd job. A stdio server left behind still reads the pipe or socket its
    /// agent opened; an app, a `brew services` daemon or a crash handler reads /dev/null.
    @Test func onlyAProcessReadingAnAgentsChannelIsAnOrphan() {
        let procs = [proc(401, "/Applications/MCPJam Inspector.app/Contents/MacOS/MCPJam Inspector"),
                     proc(402, "/opt/homebrew/opt/mcp-proxy/bin/mcp-proxy --port 8080"),
                     proc(403, "node /Users/me/.npm/_npx/abc/node_modules/.bin/context7-mcp")]
        let orphans = ProcessMonitor.orphans(in: procs, servers: [], selfPid: 1, readsStdinFromAChannel: { $0 == 403 })
        #expect(orphans.map(\.pid) == [403])
    }

    @Test func stdinIsReadFromTheProcessItself() throws {
        func sleeper(stdin: Any) throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sleep")
            p.arguments = ["30"]
            p.standardInput = stdin
            try p.run()
            return p
        }
        let pipe = Pipe()
        let fromPipe = try sleeper(stdin: pipe)
        let fromNull = try sleeper(stdin: FileHandle.nullDevice)
        defer { fromPipe.terminate(); fromNull.terminate() }
        #expect(ProcessMonitor.readsStdinFromAChannel(fromPipe.processIdentifier))
        #expect(!ProcessMonitor.readsStdinFromAChannel(fromNull.processIdentifier))
        #expect(!ProcessMonitor.readsStdinFromAChannel(1), "launchd belongs to root")
    }
}

// MARK: - Agent roots

@Suite struct SweepTenAgentRootTests {
    @Test func appServerMakesACodexRootOnlyWhenACodexBinaryRunsIt() {
        #expect(ProcessMonitor.agent(executable: "grep", command: "grep -rn codex app-server /Users/me/notes") == nil)
        #expect(ProcessMonitor.agent(executable: "/bin/zsh", command: "/bin/zsh -c tail -f ~/.codex/log/codex app-server.log") == nil)
        #expect(ProcessMonitor.agent(executable: "/Users/me/.vscode/extensions/openai.chatgpt-1/bin/macos-aarch64/codex-aarch64-apple-darwin",
                                     command: "/Users/me/.vscode/extensions/openai.chatgpt-1/bin/macos-aarch64/codex-aarch64-apple-darwin app-server") == .codex)
        #expect(ProcessMonitor.agent(executable: "/Users/me/Library/Application",
                                     command: "/Users/me/Library/Application Support/Tool/bin/codex -c a=b app-server") == .codex)
    }
}

// MARK: - A stale Claude session file

@Suite struct SweepTenLiveSessionPidTests {
    /// The file's own pid, recycled: the process now holding it started after the session did.
    @Test func aProcessThatStartedAfterTheSessionDidNotWriteIt() {
        let now = Date(timeIntervalSince1970: 1_789_490_000)
        let session = now.addingTimeInterval(-7_200)
        #expect(ProcessMonitor.couldHaveWritten(sessionStartedAt: session, processElapsed: 7_202, now: now))
        #expect(!ProcessMonitor.couldHaveWritten(sessionStartedAt: session, processElapsed: 600, now: now))
    }
}

// MARK: - ps

@Suite struct SweepTenPSTests {
    @Test func aDecimalCommaIsReadAsADecimal() {
        let rows = ProcessMonitor.parsePS("  123     1   0,5  2048 01:02 /usr/bin/node /x/server.js\n  124   123  12.0  4096 00:10 claude\n")
        #expect(rows.map(\.pid) == [123, 124])
        #expect(rows.first?.cpu == 0.5)
    }
}

// MARK: - The read budget

@Suite struct SweepTenReadBudgetTests {
    @Test func aSpentBudgetEndsWithItsScan() {
        let recorder = GuardedIO.Recorder()
        recorder.beginScan()
        for i in 0..<GuardedIO.timeoutBudget {
            recorder.record(GuardedIO.Attempt(path: "/Volumes/slow/\(i)", seconds: 2.25, outcome: .timedOut(after: 2)))
        }
        #expect(recorder.reasonToSkip(path: "/Volumes/slow/next") != nil, "within the scan, the rest are skipped")
        recorder.endScan()
        #expect(recorder.reasonToSkip(path: "/Users/me/.claude/settings.json") == nil)
    }

    /// Skipped reads take no time, so ranking them with slow ones by seconds dropped them first.
    @Test func everyUnreadableFileIsKept() {
        let recorder = GuardedIO.Recorder()
        recorder.beginScan()
        for i in 0..<500 { recorder.record(GuardedIO.Attempt(path: "/Users/me/p/file\(i)", seconds: 0, outcome: .skipped(reason: "budget"))) }
        for i in 0..<450 { recorder.record(GuardedIO.Attempt(path: "/Users/me/q/slow\(i)", seconds: 0.3 + Double(i) / 1000, outcome: .ok(bytes: 10))) }
        let report = recorder.report()
        #expect(report.unreadable.count == 500)
        #expect(report.slowest.count == 25)
        #expect(report.slowest.first?.path == "/Users/me/q/slow449")
    }
}

// MARK: - The login environment

@Suite struct SweepTenLoginEnvironmentTests {
    @Test func oneByteThatIsNotUTF8LosesNothingElse() {
        var data = Data("Welcome to ".utf8)
        data.append(0xE9)   // Latin-1 é, from a MOTD
        data.append(Data("__HERDWAY_ENV_BEGIN__PATH=/opt/homebrew/bin:/usr/bin\0LANG=fr_FR.ISO8859-1\0__HERDWAY_ENV_END__\0".utf8))
        let env = LoginEnvironment.parseEnvironment(data, marker: "__HERDWAY_ENV_BEGIN__", endMarker: "__HERDWAY_ENV_END__")
        #expect(env?["PATH"] == "/opt/homebrew/bin:/usr/bin")
        #expect(env?["LANG"] == "fr_FR.ISO8859-1")
    }

    @Test func aLoginEnvironmentMustReachItsEndMarker() {
        let begin = "__HERDWAY_ENV_BEGIN__", end = "__HERDWAY_ENV_END__"
        let partial = Data("\(begin)PATH=/usr/bin\0LANG=en_US".utf8)
        #expect(LoginEnvironment.parseEnvironment(partial, marker: begin, endMarker: end) == nil)
        let complete = Data("\(begin)PATH=/usr/bin\0LANG=en_US\0\(end)\0HELPER=ignored\0".utf8)
        let env = LoginEnvironment.parseEnvironment(complete, marker: begin, endMarker: end)
        #expect(env?["PATH"] == "/usr/bin")
        #expect(env?["LANG"] == "en_US")
        #expect(env?["HELPER"] == nil)
    }
}

// MARK: - Units

@Suite struct SweepTenFormatTests {
    @Test func aValueThatRoundsUpTakesTheNextUnit() {
        #expect(Format.tokens(999_500) == "1.00M")
        #expect(Format.tokens(999_499) == "999K")
        #expect(Format.tokens(99_950) == "100K")
        #expect(Format.tokens(999_500_000) == "1.00B")
        #expect(Format.duration(0.9996) == "1.0 s")
        #expect(Format.duration(59.96) == "1 min")
        #expect(Format.duration(3_580) == "1.0 h")
        #expect(Format.duration(86_300) == "1.0 d")
        #expect(Format.duration(0.5) == "500 ms")
        #expect(Format.duration(125) == "2 min")
    }
}

// MARK: - Agent databases from an older version

@Suite(.sandboxedWrites)
struct SweepTenOlderSchemaTests {
    private func database(_ purpose: String, _ sql: String) throws -> URL {
        let db = TestSandbox.tempDirectory(purpose).appending(path: "state.sqlite")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        p.arguments = [db.path, sql]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return db
    }

    /// Codex before the migrations that added `thread_source`, `preview` and `name`: the query naming them failed
    /// to prepare, answered with no rows, and the indexer fell back to walking `sessions/`.
    @Test func codexThreadsWithoutTheNewerColumnsAreStillRead() throws {
        let db = try database("codex-old-schema", """
            CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT, created_at INTEGER, updated_at INTEGER, cwd TEXT, title TEXT, tokens_used INTEGER,
                                  model TEXT, git_branch TEXT, cli_version TEXT, first_user_message TEXT, archived INTEGER, source TEXT, reasoning_effort TEXT,
                                  agent_role TEXT, agent_nickname TEXT);
            INSERT INTO threads VALUES ('t1', '/x/rollout.jsonl', 1789000000, 1789400000, '/Users/me/p', 'Fix the build', 1200, 'gpt-5.5', 'main', '0.90.0', 'hi', 0, 'cli', 'high', '', '');
            """)
        // `threadRows` reports why it found nothing since round 9, so an old schema that is read successfully
        // has to come back as a success and not merely as rows.
        let rows = try CodexSessions.threadRows(db: db.path, cutoff: Date(timeIntervalSince1970: 1_789_300_000)).get()
        #expect(rows.count == 1)
        #expect(rows.first?["title"] as? String == "Fix the build")
        #expect(rows.first?["name"] == nil)
    }

    @Test func openCodeSessionsWithoutTheNewerColumnsAreStillRead() throws {
        let db = try database("opencode-old-schema", """
            CREATE TABLE session (id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT, time_created INTEGER, time_updated INTEGER);
            INSERT INTO session VALUES ('s1', NULL, '/Users/me/p', 'Refactor', 1789000000000, 1789400000000);
            """)
        let read = OpenCodeSessionsReader.sessions(db: db, cutoff: Date(timeIntervalSince1970: 1_789_300_000))
        #expect(read.rows.map(\.title) == ["Refactor"])
    }
}

// MARK: - The watcher

@Suite(.sandboxedWrites)
struct SweepTenWatcherTests {
    /// FSEvents reports a watched link by its target and follows no link inside a watched tree.
    @Test func symlinkedAgentFoldersAreWatchedWhereTheyLive() throws {
        let root = TestSandbox.tempDirectory("watch-links")
        let fm = FileManager.default
        let dotfiles = root.appending(path: "dotfiles/claude")
        try fm.createDirectory(at: dotfiles, withIntermediateDirectories: true)
        let sharedSkills = root.appending(path: "dotfiles/shared-skills")
        try fm.createDirectory(at: sharedSkills.appending(path: "review"), withIntermediateDirectories: true)
        let home = root.appending(path: "home")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: home.appending(path: ".claude"), withDestinationURL: dotfiles)
        try fm.createSymbolicLink(at: dotfiles.appending(path: "skills"), withDestinationURL: sharedSkills)

        let watcher = DirectoryWatcher(paths: [home.appending(path: ".claude").path]) {}
        let resolved = { (u: URL) in u.resolvingSymlinksInPath().path }
        #expect(watcher.isRelevant([resolved(dotfiles) + "/settings.json"]))
        #expect(watcher.isRelevant([resolved(sharedSkills) + "/review/SKILL.md"]))
        #expect(!watcher.isRelevant([resolved(root) + "/dotfiles/unrelated/settings.txt"]))
    }
}
