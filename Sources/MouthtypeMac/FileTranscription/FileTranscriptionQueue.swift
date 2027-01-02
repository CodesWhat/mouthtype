import Foundation
import MouthtypeCore
import Observation

/// What has to be out of the way before a file may take the speech engine.
struct FileRunConditions {
    /// Nil until dictation is built, which also holds files back.
    var dictationPhase: DictationController.Phase?
    var startReserved = false
    var recovering = false
    var updating = false
    var terminating = false
    var voiceEditActive = false
    var selectionPreview = false
    var microphoneHeld = false

    var admitsFileRun: Bool {
        dictationPhase == .idle && !startReserved && !recovering && !updating && !terminating && !voiceEditActive && !selectionPreview
            && !microphoneHeld
    }
}

/// The files in the Transcribe Audio File window, transcribed one at a time in list order. The next file starts from the
/// previous run's completion, so the queue stays busy across the hand-off and nothing else can take the engine there.
@MainActor @Observable
final class FileTranscriptionQueue {
    struct Item: Identifiable {
        let id = UUID()
        /// The standardized, symlink-resolved path, so one file is only listed once.
        fileprivate let key: String
        fileprivate(set) var isSupported: Bool
        let model: FileTranscriptionModel
        /// Speakers are identified for this file whatever the checkbox says.
        fileprivate(set) var alwaysIdentifiesSpeakers = false
        /// Why a meeting's recording stopped, or what is missing from it. Saved with its text.
        fileprivate(set) var recordingNote: String?
        /// The recording's automatic transcript must stay out of History. The next run takes this on.
        fileprivate var askedWhilePaused = false
        /// History was paused before or during the last run, so its transcript isn't saved.
        fileprivate var runWasPaused = false
        fileprivate var deleteFailed = false
        /// The last save of its text didn't reach the disk.
        fileprivate var saveFailed = false
        /// Grows with each save asked for, so only the newest one says how saving went.
        fileprivate var saves = 0
        /// What the row has to say for itself.
        @MainActor var note: String? {
            if deleteFailed { return FileTranscriptionQueue.deleteFailedNote }
            return saveFailed ? FileTranscriptionQueue.saveFailedNote : recordingNote
        }
        /// The run behind what it shows began before it was a meeting, so that result is never written over a meeting's text.
        fileprivate var ranAsPlain = false
        /// The transcript, or a change to it, was made while History was paused, so nothing is written until a new transcript.
        fileprivate var isWithheld = false

        /// Meetings are the files listed with speakers always on.
        var isMeeting: Bool { alwaysIdentifiesSpeakers }

        @MainActor var canRetry: Bool { isSupported && (model.state == .failed || model.state == .cancelled) }
    }

    /// What a Save All wrote, what it left out and what it couldn't write, each by file name.
    struct SaveAllResult: Equatable {
        var saved: [String] = []
        var skipped: [String] = []
        var failed: [String] = []

        /// What to tell the user. Nothing when every transcript was written.
        var report: (title: String, detail: String)? {
            guard !skipped.isEmpty || !failed.isEmpty else { return nil }
            var parts = ["Saved \(saved.count)."]
            if !failed.isEmpty { parts.append("Couldn\u{2019}t write: \(failed.joined(separator: ", ")).") }
            if !skipped.isEmpty { parts.append("No word timings, so skipped: \(skipped.joined(separator: ", ")).") }
            return (failed.isEmpty ? "Some transcripts were skipped" : "Couldn\u{2019}t save every transcript", parts.joined(separator: " "))
        }
    }

    /// The finished files at one moment, so a question about clearing them only drops what it counted.
    struct FinishedFiles {
        fileprivate let revisions: [Item.ID: Int]
        let unsavedCount: Int
    }

    /// A replace question that hasn't been answered, with the transcript of each file it is about. Notes that finish under it
    /// were asked about as notes under way, so they leave it standing.
    private final class ReplaceQuestion {
        var revisions: [Item.ID: Int] = [:]
    }

