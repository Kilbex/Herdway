import Foundation

/// The three words every count of findings uses — the sidebar, the Overview's status line, the menu bar, the sidebar pulse
/// and the Doctor's header — so no two surfaces count the same list differently.
///
/// The badge used to count every finding at medium severity or higher, and nothing could lower it except
/// editing files: the showcase persona carried 25 on every screen, and a count that never moves is a count
/// people learn to ignore (EXPERIENCE_PLAN E1, E2). Only *need you* is a badge.
enum FindingBucket: String, CaseIterable, Sendable {
    /// Unreviewed high or critical findings that offer a change or need a look.
    case needsYou
    /// Unreviewed medium and low findings that offer a change or need a look.
    case whenYouHaveTime
    /// Info-severity findings and those that only explain a limit, reviewed or not.
    case forAwareness

    var title: String {
        switch self {
        case .needsYou: HerdwayL10n.string("Need you")
        case .whenYouHaveTime: HerdwayL10n.string("When you have time")
        case .forAwareness: HerdwayL10n.string("For awareness")
        }
    }

    var symbol: String {
        switch self {
        case .needsYou: "hand.raised"
        case .whenYouHaveTime: "clock"
        case .forAwareness: "info.circle"
        }
    }

    var detail: String {
        switch self {
        case .needsYou: HerdwayL10n.string("High-priority findings you have not reviewed. This is the number on the badge.")
        case .whenYouHaveTime: HerdwayL10n.string("Medium and low findings you have not reviewed. Worth a look, not urgent.")
        case .forAwareness: HerdwayL10n.string("Observations that explain a limit or carry no action. They never count on the badge.")
        }
    }

    /// "6 need you", "1 needs you", "24 when you have time", "16 for awareness".
    func phrase(_ count: Int) -> String {
        switch self {
        case .needsYou:
            count == 1 ? HerdwayL10n.string("1 needs you") : HerdwayL10n.format("%lld need you", count)
        case .whenYouHaveTime:
            HerdwayL10n.format("%lld when you have time", count)
        case .forAwareness:
            HerdwayL10n.format("%lld for awareness", count)
        }
    }

    /// Which bucket a finding belongs to before any review is taken into account.
    static func of(_ finding: DoctorFinding) -> FindingBucket {
        if finding.severity == .info || finding.disposition == .information { return .forAwareness }
        return finding.severity >= .high ? .needsYou : .whenYouHaveTime
    }
}

/// A finding someone has looked at and chosen to leave as it is. Keyed by finding id.
///
/// Reviewing is not fixing: nothing on disk changes, and the finding stays listed under Reviewed. It stops
/// counting because the person has seen it, and it comes back by itself when the evidence changes — its
/// severity rises, or it disappears from a scan that read its sources and later reappears.
struct FindingReview: Codable, Hashable, Sendable {
    /// The severity the finding had when it was reviewed. A finding reported above it counts again.
    var severity: FindingSeverity
    var reviewedAt: Date
    /// Where the finding's evidence came from, so its disappearance is judged by whether *those* sources were read
    /// — the per-path, per-agent rule `FixVerification` holds a "fixed" claim to — and not by the whole scan.
    var agent: AgentKind? = nil
    var paths: [String]? = nil

    init(severity: FindingSeverity, reviewedAt: Date, agent: AgentKind? = nil, paths: [String]? = nil) {
        self.severity = severity; self.reviewedAt = reviewedAt; self.agent = agent; self.paths = paths
    }

    init(_ finding: DoctorFinding, at date: Date) {
        self.init(severity: finding.severity, reviewedAt: date, agent: finding.agent, paths: finding.paths)
    }

    /// An agent this build no longer knows — `gemini`, from before Antigravity took its place — reads as none, so one
    /// such review does not make the whole file undecodable and set every other review aside with it.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        severity = try c.decode(FindingSeverity.self, forKey: .severity)
        reviewedAt = try c.decode(Date.self, forKey: .reviewedAt)
        agent = (try? c.decodeIfPresent(AgentKind.self, forKey: .agent)) ?? nil
        paths = try c.decodeIfPresent([String].self, forKey: .paths)
    }
}

