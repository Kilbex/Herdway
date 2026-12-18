import Foundation
import QuotaPierKit

typealias QuotaNotice = QuotaPierKit.QuotaNotice
typealias QuotaNoticeLedger = QuotaPierKit.QuotaNoticeLedger

enum QuotaNotifier {
    static let freshness: TimeInterval = QuotaPierKit.QuotaNotifier.freshness
    static let memory: TimeInterval = QuotaPierKit.QuotaNotifier.memory
    typealias Decision = QuotaPierKit.QuotaNotifier.Decision

    static var resetTolerance: TimeInterval { QuotaTrend.resetTolerance }

    static func period(_ w: QuotaWindow) -> String {
        QuotaPierKit.QuotaNotifier.period(w.quotaPierWindow)
    }

    static func noticeID(_ kind: QuotaNotice.Kind, _ w: QuotaWindow) -> String {
        QuotaPierKit.QuotaNotifier.noticeID(kind, w.quotaPierWindow)
    }

    static func names(_ id: String, kind: QuotaNotice.Kind, _ w: QuotaWindow) -> Bool {
        QuotaPierKit.QuotaNotifier.names(id, kind: kind, w.quotaPierWindow)
    }

    static func recordedID(_ kind: QuotaNotice.Kind, _ w: QuotaWindow, in entries: [String: Date]) -> String? {
        QuotaPierKit.QuotaNotifier.recordedID(kind, w.quotaPierWindow, in: entries)
    }

    static func level(_ reading: QuotaReading) -> QuotaNotice.Kind? {
        QuotaPierKit.QuotaNotifier.level(QuotaPierKit.QuotaReading(window: reading.window.quotaPierWindow, now: reading.now))
    }

    static func isFresh(_ reading: QuotaReading) -> Bool {
        reading.isFresh
    }

    static func decide(_ snapshot: QuotaSnapshot, ledger previous: QuotaNoticeLedger, at now: Date) -> Decision {
        QuotaPierKit.QuotaNotifier.decide(snapshot.quotaPierSnapshot, ledger: previous, at: now, productName: "Herdway")
    }

    static func windowID(of noticeID: String) -> String {
        QuotaPierKit.QuotaNotifier.windowID(of: noticeID)
    }

    static func windowName(_ reading: QuotaReading) -> String {
        "\(reading.window.agent.shortName) \(RoomElsewhere.windowName(reading)) window"
    }

    static func notice(_ kind: QuotaNotice.Kind, _ reading: QuotaReading) -> QuotaNotice {
        QuotaPierKit.QuotaNotifier.notice(kind, QuotaPierKit.QuotaReading(window: reading.window.quotaPierWindow, now: reading.now))
    }

    static func resetNotice(_ reading: QuotaReading, at reset: Date) -> QuotaNotice {
        QuotaPierKit.QuotaNotifier.resetNotice(
            QuotaPierKit.QuotaReading(window: reading.window.quotaPierWindow, now: reading.now),
            at: reset,
            productName: "Herdway"
        )
    }
}

actor QuotaNoticeStore {
    static let shared = QuotaNoticeStore()
    private let fixedFile: URL?
    private let engine: QuotaPierKit.QuotaNoticeStore

    init(file: URL? = nil) {
        installHerdwayQuotaIOHooks()
        self.fixedFile = file
        if let file {
            self.engine = QuotaPierKit.QuotaNoticeStore(file: file)
        } else {
            self.engine = QuotaPierKit.QuotaNoticeStore(fileProvider: { FS.cachesDirectory.appending(path: "quota-notices-v1.json") })
        }
    }

    var file: URL { fixedFile ?? FS.cachesDirectory.appending(path: "quota-notices-v1.json") }
    func load() async -> QuotaNoticeLedger { await engine.load() }
    func save(_ ledger: QuotaNoticeLedger) async { await engine.save(ledger) }
}
