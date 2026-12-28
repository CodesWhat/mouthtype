import Foundation
import Network
import os

/// One accepted socket. It holds at most one chunk that hasn't been asked for, so an upload never piles up in memory.
/// Everything mutable is touched only on `queue`, apart from `heard`, which has its own lock.
final class LocalAPIConnection: @unchecked Sendable {
    enum Read: Equatable, Sendable {
        case data(Data)
        /// The client closed its end, or the connection failed or was closed here.
        case ended
        case timedOut
    }

    private static let chunkBytes = 64 * 1024
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let heard = OSAllocatedUnfairLock(initialState: false)
    private let readied = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    /// The one deadline, set again for each thing that is waited for.
    private let timer: any DispatchSourceTimer
    private var expired: (() -> Void)?
    private var deadlines = 0
    private var receiving = false
    private var arrived: Read?
    private var closed = false
    private var waiter: (once: Once<Read>, deadline: Int?)?

    init(_ connection: NWConnection, target: DispatchQueue? = nil) {
        self.connection = connection
        queue = DispatchQueue(label: "mouthtype.local-api.connection", target: target)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .distantFuture)
        timer.setEventHandler { [weak self] in
            let action = self?.expired
            self?.expired = nil
            action?()
        }
        timer.resume()
        connection.stateUpdateHandler = { [readied] state in
            if case .ready = state { readied.withLock { $0 = .now } }
        }
        connection.start(queue: queue)
        // Listens at once, so `hasSentSomething` is true as soon as it can be.
        queue.async { self.receive() }
    }

    deinit { timer.cancel() }

    var hasSentSomething: Bool { heard.withLock { $0 } }
    /// When the socket could first be read, nil until then. Silence counts from here: a busy Mac can take longer than
    /// `Limits.silence` to get this far, with the client's bytes already waiting.
    var listeningSince: ContinuousClock.Instant? { readied.withLock { $0 } }

    /// The next bytes, or how waiting for them ended. A nil timeout waits until the connection does something.
    func read(timeout: Duration?) async -> Read {
        await withCheckedContinuation { continuation in
            let once = Once(continuation)
            queue.async { [self] in
                if closed { return once.resume(.ended) }
                if let next = arrived {
                    arrived = nil
                    return once.resume(next)
                }
                let deadline = timeout.map { limit in
                    arm(limit) { [self] in
                        waiter = nil
                        once.resume(.timedOut)
                    }
                }
                waiter = (once, deadline)
                receive()
            }
        }
    }

    private func receive() {
        guard !receiving else { return }
        receiving = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.chunkBytes) { [weak self] data, _, complete, error in
            guard let self else { return }
            receiving = false
            if let data, !data.isEmpty {
                heard.withLock { $0 = true }
                deliver(.data(data))
            } else if complete || error != nil {
                deliver(.ended)
            } else {
                receive()
            }
        }
    }

    private func deliver(_ read: Read) {
        guard let waiter else {
            arrived = read
            return
        }
        self.waiter = nil
        if let deadline = waiter.deadline { disarm(deadline) }
        waiter.once.resume(read)
    }

    /// Sends the last bytes and closes this end. A client that hasn't taken them by the timeout is dropped.
    func finish(with data: Data, timeout: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let once = Once(continuation)
            queue.async { [self] in
                let deadline = arm(timeout) { [connection] in
                    connection.cancel()
                    once.resume(())
                }
                connection.send(
                    content: data, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { [weak self] _ in
                        self?.disarm(deadline)
                        once.resume(())
                    })
            }
        }
    }

    /// Sends bytes ahead of the response, such as `100 Continue`.
    func send(_ data: Data) {
        connection.send(content: data, completion: .idempotent)
    }

    /// Bounds how long anything still being read from this connection can last.
    func close(after delay: Duration) {
        queue.async { [self] in
            _ = arm(delay) { [connection] in connection.cancel() }
        }
    }

    /// Ends a waiting read at once, and every later one.
    func close() {
        connection.cancel()
        queue.async { [self] in
            closed = true
            arrived = nil
            deliver(.ended)
        }
    }

    private func arm(_ delay: Duration, then action: @escaping () -> Void) -> Int {
        deadlines += 1
        expired = action
        let seconds = Double(delay.components.seconds) + Double(delay.components.attoseconds) / 1e18
        timer.schedule(deadline: .now() + max(0, seconds))
        return deadlines
    }

    /// Does nothing when the timer has since been set for something else.
    private func disarm(_ deadline: Int) {
        guard deadline == deadlines else { return }
        expired = nil
        timer.schedule(deadline: .distantFuture)
    }

    /// A continuation that the first of two callers resumes.
    private final class Once<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Value, Never>?

        init(_ continuation: CheckedContinuation<Value, Never>) { self.continuation = continuation }

        func resume(_ value: Value) {
            lock.lock()
            let waiting = continuation
            continuation = nil
            lock.unlock()
            waiting?.resume(returning: value)
        }
    }
}
