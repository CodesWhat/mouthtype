import AVFoundation
import AppKit
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

@MainActor
private final class FlowSleep: IdleSleepHolding {
    func begin() {}
    func end() {}
}

/// A meeting with a fake source and nothing that reaches the screen, the microphone or the real data folder.
@MainActor
private final class Flow {
    let folder = TestScratch.folder("meeting-flow")
    let source = FakeMeetingSource()
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    let defaults = TestDefaults.make("meeting-flow")
    let screenState = FakeScreenState()
    var time: TimeInterval = 1_000
    var answer = true
    var asked = 0
    var listed: [(url: URL, note: String?)] = []
    var notes: [String] = []
    var failures: [String] = []
    var shows = 0
    var opened: [URL] = []
    var orderedIn = 0
    var orderedOut = 0
    var screens = [NSRect(x: 0, y: 0, width: 1_440, height: 875)]
    private(set) var recorder: MeetingRecorder!
    private(set) var meeting: MeetingController!
    var archive: AudioArchive { MeetingRecorder.archive(supportDirectory: folder) }
    var files: [String] { (archive.listedFileNames() ?? []).sorted() }

    init() {
        let screen = ScreenInterruptionObserver(workspaceCenter: workspace, distributedCenter: distributed, state: screenState)
        recorder = MeetingRecorder(
            source: source, screen: screen, archive: archive, workspaceCenter: workspace, now: { [unowned self] in time },
            freeBytes: { _ in 1 << 40 }, sleep: FlowSleep(), tickInterval: .seconds(3_600))
        let indicator = MeetingIndicator()
        indicator.orderIn = { [unowned self] _ in orderedIn += 1 }
        indicator.orderOut = { [unowned self] _ in orderedOut += 1 }
        indicator.screensSource = { [unowned self] in screens }
        meeting = MeetingController(
            recorder: recorder, screen: screen, archive: archive, indicator: indicator, workspaceCenter: workspace,
            distributedCenter: distributed)
        fake(meeting)
    }

    /// Also used after `AppDelegate.attach`, to take back what would ask or show.
    func fake(_ meeting: MeetingController) {
        meeting.confirm = { [unowned self] _ in
            asked += 1
            return answer
        }
        meeting.historyPaused = { [unowned self] in HistoryPauseSetting.isPaused(defaults) }
        meeting.requestMicrophone = { .authorized }
        meeting.startFailed = { [unowned self] in failures.append($0) }
        meeting.showTranscripts = { [unowned self] in shows += 1 }
        meeting.openFolder = { [unowned self] in opened.append($0) }
        meeting.list = { [unowned self] url, text, _ in listed.append((url, text)) }
        meeting.note = { [unowned self] in notes.append($0) }
    }

    func start() async {
        meeting.start()
        await meeting.startTask?.value
    }

    /// Advances the clock and runs the tick the timer would.
    func pass(_ seconds: TimeInterval, samples: [Float] = [0.1], computerPeak: Float = 0.5) {
        time += seconds
        source.send(samples, computerPeak: computerPeak)
        recorder.tick()
    }

    var indicator: MeetingIndicator { meeting.indicator }

    func lock() { distributed.post(name: ScreenInterruptionObserver.screenLocked, object: nil) }
    func unlock() { distributed.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil) }
}

@MainActor private final class Picked {
    var value: [String] = []
}

private enum Departure: CaseIterable {
    case lock, sleep, userSwitch

    @MainActor func leaveAndComeBack(_ flow: Flow) {
        switch self {
        case .lock:
            flow.lock()
            flow.unlock()
        case .sleep:
            flow.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            flow.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        case .userSwitch:
            flow.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
            flow.workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        }
    }
}

/// Lets what a notification or an observation queued on the main actor run.
@MainActor private func settle() async {
    for _ in 0..<50 { await Task.yield() }
}

private func tone(_ frequency: Double, seconds: Double) -> [Float] {
    (0..<Int(seconds * 16_000)).map { Float(0.5 * sin(2 * .pi * frequency * Double($0) / 16_000)) }
}

/// One word in each of the two seconds.
private struct ToneEngine: Transcriber {
    let id = "tones", displayName = "Tones"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(
            text: "Low. High.",
            words: [WordTiming(word: "Low.", start: 0.2, end: 0.8, confidence: 1), WordTiming(word: "High.", start: 1.2, end: 1.8, confidence: 1)],
            processingSeconds: 0, engineID: id)
    }
}

