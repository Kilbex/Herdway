import SwiftUI

/// Uses the same path identity as Projects, including /private/tmp aliases. A name alone is never a scope:
/// two repositories named "app" must keep separate conversations.
struct SessionProjectOption: Identifiable, Equatable, Sendable {
    let path: String
    /// The folder's conversations, counted as `SessionProjectScope.conversationCount` counts the No project and
    /// Project not recorded rows listed beside it: spawned runs and empty runs counted here, so a folder whose three
    /// conversations spawned fifteen runs read "20" and listed three rows.
    let records: Int
    var id: String { path }
    var name: String { Format.projectName(path) ?? path }

    static func build(_ sessions: [SessionRecord]) -> [Self] {
        var counts: [String: Int] = [:]
        for session in sessions {
            // A folder that holds only spawned runs is still a scope to choose, with no conversation of its own.
            if let path = session.associatedProjectPath { counts[path, default: 0] += !session.isChild && !session.isEmptyRun ? 1 : 0 }
        }
        return counts.map { Self(path: $0.key, records: $0.value) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
    }

    /// The list shows `~/code/app`, so a query copied from it has to find the option too.
    static func matching(_ options: [Self], query: String) -> [Self] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return options.filter { option in
            let shown = FS.abbreviate(option.path)
            return words.allSatisfy { option.path.localizedStandardContains(String($0)) || shown.localizedStandardContains(String($0)) }
        }
    }

    /// Called for every record on every keystroke, so a path already in normal form is compared as it is:
    /// `normalize` allocates a URL, and with a project chosen it made each keystroke about 2.4× slower.
    static func contains(_ session: SessionRecord, project: String?) -> Bool {
        SessionProjectScope(project: project).contains(session)
    }

    /// `ProjectAssembler.normalize(path)`, without the URL for a path it would return unchanged.
    static func normalized(_ path: String) -> String {
        let plain = path.hasPrefix("/") && !path.hasPrefix("/private/") && path != "/private"
            && (path == "/" || !path.hasSuffix("/")) && !path.hasSuffix("/.") && !path.hasSuffix("/..")
            && !path.contains("//") && !path.contains("/./") && !path.contains("/../")
        return plain ? path : ProjectAssembler.normalize(path)
    }
}

/// A visible search field, independent of toolbar overflow. Typing stays cheap; Return explicitly reads files.
///
/// The placeholder says what the two modes are; `hint`, drawn inside the field, says only what stops Return from
/// searching — a query too short or too long — so it never pushes the table down as it appears.
struct SessionSearchField: View {
    @Binding var text: String
    let canSearch: Bool
    var hint: String? = nil
    let onSearch: () -> Void
    @FocusState private var focused: Bool

    static let placeholder = "Title, project or first prompt — Return searches conversations"

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(Self.placeholder, text: $text)
                    .textFieldStyle(.plain).font(.callout).focused($focused)
                    .accessibilityLabel("Search sessions")
                    .onSubmit { if canSearch { onSearch() } }
                    .onExitCommand {
                        if text.isEmpty { focused = false } else { text = "" }
                    }
                if let hint {
                    Text(hint).font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                if !text.isEmpty {
                    Button { text = ""; focused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Clear session search")
                    .help("Clear search (Esc)")
                } else if !focused {
                    ShortcutKey(text: "⌘F")
                }
            }
            .padding(.horizontal, 11).padding(.vertical, 7)
            .background(HerdwayTheme.inset, in: RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
                    .strokeBorder(focused ? HerdwayTheme.accent : HerdwayTheme.border, lineWidth: focused ? 1.5 : 1)
            }
            Button(action: onSearch) {
                Label("Search conversations", systemImage: "text.magnifyingglass")
            }
            .buttonStyle(.borderedProminent).controlSize(.regular).fixedSize()
            .disabled(!canSearch)
            .help("Search prompts and replies in the listed sessions. Press Return in the search field.")
        }
        .onReceive(SearchFocus.shared.$requests.dropFirst()) { _ in focused = true }
    }
}

/// Searchable rather than a menu with hundreds of repositories. The full path distinguishes namesakes.
struct SessionProjectPicker: View {
    let options: [SessionProjectOption]
    @Binding var selection: SessionProjectScope
    var noProjectCount = 0
    var unknownCount = 0
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: selection.symbol)
                Text(selection.label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.callout).foregroundStyle(selection == .all ? Color.secondary : HerdwayTheme.accentText)
        }
        .buttonStyle(.bordered).controlSize(.small)
        .help("Choose all conversations, those without a project, or one workspace")
        .accessibilityLabel("Conversation scope")
        .accessibilityValue(selection.label)
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            SessionProjectChoices(options: options, selection: selection,
                                  noProjectCount: noProjectCount, unknownCount: unknownCount) { scope in
                selection = scope
                showing = false
            }
        }
    }
}

