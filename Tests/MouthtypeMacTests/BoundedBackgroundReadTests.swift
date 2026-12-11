import AppKit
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

    @Test func aStalledReadOnASerialQueueHoldsALaterReadUntilItReturns() async {
        let queue = DispatchQueue(label: "test.pasteboard")
        let gate = DispatchSemaphore(value: 0)
        let events = Events()
        let first = Task {
            await BoundedBackgroundRead.run(budget: 0.05, timedOut: "late", queue: queue) { _ in
                events.add("first-start")
                _ = gate.wait(timeout: .now() + 30)
                events.add("first-end")
                return "done"
            }
        }
        await pollUntil { events.list.contains("first-start") }
        #expect(await first.value == "late")
        // The second read's budget passes while the first still holds the queue: it never runs.
        let second = await BoundedBackgroundRead.run(budget: 0.05, timedOut: "late", queue: queue) { _ in
            events.add("second")
            return "done"
        }
        #expect(second == "late")
        gate.signal()
        await pollUntil { events.list.contains("first-end") }
        queue.sync {}
        #expect(events.list == ["first-start", "first-end"])
    }

    @Test func aWriteWaitsForAnAbandonedReadOnTheSameQueue() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let queue = DispatchQueue(label: "test.pasteboard.write")
        let access = SystemPasteboard(board, queue: queue)
        let gate = DispatchSemaphore(value: 0)
        let events = Events()
        let read = Task {
            await BoundedBackgroundRead.run(budget: 0.05, timedOut: "late", queue: queue) { _ in
                events.add("read-start")
                _ = gate.wait(timeout: .now() + 30)
                events.add("read-end")
                return "done"
            }
        }
        await pollUntil { events.list.contains("read-start") }
        #expect(await read.value == "late")
        // The read was abandoned at its budget but is still inside the pasteboard. Release it shortly after the write starts.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { gate.signal() }
        access.write("hello", markers: [])
        events.add("write-done")
        #expect(events.list == ["read-start", "read-end", "write-done"])
        #expect(board.string(forType: .string) == "hello")
    }

    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.withLock { items.append(item) } }
        var list: [String] { lock.withLock { items } }
    }
}
