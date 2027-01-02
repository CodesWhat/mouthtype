import Foundation
import MouthtypeCore
import Testing

@testable import MouthtypeMac

@MainActor
private final class StubEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "hello there", processingSeconds: 0, engineID: "stub")
    }
}

private final class CaptureStore: DictationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var saved: CaptureRecord?
    var capture: CaptureRecord? { lock.withLock { saved } }
    func begin(_ start: DictationStart) async throws {}
    func recordCapture(_ id: String, _ record: CaptureRecord) async throws { lock.withLock { saved = record } }
    func recordTranscription(_ id: String, _ record: TranscriptionRecord) async throws {}
    func recordInsertion(_ id: String, _ record: InsertionRecord) async throws {}
    func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int?) async throws {}
    func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) async throws {}
    func reopen(_ id: String) async throws {}
    func finish(_ id: String, status: DictationStatus, errorMessage: String?) async throws {}
    func appendEdits(_ id: String, _ edits: [EditOp]) async throws {}
}

@Suite @MainActor struct QuietSpeechPipelineTests {
    /// About -48 dBFS, in bursts of 100 ms.
    private static var soft: [Float] {
        let burst = (0..<1_600).map { 0.0056 * sin(Float($0) * 2 * .pi * 220 / 16_000) } + [Float](repeating: 0, count: 1_600)
        return [Float](repeating: 0, count: 8_000) + [Float]((0..<5).map { _ in burst }.joined())
    }

    private func captured(_ samples: [Float]) -> CapturedAudio {
        CapturedAudio(
            samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: nil, deviceTransport: "test",
            firstSampleMs: 0, firstNonzeroMs: 0, captureStartMs: 0, audioMs: Double(samples.count) / 16)
    }

    private func delivered(_ samples: [Float]) async throws -> String? {
        let clock = SystemDictationClock()
        let pipeline = DictationPipeline(store: nil, archive: nil, engine: StubEngine(), clock: clock)
        let session = DictationSession(id: "soft", startedAt: clock.now(), keyDownAt: clock.nowNanos())
        let voicedMs = AudioFeatures.compute(samples: samples).voicedMs
        return try await pipeline.transcribe(captured(samples), session: session, voicedMs: voicedMs)?.text
    }

    private func storedVoicedMs(_ samples: [Float]) async throws -> Int? {
        let store = CaptureStore()
        let clock = SystemDictationClock()
        let pipeline = DictationPipeline(store: store, archive: nil, engine: StubEngine(), clock: clock)
        let session = DictationSession(id: "soft", startedAt: clock.now(), keyDownAt: clock.nowNanos(), rowOpen: true)
        _ = await pipeline.recordCaptureAndArchive(captured(samples), session: session, keyUpMs: 0)
        return try #require(store.capture).voicedMs
    }

    @Test func aSoftTakeIsDelivered() async throws {
        #expect(try await delivered(Self.soft) == "hello there")
    }

    /// A soft take's voiced count is far under the time spoken, which Stats would read as a very fast speaker.
    @Test func aSoftTakeStoresNoVoicedTime() async throws {
        #expect(try await storedVoicedMs(Self.soft) == nil)
        #expect(try await storedVoicedMs(Self.soft.map { $0 * 20 }) != nil)
    }

    @Test func steadyHissAtTheSameLevelIsNot() async throws {
        var state: UInt64 = 1
        let samples = (0..<48_000).map { _ -> Float in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return 0.0069 * (Float(state >> 40) / Float(1 << 23) - 1)
        }
        #expect(try await delivered(samples) == nil)
    }
}
