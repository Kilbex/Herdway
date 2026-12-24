import Darwin
import Foundation
import Testing
@testable import Herdway

/// The live-process detection gaps the 2026-09-30 bug hunt recorded and left: a `claude` under a folder with a space
/// in its name, Gemini CLI under `node` (since replaced by Antigravity, whose processes are section (b)), a stdio MCP
/// server configured by bare command name, and what Codex Desktop's
/// processes became. Every new match rule here has fixtures it must not match: the orphan and MCP matchers have a
/// history of false matches (a configured folder once matched 159 processes on this Mac, Chrome's crash handler among
/// them), and a false agent is a card that says a session is running when none is.
enum DetectionFixtures {
    /// A row as `NativeProcessSampler` reads it: the kernel's argv, joined for `args`, with its exec path.
    static func row(_ pid: Int32, _ ppid: Int32, _ argv: [String], exec: String? = nil, elapsed: TimeInterval = 600) -> ProcessMonitor.PSRow {
        ProcessMonitor.PSRow(pid: pid, ppid: ppid, cpu: 0, rss: 1024, elapsed: elapsed, args: argv.joined(separator: " "),
                             argv: argv, execPath: exec ?? argv.first)
    }

    /// A row as the `ps` fallback reads it: one line, argv already joined with spaces.
    static func psRow(_ pid: Int32, _ ppid: Int32, _ line: String, elapsed: TimeInterval = 600) -> ProcessMonitor.PSRow {
        ProcessMonitor.PSRow(pid: pid, ppid: ppid, cpu: 0, rss: 1024, elapsed: elapsed, args: line)
    }

    /// What `sample` would call the root agent of a process with this argv, read from the kernel.
    static func agent(_ argv: [String], exec: String? = nil) -> AgentKind? {
        let r = row(1000, 1, argv, exec: exec)
        return ProcessMonitor.agent(executable: r.executable, command: r.args, arguments: r.argv)
    }

    /// The same for a `ps` line, where nothing says where an argument with a space in it ends.
    static func agent(psLine line: String) -> AgentKind? {
        let r = psRow(1000, 1, line)
        return ProcessMonitor.agent(executable: r.executable, command: r.args, arguments: nil)
    }

    static func server(_ name: String, agent: AgentKind = .claude, command: String, args: [String], resolved: String?) -> MCPServerRecord {
        MCPServerRecord(agent: agent, scope: .user, projectPath: nil, pluginId: nil, name: name, transport: .stdio, command: command, args: args,
                        envKeys: [], unresolvedEnvVars: [], url: nil, headerKeys: [], enabled: true, enabledReason: nil, sourceFile: "/x",
                        startupTimeoutSec: nil, toolTimeoutSec: nil, toolAllowList: [], toolDenyList: [], resolvedCommand: resolved,
                        commandFound: true, usageCount: 0, outputCharsTotal: 0, lastUsed: nil, issues: [])
    }

    /// One sample of a fixture process table against empty agent homes, with the Codex lock holders given rather than
    /// read from the kernel (the pids are fixtures).
    static func sample(_ rows: [ProcessMonitor.PSRow], servers: [MCPServerRecord] = [], holders: [String: Int32] = [:],
                       home: URL? = nil, sessions: SessionIndex = SessionIndex()) async -> RuntimeSnapshot {
        let root = home ?? TestSandbox.tempDirectory("process-detection")
        let monitor = ProcessMonitor(rows: { _ in rows }, claudeHome: root.appending(path: "claude"), codexHome: root.appending(path: "codex"),
                                     lockHolders: { ids, _ in holders.filter { ids.contains($0.key) } })
        var inventory = Inventory()
        inventory.mcpServers = servers
        return await monitor.sample(inventory: inventory, sessions: sessions, force: true)
    }
}

// MARK: - (a) A `claude` under a folder with a space in its name

@Suite(.sandboxedWrites)
struct ClaudeUnderASpacedPathTests {
    /// Where Claude Desktop keeps the Claude Code it runs, as the 2026-09-30 hunt recorded it (Claude Desktop is not
    /// installed on this Mac). The first word of that line is `…/Library/Application`, so it was never an agent.
    static let desktop = "/Users/me/Library/Application Support/Claude/claude-code/2.1.287/claude"

