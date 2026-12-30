import AVFoundation
import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// The Settings panel with search. Temporary stores and defaults only.
@MainActor @Suite(.serialized) struct SettingsPanelTests {
    private struct Full {
        let fixture: HistoryImportFixture
        let model: SettingsModel
        let actions: SettingsActions
    }

    /// Every conditional row switched on: diagnostics with errors, an updater, a test take, a Bluetooth input, imported takes.
    private func full() async throws -> Full {
        FontRegistry.registerBundledFonts()
        let fixture = try HistoryImportFixture()
        await fixture.preview(try fixture.file([("take one", "2026-10-01T10:00:00Z")]))
        await fixture.confirm()
        let model = fixture.settings.model
        let microphone = model.microphone
        microphone.testTake = SetupTestTake(capture: PanelCapture(), engine: PanelEngine(), readLevel: { -40 })
        microphone.setReady(.oneMinute)
        model.setDictationLanguage(.auto)
        model.setSpokenSendEnabled(true)
        let state = SettingsDiagnostics()
        state.engineStatus = "Parakeet TDT v3 ready"
        state.globe = GlobeKeyCheck(action: .showEmoji, fnKeyPresent: true)
        state.dictionaryError = "The dictionary file couldn't be read."
        state.phrasesError = "The phrases file couldn't be read."
        state.latency = LatencySummary(takes: 8, speechMs: 210, cleanupMs: nil, insertMs: 30, keyUpToInsertedMs: nil)
        let actions = SettingsActions(
            cleaner: PanelCleaner(), diagnostics: state, updater: AppUpdater(driver: PanelUpdates(), activity: { .idle }),
            sync: SyncSettings(owner: FakeSync(isOn: true)))
        return Full(fixture: fixture, model: model, actions: actions)
    }

    private func host(_ model: SettingsModel, _ actions: SettingsActions, log: SettingsRowLog, size: CGSize = SettingsModalView.size, dark: Bool = false)
        -> (NSHostingView<AnyView>, NSWindow)
    {
        var view = SettingsModalView(model: model, actions: actions)
        view.panelSize = size
        view.rowLog = log
        return SettingsRender.host(view, dark: dark, size: NSSize(width: size.width, height: size.height))
    }

    private func settle(_ view: NSView) async throws {
        try await Task.sleep(for: .milliseconds(150))
        view.layoutSubtreeIfNeeded()
    }

