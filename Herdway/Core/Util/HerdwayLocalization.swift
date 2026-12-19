import Foundation
import MCPTareKit
import MemoPierKit
import QuotaPierKit

/// Concrete display languages supported across Herdway and its sibling packages.
enum HerdwayLanguage: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case en = "en"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja = "ja"
    case ko = "ko"
    case es = "es"
    case fr = "fr"
    case de = "de"

    var id: String { rawValue }

    /// Native autonym shown in the Settings language picker regardless of current UI language.
    var nativeName: String {
        switch self {
        case .en: "English"
        case .zhHans: "简体中文"
        case .zhHant: "繁體中文"
        case .ja: "日本語"
        case .ko: "한국어"
        case .es: "Español"
        case .fr: "Français"
        case .de: "Deutsch"
        }
    }

    var locale: Locale { Locale(identifier: rawValue) }

    var mcpTareLanguage: MCPTareLanguage {
        switch self {
        case .en: .en
        case .zhHans: .zhHans
        case .zhHant: .zhHant
        case .ja: .ja
        case .ko: .ko
        case .es: .es
        case .fr: .fr
        case .de: .de
        }
    }

    var quotaPierLanguage: QuotaPierLanguage {
        switch self {
        case .en: .en
        case .zhHans: .zhHans
        case .zhHant: .zhHant
        case .ja: .ja
        case .ko: .ko
        case .es: .es
        case .fr: .fr
        case .de: .de
        }
    }

    var memoPierLanguage: MemoPierLanguage {
        switch self {
        case .en: .en
        case .zhHans: .zhHans
        case .zhHant: .zhHant
        case .ja: .ja
        case .ko: .ko
        case .es: .es
        case .fr: .fr
        case .de: .de
        }
    }

    /// Parses a BCP-47 language tag, POSIX locale (e.g. `zh_CN.UTF-8`, `ja_JP`), or shorthand alias.
    static func parse(_ raw: String) -> HerdwayLanguage? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let base = trimmed.split(separator: ".", maxSplits: 1).first.map(String.init) ?? trimmed
        let withoutModifier = base.split(separator: "@", maxSplits: 1).first.map(String.init) ?? base
        let normalized = withoutModifier.replacingOccurrences(of: "_", with: "-").lowercased()
        if normalized == "c" || normalized == "posix" { return .en }
        if let exact = Self.allCases.first(where: { $0.rawValue.lowercased() == normalized }) {
            return exact
        }
        let parts = normalized.split(separator: "-").map(String.init)
        guard let primary = parts.first else { return nil }
        switch primary {
        case "en":
            return .en
        case "zh":
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return .zhHant
            }
            return .zhHans
        case "ja", "jp":
            return .ja
        case "ko", "kr":
            return .ko
        case "es":
            return .es
        case "fr":
            return .fr
        case "de":
            return .de
        default:
            return nil
        }
    }

    /// Resolves the effective display language from an explicit override, environment variables, and macOS preferences.
    static func resolve(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> HerdwayLanguage {
        if let explicit, let parsed = parse(explicit) { return parsed }
        for key in ["HERDWAY_LANG", "LC_ALL", "LC_MESSAGES", "LANG"] {
            if let value = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                let lower = value.split(separator: ".").first?.lowercased() ?? value.lowercased()
                if lower == "c" || lower == "posix" { return .en }
                if let parsed = parse(value) { return parsed }
            }
        }
        for preferred in preferredLanguages {
            if let parsed = parse(preferred) { return parsed }
        }
        return .en
    }
}

/// User preference in Settings: follow macOS system preferences or select a specific display language.
enum AppLanguageSelection: String, CaseIterable, Codable, Hashable, Sendable, Identifiable {
    case system = "system"
    case en = "en"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case ja = "ja"
    case ko = "ko"
    case es = "es"
    case fr = "fr"
    case de = "de"

    var id: String { rawValue }

    var concreteLanguage: HerdwayLanguage? {
        switch self {
        case .system: nil
        case .en: .en
        case .zhHans: .zhHans
        case .zhHant: .zhHant
        case .ja: .ja
        case .ko: .ko
        case .es: .es
        case .fr: .fr
        case .de: .de
        }
    }

