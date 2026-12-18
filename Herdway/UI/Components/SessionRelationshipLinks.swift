import SwiftUI

struct SessionRelationshipLinks: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord

    var body: some View {
        Group {
            if let origin = session.branchedFrom, origin.isValid(for: session) {
                originLink("Branched from", origin: origin)
            }
            if let origin = SessionRelationships.parent(of: session) {
                originLink("Spawned by", origin: origin)
            }
            reverseLink("Branches", one: "branch", ids: model.sessionRelationships.branches[session.id] ?? [])
            reverseLink("Runs", one: "run", ids: model.sessionRelationships.runs[session.id] ?? [])
        }
    }

    @ViewBuilder private func originLink(_ label: String, origin: SessionOrigin) -> some View {
        if let target = model.sessions.record(id: origin.recordID) {
            let title = RecentSessions.title(target) + " · " + Format.shortDate(target.startedAt)
            LabeledContent(label) {
                Button(title) { model.openSession(id: target.id) }
                    .buttonStyle(.inlineLink)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel(label + ": " + title)
                    .help("Open this conversation in Sessions")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.callout)
                Text(SessionRelationships.unavailable).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private func reverseLink(_ label: String, one: String, ids: Set<String>) -> some View {
        if !ids.isEmpty {
            Button("\(label) (\(ids.count))") {
                model.openSessions(SessionQuery(hideChildRuns: false, showEmpty: true,
                    exact: .init(ids: ids, label: label + " of “" + RecentSessions.title(session) + "”", includeDescendants: false),
                    source: "Session details"))
            }
            .buttonStyle(.inlineLink)
            .accessibilityLabel("Open \(Format.count(ids.count, one, label.lowercased())) of \(RecentSessions.title(session))")
        }
    }
}
