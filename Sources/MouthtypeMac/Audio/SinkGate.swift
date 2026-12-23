import Foundation

/// The sink of a running unit, and the barrier that makes taking it away wait for a delivery in progress.
///
/// The realtime thread holds `delivering` from before it reads the sink until after it has delivered, and only ever tries
/// for it, so it never waits there. `end()` clears the sink and then takes `delivering` once. A sink's callbacks must not
/// call back into the input synchronously: `end()` would wait for the thread that is waiting for it.
///
/// `@unchecked Sendable`: `sink` and `notBefore` are only touched under `lock`.
final class SinkGate: @unchecked Sendable {
    private let lock = NSLock()
    private let delivering = NSLock()
    private var sink: InputSink?
    /// Buffers captured before this (`HostClock` nanoseconds) are not the sink's. Nil takes everything.
    private var notBefore: UInt64?

    /// The sink in place now, if any.
    var current: InputSink? {
        lock.lock()
        defer { lock.unlock() }
        return sink
    }

    func begin(_ sink: InputSink, notBefore: UInt64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        self.sink = sink
        self.notBefore = notBefore
    }

    /// Removes the sink. Once this returns no delivery is in progress and none follows.
    func end() {
        // Cleared first, so later callbacks find nothing and cannot keep this waiting.
        lock.lock()
        sink = nil
        lock.unlock()
        delivering.lock()
        delivering.unlock()
    }

    /// The realtime thread's way to the sink. Calls `body` with it for a buffer whose first frame was captured at
    /// `firstFrame`, and does nothing with no sink or for a buffer from before the sink's time.
    func deliver(firstFrame: UInt64, _ body: (InputSink) -> OSStatus) -> OSStatus {
        // Only `end()` can be holding it, and then there is nothing left to deliver to.
        guard delivering.try() else { return noErr }
        defer { delivering.unlock() }
        lock.lock()
        let sink = self.sink
        let notBefore = self.notBefore
        lock.unlock()
        guard let sink, notBefore.map({ firstFrame >= $0 }) != false else { return noErr }
        return body(sink)
    }
}
