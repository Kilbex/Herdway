import Foundation

/// GUI apps inherit a minimal environment. Agents such as `npx`-based MCP servers rely on the login shell's PATH
/// (nvm, Homebrew, uv). We resolve it once from the user's shell and cache it.
///
/// Resolving it costs a `zsh -l -i` — **1.97 s on this Mac**, measured, because the rc files load nvm. Round 5
/// moved the quota read to the first phase and that spawn came with it: the phase that reads two local caches
/// and costs 0.11 s of its own was reported at 2.36 s, because the first thing it touches is
/// `AgentKind.claude.homeDirectory`, and that asks the login shell where `CLAUDE_CONFIG_DIR` points.
///
/// So there are two answers here, not one:
///
/// * `locations` — PATH and the three `*_HOME` overrides. Small, not secret, cached on disk between launches
///   against a fingerprint of the shell and its rc files, so the second launch answers in microseconds.
/// * `environment` — the user's whole login environment, which is what a child process needs and which
///   contains whatever the user exports, API keys included. That is never written to disk, and it is still
///   resolved by spawning the shell. `warm()` starts that spawn in the background at launch so the phase that
///   actually runs someone else's process does not wait for it either.
///
/// The disk snapshot can be one launch stale — a PATH entry added since the fingerprinted rc files were
/// written (a new nvm default, say) is picked up by the background refresh and used from the next launch. It
/// is not used to run anything: `which` reads it, and a command that is not on the cached PATH is reported as
/// not on PATH, which is what a stale entry looks like from the outside and what the next launch corrects.
final class LoginEnvironment: Sendable {
    static let shared = LoginEnvironment()

    /// The variables Herdway needs before it can read a single file, and nothing else.
    ///
    /// `overrides` holds only `CLAUDE_CONFIG_DIR`, `CODEX_HOME` and `COPILOT_HOME`: the three variables that
    /// decide *where* an agent's configuration lives. Nothing here is a credential, which is the whole reason
    /// this and not the full environment is the thing that touches the disk.
    struct Locations: Codable, Sendable, Equatable {
        var path: String = ""
        var overrides: [String: String] = [:]
        /// The shell and its rc files as they were when this was captured. A snapshot whose fingerprint no
        /// longer matches is discarded rather than trusted.
        var fingerprint: String = ""
        var capturedAt: Date = .distantPast
    }

