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
    enum State: Equatable { case idle, preparing, transcribing, cancelling, finished, empty, cancelled, failed }
    private(set) var state = State.idle
    private(set) var text = ""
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
    var wordCount: Int { TextMetrics.wordCount(text) }
    var isBusy: Bool { state == .preparing || state == .transcribing || state == .cancelling }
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

    private struct Kept {
        let text: String, words: [WordTiming], filename: String, source: URL?, fileSize: Int64?, duration: Double?
    }

    init(
        makeJob: @escaping @MainActor () throws -> AudioFileTranscription,
        canBegin: @escaping @MainActor () -> Bool = { true },
        activityChanged: @escaping @MainActor () -> Void = {},
        copy: @escaping @MainActor (String) -> Void
    ) {
        self.makeJob = makeJob
        self.canBegin = canBegin
        self.activityChanged = activityChanged
        copyText = copy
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
            self.job = job
            previous = hasResult ? Kept(text: text, words: words, filename: filename, source: self.source, fileSize: fileSize, duration: duration) : nil
            self.source = source
            filename = source.lastPathComponent
            fileSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            duration = nil
            failedFilename = nil
            text = ""
            words = []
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
                    let result = try await job.run(source) { [weak self] in await self?.decoded() }
                    try Task.checkCancellation()
                    self.duration = result.durationSeconds
                    self.previous = nil
                    if result.transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.state = .empty
                    } else {
                        self.text = result.transcription.text
                        self.words = result.transcription.words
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
        words = kept.words
        filename = kept.filename
        source = kept.source
        fileSize = kept.fileSize
        duration = kept.duration
    }

    private func decoded() {
        if state == .preparing { state = .transcribing }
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
            case .srt: SubtitleFormatter.srt(words: words)
            case .webVTT: SubtitleFormatter.vtt(words: words)
            }
        try Data(output.utf8).write(to: destination, options: .atomic)
    }
}
