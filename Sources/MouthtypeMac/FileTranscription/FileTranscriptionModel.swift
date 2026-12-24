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

/// One file in the Transcribe Audio File window: its run and what came of it. `FileTranscriptionQueue` makes these and is
/// the only thing that starts them.
@MainActor @Observable
final class FileTranscriptionModel {
    /// `idle` is a file waiting for its turn.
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
    /// Word timings behind `text`, in seconds from the start of the file. Empty when the engine gave none.
    private(set) var words: [WordTiming] = []
    private(set) var errorMessage: String?
    /// The "Identify speakers" setting of the last run that completed. Nil until one has.
    private(set) var completedWithSpeakers: Bool?
    /// Size is known from the moment a file is added; duration only once it has been decoded and transcribed.
    let fileSize: Int64?
    private(set) var duration: Double?
    let filename: String
    var wordCount: Int { TextMetrics.wordCount(plainText) }
    var isBusy: Bool {
        switch state {
        case .preparing, .downloadingSpeakerModel, .transcribing, .identifyingSpeakers, .cancelling: true
        case .idle, .finished, .empty, .cancelled, .failed: false
        }
    }
    var hasResult: Bool { !text.isEmpty }
    var hasWords: Bool { hasResult && !words.isEmpty }
    /// The status as the list, the file card and VoiceOver word it.
    var statusText: String {
        switch state {
        case .idle: "Waiting"
        case .preparing: "Preparing\u{2026}"
        case .downloadingSpeakerModel: "Downloading speaker model\u{2026}"
        case .transcribing: "Transcribing\u{2026}"
        case .identifyingSpeakers: "Identifying speakers\u{2026}"
        case .cancelling: "Cancelling\u{2026}"
        case .finished: "Transcript ready"
        case .empty: "No speech found"
        case .cancelled: "Cancelled"
        case .failed: "Failed"
        }
    }
    @ObservationIgnored private let source: URL
    @ObservationIgnored private var job: AudioFileTranscription?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let makeJob: @MainActor () throws -> AudioFileTranscription
    @ObservationIgnored private let copyText: @MainActor (String) -> Void
    @ObservationIgnored private let makeSpeakerDiarizer: @MainActor () -> (any SpeakerDiarizing)?
    @ObservationIgnored private var speakerModelSettled = false

    init(
        source: URL, makeJob: @escaping @MainActor () throws -> AudioFileTranscription,
        makeSpeakerDiarizer: @escaping @MainActor () -> (any SpeakerDiarizing)?, copy: @escaping @MainActor (String) -> Void
    ) {
        self.source = source
        filename = source.lastPathComponent
        fileSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        self.makeJob = makeJob
        self.makeSpeakerDiarizer = makeSpeakerDiarizer
        copyText = copy
    }

    /// Starts the run of a waiting file. `finished` is called once the run has settled, however it ended, on the same turn
    /// as the final state so the next file can start with no idle moment in between. Returns false, without calling it,
    /// and leaves the file waiting when the run couldn't be set up. An earlier transcript stays until a run completes.
    func start(identifySpeakers: Bool, finished: @escaping @MainActor () -> Void) -> Bool {
        guard state == .idle, let job = try? makeJob() else { return false }
        let diarizer = identifySpeakers ? makeSpeakerDiarizer() : nil
        self.job = job
        speakerModelProgress = nil
        speakerModelSettled = false
        state = .preparing
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.job = nil
                self.task = nil
                finished()
            }
            do {
                let source = self.source
                let result = try await job.run(
                    source, speakers: diarizer, didDecode: { [weak self] in await self?.decoded() },
                    stage: { [weak self] stage in await self?.apply(stage) })
                try Task.checkCancellation()
                self.duration = result.durationSeconds
                let speechless = result.transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                self.plainText = speechless ? "" : result.transcription.text
                self.text = result.speakerTurns.isEmpty || speechless ? self.plainText : SpeakerLabeling.text(result.speakerTurns)
                self.words = speechless ? [] : result.transcription.words
                self.speakerTurns = speechless ? [] : result.speakerTurns
                self.speakerNotice = speechless ? nil : result.speakerNotice
                self.completedWithSpeakers = identifySpeakers
                self.state = speechless ? .empty : .finished
            } catch is CancellationError {
                self.state = .cancelled
            } catch {
                self.state = .failed
                self.errorMessage = (error as? AudioFileError)?.localizedDescription ?? "Transcription failed. Your original file is unchanged."
            }
        }
        return true
    }

    /// Reports a file the decoder doesn't read the same way the decoder would.
    func reject() {
        guard state == .idle else { return }
        state = .failed
        errorMessage = AudioFileError.unsupportedFormat.localizedDescription
    }

    /// Puts a settled file back to waiting, keeping any transcript it has.
    func requeue() {
        guard !isBusy else { return }
        state = .idle
        errorMessage = nil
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
        let output = try export(as: format)
        guard destination.standardizedFileURL.resolvingSymlinksInPath() != source.standardizedFileURL.resolvingSymlinksInPath() else {
            throw AudioFileError.cannotReplaceSource
        }
        try Data(output.utf8).write(to: destination, options: .atomic)
    }

    /// What a saved file of `format` holds.
    func export(as format: TranscriptFormat) throws -> String {
        guard hasResult else { throw AudioFileError.empty }
        if format != .text, words.isEmpty { throw AudioFileError.noWordTimings }
        return switch format {
        case .text: text
        case .srt: speakerTurns.isEmpty ? SubtitleFormatter.srt(words: words) : SubtitleFormatter.srt(turns: speakerTurns)
        case .webVTT: speakerTurns.isEmpty ? SubtitleFormatter.vtt(words: words) : SubtitleFormatter.vtt(turns: speakerTurns)
        }
    }
}
