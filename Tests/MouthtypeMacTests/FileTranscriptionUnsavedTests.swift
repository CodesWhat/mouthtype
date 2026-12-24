import AppKit
import Foundation
import MouthtypeCore
import Testing
@testable import MouthtypeMac

private actor UnsavedGate {
    private var held: Set<String> = []
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    private(set) var entered: [String] = []
    private(set) var broken = false
    func hold(_ name: String) { held.insert(name) }
    /// Later decodes fail.
    func breakFiles() { broken = true }
    func pass(_ name: String) async {
        entered.append(name)
        guard held.contains(name) else { return }
        await withCheckedContinuation { waiters[name] = $0 }
    }
    func release(_ name: String) {
        held.remove(name)
        waiters.removeValue(forKey: name)?.resume()
    }
}
private struct UnsavedDecoder: AudioFileDecoding {
    let gate: UnsavedGate
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        await gate.pass(url.lastPathComponent)
        if await gate.broken { throw AudioFileError.invalidAudio }
        return DecodedAudioFile(samples: url.lastPathComponent.utf8.map { Float($0) }, durationSeconds: 1)
    }
}
/// Each file "says" its own name. "silent" files say nothing and only "timed" ones give word timings.
private struct UnsavedEngine: Transcriber {
    let id = "unsaved", displayName = "Unsaved"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        let name = String(decoding: samples.map { UInt8($0) }, as: UTF8.self)
        if name.hasPrefix("silent") { return Transcription(text: "", processingSeconds: 0, engineID: id) }
        let words = name.hasPrefix("timed") ? [WordTiming(word: name, start: 0, end: 1, confidence: 1)] : []
        return Transcription(text: name, words: words, processingSeconds: 0, engineID: id)
    }
}

