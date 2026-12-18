import Foundation

// MARK: - Herdway's own crashes, as macOS wrote them down
//
// Herdway sends nothing anywhere, so when it crashes on someone else's Mac the only record is the report macOS
// writes to `~/Library/Logs/DiagnosticReports` — and, once the system has processed it, moves to `Retired/`
// beside it. A tester who says "it quit when I opened Sessions" has that file and does not know it. The
// diagnostic report summarises the newest one: when, which build, the exception, and the faulting thread's top
// frames, which with the dSYM `tools/make_dmg.sh` keeps for that build are enough to name the line.
//
// The format is the `.ips` one macOS has written since 12: a one-line JSON header (app name, version, build,
// timestamp, the binary's slice UUID), a newline, then a JSON body with `exception`, `termination`, `asi`,
// `faultingThread`, `threads[].frames[]` and `usedImages[]`. A report this reader cannot parse is skipped rather
// than guessed at.

/// One crash of Herdway, summarised for a problem report.
struct CrashSummary: Sendable, Equatable {
    /// The report's file name, e.g. `Herdway-2026-09-15-141257.ips`, so it can be found again.
    var file: String
    var date: Date?
    /// "1.0.0 (40)", from the report's own header rather than from the running copy, which may be newer.
    var appVersion: String?
    /// The UUID of the binary slice that crashed; the dSYM whose UUID matches is the one that symbolicates it.
    var sliceUUID: String?
    /// "EXC_BREAKPOINT (SIGTRAP)".
    var exception: String?
    /// What the runtime said, when it said something: "Swift runtime failure: arithmetic overflow", an
    /// application-specific message, or the termination indicator.
    var reason: String?
    /// The faulting thread's top frames, innermost first: "Herdway +0x861598 TokenEstimator.imageTokens (TokenEstimator.swift:94)".
    var frames: [String]
}

enum CrashReports {
    /// Where macOS keeps this user's crash reports, newest first when listed.
    static func directories(home: URL = FS.home) -> [URL] {
        let root = home.appending(path: "Library/Logs/DiagnosticReports")
        return [root, root.appending(path: "Retired")]
    }

    /// The newest reports of Herdway's own crashes from the last `days` days, newest first.
    ///
    /// Test hosts are Herdway too — the suite runs inside the app — so a developer's machine has reports from
    /// test runs among them; each says where it ran from in `frames`, and a tester's Mac has none.
    static func recent(limit: Int = 3, days: Double = 30, now: Date = Date(), home: URL = FS.home) -> [CrashSummary] {
        scan(limit: limit, days: days, now: now, home: home).summaries
    }

    /// The newest `limit` reports that parse, and the names of any newer ones that did not — parsed before they are
    /// counted, so an unreadable newest report cannot hide the readable ones behind it and leave the diagnostic
    /// report saying no crash was recorded.
    static func scan(limit: Int = 3, days: Double = 30, now: Date = Date(), home: URL = FS.home) -> (summaries: [CrashSummary], unreadable: [String]) {
        // FileManager rather than `GuardedIO`: `~/Library/Logs` is not a folder macOS holds a read on, and a read
        // through the guarded path is counted in the scan's own report, which Settings ▸ Diagnostics prints as
        // what the last scan cost.
        let cutoff = now.addingTimeInterval(-days * 86_400)
        let fm = FileManager.default
        var candidates: [(url: URL, modified: Date)] = []
        for dir in directories(home: home) {
            let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])) ?? []
            for url in urls where isHerdwayReport(url.lastPathComponent) {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
                // Crash reports are tens of kilobytes; one that is not is not one this reader was written for.
                guard values?.isRegularFile == true, let modified = values?.contentModificationDate, modified >= cutoff, (values?.fileSize ?? 0) <= 4_000_000 else { continue }
                candidates.append((url, modified))
            }
        }
        var summaries: [CrashSummary] = [], unreadable: [String] = []
        for entry in candidates.sorted(by: { $0.modified > $1.modified }) {
            guard summaries.count < limit else { break }
            if let data = try? Data(contentsOf: entry.url), let s = parse(String(decoding: data, as: UTF8.self), file: entry.url.lastPathComponent) {
                summaries.append(s)
            } else {
                unreadable.append(entry.url.lastPathComponent)
            }
        }
        return (summaries, unreadable)
    }

    /// `Herdway-2026-09-15-141257.ips`, and the `.000`-suffixed second report macOS writes for the same second.
    /// Not the plain-text `.crash` macOS wrote before 12: Herdway needs 15, which never writes one.
    static func isHerdwayReport(_ name: String) -> Bool {
        name.hasPrefix("Herdway-") && name.hasSuffix(".ips")
    }

    /// Reads one `.ips` report. Nil when it is not the two-part JSON macOS writes.
    static func parse(_ text: String, file: String, frameLimit: Int = 8) -> CrashSummary? {
        guard let newline = text.firstIndex(of: "\n"),
              let header = json(text[..<newline]),
              let body = json(text[text.index(after: newline)...]) else { return nil }
        var out = CrashSummary(file: file, frames: [])
        if let stamp = header["timestamp"] as? String { out.date = timestampFormatter.date(from: stamp) }
        if let version = header["app_version"] as? String {
            out.appVersion = (header["build_version"] as? String).map { "\(version) (\($0))" } ?? version
        }
        out.sliceUUID = header["slice_uuid"] as? String
        if let exception = body["exception"] as? [String: Any], let type = exception["type"] as? String {
            out.exception = (exception["signal"] as? String).map { "\(type) (\($0))" } ?? type
        }
        let images = body["usedImages"] as? [[String: Any]] ?? []
        let threads = body["threads"] as? [[String: Any]] ?? []
        let faulting = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
            ?? threads.first { ($0["triggered"] as? Bool) == true }
        let frames = faulting?["frames"] as? [[String: Any]] ?? []
        // A Swift trap names itself in the first frame's symbol ("Swift runtime failure: arithmetic overflow"),
        // which says more than "Trace/BPT trap: 5" does; an application-specific message says more than either.
        let runtimeFailure = frames.first.flatMap { $0["symbol"] as? String }.flatMap { $0.hasPrefix("Swift runtime failure") ? $0 : nil }
        let asi = (body["asi"] as? [String: Any]).flatMap { dict in dict.values.compactMap { $0 as? [String] }.first?.first }
        let indicator = (body["termination"] as? [String: Any])?["indicator"] as? String
        out.reason = runtimeFailure ?? asi ?? indicator
        out.frames = frames.prefix(frameLimit).map { frame(for: $0, images: images) }
        return out
    }

    private static func frame(for frame: [String: Any], images: [[String: Any]]) -> String {
        let image = (frame["imageIndex"] as? Int).flatMap { images.indices.contains($0) ? images[$0]["name"] as? String : nil } ?? "?"
        let offset = (frame["imageOffset"] as? Int).map { "+0x" + String($0, radix: 16) } ?? ""
        var line = "\(image) \(offset)"
        if let symbol = frame["symbol"] as? String {
            line += " " + symbol
            if let file = frame["sourceFile"] as? String, let number = frame["sourceLine"] as? Int, !file.hasPrefix("/<") {
                line += " (\(file):\(number))"
            }
        }
        return line
    }

    private static func json(_ text: Substring) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// "2026-09-15 14:12:57.00 -0400", the header's own spelling.
    private static let timestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SS Z"
        return f
    }()
}
