import Foundation
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

/// Starts no process: records what it was asked to run, and can be made to hang.
final class FakeHookRunner: HookRunning, @unchecked Sendable {
    struct Call {
        var script: String
        var event: String
        var input: Data
        var object: [String: Any] { (try? JSONSerialization.jsonObject(with: input) as? [String: Any]) ?? [:] }
    }

    private let lock = NSLock()
    private var stored: [Call] = []
    private var storedResult = HookRunResult.exited(0)
    private var held = false
    private let gate = DispatchSemaphore(value: 0)

    var calls: [Call] { lock.withLock { stored } }
    var result: HookRunResult {
        get { lock.withLock { storedResult } }
        set { lock.withLock { storedResult = newValue } }
    }

    /// The next run stays in progress until `release`.
    func hang() { lock.withLock { held = true } }
    func release() { gate.signal() }

    func run(script: String, event: String, input: Data) -> HookRunResult {
        let wait = lock.withLock {
            stored.append(Call(script: script, event: event, input: input))
            defer { held = false }
            return held
        }
        if wait { _ = gate.wait(timeout: .now() + 30) }
        return result
    }
}

/// Stands in for looking at the script file, which a slow drive can hold up.
final class FakeLook: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: [ScriptRunner.File]] = [:]
    private var gates: [String: DispatchSemaphore] = [:]
    private var waiting: [String: DispatchSemaphore] = [:]
    private var asked: [String] = []
    private var answered = 0
    private var onMain = false

    static let fine = ScriptRunner.File(canRun: true, stamp: "1")
    static let unrunnable = ScriptRunner.File(canRun: false, stamp: "1")

    var paths: [String] { lock.withLock { asked } }
    var finished: Int { lock.withLock { answered } }
    var ranOnMain: Bool { lock.withLock { onMain } }

    /// What each look at `path` finds in turn, the last one repeating.
    func answer(_ path: String, _ files: ScriptRunner.File...) { lock.withLock { answers[path] = files } }
    /// The next look at `path` waits for `release`.
    func hold(_ path: String) { lock.withLock { gates[path] = DispatchSemaphore(value: 0) } }
    func release(_ path: String) { lock.withLock { waiting[path] }?.signal() }

    func look(_ path: String) -> ScriptRunner.File {
        let (file, gate) = lock.withLock { () -> (ScriptRunner.File, DispatchSemaphore?) in
            asked.append(path)
            if Thread.isMainThread { onMain = true }
            var files = answers[path] ?? [Self.fine]
            let file = files.count > 1 ? files.removeFirst() : files[0]
            answers[path] = files
            let gate = gates.removeValue(forKey: path)
            if let gate { waiting[path] = gate }
            return (file, gate)
        }
        if let gate { _ = gate.wait(timeout: .now() + 30) }
        lock.withLock { answered += 1 }
        return file
    }
}

/// A preferences suite of its own, so nothing touches the app's.
struct HookDefaults {
    let name = TestDefaults.name("hook-defaults")
    let defaults: UserDefaults

    init(script: String? = "/usr/bin/true") {
        defaults = TestDefaults.suite(name)!
        if let script { defaults.set(script, forKey: DictationHook.pathKey) }
    }
}

