import SwiftUI

/// Every explanatory sentence a screen can print, declared once.
///
/// T22's rule: say each thing once. The screens were right about every number and said so everywhere — the
/// same caveat under four quota cards, the same window tooltip on two tiles, the same provenance paragraph in
/// a card and again in a verdict. Nothing here is deleted; sentences move one hover away, and each is written
/// in exactly one place so a second copy cannot be added without the catalogue showing two entries with the
/// same text.
///
/// What this cannot prove: that a view printed a sentence at caption size, that a `.help` is attached to the
/// number it names (`anchor` is a declaration, not a measurement), or that a collapsed disclosure ever opens.
/// The count is over the plan, and a view that writes its own `Text(...)` instead of reading the plan is
/// caught by the source lint in `ScreenNoteTests`, not by the plan.
struct ScreenNote: Identifiable, Hashable, Sendable {
    enum Screen: String, CaseIterable, Sendable {
        case overview, projects, runtime, sessions, switches, skills

        /// How many screen-wide explanatory sentences may be printed as body text. Rows are counted
        /// separately: a per-row note is one sentence about one row, not a paragraph about the screen.
        var inlineBudget: Int {
            switch self {
            case .overview: 8
            case .projects: 8
            case .runtime: 6
            case .sessions: 6
            case .switches: 4
            case .skills: 4
            }
        }
    }

    /// Body text, or one hover/disclosure away.
    enum Placement: Sendable { case inline, onDemand }
    /// Once per screen, or once per card or table row.
    enum Scope: Sendable { case screen, row }

    /// The fact being asserted, independent of wording. Two inline notes on one screen may not make the same
    /// claim, however differently they word it — which is the defect this task is about.
    enum Claim: String, CaseIterable, Sendable {
        case tokenProxy, scopedWindow, expiredWindows, commonWindow, toolCalibration, imageTokens
        case estimatorAccuracy, latencyProvenance, spawnedRuns, costSource, roleInference
        case contextUnknown, skillBudget, readOnly, quotaFreshness, verdictProvenance, orphanedProcesses
        case timelineAttribution, timelineGap, largestInputs
        case turnEndings, permissionDecisions, commandsWorthALook
        case filesChanged, gitStateNow
        case roomElsewhere
    }

    let id: String
    let screen: Screen
    let scope: Scope
    let placement: Placement
    let claim: Claim
    /// The label or scroll id of the number this explains, so "still reachable from the number it explains"
    /// is something the catalogue states rather than something a reader has to check by eye.
    let anchor: String
    let text: String
}

// MARK: - The sentences themselves

extension ScreenNote {

    // ---- Overview ----

    /// Was printed inside every quota card's session breakdown — once per cached window. It is one fact about
    /// the ranking, so it is printed once, under the grid the ranking lives in.
    ///
    /// It said "Tokens are a proxy for the window", and it names the unit no longer: `QuotaBurn` ranks and
    /// divides by what the window cost at public rates wherever every record inside it carries a published
    /// price, which on this Mac is the Codex weekly card. The session breakdown is collapsed by default, so
    /// this note was usually the only thing on screen saying what the rows were — naming the wrong one. Each
    /// card states its own unit in `QuotaBurn.rankingSentence`; the caveat here is the one both units share,
    /// and it is the sentence the Overview's verdict already used.
    static let quotaTokenProxy = ScreenNote(
        id: "overview.quotaTokenProxy", screen: .overview, scope: .screen, placement: .onDemand,
        claim: .tokenProxy, anchor: OverviewVerdict.quotaCardAnchor,
        text: "Attributing a window to sessions is a proxy either way: neither vendor publishes how each token is weighted against the limit.")

    static func quotaScoped(_ scope: String) -> ScreenNote {
        ScreenNote(id: "overview.quotaScoped", screen: .overview, scope: .row, placement: .onDemand,
                   claim: .scopedWindow, anchor: "quota.card.title",
                   text: "Scoped to \(scope); it counts only part of what runs against the account.")
    }

    static func quotaExpired(_ count: Int, names: String) -> ScreenNote {
        ScreenNote(id: "overview.quotaExpired", screen: .overview, scope: .screen, placement: .inline,
                   claim: .expiredWindows, anchor: OverviewVerdict.quotaCardAnchor,
                   text: "\(count) cached window\(count == 1 ? " has" : "s have") already reset and \(count == 1 ? "is" : "are") not shown: \(names).")
    }

    /// The one owner of the common-window clause. It was built into three separate strings — the tiles'
    /// tooltip, the tool-output card's tooltip, and the verdict's tokens working — all reachable on one screen.
    static func commonWindow(days: Int) -> ScreenNote {
        ScreenNote(id: "overview.commonWindow", screen: .overview, scope: .screen, placement: .onDemand,
                   claim: .commonWindow, anchor: "overview.coverage",
                   text: "Over the last \(Format.count(days, "day")) — the deepest period every agent with records still has.")
    }

