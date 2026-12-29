import Foundation
import MouthtypeCore

// The seams the controller and pipeline run against, so the sequencing is tested with fakes.

/// Keeps the display from idle sleep while audio is being recorded: a hands-free take has no key held and no input, and
/// a sleeping display ends it.
@MainActor
protocol RecordingActivityHolding: AnyObject {
    func begin() -> NSObjectProtocol
    func end(_ activity: NSObjectProtocol)
}

@MainActor
final class ProcessRecordingActivity: RecordingActivityHolding {
    func begin() -> NSObjectProtocol {
        ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "Recording a dictation")
    }

    func end(_ activity: NSObjectProtocol) { ProcessInfo.processInfo.endActivity(activity) }
}

@MainActor
protocol DictationCapturing: AnyObject {
    func start(keyDownAtNanos: UInt64) async throws
    func stop() async throws -> CapturedAudio
    /// Like `stop`, but a capture cut short by the input going away is returned instead of thrown.
    func stopSalvaging() async throws -> CapturedAudio
    /// `stopSalvaging` for a caller that blocks the main actor next: the stop doesn't wait for the main actor, so the
    /// microphone isn't held open meanwhile.
    func beginStopSalvaging() -> Task<CapturedAudio, any Error>
    /// `stop` for the same kind of caller.
    func beginStop() -> Task<CapturedAudio, any Error>
    /// What the recording in progress has captured from sample `offset` on, at most `maxCount` samples of it.
    func partialSamples(from offset: Int, maxCount: Int) async -> [Float]
    func previewSnapshot(maxSamples: Int) async -> PreviewAudio
    func setPaused(_ paused: Bool)
    func cancel() async
    /// Fired on the main actor when the input is lost mid-recording.
    var onInterrupted: (@MainActor () -> Void)? { get set }
}

extension DictationCapturing {
    func setPaused(_ paused: Bool) {}
    func previewSnapshot(maxSamples: Int) async -> PreviewAudio { PreviewAudio(samples: [], capturedSampleCount: 0) }
    func stopSalvaging() async throws -> CapturedAudio { try await stop() }
    /// For fakes: this one does wait for the main actor. A real capture gives its own.
    func beginStopSalvaging() -> Task<CapturedAudio, any Error> { Task { try await stopSalvaging() } }
    /// Runs as far as its first wait before returning, so the stop is under way however long the caller then blocks.
    func beginStop() -> Task<CapturedAudio, any Error> { Task.immediate { try await stop() } }
    func partialSamples(from offset: Int, maxCount: Int) async -> [Float] { [] }
    func partialSamples(from offset: Int) async -> [Float] { await partialSamples(from: offset, maxCount: .max) }
    var onInterrupted: (@MainActor () -> Void)? {
        get { nil }
        set {}
    }
}

enum EngineReadiness: Equatable {
    case ready, loading, failed
}

@MainActor
protocol DictationEngine: AnyObject, Sendable {
    var readiness: EngineReadiness { get }
    func transcribe(samples: [Float]) async throws -> Transcription
    /// The same with the take's language. Engines that take a hint override this; the default ignores it.
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription
    func preview(samples: [Float]) async throws -> String?
    func preview(samples: [Float], language: DictationLanguageRequest) async throws -> String?
    func setVocabularyBias(_ bias: VocabularyBias?) async
    /// `settleWithin` is how long a changed vocabulary may hold the call for the engine's model. Nil never waits.
    func setVocabularyBias(_ bias: VocabularyBias?, settleWithin: Duration?) async
    /// Loads the engine a saved take in `language` needs if it isn't ready. Only recovery calls this, so live dictation
    /// never starts a download. Engines that are always ready do nothing.
    func ensurePrepared(for language: DictationLanguageRequest) async throws
    /// Whether the engine a take in `language` reads with is loaded, so it can be transcribed even while a newer selection loads.
    func hasPreparedEngine(for language: DictationLanguageRequest) -> Bool
    /// The engine that would read a take in `language` right now, which may be Whisper standing in for Parakeet. Nil when
    /// that isn't known yet.
    func readingEngineID(for language: DictationLanguageRequest) -> String?
    /// Whether the load in progress is the selection loading the engine a take in `language` reads with, so a take can
    /// wait for it instead of starting a second load.
    func selectionIsLoadingEngine(for language: DictationLanguageRequest) -> Bool
}