    @Test func aClaudeUnderAFolderWithASpaceIsAnAgent() {
        let argv = [Self.desktop, "--output-format", "stream-json", "--input-format", "stream-json", "--verbose"]
        #expect(DetectionFixtures.row(1, 1, argv).executable == Self.desktop)
        #expect(DetectionFixtures.agent(argv) == .claude)
        // A process libproc may not read comes through `ps`: the one known spaced location is still read whole.
        #expect(ProcessMonitor.psExecutable(argv.joined(separator: " ")) == Self.desktop)
        #expect(DetectionFixtures.agent(psLine: argv.joined(separator: " ")) == .claude)
        #expect(DetectionFixtures.agent(psLine: Self.desktop) == .claude)
    }

    /// The end of what detection is for: the session file Claude Code writes names this pid, and the card appears.
    @Test func aClaudeDesktopSessionGetsItsCard() async throws {
        let home = TestSandbox.tempDirectory("claude-desktop-session")
        let sessions = home.appending(path: "claude/sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        let started = Int(Date().addingTimeInterval(-60).timeIntervalSince1970 * 1000)
        try #"{"pid":600,"sessionId":"desktop-session","cwd":"/Users/me/project","startedAt":\#(started),"entrypoint":"claude-desktop"}"#
            .write(to: sessions.appending(path: "600.json"), atomically: true, encoding: .utf8)
        let rows = [DetectionFixtures.row(590, 1, ["/Applications/Claude.app/Contents/MacOS/Claude"]),
                    DetectionFixtures.row(600, 590, [Self.desktop, "--output-format", "stream-json"], elapsed: 120)]
        let snap = await DetectionFixtures.sample(rows, home: home)
        #expect(snap.processes.first { $0.pid == 600 }?.role == .agent)
        #expect(snap.liveSessions.map(\.sessionId) == ["desktop-session"])
        #expect(snap.liveSessions.first?.pid == 600)
    }

    /// Opening, reading or searching for a file named `claude` is not running it — with the kernel's argv and through
    /// `ps` alike. Neither is Claude Desktop's own app or its helpers, whose name is capitalised.
    @Test func readingAFileNamedClaudeIsNotAnAgent() {
        let lines = [
            "/usr/bin/vim /Users/me/notes/claude",
            "/usr/bin/less \(Self.desktop)",
            "cat claude",
            "grep claude",
            "/usr/bin/grep -rn claude /Users/me/Library/Application Support/Claude",
            "/bin/zsh -c tail -f ~/.claude/claude.log",
            "node /Users/me/projects/claude/server.js",
            "/usr/bin/open -a /Applications/Claude.app",
            "/Applications/Claude.app/Contents/MacOS/Claude",
            "/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer) --type=renderer",
            "/Users/me/Library/Application Support/Claude/claude-code/2.1.287/claude-helper --serve",
            "/Users/me/Library/Application Support/Claude/claude-code/2.1.287/bin/tool claude",
        ]
        for line in lines {
            #expect(DetectionFixtures.agent(psLine: line) == nil, "ps: \(line)")
        }
        // The same processes as the kernel lists them, where argv says which word is the program.
        #expect(DetectionFixtures.agent(["/usr/bin/vim", "/Users/me/notes/claude"]) == nil)
        #expect(DetectionFixtures.agent(["/usr/bin/less", Self.desktop]) == nil)
        #expect(DetectionFixtures.agent(["grep", "claude"]) == nil)
        #expect(DetectionFixtures.agent(["/Applications/Claude.app/Contents/Frameworks/Claude Helper (Renderer).app/Contents/MacOS/Claude Helper (Renderer)", "--type=renderer"]) == nil)
    }

    /// Through `ps`, a spaced path anywhere else stays cut at its first space: guessing where it ends is what would
    /// turn `less /…/claude` into a session. The kernel's argv, which is what the sampler reads, has no such limit.
    @Test func onlyTheKnownSpacedLocationIsReadWholeFromPS() {
        let elsewhere = "/Users/me/My Tools/claude --print hello"
        #expect(DetectionFixtures.agent(psLine: elsewhere) == nil)
        #expect(DetectionFixtures.agent(["/Users/me/My Tools/claude", "--print", "hello"]) == .claude)
    }

    /// The rest of the root rules read the same argv: a Copilot under a spaced folder is still told from AWS's `copilot`
    /// by the word after it, and a Codex there is a Codex.
    @Test func otherAgentsUnderASpacedFolderReadTheirArgv() {
        #expect(DetectionFixtures.agent(["/Users/me/My Tools/copilot", "--resume"]) == .copilot)
        #expect(DetectionFixtures.agent(["/Users/me/My Tools/copilot", "svc", "logs", "--follow"]) == nil)
        #expect(DetectionFixtures.agent(["/Users/me/Library/Application Support/Tool/bin/codex", "app-server"]) == .codex)
        #expect(DetectionFixtures.agent(["/Users/me/My Tools/opencode"]) == .opencode)
    }

    /// `process.title` rewrites argv: npm's `npm exec @scope/server /Users/me/My Folder` became argv[0] whole, with the
    /// later arguments emptied and the exec path untouched (node 26.3.0 on this Mac, 2026-10-02). A title is read by
    /// its first word, as `ps` always read it, not as a path; a spaced argv[0] that is the exec path is a path.
    @Test func aRetitledProcessIsReadByItsFirstWord() {
        let node = "/opt/homebrew/bin/node"
        #expect(ProcessMonitor.executable(argv: ["npm exec @scope/server /Users/me/My Folder", "", "", ""], execPath: node) == "npm")
        // Claude Code sets `process.title = "claude"` (2.1.287's binary), which is how a node-run install reads.
        #expect(ProcessMonitor.executable(argv: ["claude", ""], execPath: node) == "claude")
        #expect(DetectionFixtures.agent(["claude", ""], exec: node) == .claude)
        let renderer = "/Applications/ChatGPT.app/Contents/Frameworks/Codex Framework.framework/Versions/154.0.8037.93/Helpers/Codex (Renderer).app/Contents/MacOS/Codex (Renderer)"
        #expect(ProcessMonitor.executable(argv: [renderer, "--type=renderer"], execPath: renderer) == renderer)
        #expect(ProcessMonitor.executable(argv: ["", "x"], execPath: "/bin/sleep") == "/bin/sleep")
    }

    @Test func theKernelArgvKeepsEachArgumentWhole() throws {
        var argc: Int32 = 3
        var bytes = withUnsafeBytes(of: &argc) { Array($0) }
        // Padded as the kernel pads it: argv starts on an 8-byte boundary of what follows argc. An unaligned start is
        // what an empty argv[0] looks like (`anEmptyFirstArgumentIsKept`).
        bytes += Array("/Users/me/Library/Application Support/Claude/claude-code/2.1.287/claude\0".utf8)
        while (bytes.count - MemoryLayout<Int32>.size) % 8 != 0 { bytes.append(0) }
        bytes += Array("claude\0--add-dir\0/Users/me/My Project\0HOME=/Users/me\0".utf8)
        let parsed = try #require(NativeProcessSampler.processArguments(in: bytes[...]))
        #expect(parsed.execPath == "/Users/me/Library/Application Support/Claude/claude-code/2.1.287/claude")
        #expect(parsed.argv == ["claude", "--add-dir", "/Users/me/My Project"])
        #expect(NativeProcessSampler.arguments(in: bytes[...]) == "claude --add-dir /Users/me/My Project")
    }

    /// The real sampler on a process this test owns: argv comes back argument by argument, `args` is still the line
    /// `ps` prints (what Quit compares before it signals), and the exec path is the program's.
    @Test func theSamplerHandsBackArgvBesideTheLine() throws {
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "read -r line", "an argument with spaces"]
        process.standardInput = input
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let row = try #require(NativeProcessSampler().rows(query: .pids([process.processIdentifier])).first)
        #expect(row.argv == ["/bin/sh", "-c", "read -r line", "an argument with spaces"])
        #expect(row.args == "/bin/sh -c read -r line an argument with spaces")
        #expect(row.execPath == "/bin/sh")
        #expect(row.executable == "/bin/sh")
    }
}

