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
}
