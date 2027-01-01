import Foundation
import AppKit
import Testing
import MouthtypeCore
@testable import MouthtypeMac

@MainActor
private final class StubEngine: DictationEngine {
    var readiness = EngineReadiness.ready
    var text = "Hello from the crash."
    var error: Error?
    private(set) var calls = 0
    private(set) var ensured = 0
    private(set) var languages: [DictationLanguageRequest] = []

    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        languages.append(language)
        return try await transcribe(samples: samples)
    }

    func ensurePrepared(for language: DictationLanguageRequest) async throws { ensured += 1 }

    func transcribe(samples: [Float]) async throws -> Transcription {
        calls += 1
        if let error { throw error }
        return Transcription(
            text: text, words: [WordTiming(word: "Hello", start: 0.1, end: 0.4, confidence: 0.9)],
            processingSeconds: 0.1, engineID: "stub"
        )
    }
}

@MainActor
private final class StubCards: DictationCards {
    var presented: [DeliveryCard] = []
    var actions: [CardAction: @MainActor () -> Void] = [:]
    var onUndo: (@MainActor () -> Void)?
    var onDismissed: (@MainActor (DeliveryCard) -> Void)?
    var onCardChange: (@MainActor (DeliveryCard?) -> Void)?

    func present(_ card: DeliveryCard, actions: [CardAction: @MainActor () -> Void]) {
        presented.append(card)
        self.actions = actions
    }

    func dismiss() { actions = [:] }

    /// The take each card was raised for, in order.
    var takeIDs: [String?] = []
    func present(_ card: DeliveryCard, takeID: String?, actions: [CardAction: @MainActor () -> Void]) {
        present(card, actions: actions)
        takeIDs.append(takeID)
    }
}

@MainActor
private final class StubPill: DictationPill {
    var messages: [PillMessage] = []
    func showRecording() {}
    func showHandsFree() {}
    func showHandsFreeNotice(_ text: String, duration: TimeInterval) {}
    func showProcessing(cancellable: Bool) {}
    func showMessage(_ message: PillMessage, duration: TimeInterval) { messages.append(message) }
    func hide() {}
}

private actor LanguageStubTranscriber: Transcriber {
    nonisolated let id: String
    nonisolated let displayName = "Language stub"
    init(id: String) { self.id = id }
    func prepare() async throws {}
    func transcribe(samples: [Float]) async throws -> Transcription {
        Transcription(text: "Spoken in \(id).", processingSeconds: 0.1, engineID: id)
    }
}

@MainActor
private struct Rig {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-crash-\(UUID().uuidString)")
    let store: TranscriptStore
    let archive: AudioArchive
    let engine = StubEngine()
    let cards = StubCards()
    let pill = StubPill()
    let recovery: CrashRecovery
    let now = FakeClock.wall

