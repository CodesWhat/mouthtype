import AVFoundation
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor
private final class TakeCapture: DictationCapturing {
    var audio: CapturedAudio
    var started = 0
    init(audio: CapturedAudio) { self.audio = audio }
    func start(keyDownAtNanos: UInt64) async throws { started += 1 }
    func stop() async throws -> CapturedAudio { audio }
    func cancel() async {}
}

/// Loses its input as the app's shared capture does: the preparation the model reads is invalidated, then the handler runs.
@MainActor
private final class SharingCapture: DictationCapturing {
    let preparation = MicrophonePreparation()
    var onInterrupted: (@MainActor () -> Void)?
    var cancelled = 0
    func start(keyDownAtNanos: UInt64) async throws { try await preparation.start {} }
    func stop() async throws -> CapturedAudio { throw CaptureError.notRecording }
    func cancel() async { cancelled += 1 }
    func loseInput() {
        preparation.invalidate()
        onInterrupted?()
    }
}

@MainActor
private final class TakeEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    var text = "hello there"
    var calls = 0
    var languages: [DictationLanguageRequest] = []
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        languages.append(language)
        return try await transcribe(samples: samples)
    }
    func transcribe(samples: [Float]) async throws -> Transcription {
        calls += 1
        return Transcription(text: text, processingSeconds: 0, engineID: "fake")
    }
    func setVocabularyBias(_ bias: VocabularyBias?) async {}
}

@MainActor
@Suite struct SetupTestTakeTests {
    private func audio(_ level: Float, seconds: Int = 1) -> CapturedAudio {
        let samples = (0..<seconds * 16_000).map { level * sin(Float($0) * 0.2) }
        return CapturedAudio(
            samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: "Desk Mic", deviceTransport: "usb",
            firstSampleMs: 0, firstNonzeroMs: nil, captureStartMs: 0, audioMs: Double(seconds) * 1_000)
    }

    private func take(_ audio: CapturedAudio, canStart: Bool = true) -> (SetupTestTake, TakeCapture, TakeEngine) {
        let capture = TakeCapture(audio: audio)
        let engine = TakeEngine()
        let take = SetupTestTake(
            capture: capture, engine: engine, readLevel: { -20 }, canStart: { canStart },
            language: { .english }, sleep: { _ in await Task.yield() })
        return (take, capture, engine)
    }

    private func finish(_ take: SetupTestTake) async {
        for _ in 0..<2_000 where take.isBusy { await Task.yield() }
    }

    @Test func aTestTakeKeepsTheLanguageChosenWhenItStarts() async {
        @MainActor final class Choice { var value = DictationLanguageRequest.explicit(.german) }
        let choice = Choice()
        let capture = TakeCapture(audio: audio(0.3))
        let engine = TakeEngine()
        let take = SetupTestTake(
            capture: capture, engine: engine, readLevel: { -20 }, canStart: { true },
            language: { choice.value }, sleep: { _ in await Task.yield() })
        take.start()
        choice.value = .explicit(.japanese)
        await finish(take)
        #expect(engine.languages == [.explicit(.german)])
    }

    @Test func aSpokenTakeShowsTheTranscriptAndLevel() async {
        let (take, capture, engine) = take(audio(0.3))
        take.start()
        await finish(take)
        guard case let .finished(outcome) = take.state else { Issue.record("not finished: \(take.state)"); return }
        #expect(outcome.transcript == "hello there" && outcome.heardSpeech)
        #expect(outcome.micName == "Desk Mic")
        #expect(capture.started == 1 && engine.calls == 1)
    }

    @Test func aSilentTakeSkipsTheEngineAndNamesNoSignal() async {
        let (take, _, engine) = take(audio(0))
        take.start()
        await finish(take)
        guard case let .finished(outcome) = take.state else { Issue.record("not finished: \(take.state)"); return }
        #expect(outcome.transcript.isEmpty && outcome.kind == .noSignal)
        #expect(engine.calls == 0)
    }

    @Test func aDictationInProgressRefusesTheTake() async {
        let (take, capture, _) = take(audio(0.3), canStart: false)
        take.start()
        guard case .failed = take.state else { Issue.record("expected failure: \(take.state)"); return }
        #expect(capture.started == 0)
    }

