import AppKit
import Foundation
import Testing
import MouthtypeCore
@testable import MouthtypeMac

/// Holds named files in the decoder until the test lets them through, and records the order they arrived in.
private actor QueueGate {
    private(set) var entered: [String] = []
    private var held: Set<String>
    private var waiters: [String: CheckedContinuation<Void, Never>] = [:]
    private(set) var broken: Set<String> = []
    init(holding: Set<String> = []) { held = holding }
    func hold(_ name: String) { held.insert(name) }
    /// Later decodes of `name` fail, or work again.
    func setBroken(_ name: String, _ value: Bool) { if value { broken.insert(name) } else { broken.remove(name) } }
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

/// Each file "says" its own name, so a transcript shows which file it came from. Files starting with "bad" don't decode.
private struct QueueDecoder: AudioFileDecoding {
    let gate: QueueGate
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        await gate.pass(url.lastPathComponent)
        let broken = await gate.broken.contains(url.lastPathComponent)
        if url.lastPathComponent.hasPrefix("bad") || broken { throw AudioFileError.invalidAudio }
        return DecodedAudioFile(samples: url.lastPathComponent.utf8.map { Float($0) }, durationSeconds: 1)
    }
}
private struct QueueEngine: Transcriber {
    let id = "queue", displayName = "Queue"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        let name = String(decoding: samples.map { UInt8($0) }, as: UTF8.self)
        if name.hasPrefix("silent") { return Transcription(text: "", processingSeconds: 0, engineID: id) }
        let words = name.hasPrefix("timed") ? [WordTiming(word: name, start: 0, end: 1, confidence: 1)] : []
        return Transcription(text: name, words: words, processingSeconds: 0, engineID: id)
    }
}

/// Labels everything as one speaker, after failing as many times as it is told to.
private actor FlakyDiarizer: SpeakerDiarizing {
    private var prepareFailures: Int
    private var spanFailures: Int
    private let findsSpeakers: Bool
    init(prepareFailures: Int = 0, spanFailures: Int = 0, findsSpeakers: Bool = true) {
        self.prepareFailures = prepareFailures
        self.spanFailures = spanFailures
        self.findsSpeakers = findsSpeakers
    }
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws {
        guard prepareFailures > 0 else { return }
        prepareFailures -= 1
        throw URLError(.notConnectedToInternet)
    }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        if spanFailures > 0 {
            spanFailures -= 1
            throw SpeakerDiarizationError.notPrepared
        }
        return findsSpeakers ? [SpeakerSpan(speaker: "a", start: 0, end: 1)] : []
    }
}

@MainActor private final class Recorder {
    var mayBegin = true
    var modelReady = true
    var activity: [Bool] = []
    var jobs = 0
    var diarizers = 0
    var copies: [String] = []
}

@MainActor @Suite struct FileTranscriptionQueueTests {
    private let recorder = Recorder()

    private func queue(_ gate: QueueGate = QueueGate(), defaults: UserDefaults? = nil, diarizer: (any SpeakerDiarizing)? = nil) -> FileTranscriptionQueue {
        let recorder = recorder
        var seen: FileTranscriptionQueue?
        let queue = FileTranscriptionQueue(
            makeJob: {
                guard recorder.modelReady else { throw CocoaError(.featureUnsupported) }
                recorder.jobs += 1
                return AudioFileTranscription(decoder: QueueDecoder(gate: gate), engine: QueueEngine())
            }, canBegin: { recorder.mayBegin }, activityChanged: { recorder.activity.append(seen?.isBusy == true) },
            makeSpeakerDiarizer: {
                recorder.diarizers += 1
                return diarizer
            }, defaults: defaults ?? Self.freshDefaults(), copy: { recorder.copies.append($0) })
        seen = queue
        return queue
    }

