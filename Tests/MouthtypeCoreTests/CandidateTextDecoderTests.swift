import CoreML
import Foundation
import Testing
import WhisperKit

@testable import MouthtypeCore

private let languageIDs = ["en": 10, "de": 11, "ja": 12, "fr": 13]

private final class FakeTokenizer: WhisperTokenizer {
    let specialTokens = SpecialTokens(
        endToken: 2, englishToken: 10, noSpeechToken: 3, noTimestampsToken: 4, specialTokenBegin: 1, startOfPreviousToken: 5,
        startOfTranscriptToken: 1, timeTokenBegin: 14, transcribeToken: 6, translateToken: 7, whitespaceToken: 8)
    let allLanguageTokens = Set(languageIDs.values)
    func encode(text: String) -> [Int] { [] }
    func decode(tokens: [Int]) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { languageIDs[token.trimmingCharacters(in: CharacterSet(charactersIn: "<|>"))] ?? 0 }
    func convertIdToToken(_ id: Int) -> String? { nil }
    func splitToWordTokens(tokenIds: [Int]) -> (words: [String], wordTokens: [[Int]]) { ([], []) }
}

/// Stands in for the model's decoder. French scores highest of the languages, then Japanese, German and English, and a
/// token that isn't a language scores above them all.
private final class FakeDecoder: TextDecoding, WhisperMLModel {
    var tokenizer: WhisperTokenizer? = FakeTokenizer()
    var isModelMultilingual = true
    var logitsFilters: [any LogitsFiltering]? = []
    var model: MLModel?
    let supportsWordTimestamps = true
    let logitsSize: Int? = 16
    let kvCacheEmbedDim: Int? = 4
    let kvCacheMaxSequenceLength: Int? = 4
    let windowSize: Int? = 4
    let embedSize: Int? = 4
    var calls: [String] = []

    func loadModel(at modelPath: URL, computeUnits: MLComputeUnits, prewarmMode: Bool) async throws { calls.append("load") }
    func unloadModel() { calls.append("unload") }

    func predictLogits(_ inputs: any TextDecoderInputType) async throws -> TextDecoderOutputType? {
        calls.append("predict")
        let logits = try MLMultiArray(shape: [1, 1, 16], dataType: .float16)
        for index in 0..<16 { logits[index] = -10 }
        for (index, value) in [(9, 9), (13, 8), (12, 7), (11, 6), (10, 5)] { logits[index] = NSNumber(value: value) }
        return TextDecoderMLMultiArrayOutputType(logits: logits)
    }

    func decodeText(
        from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType, sampler tokenSampler: TokenSampling,
        options decoderOptions: DecodingOptions, callback: TranscriptionCallback?
    ) async throws -> DecodingResult {
        calls.append("decode")
        return .emptyResults
    }

    func detectLanguage(
        from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType, sampler tokenSampler: TokenSampling,
        options: DecodingOptions, temperature: FloatType
    ) async throws -> DecodingResult {
        calls.append("detect")
        var result = DecodingResult.emptyResults
        result.language = "fr"
        return result
    }

    static func updateKVCache(
        keyTensor: MLMultiArray, keySlice: MLMultiArray, valueTensor: MLMultiArray, valueSlice: MLMultiArray, insertAtIndex index: Int
    ) {}
}

/// Holds each caller until both have arrived.
private actor Meeting {
    private var waiting: CheckedContinuation<Void, Never>?
    func arrive() async {
        if let other = waiting {
            waiting = nil
            other.resume()
        } else {
            await withCheckedContinuation { waiting = $0 }
        }
    }
}

@Suite struct CandidateTextDecoderTests {
    private func detect(_ decoder: CandidateTextDecoder) async throws -> String {
        let inputs = try decoder.prepareDecoderInputs(withPrompt: [1])
        let encoded = try MLMultiArray(shape: [1], dataType: .float16)
        let sampler = GreedyTokenSampler(temperature: 0, eotToken: 2, decodingOptions: DecodingOptions())
        return try await decoder.detectLanguage(
            from: encoded, using: inputs, sampler: sampler, options: DecodingOptions(), temperature: 0
        ).language
    }

