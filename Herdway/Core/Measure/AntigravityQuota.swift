import Foundation
import QuotaPierKit

typealias AntigravityQuotaTrigger = QuotaPierKit.AntigravityQuotaTrigger
typealias AntigravityQuotaPolicy = QuotaPierKit.AntigravityQuotaPolicy

enum AntigravityQuota {
    static let minimumVersion = QuotaPierKit.AntigravityQuota.minimumVersion
    typealias Failure = QuotaPierKit.AntigravityQuota.Failure

    private static var cacheFile: URL { FS.cachesDirectory.appending(path: "antigravity-quota-v1.json") }

    static func executable(for status: AgentStatus?) -> String? {
        guard status?.kind == .antigravity, let path = status?.cliPath, !path.hasSuffix(".app") else { return nil }
        return path
    }

    static func save(_ windows: [QuotaWindow], to file: URL? = nil) {
        installHerdwayQuotaIOHooks()
        QuotaPierKit.AntigravityQuota.save(windows.map(\.quotaPierWindow), to: file ?? cacheFile)
    }

    static func lastCheck(from file: URL? = nil) -> [QuotaWindow] {
        installHerdwayQuotaIOHooks()
        return QuotaPierKit.AntigravityQuota.lastCheck(from: file ?? cacheFile).map(QuotaWindow.init)
    }

    static func fetch(executable: String) async throws -> [QuotaWindow] {
        installHerdwayQuotaIOHooks()
        return try await QuotaPierKit.AntigravityQuota.fetch(
            executable: executable,
            environment: LoginEnvironment.shared.environment
        ).map(QuotaWindow.init)
    }

    static func windows(in data: Data, checkedAt: Date) throws -> [QuotaWindow] {
        try QuotaPierKit.AntigravityQuota.windows(in: data, checkedAt: checkedAt).map(QuotaWindow.init)
    }
}