    static func toolCalibration(_ label: String) -> ScreenNote {
        ScreenNote(id: "overview.toolCalibration", screen: .overview, scope: .screen, placement: .onDemand,
                   claim: .toolCalibration, anchor: "overview.toolOutput",
                   text: "Text is the tool_result content the model received; the copy Claude Code stores alongside it is not counted. " + label)
    }

    static func imageTokens(withoutDimensions: Int) -> ScreenNote {
        ScreenNote(id: "overview.imageTokens", screen: .overview, scope: .screen, placement: .onDemand,
                   claim: .imageTokens, anchor: "overview.toolOutput",
                   text: "Images are counted from the pixel size that was sent"
                       + (withoutDimensions > 0 ? "; \(withoutDimensions) carried no readable size and use a flat \(Format.tokens(TokenEstimator.imageTokensWhenUnknown))" : ", read from the image itself")
                       + ". Charging their base64 as characters, which Claude Code's own Read estimate does, overstates them about fifty-fold.")
    }

    static let verdictProvenance = ScreenNote(
        id: "overview.verdictProvenance", screen: .overview, scope: .screen, placement: .onDemand,
        claim: .verdictProvenance, anchor: OverviewVerdict.verdictAnchor,
        text: "From your agents’ own records")

    // ---- Projects ----

    /// The three-line provenance paragraph under the latency card. The wording is `LatencyCard.footnote`'s,
    /// unchanged — this only says where it is shown.
    static func latencyProvenance(_ text: String) -> ScreenNote {
        ScreenNote(id: "projects.latencyProvenance", screen: .projects, scope: .row, placement: .onDemand,
                   claim: .latencyProvenance, anchor: "projects.latency.header", text: text)
    }

    /// Was printed under the preflight table. Since the context stack (T78) it is in the ⓘ beside the stack's
    /// sentence, with the figures it qualifies: the hatching and the "≈" already say which numbers are estimates.
    static let estimatorAccuracy = ScreenNote(
        id: "projects.estimatorAccuracy", screen: .projects, scope: .screen, placement: .onDemand,
        claim: .estimatorAccuracy, anchor: "projects.contextStack.info",
        text: "Estimates use a heuristic tokenizer (±15%). Measured values come from the first API request of each session in this project.")

    static func spawnedRuns(_ spawned: Int) -> ScreenNote {
        ScreenNote(id: "projects.spawnedRuns", screen: .projects, scope: .screen, placement: .onDemand,
                   claim: .spawnedRuns, anchor: "projects.recentSessions.tokens",
                   text: "⊕ includes the runs each session spawned"
                       + (spawned > 0 ? " · \(spawned) spawned run\(spawned == 1 ? "" : "s") in this project" : "")
                       + ". Open the Sessions view to list them.")
    }

    // ---- Live Runtime ----

    static let roleInference = ScreenNote(
        id: "runtime.roleInference", screen: .runtime, scope: .screen, placement: .onDemand,
        claim: .roleInference, anchor: "runtime.processes.role",
        text: "Roles are inferred: children of an agent process that match a configured MCP server command are labelled MCP; other children are shell commands, hooks or helpers.")

    static let orphanExplanation = ScreenNote(
        id: "runtime.orphans", screen: .runtime, scope: .screen, placement: .inline,
        claim: .orphanedProcesses, anchor: "runtime.orphans",
        text: "Their parent agent has exited, so nothing will stop them. Quit sends SIGTERM after checking the PID still runs the same command.")

    static let contextUnknown = ScreenNote(
        id: "runtime.contextUnknown", screen: .runtime, scope: .row, placement: .onDemand,
        claim: .contextUnknown, anchor: "runtime.session.context",
        text: "No context counter in this transcript yet. The agent writes one at the end of a turn.")

    // ---- Sessions ----

    static let costLegend = ScreenNote(
        id: "sessions.costLegend", screen: .sessions, scope: .screen, placement: .inline,
        claim: .costSource, anchor: "sessions.cost",
        text: "Cost in green is the agent’s own total for that session; in the ordinary colour it is Herdway’s estimate at public API prices; “—” means no price is published for the model.")

    /// Under the agreement badge in the timeline pane's header. The one place the split's accuracy — and the
    /// meaning of the band it cannot name — is stated.
    static let timelineAttribution = ScreenNote(
        id: "sessions.timelineAttribution", screen: .sessions, scope: .screen, placement: .onDemand,
        claim: .timelineAttribution, anchor: "sessions.timeline.agreement",
        text: "The line shows the agent’s recorded context. The bands show the baseline, named estimates and unattributed growth. The badge compares named estimates with recorded growth between requests, excluding resets. Shortfalls and excess estimates on different requests can offset each other in the badge.")

