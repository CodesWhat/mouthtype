import Darwin
import Foundation

/// One advisory lock beside the library files, so the app, the `mcp` process and sync don't undo each other's changes. Held
/// only around local file work, never across the network or an `await`. It isn't reentrant. Plain reads don't take it, and a
/// person's text editor can't. Nothing waits for it forever: most saves are on the main thread, and another process can be
/// stuck or paused while it holds it.
public enum LibraryLock {
    public static let fileName = "library.lock"
    /// How long to wait for another holder.
    public static let patience = Duration.seconds(2)

    /// For the app's own saves, which go ahead without the lock if it can't be had, as they did before there was one.
    public static func saving<T>(in folder: URL, waiting limit: Duration = patience, _ body: () throws -> T) rethrows -> T {
        let descriptor = acquire(folder, waiting: limit)
        defer { if let descriptor { close(descriptor) } }
        return try body()
    }

    /// For sync, which leaves the files alone without it: nil, without running `body`.
    public static func required<T>(in folder: URL, waiting limit: Duration = patience, _ body: () throws -> T) rethrows -> T? {
        guard let descriptor = acquire(folder, waiting: limit) else { return nil }
        defer { close(descriptor) }
        return try body()
    }

    /// Tries for the lock until `limit` has passed. Closing the descriptor lets it go.
    private static func acquire(_ folder: URL, waiting limit: Duration) -> Int32? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(folder.appendingPathComponent(fileName).path, O_RDWR | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, clock.now < deadline else {
                close(descriptor)
                return nil
            }
            usleep(5_000)
        }
        return descriptor
    }
}
