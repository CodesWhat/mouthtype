import AppKit
import Foundation
import MouthtypeCore
import Observation

/// Runs dictations from the hotkey events: press starts the capture, release hands the audio to the pipeline and
/// pastes, a short tap throws it away, and Esc cancels it but keeps the audio for a few seconds so Undo can still run
/// it. A press while the last dictation is still being transcribed starts recording at once; its processing waits for
/// the earlier ones, so pastes land in the order they were spoken. Every attempt ends back at idle. A lock (double-tap
/// or Fn+Space) turns the recording hands-free: it stays in the recording phase until the next tap, Esc, the menu, or
/// the length limit. Events are handled one at a time, so a discarded tap's cancel has finished before the next press starts.
@MainActor
@Observable
final class DictationController {
    enum Phase: Equatable {
        case idle, recording, processing
    }

    /// How long one recording may run, with a warning a minute before the end, and how often a recording in progress
    /// is saved to disk.
    struct Limits: Sendable {
        var warningAfter: TimeInterval = 59 * 60
        var stopAfter: TimeInterval = 60 * 60
        /// Whisper is many times slower than Parakeet, so a take it will read is shorter.
        var whisper = TakeLimit(warningAfter: 19 * 60, stopAfter: 20 * 60)
        var partialFlushEvery: TimeInterval = 5

        static let standard = Limits()

        /// The limit for a take that the engine `engineID` will read.
        func take(readBy engineID: String) -> TakeLimit {
            engineID == WhisperEngine.turboID ? whisper : TakeLimit(warningAfter: warningAfter, stopAfter: stopAfter)
        }
    }

    /// One take's own warning and stop times, in seconds of recording.
    struct TakeLimit: Sendable, Equatable {
        var warningAfter: TimeInterval
        var stopAfter: TimeInterval
    }

    /// How long termination waits for a capture start or finalization already in flight. Tests widen it so a loaded
    /// machine can't expire it.
    var terminationWait: Duration = .seconds(8)
    private(set) var phase: Phase = .idle
    private(set) var isHandsFree = false

    /// Fired when a recording starts and stops and when its take is over: one `started`, one `stopped`, one `finished`, and
    /// another `finished` if Undo or the microphone card's Insert runs the take again. It must do nothing slow.
    @ObservationIgnored var onTakeEvent: (@MainActor (TakeEvent) -> Void)?
    /// Whether `onTakeEvent` would pass an event on now. When it wouldn't, the focus reads only the events need are skipped.
    @ObservationIgnored var wantsTakeEvents: @MainActor () -> Bool = { true }
    /// The report of the recording in progress, until its `stopped` has gone.
    @ObservationIgnored private var recordingReport: TakeReport?
    /// Fired after each attempt ends, whatever the outcome.
    @ObservationIgnored var onAttemptFinished: (@MainActor () -> Void)?
    @ObservationIgnored var canStartRecording: @MainActor () -> Bool = { true }
    /// Fired when a recording becomes hands-free and when it stops being, so the menu can offer Stop and Cancel.
    @ObservationIgnored var onHandsFreeChanged: (@MainActor (Bool) -> Void)?
    /// Fired when a lock ends or is refused, so the hotkey side can drop its own lock state. Carries the press time of that
    /// take, since a newer one may be locked by then.
    @ObservationIgnored var onLockEnded: (@MainActor (UInt64) -> Void)?
    @ObservationIgnored private var handsFreeStart: UInt64 = 0
    /// Whether the user chose to go on without Accessibility, for the card that says a take was copied.
    @ObservationIgnored var copyOnly: @MainActor () -> Bool = { false }
    /// Fired when a take ends, however it ends, or a press never becomes one, with the press's time.
    @ObservationIgnored var onTakeEnded: (@MainActor (UInt64) -> Void)?

    @ObservationIgnored private let preview: LivePreviewSession
    @ObservationIgnored private let previewEnabled: @MainActor () -> Bool
    @ObservationIgnored private let capture: any DictationCapturing
    @ObservationIgnored private let engine: any DictationEngine
    @ObservationIgnored private let pipeline: DictationPipeline
    @ObservationIgnored private let inserter: any DictationInserting
    @ObservationIgnored private let pill: any DictationPill
    @ObservationIgnored private let sounds: any SoundPlayer
    @ObservationIgnored private let audioQuiet: (any RecordingAudioQuieting)?
    @ObservationIgnored private let activity: (any RecordingActivityHolding)?
    /// The one activity held while audio is being recorded, or a take the limit stopped is still being worked on.
    @ObservationIgnored private var awake: NSObjectProtocol?
    @ObservationIgnored private var recordingAwake = false
    @ObservationIgnored private var limitStopped: Set<String> = []
    @ObservationIgnored private let clock: any DictationClock
    @ObservationIgnored private let cards: any DictationCards
    @ObservationIgnored private let scratchpad: (any ScratchpadReceiving)?
    @ObservationIgnored private let openSoundSettings: @MainActor () -> Void
    @ObservationIgnored private var silentWarning = SilentTakeWarning()

    static let soundSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!
    static let openSystemSoundSettings: @MainActor () -> Void = { NSWorkspace.shared.open(soundSettingsURL) }
    /// The card on screen, so the pill can go back to its line when a job ends under it.
    @ObservationIgnored private var shownCard: DeliveryCard?
    /// True while a job presents its own card, whose job still counts in `pendingJobs` until it wraps up.
    @ObservationIgnored private var deliveringOwnCard = false
    /// Told when a paste lands and when the next dictation starts, so edits to the pasted text can be learned from.
    @ObservationIgnored weak var corrections: (any CorrectionObserving)?
    /// Every way a take ends drops the session, so the end is reported from here.
    @ObservationIgnored private var session: DictationSession? {
        didSet { if let oldValue, session == nil { onTakeEnded?(oldValue.keyDownAt) } }
    }
    @ObservationIgnored private var captureStarting = false
    /// True once the capture is running and the recording pill is up, while the startup still waits on history. A notice
    /// in that window meets a live recording, not a startup with nothing on screen.
    @ObservationIgnored private var recordingLive = false
    /// True from the moment a press passes its checks until its startup ends. Set before the first suspension, so a
    /// second press (a URL and the hotkey, say) can't also pass the phase check and start a second session.
    @ObservationIgnored private var startReserved = false
    /// The generation of the automation start that is bringing its recording up, nil once it can lock. A start only
    /// clears the pending flags while it still owns them, so a slow earlier start can't wipe a later one's.
    @ObservationIgnored var automationStartOwner: Int?
    @ObservationIgnored var automationStartGeneration = 0
    /// True while an automation start is bringing its recording up, before it can lock.
    var automationStartPending: Bool { automationStartOwner != nil }
    /// A stop or cancel that reached the pending automation start, applied when the start comes up. A cancel always
    /// wins: it is never downgraded to a stop, and a stop already waiting is upgraded by a cancel.
    @ObservationIgnored var pendingAutomationEnd: AutomationEnd?
    /// The last queued URL command. Each one waits for the one before, so a stop or cancel lands after the start it follows.
    @ObservationIgnored var automationTail: Task<Void, Never>?
    /// The tone a tone shortcut asked for, held from its press until the session it starts picks it up.
    @ObservationIgnored var pendingShortcutTone: StylePreset?
    /// The language the translate shortcut asked for, held the same way as the tone.
    @ObservationIgnored var pendingTranslationTarget: Locale.Language?
    /// How long a queued URL command waits for the one before it. A start that never returns must not hold up a later stop.
    @ObservationIgnored var automationWaitLimit: @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    /// Fired when an automation start has become a hands-free recording, so the hotkey side can adopt the lock.
    @ObservationIgnored var onAutomationLock: (@MainActor (UInt64) -> Void)?
    /// The press time of the automation start that is locking, so `locked` knows to tell the hotkey side.
    @ObservationIgnored var automationLockStart: UInt64?
    /// Called with the focus a recording starts in, so a press-Return app can be readied while the user talks.
    @ObservationIgnored private let prepareSendTarget: @MainActor (FocusSnapshot) -> SendTargetReadiness?
    /// The spoken send phrases to look for at the end of a take, nil while "Say a phrase at the end to send" is off.
    @ObservationIgnored private let spokenSend: @MainActor () -> SpokenSend?
    @ObservationIgnored private let spokenTone: @MainActor () -> SpokenTone?
    @ObservationIgnored private let translator: any TakeTranslating
    @ObservationIgnored private let missingTranslationSources: MissingTranslationSources
    @ObservationIgnored private var shuttingDown = false
    @ObservationIgnored private var termination: Task<Bool, Never>?
    @ObservationIgnored private var captureFinalizations = 0
    @ObservationIgnored private var terminationCapture: (session: DictationSession, audio: CapturedAudio, keyUpMs: Int)?
    /// Takes whose audio is safely archived, so a failure can say where to find it. Cleared when the take's job ends.
    @ObservationIgnored private var archivedTakes: Set<String> = []
    /// Takes meant for a password field whose audio a job may still have on disk. Quit removes it.
    @ObservationIgnored private var secureAudio: Set<String> = []
    @ObservationIgnored private var unsavedQueuedAudio: [String: (session: DictationSession, audio: CapturedAudio, keyUpMs: Int)] = [:]
    @ObservationIgnored private var interruptedDuringStart = false
    /// The screen locked or the Mac went to sleep while the capture was still coming up. The recording ends, undelivered, once it can.
    @ObservationIgnored private var screenAwayDuringStart = false
    @ObservationIgnored private let screenInterruptions: ScreenInterruptionObserver?
    /// The language of the keyboard in use when "Match keyboard language" is on and it is one Mouthtype transcribes, else nil.
    @ObservationIgnored private let keyboardLanguage: @MainActor () -> DictationLanguage?
    /// Bumped by every recording start. A take may press Return only if no recording started since it was released.
    @ObservationIgnored private var recordingEpoch = 0
    @ObservationIgnored private var undo: PendingUndo?
    /// The last job queued. A job waits for the one before it, so the chain keeps deliveries in order.
    @ObservationIgnored private var processing: Task<Void, Never>?
    @ObservationIgnored private var pendingJobs = 0
    /// Every queued or running job, so Esc during processing can stop them.
    /// A cancel that arrived after the phase flipped to processing but before the take's job was queued.
    @ObservationIgnored private var pendingCancel = false
    @ObservationIgnored private var jobTasks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var jobSerial = 0
    /// Fired when takes start or stop waiting on the engine, so the key tap can listen for Esc past the release.
    @ObservationIgnored var onProcessingChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var reportedProcessing = false
    /// A "paste didn't land" card whose verdict arrived while a newer take was recording. Shown once the take ends.
    @ObservationIgnored private var deferredVerdictCard: (card: DeliveryCard, takeID: String)?
    /// Takes deleted from History, newest last. A take whose delete began before its card existed must not raise one.
    @ObservationIgnored private var discardedTakeIDs: [String] = []
    /// Generous because an id has to outlive the longest suspended delivery that might still raise a card, and an id is a few
    /// dozen bytes: eviction by count can't drop one in use short of a thousand deletes during a single take.
    private static let discardedTakeCap = 1024
    /// The capture's stop for the last release. The next press waits for it before the capture starts again.
    @ObservationIgnored private var stopping: Task<CapturedAudio, Error>?
    private(set) var isPaused = false
    @ObservationIgnored var onPauseChanged: (@MainActor (Bool?) -> Void)?
    @ObservationIgnored private var activeSince: UInt64 = 0
    @ObservationIgnored private var activeSeconds: TimeInterval = 0
    @ObservationIgnored private var capTimer: Task<Void, Never>?
    @ObservationIgnored private var pendingQuietStart: Task<Void, Never>?
    @ObservationIgnored private var flusher: Task<Void, Never>?
    @ObservationIgnored private var limitCardUp = false
    @ObservationIgnored private var interrupted: PendingInterruption?
    /// Takes whose kept audio is being inserted now, from a card's Insert or Undo. Their rows can't be deleted meanwhile.
    @ObservationIgnored private var insertingIDs: Set<String> = []
    @ObservationIgnored private let limits: Limits
    /// Read-backs still running, by id. A newer take's paste must not displace an older one that is still waiting.
    @ObservationIgnored private var verifying: [Int: PendingVerification] = [:]

