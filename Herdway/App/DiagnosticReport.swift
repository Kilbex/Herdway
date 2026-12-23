import Foundation
import Darwin

// MARK: - A problem report a tester can send
//
// Herdway has no telemetry, so what a developer learns about a problem on someone else's Mac is what that person
// writes down — usually "the numbers look wrong" or "it quit". What would make that actionable is scattered over
// About, Settings ▸ Diagnostics, the Agents section and a crash report in `~/Library/Logs`, and a person who did
// not build the app finds none of it. This gathers it into one plain text: the build, the Mac, the agents and the
// versions they were checked against, what the last scan cost step by step, what it could not read, what the
// Doctor found (by kind, not by name), and the newest crash of Herdway that macOS recorded.
//
// It is shown before it is copied, so the person sending it reads exactly what they send. It holds counts and
// versions, not the contents of any file; the few paths it names (files a scan could not read) are shortened to
// `~` and are the reason it is shown first.

/// What the report prints, gathered once so the text is a pure function of it.
struct DiagnosticReportInput: Sendable {
    struct Agent: Sendable, Hashable {
        var name: String
        var version: String?
        var installed: Bool
        var sessions: Int
        /// "2.1.257", the build its readers were verified on, when Herdway has checked one.
        var verifiedOn: String?
    }

    var generatedAt = Date()
    var appVersion = "?"
    var build = "?"
    var revision: String?
    var location = ""
    var signature = ""
    /// Whether this copy can ask for a newer build, and of which server. Printed by its host alone: see
    /// `UpdateCheckCopy.reportLine`.
    var updateFeed: UpdateFeedAddress = .notConfigured
    var system = ""
    var hardware = ""
    var agents: [Agent] = []
    var inventory: [(label: String, count: Int)] = []
    var sessionRecords = 0
    var topLevelSessions = 0
    /// Agents whose own index could not be read on the last scan, with what is missing as a result. First in
    /// the report after the header, because it is the one line that changes how every number under it reads —
    /// and the report is what a person sends when a number looks wrong.
    var degradedStores: [String] = []
    /// Counts from the rotating re-read of restored session records.
    var sessionAudit: String?
    /// How the last seven days' turns ended, by kind, and the commands worth a look over 60 days (RECORD_PLAN §3 rule 4:
    /// counts by kind only — never a command line, a sentence or a recap).
    var interruptions: String?
    var commandsWorthALook: String?
    /// The files the agents' edit tools changed over 60 days, and what git says is uncommitted now (HANDOFF_PLAN §4):
    /// counts only, never a path.
    var filesChanged: String?
    var editsUncommitted: String?
    /// Claude Code's own statistics beside Herdway's indexed count, dated (T95).
    var claudeStats: String?
    /// Each agent database whose latest noteworthy read did not go the ordinary way — answered only on a later
    /// attempt, read another way, missing a column, or not read — with when. A read rescued by a fallback
    /// changes nothing on screen, so this is the one place it is written down; Q21 had to be reconstructed
    /// from a stray `ls` because nothing was. See `SQLite.Journal`.
    var databaseReads: [String] = []
    var indexedAt: Date?
    var historyDays = 90
    var folders: [(folder: String, state: String)] = []
    var lastScan: Date?
    var phases: [(label: String, value: String)] = []
    var io = ScanIOReport()
    var findingsBySeverity: [(severity: String, count: Int)] = []
    var findingKinds: [(kind: String, count: Int)] = []
    var benchMeasured = 0
    var benchFailed: [String] = []
    /// Results that say what the bench cannot do (`MCPBenchResult.isBenchLimit`): a login it cannot give, a transport
    /// it has no client for, more tools than it reads. The Doctor says nothing about these servers, so the report
    /// does not count them as failed either.
    var benchBeyond: [String] = []
    var settings: [(label: String, value: String)] = []
    var footprintMB: Double = 0
    /// Whether an action's error is on screen. Not its text: that is the action's label — "Disable acme-github for
    /// Claude" — followed by the system's message, which quotes paths.
    var lastError = false
    var crashes: [CrashSummary] = []
    /// Crash reports from the window that could not be read, so a report that says "none" means none.
    var unreadableCrashReports: [String] = []
}