// MARK: - (b) Antigravity: `agy`, and the app's language server

@Suite(.sandboxedWrites)
struct AntigravityProcessTests {
    static let appServer = "/Applications/Antigravity.app/Contents/Resources/bin/language_server"

    /// Each way Antigravity runs an agent: `agy` (which runs its language server in its own process — its log names one
    /// pid for both), the 2.18.1 app's `language_server` as `ps` showed it on 2026-10-04, the pre-2.0 app's
    /// `language_server_macos_arm` from this Mac's logs, and any language server started with an Antigravity data folder.
    @Test func everyWayAntigravityRunsIsAnAgent() {
        let runs: [[String]] = [
            ["/Users/me/.local/bin/agy"],
            ["agy", "--conversation=5ea8bde7-9006-465b-a339-a838a843538c"],
            [Self.appServer, "--standalone", "--override_ide_name", "antigravity", "--subclient_type", "hub", "--app_data_dir", "antigravity"],
            ["/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm", "--app_data_dir", "antigravity"],
            ["/opt/antigravity-ide/bin/language_server_macos_arm", "--app_data_dir", "antigravity-ide"],
            ["/tmp/ls/language_server", "--app_data_dir=antigravity-cli"],
        ]
        for argv in runs {
            #expect(DetectionFixtures.agent(argv) == .antigravity, "argv: \(argv)")
            #expect(DetectionFixtures.agent(psLine: argv.joined(separator: " ")) == .antigravity, "ps: \(argv)")
        }
    }

