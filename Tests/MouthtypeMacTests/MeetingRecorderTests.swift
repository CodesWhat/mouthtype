import AppKit
import Foundation
import MouthtypeCore
import MouthtypeTestSupport
import Testing

@testable import MouthtypeMac

/// A source the test feeds. It delivers from another thread, as a real one does.
///
/// `@unchecked Sendable`: a test and the recorder it drives take turns with it, never at once.
final class FakeMeetingSource: MeetingAudioSource, @unchecked Sendable {
    var startError: (any Error)?
    /// Runs while `start` is still setting up.
    var duringStart: (@MainActor () async throws -> Void)?
    var lostSeconds: TimeInterval = 0
    /// Reported by `stop`, as a failure in its last drain would be.
    var failureOnStop: MeetingSourceFailure?
    /// Delivered by `stop`, like a resampler's tail.
    var held: [Float] = []
    private(set) var starts = 0
    private(set) var stops = 0
    private var onSamples: (@Sendable ([Float], Float) -> Void)?
    private(set) var onFailure: (@Sendable (MeetingSourceFailure) -> Void)?

    func start(
        onSamples: @escaping @Sendable ([Float], Float) -> Void, onFailure: @escaping @Sendable (MeetingSourceFailure) -> Void
    ) async throws {
        starts += 1
        self.onSamples = onSamples
        self.onFailure = onFailure
        try await duringStart?()
        if let startError {
            send([0.5, 0.5])
            throw startError
        }
    }

    func send(_ samples: [Float], computerPeak: Float = 0.5) {
        guard let onSamples else { return }
        offThread { onSamples(samples, computerPeak) }
    }

    func fail(_ failure: MeetingSourceFailure) {
        guard let onFailure else { return }
        offThread { onFailure(failure) }
    }

    func stop() {
        stops += 1
        if !held.isEmpty { send(held) }
        held = []
        if let failureOnStop { fail(failureOnStop) }
        failureOnStop = nil
        onSamples = nil
    }

    private func offThread(_ work: @escaping @Sendable () -> Void) {
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group, execute: work)
        group.wait()
    }
}

@MainActor
private final class FakeSleep: IdleSleepHolding {
    var begins = 0
    var ends = 0
    var isHeld: Bool { begins > ends }
    func begin() { begins += 1 }
    func end() { ends += 1 }
}

/// Runs `onAsk` as the lock is asked for, then answers, so a test can have things happen in the middle of a read.
private final class AskedScreenState: ScreenStateReading {
    var onAsk: (() -> Bool)?
    func sessionIsLocked() -> Bool? { onAsk?() ?? false }
    func displayIsAsleep() -> Bool { false }
}

@MainActor
private final class Meeting {
    let folder = TestScratch.folder("meeting")
    let source = FakeMeetingSource()
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    let screenState = FakeScreenState()
    let sleep = FakeSleep()
    var time: TimeInterval = 1_000
    var free: Int64? = 1 << 40
    private(set) var recorder: MeetingRecorder!
    var archive: AudioArchive { MeetingRecorder.archive(supportDirectory: folder) }

    /// The timer is left out of the way unless a test asks for it: ticks come from `pass`.
    init(tickInterval: Duration = .seconds(3_600), reading: (any ScreenStateReading)? = nil, makeID: (@MainActor () -> String)? = nil) {
        recorder = MeetingRecorder(
            source: source,
            screen: ScreenInterruptionObserver(workspaceCenter: workspace, distributedCenter: distributed, state: reading ?? screenState),
            archive: archive, workspaceCenter: workspace, now: { [unowned self] in time }, freeBytes: { [unowned self] _ in free },
            sleep: sleep, tickInterval: tickInterval, makeID: makeID ?? { MeetingRecorder.defaultID(for: Date()) })
    }

    var files: [String] { (archive.listedFileNames() ?? []).sorted() }

    /// Advances the clock and runs the tick the timer would.
    func pass(_ seconds: TimeInterval, samples: [Float] = [0.1], computerPeak: Float = 0.5) {
        time += seconds
        source.send(samples, computerPeak: computerPeak)
        recorder.tick()
    }

    func savedSamples() throws -> [Float] {
        guard case .saved(let url) = recorder.outcome else {
            Issue.record("not saved: \(String(describing: recorder.outcome))")
            return []
        }
        #expect(files == [url.lastPathComponent])
        return try AudioArchive.read(contentsOf: url)
    }

