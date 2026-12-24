import Foundation
import Observation

/// Runs the script chosen under Settings > Advanced > Automation for each take event, as `<script> <event>` with the
/// event as JSON on stdin. Choosing the file is the opt-in, so `automationEnabled` doesn't apply. No link, command or
/// settings file can set the choice.
@MainActor @Observable final class DictationHook {
    nonisolated static let pathKey = "dictationHookPath"
    nonisolated static let includeTextKey = "dictationHookIncludesText"

    private(set) var scriptPath: String?
    private(set) var includesText = false
    /// The chosen script was missing or not executable the last time it was looked at.
    private(set) var cantRun = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let queue: DictationHookQueue

    init(defaults: UserDefaults = .standard, runner: any HookRunning = ScriptRunner()) {
        self.defaults = defaults
        queue = DictationHookQueue(runner: runner)
        scriptPath = defaults.string(forKey: Self.pathKey)
        includesText = defaults.bool(forKey: Self.includeTextKey)
    }

    var scriptName: String? { scriptPath.map { URL(fileURLWithPath: $0).lastPathComponent } }

    func choose(_ url: URL) {
        let path = url.path(percentEncoded: false)
        defaults.set(path, forKey: Self.pathKey)
        scriptPath = path
        cantRun = !ScriptRunner.canRun(path)
    }

    /// Also turns the text off, so the next script chosen doesn't get it unasked.
    func remove() {
        defaults.removeObject(forKey: Self.pathKey)
        defaults.removeObject(forKey: Self.includeTextKey)
        scriptPath = nil
        includesText = false
        cantRun = false
    }

    func setIncludesText(_ include: Bool) {
        guard scriptPath != nil else { return }
        defaults.set(include, forKey: Self.includeTextKey)
        includesText = include
    }

    /// Queues the event for the script and returns at once.
    func send(_ event: TakeEvent) {
        guard let path = defaults.string(forKey: Self.pathKey), !path.isEmpty else { return }
        var event = event
        if !defaults.bool(forKey: Self.includeTextKey) { event.text = nil }
        queue.add(
            DictationHookQueue.Job(path: path, event: event) { [weak self] result in
                Task { @MainActor in self?.ran(path, result) }
            })
    }

    /// Drops what is waiting. The script that is running is left alone, and nothing waits for it.
    func quit() {
        queue.close()
    }

    private func ran(_ path: String, _ result: HookRunResult) {
        guard path == scriptPath else { return }
        cantRun = result == .cantRun
    }
}

/// Runs events one at a time, in order, off the main actor.
final class DictationHookQueue: @unchecked Sendable {
    struct Job: Sendable {
        var path: String
        var event: TakeEvent
        var done: @Sendable (HookRunResult) -> Void
    }

    /// How many events may wait behind the running one.
    static let capacity = 32

    private let lock = NSLock()
    private var waiting: [Job] = []
    private var draining = false
    private var closed = false
    private let worker = DispatchQueue(label: "com.codeswhat.mouthtype.dictation-hook", qos: .userInitiated)
    private let runner: any HookRunning

    init(runner: any HookRunning) {
        self.runner = runner
    }

    func add(_ job: Job) {
        let (dropped, start) = lock.withLock { () -> (Job?, Bool) in
            guard !closed else { return (nil, false) }
            let dropped = waiting.count >= Self.capacity ? waiting.removeFirst() : nil
            waiting.append(job)
            let start = !draining
            draining = true
            return (dropped, start)
        }
        if let dropped {
            Log.app.error("dictation hook queue full; dropped a waiting \(dropped.event.name.rawValue, privacy: .public) event")
        }
        if start { worker.async { self.drain() } }
    }

    func close() {
        lock.withLock {
            closed = true
            waiting = []
        }
    }

    private func next() -> Job? {
        lock.withLock {
            guard !waiting.isEmpty else {
                draining = false
                return nil
            }
            return waiting.removeFirst()
        }
    }

    /// Only the event, how the script ended and how long it took are logged: never the path, the JSON or any output.
    private func drain() {
        while let job = next() {
            let name = job.event.name.rawValue
            let started = DispatchTime.now().uptimeNanoseconds
            let result = runner.run(script: job.path, event: name, input: Self.json(job.event))
            let ms = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            Log.app.info("dictation hook \(name, privacy: .public): \(result.logText, privacy: .public) after \(ms, privacy: .public) ms")
            job.done(result)
        }
    }

    static func json(_ event: TakeEvent) -> Data {
        var object: [String: Any] = [
            "version": 1, "event": event.name.rawValue, "take": event.take, "time": event.time.formatted(.iso8601),
            "app": event.app ?? NSNull() as Any,
        ]
        if let outcome = event.outcome { object["outcome"] = outcome.rawValue }
        if let text = event.text { object["text"] = text }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }
}
