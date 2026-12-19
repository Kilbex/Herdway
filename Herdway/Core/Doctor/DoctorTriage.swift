import Foundation

/// What the user can do, independent of how serious a finding is.
enum FindingDisposition: String, CaseIterable, Sendable {
    case changes, review, information

    var title: String {
        switch self {
        case .changes: HerdwayL10n.string("Changes available")
        case .review: HerdwayL10n.string("Review needed")
        case .information: HerdwayL10n.string("For awareness")
        }
    }

    var detail: String {
        switch self {
        case .changes: HerdwayL10n.string("Herdway offers a local change. Review its effect before applying.")
        case .review: HerdwayL10n.string("Inspect the evidence and choose what to change or measure next.")
        case .information: HerdwayL10n.string("These observations explain a limit; they are not automatic repairs.")
        }
    }

    var symbol: String {
        switch self {
        case .changes: "slider.horizontal.3"
        case .review: "magnifyingglass"
        case .information: "info.circle"
        }
    }
}

/// Explicit at the diagnostic's source, never inferred from severity or words in its title.
enum FindingLimitation: String, Codable, Sendable {
    case vendorQuota, deletedHistory, contextJudgment, vendorFormat
    /// An allow rule Herdway writes is applied by Claude Code, not by Herdway (RECORD_PLAN L29, T93).
    case agentHonoursRules

    var explanation: String {
        switch self {
        case .vendorFormat: HerdwayL10n.string("Herdway reads files the agent writes in a format the agent may change with a release. A newer build is a reason to check a surprising number, not proof that it is wrong.")
        case .vendorQuota: HerdwayL10n.string("Herdway can show the cached limit and related usage. It cannot raise the allowance or refresh the provider’s counter.")
        case .deletedHistory: HerdwayL10n.string("Retention can be changed for future sessions. Herdway cannot reconstruct transcripts that are already deleted.")
        case .contextJudgment: HerdwayL10n.string("Repeated reads are evidence of activity, not proof of waste. Herdway cannot decide which context your work needs.")
        case .agentHonoursRules: PromptRuleCopy.info
        }
    }
}

extension FixKind {
    var changesLocalState: Bool {
        switch self {
        case .reveal, .openInEditor, .copyCommand, .openURL, .openSessions, .copyHandoffNote: false
        case .trash, .trashMany, .antigravitySwitch, .claudeSetting, .claudeSkillOverride, .claudePluginEnabled,
             .claudeMCPDisabled, .codexMCPEnabled, .codexSkillEnabled, .codexSetKey,
             .terminateProcess, .terminateProcesses, .writeFile, .linkSkills: true
        case .claudePermissionAllow: true
        }
    }
}

extension DoctorFinding {
    var disposition: FindingDisposition {
        // A change is an available action, not a guarantee that it solves the underlying problem.
        if fixes.contains(where: { $0.kind.changesLocalState }) { return .changes }
        return limitation == nil ? .review : .information
    }
}

enum DoctorTriage {
    /// Urgency wins across categories. Stable IDs break ties so refreshes do not shuffle equal rows.
    static func ranked(_ findings: [DoctorFinding]) -> [DoctorFinding] {
        findings.sorted {
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            let left = FindingDisposition.allCases.firstIndex(of: $0.disposition) ?? 0
            let right = FindingDisposition.allCases.firstIndex(of: $1.disposition) ?? 0
            if left != right { return left < right }
            return $0.id < $1.id
        }
    }

    static func next(in findings: [DoctorFinding]) -> DoctorFinding? {
        ranked(findings).first { $0.disposition != .information }
    }

    /// How many findings "Next up" shows at once.
    static let nextUpLimit = 3

    /// The Doctor's "Next up": unreviewed findings at medium severity or higher that offer a change or need a
    /// look, in triage order, at most three. Low and information-only findings never lead; a reviewed one
    /// leaves until its evidence changes.
    static func nextUp(_ findings: [DoctorFinding], reviews: [String: FindingReview], limit: Int = nextUpLimit) -> [DoctorFinding] {
        Array(ranked(findings.filter {
            $0.severity >= .medium && $0.disposition != .information && !FindingReviews.isReviewed($0, in: reviews)
        }).prefix(limit))
    }

    static func count(_ disposition: FindingDisposition, in findings: [DoctorFinding]) -> Int {
        findings.filter { $0.disposition == disposition }.count
    }
}

extension DoctorFinding {
    /// The first sentence of `detail`, for a card with room for one. It is the finding's own words, cut where
    /// its first sentence ends, so no finding kind needs copy written for the short form.
    var leadSentence: String { Self.firstSentence(of: detail) }

    /// Text up to the first ". ", "? " or "! " followed by a capital letter or a digit — which leaves "e.g. the",
    /// "v2.1.280" and "settings.json" inside the sentence they belong to. The whole text when there is none.
    static func firstSentence(of text: String) -> String {
        let chars = Array(text)
        var i = 0
        while i + 2 < chars.count {
            if ".?!".contains(chars[i]), chars[i + 1] == " ", chars[i + 2].isUppercase || chars[i + 2].isNumber {
                return String(chars[...i])
            }
            i += 1
        }
        return text
    }
}
