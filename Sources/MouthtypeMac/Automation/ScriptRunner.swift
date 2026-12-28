import Foundation

/// How one run of the dictation script ended.
enum HookRunResult: Equatable, Sendable {
    case exited(Int32)
    case signalled(Int32)
    case timedOut
    /// Missing, not a regular executable file, or the system refused to start it.
    case cantRun

    var logText: String {
        switch self {
        case let .exited(status): "exit \(status)"
        case let .signalled(signal): "signal \(signal)"
        case .timedOut: "timed out"
        case .cantRun: "skipped, can't run it"
        }
    }
}

/// Runs the script once and returns when it has ended. It blocks, so it is called off the main actor.
protocol HookRunning: Sendable {
    func run(script: String, event: String, input: Data) -> HookRunResult
}

/// Starts the script itself, with no shell, in its own session so a timeout can end what it started too. It uses
/// `posix_spawn` rather than `Process` to reset the signals the app ignores and to write stdin without ever blocking.
struct ScriptRunner: HookRunning {
    static let environmentKeys = ["PATH", "HOME", "USER", "LANG", "TMPDIR"]

    var timeout: TimeInterval = 10
    /// How long after SIGTERM before SIGKILL.
    var killGrace: TimeInterval = 2
    var environment = ProcessInfo.processInfo.environment
    var directory = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)

    /// What a look at the script file found. Looking blocks, for seconds on a slow network drive, so never on the main actor.
    struct File: Sendable, Equatable {
        var canRun: Bool
        /// Changes when the file is edited, replaced or has its permissions changed. Nil when there is no file.
        var stamp: String?
    }

    static func look(_ path: String) -> File { File(canRun: canRun(path), stamp: stamp(path)) }

    static func canRun(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && access(path, X_OK) == 0
    }

    static func stamp(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return "\(info.st_dev) \(info.st_ino) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) "
            + "\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
    }

    func run(script: String, event: String, input: Data) -> HookRunResult {
        guard Self.canRun(script) else { return .cantRun }
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return .cantRun }
        let (readEnd, writeEnd) = (ends[0], ends[1])
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
        // A script that exits without reading must give EPIPE here, not a SIGPIPE that ends the app.
        _ = fcntl(writeEnd, F_SETNOSIGPIPE, 1)
        _ = fcntl(writeEnd, F_SETFL, O_NONBLOCK)
        let pid = spawn(script, event: event, input: readEnd)
        close(readEnd)
        guard let pid else {
            close(writeEnd)
            return .cantRun
        }
        return wait(for: pid, writing: input, to: writeEnd)
    }

    private func spawn(_ script: String, event: String, input: Int32) -> pid_t? {
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        guard posix_spawnattr_init(&attributes) == 0 else { return nil }
        defer { posix_spawnattr_destroy(&attributes) }
        guard posix_spawn_file_actions_init(&actions) == 0 else { return nil }
        defer { posix_spawn_file_actions_destroy(&actions) }
        // Ignored signals survive exec, and the app ignores SIGTERM and SIGINT: the script must start with the defaults.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGPIPE] { sigaddset(&defaults, signal) }
        var mask = sigset_t()
        sigemptyset(&mask)
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
            posix_spawnattr_setsigmask(&attributes, &mask) == 0,
            posix_spawnattr_setflags(&attributes, Int16(flags)) == 0,
            posix_spawn_file_actions_adddup2(&actions, input, 0) == 0,
            posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) == 0,
            posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0,
            posix_spawn_file_actions_addchdir(&actions, directory) == 0
        else { return nil }
        let arguments: [String] = [script, event]
        let variables: [String] = Self.environmentKeys.compactMap { (key: String) -> String? in
            guard let value = environment[key] else { return nil }
            return "\(key)=\(value)"
        }
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { (argument: String) -> UnsafeMutablePointer<CChar>? in strdup(argument) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = variables.map { (variable: String) -> UnsafeMutablePointer<CChar>? in strdup(variable) }
        envp.append(nil)
        defer { (argv + envp).forEach { free($0) } }
        var child: pid_t = 0
        guard posix_spawn(&child, script, &actions, &attributes, argv, envp) == 0 else { return nil }
        return child
    }

    /// Feeds stdin as the script takes it and ends it after `timeout`. The exit is looked at without reaping, so the
    /// process group can still be signalled before its id can be reused.
    private func wait(for pid: pid_t, writing input: Data, to descriptor: Int32) -> HookRunResult {
        var sent = 0
        var open = true
        var terminated = false
        var deadline = DispatchTime.now() + timeout
        while true {
            if open, !Self.feed(input, sent: &sent, to: descriptor) {
                close(descriptor)
                open = false
            }
            var info = siginfo_t()
            let looked = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if looked == 0, info.si_pid == pid { break }
            if looked == -1, errno != EINTR { break }
            if DispatchTime.now() >= deadline {
                if terminated {
                    kill(-pid, SIGKILL)
                    break
                }
                terminated = true
                kill(-pid, SIGTERM)
                deadline = DispatchTime.now() + killGrace
            }
            usleep(5_000)
        }
        if open { close(descriptor) }
        // After a timeout, whatever the script left running goes with it.
        if terminated { kill(-pid, SIGKILL) }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        if terminated { return .timedOut }
        let signal = status & 0x7f
        return signal == 0 ? .exited((status >> 8) & 0xff) : .signalled(signal)
    }

    /// Writes what the pipe will take now. False once it is all written or nothing will ever read the rest.
    private static func feed(_ input: Data, sent: inout Int, to descriptor: Int32) -> Bool {
        while sent < input.count {
            let count = input.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress.map { $0 + sent }, $0.count - sent) }
            if count < 0 { return errno == EAGAIN || errno == EINTR }
            sent += count
        }
        return false
    }
}