    /// On the break marker under the chart. The only place the word "compaction" is defined.
    static let timelineGap = ScreenNote(
        id: "sessions.timelineGap", screen: .sessions, scope: .screen, placement: .onDemand,
        claim: .timelineGap, anchor: "sessions.timeline.gaps",
        text: "A fall in the counter is drawn as a break rather than a bar: what was being sent was rebuilt, and the difference is not growth. It is called a compaction only where the transcript carries the boundary record that says so; /model and /effort rebuild the cached prefix too, and a drop with neither marker is named and not explained.")

    /// Under the largest-inputs table, in session scope. The share is measured on the session on screen.
    static func largestInputsInThisSession(fileShare: Double) -> ScreenNote {
        ScreenNote(id: "sessions.largestInputs.session", screen: .sessions, scope: .screen, placement: .inline,
                   claim: .largestInputs, anchor: "sessions.timeline.inputs",
                   text: "Every tool result this session received, largest first; files are \(Format.percent(fileShare)) of them here. Command output is the rest and names no file, which is why the rows are tools as well as paths.")
    }

    /// The same table across the window, where the rows can only be files: no other record names a path.
    static func largestInputsAcrossTheWindow(files: Int, sessions: Int, shown: Int) -> ScreenNote {
        ScreenNote(id: "sessions.largestInputs.window", screen: .sessions, scope: .screen, placement: .inline,
                   claim: .largestInputs, anchor: "sessions.timeline.inputs",
                   text: "\(Format.count(files, "file")) read across \(Format.count(sessions, "session")) in the window"
                       + (shown < files ? ", largest \(shown) shown" : "")
                       + ". Counted from the paths the model asked for, and only for the tools whose result is the file’s own content: an edit names a path too and returns a confirmation, not the file.")
    }

    // ---- Sessions: the record blocks (RECORD_PLAN T89–T91) ----

    /// Behind the inspector's Ended block. Its one claim: these are the agent's records, and they name no cause.
    static let endedBlock = ScreenNote(
        id: "sessions.endedBlock", screen: .sessions, scope: .row, placement: .onDemand,
        claim: .turnEndings, anchor: "sessions.inspector.ended", text: RecordCopy.endedNote)

    /// Behind the Prompts block: whose decisions they are, and what "always" counts.
    static let promptsBlock = ScreenNote(
        id: "sessions.promptsBlock", screen: .sessions, scope: .row, placement: .onDemand,
        claim: .permissionDecisions, anchor: "sessions.inspector.prompts", text: RecordCopy.promptsNote)

    /// Behind the Commands worth a look block: what was listed, and that Herdway does not know what a command did.
    static func commandsBlock(_ agent: AgentKind) -> ScreenNote {
        ScreenNote(id: "sessions.commandsBlock", screen: .sessions, scope: .row, placement: .onDemand,
                   claim: .commandsWorthALook, anchor: "sessions.inspector.commands", text: RecordCopy.commandsNote(agent))
    }

    // ---- Sessions and Projects: what it changed, and what git says now (HANDOFF_PLAN T98, T99) ----

    /// Behind the Changed block. Its two claims, each with its source: the agent's edit records, and git's word now.
    static let changedBlock = ScreenNote(
        id: "sessions.changedBlock", screen: .sessions, scope: .row, placement: .onDemand,
        claim: .filesChanged, anchor: "sessions.inspector.changed", text: HandoffCopy.changedNote)

    /// Behind a project's changed-files line: where "uncommitted" comes from, and what it cannot say.
    static func projectChanged(_ facts: ProjectEditFacts, project: String) -> ScreenNote {
        ScreenNote(id: "projects.changed", screen: .projects, scope: .row, placement: .onDemand,
                   claim: .gitStateNow, anchor: "projects.header.changed", text: HandoffCopy.projectHelp(facts, project: project))
    }

    // ---- Room elsewhere (HANDOFF_PLAN T100) ----

    /// Behind the sentence a limit gains about the other agent. On the Overview it is in the quota card's own ⓘ, beside
    /// what that ⓘ already says about a reading's age; on a Live Runtime card it is one hover from the sentence. Its one
    /// claim: a cached reading with its age — not a forecast, not advice.
    static func roomElsewhere(on screen: Screen) -> ScreenNote {
        ScreenNote(id: "\(screen.rawValue).roomElsewhere", screen: screen, scope: .row, placement: .onDemand,
                   claim: .roomElsewhere, anchor: screen == .runtime ? "runtime.session.state" : "quota.card.info",
                   text: RoomElsewhere.note)
    }

    // ---- Switches ----

    static let switchesReadOnly = ScreenNote(
        id: "switches.readOnly", screen: .switches, scope: .screen, placement: .onDemand,
        claim: .readOnly, anchor: "switches.title",
        text: "The left column is what the file asks for. The right is what the agents’ own records say the sessions ran with. Herdway reads these files and never writes them.")

