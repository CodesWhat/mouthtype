import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

private struct FixedDetector: LanguageDetector {
    var answer: DictationLanguage
    var confidence = 0.95

    func hypotheses(for text: String, among candidates: [DictationLanguage]) -> [(language: DictationLanguage, confidence: Double)] {
        [(answer, confidence)]
    }
}

@MainActor
private final class TextEngine: DictationEngine {
    let text: String
    let language: DictationLanguage?
    init(text: String, language: DictationLanguage? = nil) {
        self.text = text
        self.language = language
    }
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: text, processingSeconds: 0, engineID: "text", language: language)
    }
}

@Suite struct DictationLanguageSettingTests {
    @Test func candidatesAreTheSupportedPreferredLanguagesWithEnglish() {
        #expect(DictationLanguageSetting.macCandidates(preferredLanguages: ["en-US"]) == [.english])
        #expect(DictationLanguageSetting.macCandidates(preferredLanguages: []) == [.english])
        #expect(DictationLanguageSetting.macCandidates(preferredLanguages: ["ja-JP"]) == [.japanese, .english])
        #expect(DictationLanguageSetting.macCandidates(preferredLanguages: ["en-US", "de-DE", "ja-JP", "pt-BR"]) == [.english, .german, .japanese, .portuguese])
        #expect(DictationLanguageSetting.macCandidates(preferredLanguages: ["de-DE", "de-AT"]) == [.german, .english])
        #expect(DictationLanguageSetting.macCandidates(preferredLanguages: ["fr", "en", "fr-CA"]) == [.french, .english])
    }

    @Test func autoOnAnEnglishOnlyMacIsTheEnglishRequest() throws {
        let name = TestDefaults.name("mouthtype.language.tests")
        let defaults = try #require(TestDefaults.suite(name))
        #expect(DictationLanguageSetting.auto.request(preferredLanguages: ["en-GB"], defaults: defaults).resolved == .english)
        #expect(DictationLanguageSetting.auto.request(preferredLanguages: ["en-GB"], defaults: defaults).parakeetHint == .english)
        #expect(DictationLanguageSetting.auto.request(preferredLanguages: ["en", "ru"], defaults: defaults).resolved == nil)
        #expect(DictationLanguageSetting.explicit(.polish).request(preferredLanguages: ["en"], defaults: defaults) == .explicit(.polish))
    }

    @Test func defaultsToAutoAndRoundTrips() throws {
        let name = TestDefaults.name("mouthtype.language.tests")
        let defaults = try #require(TestDefaults.suite(name))
        #expect(DictationLanguageSetting.load(defaults) == .auto)
        DictationLanguageSetting.set(.explicit(.german), in: defaults)
        #expect(DictationLanguageSetting.load(defaults) == .explicit(.german))
        DictationLanguageSetting.set(.auto, in: defaults)
        #expect(DictationLanguageSetting.load(defaults) == .auto)
        defaults.set("xx", forKey: DictationLanguageSetting.key)
        #expect(DictationLanguageSetting.load(defaults) == .auto)
    }
}

@MainActor
@Suite struct DictationPipelineLanguageTests {
    private func audio() -> CapturedAudio {
        let samples = (0..<16_000).map { Float(0.4 * sin(Double($0) * 0.2)) }
        return CapturedAudio(
            samples: samples, sampleRate: 16_000, deviceUID: nil, deviceName: nil, deviceTransport: "test",
            firstSampleMs: 0, firstNonzeroMs: 0, captureStartMs: 0, audioMs: 1000
        )
    }

    private func transcribe(
        _ text: String, request: DictationLanguageRequest, detector: (any LanguageDetector)?, engineLanguage: DictationLanguage? = nil
    ) async throws -> TranscribedDictation? {
        var pipeline = DictationPipeline(
            store: nil, archive: nil, engine: TextEngine(text: text, language: engineLanguage), clock: SystemDictationClock())
        pipeline.languageRequest = { request }
        pipeline.languageResolver = LanguageResolver(detector: detector)
        let clock = SystemDictationClock()
        let session = DictationSession(id: "t", startedAt: clock.now(), keyDownAt: clock.nowNanos())
        return try await pipeline.transcribe(audio(), session: session, voicedMs: 1000)
    }