    /// A cancelled dictation whose audio is kept for `DeliveryCard.undoWindow`.
    private struct PendingUndo {
        var session: DictationSession
        var audio: CapturedAudio
        var cancelledAt: UInt64
        var timer: Task<Void, Never>
    }

    /// What a lost microphone left: the audio is already on disk, and the card offers to run it.
    private struct PendingInterruption {
        var session: DictationSession
        var audio: CapturedAudio
        var features: AudioFeatures
        var keyUpAt: UInt64
    }

    /// A paste whose read-back hasn't ended. `arrived` holds a verdict that came before the attempt was wrapped up.
    private struct PendingVerification {
        var id: Int
        var session: DictationSession
        var text: String
        var wrappedUp = false
        var arrived: PasteVerification?
    }

    init(
        capture: any DictationCapturing, engine: any DictationEngine, pipeline: DictationPipeline,
        inserter: any DictationInserting, pill: any DictationPill, sounds: any SoundPlayer, clock: any DictationClock,
        cards: any DictationCards, limits: Limits = .standard, audioQuiet: (any RecordingAudioQuieting)? = nil,
        activity: (any RecordingActivityHolding)? = nil,
        preview: LivePreviewSession = LivePreviewSession(), previewEnabled: @escaping @MainActor () -> Bool = { false },
        openSoundSettings: @escaping @MainActor () -> Void = DictationController.openSystemSoundSettings,
        prepareSendTarget: @escaping @MainActor (FocusSnapshot) -> SendTargetReadiness? = SendTargetPreparation.prepareSystem,
        spokenSend: @escaping @MainActor () -> SpokenSend? = { SendAfterInsertSettings().spokenSend },
        spokenTone: @escaping @MainActor () -> SpokenTone? = { SpokenToneSettings().spokenTone },
        screenInterruptions: ScreenInterruptionObserver? = nil,
        keyboardLanguage: @escaping @MainActor () -> DictationLanguage? = { nil },
        translator: any TakeTranslating = AppleTakeTranslator(),
        missingTranslationSources: MissingTranslationSources = MissingTranslationSources(),
        scratchpad: (any ScratchpadReceiving)? = nil
    ) {
        self.scratchpad = scratchpad
        self.translator = translator
        self.missingTranslationSources = missingTranslationSources
        self.keyboardLanguage = keyboardLanguage
        self.screenInterruptions = screenInterruptions
        self.spokenSend = spokenSend
        self.spokenTone = spokenTone
        self.prepareSendTarget = prepareSendTarget
        self.openSoundSettings = openSoundSettings
        self.preview = preview
        self.previewEnabled = previewEnabled
        self.limits = limits
        self.capture = capture
        self.engine = engine
        self.pipeline = pipeline
        self.inserter = inserter
        self.pill = pill
        self.sounds = sounds
        self.audioQuiet = audioQuiet
        self.activity = activity
        self.clock = clock
        self.cards = cards
        cards.onUndo = { [weak self] in
            guard let self else { return }
            Task { await self.undoCancel() }
        }
        cards.onDismissed = { [weak self] card in
            if card.kind == .cancelled { self?.discardPendingUndo() }
            // The row is already failed with its audio archived, so closing the card leaves the take in Saved Recordings.
            if card.kind == .micDisconnected { self?.dropInterruption() }
        }
        cards.onCardChange = { [weak self] card in
            guard let self else { return }
            self.shownCard = card
            // Another card took the place of the microphone card: its Insert and Discard are gone, so stop holding the take.
            if let card, card.kind != .micDisconnected { self.dropInterruption() }
            // A card that has said it all leaves the bar quiet; the announcer still speaks its lines. A card raised during a
            // recording (the limit warning) must not take the recording's pill.
            // A message still on its timer, perhaps another take's error, runs out by itself.
            guard card?.pillMessage != nil, self.phase != .recording, !self.pill.hasTimedMessage else { return }
            if self.phase == .processing, self.pendingJobs > (self.deliveringOwnCard ? 1 : 0) {
                // A job is still working, so the pill goes on showing that.
                self.pill.showProcessing(cancellable: true)
            } else {
                self.pill.hide()
            }
        }
        inserter.observeVerification { [weak self] verification in
            self?.verificationEnded(verification)
        }
        capture.onInterrupted = { [weak self] in
            guard let self else { return }
            Task { await self.captureInterrupted() }
        }
        screenInterruptions?.onInterruption = { [weak self] in self?.screenBecameUnavailable() }
    }

    /// Set by the app. True takes the event, so no take sees it.
    var interceptHotkey: (@MainActor (HotkeyEvent) -> Bool)?

    func consume(_ events: AsyncStream<HotkeyEvent>) async {
        for await event in events {
            Log.hotkey.info("event \(String(describing: event), privacy: .public)")
            if interceptHotkey?(event) == true { continue }
            await handle(event)
        }
    }

    func handle(_ event: HotkeyEvent) async {
        guard !shuttingDown else { return }
        switch event {
        case let .pressed(nanos): await pressed(at: nanos)
        case let .locked(start, trigger): await locked(trigger, takeAt: start)
        case let .released(nanos): released(at: nanos)
        case .discarded: await discarded()
        case let .cancelled(reason):
            if phase == .recording {
                await cancelled()
            } else if reason == .escape {
                // Other reasons (the input source switched, the tap dropped) say nothing about takes already past the key.
                cancelProcessing()
            }
        }
    }

