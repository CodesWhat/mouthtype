import AVFoundation
import AppKit
import MouthtypeCore
import Observation

/// What the app does around a meeting: asks first, starts and stops the recorder, keeps the indicator up while it records
/// and hands the saved file to Transcribe File. Only the menu, the indicator and quitting reach it.
@MainActor
final class MeetingController {
    enum Phase: Equatable { case idle, starting, recording }

    /// A recording as the Meetings menu lists it.
    struct Recording: Equatable {
        var url: URL
        var startedAt: Date
    }

    struct ArchiveSnapshot {
        var hasRecordings: Bool
        var recent: [Recording]
    }

    static let leftoverNote = "This meeting recording was cut off. The audio is recovered. Its transcript won\u{2019}t be saved automatically."
    static var limitText: String {
        let minutes = Int(MeetingRecorder.stopAfter) / 60
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    let recorder: MeetingRecorder
    let indicator: MeetingIndicator

    // The app sets these. Left alone they ask, show and open nothing, and the question is answered Cancel.

    /// False while quitting, installing an update or clearing history.
    var mayStart: @MainActor () -> Bool = { true }
    var confirm: @MainActor (_ historyPaused: Bool) -> Bool = { _ in false }
    /// Read for each question and again when handing the recording to the queue.
    var historyPaused: @MainActor () -> Bool = { false }
    var requestMicrophone: @MainActor () async -> AVAuthorizationStatus = { .denied }
    var startFailed: @MainActor (String) -> Void = { _ in }
    /// Lists a saved recording with speakers on. The last argument withholds its automatic transcript from History.
    var list: @MainActor (URL, String?, Bool) -> Void = { _, _, _ in }
    /// Says what happened to a recording that left no file to list.
    var note: @MainActor (String) -> Void = { _ in }
    var showTranscripts: @MainActor () -> Void = {}
    var openFolder: @MainActor (URL) -> Void = { _ in }
    /// Shows an earlier recording in Transcribe File.
    var openRecording: @MainActor (URL) -> Void = { _ in }
    /// `phase` changed.
    var changed: @MainActor () -> Void = {}

    private(set) var startTask: Task<Void, Never>?
    private(set) var leftovers: Task<Void, Never>?
    private let screen: ScreenInterruptionObserver
    private let archive: AudioArchive
    /// The saved transcripts and notes. The one instance, so that everything done to them is in one order.
    let textStore: MeetingTextStore
    private var isStarting = false
    private var isQuitting = false
    /// History was paused during the question or the current recording.
    private var askedWhilePaused = false
    /// A recording was seen and its result hasn't been handed on.
    private var isTaking = false
    private var announced = Phase.idle
    private var isShowDue = false
    private var isSessionAway = false
    private var sessionSwitches = 0
    /// Grows each time the screen is interrupted or the session is switched away from.
    private var departures: Int { screen.awayEpoch + sessionSwitches }

    /// `screen` is the one the recorder was made with. It is only read here.
    init(
        recorder: MeetingRecorder, screen: ScreenInterruptionObserver, archive: AudioArchive, indicator: MeetingIndicator = MeetingIndicator(),
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedCenter: NotificationCenter = DistributedNotificationCenter.default()
    ) {
        self.recorder = recorder
        self.screen = screen
        self.archive = archive
        textStore = MeetingTextStore(recordings: archive)
        self.indicator = indicator
        indicator.onStop = { [weak self] in self?.stop() }
        observeReturns(workspaceCenter: workspaceCenter, distributedCenter: distributedCenter)
        observeRecorder()
    }

    var phase: Phase {
        if recorder.state == .recording || recorder.state == .saving { return .recording }
        return isStarting || recorder.state == .starting ? .starting : .idle
    }

    var recordingsFolder: URL { archive.directory }

    /// The Finder item applies to any WAV, while the recent list shows finished recordings whose dates can be read from their names.
    func archiveSnapshot() -> ArchiveSnapshot {
        let names = archive.listedFileNames() ?? []
        let format = MeetingRecorder.idFormat()
        var hasRecordings = false
        let dated = names.compactMap { name -> (name: String, date: Date, number: Int)? in
            guard name.hasSuffix(".wav") else { return nil }
            hasRecordings = true
            guard !name.hasSuffix(".partial.wav"),
                let start = MeetingRecorder.start(ofID: String(name.dropLast(".wav".count)), using: format)
            else { return nil }
            return (name, start.date, start.number)
        }
        let recent = dated.sorted { ($0.date, $0.number) > ($1.date, $1.number) }.prefix(10).map {
            Recording(url: archive.directory.appendingPathComponent($0.name), startedAt: $0.date)
        }
        return ArchiveSnapshot(hasRecordings: hasRecordings, recent: recent)
    }

    /// Asks, then records. The question is put from the caller's own run-loop turn, as a modal inside a task would hold up
    /// everything else waiting on the main queue.
    func start() {
        sync()
        guard phase == .idle, !isQuitting, mayStart() else { return }
        askedWhilePaused = historyPaused()
        isStarting = true
        sync()
        guard confirm(askedWhilePaused) else { return finishStarting() }
        // Leaving from here on drops this start, even if they're back before it would record.
        let confirmed = departures
        startTask = Task { await record(confirmedAt: confirmed) }
    }

    func stop() {
        recorder.stop()
        sync()
    }

    func historyDidPause() {
        if phase != .idle || isTaking { askedWhilePaused = true }
    }

    /// Stops and saves before the app exits. Nothing is shown.
    func stopForQuit() {
        isQuitting = true
        recorder.stop()
        sync()
    }

    func showRecordings() { openFolder(recordingsFolder) }

    /// Finishes what a crash or a failed save left, off the main thread, and lists it.
    func finishLeftovers() {
        guard leftovers == nil else { return }
        let archive = archive
        leftovers = Task { [weak self] in
            let urls = await OffPool.run { Self.finishPartials(in: archive) }
            guard let self, !self.isQuitting, !urls.isEmpty else { return }
            // A partial recording doesn't say whether History was paused. Offer the result for this session
            // without automatically saving its text. Opening the recording again starts a new run.
            for url in urls { self.list(url, Self.leftoverNote, true) }
            self.show()
        }
    }

    nonisolated static func finishPartials(in archive: AudioArchive) -> [URL] {
        do {
            return try archive.partialIDs().compactMap { id in
                do { return try archive.finishPartial(id: id)?.url } catch {
                    log(error, "could not finish a meeting left over")
                    return nil
                }
            }
        } catch {
            log(error, "could not look for meetings left over")
            return []
        }
    }

    private func record(confirmedAt: Int) async {
        defer { finishStarting() }
        if let error = MicrophoneAccess.captureError(for: await requestMicrophone()) { return startFailed(error.localizedDescription) }
        // A new recording must not be taken for one left over.
        await leftovers?.value
        // A quit, an update or a history clear may have begun meanwhile.
        guard !isQuitting, mayStart() else { return }
        do {
            guard departures == confirmedAt else { throw MeetingRecorder.Refusal.interrupted }
            try await recorder.start(consented: true)
        } catch {
            if !isQuitting, let detail = Self.startFailureText(error) { startFailed(detail) }
        }
    }

    private func finishStarting() {
        isStarting = false
        sync()
    }

    /// The recorder also stops by itself, so its state is watched.
    private func observeRecorder() {
        withObservationTracking {
            _ = (recorder.state, recorder.elapsed, recorder.isNearingLimit, recorder.isComputerSilent)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRecorder() }
        }
        sync()
    }

