import AppKit
import MouthtypeCore
import MouthtypeTestSupport
import SwiftUI
import Testing

@testable import MouthtypeMac

/// The Home notice: red for a problem that stops dictation or saving it, grey for the rest.
@MainActor @Suite(.serialized) struct HomeNoticeTests {
    private func healthy() -> SettingsDiagnostics {
        let state = SettingsDiagnostics()
        state.microphoneStatus = .authorized
        state.accessibilityGranted = true
        state.hotkeyHealth = .listening
        return state
    }

    @Test func everyProblemHasItsSeverity() {
        #expect(healthy().attention == nil)
        let cases: [(SettingsDiagnostics.Attention.Severity, String, (SettingsDiagnostics) -> Void)] = [
            (.serious, "Microphone access needed…", { $0.microphoneStatus = .denied }),
            (
                .serious, "Accessibility access needed…",
                {
                    $0.accessibilityGranted = false
                    $0.hotkeyHealth = .off
                }
            ),
            // A held hot key still dictates.
            (.minor, "Accessibility access needed…", { $0.accessibilityGranted = false }),
            (.serious, "Speech model needs attention…", { $0.engineFailed = true }),
            (.serious, "Dictation input is off…", { $0.hotkeyHealth = .off }),
            (.serious, "History couldn't be opened…", { $0.historyOpenFailure = "no" }),
            (.serious, "History isn't saving…", { $0.historyWriteFailure = true }),
            (.minor, "Dictation input is recovering…", { $0.hotkeyHealth = .recovering }),
            (.minor, "Dictation is paused by Secure Input…", { $0.hotkeyHealth = .secureInputOn }),
            (.minor, "Another app keeps changing the Fn key mapping…", { $0.remapConflict = true }),
            (.minor, "Globe key conflicts with dictation…", { $0.globe = GlobeKeyCheck(action: .showEmoji, fnKeyPresent: true) }),
            (.minor, "Cleanup model needs attention…", { $0.cleanupNeedsAttention = true }),
            (.minor, "Saved spellings need attention…", { $0.dictionaryError = "no" }),
            (.minor, "Phrase replacements need attention…", { $0.phrasesError = "no" }),
            (.minor, "Recent takes unavailable…", { $0.historyError = "no" }),
            (.minor, "History was reset after damage…", { $0.historyNotice = "no" }),
        ]
        for (severity, text, break_) in cases {
            let state = healthy()
            break_(state)
            #expect(state.attention == SettingsDiagnostics.Attention(text: text, severity: severity))
            #expect(state.attentionText == text, "the menu keeps the ellipsis")
        }
    }

    @Test func aSeriousProblemIsNamedAheadOfAMinorOne() {
        let state = healthy()
        state.globe = GlobeKeyCheck(action: .showEmoji, fnKeyPresent: true)
        state.historyWriteFailure = true
        #expect(state.attention == .serious("History isn't saving…"))
        state.hotkeyHealth = .secureInputOn
        #expect(state.attention == .serious("History isn't saving…"))
        state.historyOpenFailure = "no"
        #expect(state.attention == .serious("History couldn't be opened…"))
        state.hotkeyHealth = .off
        #expect(state.attention == .serious("Dictation input is off…"))
    }

    @Test func homeDropsTheEllipsisAndNamesASeriousOneAProblem() {
        let serious = HomeAttentionBanner(attention: .serious("Microphone access needed…"), fix: {})
        #expect(serious.text == "Microphone access needed" && serious.spoken == "Problem: Microphone access needed")
        let minor = HomeAttentionBanner(attention: .minor("Recent takes unavailable…"), fix: {})
        #expect(minor.text == "Recent takes unavailable" && minor.spoken == minor.text)
    }

    /// The palette's Increase Contrast values are read from the system setting, and neither red has one, so these are the colours
    /// with it on or off.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func theRedTextHoldsContrastOnItsFill(name: NSAppearance.Name) throws {
        let appearance = try #require(NSAppearance(named: name))
        var colours: [NSColor] = []
        appearance.performAsCurrentDrawingAppearance {
            colours = [DesignPalette.NS.sideDanger, DesignPalette.NS.danger, DesignPalette.NS.panel, DesignPalette.NS.surface]
                .compactMap { $0.usingColorSpace(.sRGB) }
        }
        try #require(colours.count == 4)
        func luminance(_ parts: [CGFloat]) -> CGFloat {
            let linear = parts.map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        func rgb(_ c: NSColor) -> [CGFloat] { [c.redComponent, c.greenComponent, c.blueComponent] }
        let alpha = CGFloat(HomeAttentionBanner.fillOpacity)
        for ground in [colours[2], colours[3]] {
            let fill = zip(rgb(colours[1]), rgb(ground)).map { $0 * alpha + $1 * (1 - alpha) }
            let (a, b) = (luminance(rgb(colours[0])), luminance(fill))
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            #expect(ratio >= 4.5, "\(name.rawValue): \(ratio)")
        }
    }

    @Test(arguments: [CGFloat(400), 560, 700]) func theRedNoticeIsAsTallAsTheGreyOne(width: CGFloat) {
        FontRegistry.registerBundledFonts()
        for text in [
            "Microphone access needed…", "Accessibility access needed…", "Speech model needs attention…", "History couldn't be opened…",
        ] {
            func height(_ attention: SettingsDiagnostics.Attention) -> CGFloat {
                NSHostingView(rootView: HomeAttentionBanner(attention: attention, fix: {}).frame(width: width)).fittingSize.height
            }
            #expect(height(.serious(text)) == height(.minor(text)), "\(text) at \(width)")
        }
    }

    @Test(arguments: [false, true]) func theNoticeRendersOnHome(dark: Bool) throws {
        FontRegistry.registerBundledFonts()
        let model = SettingsModel(defaults: TestDefaults.make("HomeNotice"))
        model.page = .home
        for (severity, broken) in [("serious", true), ("minor", false)] {
            let state = healthy()
            if broken { state.microphoneStatus = .denied } else { state.globe = GlobeKeyCheck(action: .showEmoji, fnKeyPresent: true) }
            for size in [NSSize(width: 1_350, height: 850), NSSize(width: 900, height: 620)] {
                let bitmap = try SettingsRender.render(model: model, actions: SettingsActions(diagnostics: state), dark: dark, size: size)
                try SettingsRender.save(bitmap, name: "notice-\(severity)-\(Int(size.width))-\(dark ? "dark" : "light")")
            }
        }
    }
}