    /// Idle, with the source stopped once and the sleep assertion given back.
    func expectStopped(_ reason: MeetingRecorder.StopReason, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(recorder.state == .idle, sourceLocation: sourceLocation)
        #expect(recorder.stopReason == reason, sourceLocation: sourceLocation)
        #expect(source.stops == 1, sourceLocation: sourceLocation)
        #expect(sleep.begins == 1 && sleep.ends == 1, sourceLocation: sourceLocation)
    }
}

private func tone(_ frequency: Double, seconds: Double) -> [Float] {
    (0..<Int(seconds * 16_000)).map { Float(0.5 * sin(2 * .pi * frequency * Double($0) / 16_000)) }
}

private func crossings(_ samples: ArraySlice<Float>) -> Int {
    zip(samples, samples.dropFirst()).count { ($0 < 0) != ($1 < 0) }
}

private enum Interruption: CaseIterable {
    case lock, systemSleep, displaySleep, userSwitch

    @MainActor func post(to meeting: Meeting) {
        switch self {
        case .lock: meeting.distributed.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        case .systemSleep: meeting.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        case .displaySleep: meeting.workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        case .userSwitch: meeting.workspace.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        }
    }

    var reason: MeetingRecorder.StopReason { self == .userSwitch ? .userSwitched : .screenAway }
}

struct DeniedStart: Error {}

private enum Cancellation: CaseIterable {
    case lock, systemSleep, displaySleep, userSwitch, stop

    @MainActor func apply(to meeting: Meeting) {
        switch self {
        case .lock:
            Interruption.lock.post(to: meeting)
            // Unlocked again before setup returns, so only having heard the lock can cancel.
            meeting.distributed.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        case .systemSleep: Interruption.systemSleep.post(to: meeting)
        case .displaySleep: Interruption.displaySleep.post(to: meeting)
        case .userSwitch: Interruption.userSwitch.post(to: meeting)
        case .stop: meeting.recorder.stop()
        }
    }
}

@Suite @MainActor
struct MeetingRecorderTests {
    @Test func savesBothTonesInOrderIncludingWhatStopStillHeld() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        #expect(meeting.recorder.state == .recording)
        #expect(meeting.sleep.isHeld)

        meeting.pass(1, samples: tone(440, seconds: 1))
        #expect(meeting.files.count == 1 && meeting.files[0].hasSuffix(".partial.wav"))
        meeting.source.send(tone(880, seconds: 0.75))
        meeting.source.held = Array(tone(880, seconds: 1).dropFirst(12_000))
        meeting.time += 1
        meeting.recorder.stop()

