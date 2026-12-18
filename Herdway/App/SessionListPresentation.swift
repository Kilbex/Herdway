import Foundation

/// The rows, counts and transcript scope are one answer to one query over one published session snapshot.
struct SessionListPresentation: Sendable {
    struct Key: Equatable, Sendable {
        var version: UInt64
        var query: SessionQuery
        var day: DateInterval?
        var transcriptRevision: Int?
        var transcriptID: UUID?
    }

    struct Input: Sendable {
        var key: Key
        var snapshot: SessionState.Snapshot
        var findings: [String: TranscriptSearch.Finding]
    }

    var rows = SessionsView.RowSet()
    var scope = SessionsView.SearchScope()
    var chips: [SessionChip: Int] = [:]
    var summary = TranscriptSearch.Summary()

    static func build(_ input: Input) throws -> Self {
        try Task.checkCancellation()
        let query = input.key.query, records = input.snapshot.index.sessions
        let presentation = input.snapshot.presentation
        var matches = presentation.facts.chipMatches
        matches[.editsUncommitted] = presentation.edits.uncommitted
        let exact = query.exact.map { $0.includeDescendants ? presentation.facts.withRuns($0.ids) : $0.ids }
        var allowed = exact
        if let chip = query.chip {
            let ids = matches[chip] ?? []
            allowed = exact.map { $0.intersection(ids) } ?? ids
        }
        let scope = SessionsView.searchScope(records, agent: query.agent, hideChildRuns: query.hideChildRuns,
                                            showEmpty: query.showEmpty, day: input.key.day, allowed: allowed, scope: query.project)
        try Task.checkCancellation()
        let search = input.key.transcriptRevision == nil ? query.search : ""
        var rows = SessionsView.rowSet(records, search: search, agent: query.agent, hideChildRuns: query.hideChildRuns,
                                       showEmpty: query.showEmpty, sortOrder: query.sortOrder, day: input.key.day,
                                       allowed: allowed, scope: query.project)
        if input.key.transcriptRevision != nil { rows = SessionsView.rows(found: input.findings, in: rows) }
        try Task.checkCancellation()
        let chips = SessionsView.chipCounts(records, agent: query.agent, day: input.key.day,
                                           listed: exact, matches: matches, search: search, scope: query.project)
        let summary = input.key.transcriptRevision == nil ? TranscriptSearch.Summary()
            : TranscriptSearch.summary(scope: scope.sessions, findings: input.findings, hiddenRuns: scope.hiddenRuns)
        try Task.checkCancellation()
        return Self(rows: rows, scope: scope, chips: chips, summary: summary)
    }
}