    private static func freshDefaults() -> UserDefaults {
        UserDefaults(suiteName: "file-queue-\(UUID().uuidString)")!
    }
    private func urls(_ names: String...) -> [URL] { names.map { URL(fileURLWithPath: "/a/\($0)") } }
    private func until(_ condition: () async -> Bool) async {
        for _ in 0..<3000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("Condition never held")
    }
    private func idle(_ queue: FileTranscriptionQueue) async { await until { !queue.isBusy } }
    private func names(_ queue: FileTranscriptionQueue) -> [String] { queue.items.map(\.model.filename) }
    private func states(_ queue: FileTranscriptionQueue) -> [FileTranscriptionModel.State] { queue.items.map(\.model.state) }
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    // MARK: Order and hand-off

    @Test func filesAreTranscribedOneAtATimeInOrder() async {
        let gate = QueueGate(holding: ["one.wav", "two.wav"])
        let queue = queue(gate)
        #expect(queue.add(urls("one.wav", "two.wav", "three.wav")))
        await until { await gate.entered == ["one.wav"] }
        #expect(states(queue) == [.preparing, .idle, .idle] && recorder.jobs == 1)
        #expect(queue.items.map(\.model.statusText) == ["Preparing\u{2026}", "Waiting", "Waiting"])
        await gate.release("one.wav")
        await until { await gate.entered == ["one.wav", "two.wav"] }
        #expect(states(queue) == [.finished, .preparing, .idle] && recorder.jobs == 2)
        await gate.release("two.wav")
        await idle(queue)
        #expect(queue.items.map(\.model.text) == ["one.wav", "two.wav", "three.wav"])
        #expect(await gate.entered == ["one.wav", "two.wav", "three.wav"])
        #expect(queue.items.map(\.model.statusText) == ["Transcript ready", "Transcript ready", "Transcript ready"])
    }

    @Test func filesCanBeAddedWhileOneIsRunning() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav"))
        await until { await gate.entered == ["one.wav"] }
        #expect(queue.add(urls("two.wav")))
        #expect(queue.isBusy && states(queue) == [.preparing, .idle])
        await gate.release("one.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .finished])
    }

    @Test func thereIsNoIdleMomentBetweenTwoFiles() async {
        let gate = QueueGate()
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav", "bad.wav", "three.wav"))
        #expect(queue.isBusy)
        for _ in 0..<100_000 where queue.items.last?.model.state != .finished {
            #expect(queue.isBusy)
            await Task.yield()
        }
        await idle(queue)
        // Every report but the last one saw the next file already running.
        #expect(recorder.activity == [true, true, true, true, false])
    }

    @Test func aFailureNeverStopsTheFilesAfterIt() async {
        let queue = queue()
        queue.add(urls("one.wav", "bad.wav", "silent.wav", "two.wav"))
        await idle(queue)
        #expect(states(queue) == [.finished, .failed, .empty, .finished])
        #expect(queue.items[1].model.errorMessage == AudioFileError.invalidAudio.errorDescription)
        #expect(queue.items[2].model.statusText == "No speech found")
        #expect(!queue.isPaused)
    }

    // MARK: Cancel, pause, retry

