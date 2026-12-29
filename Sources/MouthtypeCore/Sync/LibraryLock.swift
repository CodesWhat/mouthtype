import Darwin
import Foundation

/// One advisory lock beside the library files, so the app, the `mcp` process and sync don't undo each other's changes. Held
/// only around local file work, never across the network or an `await`. It isn't reentrant. Plain reads don't take it, and a
/// person's text editor can't. Nothing waits for it forever: most saves are on the main thread, and another process can be
/// stuck or paused while it holds it. A change that can't have the lock because someone else does isn't made at all, since the
/// holder would replace the file from its older copy.
public enum LibraryLock {
    public static let fileName = "library.lock"
    /// How long to wait for another holder.
    public static let patience = Duration.seconds(2)

    /// Another process or thread kept the lock.
    public struct Busy: Error, Equatable, LocalizedError {
        public var errorDescription: String? { "Another program is changing your library. Try again." }
    }

    /// For the app's own saves. Throws `Busy`, without running `body`, when someone else keeps the lock. A lock that can't be made
    /// at all doesn't stop them, as before there was one.
    public static func saving<T>(in folder: URL, waiting limit: Duration = patience, _ body: () throws -> T) throws -> T {
        let attempt = acquire(folder, waiting: limit)
        if case .busy = attempt { throw Busy() }
        defer { if case .held(let descriptor) = attempt { close(descriptor) } }
        return try body()
    }

    /// For sync, which leaves the files alone without it: nil, without running `body`.
    public static func required<T>(in folder: URL, waiting limit: Duration = patience, _ body: () throws -> T) rethrows -> T? {
        guard case .held(let descriptor) = acquire(folder, waiting: limit) else { return nil }
        defer { close(descriptor) }
        return try body()
    }

    /// Run once when a wait finds the lock held. For tests.
    @TaskLocal static var onContention: (@Sendable () -> Void)?

    private enum Attempt {
        case held(Int32)
        case busy, unavailable
    }

    /// Tries for the lock until `limit` has passed. Closing the descriptor lets it go.
    private static func acquire(_ folder: URL, waiting limit: Duration) -> Attempt {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // `flock` needs no write access, so a lock file that lost its write permission still locks.
        // Without `O_NONBLOCK` a pipe here would hold `open`, often on the main thread, until something wrote to it.
        let path = folder.appendingPathComponent(fileName).path
        let descriptor = open(path, O_RDONLY | O_CREAT | O_CLOEXEC | O_NONBLOCK, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return .unavailable }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            return .unavailable
        }
        let clock = ContinuousClock()
        let deadline = clock.now + limit
        var onContention = onContention
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let isHeld = errno == EWOULDBLOCK || errno == EINTR
            guard isHeld, clock.now < deadline else {
                close(descriptor)
                return isHeld ? .busy : .unavailable
            }
            onContention?()
            onContention = nil
            usleep(5_000)
        }
        return .held(descriptor)
    }
}
