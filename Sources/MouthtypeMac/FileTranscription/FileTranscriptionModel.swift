import Foundation
import MouthtypeCore
import Observation

/// What the save panel can write. Subtitle formats need word timings.
enum TranscriptFormat: CaseIterable {
    case text, srt, webVTT
    var title: String {
        switch self {
        case .text: "Text"
        case .srt: "SRT"
        case .webVTT: "WebVTT"
        }
    }
    var fileExtension: String {
        switch self {
        case .text: "txt"
        case .srt: "srt"
        case .webVTT: "vtt"
        }
    }
}

@MainActor @Observable
final class FileTranscriptionModel {
    enum State: Equatable { case idle, preparing, downloadingSpeakerModel, transcribing, identifyingSpeakers, cancelling, finished, empty, cancelled, failed }
    private(set) var state = State.idle
    /// What the text view, Copy and the Text export carry. With speakers identified it is the labeled transcript.
    private(set) var text = ""
    /// The transcript with no speaker labels, which is what the word count measures.
    private(set) var plainText = ""
    /// The words grouped by speaker, for the subtitle exports. Empty when speakers weren't identified.
    private(set) var speakerTurns: [SpeakerTurn] = []
    /// Why a run that asked for speakers shows the plain transcript.
    private(set) var speakerNotice: String?
    /// How far the one-time speaker model download has got, while `state` is `.downloadingSpeakerModel`.
    private(set) var speakerModelProgress: ModelDownloadProgress?
    /// The "Identify speakers" checkbox. It is remembered and read when a file starts.
    private(set) var identifySpeakers: Bool
    /// Word timings behind `text`, in seconds from the start of the file. Empty when the engine gave none.
    private(set) var words: [WordTiming] = []
    private(set) var filename = ""
    private(set) var errorMessage: String?
    /// The file behind the shown result, for the window's file row. Size is known from the moment a file is chosen;
    /// duration only once it has been decoded and transcribed.
    private(set) var fileSize: Int64?
    private(set) var duration: Double?
    /// The file a failed attempt was for, which can differ from `filename` when the previous result was kept.
    private(set) var failedFilename: String?
    var wordCount: Int { TextMetrics.wordCount(plainText) }
    var isBusy: Bool {
        switch state {
        case .preparing, .downloadingSpeakerModel, .transcribing, .identifyingSpeakers, .cancelling: true
        case .idle, .finished, .empty, .cancelled, .failed: false
        }
    }
    var hasResult: Bool { !text.isEmpty }
    var hasWords: Bool { hasResult && !words.isEmpty }
    @ObservationIgnored private var source: URL?
    @ObservationIgnored private var previous: Kept?
    @ObservationIgnored private var job: AudioFileTranscription?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let makeJob: @MainActor () throws -> AudioFileTranscription
    @ObservationIgnored private let canBegin: @MainActor () -> Bool
    @ObservationIgnored private let activityChanged: @MainActor () -> Void
    @ObservationIgnored private let copyText: @MainActor (String) -> Void
    @ObservationIgnored private let makeSpeakerDiarizer: @MainActor () -> (any SpeakerDiarizing)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var speakerModelSettled = false

    static let identifySpeakersKey = "fileTranscriptionIdentifySpeakers"

    private struct Kept {
        let text: String, plainText: String, words: [WordTiming], speakerTurns: [SpeakerTurn], speakerNotice: String?
        let filename: String, source: URL?, fileSize: Int64?, duration: Double?
    }

    init(
        makeJob: @escaping @MainActor () throws -> AudioFileTranscription,
        canBegin: @escaping @MainActor () -> Bool = { true },
        activityChanged: @escaping @MainActor () -> Void = {},
        makeSpeakerDiarizer: @escaping @MainActor () -> (any SpeakerDiarizing)? = { nil },
        defaults: UserDefaults = .standard,
        copy: @escaping @MainActor (String) -> Void
    ) {
        self.makeJob = makeJob
        self.canBegin = canBegin
        self.activityChanged = activityChanged
        self.makeSpeakerDiarizer = makeSpeakerDiarizer
        self.defaults = defaults
        identifySpeakers = defaults.bool(forKey: Self.identifySpeakersKey)
        copyText = copy
    }

    func setIdentifySpeakers(_ value: Bool) {
        guard !isBusy else { return }
        identifySpeakers = value
        defaults.set(value, forKey: Self.identifySpeakersKey)
    }

