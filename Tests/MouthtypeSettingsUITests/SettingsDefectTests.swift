import AppKit
import CoreGraphics
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

private struct SpeechStub: Transcriber {
    let id = "parakeet-tdt-v3"
    let displayName = "Setup only"
    var fails = false
    func prepare() async throws { if fails { throw CocoaError(.fileReadNoSuchFile) } }
    func transcribe(samples: [Float]) async throws -> Transcription { Transcription(text: "", processingSeconds: 0, engineID: id) }
}

/// Errors in one red, Setup that stops asking for what it has, and controls with room to be read.
@MainActor @Suite(.serialized) struct SettingsDefectTests {
    /// The colour is made inside the appearance, so a SwiftUI colour bridged to AppKit resolves for it too.
    private func rgba(_ color: @autoclosure () -> NSColor, dark: Bool) -> [Double] {
        var out: [Double] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let c = color().usingColorSpace(.sRGB)!
            out = [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Double($0) }
        }
        return out
    }

    private func over(_ top: [Double], _ ground: [Double]) -> [Double] {
        (0..<3).map { top[$0] * top[3] + ground[$0] * (1 - top[3]) } + [1]
    }

    private func contrast(_ a: [Double], _ b: [Double]) -> Double {
        func luminance(_ color: [Double]) -> Double {
            let channels = color.prefix(3).map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    private func pixel(_ bitmap: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat, width: CGFloat) -> [Double] {
        let scale = CGFloat(bitmap.pixelsWide) / width
        let c = bitmap.colorAt(x: Int(x * scale), y: Int(y * scale))!.usingColorSpace(.sRGB)!
        return [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { Double($0) }
    }

    /// Pixels in the danger red. No grey counts.
    private func redPixels(_ bitmap: NSBitmapImageRep) -> Int {
        let bitmap = SettingsRender.srgb(bitmap)
        var count = 0
        // Every other pixel each way is plenty, and the tall pictures are large.
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                guard let colour = bitmap.colorAt(x: x, y: y) else { continue }
                let r = colour.redComponent
                if r > 0.6, colour.greenComponent < r * 0.48, colour.blueComponent < r * 0.48 { count += 1 }
            }
        }
        return count
    }

    /// The accessibility tree of a hosted view, as identifier or label to frame.
    private func frames(_ element: Any, depth: Int = 0) -> [(name: String, frame: CGRect)] {
        guard depth < 40, let object = element as? NSObject else { return [] }
        func value(_ key: String, if selector: String) -> Any? {
            object.responds(to: NSSelectorFromString(selector)) ? object.value(forKey: key) : nil
        }
        let frame = (value("accessibilityFrame", if: "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
        let names = [
            value("accessibilityIdentifier", if: "accessibilityIdentifier") as? String,
            value("accessibilityLabel", if: "accessibilityLabel") as? String,
            value("accessibilityValue", if: "accessibilityValue") as? String,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        let children = value("accessibilityChildren", if: "accessibilityChildren") as? [Any] ?? []
        return names.map { ($0, frame) } + children.flatMap { frames($0, depth: depth + 1) }
    }

    private func drawn(_ view: NSView) async throws -> [(name: String, frame: CGRect)] {
        // SwiftUI only builds its accessibility tree for a process that says an assistive client is there.
        NSApp.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        try await Task.sleep(for: .milliseconds(300))
        view.layoutSubtreeIfNeeded()
        return frames(view)
    }

    @Test(arguments: [false, true]) func theRedAndTheQuietBarHoldContrastOnEveryGround(dark: Bool) {
        for ground in [DesignPalette.NS.bg, DesignPalette.NS.surface, DesignPalette.NS.panel] {
            let under = rgba(ground, dark: dark)
            #expect(contrast(rgba(DesignPalette.NS.danger, dark: dark), under) >= 4.5, "danger on \(ground)")
            #expect(contrast(over(rgba(NSColor(DesignPalette.barMuted), dark: dark), under), under) >= 3, "bar on \(ground)")
            #expect(contrast(rgba(DesignPalette.NS.ink3, dark: dark), under) >= 3, "dot ring on \(ground)")
        }
    }

    @Test func theDarkPickedSegmentLiftsOffItsTrack() {
        let ground = rgba(DesignPalette.NS.surface, dark: true)
        let track = over(rgba(DesignPalette.NS.sel, dark: true), ground)
        let picked = over(rgba(DesignPalette.NS.segment, dark: true), track)
        #expect(picked[0] > track[0] && contrast(picked, track) >= 1.5)
        #expect(contrast(rgba(DesignPalette.NS.ink, dark: true), picked) >= 4.5)
    }

    @Test func thePreviewLabelsReadOverEitherSwatch() throws {
        FontRegistry.registerBundledFonts()
        let backing = rgba(NSColor(SettingsView.previewBacking), dark: false)
        let white = [1.0, 1, 1, 1]
        // The caption sits low on the swatch; over pure white is the worst it could meet.
        #expect(contrast(white, over(backing, white)) >= 4.5)
        // The picked button adds its own light wash on top, over the swatch's top trailing corner.
        for wallpaper in PreviewWallpaper.allCases {
            let image = try #require(PreviewSwatch.image(wallpaper, size: PreviewSwatch.stageSize, scale: 2))
            let swatch = NSBitmapImageRep(cgImage: image)
            var worst = 21.0
            for x in stride(from: swatch.pixelsWide - 240, to: swatch.pixelsWide - 20, by: 8) {
                for y in stride(from: 20, to: 80, by: 4) {
                    let under = try #require(swatch.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                    let ground = [under.redComponent, under.greenComponent, under.blueComponent, 1].map { Double($0) }
                    let picked = over([1, 1, 1, 0.22], over(backing, ground))
                    worst = min(worst, contrast(white, picked))
                }
            }
            #expect(worst >= 4.5, "\(wallpaper): \(worst)")
        }
    }

    @Test func aPaleDotKeepsARing() throws {
        FontRegistry.registerBundledFonts()
        let control = DesignSegmented(title: "Readout", selection: .constant(1), choices: [DesignChoice("Cool white", 1, dot: .white)])
            .fixedSize().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color.white)
        let bitmap = try SettingsRender.render(control, dark: false, size: NSSize(width: 200, height: 40))
        var darkest = 1.0
        // The dot's column: left of where the label starts.
        for x in 6..<23 {
            for y in 4..<28 { darkest = min(darkest, pixel(bitmap, CGFloat(x), CGFloat(y), width: 200)[0]) }
        }
        #expect(darkest < 0.7, "no ring: darkest \(darkest)")
    }

    @Test func aSmallCapsLabelStartsWhereItsTextDoes() throws {
        FontRegistry.registerBundledFonts()
        let label = DesignEyebrow("Left out")
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color.white)
        let bitmap = try SettingsRender.render(label, dark: false, size: NSSize(width: 200, height: 30))
        let first = (0..<bitmap.pixelsWide).first { x in
            (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 1) < 0.8 }
        }
        let scale = CGFloat(bitmap.pixelsWide) / 200
        #expect(CGFloat(try #require(first)) / scale < 3)
    }

    @Test func noErrorIsLeftInSystemRedOrTheSidebarsRed() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in [
            "DictationHookSection", "FormattedPasteSection", "MicrophoneSettingsSection", "SendAfterInsertSection",
            "SettingsGeneralPage", "TypedDeliverySection", "SetupView", "SetupTestTakeView",
        ] {
            let text = try String(contentsOf: root.appending(path: "Sources/MouthtypeMac/Settings/\(file).swift"), encoding: .utf8)
            for old in ["tone: .red", "sideDanger"] { #expect(!text.contains(old), "\(file) uses \(old)") }
        }
    }

    @Test func onlySeriousFailuresTurnAHealthRowRed() {
        let defaults = TestDefaults.make("SettingsDefectTests")
        let model = SettingsModel(defaults: defaults)
        let state = SettingsDiagnostics(defaults: defaults)
        func failed(_ id: SettingID) -> Bool? {
            SettingsCatalog(model: model, actions: SettingsActions(diagnostics: state)).entries.first { $0.id == id }?.failed
        }

        // Not asked yet isn't a failure.
        #expect(failed(.microphonePermission) == false)
        state.microphoneStatus = .denied
        #expect(failed(.microphonePermission) == true)
        state.microphoneStatus = .restricted
        #expect(failed(.microphonePermission) == true)
        state.microphoneStatus = .authorized
        #expect(failed(.microphonePermission) == false)

        // With the shortcut still listening, a missing grant is minor.
        state.hotkeyHealth = .listening
        #expect(failed(.accessibilityPermission) == false && failed(.shortcutListener) == false)
        state.hotkeyHealth = .off
        #expect(failed(.accessibilityPermission) == true && failed(.shortcutListener) == true)
        state.accessibilityGranted = true
        #expect(failed(.accessibilityPermission) == false && failed(.shortcutListener) == true)
        state.hotkeyHealth = .secureInputOn
        #expect(failed(.shortcutListener) == false)

        #expect(failed(.speechModel) == false)
        state.engineFailed = true
        #expect(failed(.speechModel) == true)

        #expect(!state.isSerious(.history) && !state.isSerious(.library))
        state.historyWriteFailure = true
        state.dictionaryError = "The dictionary file couldn't be read."
        #expect(state.isSerious(.history) && !state.isSerious(.library))
    }

    @Test func aMicrophoneThatCannotBeUsedSaysSoInRed() {
        let defaults = TestDefaults.make("SettingsDefectTests")
        let none = MicrophoneSettingsModel(defaults: defaults, devices: { [] }, defaultInput: { nil })
        none.refresh()
        #expect(none.statusFailed)
        let desk = MicrophoneDevice(uid: "desk", name: "Desk", input: .init(sampleRate: 48_000, channels: 1, id: 11))
        let one = MicrophoneSettingsModel(defaults: defaults, devices: { [desk] }, defaultInput: { 11 })
        one.refresh()
        #expect(!one.statusFailed)
    }

    @Test(arguments: [false, true]) func healthDrawsHistoryThatIsNotSavingInRed(dark: Bool) throws {
        FontRegistry.registerBundledFonts()
        let defaults = TestDefaults.make("SettingsDefectTests")
        let model = SettingsModel(defaults: defaults)
        model.openSettings()
        model.selectModal(.health)
        let state = SettingsDiagnostics(defaults: defaults)
        state.microphoneStatus = .authorized
        state.accessibilityGranted = true
        state.hotkeyHealth = .secureInputOn
        // Tall enough that the whole page is in the picture.
        let size = CGSize(width: SettingsModalView.size.width, height: 1500)
        func picture() throws -> NSBitmapImageRep {
            var view = SettingsModalView(model: model, actions: SettingsActions(diagnostics: state))
            view.panelSize = size
            return try SettingsRender.render(view, dark: dark, size: NSSize(width: size.width, height: size.height))
        }
        let quiet = redPixels(try picture())
        state.historyWriteFailure = true
        let bitmap = try picture()
        #expect(redPixels(bitmap) > quiet + 20)
        try SettingsRender.save(bitmap, name: "health-history-not-saving-secure-input-\(dark ? "dark" : "light")")
    }

    @Test func setupStopsAskingForWhatItHas() async throws {
        let defaults = TestDefaults.make("SettingsDefectTests")
        let diagnostics = SettingsDiagnostics(defaults: defaults)
        diagnostics.microphoneStatus = .authorized
        let model = SetupModel(diagnostics: diagnostics, engine: EngineHost(), defaults: defaults)
        model.walk(to: .microphone)
        #expect(model.question == "Can Mouthtype use your microphone?")
        _ = try await model.microphone.prepare { true }
        #expect(model.question == "Your microphone is ready")

        model.walk(to: .accessibility)
        #expect(model.question == "Turn Mouthtype on in System Settings")
        diagnostics.accessibilityGranted = true
        // Opened again with the grant in place, so the card stays up instead of moving on.
        model.walk(to: .accessibility)
        #expect(model.step == .accessibility && model.question == "Accessibility is on")
        let (view, window) = SettingsRender.host(
            SetupView(model: model, actions: SetupActions()), dark: false, size: SetupWindow.contentSize)
        defer { withExtendedLifetime(window) {} }
        let shown = try await drawn(view).map(\.name)
        #expect(shown.contains("Accessibility is on") && !shown.contains("Accessibility is on."))
    }

    @Test func aPressedShortcutSaysItWorks() async throws {
        let defaults = TestDefaults.make("SettingsDefectTests")
        let diagnostics = SettingsDiagnostics(defaults: defaults)
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        let engine = EngineHost(makeEngine: { _ in SpeechStub() })
        await engine.load()
        let model = SetupModel(diagnostics: diagnostics, engine: engine, defaults: defaults)
        _ = try await model.microphone.prepare { true }
        model.walk(to: .shortcut)
        #expect(model.step == .shortcut)
        #expect(model.question == "Press Fn to check it")
        model.windowKeyChanged(true)
        _ = model.interceptShortcut(.pressed(at: 0), recording: false)
        #expect(model.question == "Your shortcut works")
        // VoiceOver hears the heading, and the card doesn't say it a second time.
        #expect(model.resultLine == model.question)
        let (view, window) = SettingsRender.host(
            SetupView(model: model, actions: SetupActions()), dark: false, size: SetupWindow.contentSize)
        defer { withExtendedLifetime(window) {} }
        let shown = try await drawn(view).map(\.name)
        #expect(shown.contains("Your shortcut works") && !shown.contains("Fn works."))
    }

    @Test func aFailedSpeechModelGivesOnlyTheReasonUnderItsHeading() async throws {
        let defaults = TestDefaults.make("SettingsDefectTests")
        let diagnostics = SettingsDiagnostics(defaults: defaults)
        diagnostics.microphoneStatus = .authorized
        diagnostics.accessibilityGranted = true
        diagnostics.hotkeyHealth = .listening
        let engine = EngineHost(makeEngine: { _ in SpeechStub(fails: true) })
        await engine.load()
        let model = SetupModel(diagnostics: diagnostics, engine: engine, defaults: defaults)
        _ = try await model.microphone.prepare { true }
        model.open(welcome: false)
        #expect(model.step == .speech)
        let (view, window) = SettingsRender.host(
            SetupView(model: model, actions: SetupActions()), dark: false, size: SetupWindow.contentSize)
        defer { withExtendedLifetime(window) {} }
        let shown = try await drawn(view).map(\.name)
        #expect(shown.contains("The speech model didn\u{2019}t load"))
        #expect(!shown.contains { $0.hasPrefix("The speech model didn't load:") })
    }

    @Test func aFailedMicrophoneOffersToTryAgain() async throws {
        let diagnostics = SettingsDiagnostics()
        diagnostics.microphoneStatus = .authorized
        let model = SetupModel(diagnostics: diagnostics, engine: EngineHost(), defaults: TestDefaults.make("SettingsDefectTests"))
        let view = SetupView(model: model, actions: SetupActions())
        #expect(view.microphoneAction == "Prepare microphone")
        _ = try? await model.microphone.prepare { throw CocoaError(.fileReadUnknown) }
        #expect(model.captureError != nil && view.microphoneAction == "Try again")
    }

    @Test func thePopupIsWiderAndKeepsEveryBuiltInChoiceOnOneLine() throws {
        FontRegistry.registerBundledFonts()
        #expect(DesignReading.controlWidth == 204)
        let labels =
            DockIconMode.allCases.map(\.label) + MouseTrigger.allCases.map(\.displayName) + SendChord.allCases.map(\.label)
            + BluetoothMicReady.allCases.map(\.label) + QuietAudioMode.allCases.map(\.label)
            + DictationLanguageSetting.pickerChoices.map(\.label)
            + ["Hold to talk", "Press to toggle", "System Default", "Priority list", "Choose an input", "No age limit"]
        for label in labels + ["A very long studio condenser microphone name (unavailable)"] {
            let popup = SettingsPopup(title: "Choice", selection: .constant(0), choices: [DesignChoice(label, 0)])
            let size = NSHostingView(rootView: popup).fittingSize
            #expect(size.width == 204 && size.height == 36, "\(label): \(size)")
        }
        // At the normal size a built-in choice fits without scaling or cutting: the box less its padding, gap and chevron.
        let font = try #require(NSFont(name: FontRegistry.sansNames[0], size: DesignReading().panelName - 1))
        for label in labels {
            #expect((label as NSString).size(withAttributes: [.font: font]).width <= 204 - 11 - 9 - 6 - 12, "\(label)")
        }
    }

    @Test func pickingAStyleDoesNotMoveTheTiles() async throws {
        FontRegistry.registerBundledFonts()
        var tops: [PillSkinKind: CGFloat] = [:]
        for skin in [PillSkinKind.classic, .notch, .glass, .matrix] {
            let defaults = TestDefaults.make("SettingsDefectTests")
            PillSkinPreference.set(skin, in: defaults)
            let model = SettingsModel(defaults: defaults)
            model.page = .appearance
            let (view, window) = SettingsRender.host(
                model: model, actions: SettingsActions(), dark: false, size: NSSize(width: 900, height: 900))
            defer { withExtendedLifetime(window) {} }
            let tile = try #require(try await drawn(view).first { $0.name == "settings-pill-style-classic" })
            tops[skin] = tile.frame.maxY
        }
        #expect(Set(tops.values).count == 1, "\(tops)")
    }

    private func advancedPage() throws -> NSBitmapImageRep {
        FontRegistry.registerBundledFonts()
        let model = SettingsModel(defaults: TestDefaults.make("SettingsDefectTests"))
        model.openSettings()
        model.setAdvancedOptions(true)
        model.selectModal(.advanced)
        return try SettingsRender.renderModal(model: model, actions: SettingsActions(), dark: false)
    }

    @Test func jumpToStopsShortOfTheCloseButton() throws {
        let bitmap = try advancedPage()
        let width = SettingsModalView.size.width
        let ground = pixel(bitmap, width - 54, 4, width: width)
        // The close button starts 42 pt in from the edge; where its rows and the menu's overlap, the 22 pt left of it are bare.
        for x in stride(from: width - 64, through: width - 44, by: 1) {
            for y in [CGFloat(30), 36, 40] {
                #expect(contrast(pixel(bitmap, x, y, width: width), ground) < 1.05, "drawn at \(x), \(y)")
            }
        }
        // The menu's edge is still there, level with the title.
        #expect(
            stride(from: width - 69, through: width - 66, by: 0.5).contains {
                contrast(pixel(bitmap, $0, 44, width: width), ground) > 1.05
            })
    }

    @Test func theModalTitleStaysWhereItWas() throws {
        let bitmap = try advancedPage()
        let width = SettingsModalView.size.width
        // The page's own column starts after the list of pages; the title sits 48 pt into it.
        let column = SettingsModalView.navWidth
        let ground = pixel(bitmap, width - 54, 4, width: width)
        let rows = stride(from: CGFloat(0), to: 66, by: 0.5).filter { y in
            stride(from: column + 44, to: column + 200, by: 1).contains { contrast(pixel(bitmap, $0, y, width: width), ground) > 2 }
        }
        let (top, bottom) = (try #require(rows.first), try #require(rows.last))
        #expect(abs((top + bottom) / 2 - 43.5) <= 3, "title from \(top) to \(bottom)")
    }

    private func buttons(_ view: NSView) -> [NSButton] {
        (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons)
    }

    private func fields(_ view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields)
    }

    @Test func theShortcutSheetHasACornerCloseButtonThatSavesNothing() throws {
        _ = NSApplication.shared
        var closed = 0
        var applied = 0
        let sheet = ShortcutRecorderSheet(
            saved: nil,
            apply: { _ in
                applied += 1
                return nil
            }, onClose: { closed += 1 })
        let content = try #require(sheet.window.contentView)
        content.layoutSubtreeIfNeeded()
        let close = try #require(buttons(content).first { $0.accessibilityLabel() == "Close without saving" })
        #expect(close.frame.size == NSSize(width: 28, height: 28) && close.refusesFirstResponder)
        let record = try #require(
            buttons(content).first { $0.accessibilityLabel() == "Dictation shortcut. Click to record a new key or combination." })
        #expect(record.frame.height == 58 && record.title == "Fn / Globe")
        let cancel = try #require(buttons(content).first { $0.title == "Cancel" })
        let save = try #require(buttons(content).first { $0.title == "Save" })
        #expect(cancel.keyEquivalent == "\u{1b}" && save.keyEquivalent == "\r" && !save.isEnabled)
        close.performClick(nil)
        #expect(closed == 1 && applied == 0)
    }

    @Test(arguments: [false, true]) func theShortcutSheetRecordsAndRefusesAKey(dark: Bool) throws {
        _ = NSApplication.shared
        let sheet = ShortcutRecorderSheet(saved: nil, apply: { _ in nil }, onClose: {})
        sheet.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let content = try #require(sheet.window.contentView)
        func picture(_ name: String) throws {
            content.layoutSubtreeIfNeeded()
            let bitmap = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: bitmap)
            try SettingsRender.save(bitmap, name: "shortcut-\(name)-\(dark ? "dark" : "light")")
        }
        sheet.recorder.begin()
        #expect(buttons(content).contains { $0.title == "Press a key or combination\u{2026}" })
        try picture("recording")
        // A key code past what a shortcut can hold.
        sheet.recorder.receive(TapSample(kind: .keyDown, keyCode: 200, flags: 0, timestamp: 0))
        let refusal = try #require(fields(content).first { $0.stringValue.hasPrefix("That key could not be recorded") })
        #expect(refusal.textColor == DesignPalette.NS.danger)
        try picture("refused")
        sheet.close()
    }
}