extension DictationEngine {
    func preview(samples: [Float]) async throws -> String? { nil }
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        try await transcribe(samples: samples)
    }
    func preview(samples: [Float], language: DictationLanguageRequest) async throws -> String? {
        try await preview(samples: samples)
    }
    /// Engines without a recognition-time hook ignore the bias.
    func setVocabularyBias(_ bias: VocabularyBias?) async {}
    func setVocabularyBias(_ bias: VocabularyBias?, settleWithin: Duration?) async {
        await setVocabularyBias(bias)
    }
    func ensurePrepared(for language: DictationLanguageRequest) async throws {}
    func hasPreparedEngine(for language: DictationLanguageRequest) -> Bool { readiness == .ready }
    func selectionIsLoadingEngine(for language: DictationLanguageRequest) -> Bool { readiness == .loading }
    func readingEngineID(for language: DictationLanguageRequest) -> String? { nil }
}

/// Every write is async so a real store keeps its blocking database calls off the main actor.
protocol DictationStoring: Sendable {
    func begin(_ start: DictationStart) async throws
    func recordCapture(_ id: String, _ record: CaptureRecord) async throws
    func recordTranscription(_ id: String, _ record: TranscriptionRecord) async throws
    func recordInsertion(_ id: String, _ record: InsertionRecord) async throws
    /// The read-back verdict for an insertion already written, with the paste receipt time if the target gave one.
    func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int?) async throws
    func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) async throws
    /// A cancelled row goes back to started, for an Undo that runs it after all.
    func reopen(_ id: String) async throws
    func finish(_ id: String, status: DictationStatus, errorMessage: String?) async throws
    func appendEdits(_ id: String, _ edits: [EditOp]) async throws
    /// Ends a take that started in a secure field without an insertion and scrubs it in one transaction.
    func finishSecure(_ id: String, status: DictationStatus, errorMessage: String?) async throws
    /// Records a secure-field take's outcome and scrubs it in one transaction.
    func finishSecureTake(_ id: String, _ record: InsertionRecord) async throws
    /// Marks a row still under way as a password field's and drops any text it holds.
    func markSecure(_ id: String) async throws
}

extension DictationStoring {
    func finishSecure(_ id: String, status: DictationStatus, errorMessage: String?) async throws {
        try await finish(id, status: status, errorMessage: errorMessage)
    }
    func finishSecureTake(_ id: String, _ record: InsertionRecord) async throws {}
    func markSecure(_ id: String) async throws {}
}

protocol DictationArchiving: Sendable {
    /// Writes the WAV and returns where it landed.
    func archive(samples: [Float], id: String) throws -> URL
    /// Whether a recording in progress is saved as it goes.
    var writesPartials: Bool { get }
    func appendPartial(samples: [Float], id: String) throws
    func readPartial(id: String) throws -> [Float]
    func discardPartial(id: String)
    /// Removes the archived WAV and the in-progress copy.
    func remove(id: String)
}

extension DictationArchiving {
    var writesPartials: Bool { false }
    func appendPartial(samples: [Float], id: String) throws {}
    func readPartial(id: String) throws -> [Float] { [] }
    func discardPartial(id: String) {}
    func remove(id: String) {}
}

/// What a focus read of the lock screen's own password field counts for.
enum LockScreenRule: Sendable {
    /// No answer if the screen is away around the read.
    case whenAway
    /// No answer: the lock itself ended the recording, whatever the system says yet. The take's later reads keep this.
    case away
    /// A password field like any other, and the take is discarded: it started on the lock screen and its start field wasn't
    /// confirmed as ordinary text.
    case counts
}

