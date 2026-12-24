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
        for alert in [FileTranscriptionPanels.clearAlert(unsaved: 1), FileTranscriptionPanels.quitAlert(unsaved: 1, waiting: 1)] {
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

    private func delegate(_ queue: FileTranscriptionQueue, answer: Bool) -> (AppDelegate, QuitLog) {
        let delegate = AppDelegate()
        let log = QuitLog()
        log.answer = answer
        delegate.fileTranscriptionQueue = queue
        delegate.confirmQuitWithFiles = { unsaved, waiting in
            log.asked.append([unsaved, waiting])
            return log.answer
        }
        delegate.replyToTermination = { _, ready in log.replies.append(ready) }
        return (delegate, log)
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

    @Test func quitAsksAboutUnsavedTranscriptsAndWaitingFilesAndCancelStays() async {
        let queue = await unsavedAndWaiting()
        let (delegate, log) = delegate(queue, answer: false)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked == [[1, 1]] && queue.items.count == 2 && queue.unsavedCount == 1)
        log.answer = true
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        await pollUntil { log.replies == [true] }
        #expect(log.asked.count == 2)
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
        delegate.confirmQuitWithFiles = { unsaved, waiting in
            log.asked.append([unsaved, waiting])
            if log.asked.count == 1 { nested.append(delegate.applicationShouldTerminate(NSApplication.shared)) }
            return false
        }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(nested == [.terminateCancel] && log.asked.count == 1)
        // The next quit asks as usual.
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked.count == 2)
    }

    /// Stands in for a launched app that is idle: an unlaunched delegate reports starting, which refuses the quit before any question.
    private func idleUpdater(_ delegate: AppDelegate) -> AppUpdater {
        delegate.appUpdater = AppUpdater(driver: nil, activity: { .idle }, installHold: { delegate.updateInstallHold })
        return delegate.appUpdater
    }

    @Test func aCancelledSparkleQuitDefersTheInstall() async {
        let (delegate, log) = delegate(await unsavedAndWaiting(), answer: false)
        let updater = idleUpdater(delegate)
        updater.updateWillRelaunch()
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked == [[1, 1]] && !updater.blocksNewWork && updater.installDeferred)
    }

    @Test func cancellingAQuitKeepsAWaitingInstallWhichGoesOnceTheListAllowsIt() async {
        let queue = await unsavedAndWaiting()
        let (delegate, log) = delegate(queue, answer: false)
        #expect(delegate.updateInstallHold == UpdateInstallHold(waitingFiles: true, unsavedTranscripts: true))
        let updater = idleUpdater(delegate)
        var installed = 0
        #expect(updater.postponeInstallation { installed += 1 })
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(log.asked == [[1, 1]] && !updater.installDeferred && installed == 0)
        queue.items[0].model.copy()
        queue.remove(queue.items[1].id)
        #expect(delegate.updateInstallHold == UpdateInstallHold())
        updater.refreshActivity()
        #expect(installed == 1 && updater.blocksNewWork)
    }

    @Test func theQuitQuestionSaysWhatWouldBeLost() {
        let unsaved = FileTranscriptionPanels.quitAlert(unsaved: 1, waiting: 0)
        #expect(unsaved.messageText == "Quit with 1 unsaved transcript?")
        #expect(unsaved.informativeText == "Copy or save it before quitting, or it\u{2019}s lost.")
        #expect(unsaved.buttons.map(\.title) == ["Cancel", "Quit"])
        #expect(unsaved.buttons.map(\.keyEquivalent) == ["\r", ""])
        let many = FileTranscriptionPanels.quitAlert(unsaved: 2, waiting: 0)
        #expect(many.messageText == "Quit with 2 unsaved transcripts?")
        #expect(many.informativeText == "Copy or save them before quitting, or they\u{2019}re lost.")
        let one = FileTranscriptionPanels.quitAlert(unsaved: 0, waiting: 1)
        #expect(one.messageText == "Quit with 1 file waiting?")
        #expect(one.informativeText == "It won\u{2019}t be transcribed. Your original file stays unchanged.")
        let waiting = FileTranscriptionPanels.quitAlert(unsaved: 0, waiting: 3)
        #expect(waiting.messageText == "Quit with 3 files waiting?")
        #expect(waiting.informativeText == "They won\u{2019}t be transcribed. Your original files stay unchanged.")
        let both = FileTranscriptionPanels.quitAlert(unsaved: 1, waiting: 2)
        #expect(both.messageText == "Quit with 1 unsaved transcript and 2 files waiting?")
        #expect(both.informativeText == "Copy or save it before quitting, or it\u{2019}s lost. Waiting files won\u{2019}t be transcribed.")
    }
}

@MainActor private final class PressSpy: NSObject {
    var pressed: [String] = []
    @objc func press(_ sender: NSButton) { pressed.append(sender.title) }
}

@MainActor private final class QuitLog {
    var answer = false
    var asked: [[Int]] = []
    var replies: [Bool] = []
}
