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
    /// What the file looked like when a run of it couldn't start, which the file check alone may not catch.
    @ObservationIgnored private var refused: String?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let queue: DictationHookQueue

    init(defaults: UserDefaults = .standard, runner: any HookRunning = ScriptRunner()) {
        self.defaults = defaults
        // Read off the main actor as each job starts. UserDefaults is documented as safe to use from any thread.
        nonisolated(unsafe) let store = defaults
        queue = DictationHookQueue(runner: runner) {
            DictationHookQueue.Choice(path: store.string(forKey: Self.pathKey), includesText: store.bool(forKey: Self.includeTextKey))
        }
        scriptPath = defaults.string(forKey: Self.pathKey)
        includesText = defaults.bool(forKey: Self.includeTextKey)
    }

    var scriptName: String? { scriptPath.map { URL(fileURLWithPath: $0).lastPathComponent } }

    /// Another script doesn't get the text unasked, or the events waiting for the old one.
    func choose(_ url: URL) {
        let path = url.path(percentEncoded: false)
        if path != scriptPath {
            defaults.removeObject(forKey: Self.includeTextKey)
            includesText = false
        }
        // Choosing again clears a failed start: what it lacked, such as its interpreter, may be there now.
        refused = nil
        defaults.set(path, forKey: Self.pathKey)
        scriptPath = path
        queue.choiceChanged()
        recheck()
    }

    /// Looks at the file again, so the note doesn't outlive what caused it.
    func recheck() {
        let value = scriptPath.map { !ScriptRunner.canRun($0) || (refused != nil && refused == ScriptRunner.stamp($0)) } ?? false
        if cantRun != value { cantRun = value }
    }

    /// Also turns the text off, so the next script chosen doesn't get it unasked.
    func remove() {
        defaults.removeObject(forKey: Self.pathKey)
        defaults.removeObject(forKey: Self.includeTextKey)
        scriptPath = nil
        includesText = false
        cantRun = false
        refused = nil
        queue.choiceChanged()
    }

    func setIncludesText(_ include: Bool) {
        guard scriptPath != nil else { return }
        defaults.set(include, forKey: Self.includeTextKey)
        includesText = include
        queue.choiceChanged()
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
        refused = result == .cantRun ? ScriptRunner.stamp(path) : nil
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

    /// What Settings holds now. A waiting job answers to it, not to what it held when it was queued.
    struct Choice: Sendable {
        var path: String?
        var includesText: Bool

        /// The job as it may run now: nil for a script no longer chosen, and without the text once that is off.
        func allowing(_ job: Job) -> Job? {
            guard job.path == path else { return nil }
            var job = job
            if !includesText { job.event.text = nil }
            return job
        }
    }

    /// How many events may wait behind the running one.
    static let capacity = 32

    private let lock = NSLock()
    private var waiting: [Job] = []
    private var draining = false
    private var closed = false
    private let worker = DispatchQueue(label: "com.codeswhat.mouthtype.dictation-hook", qos: .userInitiated)
    private let runner: any HookRunning
    private let choice: @Sendable () -> Choice

    init(runner: any HookRunning, choice: @escaping @Sendable () -> Choice) {
        self.runner = runner
        self.choice = choice
    }

    /// Call after the script or the text switch changes. What is waiting is dropped or stripped now, so switching back
    /// doesn't bring it back.
    func choiceChanged() {
        lock.withLock {
            let now = choice()
            waiting = waiting.compactMap(now.allowing)
        }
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

    /// The choice is read again as each job starts, under the same lock as `choiceChanged`.
    private func next() -> Job? {
        lock.withLock {
            while !waiting.isEmpty {
                if let job = choice().allowing(waiting.removeFirst()) { return job }
            }
            draining = false
            return nil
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