/// Tells the speakers apart by the pitch of each second it is given.
private struct ToneSpeakers: SpeakerDiarizing {
    func prepare(report: @escaping @Sendable (EnginePreparation) async -> Void) async throws { await report(.cached) }
    func spans(in samples: [Float]) async throws -> [SpeakerSpan] {
        stride(from: 0, to: samples.count, by: 16_000).map { start in
            let second = samples[start..<min(start + 16_000, samples.count)]
            let crossings = zip(second, second.dropFirst()).count { ($0 < 0) != ($1 < 0) }
            let at = Double(start) / 16_000
            return SpeakerSpan(speaker: crossings < 1_300 ? "low" : "high", start: at, end: at + 1)
        }
    }
}

private final class QuietDriver: UpdateDriving {
    weak var delegate: (any UpdateDriverDelegate)?
    var onChange: (() -> Void)?
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = false
    func start() throws {}
    func checkForUpdates() {}
}

private final class QuietInput: CaptureInputDriving {
    func prepare(device: InputDevice, followsDefault: Bool) throws {}
    func start(device: InputDevice, followsDefault: Bool, sink: InputSink) throws -> InputDevice { device }
    func stop() {}
    func releaseReady(wait: Bool) {}
    func readySettingChanged() {}
}

@MainActor @Suite struct MeetingFlowTests {
    @Test func cancelStartsNothingAndTheQuestionIsAskedAgain() async {
        let flow = Flow()
        flow.answer = false
        await flow.start()
        #expect(flow.asked == 1 && flow.source.starts == 0 && flow.meeting.phase == .idle)
        await flow.start()
        #expect(flow.asked == 2 && flow.source.starts == 0)
        #expect(flow.orderedIn == 0 && !FileManager.default.fileExists(atPath: flow.folder.path))

        flow.answer = true
        await flow.start()
        flow.meeting.stop()
        await flow.start()
        #expect(flow.asked == 4 && flow.source.starts == 2)
        flow.meeting.stop()
    }

    @Test func theQuestionCancelsOnReturnAndEscape() throws {
        let alert = MeetingConsent.alert()
        #expect(alert.messageText == "Record this meeting?")
        #expect(alert.informativeText.hasPrefix("Mouthtype will record your microphone and everything this Mac plays."))
        #expect(alert.informativeText.hasSuffix("\n\nThe recording and its transcript stay on this Mac until you delete them."))
        #expect(alert.buttons.map(\.title) == ["Cancel", "Record"])
        #expect(alert.buttons[0].keyEquivalent == "\r" && alert.buttons[1].keyEquivalent.isEmpty)
        let escape = try #require(alert.window.contentView?.subviews.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\u{1b}" })
        #expect(escape.target === alert.buttons[0])
        #expect(!alert.showsSuppressionButton)
    }

    @Test func aDeniedMicrophoneSaysWhereToAllowIt() async {
        let flow = Flow()
        flow.meeting.requestMicrophone = { .denied }
        await flow.start()
        #expect(flow.failures == [CaptureError.microphoneDenied.localizedDescription])
        #expect(flow.source.starts == 0 && flow.meeting.phase == .idle && flow.orderedIn == 0)
    }

    @Test(arguments: Departure.allCases)
    private func leavingAfterConfirmingDropsTheStartEvenIfBackByThen(departure: Departure) async {
        let flow = Flow()
        flow.meeting.requestMicrophone = {
            departure.leaveAndComeBack(flow)
            return .authorized
        }
        await flow.start()
        #expect(flow.source.starts == 0 && flow.meeting.phase == .idle && flow.orderedIn == 0 && flow.files.isEmpty)
        #expect(flow.failures == [MeetingController.startFailureText(MeetingRecorder.Refusal.interrupted)])

        // Asked again, it records.
        flow.meeting.requestMicrophone = { .authorized }
        await flow.start()
        #expect(flow.source.starts == 1)
        flow.meeting.stop()
    }

    @Test func leavingWhileLeftoversAreFinishedDropsTheStart() async throws {
        let flow = Flow()
        try flow.archive.appendPartial(samples: [0.1], id: "a")
        // Called from the recovery, which the start waits for.
        flow.meeting.list = { _, _, _ in Departure.lock.leaveAndComeBack(flow) }
        flow.meeting.finishLeftovers()
        await flow.start()
        #expect(flow.source.starts == 0)
        #expect(flow.failures == [MeetingController.startFailureText(MeetingRecorder.Refusal.interrupted)])
    }

    @Test func aPermissionPromptIsNotLeaving() async {
        let flow = Flow()
        flow.meeting.requestMicrophone = {
            // The prompt takes focus from whatever had it.
            flow.workspace.post(name: NSWorkspace.didDeactivateApplicationNotification, object: nil)
            flow.workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
            await Task.yield()
            return .authorized
        }
        await flow.start()
        #expect(flow.source.starts == 1 && flow.failures.isEmpty)
        flow.meeting.stop()
    }

