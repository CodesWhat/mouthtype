import Foundation
import Testing

@testable import MouthtypeCore
@testable import MouthtypeMac

@Suite @MainActor struct TakeRerunTests {
    private final class LiveEngine: DictationEngine {
        var readiness: EngineReadiness { .ready }
        func transcribe(samples: [Float]) async throws -> Transcription {
            Issue.record("A rerun must use its own engine")
            throw CancellationError()
        }
    }

    private actor SelectedEngine: Transcriber {
        let id = "test-model"
        let displayName = "Test model"
        var prepared = false
        var requestedLanguage: DictationLanguageRequest?

        func prepare() async throws { prepared = true }

        func transcribe(samples: [Float]) async throws -> Transcription {
            Issue.record("A rerun must pass the chosen language")
            throw CancellationError()
        }

        func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
            #expect(prepared)
            #expect(!samples.isEmpty)
            requestedLanguage = language
            return Transcription(text: "Hello there.", processingSeconds: 0, engineID: id)
        }
    }

    private let options = TakeRerunOptions(tone: .casual, level: .basic, language: .english, modelID: WhisperEngine.turboID)

    private func item(_ url: URL) -> RecoverableDictation {
        RecoverableDictation(id: "original", startedAt: .now, audioURL: url, seconds: 1, isPartial: false, isCompleted: true)
    }

    private func pipeline() -> DictationPipeline {
        var pipeline = DictationPipeline(store: nil, archive: nil, engine: LiveEngine(), clock: SystemDictationClock())
        pipeline.settings = { CleanupSettings(level: .off) }
        return pipeline
    }

    @Test func usesChosenModelLanguageAndToneWithoutChangingSettings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = try AudioArchive(supportDirectory: directory).write(samples: Array(repeating: 0.1, count: 16_000), id: "original")
        let original = try Data(contentsOf: audio.url)
        let pipeline = pipeline()
        let selected = SelectedEngine()

        let revised = try await pipeline.rerun(item(audio.url), options: options) { id in
            #expect(id == WhisperEngine.turboID)
            return selected
        }
        #expect(revised == "Hello there")
        #expect(await selected.requestedLanguage == .english)
        #expect(pipeline.settings().level == .off)
        #expect(try Data(contentsOf: audio.url) == original)
    }

    @Test func aRerunReadsTheLanguageFromTheTextBeforeTheEngine() async throws {
        actor MislabelingEngine: Transcriber {
            let id = "test-model"
            let displayName = "Test model"
            func prepare() async throws {}
            func transcribe(samples: [Float]) async throws -> Transcription {
                Transcription(text: "um drei Uhr bin ich da und warte auf dich", processingSeconds: 0, engineID: id, language: .english)
            }
            func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
                try await transcribe(samples: samples)
            }
        }
        struct German: LanguageDetector {
            func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] {
                [(.german, 0.95)]
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = try AudioArchive(supportDirectory: directory).write(samples: Array(repeating: 0.1, count: 16_000), id: "original")
        var pipeline = pipeline()
        pipeline.languageResolver = LanguageResolver(detector: German())
        var options = options
        options.level = .basic
        options.language = .auto(candidates: [.english, .german])

        let revised = try await pipeline.rerun(item(audio.url), options: options) { _ in MislabelingEngine() }
        // Read as English, the take would lose "um" as a filler.
        #expect(revised.lowercased().hasPrefix("um drei uhr"))
    }

    @Test func missingAudioNeverCreatesAnEngine() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        await #expect(throws: TakeRerunError.missingAudio) {
            try await pipeline().rerun(item(url), options: options) { _ in
                Issue.record("Missing audio shouldn't trigger model preparation")
                return SelectedEngine()
            }
        }
    }

    @Test(arguments: ["whisper-small-en", "parakeet-tdt-v2"])
    func rejectsAnEnglishOnlyModelForANonEnglishTake(modelID: String) async throws {
        var options = options
        options.modelID = modelID
        options.language = .explicit(try #require(DictationLanguage(code: "fr")))
        #expect(!options.supportsSelectedModel)
        await #expect(throws: TakeRerunError.unsupportedModel) {
            try await pipeline().rerun(item(URL(filePath: "/missing.wav")), options: options)
        }
    }
}