    /// What quitting now would lose from the list.
    struct QuitLosses: Equatable {
        var unsaved = 0
        var unsavedNames = false
        var transcribing = 0
        var waiting = 0
        var makingNotes = false
    }

    static let identifySpeakersKey = "fileTranscriptionIdentifySpeakers"
    static let busyReason = "Mouthtype is busy with dictation, an edit, recovery or an update. Press Resume when it’s done."
    static let notReadyReason = "The speech model is not ready. Resume when it has loaded."
    static let deleteFailedNote = "Mouthtype couldn\u{2019}t delete this meeting, so it\u{2019}s still here. Try again."
    static let saveFailedNote = "Mouthtype couldn\u{2019}t save the changes to this meeting. Use Copy or Save to keep them."

    private(set) var items: [Item] = []
    /// What happened to a recording that left no file to list. It goes when a file is added.
    private(set) var unlistedNote: String?
    /// What the window's "Name speakers" sheet holds while it is up.
    var openNaming: SpeakerNaming?
    /// Set while the queue holds back its waiting files.
    private(set) var isPaused = false
    /// Why the queue paused itself. Nil for a pause the user asked for.
    private(set) var pauseReason: String?
    /// The "Identify speakers" checkbox. It is remembered and read when each file starts.
    private(set) var identifySpeakers: Bool
    /// The file the engine is on. It stays set for a removed file until its cancelled run has returned.
    private var running: Item?
    /// The row the user picked. Until then the shown file follows the running one.
    private var picked: Item.ID?
    private var latest: Item.ID?
    /// Grows when meetings are cleared or the window closes, so one still being looked up then isn't listed after it.
    @ObservationIgnored private var lookupsDropped = 0
    /// Grows each time the window closes.
    @ObservationIgnored private var closes = 0
    /// The open question about each file, so it is asked once.
    @ObservationIgnored private var asking: [Item.ID: ReplaceQuestion] = [:]
    /// Asks before a run replaces an unsaved transcript, notes or a meeting's speaker names. The window sets it.
    @ObservationIgnored var askToReplace: (@MainActor ([String], Bool, Bool, @escaping @MainActor (Bool) -> Void) -> Void)?
    @ObservationIgnored private let makeJob: @MainActor () throws -> AudioFileTranscription
    @ObservationIgnored private let canBegin: @MainActor () -> Bool
    @ObservationIgnored private let activityChanged: @MainActor () -> Void
    @ObservationIgnored private let copyText: @MainActor (String) -> Void
    @ObservationIgnored private let makeSpeakerDiarizer: @MainActor () -> (any SpeakerDiarizing)?
    @ObservationIgnored private let defaults: UserDefaults
    /// The model that makes meeting notes. Without one there is nothing to offer.
    @ObservationIgnored let notesModel: (any MeetingNotesModel)?
    @ObservationIgnored private let languageDetector: any LanguageDetector
    /// Where meetings keep their transcripts and notes. Nil keeps nothing.
    @ObservationIgnored private let meetingStore: @MainActor () -> MeetingTextStore?

    init(
        makeJob: @escaping @MainActor () throws -> AudioFileTranscription,
        canBegin: @escaping @MainActor () -> Bool = { true },
        activityChanged: @escaping @MainActor () -> Void = {},
        makeSpeakerDiarizer: @escaping @MainActor () -> (any SpeakerDiarizing)? = { nil },
        defaults: UserDefaults = .standard,
        notesModel: (any MeetingNotesModel)? = nil,
        languageDetector: any LanguageDetector = NLLanguageDetector(),
        meetingStore: @escaping @MainActor () -> MeetingTextStore? = { nil },
        copy: @escaping @MainActor (String) -> Void
    ) {
        self.notesModel = notesModel
        self.languageDetector = languageDetector
        self.meetingStore = meetingStore
        self.makeJob = makeJob
        self.canBegin = canBegin
        self.activityChanged = activityChanged
        self.makeSpeakerDiarizer = makeSpeakerDiarizer
        self.defaults = defaults
        identifySpeakers = defaults.bool(forKey: Self.identifySpeakersKey)
        copyText = copy
    }