    @Test func theMeetingThatEndedIsPickedBeforeTheWindowOpens() async throws {
        let flow = Flow()
        let (queue, picked) = wiredQueue(flow)

        await flow.start()
        flow.pass(1)
        flow.meeting.stop()

        #expect(queue.items.count == 2)
        #expect(picked.value == [queue.items[1].model.filename])
    }

    @Test func theLastLeftoverIsPicked() async throws {
        let flow = Flow()
        let (_, picked) = wiredQueue(flow)
        try flow.archive.appendPartial(samples: [0.1], id: "a")
        try flow.archive.appendPartial(samples: [0.1], id: "c")

        flow.meeting.finishLeftovers()
        await flow.meeting.leftovers?.value

        #expect(picked.value == ["c.wav"])
    }

    @Test func aRecordingWithNoFileLeavesThePickAlone() async {
        let flow = Flow()
        let (queue, picked) = wiredQueue(flow)

        await flow.start()
        flow.meeting.stop()

        #expect(queue.unlistedNote == "Nothing was recorded.")
        #expect(picked.value == ["earlier.wav"])
    }

    /// The app's own listing into a queue holding one picked file, and the row picked each time the window is opened.
    private func wiredQueue(_ flow: Flow) -> (FileTranscriptionQueue, Picked) {
        let delegate = AppDelegate.forTesting()
        let queue = FileTranscriptionQueue(
            makeJob: { throw CocoaError(.featureUnsupported) }, defaults: TestDefaults.make("meeting-pick"), copy: { _ in })
        delegate.fileTranscriptionQueue = queue
        delegate.attach(flow.meeting)
        let (list, note) = (flow.meeting.list, flow.meeting.note)
        flow.fake(flow.meeting)
        // The delegate is weakly held by what it wired, so it rides along.
        flow.meeting.list = { url, text, paused in withExtendedLifetime(delegate) { list(url, text, paused) } }
        flow.meeting.note = { text in withExtendedLifetime(delegate) { note(text) } }
        let picked = Picked()
        flow.meeting.showTranscripts = { picked.value.append(queue.shown?.model.filename ?? "") }
        let earlier = URL(fileURLWithPath: "/not-opened/earlier.wav")
        queue.add([earlier])
        queue.select(earlier)
        return (queue, picked)
    }

    @Test func clearingHistoryWaitsForTheRecoveryWithClearingAlreadyOn() async throws {
        let flow = Flow()
        let store = try TranscriptStore(url: TestScratch.folder("meeting-history").appendingPathComponent("mouthtype.sqlite"))
        let home = HomeLogModel(store: store)
        home.meetingStore = MeetingTextStore(recordings: flow.archive)
        var clearing = false
        home.clearingChanged = { clearing = $0 }
        home.meetingRecovery = {
            #expect(clearing)
            await Task.yield()
            // What the recovery renames into place while the clear waits.
            #expect(throws: Never.self) { try flow.archive.write(samples: [0.1], id: "recovered") }
        }
        #expect(await home.clearHistory())
        #expect(flow.files.isEmpty && !clearing)
    }

    @Test func clearingHistoryAtLaunchWaitsForTheLeftovers() async throws {
        let flow = Flow()
        let store = try TranscriptStore(url: TestScratch.folder("meeting-history").appendingPathComponent("mouthtype.sqlite"))
        try flow.archive.appendPartial(samples: [0.1], id: "a")
        let delegate = AppDelegate.forTesting()
        delegate.attach(flow.meeting)
        flow.fake(flow.meeting)
        delegate.settingsStore = store
        let home = delegate.settingsWindow.model.home
        home.canClear = { true }

        flow.meeting.finishLeftovers()
        #expect(await home.clearHistory())

        #expect(flow.listed.map(\.url.lastPathComponent) == ["a.wav"])
        #expect(flow.files.isEmpty)
        withExtendedLifetime(delegate) {}
    }

    @Test func nothingIsAskedWhenTheAppSaysNo() async {
        let flow = Flow()
        flow.meeting.mayStart = { false }
        await flow.start()
        #expect(flow.asked == 0 && flow.source.starts == 0)
    }

    @Test func startingDisablesTheItemAndShowsNoIndicator() async {
        let flow = Flow()
        let section = MeetingMenuSection(meeting: flow.meeting)
        flow.source.duringStart = {
            #expect(flow.meeting.phase == .starting && !flow.indicator.isShown)
            section.refresh()
            #expect(section.items[0].title == "Record Meeting\u{2026}" && !section.items[0].isEnabled)
            flow.meeting.start()
        }
        await flow.start()
        #expect(flow.asked == 1 && flow.source.starts == 1)
        flow.meeting.stop()
    }

