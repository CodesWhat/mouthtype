import Foundation
import MouthtypeCore
import Observation

/// The state behind the Settings history rows and the history import sheet. The file is read, checked and written off the
/// main thread, and nothing is written until Import.
@MainActor @Observable final class HistoryImportModel {
    enum Phase: Equatable {
        case reading, preview, importing
        case done(added: Int)
        case failed
    }

    private enum Outcome: Sendable {
        case changed(HistoryImportPlan)
        case added(Int)
    }

    @ObservationIgnored private unowned let settings: SettingsModel
    var showing = false
    private(set) var source = HistoryImportSource.voiceInk
    private(set) var fileName = ""
    private(set) var phase = Phase.reading
    private(set) var plan: HistoryImportPlan?
    /// Why the file was refused or the import failed.
    private(set) var error: String?
    /// Says the preview was worked out again since it was last shown.
    private(set) var notice: String?
    /// The limit the preview's "too old" count was worked out with.
    private(set) var textAge = TextRetentionAge.forever
    private(set) var isCancelling = false
    private(set) var importedCount = 0
    private(set) var removeError: String?
    private(set) var isRemoving = false
    /// True while an import or a removal is writing.
    private(set) var isWriting = false
    @ObservationIgnored private var file: HistoryImportFile?
    @ObservationIgnored private var generation = 0
    /// The work in flight, readable so a test can wait for it.
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored var now: @Sendable () -> Date = { Date() }
    /// Read when an import is confirmed, so it follows the Mac's time zone.
    @ObservationIgnored var timeZone: @MainActor () -> TimeZone = { .current }
    /// Why history can't be written right now because of work outside it, or nil. A dictation or recovery in flight.
    @ObservationIgnored var blocker: @MainActor () -> String? = { nil }
    /// Called with true before an import or a removal writes and false when it ends, so dictation and recovery can't
    /// start in the gap. A take started then would wait on the write with the microphone open.
    @ObservationIgnored var writingChanged: @MainActor (Bool) -> Void = { _ in }

    init(settings: SettingsModel) {
        self.settings = settings
    }

    var isImporting: Bool { phase == .importing }
    var canImport: Bool { phase == .preview && plan?.takes.isEmpty == false }
    /// Why no file should be read either: history is being cleared or imported takes removed. Nil otherwise.
    var historyBusyReason: String? {
        if settings.home.isClearing { return "Wait for history to finish clearing." }
        return isRemoving ? "Wait for the imported takes to be removed." : nil
    }
    /// Why Import and Remove can't start now, or nil. Reading a file and previewing it never wait for a dictation.
    var writeBlockReason: String? { historyBusyReason ?? blocker() }

    private func setWriting(_ writing: Bool) {
        isWriting = writing
        writingChanged(writing)
    }

    /// Reads the picked file and shows what an import would add.
    func preview(fileURL: URL, source: HistoryImportSource) {
        guard !isImporting else { return }
        reset()
        self.source = source
        fileName = fileURL.lastPathComponent
        showing = true
        if let reason = historyBusyReason {
            phase = .failed
            error = reason
            return
        }
        guard let store = settings.home.store else {
            phase = .failed
            error = "History is unavailable, so nothing can be imported."
            return
        }
        textAge = settings.textRetention
        let age = textAge
        let instant = now()
        let mine = generation
        task = Task { [weak self] in
            do {
                let (file, plan) = try await OffPool.run {
                    let file = try HistoryImport.read(fileURL, source: source, now: instant, isCancelled: { OffPool.isCancelled })
                    return (file, try store.planHistoryImport(file, textCutoff: age.cutoff(at: instant)))
                }
                guard let self, self.generation == mine else { return }
                self.file = file
                self.plan = plan
                self.phase = .preview
            } catch {
                guard let self, self.generation == mine else { return }
                self.phase = .failed
                self.error = error.localizedDescription
            }
        }
    }

    /// Adds the takes on screen. When history or the text limit changed since they were listed, shows the new list instead.
    func confirmImport() {
        guard canImport, writeBlockReason == nil, let file, let shown = plan, let store = settings.home.store else { return }
        // Set in the same main-actor turn as the check above, so nothing can start in between.
        setWriting(true)
        phase = .importing
        error = nil
        notice = nil
        textAge = settings.textRetention
        let age = textAge
        let instant = now()
        let zone = timeZone()
        let mine = generation
        // Held apart from the model, so the write is reported over even if the model has gone.
        let writingEnded = writingChanged
        task = Task { [weak self] in
            let result: Result<Outcome, any Error>
            do {
                result = .success(
                    try await OffPool.run { () -> Outcome in
                        let fresh = try store.planHistoryImport(file, textCutoff: age.cutoff(at: instant))
                        guard fresh == shown else { return .changed(fresh) }
                        return .added(
                            try store.importHistory(
                                fresh.takes, source: fresh.source, timeZone: zone, isCancelled: { OffPool.isCancelled }))
                    })
            } catch {
                result = .failure(error)
            }
            guard let self else { return writingEnded(false) }
            // Said once, as soon as the write has stopped: a removal started later has its own.
            self.setWriting(false)
            guard self.generation == mine else { return }
            switch result {
            case .success(.changed(let fresh)):
                self.plan = fresh
                self.phase = .preview
                self.notice = "Your history or its text limit changed. Check the list again, then import."
                if self.isCancelling { self.close() }
            case .success(.added(let added)):
                // A cancel that came too late still says what went in.
                self.isCancelling = false
                self.phase = .done(added: added)
                await self.refreshCount()
            case .failure(is CancellationError):
                self.close()
            case .failure(let error):
                self.isCancelling = false
                self.phase = .preview
                self.error = "Nothing was imported. \(error.localizedDescription)"
            }
        }
    }

    /// Closes the sheet. During an import it asks the write to stop and stays open until it has, so the sheet never says
    /// nothing was added when something was.
    func cancel() {
        if isImporting {
            isCancelling = true
            task?.cancel()
        } else {
            close()
        }
    }

    private func close() {
        showing = false
        reset()
    }

    private func reset() {
        generation += 1
        task?.cancel()
        task = nil
        file = nil
        plan = nil
        error = nil
        notice = nil
        isCancelling = false
        fileName = ""
        phase = .reading
    }

    /// Counts the imported takes, which decides whether the remove row shows.
    func refreshCount() async {
        guard let store = settings.home.store else {
            importedCount = 0
            return
        }
        let count = try? await OffPool.run { try store.importedTakeCount() }
        if let count, settings.home.store === store { importedCount = count }
    }

    func removeImported() async {
        guard let store = settings.home.store, !isRemoving, !isImporting else { return }
        removeError = writeBlockReason
        guard removeError == nil else { return }
        isRemoving = true
        setWriting(true)
        do {
            _ = try await OffPool.run { try store.removeImportedHistory() }
        } catch {
            removeError = "Couldn\u{2019}t remove the imported history: \(error.localizedDescription)"
        }
        setWriting(false)
        isRemoving = false
        await refreshCount()
    }
}
