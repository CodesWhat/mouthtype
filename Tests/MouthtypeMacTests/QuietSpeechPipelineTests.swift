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

@Suite @MainActor struct QuietSpeechPipelineTests {
    private func delivered(_ samples: [Float]) async throws -> String? {
        let clock = SystemDictationClock()
        let pipeline = DictationPipeline(store: nil, archive: nil, engine: StubEngine(), clock: clock)
        let session = DictationSession(id: "soft", startedAt: clock.now(), keyDownAt: clock.nowNanos())
        let audio = CapturedAudio(
            samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: nil, deviceTransport: "test",
            firstSampleMs: 0, firstNonzeroMs: 0, captureStartMs: 0, audioMs: Double(samples.count) / 16)
        let voicedMs = AudioFeatures.compute(samples: samples).voicedMs
        return try await pipeline.transcribe(audio, session: session, voicedMs: voicedMs)?.text
    }

    @Test func aSoftTakeIsDelivered() async throws {
        // About -48 dBFS, in bursts of 100 ms.
        let burst = (0..<1_600).map { 0.0056 * sin(Float($0) * 2 * .pi * 220 / 16_000) } + [Float](repeating: 0, count: 1_600)
        let samples = [Float](repeating: 0, count: 8_000) + [Float]((0..<5).map { _ in burst }.joined())
        #expect(try await delivered(samples) == "hello there")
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
