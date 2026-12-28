import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

@MainActor private final class Heard: Announcer {
    var lines: [String] = []
    func announce(_ text: String) { lines.append(text) }
}

/// The fixes from the first review of the Settings panel.
@MainActor @Suite(.serialized) struct SettingsPanelReviewTests {
    private func model(_ name: String, microphone: MicrophoneSettingsModel? = nil) -> SettingsModel {
        FontRegistry.registerBundledFonts()
        let defaults = TestDefaults.make(name)
        guard let microphone else { return SettingsModel(defaults: defaults) }
        return SettingsModel(defaults: defaults, microphone: microphone)
    }

    private func twoMicrophones() -> MicrophoneSettingsModel {
        let devices = [
            MicrophoneDevice(uid: "usb", name: "USB Microphone", input: .init(sampleRate: 48_000, channels: 1, id: 1)),
            MicrophoneDevice(uid: "mac", name: "MacBook Pro Microphone", input: .init(sampleRate: 48_000, channels: 1, id: 2)),
        ]
        return MicrophoneSettingsModel(defaults: TestDefaults.make("PanelReviewMic"), devices: { devices }, defaultInput: { 2 })
    }

    @Test func theHealthGlobeRowAndTheSpellingHintLandOnTheirRows() {
        let model = model("PanelReveal")
        for row in [SettingID.remapFn, .boostWords] {
            model.revealAdvanced(row)
            #expect(model.settingsOpen && model.modalPage == .advanced && model.settingsRevealed == row)
        }
    }

    @Test func theFallbackSwitchIsFoundAndLeadsToTheListWhileItIsOff() async throws {
        let microphone = twoMicrophones()
        let model = model("PanelFallback", microphone: microphone)
        func entry() throws -> SettingEntry {
            try #require(SettingsCatalog(model: model, actions: SettingsActions()).search("system default if no listed").first)
        }
        #expect(try entry().id == .priorityFallback)
        #expect(try entry().anchor == .microphonePriority)
        microphone.choose(.priorityList)
        #expect(try entry().anchor == .priorityFallback)
        model.selectModal(.microphone)
        model.openSettings(.microphone)
        let log = SettingsRowLog()
        var view = SettingsModalView(model: model)
        view.rowLog = log
        let (host, window) = SettingsRender.host(view, dark: false, size: NSSize(width: 960, height: 640))
        defer { withExtendedLifetime(window) {} }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        #expect(log.frames[.priorityFallback] != nil, "drawn once the list is on")
    }

    /// An item row holds an entry of a setting's own list. A setting drawn as one would never be searchable.
    @Test func itemRowsOnlyHoldListEntries() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let settings = root.appending(path: "Sources/MouthtypeMac/Settings")
        var titles: [String] = []
        for file in try FileManager.default.contentsOfDirectory(atPath: settings.path) where file.hasSuffix(".swift") {
            let text = try String(contentsOf: settings.appending(path: file), encoding: .utf8)
            titles += text.matches(of: /SettingsItemRow\(title: ([^)\n]*)/).map { String($0.1) }
        }
        let allowed = titles.allSatisfy { $0 == "\"Add microphone\"" || $0.hasPrefix("device.name") }
        #expect(!titles.isEmpty && allowed, "\(titles)")
    }

    @Test func footnotesLeadToTheirRows() {
        let model = model("PanelFootnotes")
        let catalog = SettingsCatalog(model: model, actions: SettingsActions())
        #expect(catalog.search("Shift+Return").map(\.id) == [.typedApps])
        #expect(catalog.search("password fields").contains { $0.id == .sendApps })
        #expect(catalog.search("split pastes stay plain").map(\.id) == [.formattedApps])
        #expect(catalog.search("Mouthtype doesn't wait for it").map(\.id) == [.runScript])
        #expect(catalog.search("recording stops there").map(\.id) == [.microphonePriority])
        #expect(catalog.search("cleared for good").map(\.id) == [.keepText, .keepAudio, .audioSize])
    }

    @Test func recordingLimitRowsAndPopupsShareATitle() {
        let catalog = SettingsCatalog(model: model("PanelLimits"), actions: SettingsActions())
        #expect(AudioRetentionSection.ageTitle == "Keep recordings for" && AudioRetentionSection.sizeTitle == "Recording size limit")
        #expect(catalog.search(AudioRetentionSection.ageTitle).first?.title == AudioRetentionSection.ageTitle)
        #expect(catalog.search(AudioRetentionSection.sizeTitle).first?.title == AudioRetentionSection.sizeTitle)
    }

    @Test func theOldNameStillFindsTheTrophiesSetting() {
        let catalog = SettingsCatalog(model: model("PanelTrophies"), actions: SettingsActions())
        #expect(catalog.search("achievements").map(\.id) == [.achievements])
        #expect(catalog.search("achievements").first?.title == "Show trophies")
    }

    @Test func importedHistoryIsFoundBeforeAdvancedHasBeenOpened() async throws {
        let fixture = try HistoryImportFixture()
        defer { fixture.tearDown() }
        await fixture.preview(try fixture.file([("take one", "2026-10-01T10:00:00Z")]))
        await fixture.confirm()
        // A model made afresh over a store that already holds the take, as at launch.
        let home = HomeLogModel(store: fixture.settings.model.home.store, observing: false)
        let model = SettingsModel(defaults: TestDefaults.make("PanelImported"), home: home)
        #expect(model.historyImport.importedCount == 0)
        model.openSettings()
        let (_, window) = SettingsRender.host(SettingsModalView(model: model), dark: false, size: NSSize(width: 960, height: 640))
        defer { withExtendedLifetime(window) {} }
        #expect(await awaitCondition { model.historyImport.importedCount == 1 })
        // The note under the recording limits mentions imported takes too, and the row named for them still comes first.
        #expect(SettingsCatalog(model: model, actions: SettingsActions()).search("remove imported").first?.id == .importedHistory)
    }

    @Test func voiceOverHearsTheCountOnceTypingSettlesAndEachMatchMovedTo() async throws {
        let model = model("PanelSpoken")
        let heard = Heard()
        model.announcer = heard
        model.announcementDelay = .milliseconds(150)
        model.openSettings()
        let (view, window) = SettingsRender.host(SettingsModalView(model: model), dark: false, size: NSSize(width: 960, height: 640))
        defer { withExtendedLifetime(window) {} }
        for query in ["k", "ke", "kee", "keep"] {
            model.settingsQuery = query
            try await Task.sleep(for: .milliseconds(20))
            view.layoutSubtreeIfNeeded()
        }
        let matches = SettingsCatalog(model: model, actions: SettingsActions()).search("keep")
        #expect(await awaitCondition { !heard.lines.isEmpty })
        try await Task.sleep(for: .milliseconds(300))
        #expect(heard.lines == ["\(matches.count) settings"], "one announcement, not one a keystroke: \(heard.lines)")
        model.moveSettingsHighlight(by: 1, among: matches)
        #expect(heard.lines.last == "\(matches[1].title), \(matches[1].place)")
        model.settingsQuery = "zzqx"
        view.layoutSubtreeIfNeeded()
        #expect(await awaitCondition { heard.lines.last == "No settings match" })
    }
}
