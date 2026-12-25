import Foundation
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

// The default implementations on the dictation seams, and the small real collaborators, run through fakes that supply
// only each protocol's required members.

@MainActor
private final class BareCapture: DictationCapturing {
    var stopped = 0
    func start(keyDownAtNanos: UInt64) async throws {}
    func stop() async throws -> CapturedAudio {
        stopped += 1
        return CapturedAudio(samples: [0.5], sampleRate: 16_000, deviceUID: nil, deviceName: nil, deviceTransport: "builtin", captureStartMs: 0, audioMs: 0)
    }
    func cancel() async {}
}

@MainActor
private final class BareEngine: DictationEngine {
    var readiness: EngineReadiness = .ready
    private(set) var transcribed: [[Float]] = []
    private(set) var biases = 0
    func transcribe(samples: [Float]) async throws -> Transcription {
        transcribed.append(samples)
        return Transcription(text: "heard", processingSeconds: 0.1, engineID: "bare")
    }
    func setVocabularyBias(_ bias: VocabularyBias?) async { biases += 1 }
}

private struct BareStore: DictationStoring {
    let finishes = Box<[(String, DictationStatus, String?)]>([])
    func begin(_ start: DictationStart) async throws {}
    func recordCapture(_ id: String, _ record: CaptureRecord) async throws {}
    func recordTranscription(_ id: String, _ record: TranscriptionRecord) async throws {}
    func recordInsertion(_ id: String, _ record: InsertionRecord) async throws {}
    func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int?) async throws {}
    func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) async throws {}
    func reopen(_ id: String) async throws {}
    func finish(_ id: String, status: DictationStatus, errorMessage: String?) async throws {
        finishes.withLock { $0.append((id, status, errorMessage)) }
    }
    func appendEdits(_ id: String, _ edits: [EditOp]) async throws {}
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private struct BareArchive: DictationArchiving {
    func archive(samples: [Float], id: String) throws -> URL { URL(fileURLWithPath: "/virtual/\(id).wav") }
}

@MainActor
private final class BareInserter: DictationInserting {
    let isSecureInputEnabled = false
    var focus = FocusSnapshot(pid: 7, bundleID: "com.apple.Notes", appName: "Notes", role: "AXTextArea")
    var result = DeliveryResult(method: .paste, outcome: .unknown, focusMoved: false, target: nil, finalText: "delivered")
    private(set) var delivered: [String] = []
    private(set) var remembered: [String] = []
    private(set) var focusReads = 0

    func snapshotFocus() -> FocusSnapshot {
        focusReads += 1
        return focus
    }
    func deliver(_ text: String, startFocus: FocusSnapshot?) async -> DeliveryResult {
        delivered.append(text)
        return result
    }
    func remember(_ text: String) { remembered.append(text) }
}

@MainActor
private final class BarePill: DictationPill {
    private(set) var messages: [(PillMessage, TimeInterval)] = []
    func showRecording() {}
    func showHandsFree() {}
    func showHandsFreeNotice(_ text: String, duration: TimeInterval) {}
    func showProcessing(cancellable: Bool) {}
    func showMessage(_ message: PillMessage, duration: TimeInterval) { messages.append((message, duration)) }
    func hide() {}
}

@MainActor
@Suite struct DictationCollaboratorDefaultsTests {
    // MARK: capture

    @Test func captureDefaultsReturnEmptyPartialsAndPreview() async {
        let capture = BareCapture()
        #expect(await capture.partialSamples(from: 0).isEmpty)
        let preview = await capture.previewSnapshot(maxSamples: 100)
        #expect(preview.samples.isEmpty)
        #expect(preview.capturedSampleCount == 0)
        #expect(capture.onInterrupted == nil)
        capture.onInterrupted = {}
        #expect(capture.onInterrupted == nil)
    }

    @Test func salvagingStopFallsBackToStop() async throws {
        let capture = BareCapture()
        let audio = try await capture.stopSalvaging()
        #expect(audio.samples == [0.5])
        #expect(capture.stopped == 1)
    }

    // MARK: engine

    @Test func engineLanguageOverloadsForwardToTheLanguageFreeCalls() async throws {
        let engine = BareEngine()
        let result = try await engine.transcribe(samples: [1, 2], language: .english)
        #expect(result.text == "heard")
        #expect(engine.transcribed == [[1, 2]])
        #expect(try await engine.preview(samples: [1]) == nil)
        #expect(try await engine.preview(samples: [1], language: .english) == nil)
    }