    @Test func theIndicatorIsUpExactlyWhileRecordingAndNeverTakesFocus() async {
        let flow = Flow()
        let panel = flow.indicator.panel
        #expect(!flow.indicator.isShown && flow.orderedIn == 0)
        await flow.start()
        #expect(flow.indicator.isShown && flow.orderedIn == 1 && flow.orderedOut == 0)
        #expect(!panel.canBecomeKey && !panel.canBecomeMain && panel.styleMask.contains(.nonactivatingPanel))
        #expect(!panel.styleMask.contains(.closable) && !panel.hidesOnDeactivate && !panel.canHide)
        #expect(panel.collectionBehavior.isSuperset(of: [.canJoinAllSpaces, .fullScreenAuxiliary]))
        #expect(!panel.isVisible)
        flow.indicator.onStop()
        #expect(!flow.indicator.isShown && flow.orderedOut == 1 && flow.recorder.stopReason == .user)
    }

    @Test func theIndicatorHidesOnLockAndTheTranscriptWaitsForTheUnlock() async throws {
        let flow = Flow()
        await flow.start()
        flow.pass(1)
        flow.lock()
        await pollUntil(deadline: .seconds(2)) { !flow.indicator.isShown }
        #expect(!flow.indicator.isShown && flow.orderedOut == 1)
        #expect(flow.listed.map(\.note) == ["The recording stopped because the screen locked or the Mac went to sleep."])
        #expect(flow.shows == 0)
        flow.unlock()
        await pollUntil(deadline: .seconds(2)) { flow.shows == 1 }
        #expect(flow.shows == 1)
        flow.unlock()
        await settle()
        #expect(flow.shows == 1)
    }

    @Test func theTranscriptWaitsForTheSessionToComeBack() async {
        let flow = Flow()
        await flow.start()
        flow.pass(1)
        flow.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        await pollUntil(deadline: .seconds(2)) { !flow.listed.isEmpty }
        #expect(flow.listed.map(\.note) == ["The recording stopped because the Mac switched to another user."])
        #expect(flow.shows == 0 && !flow.indicator.isShown)
        flow.workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        await pollUntil(deadline: .seconds(2)) { flow.shows == 1 }
        #expect(flow.shows == 1)
    }

    @Test func theIndicatorHidesOnAFailure() async {
        let flow = Flow()
        await flow.start()
        flow.pass(1)
        flow.source.fail(.noAudio)
        await pollUntil(deadline: .seconds(2)) { !flow.listed.isEmpty }
        #expect(!flow.indicator.isShown && flow.orderedOut == 1 && flow.shows == 1)
        #expect(flow.listed.map(\.note) == ["The recording stopped because no audio was arriving."])
    }

    @Test func aCancelledOrFailedStartNeverShowsTheIndicator() async {
        let cancelled = Flow()
        cancelled.source.duringStart = { cancelled.lock() }
        await cancelled.start()
        #expect(cancelled.orderedIn == 0 && !cancelled.indicator.isShown && cancelled.meeting.phase == .idle)
        #expect(cancelled.failures == [MeetingController.startFailureText(MeetingRecorder.Refusal.interrupted)])
        #expect(cancelled.listed.isEmpty && cancelled.notes.isEmpty && cancelled.shows == 0)

        let failed = Flow()
        failed.source.startError = MeetingSourceError.coreAudio("AudioHardwareCreateProcessTap", -1)
        await failed.start()
        #expect(failed.orderedIn == 0 && !failed.indicator.isShown)
        #expect(failed.failures.count == 1 && failed.failures[0].contains("Screen & System Audio Recording"))
    }