    /// The app's window and its helpers run no agent, Windsurf's language server shares the name, and Gemini CLI is no
    /// longer one of Herdway's agents.
    @Test func whatIsNotAnAntigravityAgent() {
        let others: [[String]] = [
            ["/Applications/Antigravity.app/Contents/MacOS/Antigravity"],
            ["/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper", "--type=gpu-process"],
            ["/Applications/Windsurf.app/Contents/Resources/app/extensions/windsurf/bin/language_server_macos_arm", "--app_data_dir", "windsurf"],
            ["/usr/local/bin/language_server", "--app_data_dir", "antigravity-old"],
            ["/usr/bin/vim", "/Users/me/.local/bin/agy"],
            ["grep", "-r", "agy", "/Users/me/src"],
            ["cat", "/Users/me/.gemini/antigravity/conversation_summaries.db"],
            ["node", "/opt/homebrew/bin/gemini"],
            ["/Users/me/.local/bin/gemini"],
            [Self.appServer, "agentapi", "new-conversation", "--prompt", "nightly"],
            ["/Users/me/.local/bin/agy", "agentapi", "list"],
        ]
        for argv in others {
            #expect(DetectionFixtures.agent(argv) == nil, "argv: \(argv)")
        }
    }

    /// The app's language server is Antigravity's — its servers are under it — but it lives as long as the window, so
    /// it is no session card; an `agy` started from Claude Code's shell is a session of its own.
    @Test func eachProductIsOneSession() async {
        let rows = [DetectionFixtures.row(400, 1, ["/Applications/Antigravity.app/Contents/MacOS/Antigravity"]),
                    DetectionFixtures.row(401, 400, ["/Applications/Antigravity.app/Contents/Frameworks/Antigravity Helper.app/Contents/MacOS/Antigravity Helper", "--type=gpu-process"]),
                    DetectionFixtures.row(402, 400, [Self.appServer, "--standalone", "--app_data_dir", "antigravity"]),
                    DetectionFixtures.row(500, 1, ["-zsh"]),
                    DetectionFixtures.row(600, 500, ["claude"]),
                    DetectionFixtures.row(601, 600, ["/bin/zsh", "-c", "agy -p 'review this'"]),
                    DetectionFixtures.row(602, 601, ["/Users/me/.local/bin/agy", "-p", "review this"])]
        let snap = await DetectionFixtures.sample(rows)
        #expect(snap.liveSessions.filter { $0.agent == .antigravity }.compactMap(\.pid).sorted() == [602])
        #expect(snap.liveSessions.first { $0.pid == 602 }?.name == "Antigravity (pid 602)")
        #expect(snap.processes.filter { $0.agent == .antigravity && $0.role == .agent }.map(\.pid).sorted() == [402, 602])
    }
}

// MARK: - (c) A stdio MCP server configured by bare command name

@Suite(.sandboxedWrites)
struct MCPLaunchMatchTests {
    static let c7 = DetectionFixtures.server("c7", command: "context7-server", args: [], resolved: "/opt/homebrew/bin/context7-server")
    static let alpha = DetectionFixtures.server("alpha", command: "uvx", args: ["alpha-server"], resolved: "/opt/homebrew/bin/uvx")
    static let beta = DetectionFixtures.server("beta", command: "uvx", args: ["beta-server", "--port", "0"], resolved: "/opt/homebrew/bin/uvx")
    static let scoped = DetectionFixtures.server("scoped", command: "npx", args: ["-y", "@scope/server", "/Users/me"], resolved: "/opt/homebrew/bin/npx")

    /// An agent starts a server with the command as configured, so argv[0] is `context7-server` or `uvx`, never the
    /// absolute path `resolvedCommand` holds. Two `uvx` servers share argv[0]; each child is named by its own line,
    /// not by whichever server comes first in the config.
    @Test(arguments: [true, false])
    func aServerStartedByBareNameIsNamedUnderItsAgent(kernelArgv: Bool) async {
        func r(_ pid: Int32, _ ppid: Int32, _ argv: [String]) -> ProcessMonitor.PSRow {
            kernelArgv ? DetectionFixtures.row(pid, ppid, argv) : DetectionFixtures.psRow(pid, ppid, argv.joined(separator: " "))
        }
        let rows = [r(300, 1, ["claude"]),
                    r(301, 300, ["context7-server"]),
                    r(302, 300, ["uvx", "alpha-server"]),
                    r(303, 300, ["uvx", "beta-server", "--port", "0"])]
        let snap = await DetectionFixtures.sample(rows, servers: [Self.c7, Self.alpha, Self.beta])
        func label(_ pid: Int32) -> String? { snap.processes.first { $0.pid == pid }?.matchedMCPServer }
        #expect(label(301) == "c7")
        #expect(label(302) == "alpha")
        #expect(label(303) == "beta")
        #expect(snap.processes.first { $0.pid == 301 }?.role == .mcpServer)
    }