    @Test(arguments: [SetupTestTake.Owner.setup, .settings])
    func anInputChangeMidTakeFailsItAndSaysSo(owner: SetupTestTake.Owner) async throws {
        let capture = SharingCapture()
        var released = 0
        let take = SetupTestTake(
            capture: capture, engine: TakeEngine(), readLevel: { -20 }, language: { .english },
            sleep: { _ in await Task.yield() })
        take.onCaptureReleased = { released += 1 }
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        let host = EngineHost(makeEngine: { _ in SetupSpeechEngine() })
        await host.load()
        let model = SetupModel(
            diagnostics: diagnostics, engine: host, microphone: capture.preparation, testTake: take,
            defaults: TestDefaults.make("SetupInterrupted"))
        _ = try await model.microphone.prepare { true }
        model.walk(to: .testTake)

        take.start(owner: owner)
        for _ in 0..<5 { await Task.yield() }
        capture.loseInput()
        // Still recording for the moment it takes to let go: Setup holds its step through that.
        if owner == .setup { #expect(take.isBusy && model.step == .testTake) }
        await finish(take)
        #expect(take.state == .failed("Your microphone changed. Try again."))
        #expect(capture.cancelled == 1 && released == 1)
        if owner == .setup {
            model.settle()
            #expect(model.step == .testTake)
            #expect(model.resultLine == SetupTestTake.interruptedMessage)
        }
    }

    private func readyModel(take: SetupTestTake, defaults: UserDefaults, cleanup: (any CleanupModelListing)? = nil) async throws -> SetupModel {
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        let host = EngineHost(makeEngine: { _ in SetupSpeechEngine() })
        await host.load()
        let model = SetupModel(diagnostics: diagnostics, engine: host, cleanup: cleanup, testTake: take, defaults: defaults)
        _ = try await model.microphone.prepare { true }
        model.walk(to: .testTake)
        return model
    }

    @Test func skippingTheFirstTakeKeepsOptionalDownloadsAndDoesNotRecord() async throws {
        let name = TestDefaults.name("SetupTestTakeFlow")
        let defaults = try #require(TestDefaults.suite(name))
        let (take, capture, engine) = take(audio(0.3))
        let cleanup = SetupDownloadListing()
        let model = try await readyModel(take: take, defaults: defaults, cleanup: cleanup)

        #expect(model.step == .testTake)
        #expect(!model.testTakeSucceeded && model.canContinue)
        #expect(model.activeModelDownloads.map(\.id) == [.cleanup(.light)])
        model.advance()
        #expect(model.step == .models)
        #expect(model.activeModelDownloads.map(\.id) == [.cleanup(.light)])
        #expect(capture.started == 0 && engine.calls == 0)
        model.cancelCleanupDownload(.light)
        #expect(cleanup.cancelled == [.light])
        model.advance()
        #expect(model.step == .done)
    }

    @Test func aCompletedTakeAllowsContinuingOrRevisitingWithoutRepeatingModels() async throws {
        let name = TestDefaults.name("SetupTestTakeFlow")
        let defaults = try #require(TestDefaults.suite(name))
        let (take, capture, engine) = take(audio(0.3))
        let model = try await readyModel(take: take, defaults: defaults)

        take.start(owner: .setup)
        model.advance()
        #expect(model.step == .testTake)
        await finish(take)
        #expect(model.testTakeSucceeded)
        #expect(capture.started == 1 && engine.calls == 1)
        model.advance()
        #expect(model.step == .speed)
        #expect(take.state == .idle)
        model.advance()
        #expect(model.step == .models)
        model.advance()
        model.revisitTestTake()
        #expect(model.step == .testTake)
        model.advance()
        #expect(model.step == .models)
    }

    /// Records a take of `text` over `seconds` of speech and continues to its result.
    private func measured(
        _ text: String, seconds: Int, defaults: UserDefaults
    ) async throws -> (SetupModel, SetupTestTake) {
        let (take, _, engine) = take(audio(0.3, seconds: seconds))
        engine.text = text
        let model = try await readyModel(take: take, defaults: defaults)
        take.start(owner: .setup)
        await finish(take)
        model.advance()
        return (model, take)
    }

    @Test func aMeasuredTakeShowsItsSpeedAndBackRetracesTheSteps() async throws {
        let defaults = TestDefaults.make("SetupSpeedFlow")
        let text = "one two three four five six seven eight"
        let (model, take) = try await measured(text, seconds: 3, defaults: defaults)
        #expect(model.step == .speed && model.canContinue)
        #expect(model.title == "4 times as fast as typing")
        #expect(model.detail == "8 words in 3 seconds, from your test take.")
        #expect(model.question == "How fast you spoke")
        model.advance()
        #expect(model.step == .models)
        model.back()
        #expect(model.step == .speed)
        model.back()
        #expect(model.step == .testTake && take.state == .idle)
        // Skipped this time, so Back from the models returns to the take and not to a result.
        model.advance()
        #expect(model.step == .models && model.speed == nil)
        model.back()
        #expect(model.step == .testTake)
    }

    @Test func tryAgainReturnsToAFreshTake() async throws {
        let (model, take) = try await measured("Testing, one two.", seconds: 1, defaults: TestDefaults.make("SetupSpeedFlow"))
        #expect(model.step == .speed && model.title == "That works")
        #expect(model.detail == "Too short to measure your speed.")
        #expect(model.question == "Is this what you said?")
        model.revisitTestTake()
        #expect(model.step == .testTake && model.speed == nil && take.state == .idle)
    }

    @Test func aSilentTakeHasNoResultStep() async throws {
        let (take, _, _) = take(audio(0))
        let model = try await readyModel(take: take, defaults: TestDefaults.make("SetupSpeedFlow"))
        take.start(owner: .setup)
        await finish(take)
        model.advance()
        #expect(model.step == .models)
        model.back()
        #expect(model.step == .testTake)
    }

    @Test func openingAgainForgetsTheResult() async throws {
        let (model, _) = try await measured("Testing, one two.", seconds: 1, defaults: TestDefaults.make("SetupSpeedFlow"))
        model.open(welcome: true)
        #expect(model.speed == nil)
        model.walk(to: .models)
        model.back()
        #expect(model.step == .testTake)
    }

    @Test func theResultStoresNothing() async throws {
        let name = TestDefaults.name("SetupSpeedFlow")
        let defaults = try #require(TestDefaults.suite(name))
        let before = Set(defaults.persistentDomain(forName: name)?.keys.map { $0 } ?? [])
        let (model, _) = try await measured("one two three four five six", seconds: 4, defaults: defaults)
        model.advance()
        model.advance()
        #expect(model.step == .done)
        #expect(Set(defaults.persistentDomain(forName: name)?.keys.map { $0 } ?? []) == before)
    }

    @Test(arguments: [nil, 401.0] as [Double?])
    func voiceOverHearsTheResultWithBothSpeeds(savedTypingWPM: Double?) async throws {
        @MainActor final class Lines: Announcer {
            var all: [String] = []
            func announce(_ text: String) { all.append(text) }
        }
        let (take, _, engine) = take(audio(0.3, seconds: 3))
        engine.text = "one two three four five six seven eight"
        let defaults = TestDefaults.make("SetupSpeedFlow")
        if let savedTypingWPM { defaults.set(savedTypingWPM, forKey: TypingBaselinePreference.key) }
        let model = try await readyModel(take: take, defaults: defaults)
        let lines = Lines()
        model.announcer = lines
        model.windowKeyChanged(true)
        take.start(owner: .setup)
        await finish(take)
        model.advance()
        #expect(model.step == .speed && model.speed?.typingLabel == "Average typing" && model.speed?.typingWPM == 40)
        #expect(
            lines.all.last
                == "Try it, step 8 of 10. 4 times as fast as typing. Average typing, 40 words a minute. Your voice, 160 words a minute.")
    }