    @Test func aQueuedTakeKeepsItsCapturedLanguageAfterTheSettingChanges() async throws {
        final class Engine: DictationEngine {
            var readiness: EngineReadiness { .ready }
            var seen: DictationLanguageRequest?
            func transcribe(samples: [Float]) async throws -> Transcription {
                Transcription(text: "Das ist ein deutscher Satz.", processingSeconds: 0, engineID: "test")
            }
            func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
                seen = language
                return try await transcribe(samples: samples)
            }
        }
        let engine = Engine()
        var pipeline = DictationPipeline(store: nil, archive: nil, engine: engine, clock: SystemDictationClock())
        pipeline.languageRequest = { .english }
        let clock = SystemDictationClock()
        let session = DictationSession(
            id: "captured-language", startedAt: clock.now(), keyDownAt: clock.nowNanos(), languageRequest: .explicit(.german))
        let result = try await pipeline.transcribe(audio(), session: session, voicedMs: 1000)
        #expect(engine.seen == .explicit(.german))
        #expect(result?.language == .german)
    }

    private let german = "Das ist ein ganz normaler deutscher Satz."

    @Test func autoWithSeveralCandidatesCarriesTheDetectedLanguage() async throws {
        let taken = try await transcribe(german, request: .auto(candidates: [.english, .german]), detector: FixedDetector(answer: .german))
        #expect(taken?.language == .german)
    }

    @Test func theTextOverrulesAWrongEngineAnswer() async throws {
        let taken = try await transcribe(
            german + " Er ist nur etwas länger.", request: .auto(candidates: [.english, .german]),
            detector: FixedDetector(answer: .german), engineLanguage: .english)
        #expect(taken?.language == .german)
    }

    @Test func aShortTakeKeepsTheEngineAnswer() async throws {
        let taken = try await transcribe(
            "はい", request: .auto(candidates: [.english, .japanese]), detector: FixedDetector(answer: .english), engineLanguage: .japanese)
        #expect(taken?.language == .japanese)
    }

    @Test func autoFallsBackToTheFirstCandidateUnderTheThreshold() async throws {
        let taken = try await transcribe(
            german, request: .auto(candidates: [.english, .german]), detector: FixedDetector(answer: .german, confidence: 0.2))
        #expect(taken?.language == .english)
    }

    @Test func aSettledRequestDoesNotDetect() async throws {
        let one = try await transcribe(german, request: .auto(candidates: [.english]), detector: FixedDetector(answer: .german))
        #expect(one?.language == .english)
        let explicit = try await transcribe(german, request: .explicit(.polish), detector: FixedDetector(answer: .german))
        #expect(explicit?.language == .polish)
    }

    @Test func theDetectedLanguageGatesTheEnglishOnlyStages() async throws {
        let spoken = "um drei Uhr bin ich da"
        var pipeline = DictationPipeline(store: nil, archive: nil, engine: TextEngine(text: spoken), clock: SystemDictationClock())
        pipeline.languageRequest = { .auto(candidates: [.english, .german]) }
        pipeline.languageResolver = LanguageResolver(detector: FixedDetector(answer: .german))
        let clock = SystemDictationClock()
        let session = DictationSession(id: "t", startedAt: clock.now(), keyDownAt: clock.nowNanos())
        let taken = try #require(try await pipeline.transcribe(audio(), session: session, voicedMs: 1000))
        let cleaned = await pipeline.clean(
            taken, inputs: pipeline.cleanupInputs(level: .basic), context: nil, clipboard: nil)
        #expect(cleaned.text.lowercased().hasPrefix("um drei uhr"))
        // The same text read as English loses its leading filler.
        var english = taken
        english.language = .english
        let asEnglish = await pipeline.clean(
            english, inputs: pipeline.cleanupInputs(level: .basic), context: nil, clipboard: nil)
        #expect(!asEnglish.text.lowercased().hasPrefix("um "))
    }
}

