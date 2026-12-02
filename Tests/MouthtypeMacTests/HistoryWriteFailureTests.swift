import Foundation
import MouthtypeCore
import Testing

@testable import MouthtypeMac

private struct Unwritable: Error {}

private final class SwitchableStore: DictationStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var failing = true
    func setFailing(_ value: Bool) { lock.withLock { failing = value } }

    func begin(_ start: DictationStart) async throws {
        if lock.withLock({ failing }) { throw Unwritable() }
    }
    func recordCapture(_ id: String, _ record: CaptureRecord) async throws {}
    func recordTranscription(_ id: String, _ record: TranscriptionRecord) async throws {}
    func recordInsertion(_ id: String, _ record: InsertionRecord) async throws {}
    func recordInsertVerdict(_ id: String, outcome: String, pasteReceiptMs: Int?) async throws {}
    func recordLock(_ id: String, mode: DictationMode, trigger: DictationTrigger) async throws {}
    func reopen(_ id: String) async throws {}
    func finish(_ id: String, status: DictationStatus, errorMessage: String?) async throws {}
    func appendEdits(_ id: String, _ edits: [EditOp]) async throws {}
}

@MainActor
private final class StubEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "", processingSeconds: 0, engineID: "stub")
    }
}

@MainActor
private final class Reports {
    var values: [Bool] = []
}

@Suite @MainActor struct HistoryWriteFailureTests {
    private func healthy() -> SettingsDiagnostics {
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        return diagnostics
    }

    private func begin(_ pipeline: DictationPipeline) async -> Bool {
        let clock = SystemDictationClock()
        let session = DictationSession(id: UUID().uuidString, startedAt: clock.now(), keyDownAt: clock.nowNanos())
        return await pipeline.begin(session, target: DictationTarget())
    }

    @Test func aFailedBeginRaisesTheAttentionLineAndTheNextSuccessfulOneClearsIt() async {
        let diagnostics = healthy()
        let store = SwitchableStore()
        var pipeline = DictationPipeline(store: store, archive: nil, engine: StubEngine(), clock: SystemDictationClock())
        pipeline.historyWriteFailureChanged = { diagnostics.historyWriteFailure = $0 }
        #expect(diagnostics.attentionText == nil)

        #expect(await begin(pipeline) == false)
        #expect(diagnostics.historyWriteFailure)
        #expect(diagnostics.attentionText == "History isn't saving…")

        // A second failure keeps the flag; the line stays.
        #expect(await begin(pipeline) == false)
        #expect(diagnostics.attentionText == "History isn't saving…")

        store.setFailing(false)
        #expect(await begin(pipeline))
        #expect(!diagnostics.historyWriteFailure)
        #expect(diagnostics.attentionText == nil)
    }

    @Test func everyFailedBeginIsReportedAndTheFirstSuccessEndsThem() async {
        let reports = Reports()
        let store = SwitchableStore()
        var pipeline = DictationPipeline(store: store, archive: nil, engine: StubEngine(), clock: SystemDictationClock())
        pipeline.historyWriteFailureChanged = { reports.values.append($0) }
        _ = await begin(pipeline)
        _ = await begin(pipeline)
        store.setFailing(false)
        _ = await begin(pipeline)
        _ = await begin(pipeline)
        #expect(reports.values == [true, true, false])
    }

    @Test func theOpenFailureLineComesFirst() {
        let diagnostics = healthy()
        diagnostics.historyWriteFailure = true
        diagnostics.historyOpenFailure = "History couldn't be opened: disk"
        #expect(diagnostics.attentionText == "History couldn't be opened…")
    }

    @Test func aPipelineWithoutAStoreReportsNothing() async {
        let reports = Reports()
        var pipeline = DictationPipeline(store: nil, archive: nil, engine: StubEngine(), clock: SystemDictationClock())
        pipeline.historyWriteFailureChanged = { reports.values.append($0) }
        #expect(await begin(pipeline) == false)
        #expect(reports.values.isEmpty)
    }
}
