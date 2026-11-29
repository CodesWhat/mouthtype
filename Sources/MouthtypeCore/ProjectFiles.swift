import Foundation

/// The git-tracked file names of the project in front, for editor hints. Tracked files only, so ignored secrets
/// files are never listed. Paths are held in memory and cached by repository root; nothing is written or logged.
public enum ProjectFiles {
    /// Most paths one listing returns, and most bytes read from git.
    public static let maxPaths = 5_000
    public static let maxBytes = 1_000_000

    /// The nearest directory at or above `directory` that holds a `.git` entry (a folder, or a file for a worktree).
    public static func repositoryRoot(containing directory: URL) -> URL? {
        var url = directory.standardizedFileURL
        for _ in 0..<40 {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) { return url }
            let parent = url.deletingLastPathComponent()
            if parent.path == url.path { return nil }
            url = parent
        }
        return nil
    }

    /// Tracked paths relative to `root`, capped. Empty when git is missing, fails, or `root` isn't a repository.
    public static func trackedFiles(in root: URL) async -> [String] {
        let key = root.standardizedFileURL.path
        let stamp = indexStamp(root)
        if let hit = cache.get(key, stamp: stamp) { return hit }
        guard let paths = await run(root: root) else { return [] }
        cache.set(key, stamp: stamp, paths: paths)
        return paths
    }

    /// Drops every cached listing. For tests.
    static func resetCache() { cache.reset() }

    private static func indexStamp(_ root: URL) -> Date? {
        guard let gitDir = gitDirectory(of: root) else { return nil }
        let attributes = try? FileManager.default.attributesOfItem(atPath: gitDir.appendingPathComponent("index").path)
        return attributes?[.modificationDate] as? Date
    }

    /// The git directory of `root`: its `.git` folder, or where a `.git` file points. A pointer is only followed into a
    /// linked worktree (`.git/worktrees/<name>`) or submodule (`.git/modules/<name>`) directory that holds a `HEAD`, so a
    /// hostile `.git` file can't aim the `index` read at an arbitrary path. Nil means no cache stamp, so the listing is never cached.
    static func gitDirectory(of root: URL) -> URL? {
        let dotGit = root.appendingPathComponent(".git")
        guard let text = try? String(contentsOf: dotGit, encoding: .utf8) else { return dotGit }
        guard text.hasPrefix("gitdir:") else { return nil }
        let path = text.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        // A relative pointer is relative to the checkout folder itself, not to its parent.
        let pointed = path.hasPrefix("/") ? path : root.path + "/" + path
        let target = URL(fileURLWithPath: pointed).standardizedFileURL.resolvingSymlinksInPath()
        let parts = target.pathComponents
        guard let dot = parts.lastIndex(of: ".git"), dot + 2 < parts.count else { return nil }
        // The common git directory is a real folder found by walking up the resolved target. The target must sit
        // strictly inside its `worktrees` or `modules` folder, checked as a prefix on the normalized path.
        let commonDirectory = NSString.path(withComponents: Array(parts[0...dot]))
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: commonDirectory, isDirectory: &isFolder), isFolder.boolValue
        else { return nil }
        let allowedPrefixes = [commonDirectory + "/worktrees/", commonDirectory + "/modules/"]
        guard allowedPrefixes.contains(where: { target.path.hasPrefix($0) && target.path.count > $0.count })
        else { return nil }
        let head = target.path + "/HEAD"
        guard FileManager.default.fileExists(atPath: head, isDirectory: &isFolder), !isFolder.boolValue else { return nil }
        return target
    }

    /// Never `/usr/bin/git`: without developer tools it is a stub that opens an install prompt.
    static func gitExecutable() -> String? {
        [
            "/opt/homebrew/bin/git", "/usr/local/bin/git", "/Library/Developer/CommandLineTools/usr/bin/git",
            "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        ].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `GIT_NO_LAZY_FETCH` keeps a promisor remote from fetching missing objects, which could run the repo's `core.sshCommand`.
    static let gitEnvironment = ["GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "PATH": "/usr/bin:/bin"]

    /// `--no-lazy-fetch` and `GIT_NO_LAZY_FETCH` arrived together in git 2.45.0. An older git ignores both, so the guard would fail open.
    static let minimumGitVersion = (major: 2, minor: 45)

    /// The major and minor of `git version 2.45.1 (Apple Git-155)`, nil when it doesn't parse.
    static func parseGitVersion(_ output: String) -> (major: Int, minor: Int)? {
        let parts = output.split(separator: " ")
        guard parts.count >= 3, parts[0] == "git", parts[1] == "version" else { return nil }
        let numbers = parts[2].split(separator: ".").prefix(2).compactMap { Int($0) }
        guard numbers.count == 2 else { return nil }
        return (numbers[0], numbers[1])
    }

    /// `git --version` of the installed git, read once.
    private static let installedGitVersionOutput: String? = {
        guard let git = gitExecutable() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = ["--version"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }()

    /// What git runs for a listing, or nil when this git is too old to guard against lazy fetching and the listing is skipped.
    /// A repo's own `.git/config` can name an fsmonitor command, which `core.fsmonitor=false` switches off.
    static func lsFilesArguments(root: URL, versionOutput: String?) -> [String]? {
        guard let versionOutput, let version = parseGitVersion(versionOutput),
            (version.major, version.minor) >= (minimumGitVersion.major, minimumGitVersion.minor)
        else { return nil }
        return ["--no-lazy-fetch", "-c", "core.fsmonitor=false", "-C", root.path, "ls-files", "-z"]
    }

    private static func run(root: URL) async -> [String]? {
        guard let git = gitExecutable(),
            let arguments = lsFilesArguments(root: root, versionOutput: installedGitVersionOutput)
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: git)
        process.arguments = arguments
        process.environment = gitEnvironment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let handle = ProcessHandle(process)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[String]?, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard handle.launch() else { return continuation.resume(returning: nil) }
                    var data = Data()
                    var truncated = false
                    while let chunk = try? pipe.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
                        data.append(chunk)
                        if data.count >= maxBytes {
                            truncated = true
                            handle.terminateBounded()
                            break
                        }
                    }
                    process.waitUntilExit()
                    guard truncated || process.terminationStatus == 0 else { return continuation.resume(returning: nil) }
                    var paths = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                    // The last entry of a cut-off listing may be half a path.
                    if truncated { paths.removeLast(min(1, paths.count)) }
                    continuation.resume(returning: Array(paths.prefix(maxPaths)))
                }
            }
        } onCancel: {
            handle.cancel()
        }
    }

    /// A child process that a cancel can reach at any moment, including while it is starting. Launch and cancel share
    /// one lock, so a cancel either lands first (nothing starts) or finds the process running and stops it.
    final class ProcessHandle: @unchecked Sendable {
        /// How long a terminated process gets to exit before it is killed.
        static let graceSeconds = 0.2
        private let lock = NSLock()
        private let process: Process
        private var flagged = false
        private var launched = false
        init(_ process: Process) { self.process = process }
        var cancelled: Bool { lock.withLock { flagged } }

        /// False when cancelled first or when the process can't start. True means the process is running.
        func launch() -> Bool {
            lock.withLock {
                guard !flagged, (try? process.run()) != nil else { return false }
                launched = true
                return true
            }
        }

        func cancel() {
            let started = lock.withLock {
                flagged = true; return launched
            }
            guard started else { return }
            DispatchQueue.global(qos: .userInitiated).async { self.terminateBounded() }
        }

        /// `terminate`, a short wait, then `kill`, so a git that ignores SIGTERM can't outlive its caller.
        func terminateBounded() {
            guard process.isRunning else { return }
            process.terminate()
            let deadline = Date().addingTimeInterval(Self.graceSeconds)
            while process.isRunning, Date() < deadline { usleep(5_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (stamp: Date?, paths: [String])] = [:]
        private var order: [String] = []
        private let limit = 8

        func get(_ key: String, stamp: Date?) -> [String]? {
            lock.withLock {
                guard let stamp, let entry = entries[key], entry.stamp == stamp else { return nil }
                return entry.paths
            }
        }

        func set(_ key: String, stamp: Date?, paths: [String]) {
            lock.withLock {
                if entries[key] == nil { order.append(key) }
                entries[key] = (stamp, paths)
                while order.count > limit { entries[order.removeFirst()] = nil }
            }
        }

        func reset() {
            lock.withLock {
                entries = [:]; order = []
            }
        }
    }
}
