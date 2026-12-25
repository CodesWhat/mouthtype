/// A value a test changes after handing a closure that reads it.
final class Captured<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}
