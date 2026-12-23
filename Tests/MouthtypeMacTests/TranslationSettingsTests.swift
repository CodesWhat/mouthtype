import Foundation
import MouthtypeCore
import Testing
import Translation

@testable import MouthtypeMac

/// What the lookup answers per source language, and which pairs it was asked about. `hold` parks the next lookup for a
/// source until `release`, to stand in for an answer that arrives after a newer one.
private actor FakePairs {
    private var states: [String: TranslationPairState]
    private(set) var asked: [String] = []
    private var holding: Set<String> = []
    private var parked: [String: CheckedContinuation<Void, Never>] = [:]

    init(_ states: [String: TranslationPairState] = [:]) { self.states = states }

    func set(_ source: String, _ state: TranslationPairState) { states[source] = state }
    func hold(_ source: String) { holding.insert(source) }
    func isParked(_ source: String) -> Bool { parked[source] != nil }
    func release(_ source: String) { parked.removeValue(forKey: source)?.resume() }

    /// The answer is read before parking, so a released lookup still reports what was true when it started.
    func state(_ source: String, _ target: String) async -> TranslationPairState {
        asked.append(source + ">" + target)
        let answer = states[source] ?? .installed
        if holding.remove(source) != nil { await withCheckedContinuation { parked[source] = $0 } }
        return answer
    }

    nonisolated var availability: TranslationAvailability {
        TranslationAvailability(
            languages: { [] }, state: { await self.state($0.minimalIdentifier, $1.minimalIdentifier) })
    }
}

@MainActor @Suite struct TranslationSettingsTests {
    private func makeDefaults(
        auto candidates: [DictationLanguage], target: String = "fr"
    ) -> (UserDefaults, () -> Void) {
        let name = "translation-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        DictationLanguageSetting.setAutoDetectLanguages(candidates, in: defaults)
        TranslateShortcut.setTarget(target, in: defaults)
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    private func model(
        _ defaults: UserDefaults, _ pairs: FakePairs, missing: MissingTranslationSources = MissingTranslationSources()
    ) -> SettingsModel {
        SettingsModel(defaults: defaults, translationAvailability: pairs.availability, missingTranslationSources: missing)
    }

    /// Bounded, so a lookup that is never made fails the test instead of spinning.
    private func waitUntilParked(_ pairs: FakePairs, _ source: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 {
            if await pairs.isParked(source) { return }
            await Task.yield()
        }
        Issue.record("\(source) was never looked up", sourceLocation: sourceLocation)
    }

    @Test func autoNamesTheOneMissingLanguageAndOffersIt() async {
        let (defaults, cleanup) = makeDefaults(auto: [.english, .french, .german])
        defer { cleanup() }
        let pairs = FakePairs(["de": .needsDownload])
        let model = model(defaults, pairs)
        await model.loadTranslation()
        // French is the target, so it isn't looked up.
        #expect(await pairs.asked == ["en>fr", "de>fr"])
        #expect(model.translationState == .needsDownload)
        #expect(model.translationDownloadSource == .german)
        #expect(model.translationStatusText == "Not installed. Download it from Apple to translate from German.")
    }

    @Test func severalMissingLanguagesAreTakenOneAtATime() async {
        let (defaults, cleanup) = makeDefaults(auto: [.english, .german, .spanish])
        defer { cleanup() }
        let pairs = FakePairs(["de": .needsDownload, "es": .needsDownload])
        let model = model(defaults, pairs)
        await model.loadTranslation()
        #expect(model.translationDownloadSource == .german)
        #expect(model.translationStatusText.hasSuffix("from German."))
        await pairs.set("de", .installed)
        await model.loadTranslation()
        #expect(model.translationState == .needsDownload)
        #expect(model.translationDownloadSource == .spanish)
        #expect(model.translationStatusText.hasSuffix("from Spanish."))
        await pairs.set("es", .installed)
        await model.loadTranslation()
        #expect(model.translationState == .installed)
        #expect(model.translationDownloadSource == nil)
    }

    @Test func autoWithEveryPairInstalledSaysSo() async {
        let (defaults, cleanup) = makeDefaults(auto: [.english, .german])
        defer { cleanup() }
        let model = model(defaults, FakePairs())
        await model.loadTranslation()
        #expect(model.translationState == .installed)
        #expect(model.translationDownloadSource == nil)
        #expect(model.translationStatusText == "Installed. Translates from English and German on this Mac.")
    }

    @Test func anUnsupportedPairIsSaidWithoutHidingADownloadableOne() async {
        let (defaults, cleanup) = makeDefaults(auto: [.greek, .german])
        defer { cleanup() }
        let pairs = FakePairs(["el": .unsupported, "de": .needsDownload])
        let model = model(defaults, pairs)
        await model.loadTranslation()
        #expect(model.translationState == .needsDownload)
        #expect(model.translationDownloadSource == .german)
        #expect(model.translationStatusText.contains("translate from German."))
        #expect(model.translationStatusText.hasSuffix("Apple can't translate from Greek into this language."))
        await pairs.set("de", .installed)
        await model.loadTranslation()
        #expect(model.translationState == .unsupported)
        #expect(model.translationDownloadSource == nil)
        #expect(
            model.translationStatusText
                == "Installed. Translates from German on this Mac. Apple can't translate from Greek into this language.")
    }