    private func press(_ identifier: String, in view: NSView) async -> Bool {
        let setAttribute = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        NSApp.perform(setAttribute, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        defer { NSApp.perform(setAttribute, with: NSNumber(value: false), with: "AXEnhancedUserInterface") }
        func search(_ element: AnyObject) -> Bool {
            if element.accessibilityIdentifier?() == identifier, element.accessibilityPerformPress?() == true { return true }
            let children: [Any] = element.accessibilityChildren?() ?? []
            return children.contains { search($0 as AnyObject) }
        }
        return await awaitCondition(timeout: .seconds(2)) { search(view) }
    }

    @Test func everyRowOnEveryPageIsSearchableByName() async throws {
        let rig = try await full()
        defer { rig.fixture.tearDown() }
        #expect(rig.model.microphone.showsReadyRow, "this machine's fixture must offer the Bluetooth row")
        let catalog = SettingsCatalog(model: rig.model, actions: rig.actions)
        #expect(Set(catalog.entries.map(\.id)) == Set(SettingID.all), "missing \(Set(SettingID.all).subtracting(catalog.entries.map(\.id)))")
        for page in SettingsModalPage.allCases {
            rig.model.selectModal(page)
            let log = SettingsRowLog()
            let (view, window) = host(rig.model, rig.actions, log: log)
            defer { withExtendedLifetime(window) {} }
            try await settle(view)
            let drawn = Set(log.frames.keys)
            // A setting hidden behind the one that turns it on has that one as its anchor, and no row of its own yet.
            let listed = Set(catalog.entries.filter { ($0.page == page || $0.page == nil) && $0.anchor == $0.id }.map(\.id))
            #expect(drawn == listed, "\(page): not drawn \(listed.subtracting(drawn)), not listed \(drawn.subtracting(listed))")
        }
        for entry in catalog.entries {
            #expect(catalog.search(entry.title).contains { $0.id == entry.id }, "\(entry.title) is not found by its name")
        }
    }

    /// A row drawn any other way would be invisible to search.
    @Test func thePanelDrawsNoRowOutsideTheCatalog() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let settings = root.appending(path: "Sources/MouthtypeMac/Settings")
        for file in [
            "SettingsModalView", "SettingsGeneralPage", "SettingsMacPage", "SettingsAdvancedPage", "SettingsDiagnosticsView",
            "MicrophoneSettingsSection", "LivePreviewSettingsRow", "HistoryDataSection", "AudioRetentionSection", "HistoryImportViews",
            "SendAfterInsertSection", "TypedDeliverySection", "FormattedPasteSection", "DictationHookSection", "SettingsFileViews",
            "SyncSettingsSection",
        ] {
            let text = try String(contentsOf: settings.appending(path: file + ".swift"), encoding: .utf8)
            for old in ["DesignRow(", "DesignSection(", "ModalToggleRow("] { #expect(!text.contains(old), "\(file) draws \(old)") }
        }
    }

    @Test func searchMatchesNamesFirstThenDescriptions() async throws {
        let rig = try await full()
        defer { rig.fixture.tearDown() }
        let catalog = SettingsCatalog(model: rig.model, actions: rig.actions)
        #expect(catalog.search("recording SOUNDS").first?.id == .sounds)
        #expect(catalog.search("keyboard's language").first?.id == .matchKeyboard, "a straight apostrophe finds a curly one")
        #expect(catalog.search("emoji").first?.id == .spokenEmoji)
        #expect(catalog.search("retention").map(\.id) == [.keepText, .keepAudio])
        #expect(catalog.search("   ").isEmpty)
        #expect(catalog.search("zzqx").isEmpty)
    }

    @Test func advancedIsAlwaysAvailableAndAResultOpensItsRow() async throws {
        let rig = try await full()
        defer { rig.fixture.tearDown() }
        let model = rig.model
        model.openSettings()
        model.selectModal(.advanced)
        #expect(model.modalPage == .advanced)
        model.closeSettings()
        model.openSettings(.advanced)
        #expect(model.settingsOpen && model.modalPage == .advanced)
        model.openSettings()
        model.settingsQuery = "import settings"
        model.moveSettingsHighlight(by: 5, among: [])
        #expect(model.settingsHighlight == 0)
        let log = SettingsRowLog()
        let (view, window) = host(model, rig.actions, log: log)
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        let match = try #require(SettingsCatalog(model: model, actions: rig.actions).search(model.settingsQuery).first)
        model.chooseSetting(match)
        #expect(model.modalPage == .advanced && model.settingsQuery.isEmpty && model.settingsRevealed == .importSettings)
        try await settle(view)
        try await settle(view)
        let frame = try #require(log.frames[.importSettings])
        #expect(frame.minY >= 0 && frame.maxY <= SettingsModalView.size.height, "the row is scrolled into view: \(frame)")
    }

    @Test func theFnWarningOpensAdvancedAtRemapFn() async throws {
        let model = SettingsModel(defaults: TestDefaults.make("FnWarning"))
        let diagnostics = SettingsDiagnostics()
        diagnostics.globe = GlobeKeyCheck(action: .showEmoji, fnKeyPresent: true)
        diagnostics.remapConflict = true
        model.openSettings(.health)
        let log = SettingsRowLog()
        let (view, window) = host(model, SettingsActions(diagnostics: diagnostics), log: log)
        defer { withExtendedLifetime(window) {} }
        try #require(await press("health-open-advanced", in: view))
        #expect(model.settingsOpen && model.modalPage == .advanced && model.settingsRevealed == .remapFn)
        #expect(
            await awaitCondition(timeout: .seconds(3)) {
                view.layoutSubtreeIfNeeded()
                guard let frame = log.frames[.remapFn] else { return false }
                return frame.minY >= 0 && frame.maxY <= SettingsModalView.size.height
            })
    }