private func event(_ take: String, _ name: TakeEvent.Name = .started, text: String? = nil, app: String? = "com.apple.Notes") -> TakeEvent {
    TakeEvent(
        name: name, take: take, time: Date(timeIntervalSince1970: 1_791_806_400), app: app,
        outcome: name == .finished ? .inserted : nil, text: text)
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct DictationHookTests {
    @Test func nothingRunsWithoutAScript() async {
        let store = HookDefaults(script: nil)
        let runner = FakeHookRunner()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("none"))
        store.defaults.set("/usr/bin/true", forKey: DictationHook.pathKey)
        hook.send(event("chosen"))
        await pollUntil { runner.calls.count == 1 }
        #expect(runner.calls.map { $0.object["take"] as? String } == ["chosen"])
    }

    @Test func theScriptGetsItsEventAsAnArgumentAndOneJSONObject() async throws {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("take-1", .stopped, app: nil))
        hook.send(event("take-1", .finished, text: "private words"))
        await pollUntil { runner.calls.count == 2 }
        let stopped = try #require(runner.calls.first)
        #expect(stopped.script == "/usr/bin/true" && stopped.event == "stopped")
        #expect(Set(stopped.object.keys) == ["version", "event", "take", "time", "app"])
        #expect(stopped.object["version"] as? Int == 1)
        #expect(stopped.object["event"] as? String == "stopped")
        #expect(stopped.object["take"] as? String == "take-1")
        #expect(stopped.object["time"] as? String == "2026-10-12T12:00:00Z")
        #expect(stopped.object["app"] is NSNull)
        let finished = runner.calls[1].object
        #expect(finished["outcome"] as? String == "inserted")
        #expect(finished["app"] as? String == "com.apple.Notes")
        // Off by default: the words never reach the script.
        #expect(finished["text"] == nil)
        #expect(!String(decoding: runner.calls[1].input, as: UTF8.self).contains("private words"))
    }

    @Test func theTextGoesOnlyWithTheSwitchOn() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.setIncludesText(true)
        hook.send(event("on", .finished, text: "say \"hi\"\nthen / go"))
        // Turning it off would also strip an event still waiting.
        await pollUntil { runner.calls.count == 1 }
        hook.setIncludesText(false)
        hook.send(event("off", .finished, text: "private words"))
        await pollUntil { runner.calls.count == 2 }
        #expect(runner.calls[0].object["text"] as? String == "say \"hi\"\nthen / go")
        #expect(runner.calls[1].object["text"] == nil)
    }

    @Test func eventsRunOneAtATimeInOrderAndSendingNeverWaits() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        runner.hang()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        let clock = ContinuousClock()
        let started = clock.now
        for index in 0..<5 { hook.send(event("\(index)")) }
        #expect(clock.now - started < .seconds(1))
        await pollUntil { runner.calls.count == 1 }
        #expect(runner.calls.count == 1)
        runner.release()
        await pollUntil { runner.calls.count == 5 }
        #expect(runner.calls.map { $0.object["take"] as? String } == ["0", "1", "2", "3", "4"])
    }

    @Test func aFullQueueDropsTheOldestWaitingEvent() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        runner.hang()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("running"))
        await pollUntil { runner.calls.count == 1 }
        #expect(DictationHookQueue.capacity == 32)
        for index in 0...32 { hook.send(event("\(index)")) }
        runner.release()
        await pollUntil { runner.calls.count == 33 }
        hook.send(event("after"))
        await pollUntil { runner.calls.count == 34 }
        let takes = runner.calls.compactMap { $0.object["take"] as? String }
        #expect(takes == ["running"] + (1...32).map(String.init) + ["after"])
    }

    @Test func quittingDropsWhatIsWaitingWithoutWaitingForTheRunningScript() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        runner.hang()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("running"))
        hook.send(event("waiting"))
        await pollUntil { runner.calls.count == 1 }
        let clock = ContinuousClock()
        let started = clock.now
        hook.quit()
        hook.send(event("late"))
        #expect(clock.now - started < .seconds(1))
        runner.release()
        // Time for a wrongly kept event to run.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(runner.calls.count == 1)
    }

    /// A hook whose first event is still running, so whatever is sent next waits behind it.
    private func busyHook(_ store: HookDefaults, _ runner: FakeHookRunner) async -> DictationHook {
        runner.hang()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("running"))
        await pollUntil { runner.calls.count == 1 }
        return hook
    }

    /// Lets the queue go and returns what ran after the first event, once an event sent now has run.
    private func rest(_ hook: DictationHook, _ runner: FakeHookRunner) async -> [FakeHookRunner.Call] {
        hook.send(event("last"))
        runner.release()
        await pollUntil { runner.calls.last?.object["take"] as? String == "last" }
        return Array(runner.calls.dropFirst())
    }

    private func takes(_ calls: [FakeHookRunner.Call]) -> [String] { calls.compactMap { $0.object["take"] as? String } }

    @Test(arguments: ["remove", "another script"])
    func whatWaitsForAScriptNoLongerChosenIsDropped(change: String) async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        let hook = await busyHook(store, runner)
        hook.send(event("waiting"))
        if change == "remove" {
            hook.remove()
            hook.choose(URL(fileURLWithPath: "/usr/bin/true"))
        } else {
            hook.choose(URL(fileURLWithPath: "/usr/bin/false"))
            // Back again doesn't bring it back.
            hook.choose(URL(fileURLWithPath: "/usr/bin/true"))
        }
        let ran = await rest(hook, runner)
        #expect(takes(ran) == ["last"])
    }

    @Test(arguments: [false, true])
    func turningTheTextOffStripsItFromWhatWaits(backOn: Bool) async {
        let store = HookDefaults()
        store.defaults.set(true, forKey: DictationHook.includeTextKey)
        let runner = FakeHookRunner()
        let hook = await busyHook(store, runner)
        hook.send(event("waiting", .finished, text: "private words"))
        hook.setIncludesText(false)
        if backOn { hook.setIncludesText(true) }
        let ran = await rest(hook, runner)
        #expect(takes(ran) == ["waiting", "last"])
        #expect(ran.first?.object["text"] == nil)
    }

    /// The preferences can change without going through the hook.
    @Test(arguments: ["text off", "script gone", "another script"])
    func theChoiceIsReadAgainAsEachJobStarts(change: String) async {
        let store = HookDefaults()
        store.defaults.set(true, forKey: DictationHook.includeTextKey)
        let runner = FakeHookRunner()
        let hook = await busyHook(store, runner)
        hook.send(event("waiting", .finished, text: "private words"))
        switch change {
        case "text off": store.defaults.set(false, forKey: DictationHook.includeTextKey)
        case "script gone": store.defaults.removeObject(forKey: DictationHook.pathKey)
        default: store.defaults.set("/usr/bin/false", forKey: DictationHook.pathKey)
        }
        runner.release()
        if change == "text off" {
            await pollUntil { runner.calls.count == 2 }
            #expect(runner.calls.last?.object["take"] as? String == "waiting")
            #expect(runner.calls.last?.object["text"] == nil)
        } else {
            // Time for a wrongly kept event to run.
            try? await Task.sleep(for: .milliseconds(100))
            #expect(runner.calls.count == 1)
        }
    }

    @Test func aJobQueuedWithTheTextOffNeverGainsIt() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        let hook = await busyHook(store, runner)
        hook.send(event("waiting", .finished, text: "private words"))
        hook.setIncludesText(true)
        let ran = await rest(hook, runner)
        #expect(takes(ran) == ["waiting", "last"])
        #expect(ran.first?.object["text"] == nil)
    }

    @Test func anotherScriptStartsWithTheTextOffAndTheSameOneKeepsIt() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.setIncludesText(true)
        hook.choose(URL(fileURLWithPath: "/usr/bin/true"))
        #expect(hook.includesText && store.defaults.bool(forKey: DictationHook.includeTextKey))
        hook.choose(URL(fileURLWithPath: "/usr/bin/false"))
        #expect(!hook.includesText && store.defaults.object(forKey: DictationHook.includeTextKey) == nil)
        hook.send(event("1", .finished, text: "private words"))
        await pollUntil { runner.calls.count == 1 }
        #expect(runner.calls.first?.object["text"] == nil)
    }

    /// A file that passes the check but can't start, such as a script with no `#!` line.
    @Test func theNoteForAFileThatWouldNotStartStaysUntilTheFileChanges() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("odd.sh", "exit 0")
        let store = HookDefaults(script: script)
        let runner = FakeHookRunner()
        runner.result = .cantRun
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("1"))
        await pollUntil { hook.cantRun }
        hook.recheck()
        await pollUntil { !hook.isLooking }
        #expect(hook.cantRun)
        // Choosing it again clears the note, and the next event decides.
        hook.choose(URL(fileURLWithPath: script))
        await pollUntil { !hook.isLooking }
        #expect(!hook.cantRun)
        hook.send(event("2"))
        await pollUntil { hook.cantRun }
        _ = try folder.script("odd.sh", "exit 0 # fixed")
        hook.recheck()
        await pollUntil { !hook.isLooking }
        #expect(!hook.cantRun)
    }

    private func url(_ path: String) -> URL { URL(fileURLWithPath: path) }

    /// Time for an answer that should change nothing to arrive.
    private func letAnswersLand() async { try? await Task.sleep(for: .milliseconds(100)) }

    @Test func aSlowLookAtTheFileHoldsNothingUp() async {
        let store = HookDefaults(script: nil)
        let runner = FakeHookRunner()
        let look = FakeLook()
        look.answer("/slow/a.sh", FakeLook.unrunnable)
        look.hold("/slow/a.sh")
        let hook = DictationHook(defaults: store.defaults, runner: runner, look: look.look)
        hook.choose(url("/slow/a.sh"))
        await pollUntil { look.paths.count == 1 }
        #expect(look.finished == 0 && hook.scriptName == "a.sh" && !hook.cantRun && hook.isLooking)
        // Refreshes while the drive isn't answering add no more waiting looks.
        hook.recheck()
        hook.recheck()
        hook.recheck()
        // Events still go out, in order.
        for take in ["1", "2", "3"] { hook.send(event(take)) }
        await pollUntil { runner.calls.count == 3 }
        #expect(runner.calls.map { $0.object["take"] as? String } == ["1", "2", "3"])
        await letAnswersLand()
        #expect(look.paths.count == 1)
        look.release("/slow/a.sh")
        await pollUntil { look.finished == 2 && !hook.isLooking }
        #expect(look.paths.count == 2 && hook.cantRun && !look.ranOnMain)
    }

    @Test(arguments: ["another script", "removed"], [false, true])
    func anAnswerAboutAScriptNoLongerChosenIsDropped(change: String, oldCanRun: Bool) async {
        let store = HookDefaults(script: nil)
        let look = FakeLook()
        look.answer("/slow/a.sh", oldCanRun ? FakeLook.fine : FakeLook.unrunnable)
        look.answer("/b.sh", oldCanRun ? FakeLook.unrunnable : FakeLook.fine)
        look.hold("/slow/a.sh")
        let hook = DictationHook(defaults: store.defaults, runner: FakeHookRunner(), look: look.look)
        hook.choose(url("/slow/a.sh"))
        await pollUntil { look.paths.count == 1 }
        if change == "removed" {
            hook.remove()
        } else {
            hook.choose(url("/b.sh"))
            await pollUntil { !hook.isLooking }
        }
        let shown = change == "another script" && oldCanRun
        #expect(hook.cantRun == shown)
        look.release("/slow/a.sh")
        await pollUntil { look.finished == look.paths.count }
        await letAnswersLand()
        #expect(hook.cantRun == shown)
        #expect(hook.scriptName == (change == "removed" ? nil : "b.sh"))
    }

    @Test func choosingTheSameScriptWhileItIsBeingLookedAtLooksAgain() async {
        let store = HookDefaults(script: nil)
        let look = FakeLook()
        look.answer("/slow/a.sh", FakeLook.unrunnable, FakeLook.fine)
        look.hold("/slow/a.sh")
        let hook = DictationHook(defaults: store.defaults, runner: FakeHookRunner(), look: look.look)
        hook.choose(url("/slow/a.sh"))
        await pollUntil { look.paths.count == 1 }
        hook.choose(url("/slow/a.sh"))
        look.release("/slow/a.sh")
        await pollUntil { look.finished == 2 && !hook.isLooking }
        await letAnswersLand()
        #expect(!hook.cantRun)
    }

    @Test func aLookOvertakenByARunIsTakenAgain() async {
        let store = HookDefaults(script: nil)
        let runner = FakeHookRunner()
        let look = FakeLook()
        look.answer("/slow/a.sh", FakeLook.fine, FakeLook.unrunnable)
        look.hold("/slow/a.sh")
        let hook = DictationHook(defaults: store.defaults, runner: runner, look: look.look)
        hook.choose(url("/slow/a.sh"))
        await pollUntil { look.paths.count == 1 }
        hook.send(event("1"))
        await pollUntil { runner.calls.count == 1 }
        await letAnswersLand()
        look.release("/slow/a.sh")
        await pollUntil { hook.cantRun }
        #expect(hook.cantRun && look.paths.count == 2)
    }

    /// The run is newer than a look started before it.
    @Test func aRunThatCouldNotStartOutranksAnOlderLook() async {
        let store = HookDefaults(script: nil)
        let runner = FakeHookRunner()
        runner.result = .cantRun
        let look = FakeLook()
        look.hold("/slow/a.sh")
        let hook = DictationHook(defaults: store.defaults, runner: runner, look: look.look)
        hook.choose(url("/slow/a.sh"))
        await pollUntil { look.paths.count == 1 }
        hook.send(event("1"))
        await pollUntil { hook.cantRun }
        look.release("/slow/a.sh")
        await pollUntil { !hook.isLooking }
        await letAnswersLand()
        #expect(hook.cantRun && !look.ranOnMain)
    }

    @Test func choosingAndRemovingAScript() async throws {
        let store = HookDefaults(script: nil)
        let directory = try ScriptFolder()
        defer { directory.remove() }
        let good = try directory.script("good.sh", "exit 0")
        let plain = try directory.script("plain.sh", "exit 0", mode: 0o644)
        let hook = DictationHook(defaults: store.defaults, runner: FakeHookRunner())
        #expect(hook.scriptName == nil && !hook.includesText && !hook.cantRun)
        hook.setIncludesText(true)
        #expect(!hook.includesText && store.defaults.object(forKey: DictationHook.includeTextKey) == nil)

        #expect(!hook.isChosen)
        hook.choose(URL(fileURLWithPath: plain))
        #expect(hook.isChosen)
        await pollUntil { !hook.isLooking }
        #expect(hook.scriptName == "plain.sh" && hook.cantRun)
        hook.choose(URL(fileURLWithPath: good))
        await pollUntil { !hook.isLooking }
        #expect(hook.scriptName == "good.sh" && !hook.cantRun)
        hook.setIncludesText(true)

        let reopened = DictationHook(defaults: store.defaults, runner: FakeHookRunner())
        #expect(reopened.scriptPath == good && reopened.includesText)

        hook.remove()
        #expect(hook.scriptPath == nil && !hook.includesText && !hook.cantRun && !hook.isChosen)
        #expect(store.defaults.object(forKey: DictationHook.pathKey) == nil)
        #expect(store.defaults.object(forKey: DictationHook.includeTextKey) == nil)
    }

    @Test func aScriptThatCantRunIsShownUntilOneRuns() async {
        let store = HookDefaults()
        let runner = FakeHookRunner()
        runner.result = .cantRun
        let hook = DictationHook(defaults: store.defaults, runner: runner)
        hook.send(event("1"))
        await pollUntil { hook.cantRun }
        #expect(hook.cantRun)
        runner.result = .exited(1)
        hook.send(event("2"))
        await pollUntil { !hook.cantRun }
        #expect(!hook.cantRun)
    }
}