    /// True only while a file is really running or cancelling.
    var isBusy: Bool { running?.model.isBusy ?? false }
    var shown: Item? { item(picked) ?? item(running?.id) ?? item(latest) ?? items.first }
    /// The running file, unless it has been removed from the list.
    var runningID: Item.ID? { item(running?.id)?.id }
    private var hasWaiting: Bool { items.contains { $0.model.state == .idle } }
    var canPause: Bool { !isPaused && isBusy && hasWaiting }
    var canResume: Bool { isPaused && hasWaiting }
    var canClearFinished: Bool { items.contains(where: Self.isClearable) }
    /// The files whose transcript hasn't been copied or saved.
    var unsavedCount: Int { items.count { $0.model.isUnsaved } }
    var waitingCount: Int { items.count { $0.model.state == .idle } }
    /// Names typed in the sheet and not saved yet.
    var hasUnsavedNames: Bool { openNaming?.isDirty == true }
    /// A run that is only cancelling has nothing left to lose.
    var quitLosses: QuitLosses {
        QuitLosses(
            unsaved: unsavedCount, unsavedNames: hasUnsavedNames,
            transcribing: items.count { $0.model.isBusy && $0.model.state != .cancelling }, waiting: waitingCount,
            makingNotes: items.contains { $0.model.isMakingNotes })
    }
    var finishedFiles: FinishedFiles {
        let done = items.filter(Self.isClearable)
        return FinishedFiles(
            revisions: Dictionary(uniqueKeysWithValues: done.map { ($0.id, $0.model.revision) }),
            unsavedCount: done.count { $0.model.isUnsaved })
    }
    /// The files holding a transcript that aren't waiting or running, including one whose second run didn't complete.
    var readyItems: [Item] {
        items.filter { $0.model.state == .finished || (($0.model.state == .failed || $0.model.state == .cancelled) && $0.model.hasResult) }
    }

    /// A done file is only worth running again when "Identify speakers" has changed since, or it is still wanted and the
    /// speaker step failed.
    func canRunAgain(_ item: Item) -> Bool {
        let speakers = identifiesSpeakers(item)
        return Self.isDone(item) && (item.model.completedWithSpeakers != speakers || (speakers && item.model.speakerStepFailed))
    }

    func setIdentifySpeakers(_ value: Bool) {
        guard !isBusy else { return }
        identifySpeakers = value
        defaults.set(value, forKey: Self.identifySpeakersKey)
    }

