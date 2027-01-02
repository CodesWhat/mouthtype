import AppKit
import Foundation
import MouthtypeCore
import Observation
import Synchronization

/// Keeps the Mac from idle sleep while a meeting records.
@MainActor
protocol IdleSleepHolding: AnyObject {
    func begin()
    func end()
}

@MainActor
final class IdleSystemSleepHolder: IdleSleepHolding {
    /// The system only. The display still sleeps, so the screen still locks on its own.
    static let options: ProcessInfo.ActivityOptions = .idleSystemSleepDisabled

    private var activity: NSObjectProtocol?

    func begin() {
        guard activity == nil else { return }
        activity = ProcessInfo.processInfo.beginActivity(options: Self.options, reason: "Recording a meeting")
    }

    func end() {
        guard let activity else { return }
        ProcessInfo.processInfo.endActivity(activity)
        self.activity = nil
    }
}

/// Records one meeting at a time into `archive`, about a second at a go, so a crash keeps all but the last of it. It
/// stops by itself when nobody is at the screen and never starts again by itself.
@MainActor
@Observable
final class MeetingRecorder {
    enum State: Equatable { case idle, starting, recording, saving }

    /// Why a start was turned down. A source that can't start throws its own error.
    enum Refusal: Error, Equatable {
        case notConsented, screenLocked, alreadyRecording, lowDiskSpace
        /// Stopped, or the screen was left, while the source was still setting up.
        case interrupted
    }

    enum StopReason: Equatable {
        case user
        /// The screen locked, or the display or the Mac went to sleep.
        case screenAway
        case userSwitched
        case timeLimit
        case lowDiskSpace
        case writeFailed
        case source(MeetingSourceFailure)
    }

    enum Outcome: Equatable {
        case saved(URL)
        /// The save failed. `partial` is what is on disk, nil when nothing could be written.
        case unsaved(partial: URL?)
        case nothingRecorded
    }

    static let warnAfter: TimeInterval = 110 * 60
    /// A minute inside what the file reader opens.
    static let stopAfter: TimeInterval = AudioFileLimits.standard.maximumSeconds - 60
    static let silentAfter: TimeInterval = 30
    static let freeBytesToStart: Int64 = 500 * 1024 * 1024
    static let freeBytesToContinue: Int64 = 200 * 1024 * 1024

    private(set) var state: State = .idle
    private(set) var elapsed: TimeInterval = 0
    private(set) var isNearingLimit = false
    /// The computer side has been exact zeros for a while, as it is when System Audio Recording is denied.
    private(set) var isComputerSilent = false
    /// Both nil until a recording ends.
    private(set) var stopReason: StopReason?
    private(set) var outcome: Outcome?
    /// Audio dropped on the way in the recording that last ended, zero normally.
    private(set) var lostSeconds: TimeInterval = 0

    private struct Take {
        var id: String
        var startedAt: TimeInterval
        /// The last time the computer side made a sound.
        var heardAt: TimeInterval
        var inbox: MeetingInbox
    }

    @ObservationIgnored private var take: Take?
    @ObservationIgnored private var run = 0
    /// Why the start in progress must not be accepted.
    @ObservationIgnored private var cancellation: (any Error)?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    private let source: any MeetingAudioSource
    private let screen: ScreenInterruptionObserver
    private let archive: AudioArchive
    private let sleep: any IdleSleepHolding
    private let now: @MainActor () -> TimeInterval
    private let freeBytes: @MainActor (URL) -> Int64?
    private let tickInterval: Duration
    private let makeID: @MainActor () -> String

    /// Meetings have their own directory, out of reach of history's retention.
    static func archive(supportDirectory: URL) -> AudioArchive {
        AudioArchive(supportDirectory: supportDirectory.appendingPathComponent("meetings", isDirectory: true))
    }

    /// The name of a recording started at `date`, like "Meeting 2026-12-29 at 11.05.23".
    static func defaultID(for date: Date, timeZone: TimeZone = .current) -> String {
        idFormat(timeZone).string(from: date)
    }

    /// When the recording named `id` started and its number among those of that second. Nil for a name it didn't give.
    static func start(ofID id: String, timeZone: TimeZone = .current) -> (date: Date, number: Int)? {
        start(ofID: id, using: idFormat(timeZone))
    }

    static func start(ofID id: String, using format: DateFormatter) -> (date: Date, number: Int)? {
        let length = "Meeting 2026-12-29 at 11.05.23".count
        let rest = id.dropFirst(length)
        guard let number = rest.isEmpty ? 1 : rest.first == " " ? Int(rest.dropFirst()) : nil,
            let date = format.date(from: String(id.prefix(length)))
        else { return nil }
        return (date, number)
    }

