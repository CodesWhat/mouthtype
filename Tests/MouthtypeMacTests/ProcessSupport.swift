import Foundation

/// Give each pipe one reader and wait for EOF as well as process exit. A termination
/// handler can fire while a readability handler is still delivering the last chunk.
func runProcess(_ process: Process, stdout: Pipe? = nil, stderr: Pipe? = nil) async throws -> (out: Data, err: Data) {
    let exit = DispatchGroup()
    exit.enter()
    process.terminationHandler = { _ in exit.leave() }
    do {
        try process.run()
    } catch {
        process.terminationHandler = nil
        exit.leave()
        throw error
    }
    async let out = drain(stdout)
    async let err = drain(stderr)
    await withCheckedContinuation { continuation in
        exit.notify(queue: .global()) { continuation.resume() }
    }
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