    /// Adds chosen or dropped files. A file already listed is only put back in line if it could be retried or run again, or
    /// has changed on disk since it was done. A meeting already listed with a transcript is picked, and only put back in line
    /// if it has changed on disk. A file the decoder doesn't read is listed as failed. A recording from the meetings
    /// folder that isn't listed as a meeting yet opens as one, once what was saved for it has been read. `historyPaused`
    /// withholds the recording's automatic transcript from History.
    @discardableResult
    func add(_ urls: [URL], identifyingSpeakers: Bool = false, note: String? = nil, historyPaused: Bool = false) -> Bool {
        guard !urls.isEmpty else { return false }
        unlistedNote = nil
        var again: [Item] = []
        for url in urls {
            let key = Self.key(for: url)
            let isFolder = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == false
            let isSupported = url.isFileURL && !isFolder && AudioFileTypes.extensions.contains(url.pathExtension.lowercased())
            if !identifyingSpeakers, isSupported, meetingStore()?.id(for: URL(fileURLWithPath: key)) != nil,
                !items.contains(where: { $0.key == key && $0.isMeeting })
            {
                let asked = lookupsDropped
                Task { await listMeeting(url, asOf: asked) }
                continue
            }
            if let index = items.firstIndex(where: { $0.key == key }) {
                let isListedMeeting = items[index].isMeeting && items[index].model.hasResult
                if identifyingSpeakers { items[index].alwaysIdentifiesSpeakers = true }
                if historyPaused { items[index].askedWhilePaused = true }
                if let note {
                    items[index].recordingNote = note
                    items[index].deleteFailed = false
                }
                if isSupported {
                    items[index].isSupported = true
                    let item = items[index]
                    if isListedMeeting {
                        // Running it again would replace its notes and names, so only a changed recording does.
                        select(item.id)
                        if (Self.isDone(item) || item.canRetry) && item.model.changedOnDisk { again.append(item) }
                    } else if Self.isDone(item) && item.model.changedOnDisk || wantsAnotherRun(item) {
                        again.append(item)
                    }
                }
                continue
            }
            let model = makeModel(url)
            if !isSupported { model.reject() }
            items.append(
                Item(
                    key: key, isSupported: isSupported, model: model, alwaysIdentifiesSpeakers: identifyingSpeakers, recordingNote: note,
                    askedWhilePaused: historyPaused))
        }
        runAgain(again)
        startNext()
        return true
    }

    func report(_ note: String) { unlistedNote = note }

    /// Shows a recording chosen from the Meetings menu. False when the window closed meanwhile, so it isn't brought back.
    @discardableResult
    func openMeeting(_ url: URL) async -> Bool {
        let asked = closes
        if await listMeeting(url, asOf: lookupsDropped) { select(url) }
        return asked == closes
    }

    /// Lists a meeting with what was saved for it, or transcribed as a new one is. Saved text also takes the place of a run
    /// that began before the file was a meeting. One already listed as a meeting is left as it is. False, with nothing
    /// listed, when the lookup has been dropped since `asked`.
    @discardableResult
    private func listMeeting(_ url: URL, asOf asked: Int) async -> Bool {
        let key = Self.key(for: url)
        var saved: MeetingText?
        if let store = meetingStore(), let name = store.id(for: URL(fileURLWithPath: key)) { saved = await store.load(id: name) }
        guard asked == lookupsDropped else { return false }
        if let saved, !items.contains(where: { $0.key == key && $0.isMeeting && !$0.ranAsPlain }) {
            list(saved, at: url)
        } else if !items.contains(where: { $0.key == key && $0.isMeeting }) {
            add([url], identifyingSpeakers: true)
        }
        unlistedNote = nil
        return true
    }

    /// Forgets the meetings still being looked up on disk, so none of them is listed or transcribed with the window gone.
    func windowClosed() {
        closes += 1
        lookupsDropped += 1
    }

    /// After Clear History: every meeting leaves the list, with its run and its notes. Other files stay.
    func clearMeetings() {
        lookupsDropped += 1
        unlistedNote = nil
        for item in items where item.isMeeting { remove(item.id) }
    }

    func canDeleteMeeting(_ item: Item) -> Bool {
        item.isMeeting && meetingStore()?.id(for: URL(fileURLWithPath: item.key)) != nil
    }

    /// Removes a meeting's recording and saved text, then its row. The row stays when they can't be removed.
    func deleteMeeting(_ id: Item.ID) async {
        guard let item = item(id), item.isMeeting, let store = meetingStore(),
            let name = store.id(for: URL(fileURLWithPath: item.key))
        else { return }
        if await OffPool.run({ (try? store.delete(id: name)) != nil }) {
            remove(id)
        } else if let index = items.firstIndex(where: { $0.id == id }) {
            items[index].deleteFailed = true
        }
    }

    /// Lets the running file finish, then stops.
    func pause() {
        guard hasWaiting else { return }
        isPaused = true
    }

