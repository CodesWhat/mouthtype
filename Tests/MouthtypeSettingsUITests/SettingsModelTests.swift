import AppKit
import Foundation
import MouthtypeTestSupport
import SwiftUI
import Testing
@testable import MouthtypeCore
@testable import MouthtypeMac

@MainActor @Suite struct SettingsModelTests {
    @Test func revealAdvancedTurnsTheSwitchOnAndOpensTheAdvancedPage() throws {
        let name = TestDefaults.name("SettingsModelReveal")
        let defaults = try #require(TestDefaults.suite(name))
        let model = SettingsModel(defaults: defaults)
        #expect(!model.advancedOptions)
        model.revealAdvanced(.boostWords)
        #expect(model.settingsRevealed == .boostWords, "the hint lands on its row")
        #expect(model.advancedOptions)
        #expect(model.settingsOpen)
        #expect(model.modalPage == .advanced)
        #expect(SettingsModel(defaults: defaults).advancedOptions)
    }

    @Test func healthShowsTheSpeedRowFromASeededSummary() throws {
        FontRegistry.registerBundledFonts()
        let name = TestDefaults.name("SettingsModelSpeed")
        let defaults = try #require(TestDefaults.suite(name))
        let model = SettingsModel(defaults: defaults)
        let diagnostics = SettingsDiagnostics()
        #expect(diagnostics.latencyReadout == nil)
        diagnostics.latency = LatencySummary(takes: 50, speechMs: 210, cleanupMs: 480, insertMs: 30, keyUpToInsertedMs: 720)
        #expect(diagnostics.latencyReadout == "Speed (last 50 takes): speech 0.21 s · cleanup 0.48 s · insert 0.03 s")
        diagnostics.latency = LatencySummary(takes: 8, speechMs: 210, cleanupMs: nil, insertMs: 30, keyUpToInsertedMs: nil)
        #expect(diagnostics.latencyReadout == "Speed (last 8 takes): speech 0.21 s · insert 0.03 s")
        func height() -> CGFloat {
            let view = SettingsDiagnosticsView(state: diagnostics, model: model, actions: SettingsActions())
            let rows = view.panelRows(model, actions: SettingsActions(diagnostics: diagnostics))
            return NSHostingView(rootView: rows.frame(width: 600)).fittingSize.height
        }
        let withRow = height()
        diagnostics.latency = nil
        #expect(withRow > height(), "the Speed row only shows with a summary")
    }
}
