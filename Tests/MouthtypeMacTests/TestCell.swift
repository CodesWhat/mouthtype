import os

/// A value a test changes after handing a reading closure to code that wants a
/// `@Sendable` closure. A plain captured `var` would warn about the mutation.
final class TestCell<Value: Sendable>: Sendable {
    private let storage: OSAllocatedUnfairLock<Value>

    init(_ value: Value) { storage = OSAllocatedUnfairLock(initialState: value) }

    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}