@MainActor
protocol DictationInserting: AnyObject {
    func snapshotApplication() -> FocusSnapshot
    func snapshotFocus() -> FocusSnapshot
    /// Only the app and focused element: what a key-up records to compare against when the text is ready.
    func snapshotIdentity() -> FocusSnapshot
    /// Whether some app holds Secure Input, as a password field does.
    var isSecureInputEnabled: Bool { get }
    /// The detailed read behind `snapshotFocus()` for the app `base` names, as a blocking closure to run off the main actor
    /// within `budget`. Nil when it can't be read that way; the caller then reads `snapshotFocus()` itself.
    func detailedFocusReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)?
    /// See `FocusReading.websiteHostReader`. The returned closure blocks, so it is run off the main actor.
    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)?
    func deliver(_ text: String, startFocus: FocusSnapshot?) async -> DeliveryResult
    /// The focused field when it is positively a secure (password) field and the screen is back to be read. A failed read, or
    /// Secure Input alone, is not that. Nil when the screen is away, since the field can't be told apart from the lock screen.
    func secureDestination() -> FocusSnapshot?
    /// `snapshotIdentity()` and `secureDestination()` for a take with its own `LockScreenRule`.
    func snapshotIdentity(lockScreen: LockScreenRule) -> FocusSnapshot
    func secureDestination(lockScreen: LockScreenRule) -> FocusSnapshot?
    /// Whether a start read is positively an ordinary text field, and not one on the lock screen.
    func isConfirmedOrdinary(_ read: FocusSnapshot) -> Bool
    /// Whether a start read is of the lock screen's password field with the screen away. `awaySince` is a lock or sleep seen
    /// since the press.
    func isLockScreenStart(_ read: FocusSnapshot, awaySince: Bool) -> Bool
    /// Like `deliver(_:startFocus:)`, holding the text back for a Copy card when delivery's own first read of the focus
    /// differs from `releaseFocus`, what had focus when the key came up.
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?) async -> DeliveryResult
    /// Like the release-focus delivery, also telling the inserter which dictation `text` came from so Paste Last can tie the
    /// two together and deleting that take can tell whether it is holding it.
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?) async -> DeliveryResult
    /// Like the take delivery, also asking `hold` at every point text could leave the app. When it answers true the delivery
    /// stops there and the text waits on a Copy card.
    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool, hold: (@MainActor () -> Bool)?
    ) async -> DeliveryResult
    /// Like the delivery with a `hold`, also never pasting or typing while `keepOut` answers true for the process the keys
    /// would go to: the text then waits on a Copy card. A take that would only be left on the clipboard still is.
    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool, hold: (@MainActor () -> Bool)?, keepOut: (@MainActor (pid_t?) -> Bool)?
    ) async -> DeliveryResult
    /// The focused element with its role, under a short budget.
    func snapshotField() -> FocusSnapshot
    /// A little text either side of the cursor for the cleanup pass, or nil when it can't be read.
    func insertionContext() -> InsertionContext?
    /// The clipboard's text for snippets that use `{clipboard}`, as a blocking closure to run off the main actor. What can
    /// be known without waiting on the app that copied is captured when this is called.
    func clipboardReader() -> @Sendable () -> String?
    /// The serial queue the pasteboard's other reads and writes run on, so a clipboard read goes in line behind them. Nil
    /// when the clipboard has no such queue.
    var clipboardQueue: DispatchQueue? { get }
    /// Hears how the read-back of each paste ended, on the main actor.
    func observeVerification(_ handler: @escaping @MainActor (PasteVerification) -> Void)
    /// Drops any read-back still waiting.
    func cancelVerification()
    /// Queues a Return for the app `result` was pasted into, sent only if the read-back confirms the paste landed and the user
    /// opted the app in or the take ended with a spoken send phrase (`sendRequested`). Only a normal take asks.
    func pressReturnAfterInsert(for result: DeliveryResult, sendRequested: Bool) async
    /// Drops any Return still waiting on a verdict.
    func cancelPendingReturn()
    /// Records a transcript as the last one for Paste Last when it is held back without going through `deliver`.
    func remember(_ text: String)
    /// `remember(_:)` with the dictation the text came from, so deleting that take from History clears Paste Last.
    func remember(_ text: String, take: LastTranscriptTake?)
}

