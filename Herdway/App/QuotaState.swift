import Foundation
import Observation

/// The poll and its display clock update quota readers without redrawing unrelated modules.
@MainActor @Observable
final class QuotaState {
    enum AntigravityCheck: Equatable {
        case idle, checking, noQuota, failed(AntigravityQuota.Failure)
    }
    var snapshot = QuotaSnapshot()
    var history = QuotaHistorySnapshot()
    var displayDate = Date()
    var menu = MenuQuota()
    var antigravityCheck = AntigravityCheck.idle
}
