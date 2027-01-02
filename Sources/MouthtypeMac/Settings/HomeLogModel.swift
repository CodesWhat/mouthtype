import AppKit
import MouthtypeCore
import Observation

/// One row of the Home log. `text` is nil for a take that never produced a transcript but still has audio on disk.
struct HomeTake: Identifiable, Equatable {
    var id: String
    var startedAt: Date
    var text: String?
    var appName: String?
    var recoverable: RecoverableDictation?
    /// What the speech engine heard, before cleanup. Nil when it's missing or the same as `text`.
    var rawText: String?
    var rerunText: String?
    /// The app an imported take came from, as stored.
    var importedFrom: String?
    /// The stored day the take is listed under. Nil when it has no row, and it goes by the day here.
    var day: String?
}

/// The data behind the Home page: recent takes from the transcript store, newest first, plus the saved audio
/// each one can be recovered from. Secure-field takes never show, matching the Recent Takes menu.
///
/// While active (window open on the Home page) the store is observed, so a finished take, saved audio, or expired or
/// purged audio updates the page without a reopen. Closing the window stops the observation; reopening starts it fresh.
/// Reads run off the main thread and only `limit` rows are ever fetched.
@MainActor @Observable final class HomeLogModel {
    /// How many takes show at first, and how many each "Show older takes" adds.
    static let limit = 50
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            searchRepairAttempted = false
            stopPlayback()
            dropReadsInFlight()
            // Clearing a search keeps what is on screen until the full list answers.
            if !trimmedQuery.isEmpty { clearRows() }
            if isActive { observe() }
        }
    }

    /// The days the date menu keeps the list to. Lasts as long as the search does and isn't saved.
    var range = HistoryRange.anyTime {
        didSet {
            guard range != oldValue else { return }
            searchRepairAttempted = false
            stopPlayback()
            dropReadsInFlight()
            dropRowsFromOtherDays()
            if isActive { observe() }
        }
    }
    /// The clock and calendar the date menu goes by. Replaceable so a test can fix them.
    @ObservationIgnored var calendar: @MainActor () -> Calendar = { .current }
    @ObservationIgnored var now: @MainActor () -> Date = { Date() }
    /// Says when the screen locks or sleeps, so a read from before doesn't show after.
    @ObservationIgnored var screen: ScreenInterruptionObserver? {
        didSet { screen?.onInterruption = { [weak self] in self?.screenWentAway() } }
    }
    private var days: HistoryDays? { range.days(now: now(), calendar: calendar()) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    typealias ObserveMatches =
        @MainActor (
            TranscriptStore, Int, String, HistoryDays?, @escaping @Sendable (Error) -> Void, @escaping @Sendable (HistoryMatches) -> Void
        ) -> TakesObservation

    /// What one read of the history asks for.
    private struct Asked: Equatable, Sendable {
        var query: String
        var days: HistoryDays?
    }
    private var asked: Asked { Asked(query: trimmedQuery, days: days) }

    /// What the search field edits. Typing applies to `query` after `searchDebounce` of quiet so each keystroke does not
    /// restart the store read; clearing the field applies at once.
    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            searchTask?.cancel()
            searchTask = nil
            if searchText.isEmpty {
                query = ""
                return
            }
            let text = searchText, delay = searchDebounce
            searchTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                self.searchTask = nil
                self.query = text
            }
        }
    }
    @ObservationIgnored var searchDebounce: Duration = .milliseconds(200)
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// How many takes the page shows. Grows by `limit` per `loadOlder()`, back to `limit` when the window closes.
    @ObservationIgnored private(set) var visibleLimit = HomeLogModel.limit
    /// What was asked for the answer on screen, an empty one or an error included. Nil until one arrives.
    private var answered: Asked?
    /// The words a plain question was cut down to for that answer.
    private var plainWords: [String] = []
    /// Set by the first answer of all.
    private var hasLoaded = false
    /// Bumped when the visible limit changes or a delete lands, so a read that started before can't apply its older rows.
    @ObservationIgnored private var fetchEpoch = 0
    /// Takes with a delete in flight. They refuse Play and Recover until it settles.
    @ObservationIgnored private var deletingIDs: Set<String> = []
    /// Takes the running batch delete has removed, so a list read before can't bring one back.
    @ObservationIgnored private var batchDeleted: Set<String> = []
    /// Whether the store holds takes past `visibleLimit`, known from fetching one extra row. Only for an answer to what is
    /// asked now: the list on screen may still be the one for another range or search.
    var hasMore: Bool { moreRows && answered == asked }
    private var moreRows = false

    @ObservationIgnored var store: TranscriptStore? {
        didSet {
            guard store !== oldValue else { return }
            cancelSavedTextCheck()
            if isActive { observe() }
        }
    }
    @ObservationIgnored var saved: @MainActor () async throws -> [RecoverableDictation]
    /// Starts watching what the saved-recordings scan lists, calling back when it changes without a take's text changing (a take
    /// that failed, a leftover recovered or discarded). Nil means nothing outside the visible takes can change it.
    @ObservationIgnored var observeSaved: @MainActor (_ onChange: @escaping @MainActor () -> Void, _ onError: @escaping @MainActor (Error) -> Void) -> TakesObservation? = {
        _, _ in nil
    }
    {
        didSet {
            guard isActive, store != nil else { return }
            stopSavedObservation()
            startSavedObservation(generation: observationGeneration)
        }
    }
    /// Whether Recover may run right now. Read through `recoverEnabled`, which the page watches.
    @ObservationIgnored var canRecover: @MainActor () -> Bool {
        didSet { refreshRecoverability() }
    }
    @ObservationIgnored var canPlay: @MainActor () -> Bool = { true } {
        didSet { refreshRecoverability() }
    }
    /// Kept audio behind finished takes, from each row's own audio path. Runs off the main thread.
    @ObservationIgnored var completedAudio: @MainActor ([TakeRecord]) async -> [RecoverableDictation] = { _ in [] }
    @ObservationIgnored var recoverTake: @MainActor (RecoverableDictation) -> Void
    /// Where a deleted take's audio lives. Nil leaves audio alone.
    @ObservationIgnored var archive: AudioArchive?
    /// Whether the take with this id is mid-recovery, or has a recovery offer waiting. Delete is refused then.
    @ObservationIgnored var isRecovering: @MainActor (String) -> Bool = { _ in false }
    /// Whether the take's kept audio is being inserted right now. Delete is refused then.
    @ObservationIgnored var isInserting: @MainActor (String) -> Bool = { _ in false }
    /// Runs when a delete starts, before the row goes, so a waiting card can't act on the take's audio any more.
    @ObservationIgnored var beforeDelete: @MainActor (String) -> Void = { _ in }
    /// The delete `beforeDelete` announced didn't go: the take is still here.
    @ObservationIgnored var deleteFailed: @MainActor (String) -> Void = { _ in }
    /// Runs after a take is deleted, so Paste Last can't bring its text back.
    @ObservationIgnored var afterDelete: @MainActor (String) -> Void = { _ in }
    /// Whether Clear History may run right now. False while a dictation or recovery is in flight, whose row would vanish under it.
    @ObservationIgnored var canClear: @MainActor () -> Bool = { true }
    /// Meeting recordings and their saved text, which Clear History removes too.
    @ObservationIgnored var meetingStore: MeetingTextStore?
    /// Returns once the meetings left over at launch are finished, so none is renamed into place after a clear.
    @ObservationIgnored var meetingRecovery: @MainActor () async -> Void = {}
    /// Clear History is refused while this is true.
    @ObservationIgnored var meetingInProgress: @MainActor () -> Bool = { false }
    /// Runs after history is cleared, so Paste Last and a waiting recovery offer can't bring its text back.
    @ObservationIgnored var afterClear: @MainActor () -> Void = {}
    /// Called with true for the whole of a clear and false when it ends, so dictation and recovery can't start in the gap.
    @ObservationIgnored var clearingChanged: @MainActor (Bool) -> Void = { _ in }
    /// How long the confirm and Copied states last. Replaceable so a test doesn't wait.
    @ObservationIgnored var delay: @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored private var confirmTask: Task<Void, Never>?
    @ObservationIgnored private var copiedTask: Task<Void, Never>?
    @ObservationIgnored private let copyText: @MainActor (String) -> Void
    @ObservationIgnored private var records: [TakeRecord] = []
    @ObservationIgnored private var savedGeneration = 0
    @ObservationIgnored private(set) var isActive: Bool
    @ObservationIgnored private var textTakes: [HomeTake] = []
    @ObservationIgnored private var recordings: [RecoverableDictation] = []
    /// The day, clock, time zone and wake observers that move the presets on.
    @ObservationIgnored private var clockObservers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var observation: TakesObservation?
    @ObservationIgnored private var savedTask: Task<Void, Never>?
    @ObservationIgnored private var savedTextCheck: Task<Void, Never>?
    @ObservationIgnored private var savedObservation: TakesObservation?
    @ObservationIgnored private var purgeObserver: NSObjectProtocol?
    /// What the last scan was triggered for: each take's id and audio path. A change to the rows that doesn't touch these
    /// (a take starting, being transcribed or inserted) leaves the audio scan alone.
    @ObservationIgnored private var scannedAudioKey: [AudioKey]?
    /// A scan is running or queued. Triggers that arrive meanwhile fold into one more scan.
    @ObservationIgnored private var savedScanActive = false
    @ObservationIgnored private var savedScanPending = false
    /// Whether the current query has already had its search index rebuilt, so a rebuild that doesn't help can't loop.
    @ObservationIgnored private var searchRepairAttempted = false
    /// Where archive purges announce themselves. Tests give each model its own, so a purge in one can't rescan another.
    @ObservationIgnored var purgeCenter = NotificationCenter.default
    /// Where wake from sleep is announced. Replaceable for the same reason.
    @ObservationIgnored var wakeCenter = NSWorkspace.shared.notificationCenter
    /// True once the saved-recordings observation has delivered its starting state.
    @ObservationIgnored private(set) var savedObservationSettled = false

    struct AudioKey: Equatable {
        var id: String
        var audioPath: String?
    }
    @ObservationIgnored private var trackingGeneration = 0
    /// Bumped on every deactivate. A reload that started under an older value is dropped when it finishes.
    @ObservationIgnored private var lifecycleGeneration = 0
    @ObservationIgnored private var observationGeneration = 0
    /// Readable so a test can await the reload it started after `deactivate()` drops its reference.
    @ObservationIgnored private(set) var reloadTask: Task<Void, Never>?
    /// The off-main read behind `loadText()`. Replaceable so a test can make it slow.
    @ObservationIgnored var fetchRecent: @Sendable (TranscriptStore, Int) throws -> [TakeRecord] = { store, limit in
        try store.recentTakes(limit: limit, includingAudioOnly: true)
    }
    /// The same read with a search or a date range.
    @ObservationIgnored var fetchMatches: @Sendable (TranscriptStore, Int, String, HistoryDays?) throws -> HistoryMatches = {
        store, limit, query, days in try store.historyMatches(limit: limit, query: query, days: days, includingAudioOnly: true)
    }
    @ObservationIgnored var fetchSavedTextIDs: @Sendable (TranscriptStore, [String]) throws -> Set<String> = { store, ids in
        try store.dictationIDsWithRawText(among: ids)
    }
    /// The off-main delete behind `delete`. Replaceable so a test can hold it.
    @ObservationIgnored var deleteTake: @Sendable (TranscriptStore, String, AudioArchive?) throws -> Void = { store, id, archive in
        try store.delete(id, archive: archive)
    }
    /// The live read behind the open page. Replaceable so a test can hold a delivery.
    @ObservationIgnored var observeMatches: ObserveMatches = { store, limit, query, days, onError, onChange in
        store.observeHistory(limit: limit, query: query, days: days, includingAudioOnly: true, onError: onError, onChange: onChange)
    }
    private(set) var takes: [HomeTake] = []
    /// Whether the date menu's Choose dates form is up.
    var choosingDates = false
    private(set) var error: String?
    private(set) var lastCopiedID: String?
    private(set) var playingID: String?
    private(set) var playbackError: String?
    private(set) var deleteError: String?
    private(set) var isDeletingSelection = false
    private(set) var clearError: String?
    private(set) var isClearing = false
    private(set) var exportError: String?
    private(set) var isExporting = false
    /// The take whose Delete awaits its second click.
    private(set) var confirmingDeleteID: String?
    @ObservationIgnored var audioPlayer: (any HistoryAudioPlaying)?
    @ObservationIgnored private var playbackGeneration = 0
    private(set) var playbackEnabled = true
    /// Observable copy of `canRecover()`. Recomputed under observation tracking, so changes to any observable state the
    /// closure reads (dictation phase, engine state, file transcription) redraw the buttons, and `refreshRecoverability()`
    /// covers the state that is not observable.
    private(set) var recoverEnabled = false

    init(
        store: TranscriptStore? = nil,
        saved: @escaping @MainActor () async throws -> [RecoverableDictation] = { [] },
        canRecover: @escaping @MainActor () -> Bool = { true },
        recover: @escaping @MainActor (RecoverableDictation) -> Void = { _ in },
        copy: @escaping @MainActor (String) -> Void = { text in
            HomeLogModel.guardedCopy(text, to: SystemPasteboard(.general))
        },
        observing: Bool = true
    ) {
        self.isActive = observing
        self.store = store
        self.saved = saved
        self.canRecover = canRecover
        self.recoverTake = recover
        self.copyText = copy
        refreshRecoverability()
        if observing { observe() }
    }

    isolated deinit {
        audioPlayer?.stop()
        observation?.cancel()
        savedObservation?.cancel()
        if let purgeObserver { purgeCenter.removeObserver(purgeObserver) }
        for (center, token) in clockObservers { center.removeObserver(token) }
        savedTask?.cancel()
        reloadTask?.cancel()
    }

    /// Copy keeps the text out of clipboard-manager history, like the app's other copies.
    static func guardedCopy(_ text: String, to pasteboard: PasteboardAccess) {
        pasteboard.write(text, markers: PasteboardSession.concealedMarkers)
    }

    /// Starts watching the store. Delivers the current rows right away, so a reopened page begins from a fresh fetch.
    func activate() {
        guard !isActive else { return }
        isActive = true
        observe()
    }

    /// Stops watching the store and drops any audio scan in flight.
    func deactivate() {
        stopPlayback()
        guard isActive else { return }
        isActive = false
        visibleLimit = Self.limit
        observation?.cancel()
        observation = nil
        stopSavedObservation()
        dropSavedScan()
        cancelSavedTextCheck()
        choosingDates = false
        searchRepairAttempted = false
        reloadTask?.cancel()
        reloadTask = nil
        lifecycleGeneration += 1
        observationGeneration += 1
    }

    /// Starts a tracked reload, only while active. Deactivating cancels it and drops whatever it was about to apply.
    func startReload() {
        guard isActive else { return }
        reloadTask?.cancel()
        reloadTask = Task { @MainActor [weak self] in await self?.reload() }
    }

    /// Recomputes `recoverEnabled` and re-arms tracking of whatever observable state `canRecover` reads.
    func refreshRecoverability() {
        trackingGeneration += 1
        let generation = trackingGeneration
        let enabled = withObservationTracking {
            (canRecover(), canPlay())
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.trackingGeneration == generation else { return }
                self.refreshRecoverability()
            }
        }
        if recoverEnabled != enabled.0 { recoverEnabled = enabled.0 }
        if playbackEnabled != enabled.1 { playbackEnabled = enabled.1 }
        if !playbackEnabled { stopPlayback() }
    }

    /// Reloads the text, then attaches saved audio. The text shows first so a slow audio scan never blanks the page.
    func reload() async {
        let generation = lifecycleGeneration
        await loadText()
        guard generation == lifecycleGeneration, !Task.isCancelled else { return }
        // An open page shares the one queued scan. A closed one has no other to run beside.
        guard isActive else { return await refreshSaved() }
        scheduleSavedScan()
        await savedTask?.value
    }

    /// Fetches the newest takes off the main thread.
    func loadText() async {
        let asked = asked
        guard let store else { apply(nil, failure: "Recent takes are unavailable.", asked: asked); return }
        let limit = visibleLimit + 1
        let fetch = fetchRecent
        let fetchMatches = fetchMatches
        let query = query
        let generation = lifecycleGeneration
        let epoch = fetchEpoch
        do {
            let matches = try await OffPool.run {
                try asked.query.isEmpty && asked.days == nil
                    ? HistoryMatches(takes: fetch(store, limit)) : fetchMatches(store, limit, query, asked.days)
            }
            guard generation == lifecycleGeneration, epoch == fetchEpoch, !Task.isCancelled else { return }
            apply(matches, failure: nil, asked: asked)
        } catch {
            guard generation == lifecycleGeneration, epoch == fetchEpoch, !Task.isCancelled else { return }
            apply(nil, failure: error.localizedDescription, asked: asked)
        }
    }

    /// Whatever was asked for before this can no longer apply.
    private func dropReadsInFlight() {
        lifecycleGeneration += 1
        reloadTask?.cancel()
        dropSavedScan()
    }

    private func clearRows() {
        answered = nil
        plainWords = []
        records = []
        textTakes = []
        recordings = []
        takes = []
    }

    /// Rows read for another range never show under this one: the range changed, or the day did.
    private func dropRowsFromOtherDays() {
        let asked = asked
        guard answered?.days != asked.days, asked.days != nil || !asked.query.isEmpty else { return }
        stopPlayback()
        clearRows()
    }

    /// The screen locked or slept. A read still out is dropped and the list read again.
    private func screenWentAway() {
        dropReadsInFlight()
        if isActive { observe() }
    }

    /// Today, and every range that goes by it, may have moved on.
    private func dayChanged() {
        guard range != .anyTime else { return }
        dropReadsInFlight()
        if isActive { observe() }
    }

    private func observe() {
        observation?.cancel()
        observation = nil
        observationGeneration += 1
        let generation = observationGeneration
        scannedAudioKey = nil
        stopSavedObservation()
        dropRowsFromOtherDays()
        guard let store else { return }
        let asked = asked
        observation = observeMatches(
            store, visibleLimit + 1, query, asked.days,
            { [weak self] error in
                Log.app.error("home log observation failed: \(error.localizedDescription, privacy: .public)")
                MainActor.assumeIsolated {
                    guard let self, self.isActive, generation == self.observationGeneration else { return }
                    if self.repairDamagedSearchIndex(after: error, store: store) { return }
                    self.apply(nil, failure: error.localizedDescription, asked: asked)
                }
            },
            { [weak self] matches in
                MainActor.assumeIsolated {
                    guard let self, self.isActive, generation == self.observationGeneration else { return }
                    // A read that started before this write must not put the old rows back.
                    self.fetchEpoch += 1
                    self.apply(matches, failure: nil, asked: asked)
                    // Most commits of a take change nothing the audio scan reads, so only a change to the takes' audio rescans.
                    let key = matches.takes.map { AudioKey(id: $0.id, audioPath: $0.audioPath) }
                    guard key != self.scannedAudioKey else { return }
                    self.scannedAudioKey = key
                    self.scheduleSavedScan()
                }
            })
        startSavedObservation(generation: generation)
    }

    /// A search that ran into a damaged search index rebuilds it off the main thread and observes again, once per query, so
    /// Home doesn't sit on an error until the text changes. Returns whether a repair started.
    private func repairDamagedSearchIndex(after error: Error, store: TranscriptStore) -> Bool {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, TranscriptStore.isCorrupt(error),
            !searchRepairAttempted
        else { return false }
        searchRepairAttempted = true
        let generation = observationGeneration
        Task { @MainActor [weak self] in
            _ = try? await OffPool.run { try store.repairSearchIndex() }
            guard let self, self.isActive, generation == self.observationGeneration else { return }
            self.observe()
        }
        return true
    }

    /// Watches the rows the saved-recordings scan lists, and archive purges, which change files without a row changing.
    private func startSavedObservation(generation: Int) {
        savedObservationSettled = false
        savedObservation = observeSaved(
            { [weak self] in
                guard let self, self.isActive, generation == self.observationGeneration else { return }
                // The first delivery is the current state, which the page's own load already scans.
                guard self.savedObservationSettled else { self.savedObservationSettled = true; return }
                self.forgetExpiredText()
                self.scheduleSavedScan()
            },
            { error in
                Log.app.error("home saved recordings observation failed: \(error.localizedDescription, privacy: .public)")
            })
        purgeObserver = purgeCenter.addObserver(
            forName: .savedRecordingsMayHaveChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, generation == self.observationGeneration else { return }
                self.scheduleSavedScan()
            }
        }
        let moved: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, generation == self.observationGeneration else { return }
                self.dayChanged()
            }
        }
        for name in [Notification.Name.NSCalendarDayChanged, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            clockObservers.append((purgeCenter, purgeCenter.addObserver(forName: name, object: nil, queue: .main, using: moved)))
        }
        clockObservers.append(
            (wakeCenter, wakeCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main, using: moved)))
    }

    private func stopSavedObservation() {
        savedObservation?.cancel()
        savedObservation = nil
        if let purgeObserver { purgeCenter.removeObserver(purgeObserver) }
        purgeObserver = nil
        for (center, token) in clockObservers { center.removeObserver(token) }
        clockObservers = []
    }

    /// An audio scan in flight may still hold old text. Drop its result and check text without waiting for the scan.
    private func forgetExpiredText() {
        savedGeneration += 1
        cancelSavedTextCheck()
        let ids = recordings.compactMap { $0.rawText == nil ? nil : $0.id }
        guard let store, !ids.isEmpty else { return }
        let fetch = fetchSavedTextIDs
        savedTextCheck = Task { @MainActor [weak self] in
            let remaining = await OffPool.run {
                OffPool.isCancelled ? Set<String>() : ((try? fetch(store, ids)) ?? [])
            }
            guard let self, !Task.isCancelled else { return }
            self.savedTextCheck = nil
            let expired = Set(ids).subtracting(remaining)
            guard !expired.isEmpty else { return }
            for index in self.recordings.indices where expired.contains(self.recordings[index].id) {
                self.recordings[index].rawText = nil
            }
            self.rebuild()
        }
    }

    private func cancelSavedTextCheck() {
        savedTextCheck?.cancel()
        savedTextCheck = nil
    }

    /// One scan at a time. A trigger that arrives while one runs queues a single follow-up instead of starting another.
    private func scheduleSavedScan() {
        // A batch delete scans once, when it is done.
        guard !isDeletingSelection else { return }
        if savedScanActive { savedScanPending = true; return }
        savedScanActive = true
        savedTask = Task { @MainActor [weak self] in
            // A batch that began since this was queued scans for itself when it ends.
            while let self, !self.isDeletingSelection {
                self.savedScanPending = false
                await self.refreshSaved()
                if !self.savedScanPending { break }
            }
            self?.savedScanActive = false
        }
    }

    /// Makes the scan in flight worthless, for a change it would not have seen, and forgets any queued follow-up. It still
    /// runs to its end, so another never starts beside it.
    private func dropSavedScan() {
        savedGeneration += 1
        savedScanPending = false
    }

    private func apply(_ matches: HistoryMatches?, failure: String?, asked: Asked) {
        records = (matches?.takes ?? []).filter { !batchDeleted.contains($0.id) }
        textTakes = Self.takes(from: records)
        plainWords = matches?.plainWords ?? []
        answered = asked
        hasLoaded = true
        error = failure
        rebuild()
        refreshRecoverability()
    }

    /// Only the latest call applies: an older scan that finishes after a newer one started is dropped.
    private func refreshSaved() async {
        savedGeneration += 1
        let generation = savedGeneration
        // Finish checking the current cache before a fresh audio snapshot can replace it.
        while let check = savedTextCheck { await check.value }
        guard generation == savedGeneration, !Task.isCancelled else { return }
        let rows = records
        do {
            // A search only shows the rows it matched, and their kept audio comes from those rows.
            let unfinished = try await (trimmedQuery.isEmpty ? saved() : [])
            let finished = await completedAudio(rows)
            guard generation == savedGeneration, !Task.isCancelled else { return }
            attach(unfinished + finished)
        } catch {
            Log.app.error("home saved recordings unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Newest first. Secure rows are dropped, and so are blank transcripts unless the take still has audio: text retention
    /// clears the text of a take whose recording is kept, and that row stays as an audio-only take.
    static func takes(from records: [TakeRecord]) -> [HomeTake] {
        records
            .filter { $0.isSecure != true && (hasText($0) || $0.audioPath != nil) }
            .sorted { $0.startedAt > $1.startedAt }
            .map { record in
                HomeTake(
                    id: record.id, startedAt: Date(timeIntervalSince1970: record.startedAt),
                    text: hasText(record) ? record.finalText : nil, appName: record.appName,
                    rawText: rawText(of: record), rerunText: hasText(record) ? record.rerunText : nil,
                    importedFrom: record.importedFrom, day: record.localDay)
            }
    }

    private static func hasText(_ record: TakeRecord) -> Bool {
        !(record.finalText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// What the engine heard, when it differs from the final text.
    private static func rawText(of record: TakeRecord) -> String? {
        record.rawText.flatMap { $0.isEmpty || $0 == record.finalText ? nil : $0 }
    }

    /// Saved audio joins its take by id. A saved recording with no transcript becomes its own take, in date order.
    func attach(_ found: [RecoverableDictation]) {
        recordings = found
        rebuild()
        refreshRecoverability()
    }

    private func rebuild() {
        var byID = Dictionary(recordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // An audio-only take whose recording is gone has nothing to show, so it waits for its audio to attach.
        var merged = textTakes.compactMap { take -> HomeTake? in
            var take = take
            take.recoverable = byID.removeValue(forKey: take.id)
            return take.text == nil && take.recoverable == nil ? nil : take
        }
        let range = days
        for recording in byID.values where trimmedQuery.isEmpty {
            // A recording with no row has no stored day, so it goes by the day here.
            if let range, !range.contains(recording.day ?? HistoryRange.day(for: recording.startedAt, calendar: calendar())) {
                continue
            }
            merged.append(
                HomeTake(
                    id: recording.id, startedAt: recording.startedAt, text: nil, appName: nil, recoverable: recording,
                    rawText: recording.rawText, day: recording.day))
        }
        let sorted = merged.sorted { $0.startedAt > $1.startedAt }
        // The store's own extra row, because rows whose audio is gone draw nothing.
        let more = sorted.count > visibleLimit || records.count > visibleLimit
        if moreRows != more { moreRows = more }
        let next = Array(sorted.prefix(visibleLimit))
        if next != takes { takes = next }
        if let playingID, !next.contains(where: { $0.id == playingID && $0.recoverable != nil }) { stopPlayback() }
    }

    /// Shows another page of older takes. While active the observation restarts at the new limit and delivers at once.
    func loadOlder() {
        guard hasMore else { return }
        visibleLimit += Self.limit
        fetchEpoch += 1
        if isActive { observe() }
    }

    /// `drawn` if the store still holds it, so text that expired or changed since the row was drawn is never copied, and the
    /// row is brought up to date instead. With no store there is nothing to ask.
    private func storedText(_ id: String, _ drawn: String?, _ read: (TakeRecord) -> String?) -> String? {
        guard let drawn else { return nil }
        guard let store else { return drawn }
        let record: TakeRecord?
        do { record = try store.take(id: id) } catch { return nil }
        if record.flatMap(read) == drawn { return drawn }
        redraw(id, from: record)
        return nil
    }

    /// Draws one take again from its row as stored now, so a button for text that is gone goes with it.
    private func redraw(_ id: String, from record: TakeRecord?) {
        records = records.compactMap { $0.id == id ? record : $0 }
        textTakes = Self.takes(from: records)
        for index in recordings.indices where recordings[index].id == id { recordings[index].rawText = record?.rawText }
        if lastCopiedID == id { lastCopiedID = nil }
        rebuild()
    }

    /// Returns whether it copied, like `copyRaw` and `copyRerun`.
    @discardableResult
    func copy(_ take: HomeTake) -> Bool {
        guard let text = storedText(take.id, take.text, \.finalText) else { return false }
        copyText(text)
        markCopied(take.id)
        return true
    }

    /// Shows the Copied state, then clears it two seconds later unless another copy has replaced it.
    private func markCopied(_ id: String) {
        lastCopiedID = id
        copiedTask?.cancel()
        copiedTask = Task { @MainActor [weak self] in
            guard let wait = self?.delay else { return }
            await wait(.seconds(2))
            guard !Task.isCancelled, let self, self.lastCopiedID == id else { return }
            self.lastCopiedID = nil
        }
    }

    /// Whether the empty list is one nothing has been added to yet, or one still loading for the first time.
    var showsFirstTimeOutline: Bool {
        error == nil && !hasMore && trimmedQuery.isEmpty && range == .anyTime
            && (answered == Asked(query: "", days: nil) || !hasLoaded)
    }

    /// What the page says when there are no takes to list. Empty while the first load is out.
    var emptyMessage: String {
        if let error { return error }
        let asked = asked
        if hasMore { return "Nothing to show in the newest takes." }
        if !asked.query.isEmpty {
            return answered == asked ? Self.noMatch(asked.query, rangePhrase) : "Searching…"
        }
        if asked.days != nil {
            return answered == asked ? "No takes\(rangePhrase)." : "Searching…"
        }
        guard let answered else { return hasLoaded ? "Searching…" : "" }
        // A range just left, or a search just cleared with its answer still up.
        if answered.days != nil { return "Searching…" }
        return answered.query.isEmpty
            ? "No takes yet. Use your shortcut and talk, and they land here." : Self.noMatch(answered.query, "")
    }

    private static func noMatch(_ query: String, _ range: String) -> String { "No takes match \(quoted(query))\(range)." }

    private static func quoted(_ words: String) -> String { "\u{201C}\(words)\u{201D}" }

    /// The line above the list when a plain question was searched again on fewer words.
    var plainWordsLine: String? {
        guard answered?.query == trimmedQuery, !takes.isEmpty, let last = plainWords.last else { return nil }
        let rest = plainWords.dropLast().map(Self.quoted).joined(separator: ", ")
        return "Searched again for " + (rest.isEmpty ? Self.quoted(last) : "\(rest) and \(Self.quoted(last))")
    }

    /// What the date menu shows.
    var rangeLabel: String {
        guard case .dates(let days) = range else { return range.menuTitle }
        let (first, last) = words(days)
        return first == last ? first : "\(first) – \(last)"
    }

    /// The range as the end of a sentence, with its leading space. Empty for Any time.
    private var rangePhrase: String {
        switch range {
        case .anyTime: return ""
        case .dates(let days):
            let (first, last) = words(days)
            return first == last ? " on \(first)" : " from \(first) to \(last)"
        default: return " " + range.menuTitle.lowercased()
        }
    }

    /// The picked days as words. The year shows unless both days are in this one.
    private func words(_ days: HistoryDays) -> (String, String) {
        let here = calendar()
        let fixed = HistoryRange.dayCalendar(here)
        let today = HistoryRange.date(for: HistoryRange.day(for: now(), calendar: here)) ?? now()
        let dates = [days.first, days.last].map { HistoryRange.date(for: $0) ?? today }
        let sameYear = dates.allSatisfy { fixed.isDate($0, equalTo: today, toGranularity: .year) }
        let style = Date.FormatStyle(locale: fixed.locale ?? .current, calendar: fixed, timeZone: fixed.timeZone)
            .month(.abbreviated).day()
        let words = dates.map { $0.formatted(sameYear ? style : style.year()) }
        return (words[0], words[1])
    }

    /// A finished search found nothing.
    var showsClearSearch: Bool { error == nil && takes.isEmpty && !trimmedQuery.isEmpty && answered == asked }

    func clearSearch() {
        searchText = ""
        // The field can already be empty while a query still holds, and then setting it changes nothing.
        query = ""
    }

    /// Copies what the engine heard before cleanup, through the same path and Copied state as `copy`.
    @discardableResult
    func copyRaw(_ take: HomeTake) -> Bool {
        guard let raw = storedText(take.id, take.rawText, \.rawText) else { return false }
        copyText(raw)
        markCopied(take.id)
        return true
    }

    @ObservationIgnored var rerunAudio: (@MainActor (RecoverableDictation, TakeRerunOptions) async throws -> String)?
    private(set) var rerunningID: String?

    @discardableResult
    func copyRerun(_ take: HomeTake) -> Bool {
        guard let drawn = takes.first(where: { $0.id == take.id })?.rerunText, drawn == take.rerunText,
            let text = storedText(take.id, drawn, \.rerunText)
        else { return false }
        copyText(text)
        return true
    }

    enum RerunError: LocalizedError {
        case noAudio, busy, changed, empty

        var errorDescription: String? {
            switch self {
            case .noAudio: "This take has no saved audio."
            case .busy: "Finish the current task before running this take again."
            case .changed: "The original transcript is no longer available."
            case .empty: "No speech was found. Your previous text is unchanged."
            }
        }
    }

    func rerun(_ id: String, options: TakeRerunOptions) async throws {
        guard let store, let take = takes.first(where: { $0.id == id }), let original = take.text else { throw RerunError.changed }
        guard let audio = take.recoverable, audio.isCompleted else { throw RerunError.noAudio }
        guard let rerunAudio, rerunningID == nil, canRecover(), !isClearing, !deletingIDs.contains(id), !isInserting(id) else { throw RerunError.busy }
        rerunningID = id
        defer { rerunningID = nil }
        stopPlayback()
        let text = try await rerunAudio(audio, options)
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RerunError.empty }
        guard self.store === store, !isClearing, !deletingIDs.contains(id),
            takes.contains(where: { $0.id == id && $0.text == original && $0.recoverable == audio })
        else { throw RerunError.changed }
        let saved = try await OffPool.run { try store.saveRerun(id: id, original: original, text: text) }
        guard saved else { throw RerunError.changed }
        await loadText()
    }

    func recover(_ take: HomeTake) {
        guard let recording = take.recoverable, canRecover(), !deletingIDs.contains(take.id) else { return }
        stopPlayback()
        recoverTake(recording)
    }

    func togglePlayback(_ take: HomeTake) {
        if playingID == take.id { stopPlayback(); return }
        stopPlayback()
        guard canPlay(), !deletingIDs.contains(take.id), let recording = take.recoverable else { return }
        playbackError = nil
        if audioPlayer == nil { audioPlayer = HistoryAudioPlayer() }
        let generation = playbackGeneration
        playingID = take.id
        do {
            try audioPlayer?.play(recording.audioURL) { [weak self] success in
                guard let self, self.playbackGeneration == generation else { return }
                self.playingID = nil
                if !success { self.playbackError = "Couldn’t play this recording. Its audio may have expired or become unavailable." }
            }
        } catch {
            stopPlayback()
            playbackError = "Couldn’t play this recording. Its audio may have expired or become unavailable."
        }
    }

    /// First click arms the confirm, a second click on the same take within three seconds deletes it.
    func requestDelete(_ take: HomeTake) {
        guard !isDeletingSelection, !isClearing else { return }
        let id = take.id
        if confirmingDeleteID == id {
            cancelConfirm()
            Task { @MainActor [weak self] in _ = await self?.delete(id) }
            return
        }
        cancelConfirm()
        confirmingDeleteID = id
        confirmTask = Task { @MainActor [weak self] in
            guard let wait = self?.delay else { return }
            await wait(.seconds(3))
            guard !Task.isCancelled, let self, self.confirmingDeleteID == id else { return }
            self.confirmingDeleteID = nil
        }
    }

    private func cancelConfirm() {
        confirmTask?.cancel()
        confirmTask = nil
        confirmingDeleteID = nil
    }

    func deleteSelected(_ ids: Set<String>) async -> Set<String> {
        guard !isDeletingSelection, !isClearing else { return [] }
        let selected = takes.map(\.id).filter { ids.contains($0) }
        guard !selected.isEmpty else { return [] }
        cancelConfirm()
        isDeletingSelection = true
        var removed: Set<String> = []
        var firstError: String?
        for id in selected {
            if await delete(id) {
                removed.insert(id)
            } else if firstError == nil {
                firstError = deleteError ?? "Try again when Mouthtype is ready."
            }
        }
        isDeletingSelection = false
        batchDeleted = []
        // An open page's new observation asks for the scan with its first read. A closed one has to be asked here.
        if isActive { observe() } else { scheduleSavedScan() }
        if let firstError {
            let remaining = selected.count - removed.count
            deleteError =
                remaining == 1
                ? "1 selected take wasn’t deleted. \(firstError)"
                : "\(remaining) selected takes weren’t deleted. \(firstError)"
        }
        return removed
    }

    /// Hard delete: the row, its text, its audio. Returns whether it went. Refused while that take is being recovered.
    @discardableResult
    func delete(_ id: String) async -> Bool {
        guard let store, !isClearing else { return false }
        deleteError = nil
        guard !isRecovering(id) else {
            deleteError = "This take is being recovered. Try again when it finishes."
            return false
        }
        guard !isInserting(id) else {
            deleteError = "This take is being inserted. Try again when it finishes."
            return false
        }
        guard deletingIDs.insert(id).inserted else { return false }
        defer { deletingIDs.remove(id) }
        beforeDelete(id)
        if playingID == id { stopPlayback() }
        let archive = archive
        let remove = deleteTake
        do {
            try await OffPool.run { try remove(store, id, archive) }
        } catch {
            deleteError = "Couldn’t delete this take: \(error.localizedDescription)"
            deleteFailed(id)
            return false
        }
        if lastCopiedID == id { lastCopiedID = nil }
        // Anything read or scanned before the delete still has the take in it.
        fetchEpoch += 1
        dropSavedScan()
        if isDeletingSelection { batchDeleted.insert(id) }
        records.removeAll { $0.id == id }
        textTakes.removeAll { $0.id == id }
        recordings.removeAll { $0.id == id }
        rebuild()
        refreshRecoverability()
        // The live list may still have a read from before on its way. A new observation leaves it behind.
        if isActive, !isDeletingSelection { observe() }
        afterDelete(id)
        return true
    }

    /// Wipes every take's text and archived audio. Stats, streaks and trophies keep their totals (see
    /// `TranscriptStore.clearHistory`). Refused while a dictation or recovery is running. Returns whether it went.
    @discardableResult
    func clearHistory() async -> Bool {
        guard let store, !isClearing else { return false }
        clearError = nil
        guard !meetingInProgress() else {
            clearError = "Stop the meeting recording before clearing history."
            return false
        }
        guard !isDeletingSelection, deletingIDs.isEmpty, canClear() else {
            clearError = "Mouthtype is busy. Try again when the current dictation finishes."
            return false
        }
        isClearing = true
        clearingChanged(true)
        defer {
            isClearing = false
            clearingChanged(false)
        }
        stopPlayback()
        cancelConfirm()
        let archive = archive
        let meetings = meetingStore
        await meetingRecovery()
        do {
            // Meetings first, so one that can't be removed leaves the history for a retry.
            try await OffPool.run {
                try meetings?.removeAll()
                try store.clearHistory(archive: archive)
            }
        } catch {
            clearError = "Couldn’t clear history: \(error.localizedDescription)"
            return false
        }
        lastCopiedID = nil
        // Anything read or scanned before the clear still has the takes in it.
        fetchEpoch += 1
        dropSavedScan()
        records = []
        textTakes = []
        recordings = []
        rebuild()
        refreshRecoverability()
        if isActive { observe() }
        afterClear()
        return true
    }

    /// Writes the history export to `url`. Returns whether it went; the reason is in `exportError` when it didn't.
    @discardableResult
    func exportHistory(to url: URL) async -> Bool {
        guard store != nil, !isExporting else { return false }
        exportError = nil
        isExporting = true
        defer { isExporting = false }
        do {
            // Read, format and write in one off-main step, so a long history never builds its Markdown on the main actor.
            guard let store else { throw CocoaError(.fileNoSuchFile) }
            try await OffPool.run {
                try Data(HistoryExport.markdown(try store.exportableTakes()).utf8).write(to: url, options: .atomic)
            }
            return true
        } catch {
            exportError = "Couldn’t export history: \(error.localizedDescription)"
            return false
        }
    }

    func stopPlayback() {
        playbackGeneration += 1
        audioPlayer?.stop()
        playingID = nil
    }
}

extension HistoryRange {
    /// The ranges the date menu lists, before Choose dates.
    static let presets: [HistoryRange] = [.anyTime, .today, .yesterday, .thisWeek, .lastWeek, .thisMonth, .lastMonth]

    var menuTitle: String {
        switch self {
        case .anyTime: "Any time"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .thisWeek: "This week"
        case .lastWeek: "Last week"
        case .thisMonth: "This month"
        case .lastMonth: "Last month"
        case .dates: "Choose dates"
        }
    }
}

extension Notification.Name {
    /// Posted after an audio purge removed files, which changes what Saved Recordings lists without necessarily changing a row.
    static let savedRecordingsMayHaveChanged = Notification.Name("com.codeswhat.mouthtype.savedRecordingsMayHaveChanged")
}
