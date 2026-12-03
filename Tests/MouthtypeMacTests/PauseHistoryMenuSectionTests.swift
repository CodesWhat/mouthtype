import AppKit
import Testing
@testable import MouthtypeMac

@MainActor @Suite struct PauseHistoryMenuSectionTests {
    private func makeDefaults() -> (UserDefaults, () -> Void) {
        let name = "PauseHistoryMenuSectionTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        return (defaults, { defaults.removePersistentDomain(forName: name) })
    }

    private func section(_ defaults: UserDefaults) -> PauseHistoryMenuSection {
        PauseHistoryMenuSection(
            isPaused: { HistoryPauseSetting.isPaused(defaults) }, setPaused: { HistoryPauseSetting.set($0, in: defaults) })
    }

    @Test func historyIsNotPausedUntilTheUserPausesIt() {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        #expect(!HistoryPauseSetting.isPaused(defaults))
        #expect(section(defaults).items.map(\.state) == [.off])
    }

    @Test func theItemTogglesTheSettingAndStaysCheckedUntilTurnedOff() throws {
        let (defaults, cleanup) = makeDefaults()
        defer { cleanup() }
        let pause = section(defaults)
        let item = try #require(pause.items.first)
        #expect(item.title == "Pause History")
        _ = item.target?.perform(item.action)
        #expect(HistoryPauseSetting.isPaused(defaults) && item.state == .on)
        // A fresh menu built from the saved setting shows it still paused.
        #expect(section(defaults).items.map(\.state) == [.on])
        _ = item.target?.perform(item.action)
        #expect(!HistoryPauseSetting.isPaused(defaults) && item.state == .off)
    }
}