    var displayName: String {
        switch self {
        case .system: HerdwayLocalization.string("System Default")
        default: concreteLanguage?.nativeName ?? rawValue
        }
    }

    static func parse(_ raw: String?) -> AppLanguageSelection {
        guard let raw else { return .system }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "system" { return .system }
        if let exact = AppLanguageSelection(rawValue: trimmed) { return exact }
        if let lang = HerdwayLanguage.parse(trimmed) {
            return AppLanguageSelection(rawValue: lang.rawValue) ?? .system
        }
        return .system
    }
}

/// Thread-safe localization runtime for Herdway. Reads compiled Apple String Catalog resources
/// (`.lproj` or `.loctable`) from the application bundle and synchronizes sibling Kilbex packages.
enum HerdwayLocalization {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _overrideLanguage: HerdwayLanguage?
    @TaskLocal private static var scopedLanguage: HerdwayLanguage?
    private nonisolated(unsafe) static var cachedLoctable: [String: [String: String]]?
    private nonisolated(unsafe) static var loctableLoaded = false
    private nonisolated(unsafe) static var cachedLprojBundles: [HerdwayLanguage: Bundle] = [:]

    /// Process-wide language override controlled by Settings (`Preferences.appLanguageSelection`).
    static var overrideLanguage: HerdwayLanguage? {
        get { lock.withLock { _overrideLanguage } }
        set { lock.withLock { _overrideLanguage = newValue } }
    }

    /// Active concrete language used for runtime formatting and non-SwiftUI copy.
    static var current: HerdwayLanguage {
        if let scoped = scopedLanguage { return scoped }
        if let explicit = overrideLanguage { return explicit }
        let env = ProcessInfo.processInfo.environment
        if let explicitEnv = env["HERDWAY_LANG"], let parsed = HerdwayLanguage.parse(explicitEnv) {
            return parsed
        }
        if HerdwayApp.isHostingTests { return .en }
        return HerdwayLanguage.resolve(environment: env, preferredLanguages: Locale.preferredLanguages)
    }

    /// Active `Locale` for SwiftUI `.environment(\.locale, ...)` and Foundation formatters.
    static var activeLocale: Locale { current.locale }

