import SwiftUI

// MARK: - The Finder menu

/// Reveal in Finder and Copy Path for one thing on disk, as the items of a context menu — then the same two for
/// the working folder a session ran in, and the editor Settings names.
///
/// Every row that can be right-clicked in Projects and Sessions builds its menu from this, and so do the button
/// and the trail in their detail panes, so the menu is the same wherever the thing is found. Each Reveal carries
/// the path it is about to show as its second line: the menu says where the thing is before anything is chosen.
/// Hold ⌥ and a folder's Reveal becomes Open, as in Finder's own menus.
///
/// No key equivalents are drawn here. Finder's context menus draw none, and the chords are in the menu bar,
/// where they act on the selection (File ▸ Reveal in Finder ⌥⌘R, Edit ▸ Copy Path ⌥⌘C).
struct FinderMenuItems: View {
    @EnvironmentObject private var model: AppModel
    let location: DiskLocation
    /// The folder a session ran in, offered after the session's own file.
    var project: DiskLocation? = nil

    var body: some View {
        reveal(location, title: "Reveal in Finder", openTitle: "Open in Finder")
        Button { model.copyPath(location) } label: { Label("Copy Path", systemImage: "doc.on.doc") }
        if let project {
            Divider()
            reveal(project, title: "Reveal Working Folder in Finder", openTitle: "Open Working Folder in Finder")
            Button { model.copyPath(project) } label: { Label("Copy Working Folder Path", systemImage: "doc.on.doc") }
        }
        if location.opensInEditor, let installed = model.installedEditor {
            Divider()
            Button { model.openInEditor(location.path) } label: {
                Label {
                    Text(location.kind == .transcript ? "Open Transcript in \(installed.editor.name)" : "Open in \(installed.editor.name)")
                } icon: {
                    Image(nsImage: installed.icon)
                }
            }
        }
    }

    /// A menu item gets a second line only when its label is a `Label` followed by a `Text`: the same two
    /// inside a `Label`'s title lose the second one. Read off the NSMenu SwiftUI builds, not assumed.
    @ViewBuilder
    private func reveal(_ target: DiskLocation, title: String, openTitle: String) -> some View {
        let item = Button { model.reveal(target) } label: {
            Label(title, systemImage: target.revealSymbol)
            Text(target.menuSubtitle)
        }
        if target.opensAsFolder, #available(macOS 15, *) {
            item.modifierKeyAlternate(.option) {
                Button { model.openInFinder(target) } label: {
                    Label(openTitle, systemImage: "macwindow")
                    Text(target.menuSubtitle)
                }
            }
        } else if target.opensAsFolder {
            item
            Button { model.openInFinder(target) } label: {
                Label(openTitle, systemImage: "macwindow")
                Text(target.menuSubtitle)
            }
        } else {
            item
        }
    }
}

/// A session's Finder menu: its own file first, then the folder it ran in.
struct SessionFinderMenu: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    /// Off on a project's own page, where the project is the page.
    var includesProject = true

    var body: some View {
        let project = includesProject ? DiskLocation.project(of: session, in: model.inventory.projects) : nil
        if let file = DiskLocation.transcript(of: session) {
            FinderMenuItems(location: file, project: project)
        } else if let project {
            FinderMenuItems(location: project)
        }
    }
}

/// A session row's right-click menu: Resume first when the session's agent recorded a way back into it (T77), with the
/// handoff note beside it, then where the session is on disk. The button beside a pane's title keeps the Finder items alone — a Resume item in
/// the menu of a "Reveal in Finder" button would be a surprise.
struct SessionRowMenu: View {
    @EnvironmentObject private var model: AppModel
    let session: SessionRecord
    /// Off on a project's own page, where the project is the page.
    var includesProject = true