    @Test(arguments: [(["en", "de"], "de"), (["en", "ja"], "ja"), (["ja", "en"], "ja"), (["en", "de", "ja", "fr"], "fr")])
    func detectionPicksOnlyAmongTheCandidates(candidates: [String], expected: String) async throws {
        let base = FakeDecoder()
        let found = try await CandidateTextDecoder.$candidates.withValue(candidates) { try await detect(CandidateTextDecoder(base)) }
        #expect(found == expected)
        #expect(base.calls == ["predict"])
    }

    @Test func eachTakeUsesItsOwnCandidates() async throws {
        let base = FakeDecoder()
        let decoder = CandidateTextDecoder(base)
        #expect(try await CandidateTextDecoder.$candidates.withValue(["en", "de"]) { try await detect(decoder) } == "de")
        #expect(try await CandidateTextDecoder.$candidates.withValue(["en", "ja"]) { try await detect(decoder) } == "ja")
        // With nothing bound the earlier lists are gone and the real decoder answers.
        #expect(try await detect(decoder) == "fr")
        #expect(base.calls == ["predict", "predict", "detect"])
    }

    @Test func overlappingTakesKeepTheirOwnCandidates() async throws {
        let meeting = Meeting()
        @Sendable func take(_ candidates: [String]) async throws -> String {
            try await CandidateTextDecoder.$candidates.withValue(candidates) {
                await meeting.arrive()
                return try await detect(CandidateTextDecoder(FakeDecoder()))
            }
        }
        async let german = take(["en", "de"])
        async let japanese = take(["en", "ja"])
        #expect(try await german == "de")
        #expect(try await japanese == "ja")
    }

    @Test func everythingElseReachesTheRealDecoder() async throws {
        let base = FakeDecoder()
        let decoder = CandidateTextDecoder(base)
        let tokenizer = FakeTokenizer()
        decoder.tokenizer = tokenizer
        decoder.isModelMultilingual = false
        decoder.logitsFilters = nil
        #expect(base.tokenizer as? FakeTokenizer === tokenizer)
        #expect(!base.isModelMultilingual)
        #expect(base.logitsFilters == nil)
        #expect(decoder.logitsSize == 16)
        #expect(decoder.windowSize == 4)

        // WhisperKit loads and unloads through this cast.
        let loadable = try #require(decoder as Any as? WhisperMLModel)
        try await loadable.loadModel(at: URL(filePath: "/nowhere"), computeUnits: .cpuOnly, prewarmMode: false)
        loadable.unloadModel()

        let inputs = try decoder.prepareDecoderInputs(withPrompt: [1])
        _ = try await decoder.decodeText(
            from: MLMultiArray(shape: [1], dataType: .float16), using: inputs,
            sampler: GreedyTokenSampler(temperature: 0, eotToken: 2, decodingOptions: DecodingOptions()), options: DecodingOptions(),
            callback: nil)
        #expect(base.calls == ["load", "unload", "decode"])
    }

    @Test func theEngineInstallsTheDecoderAndBindsOnlyAnUndecidedTake() throws {
        let folder = URL(filePath: "/nowhere")
        let config = WhisperEngine.kitConfig(folder: folder, tokenizerFolder: folder, computeOptions: ModelComputeOptions())
        #expect(config.textDecoder is CandidateTextDecoder)

        let turbo = WhisperEngine.turboVariant
        let auto = DictationLanguageRequest.auto(candidates: [.english, .japanese])
        #expect(WhisperEngine.detectionCandidates(variant: turbo, request: auto) == ["en", "ja"])
        #expect(WhisperEngine.detectionCandidates(variant: turbo, request: .auto(candidates: [.japanese])).isEmpty)
        #expect(WhisperEngine.detectionCandidates(variant: turbo, request: .explicit(.japanese)).isEmpty)
        #expect(WhisperEngine.detectionCandidates(variant: WhisperEngine.smallEnVariant, request: auto).isEmpty)
    }
}