extension DictationInserting {
    func snapshotApplication() -> FocusSnapshot { snapshotFocus() }
    func snapshotIdentity() -> FocusSnapshot { snapshotFocus() }
    func detailedFocusReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)? { nil }
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?) async -> DeliveryResult {
        if let releaseFocus, releaseFocus.hasChanged(to: snapshotFocus()) {
            remember(text)
            return DeliveryResult(
                method: .none, outcome: .failed(DeliveryResult.focusChangedReason), focusMoved: true, target: nil, finalText: text)
        }
        return await deliver(text, startFocus: startFocus)
    }
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?) async -> DeliveryResult {
        await deliver(text, startFocus: startFocus, releaseFocus: releaseFocus)
    }
    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool, hold: (@MainActor () -> Bool)?
    ) async -> DeliveryResult {
        await deliver(text, startFocus: startFocus, releaseFocus: releaseFocus, take: take)
    }
    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool, hold: (@MainActor () -> Bool)?, keepOut: (@MainActor (pid_t?) -> Bool)?
    ) async -> DeliveryResult {
        await deliver(
            text, startFocus: startFocus, releaseFocus: releaseFocus, take: take, sawSecureInput: sawSecureInput, hold: hold)
    }
    func snapshotField() -> FocusSnapshot { snapshotFocus() }
    func secureDestination() -> FocusSnapshot? { nil }
    func snapshotIdentity(lockScreen: LockScreenRule) -> FocusSnapshot { snapshotIdentity() }
    func secureDestination(lockScreen: LockScreenRule) -> FocusSnapshot? { secureDestination() }
    func isConfirmedOrdinary(_ read: FocusSnapshot) -> Bool { read.isConfirmedNormalField }
    func isLockScreenStart(_ read: FocusSnapshot, awaySince: Bool) -> Bool { false }
    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)? { nil }
    func observeVerification(_ handler: @escaping @MainActor (PasteVerification) -> Void) {}
    func cancelVerification() {}
    func pressReturnAfterInsert(for result: DeliveryResult, sendRequested: Bool) async {}
    func cancelPendingReturn() {}
    func remember(_ text: String) {}
    func remember(_ text: String, take: LastTranscriptTake?) { remember(text) }
    func insertionContext() -> InsertionContext? { nil }
    func clipboardReader() -> @Sendable () -> String? { { nil } }
    var clipboardQueue: DispatchQueue? { nil }
    /// The clipboard's text, read off the main actor. Nil when it is empty or the read misses `budget`.
    func clipboardText(budget: TimeInterval) async -> String? {
        let read = clipboardReader()
        return await BoundedBackgroundRead.run(budget: budget, timedOut: nil, queue: clipboardQueue ?? .global(qos: .userInitiated)) { _ in read() }
    }
}

/// The Scratchpad as a dictation sees it.
@MainActor
protocol ScratchpadReceiving: AnyObject {
    /// The app is active, the pad's window is key with no sheet, and its editor has focus.
    var hasFocus: Bool { get }
    /// Moves on at Clear and when the window closes. A take from before goes to a Copy card.
    var generation: Int { get }
    var context: InsertionContext? { get }
    /// Adds `text` after what is there. False when AppKit refuses the edit.
    func insert(_ text: String) -> Bool
    /// A take is on its way to the pad.
    func takeStarted(_ id: String)
    /// The take is over, wherever it went.
    func takeEnded(_ id: String)
}