    func prepareForTermination() async -> Bool {
        if let termination { return await termination.value }
        shuttingDown = true
        inserter.cancelVerification()
        let work = Task { [self] in
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: terminationWait)
            while captureStarting {
                guard clock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            if phase == .recording, var current = session {
                current.releasedInScratchpad = scratchpad?.hasFocus == true
                session = nil
                let saving = endTimers(reportingStopped: false)
                endHandsFree()
                // As on a lost microphone, the stop is under way before the focus read, and the read is made before any wait.
                let stop = capture.beginStopSalvaging()
                readEnd(of: &current)
                reportStopped()
                var audio: CapturedAudio?
                do { audio = try await stop.value } catch { await capture.cancel() }
                audioQuiet?.end()
                await saving?.value
                releasePrewarm(current)
                if audio?.samples.isEmpty != false, let partial = await pipeline.recoverPartial(current) { audio = partial }
                if let audio {
                    terminationCapture = (current, audio, self.clock.milliseconds(from: current.keyDownAt, to: self.clock.nowNanos()))
                } else {
                    await pipeline.finish(current, .failed, errorMessage: "microphone disconnected; no audio could be recovered")
                }
                reportFinished(current, .failed)
                phase = pendingJobs > 0 ? .processing : .idle
            }
            if let pending = terminationCapture {
                guard await pipeline.preserveForTermination(pending.audio, session: pending.session, keyUpMs: pending.keyUpMs) else { return false }
                terminationCapture = nil
            }
            while captureFinalizations > 0 {
                guard clock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            for pending in Array(unsavedQueuedAudio.values) {
                guard await pipeline.preserveForTermination(pending.audio, session: pending.session, keyUpMs: pending.keyUpMs) else { return false }
                unsavedQueuedAudio[pending.session.id] = nil
            }
            // A job still transcribing would leave its audio behind. Its row is marked, so the next launch scrubs it.
            for id in secureAudio { pipeline.removeAudio(of: id) }
            undo?.timer.cancel()
            undo = nil
            limitStopped = []
            updateDisplayActivity()
            return true
        }
        termination = work
        let ready = await work.value
        if !ready { termination = nil; shuttingDown = false }
        return ready
    }

    /// Returns when the current release has been fully processed. For tests and the self-test.
    func waitForProcessing() async {
        await processing?.value
    }

    // MARK: Press

    var isStartReserved: Bool { startReserved }

    private func pressed(at nanos: UInt64) async {
        guard !startReserved else { return }
        // A refused press or a failed start never gets a session, so the hotkey side is told here.
        defer { if phase != .recording { onTakeEnded?(nanos) } }
        guard terminationCapture == nil else {
            pill.showMessage(PillMessage("Recording not saved", detail: "Retry Quit to save the kept audio", isError: true), duration: 3)
            return
        }
        guard canStartRecording() else {
            pill.showMessage(Self.busyMessage, duration: 2.5)
            return
        }
        switch phase {
        case .recording:
            return
        case .processing, .idle:
            break
        }
        // The keyboard's language wins for this take only, and only when its engine is already loaded: a live take never
        // starts a download. Otherwise the saved setting applies. Resolved before admission, which checks this language.
        var languageRequest = pipeline.languageRequest()
        if let matched = keyboardLanguage(), engine.hasPreparedEngine(for: .explicit(matched)) {
            languageRequest = .explicit(matched)
        }
        switch engine.readiness {
        case .ready: break
        case .loading:
            // The take records now; its transcription waits for the model (see `awaitEngine`). A paused take is never
            // archived, so a failed wait would lose the audio: it isn't started until the model it needs is loaded.
            if pipeline.historyPaused(), !engine.hasPreparedEngine(for: languageRequest) {
                pill.showMessage(Self.engineLoadingPausedMessage, duration: 3)
                return
            }
        case .failed:
            pill.showMessage(
                PillMessage("Speech model unavailable", detail: "Choose Retry Speech Model in the menu", isError: true), duration: 3
            )
            return
        }

        startReserved = true
        defer { startReserved = false }

        // A new dictation ends the last one's card and the Undo it offered, and the last paste's read-back. With
        // earlier dictations still queued their deliveries haven't happened yet, so there is no read-back to end. A
        // card holding a saved recording stays up: its Insert is the only way back to that audio this session.
        undo?.timer.cancel()
        undo = nil
        if interrupted == nil { cards.dismiss() }
        limitCardUp = false
        // An earlier take still in flight must not press Return into this recording.
        recordingEpoch += 1
        inserter.cancelPendingReturn()
        corrections?.dictationStarted()

        var startFocus = inserter.snapshotApplication()
        // Asked with the app, before anything waits: the pad takes a take only if it had focus at this moment.
        let startedInScratchpad = scratchpad?.hasFocus == true
        let scratchpadGeneration = scratchpad?.generation ?? 0
        let appStyles = pipeline.appStyles()
        let cleanupStyle = appStyles.resolve(bundleID: startFocus.bundleID, fallback: pipeline.settings().style)
        let cleanupLevel = appStyles.resolveLevel(bundleID: startFocus.bundleID)
        let cleanupInstructions = appStyles.resolveInstructions(bundleID: startFocus.bundleID)
        // The last release's capture stop finishes first; the audio unit takes one recording at a time.
        let awayEpochAtPress = screenInterruptions?.awayEpoch
        _ = try? await stopping?.value
        // The screen can go away during that wait, while nothing is recording for the interruption to end. A start that
        // already waited must not open the microphone once the screen went away, even if it is back. A press made after
        // that starts normally, and one made while the screen was already away still records and is held at delivery.
        if let awayEpochAtPress, screenInterruptions?.awayEpoch != awayEpochAtPress {
            finished()
            return
        }
        var current = DictationSession(
            id: UUID().uuidString, startedAt: clock.date(atNanos: nanos), keyDownAt: nanos, startFocus: startFocus,
            cleanupStyle: cleanupStyle, cleanupLevel: cleanupLevel, cleanupInstructions: cleanupInstructions,
            languageRequest: languageRequest
        )
        // Settled here for the whole take: an engine that loads while it records doesn't move its limit.
        current.limit = limits.take(readBy: engine.readingEngineID(for: languageRequest) ?? languageRequest.speechEngineID)
        current.historyPaused = pipeline.historyPaused()
        current.startedInScratchpad = startedInScratchpad
        current.scratchpadGeneration = scratchpadGeneration
        if startedInScratchpad { scratchpad?.takeStarted(current.id) }
        // A take that starts on the lock screen may be the login password. Asked at the press, so a lock that lands later
        // doesn't make this look like one; the start read settles it below.
        let presence: Bool? = if let screen = screenInterruptions { screen.presence() } else { true }
        let epochAtStart = screenInterruptions?.awayEpoch
        if presence == false {
            current.lockScreen = .counts
            current.lockedPressEpoch = epochAtStart
        }
        current.shortcutTone = pendingShortcutTone
        pendingShortcutTone = nil
        current.translationTarget = pendingTranslationTarget
        pendingTranslationTarget = nil
        pendingCancel = false
        phase = .recording
        captureStarting = true
        recordingLive = false
        interruptedDuringStart = false
        screenAwayDuringStart = false

        // The capture goes first: nothing else waits ahead of it.
        var startError: Error?
        var startFocusRead = false
        var startSecureInput = false
        var websiteRead: Task<String?, Never>?
        do {
            try await capture.start(keyDownAtNanos: nanos)
        } catch CaptureError.busy {
            // Another consumer holds the microphone. Refused like the admission check above: nothing was recorded, so no row is opened.
            captureStarting = false
            scratchpad?.takeEnded(current.id)
            pill.showMessage(Self.busyMessage, duration: 2.5)
            finished()
            return
        } catch {
            startError = error
        }
        if startError == nil {
            // The cue and the pill come the moment the capture is running, ahead of every read below: a focus read can stall
            // on the foreground app, and nothing the user sees should wait on one.
            keepDisplayAwake()
            sounds.playStart()
            beginQuietAfterStartCue()
            pill.showRecording()
            recordingLive = true
            // What {clipboard} means is what was copied when the take started, not when it was delivered. It is read off the
            // main actor under its own budget, started before the focus reads below and awaited after them, so the two
            // waits overlap. A page's own cleanup level isn't known yet, so a browser with website rules snapshots for any
            // {clipboard} phrase and drops the copy once the level is.
            var clipboardRead: Task<String?, Never>?
            let startInputs = pipeline.cleanupInputs(style: cleanupStyle, level: cleanupLevel, instructions: cleanupInstructions)
            let websiteMayRetune = appStyles.hasWebsiteRules && WebsiteContext.supports(bundleID: startFocus.bundleID)
            if startInputs.needsClipboard || (websiteMayRetune && startInputs.usesClipboardPhrase) {
                let read = inserter.clipboardReader(), budget = clipboardBudget
                let queue = inserter.clipboardQueue ?? .global(qos: .userInitiated)
                clipboardRead = Task { await BoundedBackgroundRead.run(budget: budget, timedOut: nil, queue: queue) { _ in read() } }
            }
            // Role, field ownership and window title are read off the main actor under a budget. The app seen at key-down is
            // still the identity check: detail that came from another app is dropped. A read that misses its budget leaves
            // the app alone, flagged as unread.
            // The detailed read starts from the app seen at key-down, so its own pid says nothing about whose element it
            // read. After the await, the frontmost app is checked again: if it is no longer the key-down app, the user
            // switched while the read ran and the detail may belong to the other one.
            var detailedFocus: FocusSnapshot?
            // Secure Input is sampled on both sides of the read, for the take's events only.
            startSecureInput = inserter.isSecureInputEnabled
            if let read = inserter.detailedFocusReader(for: startFocus, budget: startFocusBudget) {
                detailedFocus = await BoundedBackgroundRead.run(budget: startFocusBudget, timedOut: nil) { _ in read() }
                if detailedFocus == nil {
                    startFocus.readsFailed = true
                } else {
                    let frontmost = inserter.snapshotApplication()
                    if frontmost.pid != startFocus.pid || frontmost.bundleID != startFocus.bundleID { detailedFocus = nil }
                }
            } else {
                detailedFocus = inserter.snapshotFocus()
            }
            if let detailedFocus, detailedFocus.pid == startFocus.pid, detailedFocus.bundleID == startFocus.bundleID {
                startFocus = detailedFocus
                startFocusRead = true
            }
            startSecureInput = inserter.isSecureInputEnabled || startSecureInput
            if current.lockScreen == .counts {
                // Pressed with the session locked: only a confirmed ordinary field may be delivered. A Touch ID or Watch
                // unlock can reach the press before the session says so, so it is asked again after the start read.
                let unlocked = screenInterruptions?.presence() == true
                // The press saw a stale lock flag, so a later lock must not make this a take that ended on the lock screen.
                if unlocked { current.lockedPressEpoch = nil }
                if inserter.isConfirmedOrdinary(startFocus) || unlocked && !startFocus.isSecure { current.lockScreen = .whenAway }
            } else if inserter.isLockScreenStart(startFocus, awaySince: screenInterruptions?.awayEpoch != epochAtStart) {
                if presence == true {
                    // Somebody was there at the press, so the lock landed during the read, which says nothing about the take.
                    startFocus = startFocus.unread
                    startFocusRead = false
                } else {
                    current.lockScreen = .counts
                }
            }
            if let clipboardRead {
                current.startClipboard = await clipboardRead.value
                current.clipboardCaptured = true
            }
            current.startFocus = startFocus
            let globalLevel = pipeline.settings().level
            pipeline.smart?.recordingStarted(level: cleanupLevel ?? globalLevel, take: current.id)
            current.codingTarget = CodingTargets.isCodingApp(bundleID: startFocus.bundleID)
            let wantsWebsiteHost = appStyles.hasWebsiteRules || (pipeline.settings().slashCommands && !current.codingTarget)
            if wantsWebsiteHost, WebsiteContext.supports(bundleID: startFocus.bundleID) {
                websiteRead = inserter.websiteHostReader(for: startFocus).map { read in
                    let budget = websiteBudget
                    return Task { await Self.boundedRead(read, budget: budget) }
                }
            }
        }
        if startError == nil {
            current.sendReadiness = prepareSendTarget(startFocus)
            let editorNames = EditorHintsGatherer.start(
                enabled: pipeline.editorHints(), boostEnabled: pipeline.boostSavedWords(), focus: startFocus,
                readers: .system, readGate: .shared
            )
            let screenNames = ContextNamesGatherer.start(
                enabled: pipeline.contextNames(), boostEnabled: pipeline.boostSavedWords(), focus: startFocus,
                readers: .system
            )
            current.editorHints = ContextNamesGatherer.merge(editorNames, screenNames)
            pipeline.warmEditorBias(current.editorHints, language: current.languageRequest)
        }
        current.rowOpen = await pipeline.begin(current, target: startFocus.target)
        // A crash while recording must not leave this take looking ordinary.
        if current.lockScreen == .counts { await pipeline.markSecure(current) }
        // The page URL was read off the main actor while the row opened. It belongs to this recording only, and a read that missed
        // its budget leaves the app and context resolution above as it was.
        if let websiteRead, startError == nil {
            let websiteHost = await websiteRead.value
            if CodingTargets.isCodingWebsite(host: websiteHost, bundleID: startFocus.bundleID) { current.codingTarget = true }
            if websiteHost != nil {
                current.cleanupStyle = appStyles.resolve(bundleID: startFocus.bundleID, websiteHost: websiteHost, fallback: cleanupStyle)
                current.cleanupLevel = appStyles.resolveLevel(bundleID: startFocus.bundleID, websiteHost: websiteHost)
                current.cleanupInstructions = appStyles.resolveInstructions(bundleID: startFocus.bundleID, websiteHost: websiteHost)
                if current.clipboardCaptured,
                    !pipeline.cleanupInputs(
                        style: current.cleanupStyle, level: current.cleanupLevel, instructions: current.cleanupInstructions
                    ).needsClipboard
                {
                    current.startClipboard = nil
                    current.clipboardCaptured = false
                }
                if current.cleanupLevel != cleanupLevel, let level = current.cleanupLevel {
                    pipeline.smart?.recordingStarted(level: level, take: current.id)
                }
            }
        }
        captureStarting = false
        recordingLive = false
        if let startError {
            interruptedDuringStart = false
            screenAwayDuringStart = false
            await fail(current, startError)
            return
        }
        current.sawSecureInput = startSecureInput
        session = current
        if shuttingDown { return }
        if screenAwayDuringStart {
            // Ahead of a lost microphone: the salvaged audio is transcribed and kept, and nothing is delivered.
            screenAwayDuringStart = false
            interruptedDuringStart = false
            released(at: clock.nowNanos(), holdDelivery: true, byLock: true)
        } else if interruptedDuringStart {
            interruptedDuringStart = false
            await captureInterrupted()
        } else {
            startTimers(for: current)
            let report = TakeReport(
                take: current.id, startFocus: startFocus, focusRead: startFocusRead, secureInput: startSecureInput,
                screenAway: screenIsAway)
            session?.report = report
            recordingReport = report
            onTakeEvent?(report.event(.started, at: clock.now()))
        }
    }

    /// How long a recording waits for the detailed focus read (role, field ownership, window title) before it goes with the
    /// app alone. The cue and the pill don't wait for it.
    @ObservationIgnored var startFocusBudget: TimeInterval = 0.75

    /// How long a take waits for the clipboard's text, at its start and at delivery, before it goes without. An empty
    /// clipboard and a slow one read the same.
    @ObservationIgnored var clipboardBudget: TimeInterval = 0.25

    /// How long a recording waits for the browser's page URL before it goes with the app and context rules.
    @ObservationIgnored var websiteBudget: TimeInterval = 0.15

    /// Runs a blocking read on a background queue and gives up on it after `budget`. A read that outlives the budget is abandoned,
    /// not cancelled; each Accessibility call inside it has its own timeout, so it ends shortly after.
    nonisolated static func boundedRead(_ read: @escaping @Sendable () -> String?, budget: TimeInterval) async -> String? {
        await withCheckedContinuation { continuation in
            let once = OnceResume(continuation)
            DispatchQueue.global(qos: .userInitiated).async { once.resume(read()) }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + budget) { once.resume(nil) }
        }
    }

