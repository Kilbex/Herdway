import Foundation

enum Format {
    /// Each unit's upper bound is where its rounding would print the next unit's first value: 999,500 tokens
    /// is "1.00M", not "1000K", and 99,950 is "100K", not "100.0K".
    static func tokens(_ n: Int) -> String {
        // A shortfall in the same units as a count: the Doctor's unattributed startup tokens go negative where its named
        // items over-estimate, and "-12345 unattributed" was printed beside "12.3K" for the same quantity.
        if n < 0 { return "-" + tokens(n == .min ? .max : -n) }
        switch n {
        case ..<1000: return "\(n)"
        case ..<99_950: return String(format: "%.1fK", Double(n) / 1000)
        case ..<999_500: return String(format: "%.0fK", Double(n) / 1000)
        case ..<9_995_000: return String(format: "%.2fM", Double(n) / 1_000_000)
        case ..<999_500_000: return String(format: "%.0fM", Double(n) / 1_000_000)
        default: return String(format: "%.2fB", Double(n) / 1_000_000_000)
        }
    }

    static func tokens(_ n: Int64) -> String { tokens(Int(n)) }

    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowsNonnumericFormatting = false
        return f.string(fromByteCount: n)
    }

    /// Bounded like `tokens`: $9.996 is "$10", as $10 is, not "$10.00"; and $0.00996 is "$0.01", not "$0.0100".
    static func usd(_ v: Double) -> String {
        guard v.isFinite else { return "—" }
        if v == 0 { return "$0" }
        let sign = v < 0 ? "-" : ""
        let mag = abs(v)
        if mag < 0.00995 { return sign + String(format: "$%.4f", mag) }
        if mag < 9.995 { return sign + String(format: "$%.2f", mag) }
        // Grouped the way the decimals above are written, not the way this Mac's region writes numbers: on a
        // Mac set to Germany, the Netherlands or Brazil `.formatted()` alone gave "$1.235" for $1,235 — beside
        // "$1.50" in the same column, which reads as a dollar and a half.
        return sign + "$" + mag.rounded().clampedInt.formatted(.number.grouping(.automatic).locale(Locale(identifier: "en_US")))
    }

    /// A share as a percentage. Non-finite input — a ratio taken against a window an agent reported as zero —
    /// used to render as "inf%"; there is no share to state, so say so.
    static func percent(_ fraction: Double, digits: Int = 0) -> String {
        guard fraction.isFinite else { return "—" }
        return String(format: "%.\(digits)f%%", fraction * 100)
    }

    /// A share someone typed into a setting, as they typed it: 0.015 is "1.5%", not the "2%" `percent` rounds it
    /// to. A listing budget of 1.5 % described as 2 % sat beside a "Raise budget to 2%" button that looked like it
    /// would change nothing.
    static func settingPercent(_ fraction: Double) -> String {
        guard fraction.isFinite else { return "—" }
        let hundredths = (fraction * 10_000).rounded()
        let digits = hundredths.truncatingRemainder(dividingBy: 100) == 0 ? 0 : hundredths.truncatingRemainder(dividingBy: 10) == 0 ? 1 : 2
        return percent(fraction, digits: digits)
    }

    /// The same rule as `tokens`: 0.9996 s is "1.0 s" rather than "1000 ms", 59.96 s is "1 min" rather than
    /// "60.0 s", and 59 min 40 s is "1.0 h" rather than "60 min".
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "—" }
        let sign = seconds < 0 ? "-" : ""
        let mag = abs(seconds)
        if mag < 0.9995 { return sign + String(format: "%.0f ms", mag * 1000) }
        if mag < 59.95 { return sign + String(format: "%.1f s", mag) }
        if mag < 3570 { return sign + String(format: "%.0f min", mag / 60) }
        if mag < 86_220 { return sign + String(format: "%.1f h", mag / 3600) }
        return sign + String(format: "%.1f d", mag / 86400)
    }

    /// 999.7 ms is "1.00 s", not "1000 ms": the same boundary rule as `tokens` and `duration`.
    static func millis(_ ms: Double) -> String {
        if ms < 1 { return "<1 ms" }
        if ms < 999.5 { return String(format: "%.0f ms", ms) }
        return String(format: "%.2f s", ms / 1000)
    }

    private static let relativeLock = NSLock()
    private nonisolated(unsafe) static var relativeFormatters: [HerdwayLanguage: RelativeDateTimeFormatter] = [:]

    private static func relativeFormatter(for language: HerdwayLanguage) -> RelativeDateTimeFormatter {
        relativeLock.withLock {
            if let existing = relativeFormatters[language] { return existing }
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .abbreviated
            f.locale = language.locale
            relativeFormatters[language] = f
            return f
        }
    }

    static var relative: RelativeDateTimeFormatter {
        relativeFormatter(for: HerdwayLocalization.current)
    }

    /// `to` is the instant to measure from, so a caller that already holds one clock does not introduce a
    /// second. Everything about a quota reading is taken at `QuotaReading.now`, and a clause rendered against
    /// `Date()` instead could contradict the guard that allowed it — see `OverviewVerdict.quotaSentence`.
    static func relative(_ date: Date?, to now: Date = Date()) -> String {
        guard let date else { return HerdwayL10n.string("never") }
        // The formatter has no word for "this second": it says "in 0s" for anything under one, which reads as a
        // time still to come — "sampled in 0s" under the Live Runtime header, "Undone in 0s" after an Undo.
        if abs(date.timeIntervalSince(now)) < 1 { return HerdwayL10n.string("just now") }
        let lang = HerdwayLocalization.current
        return relativeLock.withLock {
            let f: RelativeDateTimeFormatter
            if let existing = relativeFormatters[lang] {
                f = existing
            } else {
                let created = RelativeDateTimeFormatter()
                created.unitsStyle = .abbreviated
                created.locale = lang.locale
                relativeFormatters[lang] = created
                f = created
            }
            return f.localizedString(for: date, relativeTo: now)
        }
    }

    private static let dateLock = NSLock()
    private nonisolated(unsafe) static var cachedDateFormatters: [String: DateFormatter] = [:]

    private static func cachedFormatter(_ key: String, build: (Locale) -> DateFormatter) -> DateFormatter {
        let lang = HerdwayLocalization.current
        let fullKey = "\(lang.rawValue)|\(key)"
        return dateLock.withLock {
            if let existing = cachedDateFormatters[fullKey] { return existing }
            let locale = lang == .en ? Locale.current : lang.locale
            let f = build(locale)
            cachedDateFormatters[fullKey] = f
            return f
        }
    }

    static var dateTime: DateFormatter {
        cachedFormatter("dateTime") { locale in
            let f = DateFormatter(); f.locale = locale; f.dateStyle = .medium; f.timeStyle = .short; return f
        }
    }

    static func date(_ d: Date?) -> String { d.map { dateTime.string(from: $0) } ?? "—" }

    /// Time of day only, for a label that has no room for a date. Used by the menu-bar title, which states
    /// the cache clock only while the reading is younger than the ambiguity window; anything older says how
    /// long ago instead, through `Format.relative`.
    static var clockTime: DateFormatter {
        cachedFormatter("clockTime") { locale in
            let f = DateFormatter(); f.locale = locale; f.dateStyle = .none; f.timeStyle = .short; return f
        }
    }

    static func clock(_ d: Date?, calendar: Calendar = .current) -> String {
        d.map { formatted($0, using: clockTime, calendar: calendar) } ?? "—"
    }

    /// Keep the printed date and clock in the calendar used to decide "Today" or "Yesterday".
    /// Copy only for a different calendar; never mutate the shared formatters during a read.
    private static func formatted(_ date: Date, using formatter: DateFormatter, calendar: Calendar) -> String {
        if formatter.calendar == calendar, formatter.timeZone == calendar.timeZone {
            return formatter.string(from: date)
        }
        let local = formatter.copy() as! DateFormatter
        local.calendar = calendar
        local.timeZone = calendar.timeZone
        return local.string(from: date)
    }

    private static func template(_ t: String) -> DateFormatter {
        cachedFormatter("tpl:\(t)") { locale in
            let f = DateFormatter(); f.locale = locale; f.setLocalizedDateFormatFromTemplate(t); return f
        }
    }
    static var weekday: DateFormatter { template("EEE") }
    static var monthDay: DateFormatter { template("MMMd") }
    static var monthDayYear: DateFormatter { template("yMMMd") }

    /// A date the way a list sorted by date wants it: "Today, 4:02 AM", "Yesterday, 11:41 PM", "Wed, 9:12 PM"
    /// inside the week, "Sep 3, 9:12 PM" inside the year, "Sep 3, 2025" before it. `date(_:)` is the full form,
    /// for the hover beside it. `now` and `calendar` are parameters so a test can pin both.
    static func shortDate(_ d: Date?, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let d else { return "—" }
        let time = clock(d, calendar: calendar)
        if calendar.isDate(d, inSameDayAs: now) { return HerdwayL10n.format("Today, %@", time) }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: yesterday) {
            return HerdwayL10n.format("Yesterday, %@", time)
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: d), to: calendar.startOfDay(for: now)).day ?? .max
        if days >= 0 && days < 7 { return formatted(d, using: weekday, calendar: calendar) + ", " + time }
        if calendar.component(.year, from: d) == calendar.component(.year, from: now) {
            return formatted(d, using: monthDay, calendar: calendar) + ", " + time
        }
        return formatted(d, using: monthDayYear, calendar: calendar)
    }

    static func count(_ n: Int, _ singular: String, _ plural: String? = nil) -> String {
        HerdwayLocalization.localizedCount(n, singular: singular, plural: plural)
    }

    /// A project path as a name, or `nil` when the path names no project.
    ///
    /// An empty path is not an empty name: `URL(fileURLWithPath: "")` resolves against the *process's working
    /// directory*, so its `lastPathComponent` is whatever that directory is called. For an app launched from
    /// the Finder that is `/`, and on 2026-09-20 `/` is what the Overview's third headline sentence printed —
    /// "the largest share went to /" — for a machine where 92 % of Codex sessions had reached the cache with
    /// no project path at all. Launched from a shell it would have printed the name of that shell's directory
    /// instead, which is worse: a real folder name that has nothing to do with the session.
    ///
    /// So the emptiness is caught before any URL is built. The root is refused too: an agent run in `/` is
    /// indistinguishable here from one whose directory was never recorded, and "your tokens went to /" tells
    /// the reader nothing either way. The second check catches what the first cannot — `"//"` trims to
    /// something non-empty that is not `"/"`, and resolves to the root all the same.
    static func projectName(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "/" else { return nil }
        let name = URL(fileURLWithPath: trimmed).lastPathComponent
        return (name.isEmpty || name == "/") ? nil : name
    }

    /// A project path as a name, or `fallback` — for a table cell or a label, where a blank is read as a bug
    /// and the sentence around it has no room to explain. A sentence that can say more should use
    /// `projectName(_:)` and say it.
    static func projectName(_ path: String, fallback: String) -> String { projectName(path) ?? fallback }

    /// "A", "A and B", "A, B and C" — the way the rest of the app's sentences join names, with no serial comma.
    /// `conjunction` is "or" for a choice: "run Claude Code or Codex".
    static func list(_ items: [String], conjunction: String = "and") -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default:
            let lang = HerdwayLocalization.current
            if lang == .en {
                return items.dropLast().joined(separator: ", ") + " \(conjunction) " + items[items.count - 1]
            }
            let sep: String
            let joiner: String
            let isOr = conjunction == "or"
            switch lang {
            case .zhHans, .zhHant:
                sep = "、"
                joiner = isOr ? "或" : "和"
            case .ja:
                sep = "、"
                joiner = isOr ? "または" : "と"
            case .ko:
                sep = ", "
                joiner = isOr ? " 또는 " : " 및 "
            case .es:
                sep = ", "
                joiner = isOr ? " o " : " y "
            case .fr:
                sep = ", "
                joiner = isOr ? " ou " : " et "
            case .de:
                sep = ", "
                joiner = isOr ? " oder " : " und "
            case .en:
                sep = ", "
                joiner = " \(conjunction) "
            }
            return items.dropLast().joined(separator: sep) + joiner + items[items.count - 1]
        }
    }
}