@MainActor @Suite struct AutoDetectLanguageListTests {
    private func makeDefaults() throws -> UserDefaults {
        TestDefaults.make("mouthtype.autodetect.tests")
    }

    @Test func macListAppliesWhenNothingIsSaved() throws {
        let defaults = try makeDefaults()
        #expect(DictationLanguageSetting.candidates(preferredLanguages: ["en-US"], defaults: defaults) == [.english])
        #expect(DictationLanguageSetting.auto.request(preferredLanguages: ["en", "de"], defaults: defaults).resolved == nil)
    }

    @Test func savedListOverridesTheMacList() throws {
        let defaults = try makeDefaults()
        DictationLanguageSetting.setAutoDetectLanguages([.english, .spanish], in: defaults)
        #expect(DictationLanguageSetting.candidates(preferredLanguages: ["en-US"], defaults: defaults) == [.english, .spanish])
        #expect(DictationLanguageSetting.auto.request(preferredLanguages: ["en-US"], defaults: defaults).possibleLanguages == [.english, .spanish])
    }

    @Test func theLastLanguageCantBeRemovedAndSurvivesRelaunch() throws {
        let defaults = try makeDefaults()
        let model = SettingsModel(defaults: defaults)
        model.setAutoDetectLanguages([.german])
        model.setAutoDetectLanguages([])
        #expect(model.autoDetectLanguages == [.german])
        DictationLanguageSetting.seedAutoDetectLanguages(defaults, preferredLanguages: ["ja-JP"])
        #expect(DictationLanguageSetting.candidates(preferredLanguages: ["ja-JP"], defaults: defaults) == [.german])
    }

    @Test func settingsStateFollowsTheSavedList() throws {
        let defaults = try makeDefaults()
        DictationLanguageSetting.set(.auto, in: defaults)
        DictationLanguageSetting.setAutoDetectLanguages([.english], in: defaults)
        let model = SettingsModel(defaults: defaults)
        #expect(!model.usesWhisper)
        #expect(model.autoDetectSummary == "English")
        model.setAutoDetectLanguages([.english, .japanese])
        #expect(model.usesWhisper)
        #expect(model.autoDetectSummary == "2 languages")
        #expect(model.dictationLanguageDetail.contains("1.6 GB"))
    }

    @Test func unknownAndDuplicateCodesAreDropped() throws {
        let defaults = try makeDefaults()
        defaults.set(["xx", "fr", "fr", "en"], forKey: DictationLanguageSetting.autoDetectKey)
        #expect(DictationLanguageSetting.savedAutoDetectLanguages(defaults) == [.french, .english])
        defaults.set(["xx"], forKey: DictationLanguageSetting.autoDetectKey)
        #expect(DictationLanguageSetting.savedAutoDetectLanguages(defaults) == nil)
    }

    @Test func seedingCopiesTheMacCandidatesOnceAndKeepsBehavior() throws {
        let defaults = try makeDefaults()
        DictationLanguageSetting.seedAutoDetectLanguages(defaults, preferredLanguages: ["de-DE", "ja-JP"])
        #expect(DictationLanguageSetting.savedAutoDetectLanguages(defaults) == [.german, .japanese, .english])
        DictationLanguageSetting.seedAutoDetectLanguages(defaults, preferredLanguages: ["fr"])
        #expect(DictationLanguageSetting.candidates(preferredLanguages: ["fr"], defaults: defaults) == [.german, .japanese, .english])
    }

    @Test func seedingDoesNotOverwriteASavedList() throws {
        let defaults = try makeDefaults()
        DictationLanguageSetting.setAutoDetectLanguages([.spanish], in: defaults)
        DictationLanguageSetting.seedAutoDetectLanguages(defaults, preferredLanguages: ["de"])
        #expect(DictationLanguageSetting.savedAutoDetectLanguages(defaults) == [.spanish])
    }
}
