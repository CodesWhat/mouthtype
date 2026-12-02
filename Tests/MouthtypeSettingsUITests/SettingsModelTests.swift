import Foundation
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct SettingsModelTests {
    @Test func revealAdvancedTurnsTheSwitchOnAndOpensTheAdvancedPage() throws {
        let name = "SettingsModelReveal-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let model = SettingsModel(defaults: defaults)
        #expect(!model.advancedOptions)
        model.revealAdvanced()
        #expect(model.advancedOptions)
        #expect(model.settingsOpen)
        #expect(model.modalPage == .advanced)
        #expect(SettingsModel(defaults: defaults).advancedOptions)
    }
}