    /// The keys `locations` carries. Adding one means the disk snapshot from an older build no longer answers
    /// for it, so `snapshotVersion` moves with it.
    static let overrideKeys = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "COPILOT_HOME"]
    private static let snapshotVersion = 1

    /// Guards the two cached values. Never held across a shell spawn — a background refresh would otherwise
    /// block the very lookups it exists to make fast.
    private let lock = NSLock()
    /// Serialises spawns so two callers that miss together produce one shell, not two.
    private let spawnLock = NSLock()
    nonisolated(unsafe) private var cached: [String: String]?
    nonisolated(unsafe) private var cachedLocations: Locations?
    nonisolated(unsafe) private var refreshStarted = false
    /// True while no shell may be spawned. See `hold()`.
    nonisolated(unsafe) private var held = false

    private init() {}

    /// A second instance, with none of the shared one's cached state.
    ///
    /// The hold is only load-bearing on a launch that has neither a cached answer nor a disk snapshot — which
    /// is the first launch it exists for, and is exactly what `LoginEnvironment.shared` is not by the time a
    /// test reaches it: any earlier test that touched an agent's home has already resolved and cached it, and
    /// the held branch is then never reached. A mutation that deleted the hold outright survived the first
    /// version of its test for that reason. This is the same object with an empty start.
    static func makeForTesting() -> LoginEnvironment { LoginEnvironment() }

    // MARK: - Holding the shell back

    /// Refuse to spawn the login shell until `release()`, answering from the process environment instead.
    ///
    /// Round 8 put a welcome in front of the first launch so that the sentence explaining macOS's folder
    /// dialogs arrives before the dialogs do. It did not hold on this Mac and would not on many: `bootstrap()`
    /// starts by resolving the login shell, and `$SHELL -l -i` runs the person's own rc files. A `.zshrc` that
    /// sources a file from `~/Documents`, or `cd`s into a project on the Desktop, makes macOS ask Herdway for
    /// that folder **before the welcome is on screen** — which is exactly the thing the welcome exists to stop.
    /// It was recorded as Q20 rather than changed, because the fix reaches into the start-up path round 5 tuned.
    ///
    /// This is that fix, and it touches nothing else: only a launch that will show the welcome holds, only
    /// until the welcome is answered, and a launch that has a disk snapshot never spawned a shell there anyway.
    /// What a held lookup gives back is the GUI's own environment — a real answer, just a narrower PATH — and
    /// it is deliberately **not** written to the snapshot or kept in `cachedLocations`, so the first real
    /// resolution after `release()` is the one that lasts.
    func hold() { lock.lock(); held = true; lock.unlock() }

    /// Let the shell be spawned again, and start resolving it now. Returns the locations that were in force
    /// while held, so the caller can tell whether anything it already read needs reading again.
    @discardableResult
    func release() -> Locations {
        lock.lock()
        // `withCommonToolPaths`, because that is what a held lookup actually answered with: `locations` falls
        // through to `environment`, whose held branch appends the usual tool directories. Rebuilding from the
        // raw process environment here handed the caller a PATH that had never been in force — on a test host
        // `/usr/bin:/bin:/usr/sbin:/sbin` against the same four plus Homebrew, `/usr/local/bin` and
        // `~/.local/bin`. It is the uncached branch that matters: a first launch with no snapshot is the one
        // the hold exists for, and it is the one where the two disagreed.
        let duringHold = cachedLocations ?? Self.locations(from: Self.withCommonToolPaths(ProcessInfo.processInfo.environment))
        held = false
        lock.unlock()
        warm()
        return duringHold
    }

    var isHeld: Bool { lock.lock(); defer { lock.unlock() }; return held }

    /// Freshness and cached inventory filtering may read an already resolved environment, but must not
    /// start a login shell. Secret values are used only in memory and digested by the benchmark.
    var environmentWithoutResolving: [String: String] {
        lock.withLock { cached ?? Self.withCommonToolPaths(ProcessInfo.processInfo.environment) }
    }

    /// How many times this process has started the login shell.
    ///
    /// A seam for one assertion the hold could not otherwise make: that a held lookup spawns nothing. Timing
    /// alone does not prove it — the singleton is shared across a test run, and a lookup answered from
    /// `cachedLocations` is fast whether or not the hold is doing anything, so a mutation that removed the
    /// hold entirely survived. This counts the spawns.
    var shellSpawnCount: Int { lock.lock(); defer { lock.unlock() }; return spawns }
    nonisolated(unsafe) private var spawns = 0

    /// Environment merged from the login shell (`zsh -lic env`) over the process environment.
    var environment: [String: String] {
        lock.lock(); let hit = cached; let holding = held; lock.unlock()
        if let hit { return hit }
        // Held: the GUI's own environment, unrecorded. See `hold()`. `Self.withCommonToolPaths` is applied so a
        // caller that only wants to find a binary still can, and the answer is never cached — the shell will be
        // asked properly the moment the welcome is answered.
        if holding { return Self.withCommonToolPaths(ProcessInfo.processInfo.environment) }
        // The spawn happens with no lock held, so `locations` stays answerable throughout it.
        spawnLock.lock(); defer { spawnLock.unlock() }
        lock.lock(); let again = cached; lock.unlock()
        if let again { return again }
        var env = ProcessInfo.processInfo.environment
        // Whether the shell actually answered. A probe that timed out, or a shell that would not start, leaves
        // the GUI's own minimal environment — which is a legitimate thing to *use* for this launch and not a
        // thing to *keep*: written to the snapshot it would be indistinguishable from a real capture, and every
        // later launch would read a PATH with no Homebrew and no nvm in it and report every agent as missing.
        let shellAnswered: Bool
        lock.lock(); spawns += 1; lock.unlock()
        if let shellEnv = Self.readLoginShellEnvironment() {
            for (k, v) in shellEnv where !k.isEmpty { env[k] = v }
            shellAnswered = true
        } else {
            shellAnswered = false
        }
        env = Self.withCommonToolPaths(env)
        let fresh = Self.locations(from: env)
        lock.lock()
        cached = env
        // Only when nothing has answered yet. A refresh that lands mid-scan must not move the PATH under a
        // scan already using it; what it is for is the *next* launch, which reads it from disk.
        if cachedLocations == nil { cachedLocations = fresh }
        lock.unlock()
        if shellAnswered { Self.writeSnapshot(fresh) }
        return env
    }

    /// PATH and the `*_HOME` overrides, from disk when the shell and its rc files have not changed.
    var locations: Locations {
        lock.lock(); let hit = cachedLocations; lock.unlock()
        if let hit { return hit }
        // No `held` branch here, deliberately. The hold is enforced in one place — `environment`, the only
        // member that spawns — and a short-circuit here was indistinguishable from its absence: a mutation
        // that deleted it killed no test, while the same mutation on `environment` killed three. A held
        // launch reaches the snapshot read below (which spawns nothing) and then `environment`, which answers
        // from the process without starting a shell and without caching what it answered.
        if let disk = Self.readSnapshot(), disk.fingerprint == Self.fingerprint(), !disk.path.isEmpty {
            var adopted = disk
            lock.lock()
            if let already = cachedLocations { adopted = already } else { cachedLocations = disk }
            lock.unlock()
            // The full environment is still wanted — by the inventory's version probes and by every child
            // process — so start resolving it now rather than at the first call that needs it.
            warm()
            return adopted
        }
        return Self.locations(from: environment)
    }

    /// Starts resolving the full login environment in the background, once per process.
    ///
    /// Called at launch and whenever `locations` is answered from disk. It is a plain fire-and-forget: the
    /// value lands in `cached`, and any caller that gets there first simply waits on `spawnLock`.
    func warm() {
        lock.lock()
        let holding = held
        let already = refreshStarted || cached != nil
        // A held `warm()` is not "started": it did nothing, and `release()` calls this again.
        if !holding { refreshStarted = true }
        lock.unlock()
        guard !already, !holding else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = self.environment }
    }

    func value(for key: String) -> String? {
        // The three that decide where an agent's files are come from the cheap snapshot; everything else is a
        // question about the user's actual environment and is worth the shell.
        if Self.overrideKeys.contains(key) { return locations.overrides[key] }
        return environment[key]
    }

    var path: [String] { locations.path.split(separator: ":").map(String.init) }

    // MARK: - The disk snapshot

    private static var snapshotURL: URL { FS.cachesDirectory.appending(path: "login-env-v\(snapshotVersion).json") }

    /// `env` with the usual tool directories appended to PATH if they are not already on it. Applied to the
    /// shell's answer and to the process environment a held lookup gives back, so "which" behaves the same way
    /// in both.
    static func withCommonToolPaths(_ env: [String: String]) -> [String: String] {
        var env = env
        let extras = ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", FS.home.appending(path: ".local/bin").path, "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        var parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        for e in extras where !parts.contains(e) { parts.append(e) }
        env["PATH"] = parts.joined(separator: ":")
        return env
    }

    private static func locations(from env: [String: String]) -> Locations {
        var overrides: [String: String] = [:]
        for k in overrideKeys { if let v = env[k], !v.isEmpty { overrides[k] = v } }
        return Locations(path: env["PATH"] ?? "", overrides: overrides, fingerprint: fingerprint(), capturedAt: Date())
    }

    private static func readSnapshot() -> Locations? {
        guard let d = try? Data(contentsOf: snapshotURL) else { return nil }
        return try? JSONDecoder().decode(Locations.self, from: d)
    }

    private static func writeSnapshot(_ l: Locations) {
        guard let d = try? JSONEncoder().encode(l) else { return }
        try? FileManager.default.createDirectory(at: snapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: snapshotURL, options: [.atomic])
    }

    /// The shell, and the size and modification time of every file that shell reads on the way to a prompt.
    ///
    /// Not the *contents*: this runs before anything else and a hash of eleven files is work for no gain — a
    /// touched rc file that changed nothing costs one extra spawn, which is the safe direction to be wrong in.
    /// Files that do not exist contribute their absence, so creating a `~/.zshrc` invalidates the snapshot.
    static func fingerprint(home: URL = FS.home) -> String {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let files = ["/etc/zshenv", "/etc/zprofile", "/etc/zshrc", "/etc/zlogin", "/etc/profile"].map { URL(fileURLWithPath: $0) }
            + [".zshenv", ".zprofile", ".zshrc", ".zlogin", ".profile", ".bash_profile", ".bashrc", ".config/fish/config.fish"].map { home.appending(path: $0) }
        var parts = [shell]
        for f in files {
            // The file the link leads to. `attributesOfItem` describes a symlink itself — its own size and
            // modification time — so a `~/.zshrc` linked into a dotfiles repository (stow, dotbot, `ln -s`) kept
            // one fingerprint however often its real file was edited, and the snapshot of the PATH and the
            // `*_HOME` overrides taken before the edit went on being trusted. The target's path is part of the
            // fingerprint too, so a link pointed at another file with the same size and date is a change.
            let isLink = FS.isSymlink(f)
            let target = isLink ? AtomicWriter.resolvingSymlinks(f) : f
            let attrs = try? FileManager.default.attributesOfItem(atPath: target.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
            let mod = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? -1
            // Only a link adds its target to the text, so the fingerprint of every other file — `/etc/zshrc`
            // included, whose directory is itself a link — reads as it always did and no snapshot is discarded
            // for a file that did not change.
            parts.append("\(f.lastPathComponent):\(isLink ? "\(target.path):" : "")\(size):\(Int(mod))")
        }
        return parts.joined(separator: "|")
    }

    /// Finds an executable on the login PATH.
    /// A program, never a folder: `isExecutableFile` is true for any directory it may search, so `which("")`
    /// answered `/opt/homebrew/bin` and an MCP entry with `"command": ""` read as found, was not flagged, and was
    /// benched by executing a directory.
    func which(_ name: String) -> String? {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        if name.hasPrefix("/") || name.hasPrefix("~") || name.hasPrefix(".") {
            let p = FS.expandTilde(name)
            return Self.isProgram(p) ? p : nil
        }
        for dir in path {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if Self.isProgram(candidate) { return candidate }
        }
        return nil
    }

    static func isProgram(_ path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path) && !FS.isDirectory(URL(fileURLWithPath: path))
    }

    private static func readLoginShellEnvironment() -> [String: String]? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        return readLoginShellEnvironment(shell: shell)
    }

    static func readLoginShellEnvironment(shell: String, timeout: TimeInterval = 6, drainTimeout: TimeInterval = 3) -> [String: String]? {
        let marker = "__HERDWAY_ENV_BEGIN__"
        let endMarker = "__HERDWAY_ENV_END__"
        let name = URL(fileURLWithPath: shell).lastPathComponent.lowercased()
        let effectiveShell: String
        let arguments: [String]
        switch name {
        case "fish":
            effectiveShell = shell
            arguments = ["-l", "-c", "printf '\(marker)'; and env -0; and printf '\(endMarker)\\0'"]
        case "tcsh", "csh":
            // tcsh rejects `-l` combined with `-c`; fall back to macOS's standard zsh login shell.
            effectiveShell = "/bin/zsh"
            arguments = ["-l", "-i", "-c", "printf '\(marker)' && env -0 && printf '\(endMarker)\\0'"]
        default:
            effectiveShell = shell
            // -l login (profile), -i interactive (rc files where nvm lives). The end marker proves
            // `env -0` finished even if an rc-file helper keeps the output pipe open after the shell exits.
            arguments = ["-l", "-i", "-c", "printf '\(marker)' && env -0 && printf '\(endMarker)\\0'"]
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: effectiveShell)
        proc.arguments = arguments
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["TERM"] = "dumb"
        proc.environment = env
        // Drained with a non-blocking PipeDrain rather than `availableData`: a failed launch or a
        // helper child holding stdout open after timeout must still close pipe ends and balance the
        // DispatchGroup so deallocation never traps.
        let drain = Shell.PipeDrain(out.fileHandleForReading)
        let collector = Shell.OutputCollector()
        let group = DispatchGroup()
        let finished = Shell.OnceFlag()
        defer {
            out.fileHandleForReading.readabilityHandler = nil
            drain.close()
            try? out.fileHandleForReading.close()
            try? out.fileHandleForWriting.close()
            if finished.claim() { group.leave() }
        }
        group.enter()
        out.fileHandleForReading.readabilityHandler = { h in
            switch drain.read() {
            case .data(let d): collector.append(d, isErr: false)
            case .wouldBlock: break
            case .ended:
                h.readabilityHandler = nil
                if finished.claim() { group.leave() }
            }
        }
        do { try proc.run() } catch { return nil }
        try? out.fileHandleForWriting.close()
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while proc.isRunning && Date() < deadline && !collector.outputLimitExceeded { Thread.sleep(forTimeInterval: 0.05) }
        if proc.isRunning {
            // An interactive shell ignores SIGTERM, so `terminate()` alone left `waitUntilExit` blocked for as
            // long as a stuck rc file took — with the lock held, and every scan queued behind it.
            Shell.terminateProcessTree(rootPID: proc.processIdentifier, process: proc, grace: 1)
        }
        proc.waitUntilExit()
        _ = group.wait(timeout: .now() + max(0.05, drainTimeout))
        guard !collector.outputLimitExceeded else { return nil }
        return parseEnvironment(collector.out, marker: marker, endMarker: endMarker)
    }

    /// `env -0` after `marker`, from everything the shell printed.
    ///
    /// Decoded leniently. A strict UTF-8 decode of the whole output returned nil for one Latin-1 byte anywhere in
    /// it — a MOTD an rc file prints, one exported value — and Herdway fell back to the GUI's PATH, called every
    /// agent and server command missing, and tried again on every launch.
    static func parseEnvironment(_ data: Data, marker: String, endMarker: String? = nil) -> [String: String]? {
        let complete: Data
        if let endMarker {
            let boundary = Data(("\0" + endMarker + "\0").utf8)
            guard let start = data.range(of: Data(marker.utf8)),
                  let end = data.range(of: boundary, in: start.upperBound..<data.endIndex) else { return nil }
            complete = Data(data[..<(end.lowerBound + 1)])
        } else {
            complete = data
        }
        let text = String(decoding: complete, as: UTF8.self)
        guard let r = text.range(of: marker) else { return nil }
        var result: [String: String] = [:]
        for entry in text[r.upperBound...].split(separator: "\0") {
            if let eq = entry.firstIndex(of: "=") {
                result[String(entry[..<eq])] = String(entry[entry.index(after: eq)...])
            }
        }
        return result.isEmpty ? nil : result
    }
}