    init(appStyles: @escaping @Sendable () -> AppCleanupStyles = { AppCleanupStyles() }, host: EngineHost? = nil) throws {
        store = try TranscriptStore(url: dir.appendingPathComponent("mouthtype.sqlite"))
        archive = AudioArchive(supportDirectory: dir)
        let clock = FakeClock(start: 1)
        var pipeline = DictationPipeline(store: TranscriptStoreWriter(store: store), archive: archive, engine: host.map { HostEngine(host: $0) } ?? engine, clock: clock)
        pipeline.settings = { CleanupSettings() }
        pipeline.appStyles = appStyles
        recovery = CrashRecovery(
            store: store, archive: archive, pipeline: pipeline, cards: cards, pill: pill, clock: clock, launchedAt: FakeClock.wall
        )
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    /// A row `ago` seconds old whose audio is a second of tone, archived or only in progress.
    @discardableResult
    func seed(ago: TimeInterval, partial: Bool = false, audio: Bool = true, language: String? = nil, candidates: [String]? = nil) throws -> String {
        let id = UUID().uuidString
        try store.begin(DictationStart(id: id, startedAt: now.addingTimeInterval(-ago), language: language, languageCandidates: candidates))
        guard audio else { return id }
        let tone = (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
        if partial {
            try archive.appendPartial(samples: tone, id: id)
        } else {
            let entry = try archive.write(samples: tone, id: id)
            try store.recordCapture(id, CaptureRecord(audioMs: 1000, audioPath: entry.url.path))
        }
        return id
    }
}

/// Audio on disk with no history row, old enough to count as left over from an earlier launch.
@MainActor
private func writeOrphan(_ rig: Rig, id: String, partial: Bool) throws {
    let tone = (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
    let name: String
    if partial {
        try rig.archive.appendPartial(samples: tone, id: id)
        name = "\(id).partial.wav"
    } else {
        _ = try rig.archive.write(samples: tone, id: id)
        name = "\(id).wav"
    }
    try FileManager.default.setAttributes(
        [.modificationDate: rig.now.addingTimeInterval(-600)], ofItemAtPath: rig.archive.directory.appendingPathComponent(name).path)
}

@MainActor
@Suite struct CrashRecoveryTests {
    /// The launch's scrub, which runs with no speech model. The secure take is the newer one: ended here, it would count as
    /// later activity and take the ordinary one's offer away.
    @Test func thePasswordScrubNeedsNoOfferAndLeavesTheOfferAsItWas() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let ordinary = try rig.seed(ago: 90)
        let secure = try rig.seed(ago: 60)
        try rig.store.scrubSecureTake(secure)
        try rig.store.recordTranscription(
            secure,
            TranscriptionRecord(
                transcription: Transcription(text: "hunter two", words: [], processingSeconds: 0.1, engineID: "t"),
                rawText: "hunter two"))
        try rig.archive.appendPartial(samples: [Float](repeating: 0.2, count: 4_000), id: secure)

        await rig.recovery.scrubSecureTakes()

        let row = try #require(try rig.store.dictation(id: secure))
        #expect(row.rawText == nil && row.isSecure == true && row.status == .transcribed)
        #expect(!FileManager.default.fileExists(atPath: rig.archive.url(for: secure).path))
        #expect(!FileManager.default.fileExists(atPath: rig.archive.partialURL(for: secure).path))
        #expect(FileManager.default.fileExists(atPath: rig.archive.url(for: ordinary).path))
        #expect(rig.cards.presented.isEmpty)

        let scan = await rig.recovery.offerIfNeeded()
        #expect(scan?.newest?.id == ordinary)
        #expect(try rig.store.dictation(id: secure)?.status == .failed)
    }

    @Test func recoveryWithoutCapturedAppUsesGlobalTone() async throws {
        var styles = AppCleanupStyles()
        try styles.set(bundleID: "com.apple.Notes", appName: "Notes", style: StylePreset.veryCasual.options)
        let configured = styles
        let rig = try Rig(appStyles: { configured })
        defer { rig.cleanUp() }
        try rig.seed(ago: 90)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        #expect(rig.cards.presented.last?.transcript == "Hello from the crash.")
    }

    @Test func aRecoveredTakesCopyCardBelongsToThatTakeSoDeletingItInHistoryTakesItDown() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 90)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        #expect(rig.cards.presented.last?.kind == .recovered)
        #expect(rig.cards.takeIDs.last == id)
    }