extension Double {
    /// `Int(self)` traps on a value that is not finite or that falls outside `Int`'s range, and every number
    /// Herdway converts came out of a file some agent wrote: `startup_timeout_sec = inf` in a `config.toml`,
    /// `"percent": 1e300` in a cached quota block, a hand-edited `settings.json`. JSON cannot even express
    /// infinity and TOML can, but `1e300` is valid in both and is already outside the range — so the
    /// conversion is clamped rather than trusted. NaN has no integer at all and becomes 0.
    var clampedInt: Int {
        if isNaN { return 0 }
        if self >= 9.2e18 { return Int.max }
        if self <= -9.2e18 { return Int.min }
        return Int(self)
    }
}

extension Date {
    /// A moment a record gives as a number of seconds since 1970, or nil where that number cannot be one: not finite,
    /// not after 1970, or past 9999-12-31T23:59:59Z — protobuf's own bound for a `Timestamp`. Such a number is a
    /// corrupt value, not a date: `"resetsAt": 1e300` or a Cursor `createdAt` of the same became a date 1e297 seconds
    /// out, and the first `Int(...)` it reached — an event id, a git signature — trapped, on every scan after.
    init?(recordedSeconds seconds: Double) {
        guard seconds.isFinite, seconds > 0, seconds <= 253_402_300_799 else { return nil }
        self.init(timeIntervalSince1970: seconds)
    }
}
