import Foundation
import MouthtypeCore
import Testing
@testable import MouthtypeMac

@Suite struct TextRetentionPreferenceTests {
    private func makeDefaults() -> (UserDefaults, () -> Void) {
        let name = "TextRetentionPreferenceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    @Test func textIsKeptForeverUntilALimitIsChosen() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        #expect(TextRetentionPreference.load(defaults) == .forever)
        defaults.set("not-a-limit", forKey: TextRetentionPreference.key)
        #expect(TextRetentionPreference.load(defaults) == .forever)
    }

    @Test func aChosenLimitIsSavedAndLoadedBack() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        for age in TextRetentionAge.allCases {
            TextRetentionPreference.set(age, in: defaults)
            #expect(TextRetentionPreference.load(defaults) == age)
        }
    }

    @Test func pruningReturnsTheCutoffOnlyWhenATakeLostItsTextAndForeverNeverPrunes() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mouthtype-retention-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try TranscriptStore(url: dir.appendingPathComponent("history.sqlite"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let old = try store.begin(DictationStart(startedAt: now.addingTimeInterval(-100 * 86_400)))
        try store.recordInsertion(old, InsertionRecord(finalText: "old words"))
        let recent = try store.begin(DictationStart(startedAt: now.addingTimeInterval(-86_400)))
        try store.recordInsertion(recent, InsertionRecord(finalText: "recent words"))

        #expect(try TextRetentionPreference.prune(store, age: .forever, now: now) == nil)
        #expect(try store.recentTakes(limit: 10).count == 2)

        #expect(try TextRetentionPreference.prune(store, age: .days90, now: now) == now.addingTimeInterval(-90 * 86_400))
        #expect(try store.recentTakes(limit: 10).map(\.id) == [recent])
        // A second sweep has nothing left to clear, so the cached transcript isn't re-checked for nothing.
        #expect(try TextRetentionPreference.prune(store, age: .days90, now: now) == nil)
    }
}