    /// What a matched launcher starts is the server: `npx` runs as `npm exec …` (its title, matched by the package) and
    /// the server as `node ~/.npm/_npx/<hash>/node_modules/.bin/…`, which names neither the package nor `npx`; `uvx`
    /// waits on the tool it started.
    @Test func whatALauncherStartsIsItsServer() async {
        let rows = [DetectionFixtures.row(300, 1, ["claude"]),
                    DetectionFixtures.row(310, 300, ["npm exec @scope/server /Users/me", "", "", ""], exec: "/opt/homebrew/bin/node"),
                    DetectionFixtures.row(311, 310, ["sh", "-c", "server /Users/me"]),
                    DetectionFixtures.row(312, 311, ["node", "/Users/me/.npm/_npx/4b2a9c/node_modules/.bin/server", "/Users/me"]),
                    DetectionFixtures.row(320, 300, ["uvx", "alpha-server"]),
                    DetectionFixtures.row(321, 320, ["/Users/me/.cache/uv/archive-v0/x1/bin/python", "/Users/me/.cache/uv/archive-v0/x1/bin/alpha-server"])]
        let snap = await DetectionFixtures.sample(rows, servers: [Self.scoped, Self.alpha])
        for (pid, name) in [(310, "scoped"), (311, "scoped"), (312, "scoped"), (320, "alpha"), (321, "alpha")] as [(Int32, String)] {
            let p = snap.processes.first { $0.pid == pid }
            #expect(p?.matchedMCPServer == name && p?.role == .mcpServer, "pid \(pid): \(p?.matchedMCPServer ?? "nil")")
        }
    }