    static func idFormat(_ timeZone: TimeZone = .current) -> DateFormatter {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = timeZone
        format.dateFormat = "'Meeting' yyyy-MM-dd 'at' HH.mm.ss"
        return format
    }

    /// `screen` must be the recorder's own, as its one handler is taken over here.
    init(
        source: any MeetingAudioSource, screen: ScreenInterruptionObserver, archive: AudioArchive,
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        freeBytes: @escaping @MainActor (URL) -> Int64? = { MeetingRecorder.freeBytes(at: $0) },
        sleep: any IdleSleepHolding = IdleSystemSleepHolder(), tickInterval: Duration = .seconds(1),
        makeID: @escaping @MainActor () -> String = { MeetingRecorder.defaultID(for: Date()) }
    ) {
        self.source = source
        self.screen = screen
        self.archive = archive
        self.now = now
        self.freeBytes = freeBytes
        self.sleep = sleep
        self.tickInterval = tickInterval
        self.makeID = makeID
        screen.onInterruption = { [weak self] in self?.finish(.screenAway, keepingUnwritten: true) }
        // Kept for the app's life, like the screen observer's own.
        _ = workspaceCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish(.userSwitched, keepingUnwritten: true) }
        }
    }

    /// `consented` says the user has confirmed that everyone knows they are being recorded. Returns once recording. While
    /// the source sets up the state is `starting`, and leaving the screen, `stop` or cancelling the task cancels: the source
    /// is stopped once its setup returns, nothing is kept and this throws.
    func start(consented: Bool) async throws {
        guard state == .idle else { throw Refusal.alreadyRecording }
        guard consented else { throw Refusal.notConsented }
        guard !screen.isAway, !screen.liveIsAway() else { throw Refusal.screenLocked }
        guard hasRoom(Self.freeBytesToStart) else { throw Refusal.lowDiskSpace }
        try Task.checkCancellation()

        let inbox = MeetingInbox()
        run += 1
        cancellation = nil
        state = .starting
        do {
            // Nothing is written before the first tick, so a start that fails or is cancelled leaves no file.
            try await source.start(onSamples: inbox.receiver, onFailure: Self.failureHandler(self, run: run, inbox: inbox))
        } catch {
            state = .idle
            throw cancellation ?? error
        }
        if Task.isCancelled { cancellation = CancellationError() }
        // A lock during setup may not have been heard yet.
        if cancellation == nil, screen.isAway || screen.liveIsAway() { cancellation = Refusal.interrupted }
        if let cancellation {
            source.stop()
            state = .idle
            throw cancellation
        }
        inbox.open()
        let started = now()
        take = Take(id: unusedID(), startedAt: started, heardAt: started, inbox: inbox)
        elapsed = 0
        stopReason = nil
        outcome = nil
        lostSeconds = 0
        sleep.begin()
        state = .recording
        ticker = Task { [weak self, tickInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled else { return }
                self?.tick()
            }
        }
    }

    /// Stops and saves, or cancels a start in progress without waiting for it.
    func stop() {
        finish(.user)
    }

    /// Writes what has arrived and applies the limits. Runs about once a second while recording; tests call it too.
    func tick() {
        guard state == .recording, var take else { return }
        // Taken before the screen is read, so nothing that arrives once it has answered is in what gets written.
        let arrived = take.inbox.drain()
        // In case the notification was missed. What isn't written yet may be from after anyone left, so it goes.
        guard !screen.liveIsAway() else { return finish(.screenAway, keepingUnwritten: false) }
        let time = now()
        elapsed = time - take.startedAt
        do {
            try archive.appendPartial(samples: arrived.samples, id: take.id)
        } catch {
            Self.log(error, "could not write the meeting")
            finish(.writeFailed)
            return
        }
        if arrived.computerPeak > 0 { take.heardAt = time }
        self.take = take
        isComputerSilent = time - take.heardAt >= Self.silentAfter
        isNearingLimit = elapsed >= Self.warnAfter
        if elapsed >= Self.stopAfter {
            finish(.timeLimit)
        } else if !hasRoom(Self.freeBytesToContinue) {
            finish(.lowDiskSpace)
        }
    }

    /// Free space on the volume `directory` is or will be on, nil when it can't be read.
    nonisolated static func freeBytes(at directory: URL) -> Int64? {
        var url = directory
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 { url.deleteLastPathComponent() }
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Zero for important use is also what a volume without that figure answers.
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Space that can't be read doesn't block: a full disk still fails the write.
    private func hasRoom(_ bytes: Int64) -> Bool {
        freeBytes(archive.directory).map { $0 >= bytes } ?? true
    }

    /// `makeID`'s name, numbered from 2 while a finished or partial recording has it.
    private func unusedID() -> String {
        let name = makeID()
        var id = name
        var number = 1
        while [archive.url(for: id), archive.partialURL(for: id)].contains(where: { FileManager.default.fileExists(atPath: $0.path) }) {
            number += 1
            id = "\(name) \(number)"
        }
        return id
    }

    /// A notice of the screen or session being left comes as it happens, so what hasn't been written is kept. Every other
    /// stop looks for itself, and keeps it only with somebody still there.
    private func finish(_ reason: StopReason, keepingUnwritten: Bool? = nil) {
        // The source can't be stopped here without waiting on its setup. `start` does it when that returns.
        if state == .starting { cancellation = cancellation ?? Refusal.interrupted }
        guard state == .recording, let take else { return }
        state = .saving
        ticker?.cancel()
        ticker = nil
        // Hands over what it still held before returning.
        source.stop()
        lostSeconds = source.lostSeconds
        elapsed = now() - take.startedAt
        var reason = reason
        // A failure in that last delivery hasn't had its turn on the main actor yet.
        if reason == .user, let failure = take.inbox.failure { reason = .source(failure) }
        stopReason = reason
        outcome = save(take, after: reason, keepingUnwritten: keepingUnwritten ?? !screen.liveIsAway())
        self.take = nil
        isNearingLimit = false
        isComputerSilent = false
        sleep.end()
        state = .idle
    }

    private func save(_ take: Take, after reason: StopReason, keepingUnwritten: Bool) -> Outcome {
        // After a failed write the copy on disk is left as it is, for the next launch to finish.
        if reason != .writeFailed {
            do {
                if keepingUnwritten { try archive.appendPartial(samples: take.inbox.drain().samples, id: take.id) }
                guard let entry = try archive.finishPartial(id: take.id) else { return .nothingRecorded }
                return .saved(entry.url)
            } catch {
                Self.log(error, "could not save the meeting")
            }
        }
        let partial = archive.partialURL(for: take.id)
        return .unsaved(partial: FileManager.default.fileExists(atPath: partial.path) ? partial : nil)
    }

    private func sourceFailed(_ failure: MeetingSourceFailure, run: Int) {
        // A report queued by a recording already over says nothing about this one.
        guard run == self.run else { return }
        if state == .starting { cancellation = cancellation ?? failure }
        finish(.source(failure))
    }

    /// Formed outside the main actor, since the source calls it from its own queue.
    nonisolated private static func failureHandler(
        _ recorder: MeetingRecorder, run: Int, inbox: MeetingInbox
    ) -> @Sendable (MeetingSourceFailure) -> Void {
        { [weak recorder] failure in
            inbox.fail(failure)
            Task { @MainActor in recorder?.sourceFailed(failure, run: run) }
        }
    }

    /// The domain and code only: the description can name files.
    private static func log(_ error: Error, _ what: String) {
        let error = error as NSError
        Log.capture.error("\(what, privacy: .public): \(error.domain, privacy: .public) \(error.code, privacy: .public)")
    }
}

/// What the source has delivered and the recorder hasn't written yet. The source calls from its own queue.
private final class MeetingInbox: Sendable {
    private struct Contents {
        var isOpen = false
        var samples: [Float] = []
        var computerPeak: Float = 0
        var failure: MeetingSourceFailure?
    }

    private let contents = Mutex(Contents())

    var receiver: @Sendable ([Float], Float) -> Void {
        { samples, peak in
            self.contents.withLock {
                guard $0.isOpen else { return }
                $0.samples += samples
                $0.computerPeak = max($0.computerPeak, peak)
            }
        }
    }

    /// The start was accepted. What arrived before this was thrown away.
    func open() {
        contents.withLock { $0.isOpen = true }
    }

    /// Noted as it is reported, so a stop can see it before the main actor hears of it.
    func fail(_ failure: MeetingSourceFailure) {
        contents.withLock { $0.failure = failure }
    }

    var failure: MeetingSourceFailure? { contents.withLock { $0.failure } }

    func drain() -> (samples: [Float], computerPeak: Float) {
        contents.withLock { contents in
            defer { contents = Contents(isOpen: contents.isOpen, failure: contents.failure) }
            return (contents.samples, contents.computerPeak)
        }
    }
}