@MainActor
protocol DictationPill: AnyObject {
    func showRecording()
    /// The locked flavour of the recording pill.
    func showHandsFree()
    /// A line over a locked recording that gives way to the hands-free pill again.
    func showHandsFreeNotice(_ text: String, duration: TimeInterval)
    func showPreview(_ text: String)
    func showProcessing(cancellable: Bool)
    func showMessage(_ message: PillMessage, duration: TimeInterval)
    /// A message over a take still processing; a click on it cancels the take, like the processing pill.
    func showCancellableMessage(_ message: PillMessage, duration: TimeInterval)
    /// A notice that a click acts on, such as one that opens a guide.
    func showClickableMessage(_ message: PillMessage, duration: TimeInterval, onClick: @escaping @MainActor () -> Void)
    func hide()
    /// A message that leaves by itself is up, which a card arriving leaves to run out.
    var hasTimedMessage: Bool { get }
}

extension DictationPill {
    var hasTimedMessage: Bool { false }
    func showPreview(_ text: String) {}
    func showCancellableMessage(_ message: PillMessage, duration: TimeInterval) { showMessage(message, duration: duration) }
    func showClickableMessage(_ message: PillMessage, duration: TimeInterval, onClick: @escaping @MainActor () -> Void) {
        showMessage(message, duration: duration)
    }
    func showMessage(_ text: String, duration: TimeInterval) {
        showMessage(PillMessage(text), duration: duration)
    }
}

protocol DictationClock: Sendable {
    /// Now in host nanoseconds, the unit `HotkeyEvent` carries.
    func nowNanos() -> UInt64
    /// Whole ms between two host-nanosecond times, never negative.
    func milliseconds(from start: UInt64, to end: UInt64) -> Int
    func now() -> Date
    /// The wall-clock moment a host-nanosecond time happened.
    func date(atNanos nanos: UInt64) -> Date
    /// Suspends for `seconds`, ending early with an error if the task is cancelled.
    func sleep(forSeconds seconds: TimeInterval) async throws
}

// MARK: - Real collaborators

/// Which consumer holds the shared microphone, kept on the main actor so an admission check can ask before a start.
@MainActor
private final class CaptureClaim {
    var lease: CaptureLease?
}

/// One consumer's handle on the shared microphone. `owned(by:)` gives another consumer its own handle on the same
/// capture; only one of them records at a time, and each can stop or cancel only its own recording.
@MainActor
final class MicCapture: DictationCapturing {
    let capture: AudioCapture
    let preparation: MicrophonePreparation
    let owner: CaptureOwner
    private let claim: CaptureClaim
    /// True from the claim until the capture answers the start.
    private var starting = false
    var isPrepared: Bool { preparation.isPrepared }

    init(capture: AudioCapture = AudioCapture(), owner: CaptureOwner = .dictation) {
        self.capture = capture
        self.owner = owner
        preparation = MicrophonePreparation()
        claim = CaptureClaim()
    }

    private init(sharing other: MicCapture, owner: CaptureOwner) {
        capture = other.capture
        preparation = other.preparation
        claim = other.claim
        self.owner = owner
    }

    /// A handle on the same microphone for another consumer.
    func owned(by owner: CaptureOwner) -> MicCapture { MicCapture(sharing: self, owner: owner) }

    /// The consumer recording now, or about to, on any handle. Nil when the microphone is free.
    var holder: CaptureOwner? { claim.lease?.owner }

    /// This handle's own lease, nil while it is not the one recording.
    private var held: CaptureLease? { claim.lease.flatMap { $0.owner == owner ? $0 : nil } }

    private func release(_ lease: CaptureLease) {
        if claim.lease == lease { claim.lease = nil }
    }

    @discardableResult func prepare() async throws -> Bool {
        try await preparation.prepare { try await self.capture.prepare() }
    }

    func invalidatePreparation() { preparation.invalidate() }

