import Foundation
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct BoundedBackgroundReadTests {
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func set(_ newValue: Bool) { lock.withLock { value = newValue } }
        var current: Bool? { lock.withLock { value } }
    }

    @Test func aFastReadReturnsItsOwnResult() async {
        let result = await BoundedBackgroundRead.run(budget: 30, timedOut: "late") { _ in "done" }
        #expect(result == "done")
    }

    @Test func aStalledReadTimesOutWhileTheMainActorKeepsRunningAndIsToldToStop() async {
        let gate = DispatchSemaphore(value: 0)
        let sawCancel = Flag()
        let read = Task {
            await BoundedBackgroundRead.run(budget: 0.05, timedOut: "late") { cancelled in
                _ = gate.wait(timeout: .now() + 30)
                sawCancel.set(cancelled())
                return "done"
            }
        }
        var ran = false
        await Task { @MainActor in ran = true }.value
        #expect(ran)
        #expect(await read.value == "late")
        // The abandoned read learns its budget passed once it comes back, and what it returns is dropped.
        gate.signal()
        await pollUntil { sawCancel.current != nil }
        #expect(sawCancel.current == true)
    }
}