    @Test func recoveryTranscribesInTheLanguageTheRowRecordedAndFallsBackWhenItIsUnreadable() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let transcribed = Transcription(text: "hola", words: [], processingSeconds: 0.1, engineID: "t")
        let spanish = try rig.seed(ago: 60)
        try rig.store.recordTranscription(spanish, TranscriptionRecord(transcription: transcribed, rawText: "hola", language: "es"))
        let item = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == spanish })
        rig.recovery.offerSaved(item)
        await rig.recovery.recover()
        #expect(rig.engine.languages == [.explicit(try #require(DictationLanguage(code: "es")))])

        let junk = try rig.seed(ago: 30)
        try rig.store.recordTranscription(junk, TranscriptionRecord(transcription: transcribed, rawText: "x", language: "not-a-language"))
        rig.recovery.offerSaved(try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == junk }))
        await rig.recovery.recover()
        #expect(rig.engine.languages.last == .english)
    }

    @Test func recoveryKeepsTheAutoCandidatesWhenNoLanguageWasSettled() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 60)
        try rig.store.recordCapture(id, CaptureRecord(languageCandidates: ["es", "en"]))
        let item = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })
        #expect(item.languageCandidates == ["es", "en"])
        rig.recovery.offerSaved(item)
        await rig.recovery.recover()
        #expect(rig.engine.languages == [.auto(candidates: [.spanish, .english])])
    }

    @Test func aPartialTakeIsRecoveredInTheLanguageItStartedWith() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let spanish = try rig.seed(ago: 60, partial: true, language: "es")
        let item = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == spanish })
        #expect(item.isPartial)
        rig.recovery.offerSaved(item)
        await rig.recovery.recover()
        #expect(rig.engine.languages == [.explicit(try #require(DictationLanguage(code: "es")))])

        let detected = try rig.seed(ago: 30, partial: true, candidates: ["es", "en"])
        let auto = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == detected })
        #expect(auto.isPartial)
        rig.recovery.offerSaved(auto)
        await rig.recovery.recover()
        #expect(rig.engine.languages.last == .auto(candidates: [.spanish, .english]))
    }

    @Test func audioWithNoRowGetsOneSoRecoverAndDiscardEndItAndItLeavesSavedRecordings() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let tone = (0..<16_000).map { 0.3 * sin(Float($0) * 0.2) }
        _ = try rig.archive.write(samples: tone, id: "lost-a")
        try rig.archive.appendPartial(samples: tone, id: "lost-b")
        let old = rig.now.addingTimeInterval(-600)
        for name in ["lost-a.wav", "lost-b.partial.wav"] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: rig.archive.directory.appendingPathComponent(name).path)
        }
        let orphans = try await rig.recovery.loadSavedRecordings().filter(\.isOrphan)
        #expect(Set(orphans.map(\.id)) == ["lost-a", "lost-b"])

        rig.recovery.offerSaved(try #require(orphans.first { $0.id == "lost-a" }))
        await rig.recovery.recover()
        #expect(rig.engine.calls == 1 && rig.cards.presented.last?.kind == .recovered)
        #expect(try rig.store.dictation(id: "lost-a")?.status == .inserted)
        #expect(try rig.store.dictation(id: "lost-a")?.finalText == "Hello from the crash.")

        rig.recovery.offerSaved(try #require(orphans.first { $0.id == "lost-b" }))
        await rig.recovery.discard()
        #expect(try rig.store.dictation(id: "lost-b")?.status == .cancelled)
        #expect(try await rig.recovery.loadSavedRecordings().isEmpty)
        #expect(FileManager.default.fileExists(atPath: rig.archive.partialURL(for: "lost-b").path))
    }

    @Test(arguments: [false, true]) func failedRecoverOfAudioWithNoRowCanBeRetriedAndRecordsTheText(partial: Bool) async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = "lost-retry"
        try writeOrphan(rig, id: id, partial: partial)
        let orphan = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })
        #expect(orphan.isOrphan)

        rig.engine.error = CocoaError(.fileReadUnknown)
        rig.recovery.offerSaved(orphan)
        await rig.recovery.recover()
        #expect(try rig.store.dictation(id: id)?.status == .failed)
        #expect(rig.cards.actions[.recover] != nil)

        rig.engine.error = nil
        await rig.recovery.recover()
        #expect(rig.engine.calls == 2 && rig.cards.presented.last?.kind == .recovered)
        #expect(try rig.store.dictation(id: id)?.status == .inserted)
        #expect(try rig.store.dictation(id: id)?.finalText == "Hello from the crash.")
        #expect(try await rig.recovery.loadSavedRecordings().filter { $0.id == id }.isEmpty)
    }

    @Test(arguments: [false, true]) func aStaleOfferForARecoveredOrphanDoesNotReopenItsRow(partial: Bool) async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = "lost-stale"
        try writeOrphan(rig, id: id, partial: partial)
        let orphan = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })

        rig.recovery.offerSaved(orphan)
        await rig.recovery.recover()
        #expect(try rig.store.dictation(id: id)?.status == .inserted)

        rig.recovery.offerSaved(orphan)
        await rig.recovery.recover()
        #expect(rig.engine.calls == 1)
        #expect(try rig.store.dictation(id: id)?.status == .inserted)
        #expect(try rig.store.dictation(id: id)?.finalText == "Hello from the crash.")
    }

    @Test func silentAudioIsNotPrepared() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 60, audio: false)
        _ = try rig.archive.write(samples: [Float](repeating: 0, count: 16_000), id: id)
        let item = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })
        rig.recovery.offerSaved(item)
        await rig.recovery.recover()
        #expect(rig.engine.ensured == 0 && rig.engine.calls == 0)
    }

    @Test(arguments: [false, true]) func failedRecoverThenDiscardOfAudioWithNoRowEndsItCancelled(partial: Bool) async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = "lost-discard"
        try writeOrphan(rig, id: id, partial: partial)
        let orphan = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })

        rig.engine.error = CocoaError(.fileReadUnknown)
        rig.recovery.offerSaved(orphan)
        await rig.recovery.recover()
        #expect(try rig.store.dictation(id: id)?.status == .failed)

        await rig.recovery.discard()
        #expect(try rig.store.dictation(id: id)?.status == .cancelled)
        #expect(try await rig.recovery.loadSavedRecordings().filter { $0.id == id }.isEmpty)
    }

    @Test func aTakeRecordedOnTheOtherEngineRecoversWithOnlyTheSelectedEnginePrepared() async throws {
        let host = EngineHost(makeEngine: { LanguageStubTranscriber(id: $0) })
        await host.load()
        let rig = try Rig(host: host)
        defer { rig.cleanUp() }
        #expect(host.preparedEngine(for: .explicit(.japanese)) == nil)
        let id = try rig.seed(ago: 60)
        let transcribed = Transcription(text: "こんにちは", words: [], processingSeconds: 0.1, engineID: "t")
        try rig.store.recordTranscription(id, TranscriptionRecord(transcription: transcribed, rawText: "こんにちは", language: "ja"))
        let item = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })

        rig.recovery.offerSaved(item)
        await rig.recovery.recover()

        #expect(rig.cards.presented.last?.kind == .recovered)
        #expect(rig.cards.presented.last?.transcript == "Spoken in \(WhisperEngine.turboID).")
        #expect(host.engine?.id == EngineHost.defaultEngineID)
        #expect(host.preparedEngine(for: .explicit(.japanese))?.id == WhisperEngine.turboID)
    }

    @Test func recoveryDoesNotRunOverAnActiveDictation() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        try rig.seed(ago: 50)
        await rig.recovery.offerIfNeeded()
        rig.recovery.canRecover = { false }
        await rig.recovery.recover()
        #expect(rig.engine.calls == 0 && rig.recovery.offered != nil)
        #expect(rig.cards.actions[.recover] != nil)
        rig.recovery.canRecover = { true }
        await rig.recovery.recover()
        #expect(rig.engine.calls == 1 && rig.cards.presented.last?.kind == .recovered)
    }

    @Test func parentRefreshNeverLoadsOrWaitsAndStaleScansCannotReplaceANewerResult() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 10)
        _ = await rig.recovery.offerIfNeeded()
        let recording = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == id })
        var requests: [Int: CheckedContinuation<[RecoverableDictation], Error>] = [:]
        var calls = 0
        defer { requests.values.forEach { $0.resume(returning: []) } }
        let section = SavedRecordingsMenuSection(
            recovery: rig.recovery, canRecover: { true },
            load: {
                calls += 1
                let request = calls
                return try await withCheckedThrowingContinuation { requests[request] = $0 }
            })
        let menu = try #require(section.items.first?.submenu)
        for _ in 0..<100 { section.refresh() }
        #expect(calls == 0)
        section.menuNeedsUpdate(menu)
        for _ in 0..<1_000 where calls < 1 { await Task.yield() }
        #expect(calls == 1)
        for _ in 0..<100 { section.refresh() }
        #expect(calls == 1 && menu.items.count == 1 && menu.items[0].title == "Loading saved recordings…")
        section.menuNeedsUpdate(menu)
        for _ in 0..<1_000 where calls < 2 { await Task.yield() }
        let newerRequest = requests.removeValue(forKey: 2)
        try #require(newerRequest).resume(returning: [])
        for _ in 0..<1_000 where menu.items.first?.title != "No saved recordings" { await Task.yield() }
        let olderRequest = requests.removeValue(forKey: 1)
        try #require(olderRequest).resume(returning: [recording])
        for _ in 0..<50 { await Task.yield() }
        #expect(menu.items.count == 1 && menu.items[0].title == "No saved recordings")
    }

    @Test func savedRecordingsLoadOnlyWhenOpenedAndOlderPagesRemainReachable() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        var ids: [String] = []
        for index in 0..<45 { ids.append(try rig.seed(ago: Double(index + 1))) }
        for index in 0..<1_000 { try rig.seed(ago: Double(index + 100), audio: false) }
        _ = await rig.recovery.offerIfNeeded()
        let section = SavedRecordingsMenuSection(recovery: rig.recovery, canRecover: { true })
        let submenu = try #require(section.items.first?.submenu)
        section.refresh()
        #expect(submenu.items.count == 1 && submenu.items[0].representedObject == nil)
        submenu.delegate?.menuNeedsUpdate?(submenu)
        await pollUntil { submenu.items.contains { $0.representedObject != nil } }
        func shown() -> [String] { submenu.items.compactMap { ($0.representedObject as? RecoverableDictation)?.id } }
        #expect(shown() == Array(ids.prefix(20)))
        let next = try #require(submenu.items.first { $0.title == "Older recordings" })
        _ = section.perform(next.action, with: next)
        #expect(shown() == Array(ids[20..<40]))
        section.menuNeedsUpdate(submenu)
        await pollUntil { submenu.items.contains { $0.representedObject != nil } }
        #expect(shown() == Array(ids[20..<40]))
        let oldest = try #require(submenu.items.first { $0.title == "Older recordings" })
        _ = section.perform(oldest.action, with: oldest)
        #expect(shown() == Array(ids[40..<45]))
        #expect(!submenu.items.contains { $0.title == "Older recordings" })
        let newer = try #require(submenu.items.first { $0.title == "Newer recordings" })
        _ = section.perform(newer.action, with: newer)
        #expect(shown() == Array(ids[20..<40]))
        for id in ids.prefix(40) { try rig.store.finish(id, status: .cancelled) }
        section.menuNeedsUpdate(submenu)
        await pollUntil { submenu.items.contains { $0.representedObject != nil } }
        #expect(shown() == Array(ids[40..<45]))
        #expect(!submenu.items.contains { $0.title == "Newer recordings" || $0.title == "Older recordings" })
    }

    @Test func savedRecordingsMenuListsOlderAudioAndRespectsBusyState() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let older = try rig.seed(ago: 300)
        let newest = try rig.seed(ago: 50)
        await rig.recovery.offerIfNeeded()
        let menu = SavedRecordingsMenuSection(recovery: rig.recovery, canRecover: { true })
        let submenu = try #require(menu.items.first?.submenu)
        submenu.delegate?.menuNeedsUpdate?(submenu)
        await pollUntil { submenu.items.contains { $0.representedObject != nil } }
        let entries = submenu.items
        #expect(menu.items.first?.submenu?.autoenablesItems == false)
        #expect(entries.count == 2)
        #expect((entries[0].representedObject as? RecoverableDictation)?.id == newest)
        #expect((entries[1].representedObject as? RecoverableDictation)?.id == older)
        #expect(entries.allSatisfy { $0.isEnabled && $0.action != nil })
        let busy = SavedRecordingsMenuSection(recovery: rig.recovery, canRecover: { false })
        #expect(busy.items.first?.submenu?.items.allSatisfy { !$0.isEnabled } == true)
    }

    @Test(arguments: [false, true]) func failedRecoveryCanBeRetriedFromTheSameOffer(partial: Bool) async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        try rig.seed(ago: 50, partial: partial)
        rig.engine.error = CocoaError(.fileReadUnknown)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        #expect(rig.cards.actions[.recover] != nil)
        rig.engine.error = nil
        await rig.recovery.recover()
        #expect(rig.engine.calls == 2)
        #expect(rig.cards.presented.last?.kind == .recovered)
    }

    @Test func laterDeliveredDictationSuppressesStartupCardButSavedAudioCanStillBeOpened() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let stale = try rig.seed(ago: 18 * 3600)
        let completed = try rig.seed(ago: 60, audio: false)
        try rig.store.recordInsertion(completed, InsertionRecord(finalText: "This take already landed."))

        let scan = await rig.recovery.offerIfNeeded()

        #expect(scan?.newest == nil && rig.recovery.offered == nil)
        #expect(rig.cards.presented.isEmpty && rig.engine.calls == 0)
        let saved = try #require(try await rig.recovery.loadSavedRecordings().first { $0.id == stale })
        rig.recovery.offerSaved(saved)
        #expect(rig.recovery.offered?.id == stale)
        #expect(rig.cards.presented.last?.kind == .recoverOffer)
        #expect(rig.cards.actions[.recover] != nil && rig.cards.actions[.discard] != nil)
        #expect(rig.engine.calls == 0)
    }

    @Test func recoveringAFinishedTakeOffersTheTextAndLeavesItsRowAlone() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 600)
        try rig.store.recordInsertion(id, InsertionRecord(finalText: "Original text."))
        let item = try #require(DictationRecovery.completed(rows: try rig.store.recentTakes(limit: 5)).first)
        #expect(item.isCompleted)
        let before = try #require(try rig.store.recentTakes(limit: 5).first)

        rig.recovery.offerSaved(item)
        await rig.recovery.recover()

        #expect(rig.engine.calls == 1)
        #expect(rig.cards.presented.last?.kind == .recovered)
        #expect(rig.cards.presented.last?.transcript == "Hello from the crash.")
        #expect(try rig.store.recentTakes(limit: 5).first == before)

        rig.recovery.offerSaved(item)
        await rig.recovery.discard()
        #expect(try rig.store.recentTakes(limit: 5).first == before)
    }

    @Test func theNewestIsOfferedWithItsLengthAndAgeAndTheOlderOnesCounted() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        try rig.seed(ago: 4_000)
        try rig.seed(ago: 3_000)
        let newest = try rig.seed(ago: 125)
        try rig.seed(ago: 60, audio: false)

        let scan = await rig.recovery.offerIfNeeded()
        #expect(scan?.newest?.id == newest && scan?.olderCount == 2 && scan?.lostCount == 1)
        let card = try #require(rig.cards.presented.last)
        #expect(card == .recoverOffer(seconds: 1, ago: 125, older: 2))
        #expect(card.header == "Recover your last dictation?\n1 second, 2 minutes ago\nand 2 older ones in Saved Recordings")
        #expect(card.actions == [.recover, .discard])
    }

    @Test func recoverTranscribesCleansAndShowsACopyCardWithoutPasting() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 90)
        await rig.recovery.offerIfNeeded()
        let recover = try #require(rig.cards.actions[.recover])
        recover()
        await pollUntil { !(rig.cards.presented.last?.kind != .recovered) }

        let result = try #require(rig.cards.presented.last)
        #expect(result.kind == .recovered && result.transcript == "Hello from the crash." && result.actions == [.copy])
        #expect(rig.engine.calls == 1)
        let row = try #require(try rig.store.dictation(id: id))
        #expect(row.status == .inserted && row.finalText == "Hello from the crash." && row.insertMethod == "none")
        #expect(row.rawText == "Hello from the crash.")
    }

    /// Nothing says a cut-off take was to be translated, so what recovery keeps is in the words that were spoken.
    @Test func aRecoveredTakeIsNotMarkedAsTranslated() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 90)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        let row = try #require(try rig.store.dictation(id: id))
        #expect(row.finalText == "Hello from the crash." && row.translatedTo == nil)
    }

    @Test func aSecondLaunchOffersNothingAfterARecoveryOrADiscard() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        try rig.seed(ago: 90)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        let again = await rig.recovery.offerIfNeeded()
        #expect(again?.newest == nil)

        let other = try rig.seed(ago: 30)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.discard()
        #expect(try rig.store.dictation(id: other)?.status == .cancelled)
        #expect(FileManager.default.fileExists(atPath: rig.archive.url(for: other).path))
        #expect(await rig.recovery.offerIfNeeded()?.newest == nil)
    }

    @Test func aRecordingKnownOnlyByItsInProgressCopyGetsItsWavAndCaptureFields() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 90, partial: true)
        let scan = await rig.recovery.offerIfNeeded()
        #expect(scan?.newest?.isPartial == true)
        await rig.recovery.recover()
        let row = try #require(try rig.store.dictation(id: id))
        #expect(row.status == .inserted && row.audioPath == rig.archive.url(for: id).path)
        #expect(FileManager.default.fileExists(atPath: rig.archive.url(for: id).path))
        #expect(!FileManager.default.fileExists(atPath: rig.archive.partialURL(for: id).path))
    }

    @Test func audioWithNoSpeechSaysSoAndShowsNoCard() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = UUID().uuidString
        try rig.store.begin(DictationStart(id: id, startedAt: rig.now.addingTimeInterval(-50)))
        let entry = try rig.archive.write(samples: [Float](repeating: 0, count: 16_000), id: id)
        try rig.store.recordCapture(id, CaptureRecord(audioPath: entry.url.path))
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        #expect(rig.pill.messages.first?.headline == "Nothing to recover")
        #expect(rig.cards.presented.count == 1 && rig.engine.calls == 0)
        #expect(try rig.store.dictation(id: id)?.status == .empty)
    }

    @Test func anEngineFailureLeavesTheRowEndedAndSaysSo() async throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        let id = try rig.seed(ago: 50)
        rig.engine.error = CocoaError(.fileReadUnknown)
        await rig.recovery.offerIfNeeded()
        await rig.recovery.recover()
        // The retry offer's header is the one announcement, so the pill carries no error message of its own.
        #expect(rig.pill.messages.isEmpty)
        #expect(rig.cards.presented.last?.header == "Couldn't recover\nThe audio is kept. Try Recover again.")
        let row = try #require(try rig.store.dictation(id: id))
        #expect(row.status == .failed && row.errorMessage == "interrupted")
        #expect(FileManager.default.fileExists(atPath: rig.archive.url(for: id).path))
    }
}