    /// Applies the user's Settings choice across Herdway and its three sibling Swift packages.
    static func apply(selection: AppLanguageSelection, persistAppleLanguages: Bool = true) {
        let concrete = selection.concreteLanguage
        overrideLanguage = concrete
        MCPTareLocalization.overrideLanguage = concrete?.mcpTareLanguage
        QuotaPierLocalization.overrideLanguage = concrete?.quotaPierLanguage
        MemoPierLocalization.overrideLanguage = concrete?.memoPierLanguage

        guard persistAppleLanguages, !HerdwayApp.isHostingTests, !Snapshotter.isScripted else { return }
        if let concrete {
            UserDefaults.standard.set([concrete.rawValue], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
    }

    /// Runs `body` with a task-isolated language override (safe under parallel Swift Testing).
    static func withLanguage<T>(_ language: HerdwayLanguage?, _ body: () throws -> T) rethrows -> T {
        try $scopedLanguage.withValue(language) {
            try MCPTareLocalization.withLanguage(language?.mcpTareLanguage) {
                try QuotaPierLocalization.withLanguage(language?.quotaPierLanguage) {
                    try MemoPierLocalization.withLanguage(language?.memoPierLanguage, body)
                }
            }
        }
    }

    /// Async counterpart to `withLanguage(_:_:)`.
    static func withLanguage<T>(_ language: HerdwayLanguage?, _ body: () async throws -> T) async rethrows -> T {
        try await $scopedLanguage.withValue(language) {
            try await body()
        }
    }

    /// Looks up a localized string by its English source key in `Localizable.xcstrings`
    /// (compiled into `Localizable.loctable` or `<lang>.lproj/Localizable.strings`).
    static func string(_ key: String, language: HerdwayLanguage? = nil) -> String {
        let lang = language ?? current
        if let resolved = lookup(key: key, in: lang) {
            return resolved
        }
        if lang != .en, let fallback = lookup(key: key, in: .en) {
            return fallback
        }
        return key
    }

    /// Formats a localized template string using printf-style positional or sequential arguments.
    static func format(_ key: String, language: HerdwayLanguage? = nil, _ arguments: CVarArg...) -> String {
        let lang = language ?? current
        let template = string(key, language: lang)
        return String(format: template, locale: lang.locale, arguments: arguments)
    }

    /// Localized pluralized count helper backing `Format.count(_:_:_:)`.
    /// Preserves exact English output when active language is `.en`.
    static func localizedCount(
        _ n: Int,
        singular: String,
        plural: String? = nil,
        language: HerdwayLanguage? = nil
    ) -> String {
        let lang = language ?? current
        if lang == .en {
            return "\(n) " + (n == 1 ? singular : (plural ?? singular + "s"))
        }
        // Handle dynamic agent-prefixed patterns such as "cached Claude Code record".
        if singular.hasPrefix("cached "), singular.hasSuffix(" record") {
            let agent = String(singular.dropFirst("cached ".count).dropLast(" record".count))
            let key = n == 1 ? "count.one.cached_agent_record" : "count.other.cached_agent_record"
            if let template = lookup(key: key, in: lang) {
                return String(format: template, locale: lang.locale, n, agent)
            }
        }
        if singular.hasPrefix("cached "), singular.hasSuffix(" session") {
            let agent = String(singular.dropFirst("cached ".count).dropLast(" session".count))
            let key = n == 1 ? "count.one.cached_agent_session" : "count.other.cached_agent_session"
            if let template = lookup(key: key, in: lang) {
                return String(format: template, locale: lang.locale, n, agent)
            }
        }
        let formKey = n == 1 ? "count.one.\(singular)" : "count.other.\(singular)"
        if let template = lookup(key: formKey, in: lang) {
            return String(format: template, locale: lang.locale, n)
        }
        if let fallbackTemplate = lookup(key: "count.other.\(singular)", in: lang) {
            return String(format: fallbackTemplate, locale: lang.locale, n)
        }
        return "\(n) " + (n == 1 ? singular : (plural ?? singular + "s"))
    }

    private static let missingSentinel = "\u{0000}__HERDWAY_L10N_MISSING__\u{0000}"

    private static func lookup(key: String, in language: HerdwayLanguage) -> String? {
        if let table = loctable() {
            if let value = table[language.rawValue]?[key] {
                return value
            }
            if let value = table[language.rawValue.replacingOccurrences(of: "-", with: "_")]?[key] {
                return value
            }
        }
        if let bundle = lprojBundle(for: language) {
            let resolved = bundle.localizedString(forKey: key, value: missingSentinel, table: "Localizable")
            if resolved != missingSentinel {
                return resolved
            }
        }
        return nil
    }

    private static func lprojBundle(for language: HerdwayLanguage) -> Bundle? {
        lock.withLock {
            if let cached = cachedLprojBundles[language] {
                return cached
            }
            let candidates = [
                language.rawValue,
                language.rawValue.replacingOccurrences(of: "-", with: "_"),
            ]
            for candidate in candidates {
                if let path = Bundle.main.path(forResource: candidate, ofType: "lproj"),
                   let bundle = Bundle(path: path) {
                    cachedLprojBundles[language] = bundle
                    return bundle
                }
            }
            return nil
        }
    }

    private static func loctable() -> [String: [String: String]]? {
        lock.withLock {
            if loctableLoaded { return cachedLoctable }
            loctableLoaded = true
            guard let url = Bundle.main.url(forResource: "Localizable", withExtension: "loctable"),
                  let data = try? Data(contentsOf: url),
                  let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let localizations = raw["localizations"] as? [String: [String: String]]
            else {
                return nil
            }
            cachedLoctable = localizations
            return localizations
        }
    }
}

typealias HerdwayL10n = HerdwayLocalization