    var body: some View {
        let hasAction = SessionResume.isAvailable(session) || model.liveSession(for: session) != nil || model.continueLocations.entry(session) != nil
        let hasHandoff = HandoffNote.available(session) == nil
        if hasAction {
            SessionResumeMenuItems(session: session)
            SessionContinueButton(session: session, menuOnly: true)
        }
        // The other way to pick it back up (HANDOFF_PLAN T101): its own words and records, for whatever runs next.
        if hasHandoff {
            Button { Task { await model.copyHandoffNote(for: session) } } label: {
                Label(HandoffNote.title, systemImage: "doc.on.clipboard")
                Text(HandoffNote.menuSubtitle)
            }
        }
        if hasAction || hasHandoff {
            Divider()
        }
        SessionFinderMenu(session: session, includesProject: includesProject)
    }
}

// MARK: - The button beside a pane's title

/// The visible way to Finder, beside the name of the thing a pane is about. Right-click it for the whole menu.
struct RevealInFinderButton<MenuItems: View>: View {
    @EnvironmentObject private var model: AppModel
    let location: DiskLocation
    /// For a header that has little room: the same capsule, a size down.
    var compact = false
    /// Its right-click menu. A view, so what it needs — a session's project, matched against the whole list —
    /// is worked out when the menu opens rather than every time the header is drawn.
    @ViewBuilder var menuItems: () -> MenuItems

    var body: some View {
        Button { model.reveal(location) } label: {
            HStack(spacing: compact ? 5 : 6) {
                Image(systemName: location.revealSymbol)
                    .font(.system(size: compact ? 10.5 : 12, weight: .semibold))
                    .foregroundStyle(location.knownMissing ? Color.caution : HerdwayTheme.accentText)
                Text("Reveal in Finder")
                    .font(compact ? .caption.weight(.medium) : .callout.weight(.medium))
                    .foregroundStyle(Color.primary)
            }
            .lineLimit(1)
            .padding(.horizontal, compact ? 9 : 12)
            .padding(.vertical, compact ? 4 : 6)
        }
        .buttonStyle(FinderCapsuleStyle())
        .fixedSize()
        .help(location.revealHelp)
        .contextMenu { menuItems() }
        .accessibilityLabel("Reveal in Finder")
        .accessibilityHint(location.revealHelp)
    }
}

extension RevealInFinderButton where MenuItems == FinderMenuItems {
    init(location: DiskLocation, compact: Bool = false) {
        self.init(location: location, compact: compact) { FinderMenuItems(location: location) }
    }
}

/// Precision studio button style for Finder reveal controls: concentric 6pt control radius,
/// surface fill, 1px hairline border, subtle cobalt hover highlight, and 120ms tactile press.
struct FinderCapsuleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { CapsuleBody(configuration: configuration) }

    private struct CapsuleBody: View {
        let configuration: ButtonStyle.Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @State private var hovered = false

        private var shape: RoundedRectangle {
            RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        }

        var body: some View {
            let lifted = hovered && isEnabled && !configuration.isPressed
            configuration.label
                .background {
                    shape.fill(lifted ? HerdwayTheme.surfaceHover : HerdwayTheme.surface)
                        .shadow(color: .black.opacity(contrast == .increased ? 0 : scheme == .dark ? 0.16 : 0.04),
                                radius: scheme == .dark ? 3 : 2, y: 1)
                }
                .overlay {
                    shape.strokeBorder(
                        lifted ? HerdwayTheme.accent.opacity(contrast == .increased ? 0.9 : 0.45) : HerdwayTheme.border,
                        lineWidth: contrast == .increased ? 1.5 : 1
                    )
                    .allowsHitTesting(false)
                }
                .contentShape(shape)
                .scaleEffect(configuration.isPressed && isEnabled && !reduceMotion ? 0.97 : 1)
                .brightness(configuration.isPressed && isEnabled ? -0.025 : 0)
                .opacity(isEnabled ? 1 : 0.5)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: lifted)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
                .onHover { hovered = $0 }
        }
    }
}

// MARK: - The path trail

/// One step of a path, as the trail draws it.
struct TrailSegment: Hashable, Sendable, Identifiable {
    enum Role: Hashable, Sendable {
        /// The disk the path starts on, when it does not start at home.
        case volume
        case home
        case folder
        /// The thing itself: the step that is revealed rather than the folders on the way to it.
        case leaf
    }
    let name: String
    let path: String
    let symbol: String
    let role: Role
    var id: String { path }
}

