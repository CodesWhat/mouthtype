import Foundation

/// The file types the Mac app reads. The open panel, drop, the decoder (and with it the command line and MCP) and the
/// messages all take them from here.
public enum AudioFileTypes {
    public static let extensions = ["wav", "wave", "aif", "aiff", "m4a", "mp3", "caf", "flac", "ogg", "opus", "mp4", "m4v", "mov"]
    public static let names = "WAV, AIFF, M4A, MP3, CAF, FLAC, Ogg Opus, MP4, M4V or MOV"
}

public struct AudioFileLimits: Sendable {
    public static let standard = AudioFileLimits()
    /// The standard limits as the window words them.
    public static let standardSummary = "up to 2 hours and 4 GB"
    public let maximumSeconds: Double
    public let maximumSamples: Int
    /// Generous, because the size of a video says little about its audio.
    public let maximumSourceBytes: Int
    public init(maximumSeconds: Double = 7_200, maximumSamples: Int = 115_201_024, maximumSourceBytes: Int = 4 * 1024 * 1024 * 1024) {
        self.maximumSeconds = maximumSeconds
        self.maximumSamples = maximumSamples
        self.maximumSourceBytes = maximumSourceBytes
    }
}

public enum AudioFileError: Error, Equatable {
    case busy, empty, unsupportedFormat, videoWithoutAudio, tooLong, tooLarge, invalidAudio, cannotReplaceSource, noWordTimings
}

public struct DecodedAudioFile: Sendable {
    public let samples: [Float]  // 16 kHz mono, matching Transcriber input.
    public let durationSeconds: Double
    public init(samples: [Float], durationSeconds: Double) {
        self.samples = samples
        self.durationSeconds = durationSeconds
    }
}

public protocol AudioFileDecoding: Sendable {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile
}

/// Steps of a run the window shows beyond decoding and transcribing. Only runs that identify speakers report them.
public enum AudioFileStage: Sendable, Equatable {
    case downloadingSpeakerModel(ModelDownloadProgress)
    /// The speaker model is on disk and loading.
    case preparingSpeakerModel
    case identifyingSpeakers
}

public struct AudioFileTranscript: Sendable {
    public let transcription: Transcription
    public let durationSeconds: Double
    /// The words grouped by speaker. Empty unless speakers were asked for and found.
    public let speakerTurns: [SpeakerTurn]
    /// Why a run that asked for speakers has none. The transcript is still the plain one.
    public let speakerNotice: String?
    /// The speaker model or the speaker pass failed, so running the file again can still label it.
    public let speakerStepFailed: Bool

    init(
        transcription: Transcription, durationSeconds: Double, speakerTurns: [SpeakerTurn] = [], speakerNotice: String? = nil,
        speakerStepFailed: Bool = false
    ) {
        self.transcription = transcription
        self.durationSeconds = durationSeconds
        self.speakerTurns = speakerTurns
        self.speakerNotice = speakerNotice
        self.speakerStepFailed = speakerStepFailed
    }
}