    @Test func theWordSheetOpensAdvancedAtBoostSavedWordsAfterDiscardingTheDraft() async throws {
        let fixture = try SettingsTransferFixture()
        defer { fixture.tearDown() }
        let editor = try #require(fixture.model.spellings)
        let suggestions = SpellingSuggestionsModel(
            vocabulary: fixture.vocabulary, dismissedURL: fixture.directory.appendingPathComponent("dismissed.json"))
        let model = SettingsModel(defaults: fixture.defaults, spellings: editor, spellingSuggestions: suggestions)
        model.page = .dictionary
        var prompts: [(SettingsModel.DraftExit, SettingsModel.DraftKind)] = []
        model.confirmDiscard = { exit, kind in
            prompts.append((exit, kind))
            return prompts.count > 1
        }
        editor.newSpelling()
        editor.written = "Mouthtype"
        let page = try #require(SavedSpellingsPage(model: model).spellingEditor)
        let (sheet, window) = SettingsRender.host(page.wordSheet(undo: DeleteUndo()), dark: false, size: CGSize(width: 500, height: 520))
        defer { withExtendedLifetime(window) {} }
        try #require(await press("spelling-open-advanced", in: sheet))
        #expect(!model.settingsOpen && editor.isEditing && editor.isDirty && editor.written == "Mouthtype")
        #expect(prompts.count == 1 && prompts.first?.0 == .leaving && prompts.first?.1 == .spelling)

        try #require(await press("spelling-open-advanced", in: sheet))
        #expect(model.settingsOpen && model.modalPage == .advanced && model.settingsRevealed == .boostWords)
        #expect(!editor.isEditing && !editor.isDirty && prompts.count == 2)
    }

    @Test func aHiddenSettingLeadsToTheOneThatTurnsItOn() async throws {
        let model = SettingsModel(defaults: TestDefaults.make("PanelHidden"))
        model.setDictationLanguage(.explicit(.english))
        let catalog = SettingsCatalog(model: model, actions: SettingsActions())
        #expect(catalog[.autoDetect]?.anchor == .language)
        #expect(catalog[.spokenPhrases]?.anchor == .spokenSend)
    }

