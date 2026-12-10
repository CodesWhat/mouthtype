import Foundation

/// Runs a blocking read on a background queue and stops waiting for it after a budget, so a read that waits on another
/// process (a pasteboard provider, an Accessibility call into a hung app) never holds the main actor.
enum BoundedBackgroundRead {
    /// What `work` asks of itself while it runs: whether the budget has already passed, so it can stop early.
    typealias Cancelled = @Sendable () -> Bool

    /// The result of `work`, or `timedOut` once `budget` seconds pass first. A read that outlives the budget is abandoned,
    /// not killed: it sees `cancelled()` turn true and is expected to stop at its next step, and what it returns is dropped.
    static func run<T: Sendable>(
        budget: TimeInterval, timedOut: T, work: @escaping @Sendable (_ cancelled: @escaping Cancelled) -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            let state = State(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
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