    private func sync() {
        if recorder.state == .recording {
            isTaking = true
            indicator.show(
                .init(
                    elapsed: recorder.elapsed.rounded(.down), isNearingLimit: recorder.isNearingLimit,
                    isComputerSilent: recorder.isComputerSilent))
        } else {
            indicator.hide()
            if isTaking, recorder.state == .idle {
                isTaking = false
                deliver()
            }
        }
        if phase != announced {
            announced = phase
            changed()
        }
    }

    private func deliver() {
        guard !isQuitting, let reason = recorder.stopReason, let outcome = recorder.outcome else { return }
        let message = Self.message(reason: reason, outcome: outcome, lostSeconds: recorder.lostSeconds)
        if case .saved(let url) = outcome {
            list(url, message, askedWhilePaused || historyPaused())
        } else if let message {
            note(message)
        }
        show()
    }

    private func show() {
        isShowDue = true
        showIfHere()
    }

    /// The window waits for the person: not over a locked screen, and not in a session switched away from.
    private func showIfHere() {
        guard isShowDue, !isSessionAway, !screen.isAway, !screen.liveIsAway() else { return }
        isShowDue = false
        showTranscripts()
    }

    private func observeReturns(workspaceCenter: NotificationCenter, distributedCenter: NotificationCenter) {
        // Kept for the app's life, like the screen observer's own.
        _ = workspaceCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSessionAway = true
                self?.sessionSwitches += 1
            }
        }
        _ = workspaceCenter.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isSessionAway = false
                self?.showAfterHop()
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            _ = workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.showAfterHop() }
            }
        }
        _ = distributedCenter.addObserver(forName: ScreenInterruptionObserver.screenUnlocked, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.showAfterHop() }
        }
    }

    /// A turn later, so the screen observer has heard the same notification.
    private func showAfterHop() {
        Task { [weak self] in self?.showIfHere() }
    }

    /// What Transcribe File says about a recording that ended. Nil when the user stopped it and nothing is wrong.
    static func message(reason: MeetingRecorder.StopReason, outcome: MeetingRecorder.Outcome, lostSeconds: TimeInterval) -> String? {
        var sentences: [String] = []
        if let why = stopSentence(reason) { sentences.append(why) }
        switch outcome {
        case .saved: break
        case .unsaved(let partial):
            if reason != .writeFailed { sentences.append("Mouthtype couldn\u{2019}t save the recording.") }
            sentences.append(
                partial == nil ? "None of the audio could be written." : "The audio is kept and is finished the next time Mouthtype opens.")
        case .nothingRecorded: sentences.append("Nothing was recorded.")
        }
        if lostSeconds >= 1 {
            let seconds = Int(lostSeconds.rounded())
            sentences.append(seconds == 1 ? "About 1 second is missing." : "About \(seconds) seconds are missing.")
        }
        return sentences.isEmpty ? nil : sentences.joined(separator: " ")
    }

    private static func stopSentence(_ reason: MeetingRecorder.StopReason) -> String? {
        let why: String
        switch reason {
        case .user: return nil
        case .timeLimit: return "The recording stopped at the \(limitText) limit."
        case .screenAway: why = "the screen locked or the Mac went to sleep"
        case .userSwitched: why = "the Mac switched to another user"
        case .lowDiskSpace: why = "the disk is nearly full"
        case .writeFailed: why = "Mouthtype couldn\u{2019}t save it"
        case .source(.microphoneChanged): why = "the microphone changed"
        case .source(.noAudio): why = "no audio was arriving"
        case .source(.conversionFailed): why = "the audio couldn\u{2019}t be converted"
        }
        return "The recording stopped because \(why)."
    }

    /// Why a start failed and what to do. Nil when there is nothing to tell.
    static func startFailureText(_ error: any Error) -> String? {
        switch error {
        case let refusal as MeetingRecorder.Refusal:
            switch refusal {
            case .alreadyRecording, .notConsented: nil
            case .screenLocked: "Unlock this Mac, then try again."
            case .lowDiskSpace: "The disk is nearly full. Free up at least 500 MB, then try again."
            case .interrupted: "The screen locked, the Mac went to sleep or another user took over before it started. Try again."
            }
        case let failure as MeetingSourceFailure:
            switch failure {
            case .microphoneChanged: "The microphone changed or was disconnected. Check it, then try again."
            case .noAudio: "No audio was arriving. Check your microphone, then try again."
            case .conversionFailed: "The audio couldn\u{2019}t be converted. Choose another microphone in Settings, Microphone, then try again."
            }
        case let source as MeetingSourceError:
            switch source {
            case .coreAudio:
                "This Mac\u{2019}s sound couldn\u{2019}t be captured. Check that Mouthtype is allowed under System Settings > Privacy & Security > Screen & System Audio Recording, then try again."
            case .unusableFormat: "Mouthtype can\u{2019}t record from this microphone. Choose another in Settings, Microphone, then try again."
            case .alreadyStarted: "Quit Mouthtype, open it again, then try again."
            }
        case let capture as CaptureError: capture.localizedDescription
        case is CancellationError: nil
        default: "Try again. If it keeps happening, quit Mouthtype and open it again."
        }
    }

    /// The domain and code only: the description can name files.
    nonisolated private static func log(_ error: any Error, _ what: String) {
        let error = error as NSError
        Log.capture.error("\(what, privacy: .public): \(error.domain, privacy: .public) \(error.code, privacy: .public)")
    }
}
