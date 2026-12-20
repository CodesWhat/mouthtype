import Foundation

/// Give each pipe one reader and wait for EOF as well as process exit. A termination
/// handler can fire while a readability handler is still delivering the last chunk.
func runProcess(_ process: Process, stdout: Pipe? = nil, stderr: Pipe? = nil) async throws -> (out: Data, err: Data) {
    let (exit, signal) = AsyncStream<Void>.makeStream()
    process.terminationHandler = { _ in signal.finish() }
    try process.run()
    async let out = drain(stdout)
    async let err = drain(stderr)
    var iterator = exit.makeAsyncIterator()
    _ = await iterator.next()
    return try await (out, err)
}

private func drain(_ pipe: Pipe?) async throws -> Data {
    guard let pipe else { return Data() }
    return try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            continuation.resume(with: Result { try pipe.fileHandleForReading.readToEnd() ?? Data() })
        }
    }
}