    private final class OnceResume: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?
        init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }
        func resume(_ value: String?) {
            let taken = lock.withLock { () -> CheckedContinuation<String?, Never>? in
                defer { continuation = nil }; return continuation
            }
            taken?.resume(returning: value)
        }
    }

    private func beginQuietAfterStartCue() {
        pendingQuietStart?.cancel()
        pendingQuietStart = nil
        // A pause can land while the capture is still starting; resuming quiets instead.
        guard let audioQuiet, !isPaused else { return }
        let duration = sounds.startCueDuration
        guard duration > 0 else { audioQuiet.begin(); return }
        let clock = clock
        let sounds = sounds
        pendingQuietStart = Task { [weak self] in
            do {
                try await clock.sleep(forSeconds: duration)
                // Allow a bounded playback lag beyond the decoded duration. A stuck cue skips quieting this take.
                for _ in 0..<20 {
                    guard !Task.isCancelled, self?.phase == .recording, self?.interruptedDuringStart == false else { return }
                    if !sounds.isStartCuePlaying {
                        audioQuiet.begin()
                        return
                    }
                    try await clock.sleep(forSeconds: 0.05)
                }
            } catch { return }
        }
    }

    // MARK: Hands-free

    private func locked(_ trigger: LockTrigger, takeAt start: UInt64) async {
        guard phase == .recording, let current = session, current.keyDownAt == start else {
            // That press never became the recording (engine loading, no mic, another take already running), so its lock
            // has nothing to hold.
            onLockEnded?(start)
            return
        }
        guard !isHandsFree else { return }
        isHandsFree = true
        handsFreeStart = current.keyDownAt
        // Told in the step that makes it hands-free: by the time the history write returns, another take may be.
        if automationLockStart == start { onAutomationLock?(start) }
        sounds.playLock()
        pill.showHandsFree()
        onHandsFreeChanged?(true)
        await pipeline.recordLock(current, trigger: trigger.dictationTrigger)
    }

    /// The menu's Stop Dictation: the same as tapping the key to end a locked recording.
    func stopHandsFree() {
        guard !shuttingDown else { return }
        guard isHandsFree else {
            if automationStartPending, pendingAutomationEnd != .cancel { pendingAutomationEnd = .stop }
            return
        }
        released(at: clock.nowNanos())
    }

    /// Shows a line for a URL command or a copy, without taking a live recording's pill. A hands-free recording shows it
    /// over the pill and comes back; a held-key recording keeps its pill and the line is dropped. While the capture is
    /// still coming up there is no recording on screen yet, so the line shows normally. Once the pill is up it counts as live.
    /// After a paste over a clipboard that held only a file promise: the dictation is pasted, and stays on the clipboard
    /// because the copied file can't be put back.
    /// `text` with the words a send cut off its end put back, starting a new sentence when the text ended one.
    private static func restoringSendPhrase(_ phrase: String, to text: String) -> String {
        guard !text.isEmpty else { return capitalizingFirst(phrase) }
        let restored = if let end = text.last, ".!?".contains(end) { capitalizingFirst(phrase) } else { phrase }
        return text + " " + restored
    }

    private static func capitalizingFirst(_ phrase: String) -> String {
        guard let first = phrase.first else { return phrase }
        return first.uppercased() + phrase.dropFirst()
    }

    static let clipboardKeptNotice = PillMessage("Dictation left on the clipboard", detail: "The copied file couldn't be put back")

    func showNotice(_ message: PillMessage, duration: TimeInterval = 2.5, onClick: (@MainActor () -> Void)? = nil) {
        guard phase == .recording, !captureStarting || recordingLive else {
            if let onClick {
                pill.showClickableMessage(message, duration: duration, onClick: onClick)
            } else {
                pill.showMessage(message, duration: duration)
            }
            return
        }
        if isHandsFree { pill.showHandsFreeNotice(message.headline, duration: duration) }
    }

    /// The menu's Cancel Dictation: the same as Esc.
    func cancelHandsFree() async {
        guard !shuttingDown else { return }
        guard isHandsFree else {
            if automationStartPending { pendingAutomationEnd = .cancel }
            return
        }
        await cancelled()
    }

    /// The length limit and the in-progress save, both running from the moment the recording starts.
    private func startTimers(for session: DictationSession) {
        activeSeconds = 0
        onPauseChanged?(false)
        startActiveSegment(for: session)
        guard pipeline.archive?.writesPartials == true, !session.historyPaused else { return }
        let interval = limits.partialFlushEvery
        let capture = capture
        let pipeline = pipeline
        flusher = Task {
            var written = 0
            while !Task.isCancelled {
                do { try await clock.sleep(forSeconds: interval) } catch { return }
                // A failed write leaves a long tail behind, and a copy holds the lock the audio callback takes.
                let most = 30 * SilenceTrimmer.sampleRate
                var tail: [Float]
                repeat {
                    tail = await capture.partialSamples(from: written, maxCount: most)
                    guard !tail.isEmpty, await pipeline.appendPartial(tail, session: session) else { break }
                    written += tail.count
                } while tail.count == most && !Task.isCancelled
            }
        }
    }

    func togglePause() {
        guard !shuttingDown, phase == .recording, let session else { return }
        isPaused.toggle()
        capture.setPaused(isPaused)
        if isPaused {
            letDisplaySleep()
            pendingQuietStart?.cancel()
            pendingQuietStart = nil
            audioQuiet?.end()
            let now = clock.nowNanos()
            activeSeconds += Double(max(now, activeSince) - activeSince) / 1_000_000_000
            capTimer?.cancel()
            capTimer = nil
            preview.stop()
            pill.showPreview("")
            if limitCardUp {
                cards.dismiss()
                limitCardUp = false
            }
        } else {
            keepDisplayAwake()
            startActiveSegment(for: session)
            // Resuming plays no cue, but a quick pause and resume can land inside the start cue.
            if sounds.isStartCuePlaying { beginQuietAfterStartCue() } else { audioQuiet?.begin() }
        }
        onPauseChanged?(isPaused)
    }

    private func startActiveSegment(for session: DictationSession) {
        activeSince = clock.nowNanos()
        if previewEnabled() {
            let capture = capture
            let engine = engine
            let language = session.languageRequest ?? pipeline.languageRequest()
            preview.start(
                lasting: session.limit.stopAfter - activeSeconds,
                source: { await capture.previewSnapshot(maxSamples: $0) }, recognize: { try await engine.preview(samples: $0, language: language) },
                update: { [weak self] text in
                    guard let self, self.phase == .recording, !self.isPaused, self.session?.id == session.id else { return }
                    self.pill.showPreview(text)
                })
        }
        let warning = max(0, session.limit.warningAfter - activeSeconds)
        let remaining = max(0, session.limit.stopAfter - activeSeconds - warning)
        let stopsAfter = session.limit.stopAfter
        let clock = clock
        capTimer = Task { [weak self] in
            do {
                if warning > 0 { try await clock.sleep(forSeconds: warning) }
                try Task.checkCancellation()
                self?.warnOfLimit(stopsAfter: stopsAfter)
                if remaining > 0 { try await clock.sleep(forSeconds: remaining) }
                try Task.checkCancellation()
                self?.stopAtLimit()
            } catch { return }
        }
    }

    private func warnOfLimit(stopsAfter: TimeInterval) {
        guard phase == .recording else { return }
        limitCardUp = true
        cards.present(.limitWarning(stopsAfter: stopsAfter))
    }

    private func stopAtLimit() {
        guard phase == .recording, let current = session else { return }
        // Nobody has touched the Mac for the whole take, so a sleeping display would hold its text on the Copy card.
        limitStopped.insert(current.id)
        released(at: clock.nowNanos())
    }

    private func keepDisplayAwake() {
        recordingAwake = true
        updateDisplayActivity()
    }

    private func letDisplaySleep() {
        recordingAwake = false
        updateDisplayActivity()
    }

    /// A limit-stopped take's Press Return can still be waiting when its job ends, and a display that sleeps drops it.
    private func letGoAfterReturn(limitStoppedTake id: String) {
        guard limitStopped.contains(id) else { return }
        let clock = clock
        Task { [weak self] in
            try? await clock.sleep(forSeconds: TextInserter.returnWindow)
            self?.limitStopped.remove(id)
            self?.updateDisplayActivity()
        }
    }

    /// Holds the activity while anything wants it, never a second one.
    private func updateDisplayActivity() {
        if recordingAwake || !limitStopped.isEmpty {
            if awake == nil { awake = activity?.begin() }
        } else if let held = awake {
            awake = nil
            activity?.end(held)
        }
    }

    /// Stops the timers and returns the save in progress, which finishes before anything else writes the audio.
    private func endTimers(reportingStopped: Bool = true) -> Task<Void, Never>? {
        if reportingStopped { reportStopped() }
        letDisplaySleep()
        isPaused = false
        onPauseChanged?(nil)
        pendingQuietStart?.cancel()
        pendingQuietStart = nil
        preview.stop()
        pill.showPreview("")
        capTimer?.cancel()
        capTimer = nil
        if limitCardUp {
            limitCardUp = false
            cards.dismiss()
        }
        let saving = flusher
        saving?.cancel()
        flusher = nil
        return saving
    }

    /// Once for a recording that reported `started`. `endTimers` sends it, except on a release, which first reads where the
    /// key came up.
    private func reportStopped() {
        guard let report = recordingReport else { return }
        recordingReport = nil
        onTakeEvent?(report.event(.stopped, at: clock.now()))
    }

    /// Reads what has focus and tells the take's report, which withholds the app and the text unless every read of the take
    /// was clearly of an ordinary field. A read with the screen away may be of the lock screen, so the report doesn't take it.
    @discardableResult
    private func readFocus(noting report: TakeReport?, lockScreen: LockScreenRule = .whenAway) -> FocusSnapshot {
        // For a release the lock caused, `screenIsAway` isn't asked: a session that hasn't caught up would clear the lock.
        let awayBefore = lockScreen == .away || screenIsAway
        let secureInputBefore = inserter.isSecureInputEnabled
        let focus = inserter.snapshotIdentity(lockScreen: lockScreen)
        if awayBefore || screenIsAway {
            report?.noteUnread()
        } else {
            report?.note(focus, secureInput: inserter.isSecureInputEnabled || secureInputBefore)
        }
        return focus
    }

    /// For the moments only the take's events care about: it ends where Undo or Insert can run it again, or it is run again.
    /// Skipped with nobody to tell or nobody at the screen, and the report remembers that it was.
    private func noteFocus(for report: TakeReport?) {
        guard let report else { return }
        guard onTakeEvent != nil, wantsTakeEvents(), !screenIsAway else { return report.noteUnread() }
        readFocus(noting: report)
    }

    /// Whether a focus read could land on the lock screen now. Asks the system too: the lock's notification may still be queued.
    private var screenIsAway: Bool { screenInterruptions.map { $0.isAway || $0.liveIsAway() } ?? false }

    /// Stops the capture, returning once the stop is off the main actor, so a blocking call made next doesn't hold the
    /// microphone open.
    private func stopCaptureFirst() async -> Task<CapturedAudio, any Error> {
        var stop: Task<CapturedAudio, any Error>!
        await withCheckedContinuation { (underway: CheckedContinuation<Void, Never>) in
            stop = Task { @MainActor [capture] in
                // The caller resumes only once this job has suspended inside `stop`.
                underway.resume()
                return try await capture.stop()
            }
        }
        return stop
    }

    private func endHandsFree() {
        guard isHandsFree else { return }
        isHandsFree = false
        onHandsFreeChanged?(false)
        onLockEnded?(handsFreeStart)
    }

    // MARK: Release

    /// With `holdDelivery`, the take is transcribed and kept but never pasted or typed: its text waits on a Copy card.
    /// `byLock` is a release the screen's own notification caused.
    private func released(at nanos: UInt64, holdDelivery: Bool = false, byLock: Bool = false) {
        guard phase == .recording, var current = session else { return }
        if byLock, current.lockScreen == .whenAway { current.lockScreen = .away }
        current.releasedInScratchpad = scratchpad?.hasFocus == true
        if !current.releasedInScratchpad { scratchpad?.takeEnded(current.id) }
        session = nil
        let saving = endTimers(reportingStopped: false)
        endHandsFree()
        // The stop is under way before the focus read below, which can wait on the front app, and the next press can follow
        // it; the rest waits its turn behind earlier dictations.
        let stop = capture.beginStopSalvaging()
        let stopped = Task {
            defer { audioQuiet?.end() }
            return try await stop.value
        }
        stopping = stopped
        phase = .processing
        showProcessing()
        captureFinalizations += 1
        let epoch = recordingEpoch
        let awayEpoch = screenInterruptions?.awayEpoch
        // A take may be typed long after the key came up (a model still loading, a cleanup model reloading, a queue of earlier
        // takes), so where it was meant to go is noted now and checked again right before anything is pasted.
        // Before `stopped`, so a take released in a password field names no app there.
        // Pressed and released with the session locked and no lock or sleep in between: the take ends on the lock screen, so
        // its field counts even when the start field was an ordinary one.
        let endsLocked =
            current.lockedPressEpoch != nil && current.lockedPressEpoch == awayEpoch && screenInterruptions?.presence() == false
        let secureInputBefore = inserter.isSecureInputEnabled
        let releaseFocus = readFocus(noting: current.report, lockScreen: endsLocked ? .counts : current.lockScreen)
        noteEnd(&current, focus: releaseFocus, secureInputBefore: secureInputBefore)
        reportStopped()
        enqueue { [self, current] previous in
            defer { letGoAfterReturn(limitStoppedTake: current.id) }
            await process(
                current, releasedAt: nanos, releaseFocus: releaseFocus, stopped: stopped, saving: saving, after: previous,
                returnEpoch: epoch, holdDelivery: holdDelivery, awayEpoch: awayEpoch)
        }
    }

    /// What every way of ending a recording learns from where it ended, so a take cancelled, cut off or quit in a password
    /// field counts as one released there.
    private func noteEnd(_ session: inout DictationSession, focus: FocusSnapshot, secureInputBefore: Bool) {
        session.sawSecureInput = session.sawSecureInput || secureInputBefore || inserter.isSecureInputEnabled
        session.releasedInPasswordField = focus.isSecure
        session.passwordPossible = passwordPossible(session, end: focus)
    }

    /// `noteEnd` for a recording that ends with no release, from the read a release would make. The report is only told when
    /// somebody is listening.
    private func readEnd(of session: inout DictationSession) {
        let secureInputBefore = inserter.isSecureInputEnabled
        let focus: FocusSnapshot
        if onTakeEvent != nil, wantsTakeEvents() {
            focus = readFocus(noting: session.report, lockScreen: session.lockScreen)
        } else {
            session.report?.noteUnread()
            focus = inserter.snapshotIdentity(lockScreen: session.lockScreen)
        }
        noteEnd(&session, focus: focus, secureInputBefore: secureInputBefore)
    }

    /// The inserter's Secure Input checks, for a take the pad is part of and so may never reach them. Only an ordinary text
    /// field seen at both ends rules a password field out: a window or a group that isn't marked secure says nothing, and
    /// another app's panel can hold the keyboard over the pad. The key-up read has no role, so the field is read again, and
    /// that read only speaks for the same element: a panel can close between the two.
    private func passwordPossible(_ session: DictationSession, end: FocusSnapshot) -> Bool {
        guard session.touchesScratchpad, session.sawSecureInput else { return false }
        guard let start = session.startFocus, inserter.isConfirmedOrdinary(start), let element = end.element, !end.isSecure,
            !end.readsFailed, !end.secureUnread
        else { return true }
        let field = inserter.snapshotField()
        return field.element != element || !inserter.isConfirmedOrdinary(field)
    }

    // MARK: Screen lock and sleep

    /// Whether text must not leave the app for a take released at `epoch`: the screen is away now, or went away at some point
    /// since, even if it is back.
    private func screenHeld(since epoch: Int?) -> Bool {
        guard let screen = screenInterruptions else { return false }
        if screen.isAway { return true }
        guard let epoch else { return false }
        return screen.awayEpoch != epoch
    }

    /// How the lock screen's field counts for a take's read now. A lock or sleep since its release counts as away, even
    /// while the session still says unlocked.
    private func lockRule(_ session: DictationSession, since epoch: Int?) -> LockScreenRule {
        session.lockScreen == .whenAway && screenHeld(since: epoch) ? .away : session.lockScreen
    }

    /// The screen locked, the display slept or the Mac is about to sleep. A recording in progress ends the way a stop does, so
    /// its audio is archived and transcribed, but nothing is delivered: with nobody at the screen the text goes to History and
    /// a Copy card. Does nothing when no recording is active.
    func screenBecameUnavailable() {
        // A Return that is pending or armed for an earlier paste must not fire into a locked screen.
        inserter.cancelPendingReturn()
        guard !shuttingDown, phase == .recording else { return }
        // The capture is still coming up and there is no session to stop yet: the start ends it once it can.
        if captureStarting {
            screenAwayDuringStart = true
            return
        }
        released(at: clock.nowNanos(), holdDelivery: true, byLock: true)
    }

    /// Adds a job to the chain. It runs once every job before it has finished.
    private func enqueue(_ job: @escaping @MainActor (_ previous: Task<Void, Never>?) async -> Void) {
        let previous = processing
        pendingJobs += 1
        reportProcessing()
        if phase != .recording { phase = .processing }
        jobSerial += 1
        let id = jobSerial
        let task = Task { [self] in
            await job(previous)
            jobTasks[id] = nil
            jobFinished()
        }
        jobTasks[id] = task
        processing = task
        if pendingCancel {
            pendingCancel = false
            task.cancel()
        }
    }

    private func reportProcessing() {
        let now = pendingJobs > 0
        guard now != reportedProcessing else { return }
        reportedProcessing = now
        onProcessingChanged?(now)
    }

    /// Pause or resume a take, stop or cancel hands-free, or cancel processing.
    func handle(control: PillControl) {
        switch control {
        case .pause: togglePause()
        case .stop: stopHandsFree()
        case .cancel: Task { await cancelHandsFree() }
        case .pill: cancelProcessing()
        }
    }

    /// Stops every take still processing. Nothing is delivered: each row ends as cancelled and its audio stays in the
    /// archive, unless it was meant for a password field. A take the engine is already transcribing finishes there, but its text is dropped.
    func cancelProcessing() {
        guard phase == .processing else { return }
        // The capture is still stopping and the job isn't queued yet: the job is cancelled as it is queued.
        if jobTasks.isEmpty { pendingCancel = true }
        for task in jobTasks.values { task.cancel() }
    }

    private func process(
        _ session: DictationSession, releasedAt: UInt64, releaseFocus: FocusSnapshot?, stopped: Task<CapturedAudio, Error>,
        saving: Task<Void, Never>?, after previous: Task<Void, Never>?, returnEpoch: Int, holdDelivery: Bool = false,
        awayEpoch: Int? = nil
    ) async {
        var savingCapture = true
        defer {
            if savingCapture { captureFinalizations -= 1 }
            archivedTakes.remove(session.id)
            secureAudio.remove(session.id)
        }
        do {
            // A capture cut short by the input going away still holds what was said; it goes through like any other.
            let audio = try await stopped.value
            if stopping == stopped { stopping = nil }
            sounds.playStop()
            await saving?.value
            let keyUpMs = clock.milliseconds(from: session.keyDownAt, to: releasedAt)
            let features = await captureForProcessing(audio, session: session, keyUpMs: keyUpMs)
            captureFinalizations -= 1
            savingCapture = false
            let waits = pendingJobs > 1
            await previous?.value
            if waits { showProcessing() }
            try await transcribeAndDeliver(
                audio, features: features, session: session, holdMs: keyUpMs,
                returnEpoch: audio.wasInterrupted ? nil : returnEpoch, releasedAt: releasedAt, releaseFocus: releaseFocus,
                holdDelivery: holdDelivery, awayEpoch: awayEpoch)
        } catch {
            await failJob(session, error)
        }
    }

    /// The processing pill, unless a newer recording has the pill.
    private func showProcessing() {
        if phase != .recording { pill.showProcessing(cancellable: true) }
    }

    /// Takes the pill down, unless a recording has it. An earlier card stays on its own.
    private func hidePill() {
        guard phase != .recording else { return }
        pill.hide()
    }

    private func captureForProcessing(_ audio: CapturedAudio, session: DictationSession, keyUpMs: Int) async -> AudioFeatures {
        let captured = await pipeline.recordCaptureAndArchive(audio, session: session, keyUpMs: keyUpMs)
        if session.meantSecure { secureAudio.insert(session.id) }
        // A paused take is never archived, so it has no saved audio to point at and nothing to preserve at quit.
        if !session.historyPaused {
            if captured.durable { archivedTakes.insert(session.id) } else { unsavedQueuedAudio[session.id] = (session, audio, keyUpMs) }
        }
        return captured.features
    }

    /// Everything after the audio is on disk, shared by a normal release, an Undo and a saved recording.
    /// `holdMs` is how long the key was held; only a take that has one can raise the silent-mic card.
    /// `returnEpoch` is set only for a normal, uninterrupted take, and only counts while no newer recording has started: Undo, a saved recording, any salvaged capture and a soft take (`AudioFeatures.quiet`) never press Return after inserting.
    /// `releasedAt` and `releaseFocus` are the key-up time and where the take was meant to go. A take with a `releaseFocus` is
    /// checked against the focus right before paste, whatever it waited on in between.
    private func transcribeAndDeliver(
        _ audio: CapturedAudio, features: AudioFeatures, session: DictationSession, holdMs: Int? = nil,
        returnEpoch: Int? = nil, releasedAt: UInt64? = nil, releaseFocus: FocusSnapshot? = nil, holdDelivery: Bool = false,
        awayEpoch: Int? = nil
    ) async throws {
        defer {
            releasePrewarm(session)
            if !shuttingDown { unsavedQueuedAudio[session.id] = nil }
        }
        guard await continueProcessing(session) else { return }
        try Task.checkCancellation()
        try await awaitEngine(for: audio, session: session, releasedAt: releasedAt)
        // Only a normal take, the kind that may press Return, can ask for a send. A saved spelling or rule that overlaps a
        // phrase takes that phrase out of play.
        // A soft take may be a TV or someone else in the room, so it never sends by itself: no send phrase, no Return.
        let returnEpoch = features.quiet ? nil : returnEpoch
        // A held take never sends, so its phrase stays in the text.
        // The rules are read once: the same ones exclude phrases here and build the boost terms in the pipeline.
        let rules = pipeline.vocabulary.dictionary()
        // A take pressed in the Scratchpad goes to no app that could send it, so its words stay.
        let phrases =
            returnEpoch == nil || holdDelivery || session.startedInScratchpad || screenHeld(since: awayEpoch)
            ? nil : spokenSend()?.excluding(rules: rules)
        let toneMatcher = spokenTone()?.excluding(rules: rules)
        guard
            var transcribed = try await pipeline.transcribe(
                audio, session: session, voicedMs: features.voicedMs, spokenSend: phrases, spokenTone: toneMatcher, rules: rules)
        else {
            if let holdMs, let kind = silentWarning.check(features, holdMs: holdMs, now: clock.now()) {
                presentSilentMic(kind, micName: audio.deviceName)
            } else {
                hidePill()
            }
            reportFinished(session, .empty)
            return
        }

        // A normal take's phrase was cut in the pipeline, before anything was stored; a take that was only the phrase
        // delivers nothing.
        var sendRequested = transcribed.sendRequested
        // A take held while it was being recognized sends nothing, so a take that was only the phrase keeps the words it said.
        // Nor is one released in the pad sent: a phrase is only cut from a take pressed elsewhere.
        if sendRequested, transcribed.text.isEmpty, !transcribed.sendPhrase.isEmpty,
            holdDelivery || screenHeld(since: awayEpoch) || session.releasedInScratchpad
        {
            // Delivery uses `rawText` with Cleanup Off and `text` otherwise, so both get the words back.
            transcribed.text = Self.capitalizingFirst(transcribed.sendPhrase)
            if transcribed.rawText.isEmpty { transcribed.rawText = transcribed.text }
            sendRequested = false
        }
        if sendRequested || transcribed.toneOverride != nil, transcribed.text.isEmpty {
            let nothing = CleanedDictation(
                text: "", edits: [],
                cleanup: CleanupRecord(cleanerID: DictationPipeline.cleanerID, level: CleanupLevel.off.rawValue, outcome: "skipped"))
            await pipeline.finishEmpty(nothing, session: session)
            hidePill()
            reportFinished(session, .empty)
            return
        }
        guard await continueProcessing(session) else { return }
        try Task.checkCancellation()
        // A spoken tone phrase wins over a tone shortcut, and either wins over the app's tone, for this take only.
        let inputs = pipeline.cleanupInputs(
            style: transcribed.toneOverride?.options ?? session.shortcutTone?.options ?? session.cleanupStyle, level: session.cleanupLevel, instructions: session.cleanupInstructions)
        let context: InsertionContext? =
            if !inputs.settings.enabled { nil } else if session.forScratchpad { scratchpad?.context } else if session.startedInScratchpad { nil } else { inserter.insertionContext() }
        let clipboard: String?
        if !inputs.needsClipboard {
            clipboard = nil
        } else if session.clipboardCaptured {
            clipboard = session.startClipboard
        } else {
            clipboard = await inserter.clipboardText(budget: clipboardBudget)
            try Task.checkCancellation()
        }
        let hintNames = await session.editorHints?.value.map(\.text) ?? []
        let destination = S1MiniControls.destination(forBundleID: session.startFocus?.bundleID)
        var cleaned = await pipeline.clean(
            transcribed, inputs: inputs, context: context, clipboard: clipboard, destination: destination,
            appName: session.startFocus?.appName, codingTarget: session.codingTarget,
            hintNames: hintNames)
        if cleaned.cleanup.ms != nil { cleaned.cleanup.doneMs = pipeline.elapsedMs(since: session) }
        releasePrewarm(session)
        // Cleanup can turn what was said into only a list marker; a send needs words.
        guard !cleaned.text.isEmpty, !sendRequested || SpokenSend.hasContent(cleaned.text) else {
            await pipeline.finishEmpty(cleaned, session: session)
            hidePill()
            reportFinished(session, .empty)
            return
        }

        guard await continueProcessing(session) else { return }
        // The take's own fields first, then wherever focus is now. A take that started on the lock screen is meant for it.
        let meantSecure =
            [session.startFocus, releaseFocus].compactMap { $0 }.first { $0.isSecure }
            ?? (session.lockScreen == .counts ? session.startFocus : nil)
        // A take run again has no release read, so a password field where it stopped is all that says where it was meant to go.
        let stoppedInPassword = releaseFocus == nil && session.releasedInPasswordField
        var translated = false
        var translationFailure: TakeTranslationError?
        // Text meant for a password field, or with one focused now, never reaches the translator.
        var withheldFromTranslation: FocusSnapshot?
        if let target = session.translationTarget, !(session.touchesScratchpad && session.meantSecure), !session.passwordPossible,
            !stoppedInPassword
        {
            withheldFromTranslation = meantSecure ?? inserter.secureDestination(lockScreen: lockRule(session, since: awayEpoch))
            if withheldFromTranslation == nil {
                do {
                    let source = Locale.Language(identifier: (transcribed.language ?? .english).appleCode)
                    let translation = try await translator.translate(cleaned.text, from: source, to: target)
                    if translation != cleaned.text {
                        translated = true
                        // The text that was translated, after any model cleanup.
                        cleaned.deterministicText = cleaned.text
                        cleaned.text = translation
                        cleaned.translatedTo = target.minimalIdentifier
                    }
                } catch {
                    // Only the take's own cancellation cancels it. Anything else keeps the words for a Copy card.
                    try Task.checkCancellation()
                    translationFailure = error as? TakeTranslationError ?? .failed
                    if translationFailure == .notInstalled { missingTranslationSources.note(transcribed.language ?? .english) }
                }
                guard await continueProcessing(session) else { return }
                try Task.checkCancellation()
            }
        }
        await session.sendReadiness?.waitUntilReady()
        // Quit may have begun while the wait was suspended.
        guard await continueProcessing(session) else { return }
        try Task.checkCancellation()
        // Delivery compares its own first read of the focus with where the key came up; a take typed after the user went
        // elsewhere is pasted nowhere and waits on a Copy card.
        // Read now, after every wait: a take queued behind others, or one that waited on the engine, is held too.
        // A take started on the lock screen is discarded even if the user unlocked before the key came up.
        // The pad has no inserter to ask the system at the last moment, so it is asked here.
        let hold =
            holdDelivery || session.lockScreen == .counts || screenHeld(since: awayEpoch) || session.forScratchpad && screenIsAway
        // A take run again has no release read, so where it is about to go is read here.
        if session.report?.runsAgain == true { noteFocus(for: session.report) }
        // The pad skips the inserter, so its password checks are made here, ahead of the pad, the remembered words and any
        // Copy card. A take run again has no release read to have found the field focused now.
        let scratchpadSecure =
            session.touchesScratchpad
            && (session.meantSecure
                || releaseFocus == nil && inserter.secureDestination(lockScreen: lockRule(session, since: awayEpoch)) != nil)
        // Pressed in the pad and released elsewhere never goes to the other app, its clipboard included.
        let keptFromApps = session.startedInScratchpad && !session.forScratchpad
        // Cleared or closed since the press.
        let scratchpadGone = session.forScratchpad && scratchpad?.generation != session.scratchpadGeneration
        var result: DeliveryResult
        // `passwordPossible` counts wherever this run goes: the pad may have been part of the stop and not of the retry.
        if hold || translationFailure != nil || withheldFromTranslation != nil || stoppedInPassword || session.passwordPossible
            || scratchpadSecure || keptFromApps || scratchpadGone
        {
            // A take cut for a send before the screen went away sends nothing, so the words it said go back into the text.
            // A translation takes no untranslated words: they go back into the original History keeps.
            if sendRequested, !transcribed.sendPhrase.isEmpty {
                if translated {
                    cleaned.deterministicText = Self.restoringSendPhrase(transcribed.sendPhrase, to: cleaned.deterministicText ?? "")
                } else {
                    cleaned.text = Self.restoringSendPhrase(transcribed.sendPhrase, to: cleaned.text)
                }
            }
            // The screen locked or the Mac slept mid-take: nothing is pasted or typed, and the text waits on a Copy card. A
            // take meant for a password field, or held and back at one, keeps nothing at all: the hold doesn't outrank the
            // secure discard. A translation that stopped here treats a password field focused after the release as delivery
            // does: the take goes with it only when it can't be told from the field the take was released in.
            let current = inserter.secureDestination(lockScreen: lockRule(session, since: awayEpoch))
            let discarding =
                meantSecure ?? (hold ? current : nil)
                ?? (withheldFromTranslation ?? current).flatMap { releaseFocus?.hasChanged(to: $0) == true ? nil : $0 }
            if session.meantSecure || scratchpadSecure || discarding != nil {
                result = DeliveryResult(
                    method: .none, outcome: .secureDiscard, focusMoved: false, target: discarding, finalText: "",
                    withholdsTranscript: true)
            } else {
                inserter.remember(cleaned.text, take: LastTranscriptTake(id: session.id, startedAt: session.startedAt, text: cleaned.text))
                result = DeliveryResult(
                    method: .none,
                    outcome: .failed(
                        translationFailure?.reason ?? (hold ? DeliveryResult.screenAwayReason : DeliveryResult.focusChangedReason)),
                    focusMoved: true, target: nil, finalText: cleaned.text)
            }
        } else if let scratchpad, session.forScratchpad {
            // No await since the checks above.
            inserter.remember(cleaned.text, take: LastTranscriptTake(id: session.id, startedAt: session.startedAt, text: cleaned.text))
            if scratchpad.insert(cleaned.text) {
                result = DeliveryResult(method: .scratchpad, outcome: .unknown, focusMoved: false, target: nil, finalText: cleaned.text)
            } else {
                result = DeliveryResult(
                    method: .none, outcome: .failed("The Scratchpad didn't take the text"), focusMoved: false, target: nil,
                    finalText: cleaned.text)
            }
        } else {
            let releasedInScratchpad = session.releasedInScratchpad
            result = await inserter.deliver(
                cleaned.text, startFocus: session.startFocus, releaseFocus: releaseFocus,
                take: LastTranscriptTake(id: session.id, startedAt: session.startedAt, text: cleaned.text),
                sawSecureInput: session.sawSecureInput, hold: { [weak self] in self?.screenHeld(since: awayEpoch) == true },
                // Only a take pressed and released in the pad goes into it, and that one doesn't come this way. One released there
                // goes into none of our windows: an editor Accessibility couldn't name lets focus move among them unseen.
                keepOut: { [weak self] in
                    guard let self else { return false }
                    return scratchpad?.hasFocus == true
                        || releasedInScratchpad && inserter.snapshotApplication().pid == ProcessInfo.processInfo.processIdentifier
                })
        }
        // The screen may have gone away inside the delivery, after the check above: nothing was sent, so the cut phrase goes
        // back into the remembered take, the card and History the same way. A split paste that stopped partway adds it to the
        // tail still to copy, and so does typing that the lock cut short. A secure discard stays one.
        let lockedDuringDelivery = result.outcome == .failed(DeliveryResult.screenAwayReason) && (result.method == .none || result.method == .paste)
        let lockedWhileTyping = result.method == .typed && result.outcome == .partialPaste && result.stoppedByScreenAway
        // Kept out of the pad before anything was sent, so the phrase goes back the same way.
        let keptOutOfPad = result.method == .none && result.outcome == .failed(DeliveryResult.scratchpadFocusedReason)
        let unsent = lockedDuringDelivery || lockedWhileTyping || keptOutOfPad
        if !hold, sendRequested, !transcribed.sendPhrase.isEmpty, unsent, translated {
            cleaned.deterministicText = Self.restoringSendPhrase(transcribed.sendPhrase, to: cleaned.deterministicText ?? "")
        } else if !hold, sendRequested, !transcribed.sendPhrase.isEmpty, unsent {
            let before = cleaned.text
            cleaned.text = Self.restoringSendPhrase(transcribed.sendPhrase, to: before)
            inserter.remember(cleaned.text, take: LastTranscriptTake(id: session.id, startedAt: session.startedAt, text: cleaned.text))
            result.finalText = Self.restoringSendPhrase(transcribed.sendPhrase, to: result.finalText)
            if let rest = result.untypedText {
                let added = String(cleaned.text.dropFirst(before.count))
                result.untypedText =
                    rest.isEmpty
                    ? added.trimmingCharacters(in: .whitespaces)
                    : String(rest.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed()) + added
            }
        }
        // The inserter may have stopped it at one of its own checks.
        let held =
            hold || translationFailure != nil || withheldFromTranslation != nil
            || result.outcome == .failed(DeliveryResult.screenAwayReason) || lockedWhileTyping
        // Before anything suspends: the read-back can end while the row is still being written.
        if let id = result.verificationID { verifying[id] = PendingVerification(id: id, session: session, text: result.finalText) }
        await pipeline.recordInsertion(result, session: session, cleaned: cleaned)
        // Settled: a delivered take keeps what it has, and a discarded one has none.
        secureAudio.remove(session.id)
        session.report?.note(result, screenAway: screenIsAway || screenHeld(since: awayEpoch))
        reportFinished(session, TakeEvent.Outcome(result), text: result.finalText)
        // Offered corrections store the heard and corrected words, so a paused take isn't watched for them.
        // A numbered list isn't either: a field that drew it has no numbers, and fixing a word would read as fixing "2 word".
        if result.method == .paste, result.outcome == .unknown, !session.historyPaused, !translated, !result.fieldMayDropNumbers {
            corrections?.pasted(result.fieldText ?? result.finalText, dictationID: session.id, target: result.target)
        }
        // A deleted take raises no card, so nothing is left to hold the pill up.
        // Held, partial and delivered results all pick their card in one place, the same one Paste Last uses.
        let card = wasDiscarded(session.id) ? nil : DeliveryCard.forDelivery(result, transcript: cleaned.text, copyOnly: copyOnly())
        // A card with a line for VoiceOver takes the pill down as it is presented, so a folded card grows from the pill.
        if card?.pillMessage == nil, !(card != nil && pill.hasTimedMessage) { hidePill() }
        if let card {
            deliveringOwnCard = true
            cards.present(card, takeID: session.id)
            deliveringOwnCard = false
        } else if !wasDiscarded(session.id), result.transcriptStaysOnClipboard {
            showNotice(Self.clipboardKeptNotice)
        }
        if let id = result.verificationID, verifying[id] != nil {
            verifying[id]?.wrappedUp = true
            if let arrived = verifying[id]?.arrived { verificationEnded(arrived) }
        }
        if !held, !screenHeld(since: awayEpoch), let returnEpoch, returnEpoch == recordingEpoch, phase != .recording, !Task.isCancelled, !shuttingDown {
            await inserter.pressReturnAfterInsert(for: result, sendRequested: sendRequested)
        }
    }

    /// A take recorded while the speech model was still loading waits here for it, until `engineLoadWait` after key-up. It
    /// throws when the load fails or runs past that deadline; the audio is already archived, so the take ends as a saved
    /// recording. Silence skips the wait: the pipeline finishes it as empty without the engine.
    private func awaitEngine(for audio: CapturedAudio, session: DictationSession, releasedAt: UInt64?) async throws {
        guard engine.readiness == .loading, SilenceTrimmer.voicedRange(audio.samples) != nil else { return }
        // A take whose own engine is already loaded reads on it while a newer selection loads.
        let language = session.languageRequest ?? pipeline.languageRequest()
        guard !engine.hasPreparedEngine(for: language) else { return }
        // A paused take keeps no audio. It waits only on the load the selection is already running for its own engine. Any
        // other engine would need a second load, which a live take never starts, so it ends here with nothing to wait on.
        if session.historyPaused, !engine.selectionIsLoadingEngine(for: language) { throw EngineWaitError.failed }
        if phase != .recording {
            pill.showCancellableMessage(Self.engineLoadingMessage, duration: engineLoadWait + 1)
        }
        // The deadline runs from key-up, so time spent queued behind an earlier take counts against it.
        let deadline = (releasedAt ?? clock.nowNanos()) &+ UInt64(engineLoadWait * 1_000_000_000)
        while engine.readiness == .loading {
            guard clock.nowNanos() < deadline else { throw EngineWaitError.timedOut }
            try await clock.sleep(forSeconds: Self.engineLoadPoll)
        }
        if engine.readiness == .failed { throw EngineWaitError.failed }
        guard clock.nowNanos() <= deadline else { throw EngineWaitError.timedOut }
        showProcessing()
    }

    /// How long a take recorded during a model load waits for it before it is kept as a saved recording.
    @ObservationIgnored var engineLoadWait: TimeInterval = 60
    private static let engineLoadPoll: TimeInterval = 0.1

    static let engineLoadingMessage = PillMessage("Loading model", detail: "Your words will be typed when it's ready")

    /// With History paused nothing is kept to fall back on, so a take isn't recorded until the model is loaded.
    static let engineLoadingPausedMessage = PillMessage("Loading model", detail: "History is paused. Try again in a moment")

    /// The take heard nothing: say which microphone was listening and offer the Sound pane. The card's detail line keeps
    /// the pill up under it, like any card that carries one.
    private func presentSilentMic(_ kind: SilentTakeKind, micName: String?) {
        deliveringOwnCard = true
        cards.present(
            .silentMic(kind, micName: micName),
            actions: [.openSoundSettings: { [weak self] in self?.openSoundSettings() }])
        deliveringOwnCard = false
    }

    /// The take is done with the cleanup model, however it ended. Dropping the hold never reloads anything.
    private func releasePrewarm(_ session: DictationSession) {
        pipeline.smart?.releasePrewarm(for: session.id)
    }

    private func continueProcessing(_ session: DictationSession) async -> Bool {
        guard shuttingDown else { return true }
        // Left unfinished so the next launch's scan offers the take; its audio was archived at capture time. A take meant for
        // a password field leaves no audio for it.
        if session.meantSecure { pipeline.removeAudio(of: session.id) }
        reportFinished(session, .failed)
        return false
    }

    /// The take is over. A take deleted from History meanwhile gives no text.
    private func reportFinished(_ session: DictationSession, _ outcome: TakeEvent.Outcome, text: String? = nil) {
        scratchpad?.takeEnded(session.id)
        let kept = wasDiscarded(session.id) ? nil : text
        guard let event = session.report?.finish(outcome, text: kept, at: clock.now()) else { return }
        onTakeEvent?(event)
    }

    // MARK: Read-back

    /// The inserter's read-back of a paste ended. Held until the attempt is wrapped up, so the row it updates exists
    /// and the card it may raise isn't taken down by the attempt's own wrap-up.
    private func verificationEnded(_ verification: PasteVerification) {
        guard var pending = verifying[verification.id] else { return }
        guard pending.wrappedUp else {
            pending.arrived = verification
            verifying[verification.id] = pending
            return
        }
        verifying[verification.id] = nil
        let session = pending.session
        Task {
            // A take meant for a password field that turns out not to have landed keeps no text and no audio. Both go before
            // the verdict is written, so a crash in between leaves neither.
            if verification.verdict == .notLanded, session.meantSecure {
                await pipeline.markSecure(session)
                pipeline.removeAudio(of: session.id)
            }
            await pipeline.recordVerdict(session, verification)
        }
        guard verification.verdict == .notLanded else { return }
        corrections?.pasteDidNotLand(dictationID: session.id)
        let verdictCard = DeliveryCard.forVerdict(verification.verdict, transcript: pending.text)
        guard let card = session.meantSecure ? .secureDiscarded : verdictCard else { return }
        // A newer take owns the screen. The miss waits for it to end.
        if wasDiscarded(session.id) { return }
        if phase == .recording || pendingJobs > 0 { deferredVerdictCard = (card, session.id); return }
        cards.present(card, takeID: session.id)
    }

    // MARK: Discard and cancel

    private func discarded() async {
        // A hands-free recording was started on purpose, and a key gesture that didn't start it can't throw it away.
        guard phase == .recording, !isHandsFree, let current = session else { return }
        captureFinalizations += 1
        defer { captureFinalizations -= 1 }
        session = nil
        let saving = endTimers()
        await capture.cancel()
        audioQuiet?.end()
        await saving?.value
        pipeline.discardPartial(current)
        releasePrewarm(current)
        await pipeline.finish(current, .tooShort)
        reportFinished(current, .empty)
        pill.hide()
        finished()
    }

    /// Esc: stops the capture but keeps the audio in memory and offers Undo. The row is written as cancelled at
    /// once, so nothing is lost if the app quits during the window.
    private func cancelled() async {
        guard phase == .recording, var current = session else { return }
        current.releasedInScratchpad = scratchpad?.hasFocus == true
        captureFinalizations += 1
        defer { captureFinalizations -= 1 }
        session = nil
        let saving = endTimers(reportingStopped: false)
        // The stop goes first: the read below can wait on an app that isn't answering.
        let stop = await stopCaptureFirst()
        // Undo can run this take later, so where it was cancelled counts as much as where a release would.
        readEnd(of: &current)
        reportStopped()
        var kept: CapturedAudio?
        do {
            kept = try await stop.value
        } catch {
            await capture.cancel()
        }
        audioQuiet?.end()
        await saving?.value
        pipeline.discardPartial(current)
        let cancelledAt = clock.nowNanos()
        releasePrewarm(current)
        await pipeline.finish(current, .cancelled)
        reportFinished(current, .cancelled)
        pill.hide()
        if let kept {
            offerUndo(current, audio: kept, cancelledAt: cancelledAt)
        } else {
            pill.showMessage("Cancelled", duration: 2.5)
        }
        finished()
    }

    private func offerUndo(_ session: DictationSession, audio: CapturedAudio, cancelledAt: UInt64) {
        undo?.timer.cancel()
        let clock = clock
        let timer = Task { [weak self] in
            do {
                try await clock.sleep(forSeconds: DeliveryCard.undoWindow)
            } catch {
                return
            }
            self?.undoExpired()
        }
        undo = PendingUndo(session: session, audio: audio, cancelledAt: cancelledAt, timer: timer)
        cards.present(.cancelled())
    }

    private func undoExpired() {
        guard undo != nil else { return }
        undo?.timer.cancel()
        undo = nil
        cards.dismiss()
    }

    /// Throws the kept audio away and takes any card down.
    private func discardPendingUndo() {
        undo?.timer.cancel()
        undo = nil
        cards.dismiss()
    }

    /// The card's Undo: runs the normal pipeline on the kept audio and delivers wherever focus is now. While an earlier
    /// take is still processing it queues behind it, so the two paste in spoken order.
    func undoCancel() async {
        guard !shuttingDown, phase != .recording, canStartRecording(), var pending = undo else { return }
        pending.timer.cancel()
        undo = nil
        let awayEpoch = screenInterruptions?.awayEpoch
        pending.session = ranAgain(pending.session)
        captureFinalizations += 1
        insertingIDs.insert(pending.session.id)
        pending.session.report?.reopen()
        // Now as well as at delivery, so a run that fails or is cancelled first still knows where it was asked for.
        noteFocus(for: pending.session.report)
        enqueue { [self, pending] previous in
            // Like process(): the audio is reopened and archived before waiting on the earlier take, so Quit behind a
            // long one finds it already saved.
            defer {
                archivedTakes.remove(pending.session.id)
                insertingIDs.remove(pending.session.id)
                secureAudio.remove(pending.session.id)
            }
            await pipeline.reopen(pending.session)
            showProcessing()
            let keyUpMs = clock.milliseconds(from: pending.session.keyDownAt, to: pending.cancelledAt)
            let features = await captureForProcessing(pending.audio, session: pending.session, keyUpMs: keyUpMs)
            captureFinalizations -= 1
            let waits = pendingJobs > 1
            await previous?.value
            if waits { showProcessing() }
            do {
                try await transcribeAndDeliver(pending.audio, features: features, session: pending.session, awayEpoch: awayEpoch)
            } catch {
                await failJob(pending.session, error)
            }
        }
        await processing?.value
    }

    /// Where a kept take goes is settled by the click that runs it. What its stop learned about passwords stays, and so does
    /// the pad's generation from the press, so words from before a Clear don't come back.
    private func ranAgain(_ session: DictationSession) -> DictationSession {
        var session = session
        session.releasedInScratchpad = scratchpad?.hasFocus == true
        if session.forScratchpad { scratchpad?.takeStarted(session.id) }
        return session
    }

    // MARK: Microphone lost

    /// The input went away mid-recording. What was captured is saved to disk first, then the card offers to run it. A take
    /// meant for a password field is kept in memory only, for the card.
    private func captureInterrupted() async {
        guard !shuttingDown, phase == .recording else { return }
        // Capture and history registration both suspend before the session can own its recovery card.
        if captureStarting {
            interruptedDuringStart = true
            return
        }
        guard var current = session else { return }
        current.releasedInScratchpad = scratchpad?.hasFocus == true
        captureFinalizations += 1
        defer { captureFinalizations -= 1 }
        session = nil
        let saving = endTimers(reportingStopped: false)
        endHandsFree()
        // As on a release, the stop is under way before the focus read.
        let stop = capture.beginStopSalvaging()
        // Insert can run this take later, so where it was cut off counts as much as where a release would.
        readEnd(of: &current)
        reportStopped()
        let keyUpAt = clock.nowNanos()
        var salvaged: CapturedAudio?
        do {
            salvaged = try await stop.value
        } catch {
            Log.app.error("could not keep the interrupted capture: \(String(describing: error), privacy: .public)")
            await capture.cancel()
        }
        audioQuiet?.end()
        await saving?.value
        if salvaged?.samples.isEmpty != false {
            salvaged = await pipeline.recoverPartial(current)
        }
        sounds.playError()
        pill.hide()
        releasePrewarm(current)
        guard let audio = salvaged, !audio.samples.isEmpty else {
            await pipeline.finish(current, .failed, errorMessage: "microphone disconnected")
            reportFinished(current, .failed)
            pill.showMessage(PillMessage("Microphone disconnected", detail: "No audio could be recovered", isError: true), duration: 3)
            finished()
            return
        }
        let keyUpMs = clock.milliseconds(from: current.keyDownAt, to: keyUpAt)
        let features = await captureForProcessing(audio, session: current, keyUpMs: keyUpMs)
        await pipeline.finish(current, .failed, errorMessage: DictationRecovery.interruptedMessage)
        // Sent now, not when the card is answered: the card can sit unanswered for good.
        reportFinished(current, .failed)
        interrupted = PendingInterruption(session: current, audio: audio, features: features, keyUpAt: keyUpAt)
        Log.app.info("microphone lost mid-recording; kept \(audio.samples.count, privacy: .public) samples")
        guard !shuttingDown else { finished(); return }
        cards.present(
            .micDisconnected(seconds: audio.audioMs / 1000),
            actions: [
                .insert: { [weak self] in Task { await self?.insertInterrupted() } },
                .discard: { [weak self] in Task { await self?.discardInterrupted() } },
            ])
        finished()
    }

    /// History was cleared: a kept Undo recording, a microphone-disconnect recording and a deferred verdict card all hold
    /// cleared content, so none of them can run or be shown afterward.
    func discardHistoryState() {
        discardPendingUndo()
        dropInterruption()
        deferredVerdictCard = nil
    }

    /// Whether this take's kept audio is being inserted right now. Deleting its row then would leave the paste with no take.
    func isInserting(_ id: String) -> Bool { insertingIDs.contains(id) }

    /// The take is being deleted from History: its kept audio and the card offering to insert or undo it go with it, so
    /// the audio in memory can't be typed after the row and the file are gone.
    func discardPending(for id: String) {
        if interrupted?.session.id == id {
            dropInterruption()
            unsavedQueuedAudio[id] = nil
            cards.dismiss()
        }
        if undo?.session.id == id { discardPendingUndo() }
        discardedTakeIDs.append(id)
        if discardedTakeIDs.count > Self.discardedTakeCap { discardedTakeIDs.removeFirst() }
        cards.dismiss(ifTakeID: id)
        if deferredVerdictCard?.takeID == id { deferredVerdictCard = nil }
        // A read-back still running for the take ends with nothing to show.
        for (key, pending) in verifying where pending.session.id == id { verifying[key] = nil }
    }

    func wasDiscarded(_ id: String) -> Bool { discardedTakeIDs.contains(id) }

    /// Raises the card for a Paste Last that just finished, owned by the take whose text it shows so deleting that take
    /// takes it down. A take whose delete began while the paste was suspended has already had its cards taken down, so it
    /// raises none.
    func presentPasteLastCard(for result: DeliveryResult, transcript: String, takeID: String?) {
        if let takeID, wasDiscarded(takeID) { return }
        if let card = DeliveryCard.forDelivery(result, transcript: transcript, copyOnly: copyOnly()) {
            cards.present(card, takeID: takeID)
        } else if result.transcriptStaysOnClipboard {
            showNotice(Self.clipboardKeptNotice)
        }
    }

    /// The delete that `discardPending` announced failed, so the take is still in History and its card may be raised.
    func restoreDiscarded(_ id: String) {
        discardedTakeIDs.removeAll { $0 == id }
    }

    /// The pending interruption goes without a retry job to end its archive mark.
    private func dropInterruption() {
        if let pending = interrupted { archivedTakes.remove(pending.session.id) }
        interrupted = nil
    }

    /// The card's Insert: runs the saved recording like any other and delivers wherever focus is now.
    func insertInterrupted() async {
        guard !shuttingDown, canStartRecording(), var pending = interrupted else { return }
        interrupted = nil
        let awayEpoch = screenInterruptions?.awayEpoch
        pending.session = ranAgain(pending.session)
        insertingIDs.insert(pending.session.id)
        pending.session.report?.reopen()
        noteFocus(for: pending.session.report)
        enqueue { [self, pending] previous in
            defer {
                archivedTakes.remove(pending.session.id)
                insertingIDs.remove(pending.session.id)
            }
            await previous?.value
            showProcessing()
            do {
                try await transcribeAndDeliver(
                    pending.audio, features: pending.features, session: pending.session, awayEpoch: awayEpoch)
            } catch {
                await failJob(pending.session, error)
            }
        }
        await processing?.value
    }

    /// The card's Discard: the row ends as cancelled and the audio stays in the archive, unless the take was meant for a
    /// password field and has none.
    func discardInterrupted() async {
        guard let pending = interrupted else { return }
        interrupted = nil
        unsavedQueuedAudio[pending.session.id] = nil
        archivedTakes.remove(pending.session.id)
        await pipeline.finish(pending.session, .cancelled)
    }

    // MARK: Failure

    /// A recording that never got going.
    private func fail(_ session: DictationSession, _ error: Error) async {
        Log.app.error("dictation failed: \(String(describing: error), privacy: .public)")
        scratchpad?.takeEnded(session.id)
        let saving = endTimers()
        await capture.cancel()
        await saving?.value
        pipeline.discardPartial(session)
        releasePrewarm(session)
        await pipeline.finish(session, .failed, errorMessage: String(describing: error))
        sounds.playError()
        pill.showMessage(Self.pillMessage(for: error), duration: 3)
        finished()
    }

    /// A cancelled job can surface as the engine's own error (a dropped URLSession request, a wrapped throw) rather than
    /// a `CancellationError`, so the task's own state counts too.
    private static func isCancellation(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// A queued dictation that failed after its capture ended. The capture may be recording something newer, so it is
    /// left alone, and so is the pill.
    private func failJob(_ session: DictationSession, _ error: Error) async {
        if Self.isCancellation(error) {
            releasePrewarm(session)
            await pipeline.finish(session, .cancelled)
            reportFinished(session, .cancelled)
            if phase != .recording { pill.showMessage("Cancelled", duration: 2.5) }
            return
        }
        Log.app.error("dictation failed: \(String(describing: error), privacy: .public)")
        releasePrewarm(session)
        await pipeline.finish(session, .failed, errorMessage: String(describing: error))
        reportFinished(session, .failed)
        sounds.playError()
        if phase != .recording {
            pill.showMessage(Self.pillMessage(for: error, audio: savedAudio(for: session)), duration: 3)
        }
    }

    static let microphoneAccessMessage = PillMessage(
        "Microphone access needed", detail: "Allow it in System Settings", isError: true
    )

    static let busyMessage = PillMessage("Mouthtype is busy", detail: "Try again in a moment")

    /// Why a take recorded during a model load couldn't be transcribed.
    enum EngineWaitError: Error { case timedOut, failed }

    /// Where a failed take's audio ended up.
    enum SavedAudio { case none, listed, unlisted }

    /// Saved Recordings lists a failed row that isn't secure. A take whose row never opened has its WAV in the archive only.
    private func savedAudio(for session: DictationSession) -> SavedAudio {
        // A take meant for a password field has lost its audio by now.
        guard archivedTakes.contains(session.id), !session.meantSecure else { return .none }
        return session.rowOpen ? .listed : .unlisted
    }

    /// A failed take whose audio was archived says where it is instead of asking for a retry.
    static func pillMessage(for error: Error, audio: SavedAudio = .none) -> PillMessage {
        if let error = error as? EngineWaitError {
            let detail =
                switch audio {
                case .none: "Try again"
                case .listed: "Audio saved. Recover it from Saved Recordings"
                case .unlisted: "Audio saved on this Mac"
                }
            return PillMessage(error == .failed ? "Speech model unavailable" : "Speech model still loading", detail: detail, isError: true)
        }
        guard let error = error as? CaptureError else {
            let detail =
                switch audio {
                case .none: "Try again"
                case .listed: "Audio saved. Recover it from Saved Recordings"
                case .unlisted: "Audio saved on this Mac"
                }
            return PillMessage("Transcription failed", detail: detail, isError: true)
        }
        switch error {
        case .microphoneDenied, .microphonePending: return microphoneAccessMessage
        case .noInputDevice, .invalidInputFormat:
            return PillMessage("No microphone found", detail: "Connect one and try again", isError: true)
        case .selectedMicrophoneUnavailable:
            return PillMessage("Chosen microphone unavailable", detail: "Choose an input in Mouthtype Settings", isError: true)
        case .microphonePreferenceUnreadable:
            return PillMessage("Check microphone choice", detail: "Choose an input in Mouthtype Settings", isError: true)
        case .routeChanged: return PillMessage("Microphone changed", detail: "Try again", isError: true)
        case .engineStartFailed, .notRecording: return PillMessage("Couldn't record", detail: "Try again", isError: true)
        case .busy: return busyMessage
        }
    }

    /// A recording ended without becoming a job.
    private func finished() {
        endHandsFree()
        session = nil
        phase = pendingJobs > 0 ? .processing : .idle
        presentDeferredVerdict()
        onAttemptFinished?()
    }

    private func presentDeferredVerdict() {
        guard phase == .idle, let (card, takeID) = deferredVerdictCard else { return }
        deferredVerdictCard = nil
        guard !wasDiscarded(takeID) else { return }
        cards.present(card, takeID: takeID)
    }

    /// A queued job ended, whatever the outcome. A recording started meanwhile keeps the phase.
    private func jobFinished() {
        pendingJobs -= 1
        if pendingJobs == 0 { pendingCancel = false }
        reportProcessing()
        if phase != .recording { phase = pendingJobs > 0 ? .processing : .idle }
        presentDeferredVerdict()
        onAttemptFinished?()
    }
}
