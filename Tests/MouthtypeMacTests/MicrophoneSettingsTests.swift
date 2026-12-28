import CoreAudio
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing
@testable import MouthtypeMac

@MainActor private final class TestTakeCapture: DictationCapturing {
    var audio: CapturedAudio
    var startError: (any Error)?
    var started = 0
    init(audio: CapturedAudio) { self.audio = audio }
    func start(keyDownAtNanos: UInt64) async throws {
        if let startError { throw startError }
        started += 1
    }
    func stop() async throws -> CapturedAudio { audio }
    func cancel() async {}
}

@MainActor private final class TestTakeEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        Transcription(text: "testing one two", processingSeconds: 0, engineID: "fake")
    }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "testing one two", processingSeconds: 0, engineID: "fake")
    }
    func setVocabularyBias(_ bias: VocabularyBias?) async {}
}

@MainActor @Suite struct MicrophoneSettingsTests {
    private let usb = MicrophoneDevice(uid: "usb", name: "USB Mic", input: .init(sampleRate: 48_000, channels: 1, id: 42))

    @Test func choosingAnInputPersistsItAndNotifiesOnce() throws {
        let suite = TestDefaults.name("microphone-settings")
        let defaults = try #require(TestDefaults.suite(suite))
        var changed = 0
        let model = MicrophoneSettingsModel(defaults: defaults, devices: { [usb] }, defaultInput: { 42 }, onChanged: { changed += 1 })
        model.choose(.device("usb"))
        #expect(model.choice == .device("usb"))
        #expect(try PreferredMicrophone.load(defaults)?.uid == "usb")
        #expect(changed == 1)
        model.choose(.systemDefault)
        #expect(try PreferredMicrophone.load(defaults) == nil)
        #expect(changed == 2)
    }

    @Test func missingSavedInputAndDiscoveryFailurePreserveThePreference() throws {
        let suite = TestDefaults.name("microphone-settings")
        let defaults = try #require(TestDefaults.suite(suite))
        try PreferredMicrophone.save(.init(uid: "usb", name: "USB Mic"), in: defaults)
        let original = defaults.data(forKey: PreferredMicrophone.defaultsKey)
        let model = MicrophoneSettingsModel(defaults: defaults, devices: { [] }, defaultInput: { nil })
        #expect(model.choice == .device("usb"))
        #expect(model.status.contains("USB Mic"))
        #expect(model.status.contains("unavailable"))
        model.choose(.device("nonexistent"))
        #expect(defaults.data(forKey: PreferredMicrophone.defaultsKey) == original)
        #expect(model.error != nil)
        let failed = MicrophoneSettingsModel(defaults: defaults, devices: { throw CaptureError.noInputDevice }, defaultInput: { nil })
        #expect(failed.error != nil)
        #expect(defaults.data(forKey: PreferredMicrophone.defaultsKey) == original)
    }

    @Test func brokenPreferenceNeedsAnExplicitNewChoice() throws {
        let suite = TestDefaults.name("microphone-settings")
        let defaults = try #require(TestDefaults.suite(suite))
        defaults.set(Data("broken".utf8), forKey: PreferredMicrophone.defaultsKey)
        let model = MicrophoneSettingsModel(defaults: defaults, devices: { [usb] }, defaultInput: { 42 })
        #expect(model.choice == .invalidPreference)
        #expect(model.error != nil)
        model.refresh()
        #expect(defaults.data(forKey: PreferredMicrophone.defaultsKey) == Data("broken".utf8))
        model.choose(.systemDefault)
        #expect(model.error == nil)
        #expect(model.choice == .systemDefault)
        #expect(defaults.object(forKey: PreferredMicrophone.defaultsKey) == nil)
    }

