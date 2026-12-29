import Foundation
import Observation
import MouthtypeCore

/// At launch, offers the newest dictation a crash or quit cut off, if its audio is still on disk. Recover runs the
/// audio through the normal transcribe and clean steps and shows the text on a card with Copy; it never pastes, since
/// the focus at launch isn't where the dictation was meant to go. Every row found is ended as failed ("interrupted")
/// before anything is offered, so no later launch offers it again.
@MainActor
@Observable
final class CrashRecovery {
    private let store: TranscriptStore
    private let archive: AudioArchive
    private let pipeline: DictationPipeline
    private let cards: any DictationCards
    private let pill: any DictationPill
    private let clock: any DictationClock
    private let launchedAt: Date
    private(set) var offered: RecoverableDictation?
    private(set) var isRecovering = false
    /// The take a Recover is running on right now.
    private(set) var recoveringID: String?
    var onFinished: (@MainActor () -> Void)?
    var canRecover: @MainActor () -> Bool = { true }

    init(
        store: TranscriptStore, archive: AudioArchive, pipeline: DictationPipeline, cards: any DictationCards,
        pill: any DictationPill, clock: any DictationClock, launchedAt: Date
    ) {
        self.store = store
        self.archive = archive
        self.pipeline = pipeline
        self.cards = cards
        self.pill = pill
        self.clock = clock
        self.launchedAt = launchedAt
    }

