import AppKit
import Testing
@testable import MouthtypeMac

@MainActor
private final class SpokenLines: Announcer {
    var spoken: [String] = []
    func announce(_ text: String) { spoken.append(text) }
}

@MainActor
private final class UnseenSurface: CardSurface {
    func render(_ state: CardViewState?) {}
}

@MainActor
private final class UnusedClipboard: ClipboardWriting {
    func write(_ text: String) {}
}

private func luminance(_ colour: NSColor) -> Double {
    let c = colour.usingColorSpace(.sRGB) ?? colour
    let channels = [c.redComponent, c.greenComponent, c.blueComponent].map { Double($0) }
        .map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
    return 0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
}

/// The contrast of `text` as it lands on `background`, its alpha mixed in.
private func contrast(_ text: NSColor, on background: NSColor) -> Double {
    let solid = text.alphaComponent < 1 ? background.blended(withFraction: text.alphaComponent, of: text.withAlphaComponent(1)) ?? text : text
    let (x, y) = (luminance(solid), luminance(background))
    return (max(x, y) + 0.05) / (min(x, y) + 0.05)
}

@MainActor
@Suite struct NewLookTests {
    nonisolated private static let skins: [PillSkinKind] = [.classic, .glass, .matrix, .minimal, .notch]

    /// Each card face's text against the card it sits on. Clear and smoked glass are measured on their flat colour.
    @Test(arguments: [CardStyle.classic, .glass, .matrix, .minimal], [false, true])
    func cardTextKeepsItsContrast(style: CardStyle, dark: Bool) {
        var palettes = [CardPalette.resolve(style: style, dark: dark)]
        if style == .glass {
            palettes = [CardPalette.resolve(style: style, dark: dark, glass: .glass(dark ? .smoked : .clear))]
        }
        for palette in palettes {
            // The light Matrix and Minimal bodies are gradients, so both ends count.
            let grounds =
                palette.bodyFill.map { [$0] }
                ?? (style.mergesIntoPill
                    ? [palette.markHole, dark ? SquirclePalette.darkBody.bottom : SquirclePalette.lightBody.bottom] : [palette.markHole])
            for ground in grounds {
                for colour in [palette.ink, palette.body, palette.detail, palette.warn] {
                    #expect(contrast(colour, on: ground) >= 4.5, "\(style) dark \(dark): \(colour) on \(ground)")
                }
            }
        }
    }

    /// The pills' headline, detail and error ink against their capsules.
    @Test func pillTextKeepsItsContrast() {
        var pairs: [(String, NSColor, NSColor, CGFloat)] = [
            ("classic", ClassicPillView.ink, ClassicPillView.markHole, 0.8),
            ("classic error", ClassicPillView.errorInk, ClassicPillView.markHole, 0.8),
            ("notch", NotchPillView.ink, NotchPillView.fill, 0.8),
            ("notch error", NotchPillView.errorInk, NotchPillView.fill, 0.8),
            ("glass clear", GlassPillView.clearInk, .white, 0.8),
            ("glass clear error", GlassPillView.clearErrorInk, .white, 0.8),
            ("glass smoked", ClassicPillView.ink, GlassPillView.smokedHole, 0.8),
            ("glass smoked error", GlassPillView.smokedErrorInk, GlassPillView.smokedHole, 0.8),
        ]
        for flavor in [SquircleFlavor.matrix, .minimal] {
            for dark in [false, true] {
                let p = SquirclePalette.resolve(flavor, dark: dark)
                for ground in [p.window?.top, p.window?.bottom].compactMap({ $0 }) + (p.window == nil ? [p.bodyTop, p.bodyBottom] : []) {
                    pairs.append(("\(flavor) dark \(dark)", p.text, ground, p.detailAlpha))
                    pairs.append(("\(flavor) dark \(dark) error", p.error, ground, p.detailAlpha))
                }
            }
        }
        for (name, text, ground, alpha) in pairs {
            #expect(contrast(text, on: ground) >= 4.5, "\(name)")
            // The detail line is the same ink, fainter.
            #expect(contrast(text.withAlphaComponent(alpha), on: ground) >= (name.hasSuffix("error") ? 3 : 4.5), "\(name) detail")
        }
    }

    @Test(arguments: skins, [PillSize.small, .standard, .large])
    func anErrorCarriesTheWarningSignAndARoutineMessageDoesnt(kind: PillSkinKind, size: PillSize) throws {
        _ = NSApplication.shared
        let scale = kind.scale(for: size, visibleWidth: 1440)
        let frame = NSRect(origin: .zero, size: PillGeometry.panelSize(for: kind, scale: scale))
        let view = try PillSkinFactory.make(kind, frame: frame, scale: scale)
        func signed() -> Bool? {
            if let view = view as? ClassicPillView { return view.warningFrame != nil }
            if let view = view as? SquirclePillView { return view.showsWarning }
            if let view = view as? NotchPillView { return view.showsWarning }
            return nil
        }
        view.appear(reduceMotion: true)
        view.showMessage(PillMessage("No microphone found", isError: true), overRecording: false)
        // Glass wraps the Classic pill, which the Classic case covers.
        #expect(signed() ?? (kind == .glass))
        view.showMessage(PillMessage("Pasted"), overRecording: false)
        #expect(signed() != true)
    }

    @Test(arguments: [DeliveryCard.secure("t"), .nowhere("t"), .pasteFailed("t"), .notLanded("t"), .needsAccessibility("t")])
    func theQuietBarStillHasItsLineAnnounced(card: DeliveryCard) throws {
        let announcer = SpokenLines()
        let presenter = DeliveryCardPresenter(surface: UnseenSurface(), clipboard: UnusedClipboard(), clock: FakeClock(start: 0))
        presenter.announcer = announcer
        presenter.present(card)
        let line = try #require(card.pillMessage).headline
        #expect(announcer.spoken.count == 1 && announcer.spoken[0].contains(DeliveryCard.spoken(line)))
        #expect(!announcer.spoken[0].contains(DeliveryCard.pasteShortcut))
        presenter.dismiss()
    }

    @Test func theChosenFontsStillReachTheCardAndThePill() throws {
        _ = NSApplication.shared
        let typography = Typography(
            choice: .systema,
            overrides: TextFontOverrides(enabled: true, families: [.heading: "Menlo", .body: "Menlo"]))
        let card = DeliveryCardView(frame: .zero)
        card.render(CardViewState(card: .pasteFailed("x")), typography: typography)
        #expect(card.titleFont?.familyName == "Menlo")
        let pill = ClassicPillView(frame: NSRect(origin: .zero, size: PillGeometry.panelSize(for: .standard)), size: .standard)
        pill.applyTypography(typography)
        pill.appear(reduceMotion: true)
        pill.showRecording(locked: false)
        pill.setPaused(true)
        #expect(pill.pausedFont?.familyName == "Menlo" && pill.pausedFont?.pointSize == 16)
    }

    @Test func theRingStartsFullAndRunsDownWithTheCountdown() throws {
        _ = NSApplication.shared
        let view = DeliveryCardView(frame: .zero)
        let start = CACurrentMediaTime()
        view.render(CardViewState(card: .cancelled()), typography: Typography(choice: .systema), countdownStart: start - 2.5)
        view.tick()
        let half = try #require(view.ringFraction)
        // Reduce Motion steps it in whole seconds.
        #expect(half > 0.35 && half <= 0.6)
    }
}