public actor AudioFileTranscription {
    private let decoder: any AudioFileDecoding
    private let engine: any Transcriber
    private let beforeTranscribing: @Sendable () async throws -> Void
    private let language: @Sendable () -> DictationLanguageRequest
    private let limits: AudioFileLimits
    private var current: Task<AudioFileTranscript, Error>?
    /// `beforeTranscribing` runs right before the engine hears the audio, so an import sets its own recognition bias
    /// (the saved words only) instead of inheriting whatever the last dictation left on the shared engine.
    public init(
        decoder: any AudioFileDecoding, engine: any Transcriber, beforeTranscribing: @escaping @Sendable () async throws -> Void = {},
        language: @escaping @Sendable () -> DictationLanguageRequest = { .english }, limits: AudioFileLimits = .standard
    ) {
        self.limits = limits
        self.decoder = decoder
        self.engine = engine
        self.beforeTranscribing = beforeTranscribing
        self.language = language
    }
    /// With `speakers`, the speaker model is made ready after decoding and the words are matched to speakers after
    /// transcribing. A speaker step that fails leaves the plain transcript and a notice. Only cancellation stops the run.
    public func run(
        _ url: URL, speakers: (any SpeakerDiarizing)? = nil, didDecode: @escaping @Sendable () async -> Void = {},
        stage: @escaping @Sendable (AudioFileStage) async -> Void = { _ in }
    ) async throws -> AudioFileTranscript {
        guard current == nil else { throw AudioFileError.busy }
        try Task.checkCancellation()
        let decoder = decoder
        let language = language()
        let engine = engine
        let beforeTranscribing = beforeTranscribing
        let limits = limits
        let task = Task {
            let audio = try await decoder.decode(url, limits: limits)
            try Task.checkCancellation()
            guard audio.durationSeconds.isFinite, audio.durationSeconds > 0 else { throw AudioFileError.invalidAudio }
            guard audio.durationSeconds <= limits.maximumSeconds, audio.samples.count <= limits.maximumSamples else { throw AudioFileError.tooLong }
            guard !audio.samples.isEmpty else { throw AudioFileError.empty }
            guard audio.samples.allSatisfy(\.isFinite) else { throw AudioFileError.invalidAudio }
            var notice: String?
            var prepareFailed = false
            var diarizer = speakers
            if let ready = speakers {
                do {
                    try await ready.prepare { preparation in
                        switch preparation {
                        case let .progress(progress): await stage(.downloadingSpeakerModel(progress))
                        case let .downloading(fraction): await stage(.downloadingSpeakerModel(ModelDownloadProgress(fraction: fraction)))
                        case .cached, .compiling, .loadingModel: await stage(.preparingSpeakerModel)
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    diarizer = nil
                    prepareFailed = true
                    notice = "The speaker model couldn't be downloaded, so this is the plain transcript. Check your connection and try again."
                }
            }
            await didDecode()
            try Task.checkCancellation()
            try await beforeTranscribing()
            try Task.checkCancellation()
            let transcription = try await VocabularyBooster.$rescoringFile.withValue(true) {
                try await engine.transcribe(samples: audio.samples, language: language)
            }
            try Task.checkCancellation()
            // Without word timings that cover the text there is nothing to label, however often it runs.
            let labelable = SpeakerLabeling.words(transcription.words, cover: transcription.text)
            let reason =
                transcription.words.isEmpty
                ? "This engine gave no word timings, so speakers can't be labeled."
                : "This engine's word timings don't match the transcript, so speakers can't be labeled."
            guard let diarizer else {
                return AudioFileTranscript(
                    transcription: transcription, durationSeconds: audio.durationSeconds,
                    speakerNotice: prepareFailed && !labelable ? reason : notice, speakerStepFailed: prepareFailed && labelable)
            }
            guard labelable else {
                return AudioFileTranscript(transcription: transcription, durationSeconds: audio.durationSeconds, speakerNotice: reason)
            }
            await stage(.identifyingSpeakers)
            do {
                let spans = try await diarizer.spans(in: audio.samples)
                try Task.checkCancellation()
                let turns = SpeakerLabeling.turns(words: transcription.words, spans: spans)
                let reason = turns.isEmpty ? "No separate speakers were found, so this is the plain transcript." : nil
                return AudioFileTranscript(transcription: transcription, durationSeconds: audio.durationSeconds, speakerTurns: turns, speakerNotice: reason)
            } catch {
                try Task.checkCancellation()
                let reason = "Speakers couldn't be identified, so this is the plain transcript."
                return AudioFileTranscript(
                    transcription: transcription, durationSeconds: audio.durationSeconds, speakerNotice: reason, speakerStepFailed: true)
            }
        }
        current = task
        defer { if current == task { current = nil } }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
    public func cancel() { current?.cancel() }
}

extension AudioFileError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .busy: "Finish or cancel the current task first."
        case .empty: "The file contains no audio."
        case .unsupportedFormat: "Choose a \(AudioFileTypes.names) file."
        case .videoWithoutAudio: "This video has no audio."
        case .tooLong: "Choose a file no longer than 2 hours."
        case .tooLarge: "Choose a file no larger than 4 GB."
        case .invalidAudio: "The file could not be read. Your original is unchanged."
        case .noWordTimings: "This transcript has no word timings, so it can only be saved as text."
        case .cannotReplaceSource: "Choose a different name. The original file is preserved."
        }
    }
}