    @Test func cancelStopsTheRunningFileAndPausesUntilResume() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        queue.cancel()
        #expect(queue.isPaused && queue.isBusy && states(queue) == [.cancelling, .idle])
        await gate.release("one.wav")
        await idle(queue)
        #expect(states(queue) == [.cancelled, .idle] && queue.isPaused && queue.pauseReason == nil && recorder.jobs == 1)
        #expect(queue.canResume && !queue.canPause)
        queue.resume()
        #expect(queue.isBusy && !queue.isPaused)
        await idle(queue)
        #expect(states(queue) == [.cancelled, .finished])
    }

    @Test func resumeWhileStillCancellingWaitsForTheCancelledFileToSettle() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        queue.cancel()
        queue.resume()
        #expect(recorder.jobs == 1 && states(queue) == [.cancelling, .idle])
        await gate.release("one.wav")
        await idle(queue)
        #expect(states(queue) == [.cancelled, .finished])
    }

    @Test func cancellingTheOnlyFileLeavesNothingPaused() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav"))
        await until { await gate.entered == ["one.wav"] }
        queue.cancel()
        #expect(!queue.isPaused)
        await gate.release("one.wav")
        await idle(queue)
        queue.add(urls("two.wav"))
        #expect(queue.isBusy)
        await idle(queue)
        #expect(states(queue) == [.cancelled, .finished])
    }

    @Test func pauseLetsTheRunningFileFinishThenStops() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        #expect(queue.canPause && !queue.canResume)
        queue.pause()
        #expect(queue.isPaused && queue.isBusy && queue.items[0].model.state == .preparing)
        await gate.release("one.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .idle] && recorder.jobs == 1 && recorder.activity.last == false)
        // Adding files leaves a paused queue paused.
        queue.add(urls("three.wav"))
        #expect(!queue.isBusy && queue.isPaused && recorder.jobs == 1)
        queue.resume()
        await idle(queue)
        #expect(states(queue) == [.finished, .finished, .finished])
    }

    @Test func tryAgainPutsAFailedOrCancelledFileBackInLine() async {
        let gate = QueueGate(holding: ["one.wav", "two.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        queue.cancel()
        await gate.release("one.wav")
        await idle(queue)
        #expect(queue.items[0].canRetry && !queue.items[1].canRetry)
        queue.retry(queue.items[0].id)
        #expect(states(queue) == [.idle, .idle] && queue.isPaused && !queue.isBusy)
        queue.resume()
        // The second run of one.wav isn't held, so wait for the file after it, which is.
        await until { await gate.entered == ["one.wav", "one.wav", "two.wav"] }
        await gate.release("two.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .finished])
    }

    @Test func tryAgainStartsAtOnceWhenNothingIsRunning() async {
        let queue = queue()
        queue.add(urls("bad.wav"))
        await idle(queue)
        queue.retry(queue.items[0].id)
        #expect(queue.isBusy && queue.items[0].model.errorMessage == nil)
        await idle(queue)
        #expect(states(queue) == [.failed] && recorder.jobs == 2)
    }

    // MARK: canBegin

    @Test func aBusyAppPausesTheQueueWithoutFailingFiles() async {
        recorder.mayBegin = false
        let queue = queue()
        queue.add(urls("one.wav", "two.wav"))
        #expect(recorder.jobs == 0 && !queue.isBusy && queue.isPaused)
        #expect(queue.pauseReason == "Mouthtype is busy with dictation, an edit, recovery or an update. Press Resume when it’s done.")
        #expect(states(queue) == [.idle, .idle] && recorder.activity.isEmpty)
        queue.resume()
        #expect(queue.isPaused && queue.pauseReason != nil && recorder.jobs == 0)
        recorder.mayBegin = true
        queue.resume()
        #expect(queue.pauseReason == nil)
        await idle(queue)
        #expect(states(queue) == [.finished, .finished])
    }

    @Test func aBusyAppBetweenFilesPausesTheQueue() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        recorder.mayBegin = false
        await gate.release("one.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .idle] && queue.isPaused && queue.pauseReason != nil && recorder.jobs == 1)
        #expect(recorder.activity == [true, false])
    }

    // MARK: The speech model

    private let notReady = "The speech model is not ready. Resume when it has loaded."

    @Test func aModelThatIsNotReadyLeavesEveryFileWaitingAndPauses() async {
        recorder.modelReady = false
        let queue = queue()
        queue.add(urls("one.wav", "two.wav", "three.wav"))
        #expect(states(queue) == [.idle, .idle, .idle] && !queue.isBusy && queue.isPaused && queue.canResume)
        #expect(queue.pauseReason == notReady && recorder.activity.isEmpty)
        #expect(queue.items.allSatisfy { $0.model.errorMessage == nil })
        queue.resume()
        #expect(states(queue) == [.idle, .idle, .idle] && queue.pauseReason == notReady)
        recorder.modelReady = true
        queue.resume()
        #expect(queue.pauseReason == nil && queue.isBusy)
        await idle(queue)
        #expect(states(queue) == [.finished, .finished, .finished])
    }

    @Test func aModelThatGoesAwayBetweenFilesPausesTheQueue() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        recorder.modelReady = false
        await gate.release("one.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .idle] && queue.isPaused && queue.pauseReason == notReady)
        #expect(recorder.activity == [true, false])
        // The window stays on the transcript that just arrived, not on the file that couldn't start.
        #expect(queue.shown?.model.filename == "one.wav")
    }

    // MARK: Running a file again

    @Test(arguments: ["one.wav", "silent.wav"])
    func addingADoneFileRunsItAgainOnlyWhenTheSpeakersSettingChanged(name: String) async {
        let queue = queue()
        queue.add(urls(name))
        await idle(queue)
        let done = queue.items[0].model.state
        #expect(done == (name == "silent.wav" ? .empty : .finished) && !queue.canRunAgain(queue.items[0]))
        queue.add(urls(name))
        #expect(recorder.jobs == 1 && !queue.isBusy)
        queue.setIdentifySpeakers(true)
        #expect(queue.canRunAgain(queue.items[0]))
        queue.add(urls(name))
        #expect(queue.items.count == 1 && queue.isBusy && recorder.jobs == 2 && recorder.diarizers == 1)
        await idle(queue)
        #expect(states(queue) == [done] && !queue.canRunAgain(queue.items[0]))
        queue.add(urls(name))
        #expect(recorder.jobs == 2)
        // Turning it off again is a change too.
        queue.setIdentifySpeakers(false)
        queue.retry(queue.items[0].id)
        #expect(queue.isBusy && recorder.jobs == 3 && recorder.diarizers == 1)
        await idle(queue)
    }

    @Test func retryDoesNothingForADoneFileWithTheSameSetting() async {
        let queue = queue()
        queue.add(urls("one.wav"))
        await idle(queue)
        queue.retry(queue.items[0].id)
        #expect(!queue.isBusy && recorder.jobs == 1 && states(queue) == [.finished])
    }

    @Test func aFailedOrCancelledSecondRunKeepsTheEarlierTranscript() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = QueueGate()
        let queue = queue(gate)
        queue.add(urls("timed.wav", "one.wav"))
        await idle(queue)
        let model = queue.items[0].model
        queue.setIdentifySpeakers(true)
        await gate.setBroken("timed.wav", true)
        queue.retry(queue.items[0].id)
        await idle(queue)
        #expect(model.state == .failed && model.text == "timed.wav" && model.hasWords && model.duration == 1)
        #expect(model.errorMessage == AudioFileError.invalidAudio.errorDescription && queue.items[0].canRetry)
        #expect(queue.readyItems.count == 2 && queue.saveAll(to: root, as: .text).saved == ["timed.txt", "one.txt"])
        model.copy()
        #expect(recorder.copies == ["timed.wav"])
        try model.save(to: root.appendingPathComponent("again.srt"), as: .srt)

        await gate.setBroken("timed.wav", false)
        await gate.hold("timed.wav")
        queue.retry(queue.items[0].id)
        await until { await gate.entered.filter { $0 == "timed.wav" }.count == 3 }
        queue.cancel()
        await gate.release("timed.wav")
        await idle(queue)
        #expect(model.state == .cancelled && model.text == "timed.wav" && queue.readyItems.count == 2)
        model.copy()
        #expect(recorder.copies == ["timed.wav", "timed.wav"])
        // Clear Finished leaves it, since its last run didn't finish.
        queue.clearFinished()
        #expect(names(queue) == ["timed.wav"])
        queue.retry(queue.items[0].id)
        await idle(queue)
        #expect(model.state == .finished && model.text == "timed.wav")
    }

    @Test func saveAllLeavesOutFilesWaitingOrRunningAgain() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = QueueGate()
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await idle(queue)
        queue.setIdentifySpeakers(true)
        await gate.hold("one.wav")
        queue.retry(queue.items[0].id)
        queue.retry(queue.items[1].id)
        #expect(states(queue) == [.preparing, .idle] && queue.items.map(\.model.text) == ["one.wav", "two.wav"])
        #expect(queue.readyItems.isEmpty && !queue.canClearFinished)
        #expect(queue.saveAll(to: root, as: .text) == FileTranscriptionQueue.SaveAllResult())
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        await gate.release("one.wav")
        await idle(queue)
        #expect(queue.readyItems.count == 2)
    }

    @Test func runningAgainWithNoModelKeepsTheTranscriptAndWaits() async {
        let queue = queue()
        queue.add(urls("one.wav"))
        await idle(queue)
        queue.setIdentifySpeakers(true)
        recorder.modelReady = false
        queue.retry(queue.items[0].id)
        #expect(states(queue) == [.idle] && queue.isPaused && queue.items[0].model.text == "one.wav")
        recorder.modelReady = true
        queue.resume()
        await idle(queue)
        #expect(states(queue) == [.finished] && recorder.diarizers == 1)
    }

    @Test(arguments: [(1, 0), (0, 1)])
    func aFailedSpeakerStepCanBeRunAgainWithTheSameSetting(prepareFailures: Int, spanFailures: Int) async {
        let queue = queue(diarizer: FlakyDiarizer(prepareFailures: prepareFailures, spanFailures: spanFailures))
        queue.setIdentifySpeakers(true)
        queue.add(urls("timed.wav"))
        await idle(queue)
        let model = queue.items[0].model
        #expect(model.state == .finished && model.speakerNotice != nil && model.speakerTurns.isEmpty)
        #expect(queue.canRunAgain(queue.items[0]))
        queue.retry(queue.items[0].id)
        #expect(queue.isBusy && model.text == "timed.wav")
        await idle(queue)
        #expect(model.speakerNotice == nil && model.speakerTurns.count == 1 && !queue.canRunAgain(queue.items[0]))
        queue.add(urls("timed.wav"))
        #expect(!queue.isBusy && recorder.jobs == 2)
    }

    @Test func addingAFileWhoseSpeakerStepFailedRunsItAgainOnlyWhileSpeakersAreWanted() async {
        let queue = queue(diarizer: FlakyDiarizer(prepareFailures: 2))
        queue.setIdentifySpeakers(true)
        queue.add(urls("timed.wav"))
        await idle(queue)
        queue.add(urls("timed.wav"))
        #expect(queue.isBusy && recorder.jobs == 2)
        await idle(queue)
        // Off is a changed setting, so it runs once more. After that the old failure no longer matters.
        queue.setIdentifySpeakers(false)
        queue.add(urls("timed.wav"))
        await idle(queue)
        #expect(recorder.jobs == 3 && !queue.canRunAgain(queue.items[0]))
    }

    @Test(arguments: ["plain.wav", "timed.wav", "silent.wav"])
    func aSpeakerResultThatRunningAgainCannotChangeIsNotOffered(name: String) async {
        // "plain" has no word timings, "timed" finds no separate speakers and "silent" has no speech.
        let diarizer = FlakyDiarizer(prepareFailures: name == "timed.wav" ? 0 : 1, findsSpeakers: false)
        let queue = queue(diarizer: diarizer)
        queue.setIdentifySpeakers(true)
        queue.add(urls(name))
        await idle(queue)
        #expect(!queue.canRunAgain(queue.items[0]))
        queue.add(urls(name))
        #expect(!queue.isBusy && recorder.jobs == 1)
    }

    // MARK: A file that changed on disk

    @Test func addingADoneFileThatChangedOnDiskRunsItAgain() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("talk.wav")
        try Data("audio".utf8).write(to: file)
        let gate = QueueGate()
        let queue = queue(gate)
        queue.add([file])
        await idle(queue)
        let model = queue.items[0].model
        queue.add([file])
        #expect(recorder.jobs == 1 && model.fileSize == 5)

        try Data("longer audio".utf8).write(to: file)
        await gate.hold("talk.wav")
        queue.add([file])
        #expect(queue.items.count == 1 && queue.isBusy && recorder.jobs == 2)
        #expect(model.fileSize == 12 && model.text == "talk.wav")
        await gate.release("talk.wav")
        await idle(queue)
        queue.add([file])
        #expect(recorder.jobs == 2)

        // The same size with a new date counts as changed too.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: file.path)
        queue.add([file])
        #expect(recorder.jobs == 3)
        await idle(queue)

        // A file that can't be read any more counts as unchanged.
        try FileManager.default.removeItem(at: file)
        queue.add([file])
        #expect(recorder.jobs == 3 && !queue.isBusy && model.text == "talk.wav")
    }

    // MARK: Saving while the file runs again

    @Test func aSnapshotStillSavesWhileItsFileRunsAgain() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let gate = QueueGate()
        let queue = queue(gate)
        queue.add(urls("timed.wav"))
        await idle(queue)
        let model = queue.items[0].model
        let snapshot = try #require(model.snapshot())
        queue.setIdentifySpeakers(true)
        await gate.hold("timed.wav")
        queue.retry(queue.items[0].id)
        #expect(model.isBusy && model.snapshot() == nil && snapshot.hasWords)
        for format in TranscriptFormat.allCases {
            let destination = root.appendingPathComponent("saved.\(format.fileExtension)")
            try snapshot.save(to: destination, as: format)
            #expect(try String(contentsOf: destination, encoding: .utf8).contains("timed.wav"))
        }
        #expect(throws: AudioFileError.cannotReplaceSource) { try snapshot.save(to: URL(fileURLWithPath: "/a/timed.wav"), as: .text) }
        await gate.release("timed.wav")
        await idle(queue)
    }

    // MARK: What a file waits for

    @Test func aFileStartsOnlyWhenNothingElseNeedsTheEngineOrTheMicrophone() {
        #expect(FileRunConditions(dictationPhase: .idle).admitsFileRun)
        let blocked: [FileRunConditions] = [
            .init(dictationPhase: nil), .init(dictationPhase: .recording), .init(dictationPhase: .processing),
            .init(dictationPhase: .idle, startReserved: true), .init(dictationPhase: .idle, recovering: true),
            .init(dictationPhase: .idle, updating: true), .init(dictationPhase: .idle, terminating: true),
            .init(dictationPhase: .idle, voiceEditActive: true), .init(dictationPhase: .idle, selectionPreview: true),
            .init(dictationPhase: .idle, microphoneHeld: true),
        ]
        for conditions in blocked { #expect(!conditions.admitsFileRun, "\(conditions)") }
    }

    // MARK: Remove

    @Test func removingAWaitingFileTakesItOffTheList() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav", "three.wav"))
        queue.remove(queue.items[1].id)
        #expect(names(queue) == ["one.wav", "three.wav"] && queue.isBusy)
        await gate.release("one.wav")
        await idle(queue)
        #expect(await gate.entered == ["one.wav", "three.wav"])
    }

    @Test func removingTheRunningFileCancelsItFirstAndCarriesOn() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        await until { await gate.entered == ["one.wav"] }
        let removed = queue.items[0].model
        queue.remove(queue.items[0].id)
        // Off the list at once, but the engine is still busy until the cancelled run returns.
        #expect(names(queue) == ["two.wav"] && removed.state == .cancelling && queue.isBusy && !queue.isPaused)
        #expect(queue.items[0].model.state == .idle && recorder.jobs == 1)
        await gate.release("one.wav")
        await idle(queue)
        #expect(removed.state == .cancelled && removed.text.isEmpty && states(queue) == [.finished])
    }

    @Test func removingTheLastWaitingFileEndsThePause() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav"))
        queue.pause()
        queue.remove(queue.items[1].id)
        #expect(!queue.isPaused)
        await gate.release("one.wav")
        await idle(queue)
    }

    @Test func clearFinishedKeepsWaitingFailedAndCancelledFiles() async {
        let gate = QueueGate(holding: ["held.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "bad.wav", "silent.wav", "held.wav", "two.wav"))
        await until { await gate.entered.last == "held.wav" }
        #expect(queue.canClearFinished)
        queue.clearFinished()
        #expect(names(queue) == ["bad.wav", "held.wav", "two.wav"] && !queue.canClearFinished)
        await gate.release("held.wav")
        await idle(queue)
    }

    // MARK: Adding

    @Test func aFileAlreadyOnTheListIsNotAddedTwice() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("talk.wav")
        try Data("audio".utf8).write(to: file)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        let gate = QueueGate(holding: ["talk.wav"])
        let queue = queue(gate)
        queue.add([file, link.appendingPathComponent("talk.wav"), URL(fileURLWithPath: root.path + "/./talk.wav")])
        #expect(queue.items.count == 1)
        queue.add([file])
        #expect(queue.items.count == 1 && recorder.jobs == 1)
        await gate.release("talk.wav")
        await idle(queue)
        queue.add([file])
        #expect(queue.items.count == 1 && queue.items[0].model.state == .finished && recorder.jobs == 1)
    }

    @Test func addingAFailedOrCancelledFileAgainPutsItBackInLine() async {
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav"))
        await until { await gate.entered == ["one.wav"] }
        queue.cancel()
        await gate.release("one.wav")
        await idle(queue)
        queue.add(urls("one.wav"))
        #expect(queue.items.count == 1 && queue.isBusy)
        await idle(queue)
        #expect(states(queue) == [.finished])
        queue.add(urls("bad.wav"))
        await idle(queue)
        queue.add(urls("bad.wav"))
        #expect(queue.items.count == 2 && queue.items[1].model.state == .preparing)
        await idle(queue)
    }

    @Test func aMixedDropQueuesTheSupportedFilesAndListsTheRestAsFailed() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("recording.wav")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let queue = queue()
        #expect(!queue.add([]))
        #expect(queue.add([URL(fileURLWithPath: "/a/clip.webm"), URL(fileURLWithPath: "/a/first.MP3"), folder, URL(fileURLWithPath: "/a/notes.txt")]))
        await idle(queue)
        #expect(names(queue) == ["clip.webm", "first.MP3", "recording.wav", "notes.txt"])
        #expect(states(queue) == [.failed, .finished, .failed, .failed] && recorder.jobs == 1)
        for index in [0, 2, 3] {
            #expect(queue.items[index].model.errorMessage == AudioFileError.unsupportedFormat.errorDescription && !queue.items[index].canRetry)
        }
        // Dropping an unsupported one again changes nothing.
        queue.add([URL(fileURLWithPath: "/a/clip.webm")])
        #expect(queue.items.count == 4 && queue.items[0].model.state == .failed && recorder.jobs == 1)
    }

    @Test func aNewFileNeverLosesAnEarlierTranscript() async {
        let gate = QueueGate(holding: ["held.wav"])
        let queue = queue(gate)
        queue.add(urls("good.wav"))
        await idle(queue)
        queue.add(urls("bad.wav"))
        await idle(queue)
        queue.add(urls("clip.webm"))
        queue.add(urls("held.wav"))
        await until { await gate.entered.last == "held.wav" }
        queue.cancel()
        await gate.release("held.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .failed, .failed, .cancelled])
        #expect(queue.items[0].model.text == "good.wav" && queue.items[0].model.filename == "good.wav")
    }

    @Test func identifySpeakersIsLockedWhileAFileRunsAndReadWhenEachStarts() async {
        let defaults = Self.freshDefaults()
        let gate = QueueGate(holding: ["one.wav"])
        let queue = queue(gate, defaults: defaults)
        queue.add(urls("one.wav", "two.wav"))
        queue.setIdentifySpeakers(true)
        #expect(!queue.identifySpeakers && recorder.diarizers == 0)
        queue.pause()
        await gate.release("one.wav")
        await idle(queue)
        queue.setIdentifySpeakers(true)
        queue.resume()
        await idle(queue)
        #expect(recorder.diarizers == 1 && defaults.bool(forKey: FileTranscriptionQueue.identifySpeakersKey))
        #expect(self.queue(defaults: defaults).identifySpeakers)
    }

    // MARK: Shown file

    @Test func theShownFileFollowsTheRunningOneUntilARowIsPicked() async {
        let gate = QueueGate(holding: ["one.wav", "two.wav", "three.wav"])
        let queue = queue(gate)
        #expect(queue.shown == nil)
        queue.add(urls("one.wav", "two.wav", "three.wav"))
        #expect(queue.shown?.model.filename == "one.wav")
        await gate.release("one.wav")
        await until { await gate.entered.count == 2 }
        #expect(queue.shown?.model.filename == "two.wav")
        queue.select(queue.items[0].id)
        await gate.release("two.wav")
        await until { await gate.entered.count == 3 }
        #expect(queue.shown?.model.filename == "one.wav")
        queue.moveSelection(by: 1)
        #expect(queue.shown?.model.filename == "two.wav")
        queue.moveSelection(by: 5)
        #expect(queue.shown?.model.filename == "three.wav")
        queue.moveSelection(by: -5)
        #expect(queue.shown?.model.filename == "one.wav")
        queue.remove(queue.items[0].id)
        // Removing the picked row goes back to following.
        #expect(queue.shown?.model.filename == "three.wav")
        await gate.release("three.wav")
        await idle(queue)
        #expect(queue.shown?.model.filename == "three.wav")
    }

    @Test func copyActsOnTheShownFile() async {
        let queue = queue()
        queue.add(urls("one.wav", "two.wav"))
        await idle(queue)
        #expect(queue.shown?.model.filename == "two.wav")
        queue.select(queue.items[0].id)
        queue.shown?.model.copy()
        #expect(recorder.copies == ["one.wav"])
    }

    // MARK: Closing the window

    @Test func closingTheWindowCancelsTheRunningFileAndPauses() async {
        let gate = QueueGate(holding: ["two.wav"])
        let queue = queue(gate)
        queue.add(urls("one.wav", "two.wav", "three.wav"))
        await until { await gate.entered.count == 2 }
        let controller = FileTranscriptionWindow(queue: queue)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(queue.isPaused && queue.items[1].model.state == .cancelling)
        await gate.release("two.wav")
        await idle(queue)
        #expect(states(queue) == [.finished, .cancelled, .idle] && queue.items[0].model.text == "one.wav")
        controller.window?.delegate = nil
    }

    // MARK: Save All

    @Test func saveAllWritesOneFilePerTranscriptAndNeverOverwrites() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let existing = root.appendingPathComponent("talk.txt")
        try Data("mine".utf8).write(to: existing)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("talk 2.txt"), withIntermediateDirectories: true)
        let queue = queue()
        queue.add([
            URL(fileURLWithPath: "/a/talk.wav"), URL(fileURLWithPath: "/b/talk.m4a"), URL(fileURLWithPath: "/a/bad.wav"),
            URL(fileURLWithPath: "/a/silent.wav"),
        ])
        await idle(queue)
        #expect(queue.readyItems.count == 2)
        let result = queue.saveAll(to: root, as: .text)
        #expect(result == FileTranscriptionQueue.SaveAllResult(saved: ["talk 3.txt", "talk 4.txt"]))
        #expect(result.report == nil)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "mine")
        #expect(try String(contentsOf: root.appendingPathComponent("talk 3.txt"), encoding: .utf8) == "talk.wav")
        #expect(try String(contentsOf: root.appendingPathComponent("talk 4.txt"), encoding: .utf8) == "talk.m4a")
    }

    @Test(arguments: [TranscriptFormat.srt, .webVTT])
    func saveAllSkipsFilesWithNoWordTimingsForSubtitlesAndSaysWhich(format: TranscriptFormat) async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = queue()
        queue.add(urls("timed.wav", "plain.wav"))
        await idle(queue)
        let result = queue.saveAll(to: root, as: format)
        #expect(result.saved == ["timed.\(format.fileExtension)"] && result.skipped == ["plain.wav"] && result.failed.isEmpty)
        #expect(result.report?.title == "Some transcripts were skipped")
        #expect(result.report?.detail == "Saved 1. No word timings, so skipped: plain.wav.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["timed.\(format.fileExtension)"])
    }

    @Test func aFailedWriteNamesTheFileAndTheRestAreStillWritten() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        // A name too long to write once the extension and number are on it.
        let long = String(repeating: "x", count: 252) + ".wav"
        let queue = queue()
        queue.add(urls("one.wav", long, "two.wav"))
        await idle(queue)
        let result = queue.saveAll(to: root, as: .webVTT)
        #expect(result.skipped == ["one.wav", long, "two.wav"])
        let text = queue.saveAll(to: root, as: .text)
        #expect(text.saved == ["one.txt", "two.txt"] && text.failed == [long])
        #expect(text.report?.title == "Couldn\u{2019}t save every transcript")
        #expect(text.report?.detail == "Saved 2. Couldn\u{2019}t write: \(long).")
    }
}
