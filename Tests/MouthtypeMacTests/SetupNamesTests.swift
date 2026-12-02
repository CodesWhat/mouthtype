import FluidAudio
import Foundation
import MouthtypeCore
import Synchronization
import Testing

@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor @Suite(.serialized) struct SetupNamesTests {
    private func make(
        _ body: (SetupModel, UserDefaults, () -> [Bool]) -> Void
    ) {
        let name = "SetupNamesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        var changes: [Bool] = []
        let model = SetupModel(
            diagnostics: SettingsDiagnostics(), engine: EngineHost(), defaults: defaults,
            onBoostSavedWordsChanged: { changes.append($0) }, namesModelCached: { false })
        body(model, defaults, { changes })
    }

    @Test func turningOnSetsBothSettingsAndStartsTheBoostDownload() {
        make { model, defaults, changes in
            #expect(model.modelEntries.last?.state == .available)
            model.turnOnNames()
            #expect(VocabularyBoostSetting.isEnabled(defaults))
            #expect(ContextNamesSetting.isEnabled(defaults))
            #expect(defaults.object(forKey: ContextNamesSetting.key) as? Bool == true)
            #expect(changes() == [true])
            // Nothing is downloading in this test, so the row isn't claiming it is.
            #expect(model.modelEntries.last?.state != .preparing)
        }
    }

    @Test func turningOnRestoresNamesOnScreenAfterItWasOff() {
        make { model, defaults, _ in
            ContextNamesSetting.set(false, in: defaults)
            model.turnOnNames()
            #expect(ContextNamesSetting.isEnabled(defaults))
        }
    }

    @Test func aBoostThatIsAlreadyOnShowsItsStatusInsteadOfADownloadButton() {
        make { _, defaults, _ in
            VocabularyBoostSetting.set(true, in: defaults)
            VocabularyBoostStatusCenter.set(.ready)
            defer { VocabularyBoostStatusCenter.set(.off) }
            let shown = SetupModel(diagnostics: SettingsDiagnostics(), engine: EngineHost(), defaults: defaults, namesModelCached: { false })
            #expect(shown.modelEntries.last?.state == .ready)
        }
    }

    @Test func theModelsPageListsSpeechBothCleanupModelsAndNames() {
        let listing = ModelsListing(models: [
            CleanupModelStatus(level: .light, name: "S1-mini", sizeMB: 1447, status: .available, selected: true),
            CleanupModelStatus(level: .medium, name: "Gemma 4 E4B", sizeMB: 5150, status: .done, selected: false),
        ])
        let model = SetupModel(
            diagnostics: SettingsDiagnostics(), engine: EngineHost(), cleanup: listing, defaults: UserDefaults(suiteName: "SetupNamesTests-\(UUID().uuidString)")!,
            namesModelCached: { false })
        let entries = model.modelEntries
        #expect(entries.map(\.id) == [.speech, .cleanup(.light), .cleanup(.medium), .names])
        #expect(entries.map(\.title) == ["Speech model", "Fast cleanup", "Thorough cleanup", "Names model"])
        #expect(entries.map(\.state) == [.preparing, .available, .ready, .available])
        #expect(entries.allSatisfy { $0.detail.count <= 70 && !$0.detail.contains("\u{2014}") && !$0.detail.contains("\u{2026}") })
    }

    @Test func theModelsPageShowsTheSelectedWhisperDownload() throws {
        let name = "SetupWhisperModel-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = SetupModel(
            diagnostics: SettingsDiagnostics(), engine: EngineHost(engineID: "whisper-large-v3-turbo"), defaults: defaults)
        let speech = try #require(model.modelEntries.first { $0.id == .speech })
        #expect(speech.size == "About 1.6 GB")
        #expect(speech.detail.contains("Whisper"))
    }

    @Test func aModelAlreadyOnDiskShowsReadyWithNoActiveOperation() {
        make { _, defaults, _ in
            VocabularyBoostSetting.set(true, in: defaults)
            VocabularyBoostStatusCenter.set(.off)
            let cached = SetupModel(diagnostics: SettingsDiagnostics(), engine: EngineHost(), defaults: defaults, namesModelCached: { true })
            #expect(cached.modelEntries.last?.state == .ready)
            let missing = SetupModel(diagnostics: SettingsDiagnostics(), engine: EngineHost(), defaults: defaults, namesModelCached: { false })
            #expect(missing.modelEntries.last?.state == .available)
        }
    }

    @Test func whisperHasNoNamesRowBecauseItHasNothingToDownload() {
        let name = "SetupNamesTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let model = SetupModel(
            diagnostics: SettingsDiagnostics(), engine: EngineHost(engineID: "whisper-large-v3-turbo"), defaults: defaults,
            namesModelCached: { false })
        #expect(!model.supportsNamesModel)
        #expect(!model.modelEntries.contains { $0.id == .names })
    }

    @Test func downloadingThroughSetupReachesReadyOrFailed() async {
        for (fetch, expected) in [
            ({} as @Sendable () async throws -> Void, SetupModelState.ready),
            ({ throw NoNetwork() } as @Sendable () async throws -> Void, SetupModelState.failed("no network")),
        ] {
            let name = "SetupNamesTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: name)!
            defer { defaults.removePersistentDomain(forName: name) }
            VocabularyBoostStatusCenter.set(.off)
            defer { VocabularyBoostStatusCenter.set(.off) }
            let booster = VocabularyBooster(prepare: { _, _ in NeverBuilt() }, prefetch: { _ in try await fetch() })
            let model = SetupModel(
                diagnostics: SettingsDiagnostics(), engine: EngineHost(), defaults: defaults,
                onBoostSavedWordsChanged: { enabled in
                    Task {
                        await VocabularyBoostSetting.refresh(
                            enabled: enabled, rules: [], setBias: { await booster.setBias($0) },
                            prefetch: { await booster.prefetch() }, disable: { await booster.disable() })
                    }
                },
                namesModelCached: { false })
            model.turnOnNames()
            await pollUntil { model.modelEntries.last?.state == expected }
        }
    }

    @Test func continuingFromTheModelsPageMovesToTheFinalCard() {
        make { model, _, _ in
            #expect(!model.modelsReviewed)
            model.finishModels()
            #expect(model.modelsReviewed)
        }
    }
}

