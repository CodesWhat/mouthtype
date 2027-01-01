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
    /// Counts only what changes the transcript: runs, restores and speaker renames. Notes leave it alone.
    private(set) var transcriptRevision = 0
    /// The "Identify speakers" setting of the last run that completed. Nil until one has.
    private(set) var completedWithSpeakers: Bool?
    /// The last completed run asked for speakers and lost them to a failure that another run can fix.
    private(set) var speakerStepFailed = false
    /// A meeting's notes.
    private(set) var notes: MeetingNotes?
    /// Set while notes are being made.
    private(set) var notesProgress: NotesProgress?
    /// Why the last try at notes made none.
    private(set) var notesMessage: String?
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
    var isMakingNotes: Bool { notesProgress != nil }
    var hasSpeakerNames: Bool { speakerTurns.contains { $0.name != nil } }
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
    /// Saved text took the place of the run that is still unwinding, whose end then leaves it shown.
    @ObservationIgnored private var isSuperseded = false
    @ObservationIgnored private var notesTask: Task<Void, Never>?
    /// Counts the tries at notes, so one that was cancelled can't report over the next.
    @ObservationIgnored private var notesAttempt = 0
    @ObservationIgnored private var notesWerePaused = false
    /// Notes landed while a run was going, when they couldn't be kept.
    @ObservationIgnored private var hasNotesToKeep = false
    /// Told when a run, new notes or new speaker names have changed what there is to keep. The first is true for a new
    /// transcript, the second for notes that were made while History was paused.
    @ObservationIgnored var resultChanged: @MainActor (Bool, Bool) -> Void = { _, _ in }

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
                if self.isSuperseded {
                    self.isSuperseded = false
                    self.errorMessage = nil
                    self.state = .finished
                }
                finished()
            }
            do {
                let source = self.source
                let result = try await job.run(
                    source, speakers: diarizer, didDecode: { [weak self] in await self?.decoded() },
                    stage: { [weak self] stage in await self?.apply(stage) })
                try Task.checkCancellation()
                self.duration = result.durationSeconds
                // Notes belong to the transcript they were made from.
                self.dropNotes()
                let speechless = result.transcription.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                self.plainText = speechless ? "" : result.transcription.text
                self.text = result.speakerTurns.isEmpty || speechless ? self.plainText : SpeakerLabeling.text(result.speakerTurns)
                self.words = speechless ? [] : result.transcription.words
                self.speakerTurns = speechless ? [] : result.speakerTurns
                self.speakerNotice = speechless ? nil : result.speakerNotice
                self.completedWithSpeakers = identifySpeakers
                self.speakerStepFailed = !speechless && result.speakerStepFailed
                self.revision += 1
                self.transcriptRevision += 1
                self.isUnsaved = !speechless
                self.state = speechless ? .empty : .finished
                self.resultChanged(true, false)
            } catch is CancellationError {
                self.state = .cancelled
                self.keepNotes()
            } catch {
                self.state = .failed
                self.errorMessage = (error as? AudioFileError)?.localizedDescription ?? "Transcription failed. Your original file is unchanged."
                self.keepNotes()
            }
        }
        return true
    }

    /// The transcript and notes as they are now, to keep on disk. Nil while the file runs or with no transcript.
    var meetingText: MeetingText? {
        guard !isBusy, hasResult else { return nil }
        return MeetingText(
            transcript: plainText, words: words, speakerTurns: speakerTurns, speakerNotice: speakerNotice,
            speakerStepFailed: speakerStepFailed, duration: duration, notes: notes)
    }

    /// Shows what was saved for a meeting as the run that made it left it. Nothing is transcribed. A run still going is
    /// cancelled, and the file stays busy until it has returned.
    func restore(_ saved: MeetingText) {
        if isBusy {
            isSuperseded = true
            cancel()
        }
        dropNotes()
        plainText = saved.transcript
        var turns = saved.speakerTurns
        // A name from disk is cleaned as a typed one is.
        for index in turns.indices {
            if let name = turns[index].name { turns[index].rename(name) }
        }
        text = turns.isEmpty ? saved.transcript : SpeakerLabeling.text(turns)
        words = saved.words
        speakerTurns = turns
        speakerNotice = saved.speakerNotice
        speakerStepFailed = saved.speakerStepFailed
        duration = saved.duration
        notes = saved.notes
        completedWithSpeakers = true
        errorMessage = nil
        // So a recording edited from here on counts as changed.
        started = Stamp(source)
        revision += 1
        transcriptRevision += 1
        isUnsaved = false
        if !isSuperseded { state = .finished }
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

    /// Calls the speakers of the transcript `transcriptRevision` by `names`, keyed by speaker number. Only the labels change.
    /// Returns false, changing nothing, when that transcript has been replaced or is about to be.
    @discardableResult
    func nameSpeakers(_ names: [Int: String], transcriptRevision: Int) -> Bool {
        guard transcriptRevision == self.transcriptRevision, canNameSpeakers else { return false }
        var turns = speakerTurns
        for index in turns.indices {
            if let name = names[turns[index].speaker] { turns[index].rename(name) }
        }
        guard turns != speakerTurns else { return true }
        speakerTurns = turns
        text = SpeakerLabeling.text(turns)
        revision += 1
        self.transcriptRevision += 1
        isUnsaved = true
        resultChanged(false, false)
        return true
    }

    func copy() {
        guard !isBusy, hasResult, let copied = try? contents.export(as: .text) else { return }
        copyText(copied)
        markSaved(revision)
    }

    /// The transcript of run `revision` has left the list. A newer one is still unsaved, and so are notes left out of a
    /// subtitle file.
    func markSaved(_ revision: Int, as format: TranscriptFormat = .text) {
        if revision == self.revision, format == .text || notes == nil { isUnsaved = false }
    }

    /// Makes notes from the transcript, replacing any there are once the new ones are whole.
    func makeNotes(using model: any MeetingNotesModel, detector: any LanguageDetector, historyPaused: Bool) {
        guard !isBusy, hasResult, notesProgress == nil else { return }
        notesMessage = MeetingNotes.languageRefusal(for: plainText, detector: detector)
        guard notesMessage == nil else { return }
        let blocks = speakerTurns.isEmpty ? MeetingNotes.blocks(of: text) : MeetingNotes.blocks(of: speakerTurns)
        notesProgress = NotesProgress(done: 0, total: MeetingNotes.expectedCalls(forBlocks: blocks.count))
        notesWerePaused = historyPaused
        notesAttempt += 1
        let attempt = notesAttempt
        model.holdNotesModel()
        notesTask = Task { [weak self] in
            defer { model.releaseNotesModel() }
            do {
                let made = try await MeetingNotes.make(
                    blocks: blocks,
                    progress: { done, total in
                        if let self, attempt == self.notesAttempt { self.notesProgress = NotesProgress(done: done, total: total) }
                    }, generate: { try await model.generate($0) })
                guard let self, attempt == self.notesAttempt else { return }
                self.notes = made
                self.revision += 1
                self.isUnsaved = true
                self.notesProgress = nil
                if self.isBusy { self.hasNotesToKeep = true }
                self.resultChanged(false, self.notesWerePaused)
            } catch {
                guard let self, attempt == self.notesAttempt else { return }
                self.notesMessage = Self.notesFailure(error)
                self.notesProgress = nil
            }
        }
    }

    func historyDidPause() {
        if isMakingNotes { notesWerePaused = true }
    }

    /// Keeps the transcript and any earlier notes.
    func cancelNotes() {
        guard notesProgress != nil else { return }
        stopNotesTask()
        notesMessage = "Stopped making notes."
    }

    private func stopNotesTask() {
        notesTask?.cancel()
        notesTask = nil
        notesAttempt += 1
        notesProgress = nil
    }

    private func dropNotes() {
        stopNotesTask()
        notes = nil
        notesMessage = nil
        hasNotesToKeep = false
    }

    /// A run that left the transcript as it was has ended, so notes that landed during it can be kept.
    private func keepNotes() {
        guard hasNotesToKeep else { return }
        hasNotesToKeep = false
        resultChanged(false, false)
    }

    private static func notesFailure(_ error: any Error) -> String {
        let why: String
        switch error as? MeetingNotesError {
        case .emptyTranscript: return "There\u{2019}s nothing to make notes from."
        case .unreadable: why = " because the model\u{2019}s reply wasn\u{2019}t usable"
        case .timedOut: why = " because the model took too long"
        case .modelUnavailable: why = " because the Thorough model didn\u{2019}t load"
        case nil: why = ""
        }
        return "Mouthtype couldn\u{2019}t make notes\(why)."
    }

    func save(to destination: URL, as format: TranscriptFormat = .text) throws {
        guard !isBusy else { throw AudioFileError.busy }
        try save(contents, to: destination, as: format)
    }

    /// Writes a snapshot. A save that fails leaves the transcript unsaved.
    func save(_ snapshot: TranscriptSnapshot, to destination: URL, as format: TranscriptFormat) throws {
        try snapshot.save(to: destination, as: format)
        markSaved(snapshot.revision, as: format)
    }

    /// What a saved file of `format` holds.
    func export(as format: TranscriptFormat) throws -> String { try contents.export(as: format) }

    /// The transcript as it is now, for a save panel to write from even if the file runs again while it is open. Nil while
    /// the file runs or when there is nothing to save.
    func snapshot() -> TranscriptSnapshot? { !isBusy && hasResult ? contents : nil }

    private var contents: TranscriptSnapshot {
        TranscriptSnapshot(source: source, text: text, words: words, speakerTurns: speakerTurns, revision: revision, notes: notes)
    }
}

/// Where a meeting's notes have got to: the calls done and the calls expected.
struct NotesProgress: Equatable {
    var done: Int
    var total: Int
    var text: String { "Making notes\u{2026} \(min(done + 1, total)) of \(total)" }
}

/// One transcript and the file it came from, with everything each save format needs.
struct TranscriptSnapshot {
    let source: URL
    let text: String
    let words: [WordTiming]
    let speakerTurns: [SpeakerTurn]
    /// The run that made this text.
    let revision: Int
    /// A meeting's notes. Only the text format carries them.
    var notes: MeetingNotes? = nil
    var filename: String { source.lastPathComponent }
    var hasWords: Bool { !text.isEmpty && !words.isEmpty }

    func export(as format: TranscriptFormat) throws -> String {
        guard !text.isEmpty else { throw AudioFileError.empty }
        if format != .text, words.isEmpty { throw AudioFileError.noWordTimings }
        return switch format {
        case .text: notes.map { "\($0.text)\n\nTranscript\n\n\(text)" } ?? text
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