/// What a test's updater driver was asked to do.
@MainActor private final class UnsavedDriver: UpdateDriving {
    weak var delegate: (any UpdateDriverDelegate)?
    var onChange: (() -> Void)?
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = false
    var checks = 0
    func start() throws {}
    func checkForUpdates() { checks += 1 }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct FileTranscriptionUnsavedTests {
    private func queue(
        _ gate: UnsavedGate = UnsavedGate(), canBegin: @escaping @MainActor () -> Bool = { true }
    ) -> FileTranscriptionQueue {
        FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: UnsavedDecoder(gate: gate), engine: UnsavedEngine()) }, canBegin: canBegin,
            defaults: UserDefaults(suiteName: "file-unsaved-\(UUID().uuidString)")!, copy: { _ in })
    }
    private func urls(_ names: String...) -> [URL] { names.map { URL(fileURLWithPath: "/a/\($0)") } }
    private func idle(_ queue: FileTranscriptionQueue) async { await pollUntil { !queue.isBusy } }
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    /// Runs a done file again, which needs a change to "Identify speakers" since its last completed run.
    private func runAgain(_ queue: FileTranscriptionQueue, _ index: Int = 0) {
        queue.setIdentifySpeakers(!queue.identifySpeakers)
        queue.retry(queue.items[index].id)
    }

    // MARK: What is unsaved

    @Test func aCompletedRunWithTextIsUnsavedUntilCopiedAndNoSpeechNeverIs() async {
        let gate = UnsavedGate()
        await gate.hold("one.wav")
        let queue = queue(gate)
        queue.add(urls("one.wav", "silent.wav"))
        #expect(queue.unsavedCount == 0)
        await gate.release("one.wav")
        await idle(queue)
        #expect(queue.items.map(\.model.isUnsaved) == [true, false] && queue.unsavedCount == 1)
        queue.items[0].model.copy()
        #expect(queue.unsavedCount == 0)
    }

    @Test func savingSettlesItAndAFailedSaveDoesNot() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = queue()
        queue.add(urls("one.wav"))
        await idle(queue)
        let model = queue.items[0].model
        let snapshot = try #require(model.snapshot())
        #expect(throws: (any Error).self) { try model.save(snapshot, to: root.appendingPathComponent("missing/one.txt"), as: .text) }
        // No word timings, so there is nothing to write as subtitles.
        #expect(throws: AudioFileError.noWordTimings) { try model.save(snapshot, to: root.appendingPathComponent("one.srt"), as: .srt) }
        #expect(model.isUnsaved)
        try model.save(snapshot, to: root.appendingPathComponent("one.txt"), as: .text)
        #expect(!model.isUnsaved)
    }

    @Test func savingASnapshotFromBeforeANewerRunLeavesTheNewTextUnsaved() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = queue()
        queue.add(urls("one.wav"))
        await idle(queue)
        let model = queue.items[0].model
        let earlier = try #require(model.snapshot())
        runAgain(queue)
        await idle(queue)
        try model.save(earlier, to: root.appendingPathComponent("earlier.txt"), as: .text)
        #expect(model.isUnsaved)
        try model.save(try #require(model.snapshot()), to: root.appendingPathComponent("newer.txt"), as: .text)
        #expect(!model.isUnsaved)
        // Running again makes it unsaved again, though the text is the same.
        runAgain(queue)
        await idle(queue)
        #expect(model.isUnsaved)
    }

    @Test(arguments: [false, true])
    func aFailedOrCancelledRunLeavesTheEarlierStatusAlone(copied: Bool) async {
        let gate = UnsavedGate()
        let queue = queue(gate)
        queue.add(urls("one.wav"))
        await idle(queue)
        let model = queue.items[0].model
        if copied { model.copy() }

        await gate.hold("one.wav")
        runAgain(queue)
        #expect(model.isUnsaved == !copied)
        queue.cancel()
        await gate.release("one.wav")
        await idle(queue)
        #expect(model.state == .cancelled && model.isUnsaved == !copied)

        await gate.breakFiles()
        queue.retry(queue.items[0].id)
        await idle(queue)
        #expect(model.state == .failed && model.isUnsaved == !copied)
    }

    @Test func saveAllSettlesOnlyWhatItWrote() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        // A name too long to write once the extension is on it.
        let long = "timed" + String(repeating: "x", count: 247) + ".wav"
        let queue = queue()
        queue.add(urls("timed.wav", "plain.wav", long))
        await idle(queue)
        let subtitles = queue.saveAll(to: root, as: .srt)
        #expect(subtitles.saved == ["timed.srt"] && subtitles.skipped == ["plain.wav"] && subtitles.failed == [long])
        #expect(queue.items.map(\.model.isUnsaved) == [false, true, true])
        let text = queue.saveAll(to: root, as: .text)
        #expect(text.failed == [long])
        #expect(queue.items.map(\.model.isUnsaved) == [false, false, true])
    }

    // MARK: Installing an update

    private func updater(_ queue: FileTranscriptionQueue, driver: UnsavedDriver) -> AppUpdater {
        let updater = AppUpdater(
            driver: driver, activity: { queue.isBusy ? .fileTranscription : .idle },
            installHold: { UpdateInstallHold(waitingFiles: queue.waitingCount > 0, unsavedTranscripts: queue.unsavedCount > 0) })
        updater.start()
        return updater
    }

    @Test func anInstallWaitsForAPausedQueueWhichCanStillBeResumedThenGoesByItself() async {
        let gate = UnsavedGate()
        await gate.hold("one.wav")
        var seen: AppUpdater?
        let queue = queue(gate, canBegin: { seen?.blocksNewWork != true })
        let driver = UnsavedDriver()
        let updater = updater(queue, driver: driver)
        seen = updater
        queue.add(urls("one.wav", "two.wav"))
        queue.pause()
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        await gate.release("one.wav")
        await idle(queue)
        #expect(queue.canResume && installed == 0 && !updater.blocksNewWork)
        // Resume and adding a file both work while the install waits.
        queue.resume()
        queue.add(urls("silent.wav"))
        #expect(queue.isBusy)
        await idle(queue)
        #expect(queue.items.map(\.model.state) == [.finished, .finished, .empty] && installed == 0)
        queue.items[0].model.copy()
        updater.refreshActivity()
        #expect(installed == 0)
        // Nothing refreshes the updater here: it watches the queue.
        queue.items[1].model.copy()
        await pollUntil { installed == 1 }
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func removingTheLastThingInTheWayLetsTheInstallGo() async {
        let queue = queue(canBegin: { false })
        let updater = updater(queue, driver: UnsavedDriver())
        queue.add(urls("one.wav"))
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        queue.remove(queue.items[0].id)
        await pollUntil { installed == 1 }
        #expect(installed == 1)
    }

    @Test func aDeferredInstallLeavesTheQueueToBeResumed() async {
        var seen: AppUpdater?
        let queue = queue(canBegin: { seen?.blocksNewWork != true })
        let updater = updater(queue, driver: UnsavedDriver())
        seen = updater
        #expect(!updater.postponeInstallation {})
        #expect(updater.blocksNewWork)
        queue.add(urls("one.wav"))
        #expect(!queue.isBusy && queue.pauseReason == FileTranscriptionQueue.busyReason)
        updater.installWasDeferred()
        queue.resume()
        #expect(queue.isBusy)
        await idle(queue)
        #expect(queue.items.map(\.model.state) == [.finished])
    }

    // MARK: Clear Finished

    @Test func clearFinishedAsksOnlyWhenItWouldDropAnUnsavedTranscript() async {
        let queue = queue()
        queue.add(urls("one.wav", "two.wav", "silent.wav"))
        await idle(queue)
        var asked: [Int] = []
        var answer = false
        let clear = {
            FileTranscriptionPanels.clearFinished(queue: queue) { count, reply in
                asked.append(count)
                reply(answer)
            }
        }
        clear()
        #expect(asked == [2] && queue.items.count == 3)
        answer = true
        clear()
        #expect(asked == [2, 2] && queue.items.isEmpty)

        queue.add(urls("one.wav", "silent.wav"))
        await idle(queue)
        queue.items[0].model.copy()
        clear()
        #expect(asked == [2, 2] && queue.items.isEmpty)
    }

    @Test func clearDropsOnlyTheTranscriptsTheQuestionCounted() async {
        let queue = queue()
        queue.add(urls("one.wav", "two.wav"))
        await idle(queue)
        queue.items[1].model.copy()
        var reply: (@MainActor (Bool) -> Void)?
        FileTranscriptionPanels.clearFinished(queue: queue) { _, answer in reply = answer }
        // While the question is up a new file finishes and the saved one runs again.
        runAgain(queue, 1)
        queue.add(urls("three.wav"))
        await idle(queue)
        reply?(true)
        #expect(queue.items.map(\.model.filename) == ["two.wav", "three.wav"] && queue.unsavedCount == 2)
    }

    @Test func theClearQuestionDefaultsToCancel() {
        let one = FileTranscriptionPanels.clearAlert(unsaved: 1), many = FileTranscriptionPanels.clearAlert(unsaved: 3)
        #expect(one.messageText == "Clear 1 unsaved transcript?")
        #expect(one.informativeText == "It hasn\u{2019}t been copied or saved. Clearing can\u{2019}t be undone.")
        #expect(many.messageText == "Clear 3 unsaved transcripts?")
        #expect(many.informativeText == "They haven\u{2019}t been copied or saved. Clearing can\u{2019}t be undone.")
        #expect(one.buttons.map(\.title) == ["Cancel", "Clear"])
        #expect(one.buttons.map(\.keyEquivalent) == ["\r", ""])
        #expect(one.buttons.map(\.hasDestructiveAction) == [false, true])
    }

    @Test(arguments: ["\r", "\u{1b}"])
    func returnAndEscapeBothCancelTheQuestions(key: String) throws {
        for alert in [FileTranscriptionPanels.clearAlert(unsaved: 1), FileTranscriptionPanels.quitAlert(FileTranscriptionQueue.QuitLosses(unsaved: 1, waiting: 1))] {
            let spy = PressSpy()
            for button in alert.buttons {
                button.target = spy
                button.action = #selector(PressSpy.press(_:))
            }
            // Showing an alert lays it out again, which must keep both keys.
            alert.layout()
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: alert.window.windowNumber, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: key == "\r" ? 36 : 53))
            #expect(alert.window.performKeyEquivalent(with: event))
            #expect(spy.pressed == ["Cancel"])
        }
    }

    // MARK: Quit

    private typealias Losses = FileTranscriptionQueue.QuitLosses

    private func delegate(_ queue: FileTranscriptionQueue, answer: Bool) -> (AppDelegate, QuitLog) {
        let delegate = AppDelegate()
        let log = QuitLog()
        log.answer = answer
        delegate.fileTranscriptionQueue = queue
        delegate.confirmQuitWithFiles = { losses in
            log.asked.append(losses)
            return log.answer
        }
        delegate.replyToTermination = { _, ready in log.replies.append(ready) }
        return (delegate, log)
    }

    /// The app's own updater, with a driver and the dictation phase a launched app would have.
    private func launchedUpdater(_ delegate: AppDelegate, phase: PhaseBox = PhaseBox()) -> AppUpdater {
        delegate.appUpdater = delegate.makeUpdater(driver: UnsavedDriver(), phase: { phase.value })
        delegate.appUpdater.start()
        return delegate.appUpdater
    }

    private func unsavedAndWaiting() async -> FileTranscriptionQueue {
        let gate = UnsavedGate()
        await gate.hold("one.wav")
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        queue.pause()
        await gate.release("one.wav")
        await idle(queue)
        return queue
    }

    private func running(_ names: String...) async -> (FileTranscriptionQueue, UnsavedGate) {
        let gate = UnsavedGate()
        await gate.hold(names[0])
        let queue = queue(gate)
        queue.add(names.map { URL(fileURLWithPath: "/a/\($0)") })
        await pollUntil { queue.isBusy }
        return (queue, gate)
    }

    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    @Test func quitAsksAboutUnsavedTranscriptsAndWaitingFilesAndCancelStays() async {
        let queue = await unsavedAndWaiting()
        let (delegate, log) = delegate(queue, answer: false)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked == [Losses(unsaved: 1, waiting: 1)] && queue.items.count == 2 && queue.unsavedCount == 1)
        log.answer = true
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await pollUntil { log.replies == [true] }
        #expect(log.asked.count == 2)
    }

    @Test func quitCountsTheRunningFileButNotOneThatIsOnlyCancelling() async {
        let (queue, gate) = await running("one.wav", "two.wav")
        let (delegate, log) = delegate(queue, answer: false)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked == [Losses(transcribing: 1, waiting: 1)] && queue.isBusy)
        queue.remove(queue.items[1].id)
        queue.cancel()
        #expect(queue.items[0].model.state == .cancelling && queue.quitLosses == Losses())
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        #expect(log.asked.count == 1)
        await gate.release("one.wav")
        await pollUntil { log.replies == [true] }
    }

    @Test func quitDoesNotAskWhenNothingWouldBeLost() async {
        let queue = queue()
        queue.add(urls("one.wav", "silent.wav"))
        await idle(queue)
        queue.items[0].model.copy()
        let (delegate, log) = delegate(queue, answer: false)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await pollUntil { log.replies == [true] }
        #expect(log.asked.isEmpty)
    }

    /// Quits from a run loop block, as a menu or Apple event quit arrives, so a loop run under the question can finish files.
    private func quitFromTheRunLoop(_ delegate: AppDelegate) async -> NSApplication.TerminateReply {
        await withCheckedContinuation { done in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
                MainActor.assumeIsolated { done.resume(returning: delegate.applicationShouldTerminate(NSApplication.shared)) }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    @Test(arguments: [("one.wav", false), ("one.wav", true), ("silent.wav", false)])
    func aFileFinishingUnderTheQuestionIsAskedAboutOnlyWhenItAddsATranscript(name: String, secondAnswer: Bool) async {
        let (queue, gate) = await running(name)
        let (delegate, log) = delegate(queue, answer: true)
        delegate.confirmQuitWithFiles = { losses in
            log.asked.append(losses)
            guard log.asked.count == 1 else { return secondAnswer }
            Task.detached { await gate.release(name) }
            // The alert's own loop, which lets the run complete while the question is up.
            let end = Date().addingTimeInterval(10)
            while queue.isBusy, Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            return true
        }
        let reply = await quitFromTheRunLoop(delegate)
        #expect(!queue.isBusy)
        if name.hasPrefix("silent") {
            #expect(log.asked == [Losses(transcribing: 1)] && reply == .terminateLater)
        } else {
            #expect(log.asked == [Losses(transcribing: 1), Losses(unsaved: 1)])
            #expect(reply == (secondAnswer ? .terminateLater : .terminateCancel))
        }
    }

    @Test func theDraftQuestionComesFirstAndTheFileQuestionAfterIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-quit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let spellings = SpellingEditor(store: FileVocabulary(url: dir.appendingPathComponent("dictionary.json")))
        let model = SettingsModel(defaults: UserDefaults(suiteName: "file-quit-\(UUID().uuidString)")!, spellings: spellings)
        model.page = .dictionary
        spellings.newSpelling()
        spellings.heardInput = "mouth type"
        let (delegate, log) = delegate(await unsavedAndWaiting(), answer: false)
        let window = SettingsWindow(model: model, reduceTransparency: { true })
        defer { window.close() }
        delegate.settingsWindow = window
        delegate.settingsWindowBuilt = true
        var questions: [String] = []
        var discard = false
        model.confirmDiscard = { _, _ in
            questions.append("draft")
            return discard
        }
        delegate.confirmQuitWithFiles = { _ in
            questions.append("files")
            return log.answer
        }
        // Keep Editing ends it there.
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(questions == ["draft"])
        // Discard, then Cancel on the files: the draft is still there.
        discard = true
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(questions == ["draft", "draft", "files"] && spellings.isDirty)
        log.answer = true
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await pollUntil { log.replies == [true] }
        #expect(questions == ["draft", "draft", "files", "draft", "files"] && !spellings.isDirty)
    }

    @Test func aSignalQuitNeverAsks() async {
        let (delegate, log) = delegate(await unsavedAndWaiting(), answer: false)
        delegate.signalShutdown = true
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await pollUntil { log.replies == [true] }
        #expect(log.asked.isEmpty)
    }

    @Test func aSecondQuitDoesNotStackAnotherQuestion() async {
        let (delegate, log) = delegate(await unsavedAndWaiting(), answer: false)
        var nested: [NSApplication.TerminateReply] = []
        delegate.confirmQuitWithFiles = { losses in
            log.asked.append(losses)
            if log.asked.count == 1 { nested.append(delegate.applicationShouldTerminate(NSApplication.shared)) }
            return false
        }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(nested == [.terminateCancel] && log.asked.count == 1)
        // The next quit asks as usual.
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked.count == 2)
    }

    @Test func aCancelledSparkleQuitDefersTheInstall() async {
        let (delegate, log) = delegate(await unsavedAndWaiting(), answer: false)
        let updater = launchedUpdater(delegate)
        updater.updateWillRelaunch()
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked == [Losses(unsaved: 1, waiting: 1)] && !updater.blocksNewWork && updater.installDeferred)
    }

    @Test func theAppsUpdaterNoticesTheListClearingByItself() async {
        let queue = await unsavedAndWaiting()
        let (delegate, _) = delegate(queue, answer: false)
        #expect(delegate.updateInstallHold == UpdateInstallHold(waitingFiles: true, unsavedTranscripts: true))
        let updater = launchedUpdater(delegate)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        queue.items[0].model.copy()
        await settle()
        #expect(installed == 0)
        queue.remove(queue.items[1].id)
        await pollUntil { installed == 1 }
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func cancellingAQuitKeepsAPendingInstallWhichGoesLater() async {
        let queue = await unsavedAndWaiting()
        let (delegate, log) = delegate(queue, answer: false)
        let updater = launchedUpdater(delegate)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked.count == 1 && !updater.installDeferred && installed == 0)
        queue.items[0].model.copy()
        queue.remove(queue.items[1].id)
        await pollUntil { installed == 1 }
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func anAgreedQuitDuringARunningFileNeverStartsThePendingInstall() async {
        let (queue, gate) = await running("one.wav")
        let (delegate, log) = delegate(queue, answer: true)
        let updater = launchedUpdater(delegate)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        #expect(log.asked == [Losses(transcribing: 1)])
        // The file ends and everything clears while the app is on its way out.
        await gate.release("one.wav")
        await idle(queue)
        queue.items[0].model.copy()
        await pollUntil { log.replies == [true] }
        updater.refreshActivity()
        await settle()
        #expect(installed == 0 && !updater.blocksNewWork)
    }

    @Test(arguments: [DictationController.Phase.recording, .processing])
    func aQuitDuringDictationWithAPendingInstallGoesAheadWithoutStartingIt(phase: DictationController.Phase) async {
        let (delegate, log) = delegate(queue(), answer: false)
        let box = PhaseBox()
        box.value = phase
        let updater = launchedUpdater(delegate, phase: box)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        box.value = .idle
        updater.refreshActivity()
        await pollUntil { log.replies == [true] }
        await settle()
        #expect(installed == 0 && log.asked.isEmpty)
    }

    @Test(arguments: [false, true])
    func aFailedSaveOnQuitLetsAPendingInstallGoUnlessAnotherQuitWasAgreed(quitAgain: Bool) async {
        let (delegate, log) = delegate(queue(), answer: false)
        let box = PhaseBox()
        box.value = .recording
        let updater = launchedUpdater(delegate, phase: box)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        // Only the first save fails.
        log.saves = [false, true]
        delegate.preserveForQuit = { log.saves.removeFirst() }
        delegate.reportUnsavedRecording = {
            log.warnings += 1
            if quitAgain { log.nested.append(delegate.applicationShouldTerminate(NSApplication.shared)) }
        }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await pollUntil { log.replies == (quitAgain ? [false, true] : [false]) }
        box.value = .idle
        updater.refreshActivity()
        await settle()
        #expect(log.warnings == 1 && log.nested == (quitAgain ? [.terminateLater] : []))
        #expect(installed == (quitAgain ? 0 : 1))
    }

    @Test func quitAnsweredAfterASignalQuitFailedUnderTheQuestionHoldsTheInstallAgain() async {
        let queue = await unsavedAndWaiting()
        let (delegate, log) = delegate(queue, answer: true)
        let box = PhaseBox()
        box.value = .recording
        let updater = launchedUpdater(delegate, phase: box)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        log.saves = [false, true]
        delegate.preserveForQuit = { log.saves.removeFirst() }
        delegate.confirmQuitWithFiles = { losses in
            log.asked.append(losses)
            delegate.signalShutdown = true
            log.nested.append(delegate.applicationShouldTerminate(NSApplication.shared))
            // The alert's own loop, which lets the signal quit fail while the question is up.
            let end = Date().addingTimeInterval(10)
            while log.replies.isEmpty, Date() < end { RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            return true
        }
        let reply = await quitFromTheRunLoop(delegate)
        #expect(reply == .terminateLater && log.nested == [.terminateLater])
        await pollUntil { log.replies == [false, true] }
        // Nothing else holds the install now: not the dictation, and not the file list.
        queue.items[0].model.copy()
        queue.remove(queue.items[1].id)
        box.value = .idle
        updater.refreshActivity()
        await settle()
        #expect(installed == 0 && log.asked.count == 1)
    }

    @Test func aStartedInstallStillRefusesAQuitDuringWork() async {
        let (queue, gate) = await running("one.wav")
        let (delegate, log) = delegate(queue, answer: true)
        let updater = launchedUpdater(delegate)
        updater.updateWillRelaunch()
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked.isEmpty && updater.installDeferred)
        await gate.release("one.wav")
        await idle(queue)
    }

    @Test(arguments: [
        (1, 0, 0, "1 unsaved transcript", "Copy or save it before quitting, or it\u{2019}s lost."),
        (2, 0, 0, "2 unsaved transcripts", "Copy or save them before quitting, or they\u{2019}re lost."),
        (0, 0, 1, "1 file waiting", "It won\u{2019}t be transcribed. Your original file stays unchanged."),
        (0, 0, 3, "3 files waiting", "They won\u{2019}t be transcribed. Your original files stay unchanged."),
        (0, 1, 0, "1 file still being transcribed", "It won\u{2019}t be transcribed. Your original file stays unchanged."),
        (
            0, 1, 2, "1 file still being transcribed and 2 files waiting",
            "They won\u{2019}t be transcribed. Your original files stay unchanged."
        ),
        (
            1, 0, 2, "1 unsaved transcript and 2 files waiting",
            "Copy or save it before quitting, or it\u{2019}s lost. Waiting files won\u{2019}t be transcribed."
        ),
        (
            1, 1, 0, "1 unsaved transcript and 1 file still being transcribed",
            "Copy or save it before quitting, or it\u{2019}s lost. The file being transcribed won\u{2019}t be finished."
        ),
        (
            2, 1, 3, "2 unsaved transcripts, 1 file still being transcribed and 3 files waiting",
            "Copy or save them before quitting, or they\u{2019}re lost. Unfinished files won\u{2019}t be transcribed."
        ),
    ])
    func theQuitQuestionSaysWhatWouldBeLost(unsaved: Int, transcribing: Int, waiting: Int, named: String, detail: String) {
        let alert = FileTranscriptionPanels.quitAlert(Losses(unsaved: unsaved, transcribing: transcribing, waiting: waiting))
        #expect(alert.messageText == "Quit with \(named)?")
        #expect(alert.informativeText == detail)
        #expect(alert.buttons.map(\.title) == ["Cancel", "Quit"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", ""])
    }
}

@MainActor private final class PressSpy: NSObject {
    var pressed: [String] = []
    @objc func press(_ sender: NSButton) { pressed.append(sender.title) }
}

@MainActor private final class QuitLog {
    var answer = false
    var asked: [FileTranscriptionQueue.QuitLosses] = []
    var replies: [Bool] = []
    var saves: [Bool] = []
    var warnings = 0
    var nested: [NSApplication.TerminateReply] = []
}

@MainActor private final class PhaseBox {
    var value = DictationController.Phase.idle
}