/// What the trail draws at one width.
enum TrailElement: Hashable, Sendable {
    case segment(TrailSegment)
    /// Folders folded behind "…" because the whole path does not fit. The fold is a menu of them.
    case folded([TrailSegment])
}

/// A path as the steps Finder's own path bar would show. Pure, so the steps and the folding can be asserted.
enum PathTrailModel {
    /// The steps from home — or from the disk, for a path outside it — down to the thing itself.
    ///
    /// Home is one step, drawn as Finder's sidebar draws it (a house and the account's short name), because
    /// `/Users/<name>` is three words nobody reads a project's path for. The well-known folders directly inside
    /// it get the sidebar's symbols too.
    static func segments(for path: String, home: String = FS.home.path, startupDisk: String = PathTrailModel.startupDisk,
                         leafSymbol: String = "folder.fill") -> [TrailSegment] {
        // By string alone, as `DiskLocation.url` is: this runs while the header is drawn.
        let target = FinderHandoff.fileURL(path).path
        guard path.hasPrefix("/"), !target.isEmpty else { return [] }
        let homePath = FinderHandoff.fileURL(home).path
        var steps: [TrailSegment]
        var base: String
        let rest: [String]
        if homePath != "/", target == homePath || target.hasPrefix(homePath + "/") {
            base = homePath
            steps = [TrailSegment(name: (homePath as NSString).lastPathComponent, path: homePath, symbol: "house", role: .home)]
            rest = components(String(target.dropFirst(homePath.count)))
        } else if target.hasPrefix("/Volumes/"), let volume = components(String(target.dropFirst("/Volumes".count))).first {
            base = "/Volumes/" + volume
            steps = [TrailSegment(name: volume, path: base, symbol: "externaldrive", role: .volume)]
            rest = components(String(target.dropFirst(base.count)))
        } else {
            base = "/"
            steps = [TrailSegment(name: startupDisk, path: "/", symbol: "internaldrive", role: .volume)]
            rest = components(target)
        }
        for (index, name) in rest.enumerated() {
            base = base == "/" ? "/" + name : base + "/" + name
            let isLeaf = index == rest.count - 1
            let symbol = isLeaf ? leafSymbol : (index == 0 && steps[0].role == .home ? homeFolderSymbol(name) : "folder")
            steps.append(TrailSegment(name: name, path: base, symbol: symbol, role: isLeaf ? .leaf : .folder))
        }
        // The home folder or a disk itself: its one step is the thing.
        if rest.isEmpty, let only = steps.popLast() {
            steps.append(TrailSegment(name: only.name, path: only.path, symbol: only.symbol, role: .leaf))
        }
        return steps
    }

    /// The trail at every width it can take, widest first: the whole path; then the folders after the first step
    /// folded behind "…" one at a time from the left; last, the thing alone after a fold of everything above it.
    /// The first step and the thing itself go last because they are where the path starts and what it is.
    static func layouts(_ steps: [TrailSegment]) -> [[TrailElement]] {
        guard steps.count > 2 else { return [steps.map(TrailElement.segment)] }
        var out: [[TrailElement]] = [steps.map(TrailElement.segment)]
        for hidden in 1...(steps.count - 2) {
            out.append([.segment(steps[0]), .folded(Array(steps[1...hidden]))]
                       + steps[(hidden + 1)...].map(TrailElement.segment))
        }
        out.append([.folded(Array(steps.dropLast())), .segment(steps[steps.count - 1])])
        return out
    }

    /// The startup disk's own name, "Macintosh HD" on most Macs. Read once: it is the root's metadata, which no
    /// consent dialog guards.
    static let startupDisk: String = {
        let name = FileManager.default.displayName(atPath: "/")
        return name.isEmpty || name == "/" ? "Macintosh HD" : name
    }()

    private static func components(_ path: String) -> [String] {
        path.split(separator: "/").map(String.init)
    }

