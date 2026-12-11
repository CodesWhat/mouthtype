import Foundation

/// Runs a blocking read on a background queue and stops waiting for it after a budget, so a read that waits on another
/// process (a pasteboard provider, an Accessibility call into a hung app) never holds the main actor.
enum BoundedBackgroundRead {
    /// What `work` asks of itself while it runs: whether the budget has already passed, so it can stop early.
    typealias Cancelled = @Sendable () -> Bool

    /// The result of `work`, or `timedOut` once `budget` seconds pass first. A read that outlives the budget is abandoned,
    /// not killed: it sees `cancelled()` turn true and is expected to stop at its next step, and what it returns is dropped.
    ///
    /// `queue` is where `work` runs. A serial queue makes reads wait their turn, so one that was abandoned past its
    /// budget still holds the queue until it returns. A read that gets its turn after its own budget passed never runs.
    static func run<T: Sendable>(
        budget: TimeInterval, timedOut: T, queue: DispatchQueue = .global(qos: .userInitiated),
        work: @escaping @Sendable (_ cancelled: @escaping Cancelled) -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let state = State(continuation)
            queue.async {
                guard !state.isDone else { return }
                state.finish(work { state.isDone })
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget) {
                state.finish(timedOut)
            }
        }
    }

    private final class State<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var done = false

        init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

        var isDone: Bool { lock.withLock { done } }

        func finish(_ value: T) {
            let taken = lock.withLock { () -> CheckedContinuation<T, Never>? in
                done = true
                defer { continuation = nil }
                return continuation
            }
            taken?.resume(returning: value)
        }
    }
}

/// The one queue every off-main pasteboard read and write runs on. The pasteboard is not safe to enter from two threads
/// at once, and a read abandoned at its budget can still be inside AppKit waiting on the copying app. Serial, so a write
/// never starts under such a read.
enum PasteboardQueue {
    static let shared = DispatchQueue(label: "app.mouthtype.pasteboard", qos: .userInitiated)
}