    @Test func theBluetoothReadyRowShowsWithABluetoothInputOrWhileTheSettingIsOn() throws {
        let suite = TestDefaults.name("microphone-settings")
        let defaults = try #require(TestDefaults.suite(suite))
        var transport = "usb"
        let model = MicrophoneSettingsModel(defaults: defaults, devices: { [usb] }, defaultInput: { 42 }, transport: { _ in transport })
        #expect(model.ready == .off && !model.showsReadyRow)
        transport = "bluetooth"
        model.refresh()
        #expect(model.showsReadyRow)
        model.setReady(.oneMinute)
        transport = "usb"
        model.refresh()
        #expect(model.ready == .oneMinute && model.showsReadyRow, "still there to turn it off")
        model.setReady(.off)
        #expect(!model.showsReadyRow)
    }

    @Test func changingTheReadySettingSavesItAndNotifiesOnce() throws {
        let suite = TestDefaults.name("microphone-settings")
        let defaults = try #require(TestDefaults.suite(suite))
        var ready = 0
        var microphone = 0
        let model = MicrophoneSettingsModel(
            defaults: defaults, devices: { [usb] }, defaultInput: { 42 }, onChanged: { microphone += 1 }, onReadyChanged: { ready += 1 })
        model.setReady(.fiveMinutes)
        model.setReady(.fiveMinutes)
        #expect(BluetoothMicReady.current(defaults) == .fiveMinutes)
        #expect(ready == 1 && microphone == 0)
        model.setReady(.off)
        #expect(BluetoothMicReady.current(defaults) == .off && ready == 2)
    }

    private func testModel(
        canStart: Bool = true, startError: (any Error)? = nil,
        samples: [Float] = (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }, onTick: @escaping @MainActor () -> Void = {}
    ) throws -> (MicrophoneSettingsModel, SetupTestTake, TestTakeCapture) {
        let suite = TestDefaults.name("microphone-settings-test-take")
        let defaults = try #require(TestDefaults.suite(suite))
        let capture = TestTakeCapture(
            audio: CapturedAudio(
                samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: "Desk Mic", deviceTransport: "usb",
                firstSampleMs: 0, firstNonzeroMs: nil, captureStartMs: 0, audioMs: Double(samples.count) / 16))
        capture.startError = startError
        let take = SetupTestTake(
            capture: capture, engine: TestTakeEngine(), readLevel: { -20 }, canStart: { canStart }, language: { .english },
            sleep: { _ in
                await Task.yield()
                await onTick()
            })
        let model = MicrophoneSettingsModel(defaults: defaults, devices: { [usb] }, defaultInput: { 42 })
        model.testTake = take
        return (model, take, capture)
    }

    private func settle(_ take: SetupTestTake) async {
        for _ in 0..<2_000 where take.isBusy { await Task.yield() }
    }

    @Test func aTestTakeFromSettingsReportsLevelThenText() async throws {
        var levels: [Double] = []
        let holder = Captured<SetupTestTake?>(nil)
        let (model, take, capture) = try testModel(onTick: { if let holder = holder.value { levels.append(holder.level) } })
        holder.value = take
        model.testTake?.start()
        await settle(take)
        #expect(levels.contains { $0 > 0 }, "the level bar moves while recording")
        guard case let .finished(outcome) = take.state else { Issue.record("not finished: \(take.state)"); return }
        #expect(outcome.transcript == "testing one two" && outcome.micName == "Desk Mic")
        #expect(capture.started == 1)
    }

    /// Five soft bursts with silence on both sides, so the trimmed audio is well short of the take.
    @Test func aSoftTestTakeIsTimedByItsWholeLength() async throws {
        let burst = (0..<1_600).map { 0.0056 * sin(Float($0) * 2 * .pi * 220 / 16_000) } + [Float](repeating: 0, count: 1_600)
        let samples =
            [Float](repeating: 0, count: 8_000) + [Float]((0..<5).map { _ in burst }.joined()) + [Float](repeating: 0, count: 16_000)
        let (model, take, _) = try testModel(samples: samples)
        #expect(AudioFeatures.compute(samples: samples).quiet)
        model.testTake?.start()
        await settle(take)
        guard case let .finished(outcome) = take.state else { Issue.record("not finished: \(take.state)"); return }
        #expect(outcome.transcript == "testing one two")
        #expect(outcome.speechMs == 2_500)
    }