    @Test func everyStartRefusalSaysWhatToDo() {
        let errors: [any Error] = [
            MeetingRecorder.Refusal.screenLocked, MeetingRecorder.Refusal.lowDiskSpace, MeetingRecorder.Refusal.interrupted,
            MeetingSourceFailure.microphoneChanged, MeetingSourceFailure.noAudio, MeetingSourceFailure.conversionFailed,
            MeetingSourceError.unusableFormat, MeetingSourceError.alreadyStarted, CaptureError.noInputDevice, DeniedStart(),
        ]
        for error in errors { #expect(MeetingController.startFailureText(error)?.isEmpty == false) }
        #expect(MeetingController.startFailureText(MeetingRecorder.Refusal.alreadyRecording) == nil)
        #expect(MeetingController.startFailureText(CancellationError()) == nil)
    }

    @Test func theSecondLineGrowsThePanelAndKeepsItsCorner() async {
        let flow = Flow()
        await flow.start()
        let panel = flow.indicator.panel
        let corner = NSPoint(x: 1_440 - MeetingIndicator.margin, y: 875 - MeetingIndicator.margin)
        #expect(NSPoint(x: panel.frame.maxX, y: panel.frame.maxY) == corner)
        #expect(panel.frame.width == MeetingIndicatorView.width)
        let short = panel.frame.height

        flow.pass(31, computerPeak: 0)
        await pollUntil(deadline: .seconds(2)) { flow.indicator.reading?.isComputerSilent == true }
        #expect(flow.indicator.reading == .init(elapsed: 31, isNearingLimit: false, isComputerSilent: true))
        #expect(panel.frame.height > short + 20)
        #expect(NSPoint(x: panel.frame.maxX, y: panel.frame.maxY) == corner)

        flow.pass(MeetingRecorder.warnAfter - 31)
        await pollUntil(deadline: .seconds(2)) { flow.indicator.reading?.isNearingLimit == true }
        #expect(flow.indicator.reading == .init(elapsed: MeetingRecorder.warnAfter, isNearingLimit: true, isComputerSilent: false))

        // Dragged, then back on the next recording where it was left.
        panel.setFrameOrigin(NSPoint(x: 100, y: 200))
        let left = NSPoint(x: panel.frame.maxX, y: panel.frame.maxY)
        flow.meeting.stop()
        await flow.start()
        #expect(NSPoint(x: panel.frame.maxX, y: panel.frame.maxY) == left)
        flow.meeting.stop()

        // The display it was left on has gone.
        flow.screens = [NSRect(x: 3_000, y: 0, width: 800, height: 600)]
        await flow.start()
        #expect(panel.frame.maxX == 3_800 - MeetingIndicator.margin)
        flow.meeting.stop()
    }

    @Test func theClockAndTheLimit() {
        #expect(MeetingIndicatorView.clock(0) == "0:00")
        #expect(MeetingIndicatorView.clock(245) == "4:05")
        #expect(MeetingIndicatorView.clock(3_723) == "1:02:03")
        #expect(MeetingController.limitText == "1:59")
        #expect(MeetingIndicatorView.limitLine == "Stops by itself at 1:59.")
    }

    @Test(arguments: [
        (MeetingRecorder.StopReason.screenAway, "The recording stopped because the screen locked or the Mac went to sleep."),
        (.userSwitched, "The recording stopped because the Mac switched to another user."),
        (.timeLimit, "The recording stopped at the 1:59 limit."),
        (.lowDiskSpace, "The recording stopped because the disk is nearly full."),
        (.writeFailed, "The recording stopped because Mouthtype couldn\u{2019}t save it."),
        (.source(.microphoneChanged), "The recording stopped because the microphone changed."),
        (.source(.noAudio), "The recording stopped because no audio was arriving."),
        (.source(.conversionFailed), "The recording stopped because the audio couldn\u{2019}t be converted."),
    ])
    func eachStopReasonHasItsSentence(reason: MeetingRecorder.StopReason, sentence: String) {
        let url = URL(fileURLWithPath: "/not-opened/meeting.wav")
        #expect(MeetingController.message(reason: reason, outcome: .saved(url), lostSeconds: 0) == sentence)
    }

    @Test func whatIsMissingAndWhatWasntSaved() {
        let url = URL(fileURLWithPath: "/not-opened/meeting.wav")
        func message(_ reason: MeetingRecorder.StopReason, _ outcome: MeetingRecorder.Outcome, lost: TimeInterval = 0) -> String? {
            MeetingController.message(reason: reason, outcome: outcome, lostSeconds: lost)
        }
        #expect(message(.user, .saved(url)) == nil)
        #expect(message(.user, .saved(url), lost: 0.9) == nil)
        #expect(message(.user, .saved(url), lost: 1) == "About 1 second is missing.")
        #expect(message(.user, .saved(url), lost: 2.6) == "About 3 seconds are missing.")
        #expect(
            message(.user, .unsaved(partial: url))
                == "Mouthtype couldn\u{2019}t save the recording. The audio is kept and is finished the next time Mouthtype opens.")
        #expect(
            message(.writeFailed, .unsaved(partial: url))
                == "The recording stopped because Mouthtype couldn\u{2019}t save it. The audio is kept and is finished the next time Mouthtype opens.")
        #expect(
            message(.writeFailed, .unsaved(partial: nil))
                == "The recording stopped because Mouthtype couldn\u{2019}t save it. None of the audio could be written.")
        #expect(message(.user, .nothingRecorded) == "Nothing was recorded.")
    }

    @Test func aRecordingThatCantBeWrittenIsReportedNotListed() async throws {
        let flow = Flow()
        await flow.start()
        // A file where the recordings folder should be.
        try FileManager.default.createDirectory(at: flow.archive.directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: flow.archive.directory)
        flow.pass(1)
        await pollUntil(deadline: .seconds(2)) { !flow.notes.isEmpty }
        #expect(flow.listed.isEmpty && flow.shows == 1 && !flow.indicator.isShown)
        #expect(flow.notes == ["The recording stopped because Mouthtype couldn\u{2019}t save it. None of the audio could be written."])
    }

    @Test func stoppingListsTheSavedFileAndShowsIt() async throws {
        let flow = Flow()
        await flow.start()
        flow.pass(1)
        flow.meeting.stop()
        let item = try #require(flow.listed.first)
        #expect(flow.listed.count == 1 && item.note == nil && flow.shows == 1)
        #expect(flow.files == [item.url.lastPathComponent])
        await settle()
        #expect(flow.listed.count == 1)
    }

    @Test func twoTonesComeOutAsTwoSpeakersAndTheSettingIsLeftAlone() async throws {
        let flow = Flow()
        let defaults = TestDefaults.make("meeting-speakers")
        let notes = FakeNotesModel()
        notes.reply = { _ in FakeNotesModel.notes("Two tones were heard.", items: ["Speaker 2 answers the low one."]) }
        var copied: [String] = []
        let queue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: MacAudioFileDecoder(), engine: ToneEngine()) },
            makeSpeakerDiarizer: { ToneSpeakers() }, defaults: defaults, notesModel: notes, languageDetector: EnglishNotes(),
            copy: { copied.append($0) })
        flow.meeting.list = { url, text, _ in queue.add([url], identifyingSpeakers: true, note: text) }
        #expect(!queue.identifySpeakers)

        await flow.start()
        flow.pass(1, samples: tone(440, seconds: 1))
        flow.pass(1, samples: tone(880, seconds: 1))
        flow.meeting.stop()
        await pollUntil { queue.items.first?.model.state == .finished }

        let item = try #require(queue.items.first)
        #expect(item.model.text == "Speaker 1: Low.\n\nSpeaker 2: High.")
        #expect(!queue.identifySpeakers && defaults.object(forKey: FileTranscriptionQueue.identifySpeakersKey) == nil)
        // Its speakers are what was asked for, so there is nothing to run again.
        #expect(!queue.canRunAgain(item))

        queue.makeNotes(item.id)
        await pollUntil { item.model.notes != nil }
        #expect(notes.prompts.count == 1 && notes.prompts[0].user.contains("Speaker 1: Low.\n\nSpeaker 2: High."))
        #expect(item.model.notes == MeetingNotes(summary: "Two tones were heard.", actionItems: ["Speaker 2 answers the low one."]))
        item.model.copy()
        #expect(
            copied == [
                "Summary\n\nTwo tones were heard.\n\nAction items\n\n- Speaker 2 answers the low one.\n\nTranscript\n\n"
                    + "Speaker 1: Low.\n\nSpeaker 2: High."
            ])
    }

    @Test func aNoteForNothingListedGoesWhenAFileIsAdded() {
        let queue = FileTranscriptionQueue(
            makeJob: { throw CocoaError(.featureUnsupported) }, defaults: TestDefaults.make("meeting-note"), copy: { _ in })
        queue.report("Nothing was recorded.")
        #expect(queue.unlistedNote == "Nothing was recorded.")
        queue.add([URL(fileURLWithPath: "/not-opened/a.wav")])
        #expect(queue.unlistedNote == nil && queue.items.first?.note == nil && queue.items.first?.alwaysIdentifiesSpeakers == false)
    }

    @Test func quittingWhileRecordingSavesAndShowsNothing() async throws {
        let flow = Flow()
        let delegate = AppDelegate.forTesting()
        delegate.micCapture = MicCapture(
            capture: AudioCapture(
                input: QuietInput(),
                resolveInput: { CaptureInputSelection(device: InputDevice(sampleRate: 48_000, channels: 1, id: 1), followsDefault: false) }))
        delegate.attach(flow.meeting)
        flow.fake(flow.meeting)
        HistoryPauseSetting.set(true, in: flow.defaults)
        await flow.start()
        HistoryPauseSetting.set(false, in: flow.defaults)
        flow.pass(1)
        flow.source.send([0.2])

        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        guard case .saved(let url) = flow.recorder.outcome else {
            Issue.record("not saved")
            return
        }
        #expect(flow.files == [url.lastPathComponent])
        #expect(try AudioArchive.read(contentsOf: url).count == 2)
        await settle()
        #expect(flow.listed.isEmpty && flow.shows == 0 && !flow.indicator.isShown)
        // A later launch has nothing to list, so nothing transcribes it unasked.
        #expect(MeetingController.finishPartials(in: flow.archive).isEmpty)
    }

    private enum Pausing: CaseIterable { case atTheQuestion, duringTheRecording, pausedThenResumed }

    @Test(arguments: Pausing.allCases)
    private func aMeetingRecordedWithHistoryPausedIsNotSavedAsText(pausing: Pausing) async throws {
        let flow = Flow()
        let delegate = AppDelegate.forTesting()
        let store = flow.meeting.textStore
        func makeQueue() -> FileTranscriptionQueue {
            FileTranscriptionQueue(
                makeJob: { AudioFileTranscription(decoder: MacAudioFileDecoder(), engine: ToneEngine()) }, defaults: flow.defaults,
                meetingStore: { store }, copy: { _ in })
        }
        let queue = makeQueue()
        delegate.fileTranscriptionQueue = queue
        delegate.attach(flow.meeting)
        let list = flow.meeting.list
        flow.fake(flow.meeting)
        flow.meeting.list = { url, text, paused in withExtendedLifetime(delegate) { list(url, text, paused) } }

        if pausing == .atTheQuestion { HistoryPauseSetting.set(true, in: flow.defaults) }
        await flow.start()
        HistoryPauseSetting.set(pausing == .duringTheRecording, in: flow.defaults)
        if pausing == .pausedThenResumed {
            let settings = SettingsModel(defaults: flow.defaults)
            settings.onHistoryPaused = flow.meeting.historyDidPause
            settings.setHistoryPaused(true)
            settings.setHistoryPaused(false)
        }
        flow.pass(2, samples: tone(200, seconds: 2))
        flow.meeting.stop()
        await pollUntil { queue.items.first?.model.state == .finished }
        store.flush()
        await settle()

        let item = try #require(queue.items.first)
        let url = try #require(flow.recorder.outcome.flatMap { if case .saved(let url) = $0 { url } else { nil } })
        let name = try #require(store.id(for: url))
        #expect(await store.load(id: name) == nil)
        #expect(item.model.isUnsaved)

        // Opened later with History on, it is transcribed again and saved.
        HistoryPauseSetting.set(false, in: flow.defaults)
        let later = makeQueue()
        await later.openMeeting(url)
        await pollUntil { later.items.first?.model.state == .finished }
        store.flush()
        #expect(await store.load(id: name) != nil)
    }

    @Test func leftoversAreFinishedAndOneBadFileDoesntStopTheRest() async throws {
        let flow = Flow()
        var withheld: [Bool] = []
        let list = flow.meeting.list
        flow.meeting.list = { url, note, paused in
            withheld.append(paused)
            list(url, note, paused)
        }
        try flow.archive.appendPartial(samples: [0.1, 0.2], id: "a")
        try Data(repeating: 7, count: 100).write(to: flow.archive.partialURL(for: "b"))
        try flow.archive.appendPartial(samples: [0.3], id: "c")

        flow.meeting.finishLeftovers()
        await flow.meeting.leftovers?.value

        #expect(flow.listed.map(\.url.lastPathComponent) == ["a.wav", "c.wav"])
        #expect(flow.listed.map(\.note) == [MeetingController.leftoverNote, MeetingController.leftoverNote])
        #expect(withheld == [true, true])
        #expect(flow.files == ["a.wav", "b.partial.wav", "c.wav"])
        #expect(flow.shows == 1)
    }

    @Test func noLeftoversShowNothing() async {
        let flow = Flow()
        flow.meeting.finishLeftovers()
        await flow.meeting.leftovers?.value
        #expect(flow.listed.isEmpty && flow.shows == 0)
    }

    @Test func theMenuItemsFollowTheRecording() async throws {
        let flow = Flow()
        let section = MeetingMenuSection(meeting: flow.meeting)
        let record = section.items[0]
        let meetings = section.items[1]
        #expect(record.title == "Record Meeting\u{2026}" && record.isEnabled && meetings.isHidden)
        await flow.start()
        section.refresh()
        #expect(record.title == "Stop Meeting Recording" && record.isEnabled)
        flow.pass(1)
        NSApp.sendAction(record.action!, to: record.target, from: record)
        section.refresh()
        #expect(record.title == "Record Meeting\u{2026}" && !meetings.isHidden && meetings.title == "Meetings")
        let show = try #require(meetings.submenu?.items.last)
        #expect(show.title == "Show Meeting Recordings")
        NSApp.sendAction(show.action!, to: show.target, from: show)
        #expect(flow.opened == [flow.archive.directory])
    }

    @Test func theMenuBarIconShowsARecordingOverAnyWarning() {
        #expect(
            StatusIcon.resolve(
                phase: .idle, engineFailed: true, microphoneAllowed: false, accessibilityGranted: false, meetingRecording: true) == .recording)
        #expect(StatusIcon.resolve(phase: .idle, engineFailed: false, microphoneAllowed: true, accessibilityGranted: true) == .idle)
    }

    @Test func aMeetingHoldsAnUpdateInstallFromTheQuestionUntilItStops() async {
        let flow = Flow()
        let delegate = AppDelegate.forTesting()
        delegate.attach(flow.meeting)
        flow.fake(flow.meeting)
        delegate.appUpdater = delegate.makeUpdater(driver: QuietDriver(), phase: { .idle })
        delegate.appUpdater.start()
        let held = UpdateInstallHold(meeting: true)
        #expect(delegate.updateInstallHold == UpdateInstallHold())
        flow.source.duringStart = { #expect(delegate.updateInstallHold == held) }
        await flow.start()
        #expect(delegate.updateInstallHold == held)
        var installed = 0
        #expect(delegate.appUpdater.postponeInstallation { installed += 1 })
        await settle()
        #expect(installed == 0 && delegate.appUpdater.statusText == "Stop the meeting recording before the update installs.")

        flow.meeting.stop()
        await pollUntil(deadline: .seconds(2)) { installed == 1 }
        #expect(installed == 1 && delegate.updateInstallHold == UpdateInstallHold())

        // Nothing new starts once the install is under way.
        flow.asked = 0
        await flow.start()
        #expect(flow.asked == 0)
    }

    @Test func clearingHistoryRemovesMeetingsAndIsRefusedWhileOneRecords() async throws {
        let flow = Flow()
        let store = try TranscriptStore(url: TestScratch.folder("meeting-history").appendingPathComponent("mouthtype.sqlite"))
        try flow.archive.write(samples: [0.1], id: "old")
        try flow.archive.appendPartial(samples: [0.1], id: "unfinished")
        let delegate = AppDelegate.forTesting()
        delegate.attach(flow.meeting)
        flow.fake(flow.meeting)
        delegate.settingsStore = store
        let home = delegate.settingsWindow.model.home
        #expect(home.meetingStore?.recordings.directory == flow.archive.directory)

        await flow.start()
        #expect(await home.clearHistory() == false)
        #expect(home.clearError == "Stop the meeting recording before clearing history.")
        #expect(flow.files.contains("old.wav") && flow.files.contains("unfinished.partial.wav"))
        flow.meeting.stop()

        // A test delegate has no dictation, which the app's own check would count as busy.
        home.canClear = { true }
        #expect(await home.clearHistory())
        #expect(flow.files.isEmpty)
    }

    @Test func noLinkStartsAMeeting() throws {
        for verb in ["meeting", "record", "record-meeting", "start-meeting", "meeting/start", "open?page=meeting"] {
            let url = try #require(URL(string: "mouthtype://\(verb)"))
            guard case .failure = AutomationURL.parse(url) else {
                Issue.record("\(url) was accepted")
                continue
            }
        }
        #expect(!AutomationCommand.verbs.contains { $0.contains("meeting") })
        let actions = AutomationActions(
            startDictation: {}, stopDictation: {}, toggleDictation: {}, cancelDictation: {}, copyLast: {}, pasteLast: {}, open: { _ in })
        #expect(Mirror(reflecting: actions).children.allSatisfy { $0.label?.lowercased().contains("meeting") == false })
        // Nor do the local API, MCP, Shortcuts or the script hook, which live in these two folders.
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/MouthtypeMac")
        for folder in ["Automation", "LocalAPI"] {
            let files = try FileManager.default.contentsOfDirectory(at: sources.appendingPathComponent(folder), includingPropertiesForKeys: nil)
            #expect(!files.isEmpty)
            for file in files where file.pathExtension == "swift" {
                #expect(try !String(contentsOf: file, encoding: .utf8).contains("MeetingController"), "\(file.lastPathComponent)")
            }
        }
    }

    @Test func thePlistSaysWhyTheMacsSoundIsRecorded() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("packaging/Info.plist")
        let plist = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        #expect(
            plist["NSAudioCaptureUsageDescription"] as? String
                == "Mouthtype records what this Mac plays so a meeting's transcript has everyone in it.")
    }
}