struct SessionProjectChoices: View {
    @Environment(\.dismiss) private var dismiss
    let options: [SessionProjectOption]
    let selection: SessionProjectScope
    var noProjectCount = 0
    var unknownCount = 0
    let choose: (SessionProjectScope) -> Void
    @State private var query = ""
    @FocusState private var focused: Bool
    private var matches: [SessionProjectOption] { SessionProjectOption.matching(options, query: query) }
    private var general: [SessionProjectScope] {
        let scopes: [SessionProjectScope] = [.all, .noProject] + (unknownCount > 0 || selection == .unknown ? [.unknown] : [])
        return scopes.filter { query.isEmpty || $0.label.localizedStandardContains(query) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                TextField("Find a project or scope…", text: $query)
                    .textFieldStyle(.roundedBorder).focused($focused)
                    .accessibilityLabel("Find a project or scope")
                    .onSubmit {
                        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        if let scope = general.first { choose(scope) }
                        else if let first = matches.first { choose(.folder(first.path)) }
                    }
                if !query.isEmpty {
                    Button { query = ""; focused = true } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain).help("Clear scope search").accessibilityLabel("Clear scope search")
                }
            }.padding(12)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(general, id: \.self) { scope in
                        Button { choose(scope) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: scope.symbol).foregroundStyle(HerdwayTheme.accentText)
                                Text(scope.label).font(.callout)
                                Spacer(minLength: 0)
                                if selection == scope { Image(systemName: "checkmark").foregroundStyle(HerdwayTheme.accentText) }
                                if scope != .all {
                                    Text((scope == .noProject ? noProjectCount : unknownCount).formatted())
                                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }.padding(10).contentShape(Rectangle())
                                .background(selection == scope ? Color.accentColor.opacity(0.08) : .clear,
                                            in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(scope.label)
                        .accessibilityValue(selection == scope ? "Selected" : "")
                    }
                    if !general.isEmpty && !matches.isEmpty { Divider().padding(.vertical, 4) }
                    ForEach(matches) { option in
                        Button { choose(.folder(option.path)) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "folder").foregroundStyle(HerdwayTheme.accentText)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(option.name).font(.callout.weight(.medium))
                                    Text(FS.abbreviate(option.path)).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                Spacer(minLength: 0)
                                if selection == .folder(option.path) { Image(systemName: "checkmark").foregroundStyle(HerdwayTheme.accentText) }
                                Text(option.records.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            .padding(10).contentShape(Rectangle())
                            .background(selection == .folder(option.path) ? Color.accentColor.opacity(0.08) : .clear,
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(option.name), \(FS.abbreviate(option.path)), \(Format.count(option.records, "conversation"))")
                    }
                    if matches.isEmpty && general.isEmpty {
                        Text("No matching projects or scopes").font(.callout).foregroundStyle(.secondary).padding(16)
                    }
                }.padding(4)
            }
            Divider()
            Text("No project means the source recorded no association. Missing information appears as Project not recorded.")
                .font(.caption).foregroundStyle(.secondary).padding(12)
        }
        .frame(width: 360, height: 360)
        .onAppear { focused = true }
        .onExitCommand { dismiss() }
    }
}

/// Shared by the pane, inspector, recent cards and transcript passages.
struct SessionResumeButton: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    var namesSession = false
    private var problem: String? { model.resumeLocations.problem(for: session) }
    private var live: Bool { model.liveSession(for: session) != nil }

    var body: some View {
        if SessionResume.isAvailable(session) || live {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    if live || model.resumeLocations.isReady(session) {
                        Button(model.resumeActionTitle(for: session), systemImage: live ? "arrow.up.forward.app" : "terminal") {
                            Task { await model.resumeSession(session) }
                        }
                        .disabled(model.resumingSessionIDs.contains(session.id))
                        .help(live ? "Open the app hosting this running session" : "Open this session's recorded command and folder in Terminal")
                        if SessionResume.isAvailable(session) {
                            Menu("Resume options", systemImage: "ellipsis") { copyButton }
                                .labelStyle(.iconOnly)
                        }
                    } else if SessionResume.isAvailable(session) {
                        copyButton
                    }
                }
                .buttonStyle(.bordered).controlSize(.small).fixedSize()
                if !live, let problem {
                    Text(problem).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        .help(problem).frame(maxWidth: 280, alignment: .leading)
                }
            }
            .task(id: session) { await model.resumeLocations.check(session) }
        }
    }

    private var copyButton: some View {
        Button { model.copyResumeLine(for: session) } label: {
            Label(SessionResume.copyTitle, systemImage: "doc.on.doc")
        }
        .accessibilityLabel(namesSession ? "Copy resume command for \(RecentSessions.title(session))" : SessionResume.copyTitle)
        .help(problem ?? SessionResume.help(session))
    }
}

/// Menus use the same validation and recheck immediately before launching.
struct SessionResumeMenuItems: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord

    var body: some View {
        if model.liveSession(for: session) != nil || model.resumeLocations.isReady(session) {
            Button(model.resumeActionTitle(for: session), systemImage: "terminal") {
                Task { await model.resumeSession(session) }
            }
            .disabled(model.resumingSessionIDs.contains(session.id))
        }
        if SessionResume.isAvailable(session) {
            Button(SessionResume.copyTitle, systemImage: "doc.on.doc") { model.copyResumeLine(for: session) }
            if let reason = model.resumeLocations.problem(for: session) { Text(reason) }
        }
    }
}

struct SessionDetailCloseButton: View {
    let close: () -> Void

    var body: some View {
        Button(action: close) {
            Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(.secondary)
        .accessibilityLabel("Close session details")
        .help("Close this conversation and return to the full list")
    }
}
