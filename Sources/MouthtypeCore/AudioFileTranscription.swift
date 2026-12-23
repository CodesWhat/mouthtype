import Foundation

public struct AudioFileLimits: Sendable {
    public static let standard = AudioFileLimits()
    public let maximumSeconds = 600.0
    public let maximumSamples = 9_601_024
    public let maximumSourceBytes = 512 * 1024 * 1024
    public init() {}
}

public enum AudioFileError: Error, Equatable {
    case busy, empty, unsupportedFormat, tooLong, tooLarge, invalidAudio, cannotReplaceSource, noWordTimings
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

    init(transcription: Transcription, durationSeconds: Double, speakerTurns: [SpeakerTurn] = [], speakerNotice: String? = nil) {
        self.transcription = transcription
        self.durationSeconds = durationSeconds
        self.speakerTurns = speakerTurns
        self.speakerNotice = speakerNotice
    }
}

public actor AudioFileTranscription {
    private let decoder: any AudioFileDecoding
    private let engine: any Transcriber
    private let beforeTranscribing: @Sendable () async throws -> Void
    private let language: @Sendable () -> DictationLanguageRequest
    private var current: Task<AudioFileTranscript, Error>?
    /// `beforeTranscribing` runs right before the engine hears the audio, so an import sets its own recognition bias
    /// (the saved words only) instead of inheriting whatever the last dictation left on the shared engine.
    public init(
        decoder: any AudioFileDecoding, engine: any Transcriber, beforeTranscribing: @escaping @Sendable () async throws -> Void = {},
        language: @escaping @Sendable () -> DictationLanguageRequest = { .english }
    ) {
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
        let task = Task {
            let limits = AudioFileLimits.standard
            let audio = try await decoder.decode(url, limits: limits)
            try Task.checkCancellation()
            guard audio.durationSeconds.isFinite, audio.durationSeconds > 0 else { throw AudioFileError.invalidAudio }
            guard audio.durationSeconds <= limits.maximumSeconds, audio.samples.count <= limits.maximumSamples else { throw AudioFileError.tooLong }
            guard !audio.samples.isEmpty else { throw AudioFileError.empty }
            guard audio.samples.allSatisfy(\.isFinite) else { throw AudioFileError.invalidAudio }
            var notice: String?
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
                    notice = "The speaker model couldn't be downloaded, so this is the plain transcript. Check your connection and try again."
                }
            }
            await didDecode()
            try Task.checkCancellation()
            try await beforeTranscribing()
            try Task.checkCancellation()
            let transcription = try await engine.transcribe(samples: audio.samples, language: language)
            try Task.checkCancellation()
            guard let diarizer else {
                return AudioFileTranscript(transcription: transcription, durationSeconds: audio.durationSeconds, speakerNotice: notice)
            }
            guard SpeakerLabeling.words(transcription.words, cover: transcription.text) else {
                let reason =
                    transcription.words.isEmpty
                    ? "This engine gave no word timings, so speakers can't be labeled."
                    : "This engine's word timings don't match the transcript, so speakers can't be labeled."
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
                return AudioFileTranscript(transcription: transcription, durationSeconds: audio.durationSeconds, speakerNotice: reason)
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
        case .unsupportedFormat: "Choose a WAV, AIFF, M4A, MP3, CAF or FLAC audio file."
        case .tooLong: "Choose an audio file no longer than 10 minutes."
        case .tooLarge: "Choose an audio file no larger than 512 MB."
        case .invalidAudio: "The audio file could not be read. Your original is unchanged."
        case .noWordTimings: "This transcript has no word timings, so it can only be saved as text."
        case .cannotReplaceSource: "Choose a different name. The original audio file is preserved."
        }
    }
}
