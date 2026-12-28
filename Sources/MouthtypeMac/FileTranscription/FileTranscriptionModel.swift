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
    /// True from a run that completed with text, or a speaker rename, until that text has been copied or saved.
    private(set) var isUnsaved = false
    /// Counts the completed runs and speaker renames, so saving an older snapshot doesn't settle a newer transcript.
    private(set) var revision = 0
    /// The "Identify speakers" setting of the last run that completed. Nil until one has.
    private(set) var completedWithSpeakers: Bool?
    /// The last completed run asked for speakers and lost them to a failure that another run can fix.
    private(set) var speakerStepFailed = false
    /// Size is known from the moment a file is added; duration only once it has been decoded and transcribed.
    private(set) var fileSize: Int64?
    private(set) var duration: Double?
    let filename: String
    var wordCount: Int { TextMetrics.spokenWordCount(plainText) }
    var isBusy: Bool {
        switch state {
        case .preparing, .downloadingSpeakerModel, .transcribing, .identifyingSpeakers, .cancelling: true
        case .idle, .finished, .empty, .cancelled, .failed: false
        }
    }
    var hasResult: Bool { !text.isEmpty }
    var hasWords: Bool { hasResult && !words.isEmpty }
    /// True when the file's size or date differ from what the last run started on. One that can't be read hasn't changed.
    var changedOnDisk: Bool {
        guard let started else { return false }
        let now = Stamp(source)
        return Stamp.differs(started.size, now.size) || Stamp.differs(started.modified, now.modified)
    }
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
    @ObservationIgnored private var started: Stamp?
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
        fileSize = Stamp(source).size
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
        let stamp = Stamp(source)
        started = stamp
        fileSize = stamp.size ?? fileSize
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
                self.speakerStepFailed = !speechless && result.speakerStepFailed
                self.revision += 1
                self.isUnsaved = !speechless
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
        fileSize = Stamp(source).size ?? fileSize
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

    /// The people in the transcript, in number order.
    var speakers: [TranscriptSpeaker] { Self.speakers(in: speakerTurns) }

    /// A first line shorter than this says too little to tell who is talking.
    private static let firstLineCharacters = 30
    /// More than it takes to fill a first line, so a long turn isn't cut into cues from end to end.
    private static let firstLineWords = 128

    /// Each speaker once. Their first line is their first cue, plus the cues after it, into their later turns if need be,
    /// until it is long enough to recognise them by.
    static func speakers(in turns: [SpeakerTurn]) -> [TranscriptSpeaker] {
        var names: [Int: String?] = [:]
        var lines: [Int: String] = [:]
        for turn in turns {
            if names[turn.speaker] == nil { names.updateValue(turn.name, forKey: turn.speaker) }
            var line = lines[turn.speaker, default: ""]
            guard line.count < firstLineCharacters else { continue }
            for cue in SubtitleFormatter.cues(from: Array(turn.words.prefix(firstLineWords))) {
                let text = cue.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                line += line.isEmpty ? text : " " + text
                if line.count >= firstLineCharacters { break }
            }
            lines[turn.speaker] = line
        }
        return names.keys.sorted().map { number in
            TranscriptSpeaker(number: number, name: names[number] ?? nil, firstLine: lines[number] ?? "")
        }
    }

    /// Naming needs a labeled transcript that no run is about to replace.
    var canNameSpeakers: Bool { !speakerTurns.isEmpty && !isBusy && state != .idle }

    /// Calls the speakers of the transcript `revision` by `names`, keyed by speaker number. Only the labels change. Returns
    /// false, changing nothing, when that transcript has been replaced or is about to be.
    @discardableResult
    func nameSpeakers(_ names: [Int: String], revision: Int) -> Bool {
        guard revision == self.revision, canNameSpeakers else { return false }
        var turns = speakerTurns
        for index in turns.indices {
            if let name = names[turns[index].speaker] { turns[index].rename(name) }
        }
        guard turns != speakerTurns else { return true }
        speakerTurns = turns
        text = SpeakerLabeling.text(turns)
        self.revision += 1
        isUnsaved = true
        return true
    }

    func copy() {
        guard !isBusy, hasResult else { return }
        copyText(text)
        markSaved(revision)
    }

    /// The transcript of run `revision` has left the list. A newer one is still unsaved.
    func markSaved(_ revision: Int) {
        if revision == self.revision { isUnsaved = false }
    }

    func save(to destination: URL, as format: TranscriptFormat = .text) throws {
        guard !isBusy else { throw AudioFileError.busy }
        try save(contents, to: destination, as: format)
    }

    /// Writes a snapshot. A save that fails leaves the transcript unsaved.
    func save(_ snapshot: TranscriptSnapshot, to destination: URL, as format: TranscriptFormat) throws {
        try snapshot.save(to: destination, as: format)
        markSaved(snapshot.revision)
    }

    /// What a saved file of `format` holds.
    func export(as format: TranscriptFormat) throws -> String { try contents.export(as: format) }

    /// The transcript as it is now, for a save panel to write from even if the file runs again while it is open. Nil while
    /// the file runs or when there is nothing to save.
    func snapshot() -> TranscriptSnapshot? { !isBusy && hasResult ? contents : nil }

    private var contents: TranscriptSnapshot {
        TranscriptSnapshot(source: source, text: text, words: words, speakerTurns: speakerTurns, revision: revision)
    }
}

/// One transcript and the file it came from, with everything each save format needs.
struct TranscriptSnapshot {
    let source: URL
    let text: String
    let words: [WordTiming]
    let speakerTurns: [SpeakerTurn]
    /// The run that made this text.
    let revision: Int
    var filename: String { source.lastPathComponent }
    var hasWords: Bool { !text.isEmpty && !words.isEmpty }

    func export(as format: TranscriptFormat) throws -> String {
        guard !text.isEmpty else { throw AudioFileError.empty }
        if format != .text, words.isEmpty { throw AudioFileError.noWordTimings }
        return switch format {
        case .text: text
        case .srt: speakerTurns.isEmpty ? SubtitleFormatter.srt(words: words) : SubtitleFormatter.srt(turns: speakerTurns)
        case .webVTT: speakerTurns.isEmpty ? SubtitleFormatter.vtt(words: words) : SubtitleFormatter.vtt(turns: speakerTurns)
        }
    }

    /// Never writes over the file the transcript came from.
    func save(to destination: URL, as format: TranscriptFormat) throws {
        let output = try export(as: format)
        guard destination.standardizedFileURL.resolvingSymlinksInPath() != source.standardizedFileURL.resolvingSymlinksInPath() else {
            throw AudioFileError.cannotReplaceSource
        }
        try Data(output.utf8).write(to: destination, options: .atomic)
    }
}

/// A file's size and modification date. `FileManager` reads them fresh, where a `URL` caches them.
private struct Stamp {
    var size: Int64?
    var modified: Date?

    init(_ url: URL) {
        let attributes = url.isFileURL ? try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path) : nil
        size = (attributes?[.size] as? NSNumber)?.int64Value
        modified = attributes?[.modificationDate] as? Date
    }

    static func differs<Value: Equatable>(_ old: Value?, _ new: Value?) -> Bool {
        guard let old, let new else { return false }
        return old != new
    }
}