    /// Only through a launcher: what a server's own process starts — a browser, `git` — is not the server, and a
    /// near miss of a configured line (another package, one more argument) names nothing.
    @Test func nearMissesAndAServersOwnChildrenAreNotTheServer() async {
        let server = DetectionFixtures.server("srv", command: "node", args: ["/Users/me/srv/index.js"], resolved: "/opt/homebrew/bin/node")
        let rows = [DetectionFixtures.row(300, 1, ["claude"]),
                    DetectionFixtures.row(330, 300, ["node", "/Users/me/srv/index.js"]),
                    DetectionFixtures.row(331, 330, ["git", "status"]),
                    DetectionFixtures.row(332, 330, ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--remote-debugging-pipe"]),
                    DetectionFixtures.row(340, 300, ["uvx", "gamma-server"]),
                    DetectionFixtures.row(341, 300, ["context7-server", "--extra"]),
                    DetectionFixtures.row(342, 300, ["/usr/bin/grep", "context7-server"]),
                    DetectionFixtures.row(343, 300, ["/usr/bin/vim", "/opt/homebrew/bin/context7-server"]),
                    DetectionFixtures.row(344, 300, ["node", "/Users/me/other/index.js"])]
        let snap = await DetectionFixtures.sample(rows, servers: [server, Self.c7, Self.alpha, Self.beta])
        func label(_ pid: Int32) -> String? { snap.processes.first { $0.pid == pid }?.matchedMCPServer }
        #expect(label(330) == "srv")
        for pid: Int32 in [331, 332, 340, 341, 342, 343, 344] {
            #expect(label(pid) == nil, "pid \(pid) was named \(label(pid) ?? "")")
        }
    }

    /// Its agent gone, a `context7-server` reading the pipe it was given is an orphan with a name. The gate used to
    /// turn it away before it was judged: no interpreter, no "mcp", and not the resolved path it searched for.
    @Test(arguments: [true, false])
    func anOrphanStartedByBareNameIsNamed(kernelArgv: Bool) {
        func p(_ pid: Int32, _ argv: [String]) -> LiveProcess {
            let r = kernelArgv ? DetectionFixtures.row(pid, 1, argv) : DetectionFixtures.psRow(pid, 1, argv.joined(separator: " "))
            return LiveProcess(pid: pid, ppid: 1, cpuPercent: 0, rssBytes: 1, elapsedSeconds: 60, command: r.args, executable: r.executable,
                               agent: nil, role: .unknown, matchedMCPServer: nil, children: [], depth: 0, arguments: r.argv)
        }
        let procs = [p(701, ["context7-server"]), p(702, ["uvx", "alpha-server"]),
                     p(703, ["uvx", "gamma-server"]), p(704, ["/usr/bin/grep", "context7-server"]), p(705, ["context7-server-cli"])]
        let orphans = ProcessMonitor.orphans(in: procs, servers: [Self.c7, Self.alpha], selfPid: 1, readsStdinFromAChannel: { _ in true })
        #expect(Dictionary(uniqueKeysWithValues: orphans.map { ($0.pid, $0.matchedMCPServer ?? "unmatched") }) == [701: "c7", 702: "alpha"])
        // The same command with stdin on /dev/null is a program someone runs, not a server left behind.
        #expect(ProcessMonitor.orphans(in: procs, servers: [Self.c7, Self.alpha], selfPid: 1, readsStdinFromAChannel: { _ in false }).isEmpty)
    }

    /// "An argument mentions mcp" reads argv when the kernel gave it: an option value with a space in it is one
    /// argument, where the `ps` line's words made `mcp` an argument of its own and the process an MCP server.
    @Test func anOptionValueWithASpaceStaysOneArgument() async {
        let argv = ["node", "/srv/app.js", "--name=my mcp tool"]
        let fromKernel = await DetectionFixtures.sample([DetectionFixtures.row(300, 1, ["claude"]), DetectionFixtures.row(301, 300, argv)])
        #expect(fromKernel.processes.first { $0.pid == 301 }?.role == .subprocess)
        let fromPS = await DetectionFixtures.sample([DetectionFixtures.psRow(300, 1, "claude"), DetectionFixtures.psRow(301, 300, argv.joined(separator: " "))])
        #expect(fromPS.processes.first { $0.pid == 301 }?.role == .mcpServer, "the ps reading is unchanged")
        #expect(ProcessMonitor.argumentsAfterProgram("node /srv/app.js --name=my mcp tool", nil) == ["/srv/app.js", "--name=my", "mcp", "tool"])
        #expect(ProcessMonitor.argumentsAfterProgram("", argv) == ["/srv/app.js", "--name=my mcp tool"])
    }

    /// The configured command line, compared whole: argv[0] as written or as resolved, then every argument as written.
    @Test func theLaunchLineIsComparedWhole() {
        #expect(ProcessMonitor.launchedAs(Self.beta, command: "", arguments: ["/opt/homebrew/bin/uvx", "beta-server", "--port", "0"]))
        #expect(!ProcessMonitor.launchedAs(Self.beta, command: "", arguments: ["uvx", "beta-server", "--port"]))
        #expect(!ProcessMonitor.launchedAs(Self.beta, command: "", arguments: ["uvx", "beta-server", "--port", "0", "--extra"]))
        #expect(ProcessMonitor.launchedAs(Self.beta, command: "uvx beta-server --port 0", arguments: nil))
        #expect(!ProcessMonitor.launchedAs(Self.beta, command: "uvx beta-server --port 0 --extra", arguments: nil))
        // An argument the agent expands is compared as written, so it matches nothing rather than anything.
        let templated = DetectionFixtures.server("t", command: "node", args: ["${HOME}/srv/index.js"], resolved: "/opt/homebrew/bin/node")
        #expect(!ProcessMonitor.launchedAs(templated, command: "", arguments: ["node", "/Users/me/srv/index.js"]))
        #expect(!ProcessMonitor.launchedAs(templated, command: "", arguments: ["node", "/Users/me/other.js"]))
    }
}

// MARK: - (d) Codex Desktop's processes

@Suite(.sandboxedWrites)
struct CodexDesktopProcessTests {
    static let cli = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
    static let cuaNode = "/Applications/ChatGPT.app/Contents/Resources/cua_node/bin"
    static let daemon = "/Users/me/.codex/packages/app-server-daemon/releases/0.160.0-aarch64-apple-darwin/bin/codex"

