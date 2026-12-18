import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Herdway

private struct AvailabilityFixtureNotices: NoticeDelivery {
    func authorization() async -> NoticeAuthorization { .denied }
    func requestAuthorization() async -> Bool { false }
    func post(_ notice: QuotaNotice) async -> Bool { false }
    func cancel(_ ids: [String]) async {}
}

@MainActor
@Suite(.sandboxedWrites, .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["HERDWAY_ROUND19_REVIEW_DIR"] != nil))
struct RoundNineteenLayoutTests {
    @Test(arguments: [1040, 1360])
    func availabilityAndContinuation(width: Int) async throws {
        let defaults = Preferences.makeStore(defaults: .standard, hostingTests: true, scripted: false)
        let model = AppModel(preferences: Preferences(defaults: defaults))
        for phase in ScanPhase.allCases { model.noteLandedForTesting(phase) }
        model.lastRefresh = Date()
        model.noticeDelivery = AvailabilityFixtureNotices()
        await model.refreshSystemStates()
        let now = Date()
        defaults.set(now.addingTimeInterval(-1800).timeIntervalSince1970, forKey: HerdwayAvailability.heartbeatKey)
        var availability = HerdwayAvailability(defaults: defaults, now: now)
        var session = MemoryWorkflowTests().record("layout", path: "/fixture/多语言 project", agent: .claude, surface: .claudeTerminal, at: now.addingTimeInterval(-900))
        session.finishedEnding = TurnEnding(kind: .finished, at: now.addingTimeInterval(-300), record: 25,
            turnStartedAt: now.addingTimeInterval(-900))
        session.title = "Review the cross-agent hand-off"
        availability.indexed([session], labels: MemoryLabels(), now: now)
        availability.didAutoRegisterLogin()
        model.availability = availability
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["HERDWAY_ROUND19_REVIEW_DIR"]!)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let root = OverviewView().environmentObject(model).defaultAppStorage(defaults)
            .frame(width: CGFloat(width), height: 800)
        let (window, _) = RightClick.host(root, size: NSSize(width: width, height: 800))
        window.setFrameOrigin(NSPoint(x: -8000, y: -8000))
        window.orderFront(nil)
        defer { window.close() }
        for _ in 0..<5 { window.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        #expect(model.noticesAreBlocked)
        try #require(Snapshotter.capture(window)).write(to: output.appending(path: "overview-availability-\(width).png"))

        let request = ContinueRequest(session: session, target: .codex, note: "work_fixture-quoted-session", root: session.projectPath)
        let sheetRoot = SessionContinueSheet(request: request).environmentObject(model).defaultAppStorage(defaults)
        let (sheetWindow, _) = RightClick.host(sheetRoot, size: NSSize(width: 608, height: 340))
        sheetWindow.setFrameOrigin(NSPoint(x: -8000, y: -8000))
        window.beginSheet(sheetWindow, completionHandler: { _ in })
        defer { window.endSheet(sheetWindow); sheetWindow.close() }
        for _ in 0..<5 { sheetWindow.layoutIfNeeded(); try await Task.sleep(for: .milliseconds(30)) }
        #expect(sheetWindow.frame.width <= window.frame.width)
        try #require(Snapshotter.capture(sheetWindow)).write(to: output.appending(path: "continue-sheet-\(width).png"))
        print("ROUND19_LAYOUT width=\(width) overview=\(window.frame.size) sheet=\(sheetWindow.frame.size)")
    }
}