    @Test func theSameResultTwiceIsReadBothTimes() async throws {
        @MainActor final class Lines: Announcer {
            var all: [String] = []
            func announce(_ text: String) { all.append(text) }
        }
        let (take, _, _) = take(audio(0.3))
        let model = try await readyModel(take: take, defaults: TestDefaults.make("SetupSpeedFlow"))
        let lines = Lines()
        model.announcer = lines
        model.windowKeyChanged(true)
        for _ in 0..<2 {
            model.startTestTake()
            await finish(take)
            model.settle()
            model.resetTestTake()
        }
        #expect(lines.all.filter { $0 == "Heard: hello there" }.count == 2)
    }

    @Test func aSavedTypingSpeedIsTheOneCompared() async throws {
        let defaults = TestDefaults.make("SetupSpeedFlow")
        defaults.set(80.0, forKey: TypingBaselinePreference.key)
        let (model, _) = try await measured("one two three four five six seven eight", seconds: 3, defaults: defaults)
        #expect(model.step == .speed)
        #expect(model.title == "2 times as fast as typing")
        #expect(model.speed?.typingLabel == "Your typing" && model.speed?.typingWPM == 80)
    }

    @Test func skippingSetupLeavesTheSettingsTakeAlone() async throws {
        let name = TestDefaults.name("SetupTestTakeFlow")
        let defaults = try #require(TestDefaults.suite(name))
        let (take, capture, engine) = take(audio(0.3))
        let model = try await readyModel(take: take, defaults: defaults)

        take.start(owner: .settings)
        model.advance()
        #expect(model.step == .models)
        #expect(take.state == .recording)
        await finish(take)
        #expect(take.owner == .settings)
        #expect(!model.testTakeSucceeded)
        #expect(capture.started == 1 && engine.calls == 1)
        guard case let .finished(outcome) = take.state else { Issue.record("Settings take disappeared"); return }
        #expect(outcome.transcript == "hello there")
    }

    @Test func theMeterMapsDecibelsOntoZeroToOne() {
        #expect(SetupTestTake.meterFraction(db: -120) == 0)
        #expect(SetupTestTake.meterFraction(db: -30) == 0.5)
        #expect(SetupTestTake.meterFraction(db: 0) == 1)
    }
}

private struct SetupSpeechEngine: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Setup flow test"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}

@MainActor private final class SetupDownloadListing: CleanupModelListing {
    var cancelled: [CleanupLevel] = []
    func cleanupModels() -> [CleanupModelStatus] {
        [
            CleanupModelStatus(
                level: .light, name: "Fast", sizeMB: 1447,
                status: .downloading(ModelDownloadProgress(hubCompletedUnits: 612_000_000, hubTotalUnits: 1_447_000_000)), selected: true),
            CleanupModelStatus(level: .medium, name: "Thorough", sizeMB: 5150, status: .available, selected: false),
        ]
    }

    func downloadCleanupModel(_ level: CleanupLevel) {}
    func cancelCleanupDownload(_ level: CleanupLevel) { cancelled.append(level) }
}