/// Statuses a booster reported, in order.
private final class StatusLog: Sendable {
    private let seen = Mutex<[VocabularyBoostStatus]>([])
    func add(_ status: VocabularyBoostStatus) { seen.withLock { $0.append(status) } }
    var all: [VocabularyBoostStatus] { seen.withLock { $0 } }
}

private struct NoNetwork: Error, LocalizedError { var errorDescription: String? { "no network" } }

private struct NeverBuilt: VocabularyRescoring {
    func rescore(text: String, tokenTimings: [TokenTiming], samples: [Float]) async -> VocabularyRescore? { nil }
}

extension SetupNamesTests {
    @MainActor @Suite struct NoSavedWords {
        /// The production refresh path with an empty dictionary and a booster whose model fetch is faked.
        private func turnOn(fetch: @escaping @Sendable () async throws -> Void) async -> StatusLog {
            let log = StatusLog()
            let booster = VocabularyBooster(
                prepare: { _, _ in NeverBuilt() }, prefetch: { _ in try await fetch() }, report: { log.add($0) })
            await VocabularyBoostSetting.refresh(
                enabled: true, rules: [], setBias: { await booster.setBias($0) }, prefetch: { await booster.prefetch() },
                disable: { await booster.disable() })
            await booster.waitUntilSettled()
            return log
        }

        @Test func anEmptyDictionaryStillFetchesTheModelAndEndsReady() async {
            let log = await turnOn {}
            #expect(log.all == [.preparing, .ready])
        }

        @Test func aFailedFetchEndsFailedNotPreparing() async {
            let log = await turnOn { throw NoNetwork() }
            #expect(log.all == [.preparing, .failed("no network")])
        }

        @Test func nothingIsFetchedWhenTheSettingIsOff() async {
            let log = StatusLog()
            let booster = VocabularyBooster(
                prepare: { _, _ in NeverBuilt() }, prefetch: { _ in Issue.record("fetched") }, report: { log.add($0) })
            await VocabularyBoostSetting.refresh(
                enabled: false, rules: [], setBias: { await booster.setBias($0) }, prefetch: { await booster.prefetch() },
                disable: { await booster.disable() })
            #expect(log.all == [.off])
        }

        @Test func switchingTheSettingOffCancelsADownloadStartedWithNoWords() async {
            let log = StatusLog()
            let release = Mutex(false)
            let booster = VocabularyBooster(
                prepare: { _, _ in NeverBuilt() },
                prefetch: { _ in while !release.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(5)) } },
                report: { log.add($0) })
            await VocabularyBoostSetting.refresh(
                enabled: true, rules: [], setBias: { await booster.setBias($0) }, prefetch: { await booster.prefetch() },
                disable: { await booster.disable() })
            await VocabularyBoostSetting.refresh(
                enabled: false, rules: [], setBias: { await booster.setBias($0) }, prefetch: { await booster.prefetch() },
                disable: { await booster.disable() })
            release.withLock { $0 = true }
            await booster.waitUntilSettled()
            try? await Task.sleep(for: .milliseconds(50))
            #expect(log.all == [.preparing, .off])
        }
    }
}

@MainActor private final class ModelsListing: CleanupModelListing {
    var models: [CleanupModelStatus]
    init(models: [CleanupModelStatus]) { self.models = models }
    func cleanupModels() -> [CleanupModelStatus] { models }
    func downloadCleanupModel(_ level: CleanupLevel) {}
    func cancelCleanupDownload(_ level: CleanupLevel) {}
}
