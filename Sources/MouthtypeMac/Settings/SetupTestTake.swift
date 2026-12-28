import Foundation
import MouthtypeCore
import Observation

/// The optional "Try a test take" in Setup: records a few seconds, then shows what the engine heard and how loud the
/// input was. It never pastes, never touches the clipboard and never writes a transcript row or an audio file.
@MainActor @Observable final class SetupTestTake {
    enum State: Equatable {
        case idle, recording, transcribing
        case finished(Outcome)
        case failed(String)
    }

    struct Outcome: Equatable {
        var transcript: String
        var micName: String?
        var peakDb: Double
        var kind: SilentTakeKind
        /// The voiced audio, which is the time Stats measures a dictation by. The trimmed length for a soft take.
        var speechMs: Int

        /// A take with words in it, whatever the level.
        var heardSpeech: Bool { !transcript.isEmpty }
    }

    /// The screen a take was started from, so closing one screen leaves the other's take alone.
    enum Owner: Equatable { case setup, settings }

    /// How long a take records unless it is stopped sooner. Setup's is longer, so there is room to say enough to measure.
    static func duration(for owner: Owner) -> Duration { owner == .setup ? .seconds(15) : .seconds(4) }
    /// The level shown while recording runs from this floor up to 0 dB.
    static let meterFloorDb = -60.0

    private(set) var state: State = .idle
    /// The input level right now, 0 to 1, while recording.
    private(set) var level = 0.0
    private(set) var owner: Owner?

    private let capture: any DictationCapturing
    private let engine: any DictationEngine
    private let readLevel: @MainActor () -> Float
    private let canStart: @MainActor () -> Bool
    private let language: @MainActor () -> DictationLanguageRequest
    private let sleep: @Sendable (Duration) async throws -> Void
    private var task: Task<Void, Never>?
    private var stopRequested = false
    /// The input went away or changed while recording.
    private var interrupted = false
    /// Runs when a take lets go of the microphone, so anything that was held off during the take can run.
    var onCaptureReleased: (@MainActor () -> Void)?

    init(
        capture: any DictationCapturing, engine: any DictationEngine, readLevel: @escaping @MainActor () -> Float,
        canStart: @escaping @MainActor () -> Bool = { true },
        language: @escaping @MainActor () -> DictationLanguageRequest = { DictationLanguageSetting.load().request() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.capture = capture
        self.engine = engine
        self.readLevel = readLevel
        self.canStart = canStart
        self.language = language
        self.sleep = sleep
        capture.onInterrupted = { [weak self] in self?.interrupt() }
    }

    var isBusy: Bool { state == .recording || state == .transcribing }

    /// Maps a dBFS reading onto the meter's 0 to 1 range.
    static func meterFraction(db: Double) -> Double {
        min(max((db - meterFloorDb) / -meterFloorDb, 0), 1)
    }

    static let busyMessage = "Mouthtype is busy with a dictation or a file. Try again in a moment."
    static let interruptedMessage = "Your microphone changed. Try again."

    /// Starts a take. Does nothing while one runs or while a dictation holds the microphone.
    func start(owner: Owner = .setup) {
        guard !isBusy else { return }
        self.owner = owner
        guard canStart() else {
            state = .failed(Self.busyMessage)
            return
        }
        stopRequested = false
        interrupted = false
        level = 0
        state = .recording
        let request = language()
        task = Task { [weak self] in await self?.run(language: request) }
    }

    /// Ends a recording early and goes on to transcribe it.
    func stop() {
        guard state == .recording else { return }
        stopRequested = true
    }

    private func interrupt() {
        guard state == .recording else { return }
        interrupted = true
        stopRequested = true
    }

    func reset() {
        guard !isBusy else { return }
        state = .idle
        level = 0
    }

    /// Drops a take in progress, for a window that closes mid-recording. With an `owner`, only a take that screen
    /// started is dropped.
    func cancel(owner: Owner? = nil) async {
        if let owner, self.owner != owner { return }
        task?.cancel()
        await task?.value
        task = nil
    }

    private func run(language: DictationLanguageRequest) async {
        do {
            try await capture.start(keyDownAtNanos: HostClock.now())
        } catch CaptureError.busy {
            state = .failed(Self.busyMessage)
            return
        } catch {
            state = .failed(error.localizedDescription)
            onCaptureReleased?()
            return
        }
        var peakDb = AudioFeatures.silenceDb
        var elapsed = Duration.zero
        let tick = Duration.milliseconds(100)
        while elapsed < Self.duration(for: owner ?? .setup), !stopRequested, !Task.isCancelled {
            try? await sleep(tick)
            elapsed += tick
            let db = Double(readLevel())
            peakDb = max(peakDb, db)
            level = Self.meterFraction(db: db)
        }
        if Task.isCancelled {
            await capture.cancel()
            state = .idle
            onCaptureReleased?()
            return
        }
        if interrupted {
            await capture.cancel()
            level = 0
            state = .failed(Self.interruptedMessage)
            onCaptureReleased?()
            return
        }
        state = .transcribing
        level = 0
        let audio: CapturedAudio
        do {
            audio = try await capture.stop()
        } catch {
            state = .failed(error.localizedDescription)
            onCaptureReleased?()
            return
        }
        onCaptureReleased?()
        let features = AudioFeatures.compute(samples: audio.samples, sampleRate: Int(audio.sampleRate))
        let kind = SilentTakeKind.classify(features)
        var transcript = ""
        var speechMs = Int(features.voicedMs.rounded())
        if SilenceTrimmer.voicedRange(audio.samples) != nil {
            do {
                let trimmed = SilenceTrimmer.trim(audio.samples)
                transcript = try await engine.transcribe(samples: trimmed.samples, language: language).text
                // A soft take's voiced count is far under the time spoken, so its speed goes by the trimmed length.
                if features.quiet { speechMs = Int((Double(trimmed.samples.count) * 1000 / audio.sampleRate).rounded()) }
            } catch {
                state = .failed("Recognition failed: \(error.localizedDescription)")
                return
            }
        }
        state = .finished(
            Outcome(
                transcript: transcript, micName: audio.deviceName, peakDb: features.peakDb, kind: kind,
                speechMs: speechMs))
    }
}
