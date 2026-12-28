import Foundation
import WhisperKit

public actor WhisperEngine: MeasuredTranscriber, VocabularyBiasing {
    public static let turboID = "whisper-large-v3-turbo"
    static let turboDisplayName = "Whisper large-v3 turbo"
    static let turboVariant = "large-v3-v20240930_turbo"
    static let smallEnID = "whisper-small-en"
    static let smallEnDisplayName = "Whisper small.en"
    static let smallEnVariant = "small.en"

    private static let modelRepo = ModelPins.whisperKit.repo

    public nonisolated let id: String
    public nonisolated let displayName: String
    public nonisolated let modelDirectory: URL

    private let variant: String
    private var kit: WhisperKit?
    private var bias: VocabularyBias?

    init(id: String, displayName: String, variant: String) {
        self.id = id
        self.displayName = displayName
        self.variant = variant
        modelDirectory = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("huggingface/models/\(Self.modelRepo)/openai_whisper-\(variant)", isDirectory: true)
    }

    private static var chip: String {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func computeOptions(variant: String, macOSMajor: Int, chip: String) -> ModelComputeOptions {
        // On macOS 27 the large turbo encoder can fail to load on the M1 through M3 Neural Engine.
        let needsGPU =
            variant == turboVariant && macOSMajor >= 27
            && ["Apple M1", "Apple M2", "Apple M3"].contains { chip == $0 || chip.hasPrefix($0 + " ") }
        return ModelComputeOptions(melCompute: .cpuAndGPU, audioEncoderCompute: needsGPU ? .cpuAndGPU : nil)
    }

    public func prepare() async throws {
        _ = try await prepareMeasured()
    }

    public func prepareMeasured() async throws -> PrepareTimings {
        if kit != nil {
            return PrepareTimings(downloadSeconds: 0, loadSeconds: 0, downloaded: false)
        }
        let clock = ContinuousClock()
        let alreadyPresent = FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent("AudioEncoder.mlmodelc").path)

        var folder = modelDirectory
        var tokenizerFolder = modelDirectory
        let downloadTime = try await clock.measure {
            folder = try await WhisperModelFetch.download(variant: variant)
            tokenizerFolder = try await Self.verifiedTokenizerFolder(variant: variant)
        }
        let loadStart = clock.now
        let config = Self.kitConfig(
            folder: folder, tokenizerFolder: tokenizerFolder,
            computeOptions: Self.computeOptions(variant: variant, macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, chip: Self.chip)
        )
        kit = try await WhisperKit(config)
        let loadTime = clock.now - loadStart
        return PrepareTimings(
            downloadSeconds: alreadyPresent ? 0 : downloadTime.seconds,
            loadSeconds: loadTime.seconds,
            downloaded: !alreadyPresent
        )
    }

    static func kitConfig(folder: URL, tokenizerFolder: URL, computeOptions: ModelComputeOptions) -> WhisperKitConfig {
        WhisperKitConfig(
            modelFolder: folder.path,
            tokenizerFolder: tokenizerFolder,
            computeOptions: computeOptions,
            textDecoder: CandidateTextDecoder(),
            verbose: false,
            logLevel: .none,
            load: true,
            download: false
        )
    }

    /// The pinned, digest-checked tokenizer folder for `variant`, proven to parse before WhisperKit sees it. WhisperKit falls
    /// back to Hugging Face `main` when a local tokenizer fails to load, so a folder that doesn't parse stops here instead.
    static func verifiedTokenizerFolder(
        variant: String,
        pins: [String: ModelPins.TokenizerPin] = ModelPins.whisperTokenizers,
        root: URL = WhisperTokenizerFetch.defaultRoot,
        fetch: WhisperTokenizerFetch.FetchFile = WhisperTokenizerFetch.download
    ) async throws -> URL {
        let folder = try await WhisperTokenizerFetch.prepare(variant: variant, pins: pins, root: root, fetch: fetch)
        do {
            _ = try await AutoTokenizerWrapper.from(modelFolder: folder)
        } catch {
            throw WhisperError.tokenizerUnavailable("Pinned tokenizer at \(folder.path) failed to load: \(error)")
        }
        return folder
    }

    public func setVocabularyBias(_ bias: VocabularyBias?) {
        self.bias = bias?.isEmpty == false ? bias : nil
    }

    /// Whisper's prompt budget is half its 448-token context. Stay well under it so the audio keeps its room.
    static let maxPromptTokens = 96

    /// The prompt for `bias`, encoded without special tokens and cut to the budget. Nil when there is nothing to send.
    static func promptTokens(for bias: VocabularyBias?, encode: (String) -> [Int], firstSpecialToken: Int) -> [Int]? {
        guard let bias, !bias.isEmpty else { return nil }
        let tokens = encode(" " + bias.promptText).filter { $0 < firstSpecialToken }
        return tokens.isEmpty ? nil : Array(tokens.prefix(maxPromptTokens))
    }

    /// `language` is the code to decode in, or nil to let Whisper detect it. Forcing "en" on other speech translates it or
    /// returns nothing.
    static func decodingOptions(promptTokens: [Int]?, language: String? = "en") -> DecodingOptions {
        DecodingOptions(
            verbose: false, task: .transcribe, language: language, detectLanguage: language == nil,
            wordTimestamps: true, maxInitialTimestamp: nil, promptTokens: promptTokens, firstTokenLogProbThreshold: -1.5
        )
    }

    static func transcriptionLanguage(variant: String, request: DictationLanguageRequest, detectedCode: String?) -> DictationLanguage? {
        if variant == smallEnVariant { return .english }
        if let resolved = request.resolved { return resolved }
        guard let detectedCode, let detected = DictationLanguage(code: detectedCode), request.possibleLanguages.contains(detected) else { return nil }
        return detected
    }

    public func transcribe(samples: [Float]) async throws -> Transcription {
        try await transcribe(samples: samples, language: .english)
    }

    /// The English-only variant always decodes in English. The multilingual one uses the resolved language, or detects it.
    static func decodingLanguage(variant: String, request: DictationLanguageRequest) -> String? {
        variant.hasSuffix(".en") ? "en" : request.whisperLanguage
    }

    /// The codes Whisper's detection may pick from for this take. Empty when the language is already decided.
    static func detectionCandidates(variant: String, request: DictationLanguageRequest) -> [String] {
        decodingLanguage(variant: variant, request: request) == nil ? request.possibleLanguages.map(\.code) : []
    }

    /// Whisper invents lines on quiet stretches, so segments whose audio is silent are left out. A result that keeps every
    /// segment keeps its own text and words. Otherwise both are built again from the kept segments' tokens, the text the way
    /// WhisperKit builds it.
    static func heard(
        _ results: [TranscriptionResult], samples: [Float], firstSpecialToken: Int, decode: ([Int]) -> String
    ) -> (text: String, words: [WordTiming]) {
        var silent = SilentSpans.silent(
            results.flatMap(\.segments).map { (start: Double($0.start), end: Double($0.end)) }, in: samples
        )[...]
        var texts: [String] = []
        var words: [WordTiming] = []
        for result in results {
            let dropped = silent.prefix(result.segments.count)
            silent = silent.dropFirst(result.segments.count)
            let spoken: [SpokenWord] = result.segments.flatMap { $0.words ?? [] }.map {
                let timing = WordTiming(
                    word: $0.word.trimmingCharacters(in: .whitespaces),
                    start: Double($0.start), end: Double($0.end), confidence: $0.probability
                )
                return (timing, $0.tokens)
            }
            guard dropped.contains(true) else {
                texts.append(result.text)
                words += spoken.map(\.timing)
                continue
            }
            let tokens = zip(result.segments, dropped).flatMap { segment, dropped in
                segment.tokens.filter { $0 < firstSpecialToken }.map { (id: $0, kept: !dropped) }
            }
            let kept = tokens.filter(\.kept).map(\.id)
            let text = cleaned(decode(kept))
            if !text.isEmpty { texts.append(text) }
            words += keptWords(spoken, tokens: tokens, decode: decode)
        }
        return (texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines), words)
    }

    /// Text decoded from only some of a result's tokens: without the U+FFFD left by a character split at a dropped boundary,
    /// and without the double space a removed piece can leave.
    private static func cleaned(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FFFD}", with: "").split(separator: " ").joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    private typealias SpokenWord = (timing: WordTiming, tokens: [Int])

    /// `words` cut down to the kept tokens. A segment's `words` can't be used for this: WhisperKit merges punctuation into the
    /// word beside it across segments, then deals whole words out by token count, so a segment can hold its neighbor's word.
    private static func keptWords(_ words: [SpokenWord], tokens: [(id: Int, kept: Bool)], decode: ([Int]) -> String) -> [WordTiming] {
        let wordTokens = words.flatMap(\.tokens)
        // Pairs each word token with the same token in the segments, which say whether it was kept.
        var unmatchedSegment = Set<Int>()
        var unmatchedWord = Set<Int>()
        for change in wordTokens.difference(from: tokens.map(\.id)) {
            switch change {
            case let .remove(offset, _, _): unmatchedSegment.insert(offset)
            case let .insert(offset, _, _): unmatchedWord.insert(offset)
            }
        }
        var next = 0
        let kept = wordTokens.indices.map { index in
            if unmatchedWord.contains(index) { return false }
            while unmatchedSegment.contains(next) { next += 1 }
            defer { next += 1 }
            return tokens[next].kept
        }
        var offset = 0
        return words.compactMap { word in
            let own = zip(word.tokens, kept[offset..<offset + word.tokens.count]).filter(\.1).map(\.0)
            offset += word.tokens.count
            guard !own.isEmpty else { return nil }
            var timing = word.timing
            timing.word = cleaned(own.count == word.tokens.count ? timing.word : decode(own))
            return timing.word.isEmpty ? nil : timing
        }
    }

    public func transcribe(samples: [Float], language request: DictationLanguageRequest) async throws -> Transcription {
        guard let kit else { throw EngineError.notPrepared(id: id) }
        var tokens: [Int]?
        if request.allowsVocabularyBoost, let tokenizer = kit.tokenizer {
            tokens = Self.promptTokens(
                for: bias, encode: { tokenizer.encode(text: $0) }, firstSpecialToken: tokenizer.specialTokens.specialTokenBegin
            )
        }
        let options = Self.decodingOptions(promptTokens: tokens, language: Self.decodingLanguage(variant: variant, request: request))
        let clock = ContinuousClock()
        let start = clock.now
        let results = try await CandidateTextDecoder.$candidates.withValue(Self.detectionCandidates(variant: variant, request: request)) {
            try await kit.transcribe(audioArray: samples, decodeOptions: options)
        }
        let elapsed = (clock.now - start).seconds
        let heard = Self.heard(
            results, samples: samples, firstSpecialToken: kit.tokenizer?.specialTokens.specialTokenBegin ?? .max,
            decode: { kit.tokenizer?.decode(tokens: $0) ?? "" }
        )
        return Transcription(
            text: heard.text,
            words: heard.words,
            confidence: nil,
            processingSeconds: elapsed,
            engineID: id,
            modelRevision: "\(Self.modelRepo)/openai_whisper-\(variant)",
            language: Self.transcriptionLanguage(variant: variant, request: request, detectedCode: results.first?.language)
        )
    }
}