    func start(keyDownAtNanos: UInt64) async throws {
        // Refused before the preparation state is touched: the holder's microphone is fine.
        if let held = claim.lease { throw CaptureError.busy(held.owner) }
        let lease = CaptureLease(owner: owner)
        claim.lease = lease
        starting = true
        defer { starting = false }
        do {
            try await preparation.start {
                await capture.setInterruptionHandler(
                    CaptureInterruption.hop { [weak self] in
                        self?.preparation.invalidate()
                        self?.onInterrupted?()
                    })
                try await capture.start(keyDownAtNanos: keyDownAtNanos, lease: lease)
            }
        } catch {
            release(lease)
            throw error
        }
    }
    func stop() async throws -> CapturedAudio { try await stop(salvaging: false) }
    func stopSalvaging() async throws -> CapturedAudio { try await stop(salvaging: true) }
    func beginStopSalvaging() -> Task<CapturedAudio, any Error> { beginStop(salvaging: true) }
    func beginStop() -> Task<CapturedAudio, any Error> { beginStop(salvaging: false) }
    private func beginStop(salvaging: Bool) -> Task<CapturedAudio, any Error> {
        guard let held else { return Task { throw CaptureError.notRecording } }
        // The claim is read here. The stop itself runs on the capture's actor and never needs the main actor.
        let capture = capture
        let stop = Task.detached(priority: Task.currentPriority) { try await capture.stop(held, salvaging: salvaging) }
        return Task { try settle(held, await stop.result) }
    }
    func partialSamples(from offset: Int, maxCount: Int) async -> [Float] {
        guard let held else { return [] }
        return await capture.partialSamples(from: offset, maxCount: maxCount, lease: held)
    }
    func previewSnapshot(maxSamples: Int) async -> PreviewAudio {
        guard let held else { return PreviewAudio(samples: [], capturedSampleCount: 0) }
        return await capture.previewSnapshot(maxSamples: maxSamples, lease: held)
    }
    func setPaused(_ paused: Bool) {
        guard let held else { return }
        capture.setPaused(paused, lease: held)
    }
    func cancel() async {
        guard let held else { return }
        // A cancel that reaches the capture ahead of a start still on its way cancels nothing, and that start keeps the claim.
        if await capture.cancel(held) || !starting { release(held) }
    }

    private func stop(salvaging: Bool) async throws -> CapturedAudio {
        guard let held else { throw CaptureError.notRecording }
        let result: Result<CapturedAudio, any Error>
        do {
            result = .success(try await capture.stop(held, salvaging: salvaging))
        } catch {
            result = .failure(error)
        }
        return try settle(held, result)
    }

    /// Frees the claim once the capture has answered `lease`'s stop.
    private func settle(_ lease: CaptureLease, _ stop: Result<CapturedAudio, any Error>) throws -> CapturedAudio {
        // The same for a stop that beats its own start to the capture.
        if case let .failure(error) = stop, case CaptureError.notRecording = error, starting { throw error }
        release(lease)
        return try stop.get()
    }

    var onInterrupted: (@MainActor () -> Void)?
}

/// The engine `EngineHost` loads. Transcription itself runs on the engine's own executor, not the main actor.
@MainActor
final class HostEngine: DictationEngine {
    private let host: EngineHost

    init(host: EngineHost) {
        self.host = host
    }