    @Test func escapeClearsTheSearchThenClosesThePanel() async throws {
        let model = SettingsModel(defaults: TestDefaults.make("PanelEscape"))
        model.openSettings()
        model.settingsQuery = "mic"
        let log = SettingsRowLog()
        let (view, window) = host(model, SettingsActions(), log: log)
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        func escape() throws {
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                    characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53))
            #expect(window.performKeyEquivalent(with: event))
        }
        try escape()
        try await settle(view)
        #expect(model.settingsOpen && model.settingsQuery.isEmpty)
        try escape()
        #expect(!model.settingsOpen)
    }

    @Test(arguments: [false, true]) func thePanelFitsTheSmallestWindowWithItsFooter(reader: Bool) async throws {
        let size = SettingsModalView.size(in: CGSize(width: 900, height: 620))
        #expect(size == CGSize(width: 868, height: 588))
        #expect(SettingsModalView.size(in: CGSize(width: 1400, height: 900)) == CGSize(width: 960, height: 640))
        let rig = try await full()
        defer { rig.fixture.tearDown() }
        rig.model.setEasyReader(reader)
        rig.model.selectModal(.general)
        let log = SettingsRowLog()
        let (view, window) = host(rig.model, rig.actions, log: log, size: size)
        defer { withExtendedLifetime(window) {} }
        try await settle(view)
        #expect(view.fittingSize.height <= size.height)
        let frame = try #require(log.frames[.easyReader])
        #expect(frame.minY >= 0 && frame.maxY <= size.height && frame.maxX <= SettingsModalView.navWidth, "\(frame)")
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try SettingsRender.save(bitmap, name: "panel-900-general\(reader ? "-easy" : "")")
    }

    /// The sheet AppKit really puts up over the smallest window, not only the size asked for.
    @Test func thePanelSheetStaysInsideTheSmallestWindow() async throws {
        _ = NSApplication.shared
        let model = SettingsModel(defaults: TestDefaults.make("PanelSheet"))
        let controller = SettingsWindow(model: model, reduceTransparency: { true }, favicons: SettingsRender.favicons)
        let window = try #require(controller.window)
        window.setFrame(NSRect(origin: window.frame.origin, size: SettingsTheme.minimumSize), display: false)
        // AppKit puts the sheet up only over an ordered-in window, which needn't be one anyone can see.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        defer {
            model.closeSettings()
            window.attachedSheet.map { window.endSheet($0) }
            window.orderOut(nil)
        }
        try await Task.sleep(for: .milliseconds(200))
        model.openSettings()
        #expect(
            await awaitCondition(timeout: .seconds(5)) {
                window.attachedSheet?.alphaValue = 0
                return window.attachedSheet != nil
            })
        try await Task.sleep(for: .milliseconds(600))
        let sheet = try #require(window.attachedSheet)
        print("MEASURED sheet \(sheet.frame) window \(window.frame)")
        #expect(window.frame.insetBy(dx: -1, dy: -1).contains(sheet.frame), "sheet \(sheet.frame) window \(window.frame)")
    }

    /// The pages as the drawings show them, for comparing by eye.
    @Test(arguments: [false, true]) func thePagesRenderAsDrawn(dark: Bool) async throws {
        FontRegistry.registerBundledFonts()
        let rig = try await full()
        defer { rig.fixture.tearDown() }
        rig.model.setDictationLanguage(.explicit(.english))
        rig.model.setSpokenSendEnabled(false)
        let theme = dark ? "dark" : "light"
        func save(_ name: String) async throws {
            let (view, window) = host(rig.model, rig.actions, log: SettingsRowLog(), dark: dark)
            defer { withExtendedLifetime(window) {} }
            try await settle(view)
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try SettingsRender.save(bitmap, name: "panel-\(name)-\(theme)")
        }
        for page in SettingsModalPage.allCases {
            rig.model.selectModal(page)
            try await save(page.rawValue)
        }
        rig.model.settingsQuery = "keep"
        try await save("search")
        rig.model.settingsQuery = "zzqx"
        try await save("search-none")
    }
}

@MainActor private final class PanelCleaner: CleanupModelManaging {
    let state = CleanerState.absent
    let modelName = "Fast cleanup"
    let downloadSizeMB = 600
    func startDownload() {}
    func cancelDownload() {}
    nonisolated func recordingStarted() {}
    func readiness(waitingUpTo limit: Duration) async -> SmartCleanerInfo? { nil }
    func run(_ request: SmartCleanupRequest) async -> SmartCleanupResult { fatalError("Panel tests do not run cleanup") }
}

@MainActor private final class PanelUpdates: UpdateDriving {
    weak var delegate: (any UpdateDriverDelegate)?
    var onChange: (() -> Void)?
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates = false
    func start() throws {}
    func checkForUpdates() {}
}

@MainActor private final class PanelCapture: DictationCapturing {
    func start(keyDownAtNanos: UInt64) async throws {}
    func stop() async throws -> CapturedAudio {
        CapturedAudio(
            samples: [], sampleRate: 16_000, deviceUID: nil, deviceName: "", deviceTransport: "", firstSampleMs: 0, firstNonzeroMs: nil, captureStartMs: 0, audioMs: 0)
    }
    func cancel() async {}
}

@MainActor private final class PanelEngine: DictationEngine {
    var readiness: EngineReadiness { .ready }
    func transcribe(samples: [Float], language: DictationLanguageRequest) async throws -> Transcription {
        Transcription(text: "", processingSeconds: 0, engineID: "fake")
    }
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: "fake") }
    func setVocabularyBias(_ bias: VocabularyBias?) async {}
}