extension DoctorFinding {
    /// The ids of the "stopped with changed files uncommitted" cards (HANDOFF_PLAN T99): `<prefix><agent>.<session>`.
    static let uncommittedEditsPrefix = "changes.uncommitted."
    /// A skill's security card: `<prefix><skill id>`, always high, its paths the skill and each file with a high finding.
    static let skillSecurityPrefix = "skill.sec."
}

extension FindingReview {
    /// Whether this review still covers `finding`: it has not become more severe since — and, for a session that
    /// stopped with files uncommitted, it lists no file the review did not. That card was reviewed for the files it
    /// named then; one more uncommitted file from the same session is news, and brings it back.
    func covers(_ finding: DoctorFinding) -> Bool {
        guard finding.severity <= severity else { return false }
        if finding.id.hasPrefix(DoctorFinding.uncommittedEditsPrefix) { return Set(finding.paths).isSubset(of: paths ?? []) }
        // So does a skill's security card for the files it named. It is high however many there are, so a review of a
        // zero-width space in SKILL.md went on hiding a `curl … | sh` that a later update put in scripts/setup.sh. A
        // review saved before cards named files (the skill's folder alone) holds until `reconciled` gives it them.
        if finding.id.hasPrefix(DoctorFinding.skillSecurityPrefix), (paths?.count ?? 0) > 1 {
            return Set(finding.paths).isSubset(of: paths ?? [])
        }
        return true
    }
}

enum FindingReviews {
    /// Whether `finding` is covered by a review: one exists and the finding has not become more severe since.
    static func isReviewed(_ finding: DoctorFinding, in reviews: [String: FindingReview]) -> Bool {
        guard let review = reviews[finding.id] else { return false }
        return review.covers(finding)
    }

    /// The bucket a finding counts in, or nil once it is reviewed. Reviewed findings count nowhere; the
    /// Doctor lists them under Reviewed.
    static func bucket(_ finding: DoctorFinding, reviews: [String: FindingReview]) -> FindingBucket? {
        let bucket = FindingBucket.of(finding)
        // Reviewing an awareness item changes no count, so it is never hidden by one.
        if bucket == .forAwareness { return .forAwareness }
        return isReviewed(finding, in: reviews) ? nil : bucket
    }

    static func counts(_ findings: [DoctorFinding], reviews: [String: FindingReview]) -> [FindingBucket: Int] {
        var out: [FindingBucket: Int] = [:]
        for f in findings { if let b = bucket(f, reviews: reviews) { out[b, default: 0] += 1 } }
        return out
    }

    /// The reviews that still hold after a diagnosis.
    ///
    /// A review whose finding is now more severe is dropped, so it stays back until reviewed again rather than
    /// hiding once more if the severity falls. A review whose finding is absent is dropped only when the scan read
    /// what that finding came from: none of its paths was unreadable and its agent's session evidence was
    /// complete. A finding that vanished because its source could not be read has not been resolved, and
    /// forgetting its review would bring it back as new on the next scan. One that names neither path nor agent
    /// is judged by the whole scan.
    static func reconciled(_ reviews: [String: FindingReview], with findings: [DoctorFinding],
                           unreadablePaths: Set<String>, incompleteAgents: Set<AgentKind>) -> [String: FindingReview] {
        let current = Dictionary(findings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var kept = reviews.filter { id, review in
            if id.hasPrefix(NotFollowedUp.dismissalPrefix) { return Date().timeIntervalSince(review.reviewedAt) <= 14 * 86400 }
            guard let finding = current[id] else {
                return !wasRead(review, unreadablePaths: unreadablePaths, incompleteAgents: incompleteAgents)
            }
            return review.covers(finding)
        }
        // A skill security review saved before cards named their files takes the files its card names now, so one
        // added from here on brings the card back.
        for (id, review) in kept where id.hasPrefix(DoctorFinding.skillSecurityPrefix) && (review.paths?.count ?? 0) <= 1 {
            if let finding = current[id], finding.paths.count > 1 { kept[id]?.paths = finding.paths }
        }
        return kept
    }

    /// Whether a scan read what a reviewed finding came from.
    static func wasRead(_ review: FindingReview, unreadablePaths: Set<String>, incompleteAgents: Set<AgentKind>) -> Bool {
        let paths = review.paths ?? []
        if paths.isEmpty && review.agent == nil { return unreadablePaths.isEmpty && incompleteAgents.isEmpty }
        if let agent = review.agent, incompleteAgents.contains(agent) { return false }
        return !paths.contains { path in
            unreadablePaths.contains { failed in path == failed || path.hasPrefix(failed + "/") || failed.hasPrefix(path + "/") }
        }
    }
}

/// Where reviews are kept: a small JSON file beside the fix ledger, written atomically.
actor FindingReviewStore {
    /// Resolved on use, not stored, so `FS.applicationSupportOverride` applies — the same pattern as the ledger.
    private var url: URL { file ?? FS.applicationSupport.appending(path: "finding-reviews-v1.json") }
    /// nil in the app; a test gives the store a file of its own.
    private let file: URL?
    private let reader: @Sendable (URL) -> (data: Data?, attempt: GuardedIO.Attempt)
    private enum RecoveryState {
        case ready
        case skippedLoad
        case mergingUnloaded([String: FindingReview])
        case needsSetAside
    }
    private var recovery: RecoveryState = .ready

    init(file: URL? = nil,
         reader: @escaping @Sendable (URL) -> (data: Data?, attempt: GuardedIO.Attempt) = { GuardedIO.readData($0, budgeted: false) }) {
        self.file = file
        self.reader = reader
    }

    private static func decodeReviews(_ data: Data) -> [String: FindingReview]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([String: FindingReview].self, from: data)
    }