    private static func homeFolderSymbol(_ name: String) -> String {
        switch name {
        case "Desktop": "menubar.dock.rectangle"
        case "Documents": "doc"
        case "Downloads": "arrow.down.circle"
        case "Developer": "hammer"
        case "Library": "building.columns"
        default: "folder"
        }
    }
}

/// Where a project is, as a row of steps under its name: every step reveals itself in Finder, and the folders that
/// do not fit fold behind "…".
///
/// Deliberately not draggable, although a document's proxy icon is. The drag would carry the folder itself, and
/// dropped on a Finder window or the Desktop it copies the whole project there — a change to the disk made by a
/// slip of the pointer, in an app whose rule is that nothing changes without a preview. Copy Path is the way to
/// Terminal.
struct PathTrail: View {
    @EnvironmentObject private var model: AppModel
    let location: DiskLocation

    var body: some View {
        let steps = PathTrailModel.segments(for: location.path,
                                            leafSymbol: location.knownMissing ? "folder.badge.questionmark" : "folder.fill")
        ViewThatFits(in: .horizontal) {
            ForEach(Array(PathTrailModel.layouts(steps).enumerated()), id: \.offset) { _, layout in
                row(layout)
            }
        }
        .contextMenu { FinderMenuItems(location: location) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Location, \(FS.abbreviate(location.path))")
    }

    private func row(_ layout: [TrailElement]) -> some View {
        HStack(spacing: 1) {
            ForEach(Array(layout.enumerated()), id: \.offset) { index, element in
                if index > 0 {
                    Image(systemName: "chevron.forward")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 1)
                        .accessibilityHidden(true)
                }
                switch element {
                case .segment(let step):
                    TrailStep(step: step, missing: step.role == .leaf && location.knownMissing, help: help(for: step)) {
                        reveal(step)
                    }
                case .folded(let hidden):
                    TrailFold(hidden: hidden, reveal: reveal)
                }
            }
        }
    }

    private func reveal(_ step: TrailSegment) {
        model.reveal(step.role == .leaf ? location : DiskLocation(kind: .item, path: step.path))
    }

    private func help(for step: TrailSegment) -> String {
        step.role == .leaf ? location.revealHelp : "Reveal “\(step.name)” in Finder"
    }
}

/// One step of the trail: a symbol and an SF Mono breadcrumb name, lit in AA+ cobalt under the pointer.
private struct TrailStep: View {
    let step: TrailSegment
    let missing: Bool
    let help: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let isLeaf = step.role == .leaf
        let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: step.symbol)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(missing ? Color.caution : (isLeaf || hovered ? HerdwayTheme.accentText : Color.secondary))
                Text(step.name)
                    .font(.system(size: 11.5, weight: isLeaf ? .semibold : .regular, design: .monospaced))
                    .foregroundStyle(hovered ? HerdwayTheme.accentText : (isLeaf && !missing ? Color.primary : Color.secondary))
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background { shape.fill(HerdwayTheme.accent.opacity(hovered ? 0.12 : 0)) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .herdwayLinkPointer()
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .help(help)
        .accessibilityLabel(isLeaf ? "\(step.name), reveal in Finder" : "\(step.name) folder, reveal in Finder")
    }
}

/// The folders that did not fit, as one step whose menu lists them in path order.
private struct TrailFold: View {
    let hidden: [TrailSegment]
    let reveal: (TrailSegment) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.controlRadius, style: .continuous)
        Menu {
            ForEach(hidden) { step in
                Button { reveal(step) } label: { Label(step.name, systemImage: step.symbol) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(hovered ? HerdwayTheme.accentText : Color.secondary)
                .frame(width: 22, height: 18)
                .background { shape.fill(HerdwayTheme.accent.opacity(hovered ? 0.12 : 0)) }
                .contentShape(shape)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .help(hidden.map(\.name).joined(separator: " › "))
        .accessibilityLabel("\(Format.count(hidden.count, "folder")) not shown: \(hidden.map(\.name).joined(separator: ", "))")
    }
}
