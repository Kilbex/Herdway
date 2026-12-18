import SwiftUI

/// Quiet underlay for secondary windows.
struct HeroBackdrop: View {
    var body: some View { HerdwayTheme.canvas.accessibilityHidden(true) }
}

struct PageHeader<Accessory: View>: View {
    let title: String
    var subtitle: String? = nil
    var symbol: String? = nil
    var tint: Color = .accentColor
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let symbol { IconTile(symbol: symbol, tint: tint, size: 32) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.herdwayPageTitle).tracking(-0.5).accessibilityAddTraits(.isHeader)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            accessory()
        }
        .accessibilityElement(children: .contain)
    }
}

extension PageHeader where Accessory == EmptyView {
    init(title: String, subtitle: String? = nil, symbol: String? = nil, tint: Color = .accentColor) {
        self.init(title: title, subtitle: subtitle, symbol: symbol, tint: tint) { EmptyView() }
    }
}

// MARK: - Overview Greeting Copy

/// Salutation and live status summary line for the Overview header.
enum OverviewGreeting {
    nonisolated static func salutation(at date: Date, calendar: Calendar = .current) -> String {
        switch calendar.component(.hour, from: date) {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    nonisolated static func firstName(from fullName: String) -> String? {
        guard let first = fullName.split(whereSeparator: \.isWhitespace).first.map(String.init),
              (2...24).contains(first.count),
              first.first?.isUppercase == true,
              first.allSatisfy({ $0.isLetter || $0 == "-" || $0 == "'" }) else { return nil }
        return first
    }

    nonisolated static func title(at date: Date, fullName: String, calendar: Calendar = .current) -> String {
        let hello = salutation(at: date, calendar: calendar)
        return firstName(from: fullName).map { "\(hello), \($0)" } ?? hello
    }

    nonisolated static func status(waiting: String? = nil, runway: String? = nil, agentsInUse: Int?, liveSessions: Int?, needYou: Int?) -> String {
        var parts: [String] = []
        if let waiting { parts.append(waiting) }
        if let runway { parts.append(runway) }
        if let agentsInUse, agentsInUse > 0 { parts.append(Format.count(agentsInUse, "agent") + " in use") }
        if let liveSessions { parts.append(liveSessions == 0 ? "nothing running" : Format.count(liveSessions, "session") + " live") }
        if let needYou { parts.append(needsYouPhrase(needYou)) }
        return parts.joined(separator: " · ")
    }

    /// "nothing needs you", "1 thing needs you", "2 things need you".
    nonisolated static func needsYouPhrase(_ count: Int) -> String {
        count == 0 ? "nothing needs you" : "\(Format.count(count, "thing")) \(count == 1 ? "needs" : "need") you"
    }
}

// MARK: - Scan progress along the top edge

/// Crisp 2px static-width cobalt hairline along the top edge of the workspace, advancing by completed `ScanPhase`.
struct ScanHairline: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let total = Double(ScanPhase.allCases.count)
        let fraction = Double(ScanProgressRing.landed(model.phases)) / max(1, total)
        GeometryReader { geo in
            Rectangle()
                .fill(LinearGradient(colors: [HerdwayTheme.accent, HerdwayTheme.accentText],
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: max(24, geo.size.width * fraction), height: 2)
                .animation(reduceMotion ? nil : .snappy(duration: 0.28, extraBounce: 0), value: fraction)
        }
        .frame(height: 2)
        .opacity(model.isScanBusy ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: model.isScanBusy)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