    func resume() {
        isPaused = false
        pauseReason = nil
        startNext()
    }

    /// Stops the running file and holds the rest until Resume.
    func cancel() {
        guard let running else { return }
        isPaused = hasWaiting
        pauseReason = nil
        running.model.cancel()
    }

    func retry(_ id: Item.ID) {
        guard let item = item(id), wantsAnotherRun(item) else { return }
        runAgain([item])
        startNext()
    }

    /// Whether notes can be asked for: a meeting with a transcript that isn't running or waiting to, and no notes already
    /// under way.
    func canMakeNotes(_ item: Item) -> Bool {
        notesModel != nil && item.isMeeting && item.model.hasResult && !item.model.isBusy && item.model.state != .idle
            && !item.model.isMakingNotes
    }

    func makeNotes(_ id: Item.ID) {
        guard let notesModel, let item = item(id), canMakeNotes(item) else { return }
        item.model.makeNotes(using: notesModel, detector: languageDetector, historyPaused: HistoryPauseSetting.isPaused(defaults))
    }

    func historyDidPause() {
        if let index = items.firstIndex(where: { $0.id == running?.id }) {
            items[index].runWasPaused = true
        }
        for item in items where item.isMeeting { item.model.historyDidPause() }
    }

    /// Stops every file's notes.
    func cancelNotes() {
        for item in items { item.model.cancelNotes() }
    }

    /// Takes a file off the list, cancelling it first if it is running. Nothing on disk is touched.
    func remove(_ id: Item.ID) {
        if running?.id == id { running?.model.cancel() }
        item(id)?.model.cancelNotes()
        items.removeAll { $0.id == id }
        forgetRemoved()
    }

    /// Takes finished files off the list while keeping files still making notes.
    func clearFinished() { clear(finishedFiles) }

    /// Takes off the files counted earlier that are still clearable and haven't changed.
    func clear(_ finished: FinishedFiles) {
        items.removeAll {
            Self.isClearable($0) && finished.revisions[$0.id] == $0.model.revision
        }
        forgetRemoved()
    }

    func select(_ id: Item.ID) {
        guard item(id) != nil else { return }
        picked = id
    }

    /// Picks the row listing `url`, if one does.
    func select(_ url: URL) {
        let key = Self.key(for: url)
        if let item = items.first(where: { $0.key == key }) { picked = item.id }
    }

