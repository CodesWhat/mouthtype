import MLXLMCommon
import Testing
@testable import MouthtypeCore

@Suite struct PrefixCacheTests {
    private func entry(_ tokens: [Int]) -> PrefixCaches.Entry { .init(tokens: tokens, cache: []) }

    @Test func commonPrefixStopsAtTheFirstDifference() {
        #expect(MLXCleaner.commonPrefixLength([1, 2, 3, 4], [1, 2, 9, 4]) == 2)
        #expect(MLXCleaner.commonPrefixLength([1, 2], [1, 2, 3]) == 2)
        #expect(MLXCleaner.commonPrefixLength([], [1]) == 0)
    }

    @Test func theLongestMatchingPrefixIsReused() {
        let caches = PrefixCaches()
        caches.insert(entry([1, 2]))
        caches.insert(entry([1, 2, 3, 4]))
        caches.insert(entry([7, 8, 9]))
        #expect(caches.longestPrefix(of: [1, 2, 3, 4, 5, 6], upTo: 5)?.tokens == [1, 2, 3, 4])
        #expect(caches.longestPrefix(of: [1, 2, 9, 9], upTo: 3)?.tokens == [1, 2])
        #expect(caches.longestPrefix(of: [5, 5, 5], upTo: 2) == nil)
    }

    @Test func aCacheThatWouldLeaveNothingToPrefillIsSkipped() {
        let caches = PrefixCaches()
        caches.insert(entry([1, 2, 3]))
        #expect(caches.longestPrefix(of: [1, 2, 3], upTo: 2) == nil)
    }

    @Test func theOldestEntryIsDroppedPastCapacity() {
        let caches = PrefixCaches()
        for i in 0...PrefixCaches.capacity { caches.insert(entry([i, 100])) }
        #expect(caches.longestPrefix(of: [0, 100, 1], upTo: 2) == nil)
        #expect(caches.longestPrefix(of: [PrefixCaches.capacity, 100, 1], upTo: 2) != nil)
    }

    @Test func clearingForgetsEverything() {
        let caches = PrefixCaches()
        caches.insert(entry([1, 2]))
        caches.clear()
        #expect(caches.longestPrefix(of: [1, 2, 3], upTo: 2) == nil)
    }

    @Test func theSystemPromptIsTheStablePrefixOfEveryTake() {
        let context = CleanupContext(vocabulary: ["Mouthtype"], appName: "Notes")
        let system = CleanupPrompt.system(for: context)
        var withReference = context
        withReference.before = "Talking to Priya about Quokka"
        // Nearby text only appends to the system prompt, so a cached start of the plain prompt still matches.
        #expect(CleanupPrompt.system(for: withReference).hasPrefix(system))
        #expect(CleanupPrompt.user("one", context: context).hasSuffix("<transcript>\none\n</transcript>"))
    }

    // MARK: vocabulary checkpoint

    private struct Cancelled: Error {}

    private func tokens(_ count: Int, tail: [Int] = []) -> [Int] { Array(0..<count) + tail }

    @Test func boundariesCoverTheVocabularyAndTheStablePrompt() {
        let prompt = tokens(40, tail: [900, 901])
        let vocabulary = tokens(20, tail: [7])
        let stable = tokens(32, tail: [8])
        #expect(MLXCleaner.checkpointBoundaries(tokens: prompt, vocabularyTokens: vocabulary, stableTokens: stable) == [20, 32])
    }

    @Test func boundariesSkipTinyDuplicateAndWholePromptCheckpoints() {
        let prompt = tokens(40)
        #expect(MLXCleaner.checkpointBoundaries(tokens: prompt, vocabularyTokens: tokens(5, tail: [1]), stableTokens: []) == [])
        #expect(MLXCleaner.checkpointBoundaries(tokens: prompt, vocabularyTokens: tokens(30), stableTokens: tokens(30)) == [30])
        #expect(MLXCleaner.checkpointBoundaries(tokens: prompt, vocabularyTokens: [], stableTokens: tokens(40)) == [39])
    }

    @Test func switchingAppsReusesTheVocabularyCheckpoint() throws {
        let caches = PrefixCaches()
        let notes = tokens(20, tail: [1_000, 1_001, 1_002, 5])
        let mail = tokens(20, tail: [2_000, 2_001, 2_002, 5])
        var prefilled: [[Int]] = []
        let record: ([Int], [KVCache]) throws -> Void = { extra, _ in prefilled.append(extra) }

        _ = try MLXCleaner.buildCheckpoints(
            tokens: notes, boundaries: [20, 23], caches: caches, newCache: { [] }, prefill: record)
        #expect(prefilled == [tokens(20), [1_000, 1_001, 1_002]])

        prefilled = []
        let best = try MLXCleaner.buildCheckpoints(
            tokens: mail, boundaries: [20, 23], caches: caches, newCache: { [] }, prefill: record)
        // Mail starts from the vocabulary entry and prefills only its own app lines.
        #expect(prefilled == [[2_000, 2_001, 2_002]])
        #expect(best?.tokens == tokens(20, tail: [2_000, 2_001, 2_002]))
        // Neither context's own lines are in the other's entry.
        #expect(caches.longestPrefix(of: notes, upTo: notes.count - 1)?.tokens == tokens(20, tail: [1_000, 1_001, 1_002]))
    }

