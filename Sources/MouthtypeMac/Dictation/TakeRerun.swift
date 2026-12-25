import Foundation
import MouthtypeCore

struct TakeRerunOptions: Equatable, Sendable {
    var tone: StylePreset
    var level: CleanupLevel
    var language: DictationLanguageRequest
    var modelID: String

    var supportsSelectedModel: Bool {
        switch modelID {
        case WhisperEngine.turboID:
            true
        case "whisper-small-en", "parakeet-tdt-v2":
            language.possibleLanguages.allSatisfy { $0 == .english }
        case "parakeet-tdt-v3":
            !language.possibleLanguages.contains(where: \.requiresWhisper)
        default:
            false
        }
    }
}

enum TakeRerunError: LocalizedError, Equatable {
    case missingAudio, unsupportedModel, noSpeech, cleanupUnavailable

    var errorDescription: String? {
        switch self {
        case .missingAudio: "This take no longer has saved audio."
        case .unsupportedModel: "Choose a speech model that supports the selected language."
        case .noSpeech: "No speech was found in this take."
        case .cleanupUnavailable: "That cleanup model isn’t ready. Select its level under Style, Cleanup tab, and download it, or choose Basic here."
        }
    }
}

extension DictationPipeline {
    func rerun(
        _ item: RecoverableDictation, options: TakeRerunOptions,
        makeEngine: @Sendable (String) throws -> any Transcriber = { try EngineCatalog.make(id: $0) }
    ) async throws -> String {
        try Task.checkCancellation()
        guard options.supportsSelectedModel else { throw TakeRerunError.unsupportedModel }
        let url = item.audioURL
        let read = Task.detached(priority: .userInitiated) {
            do {
                try Task.checkCancellation()
                return try AudioArchive.read(contentsOf: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw TakeRerunError.missingAudio
            }
        }
        let samples = try await withTaskCancellationHandler {
            try await read.value
        } onCancel: {
            read.cancel()
        }
        try Task.checkCancellation()
        guard let voiced = SilenceTrimmer.voicedRange(samples) else { throw TakeRerunError.noSpeech }
        let voicedMs = AudioFeatures.compute(samples: samples, sampleRate: AudioArchive.sampleRate).voicedMs
        let trimmed = SilenceTrimmer.trim(samples, to: voiced)
        let inputs = cleanupInputs(style: options.tone.options, level: options.level)
        if options.level.needsModel, smart == nil { throw TakeRerunError.cleanupUnavailable }

        let selected = try makeEngine(options.modelID)
        try await selected.prepare()
        try Task.checkCancellation()
        if options.language.allowsVocabularyBoost,
            let biasing = selected as? any VocabularyBiasing
        {
            await biasing.setVocabularyBias(VocabularyBoostSetting.bias(enabled: boostSavedWords(), rules: inputs.dictionary))
        }
        try Task.checkCancellation()
        var transcription = try await selected.transcribe(samples: trimmed.samples, language: options.language)
        try Task.checkCancellation()
        let language = languageResolver.resolve(options.language, text: transcription.text, engine: transcription.language)
        let head = trimmed.headTrimmedMs / 1_000
        for index in transcription.words.indices {
            transcription.words[index].start += head
            transcription.words[index].end += head
        }
        let guarded = TranscriptGuard(language: language).apply(transcription, voicedMs: voicedMs, clean: inputs.settings.enabled)
        guard !guarded.isEmpty else { throw TakeRerunError.noSpeech }
        let transcribed = TranscribedDictation(
            text: guarded.text, rawText: transcription.text, asrDoneMs: 0, words: transcription.words,
            guardEdits: guarded.edits, language: language
        )
        let cleaned = await clean(transcribed, inputs: inputs, context: nil, clipboard: nil)
        try Task.checkCancellation()
        if cleaned.cleanup.outcome == "model-not-ready" { throw TakeRerunError.cleanupUnavailable }
        guard !cleaned.text.isEmpty else { throw TakeRerunError.noSpeech }
        return cleaned.text
    }
}