    @Test func engineSettleVariantForwardsAndEnsurePreparedIsANoOp() async throws {
        let engine = BareEngine()
        await engine.setVocabularyBias(nil, settleWithin: .seconds(1))
        await engine.setVocabularyBias(nil, settleWithin: nil)
        #expect(engine.biases == 2)
        try await engine.ensurePrepared(for: .english)
    }

    @Test func engineLoadStateFollowsReadiness() {
        let engine = BareEngine()
        engine.readiness = .ready
        #expect(engine.hasPreparedEngine(for: .english))
        #expect(!engine.selectionIsLoadingEngine(for: .english))
        engine.readiness = .loading
        #expect(!engine.hasPreparedEngine(for: .english))
        #expect(engine.selectionIsLoadingEngine(for: .english))
        engine.readiness = .failed
        #expect(!engine.hasPreparedEngine(for: .english))
        #expect(!engine.selectionIsLoadingEngine(for: .english))
    }

    // MARK: store

    @Test func finishSecureDefaultsToFinish() async throws {
        let store = BareStore()
        try await store.finishSecure("abc", status: .failed, errorMessage: "secure")
        try await store.finishSecureTake("abc", InsertionRecord(finalText: "x"))
        let recorded = store.finishes.withLock { $0 }
        #expect(recorded.count == 1)
        #expect(recorded[0].0 == "abc")
        #expect(recorded[0].1 == .failed)
        #expect(recorded[0].2 == "secure")
    }

    // MARK: archive

    @Test func archiveDefaultsKeepNoPartials() throws {
        let archive = BareArchive()
        #expect(!archive.writesPartials)
        try archive.appendPartial(samples: [1], id: "a")
        #expect(try archive.readPartial(id: "a").isEmpty)
        archive.discardPartial(id: "a")
        archive.remove(id: "a")
    }

    // MARK: inserter

    @Test func snapshotsDefaultToTheFocusRead() {
        let inserter = BareInserter()
        #expect(inserter.snapshotApplication().pid == 7)
        #expect(inserter.snapshotIdentity().bundleID == "com.apple.Notes")
        #expect(inserter.focusReads == 2)
        #expect(inserter.detailedFocusReader(for: inserter.focus, budget: 1) == nil)
        #expect(inserter.websiteHostReader(for: inserter.focus) == nil)
        #expect(inserter.secureDestination() == nil)
        #expect(inserter.insertionContext() == nil)
        #expect(inserter.clipboardQueue == nil)
        #expect(inserter.clipboardReader()() == nil)
    }

    @Test func releaseFocusDeliveryHoldsTheTextBackWhenFocusMoved() async {
        let inserter = BareInserter()
        let released = FocusSnapshot(pid: 99, bundleID: "com.apple.Mail", appName: "Mail")
        let result = await inserter.deliver("hello", startFocus: nil, releaseFocus: released)
        #expect(inserter.delivered.isEmpty)
        #expect(inserter.remembered == ["hello"])
        #expect(result.method == .none)
        #expect(result.outcome == .failed("Focus changed before the text was typed"))
        #expect(result.focusMoved)
        #expect(result.finalText == "hello")
    }

    @Test func releaseFocusDeliveryDeliversWhenFocusStayed() async {
        let inserter = BareInserter()
        let result = await inserter.deliver("hello", startFocus: nil, releaseFocus: inserter.focus)
        #expect(inserter.delivered == ["hello"])
        #expect(inserter.remembered.isEmpty)
        #expect(result.finalText == "delivered")
    }

    @Test func nilReleaseFocusDeliversWithoutAFocusRead() async {
        let inserter = BareInserter()
        _ = await inserter.deliver("hello", startFocus: nil, releaseFocus: nil)
        #expect(inserter.delivered == ["hello"])
        #expect(inserter.focusReads == 0)
    }

    @Test func takeAndHoldOverloadsReachTheReleaseFocusCheck() async {
        let inserter = BareInserter()
        let moved = FocusSnapshot(pid: 99)
        let take = LastTranscriptTake(id: "t", startedAt: Date(timeIntervalSince1970: 0), text: "hi")
        let viaTake = await inserter.deliver("a", startFocus: nil, releaseFocus: moved, take: take)
        #expect(viaTake.outcome == .failed("Focus changed before the text was typed"))
        let viaHold = await inserter.deliver("b", startFocus: nil, releaseFocus: inserter.focus, take: take, sawSecureInput: false, hold: { true })
        #expect(viaHold.finalText == "delivered")
        #expect(inserter.delivered == ["b"])
        #expect(inserter.remembered == ["a"])
    }