    @Test func nothingIsTranslatedOnlyWhenTheTargetIsTheOnlyLanguage() async {
        let (defaults, cleanup) = makeDefaults(auto: [.french])
        defer { cleanup() }
        let pairs = FakePairs()
        let only = model(defaults, pairs)
        await only.loadTranslation()
        #expect(only.translationStatusText == "You dictate in this language, so nothing is translated.")
        #expect(await pairs.asked.isEmpty)

        let (english, cleanupEnglish) = makeDefaults(auto: [.english, .german], target: "en")
        defer { cleanupEnglish() }
        let two = model(english, FakePairs(["de": .needsDownload]))
        await two.loadTranslation()
        #expect(two.translationDownloadSource == .german)
        #expect(two.translationStatusText.hasSuffix("from German."))
    }

    /// Match keyboard can put a take in a language the list doesn't have, so the target isn't known to be the only one.
    @Test func matchKeyboardDoesNotClaimThatNothingIsTranslated() async {
        let (defaults, cleanup) = makeDefaults(auto: [.french])
        defer { cleanup() }
        MatchKeyboardLanguageSetting.set(true, in: defaults)
        let model = model(defaults, FakePairs())
        await model.loadTranslation()
        #expect(model.translationStatusText == "Translation runs on this Mac.")
    }

    @Test func anExplicitLanguageIsTheOnlyOneLookedUp() async {
        let (defaults, cleanup) = makeDefaults(auto: [.english, .spanish])
        defer { cleanup() }
        DictationLanguageSetting.set(.explicit(.german), in: defaults)
        let pairs = FakePairs()
        let missing = MissingTranslationSources()
        missing.note(.italian)
        let model = model(defaults, pairs, missing: missing)
        await model.loadTranslation()
        #expect(await pairs.asked == ["de>fr"])
        #expect(model.translationStatusText == "Installed. Translates from German on this Mac.")
        model.setTranslateTarget("de")
        await model.loadTranslation()
        #expect(model.translationStatusText == "You dictate in this language, so nothing is translated.")
    }

    @Test func aLanguageOutsideTheListThatFailedATakeStaysDownloadable() async {
        let (defaults, cleanup) = makeDefaults(auto: [.english])
        defer { cleanup() }
        let pairs = FakePairs(["de": .needsDownload])
        let missing = MissingTranslationSources()
        let model = model(defaults, pairs, missing: missing)
        await model.loadTranslation()
        #expect(model.translationState == .installed)
        let pair = model.translationPair
        missing.note(.german)
        #expect(model.translationPair != pair)
        await model.loadTranslation()
        #expect(model.translationDownloadSource == .german)
        #expect(model.translationStatusText.hasSuffix("from German."))
    }

    @Test func theDictationLanguageTheAutoDetectListAndTheTargetEachAskAgain() {
        let (defaults, cleanup) = makeDefaults(auto: [.english])
        defer { cleanup() }
        let model = model(defaults, FakePairs())
        var seen = [model.translationPair]
        model.setAutoDetectLanguages([.english, .german])
        seen.append(model.translationPair)
        model.setDictationLanguage(.explicit(.spanish))
        seen.append(model.translationPair)
        model.setTranslateTarget("it")
        seen.append(model.translationPair)
        #expect(Set(seen).count == 4)
    }

    @Test func anAnswerForAnEarlierAutoDetectListDoesNotWin() async {
        let (defaults, cleanup) = makeDefaults(auto: [.german])
        defer { cleanup() }
        let pairs = FakePairs(["de": .needsDownload])
        let model = model(defaults, pairs)
        await pairs.hold("de")
        let earlier = Task { await model.loadTranslation() }
        await waitUntilParked(pairs, "de")
        model.setAutoDetectLanguages([.spanish])
        await model.loadTranslation()
        #expect(model.translationState == .installed)
        await pairs.release("de")
        await earlier.value
        #expect(model.translationState == .installed)
        #expect(model.translationStatusText == "Installed. Translates from Spanish on this Mac.")
    }

    /// The same pair asked twice, as after a download: the older answer must not bring back the Download button.
    @Test func anOlderAnswerForTheSamePairDoesNotWin() async {
        let (defaults, cleanup) = makeDefaults(auto: [.german])
        defer { cleanup() }
        let pairs = FakePairs(["de": .needsDownload])
        let model = model(defaults, pairs)
        await pairs.hold("de")
        let earlier = Task { await model.loadTranslation() }
        await waitUntilParked(pairs, "de")
        await pairs.set("de", .installed)
        await model.loadTranslation()
        await pairs.release("de")
        await earlier.value
        #expect(model.translationState == .installed)
    }

    @Test func theNextDownloadAsksForTheNextLanguage() {
        let french = Locale.Language(identifier: "fr")
        let german = Locale.Language(identifier: "de")
        let spanish = Locale.Language(identifier: "es")
        let first = StyleCleanupTab.nextDownload(after: nil, from: german, to: french)
        // Asking again for the same language has to run the task again.
        let again = StyleCleanupTab.nextDownload(after: first, from: german, to: french)
        #expect(again.source == german && again != first)
        let next = StyleCleanupTab.nextDownload(after: again, from: spanish, to: french)
        #expect(next.source == spanish && next.target == french)
    }
}