    @Test func aRepeatedContextPrefillsNothingBeforeTheRealInput() throws {
        let caches = PrefixCaches()
        let prompt = tokens(20, tail: [1_000, 1_001, 1_002, 5])
        _ = try MLXCleaner.buildCheckpoints(
            tokens: prompt, boundaries: [20, 23], caches: caches, newCache: { [] }, prefill: { _, _ in })
        var calls = 0
        let best = try MLXCleaner.buildCheckpoints(
            tokens: prompt, boundaries: [20, 23], caches: caches, newCache: { [] }, prefill: { _, _ in calls += 1 })
        #expect(calls == 0)
        #expect(best?.tokens.count == 23)
    }

    @Test func aCancelledPrefillStoresNothingAndKeepsEarlierCheckpoints() throws {
        let caches = PrefixCaches()
        let prompt = tokens(20, tail: [1_000, 1_001, 1_002, 5])
        // The vocabulary checkpoint finishes, then the take is cancelled while building the stable one.
        #expect(throws: Cancelled.self) {
            try MLXCleaner.buildCheckpoints(
                tokens: prompt, boundaries: [20, 23], caches: caches, newCache: { [] },
                prefill: { extra, _ in if extra.count == 3 { throw Cancelled() } })
        }
        #expect(caches.longestPrefix(of: prompt, upTo: prompt.count - 1)?.tokens == tokens(20))
        // A cancel in the first build leaves the store empty.
        let fresh = PrefixCaches()
        #expect(throws: Cancelled.self) {
            try MLXCleaner.buildCheckpoints(
                tokens: prompt, boundaries: [20, 23], caches: fresh, newCache: { [] }, prefill: { _, _ in throw Cancelled() })
        }
        #expect(fresh.longestPrefix(of: prompt, upTo: prompt.count - 1) == nil)
    }

    @Test func aSharedCheckpointSurvivesTheLongerEntriesOfOtherApps() {
        let caches = PrefixCaches()
        let base = tokens(20)
        caches.insert(entry(base))
        // Each app switch hits the vocabulary entry and then stores its own longer one.
        for app in 0..<(PrefixCaches.capacity * 2) {
            let prompt = base + [5_000 + app, 1, 2, 3]
            #expect(caches.longestPrefix(of: prompt, upTo: prompt.count - 1)?.tokens.count ?? 0 >= 20)
            caches.insert(entry(base + [5_000 + app, 1, 2]))
        }
        let other = base + [9_999, 9, 9]
        #expect(caches.longestPrefix(of: other, upTo: other.count - 1)?.tokens == base)
    }

    // MARK: token memo

    @Test func theMemoReturnsTokensForTheSameContextOnly() {
        var memo = PromptTokenMemo()
        let notes = CleanupContext(vocabulary: ["Mouthtype"], appName: "Notes")
        memo.store([1, 2, 3], for: notes)
        #expect(memo.tokens(for: notes) == [1, 2, 3])
        var changed = notes
        changed.appName = "Mail"
        #expect(memo.tokens(for: changed) == nil)
        changed = notes
        changed.vocabulary = ["Mouthtype", "Quokka"]
        #expect(memo.tokens(for: changed) == nil)
        changed = notes
        changed.language = .german
        #expect(memo.tokens(for: changed) == nil)
        changed = notes
        changed.correctionsOnly = true
        #expect(memo.tokens(for: changed) == nil)
        changed = notes
        changed.excited = true
        #expect(memo.tokens(for: changed) == nil)
    }

    @Test func theMemoDropsTheOldestPastCapacityAndClears() {
        var memo = PromptTokenMemo()
        for i in 0...PromptTokenMemo.capacity { memo.store([i], for: CleanupContext(appName: "app\(i)")) }
        #expect(memo.tokens(for: CleanupContext(appName: "app0")) == nil)
        #expect(memo.tokens(for: CleanupContext(appName: "app\(PromptTokenMemo.capacity)")) == [PromptTokenMemo.capacity])
        memo.clear()
        #expect(memo.tokens(for: CleanupContext(appName: "app1")) == nil)
    }

    @Test func theVocabularyContextDropsAppToneAndInstructions() {
        var stable = CleanupContext(vocabulary: ["Quokka"], appName: "Notes", omitProfanity: true, excited: true, instructions: "Be brief")
        let vocabulary = MLXCleaner.vocabularyContext(stable, format: .shared)
        #expect(vocabulary?.vocabulary == ["Quokka"])
        #expect(vocabulary?.appName == nil)
        #expect(vocabulary?.omitProfanity == false)
        #expect(vocabulary?.excited == false)
        #expect(vocabulary?.instructions == nil)
        // The vocabulary prompt is a prefix of the full one.
        #expect(CleanupPrompt.system(for: stable).hasPrefix(CleanupPrompt.system(for: vocabulary!)))
        #expect(MLXCleaner.vocabularyContext(stable, format: .s1Mini) == nil)
        stable.correctionsOnly = true
        #expect(MLXCleaner.vocabularyContext(stable, format: .shared) == nil)
        #expect(MLXCleaner.vocabularyContext(CleanupContext(vocabulary: ["Quokka"]), format: .shared) == nil)
    }
}