    func start(_ source: URL) {
        guard !isBusy else { return }
        guard canBegin() else {
            state = .failed
            failedFilename = source.lastPathComponent
            errorMessage = "Finish dictation, recovery or updating before transcribing a file."
            return
        }
        do {
            let job = try makeJob()
            let diarizer = identifySpeakers ? makeSpeakerDiarizer() : nil
            self.job = job
            previous =
                hasResult
                ? Kept(
                    text: text, plainText: plainText, words: words, speakerTurns: speakerTurns, speakerNotice: speakerNotice, filename: filename,
                    source: self.source, fileSize: fileSize, duration: duration) : nil
            self.source = source
            filename = source.lastPathComponent
            fileSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            duration = nil
            failedFilename = nil
            text = ""
            plainText = ""
            words = []
            speakerTurns = []
            speakerNotice = nil
            speakerModelProgress = nil
            speakerModelSettled = false
            errorMessage = nil
            state = .preparing
            activityChanged()
            task = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.job = nil
                    self.task = nil
                    self.activityChanged()
                }
                do {
                    let result = try await job.run(
                        source, speakers: diarizer, didDecode: { [weak self] in await self?.decoded() },
                        stage: { [weak self] stage in await self?.apply(stage) })
                    try Task.checkCancellation()
                    self.duration = result.durationSeconds
                    self.previous = nil
                    if result.transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.state = .empty
                    } else {
                        self.plainText = result.transcription.text
                        self.text = result.speakerTurns.isEmpty ? result.transcription.text : SpeakerLabeling.text(result.speakerTurns)
                        self.words = result.transcription.words
                        self.speakerTurns = result.speakerTurns
                        self.speakerNotice = result.speakerNotice
                        self.state = .finished
                    }
                } catch is CancellationError {
                    self.restorePrevious(markingFailure: false)
                    self.state = .cancelled
                } catch {
                    self.restorePrevious()
                    self.state = .failed
                    self.errorMessage = (error as? AudioFileError)?.localizedDescription ?? "Transcription failed. Your original file is unchanged."
                }
            }
        } catch {
            state = .failed
            failedFilename = source.lastPathComponent
            errorMessage = (error as? AudioFileError)?.localizedDescription ?? "The speech model is not ready. Try again when it has loaded."
        }
    }

    /// Handles files dropped on the window. Takes the first one, ignores the drop while a run is going, and reports a
    /// file the decoder doesn't read the same way the decoder would.
    @discardableResult
    func drop(_ urls: [URL]) -> Bool {
        guard !isBusy, let first = urls.first else { return false }
        let isFolder = (try? first.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == false
        guard first.isFileURL, !isFolder, MacAudioFileDecoder.extensions.contains(first.pathExtension.lowercased()) else {
            state = .failed
            failedFilename = first.lastPathComponent
            errorMessage = AudioFileError.unsupportedFormat.localizedDescription
            return false
        }
        start(first)
        return true
    }

    /// A failed or cancelled import keeps the transcript that was on screen before it.
    private func restorePrevious(markingFailure: Bool = true) {
        if markingFailure { failedFilename = filename }
        guard let kept = previous else { return }
        previous = nil
        text = kept.text
        plainText = kept.plainText
        words = kept.words
        speakerTurns = kept.speakerTurns
        speakerNotice = kept.speakerNotice
        filename = kept.filename
        source = kept.source
        fileSize = kept.fileSize
        duration = kept.duration
    }

    private func decoded() {
        if state == .preparing || state == .downloadingSpeakerModel { state = .transcribing }
    }

    /// Stage reports from the job arrive as unordered tasks, so each only counts while the run is still in the step it
    /// belongs to, and a download bar never moves back.
    private func apply(_ stage: AudioFileStage) {
        switch stage {
        case let .downloadingSpeakerModel(progress):
            guard !speakerModelSettled, state == .preparing || state == .downloadingSpeakerModel, progress.fraction >= (speakerModelProgress?.fraction ?? 0) else { return }
            state = .downloadingSpeakerModel
            speakerModelProgress = progress
        case .preparingSpeakerModel:
            speakerModelSettled = true
            if state == .downloadingSpeakerModel { state = .preparing }
        case .identifyingSpeakers:
            if state == .transcribing { state = .identifyingSpeakers }
        }
    }

    func cancel() {
        guard isBusy else { return }
        state = .cancelling
        task?.cancel()
    }

    func copy() {
        guard !isBusy, hasResult else { return }
        copyText(text)
    }

    func save(to destination: URL, as format: TranscriptFormat = .text) throws {
        guard !isBusy else { throw AudioFileError.busy }
        guard hasResult else { throw AudioFileError.empty }
        if format != .text, words.isEmpty { throw AudioFileError.noWordTimings }
        guard let source, destination.standardizedFileURL.resolvingSymlinksInPath() != source.standardizedFileURL.resolvingSymlinksInPath() else {
            throw AudioFileError.cannotReplaceSource
        }
        let output =
            switch format {
            case .text: text
            case .srt: speakerTurns.isEmpty ? SubtitleFormatter.srt(words: words) : SubtitleFormatter.srt(turns: speakerTurns)
            case .webVTT: speakerTurns.isEmpty ? SubtitleFormatter.vtt(words: words) : SubtitleFormatter.vtt(turns: speakerTurns)
            }
        try Data(output.utf8).write(to: destination, options: .atomic)
    }
}
