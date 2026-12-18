import SwiftUI

/// The change, before it is made: the file, the lines, the effect, and the way back.
///
/// One sheet for every action that changes local state — a Doctor fix, an enable/disable button in
/// Inventory, a Trash move, a process stop. It shows the plan `FixPlanner` computed and applies exactly that
/// plan; a file that changed in between is refused by the planner and the sheet shows the fresh preview with
/// a notice instead. Return applies, Escape cancels. Nothing here forecasts a result: the number the finding
/// is about is shown as it is measured now, and the card re-measures it after the change.
struct ChangePreviewSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let plan: FixPlan
    @State private var applying = false

    private var destructive: Bool { plan.fix.destructive || !plan.processes.isEmpty || !plan.trash.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 20).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HerdwayTheme.surface)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let notice = model.previewNotice {
                        Label(notice, systemImage: "arrow.clockwise.circle")
                            .font(.callout).foregroundStyle(.caution).fixedSize(horizontal: false, vertical: true)
                    }
                    if plan.changesNothing {
                        Label("Nothing would change: the files and processes are already in the state this asks for.", systemImage: "checkmark.circle")
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let change = plan.capabilityChange { capabilitySection(change) }
                    if !plan.links.isEmpty { linkSection }
                    ForEach(plan.files) { fileSection($0) }
                    if !plan.trash.isEmpty { trashSection }
                    if !plan.processes.isEmpty { processSection }
                    effectSection
                    // A Trash or process plan already lists what it touches, sizes and all; the metric line
                    // would repeat the list in fewer words.
                    if plan.trash.isEmpty, plan.processes.isEmpty, !measurements.isEmpty { measurementSection }
                    recoverySection
                }
                .padding(20)
            }
            Divider()
            footer
                .padding(.horizontal, 20).padding(.vertical, 14)
                .background(HerdwayTheme.surface)
        }
        .frame(minWidth: 560, idealWidth: 660, maxWidth: 820, minHeight: 380, idealHeight: 560, maxHeight: 820)
        .background(HerdwayTheme.canvas)
        .interactiveDismissDisabled(applying)
    }

    // MARK: - Sections

    private func capabilitySection(_ change: CapabilityChange) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Tool and scope")
            Text(change.scopeText).font(.callout.weight(.medium))
            Text(change.key).font(.caption.monospaced()).textSelection(.enabled)
            if let project = change.project {
                Text("Opened from \(FS.abbreviate(project)). The destination retains its \(change.scope.displayName.lowercased()) scope.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if change.scope == .user {
                Text("Applies to user configuration in every project; project or managed settings may override it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !change.affectedProjects.isEmpty {
                DisclosureGroup(Self.projectsInScope(change.affectedProjects.count)) {
                    ForEach(change.affectedProjects, id: \.self) { Text(FS.abbreviate($0)).font(.caption.monospaced()) }
                }
            }
            if !change.sharedConsumers.isEmpty {
                Text("The skill file is also read by \(change.sharedConsumers.map(\.displayName).joined(separator: ", ")). This switch changes \(change.agent.displayName)'s configuration; it does not edit the shared skill.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if change.kind == .plugin {
                Text("Changes the whole plugin" + (change.componentKinds.isEmpty ? "." : ": " + change.componentKinds.joined(separator: ", ") + "."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let reason = change.blockedReason { Label(reason, systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.caution) }
            Text(change.reloadInstruction).font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            IconTile(symbol: symbol, tint: destructive ? .critical : .accentColor, size: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(plan.fix.label).font(.system(size: 18, weight: .semibold)).tracking(-0.3)
                if let finding = plan.finding {
                    Text(finding.title).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                } else {
                    Text(Self.summaryLine(plan)).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
    }

    private var symbol: String {
        switch plan.fix.kind {
        case .trash, .trashMany: "trash"
        case .terminateProcess, .terminateProcesses: "stop.circle"
        case .writeFile: "doc.text"
        case .linkSkills: "link"
        default: "slider.horizontal.3"
        }
    }

    /// The header's line when there is no finding to quote, counted from what would actually change.
    ///
    /// It counted every planned file, and the planner keeps one whose bytes would stay exactly as they are — an
    /// equivalent rule already in place — so "1 file would change" stood over "Nothing would change". A Trash item
    /// already gone and a process no longer running are the same case, and are not counted either.
    nonisolated static func summaryLine(_ plan: FixPlan) -> String {
        let files = plan.files.filter { $0.before != $0.after }.count
        if !plan.links.isEmpty {
            return Format.count(plan.links.count, "link") + " to make" + (files > 0 ? " · " + Format.count(files, "file") + " would change" : "")
        }
        if files > 0 { return Format.count(files, "file") + " would change" }
        let trash = plan.trash.filter(\.exists).count
        if trash > 0 { return "\(Format.count(trash, "item")) · \(Format.bytes(plan.trashBytes)) to the Trash" }
        let processes = plan.processes.filter(\.running).count
        if processes > 0 { return Format.count(processes, "process", "processes") + " to stop" }
        return "No change"
    }

    /// "1 known project folder in scope": written out by hand, the noun kept its plural at one.
    nonisolated static func projectsInScope(_ count: Int) -> String {
        Format.count(count, "known project folder") + " in scope"
    }

    private func fileSection(_ change: FixPlan.FileChange) -> some View {
        let diff = change.diff
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: change.creates ? "doc.badge.plus" : "doc.text").foregroundStyle(.secondary)
                Text(FS.abbreviate(change.path)).font(.herdwayMono).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if change.creates {
                    Text("new file").font(.herdwayMono).foregroundStyle(.positive)
                } else if diff.isEmpty {
                    Text("unchanged").font(.herdwayMono).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 5) {
                        Text("+\(diff.added)").foregroundStyle(.positive)
                        Text("−\(diff.removed)").foregroundStyle(.critical)
                    }
                    .font(.herdwayMono.monospacedDigit())
                    .help("\(Format.count(diff.added, "line")) added, \(Format.count(diff.removed, "line")) removed; everything else in the file stays as it is")
                }
            }
            if let destination = change.resolvedPath, destination != change.path {
                resolvedDestination(destination)
            }
            if !diff.isEmpty { DiffView(diff: diff) }
        }
    }

    private func resolvedDestination(_ path: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Resolved destination").font(.caption).foregroundStyle(.secondary)
            Text(verbatim: path).font(.callout.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var trashSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("To the Trash", detail: "\(Format.count(plan.trash.count, "item")) · \(Format.bytes(plan.trashBytes))")
            ForEach(plan.trash) { item in
                HStack(spacing: 8) {
                    Image(systemName: item.isDirectory ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 16)
                    Text(FS.abbreviate(item.path)).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text(item.exists ? Format.bytes(item.bytes) : "already gone").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if let parent = item.location?.resolvedParent, parent != (item.path as NSString).deletingLastPathComponent {
                    resolvedDestination((parent as NSString).appendingPathComponent((item.path as NSString).lastPathComponent))
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }

    private var linkSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("New links", detail: Format.count(plan.links.count, "link"))
            ForEach(plan.links) { link in
                HStack(spacing: 8) {
                    Image(systemName: "link").foregroundStyle(.secondary).frame(width: 16)
                    Text(FS.abbreviate(link.path)).font(.herdwayMono).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text("→ " + link.target).font(.herdwayMono).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }

    private var processSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("To stop", detail: Format.count(plan.processes.count, "process", "processes"))
            ForEach(plan.processes) { p in
                HStack(spacing: 8) {
                    Text(verbatim: String(p.pid)).font(.herdwayMono.monospacedDigit()).foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                    Text(p.command).font(.herdwayMono).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    Spacer(minLength: 8)
                    if !p.running { Text("no longer running").font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.cardRadius))
    }

    private var effectSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("What this does")
            Text(plan.effect).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The numbers the finding is about, as measured now. Re-measured after the change by the card.
    private var measurements: [(label: String, value: FixValue)] {
        let source = model.metricSource()
        return FixMetric.forFix(plan.fix, finding: plan.finding)
            .filter { $0.kind != .findingOpen }
            .compactMap { m in m.sample(from: source).map { (m.label, $0) } }
    }

    private var measurementSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Now", detail: "re-measured after the change")
            ForEach(Array(measurements.enumerated()), id: \.offset) { _, m in
                HStack(spacing: 8) {
                    Text(m.label).font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Text(m.value.text + (m.value.share.map { " · \(Format.percent($0)) of budget" } ?? ""))
                        .font(.callout.monospacedDigit())
                    Text(m.value.confidence == .measured ? "measured" : "estimated").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var recoverySection: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: plan.recovery.symbol)
                .foregroundStyle({ if case .none = plan.recovery { return Color.caution } else { return HerdwayTheme.accentText } }())
            Text(plan.recoveryText).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(WorkspaceSurface(radius: Metrics.tileRadius))
    }

    private func sectionTitle(_ title: String, detail: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title.uppercased()).font(.herdwayEyebrow).tracking(0.8).foregroundStyle(.secondary)
            if let detail { Text(detail).font(.caption).foregroundStyle(.tertiary) }
            Spacer(minLength: 0)
        }
    }

    private var footer: some View {
        HStack {
            Text("Nothing changes until you apply.").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Cancel") { model.previewNotice = nil; dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(applying)
            Button(applying ? "Applying…" : "Apply") {
                applying = true
                Task { await model.applyPendingChange(plan); applying = false }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .tint(destructive ? Color.critical : nil)
            .disabled(applying || plan.changesNothing || plan.capabilityChange?.blockedReason != nil)
        }
    }
}

/// The hunks of a `LineDiff`, drawn as a diff is drawn everywhere: a gutter of line numbers, `+` and `−`
/// rows tinted, unchanged context in the secondary colour, a rule between hunks.
struct DiffView: View {
    let diff: LineDiff

    var body: some View {
        // Vertical only: in a two-axis scroll view a `maxWidth: .infinity` frame resolves to the content's
        // own width and the diff floated to the centre of the box. Config lines are short; a long one
        // truncates at the tail and stays selectable.
        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(diff.hunks.enumerated()), id: \.offset) { index, hunk in
                    if index > 0 {
                        Text("···").font(.caption.monospaced()).foregroundStyle(.tertiary).padding(.vertical, 2).padding(.leading, 8)
                    }
                    ForEach(hunk.lines) { line in row(line) }
                }
            }
            .padding(.vertical, 6)
            // Content narrower than the scroll view is centred by default; a diff reads from the left.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 260)
        .background(HerdwayTheme.surface, in: RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: Metrics.tileRadius, style: .continuous).strokeBorder(HerdwayTheme.border) }
        .accessibilityLabel("\(Format.count(diff.added, "line")) added, \(Format.count(diff.removed, "line")) removed")
    }

    private func row(_ line: LineDiff.Line) -> some View {
        let tint: Color = switch line.op { case .add: .positive; case .remove: .critical; case .same: .clear }
        let marker = switch line.op { case .add: "+"; case .remove: "−"; case .same: " " }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                Text(line.oldNumber.map(String.init) ?? "").frame(width: 34, alignment: .trailing).foregroundStyle(.tertiary)
                Text(line.newNumber.map(String.init) ?? "").frame(width: 34, alignment: .trailing).foregroundStyle(.tertiary)
                Text(marker).frame(width: 18).foregroundStyle(line.op == .add ? Color.positive : line.op == .remove ? Color.critical : Color.secondary)
                Text(line.text.isEmpty ? " " : line.text).textSelection(.enabled).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
            }
            if let note = line.endingNote {
                Text(note).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .padding(.leading, 86)
            }
        }
        .font(.herdwayMono)
        .foregroundStyle(line.op == .same ? Color.secondary : Color.primary)
        .padding(.vertical, 1.5).padding(.trailing, 8)
        .background(tint.opacity(0.11))
    }
}