    @Test func rememberWithATakeRemembersTheText() {
        let inserter = BareInserter()
        inserter.remember("kept", take: LastTranscriptTake(id: "t", startedAt: Date(timeIntervalSince1970: 0), text: "kept"))
        #expect(inserter.remembered == ["kept"])
    }

    @Test func noOpInserterDefaultsDoNothing() async {
        let inserter = BareInserter()
        inserter.observeVerification { _ in }
        inserter.cancelVerification()
        inserter.cancelPendingReturn()
        await inserter.pressReturnAfterInsert(for: inserter.result, sendRequested: true)
        #expect(inserter.delivered.isEmpty)
    }

    @Test func clipboardTextIsNilWhenNothingIsCopied() async {
        let inserter = BareInserter()
        #expect(await inserter.clipboardText(budget: 1) == nil)
    }

    // MARK: pill

    @Test func pillDefaults() {
        let pill = BarePill()
        #expect(!pill.cardHeld)
        pill.showPreview("x")
        pill.showCardMessage(PillMessage("card"))
        pill.hideCardMessage()
        pill.showMessage("plain text", duration: 2)
        pill.showCancellableMessage(PillMessage("cancel me", isError: true), duration: 3)
        #expect(pill.messages.count == 2)
        #expect(pill.messages[0].0 == PillMessage("plain text"))
        #expect(pill.messages[0].1 == 2)
        #expect(pill.messages[1].0 == PillMessage("cancel me", isError: true))
        #expect(pill.messages[1].1 == 3)
    }

    // MARK: clock

    @Test func systemClockMillisecondsRoundAndNeverGoNegative() {
        let clock = SystemDictationClock()
        #expect(clock.milliseconds(from: 1_000_000_000, to: 1_250_400_000) == 250)
        #expect(clock.milliseconds(from: 1_000_000_000, to: 1_250_600_000) == 251)
        #expect(clock.milliseconds(from: 2_000_000_000, to: 1_000_000_000) == 0)
    }

    @Test func systemClockDatesAKeyDownInThePast() {
        let clock = SystemDictationClock()
        let nanos = clock.nowNanos() - 2_000_000_000
        let before = Date()
        let date = clock.date(atNanos: nanos)
        let ago = before.timeIntervalSince(date)
        #expect(ago > 1.9 && ago < 4)
        // A time in the future is clamped to now rather than dated ahead.
        let future = clock.date(atNanos: clock.nowNanos() + 5_000_000_000)
        #expect(future.timeIntervalSinceNow < 1)
    }

    @Test func systemClockSleepEndsEarlyWhenCancelled() async {
        let clock = SystemDictationClock()
        let task = Task { try await clock.sleep(forSeconds: 30) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(abs(clock.now().timeIntervalSinceNow) < 5)
    }

    // MARK: real collaborators

    @Test func storeWriterPassesEachWriteToTheStore() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-collab-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite"))
        let writer = TranscriptStoreWriter(store: store)
        try await writer.begin(DictationStart(id: "take-1"))
        try await writer.recordLock("take-1", mode: .handsFree, trigger: .fnSpace)
        try await writer.recordInsertion("take-1", InsertionRecord(finalText: "Hello there.", method: "paste", outcome: "unknown"))
        try await writer.recordInsertVerdict("take-1", outcome: "confirmed", pasteReceiptMs: 12)

        let row = try #require(try store.dictation(id: "take-1"))
        #expect(row.mode == "hands_free")
        #expect(row.trigger == "fn_space")
        #expect(row.status == .inserted)
        #expect(row.finalText == "Hello there.")
        #expect(row.insertOutcome == "confirmed")

        try await writer.begin(DictationStart(id: "take-2"))
        try await writer.finish("take-2", status: .cancelled, errorMessage: nil)
        try await writer.reopen("take-2")
        #expect(try store.dictation(id: "take-2")?.status == .started)
        try await writer.finish("take-2", status: .failed, errorMessage: "boom")
        #expect(try store.dictation(id: "take-2")?.errorMessage == "boom")
    }

    @Test func audioArchiveReadsPartialsAndReturnsTheArchivedURL() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-collab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = AudioArchive(supportDirectory: dir)
        let archiving: any DictationArchiving = archive
        #expect(archiving.writesPartials)
        #expect(try archiving.readPartial(id: "none").isEmpty)

        let tone = (0..<1600).map { 0.3 * sin(Float($0) * 0.2) }
        try archiving.appendPartial(samples: tone, id: "p1")
        let partial = try archiving.readPartial(id: "p1")
        #expect(partial.count == tone.count)

        let url = try archiving.archive(samples: tone, id: "p1")
        #expect(url == dir.appendingPathComponent("audio/p1.wav"))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }
}
