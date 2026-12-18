import Foundation
import Testing
@testable import Herdway

@Suite struct FolderAccessCancellationTests {
    private actor Progress {
        var started = false
        var finished = false
        func start() { started = true }
        func finish() { finished = true }
    }

    @Test(arguments: [false, true])
    func cancelledWaitReturnsBeforeThePermissionDialogAnswers(settling: Bool) async throws {
        let probe = FolderAccessProbe()
        probe.setForTesting(.desktop, .waiting(since: Date()))
        let progress = Progress()
        let waiter = Task {
            await progress.start()
            if settling { await probe.probe(needed: [], settle: 5) }
            else { await probe.awaitAnswers(for: [.desktop]) }
            await progress.finish()
        }
        defer {
            waiter.cancel()
            probe.setForTesting(.desktop, .denied("Fixture cleanup"))
        }
        while !(await progress.started) { await Task.yield() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(!(await progress.finished), "An uncancelled waiter must still wait for macOS")
        waiter.cancel()
        for _ in 0..<100 where !(await progress.finished) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let returnedBeforeAnswer = await progress.finished
        #expect(probe.state(of: .desktop).isWaiting, "Cancelling a waiter must not fabricate a permission answer")
        // Release even a broken waiter so a failing regression cannot strand the test host.
        probe.setForTesting(.desktop, .denied("Fixture answer"))
        await waiter.value
        #expect(returnedBeforeAnswer, "Cancellation must end the wait without an answer from macOS")
    }
}