        meeting.expectStopped(.user)
        #expect(meeting.recorder.elapsed == 2)
        guard case .saved(let url) = meeting.recorder.outcome else {
            Issue.record("not saved")
            return
        }
        #expect(url.deletingLastPathComponent().path == meeting.folder.appendingPathComponent("meetings/audio").path)
        let decoded = try await MacAudioFileDecoder().decode(url, limits: .standard)
        #expect(decoded.samples.count == 32_000)
        #expect(abs(crossings(decoded.samples[0..<16_000]) - 880) <= 2)
        #expect(abs(crossings(decoded.samples[16_000..<32_000]) - 1_760) <= 2)
    }

    @Test(arguments: Cancellation.allCases)
    private func leavingWhileStartingCancels(_ cancellation: Cancellation) async throws {
        let meeting = Meeting()
        meeting.screenState.locked = false
        meeting.source.duringStart = {
            #expect(meeting.recorder.state == .starting)
            meeting.source.send([0.9])
            cancellation.apply(to: meeting)
            // The source is in the middle of its setup, so it isn't stopped from here.
            #expect(meeting.source.stops == 0)
        }

        await #expect(throws: MeetingRecorder.Refusal.interrupted) { try await meeting.recorder.start(consented: true) }

        expectCancelled(meeting)
    }

    @Test func aScreenFoundAwayWhenSetupReturnsCancels() async {
        let meeting = Meeting()
        meeting.source.duringStart = {
            // No notification: only looking again finds this.
            meeting.screenState.locked = true
            meeting.source.send([0.9])
        }

        await #expect(throws: MeetingRecorder.Refusal.interrupted) { try await meeting.recorder.start(consented: true) }

        expectCancelled(meeting)
    }

    @Test func aSourceFailingWhileStartingCancels() async {
        let meeting = Meeting()
        meeting.source.duringStart = {
            meeting.source.fail(.microphoneChanged)
            // Queued behind the report, so it has been handled once this returns.
            await Task { @MainActor in }.value
        }

        await #expect(throws: MeetingSourceFailure.microphoneChanged) { try await meeting.recorder.start(consented: true) }

        expectCancelled(meeting)
    }

    private func expectCancelled(_ meeting: Meeting, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(meeting.recorder.state == .idle, sourceLocation: sourceLocation)
        #expect(meeting.source.stops == 1, sourceLocation: sourceLocation)
        #expect(meeting.sleep.begins == 0, sourceLocation: sourceLocation)
        #expect(meeting.recorder.stopReason == nil && meeting.recorder.outcome == nil, sourceLocation: sourceLocation)
        #expect(!FileManager.default.fileExists(atPath: meeting.folder.path), sourceLocation: sourceLocation)
    }

    @Test func aSecondStartWhileStartingIsRefused() async throws {
        let meeting = Meeting()
        meeting.source.duringStart = {
            await #expect(throws: MeetingRecorder.Refusal.alreadyRecording) { try await meeting.recorder.start(consented: true) }
        }
        try await meeting.recorder.start(consented: true)
        #expect(meeting.source.starts == 1)
        #expect(meeting.recorder.state == .recording)
        meeting.recorder.stop()
    }

    @Test func throwsAwayWhatArrivesBeforeTheStartIsAccepted() async throws {
        let meeting = Meeting()
        meeting.source.duringStart = {
            meeting.source.send([0.9, 0.9])
            #expect(!meeting.sleep.isHeld)
        }
        try await meeting.recorder.start(consented: true)
        #expect(meeting.sleep.isHeld)
        meeting.pass(1, samples: [0.1])
        meeting.recorder.stop()
        #expect(try meeting.savedSamples().count == 1)
    }

    @Test func aTickFindingALockNobodyAnnouncedSavesOnlyWhatWasWritten() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.screenState.locked = true
        meeting.source.held = [0.3]
        meeting.pass(1)

        meeting.expectStopped(.screenAway)
        #expect(try meeting.savedSamples().count == 1)
    }

    /// The lock and more audio come while a tick is reading the screen: the answer says so, or was given just before it did.
    @Test(arguments: [true, false])
    func audioArrivingAsATickReadsTheScreenIsNotWrittenOnceItLocks(answerSaysLocked: Bool) async throws {
        let screen = AskedScreenState()
        let meeting = Meeting(reading: screen)
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.source.send([0.2])
        var locked = false
        screen.onAsk = {
            if locked { return true }
            locked = true
            meeting.source.send([0.3, 0.3])
            return answerSaysLocked
        }

        meeting.recorder.tick()
        // The next one finds the lock, if that answer didn't have it.
        meeting.recorder.tick()

        meeting.expectStopped(.screenAway)
        let written: [Float] = answerSaysLocked ? [0.1] : [0.1, 0.2]
        let saved = try meeting.savedSamples()
        #expect(saved.count == written.count && zip(saved, written).allSatisfy { abs($0 - $1) < 0.001 })
    }

    @Test(arguments: [false, true])
    func aStopFindingALockNobodyAnnouncedSavesOnlyWhatWasWritten(sourceFailed: Bool) async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.screenState.locked = true
        meeting.source.send([0.2])
        meeting.source.held = [0.3]

        if sourceFailed {
            meeting.source.fail(.noAudio)
            await pollUntil { meeting.recorder.state == .idle }
        } else {
            meeting.recorder.stop()
        }

        meeting.expectStopped(sourceFailed ? .source(.noAudio) : .user)
        #expect(try meeting.savedSamples().count == 1)
    }

    @Test func aTaskAlreadyCancelledStartsNothing() async {
        let meeting = Meeting()
        // It inherits this test's actor, so it hasn't run yet.
        let starting = Task { try await meeting.recorder.start(consented: true) }
        starting.cancel()

        await #expect(throws: CancellationError.self) { try await starting.value }

        #expect(meeting.source.starts == 0 && meeting.recorder.state == .idle && meeting.sleep.begins == 0)
        #expect(!FileManager.default.fileExists(atPath: meeting.folder.path))
    }

    @Test func aTaskCancelledDuringSetupLeavesNothing() async {
        let meeting = Meeting()
        meeting.source.duringStart = {
            meeting.source.send([0.9])
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let starting = Task { try await meeting.recorder.start(consented: true) }

        await #expect(throws: CancellationError.self) { try await starting.value }

        expectCancelled(meeting)
    }

    @Test func aFailureFromTheLastDeliveryIsTheStopReason() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.source.failureOnStop = .conversionFailed
        meeting.recorder.stop()

        meeting.expectStopped(.source(.conversionFailed))
        #expect(try meeting.savedSamples().count == 1)
    }

    @Test func recordingsAreNamedForWhenTheyStarted() throws {
        let gmt = try #require(TimeZone(identifier: "GMT"))
        // 2026-12-29 11:05:23 GMT.
        #expect(MeetingRecorder.defaultID(for: Date(timeIntervalSince1970: 1_798_542_323), timeZone: gmt) == "Meeting 2026-12-29 at 11.05.23")
    }

    @Test func theDefaultNameIsUsed() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.recorder.stop()
        guard case .saved(let url) = meeting.recorder.outcome else {
            Issue.record("not saved")
            return
        }
        #expect(url.lastPathComponent.wholeMatch(of: /Meeting \d{4}-\d{2}-\d{2} at \d{2}\.\d{2}\.\d{2}\.wav/) != nil)
    }

    @Test func aTakenNameIsNumberedWhetherFinishedOrPartial() async throws {
        let name = "Meeting 2026-12-29 at 11.05.23"
        let meeting = Meeting(makeID: { name })
        try meeting.archive.write(samples: [0.1], id: name)
        try meeting.archive.appendPartial(samples: [0.1, 0.1], id: "\(name) 2")

        try await meeting.recorder.start(consented: true)
        meeting.pass(1, samples: [0.2, 0.2, 0.2])
        #expect(try meeting.archive.partialIDs() == ["\(name) 2", "\(name) 3"])
        meeting.recorder.stop()

        #expect(meeting.recorder.outcome == .saved(meeting.archive.url(for: "\(name) 3")))
        #expect(try meeting.archive.read(id: name).count == 1)
        #expect(try meeting.archive.finishPartial(id: "\(name) 2")?.url.lastPathComponent == "\(name) 2.wav")
        #expect(meeting.files == ["\(name) 2.wav", "\(name) 3.wav", "\(name).wav"])
    }

    @Test func saysHowMuchAudioWasLost() async throws {
        let meeting = Meeting()
        meeting.source.lostSeconds = 2.5
        try await meeting.recorder.start(consented: true)
        #expect(meeting.recorder.lostSeconds == 0)
        meeting.pass(1)
        meeting.recorder.stop()
        #expect(meeting.recorder.lostSeconds == 2.5)

        try await meeting.recorder.start(consented: true)
        #expect(meeting.recorder.lostSeconds == 0)
        meeting.source.lostSeconds = 0
        meeting.recorder.stop()
        #expect(meeting.recorder.lostSeconds == 0)
    }

    @Test(arguments: Interruption.allCases)
    private func leavingTheScreenStopsAndSaves(_ interruption: Interruption) async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.source.send([0.2])
        // The session reads locked by now, and the notice still keeps what had arrived.
        meeting.screenState.locked = true

        interruption.post(to: meeting)

        meeting.expectStopped(interruption.reason)
        #expect(try meeting.savedSamples().count == 2)
    }

    @Test func nothingResumesByItself() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        Interruption.lock.post(to: meeting)
        meeting.distributed.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        meeting.workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        meeting.workspace.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        meeting.recorder.tick()
        #expect(meeting.recorder.state == .idle)
        #expect(meeting.source.starts == 1)
    }

    @Test func refusesWithoutConsent() async {
        let meeting = Meeting()
        await #expect(throws: MeetingRecorder.Refusal.notConsented) { try await meeting.recorder.start(consented: false) }
        expectNothingStarted(meeting)
    }

    @Test func refusesWhenTheSessionSaysLocked() async {
        let meeting = Meeting()
        meeting.screenState.locked = true
        await #expect(throws: MeetingRecorder.Refusal.screenLocked) { try await meeting.recorder.start(consented: true) }
        expectNothingStarted(meeting)
    }

    @Test func refusesAfterALockNotification() async {
        let meeting = Meeting()
        Interruption.lock.post(to: meeting)
        await #expect(throws: MeetingRecorder.Refusal.screenLocked) { try await meeting.recorder.start(consented: true) }
        expectNothingStarted(meeting)
    }

    @Test func refusesWithLittleDiskSpace() async throws {
        let meeting = Meeting()
        meeting.free = MeetingRecorder.freeBytesToStart - 1
        await #expect(throws: MeetingRecorder.Refusal.lowDiskSpace) { try await meeting.recorder.start(consented: true) }
        expectNothingStarted(meeting)
        meeting.free = MeetingRecorder.freeBytesToStart
        try await meeting.recorder.start(consented: true)
        meeting.recorder.stop()
    }

    @Test func unreadableDiskSpaceDoesNotBlock() async throws {
        let meeting = Meeting()
        meeting.free = nil
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        #expect(meeting.recorder.state == .recording)
        meeting.recorder.stop()
    }

    @Test func refusesWhileRecordingAndLeavesThatRecordingAlone() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        await #expect(throws: MeetingRecorder.Refusal.alreadyRecording) { try await meeting.recorder.start(consented: true) }
        #expect(meeting.source.starts == 1)
        #expect(meeting.source.stops == 0)
        #expect(meeting.recorder.state == .recording)
        #expect(meeting.files.isEmpty)
        meeting.recorder.stop()
        #expect(meeting.sleep.begins == 1 && meeting.sleep.ends == 1)
    }

    private func expectNothingStarted(_ meeting: Meeting, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(meeting.source.starts == 0, sourceLocation: sourceLocation)
        #expect(meeting.recorder.state == .idle, sourceLocation: sourceLocation)
        #expect(meeting.sleep.begins == 0, sourceLocation: sourceLocation)
        #expect(!FileManager.default.fileExists(atPath: meeting.folder.path), sourceLocation: sourceLocation)
    }

    @Test func aFailedStartLeavesNoFileAndNoAssertion() async {
        let meeting = Meeting()
        meeting.source.startError = DeniedStart()
        await #expect(throws: DeniedStart.self) { try await meeting.recorder.start(consented: true) }
        meeting.recorder.tick()
        #expect(meeting.recorder.state == .idle)
        #expect(meeting.sleep.begins == 0)
        #expect(!FileManager.default.fileExists(atPath: meeting.folder.path))
    }

    @Test func warnsAtOneFiftyAndStopsAtTheCap() async throws {
        let meeting = Meeting()
        #expect(MeetingRecorder.warnAfter == 6_600)
        #expect(MeetingRecorder.stopAfter < AudioFileLimits.standard.maximumSeconds)
        #expect(MeetingRecorder.stopAfter > MeetingRecorder.warnAfter)
        try await meeting.recorder.start(consented: true)

        meeting.pass(MeetingRecorder.warnAfter - 1)
        #expect(!meeting.recorder.isNearingLimit)
        #expect(meeting.recorder.elapsed == MeetingRecorder.warnAfter - 1)
        meeting.pass(1)
        #expect(meeting.recorder.isNearingLimit)
        meeting.pass(MeetingRecorder.stopAfter - MeetingRecorder.warnAfter - 1)
        #expect(meeting.recorder.state == .recording)
        meeting.pass(1)

        meeting.expectStopped(.timeLimit)
        #expect(!meeting.recorder.isNearingLimit)
        #expect(try meeting.savedSamples().count == 4)
    }

    @Test func saysWhenTheComputerSideIsSilent() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(29, computerPeak: 0)
        #expect(!meeting.recorder.isComputerSilent)
        meeting.pass(1, computerPeak: 0)
        #expect(meeting.recorder.isComputerSilent)
        #expect(meeting.recorder.state == .recording)
        // The faintest sound counts: only exact zeros are silence.
        meeting.pass(1, computerPeak: .leastNonzeroMagnitude)
        #expect(!meeting.recorder.isComputerSilent)
        meeting.pass(29, computerPeak: 0)
        #expect(!meeting.recorder.isComputerSilent)
        meeting.pass(1, computerPeak: 0)
        #expect(meeting.recorder.isComputerSilent)
        meeting.recorder.stop()
        #expect(!meeting.recorder.isComputerSilent)
    }

    @Test func stopsAndSavesWhenDiskSpaceRunsLow() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.free = MeetingRecorder.freeBytesToContinue
        meeting.pass(1)
        #expect(meeting.recorder.state == .recording)
        meeting.free = MeetingRecorder.freeBytesToContinue - 1
        meeting.pass(1)

        meeting.expectStopped(.lowDiskSpace)
        #expect(try meeting.savedSamples().count == 2)
    }

    @Test(arguments: [MeetingSourceFailure.microphoneChanged, .noAudio, .conversionFailed])
    func aFailingSourceSavesAndSaysWhy(_ failure: MeetingSourceFailure) async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.source.fail(failure)
        await pollUntil { meeting.recorder.state == .idle }

        meeting.expectStopped(.source(failure))
        #expect(try meeting.savedSamples().count == 1)
    }

    @Test func aLateReportFromAnEarlierRecordingIsIgnored() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        let earlier = try #require(meeting.source.onFailure)
        meeting.recorder.stop()
        try await meeting.recorder.start(consented: true)
        earlier(.noAudio)
        // Queued behind the report, so it has been handled once this returns.
        await Task { @MainActor in }.value
        #expect(meeting.recorder.state == .recording)
        meeting.recorder.stop()
    }

    @Test func aSecondStopDoesNothing() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1)
        meeting.recorder.stop()
        let outcome = meeting.recorder.outcome
        meeting.recorder.stop()
        Interruption.lock.post(to: meeting)

        meeting.expectStopped(.user)
        #expect(meeting.recorder.outcome == outcome)
        #expect(meeting.files.count == 1)
    }

    @Test func aRecordingWithNoAudioLeavesNoFile() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.recorder.stop()
        meeting.expectStopped(.user)
        #expect(meeting.recorder.outcome == .nothingRecorded)
        #expect(meeting.files.isEmpty)
    }

    @Test func aFailedSaveKeepsThePartialAndSaysSo() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        meeting.pass(1, samples: [0.25, 0.25])
        meeting.source.send([0.25])
        // The file can still be written, but not renamed.
        try setPermissions(0o500, of: meeting.archive.directory)
        defer { try? setPermissions(0o700, of: meeting.archive.directory) }
        meeting.recorder.stop()

        meeting.expectStopped(.user)
        guard case .unsaved(let partial?) = meeting.recorder.outcome else {
            Issue.record("expected a kept partial, got \(String(describing: meeting.recorder.outcome))")
            return
        }
        #expect(meeting.files == [partial.lastPathComponent])
        #expect(try AudioArchive.read(contentsOf: partial).count == 3)
    }

    @Test func aFailedWriteStops() async throws {
        let meeting = Meeting()
        try await meeting.recorder.start(consented: true)
        try FileManager.default.createDirectory(at: meeting.archive.directory, withIntermediateDirectories: true)
        try setPermissions(0o500, of: meeting.archive.directory)
        defer { try? setPermissions(0o700, of: meeting.archive.directory) }
        meeting.pass(1)

        meeting.expectStopped(.writeFailed)
        #expect(meeting.recorder.outcome == .unsaved(partial: nil))
    }

    @Test func writesByItselfWhileRecording() async throws {
        let meeting = Meeting(tickInterval: .milliseconds(1))
        try await meeting.recorder.start(consented: true)
        meeting.source.send([0.1, 0.2])
        await pollUntil { !meeting.files.isEmpty }
        meeting.recorder.stop()
        #expect(try meeting.savedSamples().count == 2)
    }

    @Test func holdsOffIdleSystemSleepOnly() {
        #expect(IdleSystemSleepHolder.options == .idleSystemSleepDisabled)
        #expect(!IdleSystemSleepHolder.options.contains(.idleDisplaySleepDisabled))
    }

    @Test func readsFreeSpaceForADirectoryNotMadeYet() throws {
        let missing = TestScratch.folder("meeting-space").appendingPathComponent("meetings/audio")
        let free = try #require(MeetingRecorder.freeBytes(at: missing))
        #expect(free > 0)
        #expect(!FileManager.default.fileExists(atPath: missing.path))
    }

    private func setPermissions(_ permissions: Int, of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }
}
