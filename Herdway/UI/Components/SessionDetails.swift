import SwiftUI

/// A single, quiet way past a partial background read. It lives above the selected conversation so the
/// person can discover it without opening the wider inspector first.
struct SessionDetailsView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var controller: SessionDetailController
    let session: SessionRecord
    var showDetails: () -> Void

    private var state: SessionDetailController.State? { controller.state(for: session) }
    private var phase: SessionDetailController.Phase? { state?.phase }
    private var isBusy: Bool { state?.isBusy == true }
    private var readAt: Date? { session.detailsReadAt ?? state?.readAt }

    var body: some View {
        if SessionDetailController.isEligible(session) || state != nil || session.detailsReadAt != nil {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(phase == .failed ? Color.caution : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.callout.weight(.semibold))
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if phase == .reading, let progress = state?.progress {
                        ProgressView(value: progress.fraction)
                            .progressViewStyle(.linear)
                            .accessibilityLabel("Reading session history")
                            .accessibilityValue("\(Int(progress.fraction * 100)) percent")
                    }
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                action.fixedSize()
            }
            .pageGutter().padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HerdwayTheme.surface)
            .overlay(alignment: .bottom) { Divider() }
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private var action: some View {
        if isBusy {
            Button("Cancel") {
                model.cancelSessionDetails()
                HerdwayAccessibility.announce("Reading cancelled. Existing session evidence is still available.")
            }
            .buttonStyle(.bordered).controlSize(.small)
            .accessibilityHint("Stops reading this session's saved history")
        } else if session.transcriptFullyParsed {
            Button("View details", action: showDetails)
                .buttonStyle(.bordered).controlSize(.small)
                .help("Open the recorded ending, changed files and commands for this session")
        } else {
            Button { model.loadSessionDetails(for: session) } label: {
                Label(phase == .failed || phase == .cancelled ? "Try again" : "Load session details",
                      systemImage: "arrow.down.doc")
            }
            .buttonStyle(.bordered).controlSize(.small)
            .help("Read this session's saved local history to recover its recorded ending, file changes and commands")
        }
    }

    private var symbol: String {
        switch phase {
        case .queued, .reading: "doc.text.magnifyingglass"
        case .loaded: "checkmark.circle"
        case .failed: "exclamationmark.circle"
        case .cancelled: "pause.circle"
        case nil: session.transcriptFullyParsed ? "checkmark.circle" : "doc.text.magnifyingglass"
        }
    }

    private var title: String {
        switch phase {
        case .queued: "Session details queued"
        case .reading: "Reading saved history"
        case .loaded: "Session details loaded"
        case .failed: "Could not load details"
        case .cancelled: "Reading cancelled"
        case nil: session.transcriptFullyParsed ? "Session details loaded" : "Partial history"
        }
    }

    private var detail: String {
        switch phase {
        case .queued: return "Waiting for the current scan to finish. You can still read or resume this session."
        case .reading:
            guard let progress = state?.progress else { return "Reading this session's local history…" }
            return "\(Format.bytes(Int64(clamping: progress.bytesRead))) of \(Format.bytes(Int64(clamping: progress.totalBytes))) · read locally"
        case .failed: return state?.message ?? "The saved history could not be read. Try again."
        case .cancelled: return "Existing evidence is still available. Read the saved history whenever you need its details."
        case .loaded, nil:
            if session.transcriptFullyParsed {
                return readAt.map { "Read \(Format.date($0)). Git's answers carry their own check time." }
                    ?? "Recorded changes and ending are available in Details."
            }
            return "Read the full local history (\(Format.bytes(session.transcriptBytes))) to see recorded changes and how the session ended."
        }
    }
}