/// A temporary folder of small scripts.
struct ScriptFolder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("hook-scripts-\(UUID().uuidString)", isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func path(_ name: String) -> String { url.appendingPathComponent(name).path }

    func script(_ name: String, _ body: String, mode: Int = 0o755) throws -> String {
        let path = path(name)
        try Data("#!/bin/sh\ncd \"$(dirname \"$0\")\"\n\(body)\n".utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
        return path
    }

    func read(_ name: String) -> String? {
        (try? String(contentsOfFile: path(name), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

/// Real processes, with small scripts.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1))) struct ScriptRunnerTests {
    private let megabyte = Data(repeating: UInt8(ascii: "a"), count: 1_048_576)
    private let quick = ScriptRunner(timeout: 0.5, killGrace: 0.2)

    private func run(_ runner: ScriptRunner, _ script: String, event: String = "started", input: Data = Data("{}".utf8)) async -> HookRunResult {
        await Task.detached { runner.run(script: script, event: event, input: input) }.value
    }

    private func alive(_ name: String, in folder: ScriptFolder) -> pid_t? {
        guard let pid = folder.read(name).flatMap({ pid_t($0) }), kill(pid, 0) == 0 else { return nil }
        return pid
    }

    @Test func theLimitsAreTenAndTwoSeconds() {
        #expect(ScriptRunner().timeout == 10 && ScriptRunner().killGrace == 2)
        #expect(ScriptRunner().directory == FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false))
    }

    @Test func theScriptGetsTheEventAndTheInputThenEndOfFile() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        // `cat` only returns once stdin ends.
        let script = try folder.script("a script.sh", "printf '%s %s' \"$#\" \"$1\" > args\ncat > input\necho noise; echo noise >&2")
        let input = Data("{\"text\":\"$(touch never)\"}".utf8)
        #expect(await run(ScriptRunner(), script, event: "finished", input: input) == .exited(0))
        #expect(folder.read("args") == "1 finished")
        #expect(folder.read("input") == String(decoding: input, as: UTF8.self))
        #expect(folder.read("never") == nil)
    }

    @Test func aWholeMegabyteArrives() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("count.sh", "wc -c > count")
        #expect(await run(ScriptRunner(), script, input: megabyte) == .exited(0))
        #expect(folder.read("count") == "1048576")
    }

    @Test func theEnvironmentIsCutDownAndTheDirectoryIsSet() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = folder.path("env.sh")
        try Data("#!/bin/sh\n/bin/pwd -P > \"${0%/*}/pwd\"\n/usr/bin/env > \"${0%/*}/env\"\n".utf8).write(to: URL(fileURLWithPath: script))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
        var runner = ScriptRunner()
        runner.environment = [
            "PATH": "/usr/bin:/bin", "HOME": "/tmp/home", "USER": "someone", "LANG": "en_US.UTF-8", "TMPDIR": "/tmp",
            "SECRET": "no", "DYLD_INSERT_LIBRARIES": "no",
        ]
        runner.directory = "/usr"
        #expect(await run(runner, script) == .exited(0))
        #expect(folder.read("pwd") == "/usr")
        let names = Set((folder.read("env") ?? "").split(separator: "\n").map { String($0.prefix { $0 != "=" }) })
        #expect(names.isSuperset(of: ScriptRunner.environmentKeys))
        // The shell adds its own three.
        #expect(names.subtracting(ScriptRunner.environmentKeys).isSubset(of: ["PWD", "SHLVL", "_", "OLDPWD"]))
    }

    @Test func aSignalTheAppIgnoresIsNotIgnoredByTheScript() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("signal.sh", "kill -INT $$\nexit 0")
        let before = signal(SIGINT, SIG_IGN)
        defer { signal(SIGINT, before) }
        #expect(await run(ScriptRunner(), script) == .signalled(SIGINT))
    }

    @Test func aScriptThatExitsAtOnceWithAMegabyteUnreadDoesNotEndTheApp() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("early.sh", "exit 3")
        #expect(await run(ScriptRunner(), script, input: megabyte) == .exited(3))
    }

    @Test func aScriptThatNeverReadsIsEndedAtItsLimit() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("deaf.sh", "exec sleep 30")
        #expect(await run(quick, script, input: megabyte) == .timedOut)
    }

    @Test func aChildThatKeepsStdinOpenDoesNotBlockTheWrite() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        // The duplicate keeps the pipe's read end open in the background child, which never reads it.
        let script = try folder.script("handoff.sh", "exec 3<&0\nsleep 30 <&3 &\necho $! > child\nexit 0")
        defer { if let pid = alive("child", in: folder) { kill(pid, SIGKILL) } }
        #expect(await run(ScriptRunner(), script, input: megabyte) == .exited(0))
        // Only a timeout ends what a script started.
        #expect(alive("child", in: folder) != nil)
    }

    @Test func aHungScriptAndWhatItStartedAreEnded() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("hang.sh", "sleep 30 &\necho $! > child\nwait")
        defer { if let pid = alive("child", in: folder) { kill(pid, SIGKILL) } }
        #expect(await run(quick, script) == .timedOut)
        #expect(folder.read("child") != nil)
        await pollUntil { alive("child", in: folder) == nil }
        #expect(alive("child", in: folder) == nil)
    }

    @Test func aScriptThatIgnoresTerminateIsKilled() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("stubborn.sh", "trap 'echo yes > asked' TERM\necho $$ > pid\nwhile :; do sleep 0.05; done")
        defer { if let pid = alive("pid", in: folder) { kill(pid, SIGKILL) } }
        #expect(await run(ScriptRunner(timeout: 1, killGrace: 0.3), script) == .timedOut)
        #expect(folder.read("asked") == "yes")
        #expect(alive("pid", in: folder) == nil)
    }

    @Test func aFileThatCantRunIsSkipped() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let plain = try folder.script("plain.sh", "echo ran > ran", mode: 0o644)
        let deleted = try folder.script("deleted.sh", "echo ran > ran")
        try FileManager.default.removeItem(atPath: deleted)
        let noInterpreter = folder.path("no-shebang")
        try Data("echo ran > ran\n".utf8).write(to: URL(fileURLWithPath: noInterpreter))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: noInterpreter)
        for script in [plain, deleted, folder.url.path, noInterpreter, folder.path("never-there")] {
            #expect(await run(ScriptRunner(), script) == .cantRun, "\(script)")
        }
        #expect(folder.read("ran") == nil)
    }

    @Test func theHookRunsARealScriptEndToEnd() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("log.sh", "cat >> log; echo \" $1\" >> log")
        let store = HookDefaults(script: script)
        let hook = DictationHook(defaults: store.defaults)
        hook.send(event("1", .started))
        hook.send(event("1", .stopped))
        await pollUntil { folder.read("log")?.hasSuffix("stopped") == true }
        let lines = (folder.read("log") ?? "").split(separator: "\n")
        #expect(lines.count == 2 && lines[0].hasSuffix("} started") && lines[1].hasSuffix("} stopped"))
    }
}
