import AppKit
import CoreGraphics
import Foundation
import GRDB
import MouthtypeTestSupport
import Synchronization
import Testing
import MouthtypeCore
@testable import MouthtypeMac

private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func add(_ entry: String) {
        lock.withLock { entries.append(entry) }
    }

    var all: [String] { lock.withLock { entries } }
    func index(of entry: String) -> Int? { all.firstIndex(of: entry) }
    func contains(_ entry: String) -> Bool { all.contains(entry) }
}

private struct Boom: Error {}

@MainActor
private final class FakeCapture: DictationCapturing {
    let log: CallLog
    var isPrepared = true
    var startError: Error?
    var stopError: Error?
    var audio: CapturedAudio
    /// What the next recordings return, in order, before `audio`.
    var audios: [CapturedAudio] = []
    var keyDownAtNanos: UInt64?
    var onInterrupted: (@MainActor () -> Void)?
    var duringStart: (@MainActor () async -> Void)?
    var duringStop: (@MainActor () async -> Void)?
    var duringCancel: (@MainActor () async -> Void)?
    /// How many samples of the recording in progress `partialSamples` can hand over.
    var available = 0
    private(set) var partialReads = 0
    private var paused = false
    private var injectedSamples: [Float]?
    private(set) var pauseChanges: [Bool] = []

    func addSamples(_ samples: [Float]) {
        guard !paused else { return }
        if injectedSamples == nil { injectedSamples = [] }
        injectedSamples?.append(contentsOf: samples)
    }

    func setPaused(_ paused: Bool) {
        self.paused = paused
        pauseChanges.append(paused)
    }

    init(log: CallLog, audio: CapturedAudio) {
        self.log = log
        self.audio = audio
    }

    func partialSamples(from offset: Int, maxCount: Int) async -> [Float] {
        partialReads += 1
        guard offset < available else { return [] }
        return [Float](repeating: 0.1, count: min(maxCount, available - offset))
    }

    func previewSnapshot(maxSamples: Int) async -> PreviewAudio {
        PreviewAudio(samples: Array(repeating: 0.1, count: min(available, maxSamples)), capturedSampleCount: available)
    }

    /// The input goes away.
    func interrupt() { onInterrupted?() }

    func start(keyDownAtNanos: UInt64) async throws {
        log.add("capture.start")
        paused = false
        injectedSamples = nil
        self.keyDownAtNanos = keyDownAtNanos
        await duringStart?()
        if let startError { throw startError }
    }

    func stop() async throws -> CapturedAudio {
        log.add("capture.stop")
        await duringStop?()
        if let stopError { throw stopError }
        var result = audios.isEmpty ? audio : audios.removeFirst()
        if let injectedSamples {
            result.samples = injectedSamples
            result.audioMs = Double(injectedSamples.count) / result.sampleRate * 1_000
        }
        return result
    }

    func cancel() async {
        log.add("capture.cancel")
        await duringCancel?()
    }
}

@MainActor
private final class FakeEngine: DictationEngine {
    let log: CallLog
    var readiness = EngineReadiness.ready
    var error: Error?
    var result = Transcription(
        text: "Hello world.",
        words: [
            WordTiming(word: "Hello", start: 0.1, end: 0.4, confidence: 0.9),
            WordTiming(word: "world.", start: 0.5, end: 0.9, confidence: 0.8),
        ],
        processingSeconds: 0.2, engineID: "fake"
    )
    var previewCalls = 0
    /// The answer to `readingEngineID`; nil is an engine that doesn't know yet.
    var readingID: String?
    func readingEngineID(for language: DictationLanguageRequest) -> String? { readingID }
    /// What each take told the engine to bias recognition toward, in order.
    var biases: [VocabularyBias?] = []
    func setVocabularyBias(_ bias: VocabularyBias?) async { biases.append(bias) }
    var languages: [DictationLanguageRequest] = []
    /// When set, the answer to `hasPreparedEngine`; otherwise the engine is prepared once it is ready.
    var preparedOverride: Bool?
    /// When set, decides `hasPreparedEngine` per language, ahead of `preparedOverride`.
    var preparedFor: ((DictationLanguageRequest) -> Bool)?
    /// When set, the answer to `selectionIsLoadingEngine`; otherwise the selection loads whatever engine a take reads with.
    var selectionLoadsOverride: Bool?
    /// A live take never starts a load of its own, so a test expects this to stay zero.
    var ensurePreparedCalls = 0
    func hasPreparedEngine(for language: DictationLanguageRequest) -> Bool {
        preparedFor?(language) ?? preparedOverride ?? (readiness == .ready)
    }
    func selectionIsLoadingEngine(for language: DictationLanguageRequest) -> Bool { selectionLoadsOverride ?? (readiness == .loading) }
    func ensurePrepared(for language: DictationLanguageRequest) async throws { ensurePreparedCalls += 1 }
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        languages.append(language)
        return try await transcribe(samples: samples)
    }
    func preview(samples: [Float]) async throws -> String? {
        previewCalls += 1
        return "Provisional words that must not be inserted."
    }
    var samplesSeen: [Int] = []
    var recognizeSamples: (([Float]) -> String)?
    /// The text of the next transcriptions, in order, before `result`.
    var texts: [String] = []
    /// How many of the next transcriptions wait for `releaseHeld` before they return.
    var holds = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var heldObservers: [CheckedContinuation<Void, Never>] = []

    init(log: CallLog) {
        self.log = log
    }

    func transcribe(samples: [Float]) async throws -> Transcription {
        log.add("engine.transcribe")
        samplesSeen.append(samples.count)
        if holds > 0 {
            holds -= 1
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
                let observers = heldObservers
                heldObservers = []
                observers.forEach { $0.resume() }
            }
        }
        if let error { throw error }
        if let recognizeSamples {
            return Transcription(text: recognizeSamples(samples), words: [], processingSeconds: 0.2, engineID: "fake")
        }
        guard !texts.isEmpty else { return result }
        var next = result
        next.text = texts.removeFirst()
        return next
    }

    func releaseHeld() {
        let held = waiters
        waiters = []
        held.forEach { $0.resume() }
    }

    func waitForHeld() async {
        if !waiters.isEmpty { return }
        await withCheckedContinuation { heldObservers.append($0) }
    }
}

private final class SpySmart: SmartCleaning, @unchecked Sendable {
    private let lock = NSLock()
    private var _levels: [CleanupLevel] = []
    var levels: [CleanupLevel] { lock.withLock { _levels } }
    private var _takes: [String] = []
    private var _released: [String] = []
    var takes: [String] { lock.withLock { _takes } }
    var released: [String] { lock.withLock { _released } }
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? { nil }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult { fatalError("not used") }
    func recordingStarted() {}
    func recordingStarted(level: CleanupLevel, take: String) {
        lock.withLock {
            _levels.append(level); _takes.append(take)
        }
    }
    func releasePrewarm(for take: String) { lock.withLock { _released.append(take) } }
}

/// A cleanup model that is still reloading: `readiness` holds until the test opens the gate, then reports it isn't usable.
private final class GatedSmart: SmartCleaning, @unchecked Sendable {
    let gate = StartGate()
    @MainActor private(set) var waiting = false
    @MainActor private func hold() async {
        waiting = true
        await gate.wait()
    }
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? {
        await hold()
        return nil
    }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult { fatalError("not used") }
    func recordingStarted() {}
}

private final class FakeStore: DictationStoring, @unchecked Sendable {
    let log: CallLog
    private let lock = NSLock()
    var failing: Set<String> = []
    var duringBegin: (@MainActor @Sendable () async -> Void)?
    var duringLock: (@MainActor @Sendable () async -> Void)?
    private(set) var start: DictationStart?
    private(set) var capture: CaptureRecord?
    private(set) var transcription: TranscriptionRecord?
    private(set) var insertion: InsertionRecord?
    private var storedVerdicts: [(outcome: String, receiptMs: Int?)] = []
    var verdicts: [(outcome: String, receiptMs: Int?)] { lock.withLock { storedVerdicts } }
    private(set) var handsFreeLock: (DictationMode, DictationTrigger)?
    private var storedFinishes: [(DictationStatus, String?)] = []
    var finishes: [(DictationStatus, String?)] { lock.withLock { storedFinishes } }
    private(set) var reopens = 0
    private(set) var edits: [EditOp] = []

    init(log: CallLog) {
        self.log = log
    }

    /// Everything each call was given, by take.
    private var storedCalls: [(id: String, given: String)] = []
    var calls: [(id: String, given: String)] { lock.withLock { storedCalls } }

    private func run(_ name: String, _ id: String, _ given: Any..., body: () -> Void) throws {
        log.add("store.\(name)")
        lock.withLock { storedCalls.append((id, given.map { String(reflecting: $0) }.joined(separator: " "))) }
        if failing.contains(name) { throw Boom() }
        lock.withLock { body() }
    }

    func begin(_ start: DictationStart) async throws {
        try run("begin", start.id, start) { self.start = start }
        await duringBegin?()
    }
    func recordCapture(_ id: String, _ record: CaptureRecord) async throws { try run("recordCapture", id, record) { capture = record } }
    func recordTranscription(_ id: String, _ record: TranscriptionRecord) async throws {
        try run("recordTranscription", id, record) { transcription = record }
    }
    func recordInsertion(_ id: String, _ record: InsertionRecord) async throws { try run("recordInsertion", id, record) { insertion = record } }
    func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int?) async throws {
        try run("recordInsertVerdict", id, outcome) { storedVerdicts.append((outcome, pasteReceiptMs)) }
    }
    func markSecure(_ id: String) async throws { try run("markSecure", id) {} }
    func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) async throws {
        try run("recordLock", id) { handsFreeLock = (mode, trigger) }
        await duringLock?()
    }
    func reopen(_ id: String) async throws { try run("reopen", id) { reopens += 1 } }
    func appendEdits(_ id: String, _ edits: [EditOp]) async throws { try run("appendEdits", id, edits) { self.edits += edits } }
    func finish(_ id: String, status: DictationStatus, errorMessage: String?) async throws {
        try run("finish", id, errorMessage ?? "") { storedFinishes.append((status, errorMessage)) }
    }
    private var storedSecureFinishes: [DictationStatus] = []
    var secureFinishes: [DictationStatus] { lock.withLock { storedSecureFinishes } }
    func finishSecure(_ id: String, status: DictationStatus, errorMessage: String?) async throws {
        try run("finishSecure", id, errorMessage ?? "") { storedSecureFinishes.append(status) }
    }
    private(set) var scrubbed: [String] = []
    func finishSecureTake(_ id: String, _ record: InsertionRecord) async throws {
        try run("finishSecureTake", id, record) { scrubbed.append(id) }
    }
}

private struct FakeArchive: DictationArchiving {
    let log: CallLog
    var writesPartials = false

    func archive(samples: [Float], id: String) throws -> URL {
        log.add("archive.write")
        return URL(fileURLWithPath: "/tmp/audio/\(id).wav")
    }

    func appendPartial(samples: [Float], id: String) throws { log.add("archive.partial:\(samples.count)") }
    func discardPartial(id: String) { log.add("archive.discardPartial") }
    func remove(id: String) { log.add("archive.remove") }
}

private final class RetryArchive: DictationArchiving, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = false
    private var writes = 0
    private var saved: Set<String> = []
    var savedIDs: Set<String> { lock.withLock { saved } }
    var attempts: Int { lock.withLock { writes } }
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }
    func archive(samples: [Float], id: String) throws -> URL {
        try lock.withLock {
            writes += 1
            if failing { throw Boom() }
            saved.insert(id)
            return URL(fileURLWithPath: "/virtual/audio/\(id).wav")
        }
    }
}

/// A real archive whose next write of an in-progress copy can be held, as a slow disk would.
private final class GatedPartialArchive: DictationArchiving, @unchecked Sendable {
    let archive: AudioArchive
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var holding = false
    private var held = false
    private var writes = 0
    private var readCount = 0

    init(archive: AudioArchive) { self.archive = archive }

    /// How often the in-progress copy has been read back.
    var reads: Int { lock.withLock { readCount } }

    /// Writes that have finished.
    var written: Int { lock.withLock { writes } }
    /// Whether a write is being held.
    var waiting: Bool { lock.withLock { held } }
    func hold() { lock.withLock { holding = true } }
    func release() {
        let was = lock.withLock { () -> Bool in
            defer { holding = false }
            return holding
        }
        if was { gate.signal() }
    }

    func archive(samples: [Float], id: String) throws -> URL { try archive.archive(samples: samples, id: id) }
    var writesPartials: Bool { true }
    func appendPartial(samples: [Float], id: String) throws {
        if lock.withLock({ () -> Bool in
            held = holding
            return holding
        }) {
            _ = gate.wait(timeout: .now() + 30)
        }
        try archive.appendPartial(samples: samples, id: id)
        lock.withLock {
            held = false
            writes += 1
        }
    }
    func readPartial(id: String) throws -> [Float] {
        lock.withLock { readCount += 1 }
        return try archive.readPartial(id: id)
    }
    func discardPartial(id: String) { archive.discardPartial(id: id) }
    func remove(id: String) { archive.remove(id: id) }
}

@MainActor
private final class FakeInserter: DictationInserting {
    let log: CallLog
    var result = DeliveryResult(method: .paste, outcome: .unknown, focusMoved: false, target: nil, finalText: "Hello world.")
    var delivered: [String] = []
    var startFocusSeen: FocusSnapshot?
    var focus = FocusSnapshot(pid: 7, bundleID: "com.apple.Notes", appName: "Notes", role: "AXTextArea")
    var website: String?
    /// When set, the fake page-URL read blocks on it, to stand in for a hung browser. The test signals it to let the read finish.
    var websiteGate: DispatchSemaphore?
    func websiteHostReader(for snapshot: FocusSnapshot) -> (@Sendable () -> String?)? {
        let value = website, gate = websiteGate, log = log
        return {
            log.add("inserter.website"); _ = gate?.wait(timeout: .now() + 30); return value
        }
    }
    var context: InsertionContext?
    var clipboard: String?
    private(set) var contextReads = 0
    private(set) var clipboardReads = 0
    private(set) var cancelledVerifications = 0
    private var verificationHandler: (@MainActor (PasteVerification) -> Void)?

    init(log: CallLog) {
        self.log = log
    }

    /// When set, the focus reads and delivery are a real inserter's, over a fake desktop.
    var desktop: TextInserter?
    func snapshotIdentity(lockScreen: LockScreenRule) -> FocusSnapshot {
        desktop?.snapshotIdentity(lockScreen: lockScreen) ?? snapshotIdentity()
    }
    func secureDestination(lockScreen: LockScreenRule) -> FocusSnapshot? {
        desktop.map { $0.secureDestination(lockScreen: lockScreen) } ?? secureDestination()
    }
    func isConfirmedOrdinary(_ read: FocusSnapshot) -> Bool { desktop?.isConfirmedOrdinary(read) ?? read.isConfirmedNormalField }
    func isLockScreenStart(_ read: FocusSnapshot, awaySince: Bool) -> Bool {
        desktop?.isLockScreenStart(read, awaySince: awaySince) ?? false
    }

    func snapshotApplication() -> FocusSnapshot {
        if let desktop { return desktop.snapshotApplication() }
        log.add("inserter.application")
        return FocusSnapshot(pid: focus.pid, bundleID: focus.bundleID, appName: focus.appName)
    }

    /// The key-up read: the app and element, with no role or window title.
    func snapshotIdentity() -> FocusSnapshot {
        if let desktop { return desktop.snapshotIdentity() }
        log.add("inserter.identity")
        defer { duringSnapshotIdentity?() }
        var read = FocusSnapshot(
            pid: focus.pid, bundleID: focus.bundleID, appName: focus.appName, isSecure: identitySecure, element: focus.element,
            secureUnread: identityUnread)
        if identityLookupFails {
            read.element = nil
            read.lookupFailed = true
        }
        return read
    }
    /// Whether the key-up read found a password field.
    var identitySecure = false
    /// Whether the key-up read couldn't tell.
    var identityUnread = false
    /// Whether the key-up element lookup errored.
    var identityLookupFails = false
    var isSecureInputEnabled = false
    /// Runs inside the key-up read.
    var duringSnapshotIdentity: (@MainActor () -> Void)?

    /// When set, the detailed start read runs off the main actor and blocks on this until the test signals it, as a stalled
    /// Accessibility read would.
    var detailGate: DispatchSemaphore?
    /// Makes the detailed read return the key-down app's identity with the current focus's detail, as the real reader does.
    var detailKeepsBaseApp = false
    /// How many detailed focus reads have come back out of their gate.
    let detailReadsReturned = TestCell(0)
    func detailedFocusReader(for base: FocusSnapshot, budget: TimeInterval) -> (@Sendable () -> FocusSnapshot?)? {
        guard let gate = detailGate else { return nil }
        let detailed = focus, log = log, keepsBaseApp = detailKeepsBaseApp, returned = detailReadsReturned
        return {
            log.add("inserter.detail")
            _ = gate.wait(timeout: .now() + 30)
            returned.value += 1
            guard keepsBaseApp else { return detailed }
            // What the real reader does: the app is the key-down one, the element and what is read from it are whatever
            // had focus when it looked.
            var read = base
            read.role = detailed.role
            read.isSecure = detailed.isSecure
            read.windowTitle = detailed.windowTitle
            return read
        }
    }

    /// What each delivery was told the focus was when the key came up.
    private(set) var releaseFocuses: [FocusSnapshot?] = []
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?) async -> DeliveryResult {
        releaseFocuses.append(releaseFocus)
        if let releaseFocus, releaseFocus.hasChanged(to: snapshotFocus()) {
            remember(text)
            return DeliveryResult(
                method: .none, outcome: .failed("Focus changed before the text was typed"), focusMoved: true, target: nil, finalText: text)
        }
        return await deliver(text, startFocus: startFocus)
    }

    /// Runs inside the detailed focus read, to stand in for something that changes while it stalls.
    var duringSnapshotFocus: (@MainActor () -> Void)?
    func snapshotFocus() -> FocusSnapshot {
        if let desktop { return desktop.snapshotFocus() }
        log.add("inserter.snapshot")
        duringSnapshotFocus?()
        return focus
    }

    func deliver(_ text: String, startFocus: FocusSnapshot?) async -> DeliveryResult {
        log.add("inserter.deliver")
        delivered.append(text)
        startFocusSeen = startFocus
        await deliverGate?.wait()
        afterDeliver?()
        return result
    }
    /// Runs as `deliver` returns, to stand in for the screen changing while a paste is under way.
    var afterDeliver: (@MainActor () -> Void)?
    /// What the focus is when a held take asks whether it is back at a password field.
    var secureNow: FocusSnapshot?
    func secureDestination() -> FocusSnapshot? {
        if let desktop { return desktop.secureDestination() }
        return secureNow
    }
    /// Whether each delivery was told Secure Input had been on.
    private(set) var secureInputSeen: [Bool] = []
    /// The hold check the controller handed the last delivery.
    private(set) var holdCheck: (@MainActor () -> Bool)?
    func deliver(
        _ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?,
        sawSecureInput: Bool, hold: (@MainActor () -> Bool)?
    ) async -> DeliveryResult {
        holdCheck = hold
        secureInputSeen.append(sawSecureInput)
        if let desktop {
            return await desktop.deliver(
                text, startFocus: startFocus, releaseFocus: releaseFocus, take: take, sawSecureInput: sawSecureInput, hold: hold)
        }
        return await deliver(text, startFocus: startFocus, releaseFocus: releaseFocus, take: take)
    }
    /// Holds `deliver` until the test opens it, so a take can still be in flight when a new recording starts.
    var deliverGate: StartGate?
    private(set) var remembered: [String] = []
    func remember(_ text: String) { remembered.append(text) }
    private(set) var rememberedTakes: [LastTranscriptTake?] = []
    func remember(_ text: String, take: LastTranscriptTake?) {
        rememberedTakes.append(take)
        remember(text)
    }
    private(set) var notedTakes: [(id: String, text: String)] = []
    func deliver(_ text: String, startFocus: FocusSnapshot?, releaseFocus: FocusSnapshot?, take: LastTranscriptTake?) async -> DeliveryResult {
        if let take { notedTakes.append((take.id, take.text)) }
        return await deliver(text, startFocus: startFocus, releaseFocus: releaseFocus)
    }
    private(set) var pendingReturnCancels = 0
    func cancelPendingReturn() { pendingReturnCancels += 1 }

    func observeVerification(_ handler: @escaping @MainActor (PasteVerification) -> Void) { verificationHandler = handler }
    func cancelVerification() { cancelledVerifications += 1 }
    private(set) var returnsPressed: [DeliveryResult] = []
    private(set) var sendRequests: [Bool] = []
    func pressReturnAfterInsert(for result: DeliveryResult, sendRequested: Bool) async {
        returnsPressed.append(result)
        sendRequests.append(sendRequested)
    }

    /// The read-back of a paste ends.
    func verify(_ verification: PasteVerification) { verificationHandler?(verification) }

    func insertionContext() -> InsertionContext? {
        contextReads += 1
        return context
    }

    /// When set, the clipboard read blocks on this until the test signals it, as a pasteboard provider that never answers.
    var clipboardGate: DispatchSemaphore?
    /// How many clipboard reads have started running, so a test can tell a read is blocked inside its gate.
    let clipboardReadsEntered = TestCell(0)
    func clipboardReader() -> @Sendable () -> String? {
        clipboardReads += 1
        let value = clipboard, gate = clipboardGate, entered = clipboardReadsEntered
        return {
            entered.value += 1
            _ = gate?.wait(timeout: .now() + 30)
            return value
        }
    }
}

private struct FakeVocabulary: VocabularyProviding {
    var rules: [DictionaryRule] = []
    var expansions: [Snippet] = []
    /// When set, the snippets are whatever this holds, so a test can change them between key-down and delivery.
    var live: LiveSnippets?
    final class LiveSnippets: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [Snippet]
        init(_ value: [Snippet] = []) { self.value = value }
        var snippets: [Snippet] {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
    /// When set, the first `after` `dictionary()` reads answer `rules` and every later one answers `later.rules`, as when a
    /// spelling is saved while a take is still being processed.
    var laterRules: (reads: Reads, after: Int, rules: [DictionaryRule])?
    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
    }
    func dictionary() -> [DictionaryRule] {
        guard let laterRules else { return rules }
        return laterRules.reads.next() <= laterRules.after ? rules : laterRules.rules
    }
    func snippets() -> [Snippet] { live?.snippets ?? expansions }
}

private struct SlowNumbers: NumberFormatting {
    func spans(in text: String) -> [TextSpan] {
        Thread.sleep(forTimeInterval: 0.08)
        return []
    }
}

@MainActor
private final class FakePill: DictationPill {
    let log: CallLog
    var messages: [PillMessage] = []
    var notices: [String] = []
    var previews: [String] = []
    func showPreview(_ text: String) { previews.append(text) }
    /// A real pill that is shown what this one is, for tests of what's on screen while a take ends.
    var mirror: PillController?
    var hasTimedMessage: Bool { mirror?.hasTimedMessage ?? false }

    init(log: CallLog) {
        self.log = log
    }

    func showRecording() {
        log.add("pill.recording")
        mirror?.showRecording()
    }
    func showHandsFree() {
        log.add("pill.handsFree")
        mirror?.showHandsFree()
    }
    func showHandsFreeNotice(_ text: String, duration: TimeInterval) {
        notices.append(text)
        log.add("pill.notice:\(text)")
    }
    var onShowProcessing: (@MainActor () -> Void)?
    var processingCancellable: [Bool] = []
    func showProcessing(cancellable: Bool) {
        processingCancellable.append(cancellable)
        log.add("pill.processing")
        mirror?.showProcessing(cancellable: cancellable)
        onShowProcessing?()
    }
    private(set) var cancellableMessages: [PillMessage] = []
    private(set) var clickActions: [@MainActor () -> Void] = []
    func showClickableMessage(_ message: PillMessage, duration: TimeInterval, onClick: @escaping @MainActor () -> Void) {
        clickActions.append(onClick)
        showMessage(message, duration: duration)
    }
    func showCancellableMessage(_ message: PillMessage, duration: TimeInterval) {
        cancellableMessages.append(message)
        showMessage(message, duration: duration)
    }
    func showMessage(_ message: PillMessage, duration: TimeInterval) {
        messages.append(message)
        log.add("pill.message:\(message.headline)")
        mirror?.showMessage(message, duration: duration)
    }
    func hide() {
        log.add("pill.hide")
        mirror?.hide()
    }
}

@MainActor
private final class FakeCards: DictationCards {
    let log: CallLog
    var presented: [DeliveryCard] = []
    var onUndo: (@MainActor () -> Void)?
    var onDismissed: (@MainActor (DeliveryCard) -> Void)?
    var onCardChange: (@MainActor (DeliveryCard?) -> Void)?

    init(log: CallLog) {
        self.log = log
    }

    var actions: [CardAction: @MainActor () -> Void] = [:]

    func present(_ card: DeliveryCard, actions: [CardAction: @MainActor () -> Void]) {
        owner = nil
        presented.append(card)
        self.actions = actions
        log.add("card.present:\(card.kind)")
        onCardChange?(card)
    }

    /// Clicks a button on the card up now.
    func click(_ action: CardAction) {
        let handler = actions[action]
        actions = [:]
        handler?()
    }

    func dismiss() {
        owner = nil
        log.add("card.dismiss")
        onCardChange?(nil)
    }

    var owner: String?
    func present(_ card: DeliveryCard, takeID: String?, actions: [CardAction: @MainActor () -> Void]) {
        present(card, actions: actions)
        owner = takeID
    }
    func dismiss(ifTakeID id: String) {
        if owner == id { dismiss() }
    }
}

@MainActor
private final class FakeSounds: SoundPlayer {
    let log: CallLog
    var startCueDuration: TimeInterval = 0
    var isStartCuePlaying = false

    init(log: CallLog) {
        self.log = log
    }

    func playStart() { log.add("sound.start") }
    func playStop() { log.add("sound.stop") }
    func playLock() { log.add("sound.lock") }
    func playError() { log.add("sound.error") }
}

final class FakeClock: DictationClock, @unchecked Sendable {
    static let wall = Date(timeIntervalSince1970: 1_791_806_400)
    private let lock = NSLock()
    private var host: UInt64
    private let hostFollowsSleepClock: Bool
    private var elapsed: TimeInterval = 0
    private var nextSleeper = 0
    private var sleepers: [Int: (deadline: TimeInterval, continuation: CheckedContinuation<Void, Error>)] = [:]
    private var cancelledSleepers: Set<Int> = []

    /// By default a host time read advances 100 ms. Duration tests can advance both clocks together explicitly.
    init(start: UInt64, hostFollowsSleepClock: Bool = false) {
        host = start
        self.hostFollowsSleepClock = hostFollowsSleepClock
    }

    func nowNanos() -> UInt64 {
        lock.withLock {
            if !hostFollowsSleepClock { host += 100_000_000 }
            return host
        }
    }

    func milliseconds(from start: UInt64, to end: UInt64) -> Int { Int(max(end, start) - start) / 1_000_000 }
    func now() -> Date { Self.wall }
    func date(atNanos nanos: UInt64) -> Date { Self.wall }

    func sleep(forSeconds seconds: TimeInterval) async throws {
        let id = lock.withLock { () -> Int in
            nextSleeper += 1
            return nextSleeper
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyCancelled = lock.withLock { () -> Bool in
                    if cancelledSleepers.contains(id) { return true }
                    sleepers[id] = (elapsed + seconds, continuation)
                    return false
                }
                if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                cancelledSleepers.insert(id)
                return sleepers.removeValue(forKey: id)?.continuation
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    var sleeperCount: Int { lock.withLock { sleepers.count } }

    /// Moves the sleep clock on and wakes every sleeper whose time has come.
    func advance(by seconds: TimeInterval) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            elapsed += seconds
            if hostFollowsSleepClock { host += UInt64(seconds * 1_000_000_000) }
            let ready = sleepers.filter { $0.value.deadline <= elapsed }.sorted { $0.value.deadline < $1.value.deadline }
            ready.forEach { sleepers[$0.key] = nil }
            return ready.map(\.value.continuation)
        }
        due.forEach { $0.resume() }
    }
}

private let keyDown: UInt64 = 5_000_000_000
private let keyUp: UInt64 = 7_000_000_000

/// A short tone, 0.5 s silence, then 1 s tone, so the first word is not head-trimmed.
private func capturedWithLeadingCue() -> CapturedAudio {
    var samples = (0..<1_600).map { 0.3 * sin(Float($0) * 0.2) }
    samples += [Float](repeating: 0, count: 8_000)
    samples += (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
    return CapturedAudio(
        samples: samples, sampleRate: 16_000, deviceUID: "uid", deviceName: "Test Mic", deviceTransport: "built-in",
        firstSampleMs: 0, firstNonzeroMs: 0, captureStartMs: 0, audioMs: 1_700
    )
}

/// 0.5 s silence, 1 s tone, 0.5 s silence at 16 kHz.
private func capturedTone() -> CapturedAudio {
    var samples = [Float](repeating: 0, count: 8_000)
    samples += (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
    samples += [Float](repeating: 0, count: 8_000)
    return CapturedAudio(
        samples: samples, sampleRate: 16_000, deviceUID: "uid", deviceName: "Test Mic", deviceTransport: "built-in",
        firstSampleMs: 30, firstNonzeroMs: 45, captureStartMs: 12, audioMs: 2_000
    )
}

@MainActor
private final class FakeAudioQuiet: RecordingAudioQuieting {
    let log: CallLog
    init(log: CallLog) { self.log = log }
    func begin() { log.add("audio.quiet") }
    func end() { log.add("audio.restore") }
}

@MainActor
private final class FakeActivity: RecordingActivityHolding {
    private(set) var held = 0
    private(set) var peak = 0
    private(set) var taken = 0
    func begin() -> NSObjectProtocol {
        held += 1
        taken += 1
        peak = max(peak, held)
        return NSObject()
    }
    func end(_ activity: NSObjectProtocol) { held -= 1 }
}

private final class CaptureLanguageChoice: @unchecked Sendable {
    // Every read and write uses the lock, including the pipeline's Sendable callback.
    private let lock = NSLock()
    private var value = DictationLanguageRequest.explicit(.german)
    func get() -> DictationLanguageRequest { lock.withLock { value } }
    func change() { lock.withLock { value = .explicit(.japanese) } }
}

/// The session's real screen state, unknown unless a test says otherwise.
@MainActor
final class FakeScreenState: ScreenStateReading {
    var locked: Bool?
    var asleep = false
    func sessionIsLocked() -> Bool? { locked }
    func displayIsAsleep() -> Bool { asleep }
}

/// What Accessibility shows: one focused field in one process. Elements are application refs for made-up pids.
private final class FakeDesktop: AccessibilityBackend, @unchecked Sendable {
    private static let app: (pid: pid_t, bundleID: String?, name: String?) = (500, "com.apple.Notes", "Notes")
    private static let appPath = "/System/Applications/Notes.app/Contents/MacOS/Notes"
    var frontmostApplication: (pid: pid_t, bundleID: String?, name: String?)? = app
    var isSecureInputEnabled = false
    private var field: pid_t = 501
    private var secure = false
    var path = appPath
    var ownerUnreadable = false
    /// Accessibility answers that nothing has focus.
    private var noField = false
    /// Runs once, inside the next focused-element lookup.
    var onFocusLookup: (@MainActor () -> Void)?

    func showOrdinaryField() {
        (frontmostApplication, field, secure, path, noField) = (Self.app, 501, false, Self.appPath, false)
    }
    func showNoField() {
        showOrdinaryField()
        noField = true
    }
    func showPasswordField() {
        (frontmostApplication, field, secure, path, noField) = (Self.app, 502, true, Self.appPath, false)
    }
    func showLockScreen() {
        frontmostApplication = (88, "com.apple.loginwindow", "loginwindow")
        (field, secure, path, noField) = (88, true, AccessibilityFocusReader.lockScreenExecutable, false)
    }

    private func pidOf(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }
    func systemWide() -> AXUIElement { AXUIElementCreateApplication(1) }
    func application(pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }
    func setTimeout(_ element: AXUIElement, _ seconds: Float) {}
    func copyAttribute(_ element: AXUIElement, _ attribute: String) -> (AXError, CFTypeRef?) {
        if attribute == kAXFocusedUIElementAttribute {
            if let hook = onFocusLookup {
                onFocusLookup = nil
                MainActor.assumeIsolated { hook() }
            }
            return noField ? (.noValue, nil) : (.success, AXUIElementCreateApplication(field))
        }
        guard pidOf(element) == field else { return (.noValue, nil) }
        if attribute == kAXRoleAttribute { return (.success, "AXTextField" as CFString) }
        if attribute == kAXSubroleAttribute, secure { return (.success, kAXSecureTextFieldSubrole as CFString) }
        return (.noValue, nil)
    }
    func copyParameterized(_ element: AXUIElement, _ attribute: String, _ parameter: CFTypeRef) -> (AXError, CFTypeRef?) {
        (.noValue, nil)
    }
    func pid(of element: AXUIElement) -> (AXError, pid_t) {
        ownerUnreadable && pidOf(element) == field ? (.cannotComplete, 0) : (.success, pidOf(element))
    }
    func isSettable(_ element: AXUIElement, _ attribute: String) -> (AXError, Bool) { (.success, false) }
    func executablePath(of pid: pid_t) -> String? { pid == field ? path : nil }
}

/// Puts a real inserter over a fake desktop behind the rig's focus reads and delivery.
@MainActor
private func attachDesktop(to rig: Rig) -> FakeDesktop {
    let desktop = FakeDesktop()
    // The restricted pid matches nothing here, so a take that got as far as pasting would touch no clipboard.
    let inserter = TextInserter(
        syntheticStamp: 1, inputGeneration: { 0 }, restrictedToPID: -1, focus: AccessibilityFocusReader(backend: desktop),
        isTrusted: { true })
    let state = rig.screenState
    inserter.screenAway = { state.locked == true }
    inserter.liveScreenAway = { state.locked == true }
    rig.inserter.desktop = inserter
    return desktop
}

/// 0.5 s silence, then five 100 ms bursts at about -48 dBFS, which pass only as soft speech.
private func capturedSoft() -> CapturedAudio {
    var audio = capturedTone()
    let burst = (0..<1_600).map { 0.0056 * sin(Float($0) * 2 * .pi * 220 / 16_000) } + [Float](repeating: 0, count: 1_600)
    audio.samples = [Float](repeating: 0, count: 8_000) + [Float]((0..<5).map { _ in burst }.joined())
    audio.audioMs = 1_500
    return audio
}

/// Four 10 ms clicks 100 ms apart, then `capturedSoft` with its speech 1.5 s later. The clicks pass the guard on their own.
private func capturedClicksThenSoft() -> CapturedAudio {
    var audio = capturedSoft()
    let click = [Float](repeating: 0.5, count: 160) + [Float](repeating: 0, count: 1_440)
    audio.samples = [Float]((0..<4).map { _ in click }.joined()) + [Float](repeating: 0, count: 16_000) + audio.samples
    audio.audioMs = Double(audio.samples.count) / 16
    return audio
}

@MainActor
private struct Rig {
    let log = CallLog()
    let capture: FakeCapture
    let engine: FakeEngine
    let store: FakeStore
    let inserter: FakeInserter
    let pill: FakePill
    let sounds: FakeSounds
    let audioQuiet: FakeAudioQuiet
    let activity = FakeActivity()
    let cards: FakeCards
    let controller: DictationController
    let clock: FakeClock
    var finishedAttempts: Counter
    let handsFreeChanges = Counter()
    let soundSettingsOpened = Counter()
    let preparedTargets = PreparedTargets()
    let translator: FakeTranslator
    let missingTranslationSources = MissingTranslationSources()
    let workspaceCenter = NotificationCenter()
    let screenState = FakeScreenState()
    let distributedCenter = NotificationCenter()

    final class PreparedTargets {
        var focuses: [FocusSnapshot] = []
    }

    final class Counter {
        var count = 0
    }

    init(
        audio: CapturedAudio = capturedTone(), withStore: Bool = true, settings: CleanupSettings = CleanupSettings(),
        vocabulary: FakeVocabulary = FakeVocabulary(), textPipeline: TextPipeline = TextPipeline(),
        limits: DictationController.Limits = .standard, partials: Bool = false, archive: (any DictationArchiving)? = nil,
        quietAudio: Bool = false, appStyles: @escaping @Sendable () -> AppCleanupStyles = { AppCleanupStyles() }, previewEnabled: Bool = false,
        audioRetention: AudioRetentionPolicy = AudioRetentionPolicy(), storeWriter: (any DictationStoring)? = nil,
        smart: (any SmartCleaning)? = nil, languageRequest: @escaping @Sendable () -> DictationLanguageRequest = { .english },
        listedElectron: Bool = false, readinessGate: DispatchSemaphore? = nil, historyPaused: Bool = false,
        spokenSend: SpokenSend? = nil, spokenTone: SpokenTone? = nil, keyboardLanguage: @escaping @MainActor () -> DictationLanguage? = { nil },
        boostSavedWords: Bool = false, hostFollowsSleepClock: Bool = false, translator: FakeTranslator = FakeTranslator(),
        microphone: MicCapture? = nil, cleanupDiagnostic: (@Sendable (String) -> Void)? = nil
    ) {
        self.translator = translator
        let missingSources = missingTranslationSources
        capture = FakeCapture(log: log, audio: audio)
        engine = FakeEngine(log: log)
        store = FakeStore(log: log)
        inserter = FakeInserter(log: log)
        pill = FakePill(log: log)
        sounds = FakeSounds(log: log)
        audioQuiet = FakeAudioQuiet(log: log)
        cards = FakeCards(log: log)
        let clock = FakeClock(start: keyUp, hostFollowsSleepClock: hostFollowsSleepClock)
        self.clock = clock
        var pipeline = DictationPipeline(
            store: storeWriter ?? (withStore ? store : nil), archive: archive ?? FakeArchive(log: log, writesPartials: partials), engine: engine, clock: clock
        )
        pipeline.settings = { settings }
        pipeline.languageRequest = languageRequest
        pipeline.appStyles = appStyles
        pipeline.smart = smart
        if let cleanupDiagnostic { pipeline.cleanupDiagnostic = cleanupDiagnostic }
        pipeline.vocabulary = vocabulary
        pipeline.boostSavedWords = { boostSavedWords }
        pipeline.textPipeline = textPipeline
        pipeline.audioRetention = { audioRetention }
        pipeline.historyPaused = { historyPaused }
        let opened = soundSettingsOpened
        let prepared = preparedTargets
        let log = log
        let screenObserver = ScreenInterruptionObserver(
            workspaceCenter: workspaceCenter, distributedCenter: distributedCenter, state: screenState)
        controller = DictationController(
            capture: microphone ?? capture, engine: engine, pipeline: pipeline, inserter: inserter, pill: pill, sounds: sounds, clock: clock,
            cards: cards, limits: limits, audioQuiet: quietAudio ? audioQuiet : nil, activity: activity,
            preview: LivePreviewSession(pause: { try await clock.sleep(forSeconds: 2) }), previewEnabled: { previewEnabled },
            openSoundSettings: { opened.count += 1 },
            prepareSendTarget: { focus in
                prepared.focuses.append(focus)
                guard listedElectron else { return nil }
                let now = ContinuousClock.now
                let log = log
                return SendTargetReadiness(
                    pid: 5, enable: Task {}, enabledAt: { _ in now },
                    probe: { _, _ in
                        log.add("readiness.probe")
                        readinessGate?.wait()
                        return true
                    },
                    now: { now }
                )
            },
            spokenSend: { spokenSend },
            spokenTone: { spokenTone },
            screenInterruptions: screenObserver, keyboardLanguage: keyboardLanguage, translator: translator,
            missingTranslationSources: missingSources
        )
        let counter = Counter()
        finishedAttempts = counter
        controller.onAttemptFinished = { counter.count += 1 }
        let changes = handsFreeChanges
        controller.onHandsFreeChanged = { active in changes.count += active ? 1 : 100 }
        let ended = lockEnded
        controller.onLockEnded = { _ in ended.count += 1 }
    }

    let lockEnded = Counter()

    /// Lets tasks the controller started on the main actor run.
    func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    func lockIn(_ trigger: LockTrigger = .doubleTap) async {
        await controller.handle(.pressed(at: keyDown))
        await controller.handle(.locked(at: keyDown, trigger: trigger))
        await settle()
    }

    /// Waits for work on other tasks to reach `condition`.
    func until(_ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        await pollUntil(sourceLocation: sourceLocation, condition)
    }

    func dictate() async {
        await controller.handle(.pressed(at: keyDown))
        await controller.handle(.released(at: keyUp))
        await controller.waitForProcessing()
    }
}

/// What the app hands the settings window for a settings file import.
@MainActor
@Suite(.serialized) struct SettingsImportWiringTests {
    private func restoring(_ key: String, _ body: () throws -> Void) rethrows {
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        try body()
    }

    @Test func theImportBlockerReadsTheRunningDictationAndTheShortcutEditor() async {
        let delegate = AppDelegate.forTesting()
        let model = delegate.settingsWindow.model
        #expect(model.importBlocker() == nil)

        let rig = Rig()
        delegate.dictation = rig.controller
        #expect(model.importBlocker() == nil)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(model.importBlocker() == "Finish or cancel the current dictation first.")
        delegate.dictation = nil

        delegate.shortcutSheet = ShortcutRecorderSheet(saved: nil, apply: { _ in nil }, onClose: {})
        #expect(model.importBlocker() == "Finish changing the shortcut first.")
        delegate.shortcutSheet = nil
        #expect(model.importBlocker() == nil)
    }

    @Test func theImportBlockerSaysTheAppIsClosing() {
        let delegate = AppDelegate.forTesting()
        let model = delegate.settingsWindow.model
        delegate.preserveForQuit = { true }
        delegate.replyToTermination = { _, _ in }
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        #expect(model.importBlocker() == "Mouthtype is closing.")
    }

    @Test func anImportedShortcutIsSavedAndThenInputIsAskedToResume() {
        restoring(ShortcutSettings.preferenceKey) {
            let delegate = AppDelegate.forTesting()
            var resumed: [DictationShortcut?] = []
            delegate.resumeAfterImportedShortcut = { resumed.append(ShortcutSettings.load()) }
            let model = delegate.settingsWindow.model
            let shortcut = DictationShortcut(keyCode: 96, modifiers: 0, keyName: "F5")

            #expect(model.applyImportedShortcut(shortcut) == nil)
            #expect(ShortcutSettings.load() == shortcut)
            // The listener is resumed once, after the save.
            #expect(resumed == [shortcut])

            delegate.shortcutSheet = ShortcutRecorderSheet(saved: nil, apply: { _ in nil }, onClose: {})
            #expect(model.applyImportedShortcut(nil) == "Finish changing the shortcut first.")
            #expect(ShortcutSettings.load() == shortcut)
            #expect(resumed.count == 1)
        }
    }

    @Test func importedSpeakersReachTheFileQueueUnlessItIsRunning() async throws {
        let delegate = AppDelegate.forTesting()
        let defaults = TestDefaults.make("SettingsImportWiring")
        let gate = HeldDecoder()
        delegate.fileTranscriptionQueue = FileTranscriptionQueue(
            makeJob: { AudioFileTranscription(decoder: gate, engine: UnusedEngine()) }, defaults: defaults, copy: { _ in })
        let model = delegate.settingsWindow.model

        #expect(model.applyImportedSpeakers(true) == nil)
        #expect(delegate.fileTranscriptionQueue.identifySpeakers)
        #expect(defaults.bool(forKey: FileTranscriptionQueue.identifySpeakersKey))

        delegate.fileTranscriptionQueue.add([URL(fileURLWithPath: "/audio.wav")])
        #expect(delegate.fileTranscriptionQueue.isBusy)
        #expect(model.applyImportedSpeakers(false) == "Finish the file transcription first.")
        #expect(delegate.fileTranscriptionQueue.identifySpeakers)
        delegate.fileTranscriptionQueue.cancel()
    }
}

/// Never reached: the decode before it is still running.
private struct UnusedEngine: Transcriber {
    let id = "unused", displayName = "Unused"
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription { throw CancellationError() }
}

/// A decode that lasts until it's cancelled.
private struct HeldDecoder: AudioFileDecoding {
    func decode(_ url: URL, limits: AudioFileLimits) async throws -> DecodedAudioFile {
        try await Task.sleep(for: .seconds(60))
        throw CancellationError()
    }
}

/// The app's own flags, the history import model and the controller together: a take doesn't start while history is being
/// written, and Import and Remove don't start while a take is in flight.
@MainActor
@Suite(.serialized) struct HistoryImportGateTests {
    private func makeImporter(in directory: URL, delegate: AppDelegate) async throws -> (HistoryImportModel, URL) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = directory.appendingPathComponent("history.sqlite")
        delegate.settingsStore = try TranscriptStore(url: database)
        let importer = delegate.settingsWindow.model.historyImport
        let file = directory.appendingPathComponent("history.csv")
        try Data(
            "Original Transcript,Enhanced Transcript,Timestamp\ninvented words,,2025-06-01T10:00:00Z\n".utf8
        ).write(to: file)
        importer.preview(fileURL: file, source: .voiceInk)
        await importer.task?.value
        #expect(importer.canImport)
        return (importer, database)
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("import-gate-\(UUID().uuidString)")
    }

    @Test(arguments: ["success", "failure", "cancel"])
    func aTakeWaitsForAnImportAndStartsAfterIt(_ ending: String) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let delegate = AppDelegate.forTesting()
        let (importer, database) = try await makeImporter(in: directory, delegate: delegate)
        if ending == "failure" {
            try await DatabaseQueue(path: database.path).write {
                try $0.execute(sql: "CREATE TRIGGER stop BEFORE INSERT ON dictation BEGIN SELECT RAISE(ABORT, 'no'); END")
            }
        }
        let rig = Rig()
        // The check the app's `canStartRecording` makes.
        rig.controller.canStartRecording = { !delegate.isWritingHistory }

        importer.confirmImport()
        let writing = importer.task
        if ending == "cancel" { importer.cancel() }
        #expect(delegate.isWritingHistory)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(!rig.log.contains("capture.start"))
        #expect(rig.pill.messages.map(\.headline) == [DictationController.busyMessage.headline])

        await writing?.value
        #expect(!delegate.isWritingHistory)
        switch ending {
        case "success": #expect(importer.phase == .done(added: 1))
        case "failure": #expect(importer.error?.hasPrefix("Nothing was imported.") == true)
        default: #expect(!importer.showing)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])

        if ending == "success" {
            var held: [Bool] = []
            let forward = importer.writingChanged
            importer.writingChanged = {
                forward($0)
                held.append(delegate.isWritingHistory)
            }
            await importer.removeImported()
            #expect(held == [true, false])
        }
    }

    @Test func importAndRemoveWaitForARecordingAndItsDelivery() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let delegate = AppDelegate.forTesting()
        let (importer, _) = try await makeImporter(in: directory, delegate: delegate)
        let rig = Rig()
        delegate.dictation = rig.controller
        #expect(importer.writeBlockReason == nil)
        let busy = "Finish or cancel the current dictation first."

        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .recording && importer.writeBlockReason == busy)
        importer.confirmImport()
        #expect(importer.phase == .preview && !importer.isWriting)

        rig.engine.holds = 1
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(rig.controller.phase == .processing && importer.writeBlockReason == busy)
        importer.confirmImport()
        await importer.removeImported()
        #expect(importer.phase == .preview && importer.removeError == busy)
        #expect(try delegate.settingsStore?.importedTakeCount() == 0)

        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(importer.writeBlockReason == nil)
        importer.confirmImport()
        await importer.task?.value
        #expect(importer.phase == .done(added: 1))
    }
}

@MainActor
@Suite struct DictationCleanupTests {
    @Test func detailedAccessibilityReadsStartAfterMicrophoneCapture() async throws {
        let rig = Rig()
        await rig.dictate()
        let app = try #require(rig.log.index(of: "inserter.application"))
        let capture = try #require(rig.log.index(of: "capture.start"))
        let ax = try #require(rig.log.index(of: "inserter.snapshot"))
        #expect(app < capture && capture < ax)
        #expect(rig.inserter.startFocusSeen?.role == "AXTextArea")
    }

    @Test func theCueAndPillAppearWhileTheDetailedFocusReadIsStalled() async throws {
        let rig = Rig()
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.detailGate = gate
        rig.controller.startFocusBudget = 30
        let press = Task { await rig.controller.handle(.pressed(at: keyDown)) }
        await rig.until { rig.log.contains("inserter.detail") && rig.log.contains("pill.recording") }
        // The read is still blocked: the cue and pill are up, and nothing that needs the focus detail has started.
        #expect(rig.log.contains("sound.start"))
        #expect(!rig.log.contains("store.begin"))
        #expect(rig.inserter.startFocusSeen == nil)
        gate.signal()
        await press.value
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.startFocusSeen?.role == "AXTextArea")
    }

    @Test func aDetailedReadThatMissesItsBudgetLeavesTheAppAndFlagsTheFieldUnread() async {
        let rig = Rig()
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.detailGate = gate
        rig.controller.startFocusBudget = 0.05
        await rig.dictate()
        gate.signal()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.startFocusSeen?.bundleID == "com.apple.Notes")
        #expect(rig.inserter.startFocusSeen?.role == nil)
        #expect(rig.inserter.startFocusSeen?.readsFailed == true)
    }

    @Test func detailFromAnotherAppIsDroppedAndTheSourceAppStays() async {
        let rig = Rig()
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.detailGate = gate
        rig.capture.duringStart = {
            rig.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.other", appName: "Other", role: "AXButton")
        }
        gate.signal()
        await rig.dictate()
        #expect(rig.inserter.startFocusSeen?.bundleID == "com.apple.Notes")
        #expect(rig.inserter.startFocusSeen?.role == nil)
    }

    @Test func anAppSwitchDuringTheDetailedReadDiscardsItsDetail() async {
        let rig = Rig()
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.detailGate = gate
        rig.inserter.detailKeepsBaseApp = true
        rig.capture.duringStart = {
            rig.inserter.focus = FocusSnapshot(
                pid: 9, bundleID: "org.example.other", appName: "Other", windowTitle: "Other window", role: "AXSecureTextField", isSecure: true)
        }
        gate.signal()
        await rig.dictate()
        let seen = rig.inserter.startFocusSeen
        #expect(seen?.pid == 7 && seen?.bundleID == "com.apple.Notes")
        #expect(seen?.role == nil && seen?.isSecure == false && seen?.windowTitle == nil)
    }

    @Test func deliveryIsToldWhereTheKeyCameUp() async throws {
        let rig = Rig()
        await rig.dictate()
        let release = try #require(rig.inserter.releaseFocuses.first ?? nil)
        #expect(rig.inserter.releaseFocuses.count == 1 && release.pid == 7)
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func keyUpRecordsOnlyTheAppAndElement() async throws {
        let rig = Rig()
        await rig.dictate()
        let release = try #require(rig.inserter.releaseFocuses.first ?? nil)
        #expect(release.pid == 7 && release.role == nil && release.windowTitle == nil)
        let processing = try #require(rig.log.index(of: "pill.processing"))
        let delivered = try #require(rig.log.index(of: "inserter.deliver"))
        #expect(rig.log.all[processing..<delivered].contains("inserter.identity"))
    }

    @Test func movingAppsDuringCaptureStartCannotAttributeTheNewFieldsToTheSource() async {
        let rig = Rig()
        rig.capture.duringStart = {
            rig.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.other", appName: "Other", role: "AXButton")
        }
        await rig.dictate()
        #expect(rig.inserter.startFocusSeen?.bundleID == "com.apple.Notes")
        #expect(rig.inserter.startFocusSeen?.role == nil)
        #expect(rig.store.start?.target.bundleID == "com.apple.Notes")
    }

    private let messy = "um so the build is uh green new line ship it"
    private let cleaned = "So the build is green\nShip it"

    @Test func recordingKeepsTheLanguageChosenAtKeyDown() async {
        let choice = CaptureLanguageChoice()
        let rig = Rig(languageRequest: { choice.get() })
        rig.engine.result.text = "Das ist ein deutscher Satz."
        await rig.controller.handle(.pressed(at: keyDown))
        choice.change()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.engine.languages == [.explicit(.german)])
        #expect(rig.inserter.delivered == ["Das ist ein deutscher Satz."])
    }

    @Test func pressKeepsItsLanguageWhileWaitingForAnEarlierStop() async {
        let choice = CaptureLanguageChoice()
        let rig = Rig(languageRequest: { choice.get() })
        await rig.lockIn()
        let gate = StartGate()
        defer { gate.open() }
        rig.capture.duringStop = { await gate.wait() }
        rig.controller.stopHandsFree()
        let next = Task { await rig.controller.handle(.pressed(at: keyDown + 4_000_000_000)) }
        await rig.until { rig.controller.isStartReserved }
        #expect(rig.controller.isStartReserved)
        choice.change()
        rig.capture.duringStop = nil
        gate.open()
        await next.value
        await rig.controller.handle(.released(at: keyUp + 4_000_000_000))
        await rig.controller.waitForProcessing()
        #expect(rig.engine.languages == [.explicit(.german), .explicit(.german)])
    }

    @Test func appToneUsesRecordingStartAppAndSurvivesPreferenceChanges() async throws {
        final class Styles: @unchecked Sendable {
            let lock = NSLock()
            private var value = AppCleanupStyles()
            func get() -> AppCleanupStyles { lock.withLock { value } }
            func set(_ style: StyleOptions) throws {
                try lock.withLock { try value.set(bundleID: "com.apple.Notes", appName: "Notes", style: style) }
            }
        }
        let styles = Styles()
        try styles.set(StylePreset.casual.options)
        let rig = Rig(appStyles: { styles.get() })
        rig.engine.result.text = "See Maya Friday."
        await rig.controller.handle(.pressed(at: keyDown))
        rig.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.other", appName: "Other")
        try styles.set(.formal)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["See Maya Friday"])
        #expect(rig.store.insertion?.cleanup?.style == "casual")
        #expect(rig.inserter.startFocusSeen?.bundleID == "com.apple.Notes")
    }

    @Test func websiteRuleIsCapturedAfterCaptureStartsAndMissingRulesDoNotReadURL() async throws {
        var styles = AppCleanupStyles()
        try styles.setWebsite(domain: "slack.com", style: StylePreset.casual.options)
        let configured = styles
        let rig = Rig(appStyles: { configured })
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "work.slack.com"
        rig.engine.result.text = "See Maya Friday."
        await rig.controller.handle(.pressed(at: keyDown))
        let capture = try #require(rig.log.index(of: "capture.start"))
        let website = try #require(rig.log.index(of: "inserter.website"))
        #expect(capture < website)
        rig.inserter.website = "other.example"
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["See Maya Friday"])
        let plain = Rig()
        await plain.dictate()
        #expect(!plain.log.contains("inserter.website"))
    }

    @Test func aSlowPageURLReadFallsBackToTheAppRuleAndNeverLeaksIntoTheNextTake() async throws {
        var styles = AppCleanupStyles()
        try styles.setWebsite(domain: "slack.com", style: StylePreset.casual.options)
        try styles.set(bundleID: "com.google.Chrome", appName: "Chrome", style: StylePreset.veryCasual.options)
        let configured = styles
        let rig = Rig(appStyles: { configured })
        rig.controller.websiteBudget = 0.05
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "work.slack.com"
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.websiteGate = gate
        rig.engine.result.text = "See Maya Friday."
        await rig.dictate()
        // The hung read is abandoned at its budget and the app rule answers.
        #expect(rig.store.insertion?.cleanup?.style == "veryCasual")
        gate.signal()

        // A later take with a fast read gets its own site, not the abandoned read's.
        rig.inserter.websiteGate = nil
        rig.controller.websiteBudget = 5
        rig.inserter.website = "work.slack.com"
        await rig.dictate()
        #expect(rig.store.insertion?.cleanup?.style == "casual")
    }

    @Test func contextWebsitesApplyWithoutAnyLegacyWebsiteRule() async throws {
        let builtIn = AppCleanupStyles()
        let rig = Rig(appStyles: { builtIn })
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "www.linkedin.com"
        rig.engine.result.text = "See Maya Friday."
        await rig.dictate()
        #expect(rig.log.contains("inserter.website"))
        #expect(rig.store.insertion?.cleanup?.style == "casual")

        var added = AppCleanupStyles()
        added.contexts.addSite(.personal, domain: "example.org")
        added.contexts.setTone(.personal, .veryCasual)
        let configured = added
        let custom = Rig(appStyles: { configured })
        custom.inserter.focus.bundleID = "com.google.Chrome"
        custom.inserter.website = "example.org"
        custom.engine.result.text = "See Maya Friday."
        await custom.dictate()
        #expect(custom.store.insertion?.cleanup?.style == "veryCasual")
    }

    @Test func unknownAppUsesGlobalToneAndOffStillBypassesTone() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: StylePreset.veryCasual.options)
        let configured = styles
        let unknown = Rig(appStyles: { configured })
        unknown.inserter.focus = FocusSnapshot()
        unknown.engine.result.text = "See Maya Friday."
        await unknown.dictate()
        #expect(unknown.inserter.delivered == ["See Maya Friday."])
        #expect(unknown.store.insertion?.cleanup?.style == "formal")
        var settings = CleanupSettings()
        settings.level = .off
        let off = Rig(settings: settings, appStyles: { configured })
        off.engine.result.text = "See Maya Friday."
        await off.dictate()
        #expect(off.inserter.delivered == ["See Maya Friday."])
        #expect(off.store.insertion?.cleanup?.outcome == "skipped")
    }

    @Test func appRuleLevelOffSkipsCleanupForThatTakeOnly() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: nil, level: .off)
        let configured = styles
        let rig = Rig(appStyles: { configured })
        rig.engine.result.text = messy
        await rig.dictate()
        #expect(rig.inserter.delivered == [messy])
        #expect(rig.store.insertion?.cleanup?.level == "off" && rig.store.insertion?.cleanup?.outcome == "skipped")
        let plain = Rig()
        plain.engine.result.text = messy
        await plain.dictate()
        #expect(plain.inserter.delivered == [cleaned])
    }

    @Test func appRuleLevelTurnsCleanupOnWhenTheGlobalLevelIsOff() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: nil, level: .basic)
        let configured = styles
        var settings = CleanupSettings()
        settings.level = .off
        let rig = Rig(settings: settings, appStyles: { configured })
        rig.engine.result.text = messy
        await rig.dictate()
        #expect(rig.inserter.delivered == [cleaned])
        #expect(rig.store.insertion?.cleanup?.level == "basic")
    }

    @Test func recordingStartPrewarmsFromTheRulesLevelNotTheGlobalOne() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: nil, level: .medium)
        let configured = styles
        var settings = CleanupSettings()
        settings.level = .off
        let spy = SpySmart()
        let rig = Rig(settings: settings, appStyles: { configured }, smart: spy)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(spy.levels == [.medium])
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()

        let plain = SpySmart()
        let other = Rig(settings: settings, appStyles: { configured }, smart: plain)
        other.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.other", appName: "Other")
        await other.controller.handle(.pressed(at: keyDown))
        #expect(plain.levels == [.off])
    }

    @Test func recordingStartPrewarmsAgainWhenTheWebsiteRuleNeedsAModel() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.google.Chrome", appName: "Chrome", style: nil, level: .basic)
        try styles.setWebsite(domain: "slack.com", style: nil, level: .medium)
        let configured = styles
        let spy = SpySmart()
        let rig = Rig(appStyles: { configured }, smart: spy)
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "work.slack.com"
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(spy.levels == [.basic, .medium])
        #expect(Set(spy.takes).count == 1)
    }

    @Test func theTakesPrewarmHoldEndsWithTheTakeOnEveryExit() async throws {
        let cancelSpy = SpySmart()
        let cancelRig = Rig(smart: cancelSpy)
        await cancelRig.controller.handle(.pressed(at: keyDown))
        #expect(cancelSpy.released.isEmpty)
        await cancelRig.controller.handle(.cancelled(reason: .escape))
        #expect(cancelSpy.released == cancelSpy.takes)
        #expect(cancelSpy.released.count == 1)

        let deliverSpy = SpySmart()
        let deliverRig = Rig(smart: deliverSpy)
        await deliverRig.controller.handle(.pressed(at: keyDown))
        await deliverRig.controller.handle(.released(at: keyUp))
        await deliverRig.controller.waitForProcessing()
        #expect(deliverSpy.released.contains(deliverSpy.takes[0]))
    }

    @Test func websiteRuleLevelBeatsTheAppRuleLevel() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.google.Chrome", appName: "Chrome", style: nil, level: .basic)
        try styles.setWebsite(domain: "slack.com", style: nil, level: .off)
        let configured = styles
        let rig = Rig(appStyles: { configured })
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "work.slack.com"
        rig.engine.result.text = messy
        await rig.dictate()
        #expect(rig.inserter.delivered == [messy])
        #expect(rig.store.insertion?.cleanup?.outcome == "skipped")
        let app = Rig(appStyles: { configured })
        app.inserter.focus.bundleID = "com.google.Chrome"
        app.inserter.website = "example.org"
        app.engine.result.text = messy
        await app.dictate()
        #expect(app.inserter.delivered == [cleaned])
        #expect(app.store.insertion?.cleanup?.level == "basic")
    }

    @Test func theCleanedTextIsDeliveredAndStored() async throws {
        let rig = Rig()
        rig.engine.result.text = messy
        await rig.dictate()

        #expect(rig.inserter.delivered == [cleaned])
        #expect(rig.store.transcription?.rawText == messy)
        let insertion = try #require(rig.store.insertion)
        #expect(insertion.detText == cleaned)
        #expect(insertion.cleanup?.cleanerID == "deterministic" && insertion.cleanup?.outcome == "ok")
        #expect(insertion.cleanup?.style == "formal" && insertion.cleanup?.ms != nil)
        #expect(rig.store.edits.contains { $0.stage == "filler" })
        #expect(rig.store.edits.contains { $0.stage == "spoken command" })
        let insertAt = try #require(rig.log.index(of: "store.recordInsertion"))
        let editsAt = try #require(rig.log.index(of: "store.appendEdits"))
        #expect(editsAt > insertAt)
    }

    @Test func aPasteThatLeavesTheTranscriptOnTheClipboardSaysSo() async {
        let rig = Rig()
        rig.inserter.result.transcriptStaysOnClipboard = true
        await rig.dictate()
        #expect(rig.inserter.delivered.count == 1)
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.pill.messages == [DictationController.clipboardKeptNotice])
    }

    @Test func listCommandsReachThePaste() async {
        let rig = Rig()
        rig.engine.result.text = "shopping list colon bullet milk bullet eggs"
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Shopping list:\n- Milk\n- Eggs"])
    }

    @Test func theMasterSwitchOffDeliversTheRawText() async throws {
        var off = CleanupSettings()
        off.level = .off
        let rig = Rig(settings: off)
        rig.engine.result.text = messy
        await rig.dictate()

        #expect(rig.inserter.delivered == [messy])
        let insertion = try #require(rig.store.insertion)
        #expect(insertion.detText == messy && insertion.cleanup?.outcome == "skipped")
        #expect(rig.store.edits.isEmpty && !rig.log.contains("store.appendEdits"))
        #expect(rig.inserter.contextReads == 0)
    }

    @Test func perStageSwitchesApply() async {
        var settings = CleanupSettings()
        settings.fillers = false
        let rig = Rig(settings: settings)
        rig.engine.result.text = "um hello"
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Um hello"])
    }

    @Test func theStyleSettingReachesTheText() async throws {
        var settings = CleanupSettings()
        settings.style = StylePreset.casual.options
        let rig = Rig(settings: settings)
        rig.engine.result.text = "See you Friday."
        await rig.dictate()
        #expect(rig.inserter.delivered == ["See you Friday"])
        #expect(rig.store.insertion?.cleanup?.style == "casual")
    }

    @Test func theCursorContextBlendsTheText() async {
        let rig = Rig()
        rig.inserter.context = InsertionContext(before: "I think", after: nil)
        rig.engine.result.text = "The build is green."
        await rig.dictate()
        #expect(rig.inserter.delivered == ["the build is green."])
        #expect(rig.inserter.contextReads == 1)
    }

    @Test func theClipboardIsReadOnlyForSnippetsThatUseIt() async {
        let plain = Rig()
        await plain.dictate()
        #expect(plain.inserter.clipboardReads == 0)

        let rig = Rig(vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]))
        rig.inserter.clipboard = "https://example.com"
        rig.engine.result.text = "paste it"
        await rig.dictate()
        #expect(rig.inserter.clipboardReads == 1)
        #expect(rig.inserter.delivered == ["Link: https://example.com"])
    }

    @Test func theClipboardPhraseGetsWhatWasCopiedWhenTheTakeStarted() async {
        let rig = Rig(vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]))
        rig.inserter.clipboard = "https://start.example.com"
        rig.engine.result.text = "paste it"
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.inserter.clipboardReads == 1)
        rig.inserter.clipboard = "https://later.example.com"
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Link: https://start.example.com"])
        #expect(rig.inserter.clipboardReads == 1)
    }

    @Test func theClipboardIsSnapshotBeforeTheDetailedFocusRead() async {
        let rig = Rig(vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]))
        rig.inserter.clipboard = "https://start.example.com"
        rig.inserter.duringSnapshotFocus = { [inserter = rig.inserter] in inserter.clipboard = "https://stalled.example.com" }
        rig.engine.result.text = "paste it"
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Link: https://start.example.com"])
    }

    @Test func aClipboardReadThatMissesItsBudgetDoesNotHoldTheTakeAndReadsAsEmpty() async {
        let rig = Rig(vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]))
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.clipboard = "https://start.example.com"
        rig.inserter.clipboardGate = gate
        rig.controller.clipboardBudget = 0.05
        rig.engine.result.text = "paste it"
        // The gate stays shut until the press returns, so only the 50 ms budget can end the read. The 5 s ceiling is a
        // backstop, a hundred times the budget, that catches a key-down stalled on the read.
        let began = ContinuousClock.now
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(ContinuousClock.now - began < .seconds(5))
        gate.signal()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.clipboardReads == 1)
        #expect(rig.inserter.delivered == ["Link: "])
    }

    @Test func theClipboardAndFocusReadBudgetsOverlapAtStart() async {
        let rig = Rig(vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]))
        let focusGate = DispatchSemaphore(value: 0), clipboardGate = DispatchSemaphore(value: 0)
        rig.inserter.detailGate = focusGate
        rig.inserter.clipboardGate = clipboardGate
        // Budgets far past anything the test waits for, so only the gates decide when a read ends.
        rig.controller.startFocusBudget = 30
        rig.controller.clipboardBudget = 30
        let press = Task { await rig.controller.handle(.pressed(at: keyDown)) }
        // Overlap, shown structurally: with the focus gate still shut, the clipboard read is already running. Read one
        // after the other, it could not have started until the focus read came back.
        // A short deadline, so a controller that reads one after the other fails here instead of waiting out the budgets.
        await pollUntil(deadline: .seconds(5)) {
            rig.log.contains("inserter.detail") && rig.inserter.clipboardReadsEntered.value == 1
        }
        #expect(rig.inserter.detailReadsReturned.value == 0, "the focus read was already over when the clipboard read started")
        #expect(rig.inserter.clipboardReadsEntered.value == 1)
        #expect(!rig.log.contains("store.begin"))
        focusGate.signal()
        clipboardGate.signal()
        await press.value
    }

    @Test func aFastClipboardReadStillGivesCleanupTheStartClipboardWhileTheFocusReadIsSlow() async {
        let rig = Rig(vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]))
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.detailGate = gate
        rig.controller.startFocusBudget = 0.05
        rig.inserter.clipboard = "https://start.example.com"
        rig.engine.result.text = "paste it"
        await rig.dictate()
        gate.signal()
        #expect(rig.inserter.delivered == ["Link: https://start.example.com"])
    }

    @Test func aClipboardNotCapturedAtStartIsReadWithinTheBudgetAtDelivery() async {
        let live = FakeVocabulary.LiveSnippets()
        var vocabulary = FakeVocabulary()
        vocabulary.live = live
        let rig = Rig(vocabulary: vocabulary)
        rig.inserter.clipboard = "https://delivery.example.com"
        rig.engine.result.text = "paste it"
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.inserter.clipboardReads == 0)
        live.snippets = [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.clipboardReads == 1)
        #expect(rig.inserter.delivered == ["Link: https://delivery.example.com"])
    }

    @Test func aTakeCancelledDuringTheDeliveryClipboardReadEndsCancelledNotEmpty() async {
        let live = FakeVocabulary.LiveSnippets()
        var vocabulary = FakeVocabulary()
        vocabulary.live = live
        let rig = Rig(vocabulary: vocabulary)
        let gate = DispatchSemaphore(value: 0)
        rig.inserter.clipboard = nil
        rig.inserter.clipboardGate = gate
        rig.controller.clipboardBudget = 30
        rig.engine.result.text = "paste it"
        await rig.controller.handle(.pressed(at: keyDown))
        live.snippets = [Snippet(trigger: "paste it", expansion: "{clipboard}")]
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.inserter.clipboardReads == 1 }
        rig.controller.cancelProcessing()
        gate.signal()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func aWebsiteRuleThatTurnsCleanupOnStillGetsTheStartClipboard() async throws {
        var styles = AppCleanupStyles()
        try styles.setWebsite(domain: "slack.com", style: nil, level: .light)
        let configured = styles
        var settings = CleanupSettings()
        settings.level = .off
        let rig = Rig(
            settings: settings, vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]),
            appStyles: { configured })
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "work.slack.com"
        rig.inserter.clipboard = "https://start.example.com"
        rig.engine.result.text = "paste it"
        await rig.controller.handle(.pressed(at: keyDown))
        rig.inserter.clipboard = "https://later.example.com"
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Link: https://start.example.com"])
        #expect(rig.inserter.clipboardReads == 1)
    }

    @Test func aWebsiteRuleThatTurnsCleanupOffNeverReadsTheClipboardAfterStart() async throws {
        var styles = AppCleanupStyles()
        try styles.setWebsite(domain: "slack.com", style: nil, level: .off)
        let configured = styles
        let rig = Rig(
            vocabulary: FakeVocabulary(expansions: [Snippet(trigger: "paste it", expansion: "Link: {clipboard}")]),
            appStyles: { configured })
        rig.inserter.focus.bundleID = "com.google.Chrome"
        rig.inserter.website = "work.slack.com"
        rig.inserter.clipboard = "https://start.example.com"
        rig.engine.result.text = "paste it"
        await rig.dictate()
        #expect(rig.inserter.clipboardReads == 1)
        #expect(!rig.inserter.delivered.contains { $0.contains("example.com") })
    }

    @Test func aTakeWithoutAClipboardPhraseNeverReadsTheClipboardAtStart() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.inserter.clipboardReads == 0)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.clipboardReads == 0)
    }

    @Test func theDictionaryComesFromTheVocabularySeam() async {
        let rig = Rig(vocabulary: FakeVocabulary(rules: [DictionaryRule(heard: "mouth type", written: "Mouthtype")]))
        rig.engine.result.text = "send it to mouth type"
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Send it to Mouthtype"])
    }

    @Test func slowCleanupFallsBackToTheRawText() async throws {
        let rig = Rig(textPipeline: TextPipeline(numberFormatter: SlowNumbers()))
        rig.engine.result.text = messy
        await rig.dictate()
        #expect(rig.inserter.delivered == [messy])
        #expect(rig.store.insertion?.cleanup?.outcome == "timeout")
        #expect(rig.store.insertion?.detText == messy)
    }

    @Test func slowCleanupStillDropsTheGuardedTag() async throws {
        let rig = Rig(textPipeline: TextPipeline(numberFormatter: SlowNumbers()))
        rig.engine.result.text = "[MUSIC] ship it"
        await rig.dictate()
        #expect(rig.inserter.delivered == ["ship it"])
        #expect(rig.store.insertion?.cleanup?.outcome == "timeout")
        #expect(rig.store.transcription?.rawText == "[MUSIC] ship it")
        #expect(rig.store.insertion?.detText == "ship it")
    }

    @Test func aSecureFieldDictationThatEndsEmptyIsFinishedThroughTheScrubbingPath() async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        rig.engine.result.text = "um uh"
        await rig.dictate()
        #expect(rig.store.secureFinishes == [.empty])
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func aSecureFieldDictationCancelledAfterTranscribeIsFinishedThroughTheScrubbingPath() async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        rig.engine.error = Boom()
        await rig.dictate()
        #expect(rig.store.secureFinishes == [.failed])
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func aSecureFieldEscapeCancelIsFinishedThroughTheScrubbingPath() async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.store.secureFinishes == [.cancelled])
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func aDictationOfOnlyFillersEndsAsEmpty() async {
        let rig = Rig()
        rig.engine.result.text = "um uh"
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.empty])
        #expect(rig.store.insertion == nil)
        #expect(rig.log.all.last == "pill.hide")
    }

    @Test func aBlankAudioTagEndsAsEmpty() async {
        let rig = Rig()
        rig.engine.result.text = "[BLANK_AUDIO]"
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.empty])
        #expect(rig.store.edits.map(\.stage) == ["filler"])
    }

    @Test func aLeadingStartCueIsDropped() async throws {
        let rig = Rig(audio: capturedWithLeadingCue())
        rig.engine.result = Transcription(
            text: "Tink Send it",
            words: [
                WordTiming(word: "Tink", start: 0.05, end: 0.1, confidence: 0.2),
                WordTiming(word: "Send", start: 0.7, end: 0.9, confidence: 0.95),
                WordTiming(word: "it", start: 0.9, end: 1.0, confidence: 0.95),
            ],
            processingSeconds: 0.2, engineID: "fake"
        )
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Send it"])
        #expect(rig.store.transcription?.rawText == "Tink Send it")
        #expect(rig.store.edits.first?.fromText == "Tink" && rig.store.edits.first?.stage == "filler")
    }

    @Test func undoDeliversTheCleanedText() async {
        let rig = Rig()
        rig.engine.result.text = messy
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.settle()
        await rig.controller.undoCancel()
        #expect(rig.inserter.delivered == [cleaned])
        #expect(rig.store.insertion?.detText == cleaned)
    }

    @Test func theCardShowsTheCleanedText() async {
        let rig = Rig()
        rig.engine.result.text = messy
        rig.inserter.result = DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: false, target: nil, finalText: "")
        await rig.dictate()
        #expect(rig.cards.presented == [.secure(cleaned)])
    }

    @Test func theBarGoesQuietUnderADeliveryCard() async {
        let rig = Rig()
        rig.engine.result.text = messy
        rig.inserter.result = DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: false, target: nil, finalText: "")
        await rig.dictate()
        #expect(lastPill(rig) == "pill.hide")
        #expect(rig.pill.messages.isEmpty)
    }

    @Test func everyCardWithALineToSayTakesTheBarDownWithoutSayingIt() {
        let rig = Rig()
        for card in [DeliveryCard.secure("hello"), .notLanded("hello"), .needsAccessibility("hello")] {
            rig.cards.present(card)
            #expect(card.pillMessage != nil && lastPill(rig) == "pill.hide")
        }
        #expect(rig.pill.messages.isEmpty)
    }

    private func lastPill(_ rig: Rig) -> String? { rig.log.all.last(where: { $0.hasPrefix("pill.") }) }

    @Test func aJobEndingWithNoCardTakesThePillDownUnderAnEarlierCard() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = [""]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.cards.present(.secure("earlier"))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(lastPill(rig) == "pill.hide")
    }

    @Test func aQueuedJobShowsProcessingOverAnEarlierCardsLine() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["First one.", "Second one."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.cards.present(.secure("earlier"))
        #expect(lastPill(rig) == "pill.processing")
        await rig.controller.handle(.pressed(at: keyUp + 1))
        await rig.controller.handle(.released(at: keyUp + 2))
        #expect(lastPill(rig) == "pill.processing")
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
    }

    @Test func dismissingTheCardMidJobLeavesProcessingOnThePill() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.cards.present(.secure("earlier"))
        rig.cards.dismiss()
        #expect(lastPill(rig) == "pill.processing")
        #expect(!rig.log.contains("pill.hide"))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
    }

    @Test func aCardFromAnEarlierJobMidRecordingDoesNotStickTheRecordingPill() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["First one.", "Second one."]
        rig.inserter.result = DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: false, target: nil, finalText: "")
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1))
        #expect(rig.controller.phase == .recording)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        // The card arrived mid-recording, so its line stayed off the recording pill.
        #expect(rig.cards.presented.count == 1 && lastPill(rig) == "pill.recording")
        await rig.controller.handle(.released(at: keyUp + 2))
        await rig.controller.waitForProcessing()
        #expect(rig.controller.phase == .idle)
        #expect(rig.cards.presented == [.secure("First one."), .secure("Second one.")])
        #expect(lastPill(rig) == "pill.hide")
    }

    @Test func aCardWithNoDetailLeavesThePillAlone() async {
        let rig = Rig()
        rig.cards.present(.cancelled())
        #expect(lastPill(rig) == nil)
    }

    @Test func aCardArrivingLeavesATimedMessageToRunOut() async {
        let rig = Rig()
        let pill = makePillController(skin: .classic)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        rig.pill.mirror = pill
        rig.pill.showMessage(PillMessage("Transcription failed", isError: true), duration: 30)
        for card in [DeliveryCard.secure("words"), .pastedUnconfirmed] { rig.cards.present(card) }
        #expect(lastPill(rig) == "pill.message:Transcription failed")
        #expect(pill.state == .message(PillMessage("Transcription failed", isError: true)))
    }

    @Test(arguments: [PillSkinKind.matrix, .minimal])
    func aFoldedCardKeepsAnotherTakesMessageInItsRow(kind: PillSkinKind) async {
        let rig = Rig()
        let pill = makePillController(skin: kind)
        defer { pill.shrinkCard(); pill.hide(); pill.panel.orderOut(nil) }
        rig.pill.mirror = pill
        rig.pill.showMessage(PillMessage("Transcription failed", isError: true), duration: 30)
        let view = DeliveryCardView(frame: .zero)
        #expect(pill.growCard(view: view, face: CGSize(width: 224, height: 100), readout: CardReadout(label: "SAFE", tone: .alert)))
        rig.cards.present(.secure("words"))
        #expect(lastPill(rig) != "pill.hide")
        #expect(pill.state == .message(PillMessage("Transcription failed", isError: true)))
    }

    @Test func aCardStillReplacesTheClickToCancelLine() async {
        let rig = Rig()
        let pill = makePillController(skin: .classic)
        defer { pill.hide(); pill.panel.orderOut(nil) }
        rig.pill.mirror = pill
        pill.showCancellableMessage(PillMessage("Loading model"), duration: 30)
        rig.cards.present(.secure("words"))
        #expect(lastPill(rig) == "pill.hide")
    }

    @Test func aCardRaisedDuringARecordingDoesNotTakeTheRecordingPill() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.cards.present(.limitWarning(stopsAfter: 1200))
        #expect(lastPill(rig) == "pill.recording")
    }
}

@MainActor
private final class FakeCorrections: CorrectionObserving {
    var pastes: [(text: String, id: String, pid: pid_t?)] = []
    var starts = 0
    var notLanded: [String] = []
    func pasteDidNotLand(dictationID: String) { notLanded.append(dictationID) }
    func pasted(_ text: String, dictationID: String, target: FocusSnapshot?) { pastes.append((text, dictationID, target?.pid)) }
    func dictationStarted() { starts += 1 }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct DictationControllerTests {
    @Test func dictationDuringAMeetingLeavesTheRecordingIntact() async throws {
        let rig = Rig()
        let source = FakeMeetingSource()
        let screen = ScreenInterruptionObserver(
            workspaceCenter: rig.workspaceCenter, distributedCenter: NotificationCenter(), state: FakeScreenState())
        let recorder = MeetingRecorder(
            source: source, screen: screen, archive: MeetingRecorder.archive(supportDirectory: TestScratch.folder("overlap")),
            workspaceCenter: rig.workspaceCenter)
        try await recorder.start(consented: true)
        defer { recorder.stop() }
        let block = [Float](repeating: 0.25, count: 8_000)
        source.send(block)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.log.contains("capture.start"))
        source.send(block)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(recorder.state == .recording)
        source.send(block)
        recorder.stop()
        guard case .saved(let url) = recorder.outcome else {
            Issue.record("Meeting was not saved")
            return
        }
        let samples = try AudioArchive.read(contentsOf: url)
        #expect(samples.count == block.count * 3)
        #expect(samples.allSatisfy { abs($0 - 0.25) < 0.001 })
        #expect(recorder.lostSeconds == 0)
    }

    @Test @MainActor func provisionalWordsNeverInsertAndFinalDeliversOnce() async {
        let rig = Rig(previewEnabled: true)
        rig.capture.available = 48_000
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.clock.sleeperCount >= 2 }
        rig.clock.advance(by: 2)
        await rig.until { rig.pill.previews.contains("Provisional words that must not be inserted.") }
        #expect(rig.pill.previews.contains("Provisional words that must not be inserted."))
        #expect(rig.inserter.delivered.isEmpty)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.pill.previews.last == "")
    }

    @Test @MainActor func canceledPreviewNeverDeliversAndDefaultOffDoesNoInference() async {
        for enabled in [false, true] {
            let rig = Rig(previewEnabled: enabled)
            rig.capture.available = 48_000
            await rig.controller.handle(.pressed(at: keyDown))
            if enabled { await rig.until { rig.clock.sleeperCount >= 2 } } else { for _ in 0..<100 { await Task.yield() } }
            rig.clock.advance(by: 2)
            if enabled { await rig.until { rig.engine.previewCalls == 1 } } else { for _ in 0..<100 { await Task.yield() } }
            #expect(rig.engine.previewCalls == (enabled ? 1 : 0))
            await rig.controller.handle(.cancelled(reason: .escape))
            await rig.settle()
            #expect(rig.inserter.delivered.isEmpty)
            #expect(rig.pill.previews.last == "")
        }
    }

    @Test func recordingWaitsWhileSavedAudioIsBeingRecovered() async {
        let rig = Rig()
        rig.controller.canStartRecording = { false }
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(!rig.log.contains("capture.start"))
        #expect(rig.controller.phase == .idle)
    }

    @Test func repeatedReleaseOnlyPlaysOneStopAndDeliversOnce() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.handle(.released(at: keyUp + 1))
        await rig.controller.waitForProcessing()
        await rig.controller.handle(.released(at: keyUp + 2))
        #expect(rig.log.all.filter { $0 == "sound.stop" }.count == 1)
        #expect(rig.inserter.delivered.count == 1)
    }

    @Test func aPastedDictationIsHandedToTheCorrectionWatcherAndANewOneStopsIt() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 42), finalText: " Hello world."
        )
        await rig.dictate()
        #expect(corrections.starts == 1)
        #expect(corrections.pastes.count == 1 && corrections.pastes.first?.text == " Hello world." && corrections.pastes.first?.pid == 42)
        #expect(corrections.pastes.first?.id.isEmpty == false)
    }

    /// After a formatted paste the field holds the words without their symbols, so that is what is watched for edits.
    @Test func aFormattedPasteIsWatchedAsTheFieldHoldsIt() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 42), finalText: "**Hello** world.",
            fieldText: "Hello world.")
        await rig.dictate()
        #expect(corrections.pastes.map(\.text) == ["Hello world."])
    }

    /// A field that drew a numbered list holds no numbers, so it isn't watched. A bulleted one is.
    @Test func aPasteWithANumberedListIsNotWatched() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 42), finalText: "1. jon\n2. sam",
            fieldText: "1. jon\n2. sam", fieldMayDropNumbers: true)
        await rig.dictate()
        #expect(corrections.pastes.isEmpty && corrections.starts == 1)
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 42), finalText: "- jon\n- sam",
            fieldText: "• jon\n• sam")
        await rig.dictate()
        #expect(corrections.pastes.map(\.text) == ["• jon\n• sam"])
    }

    @Test func nothingIsWatchedWhenTheTextDidNotLandInAField() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = DeliveryResult(method: .clipboardOnly, outcome: .unknown, focusMoved: false, target: nil, finalText: "x")
        await rig.dictate()
        rig.inserter.result = DeliveryResult(method: .paste, outcome: .failed("no"), focusMoved: false, target: nil, finalText: "x")
        await rig.dictate()
        #expect(corrections.pastes.isEmpty && corrections.starts == 2)
    }

    // MARK: Pause history

    private func pausedResult() -> DeliveryResult {
        DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false,
            target: FocusSnapshot(pid: 42, bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Secret plans"),
            finalText: "Hello world.")
    }

    @Test func aTakeMadeWhilePausedKeepsItsCountsAndNothingItSaid() async throws {
        let rig = Rig(partials: true, historyPaused: true)
        rig.inserter.focus = FocusSnapshot(pid: 7, bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Secret plans", role: "AXTextArea")
        rig.inserter.result = pausedResult()
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(!rig.log.contains("archive.write") && !rig.log.all.contains { $0.hasPrefix("archive.partial") })
        #expect(rig.store.capture?.audioPath == nil && rig.store.capture?.audioExpiresAt == nil)
        #expect(rig.store.capture?.audioMs != nil)
        let transcription = try #require(rig.store.transcription)
        #expect(!transcription.keepsText && transcription.rawText.isEmpty == false)
        let insertion = try #require(rig.store.insertion)
        #expect(!insertion.keepsText && insertion.finalText == "Hello world.")
        #expect(rig.store.start?.target.windowTitle == nil && rig.store.start?.target.urlDomain == nil)
        #expect(rig.store.start?.target.appName == "Notes")
        #expect(insertion.target?.windowTitle == nil && insertion.target?.appName == "Notes")
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func aTakeMadeWhilePausedIsNotWatchedForCorrections() async {
        let rig = Rig(historyPaused: true)
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = pausedResult()
        await rig.dictate()
        #expect(corrections.pastes.isEmpty && corrections.starts == 1)
    }

    @Test func aPausedTakeNeverHoldsUpQuitForAudioItDoesNotKeep() async {
        let log = CallLog()
        let archive = RetryArchive()
        archive.setFailing(true)
        let pipeline = DictationPipeline(store: nil, archive: archive, engine: FakeEngine(log: log), clock: FakeClock(start: keyUp))
        var session = DictationSession(id: "t", startedAt: Date(), keyDownAt: keyDown)
        #expect(await pipeline.preserveForTermination(capturedTone(), session: session, keyUpMs: 100) == false)
        session.historyPaused = true
        let attempts = archive.attempts
        #expect(await pipeline.preserveForTermination(capturedTone(), session: session, keyUpMs: 100))
        #expect(archive.attempts == attempts)
    }

    @Test func aTakeNotPausedStillKeepsItsTextAudioAndPageDetails() async throws {
        let rig = Rig(partials: true)
        rig.inserter.focus = FocusSnapshot(pid: 7, bundleID: "com.apple.Notes", appName: "Notes", windowTitle: "Secret plans", role: "AXTextArea")
        rig.inserter.result = pausedResult()
        await rig.dictate()
        #expect(rig.log.contains("archive.write"))
        #expect(rig.store.capture?.audioPath != nil)
        #expect(rig.store.transcription?.keepsText == true && rig.store.insertion?.keepsText == true)
        #expect(rig.store.start?.target.windowTitle == "Secret plans")
        #expect(rig.store.insertion?.target?.windowTitle == "Secret plans")
    }

    @Test func happyPathRunsTheCollaboratorsInOrder() async throws {
        let rig = Rig()
        await rig.dictate()

        #expect(
            rig.log.all == [
                "card.dismiss", "inserter.application", "capture.start", "sound.start", "pill.recording", "inserter.snapshot", "store.begin",
                "pill.processing", "inserter.identity", "capture.stop", "sound.stop",
                "archive.write", "store.recordCapture", "engine.transcribe", "store.recordTranscription",
                "inserter.snapshot", "inserter.deliver", "store.recordInsertion", "pill.hide",
            ])
        #expect(rig.controller.phase == .idle)
        #expect(rig.finishedAttempts.count == 1)
        #expect(rig.capture.keyDownAtNanos == keyDown)
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.startFocusSeen?.bundleID == "com.apple.Notes")
    }

    @Test func happyPathWritesTheRightValues() async throws {
        let rig = Rig()
        await rig.dictate()

        let start = try #require(rig.store.start)
        #expect(start.mode == .hold && start.trigger == .fn)
        #expect(start.target.bundleID == "com.apple.Notes" && start.target.appName == "Notes" && start.target.fieldRole == "AXTextArea")
        #expect(start.startedAt == FakeClock.wall)
        #expect(start.osVersion?.isEmpty == false)

        let capture = try #require(rig.store.capture)
        #expect(capture.keyUpMs == 2_000)
        #expect(capture.captureStartMs == 12 && capture.firstSampleMs == 30 && capture.firstNonzeroMs == 45)
        #expect(capture.audioMs == 2_000 && capture.sampleRateHz == 16_000)
        #expect(capture.inputDeviceName == "Test Mic" && capture.inputTransport == "built-in")
        #expect(capture.audioPath?.hasSuffix("\(start.id).wav") == true)
        #expect(capture.audioExpiresAt == FakeClock.wall.addingTimeInterval(90 * 24 * 3600))
        #expect((capture.voicedMs ?? 0) > 500)
        #expect(capture.peakDb != nil && capture.rmsDb != nil && capture.noiseFloorDb != nil)

        let transcription = try #require(rig.store.transcription)
        #expect(transcription.rawText == "Hello world.")
        let asrDone = try #require(transcription.asrDoneMs)
        let insertDone = try #require(rig.store.insertion?.insertDoneMs)
        #expect(asrDone > 2_000 && insertDone > asrDone)

        let insertion = try #require(rig.store.insertion)
        #expect(insertion.finalText == "Hello world.")
        #expect(insertion.method == "paste" && insertion.outcome == "unknown" && insertion.focusMoved == false)
        #expect(rig.store.finishes.isEmpty)
    }

    @Test(arguments: [AudioRetentionAge.days14, .noAgeLimit])
    func selectedAudioRetentionChangesOnlyNewAudioExpiration(age: AudioRetentionAge) async throws {
        let policy = AudioRetentionPolicy(age: age)
        let rig = Rig(audioRetention: policy)
        await rig.dictate()
        let capture = try #require(rig.store.capture)
        #expect(capture.audioExpiresAt == policy.expiration(from: FakeClock.wall))
        #expect(capture.audioPath != nil)
        #expect(rig.store.transcription?.rawText == "Hello world.")
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func wordTimingsAreShiftedByTheHeadTrim() async throws {
        let rig = Rig()
        await rig.dictate()

        // 0.5 s of leading silence minus the 0.25 s margin leaves 250 ms cut from the head.
        let record = try #require(rig.store.transcription)
        let words = record.transcription.words
        #expect(words.count == 2)
        #expect(abs(words[0].start - 0.35) < 0.001 && abs(words[0].end - 0.65) < 0.001)
        #expect(abs(words[1].start - 0.75) < 0.001 && abs(words[1].end - 1.15) < 0.001)
        #expect(record.speechOnsetMs == 380)
        // The engine got the trimmed audio, not the whole capture.
        #expect((rig.engine.samplesSeen.first ?? 0) < 32_000)
    }

    @Test func shortTapDiscardsQuietly() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.discarded(reason: .tooShort))

        #expect(rig.log.contains("capture.cancel"))
        #expect(rig.store.finishes.map(\.0) == [.tooShort])
        #expect(rig.log.all.last == "pill.hide")
        #expect(!rig.log.contains("sound.stop") && !rig.log.contains("sound.error"))
        #expect(rig.pill.messages.isEmpty)
        #expect(rig.controller.phase == .idle)
        #expect(rig.finishedAttempts.count == 1)
    }

    @Test func escapeCancelsKeepsTheAudioAndOffersUndo() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))

        // Stopped, not cancelled: the audio stays in memory for Undo.
        #expect(rig.log.contains("capture.stop") && !rig.log.contains("capture.cancel"))
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
        #expect(rig.cards.presented.map(\.kind) == [.cancelled])
        let card = rig.cards.presented.first
        #expect(card?.header == "Cancelled" && card?.transcript == nil)
        #expect(card?.actions == [.undo] && card?.countdown == 5)
        #expect(rig.pill.messages.isEmpty && rig.log.contains("pill.hide"))
        #expect(!rig.log.contains("engine.transcribe") && !rig.log.contains("archive.write"))
        #expect(rig.controller.phase == .idle)
    }

    @Test func updaterGatePreservesUndoAudioUntilWorkCanResume() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        let gate = Rig.Counter()
        rig.controller.canStartRecording = { gate.count == 1 }
        await rig.controller.undoCancel()
        #expect(!rig.log.contains("engine.transcribe") && rig.inserter.delivered.isEmpty)
        gate.count = 1
        await rig.controller.undoCancel()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func undoWithinTheWindowTranscribesDeliversAndFixesTheRow() async throws {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.until { rig.clock.sleeperCount == 1 }
        #expect(rig.clock.sleeperCount == 1)

        rig.clock.advance(by: 4.9)
        await rig.settle()
        await rig.controller.undoCancel()

        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.store.reopens == 1)
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
        #expect(rig.store.insertion?.finalText == "Hello world.")
        let tail = Array(rig.log.all.drop { $0 != "store.reopen" })
        #expect(
            tail == [
                "store.reopen", "pill.processing", "archive.write", "store.recordCapture", "engine.transcribe",
                "store.recordTranscription", "inserter.deliver", "store.recordInsertion", "pill.hide",
            ])
        #expect(rig.controller.phase == .idle && rig.clock.sleeperCount == 0)

        // The expiry timer is gone: running the clock out dismisses nothing more.
        let dismissals = rig.log.all.filter { $0 == "card.dismiss" }.count
        rig.clock.advance(by: 10)
        await rig.settle()
        #expect(rig.log.all.filter { $0 == "card.dismiss" }.count == dismissals)
    }

    @Test func undoWorksWhileAnEarlierDictationIsStillProcessing() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["First one.", "Second one."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1))
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.controller.phase == .processing)

        let undo = Task { await rig.controller.undoCancel() }
        await rig.until { rig.store.reopens == 1 }
        // Queued behind the first take: reopened and archived already, but nothing delivered yet.
        #expect(rig.inserter.delivered.isEmpty && rig.store.reopens == 1)

        rig.engine.releaseHeld()
        await undo.value
        await rig.controller.waitForProcessing()
        #expect(rig.store.reopens == 1)
        #expect(rig.inserter.delivered == ["First one.", "Second one."])
    }

    @Test func quitBehindALongTakeFindsAnUndoneTakeAlreadySaved() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["First one.", "Second one."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1))
        await rig.controller.handle(.cancelled(reason: .escape))
        let undo = Task { await rig.controller.undoCancel() }
        await rig.until { rig.store.reopens == 1 }

        // The first take is still held. Quit must not wait on it to see the second take's audio saved.
        #expect(await rig.controller.prepareForTermination())
        #expect(rig.store.reopens == 1)

        rig.engine.releaseHeld()
        await undo.value
        await rig.controller.waitForProcessing()
    }

    @Test func undoDeliversToACardWhenThePasteCannotLand() async {
        let rig = Rig()
        rig.inserter.result = DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: true, target: nil, finalText: "")
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.controller.undoCancel()
        #expect(rig.cards.presented.map(\.kind) == [.cancelled, .secure])
    }

    @Test func theWindowLapsingDiscardsTheAudio() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 5)
        await rig.until { rig.log.all.last == "card.dismiss" }

        #expect(rig.log.all.last == "card.dismiss")
        await rig.controller.undoCancel()
        #expect(!rig.log.contains("engine.transcribe") && rig.store.reopens == 0)
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test func aNewPressDismissesTheCardAndDiscardsTheAudio() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.settle()
        await rig.controller.handle(.pressed(at: keyDown + 1_000_000_000))
        #expect(rig.log.contains("card.dismiss"))
        #expect(rig.clock.sleeperCount == 0)

        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        await rig.controller.undoCancel()
        #expect(rig.log.all.filter { $0 == "engine.transcribe" }.count == 1)
        #expect(rig.store.reopens == 0)
    }

    @Test func dismissingTheCancelledCardDiscardsTheAudio() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.cards.onDismissed?(.cancelled())
        await rig.settle()
        #expect(rig.clock.sleeperCount == 0)
        await rig.controller.undoCancel()
        #expect(!rig.log.contains("engine.transcribe"))
    }

    @Test func aStoppedCaptureThatErrorsFallsBackToAPlainCancel() async {
        let rig = Rig()
        rig.capture.stopError = CaptureError.notRecording
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.log.contains("capture.cancel"))
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.pill.messages == [PillMessage("Cancelled")])
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func pressWhileTheEngineLoadsRecordsAndDeliversOnceItIsReady() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .recording)
        #expect(rig.log.contains("capture.start"))

        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        #expect(rig.pill.messages == [DictationController.engineLoadingMessage])
        #expect(rig.inserter.delivered.isEmpty)
        #expect(!rig.log.contains("engine.transcribe"))

        rig.engine.readiness = .ready
        rig.clock.advance(by: 0.1)
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.store.insertion != nil)
        // Paste Last learns which take it holds, so deleting another one leaves it alone.
        #expect(rig.inserter.notedTakes.map(\.text) == ["Hello world."])
        #expect(rig.inserter.notedTakes.first?.id == rig.store.start?.id)
    }

    @Test func aTakeRecordedDuringALoadThatFailsEndsAsASavedRecording() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }

        rig.engine.readiness = .failed
        rig.clock.advance(by: 0.1)
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(!rig.log.contains("engine.transcribe"))
        #expect(rig.store.finishes.map(\.0) == [.failed])
        let last = rig.pill.messages.last
        #expect(last?.headline == "Speech model unavailable")
        #expect(last?.detail?.hasPrefix("Audio saved") == true)
    }

    @Test func aPressWhileTheEngineLoadsWithHistoryPausedIsRefusedInsteadOfRecordingAudioThatCouldBeLost() async {
        let rig = Rig(historyPaused: true)
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .idle)
        #expect(!rig.log.contains("capture.start"))
        #expect(rig.pill.messages == [DictationController.engineLoadingPausedMessage])
        #expect(rig.store.finishes.isEmpty)

        // Once the model is up the same press records and delivers as usual.
        rig.engine.readiness = .ready
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aPausedTakeWaitsForTheLoadOfItsOwnEngineThatStartedMidRecording() async {
        let rig = Rig(historyPaused: true)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .recording)
        // The selection starts loading the take's own engine during the take.
        rig.engine.readiness = .loading
        rig.engine.preparedOverride = false
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        #expect(rig.inserter.delivered.isEmpty)

        rig.engine.readiness = .ready
        rig.engine.preparedOverride = nil
        rig.clock.advance(by: 0.1)
        await rig.controller.waitForProcessing()
        #expect(rig.engine.ensurePreparedCalls == 0)
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aPausedTakeWhoseEngineNeverFinishesLoadingEndsWithTryAgainAtTheDeadline() async {
        let rig = Rig(historyPaused: true, hostFollowsSleepClock: true)
        rig.controller.engineLoadWait = 0.2
        await rig.controller.handle(.pressed(at: keyDown))
        rig.engine.readiness = .loading
        rig.engine.preparedOverride = false
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        // Advance the host deadline and its sleep together, independently of recording clock reads.
        for _ in 0..<10 where rig.controller.phase == .processing {
            rig.clock.advance(by: 0.1)
            for _ in 0..<20 { await Task.yield() }
        }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.engine.ensurePreparedCalls == 0)
        #expect(rig.pill.messages.last?.headline == "Speech model still loading")
        #expect(rig.pill.messages.last?.detail == "Try again")
    }

    @Test func aPausedTakeWaitingForItsEnginesLoadCanBeCancelled() async {
        let rig = Rig(historyPaused: true)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.engine.readiness = .loading
        rig.engine.preparedOverride = false
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.controller.cancelProcessing()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.controller.phase == .idle)
        #expect(rig.clock.sleeperCount == 0)
    }

    @Test func aPausedTakeWhoseLanguageChangedMidRecordingNeverStartsASecondEngineLoad() async {
        let rig = Rig(historyPaused: true)
        await rig.controller.handle(.pressed(at: keyDown))
        // The selection moved to another engine and the take's own engine was released.
        rig.engine.readiness = .loading
        rig.engine.preparedOverride = false
        rig.engine.selectionLoadsOverride = false
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.engine.ensurePreparedCalls == 0)
        #expect(!rig.log.contains("engine.transcribe"))
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.clock.sleeperCount == 0)
        #expect(rig.pill.messages.last?.headline == "Speech model unavailable")
        #expect(rig.pill.messages.last?.detail == "Try again")
    }

    @Test func aPausedTakeWhoseOwnEngineIsStillLoadedReadsOnItWhileANewSelectionLoads() async {
        let rig = Rig(historyPaused: true)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.engine.readiness = .loading
        rig.engine.preparedOverride = true
        rig.engine.selectionLoadsOverride = false
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.engine.ensurePreparedCalls == 0)
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aTakeStillWaitingPastTheCapIsKeptAsASavedRecording() async {
        let rig = Rig(hostFollowsSleepClock: true)
        rig.controller.engineLoadWait = 0.2
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        // Advance the host deadline and its sleep together, independently of recording clock reads.
        for _ in 0..<10 where rig.controller.phase == .processing {
            rig.clock.advance(by: 0.1)
            for _ in 0..<20 { await Task.yield() }
        }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.failed])
        let last = rig.pill.messages.last
        #expect(last?.headline == "Speech model still loading")
        #expect(last?.detail?.hasPrefix("Audio saved") == true)
    }

    @Test func aTakeWaitingForTheModelCanBeCancelled() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.controller.cancelProcessing()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func aTakeHeldForTheModelIsNotTypedIntoAFieldTheUserMovedTo() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.chat", appName: "Chat", role: "AXTextArea")

        rig.engine.readiness = .ready
        rig.clock.advance(by: 0.1)
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.map(\.kind) == [.pasteFailed])
        #expect(rig.store.insertion?.focusMoved == true)
        // Paste Last must offer this take, not the one before it.
        #expect(rig.inserter.remembered == ["Hello world."])
    }

    @Test func aTakeHeldForTheModelStillTypesWhereItWasMeantToGo() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.engine.readiness = .ready
        rig.clock.advance(by: 0.1)
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aTakeWhoseModelIsReadyBeforeItReachesTheWaitIsStillNotTypedIntoAFieldTheUserMovedTo() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        // The model finishes and the user moves on before the job gets to look at the engine, so it never waits.
        rig.engine.readiness = .ready
        rig.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.chat", appName: "Chat", role: "AXTextArea")
        await rig.controller.waitForProcessing()
        #expect(rig.clock.sleeperCount == 0)
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.map(\.kind) == [.pasteFailed])
        #expect(rig.inserter.remembered == ["Hello world."])
    }

    @Test func aTakeDelayedByTheCleanupModelReloadIsNotTypedIntoAFieldTheUserMovedTo() async {
        var settings = CleanupSettings()
        settings.level = .medium
        let smart = GatedSmart()
        let rig = Rig(settings: settings, smart: smart)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { smart.waiting }
        rig.inserter.focus = FocusSnapshot(pid: 9, bundleID: "org.example.chat", appName: "Chat", role: "AXTextArea")
        smart.gate.open()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.map(\.kind) == [.pasteFailed])
        #expect(rig.store.insertion?.focusMoved == true)
        #expect(rig.inserter.remembered == ["Hello world."])
    }

    @Test func aTakeDelayedByTheCleanupModelReloadStillTypesWhereItWasMeantToGo() async {
        var settings = CleanupSettings()
        settings.level = .medium
        let smart = GatedSmart()
        let rig = Rig(settings: settings, smart: smart)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { smart.waiting }
        smart.gate.open()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.cards.presented.isEmpty)
    }

    @Test func theLoadingLineIsACancellablePill() async {
        let rig = Rig()
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        #expect(rig.pill.cancellableMessages == [DictationController.engineLoadingMessage])
        rig.controller.cancelProcessing()
        await rig.controller.waitForProcessing()
    }

    @Test func aLateTakeCountsTheTimeItSpentQueuedBehindAnEarlierOne() async {
        let rig = Rig()
        rig.controller.engineLoadWait = 0.5
        rig.engine.readiness = .loading
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.clock.sleeperCount == 1 }
        // The model comes up after the deadline, with the poll not yet having seen it.
        for _ in 0..<8 { _ = rig.clock.nowNanos() }
        rig.engine.readiness = .ready
        rig.clock.advance(by: 0.1)
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.failed])
    }

    @Test func aTakeRecordedInAnExplicitLanguageKeepsItOnItsRow() async {
        let rig = Rig(languageRequest: { .explicit(.english) })
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.store.capture?.language == DictationLanguage.english.code)
    }

    @Test func aFailedEngineStillRefusesThePress() async {
        let rig = Rig()
        rig.engine.readiness = .failed
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.log.all == ["pill.message:Speech model unavailable"])
        #expect(rig.controller.phase == .idle)
    }

    @Test func recordingStartPreparesTheSendTargetOnceWithTheStartFocus() async {
        let rig = Rig()
        rig.inserter.focus = FocusSnapshot(pid: 4242, bundleID: "com.anthropic.claudefordesktop", appName: "Claude", role: "AXTextArea")
        await rig.controller.handle(.pressed(at: keyDown))

        #expect(rig.controller.phase == .recording)
        #expect(rig.preparedTargets.focuses.count == 1)
        #expect(rig.preparedTargets.focuses.first?.pid == 4242)
        #expect(rig.preparedTargets.focuses.first?.bundleID == "com.anthropic.claudefordesktop")
    }

    @Test func aListedTakeAwaitsReadinessBeforeDeliver() async throws {
        let rig = Rig(listedElectron: true)
        await rig.dictate()
        let probe = try #require(rig.log.index(of: "readiness.probe"))
        let deliver = try #require(rig.log.index(of: "inserter.deliver"))
        #expect(probe < deliver)
    }

    @Test func anUnlistedTakeDoesNotWait() async {
        let rig = Rig()
        await rig.dictate()
        #expect(!rig.log.contains("readiness.probe"))
        #expect(rig.log.contains("inserter.deliver"))
    }

    @Test func quitStartingDuringTheReadinessWaitStopsTheTakeBeforeDeliver() async {
        let gate = DispatchSemaphore(value: 0)
        let rig = Rig(listedElectron: true, readinessGate: gate)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("readiness.probe") }
        #expect(rig.log.contains("readiness.probe"))
        let quit = Task { @MainActor in await rig.controller.prepareForTermination() }
        await rig.settle()
        gate.signal()
        await rig.controller.waitForProcessing()
        _ = await quit.value
        #expect(!rig.log.contains("inserter.deliver"))
    }

    @Test func aCancelledTakeDoesNotWait() async {
        let rig = Rig(listedElectron: true)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.controller.waitForProcessing()
        #expect(!rig.log.contains("readiness.probe"))
        #expect(!rig.log.contains("inserter.deliver"))
    }

    @Test func aTakeThatFailsToStartDoesNotPrepareTheSendTarget() async {
        let rig = Rig()
        rig.capture.startError = CaptureError.microphoneDenied
        await rig.controller.handle(.pressed(at: keyDown))

        #expect(rig.preparedTargets.focuses.isEmpty)
    }

    @Test func aStartRefusedBecauseTheMicrophoneIsHeldShowsBusyAndWritesNoRow() async {
        let rig = Rig()
        rig.capture.startError = CaptureError.busy(.selfTest)
        await rig.controller.handle(.pressed(at: keyDown))

        #expect(rig.log.contains("capture.start"))
        #expect(rig.pill.messages == [DictationController.busyMessage])
        // No row is opened or finished, and nothing reaches the holder's recording.
        #expect(rig.store.start == nil && rig.store.finishes.isEmpty)
        #expect(!rig.log.all.contains { $0.hasPrefix("store.") })
        #expect(!rig.log.contains("capture.cancel") && !rig.log.contains("sound.error") && !rig.log.contains("pill.recording"))
        #expect(rig.preparedTargets.focuses.isEmpty && rig.inserter.delivered.isEmpty)
        #expect(rig.controller.phase == .idle && !rig.controller.isStartReserved)

        // The next press records as usual once the microphone is free.
        rig.capture.startError = nil
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .recording && rig.log.contains("pill.recording"))
    }

    @Test(arguments: [CaptureError.microphoneDenied, .microphonePending])
    func unpreparedCaptureReportsItsActualPermissionFailure(error: CaptureError) async {
        let rig = Rig()
        rig.capture.isPrepared = false
        rig.capture.startError = error
        await rig.controller.handle(.pressed(at: keyDown))

        #expect(rig.log.contains("capture.start") && rig.log.contains("capture.cancel"))
        #expect(rig.pill.messages == [PillMessage("Microphone access needed", detail: "Allow it in System Settings", isError: true)])
        #expect(!rig.log.contains("pill.recording") && !rig.log.contains("engine.transcribe"))
        #expect(rig.inserter.delivered.isEmpty && rig.cards.presented.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.controller.phase == .idle && rig.finishedAttempts.count == 1)
    }

    @Test(arguments: [CaptureError.noInputDevice, .invalidInputFormat(sampleRate: 0, channels: 0)])
    func unpreparedCaptureRetriesTheDeviceOnEachExplicitPress(error: CaptureError) async {
        let rig = Rig()
        rig.capture.isPrepared = false
        rig.capture.startError = error
        await rig.controller.handle(.pressed(at: keyDown))

        #expect(rig.pill.messages == [PillMessage("No microphone found", detail: "Connect one and try again", isError: true)])
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.inserter.delivered.isEmpty && !rig.log.contains("engine.transcribe"))
        #expect(rig.controller.phase == .idle)

        rig.capture.startError = nil
        await rig.settle()
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
        #expect(rig.inserter.delivered.isEmpty)
        await rig.dictate()

        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 2)
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.controller.phase == .idle)
    }

    @Test(arguments: [true, false])
    func unpreparedCapturePreservesQueuedReleaseOrCancel(cancel: Bool) async {
        let rig = Rig()
        rig.capture.isPrepared = false
        let starts = Rig.Counter()
        rig.capture.duringStart = {
            starts.count += 1
            await rig.settle()
            #expect(!rig.log.contains("capture.stop") && !rig.log.contains("capture.cancel"))
        }
        let (events, sink) = AsyncStream.makeStream(of: HotkeyEvent.self)
        sink.yield(.pressed(at: keyDown))
        sink.yield(cancel ? .cancelled(reason: .escape) : .released(at: keyUp))
        sink.finish()
        await rig.controller.consume(events)
        await rig.controller.waitForProcessing()
        await rig.settle()

        #expect(starts.count == 1)
        #expect(rig.store.finishes.map(\.0) == (cancel ? [.cancelled] : []))
        #expect(rig.inserter.delivered == (cancel ? [] : ["Hello world."]))
        #expect(rig.log.contains("engine.transcribe") == !cancel)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        #expect(rig.controller.phase == .idle && rig.finishedAttempts.count == 1)
        rig.clock.advance(by: 10)
        await rig.settle()
        #expect(rig.clock.sleeperCount == 0)
        #expect(rig.inserter.delivered == (cancel ? [] : ["Hello world."]))
    }

    @Test func releaseRequestedBeforeInferenceWaitsForHeldEntry() async throws {
        let rig = Rig()
        rig.engine.holds = 1
        var released = false
        var releaseTask: Task<Void, Never>?
        await withCheckedContinuation { started in
            releaseTask = Task { @MainActor in
                started.resume()
                await rig.engine.waitForHeld()
                rig.engine.releaseHeld()
                released = true
            }
        }
        try #require(!released)

        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await releaseTask?.value
        await rig.controller.waitForProcessing()
        #expect(released)
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .idle)
        #expect(rig.finishedAttempts.count == 1)
        #expect(rig.log.all.filter { $0 == "engine.transcribe" }.count == 1)
    }

    @Test func pressWhileProcessingStartsRecordingAndWaitsItsTurn() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["First one.", "Second one."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(rig.controller.phase == .processing)
        #expect(rig.log.contains("engine.transcribe") && rig.inserter.delivered.isEmpty)

        await rig.controller.handle(.pressed(at: keyUp + 1))
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 2)
        #expect(rig.controller.phase == .recording)
        #expect(rig.pill.messages.isEmpty)
        #expect(rig.log.all.last(where: { $0.hasPrefix("pill.") }) == "pill.recording")

        // The first finishes while the second is still being spoken: the pill and phase stay with the recording.
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["First one."])
        #expect(rig.controller.phase == .recording)
        #expect(rig.log.all.last(where: { $0.hasPrefix("pill.") }) == "pill.recording")

        await rig.controller.handle(.released(at: keyUp + 2))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["First one.", "Second one."])
        #expect(rig.controller.phase == .idle)
        #expect(rig.finishedAttempts.count == 2)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 2)
    }

    @Test func aQueuedRecordingIsOnDiskBeforeTheEarlierOnesFinish() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["One.", "Two.", "Three."]
        for index in 0..<3 {
            await rig.controller.handle(.pressed(at: keyDown + UInt64(index) * 10))
            await rig.controller.handle(.released(at: keyUp + UInt64(index) * 10))
            if index == 0 { await rig.engine.waitForHeld() }
        }
        // All three are captured and archived while the first still sits in the engine.
        await rig.until { rig.log.all.filter { $0 == "archive.write" }.count == 3 }
        #expect(rig.log.all.filter { $0 == "archive.write" }.count == 3)
        #expect(rig.log.all.filter { $0 == "engine.transcribe" }.count == 1)
        #expect(rig.inserter.delivered.isEmpty && rig.controller.phase == .processing)

        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["One.", "Two.", "Three."])
        #expect(rig.store.finishes.isEmpty)
        #expect(rig.controller.phase == .idle && rig.finishedAttempts.count == 3)
        let log = rig.log.all
        let delivers = log.indices.filter { log[$0] == "inserter.deliver" }
        let transcribes = log.indices.filter { log[$0] == "engine.transcribe" }
        #expect(delivers.count == 3 && transcribes.count == 3)
        #expect(delivers[0] < transcribes[1] && delivers[1] < transcribes[2])
    }

    @Test func aFailureInAQueuedDictationLeavesTheNewRecordingAlone() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.error = Boom()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.controller.phase == .recording)
        #expect(!rig.log.contains("capture.cancel") && rig.pill.messages.isEmpty)
        #expect(rig.log.contains("sound.error"))
    }

    @Test func eventsOutOfOrderAreIgnored() async {
        let rig = Rig()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.handle(.discarded(reason: .tooShort))
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.log.all.isEmpty)

        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.pressed(at: keyDown + 1))
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
        #expect(rig.controller.phase == .recording)
    }

    @Test func captureErrorEndsFailedAndReturnsToIdle() async {
        let rig = Rig()
        rig.capture.startError = CaptureError.noInputDevice
        await rig.controller.handle(.pressed(at: keyDown))

        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.store.finishes.first?.1?.isEmpty == false)
        #expect(rig.pill.messages == [PillMessage("No microphone found", detail: "Connect one and try again", isError: true)])
        #expect(rig.log.contains("sound.error") && !rig.log.contains("pill.recording"))
        #expect(rig.controller.phase == .idle)
        #expect(rig.finishedAttempts.count == 1)

        rig.capture.startError = nil
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func captureStopErrorEndsFailed() async {
        let rig = Rig()
        rig.capture.stopError = CaptureError.routeChanged
        await rig.dictate()
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.pill.messages == [PillMessage("Microphone changed", detail: "Try again", isError: true)])
        #expect(rig.controller.phase == .idle)
    }

    @Test func engineErrorEndsFailedAndReturnsToIdle() async {
        let rig = Rig()
        rig.engine.error = Boom()
        await rig.dictate()

        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.pill.messages == [Self.audioSavedMessage])
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.controller.phase == .idle)

        rig.engine.error = nil
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    private static let audioSavedMessage = PillMessage(
        "Transcription failed", detail: "Audio saved. Recover it from Saved Recordings", isError: true)

    @Test func aFailureWithNoArchivedAudioStillSaysTryAgain() async {
        let archive = RetryArchive()
        archive.setFailing(true)
        let rig = Rig(archive: archive)
        rig.engine.error = Boom()
        await rig.dictate()
        #expect(rig.pill.messages == [PillMessage("Transcription failed", detail: "Try again", isError: true)])
    }

    private static let audioKeptMessage = PillMessage("Transcription failed", detail: "Audio saved on this Mac", isError: true)

    @Test func aFailureWhoseRowNeverOpenedDoesNotPointAtTheMenu() async {
        let rig = Rig()
        rig.store.failing = ["begin"]
        rig.engine.error = Boom()
        await rig.dictate()
        #expect(rig.pill.messages == [Self.audioKeptMessage])
    }

    @Test func aFailureInASecureFieldDoesNotPointAtTheMenu() async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        rig.engine.error = Boom()
        await rig.dictate()
        // Its audio is gone, so the pill doesn't say it was saved.
        #expect(rig.pill.messages == [PillMessage("Transcription failed", detail: "Try again", isError: true)])
    }

    @Test func aQueuedFailureWithArchivedAudioPointsAtSavedRecordings() async {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.error = Boom()
        for index in 0..<2 {
            await rig.controller.handle(.pressed(at: keyDown + UInt64(index) * 10))
            await rig.controller.handle(.released(at: keyUp + UInt64(index) * 10))
            if index == 0 { await rig.engine.waitForHeld() }
        }
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.store.finishes.map(\.0) == [.failed, .failed])
        #expect(rig.pill.messages == [Self.audioSavedMessage, Self.audioSavedMessage])
        #expect(!rig.pill.messages.contains(PillMessage("Transcription failed", detail: "Try again", isError: true)))
    }

    @Test func storeFailureNeverStopsDelivery() async {
        let rig = Rig()
        rig.store.failing = ["begin", "recordCapture", "recordTranscription", "recordInsertion"]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.log.contains("pill.hide"))
        #expect(rig.controller.phase == .idle)
        // The row never opened, so only the failed begin was attempted.
        #expect(rig.log.all.filter { $0.hasPrefix("store.") } == ["store.begin"])
    }

    @Test func aFailingWriteMidwayStillDelivers() async {
        let rig = Rig()
        rig.store.failing = ["recordCapture", "recordTranscription"]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.store.insertion?.finalText == "Hello world.")
    }

    @Test func noStoreStillDictates() async {
        let rig = Rig(withStore: false)
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(!rig.log.all.contains { $0.hasPrefix("store.") })
    }

    @Test func emptyTranscriptionFinishesEmptyWithoutPasting() async throws {
        let rig = Rig()
        rig.engine.result = Transcription(text: "", processingSeconds: 0.1, engineID: "fake")
        await rig.dictate()

        #expect(rig.store.finishes.map(\.0) == [.empty])
        #expect(rig.store.transcription?.rawText == "")
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.log.all.last == "pill.hide")
        #expect(rig.controller.phase == .idle)
        #expect(rig.finishedAttempts.count == 1)
    }

    // MARK: Read-back

    private func pastedResult(id: Int? = 1) -> DeliveryResult {
        DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 42), finalText: " Hello world.",
            verificationID: id
        )
    }

    @Test func aNotLandedVerdictUpdatesTheRowRaisesTheCardAndStopsTheWatcher() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = pastedResult()
        await rig.dictate()
        #expect(rig.cards.presented.isEmpty)
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.until { rig.store.verdicts.map(\.outcome) == ["not landed"] && rig.cards.presented == [.notLanded(" Hello world.")] }
        #expect(rig.store.verdicts.map(\.outcome) == ["not landed"])
        #expect(rig.cards.presented == [.notLanded(" Hello world.")])
        #expect(rig.cards.presented.first?.header == "Paste didn't land")
        #expect(rig.cards.presented.first?.pillMessage == PillMessage("The field didn't change", isError: true))
        #expect(rig.cards.presented.first?.actions == [.copy])
        #expect(corrections.notLanded == [corrections.pastes.first?.id])
    }

    @Test func aConfirmedVerdictWritesTheOutcomeAndTheReceiptAndStaysSilent() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        rig.inserter.result = pastedResult()
        await rig.dictate()
        rig.inserter.verify(PasteVerification(id: 1, verdict: .confirmed, receiptMs: 37))
        await rig.until { rig.store.verdicts.count == 1 }
        #expect(rig.store.verdicts.count == 1 && rig.store.verdicts.first?.outcome == "confirmed" && rig.store.verdicts.first?.receiptMs == 37)
        #expect(rig.cards.presented.isEmpty && corrections.notLanded.isEmpty)
    }

    @Test func anUnknownVerdictStaysSilentAndKeepsTheOutcome() async {
        let rig = Rig()
        rig.inserter.result = pastedResult()
        await rig.dictate()
        rig.inserter.verify(PasteVerification(id: 1, verdict: .unknown, receiptMs: nil))
        await rig.until { rig.store.verdicts.map(\.outcome) == ["unknown"] }
        #expect(rig.store.verdicts.map(\.outcome) == ["unknown"])
        #expect(rig.cards.presented.isEmpty)
    }

    @Test func aStaleVerdictIsDropped() async {
        let rig = Rig()
        rig.inserter.result = pastedResult(id: 2)
        await rig.dictate()
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.settle()
        #expect(rig.store.verdicts.isEmpty && rig.cards.presented.isEmpty)
        rig.inserter.verify(PasteVerification(id: 2, verdict: .confirmed, receiptMs: nil))
        rig.inserter.verify(PasteVerification(id: 2, verdict: .notLanded, receiptMs: nil))
        await rig.until { rig.store.verdicts.count == 1 }
        #expect(rig.store.verdicts.map(\.outcome) == ["confirmed"] && rig.cards.presented.isEmpty)
    }

    @Test func aNewDictationLeavesThePendingReadBackRunning() async {
        let rig = Rig()
        rig.inserter.result = pastedResult()
        await rig.dictate()
        let before = rig.inserter.cancelledVerifications
        await rig.controller.handle(.pressed(at: 1))
        #expect(rig.inserter.cancelledVerifications == before)
    }

    @Test func aMissThatArrivesDuringTheNextTakeIsRecordedAndShownOnceTheTakeEnds() async {
        let rig = Rig()
        rig.inserter.result = pastedResult()
        await rig.dictate()
        await rig.controller.handle(.pressed(at: keyDown + 1))
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.until { rig.store.verdicts.map(\.outcome) == ["not landed"] }
        #expect(rig.cards.presented.filter { $0.kind == .pasteFailed }.isEmpty)
        rig.inserter.result = pastedResult(id: 2)
        await rig.controller.handle(.released(at: keyUp + 1))
        await rig.controller.waitForProcessing()
        await rig.until { rig.cards.presented.contains(.notLanded(" Hello world.")) }
    }

    @Test func escapeWhileProcessingCancelsTheTakeWithoutDelivering() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0).last == .cancelled)
        #expect(rig.controller.phase == .idle)
    }

    @Test func anInputLostCancelDoesNotStopTakesThatAreAlreadyProcessing() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.cancelled(reason: .inputLost))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.count == 1)
        #expect(rig.store.finishes.map(\.0).contains(.cancelled) == false)
    }

    @Test func cancellingProcessingFromThePillEndsTheTakeAsCancelled() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(rig.controller.phase == .processing)
        rig.controller.cancelProcessing()
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func clickingTheProcessingPillCancelsTheTake() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(rig.controller.phase == .processing)
        rig.controller.handle(control: .pill)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func cancellingDuringTheStopWindowBeforeTheJobIsQueuedEndsTheTakeAsCancelled() async {
        let rig = Rig()
        // The pill is shown after the phase flips and before the job is queued: a click right then finds no job yet.
        rig.pill.onShowProcessing = { [controller = rig.controller] in
            rig.pill.onShowProcessing = nil
            controller.handle(control: .pill)
        }
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
        #expect(rig.controller.phase == .idle)
        #expect(rig.pill.processingCancellable.first == true)
    }

    @Test func aCancelClickedDuringTheStopWindowDoesNotCancelTheNextTake() async {
        let rig = Rig()
        rig.pill.onShowProcessing = { [controller = rig.controller] in
            rig.pill.onShowProcessing = nil
            controller.handle(control: .pill)
        }
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        await rig.controller.handle(.pressed(at: keyDown + 10))
        await rig.controller.handle(.released(at: keyUp + 10))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.count == 1)
    }

    @Test func cancellingProcessingWhileIdleDoesNothing() async {
        let rig = Rig()
        rig.controller.cancelProcessing()
        #expect(rig.controller.phase == .idle)
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func escapeStopsQueuedTakesBehindTheRunningOne() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyDown + 1))
        await rig.controller.handle(.released(at: keyUp + 1))
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0).filter { $0 == .cancelled }.count == 2)
    }

    @Test func aCancelledRequestThatThrowsItsOwnErrorEndsAsCancelledNotFailed() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.engine.error = URLError(.cancelled)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func theControllerReportsWhenTakesStartAndStopProcessing() async {
        let rig = Rig()
        var reports: [Bool] = []
        rig.controller.onProcessingChanged = { reports.append($0) }
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(reports == [true])
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(reports == [true, false])
    }

    @Test func aMissForTheFirstTakeStillCountsAfterTheSecondTakeDelivered() async {
        let rig = Rig()
        rig.inserter.result = pastedResult()
        await rig.dictate()
        rig.inserter.result = pastedResult(id: 2)
        await rig.controller.handle(.pressed(at: keyDown + 1))
        await rig.controller.handle(.released(at: keyUp + 1))
        await rig.controller.waitForProcessing()
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.until { rig.store.verdicts.map(\.outcome) == ["not landed"] }
        #expect(rig.store.verdicts.map(\.outcome) == ["not landed"])
    }

    @Test func dismissingTheMicrophoneCardReleasesTheHeldInterruption() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        rig.cards.onDismissed?(.micDisconnected(seconds: 2))
        await rig.controller.insertInterrupted()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.failed])
    }

    @Test func aPasteWithNoReadBackWritesNoVerdict() async {
        let rig = Rig()
        rig.inserter.result = pastedResult(id: nil)
        await rig.dictate()
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.settle()
        #expect(rig.store.verdicts.isEmpty && rig.cards.presented.isEmpty)
    }

    @Test func silenceNeverReachesTheEngine() async {
        let rig = Rig(
            audio: CapturedAudio(
                samples: [Float](repeating: 0, count: 16_000), sampleRate: 16_000, deviceUID: nil, deviceName: nil,
                deviceTransport: "built-in", firstSampleMs: 20, firstNonzeroMs: nil, captureStartMs: 10, audioMs: 1_000
            ))
        await rig.dictate()

        #expect(rig.store.finishes.map(\.0) == [.empty])
        #expect(!rig.log.contains("engine.transcribe"))
        #expect(rig.log.contains("archive.write"))
        #expect(rig.inserter.delivered.isEmpty)
    }

    private func silentAudio(level: Float = 0, deviceName: String? = "Studio Mic") -> CapturedAudio {
        CapturedAudio(
            samples: [Float](repeating: level, count: 16_000), sampleRate: 16_000, deviceUID: nil, deviceName: deviceName,
            deviceTransport: "usb", firstSampleMs: 20, firstNonzeroMs: nil, captureStartMs: 10, audioMs: 1_000
        )
    }

    @Test func aSilentTakeHeldLongEnoughNamesTheMicAndOffersSoundSettings() async {
        let rig = Rig(audio: silentAudio())
        await rig.dictate()
        let card = rig.cards.presented.last
        #expect(rig.cards.presented.count == 1)
        #expect(card?.kind == .silentMic)
        #expect(card?.header == "Microphone heard nothing\nCheck Studio Mic")
        #expect(card?.actions == [.openSoundSettings])
        rig.cards.click(.openSoundSettings)
        #expect(rig.soundSettingsOpened.count == 1)
    }

    @Test func aTapTooShortToBeADictationRaisesNoCard() async {
        let rig = Rig(audio: silentAudio())
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyDown + 500_000_000))
        await rig.controller.waitForProcessing()
        #expect(rig.store.finishes.map(\.0) == [.empty])
        #expect(rig.cards.presented.isEmpty)
    }

    @Test func repeatedSilentTakesRaiseOneCard() async {
        let rig = Rig(audio: silentAudio())
        await rig.dictate()
        await rig.dictate()
        #expect(rig.cards.presented.count == 1)
    }

    @Test func audibleNoiseWithoutSpeechSaysNoSpeechWasHeard() async {
        // Steady low hiss: above the no-signal floor, never voiced.
        let rig = Rig(audio: silentAudio(level: 0.002, deviceName: nil))
        await rig.dictate()
        #expect(rig.cards.presented.last?.header == "No speech heard\nCheck your microphone")
    }

    @Test func anEmptyResultFromRealSpeechRaisesNoSilentMicCard() async {
        let rig = Rig()
        rig.engine.result.text = "[BLANK_AUDIO]"
        await rig.dictate()
        #expect(rig.store.finishes.map(\.0) == [.empty])
        #expect(rig.cards.presented.isEmpty)
    }

    @Test func eachDeliveryOutcomeMapsToTheRightCard() async {
        let cases: [(DeliveryResult.Method, DeliveryResult.Outcome, String, DeliveryCard.Kind?, String)] = [
            (.none, .secureDiscard, "", .secure, "Secure field, not pasted"),
            (.clipboardOnly, .unknown, "Hello world.", .nowhere, "Nothing to paste into"),
            (.clipboardOnly, .failed("no event"), " Hello world.", .pasteFailed, "Paste failed"),
            (.paste, .unknown, "Hello world.", nil, ""),
        ]
        for (method, outcome, finalText, kind, header) in cases {
            let rig = Rig()
            rig.inserter.result = DeliveryResult(method: method, outcome: outcome, focusMoved: false, target: nil, finalText: finalText)
            await rig.dictate()
            #expect(rig.cards.presented.map(\.kind) == (kind.map { [$0] } ?? []))
            #expect(rig.pill.messages.isEmpty)
            guard let card = rig.cards.presented.first else {
                #expect(rig.log.contains("pill.hide"))
                continue
            }
            // The bar goes quiet under the card instead of saying its line again.
            #expect(rig.log.contains("pill.hide"))
            #expect(card.header == header && card.actions == [.copy] && card.countdown == nil)
            #expect(card.transcript == (finalText.isEmpty ? "Hello world." : finalText))
        }
    }

    // MARK: Hands-free

    @Test func lockRecordsModeAndTriggerCuesAndTellsThePill() async throws {
        let rig = Rig()
        await rig.lockIn(.doubleTap)

        #expect(rig.controller.isHandsFree && rig.controller.phase == .recording)
        #expect(
            rig.log.all == [
                "card.dismiss", "inserter.application", "capture.start", "sound.start", "pill.recording", "inserter.snapshot", "store.begin",
                "sound.lock", "pill.handsFree", "store.recordLock",
            ])
        let lock = try #require(rig.store.handsFreeLock)
        #expect(lock.0 == .handsFree && lock.1 == .doubleTap)
        #expect(rig.handsFreeChanges.count == 1)
    }

    @Test func fnSpaceLockRecordsItsOwnTrigger() async throws {
        let rig = Rig()
        await rig.lockIn(.fnSpace)
        let lock = try #require(rig.store.handsFreeLock)
        #expect(lock.0 == .handsFree && lock.1 == .fnSpace)
    }

    @Test func stoppingALockedRecordingTranscribesAndPastesAsUsual() async throws {
        let rig = Rig()
        await rig.lockIn()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()

        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.store.insertion?.finalText == "Hello world.")
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.log.contains("capture.stop") && rig.log.all.last == "pill.hide")
        #expect(rig.handsFreeChanges.count == 101)
        #expect(rig.lockEnded.count == 1)
        #expect(rig.finishedAttempts.count == 1)
    }

    @Test func escapeOnALockedRecordingCancels() async {
        let rig = Rig()
        await rig.lockIn()
        await rig.controller.handle(.cancelled(reason: .escape))

        #expect(rig.log.contains("capture.stop") && !rig.log.contains("engine.transcribe"))
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
        #expect(rig.cards.presented.map(\.kind) == [.cancelled])
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.lockEnded.count == 1)
    }

    // MARK: Automation

    @Test func automationStartLocksHandsFree() async {
        let rig = Rig()
        await rig.controller.startHandsFree()
        #expect(rig.controller.phase == .recording && rig.controller.isHandsFree)
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
    }

    @Test func twoAutomationStartsBeginOneSession() async {
        let rig = Rig()
        // A recording just stopped, so the next press waits on the capture's stop. That wait is the window two URLs race in.
        await rig.lockIn()
        rig.capture.duringStop = { await rig.settle() }
        rig.controller.stopHandsFree()
        let before = rig.log.all.filter { $0 == "capture.start" }.count
        async let first: Void = rig.controller.startHandsFree()
        async let second: Void = rig.controller.startHandsFree()
        _ = await (first, second)
        await rig.settle()
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == before + 1)
        #expect(rig.controller.isHandsFree && rig.controller.phase == .recording)
    }

    @Test func aNoticeNeverTakesALiveRecordingsPill() async {
        let hands = Rig()
        await hands.lockIn()
        hands.controller.showNotice(PillMessage("Copied"))
        #expect(hands.pill.messages.isEmpty && hands.pill.notices == ["Copied"])
        #expect(!hands.log.contains("pill.hide") && hands.controller.phase == .recording)

        let held = Rig()
        await held.controller.handle(.pressed(at: keyDown))
        held.controller.showNotice(PillMessage("Automation is off"))
        #expect(held.pill.messages.isEmpty && held.pill.notices.isEmpty)

        let idle = Rig()
        idle.controller.showNotice(PillMessage("Copied"))
        #expect(idle.pill.messages.map(\.headline) == ["Copied"])
    }

    @Test func aNoticeKeepsItsClickOnlyWhenItGetsThePill() async {
        var opened = 0
        let idle = Rig()
        idle.controller.showNotice(AppDelegate.automationOffNotice) { opened += 1 }
        #expect(idle.pill.messages == [AppDelegate.automationOffNotice])
        idle.pill.clickActions.last?()
        #expect(opened == 1)

        let hands = Rig()
        await hands.lockIn()
        hands.controller.showNotice(AppDelegate.automationOffNotice) { opened += 1 }
        #expect(hands.pill.clickActions.isEmpty && hands.pill.notices == ["Automation is off"])
    }

    @Test(arguments: [true, false])
    func aNoticeAfterTheCaptureIsLiveKeepsTheRecordingPillWhileHistoryStarts(handsFree: Bool) async {
        let rig = Rig()
        let gate = StartGate()
        let reached = StartGate()
        rig.store.duringBegin = {
            reached.open()
            await gate.wait()
        }
        let start = Task { @MainActor in
            if handsFree { await rig.controller.startHandsFree() } else { await rig.controller.handle(.pressed(at: keyDown)) }
        }
        await reached.wait()
        // Capture is running and the recording pill is up; only the history row is still pending.
        #expect(rig.log.contains("pill.recording"))
        rig.controller.showNotice(PillMessage("Automation is off"))
        #expect(rig.pill.messages.isEmpty && rig.pill.notices.isEmpty)
        #expect(!rig.log.contains("pill.hide"))
        gate.open()
        await start.value
        await rig.settle()
        #expect(rig.controller.phase == .recording && rig.controller.isHandsFree == handsFree)
        #expect(rig.pill.messages.isEmpty)
    }

    @Test func aStopQueuedBehindAStartingRecordingStopsIt() async {
        let rig = Rig()
        let gate = StartGate()
        // Real clock off: a starved runner must not fire the 10 s wait limit and drop the queued command.
        rig.controller.automationWaitLimit = { try await Task.sleep(for: .seconds(3600)) }
        rig.capture.duringStart = { await gate.wait() }
        rig.controller.enqueueAutomation(.start)
        rig.controller.enqueueAutomation(.stop)
        await rig.until { rig.controller.phase == .recording }
        // The capture is still coming up, so the stop has not run and has not been dropped.
        #expect(rig.controller.phase == .recording && !rig.controller.isHandsFree)
        gate.open()
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.log.contains("capture.stop"))
    }

    @Test func aCancelQueuedBehindAStartingRecordingCancelsIt() async {
        let rig = Rig()
        let gate = StartGate()
        // Real clock off: a starved runner must not fire the 10 s wait limit and drop the queued command.
        rig.controller.automationWaitLimit = { try await Task.sleep(for: .seconds(3600)) }
        rig.capture.duringStart = { await gate.wait() }
        rig.controller.enqueueAutomation(.start)
        rig.controller.enqueueAutomation(.cancel)
        await rig.settle()
        gate.open()
        await rig.controller.automationTail?.value
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aStartDroppedForAnInFlightStartShowsANotice() async {
        let rig = Rig()
        let gate = StartGate()
        rig.capture.duringStart = { await gate.wait() }
        rig.controller.enqueueAutomation(.start)
        await rig.until { rig.controller.isStartReserved }
        #expect(rig.controller.isStartReserved)
        await rig.controller.startHandsFree()
        #expect(rig.pill.messages.map(\.headline) == ["Already starting"])
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
        gate.open()
        await rig.controller.automationTail?.value

        // A start that finds a finished recording is still silent.
        await rig.controller.startHandsFree()
        #expect(rig.pill.messages.map(\.headline) == ["Already starting"])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [DictationAutomationStep.stop, .cancel])
    func aStopQueuedBehindAHungStartEndsTheCaptureOnceTheStartComesUp(step: DictationAutomationStep) async {
        let rig = Rig()
        let hung = StartGate()
        let limit = StartGate()
        rig.capture.duringStart = { await hung.wait() }
        rig.controller.automationWaitLimit = { await limit.wait() }
        rig.controller.enqueueAutomation(.start)
        let startTask = rig.controller.automationTail
        rig.controller.enqueueAutomation(step)
        let endTask = rig.controller.automationTail
        await rig.settle()
        // Still waiting: the limit has not fired and the start has not returned.
        var endRan = false
        let watcher = Task { @MainActor in
            await endTask?.value; endRan = true
        }
        await rig.settle()
        #expect(!endRan)
        limit.open()
        await watcher.value
        #expect(endRan)
        // The start is still hung; letting it go must end the capture rather than lock it on.
        #expect(rig.controller.isStartReserved)
        hung.open()
        await startTask?.value
        await rig.controller.waitForProcessing()
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.controller.pendingAutomationEnd == nil && !rig.controller.automationStartPending)
        if step == .stop {
            #expect(rig.inserter.delivered == ["Hello world."])
            #expect(rig.log.contains("capture.stop"))
        } else {
            #expect(rig.store.finishes.map(\.0) == [.cancelled])
            #expect(rig.inserter.delivered.isEmpty)
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func aCancelOnAHungStartWinsWhicheverOrderTheEndsArrive(cancelFirst: Bool) async {
        let rig = Rig()
        let gate = StartGate()
        rig.capture.duringStart = { await gate.wait() }
        let start = Task { @MainActor in await rig.controller.startHandsFree() }
        await rig.until { rig.controller.isStartReserved }
        if cancelFirst {
            await rig.controller.cancelHandsFree()
            rig.controller.stopHandsFree()
        } else {
            rig.controller.stopHandsFree()
            await rig.controller.cancelHandsFree()
        }
        #expect(rig.controller.pendingAutomationEnd == .cancel)
        gate.open()
        await start.value
        await rig.controller.waitForProcessing()
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.controller.pendingAutomationEnd == nil && !rig.controller.automationStartPending)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSlowEarlierStartCannotClearALaterStartsPendingStop() async {
        let rig = Rig()
        let lockGate = StartGate()
        let limit = StartGate()
        let startB = StartGate()
        var locks = 0
        rig.store.duringLock = {
            locks += 1; if locks == 1 { await lockGate.wait() }
        }
        // The first stop gives up on A. The start behind it waits for that stop to finish, so it never fires its own limit,
        // and the last stop gives up on B at once.
        var limitCalls = 0
        rig.controller.automationWaitLimit = {
            limitCalls += 1
            switch limitCalls {
            case 1: await limit.wait()
            case 2: try await Task.sleep(for: .seconds(3600))
            default: break
            }
        }
        // A comes up hands-free, then suspends writing its lock.
        rig.controller.enqueueAutomation(.start)
        await rig.until { locks != 0 }
        #expect(rig.controller.isHandsFree && !rig.controller.automationStartPending)
        // Stop A and start B go through once the wait limit fires, and B hangs coming up.
        rig.capture.duringStart = { await startB.wait() }
        rig.controller.enqueueAutomation(.stop)
        rig.controller.enqueueAutomation(.start)
        limit.open()
        await rig.until { rig.controller.automationStartPending }
        #expect(rig.controller.automationStartPending)
        // A's lock write finishes while B is pending, which used to wipe B's flags.
        lockGate.open()
        await rig.settle()
        #expect(rig.controller.automationStartPending)
        rig.controller.enqueueAutomation(.stop)
        let stopB = rig.controller.automationTail
        await rig.until { rig.controller.pendingAutomationEnd == .stop }
        #expect(rig.controller.pendingAutomationEnd == .stop)
        startB.open()
        await stopB?.value
        await rig.controller.waitForProcessing()
        await rig.until { rig.controller.phase == .idle }
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.controller.pendingAutomationEnd == nil && !rig.controller.automationStartPending)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 2)
    }

    @Test func aFailedAutomationStartDropsAStopThatReachedIt() async {
        let rig = Rig()
        let gate = StartGate()
        rig.capture.duringStart = { await gate.wait() }
        rig.capture.startError = CaptureError.noInputDevice
        let start = Task { @MainActor in await rig.controller.startHandsFree() }
        await rig.until { rig.controller.isStartReserved }
        rig.controller.stopHandsFree()
        #expect(rig.controller.pendingAutomationEnd == .stop)
        gate.open()
        await start.value
        #expect(rig.controller.pendingAutomationEnd == nil && !rig.controller.automationStartPending)
    }

    @Test func aURLStartAndAKeyPressDuringACaptureStopBeginOneSession() async {
        for urlFirst in [true, false] {
            let rig = Rig()
            let gate = StartGate()
            await rig.lockIn()
            rig.capture.duringStop = { await gate.wait() }
            rig.controller.stopHandsFree()
            let before = rig.log.all.filter { $0 == "capture.start" }.count
            var tasks: [Task<Void, Never>] = []
            let url: @MainActor () -> Void = { tasks.append(Task { @MainActor in await rig.controller.startHandsFree() }) }
            let key: @MainActor () -> Void = { tasks.append(Task { @MainActor in await rig.controller.handle(.pressed(at: keyDown + 1)) }) }
            if urlFirst { url(); key() } else { key(); url() }
            await rig.settle()
            gate.open()
            for task in tasks { await task.value }
            await rig.settle()
            #expect(rig.log.all.filter { $0 == "capture.start" }.count == before + 1)
        }
    }

    @Test func aQuickFnTapDuringAURLStartCannotDiscardTheRecordingAndTheNextTapStopsIt() async {
        let rig = Rig()
        let gate = StartGate()
        let service = HotkeyService(options: .init(source: .fnFlag, configuration: .init(recordingMode: .hold)), otherKeysHeld: { _ in false })
        defer { service.stop() }
        rig.controller.onAutomationLock = { service.adoptLockedRecording(startedAt: $0) }
        let consumer = Task { @MainActor in await rig.controller.consume(service.events) }
        defer { consumer.cancel() }
        let fn = CGEventFlags.maskSecondaryFn.rawValue
        rig.capture.duringStart = { await gate.wait() }

        let url = Task { @MainActor in await rig.controller.startHandsFree() }
        await rig.settle()
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: 1_000_000))
        await rig.settle()
        gate.open()
        await url.value
        await rig.until { rig.controller.isHandsFree && rig.controller.phase == .recording }
        #expect(rig.controller.isHandsFree && rig.controller.phase == .recording)

        // The release lands inside the minimum hold, which used to read as a discard.
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: 0, timestamp: 20_000_000))
        await rig.settle()
        #expect(rig.controller.isHandsFree && rig.controller.phase == .recording)
        #expect(rig.store.finishes.isEmpty)

        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: 900_000_000))
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
    }

    /// The Fn key and the mouse button on one controller: a second press during a hold adds nothing.
    @Test(arguments: MouseHoldTests.Presser.allCases, MouseHoldTests.Presser.allCases)
    func overlappingPressesMakeOneTake(first: MouseHoldTests.Presser, second: MouseHoldTests.Presser) async throws {
        guard first != second else { return }
        for ownerLetsGoFirst in [true, false] {
            let rig = Rig()
            let time = TestCell(keyDown)
            let (service, consumer) = try holdingFnAndTheMouse(rig, time: time)
            defer { service.stop(); consumer.cancel() }
            func set(_ presser: MouseHoldTests.Presser, down: Bool, at nanos: UInt64) async {
                time.value = nanos
                switch presser {
                case .shortcut: queueFn(service, down: down, at: nanos)
                case .mouse: service.process(mouse: .init(isDown: down, flags: 0, timestamp: nanos))
                }
                await handled(service, rig)
            }
            await set(first, down: true, at: keyDown)
            await rig.until { rig.log.contains("capture.start") }
            await rig.settle()
            await set(second, down: true, at: keyDown + 200_000_000)
            // The second source's press is ignored, so the take carries on.
            #expect(rig.controller.phase == .recording && !rig.controller.isHandsFree)
            #expect(!rig.log.contains("capture.stop"))
            if ownerLetsGoFirst {
                await set(first, down: false, at: keyDown + 1_000_000_000)
                await rig.until { rig.log.contains("capture.stop") }
                #expect(rig.controller.phase != .recording)
                await set(second, down: false, at: keyUp)
                // The ignored press's release has nothing left to end or to start.
                #expect(rig.controller.phase != .recording)
                #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
                #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
            } else {
                await set(second, down: false, at: keyDown + 1_000_000_000)
                // The other source letting go changes nothing while the owner is still down.
                #expect(rig.controller.phase == .recording && !rig.controller.isHandsFree)
                #expect(!rig.log.contains("capture.stop") && rig.inserter.delivered.isEmpty && rig.store.finishes.isEmpty)
                await set(first, down: false, at: keyUp)
            }
            await rig.until { rig.controller.phase != .recording }
            await rig.controller.waitForProcessing()
            await rig.settle()
            #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
            #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
            #expect(rig.inserter.delivered == ["Hello world."])
            #expect(rig.log.all.filter { $0 == "store.recordInsertion" }.count == 1)
            #expect(rig.store.finishes.isEmpty)
            #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
            #expect(!service.keyTapInstalled)
        }
    }

    /// A take can end on the controller after the next one has already locked on the hotkey side.
    @Test func endingOneLockedTakeLeavesTheNextOnesLockOn() async throws {
        let rig = Rig()
        let system = UntrustedSystem()
        system.isProcessTrusted = true
        let service = HotkeyService(
            options: .init(configuration: .init(recordingMode: .toggle)), otherKeysHeld: { _ in false }, system: system, keys: FakeHotKeys(),
            escapeKeys: FakeHotKeys())
        try service.start()
        rig.controller.onTakeEnded = { service.takeEnded(startedAt: $0) }
        rig.controller.onLockEnded = { service.releaseLock(startedAt: $0) }
        // Start a take, stop it and start the next, all before the controller reads the first event.
        for nanos in [keyDown, keyDown + 1_000_000_000, keyDown + 2_000_000_000] {
            for (flags, at) in [(CGEventFlags.maskSecondaryFn.rawValue, nanos), (0, nanos + 50_000_000)] {
                service.process(.init(kind: .flagsChanged, keyCode: 63, flags: flags, timestamp: at))
            }
        }
        let consumer = Task { @MainActor in await rig.controller.consume(service.events) }
        defer { service.stop(); consumer.cancel() }
        await rig.until { rig.log.all.filter { $0 == "capture.start" }.count == 2 && rig.controller.isHandsFree }
        await rig.settle()
        #expect(service.holdsLockedTake)
        // Ending the second take names the second take, so its lock does go.
        rig.controller.stopHandsFree()
        #expect(!service.holdsLockedTake)
    }

    /// A press the controller refuses still has to give its lock back, or the next press would only end it.
    @Test func aRefusedPressGivesItsLockBack() async throws {
        let rig = Rig()
        let system = UntrustedSystem()
        system.isProcessTrusted = true
        let service = HotkeyService(
            options: .init(configuration: .init(recordingMode: .toggle)), otherKeysHeld: { _ in false }, system: system, keys: FakeHotKeys(),
            escapeKeys: FakeHotKeys())
        try service.start()
        rig.controller.canStartRecording = { false }
        rig.controller.onLockEnded = { service.releaseLock(startedAt: $0) }
        for (flags, at) in [(CGEventFlags.maskSecondaryFn.rawValue, keyDown), (0, keyDown + 50_000_000)] {
            service.process(.init(kind: .flagsChanged, keyCode: 63, flags: flags, timestamp: at))
        }
        #expect(service.holdsLockedTake)
        let consumer = Task { @MainActor in await rig.controller.consume(service.events) }
        defer { service.stop(); consumer.cancel() }
        await rig.until { !service.holdsLockedTake }
    }

    /// A toggle press during a URL take's start is refused, whichever of the refusal and the adoption comes first.
    @Test(arguments: [true, false])
    func aRefusedToggleLeavesNoLockAfterAURLTakeStops(refusalFirst: Bool) async throws {
        let rig = Rig()
        let gate = StartGate()
        let system = UntrustedSystem()
        system.isProcessTrusted = true
        let service = HotkeyService(
            options: .init(configuration: .init(recordingMode: .toggle)), otherKeysHeld: { _ in false }, system: system, keys: FakeHotKeys(),
            escapeKeys: FakeHotKeys())
        try service.start()
        let ended = TestCell<[UInt64]>([])
        rig.controller.onTakeEnded = { service.takeEnded(startedAt: $0) }
        rig.controller.onLockEnded = {
            ended.value.append($0)
            service.releaseLock(startedAt: $0)
        }
        rig.controller.onAutomationLock = { service.adoptLockedRecording(startedAt: $0) }
        var consumer: Task<Void, Never>?
        defer { service.stop(); consumer?.cancel() }
        func tapFn(at nanos: UInt64) {
            for (flags, at) in [(CGEventFlags.maskSecondaryFn.rawValue, nanos), (0, nanos + 50_000_000)] {
                service.process(.init(kind: .flagsChanged, keyCode: 63, flags: flags, timestamp: at))
            }
        }
        rig.capture.duringStart = { await gate.wait() }
        if refusalFirst { consumer = Task { @MainActor in await rig.controller.consume(service.events) } }
        let url = Task { @MainActor in await rig.controller.startHandsFree() }
        await rig.until { rig.log.contains("capture.start") }
        tapFn(at: keyDown)
        if refusalFirst {
            await rig.until { ended.value.contains(keyDown) }
            #expect(!service.holdsLockedTake)
        }
        gate.open()
        await url.value
        if !refusalFirst {
            consumer = Task { @MainActor in await rig.controller.consume(service.events) }
            await rig.until { ended.value.contains(keyDown) }
        }
        #expect(rig.controller.isHandsFree && service.holdsLockedTake)
        rig.controller.stopHandsFree()
        #expect(!service.holdsLockedTake)
        tapFn(at: keyDown + 10_000_000_000)
        await rig.until { rig.log.all.filter { $0 == "capture.start" }.count == 2 }
    }

    /// Fn is refused, then a URL start is, and then Space locks Fn's press. The lock is that press's to give back.
    @Test func spaceAfterARefusedURLStartGivesFnsLockBack() async throws {
        let rig = Rig()
        let system = UntrustedSystem()
        system.isProcessTrusted = true
        let service = HotkeyService(
            options: .init(), otherKeysHeld: { _ in false }, system: system, keys: FakeHotKeys(), escapeKeys: FakeHotKeys())
        try service.start()
        rig.controller.canStartRecording = { false }
        rig.controller.onLockEnded = { service.releaseLock(startedAt: $0) }
        let consumer = Task { @MainActor in await rig.controller.consume(service.events) }
        defer { service.stop(); consumer.cancel() }
        let fn = CGEventFlags.maskSecondaryFn.rawValue
        service.process(.init(kind: .flagsChanged, keyCode: 63, flags: fn, timestamp: keyDown))
        await rig.until { !rig.pill.messages.isEmpty }
        await rig.controller.startHandsFree()
        service.process(.init(kind: .keyDown, keyCode: 49, flags: fn, timestamp: keyDown + 500_000_000))
        #expect(service.holdsLockedTake)
        await rig.until { !service.holdsLockedTake }
    }

    /// The URL take stops while its lock is still being written to history, and Fn locks the next one.
    @Test(.timeLimit(.minutes(1)))
    func aURLTakesSlowLockWriteLeavesTheNextTakesLockItsOwn() async throws {
        let rig = Rig()
        let gate = StartGate()
        var locks = 0
        rig.store.duringLock = {
            locks += 1
            if locks == 1 { await gate.wait() }
        }
        let system = UntrustedSystem()
        system.isProcessTrusted = true
        let service = HotkeyService(
            options: .init(configuration: .init(recordingMode: .toggle)), otherKeysHeld: { _ in false }, system: system, keys: FakeHotKeys(),
            escapeKeys: FakeHotKeys())
        try service.start()
        rig.controller.onTakeEnded = { service.takeEnded(startedAt: $0) }
        rig.controller.onLockEnded = { service.releaseLock(startedAt: $0) }
        rig.controller.onAutomationLock = { service.adoptLockedRecording(startedAt: $0) }
        let consumer = Task { @MainActor in await rig.controller.consume(service.events) }
        defer { service.stop(); consumer.cancel() }
        let url = Task { @MainActor in await rig.controller.startHandsFree() }
        await rig.until { locks == 1 }
        rig.controller.stopHandsFree()
        for (flags, at) in [(CGEventFlags.maskSecondaryFn.rawValue, keyDown), (0, keyDown + 50_000_000)] {
            service.process(.init(kind: .flagsChanged, keyCode: 63, flags: flags, timestamp: at))
        }
        await rig.until { locks == 2 }
        gate.open()
        await url.value
        #expect(service.lockedTakeStart == keyDown)
        rig.controller.stopHandsFree()
        #expect(!service.holdsLockedTake)
    }

    /// The taps up, with the middle mouse button, wired to the controller as the app wires it.
    private func holdingFnAndTheMouse(_ rig: Rig, time: TestCell<UInt64>) throws -> (HotkeyService, Task<Void, Never>) {
        let system = UntrustedSystem()
        system.isProcessTrusted = true
        let service = HotkeyService(
            options: .init(mouseTrigger: .middle), otherKeysHeld: { _ in false }, system: system, keys: FakeHotKeys(),
            escapeKeys: FakeHotKeys(), now: { time.value })
        try service.start()
        rig.controller.onTakeEnded = { service.takeEnded(startedAt: $0) }
        rig.controller.onLockEnded = { service.releaseLock(startedAt: $0) }
        return (service, Task { @MainActor in await rig.controller.consume(service.events) })
    }

    /// Fn as a tap reports it: in the stream, handled when the service gets to it.
    private func queueFn(_ service: HotkeyService, down: Bool, at nanos: UInt64) {
        let flags = down ? CGEventFlags.maskSecondaryFn.rawValue : 0
        service.tapContext(for: .flags).sink.yield(.sample(.flags, .init(kind: .flagsChanged, keyCode: 63, flags: flags, timestamp: nanos)))
    }

    /// Returns once the service has handled everything in its stream, told by a stamped sample put at its end.
    private func handled(_ service: HotkeyService, _ rig: Rig) async {
        let marked = TestCell(false)
        service.sampleObserver = { if $0.userData == SyntheticEvents.stamp { marked.value = true } }
        let marker = TapSample(kind: .keyUp, keyCode: 0, flags: 0, timestamp: 0, userData: SyntheticEvents.stamp)
        service.tapContext(for: .flags).sink.yield(.sample(.flags, marker))
        await rig.until { marked.value }
        await rig.settle()
    }

    @Test func aDiscardNeverEndsAHandsFreeRecording() async {
        let rig = Rig()
        await rig.lockIn()
        await rig.controller.handle(.discarded(reason: .tooShort))
        #expect(rig.controller.phase == .recording && rig.controller.isHandsFree)
        #expect(rig.store.finishes.isEmpty)
    }

    /// A held hot key, without Accessibility, wired to the controller as the app wires it. Its release never arrives.
    private func holdingAHotKey(_ rig: Rig) throws -> (HotkeyService, FakeHotKeys, FakeHotKeys, Task<Void, Never>) {
        let keys = FakeHotKeys(), escape = FakeHotKeys()
        let shortcut = DictationShortcut(keyCode: 2, modifiers: CGEventFlags.maskCommand.rawValue, keyName: "D")
        let service = HotkeyService(
            options: .init(source: .shortcut(shortcut)), otherKeysHeld: { _ in false }, system: UntrustedSystem(), keys: keys,
            escapeKeys: escape, now: { keyDown })
        try service.start()
        rig.controller.onTakeEnded = { service.takeEnded(startedAt: $0) }
        rig.controller.onLockEnded = { service.releaseLock(startedAt: $0) }
        return (service, keys, escape, Task { @MainActor in await rig.controller.consume(service.events) })
    }

    @Test func aLostMicrophoneLetsGoOfEscapeAtOnce() async throws {
        let rig = Rig()
        let (service, keys, escape, consumer) = try holdingAHotKey(rig)
        defer { service.stop(); consumer.cancel() }
        keys.press()
        await rig.until { rig.controller.phase == .recording && rig.log.contains("capture.start") }
        await rig.settle()
        #expect(!escape.shortcuts.isEmpty)
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        #expect(escape.shortcuts.isEmpty)
    }

    @Test func aTakeAtItsLimitLetsGoOfEscape() async throws {
        let rig = Rig(
            limits: DictationController.Limits(warningAfter: 8, stopAfter: 12, partialFlushEvery: 2),
            hostFollowsSleepClock: true)
        let (service, keys, escape, consumer) = try holdingAHotKey(rig)
        defer { service.stop(); consumer.cancel() }
        keys.press()
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 8)
        await rig.until { rig.cards.presented.contains(.limitWarning(stopsAfter: 12)) }
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 4)
        await rig.until { rig.controller.phase != .recording }
        #expect(escape.shortcuts.isEmpty)
        await rig.controller.waitForProcessing()
    }

    @Test func aPressThatNeverBecomesATakeLetsGoOfEscape() async throws {
        let rig = Rig()
        rig.controller.canStartRecording = { false }
        let (service, keys, escape, consumer) = try holdingAHotKey(rig)
        defer { service.stop(); consumer.cancel() }
        keys.press()
        await rig.until { !rig.pill.messages.isEmpty }
        await rig.settle()
        #expect(escape.shortcuts.isEmpty)
    }

    @Test func anAutomationStartTellsTheHotkeySideButAKeyLockDoesNot() async {
        let rig = Rig()
        let told = Rig.Counter()
        rig.controller.onAutomationLock = { _ in told.count += 1 }
        await rig.lockIn()
        #expect(told.count == 0)
        await rig.controller.cancelHandsFree()

        await rig.controller.startHandsFree()
        #expect(told.count == 1 && rig.controller.isHandsFree)
    }

    @Test func automationStartIsRefusedWhenBusyOrFailed() async {
        let busy = Rig()
        busy.controller.canStartRecording = { false }
        await busy.controller.startHandsFree()
        #expect(busy.controller.phase == .idle && !busy.log.contains("capture.start"))
        #expect(busy.pill.messages.map(\.headline) == ["Mouthtype is busy"])

        let failed = Rig()
        failed.engine.readiness = .failed
        await failed.controller.startHandsFree()
        #expect(failed.controller.phase == .idle && !failed.log.contains("capture.start"))
    }

    @Test func automationToggleStopsAHandsFreeRecordingAndStartsWhenIdle() async {
        let rig = Rig()
        await rig.controller.toggleHandsFree()
        #expect(rig.controller.isHandsFree && rig.controller.phase == .recording)
        await rig.controller.toggleHandsFree()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
    }

    @Test func automationStartAndToggleLeaveAHeldKeyRecordingAlone() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        let before = rig.log.all
        await rig.controller.startHandsFree()
        await rig.controller.toggleHandsFree()
        #expect(rig.log.all == before)
        #expect(rig.controller.phase == .recording && !rig.controller.isHandsFree)
    }

    @Test func menuStopAndCancelActLikeTheKeyAndEscape() async {
        let stopped = Rig()
        await stopped.lockIn()
        stopped.controller.stopHandsFree()
        await stopped.controller.waitForProcessing()
        #expect(stopped.inserter.delivered == ["Hello world."])
        #expect(stopped.lockEnded.count == 1)

        let cancelled = Rig()
        await cancelled.lockIn()
        await cancelled.controller.cancelHandsFree()
        #expect(cancelled.store.finishes.map(\.0) == [.cancelled])
        #expect(cancelled.controller.phase == .idle)

        // With nothing locked both are no-ops.
        let idle = Rig()
        idle.controller.stopHandsFree()
        await idle.controller.cancelHandsFree()
        #expect(idle.log.all.isEmpty)
    }

    @Test func aLockWithNoRecordingIsRefusedAndTheHotkeySideTold() async {
        let rig = Rig()
        rig.engine.readiness = .failed
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.locked(at: keyDown, trigger: .doubleTap))
        #expect(!rig.controller.isHandsFree)
        #expect(rig.lockEnded.count == 1)
        #expect(!rig.log.contains("sound.lock"))
    }

    @Test func pausingKeepsOneTranscriptWithOnlyTheAudioBeforeAndAfterThePause() async {
        let rig = Rig()
        let before = (0..<16_000).map { 0.25 * sin(Float($0) * 0.2) }
        let skipped = (0..<16_000).map { 0.75 * sin(Float($0) * 0.2) }
        let after = (0..<16_000).map { 0.5 * sin(Float($0) * 0.2) }
        rig.engine.recognizeSamples = { samples in
            let matchesBefore = samples.prefix(16_000).elementsEqual(before)
            let matchesAfter = samples.suffix(16_000).elementsEqual(after)
            let hasSkippedAudio = samples.contains { abs($0) > 0.5 }
            #expect(matchesBefore && matchesAfter && !hasSkippedAudio)
            return matchesBefore && matchesAfter && !hasSkippedAudio ? "Bring apples and oranges." : "Unexpected audio."
        }

        await rig.lockIn()
        rig.capture.addSamples(before)
        rig.controller.togglePause()
        #expect(rig.controller.isPaused)
        #expect(rig.controller.phase == .recording && rig.controller.isHandsFree)
        rig.capture.addSamples(skipped)
        rig.controller.handle(control: .pause)
        #expect(!rig.controller.isPaused)
        rig.capture.addSamples(after)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()

        #expect(rig.capture.pauseChanges == [true, false])
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        #expect(rig.engine.samplesSeen == [32_000])
        #expect(rig.inserter.delivered == ["Bring apples and oranges."])
    }

    @Test(arguments: ["esc", "cancel", "discard", "lostMicrophone"])
    func aPausedTakeKeepsItsPausedLookWhileItEnds(how: String) async throws {
        _ = NSApplication.shared
        let name = TestDefaults.name("paused-end")
        let defaults = try #require(TestDefaults.suite(name))
        PillSkinPreference.set(.matrix, in: defaults)
        let shown = PillController(level: { .silence }, defaults: defaults)
        defer { shown.hide(); shown.panel.orderOut(nil) }
        let rig = Rig()
        rig.pill.mirror = shown
        rig.controller.onPauseChanged = { shown.setRecordingPaused($0) }
        var looks: [String] = []
        rig.capture.duringStop = {
            let skin = shown.skin as? SquirclePillView
            shown.updateChrome(now: CACurrentMediaTime() + 60.5)
            let clock = skin?.isLocked == true ? skin?.clockString ?? "" : skin?.pausedText ?? ""
            looks.append("\(skin?.isPaused == true) \(clock) \(shown.host.pauseButton.isHidden)")
        }
        rig.capture.duringCancel = rig.capture.duringStop

        if how == "cancel" {
            await rig.lockIn()
        } else {
            await rig.controller.handle(.pressed(at: keyDown))
        }
        rig.controller.togglePause()
        // A locked pill shows where the clock stopped, which a loaded machine can leave past zero.
        shown.updateChrome(now: CACurrentMediaTime())
        let stopped = (shown.skin as? SquirclePillView)?.clockString ?? ""
        switch how {
        case "esc": await rig.controller.handle(.cancelled(reason: .escape))
        case "cancel": await rig.controller.cancelHandsFree()
        case "discard": await rig.controller.handle(.discarded(reason: .tooShort))
        default:
            rig.capture.interrupt()
            await rig.until { rig.controller.phase == .idle }
        }
        #expect(looks == [how == "cancel" ? "true \(stopped) true" : "true Paused true"])

        rig.capture.duringStop = nil
        rig.capture.duringCancel = nil
        await rig.controller.handle(.pressed(at: keyDown))
        let skin = try #require(shown.skin as? SquirclePillView)
        #expect(!skin.isPaused && skin.recString == "REC")
        await rig.controller.handle(.cancelled(reason: .escape))
    }

    @Test func aPauseRestoresOtherAudioAndAResumeQuietsItAgain() async {
        let rig = Rig(quietAudio: true)
        func audio() -> [String] { rig.log.all.filter { $0.hasPrefix("audio.") } }
        await rig.lockIn()
        #expect(audio() == ["audio.quiet"])
        rig.controller.togglePause()
        #expect(audio() == ["audio.quiet", "audio.restore"])
        rig.controller.togglePause()
        #expect(audio() == ["audio.quiet", "audio.restore", "audio.quiet"])
        rig.controller.togglePause()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(audio().last == "audio.restore")
        #expect(audio().filter { $0 == "audio.quiet" }.count == 2)
    }

    @Test func aPauseDuringTheStartCueKeepsOtherAudioUntilTheTakeResumes() async {
        let rig = Rig(quietAudio: true)
        rig.sounds.startCueDuration = 0.2
        rig.sounds.isStartCuePlaying = true
        await rig.lockIn()
        rig.controller.togglePause()
        rig.sounds.isStartCuePlaying = false
        rig.clock.advance(by: 1)
        await rig.settle()
        #expect(!rig.log.contains("audio.quiet"))
        rig.controller.togglePause()
        #expect(rig.log.all.filter { $0 == "audio.quiet" }.count == 1)
    }

    @Test func repeatedPausesPreserveTheActiveRecordingBudget() async {
        let rig = Rig(
            limits: DictationController.Limits(warningAfter: 8, stopAfter: 12, partialFlushEvery: 2),
            hostFollowsSleepClock: true
        )
        await rig.lockIn()
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 3)
        rig.controller.togglePause()
        rig.clock.advance(by: 60 * 60)
        await rig.settle()
        #expect(rig.cards.presented.isEmpty && rig.controller.isPaused)

        rig.controller.togglePause()
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 5)
        await rig.until { rig.cards.presented.contains(.limitWarning(stopsAfter: 12)) }
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 1)
        rig.controller.togglePause()
        rig.clock.advance(by: 60 * 60)
        await rig.settle()
        #expect(rig.controller.phase == .recording && rig.controller.isPaused)

        rig.controller.togglePause()
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 2)
        await rig.settle()
        #expect(rig.controller.phase == .recording)
        rig.clock.advance(by: 1)
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(rig.controller.phase == .idle && !rig.controller.isPaused)
        #expect(rig.engine.samplesSeen.count == 1)
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aLockedRecordingWarnsAtFiftyNineMinutesAndStopsAtSixty() async {
        let rig = Rig()
        await rig.lockIn()
        await rig.until { rig.clock.sleeperCount == 1 }
        #expect(rig.clock.sleeperCount == 1)

        rig.clock.advance(by: 59 * 60 - 1)
        await rig.settle()
        #expect(rig.pill.notices.isEmpty && rig.controller.phase == .recording)

        rig.clock.advance(by: 1)
        await rig.until { rig.cards.presented == [.limitWarning(stopsAfter: 60 * 60)] }
        #expect(rig.cards.presented == [.limitWarning(stopsAfter: 60 * 60)])
        #expect(rig.controller.phase == .recording && rig.controller.isHandsFree)

        rig.clock.advance(by: 59)
        await rig.settle()
        #expect(rig.controller.phase == .recording)

        rig.clock.advance(by: 1)
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .idle && !rig.controller.isHandsFree)
        #expect(rig.lockEnded.count == 1)
    }

    /// The limit follows the engine that would read the take when it starts, and stays put through a pause, even if a
    /// different engine would read it by then.
    @Test(arguments: [
        (DictationLanguageRequest.english, "parakeet-tdt-v3" as String?, 60),
        (.explicit(.japanese), WhisperEngine.turboID, 20),
        (.auto(candidates: [.english, .japanese]), WhisperEngine.turboID, 20),
        (.auto(candidates: [.english, .german]), "parakeet-tdt-v3", 60),
        // Whisper standing in for a Parakeet that isn't loaded.
        (.english, WhisperEngine.turboID, 20),
        // Nothing prepared: the engine the language asks for.
        (.english, nil, 60),
        (.explicit(.japanese), nil, 20),
        (.auto(candidates: [.english, .japanese]), nil, 20),
    ])
    func theLimitFollowsTheEngineThatReadsTheTake(request: DictationLanguageRequest, reading: String?, minutes: Int) async {
        let rig = Rig(languageRequest: { request }, hostFollowsSleepClock: true)
        rig.engine.readingID = reading
        await rig.lockIn()
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 4 * 60)
        rig.controller.togglePause()
        rig.engine.readingID = minutes == 20 ? EngineHost.defaultEngineID : WhisperEngine.turboID
        rig.clock.advance(by: 2 * 60 * 60)
        await rig.settle()
        #expect(rig.cards.presented.isEmpty && rig.controller.isPaused)

        rig.controller.togglePause()
        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: Double((minutes - 5) * 60 - 1))
        await rig.settle()
        #expect(rig.cards.presented.isEmpty && rig.controller.phase == .recording)

        rig.clock.advance(by: 1)
        await rig.until { !rig.cards.presented.isEmpty }
        #expect(rig.cards.presented == [.limitWarning(stopsAfter: Double(minutes * 60))])
        #expect(rig.cards.presented.first?.header == "One minute left\nRecording stops at \(minutes) minutes")

        await rig.until { rig.clock.sleeperCount == 1 }
        rig.clock.advance(by: 59)
        await rig.settle()
        #expect(rig.controller.phase == .recording)
        rig.clock.advance(by: 1)
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func stoppingEarlyCancelsTheCapTimer() async {
        let rig = Rig()
        await rig.lockIn()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        await rig.settle()
        #expect(rig.clock.sleeperCount == 0)

        rig.clock.advance(by: 30 * 60)
        await rig.settle()
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.inserter.delivered.count == 1)
    }

    @Test func tapDiscardThenSecondPressThenLockNeverLetsTheCancelKillTheNewRecording() async throws {
        let log = CallLog()
        let capture = SlowCapture(log: log, audio: capturedTone())
        let engine = FakeEngine(log: log)
        let store = FakeStore(log: log)
        let clock = FakeClock(start: keyUp)
        let controller = DictationController(
            capture: capture, engine: engine,
            pipeline: DictationPipeline(store: store, archive: FakeArchive(log: log), engine: engine, clock: clock),
            inserter: FakeInserter(log: log), pill: FakePill(log: log), sounds: FakeSounds(log: log), clock: clock,
            cards: FakeCards(log: log)
        )
        // The way the hotkey service delivers a double-tap: all four events, back to back.
        let (events, sink) = AsyncStream.makeStream(of: HotkeyEvent.self)
        sink.yield(.pressed(at: keyDown))
        sink.yield(.discarded(reason: .tooShort))
        sink.yield(.pressed(at: keyDown + 200_000_000))
        sink.yield(.locked(at: keyDown + 200_000_000, trigger: .doubleTap))
        sink.finish()
        await controller.consume(events)

        let capturing = log.all.filter { $0.hasPrefix("capture.") }
        #expect(
            capturing == [
                "capture.start.begin", "capture.start.end", "capture.cancel.begin", "capture.cancel.end",
                "capture.start.begin", "capture.start.end",
            ])
        #expect(capture.failures == 0)
        #expect(capture.running && capture.keyDownAtNanos == keyDown + 200_000_000)
        #expect(controller.phase == .recording && controller.isHandsFree)
        #expect(store.finishes.map(\.0) == [.tooShort])
        #expect(store.handsFreeLock?.1 == .doubleTap)
    }
}

/// Holds a fake capture's start or stop until the test lets it go, so the ordering under test is fixed, not timed.
@MainActor
private final class StartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

/// A capture whose start and cancel really suspend, and that notices any overlap or a second start while running.
@MainActor
private final class SlowCapture: DictationCapturing {
    let log: CallLog
    let audio: CapturedAudio
    private(set) var running = false
    private(set) var busy = false
    private(set) var failures = 0
    private(set) var keyDownAtNanos: UInt64?

    init(log: CallLog, audio: CapturedAudio) {
        self.log = log
        self.audio = audio
    }

    private func work(_ name: String, _ body: () -> Void) async {
        log.add("capture.\(name).begin")
        if busy { failures += 1 }
        busy = true
        try? await Task.sleep(for: .milliseconds(30))
        body()
        busy = false
        log.add("capture.\(name).end")
    }

    func start(keyDownAtNanos: UInt64) async throws {
        await work("start") {
            if running { failures += 1 }
            running = true
            self.keyDownAtNanos = keyDownAtNanos
        }
    }

    func stop() async throws -> CapturedAudio {
        await work("stop") { running = false }
        return audio
    }

    func cancel() async {
        await work("cancel") { running = false }
    }
}

@MainActor
@Suite struct NothingIsLostTests {
    private let shortLimits = DictationController.Limits(warningAfter: 3, stopAfter: 5, partialFlushEvery: 2)

    // MARK: Length limit

    @Test func aHeldRecordingWarnsThenStopsAtTheInjectedLimit() async {
        let rig = Rig(limits: shortLimits)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.clock.sleeperCount == 1 }
        #expect(rig.clock.sleeperCount == 1)

        rig.clock.advance(by: 2.9)
        await rig.settle()
        #expect(rig.cards.presented.isEmpty && rig.controller.phase == .recording)

        rig.clock.advance(by: 0.1)
        await rig.until { rig.cards.presented == [.limitWarning(stopsAfter: 5)] }
        #expect(rig.cards.presented == [.limitWarning(stopsAfter: 5)])
        #expect(rig.cards.presented.first?.header == "One minute left\nRecording stops at 5 seconds")
        #expect(rig.controller.phase == .recording)
        // The second wait is registered off the main actor; moving the clock first would push its deadline past the test.
        await rig.until { rig.clock.sleeperCount == 1 }

        rig.clock.advance(by: 1.9)
        await rig.settle()
        #expect(rig.controller.phase == .recording)

        rig.clock.advance(by: 0.1)
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        await rig.until { rig.controller.phase == .idle }
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .idle)
        // The warning card came down when the recording stopped.
        #expect(rig.log.all.suffix(from: rig.log.index(of: "card.present:limitWarning")!).contains("card.dismiss"))
    }

    @Test func theStandardLimitIsFiftyNineAndSixtyMinutes() {
        #expect(DictationController.Limits.standard.warningAfter == 59 * 60)
        #expect(DictationController.Limits.standard.stopAfter == 60 * 60)
        #expect(DeliveryCard.limitWarning(stopsAfter: 60 * 60).header == "One minute left\nRecording stops at 60 minutes")
    }

    @Test func aReleaseBeforeTheWarningCancelsTheTimer() async {
        let rig = Rig(limits: shortLimits)
        await rig.dictate()
        await rig.settle()
        rig.clock.advance(by: 60)
        await rig.settle()
        #expect(rig.cards.presented.isEmpty && rig.clock.sleeperCount == 0)
    }

    // MARK: Keeping the display awake

    @Test(arguments: ["release", "stop", "cancel", "limit", "micLost", "screenLocked", "screensDidSleep", "willSleep", "quit", "discard"])
    func oneActivityIsHeldWhileRecordingAndNoneAfter(exit: String) async {
        let rig = Rig(limits: shortLimits)
        if exit == "release" || exit == "discard" {
            await rig.controller.handle(.pressed(at: keyDown))
        } else {
            await rig.lockIn()
        }
        #expect(rig.activity.held == 1)
        switch exit {
        case "release": await rig.controller.handle(.released(at: keyUp))
        case "stop": rig.controller.stopHandsFree()
        case "cancel": await rig.controller.cancelHandsFree()
        case "limit":
            await rig.until { rig.clock.sleeperCount >= 1 }
            rig.clock.advance(by: 3)
            await rig.until { rig.clock.sleeperCount >= 1 }
            rig.clock.advance(by: 2)
        case "micLost": rig.capture.interrupt()
        case "quit": _ = await rig.controller.prepareForTermination()
        case "discard": await rig.controller.handle(.discarded(reason: .tooShort))
        case "screenLocked": rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        case "screensDidSleep": rig.workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        default: rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        }
        if exit == "limit" {
            await rig.until { rig.controller.phase != .recording }
            await rig.controller.waitForProcessing()
            await Self.passTheReturnWindow(rig)
        }
        await rig.until { rig.activity.held == 0 && rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(rig.activity.held == 0)
        #expect(rig.activity.peak == 1)
    }

    @Test func pausingLetsTheDisplaySleepAndResumingHoldsItAgain() async {
        let rig = Rig()
        await rig.lockIn()
        rig.controller.togglePause()
        #expect(rig.activity.held == 0)
        rig.controller.togglePause()
        #expect(rig.activity.held == 1)
        rig.controller.togglePause()
        rig.controller.stopHandsFree()
        await rig.controller.waitForProcessing()
        #expect(rig.activity.held == 0 && rig.activity.peak == 1 && rig.activity.taken == 2)
    }

    /// Nobody has touched the Mac for an hour, so the display would sleep over the transcription and hold the text.
    @Test(arguments: ["delivered", "held", "failed", "cancelled", "quit"])
    func aLimitStopStaysAwakeUntilItsTakeEnds(ending: String) async {
        let rig = Rig(limits: shortLimits)
        rig.engine.holds = 1
        await rig.lockIn()
        await Self.reachTheLimit(rig)
        await rig.engine.waitForHeld()
        #expect(rig.activity.held == 1)
        switch ending {
        case "held": rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        case "failed": rig.engine.error = Boom()
        case "cancelled": rig.controller.cancelProcessing()
        case "quit":
            #expect(await rig.controller.prepareForTermination())
            #expect(rig.activity.held == 0)
        default: break
        }
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        // A Return may still be on its way, so the display is kept a little longer. A quit has nothing to wait for.
        #expect(rig.activity.held == (ending == "quit" ? 0 : 1))
        await Self.passTheReturnWindow(rig)
        #expect(rig.activity.held == 0 && rig.activity.peak == 1 && rig.activity.taken == 1)
        // What a quit that was allowed does with the job dies with the process, so only the others are checked.
        if ending != "quit" { #expect(rig.inserter.delivered.isEmpty == (ending != "delivered")) }
    }

    @Test func aTakeStartedWhileALimitStopIsTranscribingSharesItsActivity() async {
        let rig = Rig(limits: shortLimits)
        rig.engine.holds = 1
        await rig.lockIn()
        await Self.reachTheLimit(rig)
        await rig.engine.waitForHeld()
        await rig.lockIn()
        #expect(rig.activity.held == 1)
        // The first take ends while the second is still recording.
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.activity.held == 1 && rig.controller.phase == .recording)
        rig.controller.stopHandsFree()
        await rig.controller.waitForProcessing()
        await Self.passTheReturnWindow(rig)
        #expect(rig.activity.held == 0 && rig.activity.peak == 1 && rig.activity.taken == 1)
    }

    @Test func aTakeStoppedWhileALimitStopIsStillTranscribingLeavesItAwake() async {
        let rig = Rig(limits: shortLimits)
        rig.engine.holds = 1
        await rig.lockIn()
        await Self.reachTheLimit(rig)
        await rig.engine.waitForHeld()
        await rig.lockIn()
        rig.controller.stopHandsFree()
        #expect(rig.activity.held == 1)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        await Self.passTheReturnWindow(rig)
        #expect(rig.activity.held == 0 && rig.activity.peak == 1)
    }

    @Test(arguments: ["lock", "micLost", "quit"])
    func nothingStaysHeldWhenATakeEndsWhileCaptureIsStillStarting(event: String) async {
        let rig = Rig()
        var quitting: Task<Bool, Never>?
        rig.capture.duringStart = {
            switch event {
            case "lock": rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
            case "micLost": rig.capture.interrupt()
            default: quitting = Task { await rig.controller.prepareForTermination() }
            }
            for _ in 0..<5 { await Task.yield() }
        }
        await rig.controller.handle(.pressed(at: keyDown))
        _ = await quitting?.value
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(rig.activity.taken == 1 && rig.activity.held == 0 && rig.activity.peak == 1)
    }

    private static func passTheReturnWindow(_ rig: Rig) async {
        guard rig.activity.held > 0 else { return }
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 2)
        await rig.until { rig.activity.held == 0 }
    }

    private static func reachTheLimit(_ rig: Rig) async {
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 3)
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 2)
        await rig.until { rig.controller.phase != .recording }
    }

    @Test func aFailedStartHoldsNothing() async {
        let rig = Rig()
        rig.capture.startError = Boom()
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.activity.held == 0 && rig.activity.taken == 0)
    }

    // MARK: Saving a recording as it goes

    @Test func aLongUnsavedTailIsCopiedThirtySecondsAtATime() async {
        let rig = Rig(limits: shortLimits, partials: true)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.clock.sleeperCount >= 2 }
        rig.capture.available = 16_000 * 75
        rig.clock.advance(by: 2)
        await rig.until { rig.log.contains("archive.partial:240000") && rig.clock.sleeperCount >= 2 }
        #expect(rig.log.all.filter { $0.hasPrefix("archive.partial") } == ["archive.partial:480000", "archive.partial:480000", "archive.partial:240000"])
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
    }

    @Test func aRecordingInProgressIsSavedInPiecesAndTheCopyGoesWhenItEnds() async {
        let rig = Rig(limits: shortLimits, partials: true)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.clock.sleeperCount >= 2 }
        rig.capture.available = 16_000
        rig.clock.advance(by: 2)
        await rig.until { rig.log.contains("archive.partial:16000") && rig.clock.sleeperCount >= 2 }
        #expect(rig.log.contains("archive.partial:16000") && rig.clock.sleeperCount >= 2)

        rig.capture.available = 40_000
        rig.clock.advance(by: 2)
        await rig.until { rig.log.contains("archive.partial:24000") }
        // Only what the first piece didn't have.
        #expect(rig.log.contains("archive.partial:24000"))

        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.clock.sleeperCount == 0)
    }

    @Test func discardingARecordingDropsItsInProgressCopy() async {
        let rig = Rig(limits: shortLimits, partials: true)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.log.contains("archive.discardPartial"))
        #expect(rig.store.finishes.map(\.0) == [.cancelled])
    }

    @Test func updaterGatePreservesInterruptedAudioUntilWorkCanResume() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        let gate = Rig.Counter()
        rig.controller.canStartRecording = { gate.count == 1 }
        await rig.controller.insertInterrupted()
        #expect(!rig.log.contains("engine.transcribe") && rig.inserter.delivered.isEmpty)
        gate.count = 1
        await rig.controller.insertInterrupted()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func deletingATakeDropsItsMicDisconnectCardSoItsAudioCannotBeInsertedAfterwards() async throws {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        let id = try #require(rig.store.start?.id)
        #expect(rig.cards.presented.last?.kind == .micDisconnected)
        let dismissals = { rig.log.all.filter { $0 == "card.dismiss" }.count }
        let before = dismissals()

        // Another take's delete leaves the card alone.
        rig.controller.discardPending(for: "someone-else")
        #expect(dismissals() == before)

        rig.controller.discardPending(for: id)
        #expect(dismissals() == before + 1)
        await rig.controller.insertInterrupted()
        await rig.controller.discardInterrupted()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(!rig.log.contains("engine.transcribe"))
    }

    @Test func deletingACancelledTakeDropsItsUndoAudio() async throws {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        let id = try #require(rig.store.start?.id)
        rig.controller.discardPending(for: id)
        await rig.controller.undoCancel()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(!rig.log.contains("engine.transcribe"))
    }

    private func pastedResult(id: Int? = 1) -> DeliveryResult {
        DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 42), finalText: " Hello world.",
            verificationID: id
        )
    }

    private func copyCardResult() -> DeliveryResult {
        DeliveryResult(method: .clipboardOnly, outcome: .unknown, focusMoved: false, target: nil, finalText: "Hello world.")
    }

    @Test func deletingATakeDismissesItsCopyCardButAnotherIDLeavesIt() async throws {
        let rig = Rig()
        rig.inserter.result = copyCardResult()
        await rig.dictate()
        let id = try #require(rig.store.start?.id)
        #expect(rig.cards.presented.last?.transcript != nil)
        let dismissals = { rig.log.all.filter { $0 == "card.dismiss" }.count }
        let before = dismissals()
        rig.controller.discardPending(for: "someone-else")
        #expect(dismissals() == before)
        rig.controller.discardPending(for: id)
        #expect(dismissals() == before + 1)
        rig.controller.discardPending(for: id)
        #expect(dismissals() == before + 1)
    }

    @Test func deletingATakeLeavesAnotherTakesReplacementCardAlone() async throws {
        let rig = Rig()
        rig.inserter.result = copyCardResult()
        await rig.dictate()
        let id = try #require(rig.store.start?.id)
        // Something else (recovery) replaces the card through the shared presenter.
        rig.cards.present(.cancelled(), takeID: "other", actions: [:])
        let dismissals = { rig.log.all.filter { $0 == "card.dismiss" }.count }
        let before = dismissals()
        rig.controller.discardPending(for: id)
        #expect(dismissals() == before)
        rig.controller.discardPending(for: "other")
        #expect(dismissals() == before + 1)
    }

    @Test func aFailedDeleteLiftsTheSuppressionSoTheTakesCardIsStillRaised() async throws {
        let rig = Rig()
        rig.inserter.result = copyCardResult()
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        rig.controller.discardPending(for: id)
        #expect(rig.controller.wasDiscarded(id))
        // The row delete threw: the take is still in History.
        rig.controller.restoreDiscarded(id)
        #expect(!rig.controller.wasDiscarded(id))
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.cards.presented.contains { $0.transcript != nil })
    }

    @Test func aDeletedTakeStaysRememberedThroughManyLaterDeletes() {
        let rig = Rig()
        rig.controller.discardPending(for: "first")
        for n in 0..<100 { rig.controller.discardPending(for: "later-\(n)") }
        #expect(rig.controller.wasDiscarded("first"))
        // Still bounded: the oldest goes only past the cap.
        for n in 100..<1100 { rig.controller.discardPending(for: "later-\(n)") }
        #expect(!rig.controller.wasDiscarded("first") && rig.controller.wasDiscarded("later-1099"))
    }

    @Test func pasteLastRaisesNoCardForATakeBeingDeletedButDoesForOthers() async throws {
        let rig = Rig()
        let result = copyCardResult()
        rig.controller.discardPending(for: "gone")
        rig.controller.presentPasteLastCard(for: result, transcript: "Hello world.", takeID: "gone")
        #expect(rig.cards.presented.isEmpty)
        rig.controller.presentPasteLastCard(for: result, transcript: "Hello world.", takeID: "kept")
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
        #expect(rig.cards.owner == "kept")
    }

    @Test func theCopiedCardFollowsTheChoiceToGoOnWithoutAccessibility() {
        let rig = Rig()
        let result = DeliveryResult(
            method: .clipboardOnly, outcome: .unknown, focusMoved: false, target: nil, finalText: "Hi.", needsAccessibility: true)
        rig.controller.copyOnly = { true }
        rig.controller.presentPasteLastCard(for: result, transcript: "Hi.", takeID: "a")
        #expect(rig.cards.presented.last == .needsAccessibility("Hi.", copyOnly: true))
    }

    @Test func pasteLastOffersTheScreenAwayCardForAHeldResult() async throws {
        let rig = Rig()
        let held = DeliveryResult(
            method: .none, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: false, target: nil, finalText: "Hello world.")
        rig.controller.presentPasteLastCard(for: held, transcript: "Hello world.", takeID: "a")
        #expect(rig.cards.presented.last == DeliveryCard.screenAway("Hello world."))
    }

    @Test func aFullyHeldTakeCopiesTheCleanTranscriptNotTheFieldFormattedText() async throws {
        let rig = Rig()
        let held = DeliveryResult(
            method: .none, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: false, target: nil, finalText: "\n- Hello world.")
        rig.controller.presentPasteLastCard(for: held, transcript: "Hello world.", takeID: "a")
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
        #expect(rig.cards.presented.last?.transcript?.hasPrefix("\n") == false)
    }

    @Test func pasteLastOffersOnlyTheRestOfAPartiallyHeldPaste() async throws {
        let rig = Rig()
        var held = DeliveryResult(
            method: .paste, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: false, target: nil, finalText: "Hello world.")
        held.untypedText = "world."
        rig.controller.presentPasteLastCard(for: held, transcript: "Hello world.", takeID: "a")
        #expect(rig.cards.presented.last == DeliveryCard.screenAway("world.", partial: true))
        #expect(rig.cards.presented.last?.transcript == "world.")
    }

    @Test func pasteLastOffersNothingToCopyWhenEveryPartWentIn() async throws {
        let rig = Rig()
        var held = DeliveryResult(
            method: .paste, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: false, target: nil, finalText: "Hello world.")
        held.untypedText = ""
        rig.controller.presentPasteLastCard(for: held, transcript: "Hello world.", takeID: "a")
        #expect(rig.cards.presented.last == DeliveryCard.pastedUnconfirmed)
        var partial = DeliveryResult(
            method: .paste, outcome: .partialPaste, focusMoved: false, target: nil, finalText: "Hello world.")
        partial.untypedText = ""
        rig.controller.presentPasteLastCard(for: partial, transcript: "Hello world.", takeID: "b")
        #expect(rig.cards.presented.last == DeliveryCard.pastedUnconfirmed)
    }

    @Test func aSuppressedCardStillBringsThePillDown() async throws {
        let rig = Rig()
        rig.inserter.result = copyCardResult()
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        rig.controller.discardPending(for: id)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.log.all.last == "pill.hide")
        #expect(rig.controller.phase == .idle)
    }

    @Test func aTakeDeletedBeforeItsCardExistsNeverPresentsOne() async throws {
        let rig = Rig()
        rig.inserter.result = copyCardResult()
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        rig.controller.discardPending(for: id)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(!rig.cards.presented.contains { $0.transcript != nil })
    }

    @Test func deletingATakeDropsItsDeferredVerdictCardSoItIsNeverShown() async throws {
        let rig = Rig()
        rig.inserter.result = pastedResult()
        await rig.dictate()
        let id = try #require(rig.store.start?.id)
        await rig.controller.handle(.pressed(at: keyDown + 1))
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.until { rig.store.verdicts.map(\.outcome) == ["not landed"] }
        rig.controller.discardPending(for: id)
        rig.inserter.result = pastedResult(id: 2)
        await rig.controller.handle(.released(at: keyUp + 1))
        await rig.controller.waitForProcessing()
        await rig.settle()
        #expect(!rig.cards.presented.contains(.notLanded(" Hello world.")))
    }

    @Test func aReadBackThatEndsAfterTheTakeWasDeletedPresentsNothing() async throws {
        let rig = Rig()
        rig.inserter.result = pastedResult()
        await rig.dictate()
        let id = try #require(rig.store.start?.id)
        rig.controller.discardPending(for: id)
        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.settle()
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.store.verdicts.isEmpty)
    }

    @Test func aTakeIsMarkedInsertingFromTheCardsInsertUntilItsJobEnds() async throws {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        let id = try #require(rig.store.start?.id)
        #expect(!rig.controller.isInserting(id))
        let gate = StartGate()
        rig.inserter.deliverGate = gate
        let inserting = Task { await rig.controller.insertInterrupted() }
        await rig.until { rig.controller.isInserting(id) && rig.inserter.delivered.count == 1 }
        #expect(rig.controller.isInserting(id))
        #expect(!rig.controller.isInserting("someone-else"))
        gate.open()
        await inserting.value
        #expect(!rig.controller.isInserting(id))
    }

    // MARK: Microphone lost

    @Test(arguments: [true, false], [true, false])
    func aMicrophoneLostDuringStartupStillOffersTheSavedTake(duringCaptureStart: Bool, prepared: Bool) async {
        let rig = Rig()
        rig.capture.isPrepared = prepared
        let interrupt: @MainActor @Sendable () async -> Void = {
            rig.capture.interrupt()
            rig.capture.interrupt()
            await rig.settle()
        }
        if duringCaptureStart { rig.capture.duringStart = interrupt } else { rig.store.duringBegin = interrupt }

        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.cards.presented == [.micDisconnected(seconds: 2)] }

        #expect(rig.cards.presented == [.micDisconnected(seconds: 2)])
        #expect(rig.controller.phase == .idle)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        #expect(rig.log.contains("store.recordCapture"))
        #expect(rig.inserter.delivered.isEmpty && !rig.log.contains("engine.transcribe"))
        #expect(rig.finishedAttempts.count == 1)
        #expect(rig.clock.sleeperCount == 0)

        await rig.controller.handle(.released(at: keyUp))
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        rig.capture.duringStart = nil
        rig.store.duringBegin = nil
        rig.cards.click(.insert)
        await rig.until { !rig.inserter.delivered.isEmpty }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world.", "Hello world."])
    }

    @Test func aFailedStartDoesNotLeaveADisconnectForTheNextTake() async {
        let rig = Rig()
        rig.capture.duringStart = {
            rig.capture.interrupt()
            await rig.settle()
        }
        rig.capture.startError = CaptureError.noInputDevice
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .idle)
        #expect(rig.cards.presented.isEmpty && !rig.log.contains("capture.stop"))
        #expect(rig.store.finishes.map(\.0) == [.failed])
        rig.capture.duringStart = nil
        rig.capture.startError = nil
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.cards.presented.isEmpty)
    }

    @Test(arguments: [true, false], [true, false])
    func aLostMicrophoneRecoversTheSavedPartialWhenFinalizationFails(throwsOnStop: Bool, insert: Bool) async throws {
        let dir = TestScratch.folder("mouthtype-interruption")
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive)
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        let samples = capturedTone().samples
        try archive.appendPartial(samples: samples, id: id)
        rig.capture.stopError = throwsOnStop ? Boom() : nil
        rig.capture.audio.samples = []

        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }

        #expect(rig.cards.presented.last == .micDisconnected(seconds: 2))
        #expect(rig.inserter.delivered.isEmpty && !rig.log.contains("engine.transcribe"))
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.store.capture?.audioPath == archive.url(for: id).path)
        let restored = try? archive.read(id: id)
        #expect(restored?.count == samples.count)

        if insert {
            rig.cards.click(.insert)
            await rig.until { !rig.inserter.delivered.isEmpty }
            await rig.controller.waitForProcessing()
            #expect(rig.inserter.delivered == ["Hello world."])
        } else {
            await rig.controller.discardInterrupted()
            await rig.controller.insertInterrupted()
            await rig.controller.handle(.released(at: keyUp))
            #expect(rig.inserter.delivered.isEmpty && !rig.log.contains("engine.transcribe"))
            #expect(rig.store.finishes.map(\.0) == [.failed, .cancelled])
        }
    }

    @Test func failedPartialRecoveryKeepsTheOriginalFile() async throws {
        let dir = TestScratch.folder("mouthtype-interruption")
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive)
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        try FileManager.default.createDirectory(at: archive.directory, withIntermediateDirectories: true)
        let original = Data("incomplete WAV".utf8)
        try original.write(to: archive.partialURL(for: id))
        rig.capture.stopError = Boom()

        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }

        #expect(try Data(contentsOf: archive.partialURL(for: id)) == original)
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.cards.presented.isEmpty && rig.inserter.delivered.isEmpty)
        #expect(rig.pill.messages.last?.detail == "No audio could be recovered")
    }

    @Test(arguments: ["archive", "recordCapture"])
    func terminationRefusesFailedPreservationAndRetriesTheRetainedAudioWithoutStoppingTwice(failure: String) async {
        let archive = RetryArchive()
        let rig = Rig(archive: archive)
        await rig.controller.handle(.pressed(at: keyDown))
        if failure == "archive" { archive.setFailing(true) } else { rig.store.failing.insert(failure) }
        #expect(!(await rig.controller.prepareForTermination()))
        #expect(rig.inserter.delivered.isEmpty)
        await rig.controller.handle(.pressed(at: keyUp + 1))
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
        archive.setFailing(false)
        rig.store.failing.removeAll()
        #expect(await rig.controller.prepareForTermination())
        #expect(archive.attempts == 2)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func terminationPreservesTheWholeActiveTakeBeforeTheFirstPartialFlush() async throws {
        let dir = TestScratch.folder("mouthtype-quit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, quietAudio: true, storeWriter: TranscriptStoreWriter(store: store))
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: id).path))
        #expect(await rig.controller.prepareForTermination())
        #expect(try archive.read(id: id).count == capturedTone().samples.count)
        let row = try #require(try store.dictation(id: id))
        #expect(row.status == .recorded && row.audioPath == archive.url(for: id).path)
        #expect(try DictationRecovery.saved(store: store, archive: archive, launchedAt: FakeClock.wall.addingTimeInterval(60)).map(\.id) == [id])
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        #expect(!rig.log.contains("engine.transcribe") && rig.inserter.delivered.isEmpty)
        #expect(rig.log.contains("audio.restore"))
        #expect(await rig.controller.prepareForTermination())
        await rig.controller.handle(.pressed(at: keyDown + 1))
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == 1)
        #expect(rig.clock.sleeperCount == 0)
    }

    @Test func aTakeCutOffByQuitIsOfferedByTheNextLaunchScanAndThenEnded() async throws {
        let dir = TestScratch.folder("mouthtype-quit-relaunch")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, quietAudio: true, storeWriter: TranscriptStoreWriter(store: store))
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        #expect(await rig.controller.prepareForTermination())

        let relaunch = FakeClock.wall.addingTimeInterval(60)
        let scan = try DictationRecovery.scan(store: store, archive: archive, now: relaunch, launchedAt: relaunch)

        #expect(scan.newest?.id == id && scan.olderCount == 0 && scan.lostCount == 0)
        let row = try #require(try store.dictation(id: id))
        #expect(row.status == .failed && row.errorMessage == DictationRecovery.interruptedMessage)
        let again = try DictationRecovery.scan(store: store, archive: archive, now: relaunch, launchedAt: relaunch)
        #expect(again.newest == nil)
    }

    @Test(arguments: ["archive", "recordCapture"])
    func terminationRetriesUnsavedQueuedAudioBeforeAllowingQuit(failure: String) async throws {
        let archive = RetryArchive()
        let rig = Rig(archive: archive)
        rig.engine.holds = 1
        defer { rig.engine.releaseHeld() }
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1))
        let queuedID = try #require(rig.store.start?.id)
        if failure == "archive" { archive.setFailing(true) } else { rig.store.failing.insert("recordCapture") }
        await rig.controller.handle(.released(at: keyUp + 2))
        await rig.until { rig.log.all.filter { $0 == "store.recordCapture" }.count == 2 }
        #expect(!(await rig.controller.prepareForTermination()))
        archive.setFailing(false)
        rig.store.failing.removeAll()
        #expect(await rig.controller.prepareForTermination())
        #expect(archive.savedIDs.contains(queuedID))
        #expect(archive.attempts >= 4)
        #expect(rig.store.capture?.audioPath == "/virtual/audio/\(queuedID).wav")
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty && rig.engine.samplesSeen.count == 1)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 2)
    }

    @Test func terminationAllowsQuitAfterStopFailsWithoutDeletingAnUnreadablePartial() async throws {
        let directory = TestScratch.folder("mouthtype-quit-lost-input")
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = AudioArchive(supportDirectory: directory)
        let rig = Rig(archive: archive)
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        let partial = archive.partialURL(for: id)
        try FileManager.default.createDirectory(at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
        let damaged = Data(repeating: 7, count: 80)
        try damaged.write(to: partial)
        rig.capture.stopError = Boom()
        #expect(await rig.controller.prepareForTermination())
        #expect(rig.controller.phase == .idle && rig.store.finishes.last?.0 == .failed)
        #expect(try Data(contentsOf: partial) == damaged)
        #expect(rig.inserter.delivered.isEmpty)
        #expect(await rig.controller.prepareForTermination())
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
    }

    @Test(arguments: [false, true])
    func terminationWithUnavailableHistoryStillArchivesTheActualAudio(missingStore: Bool) async throws {
        let directory = TestScratch.folder("mouthtype-quit-no-history")
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = AudioArchive(supportDirectory: directory)
        let rig = Rig(withStore: !missingStore, archive: archive)
        if !missingStore { rig.store.failing.insert("begin") }
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(await rig.controller.prepareForTermination())
        let files = try FileManager.default.contentsOfDirectory(at: archive.url(for: "probe").deletingLastPathComponent(), includingPropertiesForKeys: nil)
        #expect(files.count == 1)
        let saved = try #require(files.first)
        #expect(try AudioArchive.read(contentsOf: saved).count == capturedTone().samples.count)
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test func terminationStillRequiresTheWavWhenHistoryIsUnavailable() async {
        let archive = RetryArchive()
        let rig = Rig(withStore: false, archive: archive)
        await rig.controller.handle(.pressed(at: keyDown))
        archive.setFailing(true)
        #expect(!(await rig.controller.prepareForTermination()))
        #expect(archive.savedIDs.isEmpty)
        archive.setFailing(false)
        #expect(await rig.controller.prepareForTermination())
        #expect(archive.savedIDs.count == 1 && archive.attempts == 2)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
    }

    @Test func terminationCanCloseAnEmptyCaptureWithoutInventingSavedAudio() async {
        var empty = capturedTone()
        empty.samples = []
        empty.audioMs = 0
        let rig = Rig(audio: empty)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(await rig.controller.prepareForTermination())
        #expect(rig.store.finishes.last?.0 == .empty)
        #expect(!rig.log.contains("archive.write") && !rig.log.contains("engine.transcribe"))
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
    }

    @Test func terminationPreservesAnActiveTakeAndQueuedCapturesWithoutWaitingForTheEarlierModel() async throws {
        let dir = TestScratch.folder("mouthtype-queued-quit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1))
        await rig.controller.handle(.released(at: keyUp + 2))
        await rig.until { (try? store.unfinished(from: .distantPast, before: .distantFuture).filter { $0.audioPath != nil }.count) == 2 }
        await rig.controller.handle(.pressed(at: keyUp + 3))
        #expect(await rig.controller.prepareForTermination())
        let beforeRestart = try store.unfinished(from: .distantPast, before: .distantFuture)
        #expect(beforeRestart.count == 3 && beforeRestart.allSatisfy { $0.audioPath != nil })
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        let saved = try DictationRecovery.saved(store: store, archive: archive, launchedAt: FakeClock.wall.addingTimeInterval(60))
        #expect(saved.count == 3)
        for item in saved { #expect(try archive.read(id: item.id).count == capturedTone().samples.count) }
        #expect(rig.engine.samplesSeen.count == 1 && rig.inserter.delivered.isEmpty)
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 3)
    }

    @Test func terminationDoesNotWaitForAStalledModelOrAllowItsLatePaste() async {
        let rig = Rig()
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(await rig.controller.prepareForTermination())
        #expect(rig.log.contains("store.recordCapture"))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.isEmpty)
    }

    @Test func terminationDuringCaptureStartupWaitsForRegistrationAndKeepsTheTail() async throws {
        let rig = Rig()
        rig.controller.terminationWait = .seconds(600)
        var completion: Task<Bool, Never>?
        rig.capture.duringStart = {
            completion = Task { await rig.controller.prepareForTermination() }
            await rig.settle()
            #expect(!rig.log.contains("capture.stop"))
        }
        await rig.controller.handle(.pressed(at: keyDown))
        let pending = try #require(completion)
        #expect(await pending.value)
        #expect(rig.log.contains("store.recordCapture"))
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
        #expect(rig.clock.sleeperCount == 0)
        rig.capture.duringStart = nil
    }

    @Test func interruptedAudioStaysReachableAfterANewerCanceledCardWithoutExposingAnActiveTake() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-saved-interruption-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        let launch = FakeClock.wall.addingTimeInterval(-60)
        await rig.controller.handle(.pressed(at: keyDown))
        let active = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        #expect(try DictationRecovery.saved(store: store, archive: archive, launchedAt: launch).isEmpty)
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        #expect(try DictationRecovery.saved(store: store, archive: archive, launchedAt: launch).map(\.id) == [active])
        await rig.controller.handle(.pressed(at: keyDown + 1))
        #expect(try DictationRecovery.saved(store: store, archive: archive, launchedAt: launch).map(\.id) == [active])
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(rig.cards.presented.last?.kind == .cancelled)
        let saved = try DictationRecovery.saved(store: store, archive: archive, launchedAt: launch)
        #expect(saved.map(\.id) == [active])
        #expect(try archive.read(id: active).count == capturedTone().samples.count)
        #expect(rig.inserter.delivered.isEmpty && !rig.log.contains("engine.transcribe"))
        _ = try DictationRecovery.scan(store: store, archive: archive, now: FakeClock.wall.addingTimeInterval(60), launchedAt: FakeClock.wall.addingTimeInterval(60))
        #expect(try DictationRecovery.saved(store: store, archive: archive, launchedAt: FakeClock.wall.addingTimeInterval(60)).map(\.id) == [active])
    }

    @Test func aLostMicrophoneKeepsTheAudioAndOffersInsertOrDiscard() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }

        let card = rig.cards.presented.last
        #expect(card == .micDisconnected(seconds: 2))
        #expect(card?.header == "Microphone disconnected\n2 seconds recorded")
        #expect(card?.actions == [.insert, .discard])
        let log = rig.log.all
        // The audio is on disk and the row says so before the card shows.
        #expect(log.firstIndex(of: "store.recordCapture")! < log.firstIndex(of: "card.present:micDisconnected")!)
        #expect(rig.controller.phase == .idle && rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.map(\.0) == [.failed] && rig.log.contains("sound.error"))

        // The key coming up afterwards has nothing left to stop.
        await rig.controller.handle(.released(at: keyUp))
        #expect(rig.log.all.filter { $0 == "capture.stop" }.count == 1)
    }

    @Test func insertDeliversWhatWasCapturedThroughTheNormalPath() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        rig.cards.click(.insert)
        // Processing can finish before the poll sees it, so delivery counts too.
        await rig.until { rig.controller.phase == .processing || !rig.inserter.delivered.isEmpty }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.store.insertion?.finalText == "Hello world.")
        #expect(rig.controller.phase == .idle)
        #expect(rig.log.all.filter { $0 == "archive.write" }.count == 1)
    }

    @Test func discardEndsTheRowCancelled() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        rig.cards.click(.discard)
        await rig.until { rig.store.finishes.map(\.0) == [.failed, .cancelled] }
        #expect(rig.store.finishes.map(\.0) == [.failed, .cancelled])
        #expect(rig.inserter.delivered.isEmpty && !rig.log.contains("engine.transcribe"))
        // A second click on a card that's gone does nothing.
        await rig.controller.insertInterrupted()
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test func aLostMicrophoneWithNothingCapturedFailsTheRow() async {
        let rig = Rig(
            audio: CapturedAudio(
                samples: [], sampleRate: 16_000, deviceUID: nil, deviceName: nil, deviceTransport: "usb",
                firstSampleMs: nil, firstNonzeroMs: nil, captureStartMs: 0, audioMs: 0
            ))
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        #expect(rig.store.finishes.map(\.0) == [.failed])
        #expect(rig.cards.presented.isEmpty)
        #expect(rig.pill.messages.first?.headline == "Microphone disconnected")
        #expect(rig.controller.phase == .idle)
    }

    @Test func aLostMicrophoneWhileLockedEndsTheLock() async {
        let rig = Rig()
        await rig.lockIn()
        rig.capture.interrupt()
        await rig.until { rig.cards.presented.last?.kind == .micDisconnected }
        #expect(!rig.controller.isHandsFree && rig.lockEnded.count == 1)
        #expect(rig.cards.presented.last?.kind == .micDisconnected)
    }

    @Test func aSavedRecordingStillInsertsWhileANewOneIsBeingSpoken() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.handle(.pressed(at: keyDown + 50))
        #expect(rig.controller.phase == .recording)
        rig.cards.click(.insert)
        await rig.until { !rig.inserter.delivered.isEmpty }
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.controller.phase == .recording)
    }
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct QuietRecordingLifecycleTests {
    @Test func startCueFinishesBeforeMuteWithoutDelayingCapture() async throws {
        let rig = Rig(quietAudio: true)
        rig.sounds.startCueDuration = 0.2
        rig.sounds.isStartCuePlaying = true
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.log.contains("capture.start"))
        #expect(rig.log.contains("sound.start"))
        #expect(!rig.log.contains("audio.quiet"))
        await rig.settle()
        rig.clock.advance(by: 0.2)
        await rig.settle()
        #expect(!rig.log.contains("audio.quiet"))
        rig.sounds.isStartCuePlaying = false
        rig.clock.advance(by: 0.05)
        await rig.until { rig.log.contains("audio.quiet") }
        #expect(rig.log.all.filter { $0 == "audio.quiet" }.count == 1)
        let sound = try #require(rig.log.index(of: "sound.start"))
        let mute = try #require(rig.log.index(of: "audio.quiet"))
        #expect(sound < mute)
        await rig.controller.handle(.discarded(reason: .tooShort))
    }

    @Test(arguments: [HotkeyEvent.released(at: keyUp), .cancelled(reason: .escape), .discarded(reason: .tooShort)])
    func endingBeforeCueCompletionNeverMutesLater(_ event: HotkeyEvent) async {
        let rig = Rig(quietAudio: true)
        rig.sounds.startCueDuration = 0.2
        rig.sounds.isStartCuePlaying = true
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.settle()
        await rig.controller.handle(event)
        await rig.controller.waitForProcessing()
        rig.sounds.isStartCuePlaying = false
        rig.clock.advance(by: 1)
        await rig.settle()
        #expect(!rig.log.contains("audio.quiet"))
    }

    @Test func olderCueDelayCannotMuteANewerTake() async {
        let rig = Rig(quietAudio: true)
        rig.sounds.startCueDuration = 0.2
        rig.sounds.isStartCuePlaying = true
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.settle()
        await rig.controller.handle(.discarded(reason: .tooShort))
        rig.sounds.startCueDuration = 0.5
        await rig.controller.handle(.pressed(at: keyUp + 1_000_000_000))
        await rig.settle()
        rig.clock.advance(by: 0.2)
        await rig.settle()
        #expect(!rig.log.contains("audio.quiet"))
        rig.sounds.isStartCuePlaying = false
        rig.clock.advance(by: 0.3)
        await rig.until { rig.log.contains("audio.quiet") }
        #expect(rig.log.all.filter { $0 == "audio.quiet" }.count == 1)
        await rig.controller.handle(.discarded(reason: .tooShort))
    }

    @Test func cueThatDoesNotFinishSkipsMuteAfterBoundedWait() async {
        let rig = Rig(quietAudio: true)
        rig.sounds.startCueDuration = 0.2
        rig.sounds.isStartCuePlaying = true
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.settle()
        rig.clock.advance(by: 0.2)
        await rig.settle()
        for _ in 0..<20 {
            rig.clock.advance(by: 0.05)
            await rig.settle()
        }
        rig.sounds.isStartCuePlaying = false
        rig.clock.advance(by: 5)
        await rig.settle()
        #expect(!rig.log.contains("audio.quiet"))
        await rig.controller.handle(.discarded(reason: .tooShort))
    }

    @Test(arguments: [HotkeyEvent.released(at: keyUp), .cancelled(reason: .escape), .discarded(reason: .tooShort)])
    func restoresAtCaptureEndBeforeProcessing(_ event: HotkeyEvent) async throws {
        let rig = Rig(quietAudio: true)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.log.contains("audio.quiet"))
        #expect(!rig.log.contains("audio.restore"))
        await rig.controller.handle(event)
        await rig.controller.waitForProcessing()
        #expect(rig.log.all.filter { $0 == "audio.quiet" }.count == 1)
        #expect(rig.log.all.filter { $0 == "audio.restore" }.count == 1)
        if let stop = rig.log.index(of: "capture.stop"), let restore = rig.log.index(of: "audio.restore") {
            #expect(restore > stop)
        }
        if let restore = rig.log.index(of: "audio.restore"), let transcribe = rig.log.index(of: "engine.transcribe") {
            #expect(restore < transcribe)
        }
    }

    @Test func failedStartNeverQuietsAndFailedStopRestores() async {
        let start = Rig(quietAudio: true)
        start.capture.startError = Boom()
        await start.controller.handle(.pressed(at: keyDown))
        #expect(!start.log.contains("audio.quiet"))
        let stop = Rig(quietAudio: true)
        stop.capture.stopError = Boom()
        await stop.controller.handle(.pressed(at: keyDown))
        await stop.controller.handle(.released(at: keyUp))
        await stop.controller.waitForProcessing()
        #expect(stop.log.all.filter { $0 == "audio.restore" }.count == 1)
    }

    @Test func olderProcessingFailureDoesNotRestoreANewerRecording() async {
        let rig = Rig(quietAudio: true)
        rig.engine.holds = 1
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("engine.transcribe") }
        await rig.controller.handle(.pressed(at: keyUp + 1_000_000_000))
        rig.engine.error = Boom()
        rig.engine.releaseHeld()
        await rig.until { rig.finishedAttempts.count == 1 }
        #expect(rig.controller.phase == .recording)
        #expect(rig.log.all.filter { $0 == "audio.quiet" }.count == 2)
        #expect(rig.log.all.filter { $0 == "audio.restore" }.count == 1)
        await rig.controller.handle(.discarded(reason: .tooShort))
        #expect(rig.log.all.filter { $0 == "audio.restore" }.count == 2)
    }

    @Test func interruptionAndLengthLimitRestore() async {
        let rig = Rig(quietAudio: true)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.log.contains("audio.restore") }
        #expect(rig.log.all.filter { $0 == "audio.restore" }.count == 1)
        let limited = Rig(limits: .init(warningAfter: 1, stopAfter: 2, partialFlushEvery: 5), quietAudio: true)
        await limited.controller.handle(.pressed(at: keyDown))
        await limited.until { limited.clock.sleeperCount > 0 }
        limited.clock.advance(by: 1)
        await limited.until { limited.clock.sleeperCount > 0 }
        limited.clock.advance(by: 1)
        await limited.until { limited.log.contains("audio.restore") }
        await limited.controller.waitForProcessing()
        #expect(limited.log.all.filter { $0 == "audio.restore" }.count == 1)
    }
}

@MainActor
@Suite struct SendAfterInsertControllerTests {
    @Test func aNormalTakeAsksForOneReturnAfterDelivery() async {
        let rig = Rig()
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.count == 1)
        #expect(rig.inserter.returnsPressed.first?.finalText == "Hello world.")
    }

    /// The controller asks for no Return at all, so an app on the send list gets none.
    @Test func aSoftTakeIsDeliveredAndAsksForNoReturn() async {
        #expect(AudioFeatures.compute(samples: capturedSoft().samples).quiet)
        let rig = Rig(audio: capturedSoft())
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }

    @Test func softSpeechBehindClicksIsDelivered() async {
        let rig = Rig(audio: capturedClicksThenSoft())
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func undoNeverAsksForAReturn() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.settle()
        await rig.controller.undoCancel()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }

    @Test func aSavedInterruptedTakeNeverAsksForAReturn() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.insertInterrupted()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }
}

@MainActor
@Suite struct SpokenToneControllerTests {
    private let tone = SpokenTone()

    @Test func aLeadingPhraseIsCutAndTheTakeUsesItsTone() async {
        let rig = Rig(spokenTone: tone)
        rig.engine.texts = ["Casual mode, See you at six."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["See you at six"])
        #expect(rig.store.insertion?.cleanup?.style == "casual")
    }

    @Test func veryCasualAndFormalPhrasesNameTheirTones() async {
        let loud = Rig(spokenTone: tone)
        loud.engine.texts = ["Very casual mode: See you at six."]
        await loud.dictate()
        #expect(loud.inserter.delivered == ["see you at six"])
        #expect(loud.store.insertion?.cleanup?.style == "veryCasual")
        var styles = AppCleanupStyles()
        try? styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: StylePreset.casual.options)
        let configured = styles
        let formal = Rig(appStyles: { configured }, spokenTone: tone)
        formal.engine.texts = ["formal mode, see you at six."]
        await formal.dictate()
        #expect(formal.inserter.delivered == ["See you at six."])
        #expect(formal.store.insertion?.cleanup?.style == "formal")
    }

    @Test func theSpokenToneBeatsTheAppsToneForThatTakeOnly() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: StylePreset.veryCasual.options)
        let configured = styles
        let rig = Rig(appStyles: { configured }, spokenTone: tone)
        rig.engine.texts = ["Formal mode, See you at six.", "See you at six."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["See you at six."])
        #expect(rig.store.insertion?.cleanup?.style == "formal")
        await rig.dictate()
        #expect(rig.inserter.delivered.last == "see you at six")
        #expect(rig.store.insertion?.cleanup?.style == "veryCasual")
        #expect(configured.resolve(bundleID: "com.apple.Notes", websiteHost: nil, fallback: .formal) == StylePreset.veryCasual.options)
    }

    // MARK: Tone shortcuts

    @Test func aTakeStartedFromAToneShortcutUsesThatToneForThatTakeOnly() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: StylePreset.veryCasual.options)
        let configured = styles
        let rig = Rig(appStyles: { configured })
        rig.engine.texts = ["See you at six.", "See you at six."]
        rig.controller.enqueueAutomation(.toggle, tone: .formal)
        await rig.controller.automationTail?.value
        #expect(rig.controller.isHandsFree)
        rig.controller.enqueueAutomation(.toggle, tone: .casual)
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
        #expect(rig.store.insertion?.cleanup?.style == "formal")
        await rig.dictate()
        #expect(rig.store.insertion?.cleanup?.style == "veryCasual")
    }

    @Test func theVoiceTriggerBeatsTheShortcutsTone() async {
        let rig = Rig(spokenTone: tone)
        rig.engine.texts = ["Very casual mode, See you at six."]
        rig.controller.enqueueAutomation(.toggle, tone: .formal)
        await rig.controller.automationTail?.value
        rig.controller.enqueueAutomation(.toggle, tone: .formal)
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["see you at six"])
        #expect(rig.store.insertion?.cleanup?.style == "veryCasual")
    }

    @Test func aToggleWithNoToneChangesNothing() async {
        let rig = Rig()
        rig.engine.texts = ["See you at six."]
        rig.controller.enqueueAutomation(.toggle)
        await rig.controller.automationTail?.value
        rig.controller.enqueueAutomation(.toggle)
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
        #expect(rig.store.insertion?.cleanup?.style == "formal")
        #expect(rig.controller.pendingShortcutTone == nil)
    }

    @Test func theSettingOffLeavesThePhraseInTheText() async {
        let rig = Rig(spokenTone: nil)
        rig.engine.texts = ["Casual mode, See you at six."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Casual mode, See you at six."])
        #expect(rig.store.insertion?.cleanup?.style == "formal")
    }

    @Test func aPhraseThatIsNotTheStartIsLeftAlone() async {
        let rig = Rig(spokenTone: tone)
        rig.engine.texts = ["Casual Friday is fun.", "I'm in formal mode now."]
        await rig.dictate()
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Casual Friday is fun.", "I'm in formal mode now."])
    }

    @Test func aTakeThatIsOnlyThePhraseDeliversNothing() async {
        let rig = Rig(spokenTone: tone)
        rig.engine.texts = ["Very casual mode."]
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test func withCleanupOffThePhraseIsStillCutAndNoToneApplies() async {
        var settings = CleanupSettings()
        settings.level = .off
        let rig = Rig(settings: settings, spokenTone: tone)
        rig.engine.texts = ["Casual mode, see you at six."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["see you at six."])
        #expect(rig.store.insertion?.cleanup?.outcome == "skipped")
    }

    @Test func historyKeepsTheTextWithoutThePhrase() async {
        let rig = Rig(spokenTone: tone)
        rig.engine.texts = ["Casual mode, See you at six."]
        await rig.dictate()
        #expect(rig.store.transcription?.rawText == "See you at six.")
        #expect(rig.store.insertion?.detText == "See you at six")
    }

    @Test func aRuleOnThePhraseTurnsItOff() async {
        var vocabulary = FakeVocabulary()
        vocabulary.rules = [DictionaryRule(heard: "casual mode", written: "Casual Mode")]
        let rig = Rig(vocabulary: vocabulary, spokenTone: tone)
        rig.engine.texts = ["casual mode, hello"]
        await rig.dictate()
        #expect(rig.store.insertion?.cleanup?.style == "formal")
    }

    @Test func aToneAndASendPhraseWorkTogether() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]), spokenTone: tone)
        rig.engine.texts = ["Casual mode, See you at six, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["See you at six"])
        #expect(rig.inserter.sendRequests == [true])
    }
}

@MainActor
@Suite struct SpokenSendControllerTests {
    private let phrases = SpokenSend(phrases: ["send it", "send message"])

    @Test func aTakeEndingInThePhraseIsCutAndAsksForASend() async {
        let rig = Rig(spokenSend: phrases)
        rig.engine.texts = ["Sounds good, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Sounds good."])
        #expect(rig.inserter.sendRequests == [true])
    }

    @Test func aSoftTakeKeepsThePhraseAndNeverSends() async {
        let rig = Rig(audio: capturedSoft(), spokenSend: phrases)
        rig.engine.texts = ["Sounds good, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Sounds good, send it."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }

    /// The clicks pass the guard on their own, so the take isn't `quiet` and the phrase works as it did before.
    @Test func softSpeechBehindClicksStillSendsOnThePhrase() async {
        let rig = Rig(audio: capturedClicksThenSoft(), spokenSend: phrases)
        rig.engine.texts = ["Sounds good, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Sounds good."])
        #expect(rig.inserter.sendRequests == [true])
    }

    @Test func aTakeWithoutThePhraseAsksWithNoSendRequest() async {
        let rig = Rig(spokenSend: phrases)
        rig.engine.texts = ["Please send it to Dana."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Please send it to Dana."])
        #expect(rig.inserter.sendRequests == [false])
    }

    @Test func theSettingOffLeavesThePhraseInTheText() async {
        let rig = Rig(spokenSend: nil)
        rig.engine.texts = ["Sounds good, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Sounds good, send it."])
        #expect(rig.inserter.sendRequests == [false])
    }

    @Test func aTakeThatIsOnlyThePhraseDeliversAndSendsNothing() async {
        let rig = Rig(spokenSend: phrases)
        rig.engine.texts = ["Send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.returnsPressed.isEmpty)
    }

    @Test func aSnippetThatExpandsToThePhraseNeverAsksForASend() async {
        var vocabulary = FakeVocabulary()
        vocabulary.expansions = [Snippet(trigger: "wrap up", expansion: "All done, send it")]
        let rig = Rig(vocabulary: vocabulary, spokenSend: phrases)
        rig.engine.texts = ["wrap up"]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["All done, send it"])
        #expect(rig.inserter.sendRequests == [false])
    }

    @Test func thePhraseIsCutBeforeCleanupSoOtherTextStillGoesThroughIt() async {
        var vocabulary = FakeVocabulary()
        vocabulary.expansions = [Snippet(trigger: "wrap up", expansion: "All done")]
        let rig = Rig(vocabulary: vocabulary, spokenSend: phrases)
        rig.engine.texts = ["wrap up send it"]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["All done"])
        #expect(rig.inserter.sendRequests == [true])
    }

    @Test func aPhraseTheGuardUncoveredDoesNotSend() async {
        let rig = Rig(spokenSend: phrases)
        rig.engine.texts = ["Sounds good send it [inaudible]"]
        await rig.dictate()
        #expect(rig.inserter.sendRequests == [false])
        #expect(rig.inserter.delivered.count == 1)
    }

    @Test func aRuleWhoseHeardTextOverlapsThePhraseTurnsItOff() async {
        for heard in ["send it", "please send it now", "it"] {
            var vocabulary = FakeVocabulary()
            vocabulary.rules = [DictionaryRule(heard: heard, written: "Sendit")]
            let rig = Rig(vocabulary: vocabulary, spokenSend: phrases)
            rig.engine.texts = ["Sounds good send it"]
            await rig.dictate()
            #expect(rig.inserter.sendRequests == [false], "heard: \(heard)")
        }
    }

    @Test func theSameRulesSnapshotDecidesTheSendAndBuildsTheBoost() async {
        var vocabulary = FakeVocabulary()
        // A spelling saved while the take is processed. The press's prewarm and the controller each read the rules once before
        // it lands; any read after that sees it.
        vocabulary.laterRules = (FakeVocabulary.Reads(), 2, [DictionaryRule(heard: "send it", written: "Send It")])
        let rig = Rig(vocabulary: vocabulary, spokenSend: phrases, boostSavedWords: true)
        rig.engine.texts = ["Sounds good send it"]
        await rig.dictate()
        #expect(rig.inserter.sendRequests == [true])
        // The boost came from the same empty snapshot, so it never carried the newer rule's written form.
        #expect(rig.engine.biases.count == 1 && rig.engine.biases[0] == nil)
    }

    @Test func aRuleThatOverlapsOnlyPartOfThePhraseStopsTheSend() async {
        var vocabulary = FakeVocabulary()
        vocabulary.rules = [DictionaryRule(heard: "please send", written: "Please Send")]
        let rig = Rig(vocabulary: vocabulary, spokenSend: phrases)
        rig.engine.texts = ["Okay, please send it"]
        await rig.dictate()
        #expect(rig.inserter.sendRequests == [false])
        #expect(rig.inserter.delivered.count == 1)
    }

    @Test func aRuleWrittenAsThePhraseTurnsItOff() async {
        var vocabulary = FakeVocabulary()
        vocabulary.rules = [DictionaryRule(heard: "Sendit", written: "Send It")]
        let rig = Rig(vocabulary: vocabulary, spokenSend: phrases)
        rig.engine.texts = ["Sounds good send it"]
        await rig.dictate()
        #expect(rig.inserter.sendRequests == [false])
    }

    @Test func theStoredTimingsKeepAGluedWordAndDropThePhrase() async throws {
        let rig = Rig(spokenSend: phrases)
        rig.engine.result = Transcription(
            text: "Okay good\u{2014}send it.",
            words: [
                WordTiming(word: "Okay", start: 0.1, end: 0.4, confidence: 0.9),
                WordTiming(word: "good\u{2014}send", start: 0.5, end: 0.9, confidence: 0.8),
                WordTiming(word: "it.", start: 0.9, end: 1.2, confidence: 0.8),
            ],
            processingSeconds: 0.2, engineID: "fake"
        )
        await rig.dictate()
        #expect(rig.inserter.sendRequests == [true])
        let stored = try #require(rig.store.transcription)
        #expect(stored.rawText == "Okay good.")
        #expect(stored.transcription.words.map(\.word) == ["Okay", "good\u{2014}send"])
        #expect(stored.transcription.words.map(\.confidence) == [0.9, 0.8])
    }

    @Test func aRuleThatSharesOnlyPartOfAWordDoesNotTurnThePhraseOff() async {
        var vocabulary = FakeVocabulary()
        vocabulary.rules = [DictionaryRule(heard: "sending it", written: "Sending It")]
        let rig = Rig(vocabulary: vocabulary, spokenSend: phrases)
        rig.engine.texts = ["Sounds good send it"]
        await rig.dictate()
        #expect(rig.inserter.sendRequests == [true])
    }

    @Test func aTakeThatCleanupTurnsIntoOnlyAListMarkerSendsNothing() async {
        let rig = Rig(spokenSend: phrases)
        rig.engine.texts = ["new bullet send it"]
        await rig.dictate()
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test func theStoredOriginalNeverHoldsThePhrase() async {
        let rig = Rig(spokenSend: phrases)
        rig.engine.texts = ["Sounds good send it."]
        await rig.dictate()
        let stored = rig.store.transcription
        #expect(stored?.rawText == "Sounds good.")
        #expect(stored?.transcription.text == "Sounds good.")
        #expect(stored?.transcription.words.count == 0 || stored?.transcription.words.last?.word != "it.")
    }

    @Test func aSalvagedTakeKeepsThePhraseAndNeverSends() async {
        let rig = Rig(spokenSend: phrases)
        rig.capture.audio.wasInterrupted = true
        rig.engine.texts = ["Sounds good, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Sounds good, send it."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }
}

@MainActor
@Suite struct SendAfterInsertSalvageTests {
    @Test func aSalvagedTakeNeverAsksForAReturn() async {
        let rig = Rig()
        rig.capture.audio.wasInterrupted = true
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }

    @Test func aRecordingStartedBeforeTheTakeDeliversStopsItsReturn() async {
        let rig = Rig()
        let gate = StartGate()
        rig.inserter.deliverGate = gate
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.inserter.delivered.count == 1 }
        // The first take is still delivering when a second recording starts.
        await rig.controller.handle(.pressed(at: keyDown + 9_000_000_000))
        #expect(rig.inserter.pendingReturnCancels >= 1)
        gate.open()
        await rig.controller.waitForProcessing()
        await rig.settle()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct ScreenLockTakeTests {
    private static func post(_ name: String, on rig: Rig) {
        switch name {
        case "willSleep": rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        case "screensDidSleep": rig.workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        default: rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
    }

    // MARK: The lock screen's password field

    private func desktop(_ rig: Rig) -> FakeDesktop { attachDesktop(to: rig) }

    /// Posting the notification releases a recording at once, so whatever the release should read is set first.
    private func lock(_ rig: Rig, _ desktop: FakeDesktop, then change: () -> Void = {}) {
        desktop.showLockScreen()
        change()
        rig.screenState.locked = true
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
    }

    private func finishLockedTake(_ rig: Rig) async {
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()
    }

    @Test(arguments: ["release", "release ahead of the session's flag", "during delivery"])
    func theLockScreensFieldKeepsTheTake(at moment: String) async throws {
        let rig = Rig()
        let desktop = desktop(rig)
        switch moment {
        case "release":
            await rig.controller.handle(.pressed(at: keyDown))
            lock(rig, desktop)
        case "release ahead of the session's flag":
            // The notification is here and the session still says unlocked, which the observer takes for a missed unlock.
            await rig.controller.handle(.pressed(at: keyDown))
            desktop.showLockScreen()
            rig.screenState.locked = false
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        default:
            rig.engine.holds = 1
            await rig.controller.handle(.pressed(at: keyDown))
            let release = Task { await rig.controller.handle(.released(at: keyDown + 2_000_000_000)) }
            await rig.engine.waitForHeld()
            desktop.onFocusLookup = { lock(rig, desktop) }
            rig.engine.releaseHeld()
            await release.value
        }
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.isEmpty)
        #expect(rig.store.insertion?.finalText == "Hello world.")
        #expect(rig.log.contains("archive.write") && !rig.log.contains("archive.remove"))
        let card = try #require(rig.cards.presented.last)
        #expect(card.kind == .pasteFailed && card.transcript == "Hello world." && card.actions == [.copy])
        #expect(card.header == DeliveryCard.screenAway("Hello world.").header)
    }

    /// Accepted: nothing read the password field, so the lock can't tell this take from one that stayed in the ordinary
    /// field, and losing every take held by a lock would be worse.
    @Test func aPasswordFieldReachedUnseenBeforeTheLockDoesNotDiscard() async {
        let rig = Rig()
        let desktop = desktop(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        desktop.showPasswordField()
        lock(rig, desktop)
        await finishLockedTake(rig)
        #expect(rig.store.scrubbed.isEmpty)
        #expect(rig.store.insertion?.finalText == "Hello world.")
    }

    /// Such a take may be the login password. No later read of the lock screen rescues it, whether the start read saw the
    /// field or not.
    @Test(arguments: [
        "held to the release", "unlocked before release", "start read missed the field", "start read found no field",
        "launched while locked", "lock learned during the start read",
    ])
    func aTakeStartedOnTheLockScreenIsDiscarded(how: String) async {
        let rig = Rig()
        let desktop = desktop(rig)
        switch how {
        case "launched while locked":
            // No notification: only the session says so.
            desktop.showLockScreen()
            rig.screenState.locked = true
        case "lock learned during the start read":
            desktop.showLockScreen()
            desktop.onFocusLookup = { rig.screenState.locked = true }
        default:
            lock(rig, desktop)
        }
        // The read can name an ordinary field while the lock screen is up. One that ends on the lock screen's field still counts it.
        let missed = how.hasPrefix("start read")
        if how == "start read missed the field" { desktop.showOrdinaryField() }
        if how == "start read found no field" { desktop.showNoField() }
        await rig.controller.handle(.pressed(at: keyDown))
        if missed { desktop.showLockScreen() }
        if how != "held to the release" && !missed {
            desktop.showOrdinaryField()
            rig.screenState.locked = false
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        }
        await rig.controller.handle(.released(at: keyDown + 2_000_000_000))
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.count == 1)
        #expect(rig.log.contains("archive.remove"))
        #expect(rig.inserter.remembered.isEmpty && rig.inserter.delivered.isEmpty)
    }

    @Test(arguments: ["flag caught up", "flag lagging"])
    func aLockDuringTheStartReadKeepsTheTake(session: String) async {
        let rig = Rig()
        let desktop = desktop(rig)
        rig.screenState.locked = false
        desktop.onFocusLookup = {
            if session == "flag caught up" {
                lock(rig, desktop)
            } else {
                desktop.showLockScreen()
                rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
            }
        }
        await rig.controller.handle(.pressed(at: keyDown))
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.isEmpty && !rig.log.contains("archive.remove"))
        #expect(rig.store.insertion?.finalText == "Hello world.")
    }

    @Test func aTakeThatStaysInAnOrdinaryFieldBehindTheLockIsKept() async {
        let rig = Rig()
        let desktop = desktop(rig)
        lock(rig, desktop)
        desktop.showOrdinaryField()
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.isEmpty && !rig.log.contains("archive.remove"))
        #expect(rig.store.insertion?.finalText == "Hello world.")
    }

    @Test func aLockedPressInAConfirmedOrdinaryFieldIsNotDiscarded() async {
        let rig = Rig()
        let desktop = desktop(rig)
        desktop.showOrdinaryField()
        rig.screenState.locked = true
        await rig.controller.handle(.pressed(at: keyDown))
        rig.screenState.locked = false
        await rig.controller.handle(.released(at: keyUp))
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.isEmpty && !rig.log.contains("archive.remove"))
        #expect(rig.store.insertion != nil)
    }

    @Test func anEarlierTakeIsKeptWhenTheLockLandsAheadOfTheSessionsFlag() async {
        let rig = Rig()
        let desktop = desktop(rig)
        rig.screenState.locked = false
        rig.engine.holds = 1
        defer { rig.engine.releaseHeld() }
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("engine.transcribe") }
        desktop.showLockScreen()
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.engine.releaseHeld()
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.isEmpty)
        #expect(rig.store.insertion?.finalText == "Hello world.")
    }

    @Test(arguments: ["cancel then Undo", "lost microphone then Insert"], ["lock screen field", "no field read"])
    func aCardRunningATakeStartedOnTheLockScreenDiscardsIt(path: String, start: String) async throws {
        let dir = TestScratch.folder("mouthtype-lock-card")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        let desktop = desktop(rig)
        lock(rig, desktop)
        if start == "no field read" { desktop.showNoField() }
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        if path == "cancel then Undo" {
            await rig.controller.handle(.cancelled(reason: .escape))
        } else {
            rig.capture.interrupt()
            await rig.until { rig.controller.phase == .idle }
        }
        desktop.showOrdinaryField()
        rig.screenState.locked = false
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        if path == "cancel then Undo" {
            await rig.controller.undoCancel()
        } else {
            await rig.controller.insertInterrupted()
        }
        await finishLockedTake(rig)

        let row = try #require(try store.dictation(id: id))
        #expect(row.isSecure == true && row.rawText == nil && row.finalText == nil)
        #expect(row.insertOutcome == "secure discard")
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: id).path))
        #expect(rig.inserter.remembered.isEmpty && rig.inserter.delivered.isEmpty)
    }

    @Test(arguments: ["own password field", "owner unreadable", "same bundle ID elsewhere", "started in a password field"])
    func anyOtherPasswordFieldAtALockStillDiscardsTheTake(field: String) async {
        let rig = Rig()
        let desktop = desktop(rig)
        if field == "started in a password field" { desktop.showPasswordField() }
        await rig.controller.handle(.pressed(at: keyDown))
        lock(rig, desktop) {
            switch field {
            case "own password field": desktop.showPasswordField()
            case "owner unreadable": desktop.ownerUnreadable = true
            case "same bundle ID elsewhere": desktop.path = "/Applications/loginwindow.app/Contents/MacOS/loginwindow"
            default: break
            }
        }
        await finishLockedTake(rig)

        #expect(rig.store.scrubbed.count == 1)
        #expect(rig.store.insertion == nil)
        #expect(rig.log.contains("archive.remove"))
        #expect(rig.inserter.remembered.isEmpty)
        #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded)
    }

    @Test(arguments: ["willSleep", "screensDidSleep", "screenIsLocked"])
    func anActiveRecordingIsKeptButNeverDelivered(name: String) async throws {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .recording)
        Self.post(name, on: rig)
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()
        #expect(rig.log.contains("engine.transcribe"))
        #expect(rig.log.contains("archive.write"))
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.remembered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.store.insertion?.method == "none")
        let card = try #require(rig.cards.presented.last)
        #expect(card.kind == .pasteFailed && card.transcript == "Hello world." && card.actions == [.copy])
    }

    @Test func aHandsFreeRecordingEndsToo() async {
        let rig = Rig()
        await rig.lockIn()
        #expect(rig.controller.isHandsFree)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.until { rig.controller.phase == .idle }
        #expect(!rig.controller.isHandsFree)
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
    }

    @Test(arguments: ["willSleep", "screensDidSleep", "screenIsLocked"])
    func aPausedTakeIsSavedWithoutPastingAndTheNextTakeStartsUnpaused(name: String) async {
        let rig = Rig()
        await rig.lockIn()
        rig.controller.togglePause()
        #expect(rig.controller.isPaused)
        Self.post(name, on: rig)
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()
        #expect(!rig.controller.isPaused && !rig.controller.isHandsFree)
        #expect(rig.log.contains("archive.write"))
        #expect(rig.inserter.delivered.isEmpty && rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")

        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        rig.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await rig.lockIn()
        #expect(rig.controller.isHandsFree && !rig.controller.isPaused)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func nothingHappensWithoutARecording() async {
        let rig = Rig()
        rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.settle()
        #expect(rig.controller.phase == .idle)
        #expect(!rig.log.contains("capture.stop"))
        #expect(rig.cards.presented.isEmpty)
        // Once the screen is back, the next take delivers.
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        rig.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aLockWhileTheCaptureIsStartingEndsTheRecordingOnceItIsUp() async {
        let rig = Rig()
        rig.capture.duringStart = {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.controller.phase == .idle }
        #expect(rig.log.contains("capture.stop"))
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
    }

    @Test func aTakeAfterTheLockDeliversNormally() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.until { rig.controller.phase == .idle }
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func theScreenStartsAvailableAndTracksLockSleepAndWake() {
        let rig = Rig()
        let observer = ScreenInterruptionObserver(
            workspaceCenter: rig.workspaceCenter, distributedCenter: rig.distributedCenter, state: rig.screenState)
        #expect(!observer.isAway)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        #expect(observer.isAway)
        // The display waking onto the lock screen doesn't bring anyone back.
        rig.workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        rig.workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(observer.isAway)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        #expect(!observer.isAway)
        rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(observer.isAway)
        rig.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(!observer.isAway)
    }

    @Test func aTakeReachingDeliveryWhileTheScreenIsAwayIsHeldThenDeliveryResumesOnUnlock() async {
        let rig = Rig()
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func aTakeAlreadyReleasedWhenTheScreenLocksIsHeldAtDelivery() async {
        let rig = Rig()
        rig.capture.duringStop = {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
        #expect(rig.store.insertion?.method == "none")
    }

    @Test func aStartWaitingOnAnEarlierStopNeverOpensTheMicrophoneOnceTheScreenWentAway() async {
        let rig = Rig()
        await rig.lockIn()
        let gate = StartGate()
        defer { gate.open() }
        rig.capture.duringStop = { await gate.wait() }
        rig.controller.stopHandsFree()
        let starts = rig.log.all.filter { $0 == "capture.start" }.count
        let next = Task { await rig.controller.handle(.pressed(at: keyDown + 4_000_000_000)) }
        await rig.until { rig.controller.isStartReserved }
        // The take is processing, so the interruption has nothing to end: the reserved start must notice it itself.
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.capture.duringStop = nil
        gate.open()
        await next.value
        await rig.controller.waitForProcessing()
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == starts)
        #expect(rig.controller.phase == .idle && !rig.controller.isStartReserved)
        // A press once the screen is back starts normally.
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        await rig.controller.handle(.pressed(at: keyDown + 8_000_000_000))
        #expect(rig.controller.phase == .recording)
        #expect(rig.log.all.filter { $0 == "capture.start" }.count == starts + 1)
    }

    @Test func aTakeHeldForTheScreenThatReturnsToAPasswordFieldKeepsNothing() async {
        let rig = Rig()
        rig.inserter.secureNow = FocusSnapshot(pid: 7, bundleID: "com.apple.Safari", role: "AXTextField", isSecure: true)
        rig.capture.duringStop = {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.remembered.isEmpty)
        #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded)
        #expect(rig.store.secureFinishes.isEmpty == false || rig.store.insertion?.finalText.isEmpty != false)
    }

    @Test func aTakeStartedInAPasswordFieldThenHeldForTheScreenKeepsNothing() async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        rig.capture.duringStop = {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.remembered.isEmpty)
        #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded)
    }

    @Test func aTakeWhoseKeyUpFoundAPasswordFieldIsDiscardedWhenHeld() async {
        let rig = Rig()
        rig.inserter.identitySecure = true
        rig.capture.duringStop = {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.remembered.isEmpty)
        #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded)
        #expect(rig.cards.presented.last?.transcript == nil && rig.cards.presented.last?.actions == [])
    }

    @Test func aTakeHeldForTheScreenInAnOrdinaryFieldStillWaitsOnTheCopyCard() async {
        let rig = Rig()
        rig.capture.duringStop = {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.remembered == ["Hello world."])
        #expect(rig.cards.presented.last?.transcript == "Hello world." && rig.cards.presented.last?.actions == [.copy])
    }

    @Test func goingAwayCancelsAPendingReturnEvenWithNoRecording() async {
        let rig = Rig()
        let before = rig.inserter.pendingReturnCancels
        rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(rig.inserter.pendingReturnCancels == before + 1)
    }

    @Test func aLostMicrophoneAndALockDuringStartupTakeTheScreenAwayEnding() async {
        let rig = Rig()
        rig.capture.duringStart = {
            rig.capture.interrupt()
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
        #expect(rig.cards.presented.allSatisfy { $0.kind != .micDisconnected })
        #expect(rig.store.insertion?.method == "none")
    }

    @Test func aTakeThatSleptDuringProcessingAndWokeBeforeDeliveryIsStillHeld() async {
        let rig = Rig()
        rig.capture.duringStop = {
            rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
            rig.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
    }

    @Test func aReturnIsNeverPressedWhenTheScreenWentAwayDuringTheDelivery() async {
        let control = Rig()
        await control.dictate()
        #expect(control.inserter.returnsPressed.count == 1)

        let rig = Rig()
        rig.inserter.afterDeliver = {
            // The screen goes away and comes back after the paste, before the Return would be armed.
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        }
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.inserter.returnsPressed.isEmpty)
    }

    @Test func theDeliveryGateTheControllerHandsTheInserterTurnsTrueWhenTheScreenGoesAway() async throws {
        let rig = Rig()
        await rig.dictate()
        let gate = try #require(rig.inserter.holdCheck)
        #expect(!gate())
        rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        rig.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        // Awake again, but it slept after this take was released.
        #expect(gate())
    }

    @Test func theLiveReadSeesALockOrSleepTheNotificationHasNotDeliveredYet() {
        let rig = Rig()
        let observer = ScreenInterruptionObserver(
            workspaceCenter: rig.workspaceCenter, distributedCenter: rig.distributedCenter, state: rig.screenState)
        #expect(!observer.liveIsAway() && !observer.isAway)
        rig.screenState.locked = true
        #expect(observer.liveIsAway() && !observer.isAway)
        rig.screenState.locked = nil
        rig.screenState.asleep = true
        #expect(observer.liveIsAway())
        rig.screenState.asleep = false
        #expect(!observer.liveIsAway())
    }

    @Test func aMissedUnlockIsClearedByTheNextWakeOrDeliveryCheck() async {
        let rig = Rig()
        let observer = ScreenInterruptionObserver(
            workspaceCenter: rig.workspaceCenter, distributedCenter: rig.distributedCenter, state: rig.screenState)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        #expect(observer.isAway)
        // The session still says locked: a wake doesn't bring anyone back.
        rig.screenState.locked = true
        rig.workspaceCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(observer.isAway)
        // The unlock notification was missed. The next wake sees the real state.
        rig.screenState.locked = false
        rig.workspaceCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(!observer.isAway)
        // A display that is still asleep isn't back.
        rig.workspaceCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        rig.screenState.asleep = true
        #expect(observer.isAway)
        // A delivery check alone clears it once the session is unlocked and the display awake.
        rig.screenState.asleep = false
        #expect(!observer.isAway)
    }

    @Test func everyLockOrSleepBumpsTheEpoch() {
        let rig = Rig()
        let observer = ScreenInterruptionObserver(
            workspaceCenter: rig.workspaceCenter, distributedCenter: rig.distributedCenter, state: rig.screenState)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.workspaceCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        #expect(observer.awayEpoch == 2)
    }

    @Test func aHeldTakeKeepsTheSendPhraseInItsText() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Sounds good, send it."]
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.dictate()
        #expect(rig.inserter.delivered.isEmpty && rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Sounds good, send it.")
        #expect(rig.inserter.remembered == ["Sounds good, send it."])
    }

    @Test func aTakeCutForASendThenHeldKeepsThePhraseAndSendsNothing() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.holds = 1
        rig.engine.texts = ["Sounds good, send it."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty && rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Sounds good. Send it.")
        #expect(rig.inserter.remembered == ["Sounds good. Send it."])
        #expect(rig.store.insertion?.finalText == "Sounds good. Send it.")
    }

    @Test func aSendOnlyTakeHeldDuringRecognitionKeepsThePhrase() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.holds = 1
        rig.engine.texts = ["Send it."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty && rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Send it.")
        #expect(rig.inserter.remembered == ["Send it."])
    }

    @Test func aSendOnlyTakeHeldDuringRecognitionKeepsThePhraseWithCleanupOff() async {
        var settings = CleanupSettings()
        settings.level = .off
        let rig = Rig(settings: settings, spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.holds = 1
        rig.engine.texts = ["Send it."]
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty && rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Send it.")
        #expect(rig.inserter.remembered == ["Send it."])
        #expect(rig.store.insertion?.finalText == "Send it.")
    }

    @Test func aSplitPasteHeldByTheScreenKeepsThePhraseInTheRest() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Sounds good, send it."]
        var held = DeliveryResult(
            method: .paste, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: true, target: nil, finalText: "Sounds good.")
        held.untypedText = "good."
        rig.inserter.result = held
        await rig.dictate()
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "good. Send it.")
        #expect(rig.inserter.remembered.last == "Sounds good. Send it.")
        #expect(rig.store.insertion?.finalText == "Sounds good. Send it.")
    }

    @Test func typingCutShortByTheScreenKeepsThePhraseInTheRestAndSendsNothing() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Please bring the documents tomorrow, send it."]
        var cut = DeliveryResult(
            method: .typed, outcome: .partialPaste, focusMoved: false, target: nil, finalText: "Please bring the documents tomorrow.")
        cut.untypedText = "documents tomorrow."
        cut.stoppedByScreenAway = true
        rig.inserter.result = cut
        await rig.dictate()
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "documents tomorrow. Send it.")
        #expect(rig.inserter.remembered.last == "Please bring the documents tomorrow. Send it.")
        #expect(rig.store.insertion?.finalText == "Please bring the documents tomorrow. Send it.")
    }

    @Test func theRestEndingInASpaceGetsNoDoubleSpaceBeforeTheRestoredPhrase() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Please bring the documents tomorrow, send it."]
        var cut = DeliveryResult(
            method: .typed, outcome: .partialPaste, focusMoved: false, target: nil, finalText: "Please bring the documents tomorrow. ")
        cut.untypedText = "documents tomorrow. "
        cut.stoppedByScreenAway = true
        rig.inserter.result = cut
        await rig.dictate()
        #expect(rig.cards.presented.last?.transcript == "documents tomorrow. Send it.")
    }

    @Test func typingCutShortForAnotherReasonDoesNotGetThePhraseBack() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Please bring the documents tomorrow, send it."]
        var cut = DeliveryResult(
            method: .typed, outcome: .partialPaste, focusMoved: true, target: nil, finalText: "Please bring the documents tomorrow.")
        cut.untypedText = "documents tomorrow."
        rig.inserter.result = cut
        await rig.dictate()
        #expect(rig.cards.presented.last?.transcript == "documents tomorrow.")
        #expect(rig.inserter.remembered.last != "Please bring the documents tomorrow. Send it.")
        #expect(rig.store.insertion?.finalText == "Please bring the documents tomorrow.")
    }

    @Test func aTakeHeldInsideTheDeliveryKeepsThePhrase() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Sounds good, send it."]
        rig.inserter.result = DeliveryResult(
            method: .none, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: true, target: nil, finalText: "Sounds good.")
        await rig.dictate()
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Sounds good. Send it.")
        #expect(rig.inserter.remembered.last == "Sounds good. Send it.")
        #expect(rig.store.insertion?.finalText == "Sounds good. Send it.")
    }

    @Test func aTakeCutForASendAndNotHeldStillSends() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["Sounds good, send it."]
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Sounds good."])
        #expect(rig.inserter.sendRequests == [true])
        #expect(rig.inserter.returnsPressed.count == 1)
    }

    @Test func aHeldTakeIsRememberedWithItsTakeID() async throws {
        let rig = Rig()
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.dictate()
        let take = try #require(rig.inserter.rememberedTakes.first ?? nil)
        #expect(take.id == rig.store.start?.id && take.text == "Hello world.")
    }
}

/// The audio of a take meant for a password field is never saved. Every other take keeps its audio on the same paths.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SecureTakeAudioTests {
    private func arrange(_ rig: Rig, _ kind: String) {
        switch kind {
        case "started in a password field": rig.inserter.focus.isSecure = true
        case "released in a password field": rig.inserter.identitySecure = true
        case "started on the lock screen":
            rig.screenState.locked = true
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        case "secure unknown":
            rig.inserter.focus.secureUnread = true
            rig.inserter.identityUnread = true
        default: break
        }
    }

    @Test(arguments: [true, false])
    func quitReadsWhereTheRecordingStoppedBeforeAnyWait(inPassword: Bool) async throws {
        let dir = TestScratch.folder("mouthtype-secure-quit")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        rig.inserter.identitySecure = inPassword
        // Focus moves on while the stop is under way.
        rig.capture.duringStop = { rig.inserter.identitySecure = !inPassword }
        #expect(await rig.controller.prepareForTermination())
        #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path) == !inPassword)
    }

    /// Where the take stopped is all that says where it was meant to go once it is run again from an ordinary field.
    @Test(arguments: ["undo", "insert"])
    func aTakeEndedInAPasswordFieldKeepsNothingWhenRunFromAnOrdinaryOne(path: String) async throws {
        let dir = TestScratch.folder("mouthtype-secure-rerun")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        rig.inserter.identitySecure = true
        if path == "undo" {
            await rig.controller.handle(.cancelled(reason: .escape))
        } else {
            rig.capture.interrupt()
            await rig.until { rig.controller.phase == .idle }
        }
        rig.inserter.identitySecure = false
        if path == "undo" { await rig.controller.undoCancel() } else { await rig.controller.insertInterrupted() }
        await rig.controller.waitForProcessing()

        // Nothing handed to delivery or remembered, so nothing was pasted or put on the clipboard.
        #expect(rig.inserter.delivered.isEmpty && rig.inserter.remembered.isEmpty)
        #expect(rig.cards.presented.last == .secureDiscarded)
        let row = try #require(try store.dictation(id: id))
        #expect(row.isSecure == true && row.rawText == nil && row.detText == nil && row.finalText == nil)
        #expect(try store.recentTakes(limit: 10).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: id).path))
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: id).path))
    }

    @Test(
        arguments: [
            "transcription fails", "cancelled while processing", "microphone lost", "microphone lost, card discarded",
            "microphone lost, Insert fails", "cancelled, Undo fails", "quit while recording", "quit while transcribing",
            "crash while transcribing",
        ],
        ["started in a password field", "released in a password field", "started on the lock screen", "ordinary", "secure unknown"])
    func endingATakeThatIsNeverDelivered(ending: String, kind: String) async throws {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        defer { rig.engine.releaseHeld() }
        arrange(rig, kind)
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)

        switch ending {
        case "transcription fails":
            rig.engine.error = Boom()
            await rig.controller.handle(.released(at: keyUp))
        case "cancelled while processing":
            rig.engine.holds = 1
            await rig.controller.handle(.released(at: keyUp))
            await rig.until { rig.log.contains("engine.transcribe") }
            rig.controller.cancelProcessing()
            rig.engine.releaseHeld()
        case "microphone lost", "microphone lost, card discarded", "microphone lost, Insert fails":
            rig.capture.interrupt()
            await rig.until { rig.controller.phase == .idle }
            if ending == "microphone lost, card discarded" { await rig.controller.discardInterrupted() }
            if ending == "microphone lost, Insert fails" {
                rig.engine.error = Boom()
                await rig.controller.insertInterrupted()
            }
        case "cancelled, Undo fails":
            await rig.controller.handle(.cancelled(reason: .escape))
            rig.engine.error = Boom()
            await rig.controller.undoCancel()
        case "quit while recording":
            #expect(await rig.controller.prepareForTermination())
        default:
            rig.engine.holds = 1
            await rig.controller.handle(.released(at: keyUp))
            await rig.until { rig.log.contains("engine.transcribe") }
            #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path) == (kind == "ordinary" || kind == "secure unknown"))
            if ending == "quit while transcribing" { #expect(await rig.controller.prepareForTermination()) }
        }
        var offered: String?
        if ending == "crash while transcribing" {
            let relaunch = FakeClock.wall.addingTimeInterval(60)
            offered = try DictationRecovery.scan(store: store, archive: archive, now: relaunch, launchedAt: relaunch).newest?.id
        } else {
            if ending != "quit while transcribing" { await rig.controller.waitForProcessing() }
        }

        // Every way of ending a recording reads the field it stopped in, so "released in" covers each ending.
        let secure = ["started in a password field", "started on the lock screen", "released in a password field"].contains(kind)
        #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path) == !secure)
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: id).path))
        if secure {
            #expect(try store.dictation(id: id)?.isSecure == true)
            #expect(try DictationRecovery.saved(store: store, archive: archive, launchedAt: .distantFuture).isEmpty)
        }
        if ending == "crash while transcribing" { #expect(offered == (secure ? nil : id)) }
    }

    /// The session alone says whether a press could have been a login password. The fake field has no element, as in an app
    /// that exposes none, so nothing confirms it as ordinary.
    @Test(arguments: [
        "display asleep, woken by release", "display asleep at release", "stale lock flag", "stale lock flag, display asleep",
        "session locked",
    ])
    func aPressIsJudgedByWhatTheSessionSays(screen: String) async throws {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        let locked = screen == "session locked"
        rig.screenState.locked = locked
        // A lock notification whose unlock was missed.
        if screen.hasPrefix("stale lock flag") {
            rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        }
        rig.screenState.asleep = screen.contains("display asleep") || locked
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        if screen != "display asleep at release" { rig.screenState.asleep = false }
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()

        let row = try #require(try store.dictation(id: id))
        #expect((row.isSecure == true) == locked)
        #expect((row.finalText == nil) == locked)
        #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path) == !locked)
    }

    /// A take released in a password field has been recognized by now, and neither its text nor its audio was written.
    @Test(arguments: ["released in a password field", "ordinary"])
    func cancellingAfterRecognitionKeepsNothingOfAPasswordTake(kind: String) async throws {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let rig = Rig(
            archive: archive, storeWriter: TranscriptStoreWriter(store: store), listedElectron: true, readinessGate: gate)
        arrange(rig, kind)
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { (try? store.dictation(id: id))?.status == .transcribed }
        let secure = kind != "ordinary"
        #expect((try store.dictation(id: id)?.rawText == nil) == secure)
        #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path) == !secure)
        rig.controller.cancelProcessing()
        gate.signal()
        await rig.controller.waitForProcessing()

        let row = try #require(try store.dictation(id: id))
        #expect(row.status == .cancelled)
        #expect((row.rawText == nil) == secure)
        #expect(FileManager.default.fileExists(atPath: archive.url(for: id).path) == !secure)
    }

    /// A rig over a real history and archive in a scratch folder.
    private struct Stored {
        let rig: Rig
        let store: TranscriptStore
        let archive: AudioArchive
        let dir: URL

        /// The id of the take now recording.
        func press() async throws -> String {
            await rig.controller.handle(.pressed(at: keyDown))
            return try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        }
        func hasAudio(_ id: String) -> Bool { FileManager.default.fileExists(atPath: archive.url(for: id).path) }
    }

    private func stored() throws -> Stored {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        return Stored(rig: rig, store: store, archive: archive, dir: dir)
    }

    /// A Touch ID or Watch unlock can reach the press before the session says so, in an app that exposes no field.
    @Test(arguments: ["unlocked during the start read", "still locked"])
    func aPressAheadOfTheSessionsUnlockIsAskedAboutAgain(session: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        defer { rig.engine.releaseHeld() }
        let desktop = attachDesktop(to: rig)
        desktop.showNoField()
        rig.screenState.locked = true
        let unlocked = session == "unlocked during the start read"
        if unlocked { desktop.onFocusLookup = { rig.screenState.locked = false } }
        rig.engine.holds = 1
        let id = try await take.press()
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("engine.transcribe") }
        // The reads were the fake desktop's. Delivery is the fake inserter's, so the take has somewhere to land.
        rig.inserter.desktop = nil
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()

        let row = try #require(try take.store.dictation(id: id))
        #expect((row.isSecure == true) != unlocked)
        #expect(row.finalText == (unlocked ? "Hello world." : nil))
        #expect(take.hasAudio(id) == unlocked)
    }

    /// The lock flag at the press was stale. A real lock then lands, and the take ends before its notification is handled.
    @Test(arguments: ["no field", "ordinary field"])
    func aTakePressedOnAStaleLockFlagIsNotDiscardedByALaterLock(field: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        defer { rig.engine.releaseHeld() }
        let desktop = attachDesktop(to: rig)
        if field == "no field" { desktop.showNoField() }
        rig.screenState.locked = true
        desktop.onFocusLookup = { rig.screenState.locked = false }
        rig.engine.holds = 1
        let id = try await take.press()
        desktop.showLockScreen()
        rig.screenState.locked = true
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("engine.transcribe") }
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()

        let row = try #require(try take.store.dictation(id: id))
        #expect(row.isSecure != true && row.rawText != nil)
        #expect(take.hasAudio(id))
    }

    /// Only a take that went into a field, or may have, keeps any text of one meant for a password field.
    @Test(
        arguments: ["refused", "left on the clipboard", "blocked by Secure Input", "pasted", "partly pasted", "partly typed"],
        ["started in a password field", "released in a password field", "ordinary"])
    func aPasswordTakeThatDoesNotGoInKeepsNothing(delivery: String, kind: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        arrange(rig, kind)
        let (method, outcome): (DeliveryResult.Method, DeliveryResult.Outcome) =
            switch delivery {
            case "refused": (.none, .failed("Another paste is still in progress"))
            case "left on the clipboard": (.clipboardOnly, .unknown)
            case "blocked by Secure Input": (.none, .secureDiscard)
            case "pasted": (.paste, .unknown)
            case "partly pasted": (.paste, .partialPaste)
            default: (.typed, .partialPaste)
            }
        rig.inserter.result = DeliveryResult(
            method: method, outcome: outcome, focusMoved: false, target: FocusSnapshot(pid: 7), finalText: "Hello world.",
            secureInputBlocked: delivery == "blocked by Secure Input")
        let id = try await take.press()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()

        let keeps = kind == "ordinary" || rig.inserter.result.wentIn
        let row = try #require(try take.store.dictation(id: id))
        #expect(row.finalText == (keeps ? "Hello world." : nil))
        #expect((row.rawText != nil) == keeps)
        #expect(take.hasAudio(id) == (kind == "ordinary"))
        if !keeps { #expect(row.isSecure == true) }
    }

    /// Released in a password field that then can't be read, with a real inserter's checks.
    @Test(arguments: [true, false], ["released in a password field", "ordinary"])
    func aPasswordReleaseThatCantBeReadAtDeliveryKeepsNothing(secureInput: Bool, kind: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        defer { rig.engine.releaseHeld() }
        let desktop = attachDesktop(to: rig)
        rig.engine.holds = 1
        let id = try await take.press()
        if kind != "ordinary" { desktop.showPasswordField() }
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("engine.transcribe") }
        desktop.showNoField()
        desktop.isSecureInputEnabled = secureInput
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()

        let secure = kind != "ordinary"
        let row = try #require(try take.store.dictation(id: id))
        #expect((row.rawText == nil) == secure)
        #expect(take.hasAudio(id) == !secure)
        if secure {
            #expect(row.finalText == nil && row.isSecure == true)
            #expect(rig.inserter.desktop?.lastDelivered == nil)
            #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded)
        }
    }

    /// The read-back is the first to say the paste never landed.
    @Test(arguments: ["started in a password field", "ordinary"])
    func aPasswordTakeThatNeverLandedLosesItsTextAndAudio(kind: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        arrange(rig, kind)
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 7), finalText: "Hello world.",
            verificationID: 1)
        let id = try await take.press()
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        #expect(try take.store.dictation(id: id)?.finalText == "Hello world.")
        #expect(take.hasAudio(id) == (kind == "ordinary"))

        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        let secure = kind != "ordinary"
        await rig.until {
            (try? take.store.dictation(id: id))?.insertOutcome == "not landed" && take.hasAudio(id) != secure
                && !rig.cards.presented.isEmpty
        }
        #expect(try take.store.dictation(id: id)?.finalText == (secure ? nil : "Hello world."))
        #expect(rig.cards.presented == [secure ? DeliveryCard.secureDiscarded : DeliveryCard.notLanded("Hello world.")])
    }

    /// The row is scrubbed and any audio removed before the verdict is written, so a crash in between leaves no text. A mark
    /// that fails still records the verdict.
    @Test(arguments: [false, true])
    func aPasswordTakeIsScrubbedBeforeItsVerdictIsWritten(markFails: Bool) async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 7), finalText: "Hello world.",
            verificationID: 1)
        await rig.dictate()
        if markFails { rig.store.failing = ["markSecure"] }
        let before = rig.log.all.count

        rig.inserter.verify(PasteVerification(id: 1, verdict: .notLanded, receiptMs: nil))
        await rig.until { rig.store.verdicts.count == 1 }

        let steps = rig.log.all.dropFirst(before).filter {
            ["store.markSecure", "archive.remove", "store.recordInsertVerdict"].contains($0)
        }
        #expect(steps == ["store.markSecure", "archive.remove", "store.recordInsertVerdict"])
        #expect(rig.cards.presented == [.secureDiscarded])
    }

    /// A row deleted mid-take can't be marked, so none of a password take's audio is written.
    @Test(arguments: ["started in a password field", "ordinary"])
    func aDeletedRowGetsNoRecordingOfAPasswordTake(kind: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        arrange(rig, kind)
        let id = try await take.press()
        try take.store.delete(id)
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()

        #expect(take.hasAudio(id) == (kind == "ordinary"))
    }

    @Test(
        arguments: [
            "discarded", "discarded, only a sound tag", "discarded, only fillers", "queued behind another", "failed recognition",
            "cancelled while processing", "quit while recording", "quit while transcribing", "quit while queued",
        ],
        ["started in a password field", "released in a password field", "started on the lock screen"])
    func aPasswordTakeIsNeverHandedToTheArchiveOrItsWordsToTheStore(ending: String, kind: String) async throws {
        let rig = Rig(limits: .init(warningAfter: 60, stopAfter: 120, partialFlushEvery: 2), partials: true)
        defer { rig.engine.releaseHeld() }
        rig.inserter.result = DeliveryResult(method: .none, outcome: .secureDiscard, focusMoved: false, target: nil, finalText: "")
        var said = ["hello", "world"]
        if ending.hasPrefix("discarded, only") {
            let word = ending.hasSuffix("sound tag") ? "[MUSIC]" : "Uhm."
            rig.engine.result = Transcription(
                text: word, words: [WordTiming(word: word, start: 0.1, end: 0.4, confidence: 0.9)], processingSeconds: 0.2,
                engineID: "fake")
            said = [ending.hasSuffix("sound tag") ? "music" : "uhm"]
        }
        let queued = ending == "queued behind another" || ending == "quit while queued"
        if queued {
            rig.engine.holds = 1
            await rig.controller.handle(.pressed(at: keyDown))
            await rig.controller.handle(.released(at: keyUp))
            await rig.until { rig.log.contains("engine.transcribe") }
        }
        let writesBefore = queued ? 1 : 0

        arrange(rig, kind)
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(rig.store.start?.id)
        // A take known to be secure while it records gets no in-progress copy either. One that only turns out to be at the
        // release is ordinary until then, so its flush isn't run here.
        if kind != "released in a password field" {
            await rig.until { rig.clock.sleeperCount >= 2 }
            rig.capture.available = 16_000
            rig.clock.advance(by: 2)
            await rig.until { rig.capture.partialReads > 0 && rig.clock.sleeperCount >= 2 }
        }

        switch ending {
        case "failed recognition":
            rig.engine.error = Boom()
            await rig.controller.handle(.released(at: keyUp))
        case "cancelled while processing", "quit while transcribing":
            rig.engine.holds = 1
            await rig.controller.handle(.released(at: keyUp))
            await rig.until { rig.log.contains("engine.transcribe") }
            if ending == "quit while transcribing" {
                #expect(await rig.controller.prepareForTermination())
            } else {
                rig.controller.cancelProcessing()
            }
            rig.engine.releaseHeld()
        case "quit while recording":
            #expect(await rig.controller.prepareForTermination())
        case "queued behind another", "quit while queued":
            await rig.controller.handle(.released(at: keyUp))
            await rig.until { rig.store.calls.filter { $0.given.contains("CaptureRecord") }.count == 2 }
            if ending == "quit while queued" { #expect(await rig.controller.prepareForTermination()) }
            rig.engine.releaseHeld()
        default:
            await rig.controller.handle(.released(at: keyUp))
        }
        await rig.controller.waitForProcessing()

        let calls = rig.store.calls.filter { $0.id == id }
        #expect(calls.count > 1)
        for word in said {
            #expect(!calls.contains { $0.given.localizedCaseInsensitiveContains(word) }, "\(word)")
        }
        #expect(rig.log.all.filter { $0 == "archive.write" }.count == writesBefore)
        #expect(!rig.log.all.contains { $0.hasPrefix("archive.partial") })
        // No edit rows either, whose counts and positions would say something about the words.
        #expect(!rig.log.contains("store.appendEdits"))
    }

    /// The same words an ordinary take keeps edit rows and a logged count for.
    @Test(arguments: ["ordinary", "started in a password field", "released in a password field"])
    func theCleanupLogCountsNoEditsForAPasswordTake(kind: String) async throws {
        let lines = Mutex<[String]>([])
        let rig = Rig(cleanupDiagnostic: { line in lines.withLock { $0.append(line) } })
        rig.engine.result.text = "Um, hello world."
        arrange(rig, kind)
        await rig.dictate()

        let line = try #require(lines.withLock { $0 }.first { $0.hasPrefix("cleanup ok ms=") })
        #expect(line.contains("edits=") == (kind == "ordinary"))
    }

    /// Ordinary while it records, so it has a row and an in-progress copy by the time the end of the take reads a password
    /// field. Both are dealt with while the capture is still stopping.
    @Test(arguments: ["released", "cancelled", "microphone lost", "quit"], [false, true])
    func aTakeFoundSecureAtItsEndIsCleanedUpBeforeTheCaptureHasStopped(ending: String, saving: Bool) async throws {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = GatedPartialArchive(archive: AudioArchive(supportDirectory: dir))
        let rig = Rig(
            limits: .init(warningAfter: 60, stopAfter: 120, partialFlushEvery: 2), archive: archive,
            storeWriter: TranscriptStoreWriter(store: store))
        let stop = StartGate()
        defer { stop.open(); archive.release() }

        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        await rig.until { rig.clock.sleeperCount >= 2 }
        rig.capture.available = 16_000
        rig.clock.advance(by: 2)
        await rig.until { archive.written == 1 && rig.clock.sleeperCount >= 2 }
        let partial = archive.archive.partialURL(for: id).path
        #expect(FileManager.default.fileExists(atPath: partial))
        // With `saving`, a second stretch is being written as the take ends.
        if saving {
            archive.hold()
            rig.capture.available = 32_000
            rig.clock.advance(by: 2)
            await rig.until { archive.waiting }
        }

        rig.inserter.identitySecure = true
        rig.capture.duringStop = { await stop.wait() }
        let ended = Task {
            switch ending {
            case "released": await rig.controller.handle(.released(at: keyUp))
            case "cancelled": await rig.controller.handle(.cancelled(reason: .escape))
            case "microphone lost": rig.capture.interrupt()
            default: _ = await rig.controller.prepareForTermination()
            }
        }
        await rig.until { rig.log.contains("capture.stop") && (try? store.dictation(id: id))?.isSecure == true }
        archive.release()
        await rig.until { archive.written == (saving ? 2 : 1) && !FileManager.default.fileExists(atPath: partial) }
        // Nothing writes it back while the capture is still stopping.
        await rig.settle()
        #expect(!FileManager.default.fileExists(atPath: partial))
        #expect(!FileManager.default.fileExists(atPath: archive.archive.url(for: id).path))

        stop.open()
        await ended.value
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()
        #expect(!FileManager.default.fileExists(atPath: partial))
        #expect(try store.dictation(id: id)?.isSecure == true)
        // Only the card a lost microphone raises can run the copy's samples, so no other ending reads it.
        #expect(archive.reads == (ending == "microphone lost" ? 1 : 0))
    }

    /// Nothing of a secure take is run after a quit, so its copy is dropped unread, and a stop that brings nothing back still
    /// ends the row without holding up the quit.
    @Test(arguments: ["throws", "empty"])
    func quittingAPasswordTakeWhoseStopBringsNothingNeverReadsTheCopy(stop: String) async throws {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = GatedPartialArchive(archive: AudioArchive(supportDirectory: dir))
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        try archive.archive.appendPartial(samples: capturedTone().samples, id: id)
        rig.inserter.identitySecure = true
        if stop == "throws" { rig.capture.stopError = Boom() } else { rig.capture.audio.samples = [] }

        #expect(await rig.controller.prepareForTermination())

        #expect(archive.reads == 0)
        #expect(!FileManager.default.fileExists(atPath: archive.archive.partialURL(for: id).path))
        let row = try #require(try store.dictation(id: id))
        #expect(row.isSecure == true && row.status == .failed)
    }

    /// The copy is read into memory before it is dropped, so the card still has something to insert.
    @Test func aPasswordTakeWhoseStopSalvagesNothingIsStillOfferedFromMemory() async throws {
        let dir = TestScratch.folder("mouthtype-secure-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let rig = Rig(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        try archive.appendPartial(samples: capturedTone().samples, id: id)
        rig.inserter.identitySecure = true
        rig.capture.stopError = Boom()

        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        #expect(!FileManager.default.fileExists(atPath: archive.partialURL(for: id).path))
        await rig.controller.insertInterrupted()

        #expect(rig.engine.samplesSeen.count == 1)
        #expect(!FileManager.default.fileExists(atPath: archive.url(for: id).path))
    }

    /// Its words wait in memory until they are in a field, then go to History like any take's. Its audio never does.
    @Test(arguments: ["started in a password field", "released in a password field"])
    func aDeliveredPasswordTakeKeepsItsWordsAndNoAudio(kind: String) async throws {
        let take = try stored()
        let rig = take.rig
        defer { try? FileManager.default.removeItem(at: take.dir) }
        let gate = StartGate()
        defer { gate.open() }
        rig.inserter.deliverGate = gate
        rig.engine.result.text = "Um, hello world."
        // As the real inserter reports it: the field the text went into, which is what the row ends up saying.
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 7), finalText: "Hello world.")
        arrange(rig, kind)
        let id = try await take.press()
        await rig.controller.handle(.released(at: keyUp))
        await rig.until { rig.log.contains("inserter.deliver") }

        let held = try #require(try take.store.dictation(id: id))
        #expect(held.status == .transcribed)
        #expect(held.rawText == nil && held.wordTimingsJson == nil && held.boostTermsAppliedJson == nil)
        #expect((held.wordsRaw ?? 0) == 0)
        #expect(!take.hasAudio(id))

        gate.open()
        await rig.controller.waitForProcessing()

        let row = try #require(try take.store.dictation(id: id))
        #expect(row.rawText == "Um, hello world." && row.finalText == "Hello world.")
        #expect(row.wordTimingsJson != nil && row.wordsRaw == 3)
        #expect(row.status == .inserted && row.isSecure != true)
        #expect(try take.store.editOps(id: id).contains { $0.fromText != nil })
        #expect(row.audioPath == nil && row.audioExpiresAt == nil && !take.hasAudio(id))
        #expect(!FileManager.default.fileExists(atPath: take.archive.partialURL(for: id).path))
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct KeyboardLanguageTakeTests {
    @Test func aMatchedKeyboardLanguageIsUsedForTheTake() async {
        let rig = Rig(languageRequest: { .explicit(.english) }, keyboardLanguage: { .german })
        await rig.dictate()
        #expect(rig.engine.languages == [.explicit(.german)])
        #expect(rig.store.capture?.language == DictationLanguage.german.code)
    }

    @Test func noMatchKeepsTheSavedLanguage() async {
        let rig = Rig(languageRequest: { .explicit(.french) }, keyboardLanguage: { nil })
        await rig.dictate()
        #expect(rig.engine.languages == [.explicit(.french)])
    }

    @Test func aMatchWhoseEngineIsNotLoadedFallsBackToTheSavedLanguage() async {
        let rig = Rig(languageRequest: { .explicit(.english) }, keyboardLanguage: { .japanese })
        rig.engine.preparedOverride = false
        await rig.dictate()
        #expect(rig.engine.languages == [.explicit(.english)])
    }

    @Test func eachTakeReadsTheKeyboardAgain() async {
        let current = Box<DictationLanguage?>(.german)
        let rig = Rig(languageRequest: { .explicit(.english) }, keyboardLanguage: { current.value })
        await rig.dictate()
        current.value = nil
        await rig.dictate()
        #expect(rig.engine.languages == [.explicit(.german), .explicit(.english)])
    }

    @MainActor private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @Test func admissionChecksTheMatchedKeyboardLanguage() async {
        let rig = Rig(languageRequest: { .explicit(.english) }, historyPaused: true, keyboardLanguage: { .german })
        rig.engine.readiness = .loading
        // Only German is loaded: the saved English alone would have refused this press.
        rig.engine.preparedFor = { $0 == .explicit(.german) }
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .recording)
        #expect(rig.pill.messages.isEmpty)
    }

    @Test func admissionStillRefusesWhenNeitherLanguageIsLoaded() async {
        let rig = Rig(languageRequest: { .explicit(.english) }, historyPaused: true, keyboardLanguage: { .german })
        rig.engine.readiness = .loading
        rig.engine.preparedFor = { _ in false }
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(rig.controller.phase == .idle)
        #expect(rig.pill.messages == [DictationController.engineLoadingPausedMessage])
    }
}

/// Records what it was asked to translate. `during` runs inside the call, to stand in for something changing mid-translation.
private final class FakeTranslator: TakeTranslating, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [(text: String, from: String, to: String)] = []
    var calls: [(text: String, from: String, to: String)] { lock.withLock { asked } }
    var result: Result<String, any Error> = .success("Bonjour le monde.")
    var during: (@MainActor @Sendable () async throws -> Void)?

    func translate(_ text: String, from: Locale.Language, to: Locale.Language) async throws -> String {
        lock.withLock { asked.append((text, from.minimalIdentifier, to.minimalIdentifier)) }
        try await during?()
        return try result.get()
    }
}

/// A ready cleanup model that answers with `output`.
private struct RewritingSmart: SmartCleaning {
    let output: String
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? { SmartCleanerInfo(id: "rewriting", revision: "1") }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult {
        await SmartCleanup(cleaner: ScriptedCleaner(returning: output), budget: { _ in .seconds(5) }).run(request)
    }
    func recordingStarted() {}
}

@MainActor
@Suite struct TranslatedTakeControllerTests {
    private let french = Locale.Language(identifier: "fr")
    private let password = FocusSnapshot(pid: 7, bundleID: "com.apple.Safari", role: "AXTextField", isSecure: true)

    /// A take started and ended the way the translate shortcut does it.
    private func translatedTake(_ rig: Rig) async {
        await start(rig)
        rig.controller.enqueueAutomation(.toggle, translation: french)
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
    }

    private func start(_ rig: Rig) async {
        rig.controller.enqueueAutomation(.toggle, translation: french)
        await rig.controller.automationTail?.value
    }

    @Test func aTranslatedTakePastesTheTranslationAndHistoryKeepsBoth() async {
        let rig = Rig()
        rig.inserter.result.finalText = "Bonjour le monde."
        await translatedTake(rig)
        #expect(rig.translator.calls.map(\.text) == ["Hello world."])
        #expect(rig.translator.calls.first?.from == "en" && rig.translator.calls.first?.to == "fr")
        #expect(rig.inserter.delivered == ["Bonjour le monde."])
        #expect(rig.store.insertion?.finalText == "Bonjour le monde.")
        #expect(rig.store.insertion?.detText == "Hello world.")
        #expect(rig.store.insertion?.translatedTo == "fr")
        #expect(rig.controller.pendingTranslationTarget == nil)
    }

    /// A translator that hands the words back, and a take no translation was asked for, leave History unmarked.
    @Test func aSkippedTranslationIsNotMarked() async {
        let rig = Rig()
        rig.translator.result = .success("Hello world.")
        await translatedTake(rig)
        #expect(rig.translator.calls.count == 1)
        #expect(rig.store.insertion?.finalText.isEmpty == false)
        #expect(rig.store.insertion?.translatedTo == nil)
        await rig.dictate()
        #expect(rig.translator.calls.count == 1)
        #expect(rig.store.insertion?.translatedTo == nil)
    }

    @Test func anUndoneTranslatedTakeIsMarkedWhenItRuns() async {
        let rig = Rig()
        rig.inserter.result.finalText = "Bonjour le monde."
        await start(rig)
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.controller.undoCancel()
        await rig.controller.waitForProcessing()
        #expect(rig.store.insertion?.finalText == "Bonjour le monde.")
        #expect(rig.store.insertion?.translatedTo == "fr")
    }

    @Test func anInterruptedTranslatedTakeIsMarkedWhenItIsInserted() async {
        let rig = Rig()
        rig.inserter.result.finalText = "Bonjour le monde."
        await start(rig)
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.insertInterrupted()
        #expect(rig.store.insertion?.finalText == "Bonjour le monde.")
        #expect(rig.store.insertion?.translatedTo == "fr")
    }

    @Test func ordinaryAndToneTakesNeverTouchTheTranslator() async {
        let rig = Rig()
        await rig.dictate()
        rig.controller.enqueueAutomation(.toggle, tone: .formal)
        rig.controller.enqueueAutomation(.toggle, tone: .formal)
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.count == 2)
        #expect(rig.translator.calls.isEmpty)
    }

    @Test func aTranslatedTakeDoesNotOfferCorrections() async {
        let rig = Rig()
        let corrections = FakeCorrections()
        rig.controller.corrections = corrections
        await translatedTake(rig)
        #expect(corrections.pastes.isEmpty)
        await rig.dictate()
        #expect(corrections.pastes.count == 1)
    }

    @Test(arguments: TakeTranslationError.allCases)
    func aFailedTranslationPastesNothingAndKeepsTheOriginalOnACard(_ error: TakeTranslationError) async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["See you at six, send it."]
        rig.translator.result = .failure(error)
        await translatedTake(rig)
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.returnsPressed.isEmpty)
        let original = rig.inserter.remembered.last ?? ""
        #expect(original.hasPrefix("See you at six"))
        #expect(original.lowercased().contains("send it"))
        #expect(rig.cards.presented.last == .notTranslated(original, error))
        #expect(rig.store.insertion?.finalText == original)
        #expect(rig.store.insertion?.method == "none")
        #expect(rig.store.insertion?.outcome == "not landed")
        #expect(rig.store.insertion?.translatedTo == nil)
    }

    @Test func anyOtherErrorIsAFailureEvenACancellationThatIsNotTheTakes() async {
        for error in [Boom() as any Error, CancellationError()] {
            let rig = Rig()
            rig.translator.result = .failure(error)
            await translatedTake(rig)
            #expect(rig.inserter.delivered.isEmpty)
            #expect(rig.cards.presented.last == .notTranslated("Hello world.", .failed))
        }
    }

    /// The field a take was released in, and a password field somewhere else in the same app.
    private let releaseField = FocusedElement(AXUIElementCreateApplication(101))
    private var otherPassword: FocusSnapshot {
        var field = password
        field.element = FocusedElement(AXUIElementCreateApplication(102))
        return field
    }

    private func expectNothingKept(_ rig: Rig, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(rig.inserter.delivered.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.inserter.remembered.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.inserter.returnsPressed.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded, sourceLocation: sourceLocation)
        #expect(rig.store.insertion?.finalText.isEmpty != false, sourceLocation: sourceLocation)
    }

    private func expectKept(_ rig: Rig, _ text: String, _ card: DeliveryCard, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(rig.inserter.delivered.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.inserter.returnsPressed.isEmpty, sourceLocation: sourceLocation)
        #expect(rig.inserter.remembered == [text], sourceLocation: sourceLocation)
        #expect(rig.cards.presented.last == card, sourceLocation: sourceLocation)
        #expect(rig.store.insertion?.finalText == text, sourceLocation: sourceLocation)
        #expect(rig.store.insertion?.outcome == "not landed", sourceLocation: sourceLocation)
        #expect(rig.store.secureFinishes.isEmpty, sourceLocation: sourceLocation)
    }

    @Test(arguments: [0, 1])
    func aTakeMeantForASecureFieldIsNeverTranslatedAndNothingIsKept(_ where_: Int) async {
        let rig = Rig()
        rig.inserter.focus.element = releaseField
        switch where_ {
        case 0: rig.inserter.focus.isSecure = true
        default: rig.inserter.identitySecure = true
        }
        rig.inserter.secureNow = otherPassword
        await translatedTake(rig)
        #expect(rig.translator.calls.isEmpty)
        expectNothingKept(rig)
    }

    /// No element was seen at release, or the field found secure is the one released in: it can't be told apart from a
    /// password field the take was meant for.
    @Test(arguments: [0, 1])
    func aSecureFieldThatMayBeTheReleaseFieldKeepsNothing(_ release: Int) async {
        let rig = Rig()
        var field = password
        if release == 1 {
            rig.inserter.focus.element = releaseField
            field.element = releaseField
        }
        rig.inserter.secureNow = field
        await translatedTake(rig)
        #expect(rig.translator.calls.isEmpty)
        expectNothingKept(rig)
    }

    @Test func anUndoneTakeHasNoReleaseFocusSoASecureFieldKeepsNothing() async {
        let rig = Rig()
        rig.inserter.focus.element = releaseField
        await start(rig)
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.inserter.secureNow = otherPassword
        await rig.controller.undoCancel()
        await rig.controller.waitForProcessing()
        #expect(rig.translator.calls.isEmpty)
        expectNothingKept(rig)
    }

    @Test func aPasswordFieldFocusedBeforeTranslationKeepsTheOriginalOnACard() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["See you at six, send it."]
        rig.inserter.focus.element = releaseField
        rig.inserter.secureNow = otherPassword
        await translatedTake(rig)
        #expect(rig.translator.calls.isEmpty)
        let original = rig.inserter.remembered.last ?? ""
        #expect(original.hasPrefix("See you at six"))
        #expect(original.lowercased().contains("send it"))
        expectKept(rig, original, .pasteFailed(original))
        #expect(rig.store.insertion?.translatedTo == nil)
    }

    @Test func aPasswordFieldFocusedDuringAFailedTranslationKeepsTheOriginalOnACard() async {
        let rig = Rig()
        rig.inserter.focus.element = releaseField
        rig.translator.result = .failure(TakeTranslationError.failed)
        let inserter = rig.inserter
        let field = otherPassword
        rig.translator.during = { inserter.secureNow = field }
        await translatedTake(rig)
        expectKept(rig, "Hello world.", .notTranslated("Hello world.", .failed))
    }

    /// The translation is already made, so delivery treats it as any take whose focus moved.
    @Test func aPasswordFieldFocusedDuringTranslationIsNotPastedIntoAndHistoryKeepsTheOriginal() async {
        let rig = Rig()
        rig.inserter.focus.element = releaseField
        let inserter = rig.inserter
        let field = otherPassword
        rig.translator.during = {
            inserter.focus = field
            inserter.secureNow = field
        }
        await translatedTake(rig)
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.remembered == ["Bonjour le monde."])
        #expect(rig.store.insertion?.finalText == "Bonjour le monde.")
        #expect(rig.store.insertion?.detText == "Hello world.")
        #expect(rig.store.secureFinishes.isEmpty)
    }

    @Test func aHeldTranslatedTakeBackAtAPasswordFieldKeepsNothing() async {
        let rig = Rig()
        rig.inserter.focus.element = releaseField
        let inserter = rig.inserter
        let field = otherPassword
        let center = rig.distributedCenter
        rig.translator.during = {
            center.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
            center.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
            inserter.secureNow = field
        }
        await translatedTake(rig)
        expectNothingKept(rig)
    }

    @Test func aTranslatedTakeWithModelCleanupKeepsTheCleanedOriginal() async {
        let rig = Rig(smart: RewritingSmart(output: "Let's grab coffee at two."))
        rig.engine.texts = ["um let's grab coffee at two"]
        await translatedTake(rig)
        #expect(rig.translator.calls.map(\.text) == ["Let's grab coffee at two."])
        #expect(rig.store.insertion?.detText == "Let's grab coffee at two.")
    }

    @Test(arguments: TakeTranslationError.allCases)
    func onlyAMissingLanguageIsNotedForSettings(_ error: TakeTranslationError) async {
        let rig = Rig()
        rig.translator.result = .failure(error)
        await translatedTake(rig)
        #expect(rig.missingTranslationSources.languages == (error == .notInstalled ? [.english] : []))
    }

    @Test func theSecureDiscardWinsOverAFailedTranslation() async {
        let rig = Rig()
        rig.translator.result = .failure(TakeTranslationError.failed)
        let inserter = rig.inserter
        let password = password
        rig.translator.during = { inserter.secureNow = password }
        await translatedTake(rig)
        #expect(rig.inserter.remembered.isEmpty)
        #expect(rig.cards.presented.last == DeliveryCard.secureDiscarded)
    }

    @Test func aScreenThatLocksDuringTranslationHoldsTheTake() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.texts = ["See you at six, send it."]
        let center = rig.distributedCenter
        rig.translator.during = { center.post(name: ScreenInterruptionObserver.screenLocked, object: nil) }
        await translatedTake(rig)
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.returnsPressed.isEmpty)
        #expect(rig.inserter.remembered == ["Bonjour le monde."])
        #expect(rig.cards.presented.last?.transcript == "Bonjour le monde.")
        #expect(rig.store.insertion?.detText?.lowercased().contains("send it") == true)
    }

    /// Both holds keep the translation: the Copy card has it, and so does the History row.
    @Test(arguments: ["focus moved", "screen locked"])
    func aHeldTranslatedTakeKeepsTheTranslationAndItsLanguageInHistory(why: String) async throws {
        let dir = TestScratch.folder("mouthtype-held-translation")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let rig = Rig(storeWriter: TranscriptStoreWriter(store: store))
        rig.inserter.focus.element = releaseField
        var elsewhere = rig.inserter.focus
        elsewhere.element = FocusedElement(AXUIElementCreateApplication(102))
        let inserter = rig.inserter
        let center = rig.distributedCenter
        rig.translator.during = { [elsewhere] in
            if why == "focus moved" {
                inserter.focus = elsewhere
            } else {
                center.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
            }
        }
        await translatedTake(rig)

        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Bonjour le monde.")
        let id = try #require(try store.recentTakes(limit: 1).first?.id)
        let row = try #require(try store.dictation(id: id))
        #expect(row.finalText == "Bonjour le monde." && row.translatedTo == "fr")
        #expect(row.insertOutcome == "not landed")
    }

    @Test(arguments: ["escape", "pillClick"])
    func escapeAndAPillClickStopATranslationInProgress(way: String) async {
        let rig = Rig()
        rig.translator.during = { try await Task.sleep(for: .seconds(30)) }
        await start(rig)
        rig.controller.enqueueAutomation(.toggle, translation: french)
        await rig.controller.automationTail?.value
        await rig.until { !rig.translator.calls.isEmpty }
        if way == "escape" {
            await rig.controller.handle(.cancelled(reason: .escape))
        } else {
            rig.controller.handle(control: .pill)
        }
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.store.finishes.last?.0 == .cancelled)
    }

    /// The translation of an hour's take can run for a while with nobody at the Mac.
    @Test func aLimitStoppedTakeStaysAwakeUntilItsTranslationEnds() async {
        let rig = Rig(limits: .init(warningAfter: 3, stopAfter: 5, partialFlushEvery: 2))
        let gate = StartGate()
        rig.translator.during = { await gate.wait() }
        await start(rig)
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 3)
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 2)
        await rig.until { !rig.translator.calls.isEmpty }
        #expect(rig.activity.held == 1)
        gate.open()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered == ["Bonjour le monde."])
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: 2)
        await rig.until { rig.activity.held == 0 }
        #expect(rig.activity.peak == 1)
    }

    @Test func cancellingDuringTranslationPastesNothing() async {
        let rig = Rig()
        rig.translator.during = { try await Task.sleep(for: .seconds(30)) }
        await start(rig)
        rig.controller.enqueueAutomation(.toggle)
        await rig.controller.automationTail?.value
        await rig.until { !rig.translator.calls.isEmpty }
        rig.controller.cancelProcessing()
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.inserter.remembered.isEmpty)
        #expect(rig.store.finishes.last?.0 == .cancelled)
    }

    @Test func aRefusedStartDoesNotLeakIntoTheNextTake() async {
        let rig = Rig()
        rig.controller.canStartRecording = { false }
        await start(rig)
        #expect(rig.controller.pendingTranslationTarget == nil)
        rig.controller.canStartRecording = { true }
        await rig.dictate()
        #expect(rig.translator.calls.isEmpty)
        #expect(rig.inserter.delivered == ["Hello world."])
    }

    @Test func theTargetIsFixedWhenTheTakeStarts() async {
        let rig = Rig()
        await start(rig)
        // The setting changed, and the shortcut pressed again to stop carries the new language.
        rig.controller.enqueueAutomation(.toggle, translation: Locale.Language(identifier: "de"))
        await rig.controller.automationTail?.value
        await rig.controller.waitForProcessing()
        #expect(rig.translator.calls.map(\.to) == ["fr"])
    }
}

/// What `onTakeEvent` says for every way a take can start and end.
@MainActor @Suite(.timeLimit(.minutes(1))) struct TakeEventTests {
    private final class Events {
        var all: [TakeEvent] = []
        var shape: [String] { all.map { $0.name.rawValue + ($0.outcome.map { ":\($0.rawValue)" } ?? "") } }
        func shape(of take: String) -> [String] {
            all.filter { $0.take == take }.map { $0.name.rawValue + ($0.outcome.map { ":\($0.rawValue)" } ?? "") }
        }
        var takes: [String] { all.filter { $0.name == .started }.map(\.take) }
    }

    private static let notes = "com.apple.Notes"

    private func watch(_ rig: Rig) -> Events {
        let events = Events()
        rig.controller.onTakeEvent = { events.all.append($0) }
        return events
    }

    private func shape(_ outcome: String) -> [String] { ["started", "stopped", "finished:\(outcome)"] }

    @Test func aNormalTakeSendsEachEventOnce() async throws {
        let rig = Rig()
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("inserted"))
        #expect(events.all.map(\.app) == [Self.notes, Self.notes, Self.notes])
        #expect(events.all.map(\.text) == [nil, nil, "Hello world."])
        let take = try #require(events.all.first?.take)
        #expect(events.all.allSatisfy { $0.take == take && $0.time == FakeClock.wall })
        #expect(rig.store.start?.id == take)
    }

    @Test func aPausedHistoryStillGivesTheText() async {
        let rig = Rig(historyPaused: true)
        let events = watch(rig)
        await rig.dictate()
        #expect(events.all.last?.text == "Hello world.")
    }

    @Test func aHandsFreeTakeSendsEachEventOnceThroughAPause() async {
        let rig = Rig()
        let events = watch(rig)
        await rig.lockIn()
        rig.controller.togglePause()
        rig.controller.togglePause()
        #expect(events.shape == ["started"])
        rig.controller.stopHandsFree()
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("inserted"))
    }

    @Test func aShortTapEndsEmpty() async {
        let rig = Rig()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.discarded(reason: .tooShort))
        #expect(events.shape == shape("empty"))
        #expect(events.all.last?.text == nil)
    }

    @Test(arguments: ["silent", "nothing heard", "only fillers"])
    func aTakeWithNoWordsEndsEmpty(how: String) async {
        let silent = CapturedAudio(
            samples: [Float](repeating: 0, count: 32_000), sampleRate: 16_000, deviceUID: "uid", deviceName: "Test Mic",
            deviceTransport: "built-in", firstSampleMs: 30, firstNonzeroMs: 45, captureStartMs: 12, audioMs: 2_000)
        let rig = Rig(audio: how == "silent" ? silent : capturedTone())
        if how == "nothing heard" { rig.engine.result.text = ""; rig.engine.result.words = [] }
        if how == "only fillers" { rig.engine.result.text = "Um."; rig.engine.result.words = [] }
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("empty"))
        #expect(events.all.last?.text == nil)
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test func aTakeThatWasOnlyTheSendPhraseEndsEmpty() async {
        let rig = Rig(spokenSend: SpokenSend(phrases: ["send it"]))
        rig.engine.result.text = "Send it."
        rig.engine.result.words = []
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("empty"))
    }

    @Test(arguments: [true, false])
    func aCancelledTakeEndsCancelled(audioComesBack: Bool) async {
        let rig = Rig()
        if !audioComesBack { rig.capture.stopError = Boom() }
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(events.shape == shape("cancelled"))
    }

    @Test func undoingACancelFinishesTheSameTakeAgain() async {
        let rig = Rig()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        await rig.controller.undoCancel()
        #expect(events.shape == shape("cancelled") + ["finished:inserted"])
        #expect(Set(events.all.map(\.take)).count == 1)
        #expect(events.all.last?.text == "Hello world.")
    }

    @Test func cancellingAnUndoneTakeFinishesItAsCancelledAgain() async {
        let rig = Rig()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.engine.holds = 1
        let undo = Task { await rig.controller.undoCancel() }
        await rig.engine.waitForHeld()
        rig.controller.cancelProcessing()
        rig.engine.releaseHeld()
        await undo.value
        #expect(events.shape == shape("cancelled") + ["finished:cancelled"])
    }

    // MARK: Running a take again

    /// Starts a take and ends it the way a card can run again: Esc for Undo, a lost microphone for Insert.
    private func endForLater(_ rig: Rig, _ path: String, beforeEnd: () -> Void = {}) async {
        await rig.controller.handle(.pressed(at: keyDown))
        beforeEnd()
        if path == "undo" {
            await rig.controller.handle(.cancelled(reason: .escape))
        } else {
            rig.capture.interrupt()
            await rig.until { rig.controller.phase == .idle }
        }
    }

    private func runAgain(_ rig: Rig, _ path: String) async {
        if path == "undo" { await rig.controller.undoCancel() } else { await rig.controller.insertInterrupted() }
    }

    private static func firstEnding(_ path: String) -> String { path == "undo" ? "cancelled" : "failed" }

    /// Makes the next identity reads find `what`, or an ordinary field again.
    private func keyUpRead(_ rig: Rig, finds what: String?) {
        rig.inserter.identitySecure = what == "password"
        rig.inserter.identityUnread = what == "unread"
        rig.inserter.identityLookupFails = what == "lookup failed"
    }

    @Test(arguments: ["undo", "insert"], ["password", "unread", "lookup failed"])
    func aTakeEndedAtAnUnclearFieldNamesNoAppThenOrLater(path: String, found: String) async {
        let rig = Rig()
        let events = watch(rig)
        await endForLater(rig, path) { keyUpRead(rig, finds: found) }
        keyUpRead(rig, finds: nil)
        await runAgain(rig, path)
        let password = found == "password"
        #expect(
            events.shape == [
                "started", "stopped", "finished:\(password ? "empty" : Self.firstEnding(path))",
                "finished:\(password ? "empty" : "inserted")",
            ])
        #expect(events.all.map(\.app) == [Self.notes, nil, nil, nil])
        #expect(events.all.allSatisfy { $0.text == nil })
    }

    /// Cancelled in an ordinary field, then Undo pressed, or the text delivered, from a password field.
    @Test(arguments: ["undo", "insert"], ["pressed", "delivered"])
    func aPasswordFieldWhenTheTakeIsRunAgainNamesNoAppAndNoText(path: String, when: String) async {
        let rig = Rig()
        let events = watch(rig)
        await endForLater(rig, path)
        rig.engine.holds = 1
        keyUpRead(rig, finds: when == "pressed" ? "password" : nil)
        let again = Task { await runAgain(rig, path) }
        await rig.engine.waitForHeld()
        keyUpRead(rig, finds: when == "delivered" ? "password" : nil)
        rig.engine.releaseHeld()
        await again.value
        #expect(events.shape == ["started", "stopped", "finished:\(Self.firstEnding(path))", "finished:empty"])
        #expect(events.all.map(\.app) == [Self.notes, Self.notes, Self.notes, nil])
        #expect(events.all.last?.text == nil)
    }

    /// Nothing is delivered, so the read as the card is answered is the only one.
    @Test(arguments: ["undo", "insert"])
    func aRunThatFailsAfterBeingAskedForAtAPasswordFieldNamesNoApp(path: String) async {
        let rig = Rig()
        let events = watch(rig)
        await endForLater(rig, path)
        keyUpRead(rig, finds: "password")
        rig.engine.error = Boom()
        await runAgain(rig, path)
        #expect(events.shape == ["started", "stopped", "finished:\(Self.firstEnding(path))", "finished:empty"])
        #expect(events.all.last?.app == nil)
    }

    @Test(arguments: ["undo", "insert"], ["same field", "password field", "container", "container from the start"])
    func runningATakeAgainUnderSecureInput(path: String, at place: String) async {
        let rig = Rig()
        rig.inserter.focus.element = Self.element(7)
        if place == "container from the start" { rig.inserter.focus.role = "AXGroup" }
        rig.inserter.isSecureInputEnabled = true
        let events = watch(rig)
        await endForLater(rig, path)
        if place == "password field" { keyUpRead(rig, finds: "password") }
        if place == "container" {
            rig.inserter.focus.element = Self.element(9)
            rig.inserter.focus.role = "AXGroup"
        }
        await runAgain(rig, path)
        #expect(events.all.count == 4)
        switch place {
        case "same field":
            #expect(events.all.map(\.app) == [Self.notes, Self.notes, Self.notes, Self.notes])
            #expect(events.all.last?.text == "Hello world.")
        case "container from the start":
            #expect(events.all.allSatisfy { $0.app == nil && $0.text == nil })
        default:
            #expect(events.all.map(\.app) == [Self.notes, Self.notes, Self.notes, nil])
            #expect(events.all.last?.text == nil)
        }
        #expect(events.all.last?.outcome == (place == "password field" ? .empty : .inserted))
    }

    // MARK: Reads only the events need

    @Test(arguments: ["undo", "insert"])
    func withNoScriptChosenOnlyTheEndOfATakeReadsFocus(path: String) async {
        let rig = Rig()
        _ = watch(rig)
        rig.controller.wantsTakeEvents = { false }
        await endForLater(rig, path)
        // Whether it ended in a password field matters with no script too.
        #expect(rig.log.all.filter { $0 == "inserter.identity" }.count == 1)
        await runAgain(rig, path)
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(rig.log.all.filter { $0 == "inserter.identity" }.count == 1)
    }

    @Test(arguments: ["undo", "insert"])
    func aScriptChosenAfterTheTakeEndedGetsNoAppOrText(path: String) async {
        let rig = Rig()
        let events = watch(rig)
        let chosen = Captured(false)
        rig.controller.wantsTakeEvents = { chosen.value }
        await endForLater(rig, path)
        chosen.value = true
        await runAgain(rig, path)
        #expect(events.all.last?.outcome == .inserted)
        #expect(events.all.last?.app == nil && events.all.last?.text == nil)
    }

    /// The stop leaves the main actor, as the microphone's does, so it gets there while a read blocks the main actor.
    @Test func cancelStopsTheMicrophoneBeforeWaitingOnASlowRead() async {
        let rig = Rig()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        let stopped = DispatchSemaphore(value: 0)
        var promptly = false
        rig.capture.duringStop = { await Task.detached { _ = stopped.signal() }.value }
        rig.inserter.duringSnapshotIdentity = { promptly = stopped.wait(timeout: .now() + 5) == .success }
        await rig.controller.handle(.cancelled(reason: .escape))
        #expect(promptly)
        #expect(events.shape == shape("cancelled"))
    }

    /// A password panel can close at any wait, so the read comes before the first one.
    @Test func cancelReadsAPasswordFieldBeforeAnythingElseRuns() async {
        let rig = Rig()
        await rig.controller.handle(.pressed(at: keyDown))
        rig.inserter.identitySecure = true
        let closing = Task { @MainActor in rig.inserter.identitySecure = false }
        await rig.controller.handle(.cancelled(reason: .escape))
        await closing.value
        await rig.controller.undoCancel()
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last == .secureDiscarded)
    }

    // MARK: Reads with the screen away

    private func lock(_ rig: Rig) {
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
    }

    @Test func aTakeStartedWithTheScreenAwayNamesNoApp() async {
        let rig = Rig()
        let events = watch(rig)
        lock(rig)
        await rig.dictate()
        #expect(events.shape == shape("kept"))
        #expect(events.all.allSatisfy { $0.app == nil && $0.text == nil })
    }

    /// A password field read as the screen locks still discards the take, so `empty` is what happened to it.
    @Test(arguments: ["ordinary", "password"])
    func aScreenLockAtReleaseNamesNoApp(found: String) async {
        let rig = Rig()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        keyUpRead(rig, finds: found == "password" ? found : nil)
        lock(rig)
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape(found == "password" ? "empty" : "kept"))
        #expect(events.all.map(\.app) == [Self.notes, nil, nil])
        #expect(events.all.last?.text == nil)
    }

    /// The system says locked before the notification arrives.
    @Test func aMicrophoneLostWithTheScreenLockedKeepsItsOutcome() async {
        let rig = Rig()
        let events = watch(rig)
        await endForLater(rig, "insert") {
            rig.screenState.locked = true
            keyUpRead(rig, finds: "password")
        }
        #expect(events.shape == shape("failed"))
        #expect(events.all.map(\.app) == [Self.notes, nil, nil])
    }

    @Test(arguments: ["undo", "insert"], ["ordinary", "password"])
    func aTakeRunAgainWithTheScreenLockedKeepsItsOutcome(path: String, endedAt: String) async {
        let rig = Rig()
        let events = watch(rig)
        let password = endedAt == "password"
        await endForLater(rig, path) { keyUpRead(rig, finds: password ? endedAt : nil) }
        rig.engine.holds = 1
        let again = Task { await runAgain(rig, path) }
        await rig.engine.waitForHeld()
        lock(rig)
        keyUpRead(rig, finds: "password")
        rig.engine.releaseHeld()
        await again.value
        #expect(events.all.last?.outcome == (password ? .empty : .kept))
        #expect(events.all.last?.app == nil && events.all.last?.text == nil)
    }

    /// The screen is back before the run finishes, but it went away since the card was answered.
    @Test(arguments: ["undo", "insert"])
    func aLockAndUnlockWhileATakeRunsAgainHoldsItOnACard(path: String) async {
        let rig = Rig()
        await endForLater(rig, path)
        rig.engine.holds = 1
        let again = Task { await runAgain(rig, path) }
        await rig.engine.waitForHeld()
        lock(rig)
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenUnlocked, object: nil)
        rig.engine.releaseHeld()
        await again.value
        #expect(rig.inserter.delivered.isEmpty)
        #expect(rig.cards.presented.last?.transcript == "Hello world.")
    }

    /// The lock arrives during the delivery, whose last read was of the lock screen.
    @Test func aLockDuringDeliveryKeepsTheTakeKept() async {
        let rig = Rig()
        let events = watch(rig)
        var lockScreen = rig.inserter.focus
        lockScreen.isSecure = true
        rig.inserter.result = DeliveryResult(
            method: .none, outcome: .failed(DeliveryResult.screenAwayReason), focusMoved: false, target: lockScreen,
            finalText: "Hello world.")
        rig.inserter.afterDeliver = { lock(rig) }
        await rig.dictate()
        #expect(events.shape == shape("kept"))
        #expect(events.all.map(\.app) == [Self.notes, Self.notes, nil])
        #expect(events.all.last?.text == nil)
    }

    @Test(arguments: ["start", "release", "neither"])
    func deliveryIsToldSecureInputWasOn(at moment: String) async {
        let rig = Rig()
        rig.inserter.isSecureInputEnabled = moment == "start"
        await rig.controller.handle(.pressed(at: keyDown))
        // The start read is over once the press returns.
        rig.inserter.isSecureInputEnabled = moment == "release"
        await rig.controller.handle(.released(at: keyUp))
        rig.inserter.isSecureInputEnabled = false
        await rig.controller.waitForProcessing()
        #expect(rig.inserter.secureInputSeen == [moment != "neither"])
    }

    @Test(arguments: ["undo", "insert"])
    func aTakeRunAgainRemembersSecureInputFromWhereItEnded(path: String) async {
        let rig = Rig()
        await endForLater(rig, path) { rig.inserter.isSecureInputEnabled = true }
        rig.inserter.isSecureInputEnabled = false
        await runAgain(rig, path)
        #expect(rig.inserter.secureInputSeen == [true])
    }

    /// A password field in an app that exposes no element leaves Secure Input as the only sign. Focus moving away, or
    /// cancelling, ends the take before delivery would have looked.
    @Test(arguments: ["start", "release"], ["focus moved", "cancelled"])
    func noElementUnderSecureInputNamesNoAppAndNoText(at moment: String, ending: String) async {
        let rig = Rig()
        #expect(rig.inserter.focus.element == nil)
        rig.engine.holds = 1
        let events = watch(rig)
        rig.inserter.isSecureInputEnabled = moment == "start"
        await rig.controller.handle(.pressed(at: keyDown))
        rig.inserter.isSecureInputEnabled = moment == "release"
        await rig.controller.handle(.released(at: keyUp))
        rig.inserter.isSecureInputEnabled = false
        await rig.engine.waitForHeld()
        if ending == "cancelled" {
            await rig.controller.handle(.cancelled(reason: .escape))
        } else {
            rig.inserter.focus.pid = 8
        }
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape(ending == "cancelled" ? "cancelled" : "kept"))
        #expect(events.all.map(\.app) == [moment == "start" ? nil : Self.notes, nil, nil])
        #expect(events.all.allSatisfy { $0.text == nil })
    }

    /// Dictates with Secure Input as given at each key, then lets the take end as `ending` says.
    private func take(
        _ rig: Rig, ending: String, secureAtPress: Bool = false, secureAtRelease: Bool = false,
        beforeRelease: () -> Void = {}
    ) async -> Events {
        rig.engine.holds = 1
        let events = watch(rig)
        rig.inserter.isSecureInputEnabled = secureAtPress
        await rig.controller.handle(.pressed(at: keyDown))
        beforeRelease()
        rig.inserter.isSecureInputEnabled = secureAtRelease
        await rig.controller.handle(.released(at: keyUp))
        rig.inserter.isSecureInputEnabled = false
        await rig.engine.waitForHeld()
        if ending == "cancelled" { await rig.controller.handle(.cancelled(reason: .escape)) }
        if ending == "focus moved" { rig.inserter.focus.pid = 8 }
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        let outcome = ["inserted": "inserted", "focus moved": "kept", "cancelled": "cancelled"][ending] ?? ""
        #expect(events.shape == shape(outcome))
        return events
    }

    private static func element(_ pid: pid_t) -> FocusedElement { FocusedElement(AXUIElementCreateApplication(pid)) }

    private static let endings = ["inserted", "focus moved", "cancelled"]

    /// An app may report a container, its web page or its window in place of the password field.
    @Test(arguments: ["AXGroup", "AXWebArea", "AXWindow", "AXUnknown"], ["start", "release"])
    func anUnconfirmedFieldUnderSecureInputNamesNoAppAndNoText(role: String, at moment: String) async {
        for ending in Self.endings {
            let rig = Rig()
            rig.inserter.focus.element = Self.element(7)
            rig.inserter.focus.role = role
            let events = await take(rig, ending: ending, secureAtPress: moment == "start", secureAtRelease: moment == "release")
            #expect(events.all.map(\.app) == [moment == "start" ? nil : Self.notes, nil, nil], "\(ending)")
            #expect(events.all.allSatisfy { $0.text == nil }, "\(ending)")
        }
    }

    @Test(arguments: ["AXTextField", "AXTextArea"], ["inserted", "focus moved", "cancelled"])
    func aFoundElementUnderSecureInputIsStillAnOrdinaryField(role: String, ending: String) async {
        let rig = Rig()
        rig.inserter.focus.element = Self.element(7)
        rig.inserter.focus.role = role
        let events = await take(rig, ending: ending, secureAtPress: true, secureAtRelease: true)
        #expect(events.all.map(\.app) == [Self.notes, Self.notes, Self.notes])
        #expect(events.all.last?.text == (ending == "cancelled" ? nil : "Hello world."))
    }

    @Test(arguments: ["inserted", "focus moved", "cancelled"])
    func aReleaseInAnotherElementUnderSecureInputNamesNoApp(ending: String) async {
        let rig = Rig()
        rig.inserter.focus.element = Self.element(7)
        let events = await take(rig, ending: ending, secureAtRelease: true) { rig.inserter.focus.element = Self.element(9) }
        #expect(events.all.map(\.app) == [Self.notes, nil, nil])
        #expect(events.all.allSatisfy { $0.text == nil })
    }

    @Test(arguments: ["AXGroup", "AXWindow"])
    func withSecureInputOffAnUnconfirmedFieldIsOrdinary(role: String) async {
        let rig = Rig()
        rig.inserter.focus.element = Self.element(7)
        rig.inserter.focus.role = role
        let events = await take(rig, ending: "inserted") { rig.inserter.focus.element = Self.element(9) }
        #expect(events.all.map(\.app) == [Self.notes, Self.notes, Self.notes])
        #expect(events.all.last?.text == "Hello world.")
    }

    /// Secure Input can come or go while a focus read is under way.
    @Test(arguments: ["start", "release"], ["before", "after"])
    func secureInputOnEitherSideOfAFocusReadCounts(read: String, side: String) async {
        let rig = Rig()
        rig.inserter.focus.element = Self.element(7)
        rig.inserter.focus.role = "AXGroup"
        let inserter = rig.inserter
        let flip: @MainActor () -> Void = {
            inserter.isSecureInputEnabled = side == "after"
        }
        if read == "start" { inserter.duringSnapshotFocus = flip } else { inserter.duringSnapshotIdentity = flip }
        let events = watch(rig)
        inserter.isSecureInputEnabled = read == "start" && side == "before"
        await rig.controller.handle(.pressed(at: keyDown))
        inserter.duringSnapshotFocus = nil
        inserter.isSecureInputEnabled = read == "release" && side == "before"
        await rig.controller.handle(.released(at: keyUp))
        inserter.isSecureInputEnabled = false
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("inserted"))
        #expect(events.all.map(\.app) == [read == "start" ? nil : Self.notes, nil, nil])
        #expect(events.all.allSatisfy { $0.text == nil })
    }

    @Test func escapeDuringProcessingEndsCancelled() async {
        let rig = Rig()
        rig.engine.holds = 1
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(events.shape == ["started", "stopped"])
        await rig.controller.handle(.cancelled(reason: .escape))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("cancelled"))
    }

    @Test(arguments: ["engine", "capture stop", "model load"])
    func aFailureEndsFailed(where part: String) async {
        let rig = Rig()
        switch part {
        case "engine": rig.engine.error = Boom()
        case "capture stop": rig.capture.stopError = Boom()
        default: rig.engine.readiness = .loading
        }
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        if part == "model load" {
            await rig.until { rig.clock.sleeperCount >= 1 }
            rig.engine.readiness = .failed
            rig.clock.advance(by: 1)
        }
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("failed"))
        #expect(events.all.last?.text == nil)
    }

    @Test(arguments: ["insert", "discard", "close"])
    func aLostMicrophoneEndsFailedAndOnlyInsertFinishesAgain(answer: String) async {
        let rig = Rig()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        #expect(events.shape == shape("failed"))
        switch answer {
        case "insert": await rig.controller.insertInterrupted()
        case "discard": await rig.controller.discardInterrupted()
        default: rig.cards.onDismissed?(.micDisconnected(seconds: 2))
        }
        #expect(events.shape == shape("failed") + (answer == "insert" ? ["finished:inserted"] : []))
        #expect(Set(events.all.map(\.take)).count == 1)
    }

    @Test func aLostMicrophoneWithNoAudioEndsFailed() async {
        let rig = Rig()
        rig.capture.stopError = Boom()
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.capture.interrupt()
        await rig.until { rig.controller.phase == .idle }
        #expect(events.shape == shape("failed"))
    }

    @Test(arguments: [false, true])
    func aScreenLockKeepsTheTake(handsFree: Bool) async {
        let rig = Rig()
        let events = watch(rig)
        if handsFree { await rig.lockIn() } else { await rig.controller.handle(.pressed(at: keyDown)) }
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.until { rig.controller.phase == .idle }
        #expect(events.shape == shape("kept"))
        // The read at the lock may have been of the lock screen.
        #expect(events.all.map(\.app) == [Self.notes, nil, nil])
        #expect(events.all.last?.text == nil)
    }

    /// The standard limits, on the fake clock: 60 minutes, or 20 for a take Whisper reads.
    @Test(arguments: [nil, WhisperEngine.turboID])
    func theLengthLimitEndsTheTakeOnce(engine: String?) async {
        let rig = Rig()
        rig.engine.readingID = engine
        let limit = DictationController.Limits.standard.take(readBy: engine ?? "parakeet")
        #expect(limit.stopAfter == (engine == nil ? 60 * 60 : 20 * 60))
        let events = watch(rig)
        await rig.lockIn()
        await rig.until { rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: limit.warningAfter)
        await rig.until { rig.cards.presented.contains(.limitWarning(stopsAfter: limit.stopAfter)) && rig.clock.sleeperCount >= 1 }
        rig.clock.advance(by: limit.stopAfter - limit.warningAfter - 1)
        await rig.settle()
        #expect(events.shape == ["started"])
        rig.clock.advance(by: 1)
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("inserted"))
    }

    @Test func twoQueuedTakesEachGetTheirOwnEventsInOrder() async throws {
        let rig = Rig()
        rig.engine.holds = 1
        rig.engine.texts = ["First.", "Second."]
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        await rig.controller.handle(.pressed(at: keyUp + 1_000_000_000))
        await rig.controller.handle(.released(at: keyUp + 3_000_000_000))
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        try #require(events.takes.count == 2)
        for take in events.takes { #expect(events.shape(of: take) == shape("inserted")) }
        #expect(events.all.filter { $0.name == .finished }.map(\.take) == events.takes)
        #expect(events.all.map(\.name) == [.started, .stopped, .started, .stopped, .finished, .finished])
    }

    @Test(arguments: ["start failure", "busy", "microphone lost", "screen locked", "quit"])
    func aRecordingThatNeverGotGoingSendsNothing(how: String) async {
        let rig = Rig()
        var quitting: Task<Bool, Never>?
        switch how {
        case "start failure": rig.capture.startError = Boom()
        case "busy": rig.capture.startError = CaptureError.busy(.voiceEdit)
        default:
            rig.capture.duringStart = {
                switch how {
                case "microphone lost": rig.capture.interrupt()
                case "screen locked": rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
                default: quitting = Task { await rig.controller.prepareForTermination() }
                }
                for _ in 0..<5 { await Task.yield() }
            }
        }
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        _ = await quitting?.value
        await rig.until { rig.controller.phase != .recording }
        await rig.controller.waitForProcessing()
        #expect(events.all.isEmpty)
    }

    @Test(arguments: [true, false])
    func quittingDuringARecordingEndsIt(audioComesBack: Bool) async {
        let rig = Rig()
        if !audioComesBack { rig.capture.stopError = Boom() }
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        #expect(await rig.controller.prepareForTermination())
        #expect(events.shape == shape("failed"))
    }

    @Test func quittingDuringProcessingEndsTheTake() async {
        let rig = Rig()
        rig.engine.holds = 1
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        #expect(await rig.controller.prepareForTermination())
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("failed"))
        #expect(rig.inserter.delivered.isEmpty)
    }

    @Test(arguments: [
        (DeliveryResult.Method.paste, DeliveryResult.Outcome.unknown, "inserted"),
        (.typed, .unknown, "inserted"),
        (.clipboardOnly, .unknown, "kept"),
        (.paste, .partialPaste, "kept"),
        (.typed, .partialPaste, "kept"),
        (.none, .failed("no"), "kept"),
        (.paste, .failed(DeliveryResult.screenAwayReason), "kept"),
        (.none, .unknown, "empty"),
    ])
    func theOutcomeFollowsTheDeliveryResult(method: DeliveryResult.Method, outcome: DeliveryResult.Outcome, expected: String) async {
        let rig = Rig()
        rig.inserter.result = DeliveryResult(method: method, outcome: outcome, focusMoved: false, target: nil, finalText: "Hello world.")
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape(expected))
        #expect(events.all.last?.text == (expected == "empty" ? nil : "Hello world."))
    }

    @Test func aTakeForgottenPartwayThroughTypingIsKeptWithNoText() async {
        let rig = Rig()
        rig.inserter.result = DeliveryResult(method: .typed, outcome: .unknown, focusMoved: false, target: nil, finalText: "")
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("kept") && events.all.last?.text == nil)
    }

    @Test func aTakeDeletedFromHistoryWhileInFlightGivesNoText() async {
        let rig = Rig()
        rig.engine.holds = 1
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        await rig.controller.handle(.released(at: keyUp))
        await rig.engine.waitForHeld()
        rig.controller.discardPending(for: events.takes[0])
        rig.engine.releaseHeld()
        await rig.controller.waitForProcessing()
        #expect(events.shape == shape("inserted") && events.all.last?.text == nil)
    }

    // MARK: Password fields

    private static func discard(blocked: Bool, target: FocusSnapshot? = nil) -> DeliveryResult {
        DeliveryResult(
            method: .none, outcome: .secureDiscard, focusMoved: false, target: target, finalText: "", secureInputBlocked: blocked,
            withholdsTranscript: !blocked)
    }

    @Test func aTakeStartedInAPasswordFieldNamesNoAppAndNoText() async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        // Even a result claiming the text went in gives nothing away.
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("empty"))
        #expect(events.all.allSatisfy { $0.app == nil && $0.text == nil })
    }

    /// The key-up read comes before `stopped`, so only `started` went before the field was known.
    @Test func aTakeReleasedInAPasswordFieldNamesNoAppFromTheStopOn() async {
        let rig = Rig()
        rig.inserter.identitySecure = true
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("empty"))
        #expect(events.all.map(\.app) == [Self.notes, nil, nil])
        #expect(events.all.allSatisfy { $0.text == nil })
    }

    @Test(arguments: [false, true])
    func aReleaseInAPasswordFieldHoldsWhenTheTakeNeverReachesDelivery(engineFails: Bool) async {
        let rig = Rig()
        rig.inserter.identitySecure = true
        if engineFails { rig.engine.error = Boom() } else { rig.engine.result.text = ""; rig.engine.result.words = [] }
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("empty"))
        #expect(events.all.last?.app == nil)
    }

    @Test(arguments: [false, true])
    func aDeliveryDiscardedForAPasswordFieldNamesNoAppAndNoText(secureInputOnly: Bool) async {
        let rig = Rig()
        rig.inserter.result = Self.discard(blocked: secureInputOnly)
        let events = watch(rig)
        await rig.dictate()
        // Secure Input alone leaves the text on a card, but the field can't be ruled out as a password field.
        #expect(events.shape == shape(secureInputOnly ? "kept" : "empty"))
        #expect(events.all.last?.app == nil && events.all.last?.text == nil)
        #expect(events.all.first?.app == Self.notes)
    }

    @Test func aSecureDeliveryTargetIsEnough() async {
        let rig = Rig()
        rig.inserter.result = DeliveryResult(
            method: .paste, outcome: .unknown, focusMoved: false, target: FocusSnapshot(pid: 7, isSecure: true), finalText: "Hello world.")
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("empty"))
        #expect(events.all.last?.app == nil && events.all.last?.text == nil)
    }

    @Test func aHeldTakeBackAtAPasswordFieldNamesNoAppAndNoText() async {
        let rig = Rig()
        rig.inserter.secureNow = FocusSnapshot(pid: 7, bundleID: Self.notes, isSecure: true)
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.distributedCenter.post(name: ScreenInterruptionObserver.screenLocked, object: nil)
        await rig.until { rig.controller.phase == .idle }
        #expect(events.shape == shape("empty"))
        #expect(events.all.last?.app == nil && events.all.last?.text == nil)
    }

    @Test(arguments: ["field unread", "lookup failed", "another app answered", "read missed its budget"])
    func anUnclearStartFieldNamesNoAppAndNoText(how: String) async {
        let rig = Rig()
        let gate = DispatchSemaphore(value: 0)
        switch how {
        case "field unread": rig.inserter.focus.secureUnread = true
        case "lookup failed": rig.inserter.focus.lookupFailed = true
        case "another app answered":
            rig.inserter.duringSnapshotFocus = { rig.inserter.focus.pid = 99 }
        default:
            rig.inserter.detailGate = gate
            rig.controller.startFocusBudget = 0.05
        }
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        rig.inserter.duringSnapshotFocus = nil
        await rig.controller.handle(.released(at: keyUp))
        await rig.controller.waitForProcessing()
        gate.signal()
        // The outcome is still told: nothing says it was a password field.
        #expect(events.shape == shape("inserted"))
        #expect(events.all.allSatisfy { $0.app == nil && $0.text == nil })
    }

    @Test(arguments: ["secure status", "element lookup"])
    func anUnreadKeyUpFieldNamesNoAppAndNoTextFromTheStopOn(unread: String) async {
        let rig = Rig()
        if unread == "secure status" { rig.inserter.identityUnread = true } else { rig.inserter.identityLookupFails = true }
        let events = watch(rig)
        await rig.dictate()
        #expect(events.shape == shape("inserted"))
        #expect(events.all.map(\.app) == [Self.notes, nil, nil])
        #expect(events.all.allSatisfy { $0.text == nil })
    }

    @Test(arguments: ["short tap", "cancel", "undo", "failure", "microphone lost", "quit"])
    func everyEndingOfAPasswordTakeSaysEmpty(how: String) async {
        let rig = Rig()
        rig.inserter.focus.isSecure = true
        if how == "failure" { rig.engine.error = Boom() }
        let events = watch(rig)
        await rig.controller.handle(.pressed(at: keyDown))
        switch how {
        case "short tap": await rig.controller.handle(.discarded(reason: .tooShort))
        case "cancel": await rig.controller.handle(.cancelled(reason: .escape))
        case "undo":
            await rig.controller.handle(.cancelled(reason: .escape))
            await rig.controller.undoCancel()
        case "microphone lost":
            rig.capture.interrupt()
            await rig.until { rig.controller.phase == .idle }
            await rig.controller.insertInterrupted()
        case "quit": _ = await rig.controller.prepareForTermination()
        default:
            await rig.controller.handle(.released(at: keyUp))
            await rig.controller.waitForProcessing()
        }
        let twice = how == "undo" || how == "microphone lost"
        #expect(events.shape == shape("empty") + (twice ? ["finished:empty"] : []))
        #expect(events.all.allSatisfy { $0.app == nil && $0.text == nil })
    }

    // MARK: A hung script

    @Test func aHungScriptDelaysNeitherDeliveryNorQuit() async throws {
        let folder = try ScriptFolder()
        defer { folder.remove() }
        let script = try folder.script("hang.sh", "echo $$ > pid\necho $1 >> ran\nexec sleep 30")
        let store = HookDefaults(script: script)
        // Long enough that the script is still running below unless something waited for it.
        let hook = DictationHook(defaults: store.defaults, runner: ScriptRunner(timeout: 20, killGrace: 0.2))
        let rig = Rig()
        rig.controller.onTakeEvent = { hook.send($0) }
        await rig.dictate()
        #expect(rig.inserter.delivered == ["Hello world."])
        #expect(await rig.controller.prepareForTermination())
        hook.quit()
        await rig.until { folder.read("ran") != nil }
        let pid = try #require(folder.read("pid").flatMap { pid_t($0) })
        // Delivery and quit are done and the first run is still going: neither waited for it.
        #expect(kill(pid, 0) == 0)
        #expect(folder.read("ran") == "started")
        kill(pid, SIGKILL)
    }
}

// MARK: - The microphone at the end of a take

/// A real capture's input, which says when it was stopped.
private final class StoppingInputDriver: CaptureInputDriving {
    let stopped = DispatchSemaphore(value: 0)
    let starts = Mutex(0)
    private let sink = Mutex<InputSink?>(nil)

    func prepare(device: InputDevice, followsDefault: Bool) throws {}
    func start(device: InputDevice, followsDefault: Bool, sink: InputSink) throws -> InputDevice {
        starts.withLock { $0 += 1 }
        self.sink.withLock { $0 = sink }
        return device
    }
    func stop() { stopped.signal() }

    /// One second of a 440 Hz tone at the device's rate.
    func deliver() throws {
        let pcm = try makePCM(sampleRate: 48_000, channels: 1, frames: 48_000)
        let now = HostClock.now()
        sink.withLock { $0 }?.deliver(pcm, now, now)
    }
    func interrupt() { sink.withLock { $0 }?.routeChanged() }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct MicrophoneStopTests {
    /// The real capture path over a fake input, under the controller's fakes.
    private func make(
        archive: (any DictationArchiving)? = nil, storeWriter: (any DictationStoring)? = nil
    ) -> (Rig, StoppingInputDriver, MicCapture) {
        let driver = StoppingInputDriver()
        let microphone = MicCapture(
            capture: AudioCapture(
                input: driver, resolveInput: { .init(device: .init(sampleRate: 48_000, channels: 1, id: 99), followsDefault: false) }))
        return (Rig(archive: archive, storeWriter: storeWriter, microphone: microphone), driver, microphone)
    }

    /// The front app can hold the focus read for a while, and the microphone must not stay open through it. The read here
    /// holds the main actor until the input says it was stopped.
    @Test(arguments: ["release", "lost microphone"])
    func theMicrophoneIsStoppedBeforeTheFocusReadReturns(ending: String) async throws {
        let (rig, driver, microphone) = make()
        rig.controller.onTakeEvent = { rig.log.add("event.\($0.name)") }
        var stoppedDuringTheRead: Bool?
        rig.inserter.duringSnapshotIdentity = {
            stoppedDuringTheRead = driver.stopped.wait(timeout: .now() + 10) == .success
        }
        await rig.controller.handle(.pressed(at: keyDown))
        try driver.deliver()
        if ending == "release" {
            await rig.controller.handle(.released(at: keyUp))
        } else {
            driver.interrupt()
            await rig.until { rig.controller.phase == .idle }
        }
        await rig.controller.waitForProcessing()

        #expect(stoppedDuringTheRead == true)
        #expect(microphone.holder == nil)
        let order = rig.log.all.filter { $0 == "inserter.identity" || $0.hasPrefix("event.") }
        #expect(order.prefix(3) == ["event.started", "inserter.identity", "event.stopped"])
        if ending == "release" {
            #expect(rig.inserter.releaseFocuses.count == 1 && rig.inserter.releaseFocuses.first??.pid == 7)
            #expect(rig.inserter.delivered == ["Hello world."])
        }
    }

    /// The route change goes through the real capture, so only a salvaging stop has any audio to archive.
    @Test(arguments: ["ordinary", "started in a password field"])
    func aLostMicrophoneArchivesWhatItSalvagedUnlessTheTakeWasForAPasswordField(field: String) async throws {
        let dir = TestScratch.folder("mouthtype-lost-microphone")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let archive = AudioArchive(supportDirectory: dir)
        let (rig, driver, _) = make(archive: archive, storeWriter: TranscriptStoreWriter(store: store))
        rig.inserter.focus.isSecure = field != "ordinary"
        await rig.controller.handle(.pressed(at: keyDown))
        let id = try #require(try store.unfinished(from: .distantPast, before: .distantFuture).first?.id)
        try driver.deliver()
        driver.interrupt()
        await rig.until { rig.controller.phase == .idle }
        await rig.controller.waitForProcessing()

        if field == "ordinary" {
            #expect(try archive.read(id: id).count > 10_000)
        } else {
            #expect(!FileManager.default.fileExists(atPath: archive.url(for: id).path))
            #expect(try store.dictation(id: id)?.isSecure == true)
        }
    }

    @Test func aPressStraightAfterAReleaseWaitsForTheEarlierStop() async throws {
        let (rig, driver, microphone) = make()
        await rig.controller.handle(.pressed(at: keyDown))
        try driver.deliver()
        await rig.controller.handle(.released(at: keyUp))
        // Nothing has suspended since the release, so the earlier stop still holds the microphone's claim.
        await rig.controller.handle(.pressed(at: keyUp + 1))
        #expect(rig.controller.phase == .recording && microphone.holder == .dictation)
        #expect(driver.starts.withLock { $0 } == 2)
        try driver.deliver()
        await rig.controller.handle(.released(at: keyUp + 2_000_000_000))
        await rig.controller.waitForProcessing()

        #expect(rig.inserter.delivered == ["Hello world.", "Hello world."])
    }

    @Test func quitRightAfterAReleaseKeepsTheAudio() async throws {
        let (rig, driver, microphone) = make()
        await rig.controller.handle(.pressed(at: keyDown))
        try driver.deliver()
        await rig.controller.handle(.released(at: keyUp))
        #expect(await rig.controller.prepareForTermination())

        #expect(rig.log.contains("archive.write") && microphone.holder == nil)
    }
}