    /// The arrow keys.
    func moveSelection(by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == shown?.id }) else { return }
        picked = items[min(max(index + offset, 0), items.count - 1)].id
    }

    /// What the "Name speakers" sheet opens with, or nil when the file has nothing to name. The window stays on that file.
    func speakerNaming(_ id: Item.ID) -> SpeakerNaming? {
        guard let item = item(id), item.model.canNameSpeakers else { return nil }
        select(id)
        return SpeakerNaming(
            itemID: id, filename: item.model.filename, transcriptRevision: item.model.transcriptRevision, speakers: item.model.speakers)
    }

    /// Why the sheet's names can't go on the transcript it was opened for. Nil when they can.
    func namingBlocker(_ naming: SpeakerNaming) -> String? {
        guard let item = item(naming.itemID) else { return "This file is no longer in the list, so these names can\u{2019}t be saved." }
        if item.model.transcriptRevision != naming.transcriptRevision {
            return "This transcript changed while this was open, so these names can\u{2019}t be saved to it. Copy any you want to keep."
        }
        if !item.model.canNameSpeakers { return "This file is being transcribed again, so these names can\u{2019}t be saved now." }
        return nil
    }

    /// Puts the sheet's names on the transcript it was opened for, whichever file is shown. False when that can't be done.
    @discardableResult
    func apply(_ naming: SpeakerNaming) -> Bool {
        guard namingBlocker(naming) == nil, let item = item(naming.itemID) else { return false }
        guard item.model.nameSpeakers(naming.names, transcriptRevision: naming.transcriptRevision) else { return false }
        // A replace question for this file is still behind the sheet, so it is about these names too when it is seen.
        if asking[item.id]?.revisions[item.id] == naming.transcriptRevision {
            asking[item.id]?.revisions[item.id] = item.model.transcriptRevision
        }
        return true
    }

    /// Writes every ready transcript into `folder` as `<source name>.<ext>`. An existing name gets " 2", " 3" and so on,
    /// so nothing is overwritten.
    func saveAll(to folder: URL, as format: TranscriptFormat) -> SaveAllResult {
        var result = SaveAllResult()
        for model in readyItems.map(\.model) {
            if format != .text, !model.hasWords {
                result.skipped.append(model.filename)
                continue
            }
            do {
                let data = Data(try model.export(as: format).utf8)
                result.saved.append(try Self.write(data, named: (model.filename as NSString).deletingPathExtension, format: format, in: folder))
                model.markSaved(model.revision, as: format)
            } catch {
                result.failed.append(model.filename)
            }
        }
        return result
    }

    private static func write(_ data: Data, named base: String, format: TranscriptFormat, in folder: URL) throws -> String {
        var number = 1
        while true {
            let name = (number == 1 ? base : "\(base) \(number)") + "." + format.fileExtension
            do {
                try data.write(to: folder.appending(path: name, directoryHint: .notDirectory), options: .withoutOverwriting)
                return name
            } catch let error as CocoaError where error.code == .fileWriteFileExists && number < 1000 {
                number += 1
            }
        }
    }

    private func makeModel(_ url: URL) -> FileTranscriptionModel {
        let model = FileTranscriptionModel(source: url, makeJob: makeJob, makeSpeakerDiarizer: makeSpeakerDiarizer, copy: copyText)
        model.resultChanged = { [weak self, weak model] isNewTranscript, changedWhilePaused in
            if let model { self?.keep(model, isNewTranscript: isNewTranscript, changedWhilePaused: changedWhilePaused) }
        }
        return model
    }

    private func list(_ saved: MeetingText, at url: URL) {
        let key = Self.key(for: url)
        if let index = items.firstIndex(where: { $0.key == key }) {
            items[index].alwaysIdentifiesSpeakers = true
            items[index].recordingNote = saved.note
            items[index].ranAsPlain = false
            items[index].isWithheld = false
            items[index].saveFailed = false
            items[index].model.restore(saved)
        } else {
            let model = makeModel(url)
            model.restore(saved)
            items.append(Item(key: key, isSupported: true, model: model, alwaysIdentifiesSpeakers: true, recordingNote: saved.note))
        }
        forgetRemoved()
    }

    /// Saves the transcript and notes unless History was paused during the operation. It counts as saved once on disk.
    private func keep(_ model: FileTranscriptionModel, isNewTranscript: Bool, changedWhilePaused: Bool) {
        guard let index = items.firstIndex(where: { $0.model === model }), items[index].isMeeting else { return }
        let isPaused = changedWhilePaused || (isNewTranscript && items[index].runWasPaused) || HistoryPauseSetting.isPaused(defaults)
        if isNewTranscript || isPaused { items[index].isWithheld = isPaused }
        guard !isPaused, !items[index].isWithheld, !items[index].ranAsPlain, let store = meetingStore(),
            let name = store.id(for: URL(fileURLWithPath: items[index].key)), var text = model.meetingText
        else { return }
        text.note = items[index].recordingNote
        let revision = model.revision
        items[index].saves += 1
        let save = items[index].saves
        store.save(text, id: name) { [weak self, weak model] saved in
            Task { @MainActor [weak self, weak model] in self?.saveEnded(saved, of: model, at: revision, save: save) }
        }
    }

    private func saveEnded(_ saved: Bool, of model: FileTranscriptionModel?, at revision: Int, save: Int) {
        if let index = items.firstIndex(where: { $0.model === model }), items[index].saves == save {
            items[index].saveFailed = !saved
            // The newer of the two failures is the one to say.
            if !saved { items[index].deleteFailed = false }
        }
        guard saved else { return }
        model?.markSaved(revision)
        activityChanged()
    }

    private func wantsAnotherRun(_ item: Item) -> Bool { item.canRetry || canRunAgain(item) }

    /// Puts files back in line. Asks before replacing notes, meeting names or unsaved transcripts. The answer applies to
    /// the revision in the question. Notes under way continue until a new transcript actually replaces the old one.
    private func runAgain(_ again: [Item]) {
        let question = ReplaceQuestion()
        var asked: [Item] = []
        for item in again {
            if askToReplace == nil || (!item.model.isUnsaved && !Self.hasNotes(item) && !hasMeetingNames(item)) {
                item.model.requeue()
            } else if asking[item.id]?.revisions[item.id] != item.model.transcriptRevision {
                asking[item.id] = question
                question.revisions[item.id] = item.model.transcriptRevision
                asked.append(item)
            }
        }
        guard !asked.isEmpty else { return }
        askToReplace?(asked.map(\.model.filename), asked.contains(where: Self.hasNotes), asked.contains(where: hasMeetingNames)) {
            [weak self] replace in
            guard let self else { return }
            for id in question.revisions.keys where asking[id] === question { asking[id] = nil }
            guard replace else { return }
            for item in items where question.revisions[item.id] == item.model.transcriptRevision { item.model.requeue() }
            startNext()
        }
    }

    private static func key(for url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.resolvingSymlinksInPath().path : url.absoluteString
    }

    private func identifiesSpeakers(_ item: Item) -> Bool { item.alwaysIdentifiesSpeakers || identifySpeakers }

    private static func hasNotes(_ item: Item) -> Bool { item.model.notes != nil || item.model.isMakingNotes }

    private func hasMeetingNames(_ item: Item) -> Bool {
        item.isMeeting && (item.model.hasSpeakerNames || (openNaming?.itemID == item.id && hasUnsavedNames))
    }

    private static func isDone(_ item: Item) -> Bool { item.model.state == .finished || item.model.state == .empty }

    private static func isClearable(_ item: Item) -> Bool { isDone(item) && !item.model.isMakingNotes }

    private func item(_ id: Item.ID?) -> Item? { items.first { $0.id == id } }

    /// A pause only means something while a file is waiting, and a picked row only while there is a list.
    private func forgetRemoved() {
        if !hasWaiting {
            isPaused = false
            pauseReason = nil
        }
        if items.count < 2 || item(picked) == nil { picked = nil }
    }

    private func startNext() {
        if advance() { activityChanged() }
    }

    /// The completion of a run. The next file starts before anything hears that this one ended.
    private func finished() {
        running = nil
        _ = advance()
        activityChanged()
    }

    /// Starts the first waiting file, if the engine is free. Returns whether one started. When the app is busy or the
    /// speech model isn't ready the queue pauses and the file stays waiting.
    private func advance() -> Bool {
        guard running == nil else { return false }
        guard !isPaused, let next = items.first(where: { $0.model.state == .idle }) else { return false }
        guard canBegin() else { return hold(Self.busyReason) }
        guard next.model.start(identifySpeakers: identifiesSpeakers(next), finished: { [weak self] in self?.finished() }) else {
            return hold(Self.notReadyReason)
        }
        if let index = items.firstIndex(where: { $0.id == next.id }) {
            items[index].ranAsPlain = !next.isMeeting
            items[index].runWasPaused = items[index].askedWhilePaused || HistoryPauseSetting.isPaused(defaults)
            items[index].askedWhilePaused = false
        }
        running = next
        latest = next.id
        return true
    }

    private func hold(_ reason: String) -> Bool {
        isPaused = true
        pauseReason = reason
        return false
    }
}