enum DiagnosticReport {
    /// The report as text. Every section is present on every machine — "none" is said, not left out — so two
    /// reports can be read side by side.
    static func render(_ r: DiagnosticReportInput) -> String {
        var out: [String] = []
        func line(_ label: String, _ value: String) {
            out.append(label.padding(toLength: 12, withPad: " ", startingAt: 0) + value)
        }
        out.append("Herdway diagnostic report · \(stamp(r.generatedAt))")
        out.append("Nothing here was sent anywhere. Paths in your home folder are shortened to ~; read it before you share it.")
        out.append("")
        line("App", "Herdway \(r.appVersion) (build \(r.build))" + (r.revision.map { " · source \($0)" } ?? ""))
        line("Signed", r.signature)
        line("Running", r.location)
        line("Updates", UpdateCheckCopy.reportLine(r.updateFeed))
        line("macOS", r.system)
        line("Mac", r.hardware)
        out.append("")
        out.append("Agents")
        if r.agents.contains(where: \.installed) {
            for a in r.agents where a.installed {
                var s = "  \(a.name) " + (a.version ?? "version unknown") + " · \(Format.count(a.sessions, "session"))"
                if let v = a.verifiedOn { s += " · readers checked on \(v)" }
                out.append(s)
            }
        } else {
            out.append("  none found")
        }
        let missing = r.agents.filter { !$0.installed }.map(\.name)
        if !missing.isEmpty { out.append("  not installed: " + missing.joined(separator: ", ")) }
        out.append("")
        line("Inventory", r.inventory.map { "\($0.count) \($0.label)" }.joined(separator: " · "))
        line("Sessions", "\(r.sessionRecords) records, \(r.topLevelSessions) top-level · window \(r.historyDays) d · indexed \(r.indexedAt.map(stamp) ?? "never")")
        for note in r.degradedStores { out.append("  ! " + note) }
        line("Cache audit", r.sessionAudit ?? "no cached record re-read yet")
        if let i = r.interruptions { out.append("Interruptions (7 days)  " + i) }
        if let c = r.commandsWorthALook { out.append("Commands worth a look (60 days)  " + c) }
        if let f = r.filesChanged { out.append("Files changed (\(EditFacts.reportDays) days)  " + f) }
        if let u = r.editsUncommitted { out.append("Edits uncommitted now  " + u) }
        if let s = r.claudeStats { line("Claude Code", s) }
        line("Databases", r.databaseReads.isEmpty ? "every read went the ordinary way since launch" : "reads that did not go the ordinary way, latest per file:")
        for note in r.databaseReads { out.append("  · " + note) }
        line("Folders", r.folders.isEmpty ? "not checked yet" : r.folders.map { "\($0.folder) \($0.state)" }.joined(separator: " · "))
        out.append("")
        out.append("Last scan " + (r.lastScan.map(stamp) ?? "has not finished"))
        let phaseColumn = max(24, (r.phases.map(\.label.count).max() ?? 0) + 2)
        for p in r.phases {
            let pad = String(repeating: " ", count: max(2, phaseColumn - p.label.count))
            out.append("  " + p.label + pad + p.value)
        }
        out.append(String(format: "  reads: %d in %.2f s · %d timed out · %d not read", r.io.operations, r.io.totalSeconds, r.io.timeouts, r.io.unreadable.count))
        for a in r.io.unreadable.prefix(5) {
            out.append("    " + shortenHome(a.path) + " — " + shortenHome(a.outcome.explanation ?? "not read"))
        }
        if r.io.unreadable.count > 5 { out.append("    … and \(r.io.unreadable.count - 5) more") }
        out.append("")
        let total = r.findingsBySeverity.reduce(0) { $0 + $1.count }
        line("Doctor", total == 0 ? "no findings" : Format.count(total, "finding") + " · " + r.findingsBySeverity.map { "\($0.count) \($0.severity)" }.joined(separator: " · "))
        if !r.findingKinds.isEmpty {
            out.append("  " + r.findingKinds.map { "\($0.kind) ×\($0.count)" }.joined(separator: ", "))
        }
        line("MCP bench", "\(r.benchMeasured) measured · \(r.benchFailed.count) failed"
             + (r.benchBeyond.isEmpty ? "" : " · \(r.benchBeyond.count) beyond what the bench can measure"))
        for e in r.benchFailed.prefix(5) { out.append("  " + e) }
        for e in r.benchBeyond.prefix(5) { out.append("  beyond the bench: " + e) }
        line("Settings", r.settings.map { "\($0.label) \($0.value)" }.joined(separator: " · "))
        line("Memory", String(format: "%.0f MB", r.footprintMB))
        if r.lastError { line("Last error", "an action failed; its message is on screen in Herdway and not copied here") }
        out.append("")
        if r.crashes.isEmpty && r.unreadableCrashReports.isEmpty {
            out.append("Crashes     none recorded by macOS in the last 30 days")
        } else {
            out.append("Crashes (newest first, as macOS recorded them)")
            for c in r.crashes {
                out.append("  \(c.file) · \(c.date.map(stamp) ?? "undated") · Herdway \(c.appVersion ?? "?")")
                // A trap's message can quote a path or a value, so these go through the same shortening as the
                // scan's own lines. The frames are Herdway's and the system's symbols.
                if let e = c.exception { out.append("    \(e)" + (c.reason.map { " · \(shortenHome($0))" } ?? "")) }
                if let u = c.sliceUUID { out.append("    binary \(u)") }
                for f in c.frames { out.append("    " + shortenHome(f)) }
            }
            if !r.unreadableCrashReports.isEmpty {
                out.append("  could not be read: " + r.unreadableCrashReports.joined(separator: ", "))
            }
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// Every mention of the home folder shortened to `~`, wherever it sits in the text. `FS.abbreviate` shortens a
    /// path that starts with it; an error message quotes the path in the middle of a sentence.
    ///
    /// Only where the home folder is a whole path: `/Users/someone` inside `/Users/someoneelse/x` is another
    /// user's folder, and a plain string replacement turned it into `~else/x`.
    /// The login item's state in one word, for the settings line.
    static func loginItemWord(_ state: LoginItem.State) -> String {
        switch state {
        case .on: "on"
        case .off: "off"
        case .requiresApproval: "awaiting approval"
        case .unavailable: "unavailable"
        }
    }

    static func shortenHome(_ text: String, home: String = FS.home.path) -> String {
        guard !home.isEmpty, home != "/" else { return text }
        // A "." ends the path when no name character follows it: "cannot read /Users/ana." is the home folder and a
        // full stop, where "/Users/ana.smith" is another user's folder and is left alone. The full stop was in the
        // excluded set with the rest of a name, so a sentence ending on the path kept the user's name in a report
        // that is written to be passed on.
        let pattern = NSRegularExpression.escapedPattern(for: home) + #"(?=/|$|[^A-Za-z0-9._\-]|\.(?![A-Za-z0-9_\-]))"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        return re.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "~")
    }

    /// What kind of failure a bench recorded, without its text.
    ///
    /// The text is the server's own: its stderr tail, a JSON-RPC message, the first bytes of an HTTP error body, a
    /// URL error that quotes the URL — `Cannot find module '/Users/ana/work/acme-payroll/mcp/index.js'`, or an
    /// endpoint with `?api_key=` in it. The report promises counts and not contents, so it names the kind: which is
    /// what tells the person reading it where to look, and the full text stays in the MCP inspector.
    static func benchFailureKind(_ error: String) -> String {
        func first(_ pattern: String) -> String? {
            guard let r = error.range(of: pattern, options: .regularExpression) else { return nil }
            return String(error[r])
        }
        if let s = first(#"^server (exited with status -?\d+|killed by signal \d+)"#) { return s }
        if let s = first(#"^timed out after \d+ s waiting for [A-Za-z/_]+"#) { return s }
        if error.hasPrefix("command not found") { return "command not found" }
        if let s = first(#"^authentication required \(HTTP \d+\)"#) { return s }
        if let s = first(#"^HTTP request rejected \(HTTP \d+\)"#) { return s }
        if let s = first(#"^HTTP \d+"#) { return s }
        if let code = first(#"(?<=\(code )-?\d+(?=\)$)"#) { return "JSON-RPC error \(code)" }
        if error.contains("NSURLErrorDomain"), let code = first(#"(?<=Code=)-?\d+"#) { return "network error \(code)" }
        let fixed = ["server stopped", "no HTTP response", "invalid JSON-RPC response", "invalid URL", "no command configured"]
        if let s = fixed.first(where: { error.hasPrefix($0) }) { return s }
        if error.hasPrefix("no response for request") { return "no response" }
        if error.hasPrefix("transport ") { return "transport not supported by the bench" }
        if let s = first(#"^tools/list limit reached \(\d+ (pages|tools)\)"#) { return s }
        return error.isEmpty ? "failed, no message" : "failed (other)"
    }

    /// The kind a finding id names: up to two leading dotted parts that are plain lowercase words.
    /// `mcp.secret.claude|user|github.KEY` is `mcp.secret`, which says what was found without saying where.
    ///
    /// Words only, not simply the first two parts: `stray.<path>` and `quota.<window>` put the path or the name
    /// second, and `stray./Users/you/project/notes.tmp` split at its dots is `stray./Users/you/project/notes`.
    static func kind(ofFindingID id: String) -> String {
        let words = id.split(separator: ".", omittingEmptySubsequences: false)
            .prefix { !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isLowercase } }
            .prefix(2)
        return words.isEmpty ? "other" : words.joined(separator: ".")
    }

    /// `SQLite.Journal`'s entries as report lines: the file, shortened to `~` like every other path the report
    /// names, then when, then what happened — "~/.codex/state_5.sqlite · 2026-09-20 03:05:46 -0400: read as its
    /// main file alone: …".
    static func databaseReads(_ entries: [(path: String, entry: SQLite.Journal.Entry)], home: String = FS.home.path) -> [String] {
        entries.map { shortenHome($0.path, home: home) + " · " + stamp($0.entry.at) + ": " + shortenHome($0.entry.note, home: home) }
    }

    private static func stamp(_ d: Date) -> String { stampFormatter.string(from: d) }
    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return f
    }()
}

/// The Mac itself, in the words a report needs.
enum SystemDescription {
    /// "macOS 27.0 (26A5388g)".
    static var system: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let number = v.patchVersion == 0 ? "\(v.majorVersion).\(v.minorVersion)" : "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        return "macOS \(number)" + (sysctlString("kern.osversion").map { " (\($0))" } ?? "")
    }

    /// "Mac16,5 · Apple silicon · 48 GB · 16 cores", with Rosetta named when the process runs under it.
    static var hardware: String {
        var parts: [String] = []
        if let model = sysctlString("hw.model") { parts.append(model) }
        #if arch(arm64)
        parts.append("Apple silicon")
        #else
        parts.append(isTranslated ? "Apple silicon, under Rosetta" : "Intel")
        #endif
        parts.append("\(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GB")
        parts.append("\(ProcessInfo.processInfo.activeProcessorCount) cores")
        return parts.joined(separator: " · ")
    }

    private static var isTranslated: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let s = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return s.isEmpty ? nil : s
    }
}

/// Where this copy of Herdway is running from, which decides whether it survives the disk image being ejected.
enum InstallLocation: Equatable, Sendable {
    case applications
    /// Opened straight from the mounted DMG.
    case diskImage
    /// Opened from where it was downloaded or unpacked, still carrying the quarantine flag: macOS runs a copy from
    /// a random read-only folder (App Translocation), and that copy is gone on the next launch.
    case translocated
    case elsewhere(String)

    /// `readOnlyVolume` is whether the volume the bundle is on is read-only, which a mounted DMG is and a second disk
    /// is not: `/Volumes/SSD/Applications/Herdway.app` is an installed copy, and calling it the disk image put
    /// "Running a temporary copy" in its sidebar on every launch with no way to clear it.
    static func classify(_ bundlePath: String, readOnlyVolume: Bool) -> InstallLocation {
        if bundlePath.contains("/AppTranslocation/") { return .translocated }
        if bundlePath.hasPrefix("/Applications/") || bundlePath.contains("/Applications/") { return .applications }
        if bundlePath.hasPrefix("/Volumes/"), readOnlyVolume { return .diskImage }
        return .elsewhere(bundlePath)
    }

    static let current: InstallLocation = {
        let url = Bundle.main.bundleURL
        let readOnly = (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        return classify(url.path, readOnlyVolume: readOnly)
    }()

    /// True when the copy running now is not one a person can open again next time.
    var isTemporary: Bool { self == .diskImage || self == .translocated }

    var description: String {
        switch self {
        case .applications: "Applications"
        case .diskImage: "the disk image (not copied to Applications)"
        case .translocated: "a temporary copy macOS made because the app was not moved to Applications"
        case .elsewhere(let path): FS.abbreviate(path)
        }
    }
}

extension AppModel {
    /// The report's input from what the model holds now, plus the crash reports read by the caller off the main
    /// actor. Counts and versions only; `DiagnosticReport.render` decides the words.
    func diagnosticReportInput(crashes: [CrashSummary], unreadableCrashReports: [String] = []) -> DiagnosticReportInput {
        var r = DiagnosticReportInput()
        let stamp = BuildStamp.current
        r.appVersion = stamp.version
        r.build = stamp.buildText
        r.revision = stamp.revision
        r.location = InstallLocation.current.description
        r.signature = codeSignature?.label ?? "Checking…"
        r.updateFeed = UpdateFeedAddress.current
        r.system = SystemDescription.system
        r.hardware = SystemDescription.hardware
        r.agents = AgentKind.allCases.map { kind in
            let status = inventory.agents.first { $0.kind == kind }
            return .init(name: kind.displayName, version: status?.version, installed: status?.isInstalled ?? false,
                         sessions: tally(for: kind).topLevel, verifiedOn: VerifiedVersions.entry(for: kind, cliPath: status?.cliPath)?.version)
        }
        r.inventory = InventoryTab.allCases.map { ($0.title.lowercased(), inventoryCount($0)) } + [("projects", inventory.projects.count)]
        r.sessionRecords = sessions.sessions.count
        r.topLevelSessions = sessions.sessions.filter { !$0.isChild }.count
        r.degradedStores = AgentKind.allCases.sorted { $0.rawValue < $1.rawValue }
            .compactMap { sessions.coverage[$0].flatMap { c in c.storeUnreadable || c.storeWindowMismatch == true || c.sourceListingIncomplete == true || c.sourceReadIncomplete == true ? c.note : nil } }
        r.sessionAudit = SessionAudit.reportLine(coverage: sessions.coverage, ledger: sessions.audit)
        r.interruptions = RecordCopy.reportInterruptions(recordedFacts.week)
        r.commandsWorthALook = RecordCopy.reportCommands(recordedFacts.commandsByKind)
        r.filesChanged = HandoffCopy.reportChanged(editFacts)
        r.editsUncommitted = HandoffCopy.reportUncommitted(editFacts)
        r.claudeStats = ClaudeStats.read().map {
            $0.reportLine(indexed: sessions.sessions.filter { $0.agent == .claude && !$0.isChild }.count, days: sessions.requestedHistoryDays)
        }
        r.databaseReads = DiagnosticReport.databaseReads(SQLite.journal.all)
        r.indexedAt = sessions.indexedAt
        r.historyDays = preferences.sessionHistoryDays
        r.folders = ProtectedFolder.allCases.map { ($0.displayName, (folderAccess[$0] ?? .notProbed).label) }
        r.lastScan = lastRefresh
        r.phases = ScanPhase.allCases.compactMap { p in
            guard let e = phases[p] else { return nil }
            let value: String
            switch e.state {
            case .pending: value = "did not run"
            case .running: value = "still running"
            case .done(let s): value = String(format: "%.2f s", s)
            case .skipped(let why): value = "skipped: \(why)"
            }
            return (p.label, value)
        }
        r.io = scanIO
        r.findingsBySeverity = FindingSeverity.allCases.reversed().compactMap { sev in
            let n = findings.filter { $0.severity == sev }.count
            return n == 0 ? nil : (sev.label.lowercased(), n)
        }
        r.findingKinds = Dictionary(grouping: findings.map { DiagnosticReport.kind(ofFindingID: $0.id) }, by: { $0 })
            .map { ($0.key, $0.value.count) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        // The servers configured now, as the Overview's "measured" counts them (`measuredServerCount`): `BenchStore` keeps
        // every result it has saved, for a server since removed, one since disabled and a worktree's that is gone, and a
        // report that counted them said "12 measured" beside a tile that said 3.
        let benched = CapabilityResolver.currentBenchEvidence(in: inventory, bench: benchResults).values.map(\.result)
        r.benchMeasured = benched.filter(\.ok).count
        r.benchFailed = benched.filter { !$0.ok && !$0.isBenchLimit }.map { DiagnosticReport.benchFailureKind($0.error ?? "") }.sorted()
        r.benchBeyond = benched.filter(\.isBenchLimit).map { DiagnosticReport.benchFailureKind($0.error ?? "") }.sorted()
        r.settings = [("history", "\(preferences.sessionHistoryDays) d"),
                      ("auto-bench", Self.mayBenchOnItsOwn(preferences) ? "on" : "off"),
                      ("auto-rescan", preferences.autoRefreshOnFileChange ? "on" : "off"),
                      ("menu bar", "on · \(preferences.menuBarStyle.rawValue)"),
                      ("quota notices", preferences.notifyQuota ? "on · macOS \(noticeAuthorization.rawValue)" : "off"),
                      ("live notices", "waiting \(preferences.notifyLiveWaiting ? "on" : "off") · finished "
                        + (preferences.notifyLiveFinished ? "on at \(preferences.liveFinishedMinutes) min" : "off")),
                      ("login item", DiagnosticReport.loginItemWord(loginItemState)),
                      ("Claude window", Format.tokens(preferences.claudeContextWindow))]
        r.footprintMB = Double(Memory.physicalFootprint()) / 1e6
        r.lastError = lastError != nil
        r.crashes = crashes
        r.unreadableCrashReports = unreadableCrashReports
        return r
    }
}