    var readiness: EngineReadiness {
        switch host.state {
        case .ready: .ready
        case .loading: .loading
        case .failed: .failed
        }
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        try await transcribe(samples: samples, language: .english)
    }

    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        let (engine, reloaded) = try await host.transcriber(for: language)
        // An engine loaded again after sitting idle starts without the bias the take's own call set on the others.
        if reloaded, let biasing = engine as? any VocabularyBiasing {
            await biasing.setVocabularyBias(lastBias, settleWithin: lastSettle)
        }
        return try await engine.transcribe(samples: samples, language: language)
    }

    private var lastBias: VocabularyBias?
    private var lastSettle: Duration?

    func setVocabularyBias(_ bias: VocabularyBias?) async {
        lastBias = bias
        lastSettle = nil
        for case let biasing as any VocabularyBiasing in host.preparedEngines {
            await biasing.setVocabularyBias(bias)
        }
    }

    func setVocabularyBias(_ bias: VocabularyBias?, settleWithin: Duration?) async {
        lastBias = bias
        lastSettle = settleWithin
        for case let biasing as any VocabularyBiasing in host.preparedEngines {
            await biasing.setVocabularyBias(bias, settleWithin: settleWithin)
        }
    }

    func ensurePrepared(for language: DictationLanguageRequest) async throws {
        _ = try await host.prepareEngine(for: language)
    }

    func hasPreparedEngine(for language: DictationLanguageRequest) -> Bool {
        host.hasLoadedEngine(for: language)
    }

    func readingEngineID(for language: DictationLanguageRequest) -> String? {
        host.readingEngineID(for: language)
    }

    func selectionIsLoadingEngine(for language: DictationLanguageRequest) -> Bool {
        host.isSelecting(language.speechEngineID)
    }

    func prefetchVocabularyModel() async {
        for case let biasing as any VocabularyBiasing in host.preparedEngines {
            await biasing.prefetchVocabularyModel()
        }
    }

    func disableVocabularyBoost() async {
        for case let biasing as any VocabularyBiasing in host.preparedEngines {
            await biasing.disableVocabularyBoost()
        }
    }

    func preview(samples: [Float]) async throws -> String? {
        try await preview(samples: samples, language: .english)
    }

    func preview(samples: [Float], language: DictationLanguageRequest) async throws -> String? {
        guard let preview = host.preparedEngine(for: language) as? any SpeechPreview else { return nil }
        return try await preview.preview(samples: samples, language: language)
    }
}

struct TranscriptStoreWriter: DictationStoring {
    let store: TranscriptStore

    func begin(_ start: DictationStart) async throws { try store.begin(start) }
    func recordCapture(_ id: String, _ record: CaptureRecord) async throws { try store.recordCapture(id, record) }
    func recordTranscription(_ id: String, _ record: TranscriptionRecord) async throws {
        try store.recordTranscription(id, record)
    }
    func recordInsertion(_ id: String, _ record: InsertionRecord) async throws { try store.recordInsertion(id, record) }
    func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int?) async throws {
        try store.recordInsertVerdict(id, outcome: outcome, pasteReceiptMs: pasteReceiptMs)
    }
    func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) async throws {
        try store.recordLock(id, mode: mode, trigger: trigger)
    }
    func reopen(_ id: String) async throws { try store.reopen(id) }
    func finish(_ id: String, status: DictationStatus, errorMessage: String?) async throws {
        try store.finish(id, status: status, errorMessage: errorMessage)
    }
    func appendEdits(_ id: String, _ edits: [EditOp]) async throws { try store.appendEdits(id, edits) }
    func finishSecure(_ id: String, status: DictationStatus, errorMessage: String?) async throws {
        try store.finishSecure(id, status: status, errorMessage: errorMessage)
    }
    func finishSecureTake(_ id: String, _ record: InsertionRecord) async throws { try store.finishSecureTake(id, record) }
    func markSecure(_ id: String) async throws { try store.scrubSecureTake(id) }
}

extension AudioArchive: DictationArchiving {
    func archive(samples: [Float], id: String) throws -> URL {
        try write(samples: samples, id: id).url
    }

    var writesPartials: Bool { true }

    func readPartial(id: String) throws -> [Float] {
        let url = partialURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try Self.read(contentsOf: url)
    }
}
extension TextInserter: DictationInserting {
    func pressReturnAfterInsert(for result: DeliveryResult, sendRequested: Bool) async {
        armReturn(after: result, sendRequested: sendRequested)
    }
}
extension PillController: DictationPill {}

struct SystemDictationClock: DictationClock {
    func nowNanos() -> UInt64 { HostClock.now() }

    func milliseconds(from start: UInt64, to end: UInt64) -> Int {
        let seconds = HostClock.seconds(from: start, to: end)
        return max(0, Int((seconds * 1000).rounded()))
    }

    func now() -> Date { Date() }

    func date(atNanos nanos: UInt64) -> Date {
        let ago = HostClock.seconds(from: nanos, to: HostClock.now())
        return Date().addingTimeInterval(-max(0, ago))
    }

    func sleep(forSeconds seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }
}