    @Test func aTestTakeIsRefusedWhileADictationIsActive() throws {
        let (model, take, capture) = try testModel(canStart: false)
        model.testTake?.start()
        #expect(take.state == .failed(SetupTestTake.busyMessage))
        #expect(capture.started == 0)
    }

    @Test func aCaptureErrorSurfacesInTheTestTake() async throws {
        let (model, take, _) = try testModel(startError: CaptureError.noInputDevice)
        model.testTake?.start()
        await settle(take)
        guard case let .failed(message) = take.state else { Issue.record("expected failure: \(take.state)"); return }
        #expect(!message.isEmpty)
    }

    @Test func theAdmissionRuleRefusesATestTakeWhileDictationIsProcessingOnAFreeMicrophone() throws {
        #expect(!AppDelegate.testTakeAdmitted(dictationPhase: .processing, microphoneHeldElsewhere: false, transcribingFile: false))
        #expect(!AppDelegate.testTakeAdmitted(dictationPhase: .recording, microphoneHeldElsewhere: false, transcribingFile: false))
        #expect(!AppDelegate.testTakeAdmitted(dictationPhase: .idle, microphoneHeldElsewhere: true, transcribingFile: false))
        #expect(AppDelegate.testTakeAdmitted(dictationPhase: nil, microphoneHeldElsewhere: false, transcribingFile: false))
        #expect(AppDelegate.testTakeAdmitted(dictationPhase: .idle, microphoneHeldElsewhere: false, transcribingFile: false))
        #expect(!AppDelegate.testTakeAdmitted(dictationPhase: .idle, microphoneHeldElsewhere: false, transcribingFile: true))

        // Wired the way the app wires it: a processing dictation with a free microphone never starts the capture.
        let (model, take, capture) = try testModel(
            canStart: AppDelegate.testTakeAdmitted(dictationPhase: .processing, microphoneHeldElsewhere: false, transcribingFile: false))
        model.testTake?.start(owner: .settings)
        #expect(take.state == .failed(SetupTestTake.busyMessage))
        #expect(capture.started == 0)
    }

    @Test func aTestTakeReportsReleasingTheMicrophoneSoSkippedPreparationCanRun() async throws {
        let (_, take, _) = try testModel()
        var released = 0
        take.onCaptureReleased = { released += 1 }
        take.start(owner: .settings)
        #expect(released == 0)
        await settle(take)
        #expect(released == 1)

        let (_, failing, _) = try testModel(startError: CaptureError.noInputDevice)
        var failedReleased = 0
        failing.onCaptureReleased = { failedReleased += 1 }
        failing.start(owner: .settings)
        await settle(failing)
        #expect(failedReleased == 1)
    }

    @Test func preparationRerunsAfterARelease() {
        #expect(AppDelegate.needsPreparationAfterRelease(isPrepared: false, dictationPhase: .idle))
        #expect(AppDelegate.needsPreparationAfterRelease(isPrepared: false, dictationPhase: nil))
        #expect(!AppDelegate.needsPreparationAfterRelease(isPrepared: true, dictationPhase: .idle))
        #expect(!AppDelegate.needsPreparationAfterRelease(isPrepared: false, dictationPhase: .recording))
    }

    @Test func closingOneScreenCancelsOnlyItsOwnTestTake() async throws {
        let (model, take, _) = try testModel()
        model.testTake?.start(owner: .settings)
        await take.cancel(owner: .setup)
        #expect(take.state == .recording, "Setup closing leaves a take Settings started")
        await take.cancel(owner: .settings)
        #expect(take.state == .idle)
    }
}
