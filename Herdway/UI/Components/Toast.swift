import SwiftUI

/// The one line that says what just happened, at the foot of the window.
///
/// It used to appear and vanish in place with no motion, and to vanish after five seconds whether or not the
/// pointer was on it — so a notice being read, or its message being selected to copy, went away underneath the
/// reader. It now slides up and down, waits while the pointer rests on it, and, when the notice is about a change
/// Herdway wrote a backup for, offers Undo right there: the Doctor card had that button, but a switch flipped in
/// Inventory had no card to carry it.
struct ToastBanner: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovered = false

    /// How long a notice stays once the pointer is not on it. Errors stay until dismissed, as they always did.
    static let dwell: Duration = .seconds(5)

    private var message: String? { model.lastError ?? model.actionNotice }
    private var isError: Bool { model.lastError != nil }

    /// The outcome the notice can undo, while its backup can still be restored in one click.
    private var undoable: FixOutcome? {
        guard !isError, let id = model.noticeRecordID,
              let outcome = model.outcomes.first(where: { $0.recordID == id }) else { return nil }
        switch outcome.undo {
        case .available, .unchecked: return outcome
        default: return nil
        }
    }

    private struct DwellKey: Equatable {
        var serial: Int
        var suppressedByError: Bool
    }

    var body: some View {
        ZStack {
            if let message {
                banner(message).id(message)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? .easeInOut(duration: 0.15) : .snappy(duration: 0.28, extraBounce: 0), value: message)
        .padding(20)
        .task(id: DwellKey(serial: model.noticeSerial, suppressedByError: isError)) {
            guard !isError, model.actionNotice != nil else { return }
            let serial = model.noticeSerial
            do { try await Task.sleep(for: Self.dwell) } catch { return }
            // Held while the pointer is on it: a notice someone is reading is not one to take away.
            while hovered {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            }
            model.expireNotice(postedAs: serial)
        }
    }

    private func banner(_ message: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        return HStack(spacing: 12) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isError ? Color.caution : Color.positive)
                .symbolEffect(.bounce, value: reduceMotion ? "" : message)
            Text(message).font(.callout).textSelection(.enabled).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .help(message)
            if let outcome = undoable {
                Button("Undo") { undo(outcome) }
                    .buttonStyle(.inlineLink).font(.callout.weight(.semibold))
                    .help("Restore the backup Herdway wrote before this change")
            }
            Button {
                if isError {
                    model.lastError = nil
                } else {
                    model.actionNotice = nil
                    model.noticeRecordID = nil
                }
            } label: {
                Image(systemName: "xmark").font(.caption.weight(.semibold)).frame(width: 18, height: 18)
            }
            .buttonStyle(.borderless).foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .frame(maxWidth: 620)
        .background(reduceTransparency ? AnyShapeStyle(HerdwayTheme.surface) : AnyShapeStyle(.regularMaterial), in: shape)
        .overlay {
            shape.strokeBorder(isError ? Color.caution.opacity(0.45) : HerdwayTheme.border,
                               lineWidth: contrast == .increased ? 1.5 : 1)
        }
        .shadow(color: .black.opacity(contrast == .increased ? 0 : 0.14), radius: 14, y: 6)
        .onHover { hovered = $0 }
        // A banner taken away under the pointer — by its own dismiss button or Undo — never reports that the pointer left,
        // and `hovered` outlives it: the next notice then waited out its five seconds and, still "hovered", kept waiting.
        .onDisappear { hovered = false }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isStaticText)
    }

    private func undo(_ outcome: FixOutcome) {
        guard let record = model.fixRecords.first(where: { $0.id == outcome.recordID }) else { return }
        model.noticeRecordID = nil
        Task { await model.undo(record) }
    }
}

extension AppModel {
    /// Takes down the notice a dwell timer was started for, and only that one.
    ///
    /// A sleep that has already finished does not throw when its task is cancelled afterwards, and the task is only
    /// cancelled when SwiftUI next updates the view. A notice posted in between — a second Copy Path five seconds
    /// after the first — was cleared by the first one's timer the moment it appeared, its Undo with it.
    func expireNotice(postedAs serial: Int) {
        guard noticeSerial == serial else { return }
        actionNotice = nil
        noticeRecordID = nil
    }
}