    func load() -> [String: FindingReview] {
        // Herdway's own file, read outside the scan's timeout budget: a budget spent on eight slow reads elsewhere is
        // no evidence about this file, and it was enough to set a healthy one aside and start an empty one.
        let read = reader(url)
        // An unreadable file is set aside rather than overwritten by the next save, as the ledger does — and a
        // read that did not answer (a refused open, a stalled volume) is unreadable too. Taken for "no reviews
        // yet", it was followed by the next Mark reviewed saving one review over a file holding all the others.
        guard let data = read.data else {
            if case .absent = read.attempt.outcome {
                recovery = .ready
                return [:]
            }
            // Not attempted at all — too many earlier reads are still blocked on some other volume. The file was
            // never opened, so leave it intact and defer writes until a read succeeds.
            if case .skipped = read.attempt.outcome {
                recovery = .skippedLoad
                return [:]
            }
            recovery = setAside() ? .ready : .needsSetAside
            return [:]
        }
        guard let reviews = Self.decodeReviews(data) else {
            recovery = setAside() ? .ready : .needsSetAside
            return [:]
        }
        recovery = .ready
        return reviews
    }

    private func setAside() -> Bool {
        var st = stat()
        if lstat(url.path, &st) != 0, errno == ENOENT { return true }
        let aside = url.deletingLastPathComponent()
            .appending(path: "finding-reviews-v1.unreadable-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json")
        do {
            try FileManager.default.moveItem(at: url, to: aside)
            return true
        } catch {
            return false
        }
    }

    func save(_ reviews: [String: FindingReview]) {
        var payload = reviews
        switch recovery {
        case .ready:
            break
        case .needsSetAside:
            guard setAside() else { return }
            recovery = .ready
        case .mergingUnloaded(let existing):
            payload = existing.merging(reviews) { _, newer in newer }
        case .skippedLoad:
            let read = reader(url)
            if let data = read.data {
                if let existing = Self.decodeReviews(data) {
                    payload = existing.merging(reviews) { _, newer in newer }
                    recovery = .mergingUnloaded(existing)
                } else {
                    guard setAside() else { recovery = .needsSetAside; return }
                    recovery = .ready
                }
            } else if case .absent = read.attempt.outcome {
                recovery = .ready
            } else if case .skipped = read.attempt.outcome {
                return
            } else {
                guard setAside() else { recovery = .needsSetAside; return }
                recovery = .ready
            }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // Not through `AtomicWriter`, which backs up what it replaces: a review list is Herdway's own state,
        // and backing it up would fill the Backups folder with files that are not the user's.
        guard let data = try? encoder.encode(payload) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }
}