    // ---- Skills ----

    /// The one sentence in the skill inspector that explains a mechanism rather than labelling a number.
    static let skillPluginControl = "Managed by its parent plugin. Inspect its state in Plugins."

    static let skillToggleMechanism = ScreenNote(
        id: "skills.toggleMechanism", screen: .skills, scope: .screen, placement: .inline,
        claim: .readOnly, anchor: "skills.inspector.actions",
        text: "Enable/disable uses the agent’s own switch (Claude: skillOverrides in settings.json; Codex: [[skills.config]] in config.toml). Files are never moved.")

    static func skillBudget(fraction: Double, window: Int) -> ScreenNote {
        ScreenNote(id: "skills.budget", screen: .skills, scope: .screen, placement: .onDemand,
                   claim: .skillBudget, anchor: "skills.budgetBar",
                   text: "Budget = \(Format.percent(fraction, digits: 1)) of the \(Format.tokens(window)) window, at the characters per token Claude Code budgets for the model (3, or 4 for models before Opus 4.7). Least-used skills lose their description first.")
    }
}

// MARK: - The plan

extension ScreenNote {
    /// What the Sessions timeline pane is drawing, or nil when no session is selected.
    ///
    /// A value type like every other input here, so the plan can be built without a model or a main actor.
    struct TimelinePlan: Sendable, Hashable {
        var gaps = 0
        /// Files as a share of the selected session's tool-result tokens. Zero on the median session here.
        var fileShare: Double = 0
        var scopeIsWindow = false
        var windowFiles = 0
        var windowSessions = 0
        var windowShown = 0
    }

    /// Every note a screen would print for the data it is given: one entry per rendered instance, so a note
    /// printed once per card shows up as two entries with the same text — which is what the test forbids.
    ///
    /// `nonisolated`, taking only value types, so it can be built without a model or a main actor.
    nonisolated static func plan(for screen: Screen, quotaWindows: [QuotaWindow], commonDays: Int,
                                 calibration: String, imagesWithoutDimensions: Int, imageCount: Int,
                                 latencyFootnote: String?, spawnedRunCount: Int,
                                 skillBudgetFraction: Double, contextWindow: Int,
                                 expiredWindows: [String], showsCosts: Bool,
                                 sessionsWithoutContext: Int,
                                 timeline: TimelinePlan? = nil) -> [ScreenNote] {
        switch screen {
        case .overview:
            var notes: [ScreenNote] = [verdictProvenance, commonWindow(days: commonDays),
                                       toolCalibration(calibration)]
            if !quotaWindows.isEmpty { notes.append(quotaTokenProxy) }
            if !expiredWindows.isEmpty {
                notes.append(quotaExpired(expiredWindows.count, names: expiredWindows.joined(separator: ", ")))
            }
            if imageCount > 0 { notes.append(imageTokens(withoutDimensions: imagesWithoutDimensions)) }
            // One per scoped window, and each names its own scope, so two of them are two different sentences.
            notes += quotaWindows.compactMap { $0.scopeLabel.map { quotaScoped($0) } }
            return notes
        case .projects:
            var notes: [ScreenNote] = [estimatorAccuracy, spawnedRuns(spawnedRunCount)]
            if let latencyFootnote { notes.append(latencyProvenance(latencyFootnote)) }
            return notes
        case .runtime:
            var notes: [ScreenNote] = [roleInference, orphanExplanation]
            notes += Array(repeating: contextUnknown, count: max(0, sessionsWithoutContext))
            return notes
        case .sessions:
            var notes: [ScreenNote] = showsCosts ? [costLegend] : []
            // The pane's notes exist only while a session is selected; until then the screen is the table and
            // its cost legend, which is what it was before this task.
            guard let timeline else { return notes }
            notes.append(timelineAttribution)
            if timeline.gaps > 0 { notes.append(timelineGap) }
            notes.append(timeline.scopeIsWindow
                         ? largestInputsAcrossTheWindow(files: timeline.windowFiles,
                                                        sessions: timeline.windowSessions, shown: timeline.windowShown)
                         : largestInputsInThisSession(fileShare: timeline.fileShare))
            return notes
        case .switches:
            return [switchesReadOnly]
        case .skills:
            return [skillBudget(fraction: skillBudgetFraction, window: contextWindow), skillToggleMechanism]
        }
    }

}

extension View {
    /// Attaches a note one hover away from the number it explains.
    func noteHelp(_ note: ScreenNote?) -> some View {
        help(note?.text ?? "")
    }
}

/// A note rendered as body text.
struct NoteText: View {
    let note: ScreenNote
    var body: some View {
        Text(note.text).font(.caption2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
