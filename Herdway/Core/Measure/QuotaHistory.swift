import Foundation
import QuotaPierKit

typealias QuotaSample = QuotaPierKit.QuotaSample
typealias QuotaHistorySnapshot = QuotaPierKit.QuotaHistorySnapshot

extension QuotaPierKit.QuotaSample {
    init?(_ w: QuotaWindow) {
        self.init(w.quotaPierWindow)
    }
}

/// Herdway-scoped adapter over `QuotaPierKit.QuotaHistory`, preserving `FS.cachesDirectory` overrides
/// and `GuardedIO` read-outcome classification.
actor QuotaHistory {
    static let shared = QuotaHistory()

    static let capacityPerWindow = QuotaPierKit.QuotaHistory.capacityPerWindow
    static let capacityWindows = QuotaPierKit.QuotaHistory.capacityWindows
    static let harvestCapacity = QuotaPierKit.QuotaHistory.harvestCapacity
    static let liveWindowSpan = QuotaPierKit.QuotaHistory.liveWindowSpan
    static let backfillBudget = QuotaPierKit.QuotaHistory.backfillBudget
    static let fullReadLimit = QuotaPierKit.QuotaHistory.fullReadLimit
    static let tailBytes = QuotaPierKit.QuotaHistory.tailBytes
    static let fileName = QuotaPierKit.QuotaHistory.fileName
    static let unreadablePrefix = QuotaPierKit.QuotaHistory.unreadablePrefix

    typealias Rollout = QuotaPierKit.QuotaHistory.Rollout
    typealias SampleCollector = QuotaPierKit.QuotaHistory.SampleCollector

    private let engine: QuotaPierKit.QuotaHistory

    init(
        file: URL? = nil,
        reader: @escaping @Sendable (URL) -> (data: Data?, attempt: GuardedIO.Attempt) = { GuardedIO.readData($0, budgeted: false) }
    ) {
        installHerdwayQuotaIOHooks()
        let mappedReader: QuotaPierKit.QuotaHistory.FileReader = { url in
            let res = reader(url)
            let outcome: QuotaStoreReadOutcome = switch res.attempt.outcome {
            case .ok: .ok
            case .absent: .absent
            case .timedOut: .timedOut
            case .skipped: .skipped
            case .failed: .failed
            }
            return (res.data, outcome)
        }
        if let file {
            self.engine = QuotaPierKit.QuotaHistory(file: file, reader: mappedReader)
        } else {
            self.engine = QuotaPierKit.QuotaHistory(
                fileProvider: { FS.cachesDirectory.appending(path: Self.fileName) },
                reader: mappedReader
            )
        }
    }

    func load() async -> QuotaHistorySnapshot {
        await engine.load()
    }

    @discardableResult
    func record(_ incoming: [QuotaSample], harvested: [Rollout] = []) async -> QuotaHistorySnapshot {
        await engine.record(incoming, harvested: harvested)
    }

    nonisolated static func codexSamples(in line: Data) -> [QuotaSample] {
        QuotaPierKit.QuotaHistory.codexSamples(in: line)
    }

    @discardableResult
    func harvestCodex(_ rollouts: [Rollout], now: Date = Date()) async -> QuotaHistorySnapshot {
        installHerdwayQuotaIOHooks()
        return await engine.harvestCodex(rollouts, now: now)
    }
}