    /// ChatGPT.app's Codex tree as this Mac ran it on 2026-10-02 (`ps -axo pid,ppid,lstart,command`, trimmed): the
    /// desktop app-server, its code-mode host and `node_repl` MCP servers (one of which had started a nested
    /// `codex app-server --listen stdio://`), the cloud `exec-server`, and the managed daemon's updater and server.
    static let rows: [ProcessMonitor.PSRow] = [
        DetectionFixtures.row(89094, 1, ["/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"]),
        DetectionFixtures.row(89970, 89094, [cli, "-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled",
                                            "-c", "plugins.codex-app-tools@openai-bundled.mcp_servers.codex_app.enabled=true"]),
        DetectionFixtures.row(95114, 89970, ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex-code-mode-host"]),
        DetectionFixtures.row(93466, 89970, ["\(cuaNode)/node_repl"]),
        DetectionFixtures.row(93467, 89970, ["\(cuaNode)/node", "/Applications/ChatGPT.app/Contents/Resources/cua_node/lib/node_modules/@oai/cua-repl/bin/cua-repl.mjs"]),
        DetectionFixtures.row(93481, 93467, ["\(cuaNode)/node_repl"]),
        DetectionFixtures.row(98289, 93481, [cli, "app-server", "--listen", "stdio://"]),
        DetectionFixtures.row(19796, 89094, [cli, "exec-server", "--remote", "https://codex-cloud-environments.chatgpt.com/api", "--environment-id", "ccarenv_x"]),
        DetectionFixtures.row(29721, 1, [daemon, "app-server", "daemon", "pid-update-loop"]),
        DetectionFixtures.row(61812, 29721, [daemon, "app-server", "--listen", "unix://", "--managed-daemon"]),
    ]

    /// Every app-server is an agent where it sits; the code-mode host is the app-server's helper (codex-rs rust-v0.160.0
    /// `app-server/src/code_mode_host.rs`); the daemon's updater runs no thread (`app-server-daemon/src/backend/pid.rs`).
    /// They were seven Codex agents, all at depth 0, the nested app-server listed among the top-level ones.
    @Test func eachCodexProcessIsWhatItIs() async {
        let snap = await DetectionFixtures.sample(Self.rows)
        func p(_ pid: Int32) -> LiveProcess? { snap.processes.first { $0.pid == pid } }
        #expect(snap.processes.filter { $0.role == .agent }.map(\.pid).sorted() == [19796, 61812, 89970, 98289])
        #expect(p(98289)?.depth == 3, "the nested app-server sits under the node_repl that started it")
        #expect(p(95114)?.role == .helper && p(95114)?.depth == 1)
        #expect(p(29721) == nil, "the daemon's updater is not an agent")
        #expect(p(61812)?.depth == 0)
        // No per-process card for any of them: a Codex card is a thread, from its writer lock.
        #expect(snap.liveSessions.isEmpty)
    }

    /// A card names the process running its thread — the one holding the thread's writer lock — not whichever Codex
    /// process sorted first: that was `codex exec-server --remote` (19796) on this Mac, on both live threads' cards,
    /// while `lsof` showed both locks held by the desktop app-server (89970). Unknown is no pid, never a guessed one.
    @Test func aCodexCardNamesTheProcessThatHoldsItsThread() async throws {
        let home = TestSandbox.tempDirectory("codex-lock-holders")
        let locks = home.appending(path: "codex/thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let desktopThread = "01a0fcd4-8c19-75d3-9296-01d0f8eb709d", daemonThread = "01a0fd3a-5d76-7891-8315-f6b56572a612"
        for id in [desktopThread, daemonThread] { try Data().write(to: locks.appending(path: "\(id).lock")) }
        let held = await DetectionFixtures.sample(Self.rows, holders: [desktopThread: 89970, daemonThread: 61812], home: home)
        #expect(Dictionary(uniqueKeysWithValues: held.liveSessions.map { ($0.sessionId, $0.pid) }) == [desktopThread: 89970, daemonThread: 61812])
        let unknown = await DetectionFixtures.sample(Self.rows, holders: [:], home: home)
        #expect(unknown.liveSessions.count == 2)
        #expect(unknown.liveSessions.allSatisfy { $0.pid == nil }, "\(unknown.liveSessions.map(\.pid))")
    }

    @Test func codexDaemonLifecycleCommandsAreNotAgents() {
        #expect(DetectionFixtures.agent([Self.daemon, "app-server", "daemon", "pid-update-loop"]) == nil)
        #expect(DetectionFixtures.agent(["codex", "app-server", "daemon", "start"]) == nil)
        #expect(DetectionFixtures.agent(psLine: "\(Self.daemon) app-server daemon pid-update-loop") == nil)
        #expect(DetectionFixtures.agent([Self.daemon, "app-server", "--listen", "unix://", "--managed-daemon"]) == .codex)
        #expect(DetectionFixtures.agent([Self.cli, "-c", "features.code_mode_host=true", "app-server", "--analytics-default-enabled"]) == .codex)
        #expect(DetectionFixtures.agent([Self.cli, "exec-server", "--remote", "https://example.com"]) == .codex)
        #expect(DetectionFixtures.agent(["/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex-code-mode-host"]) == nil)
        #expect(DetectionFixtures.agent(["/usr/bin/grep", "codex app-server daemon"]) == nil)
    }

    /// The kernel half of the holder rule, on this test's own process: a lock file it holds open is found, and only
    /// under `thread-writer-locks`, only for a thread asked about, and only while it is open.
    @Test func aWriterLockIsFoundOpenInTheProcessHoldingIt() throws {
        let home = TestSandbox.tempDirectory("codex-writer-lock")
        let locks = home.appending(path: "thread-writer-locks"), elsewhere = home.appending(path: "other")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let held = UUID().uuidString.lowercased(), decoy = UUID().uuidString.lowercased(), unasked = UUID().uuidString.lowercased()
        var handles: [FileHandle] = []
        for url in [locks.appending(path: "\(held).lock"), elsewhere.appending(path: "\(decoy).lock"), locks.appending(path: "\(unasked).lock")] {
            try Data().write(to: url)
            let handle = try FileHandle(forUpdating: url)
            #expect(flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
            handles.append(handle)
        }
        let me = getpid()
        #expect(ProcessMonitor.writerLockHolders(ids: [held, decoy], among: [me]) == [held: me])
        try handles[0].close()
        #expect(ProcessMonitor.writerLockHolders(ids: [held, decoy], among: [me]).isEmpty)
        for h in handles.dropFirst() { try h.close() }
        #expect(ProcessMonitor.writerLockHolders(ids: [], among: [me]).isEmpty)
    }

    @Test func onlyAWriterLockPathNamesAThread() {
        #expect(ProcessMonitor.writerLockThread("/Users/me/.codex/thread-writer-locks/01a0fcd4-8c19-75d3-9296-01d0f8eb709d.lock") == "01a0fcd4-8c19-75d3-9296-01d0f8eb709d")
        #expect(ProcessMonitor.writerLockThread("/Users/me/dotfiles/codex/thread-writer-locks/abc.lock") == "abc")
        #expect(ProcessMonitor.writerLockThread("/Users/me/.codex/locks/abc.lock") == nil)
        #expect(ProcessMonitor.writerLockThread("/Users/me/.codex/thread-writer-locks/abc.txt") == nil)
        #expect(ProcessMonitor.writerLockThread("/Users/me/.codex/thread-writer-locks/.lock") == nil)
    }
}

// MARK: - (d) Shell process tree enumeration

@Suite(.sandboxedWrites)
struct ShellProcessTreeTests {
    /// `proc_listallpids` returns a PID count, not a byte count; dividing by `MemoryLayout<pid_t>.stride`
    /// dropped 75% of the process table, including `launchd` (PID 1) at the tail and older descendants.
    @Test func allPIDsReadsFullProcessTableWithoutDividingByStride() {
        let kernelCount = Int(proc_listallpids(nil, 0))
        let pids = Shell.allPIDs()
        #expect(kernelCount > 0)
        #expect(pids.contains(getpid()))
        #expect(pids.contains(1), "PID 1 sits at the tail of proc_listallpids and was dropped by the /4 truncation")
        #expect(pids.count > kernelCount / 2, "got \(pids.count) of ~\(kernelCount) processes")
    }

    @Test func descendantPIDsFindsGrandchildAndTerminateProcessTreeStopsIt() throws {
        let dir = TestSandbox.tempDirectory("shell-process-tree")
        let pidFile = dir.appending(path: "grandchild.pid")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "/bin/sh -c '/bin/sleep 30 & printf \"%d\\n\" \"$!\" > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"; wait' _ \"$1\" & wait",
            "fixture",
            pidFile.path,
        ]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()

        var grandchildPID: Int32?
        defer {
            if let grandchildPID, grandchildPID > 1 { _ = kill(grandchildPID, SIGKILL) }
            if process.isRunning {
                Shell.terminateProcessTree(rootPID: process.processIdentifier, process: process, grace: 0.2)
            }
            process.waitUntilExit()
        }

        let waitDeadline = Date().addingTimeInterval(3)
        while Date() < waitDeadline {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let parsed = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 1 {
                grandchildPID = parsed
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let target = try #require(grandchildPID, "grandchild did not publish its PID in time")
        let descendants = Shell.descendantPIDs(of: process.processIdentifier)
        #expect(descendants.contains(target))
        #expect(descendants.count >= 2)

        Shell.terminateProcessTree(rootPID: process.processIdentifier, process: process, grace: 0.3)
        process.waitUntilExit()
        let exitDeadline = Date().addingTimeInterval(2)
        while kill(target, 0) == 0 && Date() < exitDeadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(kill(target, 0) != 0, "grandchild \(target) stayed alive after terminateProcessTree")
    }
}
