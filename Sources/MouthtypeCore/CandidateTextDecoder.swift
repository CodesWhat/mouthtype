import CoreML
import WhisperKit

/// Keeps Whisper's language detection to the take's candidates. WhisperKit detects again for every 30 second window and
/// temperature retry, among every language it knows, and offers no option to narrow that. This wraps its text decoder:
/// everything goes to the real one except `detectLanguage`, which scores the candidates' language ids only.
///
/// It's also a `WhisperMLModel`, because WhisperKit casts its decoder to that to load, prewarm and unload the model.
final class CandidateTextDecoder: TextDecoding, WhisperMLModel {
    /// The language codes detection may answer with, bound around one take's transcription. Empty leaves detection to
    /// WhisperKit. It's a task local, so takes that overlap on one model can't read each other's list.
    @TaskLocal static var candidates: [String] = []

    private var base: any TextDecoding & WhisperMLModel

    init(_ base: any TextDecoding & WhisperMLModel = TextDecoder()) {
        self.base = base
    }

    func detectLanguage(
        from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType, sampler tokenSampler: TokenSampling,
        options: DecodingOptions, temperature: FloatType
    ) async throws -> DecodingResult {
        var codesByID: [Int: String] = [:]
        if let tokenizer = base.tokenizer {
            for code in Self.candidates {
                if let id = tokenizer.convertTokenToId("<|\(code)|>"), tokenizer.allLanguageTokens.contains(id) { codesByID[id] = code }
            }
        }
        guard !codesByID.isEmpty, let tokenizer = base.tokenizer, let logitsSize = base.logitsSize else {
            return try await base.detectLanguage(
                from: encoderOutput, using: decoderInputs, sampler: tokenSampler, options: options, temperature: temperature)
        }
        guard let encoderOutput = encoderOutput as? MLMultiArray, let inputs = decoderInputs as? DecodingInputs else {
            throw WhisperError.prepareDecoderInputsFailed("Unexpected decoder input types")
        }

        // One prediction after the start of transcript, as WhisperKit does it, on the window that's already encoded.
        let start = tokenizer.specialTokens.startOfTranscriptToken
        inputs.inputIds[0] = NSNumber(value: start)
        inputs.cacheLength[0] = 0
        let began = Date()
        let output = try await base.predictLogits(
            TextDecoderMLMultiArrayInputType(
                inputIds: inputs.inputIds, cacheLength: inputs.cacheLength, keyCache: inputs.keyCache, valueCache: inputs.valueCache,
                kvCacheUpdateMask: inputs.kvCacheUpdateMask, encoderOutputEmbeds: encoderOutput,
                decoderKeyPaddingMask: inputs.decoderKeyPaddingMask))
        guard let logits = (output as? TextDecoderMLMultiArrayOutputType)?.logits else { throw WhisperError.decodingLogitsFailed() }
        var timings = TranscriptionTimings()
        timings.decodingPredictions = Date().timeIntervalSince(began)

        let filter = LanguageLogitsFilter(allLanguageTokens: Set(codesByID.keys), logitsDim: logitsSize, sampleBegin: 0)
        let sample = await tokenSampler.update(tokens: [start], logits: filter.filterLogits(logits, withTokens: [start]), logProbs: [0])
        guard let id = sample.tokens.last, let language = codesByID[id], let logProb = sample.logProbs.last else {
            throw WhisperError.decodingFailed("Language detection picked no candidate")
        }
        return DecodingResult(
            language: language, languageProbs: [language: logProb], tokens: [], tokenLogProbs: [], text: "", avgLogProb: 0,
            noSpeechProb: 0, temperature: 0, compressionRatio: 0, timings: timings)
    }

    // MARK: - Forwarded to the real decoder

    var tokenizer: WhisperTokenizer? {
        get { base.tokenizer }
        set { base.tokenizer = newValue }
    }
    var isModelMultilingual: Bool {
        get { base.isModelMultilingual }
        set { base.isModelMultilingual = newValue }
    }
    var logitsFilters: [any LogitsFiltering]? {
        get { base.logitsFilters }
        set { base.logitsFilters = newValue }
    }
    var supportsWordTimestamps: Bool { base.supportsWordTimestamps }
    var logitsSize: Int? { base.logitsSize }
    var kvCacheEmbedDim: Int? { base.kvCacheEmbedDim }
    var kvCacheMaxSequenceLength: Int? { base.kvCacheMaxSequenceLength }
    var windowSize: Int? { base.windowSize }
    var embedSize: Int? { base.embedSize }

    var model: MLModel? {
        get { base.model }
        set { base.model = newValue }
    }

    func loadModel(at modelPath: URL, computeUnits: MLComputeUnits, prewarmMode: Bool) async throws {
        try await base.loadModel(at: modelPath, computeUnits: computeUnits, prewarmMode: prewarmMode)
    }

    func unloadModel() {
        base.unloadModel()
    }

    func predictLogits(_ inputs: any TextDecoderInputType) async throws -> TextDecoderOutputType? {
        try await base.predictLogits(inputs)
    }

    func prepareDecoderInputs(withPrompt initialPrompt: [Int]) throws -> any DecodingInputsType {
        try base.prepareDecoderInputs(withPrompt: initialPrompt)
    }

    func prefillDecoderInputs(_ decoderInputs: any DecodingInputsType, withOptions options: DecodingOptions?) async throws
        -> any DecodingInputsType
    {
        try await base.prefillDecoderInputs(decoderInputs, withOptions: options)
    }

    func decodeText(
        from encoderOutput: any AudioEncoderOutputType, using decoderInputs: any DecodingInputsType, sampler tokenSampler: TokenSampling,
        options decoderOptions: DecodingOptions, callback: TranscriptionCallback?
    ) async throws -> DecodingResult {
        try await base.decodeText(
            from: encoderOutput, using: decoderInputs, sampler: tokenSampler, options: decoderOptions, callback: callback)
    }

    static func updateKVCache(
        keyTensor: MLMultiArray, keySlice: MLMultiArray, valueTensor: MLMultiArray, valueSlice: MLMultiArray, insertAtIndex index: Int
    ) {
        TextDecoder.updateKVCache(
            keyTensor: keyTensor, keySlice: keySlice, valueTensor: valueTensor, valueSlice: valueSlice, insertAtIndex: index)
    }
}