    /// Cleans up password takes a crash cut off. Unlike the offer it needs no speech model.
    func scrubSecureTakes() async {
        let store = store, archive = archive, launchedAt = launchedAt
        do {
            try await Task.detached {
                try DictationRecovery.scrubSecureTakes(store: store, archive: archive, launchedAt: launchedAt)
            }.value
        } catch {
            Log.app.error("secure take scrub failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// Looks once; raises the card for the newest recoverable dictation. Returns what the scan found.
    @discardableResult
    func offerIfNeeded() async -> RecoveryScan? {
        let store = store, archive = archive, launchedAt = launchedAt, now = clock.now()
        let scan: RecoveryScan
        do {
            scan = try await Task.detached {
                try DictationRecovery.scan(store: store, archive: archive, now: now, launchedAt: launchedAt)
            }.value
        } catch {
            Log.app.error("recovery scan failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        Log.app.info("recovery: \(scan.newest == nil ? "nothing" : "1") to offer, \(scan.olderCount) older kept, \(scan.lostCount) without audio")
        guard let newest = scan.newest else { return scan }
        offered = newest
        cards.present(
            .recoverOffer(seconds: newest.seconds, ago: max(0, now.timeIntervalSince(newest.startedAt)), older: scan.olderCount),
            actions: [
                .recover: { [weak self] in Task { await self?.recover() } },
                .discard: { [weak self] in Task { await self?.discard() } },
            ]
        )
        return scan
    }

    func rerun(_ item: RecoverableDictation, options: TakeRerunOptions) async throws -> String {
        guard !isRecovering, canRecover() else { throw HomeLogModel.RerunError.busy }
        isRecovering = true
        recoveringID = item.id
        defer { isRecovering = false; recoveringID = nil; onFinished?() }
        if let cutoff = TextRetentionPreference.load().cutoff(at: clock.now()), item.startedAt < cutoff {
            throw HomeLogModel.RerunError.changed
        }
        let result = try await pipeline.rerun(item, options: options)
        if let cutoff = TextRetentionPreference.load().cutoff(at: clock.now()), item.startedAt < cutoff {
            throw HomeLogModel.RerunError.changed
        }
        return result
    }

    /// The card's Recover.
    func recover() async {
        guard !isRecovering, let item = offered else { return }
        // A stale offer for a take that already finished must not reopen its row.
        if item.isOrphan, let row = try? store.dictation(id: item.id), [.inserted, .cancelled].contains(row.status) {
            offered = nil
            onFinished?()
            return
        }
        guard canRecover() else {
            presentOffer(item, header: "Recovery is waiting\nFinish dictating or retry the speech model first.")
            return
        }
        isRecovering = true
        recoveringID = item.id
        defer { isRecovering = false; recoveringID = nil; onFinished?() }
        offered = nil
        // A finished take keeps its row as it was: a closed session turns every store write into a no-op.
        var session = DictationSession(id: item.id, startedAt: item.startedAt, keyDownAt: clock.nowNanos(), rowOpen: rowOpen(for: item))
        // The take is read in the language it was recorded in, not whatever the setting says today.
        if let cutoff = TextRetentionPreference.load().cutoff(at: clock.now()), item.startedAt < cutoff { session.textExpired = true }
        session.languageRequest = Self.languageRequest(for: item)
        pill.showProcessing(cancellable: false)
        do {
            let url = item.audioURL
            let samples = try await Task.detached { try AudioArchive.read(contentsOf: url) }.value
            let audioMs = Double(samples.count) * 1000 / AudioCapture.targetSampleRate
            let audio = CapturedAudio(
                samples: samples, sampleRate: AudioCapture.targetSampleRate, deviceUID: nil, deviceName: nil,
                deviceTransport: "recovered", firstSampleMs: 0, firstNonzeroMs: 0, captureStartMs: 0, audioMs: audioMs
            )
            var voicedMs: Double?
            if item.isPartial {
                // Only the in-progress copy exists: write the archived WAV and the capture fields it never got.
                voicedMs = await pipeline.recordCapture(audio, session: session, keyUpMs: Int(audioMs.rounded())).voicedMs
            } else {
                voicedMs = AudioFeatures.compute(samples: samples, sampleRate: Int(AudioCapture.targetSampleRate)).voicedMs
            }
            // The take's engine may not be the one loaded this session; it loads here, after the silence check.
            guard let transcribed = try await pipeline.transcribe(audio, session: session, voicedMs: voicedMs, prepareEngine: true) else {
                pill.showMessage(PillMessage("Nothing to recover", detail: "No speech in the audio"), duration: 3)
                return
            }
            let cleaned = await pipeline.clean(transcribed, inputs: pipeline.cleanupInputs(), context: nil, clipboard: nil)
            guard !cleaned.text.isEmpty else {
                await pipeline.finishEmpty(cleaned, session: session)
                pill.showMessage(PillMessage("Nothing to recover", detail: "No speech in the audio"), duration: 3)
                return
            }
            await pipeline.recordInsertion(
                DeliveryResult(method: .none, outcome: .unknown, focusMoved: false, target: nil, finalText: cleaned.text),
                session: session, cleaned: cleaned
            )
            pill.hide()
            cards.present(.recovered(cleaned.text), takeID: session.id)
        } catch {
            Log.app.error("recovery failed: \(String(describing: error), privacy: .public)")
            await pipeline.finish(session, .failed, errorMessage: DictationRecovery.interruptedMessage)
            // The offer card's header announces the failure, so the pill drops out instead of announcing it a second time.
            pill.hide()
            var retry = item
            let archived = archive.url(for: item.id)
            if FileManager.default.fileExists(atPath: archived.path) {
                retry.audioURL = archived
                retry.isPartial = false
            }
            offered = retry
            presentOffer(retry, header: "Couldn't recover\nThe audio is kept. Try Recover again.")
        }
    }

    func loadSavedRecordings() async throws -> [RecoverableDictation] {
        let store = store, archive = archive, launchedAt = launchedAt
        return try await Task.detached {
            try DictationRecovery.saved(store: store, archive: archive, launchedAt: launchedAt)
        }.value
    }

    /// Watches the rows Saved Recordings lists. Delivers on the main queue, like the store's other observations.
    func observeSavedRecordings(
        onChange: @escaping @MainActor () -> Void, onError: @escaping @MainActor (Error) -> Void
    ) -> TakesObservation {
        store.observeSavedRecordings(
            before: launchedAt,
            onError: { error in MainActor.assumeIsolated { onError(error) } },
            onChange: { MainActor.assumeIsolated { onChange() } })
    }

    /// The kept audio behind finished takes, for the Home log.
    func loadCompletedRecordings(for rows: [TakeRecord]) async -> [RecoverableDictation] {
        let archive = archive
        return await Task.detached { DictationRecovery.completed(rows: rows, archive: archive) }.value
    }

    /// The language the take was recorded in, or the Auto-detect list it was recorded with when none was settled.
    static func languageRequest(for item: RecoverableDictation) -> DictationLanguageRequest? {
        if let language = item.language.flatMap({ DictationLanguage(code: $0) }) { return .explicit(language) }
        let candidates = item.languageCandidates.compactMap { DictationLanguage(code: $0) }
        return candidates.isEmpty ? nil : .auto(candidates: candidates)
    }

    /// Drops the offer for a take that was deleted, so the card's Recover has nothing left to act on.
    func forgetOffer(id: String) {
        if offered?.id == id { offered = nil }
    }

    /// Drops whatever offer is waiting, for a history clear that removed its take and audio.
    func forgetOffer() {
        offered = nil
    }

    func offerSaved(_ item: RecoverableDictation) {
        guard !isRecovering else { return }
        offered = item
        presentOffer(item, header: "Recover a saved dictation?\n\(DeliveryCard.durationText(item.seconds))")
    }

    private func presentOffer(_ item: RecoverableDictation, header: String) {
        var card = DeliveryCard.recoverOffer(seconds: item.seconds, ago: max(0, clock.now().timeIntervalSince(item.startedAt)), older: 0)
        card.header = header
        cards.present(
            card,
            actions: [
                .recover: { [weak self] in Task { await self?.recover() } },
                .discard: { [weak self] in Task { await self?.discard() } },
            ])
    }

    /// Whether the take's row takes writes. A finished take keeps its row as it was. Audio with no row gets one here
    /// (pointing at its WAV when there is one), once: a retry reuses it. Recover and Discard end it and it leaves Saved Recordings; when the
    /// store can't write it, the session stays closed and nothing is written.
    private func rowOpen(for item: RecoverableDictation) -> Bool {
        if item.isCompleted { return false }
        guard item.isOrphan else { return true }
        do {
            // A failed Recover leaves the orphan's row behind and offers the item again: reuse the row it made.
            if try store.dictation(id: item.id) != nil { return true }
            try store.begin(DictationStart(id: item.id, startedAt: item.startedAt))
            if !item.isPartial {
                try store.recordCapture(item.id, CaptureRecord(audioPath: item.audioURL.path))
            }
            return true
        } catch {
            Log.app.error("recovery: no row for saved audio: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// The card's Discard: the row ends as cancelled and the audio stays in the archive.
    func discard() async {
        guard let item = offered else { return }
        offered = nil
        await pipeline.finish(
            DictationSession(id: item.id, startedAt: item.startedAt, keyDownAt: clock.nowNanos(), rowOpen: rowOpen(for: item)), .cancelled
        )
        onFinished?()
    }
}
